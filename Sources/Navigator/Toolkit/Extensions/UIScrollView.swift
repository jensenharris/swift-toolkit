//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import UIKit

extension UIScrollView {
    /// Bars draw a line where a scroll view goes under them, which pages never do.
    func hideEdgeEffects() {
        if #available(iOS 26.0, *) {
            for edge in [topEdgeEffect, bottomEdgeEffect, leftEdgeEffect, rightEdgeEffect] {
                edge.isHidden = true
            }
        }
    }

    /// Whether the content is scrolling, or held by a finger.
    var isMoving: Bool {
        if isTracking || isDragging || isDecelerating {
            return true
        }
        if #available(iOS 17.4, *) {
            return isScrollAnimating
        }
        return false
    }

    func stopMoving() {
        if #available(iOS 17.4, *) {
            stopScrollingAndZooming()
        } else {
            setContentOffset(contentOffset, animated: false)
        }
    }
}
