import UIKit

// MARK: - HomeVC
//
// The first screen: rows of cards that scroll sideways (ShelfCell), one table row each —
// Libraries, Continue watching, Next up, then "Recently added in <library>" for every
// library ItemListVC can browse (Library.hasRecentlyAdded).
//
// A UITableViewController because iOS 6 only supports UIRefreshControl there.
//
// Loading: the library list first, since it decides which rows exist; then every row's
// request at once. They run one after another in CurlFetcher's Home lane, so rows fill
// in top-down, in display order, and a page opened meanwhile doesn't wait behind them. A row with nothing in it isn't shown, and a row whose
// request fails keeps what it had (nothing, on first load) — one bad library shouldn't
// blank the page. Only a failed library list gets the full-page retry screen.

final class HomeVC: UITableViewController {

    private enum Kind {
        case libraries
        case resume
        case nextUp
        case latest(Library)
    }

    private struct Shelf {
        let id: String
        let kind: Kind
        let title: String
        let style: ShelfStyle
        var items: [MediaItem]
        var libraries: [Library]
    }

    // A shelf with something in it, and its cards (built once per reload, not per layout).
    private struct Row {
        let shelf: Int
        let cards: [ShelfCard]
    }

    private static let rowLimit = 16
    private let bgColor = UIColor(red: 0.10, green: 0.10, blue: 0.14, alpha: 1.0)

    private var shelves: [Shelf] = []
    private var rows: [Row] = []
    // Each row's sideways scroll position, by shelf id, so a reused cell can put it back.
    private var offsets: [String: CGPoint] = [:]
    // Bumped by every full load; responses from an older one are dropped.
    private var loadGen = 0
    // Requests of the current full load still out; the refresh control spins until 0.
    private var pending = 0
    private var hasAppeared = false

    private var spinner: UIActivityIndicatorView!
    private lazy var emptyView = EmptyStateView(mark: .folder, title: "No libraries",
                                                body: "This account can't see any libraries yet. A Jellyfin admin can share them with it.")
    private lazy var failedView = EmptyStateView.loadFailed { [weak self] in self?.reload() }

    private weak var menu: DropdownMenu?

#if IOS6_TARGET
    private var activeActionSheet: UIActionSheet?
#endif

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Home"
        tableView.backgroundColor = bgColor
        tableView.separatorStyle = .none
        tableView.tableFooterView = UIView()
        // Room for MiniPlayerBar, which floats over the nav controller's view.
        tableView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: MiniPlayerBar.barHeight, right: 0)
        tableView.scrollIndicatorInsets = tableView.contentInset

        // The spinner sits in the background view so it stays put rather than scrolling.
        let background = UIView(frame: tableView.bounds)
        background.backgroundColor = bgColor
        spinner = UIActivityIndicatorView(style: .whiteLarge)
        spinner.center = CGPoint(x: background.bounds.midX, y: background.bounds.midY)
        spinner.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        spinner.hidesWhenStopped = true
        background.addSubview(spinner)
        tableView.backgroundView = background

        // Inside the table, like the other pages, so iOS 7+'s top inset keeps them under the bar.
        for v in [emptyView, failedView] {
            v.frame = CGRect(x: 0, y: 0, width: tableView.bounds.width, height: tableView.bounds.height)
            tableView.addSubview(v)
        }

        let refresh = UIRefreshControl()
        refresh.tintColor = UIColor(white: 0.6, alpha: 1)
        refresh.addTarget(self, action: #selector(reload), for: .valueChanged)
        refreshControl = refresh

        // Phosphor list and magnifying-glass, white so iOS 6 draws them as-is. Downloads and
        // Log out live in the menu: Search is what this page's corner is for.
        let menuButton = UIBarButtonItem(
            image: UIImage(named: "menu"), style: .plain, target: self, action: #selector(menuTapped)
        )
        menuButton.accessibilityLabel = "Menu"
        navigationItem.leftBarButtonItem = menuButton
        let search = UIBarButtonItem(
            image: UIImage(named: "search"), style: .plain, target: self, action: #selector(searchTapped)
        )
        search.accessibilityLabel = "Search"
        navigationItem.rightBarButtonItem = search

        NotificationCenter.default.addObserver(self, selector: #selector(playbackReported),
                                               name: PlaybackReporter.didStopNotification, object: nil)
        // Back in the app after a while: the TV or the web may have played something
        // meanwhile. (willEnterForeground, not didBecomeActive: that one also fires after
        // a pulled-down Notification Center or an alert.)
        NotificationCenter.default.addObserver(self, selector: #selector(playbackReported),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
        reload()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Back from the player or a detail page: what's in progress may have changed.
        if hasAppeared { refreshProgressRows() }
        hasAppeared = true
    }

    // MARK: - Loading

    @objc private func reload() {
        loadGen += 1
        let gen = loadGen
        emptyView.isHidden = true
        failedView.isHidden = true
        if shelves.isEmpty { spinner.startAnimating() }
        pending = 1
        JellyfinAPI.getLibraries { [weak self] libraries, error in
            guard let self = self, gen == self.loadGen else { return }
            self.spinner.stopAnimating()
            guard let libraries = libraries else {
                self.finishRequest()
                // A failed pull-to-refresh keeps the page it had; only a blank one gets the retry screen.
                if self.shelves.isEmpty {
                    self.failedView.setText(title: "Couldn't load your libraries",
                                            body: error ?? "The server's reply couldn't be read.")
                    self.failedView.isHidden = false
                }
                return
            }
            self.buildShelves(libraries)
            self.emptyView.isHidden = !libraries.isEmpty
            if !libraries.isEmpty { self.fetchRows(gen: gen) }
            self.finishRequest()
        }
    }

    // Rows already on screen keep their cards until their new ones arrive, so a refresh
    // doesn't flash the page empty.
    private func buildShelves(_ libraries: [Library]) {
        var old: [String: Shelf] = [:]
        for s in shelves { old[s.id] = s }
        var next = [
            Shelf(id: "libraries", kind: .libraries, title: "Libraries", style: .landscape,
                  items: [], libraries: libraries),
            Shelf(id: "resume", kind: .resume, title: "Continue watching", style: .landscape,
                  items: [], libraries: []),
            Shelf(id: "nextup", kind: .nextUp, title: "Next up", style: .landscape,
                  items: [], libraries: [])
        ]
        for lib in libraries where lib.hasRecentlyAdded {
            next.append(Shelf(id: "latest_\(lib.id)", kind: .latest(lib), title: "Recently added in \(lib.name)",
                              style: HomeVC.latestStyle(lib), items: [], libraries: []))
        }
        for i in 1..<next.count {
            if let previous = old[next[i].id] { next[i].items = previous.items }
        }
        shelves = next
        reloadTable()
    }

    private func fetchRows(gen: Int) {
        let limit = HomeVC.rowLimit
        for shelf in shelves {
            let id = shelf.id
            let done: ([MediaItem]?, String?) -> Void = { [weak self] items, error in
                self?.fill(id, items: items, error: error, gen: gen, counted: true)
            }
            switch shelf.kind {
            case .libraries:
                continue
            case .resume:
                pending += 1
                JellyfinAPI.getResume(limit: limit, completion: done)
            case .nextUp:
                pending += 1
                JellyfinAPI.getNextUp(limit: limit, completion: done)
            case .latest(let lib):
                pending += 1
                JellyfinAPI.getLatest(in: lib, limit: limit, completion: done)
            }
        }
    }

    // Continue watching and Next up only: what a playback changes.
    private func refreshProgressRows() {
        guard !shelves.isEmpty else { return }
        let gen = loadGen
        JellyfinAPI.getResume(limit: HomeVC.rowLimit) { [weak self] items, error in
            self?.fill("resume", items: items, error: error, gen: gen, counted: false)
        }
        JellyfinAPI.getNextUp(limit: HomeVC.rowLimit) { [weak self] items, error in
            self?.fill("nextup", items: items, error: error, gen: gen, counted: false)
        }
    }

    // A stop report answered, or the app back from the background.
    @objc private func playbackReported() {
        guard isViewLoaded, view.window != nil else { return }   // viewWillAppear will
        refreshProgressRows()
    }

    private func fill(_ id: String, items: [MediaItem]?, error: String?, gen: Int, counted: Bool) {
        guard gen == loadGen else { return }
        if counted { finishRequest() }
        guard let i = shelves.firstIndex(where: { $0.id == id }) else { return }
        guard let items = items else {
            DebugLog.shared.log("Home", "row \(id) failed: \(error ?? "no reason")")
            return
        }
        shelves[i].items = items
        reloadTable(changed: id)
    }

    private func finishRequest() {
        pending = max(0, pending - 1)
        if pending == 0 { refreshControl?.endRefreshing() }
    }

    // `changed`: the one shelf whose items are new. When the rows are otherwise the same
    // and its row keeps its height, only its cell is redone, and only if it's on screen,
    // rather than every row on screen. Anything else (a row appearing or going away) is
    // a full reload: no row inserts, which UITableView rejects with an exception when it
    // hasn't caught up with an earlier reloadData (Home off screen under another page).
    private func reloadTable(changed id: String? = nil) {
        let old = rows
        var next: [Row] = []
        for i in 0..<shelves.count {
            let cards = makeCards(shelves[i])
            if !cards.isEmpty { next.append(Row(shelf: i, cards: cards)) }
        }
        rows = next
        if let id = id,
           old.map({ $0.shelf }) == next.map({ $0.shelf }),
           let r = next.firstIndex(where: { shelves[$0.shelf].id == id }),
           rowHeight(old[r]) == rowHeight(next[r]) {
            if let cell = tableView.cellForRow(at: IndexPath(row: r, section: 0)) as? ShelfCell {
                configure(cell, row: r)
            }
            return
        }
        tableView.reloadData()
    }

    // MARK: - Cards

    private static func latestStyle(_ lib: Library) -> ShelfStyle {
        switch lib.collectionType {
        case "music", "homevideos", "photos": return .square
        default: return .poster   // movies, tvshows, mixed
        }
    }

    private func makeCards(_ shelf: Shelf) -> [ShelfCard] {
        let px = Int(shelf.style.imageSize.width * UIScreen.main.scale)
        switch shelf.kind {
        case .libraries:
            return shelf.libraries.map {
                ShelfCard(title: $0.name, subtitle: nil,
                          imageURL: MediaItem.imageURL(itemId: $0.id, type: "Primary", maxWidth: px),
                          progress: nil)
            }
        case .resume:
            return shelf.items.map { item in
                let isEpisode = item.type == "Episode"
                return ShelfCard(title: isEpisode ? (item.seriesName ?? item.name) : item.name,
                                 subtitle: isEpisode ? ShelfCard.episodeLine(item)
                                                     : (HomeVC.timeLeft(item) ?? ShelfCard.yearText(item)),
                                 imageURL: item.landscapeImageURL(maxWidth: px),
                                 progress: item.progressFraction)
            }
        case .nextUp:
            return shelf.items.map { item in
                ShelfCard(title: item.seriesName ?? item.name, subtitle: ShelfCard.episodeLine(item),
                          imageURL: item.landscapeImageURL(maxWidth: px), progress: nil)
            }
        case .latest:
            return shelf.items.map {
                ShelfCard.forItem($0, style: shelf.style, px: px, namesEpisode: false, showsProgress: false)
            }
        }
    }

    // "42 min left" / "1 h 12 min left"
    private static func timeLeft(_ item: MediaItem) -> String? {
        guard let duration = item.durationSeconds,
              let position = item.playState?.positionSeconds, position > 0, duration > position else { return nil }
        let minutes = Int((duration - position) / 60 + 0.5)
        guard minutes > 0 else { return nil }
        return minutes < 60 ? "\(minutes) min left" : "\(minutes / 60) h \(minutes % 60) min left"
    }

    // MARK: - Table

    override func numberOfSections(in tableView: UITableView) -> Int { return 1 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return rows.count
    }

    override func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        return rowHeight(rows[indexPath.row])
    }

    private func rowHeight(_ row: Row) -> CGFloat {
        return ShelfCell.height(style: shelves[row.shelf].style,
                                hasSubtitles: row.cards.contains { $0.subtitle != nil })
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "Shelf") as? ShelfCell
            ?? ShelfCell(style: .default, reuseIdentifier: "Shelf")
        configure(cell, row: indexPath.row)
        return cell
    }

    private func configure(_ cell: ShelfCell, row r: Int) {
        let row = rows[r]
        let shelf = shelves[row.shelf]
        let id = shelf.id
        // Looked up by id when tapped, not by index: the rows may have been rebuilt since.
        cell.onSelect = { [weak self] i in self?.open(shelfId: id, index: i) }
        cell.onSeeAll = { [weak self] in self?.seeAll(shelfId: id) }
        cell.onScroll = { [weak self] offset in self?.offsets[id] = offset }
        cell.configure(id: id, title: shelf.title, style: shelf.style, cards: row.cards,
                       showsSeeAll: HomeVC.hasSeeAll(shelf), offset: offsets[id] ?? .zero)
    }

    // MARK: - Navigation

    private static func hasSeeAll(_ shelf: Shelf) -> Bool {
        switch shelf.kind {
        case .libraries, .latest: return true
        case .resume, .nextUp:    return false
        }
    }

    private func open(shelfId: String, index: Int) {
        guard let shelf = shelves.first(where: { $0.id == shelfId }) else { return }
        switch shelf.kind {
        case .libraries:
            guard index < shelf.libraries.count else { return }
            navigationController?.pushViewController(ItemListVC(library: shelf.libraries[index]), animated: true)
        case .resume, .nextUp, .latest:
            ItemRouter.open(shelf.items, at: index, from: navigationController)
        }
    }

    private func seeAll(shelfId: String) {
        guard let shelf = shelves.first(where: { $0.id == shelfId }) else { return }
        switch shelf.kind {
        case .libraries:
            navigationController?.pushViewController(LibraryListVC(), animated: true)
        case .latest(let lib):
            // Newest first, as the row was — without overwriting the sort saved for the library.
            navigationController?.pushViewController(ItemListVC(library: lib, sortByDateAdded: true), animated: true)
        case .resume, .nextUp:
            break
        }
    }

    // The menu drops down from its button, over the page; Log out still asks first.
    @objc private func menuTapped() {
        guard let nav = navigationController, menu == nil else { return }
        let m = DropdownMenu(items: [
            DropdownMenu.Item(title: "Downloads", image: UIImage(named: "downloads")) { [weak self] in
                self?.showDownloads()
            },
            DropdownMenu.Item(title: "Log Out", image: UIImage(named: "logout")) { [weak self] in
                self?.confirmLogout()
            }
        ])
        menu = m
        m.show(in: nav)
    }

    // The library list Home already has decides which kinds of result Search asks for
    // (no music library, no music search); empty while Home is still loading, and then
    // Search asks for every kind.
    @objc private func searchTapped() {
        let libraries = shelves.first(where: { $0.id == "libraries" })?.libraries ?? []
        navigationController?.pushViewController(SearchVC(libraries: libraries), animated: true)
    }

    private func showDownloads() {
        navigationController?.pushViewController(DownloadsVC(), animated: true)
    }

    // Asks first: logging out forgets the server address too, not just the session.
    private func confirmLogout() {
        let message = "You'll need the server address and your password to sign back in."
#if IOS6_TARGET
        let sheet = UIActionSheet(title: "Log out? " + message, delegate: self,
                                  cancelButtonTitle: "Cancel", destructiveButtonTitle: "Log Out")
        activeActionSheet = sheet
        sheet.show(in: view)
#else
        let alert = UIAlertController(title: "Log Out", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Log Out", style: .destructive) { [weak self] _ in
            self?.logout()
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
#endif
    }

    private func logout() {
        JellyfinAPI.logout()
        JellyfinServer.clear()
        navigationController?.setViewControllers([ServerSetupVC()], animated: true)
    }
}

// MARK: - UIActionSheetDelegate (iOS 6/7 only)

#if IOS6_TARGET
extension HomeVC: UIActionSheetDelegate {
    func actionSheet(_ actionSheet: UIActionSheet, clickedButtonAt buttonIndex: Int) {
        defer { activeActionSheet = nil }
        guard buttonIndex == actionSheet.destructiveButtonIndex else { return }
        logout()
    }
}
#endif
