//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared
import UIKit

/// Web views waiting for a page to show, shared by all the navigators.
///
/// Each web view has a process of its own, which takes most of the time needed
/// to show a chapter to start. WebKit only recycles the processes of web views
/// loading `http(s)` pages, so we keep the web views themselves.
@MainActor final class WebViewPool {
    static let shared = WebViewPool()

    /// Idle web views, oldest first.
    private var webViews: [WebView] = []

    private var lastMemoryWarning: Date?

    /// Going to a distant chapter gives back the web views of the previous one
    /// and its neighbors, right before the new ones ask for as many.
    private var capacity: Int {
        isMemoryLow ? 1 : 3
    }

    private var isMemoryLow: Bool {
        lastMemoryWarning.map { -$0.timeIntervalSinceNow < 60 } ?? false
    }

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didReceiveMemoryWarning),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
    }

    /// Makes sure that a web view is waiting for the next page.
    func prepare(for layout: Layout = .reflowable) {
        discardUnusable()

        guard !isMemoryLow, !webViews.contains(where: { $0.supports(layout) }) else {
            return
        }
        let webView = WebView()
        webView.warmUp()
        add(webView)
    }

    /// Returns the web view which will be the fastest to show a page.
    func dequeue(for layout: Layout) -> WebView {
        discardUnusable()

        let candidates = webViews.filter { $0.supports(layout) }
        let webView = candidates.first(where: \.isReady)
            ?? candidates.first(where: \.isAlmostReady)
            ?? candidates.first
            ?? WebView()

        webViews.removeAll { $0 === webView }
        webView.layout = layout
        return webView
    }

    /// Takes back a web view from its owner.
    func recycle(_ webView: WebView) {
        webView.clear()
        if webView.isReusable {
            add(webView)
        }
    }

    /// Only keeps what is needed to open another publication.
    func trim() {
        keep(1)
    }

    private func add(_ webView: WebView) {
        webViews.append(webView)
        keep(capacity)
    }

    /// Lets go of the web views over `count`. The ones just taken back go first, as they are the
    /// furthest from being ready.
    private func keep(_ count: Int) {
        while webViews.count > count {
            webViews.remove(at: webViews.lastIndex { !$0.isReady } ?? 0)
        }
    }

    private func discardUnusable() {
        webViews.removeAll { !$0.isReusable }
    }

    @objc private func didReceiveMemoryWarning() {
        lastMemoryWarning = Date()
        webViews.removeAll()
    }
}

private extension WebView {
    func supports(_ layout: Layout) -> Bool {
        self.layout == nil || self.layout == layout
    }
}
