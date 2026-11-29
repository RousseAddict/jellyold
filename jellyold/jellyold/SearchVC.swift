import UIKit

// MARK: - SearchVC
//
// Search across every library, opened from Home's magnifying glass. The field sits in the
// nav bar, where the title would be, and results come in rows like Home's: Movies, Shows,
// Episodes, Music, Playlists, Home videos & photos — one search per row, because a single
// search of every type lists nothing but episodes. Rows with nothing in them aren't shown;
// a row with more than it shows gets "See all", a grid that loads the rest as it scrolls
// (SearchResultsVC). Only the kinds of library this account has are searched.
//
// Results come while typing: 0.35 s after the last key, from 2 characters (the Search key
// runs any length at once). One search runs at a time. What's typed meanwhile waits — only
// the newest — and the running search stops before its next row once something waits. Its
// rows are asked for one after another on CurlFetcher's search queue, so a burst of typing
// never holds up Home or the library pages.
//
// The previous results stay up until the new search's first row with something in it, so
// the page doesn't blink empty between keys.
//
// A plain UISearchBar and this page's own table: no UISearchController (iOS 8+) or
// UISearchDisplayController, so both targets run the same code.

final class SearchVC: UIViewController, UISearchBarDelegate, UITableViewDataSource, UITableViewDelegate {

    private struct Group {
        let id: String
        let title: String
        let types: String               // IncludeItemTypes
        let style: ShelfStyle
        let collectionTypes: [String]   // the libraries that hold it; "" = a mixed library
    }

    // In display order. Photos are left out — their titles are mostly camera file names —
    // but the albums holding them are in. TV channels and box sets have no page here.
    private static let allGroups: [Group] = [
        Group(id: "movies", title: "Movies", types: "Movie", style: .poster,
              collectionTypes: ["movies", ""]),
        Group(id: "shows", title: "Shows", types: "Series", style: .poster,
              collectionTypes: ["tvshows", ""]),
        Group(id: "episodes", title: "Episodes", types: "Episode", style: .landscape,
              collectionTypes: ["tvshows", ""]),
        Group(id: "music", title: "Music", types: "MusicArtist,MusicAlbum,Audio", style: .square,
              collectionTypes: ["music"]),
        Group(id: "playlists", title: "Playlists", types: "Playlist", style: .square,
              collectionTypes: ["playlists"]),
        Group(id: "videos", title: "Home videos & photos", types: "Video,PhotoAlbum", style: .square,
              collectionTypes: ["homevideos", "photos"])
    ]

    // A group with results, as one search found them.
    private struct Row {
        let id: String          // group id + search number: a new search's rows start unscrolled
        let group: Int
        let query: String
        let items: [MediaItem]
        let total: Int
        let cards: [ShelfCard]
    }

    private static let rowLimit = 16
    private static let typingDelay: TimeInterval = 0.35
    private static let minLength = 2
    private let bgColor = UIColor(red: 0.10, green: 0.10, blue: 0.14, alpha: 1.0)

    private let groups: [Group]
    private var rows: [Row] = []            // on screen
    private var incoming: [Row] = []        // the running search's rows so far
    private var incomingShown = false       // ...which have replaced the previous search's
    private var failedRequests = 0
    private var lastError: String?
    // Each row's sideways scroll position, by row id, so a reused cell can put it back.
    private var offsets: [String: CGPoint] = [:]

    private var query = ""                  // the search running, or the last one run
    private var gen = 0                     // bumped per search; older answers are dropped
    private var running = false
    private var waiting: String?            // typed while a search ran: the newest only
    private var typingTimer: Timer?
    private var keyboardOverlap: CGFloat = 0
    private var didFocus = false

    private var tableView: UITableView!
    private let searchBar = UISearchBar()
    private let spinner = UIActivityIndicatorView(style: .white)
    private let searchingLabel = UILabel()
    // Before anything is typed, and "No results" after: compact, clear of the keyboard.
    private lazy var emptyView = EmptyStateView(mark: .search, title: SearchVC.idleTitle,
                                                body: SearchVC.idleBody, compact: true)
    private lazy var failedView = EmptyStateView.loadFailed(compact: true) { [weak self] in
        guard let self = self, !self.query.isEmpty else { return }
        self.start(self.query)
    }

    private static let idleTitle = "Search your libraries"
    private static let idleBody = "Movies, shows, episodes and music, by title."

    init(libraries: [Library]) {
        let kinds = Set(libraries.map { $0.collectionType })
        let wanted = SearchVC.allGroups.filter { g in g.collectionTypes.contains { kinds.contains($0) } }
        // Home hadn't loaded its libraries, or has only kinds this app can't search: try them all.
        groups = wanted.isEmpty ? SearchVC.allGroups : wanted
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Lifecycle

    // The table is the page's view, so iOS 7+ insets it under the translucent bar by itself.
    override func loadView() {
        let tv = UITableView(frame: UIScreen.main.bounds, style: .plain)
        tv.backgroundColor = bgColor
        tv.separatorStyle = .none
        tv.tableFooterView = UIView()
        tv.dataSource = self
        tv.delegate = self
        // So a drag on an empty page still puts the keyboard away (see scrollViewWillBeginDragging).
        tv.alwaysBounceVertical = true
        tableView = tv
        view = tv
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Search"
        updateBottomInset()

        searchBar.placeholder = "Search your libraries"
        searchBar.barStyle = .black
        searchBar.tintColor = EmptyStateView.accent
        // No bar background of its own in the nav bar: iOS 6 would paint its gradient there.
        searchBar.backgroundImage = UIImage()
        searchBar.autocorrectionType = .no
        searchBar.autocapitalizationType = .none
        searchBar.delegate = self
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        // The bar shrinks it to fit beside the Back button; an iPad's would be needlessly long.
        searchBar.frame = CGRect(x: 0, y: 0, width: pad ? 520 : view.bounds.width, height: 44)
        if !pad { searchBar.autoresizingMask = [.flexibleWidth] }
        navigationItem.titleView = searchBar

        // Inside the table like every page's empty state, so they sit under the bar on iOS 7+.
        for v in [emptyView, failedView] {
            v.frame = tableView.bounds
            tableView.addSubview(v)
        }
        emptyView.isHidden = false

        let w = tableView.bounds.width
        spinner.hidesWhenStopped = true
        spinner.center = CGPoint(x: floor(w / 2), y: 44)
        spinner.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin]
        tableView.addSubview(spinner)
        searchingLabel.backgroundColor = .clear   // iOS 6: UILabel defaults to white
        searchingLabel.textColor = UIColor(white: 0.5, alpha: 1)
        searchingLabel.textAlignment = .center
        searchingLabel.font = UIFont.systemFont(ofSize: 15)
        searchingLabel.text = "Searching\u{2026}"
        searchingLabel.frame = CGRect(x: 20, y: 66, width: w - 40, height: 20)
        searchingLabel.autoresizingMask = [.flexibleWidth]
        searchingLabel.isHidden = true
        tableView.addSubview(searchingLabel)

        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillShow(_:)),
                                               name: UIResponder.keyboardWillShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    // The keyboard comes up the first time only, once the push has finished (sooner, the A5
    // stutters through the animation). Back from a result, the page is as it was, keyboard down.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !didFocus {
            didFocus = true
            searchBar.becomeFirstResponder()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isMovingFromParent else { return }
        // Left for Home: nothing more to search, and the timer would keep this page alive.
        typingTimer?.invalidate()
        typingTimer = nil
        gen += 1
        running = false
        UIApplication.shared.isNetworkActivityIndicatorVisible = false
    }

    // MARK: - Typing

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        typingTimer?.invalidate()
        typingTimer = nil
        let q = SearchVC.trimmed(searchText)
        if q.isEmpty {
            clear()
            return
        }
        guard (q as NSString).length >= SearchVC.minLength else { return }
        typingTimer = Timer.scheduledTimer(timeInterval: SearchVC.typingDelay, target: self,
                                           selector: #selector(typingPaused), userInfo: nil, repeats: false)
    }

    @objc private func typingPaused() {
        typingTimer = nil
        request(SearchVC.trimmed(searchBar.text ?? ""))
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
        typingTimer?.invalidate()
        typingTimer = nil
        request(SearchVC.trimmed(searchBar.text ?? ""))
    }

    private static func trimmed(_ s: String) -> String {
        return (s as NSString).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Searching

    // Runs `q` unless its results are already up or on their way. While another search runs,
    // `q` waits instead, replacing whatever waited before.
    private func request(_ q: String) {
        guard !q.isEmpty else { return }
        if running {
            waiting = (q == query) ? nil : q
            return
        }
        // Already up, unless part of it failed: then Search (or typing) tries again.
        if q == query && failedRequests == 0 { return }
        start(q)
    }

    private func start(_ q: String) {
        gen += 1
        query = q
        running = true
        waiting = nil
        incoming = []
        incomingShown = false
        failedRequests = 0
        lastError = nil
        emptyView.isHidden = true
        failedView.isHidden = true
        if rows.isEmpty { showSearching(true) }
        UIApplication.shared.isNetworkActivityIndicatorVisible = true
        fetch(group: 0, gen: gen)
    }

    private func fetch(group i: Int, gen g: Int) {
        guard g == gen else { return }
        if let next = waiting {
            // Something newer was typed: the rest of this search would only be thrown away.
            start(next)
            return
        }
        guard i < groups.count else { finish(); return }
        let group = groups[i]
        let q = query
        JellyfinAPI.search(q, types: group.types, startIndex: 0, limit: SearchVC.rowLimit) { [weak self] items, total, error in
            guard let self = self, g == self.gen else { return }
            if let items = items {
                if !items.isEmpty {
                    self.incoming.append(Row(id: "\(group.id)-\(g)", group: i, query: q, items: items,
                                             total: total, cards: SearchVC.cards(items, style: group.style)))
                    self.showIncoming()
                }
            } else {
                self.failedRequests += 1
                self.lastError = error
                DebugLog.shared.log("Search", "\(group.id) row failed: \(error ?? "no reason")")
            }
            self.fetch(group: i + 1, gen: g)
        }
    }

    private func showIncoming() {
        if !incomingShown {
            incomingShown = true
            offsets = [:]
            // A new search's results start at the top, wherever the previous one was scrolled.
            tableView.setContentOffset(CGPoint(x: 0, y: -tableView.contentInset.top), animated: false)
        }
        rows = incoming
        showSearching(false)
        tableView.reloadData()
    }

    private func finish() {
        running = false
        UIApplication.shared.isNetworkActivityIndicatorVisible = false
        showSearching(false)
        guard !incomingShown else { return }
        // Nothing found, or nothing could be asked: the previous search's rows go too.
        rows = []
        offsets = [:]
        tableView.reloadData()
        if failedRequests > 0 {
            failedView.setText(title: "Couldn't search",
                               body: lastError ?? "The server's reply couldn't be read.")
            failedView.isHidden = false
        } else {
            emptyView.setText(title: "No results for \u{201C}\(query)\u{201D}",
                              body: "Search looks at titles only. Check the spelling, or try fewer words.")
            emptyView.isHidden = false
        }
    }

    // The field emptied: back to the prompt, dropping a search still on its way.
    private func clear() {
        gen += 1
        running = false
        waiting = nil
        query = ""
        rows = []
        incoming = []
        offsets = [:]
        failedRequests = 0
        UIApplication.shared.isNetworkActivityIndicatorVisible = false
        showSearching(false)
        failedView.isHidden = true
        emptyView.setText(title: SearchVC.idleTitle, body: SearchVC.idleBody)
        emptyView.isHidden = false
        tableView.reloadData()
    }

    private func showSearching(_ on: Bool) {
        if on { spinner.startAnimating() } else { spinner.stopAnimating() }
        searchingLabel.isHidden = !on
    }

    private static func cards(_ items: [MediaItem], style: ShelfStyle) -> [ShelfCard] {
        let px = Int(style.imageSize.width * UIScreen.main.scale)
        return items.map { ShelfCard.forItem($0, style: style, px: px, namesEpisode: true, showsProgress: true) }
    }

    // MARK: - Keyboard

    // The results scroll clear of the keyboard: the bottom inset is whichever is taller, the
    // keyboard or the mini player bar it covers.
    @objc private func keyboardWillShow(_ n: Notification) {
        guard let value = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue else { return }
        // From window coordinates, which don't rotate on iOS 6/7, to the table's.
        let frame = view.convert(value.cgRectValue, from: nil)
        keyboardOverlap = max(0, view.bounds.maxY - frame.minY)
        updateBottomInset()
    }

    @objc private func keyboardWillHide(_ n: Notification) {
        keyboardOverlap = 0
        updateBottomInset()
    }

    private func updateBottomInset() {
        let bottom = max(MiniPlayerBar.barHeight, keyboardOverlap)
        var inset = tableView.contentInset
        inset.bottom = bottom
        tableView.contentInset = inset
        var indicators = tableView.scrollIndicatorInsets
        indicators.bottom = bottom
        tableView.scrollIndicatorInsets = indicators
    }

    // iOS 6 has no keyboardDismissMode: a drag of the page (or of a row, onDragBegan) does it.
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        searchBar.resignFirstResponder()
    }

    // MARK: - Table

    func numberOfSections(in tableView: UITableView) -> Int { return 1 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return rows.count
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        let row = rows[indexPath.row]
        return ShelfCell.height(style: groups[row.group].style,
                                hasSubtitles: row.cards.contains { $0.subtitle != nil })
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "Shelf") as? ShelfCell
            ?? ShelfCell(style: .default, reuseIdentifier: "Shelf")
        let row = rows[indexPath.row]
        let group = groups[row.group]
        let id = row.id
        // Looked up by id when tapped, not by index: the rows may have been rebuilt since.
        cell.onSelect = { [weak self] i in self?.open(rowId: id, index: i) }
        cell.onSeeAll = { [weak self] in self?.seeAll(rowId: id) }
        cell.onScroll = { [weak self] offset in self?.offsets[id] = offset }
        cell.onDragBegan = { [weak self] in self?.searchBar.resignFirstResponder() }
        cell.configure(id: id, title: group.title, style: group.style, cards: row.cards,
                       showsSeeAll: row.total > row.items.count, offset: offsets[id] ?? .zero)
        return cell
    }

    // MARK: - Navigation

    private func open(rowId: String, index: Int) {
        guard let row = rows.first(where: { $0.id == rowId }) else { return }
        searchBar.resignFirstResponder()
        // The row is the list: a song queues the row's songs, a photo album opens as a folder.
        ItemRouter.open(row.items, at: index, from: navigationController)
    }

    private func seeAll(rowId: String) {
        guard let row = rows.first(where: { $0.id == rowId }) else { return }
        searchBar.resignFirstResponder()
        let group = groups[row.group]
        let page = SearchResultsVC(query: row.query, title: group.title, types: group.types,
                                   style: group.style, items: row.items, total: row.total)
        navigationController?.pushViewController(page, animated: true)
    }
}
