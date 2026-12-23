//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import ReadiumShared
import UIKit
import WebKit

/// A page of a reflowable publication as a drawing, whether or not it is on the
/// screen.
public struct EPUBPagePicture: Sendable {
    /// Which page, from the one on the screen.
    public enum Page: Sendable {
        case previous, current, next
    }

    /// A PDF document with this one page, the size of `frame`. Its background is
    /// transparent.
    public let data: Data

    /// Where the page goes in the navigator's view.
    public let frame: CGRect

    /// The resource it is from.
    public let readingOrderIndex: Int

    /// The part of the resource it shows, from 0 to 1.
    public let progression: ClosedRange<Double>
}

extension EPUBReflowableSpreadView {
    /// Draws the page at this offset of the scroll view, without going there.
    ///
    /// `WKWebView.takeSnapshot()` pictures what the screen shows, so it has nothing of
    /// the columns out of view. The PDF is painted from the document instead.
    func picture(at offset: CGFloat) async -> (data: Data, progression: ClosedRange<Double>)? {
        guard let progression = progression(at: offset), !isCleared else {
            return nil
        }
        let configuration = WKPDFConfiguration()
        configuration.rect = CGRect(origin: CGPoint(x: documentOffset(at: offset), y: 0), size: webView.bounds.size)
        if #available(iOS 17.0, *) {
            configuration.allowTransparentBackground = true
        }
        guard let data = try? await webView.pdf(configuration: configuration) else {
            return nil
        }
        return (data, progression)
    }
}

public extension EPUBNavigatorViewController {
    /// Which page ``picture(of:)`` would draw, at no cost: the resource it is from, and the
    /// part of the resource it shows.
    func placeOfPicture(of page: EPUBPagePicture.Page) -> (readingOrderIndex: Int, progression: ClosedRange<Double>)? {
        guard
            let (view, offset) = place(of: page),
            let index = view.spread.readingOrderIndices.first,
            let progression = view.progression(at: offset)
        else {
            return nil
        }
        return (index, progression)
    }

    /// Draws a page next to the one on the screen, or that one, without moving.
    ///
    /// It is taken of the text as it is now, highlights included. After this, the delegate's
    /// `navigatorPagePicturesDidChange()` says when to take another.
    ///
    /// - Returns: `nil` when there is no such page, or it is not laid out yet.
    func picture(of page: EPUBPagePicture.Page) async -> EPUBPagePicture? {
        hasPagePictures = true
        // The page has been laid out and is in its place, but the scroll view hears of both a
        // few frames later.
        if let view = currentPageView as? EPUBReflowableSpreadView, view.isInPlace {
            var frames = 0
            while !view.scrollViewHasCaughtUp(), frames < 30, !Task.isCancelled {
                await view.nextFrames()
                frames += 1
            }
        }
        guard let (view, offset) = place(of: page) else {
            return nil
        }
        let frame = view.webView.frame
        guard let index = view.spread.readingOrderIndices.first, let picture = await view.picture(at: offset) else {
            return nil
        }
        return EPUBPagePicture(data: picture.data, frame: frame, readingOrderIndex: index, progression: picture.progression)
    }

    /// Evaluates a script in the resource a page is from.
    func evaluateJavaScript(_ script: String, on page: EPUBPagePicture.Page) async -> Result<Any, Error> {
        guard let (view, _) = place(of: page) else {
            return .failure(EPUBError.spreadNotLoaded)
        }
        return await view.evaluateScript(script)
    }

    /// Waits until the screen shows the page the navigator went to last, but no longer than
    /// `timeout`.
    func pageDrawn(timeout: TimeInterval = 1) async {
        await currentPageView?.drawn(timeout: timeout)
    }
}
