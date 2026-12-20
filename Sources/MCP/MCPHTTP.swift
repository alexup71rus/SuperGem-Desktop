import Foundation
import Security

func validMCPEndpoint(_ url: URL) -> Bool {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let host = parts.host?.lowercased(), !host.isEmpty,
          parts.user == nil, parts.password == nil, parts.fragment == nil,
          !url.absoluteString.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
        return false
    }
    if let port = parts.port, !(1...65535).contains(port) { return false }
    if parts.scheme?.lowercased() == "https" { return true }
    return parts.scheme?.lowercased() == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
}

enum ToolSecrets {
    private static let service = (Bundle.main.bundleIdentifier ?? "com.khodyrev.supergemdesktop.dev") + ".tools"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func get(_ account: String) -> String? {
        try? read(account)
    }

    static func read(_ account: String) throws -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data,
              let value = String(data: bytes, encoding: .utf8) else {
            throw SuperGemError("Не удалось прочитать токен из Связки ключей.")
        }
        return value
    }

    static func set(_ value: String?, account: String) throws {
        let request = query(account)
        if let value {
            let data = Data(value.utf8)
            let status = SecItemUpdate(request as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecSuccess { return }
            if status == errSecItemNotFound {
                var newItem = request
                newItem[kSecValueData as String] = data
                if SecItemAdd(newItem as CFDictionary, nil) == errSecSuccess { return }
            }
        } else {
            let status = SecItemDelete(request as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound { return }
        }
        throw SuperGemError("Не удалось обновить токен в Связке ключей.")
    }
}

final class ToolNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
enum MCPHTTP {
    static func list(url: URL, token: String?) async throws -> String {
        try await withConnection(url: url, token: token) { connection in
            try toolJSON(["tools": try await connection.list()])
        }
    }

    static func call(url: URL, token: String?, name: String, args: [String: Any]) async throws -> String {
        try await withConnection(url: url, token: token) { connection in
            try toolJSON(try await connection.call(name, arguments: args))
        }
    }

    private static func withConnection(url: URL, token: String?,
                                       operation: (MCPConnection) async throws -> String) async throws -> String {
        let connection = MCPConnection(transport: try MCPHTTPTransport(url: url, token: token))
        do {
            let result = try await operation(connection)
            await connection.finish()
            return result
        } catch {
            if Task.isCancelled {
                connection.stop()
            } else {
                await connection.finish()
            }
            throw error
        }
    }
}

@MainActor
final class MCPHTTPTransport {
    private let http: URLSession
    private let url: URL
    private let token: String?
    private var version: String?
    private var sessionID: String?
    private(set) var isUsable = true
    private(set) var toolsRevision = 0

    init(url: URL, token: String?) throws {
        guard validMCPEndpoint(url) else {
            throw SuperGemError("Укажите HTTPS-адрес или адрес HTTP на этом Mac.")
        }
        if let token {
            guard url.scheme?.lowercased() == "https" else {
                throw SuperGemError("Токен MCP можно передавать только по HTTPS.")
            }
            guard Self.validToken(token) else { throw SuperGemError("Недопустимый формат токена Bearer.") }
        }
        self.url = url
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 35
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if url.scheme?.lowercased() == "http" {
            config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        }
        http = URLSession(configuration: config, delegate: ToolNoRedirect(), delegateQueue: nil)
    }

    static func validToken(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 16_384
            && token.utf8.allSatisfy { (33...126).contains($0) }
    }

    func setProtocolVersion(_ version: String) { self.version = version }

    private func makeRequest(_ method: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "MCP-Session-Id") }
        return request
    }

    func finish() async {
        if isUsable && sessionID != nil, !Task.isCancelled {
            var request = makeRequest("DELETE")
            request.timeoutInterval = 2
            if let (bytes, _) = try? await http.bytes(for: request) { bytes.task.cancel() }
        }
        stop()
    }

    func stop() {
        isUsable = false
        http.invalidateAndCancel()
    }

    func request(_ method: String, parameters: [String: Any]) async throws -> [String: Any] {
        let id = UUID().uuidString
        do {
            guard let result = try await post(MCPMessage.request(method, parameters: parameters, id: id),
                                              expecting: id, initializing: method == "initialize") else {
                throw SuperGemError("Сервер MCP не вернул ответ на запрос.")
            }
            return result
        } catch {
            if isUsable, method != "initialize",
               Task.isCancelled || (error as? URLError)?.code == .timedOut {
                Task {
                    _ = try? await post(MCPMessage.request("notifications/cancelled",
                                                           parameters: ["requestId": id], id: nil))
                }
            }
            if Task.isCancelled { throw CancellationError() }
            if let urlError = error as? URLError {
                if urlError.code == .timedOut { throw SuperGemError("Сервер MCP не ответил вовремя.") }
                if urlError.code == .cancelled { throw SuperGemError("Соединение MCP закрыто.") }
                throw SuperGemError("Не удалось подключиться к серверу MCP (\(urlError.errorCode)).")
            }
            throw error
        }
    }

    func notify(_ method: String) async throws {
        _ = try await post(MCPMessage.request(method, parameters: [:], id: nil))
    }

    @discardableResult
    private func post(_ message: [String: Any], expecting id: String? = nil,
                      initializing: Bool = false) async throws -> [String: Any]? {
        try Task.checkCancellation()
        guard isUsable else { throw SuperGemError("Соединение MCP закрыто.") }
        var request = makeRequest("POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try MCPMessage.encode(message)
        var stream = MCPStreamState()
        if let result = try await receive(request, expecting: id, initializing: initializing, stream: &stream) {
            return result
        }
        guard let id else { return nil }
        // A primed SSE stream may close before the RPC finishes. Resume its read
        // cursor without submitting the original tool call a second time.
        for _ in 0..<4 {
            guard let lastEvent = stream.lastEventID else { break }
            guard ContinuousClock.now.advanced(by: stream.retryDelay) < stream.deadline else {
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: stream.retryDelay)
            var resume = makeRequest("GET")
            resume.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            resume.setValue(lastEvent, forHTTPHeaderField: "Last-Event-ID")
            let remaining = ContinuousClock.now.duration(to: stream.deadline).components
            resume.timeoutInterval = max(0.1, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
            if let result = try await receive(resume, expecting: id, stream: &stream) { return result }
        }
        return nil
    }

    private func receive(_ request: URLRequest, expecting id: String?, initializing: Bool = false,
                         stream: inout MCPStreamState) async throws -> [String: Any]? {
        let (bytes, response) = try await http.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else {
            throw SuperGemError("Нет ответа сервера MCP.")
        }
        if response.statusCode == 404 && sessionID != nil && !initializing {
            stop()
            throw SuperGemError("Сеанс MCP завершён сервером. Следующий запрос откроет новый сеанс.")
        }
        guard (200..<300).contains(response.statusCode) else {
            if (300..<400).contains(response.statusCode) {
                throw SuperGemError("Сервер MCP перенаправил запрос. Укажите конечный адрес.")
            }
            throw SuperGemError("Сервер MCP вернул HTTP \(response.statusCode).")
        }
        guard let id else { return nil }
        guard response.expectedContentLength <= Int64(MCPMessage.maximumBytes - stream.receivedBytes) else {
            throw MCPMessage.tooLarge
        }
        if initializing, let session = response.value(forHTTPHeaderField: "Mcp-Session-Id") {
            guard session.utf8.count <= 1024, !session.isEmpty,
                  session.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw SuperGemError("Сервер MCP вернул неверный идентификатор сеанса.")
            }
            sessionID = session
        }
        switch response.mimeType?.lowercased() {
        case "application/json":
            var data = Data()
            for try await byte in bytes {
                guard data.count < MCPMessage.maximumBytes else { throw MCPMessage.tooLarge }
                data.append(byte)
            }
            let message = try MCPMessage.decode(data)
            guard message["id"] as? String == id else {
                throw SuperGemError("Сервер MCP ответил на другой запрос.")
            }
            return try MCPMessage.result(message)
        case "text/event-stream":
            var parser = MCPSSEParser()
            while true {
                let event: Data?
                do {
                    event = try await parser.next(from: bytes, stream: &stream)
                } catch let error as URLError where error.code == .networkConnectionLost && stream.lastEventID != nil {
                    return nil
                }
                guard let event else { return nil }
                if let result = try await handleEvent(event, id: id) { return result }
            }
        default:
            throw SuperGemError("Неподдерживаемый тип ответа сервера MCP.")
        }
    }

    private func handleEvent(_ data: Data, id: String) async throws -> [String: Any]? {
        let message = try MCPMessage.decode(data)
        if message["method"] == nil, message["id"] as? String == id { return try MCPMessage.result(message) }
        if message["method"] as? String == "notifications/tools/list_changed", message["id"] == nil {
            toolsRevision += 1
        } else if let reply = MCPMessage.reply(to: message) {
            _ = try await post(reply)
        }
        return nil
    }
}

private struct MCPStreamState {
    let deadline = ContinuousClock.now.advanced(by: .seconds(35))
    var retryDelay: Duration = .milliseconds(500)
    var lastEventID: String?
    var receivedBytes = 0
}

private struct MCPSSEParser {
    private var skipLineFeed = false
    private var firstLine = true
    private var line = Data()
    private var event = Data()
    private var hasData = false
    private var pendingID: String?
    private var iterator: URLSession.AsyncBytes.Iterator?

    mutating func next(from bytes: URLSession.AsyncBytes, stream: inout MCPStreamState) async throws -> Data? {
        var reader = iterator ?? bytes.makeAsyncIterator()
        while let byte = try await reader.next() {
            stream.receivedBytes += 1
            guard stream.receivedBytes <= MCPMessage.maximumBytes else { throw MCPMessage.tooLarge }
            if byte == 10 || byte == 13 || stream.receivedBytes.isMultiple(of: 1024),
               ContinuousClock.now >= stream.deadline {
                throw URLError(.timedOut)
            }
            if let data = push(byte, stream: &stream) {
                iterator = reader
                return data
            }
        }
        return nil
    }

    private mutating func push(_ byte: UInt8, stream: inout MCPStreamState) -> Data? {
        if skipLineFeed {
            skipLineFeed = false
            if byte == 10 { return nil }
        }
        if byte == 13 { skipLineFeed = true }
        guard byte == 10 || byte == 13 else {
            line.append(byte)
            return nil
        }
        return endLine(stream: &stream)
    }

    private mutating func endLine(stream: inout MCPStreamState) -> Data? {
        if firstLine {
            firstLine = false
            if line.starts(with: [0xEF, 0xBB, 0xBF]) { line.removeFirst(3) }
        }
        defer { line.removeAll(keepingCapacity: true) }
        if line.isEmpty {
            if let pendingID {
                stream.lastEventID = pendingID.isEmpty ? nil : pendingID
                self.pendingID = nil
            }
            defer {
                event.removeAll(keepingCapacity: true)
                hasData = false
            }
            // Servers may send an empty data event to prime an SSE stream.
            return hasData && !event.isEmpty ? event : nil
        }
        if let field = fieldValue("data") {
            if hasData { event.append(10) }
            event.append(contentsOf: field)
            hasData = true
        } else if let field = fieldValue("id"), field.count <= 1024,
                  field.allSatisfy({ (33...126).contains($0) }) {
            pendingID = String(decoding: field, as: UTF8.self)
        } else if let field = fieldValue("retry"), !field.isEmpty,
                  field.allSatisfy({ (48...57).contains($0) }) {
            let milliseconds = Int64(String(decoding: field, as: UTF8.self)) ?? Int64.max
            stream.retryDelay = .milliseconds(min(milliseconds, 35_000))
        }
        return nil
    }

    private func fieldValue(_ name: String) -> Data? {
        if line.elementsEqual(name.utf8) { return Data() }
        guard line.starts(with: (name + ":").utf8) else { return nil }
        let value = line.dropFirst(name.utf8.count + 1)
        return value.first == 32 ? value.dropFirst() : value
    }
}
