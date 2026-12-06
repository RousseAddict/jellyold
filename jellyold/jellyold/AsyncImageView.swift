import UIKit

// MARK: - AsyncImageView
//
// A picture loaded from a URL, decoded off the main thread and kept in a shared cache.
//
// Downloads wait in one queue and only a few run at a time, so they can still be dropped
// before they start: a card scrolled past and reused cancels its picture. Flicking through
// a long grid used to download and decode every poster it passed, and each of those then
// pushed a picture still on screen out of the cache. A URL is also downloaded only once
// however many views want it: Home redoes its rows as each one arrives, and every card
// still waiting for its picture used to start the download over.

class AsyncImageView: UIImageView {

    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        // Home shows ~8 rows of up to 16 small cards; at 60 entries scrolling back up
        // re-downloaded them. The byte limit below is still what bounds memory.
        c.countLimit = 150
        c.totalCostLimit = 25 * 1024 * 1024 // 25 MB
        return c
    }()

    // Where finished downloads are decoded. Two at a time: the A5 has two cores and the
    // main thread needs one.
    private static let decodeQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 2
        q.name = "com.jellyold.imageLoad"
        return q
    }()

    // NSURLConnection runs about this many at a time per server anyway; any more would
    // only wait inside it, where nothing can drop them any more.
    private static let maxRunning = 4

    // Main thread only. `waiting` has an entry for every URL queued or running, with the
    // views that want it (empty once they all gave up on a download already running, so
    // a new request for it still joins that one).
    private static var waiting: [String: [WeakImageView]] = [:]
    private static var queued: [String] = []        // oldest first
    private static var running = Set<String>()
    // URLs the server answered 404 for: not asked again while the app runs, where each
    // redraw of a row used to ask once more. Only a 404: a timeout or a dropped connection
    // is tried again the next time.
    private static var missing = Set<String>()
    // URLs fetched ahead with prefetch(url:): wanted though no view waits for them yet.
    private static var prefetched = Set<String>()

    private var loadingURL: String?
    private var completion: (() -> Void)?

    // `completion` runs on the main thread once this view's image is settled, loaded or
    // failed. It is dropped when a newer load() or cancel() supersedes this one, so the
    // caller's spinner stays with whichever request currently owns the view.
    func load(url: String, completion: (() -> Void)? = nil) {
        if url == loadingURL {
            // Already on its way here (a row redone while its pictures load).
            self.completion = completion
            return
        }
        cancel()
        if let cached = AsyncImageView.cache.object(forKey: url as NSString) {
            image = cached
            completion?()
            return
        }
        image = nil
        guard URL(string: url) != nil, !AsyncImageView.missing.contains(url) else { completion?(); return }
        loadingURL = url
        self.completion = completion
        AsyncImageView.enqueue(url, for: self)
    }

    // This view no longer wants its picture; a download nobody else wants that hasn't
    // started yet is dropped.
    func cancel() {
        guard let url = loadingURL else { return }
        loadingURL = nil
        completion = nil
        AsyncImageView.withdraw(url, for: self)
    }

    // Fetches a picture into the cache before any view asks for it (the next photo, so a
    // swipe shows it at once). A view loading it meanwhile joins the download. Nothing to
    // do when it is cached, already on its way, or known missing.
    static func prefetch(url: String) {
        guard cache.object(forKey: url as NSString) == nil, waiting[url] == nil,
              !missing.contains(url), URL(string: url) != nil else { return }
        prefetched.insert(url)
        waiting[url] = []
        queued.append(url)
        startQueued()
    }

    // MARK: Queue

    private static func enqueue(_ url: String, for view: AsyncImageView) {
        if waiting[url] != nil {
            waiting[url]?.append(WeakImageView(view: view))
            return
        }
        waiting[url] = [WeakImageView(view: view)]
        queued.append(url)
        startQueued()
    }

    private static func withdraw(_ url: String, for view: AsyncImageView) {
        guard var views = waiting[url] else { return }
        views.removeAll { $0.view == nil || $0.view === view }
        if !views.isEmpty || prefetched.contains(url) {
            waiting[url] = views
        } else if let i = queued.firstIndex(of: url) {
            queued.remove(at: i)
            waiting[url] = nil
        } else {
            // Running: it finishes into the cache, where scrolling back finds it.
            waiting[url] = []
        }
    }

    private static func startQueued() {
        while running.count < maxRunning, !queued.isEmpty {
            let url = queued.removeFirst()
            // Its views may have gone away without cancelling (a page rebuilt or closed).
            guard prefetched.contains(url) || waiting[url]?.contains(where: { $0.view != nil }) == true,
                  let nsurl = URL(string: url) else {
                waiting[url] = nil
                prefetched.remove(url)
                continue
            }
            running.insert(url)
            NSURLConnection.sendAsynchronousRequest(URLRequest(url: nsurl), queue: decodeQueue) { response, data, _ in
                let notFound = (response as? HTTPURLResponse)?.statusCode == 404
                // Decoded here so the main thread never decompresses it while drawing.
                let decoded = notFound ? nil : data.flatMap { UIImage(data: $0) }.map { forceDecoded($0) }
                OperationQueue.main.addOperation { finish(url, decoded, notFound: notFound) }
            }
        }
    }

    private static func finish(_ url: String, _ image: UIImage?, notFound: Bool) {
        running.remove(url)
        prefetched.remove(url)
        if notFound { missing.insert(url) }
        if let image = image {
            // Cost is the decoded footprint, not the compressed byte count: a photo
            // library's JPEGs are ~10x larger in memory than on the wire, and costing
            // them by data.count lets the cache hold far more than totalCostLimit.
            cache.setObject(image, forKey: url as NSString, cost: decodedBytes(image))
        }
        for box in waiting.removeValue(forKey: url) ?? [] {
            guard let view = box.view, view.loadingURL == url else { continue }
            let done = view.completion
            view.loadingURL = nil
            view.completion = nil
            if let image = image { view.image = image }
            done?()
        }
        startQueued()
    }

    // MARK: Decoding

    private static func decodedBytes(_ image: UIImage) -> Int {
        return Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    }

    // Draws the picture once so it is stored decompressed. Into an opaque bitmap when it
    // has no transparency (JPEG posters: nearly all of them), so the view showing it is
    // drawn without being blended with what's behind.
    private static func forceDecoded(_ image: UIImage) -> UIImage {
        let alpha = image.cgImage?.alphaInfo ?? .premultipliedLast
        let opaque = alpha == CGImageAlphaInfo.none || alpha == .noneSkipFirst || alpha == .noneSkipLast
        UIGraphicsBeginImageContextWithOptions(image.size, opaque, image.scale)
        image.draw(at: .zero)
        let result = UIGraphicsGetImageFromCurrentImageContext() ?? image
        UIGraphicsEndImageContext()
        return result
    }
}

private struct WeakImageView {
    weak var view: AsyncImageView?
}

// MARK: - CornerMaskView
//
// Rounded corners for a picture without clipping it. cornerRadius plus clipsToBounds
// makes iOS 6/7 draw the view off screen again on every frame it moves, which a grid of
// cards on an A5 can't afford while scrolling. This paints the four corners over instead,
// in the colour of the page behind: every page that shows cards or episode rows uses the
// same one. Add it last to the rounded view and give it that view's bounds.

final class CornerMaskView: UIImageView {
    static let pageColor = UIColor(red: 0.10, green: 0.10, blue: 0.14, alpha: 1.0)

    private static var masks: [Int: UIImage] = [:]   // by radius in points; main thread only

    // Through init(frame:), not init(image:): UIKit may route that one through
    // initWithFrame:, which Swift would answer with an "unimplemented initializer" trap.
    init(radius: Int) {
        super.init(frame: .zero)
        image = CornerMaskView.mask(radius: radius)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    // A square of 2r+1 points: the page colour outside a rounded rectangle, clear inside,
    // with its middle stretching to whatever size the view is.
    private static func mask(radius: Int) -> UIImage? {
        if let m = masks[radius] { return m }
        let r = CGFloat(radius)
        let rect = CGRect(x: 0, y: 0, width: r * 2 + 1, height: r * 2 + 1)
        UIGraphicsBeginImageContextWithOptions(rect.size, false, 0)
        let path = UIBezierPath(rect: rect)
        path.append(UIBezierPath(roundedRect: rect, cornerRadius: r))
        path.usesEvenOddFillRule = true
        pageColor.setFill()
        path.fill()
        let image = UIGraphicsGetImageFromCurrentImageContext()?
            .resizableImage(withCapInsets: UIEdgeInsets(top: r, left: r, bottom: r, right: r))
        UIGraphicsEndImageContext()
        masks[radius] = image
        return image
    }
}
