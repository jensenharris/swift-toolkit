//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared
import WebKit

/// A custom web view which:
///  - Forwards copy: menu action to an EditingActionsController.
///  - Can be cleared of a page, to show one of another chapter or publication.
///
/// Starting the process of a new web view takes several times longer than
/// loading a chapter in one, hence the reuse. See ``WebViewPool``.
final class WebView: WKWebView {
    private enum State {
        /// Nothing was loaded yet.
        case new
        /// Loading the blank page.
        case clearing
        /// Showing the blank page.
        case blank
        /// Showing the page of its owner.
        case inUse
    }

    private var state: State = .new

    /// Set while the web view belongs to a publication.
    var editingActions: EditingActionsController?

    /// Whether the user can select text, and drag links and pictures.
    var allowsTextInteraction = true {
        didSet {
            // WebKit checks it at the start of each gesture.
            configuration.preferences.isTextInteractionEnabled = allowsTextInteraction
            setupDragAndDrop()
        }
    }

    /// Layout of the pages shown in this web view, once there was one. It can't
    /// change, because a reflowable page removes gesture recognizers for good.
    var layout: Layout?

    /// Whether the web view is good for another page.
    ///
    /// Must be false when it loads something else than the ``WebViewServer``'s
    /// resources, because WebKit would then start another process anyway.
    var isReusable = true

    init() {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(WebViewServer.shared, forURLScheme: WebViewServer.shared.scheme)
        config.mediaTypesRequiringUserActionForPlayback = .all

        // Disable the Apple Intelligence Writing tools in the web views.
        // See https://github.com/readium/swift-toolkit/issues/509#issuecomment-2577780749
        if #available(iOS 18.0, *) {
            config.writingToolsBehavior = .none
        }

        super.init(frame: .zero, configuration: config)

        // Until WebKit has drawn a page there's the superview's background to
        // see. An opaque web view would be white, whatever the theme.
        isOpaque = false
        backgroundColor = .clear
        scrollView.backgroundColor = .clear

        #if DEBUG && swift(>=5.8)
            if #available(macOS 13.3, iOS 16.4, *) {
                isInspectable = true
            }
        #endif
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Reuse

    /// A page with nothing to show, which leaves the Readium CSS style sheets in
    /// the memory of the web view's process for the chapters that follow.
    ///
    /// It has to be served with the same scheme as the publications: WebKit
    /// changes process when going from one scheme to another, including from
    /// `about:blank`.
    ///
    /// It can still be on the screen for a few frames once the web view has an
    /// owner, so it doesn't have the white background of Readium CSS.
    private static let blankPageURL: URL = {
        let styleSheets = ["before", "default", "after"]
            .map { WebViewServer.assetsBaseURL.appendingPath("readium-css/ReadiumCSS-\($0).css", isDirectory: false) }
            .map { "<link rel=\"stylesheet\" type=\"text/css\" href=\"\($0.string)\"/>" }
            .joined()
        let page = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title></title>\(styleSheets)<style>:root { background-color: transparent !important; }</style></head><body></body></html>
        """

        return WebViewServer.shared
            .serve(at: "blank") { _ in (DataResource(string: page), .xhtml) }
            .appendingPath("index.xhtml", isDirectory: false)
            .url
    }()

    /// Whether the web view can show a page right away.
    var isReady: Bool {
        state == .blank
    }

    /// Whether the web view will be able to show a page in an instant.
    var isAlmostReady: Bool {
        state == .clearing
    }

    private var onCleared: (() -> Void)?

    /// Attempt at clearing the web view, to tell them apart.
    private var clearingID = 0
    private var blankPageNavigation: WKNavigation?

    /// Starts the web view's process ahead of time.
    func warmUp() {
        evaluateJavaScript("0") { [weak self] _, _ in
            // An owner that came in the meantime is not kept waiting for the
            // blank page.
            if let self, state == .new {
                loadBlankPage()
            }
        }
    }

    /// Gives the web view to an owner, which must not touch the user scripts,
    /// message handlers, delegates and pages of the web view until `onReady` is
    /// called: they would mix with the ones of the previous page.
    func claim(onReady: @escaping () -> Void) {
        switch state {
        case .new, .blank:
            state = .inUse
            onReady()
        case .clearing:
            onCleared = onReady
        case .inUse:
            assertionFailure("The web view already has an owner")
        }
    }

    /// Takes the web view back from its owner, and erases any trace of it.
    func clear() {
        onCleared = nil
        removeFromSuperview()

        editingActions = nil
        navigationDelegate = self
        uiDelegate = nil

        let userContentController = configuration.userContentController
        userContentController.removeAllUserScripts()
        userContentController.removeAllScriptMessageHandlers()
        userContentController.removeAllContentRuleLists()

        translatesAutoresizingMaskIntoConstraints = true
        clipsToBounds = true

        scrollView.delegate = nil
        scrollView.alpha = 0
        scrollView.clipsToBounds = true
        scrollView.isUserInteractionEnabled = true
        scrollView.isPagingEnabled = false
        scrollView.bounces = true
        scrollView.contentInset = .zero

        if isReusable, state == .inUse {
            loadBlankPage()
        }
    }

    private func loadBlankPage() {
        state = .clearing
        clearingID += 1
        let id = clearingID

        navigationDelegate = self
        stopLoading()

        if backForwardList.currentItem == nil {
            blankPageNavigation = load(URLRequest(url: Self.blankPageURL))
        } else {
            // Replacing the page keeps it out of the history, and WebKit from
            // holding on to it in its back-forward cache.
            blankPageNavigation = nil
            evaluateJavaScript("window.location.replace('\(Self.blankPageURL.absoluteString)')") { [weak self] _, error in
                if error != nil {
                    self?.giveUpClearing(id)
                }
            }
        }

        // A page may be too busy to be replaced.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.giveUpClearing(id)
        }
    }

    private func giveUpClearing(_ id: Int) {
        guard state == .clearing, clearingID == id else {
            return
        }
        isReusable = false
        didClear()
    }

    private func didClear() {
        blankPageNavigation = nil
        state = .blank

        if let onReady = onCleared {
            onCleared = nil
            state = .inUse
            onReady()
        }
    }

    // MARK: - Editing

    func clearSelection() {
        evaluateJavaScript("window.getSelection().removeAllRanges()")
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        editingActions?.buildMenu(with: builder)

        // Don't call super as it is the only way to remove the
        // "Copy Link with Highlight" menu item.
        // See https://github.com/readium/swift-toolkit/issues/509
//        super.buildMenu(with: builder)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        super.canPerformAction(action, withSender: sender)
            && editingActions?.canPerformAction(action) ?? false
    }

    override func copy(_ sender: Any?) {
        Task {
            await editingActions?.copy()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setupDragAndDrop()
    }

    private func setupDragAndDrop() {
        if window != nil, !allowsTextInteraction || editingActions?.canCopy != true {
            guard
                let webScrollView = subviews.first(where: { $0 is UIScrollView }),
                let contentView = webScrollView.subviews.first(where: { $0.interactions.count > 1 }),
                let dragInteraction = contentView.interactions.first(where: { $0 is UIDragInteraction })
            else {
                return
            }
            contentView.removeInteraction(dragInteraction)
        }
    }
}

/// The web view only has itself as a delegate between two owners.
extension WebView: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard
            state == .clearing,
            // The previous page might have been on its way.
            blankPageNavigation.map({ $0 === navigation }) ?? (url == Self.blankPageURL)
        else {
            return
        }
        didClear()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isReusable = false
        // Loading a page starts a new process.
        if state == .clearing {
            didClear()
        }
    }
}
