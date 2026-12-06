import Foundation

// Lightweight on-device debug trace, aimed at diagnosing "playback doesn't
// start" reports without a Mac/Xcode attached. Writes timestamped lines to
// Documents/debug.log (capped + trimmed), and exposes the tail as plain text
// so it can be copied to the clipboard directly from the app.
final class DebugLog {
    static let shared = DebugLog()

    private let queue = DispatchQueue(label: "com.jellyold.debuglog")
    private let maxBytes = 500 * 1024

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private let fileURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // NSString-bridged appendingPathComponent, not the native Swift URL
        // overlay method — the latter's symbol isn't exported by the 5.1.5
        // runtime dylibs we ship, and since Swift overlay calls bind
        // non-lazily, a single missing symbol like that crashes the whole
        // binary at dyld load, before any code runs.
        let path = (docs.path as NSString).appendingPathComponent("debug.log")
        return URL(fileURLWithPath: path)
    }()

    // The file stays open between lines, and its size is counted here: opening it, seeking
    // to its end and reading its attributes back for every line was most of what a line
    // cost. Only touched on `queue`.
    private var handle: FileHandle?
    private var size: UInt64 = 0

    private init() {}

    // Masks Jellyfin access tokens in URLs before they reach the log, so the
    // file can be handed around without leaking one. We send `ApiKey=`, and
    // Jellyfin copies it into the child playlist URLs it generates; `api_key=`
    // is the legacy spelling that older logs and servers still carry. Only the
    // value is replaced; whatever follows it (&Next=..., a quote, the rest of
    // the line) is kept. NSString scanning, never Swift character walking
    // (slow on A5).
    private static let tokenKeys = ["ApiKey=", "api_key="]
    private static let tokenEnd = CharacterSet(charactersIn: "&#\"' \t\r\n")

    static func redact(_ text: String) -> String {
        let s = NSMutableString(string: text)
        for key in tokenKeys {
            var from = 0
            while from < s.length {
                let hit = s.range(of: key, options: .caseInsensitive,
                                  range: NSRange(location: from, length: s.length - from))
                if hit.location == NSNotFound { break }
                let start = hit.location + hit.length
                let end = s.rangeOfCharacter(from: tokenEnd, options: [],
                                             range: NSRange(location: start, length: s.length - start))
                let stop = end.location == NSNotFound ? s.length : end.location
                s.replaceCharacters(in: NSRange(location: start, length: stop - start), with: "***")
                from = start + 3
            }
        }
        return s as String
    }

    func log(_ category: String, _ message: String) {
        // The time is taken here but formatted on the log's own queue: a DateFormatter
        // shared between threads isn't safe before iOS 7, and the proxy's connection
        // threads, the curl queues and the main thread all log at once.
        let now = Date()
        queue.async { [weak self] in
            guard let self = self else { return }
            let stamp = self.dateFormatter.string(from: now)
            self.append("[\(stamp)] [\(category)] \(message)\n")
        }
    }

    private func append(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        // Removed from outside (copied off the device and deleted): start a new one.
        if handle != nil && !FileManager.default.fileExists(atPath: fileURL.path) { closeFile() }
        if handle == nil { openFile() }
        guard let fh = handle else { return }
        fh.write(data)
        size += UInt64(data.count)
        if size > UInt64(maxBytes) { trim() }
    }

    private func openFile() {
        let path = fileURL.path
        if !FileManager.default.fileExists(atPath: path) {
            // Not Data.write(to:): up to iOS 9 the Swift overlay writes a non-atomic Data
            // through enumerateByteRangesUsingBlock:, an iOS 7 method, so on iOS 6 the
            // first line of a new log (fresh install, file deleted) would crash the app.
            // The symbol checks can't see that: it's a message send, not a linked symbol.
            _ = FileManager.default.createFile(atPath: path, contents: nil, attributes: nil)
        }
        handle = FileHandle(forWritingAtPath: path)
        size = handle?.seekToEndOfFile() ?? 0
    }

    private func closeFile() {
        handle?.closeFile()
        handle = nil
        size = 0
    }

    // Keeps the file bounded on long-running devices — drops the oldest half
    // once it crosses maxBytes rather than growing forever. Cut at the first line break
    // past the middle, in bytes: splitting half a megabyte into Swift Strings line by line
    // is slow on an A5.
    private func trim() {
        closeFile()
        let path = fileURL.path
        if let data = NSData(contentsOfFile: path), let newline = "\n".data(using: .utf8) {
            let half = data.length / 2
            let cut = data.range(of: newline, options: [], in: NSRange(location: half, length: data.length - half))
            let start = cut.location == NSNotFound ? half : cut.location + 1
            let kept = data.subdata(with: NSRange(location: start, length: data.length - start))
            _ = (kept as NSData).write(toFile: path, atomically: true)
        }
        openFile()
    }

    // MARK: - Retrieval for the "copy to clipboard" UI

    func readAll() -> String {
        queue.sync {
            (try? String(contentsOf: fileURL, encoding: .utf8)) ?? "(debug log is empty)"
        }
    }

    func readLast(lines count: Int) -> String {
        let split = readAll().split(separator: "\n", omittingEmptySubsequences: true)
        return split.suffix(count).joined(separator: "\n")
    }

    func clear() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.closeFile()
            try? FileManager.default.removeItem(at: self.fileURL)
        }
    }
}
