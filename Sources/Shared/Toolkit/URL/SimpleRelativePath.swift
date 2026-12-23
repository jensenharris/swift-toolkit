//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation

/// A relative URL made only of characters which are never percent-encoded,
/// with an optional fragment, e.g. `OEBPS/Text/chapter-1.xhtml#page_12`.
///
/// Most of the HREFs found in a publication are that simple, and are compared
/// or resolved many times. This is a lot faster than decomposing them with
/// `URLComponents`, for the same result.
struct SimpleRelativePath {
    /// Path without its fragment, never empty nor starting with a `/`.
    let path: Substring

    /// Fragment including the leading `#`, or empty.
    let fragment: Substring

    /// Whether the path contains `.` or `..` segments.
    let hasDotSegments: Bool

    init?(_ string: String) {
        // Lengths of the current segment, and whether it contains only dots.
        var segmentLength = 0
        var segmentIsDots = true
        var hasDotSegments = false
        var fragmentStart: String.Index?

        func endSegment() {
            if segmentIsDots, segmentLength == 1 || segmentLength == 2 {
                hasDotSegments = true
            }
            segmentLength = 0
            segmentIsDots = true
        }

        let utf8 = string.utf8
        for index in utf8.indices {
            switch utf8[index] {
            case UInt8(ascii: "a") ... UInt8(ascii: "z"),
                 UInt8(ascii: "A") ... UInt8(ascii: "Z"),
                 UInt8(ascii: "0") ... UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "~"):
                segmentLength += 1
                segmentIsDots = false
            case UInt8(ascii: "."):
                segmentLength += 1
            case UInt8(ascii: "/") where fragmentStart == nil:
                // An empty segment is a leading `/` or a double `//`.
                guard segmentLength > 0 else {
                    return nil
                }
                endSegment()
            case UInt8(ascii: "#") where fragmentStart == nil && index != utf8.startIndex:
                endSegment()
                fragmentStart = index
            default:
                return nil
            }
        }

        if let fragmentStart {
            // An empty fragment is a corner case left to `URLComponents`.
            guard segmentLength > 0 else {
                return nil
            }
            path = string[..<fragmentStart]
            fragment = string[fragmentStart...]
        } else {
            guard !string.isEmpty else {
                return nil
            }
            endSegment()
            path = string[...]
            fragment = ""
        }
        self.hasDotSegments = hasDotSegments
    }

    /// Resolves `other` against this path, moving up in the hierarchy for each
    /// of its leading `..` segments.
    ///
    /// Returns nil when this is not enough to get a path without dot segments.
    func resolve(_ other: SimpleRelativePath) -> String? {
        guard !hasDotSegments else {
            return nil
        }

        var directory = path[..<(path.lastIndex(of: "/").map(path.index(after:)) ?? path.startIndex)]
        var otherPath = other.path
        if other.hasDotSegments {
            while otherPath.hasPrefix("../") {
                guard !directory.isEmpty else {
                    return nil
                }
                directory = directory.dropLast()
                directory = directory[..<(directory.lastIndex(of: "/").map(directory.index(after:)) ?? directory.startIndex)]
                otherPath = otherPath.dropFirst(3)
            }
            guard SimpleRelativePath(String(otherPath))?.hasDotSegments == false else {
                return nil
            }
        }

        return String(directory) + otherPath + other.fragment
    }
}
