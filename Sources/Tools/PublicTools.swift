import Foundation

enum SearchProvider: String, Sendable {
    case duckDuckGo = "DuckDuckGo"
    case wikipedia = "Википедия онлайн"
    case langSearch = "LangSearch"
    case brave = "Brave Search"
}

enum PublicTools {
    private static let searchResultLimit = 5

    static func search(_ query: String, provider: SearchProvider, preferRussianDomains: Bool) async throws -> String {
        let results: [[String: String]]
        var domainFilter: String?
        switch provider {
        case .duckDuckGo:
            let url = try DuckDuckGoSearch.url(query, russian: preferRussianDomains && containsCyrillic(query))
            let data = try await ToolHTTP.data(url, headers: ["Accept": "text/html"])
            results = try DuckDuckGoSearch.parse(data).compactMap {
                searchResult(url: $0.url.absoluteString, title: $0.title, snippet: $0.snippet)
            }
        case .langSearch:
            guard let langSearchKey = ToolSecrets.get("langsearch") else { throw SuperGemError("Нет ключа LangSearch.") }
            let body = langSearchBody(query, preferRussianDomains: preferRussianDomains)
            let primary = try await langSearch(body, key: langSearchKey)
            if body["includeDomains"] != nil {
                if primary.isEmpty {
                    try Task.checkCancellation()
                    results = try await langSearch(langSearchBody(query, preferRussianDomains: false), key: langSearchKey)
                } else {
                    domainFilter = ".ru"
                    results = primary
                }
            } else {
                results = primary
            }
        case .brave:
            guard let braveKey = ToolSecrets.get("brave") else { throw SuperGemError("Нет ключа Brave Search.") }
            let response = try await ToolHTTP.request("https://api.search.brave.com/res/v1/web/search",
                                             query: ["q": query, "count": String(searchResultLimit), "extra_snippets": "true"],
                                             headers: ["X-Subscription-Token": braveKey])
            let web = response["web"] as? [String: Any]
            let rows = web?["results"] as? [[String: Any]] ?? []
            results = rows.compactMap {
                searchResult(url: $0["url"], title: $0["title"], snippet: $0["description"],
                             passages: $0["extra_snippets"])
            }
        case .wikipedia:
            let cyrillic = containsCyrillic(query)
            let primary = try await wikipedia(query, language: cyrillic ? "ru" : "en")
            results = primary.isEmpty ? try await wikipedia(query, language: cyrillic ? "en" : "ru") : primary
        }
        var seen = Set<String>()
        let unique = results.filter { item in item["url"].map { seen.insert($0).inserted } ?? false }
        var payload: [String: Any] = ["provider": provider.rawValue, "query": query, "results": Array(unique.prefix(searchResultLimit))]
        payload["domain_filter"] = domainFilter
        return try toolJSON(payload)
    }

    static func langSearchBody(_ query: String, preferRussianDomains: Bool) -> [String: Any] {
        var body: [String: Any] = ["query": query, "count": searchResultLimit, "contents": ["highlights": true]]
        if preferRussianDomains, containsCyrillic(query),
           query.range(of: #"\bsite:\S"#, options: [.regularExpression, .caseInsensitive]) == nil {
            body["includeDomains"] = ["ru"]
        }
        return body
    }

    private static func containsCyrillic(_ query: String) -> Bool {
        query.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil
    }

    private static func langSearch(_ body: [String: Any], key: String) async throws -> [[String: String]] {
        let response = try await ToolHTTP.request("https://api.langsearch.com/v1/web-search",
                                         body: JSONSerialization.data(withJSONObject: body),
                                         headers: ["Authorization": "Bearer " + key])
        return try langSearchResults(response)
    }

    static func langSearchResults(_ response: [String: Any]) throws -> [[String: String]] {
        guard response["code"] as? Int == 200,
              let data = response["data"] as? [String: Any],
              let web = data["webPages"] as? [String: Any],
              let rows = web["value"] as? [[String: Any]] else {
            throw SuperGemError("LangSearch вернул неверный формат данных.")
        }
        return rows.compactMap {
            searchResult(url: $0["url"], title: $0["name"], snippet: $0["snippet"],
                         passages: $0["highlights"], published: $0["datePublished"])
        }
    }

    private static func wikipedia(_ query: String, language: String) async throws -> [[String: String]] {
        let domain = "\(language).wikipedia.org"
        let response = try await ToolHTTP.request("https://\(domain)/w/api.php", query: [
            "action": "query", "list": "search", "srsearch": query, "srlimit": String(searchResultLimit), "format": "json"
        ])
        if response["error"] != nil {
            throw SuperGemError("Википедия не смогла выполнить поиск.")
        }
        let query = response["query"] as? [String: Any]
        let results = query?["search"] as? [[String: Any]] ?? []
        return results.compactMap {
            guard let pageID = $0["pageid"] as? Int else { return nil }
            return searchResult(url: "https://\(domain)/?curid=\(pageID)", title: $0["title"], snippet: $0["snippet"])
        }
    }

    private static func searchResult(url: Any?, title: Any?, snippet: Any?, passages: Any? = nil,
                                     published: Any? = nil) -> [String: String]? {
        guard let address = url as? String, let url = URL(string: address),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        let title = cleanSearchText(title as? String ?? "")
        let snippet = cleanSearchText(snippet as? String ?? "")
        let highlights = (passages as? [String] ?? []).map(cleanSearchText).filter { !$0.isEmpty }
        var excerpts: [String] = []
        let limit = 540
        var remaining = limit
        let candidates = Array(highlights.prefix(1)) + [snippet] + highlights.dropFirst()
        for text in candidates where !text.isEmpty {
            if excerpts.contains(where: { $0.localizedCaseInsensitiveContains(text) || text.localizedCaseInsensitiveContains($0) }) {
                continue
            }
            if !excerpts.isEmpty && text.count > remaining && remaining < 145 { continue }
            let excerpt = boundedExcerpt(text, limit: remaining)
            excerpts.append(excerpt)
            remaining -= excerpt.count + 1
            if excerpts.count == 2 || remaining <= 0 { break }
        }
        var row = ["title": title.isEmpty ? host : boundedExcerpt(title, limit: 180), "url": url.absoluteString,
                   "snippet": excerpts.joined(separator: "\n")]
        if let date = published as? String, !date.isEmpty { row["published"] = String(date.prefix(40)) }
        return row
    }

    private static func cleanSearchText(_ value: String) -> String {
        value.replacingOccurrences(of: #"<(?:br\b[^>]*|/p)>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func boundedExcerpt(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let prefix = String(text.prefix(limit))
        if let boundary = prefix.ranges(of: #/[.!?](?=\s+\p{Lu})/#).last,
           prefix.distance(from: prefix.startIndex, to: boundary.upperBound) >= limit / 3 {
            return String(prefix[..<boundary.upperBound])
        }
        let wordBoundary = prefix.lastIndex(where: \.isWhitespace) ?? prefix.index(before: prefix.endIndex)
        return String(prefix[..<wordBoundary]) + "…"
    }
}

enum ToolHTTP {
    static func request(_ address: String, query: [String: String] = [:], body: Data? = nil,
                        headers: [String: String] = [:]) async throws -> [String: Any] {
        let response = try await data(url(address, query: query), body: body, headers: headers)
        guard let json = try JSONSerialization.jsonObject(with: response) as? [String: Any] else {
            throw SuperGemError("Сервис вернул неверный формат данных.")
        }
        return json
    }

    static func url(_ address: String, query: [String: String]) throws -> URL {
        var components = URLComponents(string: address)
        if !query.isEmpty {
            components?.queryItems = query.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url else { throw SuperGemError("Некорректный адрес сервиса.") }
        return url
    }

    static func data(_ url: URL, body: Data? = nil, headers: [String: String] = [:]) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("SuperGemDesktop/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let options = URLSessionConfiguration.ephemeral
        options.urlCache = nil
        options.httpCookieStorage = nil
        options.urlCredentialStorage = nil
        options.timeoutIntervalForResource = 20
        let session = URLSession(configuration: options, delegate: ToolNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw SuperGemError("Сервис \(url.host ?? "") вернул HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        return data
    }
}
