//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumShared
import UIKit

enum PageLocation: Equatable {
    case start
    case end
    case locator(Locator)

    init(_ locator: Locator?) {
        self = locator.map { .locator($0) }
            ?? .start
    }

    var isStart: Bool {
        switch self {
        case .start:
            return true
        case let .locator(locator) where locator.locations.progression ?? 0 == 0:
            return true
        default:
            return false
        }
    }
}

protocol PageView {
    /// Moves the page to the given internal location.
    func go(to location: PageLocation, animated: Bool) async

    /// Waits for the page to be loaded and drawn where it is now, but no longer
    /// than `timeout`.
    func drawn(timeout: TimeInterval) async
}

protocol PaginationViewDelegate: AnyObject {
    /// Creates the page view for the page at given index.
    func paginationView(_ paginationView: PaginationView, pageViewAtIndex index: Int) -> (UIView & PageView)?

    /// Called when the page views were updated.
    func paginationViewDidUpdateViews(_ paginationView: PaginationView)

    /// Returns the number of positions (as in `Publication.positionList`) in the page view at given index.
    func paginationView(_ paginationView: PaginationView, positionCountAtIndex index: Int) -> Int
}

final class PaginationView: UIView, Loggable {
    weak var delegate: PaginationViewDelegate?

    /// Total number of page views to be paginated.
    private(set) var pageCount: Int = 0

    /// Index of the page currently being displayed.
    private(set) var currentIndex: Int = 0

    /// Direction for the reading progression.
    private(set) var readingProgression: ReadingProgression = .ltr

    /// Pre-loaded page views, indexed by their position.
    private(set) var loadedViews: [Int: UIView & PageView] = [:]

    /// Number of positions (as in `Publication.positionList`) to preload before and after the
    /// current page.
    private var preloadPreviousPositionCount = 0
    private var preloadNextPositionCount = 0

    /// Maximum number of page views to preload before and after the current page, however few
    /// positions they have. Each one is a web process, and loading a page takes less time than
    /// turning a few of them.
    private let maxPreloadedPreviousViewCount = 2
    private let maxPreloadedNextViewCount = 3

    /// Number of times the page views were lost since the current page was reached.
    private var lostViewCounts: [Int: Int] = [:]

    /// Queue of page index to be loaded next.
    private var loadingIndexQueue: [(index: Int, location: PageLocation)] = []

    /// Returns whether the page views are loaded.
    var isEmpty: Bool {
        loadedViews.isEmpty
    }

    /// Return the currently presented page view from the Views array.
    var currentView: (UIView & PageView)? {
        loadedViews[currentIndex]
    }

    /// Loaded page views in reading order.
    private var orderedViews: [UIView & PageView] {
        var orderedViews = loadedViews
            .sorted { $0.key < $1.key }
            .map(\.value)

        if readingProgression == .rtl {
            orderedViews.reverse()
        }

        return orderedViews
    }

    private let scrollView = UIScrollView()

    /// Set while a transition animation is in progress to prevent
    /// `layoutSubviews` from resetting `contentOffset` and interrupting the
    /// animation.
    private var isAnimatingContentOffset: Bool {
        slideSnapshot != nil
    }

    /// What the view showed before the slide in progress, if any.
    private var slideSnapshot: UIView?

    /// Allows the scroll view to scroll.
    var isScrollEnabled: Bool {
        didSet { scrollView.isScrollEnabled = isScrollEnabled }
    }

    init(
        frame: CGRect,
        isScrollEnabled: Bool
    ) {
        self.isScrollEnabled = isScrollEnabled

        super.init(frame: frame)

        scrollView.delegate = self
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.flexibleHeight, .flexibleWidth]
        scrollView.isPagingEnabled = true
        scrollView.bounces = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.isScrollEnabled = isScrollEnabled
        scrollView.hideEdgeEffects()
        addSubview(scrollView)

        // Adds an empty view before the scroll view to have a consistent behavior on all iOS
        // versions, regarding to the content inset adjustements. Even if
        // `automaticallyAdjustsScrollViewInsets` is not set to false on the navigator's parent
        // view controller, the scroll view insets won't be adjusted if the scroll view is not the
        // first child in the subviews hierarchy.
        insertSubview(UIView(frame: .zero), at: 0)
        // Prevents the content from jumping down when the status bar is toggled
        scrollView.contentInsetAdjustmentBehavior = .never
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        guard !loadedViews.isEmpty else {
            scrollView.contentSize = bounds.size
            return
        }

        let size = scrollView.bounds.size
        scrollView.contentSize = CGSize(width: size.width * CGFloat(pageCount), height: size.height)

        for (index, view) in loadedViews {
            view.frame = CGRect(origin: CGPoint(x: xOffsetForIndex(index), y: 0), size: size)
        }

        if !isAnimatingContentOffset {
            scrollView.contentOffset.x = xOffsetForIndex(currentIndex)
        }
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)

        if newSuperview == nil {
            // Remove all spread views to break retain cycles
            removeAllViews()
        }
    }

    func removeAllViews() {
        loadPagesTask.cancel()
        loadingIndexQueue.removeAll()

        for (_, view) in loadedViews {
            view.removeFromSuperview()
        }
        loadedViews.removeAll()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()

        if window == nil {
            loadPagesTask.cancel()
        } else {
            loadPages()
        }
    }

    /// Returns the x offset to the page view with given index in the scroll view.
    private func xOffsetForIndex(_ index: Int) -> CGFloat {
        (readingProgression == .rtl)
            ? scrollView.contentSize.width - (CGFloat(index + 1) * scrollView.bounds.width)
            : scrollView.bounds.width * CGFloat(index)
    }

    /// Reloads the pagination with the given total number of pages and current index.
    ///
    /// - Parameters:
    ///   - index: Index of the page to be displayed after reloading the pagination.
    ///   - location: Location to be displayed in the page.
    ///   - pageCount: Total number of pages in the pagination view.
    ///   - readingProgression: Direction of reading progression.
    func reloadAtIndex(_ index: Int, location: PageLocation, pageCount: Int, readingProgression: ReadingProgression) {
        precondition(pageCount >= 1)
        precondition(0 ..< pageCount ~= index)

        self.pageCount = pageCount
        self.readingProgression = readingProgression

        removeAllViews()

        setCurrentIndex(index, location: location)
    }

    /// Updates the current and pre-loaded views.
    private func setCurrentIndex(_ index: Int, location: PageLocation? = nil) {
        guard isEmpty || index != currentIndex else {
            return
        }

        // If no explicit location is given, we'll load either the beginning or the end of the
        // resource depending on the last index. This allows to navigate backward across resources,
        // starting from the end of each previous resource.
        let movingBackward = (currentIndex - 1 == index)
        let location = location ?? (movingBackward ? .end : .start)

        currentIndex = index
        lostViewCounts.removeAll()

        // The current view is loaded before its neighbors. What was left to load around the previous
        // page is scheduled again if it is still needed.
        loadingIndexQueue.removeAll()
        scheduleLoadPage(at: index, location: location)
        let neighbors = scheduleLoadNeighbors()

        // Flushes the views that are not needed anymore, whose web views will show the next ones.
        for (i, view) in loadedViews where i != index && !neighbors.contains(i) {
            view.removeFromSuperview()
            loadedViews.removeValue(forKey: i)
        }

        // The current view is there as soon as its index is.
        loadView(at: index)
        loadPages()
    }

    /// Preloads the views around the current one, up to the given number of positions (as in
    /// `Publication.positionList`) before and after it.
    func preload(previousPositionCount: Int, nextPositionCount: Int) {
        preloadPreviousPositionCount = previousPositionCount
        preloadNextPositionCount = nextPositionCount
        loadMissingViews()
    }

    /// Loads the views that should be around the current one, but are not.
    func loadMissingViews() {
        guard !isEmpty else {
            return
        }
        scheduleLoadNeighbors { [self] index in
            // Don't insist when a page keeps losing its view.
            loadedViews[index] == nil && lostViewCounts[index, default: 0] < 2
        }
        loadPages()
    }

    /// Removes a view which doesn't work anymore.
    func removeLostView(_ view: UIView) {
        guard let index = loadedViews.first(where: { $0.value === view })?.key else {
            return
        }
        lostViewCounts[index, default: 0] += 1
        loadedViews.removeValue(forKey: index)
        view.removeFromSuperview()
    }

    private func loadPages() {
        loadPagesTask.replace { @MainActor in
            if loadingIndexQueue.first?.index == currentIndex {
                await loadNextPage()
                guard !Task.isCancelled else {
                    return
                }
                // The location doesn't depend on the pages around this one.
                delegate?.paginationViewDidUpdateViews(self)
            }

            // Making the web views of the neighbors holds up the main thread, which the page being
            // waited for needs to come into view.
            if !loadingIndexQueue.isEmpty {
                await currentView?.drawn(timeout: 1)
            }
            while !Task.isCancelled, !loadingIndexQueue.isEmpty {
                await loadNextPage()
            }
            guard !Task.isCancelled else {
                return
            }
            delegate?.paginationViewDidUpdateViews(self)
        }
    }

    private var loadPagesTask: Task<Void, Never>?

    private func loadNextPage() async {
        guard let (index, location) = loadingIndexQueue.first else {
            return
        }

        await loadView(at: index)?.go(to: location, animated: false)

        // Otherwise the queue belongs to the task that replaced this one.
        if !Task.isCancelled {
            loadingIndexQueue.removeFirst()
        }
    }

    @discardableResult
    private func loadView(at index: Int) -> (UIView & PageView)? {
        if
            loadedViews[index] == nil,
            let view = delegate?.paginationView(self, pageViewAtIndex: index)
        {
            loadedViews[index] = view
            scrollView.addSubview(view)
            setNeedsLayout()
        }

        return loadedViews[index]
    }

    /// Queue the views around the current one, the closest first.
    ///
    /// - Parameter isIncluded: Whether to load the view at the given index.
    /// - Returns: The indices of all the views that should be around the current one.
    @discardableResult
    private func scheduleLoadNeighbors(where isIncluded: (Int) -> Bool = { _ in true }) -> [Int] {
        let nextIndices = preloadedIndices(.forward, positionCount: preloadNextPositionCount, maxViewCount: maxPreloadedNextViewCount)
        let previousIndices = preloadedIndices(.backward, positionCount: preloadPreviousPositionCount, maxViewCount: maxPreloadedPreviousViewCount)

        for distance in 0 ..< max(nextIndices.count, previousIndices.count) {
            if let index = nextIndices.getOrNil(distance), isIncluded(index) {
                scheduleLoadPage(at: index, location: .start)
            }
            if let index = previousIndices.getOrNil(distance), isIncluded(index) {
                scheduleLoadPage(at: index, location: .end)
            }
        }
        return nextIndices + previousIndices
    }

    /// Returns the indices to preload in the given `direction` from the current one, until reaching
    /// `positionCount` positions or `maxViewCount` views.
    private func preloadedIndices(_ direction: PageIndexDirection, positionCount: Int, maxViewCount: Int) -> [Int] {
        var indices: [Int] = []
        var positionCount = positionCount
        var index = currentIndex + direction.rawValue

        while positionCount > 0, indices.count < maxViewCount, 0 ..< pageCount ~= index {
            indices.append(index)
            positionCount -= delegate?.paginationView(self, positionCountAtIndex: index) ?? 0
            index += direction.rawValue
        }
        return indices
    }

    /// Queue a page to be loaded at the given index, if it's not already loaded.
    private func scheduleLoadPage(at index: Int, location: PageLocation) {
        loadingIndexQueue.removeAll { $0.index == index }
        loadingIndexQueue.append((index: index, location: location))
    }

    private enum PageIndexDirection: Int {
        case forward = 1
        case backward = -1
    }

    // MARK: - Navigation

    /// Go to the page view with given index.
    ///
    /// - Parameters:
    ///   - index: The index to move to.
    ///   - location: The location to move the future current page view to.
    /// - Returns: Whether the move is possible.
    func goToIndex(_ index: Int, location: PageLocation, options: NavigatorGoOptions) async -> Bool {
        guard 0 ..< pageCount ~= index else {
            return false
        }

        let shouldAnimate = options.animated && !UIAccessibility.isReduceMotionEnabled

        if currentIndex == index {
            await currentView?.go(to: location, animated: shouldAnimate)
        } else if abs(currentIndex - index) == 1 {
            await slideToView(at: index, location: location, animated: shouldAnimate)
        } else {
            await jumpToView(at: index, location: location, animated: shouldAnimate)
        }
        return true
    }

    private func slideToView(at index: Int, location: PageLocation, animated: Bool) async {
        let fromOffset = scrollView.contentOffset
        let targetOffset = CGPoint(x: xOffsetForIndex(index), y: fromOffset.y)
        let translationX = fromOffset.x - targetOffset.x

        // We use a snapshot of the current view for two reasons:
        //
        // 1. The current view might get flushed when calling
        //    `setCurrentIndex()`, but we want to keep it on the screen during
        //    the animation.
        // 2. A workaround for visual glitches, see https://github.com/readium/swift-toolkit/issues/737#issuecomment-4090386881
        let snapshot = addSnapshot() ?? UIView()
        interruptSlide()
        slideSnapshot = snapshot
        scrollView.isScrollEnabled = false

        defer {
            snapshot.removeFromSuperview()
            if slideSnapshot === snapshot {
                slideSnapshot = nil
                scrollView.isScrollEnabled = isScrollEnabled
            }
        }

        setCurrentIndex(index, location: location)

        scrollView.contentOffset = fromOffset

        if animated {
            await animate(duration: 0.3) {
                snapshot.transform = CGAffineTransform(translationX: translationX, y: 0)
                self.scrollView.contentOffset = targetOffset
            }
        } else {
            scrollView.contentOffset = targetOffset

            // Web views only draw what is in view of the scroll view around them, so there is
            // nothing under the snapshot at first.
            // See https://github.com/readium/swift-toolkit/issues/737#issuecomment-4090386881
            await currentView?.drawn(timeout: snapshotTimeout)
        }
    }

    /// Ends the slide in progress, if any. The next move starts from a snapshot of it.
    private func interruptSlide() {
        guard let slideSnapshot else {
            return
        }
        slideSnapshot.removeFromSuperview()
        scrollView.layer.removeAllAnimations()
        self.slideSnapshot = nil
    }

    /// Goes straight to a distant view, which most likely needs to be loaded.
    private func jumpToView(at index: Int, location: PageLocation, animated: Bool) async {
        // The page we leave stays on the screen until the next one is ready, instead of going
        // through a blank page.
        let snapshot = addSnapshot()
        interruptSlide()

        scrollView.isScrollEnabled = isScrollEnabled
        setCurrentIndex(index, location: location)
        scrollView.contentOffset.x = xOffsetForIndex(index)

        await currentView?.drawn(timeout: snapshotTimeout)

        await animate(duration: animated ? 0.2 : 0) {
            snapshot?.alpha = 0
        }
        snapshot?.removeFromSuperview()
    }

    /// How long to keep showing the previous page when the next one is slow to load. After that, a
    /// blank page tells that the request was heard.
    private let snapshotTimeout: TimeInterval = 0.5

    /// Covers the page views with a picture of what they show now.
    private func addSnapshot() -> UIView? {
        guard let snapshot = snapshotView(afterScreenUpdates: false) else {
            log(.warning, "Could not take a snapshot before moving to another view; the page transition may flash")
            return nil
        }
        snapshot.frame = bounds
        addSubview(snapshot)
        return snapshot
    }

    private func animate(duration: TimeInterval, animations: @escaping () -> Void) async {
        if duration > 0 {
            await withCheckedContinuation { continuation in
                UIView.animate(
                    withDuration: duration,
                    animations: animations,
                    completion: { _ in
                        continuation.resume()
                    }
                )
            }
        } else {
            animations()
        }
    }
}

extension PaginationView: UIScrollViewDelegate {
    // We disable the scroll once the user releases the drag to prevent scrolling through more than 1 resource at a
    // time. Otherwise, because the pagination view's scroll view would have the focus during the scroll gesture, the
    // scrollable content of the resources would be skipped.
    // Note: using this approach might provide a better experience:
    // https://oleb.net/blog/2014/05/scrollviews-inside-scrollviews/

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        scrollView.isScrollEnabled = false
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        scrollView.isScrollEnabled = isScrollEnabled
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            scrollView.isScrollEnabled = isScrollEnabled
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        // A programmatic slide animation sets isScrollEnabled = false and drives the
        // content offset directly. If a delegate callback fires during or just after
        // that window it could call setCurrentIndex with a stale offset, so we bail out.
        guard !isAnimatingContentOffset else { return }

        scrollView.isScrollEnabled = isScrollEnabled

        let currentOffset = (readingProgression == .rtl)
            ? scrollView.contentSize.width - (scrollView.contentOffset.x + scrollView.frame.width)
            : scrollView.contentOffset.x

        let newIndex = Int(round(currentOffset / scrollView.frame.width))
        setCurrentIndex(newIndex)
    }
}
