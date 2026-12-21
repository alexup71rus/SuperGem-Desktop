import Foundation
import libxml2

enum DuckDuckGoSearch {
    static func url(_ query: String, russian: Bool) throws -> URL {
        var fields = ["q": query]
        if russian { fields["kl"] = "ru-ru" }
        let address = try ToolHTTP.url("https://html.duckduckgo.com/html/", query: fields)
        // The HTML form interprets an unescaped plus as a space (e.g. C++).
        guard let url = URL(string: address.absoluteString.replacingOccurrences(of: "+", with: "%2B")) else {
            throw SuperGemError("Не удалось подготовить поисковый запрос.")
        }
        return url
    }

    static func parse(_ data: Data) throws -> [SearchPage] {
        let unavailable = SuperGemError("DuckDuckGo не вернул выдачу. Повторите запрос позже или выберите другой поиск в настройках инструментов.")
        guard !data.isEmpty, data.count <= 2 * 1024 * 1024 else { throw unavailable }
        let options = HTML_PARSE_RECOVER.rawValue | HTML_PARSE_NONET.rawValue | HTML_PARSE_NODEFDTD.rawValue
            | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        let document = data.withUnsafeBytes { bytes in
            htmlReadMemory(bytes.bindMemory(to: CChar.self).baseAddress, Int32(bytes.count), nil, "UTF-8", Int32(options))
        }
        guard let document else { throw unavailable }
        defer { xmlFreeDoc(document) }
        var pages = [SearchPage]()
        var empty = false

        func visit(_ node: xmlNodePtr) {
            guard node.pointee.type == XML_ELEMENT_NODE else { return }
            let classes = attribute(node, "class").split(whereSeparator: \.isWhitespace)
            if classes.contains("result--ad") { return }
            if classes.contains("no-results") || classes.contains("result--no-result") { empty = true }
            if classes.contains("result") {
                guard let anchor = descendant(node, matching: "result__a"),
                      let url = destination(attribute(anchor, "href")) else { return }
                let snippet = descendant(node, matching: "result__snippet").map(text)
                pages.append(SearchPage(title: text(anchor), url: url, snippet: snippet))
                return
            }
            var child = node.pointee.children
            while let element = child {
                visit(element)
                child = element.pointee.next
            }
        }
        if let root = xmlDocGetRootElement(document) { visit(root) }
        // A challenge or an unexpected layout is not a successful empty search.
        guard empty || !pages.isEmpty else { throw unavailable }
        return pages
    }

    private static func destination(_ href: String) -> URL? {
        let address = href.hasPrefix("//") ? "https:" + href : href
        guard var url = URL(string: address) else { return nil }
        if let host = url.host?.lowercased(), host == "duckduckgo.com" || host.hasSuffix(".duckduckgo.com") {
            guard url.path == "/l" || url.path == "/l/",
                  let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first(where: { $0.name == "uddg" })?.value,
                  let direct = URL(string: target) else { return nil }
            url = direct
        }
        guard (try? WebArticle.publicHost(url)) != nil else { return nil }
        return url
    }

    private static func descendant(_ node: xmlNodePtr, matching name: Substring) -> xmlNodePtr? {
        var child = node.pointee.children
        while let element = child {
            if element.pointee.type == XML_ELEMENT_NODE {
                if attribute(element, "class").split(whereSeparator: \.isWhitespace).contains(name) { return element }
                if let found = descendant(element, matching: name) { return found }
            }
            child = element.pointee.next
        }
        return nil
    }

    private static func attribute(_ node: xmlNodePtr, _ key: String) -> String {
        guard let value = xmlGetNoNsProp(node, key) else { return "" }
        defer { xmlFree(value) }
        return String(cString: value)
    }

    private static func text(_ node: xmlNodePtr) -> String {
        guard let value = xmlNodeGetContent(node) else { return "" }
        defer { xmlFree(value) }
        return String(cString: value)
    }
}
