import Foundation

struct KiwixBook: Codable, Identifiable, Equatable, Sendable {
    let title: String
    let summary: String
    let name: String
    let flavour: String
    let language: String
    let category: String
    let date: String
    let indexed: Bool
    let size: Int64
    let metalink: URL
    var id: String { metalink.lastPathComponent }
    var series: String { name + "|" + flavour }

    var caption: String {
        if name == "wikipedia_ru_top" { return "Википедия · 50 000 статей" }
        if name == "wikipedia_ru_all" { return "Википедия · Все статьи" }
        if name == "wikivoyage_ru_all" { return "Викигид · Путешествия" }
        return title
    }
    var edition: String {
        switch flavour {
        case "nopic": "Без картинок"
        case "mini": "Кратко"
        case "maxi": "С картинками"
        default: flavour
        }
    }
    var priority: Int {
        let priority = ["wikipedia_ru_top|mini", "wikipedia_ru_top|nopic", "wikipedia_ru_all|mini", "wikipedia_ru_all|nopic",
                        "wikivoyage_ru_all|nopic", "wiktionary_ru_all|nopic", "wikipedia_ru_computer|nopic"]
        return priority.firstIndex(of: series) ?? 100
    }
    var label: String { [caption, edition].filter { !$0.isEmpty }.joined(separator: " · ") }
    var issue: String { date.split(separator: "-").reversed().joined(separator: ".") }
}

struct KiwixPage {
    var books: [KiwixBook] = []
    var languages: [String: String] = [:]
    var total = 0
    var next = 0
}

struct KiwixDownload: Codable {
    let book: KiwixBook
    let size: Int64
    let digest: String
    let mirrors: [URL]
}

enum KiwixCatalog {
    private static let base = URL(string: "https://library.kiwix.org/catalog/v2/")!

    static func page(language: String, query: String = "", start: Int = 0) async throws -> KiwixPage {
        var url = base.appending(path: "entries")
        var items = [URLQueryItem(name: "count", value: "500"), URLQueryItem(name: "start", value: String(start))]
        if !language.isEmpty { items.append(.init(name: "lang", value: language)) }
        if !query.isEmpty { items.append(.init(name: "q", value: query)) }
        url.append(queryItems: items)
        return try parse(await fetch(url))
    }

    static func languages() async throws -> [String: String] {
        try parse(await fetch(base.appending(path: "languages"))).languages
    }

    static func download(_ book: KiwixBook) async throws -> KiwixDownload {
        try parseMetalink(await fetch(book.metalink), book: book)
    }

    private static func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("SuperGemDesktop/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 12 * 1024 * 1024 else { throw SuperGemError("Kiwix не вернул данные каталога. Повторите позже.") }
        return data
    }

    static func parse(_ data: Data) throws -> KiwixPage {
        let reader = CatalogXML()
        try reader.read(data)
        guard reader.root == "feed" else { throw SuperGemError("Некорректный ответ каталога Kiwix.") }
        return reader.page
    }

    // OPDS length is rounded to a multiple of 1 KiB. Only the Metalink has the
    // exact length, SHA-256 of the entire archive and current HTTPS mirrors.
    static func parseMetalink(_ data: Data, book: KiwixBook) throws -> KiwixDownload {
        let reader = CatalogXML()
        try reader.read(data)
        let expected = book.metalink.deletingPathExtension().lastPathComponent
        guard reader.root == "metalink", reader.fileName == expected, reader.size > 0,
              abs(reader.size - book.size) < 1024, reader.digest.utf8.count == 64,
              reader.digest.allSatisfy(\.isHexDigit) else {
            throw SuperGemError("Не удалось проверить сведения о выпуске. Обновите каталог Kiwix.")
        }
        let mirrors = reader.mirrors.filter { $0.lastPathComponent == expected }
        let fallback = book.metalink.deletingPathExtension()
        return KiwixDownload(book: book, size: reader.size, digest: reader.digest, mirrors: Array(mirrors.prefix(3)) + [fallback])
    }
}

private final class CatalogXML: NSObject, XMLParserDelegate {
    var page = KiwixPage()
    var root = ""
    var fileName = ""
    var size: Int64 = 0
    var digest = ""
    var mirrors: [URL] = []
    private var stack: [String] = []
    private var value = ""
    private var attributes: [String: String] = [:]
    private var fields: [String: String] = [:]

    func read(_ data: Data) throws {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse(), stack.isEmpty else { throw SuperGemError("Не удалось прочитать данные Kiwix.") }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let key = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if stack.isEmpty { root = key }
        if stack == ["feed"], key == "entry" { fields = [:] }
        if stack == ["feed", "entry"], key == "link", attributeDict["type"] == "application/x-zim" {
            fields["href"] = attributeDict["href"]
            fields["length"] = attributeDict["length"]
        }
        if stack == ["metalink"], key == "file" { fileName = attributeDict["name"] ?? "" }
        stack.append(key)
        attributes = attributeDict
        value = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { value.append(string) }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { value += String(decoding: CDATABlock, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let key = stack.popLast() else { return }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if stack == ["feed", "entry"] { fields[key] = text }
        if stack == ["feed"] {
            switch key {
            case "totalResults": page.total = Int(text) ?? 0
            case "startIndex": page.next = Int(text) ?? 0
            case "entry":
                page.next += 1
                addEntry()
            default: break
            }
        }
        if stack == ["metalink", "file"] {
            switch key {
            case "size": size = Int64(text) ?? 0
            case "hash" where attributes["type"] == "sha-256": digest = text.lowercased()
            case "url":
                if let url = URL(string: text), url.scheme == "https", url.host != nil,
                   url.user == nil, url.password == nil { mirrors.append(url) }
            default: break
            }
        }
    }

    private func addEntry() {
        guard let title = fields["title"], !title.isEmpty else { return }
        if fields["href"] == nil, let code = fields["language"] { page.languages[code] = title; return }
        guard let name = fields["name"], !name.isEmpty, let path = fields["href"], let url = URL(string: path),
              url.scheme == "https", ["lb.download.kiwix.org", "download.kiwix.org"].contains(url.host),
              url.path.hasSuffix(".zim.meta4"), let length = Int64(fields["length"] ?? ""), length > 0 else { return }
        page.books.append(KiwixBook(title: title, summary: fields["summary"] ?? "", name: name,
                                    flavour: fields["flavour"] ?? "", language: fields["language"] ?? "",
                                    category: fields["category"] ?? "", date: String((fields["updated"] ?? "").prefix(7)),
                                    indexed: fields["tags"]?.contains("_ftindex:yes") == true, size: length, metalink: url))
    }
}
