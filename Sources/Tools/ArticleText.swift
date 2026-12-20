import Foundation
import libxml2

enum ArticleText {
    enum ExtractionError: LocalizedError {
        case empty

        var errorDescription: String? { "На странице нет читаемого текста." }
    }

    static func extract(_ html: String) throws -> (title: String, text: String) {
        let length = html.utf8.count
        guard length > 0, let size = Int32(exactly: length) else { throw ExtractionError.empty }

        // Parse the supplied bytes with no base URL, network access, or default DTD.
        let options = HTML_PARSE_RECOVER.rawValue | HTML_PARSE_NONET.rawValue | HTML_PARSE_NODEFDTD.rawValue
            | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        guard let document = html.withCString({ htmlReadMemory($0, size, nil, "UTF-8", Int32(options)) }) else {
            throw ExtractionError.empty
        }
        defer { xmlFreeDoc(document) }
        guard let root = xmlDocGetRootElement(document) else { throw ExtractionError.empty }

        let body = child(of: root, named: "body") ?? root
        var candidates: [Candidate] = []
        let bodyCandidate = Candidate(node: body, score: score(body, inLink: false, candidates: &candidates))
        let main = candidates.filter { $0.kind == .main && $0.score > 0 }.max { $0.score < $1.score }
        let container = main ?? bodyCandidate
        let article = candidates.filter {
            $0.kind == .article && $0.score > 0 && $0.score * 2 >= container.score
                && isInside($0.node, container.node)
        }.max { $0.score < $1.score }
        let content = article?.node ?? container.node

        var renderer = Renderer()
        renderer.append(content)
        renderer.flush()
        guard !renderer.blocks.isEmpty else { throw ExtractionError.empty }

        let heading = firstHeading(in: content) ?? (content == container.node ? nil : firstHeading(in: container.node))
        let title = heading ?? metadataTitle(in: child(of: root, named: "head")) ?? ""
        return (title, renderer.blocks.joined(separator: "\n\n"))
    }

    private typealias Node = xmlNodePtr

    private struct Candidate {
        enum Kind { case article, main, body }

        let node: Node
        let score: Int

        var kind: Kind {
            if name(node) == "article" { return .article }
            if name(node) == "main" || attribute("role", of: node)?.lowercased() == "main" { return .main }
            return .body
        }
    }

    private static let ignoredTags: Set<String> = [
        "head", "script", "style", "noscript", "template", "iframe", "object", "embed", "canvas", "svg",
        "nav", "aside", "footer", "form", "button", "input", "select", "textarea"
    ]
    private static let ignoredRoles: Set<String> = ["navigation", "complementary", "contentinfo", "banner", "dialog", "search"]
    private static let boilerplate = try! NSRegularExpression(
        pattern: #"""
        (?: ^ | [\s_-] )
        (?: sr-only | visually-?hidden | screen-reader(?:-only|-text)
          | cookie-?(?:banner|consent) | related-?(?:posts|articles) | social-?share | table-?of-?contents
          | breadcrumbs? | advertisement | sidebar | (?:article|post)-meta(?:data)? | site-header | site-footer )
        (?: $ | [\s_-] )
        """#,
        options: [.caseInsensitive, .allowCommentsAndWhitespace]
    )

    private static func shouldSkip(_ node: Node) -> Bool {
        if ignoredTags.contains(name(node)) || xmlHasProp(node, "hidden") != nil { return true }
        if let hidden = attribute("aria-hidden", of: node), compact(hidden).lowercased() == "true" { return true }
        if let role = attribute("role", of: node), ignoredRoles.contains(compact(role).lowercased()) { return true }
        // Theme classes such as "has-sidebar" on a page container describe its layout.
        if !["html", "body", "main"].contains(name(node)) {
            for key in ["class", "id"] {
                if let value = attribute(key, of: node),
                   boilerplate.firstMatch(in: value, range: NSRange(value.startIndex..<value.endIndex, in: value)) != nil {
                    return true
                }
            }
        }
        if let style = attribute("style", of: node) {
            let declarations = style.lowercased().filter { !$0.isWhitespace }.split(separator: ";")
            if declarations.contains(where: {
                let value = $0.hasSuffix("!important") ? $0.dropLast("!important".count) : $0
                return value == "display:none" || value == "visibility:hidden" || value == "visibility:collapse"
            }) { return true }
        }
        return false
    }

    private static func score(_ node: Node, inLink: Bool, candidates: inout [Candidate]) -> Int {
        if let text = textContent(node) {
            let length = text.utf8.count(where: { $0 > 0x20 })
            return inLink ? length / 5 : length
        }
        guard node.pointee.type == XML_ELEMENT_NODE, !shouldSkip(node) else { return 0 }
        let linked = inLink || name(node) == "a"
        var total = 0
        forEachChild(of: node) { total += score($0, inLink: linked, candidates: &candidates) }
        let candidate = Candidate(node: node, score: total)
        if candidate.kind != .body { candidates.append(candidate) }
        return total
    }

    private struct Renderer {
        private static let blockTags: Set<String> = [
            "address", "article", "blockquote", "caption", "dd", "div", "dl", "dt", "figcaption", "figure",
            "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main", "ol", "p", "section", "table", "ul"
        ]

        var blocks: [String] = []
        private var pending = ""

        mutating func flush() {
            let value = compact(pending)
            if !value.isEmpty { blocks.append(value) }
            pending = ""
        }

        mutating func append(_ node: Node) {
            if let text = textContent(node) {
                pending += text
                return
            }
            guard node.pointee.type == XML_ELEMENT_NODE, !shouldSkip(node) else { return }
            let tag = name(node)
            switch tag {
            case "br":
                flush()
            case "pre":
                flush()
                let code = inlineText(node).trimmingCharacters(in: .newlines)
                if !compact(code).isEmpty { blocks.append(code) }
            case "tr":
                flush()
                var cells: [String] = []
                forEachChild(of: node) { child in
                    if ["td", "th"].contains(name(child)), !shouldSkip(child) {
                        cells.append(compact(inlineText(child)))
                    }
                }
                if cells.contains(where: { !$0.isEmpty }) { blocks.append(cells.joined(separator: " | ")) }
            default:
                let isBlock = Self.blockTags.contains(tag)
                if isBlock { flush() }
                forEachChild(of: node) { append($0) }
                if isBlock { flush() }
            }
        }
    }

    private static func inlineText(_ node: Node) -> String {
        var text = ""
        forEachChild(of: node) { child in
            if let content = textContent(child) {
                text += content
            } else if child.pointee.type == XML_ELEMENT_NODE, !shouldSkip(child) {
                text += name(child) == "br" ? "\n" : inlineText(child)
            }
        }
        return text
    }

    private static func firstHeading(in node: Node) -> String? {
        guard node.pointee.type == XML_ELEMENT_NODE, !shouldSkip(node) else { return nil }
        if name(node) == "h1" {
            let heading = compact(inlineText(node))
            return heading.isEmpty ? nil : heading
        }
        var current = node.pointee.children
        while let child = current {
            if let heading = firstHeading(in: child) { return heading }
            current = child.pointee.next
        }
        return nil
    }

    private static func metadataTitle(in head: Node?) -> String? {
        guard let head else { return nil }
        var openGraphTitle: String?
        forEachChild(of: head) { node in
            if name(node) == "meta", attribute("property", of: node)?.lowercased() == "og:title",
               let value = attribute("content", of: node).map(compact), !value.isEmpty {
                openGraphTitle = value
            }
        }
        let title = child(of: head, named: "title").map { compact(inlineText($0)) }
        return openGraphTitle ?? title.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func compact(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func textContent(_ node: Node) -> String? {
        let kind = node.pointee.type
        guard kind == XML_TEXT_NODE || kind == XML_CDATA_SECTION_NODE, let value = node.pointee.content else { return nil }
        return String(cString: value)
    }

    private static func name(_ node: Node) -> String {
        guard node.pointee.type == XML_ELEMENT_NODE, let name = node.pointee.name else { return "" }
        return String(cString: name)
    }

    private static func attribute(_ key: String, of node: Node) -> String? {
        guard let value = xmlGetNoNsProp(node, key) else { return nil }
        defer { xmlFree(value) }
        return String(cString: value)
    }

    private static func forEachChild(of node: Node, _ visit: (Node) -> Void) {
        var current = node.pointee.children
        while let child = current {
            visit(child)
            current = child.pointee.next
        }
    }

    private static func child(of node: Node, named tag: String) -> Node? {
        var current = node.pointee.children
        while let child = current {
            if name(child) == tag { return child }
            current = child.pointee.next
        }
        return nil
    }

    private static func isInside(_ node: Node, _ ancestor: Node) -> Bool {
        var current: Node? = node
        while let node = current {
            if node == ancestor { return true }
            current = node.pointee.parent
        }
        return false
    }
}
