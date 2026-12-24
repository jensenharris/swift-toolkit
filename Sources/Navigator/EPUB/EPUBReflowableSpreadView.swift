//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumInternal
import ReadiumShared
import UIKit
import WebKit

/// A view rendering a spread of resources with a reflowable layout.
final class EPUBReflowableSpreadView: EPUBSpreadView {
    private var topConstraint: NSLayoutConstraint!
    private var bottomConstraint: NSLayoutConstraint!

    private static let reflowableScript = loadScript(named: "readium-reflowable")

    required init(
        viewModel: EPUBNavigatorViewModel,
        spread: EPUBSpread,
        scripts: [WKUserScript],
        animatedLoad: Bool
    ) {
        super.init(
            viewModel: viewModel,
            spread: spread,
            scripts: [
                WKUserScript(source: Self.reflowableScript, injectionTime: .atDocumentStart, forMainFrameOnly: false),
            ],
            animatedLoad: animatedLoad
        )
    }

    override func clear() {
        super.clear()

        // Clean up go to continuations.
        for continuation in goToContinuations {
            continuation.resume()
        }
        goToContinuations.removeAll()

        endTurn()
        scrollWatch.cancel()
    }

    override func setupWebView() {
        super.setupWebView()

        scrollView.bounces = false
        // Since iOS 16, the default value of alwaysBounceX seems to be true
        // for web views.
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false

        scrollView.isPagingEnabled = !viewModel.scroll

        webView.translatesAutoresizingMaskIntoConstraints = false
        topConstraint = webView.topAnchor.constraint(equalTo: topAnchor)
        topConstraint.priority = .defaultHigh
        bottomConstraint = webView.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottomConstraint.priority = .defaultHigh
        NSLayoutConstraint.activate([
            topConstraint, bottomConstraint,
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    private var laidOutWidth: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()

        if laidOutWidth != bounds.width {
            laidOutWidth = bounds.width

            // The turn in progress leads to where its page was at the old size.
            // The web page knows about it, and will show it at the new one.
            if turnOffset != nil {
                scrollView.stopMoving()
                endTurn()
            }
            if isInPlace, !viewModel.scroll {
                watchScroll()
            }
        }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updateContentInset()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateContentInset()
    }

    override func loadSpread() {
        guard spread.readingOrderIndices.count == 1 else {
            log(.error, "Only one document at a time can be displayed in a reflowable spread")
            return
        }
        let url = viewModel.url(to: spread.first.link)
        webView.load(URLRequest(url: url.url))
    }

    override func applySettings() {
        super.applySettings()

        // Disables paginated mode if scroll is on.
        scrollView.isPagingEnabled = !viewModel.scroll

        updateContentInset()
    }

    private func updateContentInset() {
        let contentInset = delegate?.spreadViewContentInset(self) ?? .zero

        if viewModel.scroll {
            topConstraint.constant = 0
            bottomConstraint.constant = 0
            scrollView.contentInset = contentInset

        } else {
            topConstraint.constant = contentInset.top
            bottomConstraint.constant = -contentInset.bottom
            scrollView.contentInset = .zero
        }
    }

    override func convertPointToNavigatorSpace(_ point: CGPoint) -> CGPoint {
        var point = point
        if viewModel.scroll {
            if scrollView.contentOffset.x < 0 {
                point.x += abs(scrollView.contentOffset.x)
            }
            if scrollView.contentOffset.y < 0 {
                point.y += abs(scrollView.contentOffset.y)
            }
        }
        point.x += webView.frame.minX
        point.y += webView.frame.minY
        return point
    }

    override func convertRectToNavigatorSpace(_ rect: CGRect) -> CGRect {
        var rect = rect
        rect.origin = convertPointToNavigatorSpace(rect.origin)
        return rect
    }

    // MARK: - Location and progression

    override func progression(in index: ReadingOrder.Index) -> ClosedRange<Double> {
        guard
            spread.first.index == index,
            let progression = progression
        else {
            return 0 ... 0
        }
        return progression
    }

    override func spreadDidLoad() async {
        let link = spread.first.link
        let linkJSON = (try? link.jsonString()) ?? "undefined"
        let isRTL = await evaluateScript("""
        readium.link = \(linkJSON);
        (({ direction, writingMode }) => direction == "rtl" || writingMode == "vertical-rl")(getComputedStyle(document.documentElement));
        """)
        isRightToLeft = (try? isRTL.get()) as? Bool ?? false

        await runAsyncScript("await readium.layOut();")

        // The location may change on the way there.
        var location: PendingLocation
        repeat {
            location = pendingLocation
            await scroll(to: location.location, animated: location.animated)
            await runAsyncScript("await readium.drawn();")
        } while location != pendingLocation

        await updateProgression()
        firstProgression = progression
        isInPlace = true
        if !viewModel.scroll {
            watchScroll()
        }
        didCompleteGoTo()
    }

    // MARK: - Turning pages

    /// Whether the pages of the resource go from right to left.
    private var isRightToLeft = false

    /// Offset of the page being turned to, until it is reached. The next turn
    /// starts from there, so that quick turns add up.
    private(set) var turnOffset: CGFloat?

    private var turnContinuations: [CheckedContinuation<Void, Never>] = []

    override func go(to direction: EPUBSpreadView.Direction, options: NavigatorGoOptions) async -> Bool {
        guard !viewModel.scroll else {
            return await super.go(to: direction, options: options)
        }

        // There is no telling how many pages the resource has until it is laid
        // out.
        await spreadShown()

        guard isInPlace, let offset = pageOffset(toward: direction) else {
            return false
        }

        firstProgression = nil
        turnOffset = offset

        guard options.animated, !UIAccessibility.isReduceMotionEnabled else {
            // We use JavaScript instead of `UIScrollView.setContentOffset()` to
            // prevent glitches when turning pages without animation.
            // See https://github.com/readium/swift-toolkit/issues/737#issuecomment-4090386881
            let x = documentOffset(at: offset)
            await evaluateScript("readium.willTurnTo?.(\(x)); window.scrollTo({ left: \(x), behavior: 'instant' });")
            if turnOffset == offset {
                progressionDidSettle(at: offset)
                watchScroll()
            }
            return true
        }

        if abs(offset - scrollView.contentOffset.x) > 1 {
            // A smooth scroll in JavaScript ends up as this same animation, but
            // only after a round trip through the page and a frame drawn there.
            scrollView.setContentOffset(CGPoint(x: offset, y: scrollView.contentOffset.y), animated: true)
            willTurn(to: offset)
            watchScroll()
            await turnEnded()
        } else {
            // Back to a page the previous turn has not left yet.
            scrollView.stopMoving()
            scrollDidSettle()
        }

        return true
    }

    /// Waits for the page being turned to, if any, to be reached.
    func turnEnded() async {
        guard turnOffset != nil else {
            return
        }
        await withCheckedContinuation { continuation in
            turnContinuations.append(continuation)
        }
    }

    private func endTurn() {
        turnOffset = nil

        let continuations = turnContinuations
        turnContinuations.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    /// Tells the page where it is being turned to, for it to find the same
    /// place again if its size changes at any time from now.
    private func willTurn(to offset: CGFloat) {
        runScript("readium.willTurnTo?.(\(documentOffset(at: offset)));")
    }

    var maximumOffset: CGFloat {
        max(scrollView.contentSize.width - scrollView.bounds.width, 0)
    }

    /// Converts an offset of the scroll view to one of the document, which are
    /// negative when its pages go from right to left.
    func documentOffset(at offset: CGFloat) -> CGFloat {
        isRightToLeft ? offset - maximumOffset : offset
    }

    /// Offset of the next page in the given direction, or nil if the resource
    /// ends there.
    func pageOffset(toward direction: EPUBSpreadView.Direction) -> CGFloat? {
        let width = scrollView.bounds.width
        guard width > 0 else {
            return nil
        }
        let current = turnOffset ?? scrollView.contentOffset.x
        let page = (current / width).rounded() + (direction == .right ? 1 : -1)
        let offset = min(max(page * width, 0), maximumOffset)
        return abs(offset - current) > 1 ? offset : nil
    }

    // MARK: - Scrolling

    private var scrollWatch: Task<Void, Never>?

    /// Notices the end of a scroll UIKit doesn't report, such as one made by a
    /// script, or interrupted by a finger or a change of size.
    private func watchScroll() {
        guard scrollWatch == nil else {
            return
        }
        scrollWatch = Task { @MainActor [weak self] in
            var lastOffset: CGPoint?
            var waits = 0
            // On a busy device a page that was just loaded can be in its place long before the
            // scroll view is, which until then says it's at the start of the resource.
            while
                let self,
                scrollView.isMoving || scrollView.contentOffset != lastOffset || (isCatchingUp && waits < 20)
            {
                waits += 1
                lastOffset = scrollView.contentOffset
                try? await Task.sleep(seconds: 0.15)
                guard !Task.isCancelled else {
                    return
                }
            }
            self?.firstProgression = nil
            self?.scrollDidSettle()
            self?.settleOnPage()
        }
    }

    /// Goes back to the current page if the scroll view came to rest between
    /// two, which happens when its size changes.
    private func settleOnPage() {
        let offset = scrollView.contentOffset.x
        let width = scrollView.bounds.width
        guard width > 0, abs(offset - (offset / width).rounded() * width) > 1 else {
            return
        }
        runScript("readium.settleOnPage?.();")
    }

    /// Called when UIKit reports the end of a scroll.
    private func scrollDidEnd() {
        guard !viewModel.scroll, isInPlace else {
            return
        }
        let offset = scrollView.contentOffset.x
        let width = max(scrollView.bounds.width, 1)
        // A turn replacing another one also ends it, and a finger can stop a
        // swipe between two pages.
        let page = turnOffset ?? min((offset / width).rounded() * width, maximumOffset)
        guard abs(offset - page) <= 1 else {
            return
        }
        if turnOffset == nil {
            willTurn(to: offset)
        }
        scrollDidSettle()
    }

    private func scrollDidSettle() {
        scrollWatch.cancel()
        progressionDidSettle(at: scrollView.contentOffset.x)
        endTurn()
    }

    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        super.scrollViewDidScroll(scrollView)

        if viewModel.scroll {
            setNeedsNotifyPagesDidChange()
        } else if isInPlace {
            watchScroll()
            // A turn without animation is over as soon as it shows.
            if turnOffset != nil, !scrollView.isMoving {
                scrollDidEnd()
            }
        }
    }

    override func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        super.scrollViewWillBeginDragging(scrollView)
        firstProgression = nil
        endTurn()
    }

    @objc func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            scrollDidEnd()
        }
    }

    @objc func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scrollDidEnd()
    }

    override func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        super.scrollViewDidEndScrollingAnimation(scrollView)
        scrollDidEnd()
    }

    // MARK: - Moving to a location

    private struct PendingLocation: Equatable {
        var location: PageLocation
        var animated: Bool
    }

    /// Location to scroll to in the resource once the page is loaded.
    private var pendingLocation: PendingLocation = .init(location: .start, animated: false)

    /// Whether the page is loaded and showing its first location.
    private(set) var isInPlace = false

    override func go(to location: PageLocation, animated: Bool) async {
        guard isInPlace else {
            // Delays moving to the location until the document is loaded.
            pendingLocation = PendingLocation(location: location, animated: animated)

            await waitGoToCompletion()
            return
        }

        // Chapters next to the current one are sent to their edge each time it
        // changes, and are already there most of the time.
        if !viewModel.scroll, turnOffset == nil, isAtEdge(location), let edge = progression(at: scrollView.contentOffset.x) {
            previousProgression = nil
            progression = edge
            return
        }

        firstProgression = nil
        endTurn()
        await scroll(to: location, animated: animated)
        if !animated {
            await updateProgression()
        }
    }

    private func isAtEdge(_ location: PageLocation) -> Bool {
        let offset = isRightToLeft ? maximumOffset - scrollView.contentOffset.x : scrollView.contentOffset.x
        switch location {
        case .start:
            return abs(offset) <= 1
        case .end:
            return abs(maximumOffset - offset) <= 1
        case .locator:
            return false
        }
    }

    private func scroll(to location: PageLocation, animated: Bool) async {
        switch location {
        case let .locator(locator):
            await go(to: locator, animated: animated)
        case .start:
            await scroll(toProgression: 0, animated: animated)
        case .end:
            await scroll(toProgression: 1, animated: animated)
        }
    }

    private func waitGoToCompletion() async {
        await withCheckedContinuation { continuation in
            goToContinuations.append(continuation)
        }
    }

    private func didCompleteGoTo() {
        for cont in goToContinuations {
            cont.resume()
        }
        goToContinuations.removeAll()
    }

    private var goToContinuations: [CheckedContinuation<Void, Never>] = []

    @discardableResult
    private func go(to locator: Locator, animated: Bool) async -> Bool {
        if !["", "#"].contains(locator.href.string) {
            guard
                let index = viewModel.readingOrder.firstIndexWithHREF(locator.href),
                spread.contains(index: index)
            else {
                log(.warning, "The locator's href is not in the spread")
                return false
            }
        }

        if locator.text.highlight != nil {
            return await scroll(toLocator: locator, animated: animated)
            // TODO: find the first fragment matching a tag ID (need a regex)
        } else if let id = locator.locations.fragments.first, !id.isEmpty {
            return await scroll(toTagID: id, animated: animated)
        } else {
            let progression = locator.locations.progression ?? 0
            return await scroll(toProgression: progression, animated: animated)
        }
    }

    /// Scrolls at given progression (from 0.0 to 1.0)
    @discardableResult
    private func scroll(toProgression progression: Double, animated: Bool) async -> Bool {
        guard progression >= 0, progression <= 1 else {
            log(.warning, "Scrolling to invalid progression \(progression)")
            return false
        }

        // Note: The JS layer does not take into account the scroll view's content inset. So it can't be used to reliably scroll to the top or the bottom of the page in scroll mode.
        if viewModel.scroll, !viewModel.verticalText, [0, 1].contains(progression) {
            var contentOffset = scrollView.contentOffset
            contentOffset.y = (progression == 0)
                ? -scrollView.contentInset.top
                : (scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)
            scrollView.contentOffset = contentOffset
            return true
        } else {
            let dir = viewModel.readingProgression.rawValue
            await evaluateScript("readium.scrollToPosition(\'\(progression)\', \'\(dir)\', \(animated))")
            return true
        }
    }

    /// Scrolls at the tag with ID `tagID`.
    @discardableResult
    private func scroll(toTagID tagID: String, animated: Bool) async -> Bool {
        let result = await evaluateScript("readium.scrollToId(\'\(tagID)\', \(animated));")
        switch result {
        case let .success(value):
            return (value as? Bool) ?? false
        case let .failure(error):
            log(.error, error)
            return false
        }
    }

    /// Scrolls at the snippet matching the given text context.
    @discardableResult
    private func scroll(toLocator locator: Locator, animated: Bool) async -> Bool {
        guard let json = try? locator.jsonString() else {
            return false
        }
        let result = await evaluateScript("readium.scrollToLocator(\(json), \(animated));")
        switch result {
        case let .success(value):
            return (value as? Bool) ?? false
        case let .failure(error):
            log(.error, error)
            return false
        }
    }

    // MARK: - Progression

    /// Current progression range in the page.
    private var progression: ClosedRange<Double>?
    /// To check if a progression change was cancelled or not.
    private var previousProgression: ClosedRange<Double>?

    /// The progression range in the page at the given offset, or nil when the
    /// page isn't laid out for its size yet.
    func progression(at offset: CGFloat) -> ClosedRange<Double>? {
        let width = scrollView.bounds.width
        let total = scrollView.contentSize.width
        guard
            width > 0, total > 0,
            abs(total - (total / width).rounded() * width) < 1
        else {
            return nil
        }
        let first = max(isRightToLeft ? maximumOffset - offset : offset, 0)
        return min(first / total, 1) ... min((first + width) / total, 1)
    }

    /// What the web page says it shows once it's loaded, until the scroll view agrees. It hears
    /// of the size of the page, and of its place in it, a few frames later.
    private var firstProgression: ClosedRange<Double>?

    /// Whether the scroll view has caught up with a page that was just loaded.
    func scrollViewHasCaughtUp() -> Bool {
        guard let shown = progression(at: scrollView.contentOffset.x) else {
            return false
        }
        guard let first = firstProgression else {
            return true
        }
        let halfAPage = (first.upperBound - first.lowerBound) / 2
        guard
            abs(shown.lowerBound - first.lowerBound) <= halfAPage,
            abs(shown.upperBound - first.upperBound) <= halfAPage
        else {
            return false
        }
        firstProgression = nil
        return true
    }

    private var isCatchingUp: Bool {
        firstProgression != nil && !scrollViewHasCaughtUp()
    }

    private func progressionDidSettle(at offset: CGFloat) {
        guard !viewModel.scroll, isInPlace else {
            return
        }
        guard let newProgression = progression(at: offset) else {
            Task {
                await drawn(timeout: 1)
                await updateProgression()
                delegate?.spreadViewPagesDidChange(self)
            }
            return
        }

        // The page rounds its progression differently.
        let tolerance = 1 / scrollView.contentSize.width
        if
            let progression,
            abs(progression.lowerBound - newProgression.lowerBound) < tolerance,
            abs(progression.upperBound - newProgression.upperBound) < tolerance
        {
            return
        }

        previousProgression = nil
        progression = newProgression
        delegate?.spreadViewPagesDidChange(self)
    }

    /// Called by the javascript code when the resource scrolled in scroll mode,
    /// or was laid out differently.
    private func progressionDidChange(_ body: Any) {
        guard isInPlace else {
            return
        }
        guard viewModel.scroll || (!scrollView.isMoving && !isCatchingUp) else {
            // It will be worked out from the scroll view once it stops. A page that was just
            // loaded says for a moment that it's at the start, as the scroll view still is.
            watchScroll()
            return
        }
        guard let newProgression = progression(from: body) else {
            return
        }

        if previousProgression == nil {
            previousProgression = progression
        }
        progression = newProgression

        setNeedsNotifyPagesDidChange()
    }

    /// Asks the page for its progression, instead of waiting to hear about it.
    private func updateProgression() async {
        guard
            case let .success(body) = await evaluateScript("readium.currentProgressions()"),
            let newProgression = progression(from: body)
        else {
            return
        }
        previousProgression = nil
        progression = newProgression
    }

    private func progression(from body: Any) -> ClosedRange<Double>? {
        guard
            let body = body as? [String: Any],
            let first = body["first"] as? Double,
            let last = body["last"] as? Double,
            first <= last
        else {
            return nil
        }
        return min(max(first, 0.0), 1.0) ... min(max(last, 0.0), 1.0)
    }

    private func setNeedsNotifyPagesDidChange() {
        // Makes sure we always receive the "ending scroll" event.
        // ie. https://stackoverflow.com/a/1857162/1474476
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(notifyPagesDidChange), object: nil)
        perform(#selector(notifyPagesDidChange), with: nil, afterDelay: 0.15)
    }

    @objc private func notifyPagesDidChange() {
        // A finger resting on the page has not turned it yet.
        guard !scrollView.isTracking, !scrollView.isDecelerating else {
            setNeedsNotifyPagesDidChange()
            return
        }
        guard previousProgression != progression else {
            return
        }
        previousProgression = nil

        delegate?.spreadViewPagesDidChange(self)
    }

    // MARK: - Scripts

    override func registerJSMessages() {
        super.registerJSMessages()
        registerJSMessage(named: "progressionChanged") { [weak self] in self?.progressionDidChange($0) }
    }

    // MARK: - WKNavigationDelegate

    override func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        super.webView(webView, didFinish: navigation)

        // Fixes https://github.com/readium/r2-navigator-swift/issues/141 by disabling the native
        // double-tap gesture.
        // It's an acceptable fix because reflowable resources are not supposed to handle double-tap
        // since there's no zooming capabilities. This doesn't prevent JavaScript to handle
        // double-tap manually.
        webView.removeDoubleTapGestureRecognizer()
    }
}
