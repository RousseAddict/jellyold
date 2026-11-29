import UIKit

// MARK: - SearchResultsVC
//
// Search's "See all": every result of one row (Movies, Episodes, ...) as a library grid
// (CardGrid + ShelfCardCell). It opens on the cards the row already had, then loads the
// rest a page at a time as the end of the grid comes near. A failed page turns the footer
// into a tap-to-retry, and pages load by themselves again once a retry has worked.
// oldpipe's search paging, in a collection view.

final class SearchResultsVC: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {

    private static let pageSize = 60
    private let bgColor = UIColor(red: 0.10, green: 0.10, blue: 0.14, alpha: 1.0)

    private let query: String
    private let types: String
    private let grid: CardGrid
    private var items: [MediaItem]
    private var cards: [ShelfCard]
    private var seen: Set<String>       // ids listed so far: a later page can repeat one
    private var total: Int
    private var nextIndex: Int          // the server's StartIndex for the next page
    private var exhausted = false       // a page came back empty: the server has no more
    private var loading = false
    private var failed = false
    private var hasSubtitles: Bool

    private var collectionView: UICollectionView!
    private var laidOutWidth: CGFloat = 0
    private weak var footer: LoadMoreFooterView?

    private var hasMore: Bool { !exhausted && items.count < total }

    init(query: String, title: String, types: String, style: ShelfStyle, items: [MediaItem], total: Int) {
        self.query = query
        self.types = types
        grid = CardGrid(style: style)
        self.items = items
        cards = SearchResultsVC.cards(items, grid: grid)
        seen = Set(items.map { $0.id })
        self.total = total
        nextIndex = items.count
        hasSubtitles = cards.contains { $0.subtitle != nil }
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    private static func cards(_ items: [MediaItem], grid: CardGrid) -> [ShelfCard] {
        return items.map {
            ShelfCard.forItem($0, style: grid.style, px: grid.imagePixelWidth, namesEpisode: true, showsProgress: true)
        }
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = bgColor
        let layout = UICollectionViewFlowLayout()
        grid.apply(to: layout)
        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = bgColor
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(ShelfCardCell.self, forCellWithReuseIdentifier: "Card")
        collectionView.register(LoadMoreFooterView.self,
                                forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter,
                                withReuseIdentifier: "More")
        // Room for MiniPlayerBar, which floats over the nav controller's view.
        collectionView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: MiniPlayerBar.barHeight, right: 0)
        collectionView.scrollIndicatorInsets = collectionView.contentInset
        view.addSubview(collectionView)
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        grid.relayout(collectionView, width: view.bounds.width, lastWidth: &laidOutWidth)
    }

    // The row's cards may not fill an iPad: carry on loading straight away then.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        loadMoreIfNearEnd()
    }

    // MARK: - Paging

    // Asks for the next page once the end of the grid is within about two rows of the
    // screen, so it has usually arrived by the time the last card is reached.
    private func loadMoreIfNearEnd() {
        guard hasMore, !loading, !failed, collectionView != nil else { return }
        let cardH = grid.cardSize(in: collectionView.bounds.width, hasSubtitle: hasSubtitles).height
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height
            - collectionView.contentInset.bottom
        guard visibleBottom >= collectionView.contentSize.height - cardH * 2 else { return }
        loadMore()
    }

    private func loadMore() {
        guard hasMore, !loading else { return }
        loading = true
        failed = false
        footer?.button.showFailed(false)
        JellyfinAPI.search(query, types: types, startIndex: nextIndex,
                           limit: SearchResultsVC.pageSize) { [weak self] page, total, error in
            guard let self = self else { return }
            self.loading = false
            guard let page = page else {
                // nextIndex is kept: it is the page that still has to be asked for.
                DebugLog.shared.log("Search", "see-all page at \(self.nextIndex) failed: \(error ?? "no reason")")
                self.failed = true
                self.footer?.button.showFailed(true)
                return
            }
            self.nextIndex += page.count
            self.total = total
            if page.isEmpty { self.exhausted = true }
            var added: [MediaItem] = []
            for item in page where !self.seen.contains(item.id) {
                self.seen.insert(item.id)
                added.append(item)
            }
            self.items += added
            self.cards += SearchResultsVC.cards(added, grid: self.grid)
            if !self.hasSubtitles { self.hasSubtitles = self.cards.contains { $0.subtitle != nil } }
            self.collectionView.reloadData()
            // Measured with the new cards in, not the old content size, then: still at the
            // end (a short page, a tall iPad screen)? Carry on.
            self.collectionView.layoutIfNeeded()
            self.loadMoreIfNearEnd()
        }
    }

    @objc private func retryTapped() {
        guard failed else { return }
        loadMore()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === collectionView else { return }
        loadMoreIfNearEnd()
    }

    // MARK: - Data source

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return cards.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "Card", for: indexPath) as! ShelfCardCell
        cell.configure(cards[indexPath.item], imageHeight: grid.imageHeight(in: collectionView.bounds.width))
        return cell
    }

    // The footer is there only while more results exist: "Loading more…", or the retry.
    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String,
                        at indexPath: IndexPath) -> UICollectionReusableView {
        let v = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "More",
                                                                for: indexPath) as! LoadMoreFooterView
        v.button.removeTarget(nil, action: nil, for: .allEvents)
        v.button.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)
        v.button.showFailed(failed)
        footer = v
        return v
    }

    // MARK: - Layout

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        return grid.cardSize(in: collectionView.bounds.width, hasSubtitle: hasSubtitles)
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                        referenceSizeForFooterInSection section: Int) -> CGSize {
        return hasMore ? CGSize(width: collectionView.bounds.width, height: 56) : .zero
    }

    // MARK: - Selection

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        ItemRouter.open(items, at: indexPath.item, from: navigationController)
    }
}
