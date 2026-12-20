import Foundation
import Darwin

struct WebArticle: Sendable {
    let url: URL
    let title: String
    let text: String
    static let maxBytes = 4 * 1024 * 1024

    static func budget(_ limit: Int) -> Int { min(18_000, max(1_600, limit * 5 / 4)) }

    /// Keep a lead and excerpts throughout a long article, including the conclusion.
    /// Pass whole paragraphs where possible so tables and short headings stay intact.
    func evidence(bytes: Int) throws -> String {
        let shortened = text.utf8.count > bytes
        let snippet = shortened ? Self.excerpts(text, bytes: bytes) : text
        return try toolJSON(["provider": shortened ? "Страница · выдержки" : "Страница",
                             "results": [["url": url.absoluteString, "title": title, "snippet": snippet]]])
    }

    static func excerpts(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let parts = text.split(whereSeparator: \.isNewline).map(String.init)
        var selected = Set<Int>()
        var remaining = bytes
        func take(_ index: Int) {
            let cost = parts[index].utf8.count + 1
            if cost <= remaining, selected.insert(index).inserted { remaining -= cost }
        }
        for i in parts.indices.prefix(2) { take(i) }
        if let last = parts.indices.last { take(last) }
        for i in parts.indices where parts[i].utf8.count < 90 && remaining > bytes / 2 {
            take(i)
        }
        // Spread the rest across sections before filling gaps from the beginning.
        var stride = parts.count / 2
        while stride > 0 {
            for i in Swift.stride(from: stride, to: parts.count, by: stride) { take(i) }
            stride /= 2
        }
        if remaining > bytes / 2 {
            // Long unbroken paragraphs need a word boundary instead.
            let words = text.split(whereSeparator: \.isWhitespace)
            var output = [Substring]()
            var space = bytes
            for word in words {
                guard word.utf8.count + 1 <= space else { break }
                space -= word.utf8.count + 1
                output.append(word)
            }
            if !output.isEmpty { return output.joined(separator: " ") }
            return String(decoding: text.utf8.prefix(max(0, bytes - 3)), as: UTF8.self)
        }
        return selected.sorted().map { parts[$0] }.joined(separator: "\n")
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    static func fetch(_ url: URL) async throws -> Self {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var target = url
        for _ in 0...4 {
            try Task.checkCancellation()
            let host = try publicHost(target)
            try await checkAddresses(host)
            try Task.checkCancellation()
            var request = URLRequest(url: target)
            request.setValue("text/html, application/xhtml+xml, text/plain", forHTTPHeaderField: "Accept")
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw SuperGemError("Сайт не вернул страницу.") }
            if [301, 302, 303, 307, 308].contains(http.statusCode),
               let location = http.value(forHTTPHeaderField: "Location"),
               let next = URL(string: location, relativeTo: target)?.absoluteURL {
                target = next
                continue
            }
            guard http.statusCode == 200 else {
                throw SuperGemError("Сайт вернул HTTP \(http.statusCode). Содержимое страницы недоступно.")
            }
            let mime = response.mimeType?.lowercased() ?? ""
            guard ["text/html", "application/xhtml+xml", "text/plain"].contains(mime) else {
                throw SuperGemError("По ссылке нет текстовой или HTML-страницы.")
            }
            let tooLarge = SuperGemError("Страница больше 4 МБ. Вставьте нужный фрагмент в чат.")
            guard response.expectedContentLength <= maxBytes else { throw tooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maxBytes else { throw tooLarge }
                if data.count.isMultiple(of: 16384) { try Task.checkCancellation() }
                data.append(byte)
            }
            try Task.checkCancellation()
            let encoding = response.textEncodingName?.lowercased()
            let input = String(data: data, encoding: .utf8) ??
                String(data: data, encoding: encoding == "windows-1251" ? .windowsCP1251 : .isoLatin1)
            guard let input, !input.contains("\0") else { throw SuperGemError("Страница не содержит читаемого текста.") }
            let page: (title: String, text: String)
            if mime == "text/plain" { page = (host, input.trimmingCharacters(in: .whitespacesAndNewlines)) }
            else { page = try ArticleText.extract(input) }
            guard !page.text.isEmpty else { throw SuperGemError("Нет доступного текста. Вставьте статью в чат.") }
            return Self(url: target, title: page.title.isEmpty ? host : String(page.title.prefix(240)), text: page.text)
        }
        throw SuperGemError("Слишком много перенаправлений при чтении страницы.")
    }

    static func publicHost(_ url: URL) throws -> String {
        var ip = in_addr()
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, url.absoluteString.utf8.count <= 4096,
              let host = url.host?.lowercased(), host.contains("."), !host.hasSuffix("."),
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              ![".local", ".localhost", ".internal", ".lan", ".home.arpa"].contains(where: host.hasSuffix),
              inet_aton(host, &ip) == 0 else {
            throw SuperGemError("Для чтения нужна публичная HTTPS-ссылка на сайт без логина и пароля.")
        }
        return host
    }

    private static func checkAddresses(_ host: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            var head: UnsafeMutablePointer<addrinfo>?
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            guard getaddrinfo(host, "443", &hints, &head) == 0, let head else {
                throw SuperGemError("Не удалось найти сайт. Проверьте адрес и подключение к интернету.")
            }
            defer { freeaddrinfo(head) }
            var current: UnsafeMutablePointer<addrinfo>? = head
            while let address = current?.pointee {
                guard let socket = address.ai_addr, isPublic(socket) || usesSyntheticDNSRoute(socket) else {
                    throw SuperGemError("Чтение страниц в локальной сети недоступно.")
                }
                current = address.ai_next
            }
        }.value
    }

    // Some macOS tunnels map public names to 198.18.0.0/15. Never open this range on a LAN.
    private static func usesSyntheticDNSRoute(_ target: UnsafePointer<sockaddr>) -> Bool {
        guard Int32(target.pointee.sa_family) == AF_INET else { return false }
        func ipv4(_ socket: UnsafePointer<sockaddr>) -> UInt32 {
            socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr.bigEndian }
        }
        let destination = ipv4(target)
        guard syntheticIPv4(destination) else { return false }
        // A connected UDP socket selects the system route without sending a datagram.
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var source = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard Darwin.connect(descriptor, target, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0,
              withUnsafeMutablePointer(to: &source, { pointer in
                  pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &size) }
              }) == 0, Int32(source.sin_family) == AF_INET else { return false }
        let local = source.sin_addr.s_addr.bigEndian
        guard syntheticIPv4(local), local != destination else { return false }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let head = interfaces else { return false }
        defer { freeifaddrs(head) }
        let required = UInt32(IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let item = cursor?.pointee {
            defer { cursor = item.ifa_next }
            guard let address = item.ifa_addr, Int32(address.pointee.sa_family) == AF_INET,
                  item.ifa_flags & required == required, ipv4(address) == local else { continue }
            if String(cString: item.ifa_name).hasPrefix("utun") { return true }
        }
        return false
    }

    static func syntheticIPv4(_ address: UInt32) -> Bool {
        address & 0xFFFE_0000 == 0xC612_0000
    }

    private static func isPublic(_ address: UnsafePointer<sockaddr>) -> Bool {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            var raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            return withUnsafeBytes(of: &raw) { p in
                isPublicIPv4(p[0], p[1])
            }
        case AF_INET6:
            var raw = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return withUnsafeBytes(of: &raw) { p in
                if p.prefix(10).allSatisfy({ $0 == 0 }), p[10] == 255, p[11] == 255 {
                    return isPublicIPv4(p[12], p[13])
                }
                if p.prefix(12).elementsEqual([0, 100, 255, 155, 0, 0, 0, 0, 0, 0, 0, 0]) {
                    return isPublicIPv4(p[12], p[13])
                }
                return p[0] & 0xe0 == 0x20
            }
        default: return false
        }
    }

    static func isPublicIPv4(_ first: UInt8, _ second: UInt8) -> Bool {
        first > 0 && first < 224 && first != 10 && first != 127 &&
        !(first == 100 && (64...127).contains(second)) && !(first == 169 && second == 254) &&
        !(first == 172 && (16...31).contains(second)) && !(first == 192 && second == 168) &&
        !(first == 198 && (18...19).contains(second))
    }
}
