//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumShared

/// From IDPF a11y-guidelines content/nav/toc.html :
/// "The NCX file is allowed for forwards compatibility purposes only. An EPUB 2
/// reading systems may open an EPUB 3 publication, but it will not be able to
/// use the new navigation document format.
/// You can ignore the NCX file if your book won't render properly as EPUB 2
/// content, or if you aren't targeting cross-compatibility."
final class NCXParser {
    enum NavType: String {
        case tableOfContents = "navMap"
        case pageList
    }

    private let data: Data
    private let url: RelativeURL

    /// Builds the NCX parser from the NCX data and its path. The path is used to normalize the links' hrefs.
    init(data: Data, at url: RelativeURL) {
        self.data = data
        self.url = url
    }

    private lazy var document: XMLTree? = XMLTree(data: data)

    /// Returns the [Link] representation of the navigation list of given type (eg. pageList).
    func links(for type: NavType) -> [Link] {
        let nodeTagName: String = {
            if case .pageList = type {
                return "pageTarget"
            } else {
                return "navPoint"
            }
        }()

        guard
            let root = document?.root, root.matches("ncx", in: .ncx),
            let nav = root.firstChild(type.rawValue, in: .ncx)
        else {
            return []
        }

        return links(in: nav, nodeTagName: nodeTagName)
    }

    /// Parses recursively a list of nodes as a list of `Link`.
    private func links(in element: XMLTree.Element, nodeTagName: String) -> [Link] {
        element.children(nodeTagName, in: .ncx)
            .compactMap { self.link(for: $0, nodeTagName: nodeTagName) }
    }

    /// Parses a node element as a `Link`.
    private func link(for element: XMLTree.Element, nodeTagName: String) -> Link? {
        NavigationDocumentParser.makeLink(
            title: element.children("navLabel", in: .ncx)
                .first { $0.firstChild("text", in: .ncx) }?
                .text,
            href: element.firstChild("content", in: .ncx)?
                .attribute("src")
                .flatMap(RelativeURL.init(epubHREF:)),
            rel: nil,
            children: links(in: element, nodeTagName: nodeTagName),
            baseURL: url
        )
    }
}
