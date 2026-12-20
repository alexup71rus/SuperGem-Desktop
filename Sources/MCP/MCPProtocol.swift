import Foundation

enum MCPMessage {
    static let maximumBytes = 1_048_576

    static func encode(_ message: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(message) else {
            throw SuperGemError("Запрос MCP содержит данные, которые нельзя передать в JSON.")
        }
        let bytes = try JSONSerialization.data(withJSONObject: message)
        guard bytes.count <= maximumBytes else { throw tooLarge }
        return bytes
    }

    static var tooLarge: SuperGemError { SuperGemError("Сообщение MCP превышает 1 МБ.") }

    static func request(_ method: String, parameters: [String: Any], id: String?) -> [String: Any] {
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if !parameters.isEmpty { message["params"] = parameters }
        if let id { message["id"] = id }
        return message
    }

    static func decode(_ data: Data) throws -> [String: Any] {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              message["jsonrpc"] as? String == "2.0" else {
            throw SuperGemError("Сервер MCP вернул неверное сообщение JSON-RPC.")
        }
        return message
    }

    static func result(_ message: [String: Any]) throws -> [String: Any] {
        if let error = message["error"] as? [String: Any] {
            let code = error["code"] as? Int ?? 0
            let detail = error["message"] as? String ?? "Неизвестная ошибка"
            throw SuperGemError("Ошибка MCP (\(code)). \(String(detail.prefix(300)))")
        }
        guard let result = message["result"] as? [String: Any] else {
            throw SuperGemError("Сервер MCP не вернул результат.")
        }
        return result
    }

    static func reply(to request: [String: Any]) -> [String: Any]? {
        guard let method = request["method"] as? String, let id = request["id"],
              id is String || id is NSNumber else { return nil }
        if method == "ping" {
            return ["jsonrpc": "2.0", "id": id, "result": [String: Any]()]
        }
        return ["jsonrpc": "2.0", "id": id,
                "error": ["code": -32601, "message": "Method not supported"]]
    }
}

@MainActor
final class MCPConnection {
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    private let transport: MCPHTTPTransport
    private var initialization: Task<Void, Never>?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var initialized = false
    private var advertisesTools = false

    init(transport: MCPHTTPTransport) {
        self.transport = transport
    }

    var isUsable: Bool { transport.isUsable }
    var toolsRevision: Int { transport.toolsRevision }

    private func ready() async throws {
        try Task.checkCancellation()
        guard !initialized else { return }
        guard isUsable else { throw SuperGemError("Соединение MCP закрыто.") }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                waiters[id] = waiter
                if initialization == nil { initialization = Task { await initialize() } }
            }
        } onCancel: {
            Task { @MainActor in
                guard let waiter = self.waiters.removeValue(forKey: id) else { return }
                waiter.resume(throwing: CancellationError())
                if self.waiters.isEmpty && !self.initialized { self.stop() }
            }
        }
        try Task.checkCancellation()
    }

    private func initialize() async {
        do {
            let result = try await transport.request("initialize", parameters: [
                "protocolVersion": Self.versions[0],
                "capabilities": [String: Any](),
                "clientInfo": ["name": "SuperGem Desktop", "version": "1.0"]
            ])
            guard let version = result["protocolVersion"] as? String, Self.versions.contains(version) else {
                throw SuperGemError("Сервер MCP выбрал неподдерживаемую версию протокола.")
            }
            guard let capabilities = result["capabilities"] as? [String: Any] else {
                throw SuperGemError("Сервер MCP не передал описание возможностей.")
            }
            transport.setProtocolVersion(version)
            advertisesTools = capabilities["tools"] is [String: Any]
            try await transport.notify("notifications/initialized")
            try Task.checkCancellation()
            initialized = true
            completeInitialization(.success(()))
        } catch {
            transport.stop()
            completeInitialization(.failure(error))
        }
    }

    private func completeInitialization(_ result: Result<Void, Error>) {
        let pending = waiters.values
        waiters.removeAll()
        initialization = nil
        for waiter in pending { waiter.resume(with: result) }
    }

    func list() async throws -> [[String: Any]] {
        try await ready()
        guard advertisesTools else { return [] }
        var entries: [[String: Any]] = []
        var cursor: String?
        var visited = Set<String>()
        var names = Set<String>()
        var totalBytes = 0

        repeat {
            let page = try await transport.request("tools/list", parameters: cursor.map { ["cursor": $0] } ?? [:])
            guard let tools = page["tools"] as? [[String: Any]] else {
                throw SuperGemError("Сервер MCP вернул неверный список инструментов.")
            }
            for tool in tools {
                guard let name = tool["name"] as? String, !name.isEmpty, names.insert(name).inserted,
                      let schema = tool["inputSchema"] as? [String: Any], schema["type"] as? String == "object" else {
                    throw SuperGemError("Сервер MCP вернул неверное или повторяющееся описание инструмента.")
                }
                totalBytes += try MCPMessage.encode(tool).count
                guard entries.count < 500, totalBytes <= 4 * MCPMessage.maximumBytes else {
                    throw SuperGemError("Список инструментов MCP превышает допустимый размер.")
                }
                entries.append(tool)
            }
            guard let nextCursor = page["nextCursor"], !(nextCursor is NSNull) else { return entries }
            guard let token = nextCursor as? String, visited.insert(token).inserted else {
                throw SuperGemError("Сервер MCP вернул неверный или повторяющийся курсор списка.")
            }
            guard visited.count < 30 else {
                throw SuperGemError("В списке инструментов MCP больше 30 страниц.")
            }
            cursor = token
        } while cursor != nil
        return entries
    }

    func call(_ name: String, arguments: [String: Any]) async throws -> [String: Any] {
        try await ready()
        guard advertisesTools else { throw SuperGemError("Сервер MCP не предоставляет инструменты.") }
        guard !name.isEmpty else { throw SuperGemError("Укажите имя инструмента MCP.") }
        return try await transport.request("tools/call", parameters: ["name": name, "arguments": arguments])
    }

    func finish() async {
        initialization?.cancel()
        await transport.finish()
    }

    func stop() {
        initialization?.cancel()
        transport.stop()
        completeInitialization(.failure(SuperGemError("Соединение MCP закрыто.")))
    }
}
