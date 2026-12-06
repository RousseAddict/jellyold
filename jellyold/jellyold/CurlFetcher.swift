import Foundation

// MARK: - C-compatible write callback (file scope, no captures allowed)

// Accumulates the HTTP response body into an NSMutableData passed via userdata.
private let curlDataWriteCallback: @convention(c) (UnsafeRawPointer?, Int, Int, UnsafeMutableRawPointer?) -> Int = { ptr, size, nmemb, userdata in
    guard let ptr = ptr, let userdata = userdata else { return 0 }
    let bytes = size * nmemb
    let buf = Unmanaged<NSMutableData>.fromOpaque(userdata).takeUnretainedValue()
    buf.append(ptr, length: bytes)
    return bytes
}

// Accumulates a file download into an open FileHandle, passed via userdata.
private let curlFileWriteCallback: @convention(c) (UnsafeRawPointer?, Int, Int, UnsafeMutableRawPointer?) -> Int = { ptr, size, nmemb, userdata in
    guard let ptr = ptr, let userdata = userdata else { return 0 }
    let bytes = size * nmemb
    let box = Unmanaged<CurlDownloadBox>.fromOpaque(userdata).takeUnretainedValue()
    box.fileHandle?.write(Data(bytes: ptr, count: bytes))
    box.bytesReceived += Int64(bytes)
    return bytes
}

// Reports download progress (0...1) back to the main thread, once per whole percent: curl
// calls this for every chunk it receives, hundreds of times a second on a fast network,
// and each call used to queue a trip to the main thread. A percent is all anything shows.
private let curlProgressCallback: @convention(c) (UnsafeMutableRawPointer?, Int64, Int64, Int64, Int64) -> Int32 = { clientp, dltotal, dlnow, _, _ in
    guard let clientp = clientp, dltotal > 0 else { return 0 }
    let box = Unmanaged<CurlDownloadBox>.fromOpaque(clientp).takeUnretainedValue()
    let percent = Int(Float(dlnow) / Float(dltotal) * 100)
    guard percent != box.lastPercent else { return 0 }
    box.lastPercent = percent
    let progress = Float(percent) / 100
    DispatchQueue.main.async { box.progressHandler?(progress) }
    return 0
}

private class CurlDownloadBox {
    var fileHandle: FileHandle?
    var bytesReceived: Int64 = 0
    var progressHandler: ((Float) -> Void)?
    var lastPercent = -1   // the download thread's own
}

// A request's outcome for callers that tell failures apart (signing in): the body
// whatever the status, the HTTP status (0 when no reply arrived), curl's code and
// message when none did, and the URL it ended at after any redirect.
struct CurlReply {
    let body: Data
    let status: Int
    let curlCode: Int32
    let curlMessage: String
    let finalURL: String
}

// MARK: - CurlFetcher
//
// libcurl + embedded OpenSSL transport. Bypasses iOS 6 Secure Transport, which
// only negotiates CBC cipher suites — modern Jellyfin servers behind HTTPS
// (and any reverse proxy enforcing GCM-only TLS) fail the handshake under
// NSURLConnection on iOS 6. OpenSSL negotiates GCM correctly, so HTTPS logins
// work while plain HTTP logins keep working unchanged.

class CurlFetcher {
    private static var active: [CurlFetcher] = []
    // Serial queue — serial prevents concurrent curl_easy_init before global init.
    // curl_global_init is NOT thread-safe; concurrent implicit calls via curl_easy_init crash.
    private static let curlQueue = DispatchQueue(label: "com.jellyold.curl")
    // Dedicated serial queue for file downloads, kept separate from curlQueue so a
    // multi-GB movie download never blocks API calls or thumbnail fetches.
    private static let downloadQueue = DispatchQueue(label: "com.jellyold.curl.download")
    // Playback reports (PlaybackReporter) get a queue of their own too: an unreachable
    // server would otherwise park a report in front of every page load on curlQueue.
    private static let reportQueue = DispatchQueue(label: "com.jellyold.curl.report")
    // Search too (SearchVC): results while typing shouldn't wait behind a Home refresh,
    // and a burst of searches shouldn't sit in front of browsing.
    private static let searchQueue = DispatchQueue(label: "com.jellyold.curl.search")
    // And Home's rows: a full load asks for a dozen of them, and a page or a detail page
    // opened meanwhile used to wait for every one.
    private static let homeQueue = DispatchQueue(label: "com.jellyold.curl.home")

    // Which queue a GET waits in, so one kind of request never waits behind another.
    // Each queue is serial, which keeps that kind's replies in the order they were asked
    // for (Home's rows fill in top-down).
    enum Lane {
        case browse   // what a tap is waiting for: a page, a detail page, a track list
        case home     // Home's rows
        case search   // results while typing

        fileprivate var queue: DispatchQueue {
            switch self {
            case .browse: return CurlFetcher.curlQueue
            case .home:   return CurlFetcher.homeQueue
            case .search: return CurlFetcher.searchQueue
            }
        }

        // A search nobody waits 30 s for.
        fileprivate var timeout: Int { return self == .search ? 15 : 30 }
    }
    // Thread-safe once-init: Swift static let uses dispatch_once. The first
    // background thread to touch this runs curl_global_init exactly once.
    // Never run from the main thread (crashes — OpenSSL threading init).
    private static let curlGlobalInit: Bool = { curl_bridge_global_init(); return true }()

    // Ensures curl_global_init has run. Callers driving libcurl directly on
    // their own background threads (e.g. the streaming proxy's per-connection
    // threads) must call this before their first curl_bridge_init(), same as
    // every method below does implicitly.
    static func ensureGlobalInit() {
        _ = curlGlobalInit
    }

    // Synchronous GET -> Data. Caller must already be off the main thread
    // (curl_global_init crashes if triggered there). Used by the streaming
    // proxy for playlist fetches, which need the whole body to rewrite URIs.
    static func fetchSyncData(url: String, headers: [String: String] = [:], timeout: Int = 30) -> Data? {
        _ = curlGlobalInit
        return CurlFetcher().syncFetchData(url: url, headers: headers, timeout: timeout)
    }

    // GET url -> Data on a background thread; completion on the main thread.
    static func fetchData(url: String,
                          headers: [String: String] = [:],
                          timeout: Int = 30,
                          completion: @escaping (Data?) -> Void) {
        fetch(on: curlQueue, url: url, headers: headers, timeout: timeout, completion: completion)
    }

    private static func fetch(on queue: DispatchQueue, url: String, headers: [String: String],
                              timeout: Int, completion: @escaping (Data?) -> Void) {
        let fetcher = CurlFetcher()
        retain(fetcher)
        queue.async {
            let data = fetcher.syncFetchData(url: url, headers: headers, timeout: timeout)
            DispatchQueue.main.async {
                release(fetcher)
                completion(data)
            }
        }
    }

    // Replies are read here (JSON, then the app's models), not on the main thread: an A5
    // takes long enough over a page of a library that the grid stopped while it scrolled.
    // A queue of its own, so reading one reply doesn't hold up the next request; serial, so
    // replies still reach the main thread in the order they were asked for (Home's rows
    // fill in top-down).
    private static let parseQueue = DispatchQueue(label: "com.jellyold.parse")

    // GET url in `lane` and run `parse` on its body off the main thread. Completion on the
    // main thread with what `parse` made of the body (nil when it couldn't read it) and
    // whether a reply came at all (false: transport error or non-2xx).
    static func fetchParsed<T>(url: String,
                               headers: [String: String] = [:],
                               lane: Lane = .browse,
                               parse: @escaping (Data) -> T?,
                               completion: @escaping (_ value: T?, _ replied: Bool) -> Void) {
        let fetcher = CurlFetcher()
        retain(fetcher)
        let timeout = lane.timeout
        lane.queue.async {
            let data = fetcher.syncFetchData(url: url, headers: headers, timeout: timeout)
            parseQueue.async {
                let value = data.flatMap(parse)
                DispatchQueue.main.async {
                    release(fetcher)
                    completion(value, data != nil)
                }
            }
        }
    }

    // POST url with JSON body + custom headers -> Data on a background thread;
    // completion on the main thread. Used by the login path.
    static func postData(url: String,
                         headers: [String: String],
                         body: Data,
                         timeout: Int = 30,
                         completion: @escaping (Data?) -> Void) {
        let fetcher = CurlFetcher()
        retain(fetcher)
        CurlFetcher.curlQueue.async {
            let data = fetcher.syncPostData(url: url, headers: headers, body: body, timeout: timeout)
            DispatchQueue.main.async {
                release(fetcher)
                completion(data)
            }
        }
    }

    // Fire-and-forget POST for playback reports, on reportQueue with a short timeout.
    // Jellyfin answers these with 204 No Content, which still counts as success here.
    static func postReport(url: String,
                           headers: [String: String],
                           body: Data,
                           timeout: Int = 5,
                           completion: @escaping (Bool) -> Void) {
        let fetcher = CurlFetcher()
        retain(fetcher)
        CurlFetcher.reportQueue.async {
            let ok = fetcher.syncPostData(url: url, headers: headers, body: body, timeout: timeout) != nil
            DispatchQueue.main.async {
                release(fetcher)
                completion(ok)
            }
        }
    }

    // A bodyless request with another method than GET (Jellyfin's played-state toggles:
    // POST / DELETE) -> the reply on any 2xx, nil otherwise; completion on the main thread.
    static func sendData(method: String,
                         url: String,
                         headers: [String: String],
                         timeout: Int = 15,
                         completion: @escaping (Data?) -> Void) {
        let fetcher = CurlFetcher()
        retain(fetcher)
        CurlFetcher.curlQueue.async {
            let data = fetcher.syncFetchData(url: url, headers: headers, timeout: timeout, method: method)
            DispatchQueue.main.async {
                release(fetcher)
                completion(data)
            }
        }
    }

    // Download url -> local file with progress, on the dedicated download queue;
    // completion on the main thread. Used by DownloadManager.
    static func downloadToFile(url: String,
                               outputPath: String,
                               progress: ((Float) -> Void)?,
                               completion: @escaping (Bool) -> Void) {
        let fetcher = CurlFetcher()
        retain(fetcher)
        CurlFetcher.downloadQueue.async {
            let ok = fetcher.syncDownload(url: url, outputPath: outputPath, progress: progress)
            DispatchQueue.main.async {
                release(fetcher)
                completion(ok)
            }
        }
    }

    // MARK: - Lifecycle management

    private static func retain(_ f: CurlFetcher) {
        objc_sync_enter(CurlFetcher.self)
        active.append(f)
        objc_sync_exit(CurlFetcher.self)
    }

    private static func release(_ f: CurlFetcher) {
        objc_sync_enter(CurlFetcher.self)
        active.removeAll { $0 === f }
        objc_sync_exit(CurlFetcher.self)
    }

    // MARK: - Synchronous implementations (run on the background queue)

    // `method` nil is a GET; anything else is sent with no body.
    private func syncFetchData(url: String, headers: [String: String], timeout: Int,
                               method: String? = nil) -> Data? {
        _ = CurlFetcher.curlGlobalInit  // ensures curl_global_init ran once before any easy_init
        let h = curl_bridge_init()
        defer { curl_bridge_cleanup(h) }

        let buf = NSMutableData()
        let ptr = Unmanaged.passUnretained(buf).toOpaque()

        url.withCString { curl_bridge_set_url(h, $0) }
        if let method = method { method.withCString { curl_bridge_set_bodyless_method(h, $0) } }
        curl_bridge_set_ssl_noverify(h)
        curl_bridge_set_follow_redirects(h)
        curl_bridge_set_timeout(h, CLong(timeout))
        curl_bridge_set_write_fn(h, curlDataWriteCallback, ptr)

        var headerList: UnsafeMutableRawPointer?
        for (k, v) in headers {
            "\(k): \(v)".withCString { headerList = curl_bridge_headers_append(headerList, $0) }
        }
        if headerList != nil { curl_bridge_set_headers(h, headerList) }
        defer { if headerList != nil { curl_bridge_headers_free(headerList) } }

        // curl only holds an unretained pointer to buf, so an optimized build
        // must not be free to release it before the transfer ends.
        let rc = withExtendedLifetime(buf) { curl_bridge_perform(h) }
        guard rc == 0 else { return nil }
        let code = curl_bridge_response_code(h)
        guard code >= 200, code < 300 else { return nil }
        return buf as Data
    }

    private func syncPostData(url: String, headers: [String: String], body: Data, timeout: Int) -> Data? {
        _ = CurlFetcher.curlGlobalInit
        let h = curl_bridge_init()
        defer { curl_bridge_cleanup(h) }

        let buf = NSMutableData()
        let ptr = Unmanaged.passUnretained(buf).toOpaque()

        url.withCString { curl_bridge_set_url(h, $0) }
        curl_bridge_set_ssl_noverify(h)
        curl_bridge_set_follow_redirects(h)
        curl_bridge_set_timeout(h, CLong(timeout))
        curl_bridge_set_write_fn(h, curlDataWriteCallback, ptr)

        var headerList: UnsafeMutableRawPointer?
        for (k, v) in headers {
            "\(k): \(v)".withCString { headerList = curl_bridge_headers_append(headerList, $0) }
        }
        if headerList != nil { curl_bridge_set_headers(h, headerList) }
        defer { if headerList != nil { curl_bridge_headers_free(headerList) } }

        CurlFetcher.setPostBody(h, body)

        // curl only holds an unretained pointer to buf, so an optimized build
        // must not be free to release it before the transfer ends.
        let rc = withExtendedLifetime(buf) { curl_bridge_perform(h) }
        guard rc == 0 else { return nil }
        let code = curl_bridge_response_code(h)
        guard code >= 200, code < 300 else { return nil }
        return buf as Data
    }

    // An empty body goes through curl's bodyless POST: an empty Data has no base
    // address, and a NULL body would make curl read one from stdin.
    private static func setPostBody(_ h: CurlHandle?, _ body: Data) {
        if body.isEmpty {
            "POST".withCString { curl_bridge_set_bodyless_method(h, $0) }
            return
        }
        body.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            curl_bridge_set_post_body(h, raw.baseAddress, CLong(body.count))
        }
    }

    // MARK: - Requests that report how they failed

    // Synchronous, off the main thread: a GET, or a POST when there is a body.
    static func syncReply(url: String,
                          headers: [String: String] = [:],
                          body: Data? = nil,
                          connectTimeout: Int = 15,
                          timeout: Int = 30) -> CurlReply {
        _ = curlGlobalInit
        let h = curl_bridge_init()
        defer { curl_bridge_cleanup(h) }

        let buf = NSMutableData()
        let ptr = Unmanaged.passUnretained(buf).toOpaque()

        url.withCString { curl_bridge_set_url(h, $0) }
        curl_bridge_set_ssl_noverify(h)
        curl_bridge_set_follow_redirects(h)
        curl_bridge_set_connect_timeout(h, CLong(connectTimeout))
        curl_bridge_set_timeout(h, CLong(timeout))
        curl_bridge_set_write_fn(h, curlDataWriteCallback, ptr)

        var headerList: UnsafeMutableRawPointer?
        for (k, v) in headers {
            "\(k): \(v)".withCString { headerList = curl_bridge_headers_append(headerList, $0) }
        }
        if headerList != nil { curl_bridge_set_headers(h, headerList) }
        defer { if headerList != nil { curl_bridge_headers_free(headerList) } }

        if let body = body { setPostBody(h, body) }

        // curl only holds an unretained pointer to buf, so an optimized build
        // must not be free to release it before the transfer ends.
        let rc = withExtendedLifetime(buf) { curl_bridge_perform(h) }
        let finalURL = curl_bridge_effective_url(h).map { String(cString: $0) } ?? url
        return CurlReply(body: buf as Data,
                         status: rc == 0 ? curl_bridge_response_code(h) : 0,
                         curlCode: rc,
                         curlMessage: rc == 0 ? "" : String(cString: curl_bridge_strerror(rc)),
                         finalURL: finalURL)
    }

    // syncReply on curlQueue; completion on the main thread.
    static func reply(url: String,
                      headers: [String: String] = [:],
                      body: Data? = nil,
                      timeout: Int = 30,
                      completion: @escaping (CurlReply) -> Void) {
        CurlFetcher.curlQueue.async {
            let reply = syncReply(url: url, headers: headers, body: body, timeout: timeout)
            DispatchQueue.main.async { completion(reply) }
        }
    }

    // No CURLOPT_TIMEOUT (secs: 0 = unbounded) — movie downloads can run far longer
    // than an API call, and a total-time cap would abort a large file mid-transfer.
    private func syncDownload(url: String, outputPath: String, progress: ((Float) -> Void)?) -> Bool {
        _ = CurlFetcher.curlGlobalInit
        let h = curl_bridge_init()
        defer { curl_bridge_cleanup(h) }

        FileManager.default.createFile(atPath: outputPath, contents: nil, attributes: nil)
        guard let fh = FileHandle(forWritingAtPath: outputPath) else { return false }
        let box = CurlDownloadBox()
        box.fileHandle = fh
        box.progressHandler = progress
        let boxPtr = Unmanaged.passUnretained(box).toOpaque()

        url.withCString { curl_bridge_set_url(h, $0) }
        curl_bridge_set_ssl_noverify(h)
        curl_bridge_set_follow_redirects(h)
        curl_bridge_set_timeout(h, 0)
        curl_bridge_set_write_fn(h, curlFileWriteCallback, boxPtr)
        if progress != nil { curl_bridge_set_progress_fn(h, curlProgressCallback, boxPtr) }

        // curl only holds an unretained pointer to box, so an optimized build
        // must not be free to release it before the transfer ends.
        let rc = withExtendedLifetime(box) { curl_bridge_perform(h) }
        fh.closeFile()
        guard rc == 0 else {
            try? FileManager.default.removeItem(atPath: outputPath)
            return false
        }
        let code = curl_bridge_response_code(h)
        guard code >= 200, code < 300 else {
            try? FileManager.default.removeItem(atPath: outputPath)
            return false
        }
        return box.bytesReceived > 0
    }
}
