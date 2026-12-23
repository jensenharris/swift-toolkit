//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared

/// The navigation document if documented here at Navigation
/// https://idpf.github.io/a11y-guidelines/
/// http://www.idpf.org/epub/301/spec/epub-contentdocs.html#sec-xhtml-nav-def
final class NavigationDocumentParser {
    enum NavType: String {
        case tableOfContents = "toc"
        case pageList = "page-list"
        case landmarks
        case listOfIllustrations = "loi"
        case listOfTables = "lot"
        case listOfAudiofiles = "loa"
        case listOfVideos = "lov"
    }

    private let data: Data
    private let url: RelativeURL

    /// Builds the navigation document parser from Navigation Document data and its path. The path is used to normalize the links' hrefs.
    init(data: Data, at url: RelativeURL) {
        self.data = data
        self.url = url
    }

    /// First <nav> element of each type in the document, indexed by `epub:type`.
    private lazy var navs: [String: XMLTree.Element] = {
        var navs: [String: XMLTree.Element] = [:]
        XMLTree(data: data)?.root?.forEach { element in
            if
                element.matches("nav", in: .html),
                let type = element.attribute("type", in: .epub),
                navs[type] == nil
            {
                navs[type] = element
            }
        }
        return navs
    }()

    /// Returns the [Link] representation of the navigation list of given type (eg. pageList).
    /// - Parameter type: epub:type of the <nav> element to parse.
    func links(for type: NavType) -> [Link] {
        navs[type.rawValue].map(links(in:)) ?? []
    }

    /// Parses recursively an <ol> as a list of `Link`.
    private func links(in element: XMLTree.Element) -> [Link] {
        guard let list = element.firstChild("ol", in: .html) else {
            return []
        }
        return list.children("li", in: .html)
            .compactMap { self.link(for: $0) }
    }

    /// Parses a <li> element as a `Link`.
    private func link(for li: XMLTree.Element) -> Link? {
        guard let label = li.firstChild("a", "span", in: .html) else {
            return nil
        }

        return NavigationDocumentParser.makeLink(
            title: label.text,
            href: label.attribute("href").flatMap(RelativeURL.init(epubHREF:)),
            rel: label.attribute("type", in: .epub).flatMap(LinkRelation.init(epubType:)),
            children: links(in: li),
            baseURL: url
        )
    }

    /// Creates a new navigation `Link` object from a label, href and children, after validating the data.
    static func makeLink(
        title: String?,
        href: RelativeURL?,
        rel: LinkRelation?,
        children: [Link],
        baseURL: RelativeURL
    ) -> Link? {
        // Cleans up title label.
        // http://www.idpf.org/epub/301/spec/epub-contentdocs.html#confreq-nav-a-cnt
        let title = (title ?? "").collapsingWhitespace()

        let href = href.flatMap { baseURL.resolve($0) }

        guard
            // A zero-length text label must be ignored
            // http://www.idpf.org/epub/301/spec/epub-contentdocs.html#confreq-nav-a-cnt
            !title.isEmpty,
            // An unlinked item (`span`) without children must be ignored
            // http://www.idpf.org/epub/301/spec/epub-contentdocs.html#confreq-nav-a-nest
            href != nil || !children.isEmpty
        else {
            return nil
        }

        return Link(
            href: href?.string ?? "#",
            title: title,
            rel: rel,
            children: children
        )
    }
}

private extension String {
    /// Replaces consecutive white spaces with a single space and trims the
    /// result.
    func collapsingWhitespace() -> String {
        guard mightNeedWhitespaceCollapsing else {
            return self
        }
        return replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cheap check avoiding a regular expression for most titles.
    private var mightNeedWhitespaceCollapsing: Bool {
        var previous: Unicode.Scalar = " "
        for scalar in unicodeScalars {
            switch scalar {
            case " " where previous != " ":
                break
            // Ranges without any kind of white space or control character:
            // letters of the most common scripts and general punctuation.
            case "!" ... "~", "\u{A1}" ... "\u{167F}", "\u{2010}" ... "\u{2027}", "\u{2030}" ... "\u{205E}", "\u{3001}" ... "\u{D7FF}":
                break
            default:
                return true
            }
            previous = scalar
        }
        return previous == " "
    }
}
