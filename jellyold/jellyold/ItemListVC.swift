import UIKit

// MARK: - Sort option

private struct SortOption {
    let title: String
    let sortBy: String
    let sortOrder: String
}

private let sortOptions: [SortOption] = [
    SortOption(title: "Date Added", sortBy: "DateCreated",     sortOrder: "Descending"),
    SortOption(title: "Name",       sortBy: "SortName",        sortOrder: "Ascending"),
    SortOption(title: "Year",       sortBy: "ProductionYear",  sortOrder: "Descending"),
]

#if IOS6_TARGET
private enum SheetKind { case sort, audio }
#endif

// MARK: - ItemListVC

class ItemListVC: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {

    private let library: Library
    private var collectionView: UICollectionView!
    private var spinner: UIActivityIndicatorView!
    private var emptyView: EmptyStateView!
    private lazy var failedView = EmptyStateView.loadFailed { [weak self] in self?.fetchItems() }
    private var items: [MediaItem] = []
    private let bgColor = UIColor(red: 0.10, green: 0.10, blue: 0.14, alpha: 1.0)
    private var grid: CardGrid
    private var laidOutWidth: CGFloat = 0
    // Room for the year under every card once any card has one, so the rows line up.
    private var hasYears = false

    private var currentSortIndex: Int = 0

    // Paging (see Fetch).
    private static let pageSize = 100
    private var total = 0                 // how many the server says there are
    private var nextIndex = 0             // the server's StartIndex for the next page
    private var exhausted = false         // a page came back empty: there's no more
    private var loadingMore = false
    private var moreFailed = false
    private var seen = Set<String>()      // ids listed so far
    private var loadGen = 0               // bumped by every first page (load, re-sort, retry)
    private weak var footer: LoadMoreFooterView?
    private var hasMore: Bool { !exhausted && nextIndex < total }
    private var sortKey: String { "sortIndex_\(library.collectionType.isEmpty ? "default" : library.collectionType)" }

#if IOS6_TARGET
    // UIActionSheet has one delegate callback for every sheet this screen shows,
    // so remember which one is up before decoding its button index.
    private var pendingSheetKind: SheetKind = .sort
    private var pendingAudioIndex: Int = -1
    private var activeActionSheet: UIActionSheet?
#endif

    private var useListDisplay: Bool {
        switch library.collectionType {
        case "musicAlbum", "playlistContent": return true
        default: return false
        }
    }

    private var isSortable: Bool {
        switch library.collectionType {
        case "movies", "tvshows", "music", "homevideos", "photos", "folder", "": return true
        default: return false
        }
    }

    // Home's "Recently added — See all" opens newest first. It isn't saved: the sort
    // remembered for this library (sortKey) only changes when the Sort button is used.
    private let sortByDateAdded: Bool

    init(library: Library, sortByDateAdded: Bool = false) {
        self.library = library
        self.sortByDateAdded = sortByDateAdded
        self.grid = CardGrid(style: ItemListVC.cardStyle(for: library.collectionType, items: []))
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    // Picture shape, as on Home: square for music, playlists, photos and home videos,
    // 2:3 posters otherwise. A drilled-into folder can be either (a show's unparsed
    // subfolder, or a photo album), so once loaded its pictures' own shapes decide.
    private static func cardStyle(for collectionType: String, items: [MediaItem]) -> ShelfStyle {
        switch collectionType {
        case "music", "musicArtist", "playlists", "homevideos", "photos":
            return .square
        case "folder":
            let aspects = items.compactMap { $0.images.primaryAspect }
            let tall = aspects.filter { $0 < 0.85 }.count
            return aspects.isEmpty || tall * 2 >= aspects.count ? .poster : .square
        default:
            return .poster
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = library.name
        view.backgroundColor = bgColor
        currentSortIndex = sortByDateAdded ? 0 : UserDefaults.standard.integer(forKey: sortKey)   // 0 = Date Added
        if currentSortIndex >= sortOptions.count { currentSortIndex = 0 }
        setupCollectionView()
        setupSpinner()
        setupEmptyViews()
        if isSortable {
            let sort = UIBarButtonItem(
                image: UIImage(named: "sort"), style: .plain, target: self, action: #selector(sortTapped)
            )
            sort.accessibilityLabel = "Sort"
            navigationItem.rightBarButtonItem = sort
        }
        fetchItems()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        grid.relayout(collectionView, width: view.bounds.width, lastWidth: &laidOutWidth)
    }

    private func setupCollectionView() {
        let layout = UICollectionViewFlowLayout()
        grid.apply(to: layout)
        // Track and playlist rows have no text under them to keep apart.
        if useListDisplay { layout.minimumLineSpacing = grid.gap }
        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = bgColor
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(ShelfCardCell.self, forCellWithReuseIdentifier: "Card")
        collectionView.register(EpisodeCell.self, forCellWithReuseIdentifier: "EpisodeCell")
        collectionView.register(LoadMoreFooterView.self,
                                forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter,
                                withReuseIdentifier: "More")
        // Room for MiniPlayerBar, which floats over the nav controller's view.
        collectionView.contentInset = UIEdgeInsets(top: 0, left: 0,
                                                  bottom: MiniPlayerBar.barHeight, right: 0)
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPressed))
        collectionView.addGestureRecognizer(longPress)
        view.addSubview(collectionView)
    }

    private func setupSpinner() {
        spinner = UIActivityIndicatorView(style: .whiteLarge)
        spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        spinner.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        spinner.hidesWhenStopped = true
        view.addSubview(spinner)
    }

    private func setupEmptyViews() {
        switch library.collectionType {
        case "playlistContent":
            emptyView = EmptyStateView(mark: .playlist, title: "This playlist is empty",
                                       body: "Anything added to it in Jellyfin will show up here.")
        case "playlists":
            emptyView = EmptyStateView(mark: .playlist, title: "No playlists",
                                       body: "Playlists made in Jellyfin will show up here.")
        case "folder":
            emptyView = EmptyStateView(mark: .folder, title: "This folder is empty",
                                       body: "Jellyfin hasn't found anything in it to play or show.")
        default:
            emptyView = EmptyStateView(mark: .folder, title: "Nothing here yet",
                                       body: "If you just added files, give Jellyfin's library scan a minute.")
        }
        for v in [emptyView!, failedView] {
            v.frame = CGRect(x: 0, y: 0, width: collectionView.bounds.width, height: collectionView.bounds.height)
            collectionView.addSubview(v)
        }
    }

    // MARK: - Sorting

    @objc private func sortTapped() {
#if IOS6_TARGET
        let sheet = UIActionSheet(
            title: "Sort by",
            delegate: self,
            cancelButtonTitle: "Cancel",
            destructiveButtonTitle: nil
        )
        // Cancel is at index 0; options are added starting at index 1
        for opt in sortOptions { sheet.addButton(withTitle: opt.title) }
        pendingSheetKind = .sort
        activeActionSheet = sheet
        sheet.show(in: view)
#else
        let alert = UIAlertController(title: "Sort by", message: nil, preferredStyle: .actionSheet)
        for (i, opt) in sortOptions.enumerated() {
            alert.addAction(UIAlertAction(title: opt.title, style: .default) { [weak self] _ in
                self?.applySortIndex(i)
            })
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        presentSheet(alert, from: .barButton(navigationItem.rightBarButtonItem))
#endif
    }

    func applySortIndex(_ index: Int) {
        currentSortIndex = index
        UserDefaults.standard.set(index, forKey: sortKey)
        fetchItems()
    }

    // MARK: - Fetch
    //
    // A page at a time: the first 100 cards, then the next 100 whenever the end of the grid
    // comes within a screen, so a big library shows its first screen sooner and has no
    // ceiling (it used to stop at 300). A failed first page gets the full-page retry screen;
    // a failed later page turns the footer into a tap-to-retry. A re-sort starts over from
    // the top, and pages still on their way for the old order are dropped (loadGen).

    private func fetchItems() {
        guard pageURL(start: 0) != nil else { return }
        loadGen += 1
        total = 0
        nextIndex = 0
        exhausted = false
        loadingMore = false
        moreFailed = false
        spinner.startAnimating()
        emptyView.isHidden = true
        failedView.isHidden = true
        requestPage(start: 0, gen: loadGen)
    }

    private func pageURL(start: Int) -> String? {
        guard let serverURL = JellyfinServer.serverURL,
              let userId = JellyfinServer.userId else { return nil }
        let page = "&StartIndex=\(start)&Limit=\(ItemListVC.pageSize)"

        // Playlist content uses a different API endpoint, in the playlist's own order
        if library.collectionType == "playlistContent" {
            return "\(serverURL)/Playlists/\(library.id)/Items?UserId=\(userId)&Fields=Overview,ProductionYear,IndexNumber,Artists,Album\(page)"
        }

        var typeFilter = ""
        var recursive = "false"

        switch library.collectionType {
        case "movies":
            typeFilter = "&IncludeItemTypes=Movie"; recursive = "true"
        case "tvshows":
            // No type filter: custom/unmapped content may not be type "Series".
            // Recursive=false shows the top-level items (Series, Folder, or Video)
            // whatever structure Jellyfin built from the files.
            typeFilter = ""; recursive = "false"
        case "music":
            typeFilter = ""
        case "musicArtist":
            typeFilter = "&IncludeItemTypes=MusicAlbum"
        case "musicAlbum":
            typeFilter = "&IncludeItemTypes=Audio"
        case "playlists":
            typeFilter = "&IncludeItemTypes=Playlist"
        case "homevideos", "photos":
            // A home videos & photos library holds Video/Photo/PhotoAlbum/Folder items —
            // never Movie or Series, so the default filter below returns nothing.
            // Recursive=false keeps subfolders browsable instead of flattening them.
            typeFilter = ""; recursive = "false"
        case "folder":
            // Generic folder drill-down (e.g. from a tvshows library subfolder)
            typeFilter = ""; recursive = "false"
        default:
            typeFilter = "&IncludeItemTypes=Movie,Series"; recursive = "true"
        }

        // Pages are cut from one sorted list, so items that tie (same year, same date) get the
        // name as a second key: the server then can't order them differently from one page to
        // the next, which would repeat some and skip others.
        let sort = sortOptions[currentSortIndex]
        var sortParams = ""
        if isSortable {
            sortParams = sort.sortBy == "SortName"
                ? "&SortBy=SortName&SortOrder=\(sort.sortOrder)"
                : "&SortBy=\(sort.sortBy),SortName&SortOrder=\(sort.sortOrder),Ascending"
        } else if library.collectionType == "musicAlbum" {
            sortParams = "&SortBy=IndexNumber&SortOrder=Ascending"
        } else if library.collectionType == "musicArtist" {
            sortParams = "&SortBy=ProductionYear,SortName&SortOrder=Descending,Ascending"
        }

        return "\(serverURL)/Users/\(userId)/Items?ParentId=\(library.id)&Recursive=\(recursive)\(typeFilter)\(sortParams)&Fields=Overview,ProductionYear,IndexNumber,Artists,Album,PrimaryImageAspectRatio\(page)"
    }

    private func requestPage(start: Int, gen: Int) {
        guard let url = pageURL(start: start) else { return }
        HTTPClient.get(url: url, headers: ["Authorization": JellyfinServer.authHeader()]) { [weak self] data, error in
            guard let self = self, gen == self.loadGen else { return }
            self.handlePage(data: data, error: error, start: start)
        }
    }

    private func handlePage(data: Data?, error: Error?, start: Int) {
        let first = start == 0
        if first { spinner.stopAnimating() } else { loadingMore = false }
        var rows: [[String: Any]]?
        var reportedTotal: Int?
        if error == nil, let data = data,
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            rows = json["Items"] as? [[String: Any]]
            // NSNumber path: a bare numeric `as? Int` silently fails on the 5.1.5 runtime.
            reportedTotal = (json["TotalRecordCount"] as? NSNumber)?.intValue
        }
        guard let page = rows else {
            let message = error?.localizedDescription ?? "The server's reply couldn't be read."
            if first {
                showFailed(message)
            } else {
                DebugLog.shared.log("Library", "\(library.name): page at \(start) failed: \(message)")
                moreFailed = true
                footer?.button.showFailed(true)
            }
            return
        }
        if first {
            items = []
            seen = []
        }
        nextIndex = start + page.count
        // Without a count, a full page means there may be more: the next one says.
        total = reportedTotal ?? (page.count < ItemListVC.pageSize ? nextIndex : nextIndex + 1)
        if page.isEmpty { exhausted = true }
        // A later page can repeat an item when the library changed in between.
        for row in page {
            guard let item = MediaItem(json: row), !seen.contains(item.id) else { continue }
            seen.insert(item.id)
            items.append(item)
        }
        if first {
            hasYears = items.contains { $0.year != nil }
            // Decided on the first page only: the cards don't change shape mid-scroll.
            let style = ItemListVC.cardStyle(for: library.collectionType, items: items)
            if style != grid.style { grid = CardGrid(style: style) }
            emptyView.isHidden = !items.isEmpty
        } else if !hasYears {
            hasYears = items.contains { $0.year != nil }
        }
        collectionView.reloadData()
        if first {
            collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.contentInset.top), animated: false)
        }
        // Measured with the new cards in: a short page or a tall iPad screen asks for the next.
        collectionView.layoutIfNeeded()
        loadMoreIfNearEnd()
    }

    // A failed re-sort clears the old page rather than leaving it under the error.
    private func showFailed(_ message: String) {
        items = []
        total = 0
        collectionView.reloadData()
        failedView.setText(title: "Couldn't load \(library.name)", body: message)
        failedView.isHidden = false
    }

    // MARK: - Paging

    // The next page is asked for once the end of the grid is within a screen: on an A5 it
    // takes a moment to arrive and parse, and it should be there before the last card is.
    private func loadMoreIfNearEnd() {
        guard hasMore, !loadingMore, !moreFailed, !items.isEmpty else { return }
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height
            - collectionView.contentInset.bottom
        guard visibleBottom >= collectionView.contentSize.height - collectionView.bounds.height else { return }
        loadMore()
    }

    private func loadMore() {
        guard hasMore, !loadingMore else { return }
        loadingMore = true
        moreFailed = false
        footer?.button.showFailed(false)
        requestPage(start: nextIndex, gen: loadGen)
    }

    @objc private func retryMoreTapped() {
        guard moreFailed else { return }
        loadMore()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === collectionView else { return }
        loadMoreIfNearEnd()
    }

    // MARK: - DataSource

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let item = items[indexPath.item]
        if useListDisplay {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "EpisodeCell", for: indexPath) as! EpisodeCell
            configureListCell(cell, item: item)
            return cell
        } else {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "Card", for: indexPath) as! ShelfCardCell
            let card = ShelfCard(title: item.name, subtitle: item.year.map { String($0) },
                                 imageURL: item.posterImageURL(maxWidth: grid.imagePixelWidth),
                                 progress: item.progressFraction)
            cell.configure(card, imageHeight: grid.imageHeight(in: collectionView.bounds.width))
            return cell
        }
    }

    private func configureListCell(_ cell: EpisodeCell, item: MediaItem) {
        switch library.collectionType {
        case "musicAlbum":
            cell.numberLabel.text = item.indexNumber.map { String(format: "%02d", $0) } ?? ""
        case "playlistContent":
            cell.numberLabel.text = item.type
        default:
            cell.numberLabel.text = ""
        }
        cell.titleLabel.text = item.name
        cell.overviewLabel.text = item.overview ?? item.year.map { String($0) } ?? ""
        let imageURL = JellyfinServer.serverURL.map { "\($0)/Items/\(item.id)/Images/Primary?width=320" }
        if let url = imageURL { cell.thumbView.load(url: url) }
    }

    // "Loading more…" or the retry, only while more pages remain.
    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String,
                        at indexPath: IndexPath) -> UICollectionReusableView {
        let v = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "More",
                                                                for: indexPath) as! LoadMoreFooterView
        v.button.removeTarget(nil, action: nil, for: .allEvents)
        v.button.addTarget(self, action: #selector(retryMoreTapped), for: .touchUpInside)
        v.button.showFailed(moreFailed)
        footer = v
        return v
    }

    // MARK: - Layout

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                        referenceSizeForFooterInSection section: Int) -> CGSize {
        return hasMore && !items.isEmpty ? CGSize(width: collectionView.bounds.width, height: 56) : .zero
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        if useListDisplay {
            return CGSize(width: grid.rowWidth(in: collectionView.bounds.width), height: 90)
        }
        return grid.cardSize(in: collectionView.bounds.width, hasSubtitle: hasYears)
    }

    // MARK: - Selection

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        ItemRouter.open(items, at: indexPath.item, from: navigationController)
    }

    // MARK: - Audio

    private func playAudio(at index: Int) {
        ItemRouter.playAudio(items, at: index, from: navigationController)
    }

    @objc private func longPressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began,
              let ip = collectionView.indexPathForItem(at: g.location(in: collectionView)),
              ip.item < items.count,
              items[ip.item].type == "Audio" else { return }
        showAudioSheet(at: ip.item, from: collectionView.cellForItem(at: ip))
    }

    // `cell`: what the menu points at on an iPad.
    private func showAudioSheet(at index: Int, from cell: UIView?) {
        let item = items[index]
#if IOS6_TARGET
        let sheet = UIActionSheet(title: item.name, delegate: self,
                                  cancelButtonTitle: "Cancel", destructiveButtonTitle: nil)
        // Cancel is at index 0; these are 1...4
        for title in ["Play", "Play Next", "Add to Queue", "Details"] {
            sheet.addButton(withTitle: title)
        }
        pendingSheetKind = .audio
        pendingAudioIndex = index
        activeActionSheet = sheet
        sheet.show(in: view)
#else
        let alert = UIAlertController(title: item.name, message: nil, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Play", style: .default) { [weak self] _ in
            self?.playAudio(at: index)
        })
        alert.addAction(UIAlertAction(title: "Play Next", style: .default) { _ in
            AudioQueue.shared.playNext(item)
        })
        alert.addAction(UIAlertAction(title: "Add to Queue", style: .default) { _ in
            AudioQueue.shared.addToEnd(item)
        })
        alert.addAction(UIAlertAction(title: "Details", style: .default) { [weak self] _ in
            self?.navigationController?.pushViewController(ItemDetailVC(item: item), animated: true)
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        presentSheet(alert, from: .view(cell))
#endif
    }
}

// MARK: - UIActionSheetDelegate (iOS 6/7 only)

#if IOS6_TARGET
extension ItemListVC: UIActionSheetDelegate {
    func actionSheet(_ actionSheet: UIActionSheet, clickedButtonAt buttonIndex: Int) {
        let kind = pendingSheetKind
        activeActionSheet = nil
        guard buttonIndex != actionSheet.cancelButtonIndex else { return }
        let optionIndex = buttonIndex - 1  // cancel occupies index 0
        guard optionIndex >= 0 else { return }
        switch kind {
        case .sort:
            guard optionIndex < sortOptions.count else { return }
            applySortIndex(optionIndex)
        case .audio:
            let index = pendingAudioIndex
            guard index >= 0, index < items.count else { return }
            let item = items[index]
            switch optionIndex {
            case 0: playAudio(at: index)
            case 1: AudioQueue.shared.playNext(item)
            case 2: AudioQueue.shared.addToEnd(item)
            case 3: navigationController?.pushViewController(ItemDetailVC(item: item), animated: true)
            default: break
            }
        }
    }
}
#endif
