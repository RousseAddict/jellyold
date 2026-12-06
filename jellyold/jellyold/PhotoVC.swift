import UIKit

// Full-screen viewer for Photo items in a "Home videos and photos" library.
//
// Only one image is on screen at a time (swipe left/right to move through
// the set) — a paging scroll view holding several full-resolution photos runs
// the A5/A6 devices out of memory. The next one waits in the picture cache.
final class PhotoVC: UIViewController, UIScrollViewDelegate {

    private let items: [MediaItem]
    private var index: Int

    private var scrollView: UIScrollView!
    private var imageView: AsyncImageView!
    private var spinner: UIActivityIndicatorView!
    private var lastBuiltSize: CGSize = .zero
    private var chromeHidden = false
    private var lastStep = 1   // the way the last swipe went: +1 next, -1 back

#if IOS6_TARGET
    private var pendingCastDevices: [CastDevice] = []
    private var activeActionSheet: UIActionSheet?
#endif

    init(items: [MediaItem], startAt: Int) {
        self.items = items
        self.index = min(max(startAt, 0), max(items.count - 1, 0))
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        scrollView = UIScrollView(frame: view.bounds)
        scrollView.backgroundColor = .black
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        view.addSubview(scrollView)

        imageView = AsyncImageView(frame: scrollView.bounds)
        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .black
        scrollView.addSubview(imageView)

        spinner = UIActivityIndicatorView(style: .whiteLarge)
        spinner.hidesWhenStopped = true
        view.addSubview(spinner)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(singleTapped))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        view.addGestureRecognizer(singleTap)

        let next = UISwipeGestureRecognizer(target: self, action: #selector(swipedNext))
        next.direction = .left
        view.addGestureRecognizer(next)

        let prev = UISwipeGestureRecognizer(target: self, action: #selector(swipedPrev))
        prev.direction = .right
        view.addGestureRecognizer(prev)

        let cast = UIBarButtonItem(
            image: UIImage(named: "cast-bar"), style: .plain, target: self, action: #selector(castTapped)
        )
        cast.accessibilityLabel = "Cast"
        navigationItem.rightBarButtonItem = cast

        loadCurrent()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        imageView.cancel()
        if chromeHidden {
            navigationController?.setNavigationBarHidden(false, animated: animated)
            chromeHidden = false
        }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let size = view.bounds.size
        guard size.width > 0, !size.equalTo(lastBuiltSize) else { return }
        lastBuiltSize = size
        // A rotation invalidates the zoomed content offset — reset to fit.
        scrollView.zoomScale = 1
        scrollView.frame = view.bounds
        scrollView.contentSize = size
        imageView.frame = CGRect(origin: .zero, size: size)
        spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    }

    // MARK: - Loading

    private func loadCurrent() {
        guard index < items.count, let url = imageURL(items[index]) else { return }
        let item = items[index]
        title = items.count > 1 ? "\(item.name)  (\(index + 1)/\(items.count))" : item.name

        scrollView.zoomScale = 1
        imageView.image = nil
        spinner.startAnimating()

        imageView.load(url: url) { [weak self] in
            guard let self = self else { return }
            self.spinner.stopAnimating()
            self.prefetchNext()
        }
    }

    // Capped to roughly the largest screen these devices have (640x1136) — the
    // originals are multi-megapixel and would be decoded at full size.
    private func imageURL(_ item: MediaItem) -> String? {
        guard let serverURL = JellyfinServer.serverURL else { return nil }
        return "\(serverURL)/Items/\(item.id)/Images/Primary?maxWidth=640&quality=90"
    }

    // The photo a swipe the same way would show, fetched while this one is looked at so it
    // appears at once. It waits in the picture cache, so memory still holds one photo plus
    // what the cache keeps anyway. Only once this one has loaded: it goes first.
    private func prefetchNext() {
        let next = index + lastStep
        guard next >= 0, next < items.count, let url = imageURL(items[next]) else { return }
        AsyncImageView.prefetch(url: url)
    }

    private func show(offset: Int) {
        let target = index + offset
        guard target >= 0, target < items.count else { return }
        index = target
        lastStep = offset
        loadCurrent()
    }

    // MARK: - Gestures

    // Swipes only navigate at fit-scale; while zoomed in the scroll view owns the pan.
    @objc private func swipedNext() {
        guard scrollView.zoomScale <= 1.01 else { return }
        show(offset: 1)
    }

    @objc private func swipedPrev() {
        guard scrollView.zoomScale <= 1.01 else { return }
        show(offset: -1)
    }

    @objc private func singleTapped() {
        chromeHidden = !chromeHidden
        navigationController?.setNavigationBarHidden(chromeHidden, animated: true)
    }

    @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1, animated: true)
        } else {
            let point = g.location(in: imageView)
            let scale: CGFloat = 2.5
            let w = scrollView.bounds.width / scale
            let h = scrollView.bounds.height / scale
            scrollView.zoom(to: CGRect(x: point.x - w / 2, y: point.y - h / 2,
                                       width: w, height: h), animated: true)
        }
    }

    // MARK: - Cast

    // Casts whichever photo is on screen right now. Swiping afterwards does not
    // follow on the TV — each tap casts one photo.
    @objc private func castTapped() {
        if CastController.shared.isCasting {
            navigationController?.pushViewController(CastVC(), animated: true)
            return
        }
        navigationItem.rightBarButtonItem?.isEnabled = false
        CastController.shared.discoverDevices { [weak self] devices in
            guard let self = self else { return }
            self.navigationItem.rightBarButtonItem?.isEnabled = true
            guard !devices.isEmpty else {
#if IOS6_TARGET
                UIAlertView(title: "No Chromecast found",
                            message: "Make sure a Chromecast is powered on and joined to the same Wi-Fi network as this device.",
                            delegate: nil, cancelButtonTitle: "OK").show()
#else
                let alert = UIAlertController(title: "No Chromecast found",
                                              message: "Make sure a Chromecast is powered on and joined to the same Wi-Fi network as this device.",
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self.present(alert, animated: true)
#endif
                return
            }
            self.presentDevicePicker(devices)
        }
    }

    private func presentDevicePicker(_ devices: [CastDevice]) {
#if IOS6_TARGET
        pendingCastDevices = devices
        let sheet = UIActionSheet(title: "Cast to\u{2026}", delegate: self,
                                  cancelButtonTitle: nil, destructiveButtonTitle: nil)
        for d in devices { sheet.addButton(withTitle: d.name) }
        sheet.addButton(withTitle: "Cancel")
        sheet.cancelButtonIndex = sheet.numberOfButtons - 1
        activeActionSheet = sheet
        sheet.show(in: view)
#else
        let alert = UIAlertController(title: "Cast to\u{2026}", message: nil, preferredStyle: .actionSheet)
        for d in devices {
            alert.addAction(UIAlertAction(title: d.name, style: .default) { [weak self] _ in
                self?.beginCast(to: d)
            })
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        presentSheet(alert, from: .barButton(navigationItem.rightBarButtonItem))
#endif
    }

    private func beginCast(to device: CastDevice) {
        guard index < items.count,
              let serverURL = JellyfinServer.serverURL,
              let token = JellyfinServer.accessToken else { return }
        let item = items[index]
        // Sized for a 1080p TV, unlike the 640px cap used for the phone screen.
        let url = "\(serverURL)/Items/\(item.id)/Images/Primary?maxWidth=1920&quality=90&ApiKey=\(token)"
        CastController.shared.start(item: item, kind: .photo, device: device,
                                    url: url, contentType: "image/jpeg", startTime: 0)
        navigationController?.pushViewController(CastVC(), animated: true)
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    // Keep the image centred while it is smaller than the viewport.
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let bounds = scrollView.bounds.size
        let content = imageView.frame.size
        let x = content.width  < bounds.width  ? (bounds.width  - content.width)  / 2 : 0
        let y = content.height < bounds.height ? (bounds.height - content.height) / 2 : 0
        imageView.center = CGPoint(x: content.width / 2 + x, y: content.height / 2 + y)
    }
}

#if IOS6_TARGET
extension PhotoVC: UIActionSheetDelegate {
    func actionSheet(_ actionSheet: UIActionSheet, clickedButtonAt buttonIndex: Int) {
        defer { activeActionSheet = nil }
        guard buttonIndex != actionSheet.cancelButtonIndex,
              buttonIndex < pendingCastDevices.count else { return }
        beginCast(to: pendingCastDevices[buttonIndex])
    }
}
#endif
