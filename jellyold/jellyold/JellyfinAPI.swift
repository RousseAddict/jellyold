import Foundation

class JellyfinAPI {

    // MARK: - Auth

    // `serverURL` is the address ServerAddress found. Completion on the main thread, with
    // a message fit for the user when it fails.
    static func login(serverURL: String, username: String, password: String, completion: @escaping (Bool, String?) -> Void) {
        let url = "\(serverURL)/Users/AuthenticateByName"
        let body = (try? JSONSerialization.data(withJSONObject: ["Username": username, "Pw": password],
                                                options: [])) ?? Data()
        let headers = ["Authorization": JellyfinServer.signInHeader(),
                       "Content-Type": "application/json"]
        CurlFetcher.reply(url: url, headers: headers, body: body) { reply in
            if reply.curlCode != 0 {
                DebugLog.shared.log("LOGIN", "sign-in failed: \(reply.curlMessage)")
                completion(false, "The server stopped answering during the sign-in (\(reply.curlMessage)). Try again.")
                return
            }
            if reply.status == 401 {
                DebugLog.shared.log("LOGIN", "sign-in refused: wrong username or password (HTTP 401)")
                completion(false, "Wrong username or password.")
                return
            }
            guard reply.status >= 200, reply.status < 300 else {
                DebugLog.shared.log("LOGIN", "sign-in refused: HTTP \(reply.status)")
                completion(false, "The server refused the sign-in (HTTP \(reply.status)).")
                return
            }
            guard let json = (try? JSONSerialization.jsonObject(with: reply.body, options: [])) as? [String: Any],
                  let token = json["AccessToken"] as? String,
                  let userInfo = json["User"] as? [String: Any],
                  let userId = userInfo["Id"] as? String else {
                DebugLog.shared.log("LOGIN", "sign-in reply unreadable (\(reply.body.count) bytes)")
                completion(false, "The server's reply to the sign-in couldn't be read.")
                return
            }
            JellyfinServer.serverURL = serverURL
            JellyfinServer.accessToken = token
            JellyfinServer.userId = userId
            DebugLog.shared.log("LOGIN", "signed in to \(serverURL) as device \(JellyfinServer.deviceId)")
            completion(true, nil)
        }
    }

    // Ends this install's session on the server, so its token stops working and the
    // device leaves the server's list. Sent in the background: the app signs out
    // locally whatever the answer. Call before JellyfinServer.clear().
    static func logout() {
        guard let serverURL = JellyfinServer.serverURL, JellyfinServer.accessToken != nil else { return }
        CurlFetcher.postReport(url: "\(serverURL)/Sessions/Logout",
                               headers: ["Authorization": JellyfinServer.authHeader()],
                               body: Data()) { ok in
            DebugLog.shared.log("LOGIN", ok ? "server session ended" : "server session not ended (no answer)")
        }
    }

    // MARK: - Libraries + Home rows
    //
    // Completions run on the main thread with either a list or a message fit for
    // EmptyStateView.loadFailed — never both.

    private static let notSignedIn = "This device isn't signed in to a server."
    private static let unreadable = "The server's reply couldn't be read."

    // Only the image types a card, a row or a detail page picks from (ItemImages): without
    // EnableImageTypes every list carries every image tag, its blur hash and parent link,
    // a lot of extra JSON for an A5 to parse (a library page: 147 KB down to 108 KB). Every
    // items list asks with it. Lists that leave it out still read right, as ItemImages
    // then counts every type as there.
    static let imageParams = "EnableImageTypes=Primary,Backdrop,Thumb&ImageTypeLimit=1"

    // What a card needs. Overview is for the detail page a card opens.
    // UserData (resume point, watched) comes by default on these user-scoped calls.
    private static let cardParams = "Fields=Overview,PrimaryImageAspectRatio,SeriesPrimaryImage&" + imageParams

    static func getLibraries(completion: @escaping ([Library]?, String?) -> Void) {
        guard let serverURL = JellyfinServer.serverURL,
              let userId = JellyfinServer.userId else { completion(nil, notSignedIn); return }
        fetchList(url: "\(serverURL)/Users/\(userId)/Views", row: { Library(json: $0) }, completion: completion)
    }

    // Videos with a resume point, most recently watched first.
    static func getResume(limit: Int, completion: @escaping ([MediaItem]?, String?) -> Void) {
        guard let serverURL = JellyfinServer.serverURL,
              let userId = JellyfinServer.userId else { completion(nil, notSignedIn); return }
        let url = "\(serverURL)/Users/\(userId)/Items/Resume?Limit=\(limit)&MediaTypes=Video"
            + "&EnableTotalRecordCount=false&\(cardParams)"
        fetchItems(url: url, lane: .home, completion: completion)
    }

    // The next unwatched episode of each show in progress. EnableResumable=false leaves
    // out episodes already in Continue watching, so one never shows in both rows.
    static func getNextUp(limit: Int, completion: @escaping ([MediaItem]?, String?) -> Void) {
        guard let serverURL = JellyfinServer.serverURL,
              let userId = JellyfinServer.userId else { completion(nil, notSignedIn); return }
        let url = "\(serverURL)/Shows/NextUp?UserId=\(userId)&Limit=\(limit)&EnableResumable=false"
            + "&EnableTotalRecordCount=false&\(cardParams)"
        fetchItems(url: url, lane: .home, completion: completion)
    }

    // Newest additions to one library. GroupItems folds a batch of new episodes into
    // their series (and tracks into their album), as Jellyfin's own home page does.
    static func getLatest(in library: Library, limit: Int,
                          completion: @escaping ([MediaItem]?, String?) -> Void) {
        guard let serverURL = JellyfinServer.serverURL,
              let userId = JellyfinServer.userId else { completion(nil, notSignedIn); return }
        let url = "\(serverURL)/Users/\(userId)/Items/Latest?ParentId=\(library.id)&Limit=\(limit)"
            + "&GroupItems=true&\(cardParams)"
        fetchItems(url: url, lane: .home, completion: completion)
    }

    // Home's rows (Resume, Next up, Latest) wait in their own lane: a page or a detail
    // page opened while Home is still filling in doesn't wait for every row first.
    private static func fetchItems(url: String, lane: CurlFetcher.Lane,
                                   completion: @escaping ([MediaItem]?, String?) -> Void) {
        fetchList(url: url, lane: lane, row: { MediaItem(json: $0) }, completion: completion)
    }

    // Most list endpoints wrap their rows as {"Items": [...]}, but Items/Latest returns
    // a bare array — accept either shape. `row` builds each one, off the main thread.
    private static func fetchList<T>(url: String, lane: CurlFetcher.Lane = .browse,
                                     row: @escaping ([String: Any]) -> T?,
                                     completion: @escaping ([T]?, String?) -> Void) {
        HTTPClient.get(url: url, headers: ["Authorization": JellyfinServer.authHeader()], lane: lane,
                       parse: { data -> [T]? in
            guard let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
            if let rows = obj as? [[String: Any]] { return rows.compactMap(row) }
            if let rows = (obj as? [String: Any])?["Items"] as? [[String: Any]] { return rows.compactMap(row) }
            return nil
        }) { list, error in
            if let error = error { completion(nil, error.localizedDescription); return }
            guard let list = list else { completion(nil, unreadable); return }
            completion(list, nil)
        }
    }

    // An {"Items": [...], "TotalRecordCount": n} reply, read off the main thread (pass it
    // as HTTPClient.get's `parse`); nil when it isn't one.
    static func parseItemsPage(_ data: Data) -> ItemsPage? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rows = json["Items"] as? [[String: Any]] else { return nil }
        // NSNumber path: a bare numeric `as? Int` silently fails on the 5.1.5 runtime.
        return ItemsPage(items: rows.compactMap { MediaItem(json: $0) },
                         rowCount: rows.count,
                         total: (json["TotalRecordCount"] as? NSNumber)?.intValue)
    }

    // MARK: - Search

    // One page of the items of `types` (IncludeItemTypes) whose title matches `term`, in
    // every library. The server ignores case and accents, and lists titles that start with
    // the term before titles that only contain it. `total` is how many match in all, for
    // "See all" and paging. One type group per call: in a single all-types search the
    // episodes crowd out everything else. On CurlFetcher's search queue, so typing never
    // holds up browsing; completion on the main thread.
    static func search(_ term: String, types: String, startIndex: Int, limit: Int,
                       completion: @escaping (_ items: [MediaItem]?, _ total: Int, _ error: String?) -> Void) {
        guard let serverURL = JellyfinServer.serverURL,
              let userId = JellyfinServer.userId else { completion(nil, 0, notSignedIn); return }
        // IsMissing=false: no placeholder episodes the server knows of but has no file for.
        let url = "\(serverURL)/Users/\(userId)/Items?SearchTerm=\(queryEscaped(term))"
            + "&IncludeItemTypes=\(types)&Recursive=true&IsMissing=false"
            + "&StartIndex=\(startIndex)&Limit=\(limit)&EnableTotalRecordCount=true&\(cardParams)"
        CurlFetcher.fetchParsed(url: url, headers: ["Authorization": JellyfinServer.authHeader()],
                                lane: .search, parse: parseItemsPage) { page, replied in
            guard replied else {
                completion(nil, 0, "The server didn't answer. Check the connection and try again.")
                return
            }
            guard let page = page else { completion(nil, 0, unreadable); return }
            let items = page.items
            let total = page.total ?? items.count
            completion(items, max(total, startIndex + items.count), nil)
        }
    }

    private static let hexDigits = Array("0123456789ABCDEF")

    // `s` as a URL query value: every byte of its UTF-8 but A–Z a–z 0–9 - . _ ~ as %XX, so
    // spaces, accents and & = + # can't break the URL. Not addingPercentEncoding: that is
    // NSString's stringByAddingPercentEncodingWithAllowedCharacters:, iOS 7+, and the
    // first search would crash on iOS 6.
    static func queryEscaped(_ s: String) -> String {
        var out = ""
        for b in Array(s.utf8) {
            switch b {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E:
                out.append(Character(UnicodeScalar(b)))
            default:
                out.append("%")
                out.append(hexDigits[Int(b >> 4)])
                out.append(hexDigits[Int(b & 0x0F)])
            }
        }
        return out
    }

    // MARK: - Media Info (streams + file metadata)

    // Single round trip to /Users/{userId}/Items/{itemId}, which carries everything the
    // detail page shows beyond the list item: the full item (overview, every image), the
    // details only this call returns (genres, rating, people), the track pickers'
    // MediaStreams, the file facts and the server's resume point (UserData).
    static func getMediaInfo(itemId: String, completion: @escaping ([MediaStream], MediaFileInfo) -> Void) {
        guard let serverURL = JellyfinServer.serverURL,
              let userId = JellyfinServer.userId else { completion([], MediaFileInfo()); return }
        let url = "\(serverURL)/Users/\(userId)/Items/\(itemId)"
        HTTPClient.get(url: url, headers: ["Authorization": JellyfinServer.authHeader()],
                       parse: { data -> ([MediaStream], MediaFileInfo)? in
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            let sources = json["MediaSources"] as? [[String: Any]]
            let first = sources?.first
            let streamsJSON = first?["MediaStreams"] as? [[String: Any]] ?? []
            let streams = streamsJSON.compactMap { MediaStream(json: $0) }
            return (streams, MediaFileInfo(json: json, source: first, streams: streamsJSON))
        }) { info, _ in
            guard let info = info else { completion([], MediaFileInfo()); return }
            completion(info.0, info.1)
        }
    }

    // MARK: - Played state

    // Marks an item watched (POST) or unwatched (DELETE), like the check button in
    // Jellyfin's own apps. Either way the server also drops the item's resume point. The
    // reply is the item's new UserData, handed back when it's readable; `ok` is false when
    // the server couldn't be reached or refused.
    static func setPlayed(_ played: Bool, itemId: String,
                          completion: @escaping (_ ok: Bool, _ state: ServerPlayState?) -> Void) {
        guard let serverURL = JellyfinServer.serverURL,
              let userId = JellyfinServer.userId else { completion(false, nil); return }
        let url = "\(serverURL)/Users/\(userId)/PlayedItems/\(itemId)"
        CurlFetcher.sendData(method: played ? "POST" : "DELETE", url: url,
                             headers: ["Authorization": JellyfinServer.authHeader()]) { data in
            guard let data = data else { completion(false, nil); return }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            // Without a Played key ServerPlayState would read "not played" either way.
            completion(true, json?["Played"] != nil ? ServerPlayState(userData: json) : nil)
        }
    }

    // Jellyfin emits e.g. "2023-05-01T12:34:56.7890000Z" (7-digit fractional seconds, not a
    // standard format DateFormatter can parse directly) — truncate to whole seconds, which is
    // plenty of precision for a "date added" display or a last-played comparison.
    static func parseServerDate(_ s: String) -> Date? {
        let datePart = s.components(separatedBy: ".").first ?? s
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.date(from: datePart)
    }
}

// MARK: - ItemsPage
//
// One page of an items list. `rowCount` is how many rows the server sent, which is what
// paging counts, even when one of them couldn't be read as an item.

struct ItemsPage {
    let items: [MediaItem]
    let rowCount: Int
    let total: Int?     // TotalRecordCount, when the server sent it
}

// MARK: - MediaFileInfo
//
// Every field optional or empty: a failed fetch leaves the detail page with what the
// list item had.

struct MediaFileInfo {
    var item: MediaItem? = nil          // the full item, as the server has it now
    var sizeBytes: Int64? = nil
    var dateCreated: Date? = nil
    var container: String? = nil
    var videoCodec: String? = nil
    var videoWidth: Int? = nil
    var videoHeight: Int? = nil
    var audioCodec: String? = nil       // the default audio track's
    var audioChannels: Int? = nil
    var playState: ServerPlayState? = nil
    var genres: [String] = []
    var officialRating: String? = nil   // "PG-13", "TV-14"
    var communityRating: Double? = nil  // 0...10
    var directors: [String] = []
    var cast: [String] = []             // actors, then an episode's guest stars
}

extension MediaFileInfo {
    // `source` is the first MediaSource, `streams` its MediaStreams.
    // NSNumber path throughout: numeric/Bool `as?` silently fails on the iOS 6 5.1.5 runtime.
    init(json: [String: Any], source: [String: Any]?, streams: [[String: Any]]) {
        item = MediaItem(json: json)
        sizeBytes = (source?["Size"] as? NSNumber)?.int64Value
        container = (source?["Container"] as? String)?.components(separatedBy: ",").first
        dateCreated = (json["DateCreated"] as? String).flatMap(JellyfinAPI.parseServerDate)
        playState = ServerPlayState(userData: json["UserData"] as? [String: Any])

        let video = streams.first { ($0["Type"] as? String) == "Video" }
        videoCodec = video?["Codec"] as? String
        videoWidth = (video?["Width"] as? NSNumber)?.intValue
        videoHeight = (video?["Height"] as? NSNumber)?.intValue
        let audios = streams.filter { ($0["Type"] as? String) == "Audio" }
        let audio = audios.first { ($0["IsDefault"] as? NSNumber)?.boolValue == true } ?? audios.first
        audioCodec = audio?["Codec"] as? String
        audioChannels = (audio?["Channels"] as? NSNumber)?.intValue

        genres = json["Genres"] as? [String] ?? []
        officialRating = json["OfficialRating"] as? String
        communityRating = (json["CommunityRating"] as? NSNumber)?.doubleValue
        let people = json["People"] as? [[String: Any]] ?? []
        directors = people.filter { ($0["Type"] as? String) == "Director" }.compactMap { $0["Name"] as? String }
        cast = people.filter { ($0["Type"] as? String) == "Actor" }.compactMap { $0["Name"] as? String }
            + people.filter { ($0["Type"] as? String) == "GuestStar" }.compactMap { $0["Name"] as? String }
    }
}
