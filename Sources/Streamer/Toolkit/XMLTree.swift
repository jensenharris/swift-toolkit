//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import libxml2
import ReadiumShared

/// A read-only tree of XML elements.
///
/// It is meant for documents with a lot of nested elements, such as a table of
/// contents. Evaluating an XPath expression from each one of them is slow, as
/// it needs to be compiled and its namespaces registered every time.
final class XMLTree {
    private let document: xmlDocPtr

    /// Parses the given XML `data`, recovering from errors when possible.
    init?(data: Data) {
        let options = XML_PARSE_NOWARNING.rawValue | XML_PARSE_NOERROR.rawValue | XML_PARSE_RECOVER.rawValue
        let document = data.withUnsafeBytes {
            xmlReadMemory($0.bindMemory(to: CChar.self).baseAddress, Int32($0.count), "", nil, Int32(options))
        }
        guard let document else {
            return nil
        }
        self.document = document
    }

    deinit {
        xmlFreeDoc(document)
    }

    var root: Element? {
        xmlDocGetRootElement(document).map { Element(tree: self, node: $0) }
    }

    struct Element {
        /// Keeps the node alive.
        private let tree: XMLTree
        private let node: xmlNodePtr

        fileprivate init(tree: XMLTree, node: xmlNodePtr) {
            self.tree = tree
            self.node = node
        }

        func matches(_ name: String, in namespace: XMLNamespace) -> Bool {
            Self.matches(node, name, in: namespace)
        }

        private static func matches(_ node: xmlNodePtr, _ name: String, in namespace: XMLNamespace) -> Bool {
            guard
                node.pointee.type == XML_ELEMENT_NODE,
                xmlStrEqual(node.pointee.name, name) != 0,
                let ns = node.pointee.ns
            else {
                return false
            }
            return xmlStrEqual(ns.pointee.href, namespace.uri) != 0
        }

        /// Direct children with the given `name`, in document order.
        func children(_ name: String, in namespace: XMLNamespace) -> [Element] {
            var children: [Element] = []
            var child = node.pointee.children
            while let node = child {
                if Self.matches(node, name, in: namespace) {
                    children.append(Element(tree: tree, node: node))
                }
                child = node.pointee.next
            }
            return children
        }

        /// First direct child with one of the given `names`.
        func firstChild(_ names: String..., in namespace: XMLNamespace) -> Element? {
            var child = node.pointee.children
            while let node = child {
                if names.contains(where: { Self.matches(node, $0, in: namespace) }) {
                    return Element(tree: tree, node: node)
                }
                child = node.pointee.next
            }
            return nil
        }

        /// This element and all its descendants, in document order.
        func forEach(_ body: (Element) -> Void) {
            body(self)
            var current = node
            while true {
                if let child = current.pointee.children, current.pointee.type == XML_ELEMENT_NODE {
                    current = child
                } else {
                    while current.pointee.next == nil || current == node {
                        guard current != node, let parent = current.pointee.parent else {
                            return
                        }
                        current = parent
                    }
                    current = current.pointee.next
                }
                if current.pointee.type == XML_ELEMENT_NODE {
                    body(Element(tree: tree, node: current))
                }
            }
        }

        /// Returns the value of the attribute with the given `name`.
        ///
        /// Without a `namespace`, the namespace of the attribute is ignored.
        func attribute(_ name: String, in namespace: XMLNamespace? = nil) -> String? {
            let value = if let namespace {
                xmlGetNsProp(node, name, namespace.uri)
            } else {
                xmlGetProp(node, name)
            }
            return string(consuming: value)
        }

        /// Concatenated content of all the descendants.
        var text: String {
            string(consuming: xmlNodeGetContent(node)) ?? ""
        }

        private func string(consuming value: UnsafeMutablePointer<xmlChar>?) -> String? {
            guard let value else {
                return nil
            }
            defer { xmlFree(value) }
            return String(validatingUTF8: UnsafeRawPointer(value).assumingMemoryBound(to: CChar.self))
        }
    }
}
