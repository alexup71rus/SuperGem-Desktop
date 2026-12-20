import Combine
import CryptoKit
import Foundation

struct DesktopMCPServer: Codable, Identifiable {
    var id = UUID()
    let credentialID: UUID
    let name: String
    let url: URL
    var enabled = false
    var hasToken = false

    var secretAccount: String { "mcp." + credentialID.uuidString }
    var displayEndpoint: String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.query = nil
        return parts?.string ?? url.host ?? ""
    }

    var approvalContext: String {
        var context = displayEndpoint
        if URLComponents(url: url, resolvingAgainstBaseURL: false)?.query != nil {
            context += " (с параметрами URL)"
        }
        return context
    }
}

struct MCPToolDescriptor {
    let server: String
    let serverID: UUID
    let name: String
    let modelName: String
    let description: String
    let inputSchema: [String: Any]

    init(server: DesktopMCPServer, entry: [String: Any]) {
        self.server = server.name
        serverID = server.id
        name = entry["name"] as? String ?? ""
        let serverPart = Self.slug(server.name, limit: 16)
        let toolPart = Self.slug(name, limit: 29)
        let stem = "mcp_" + serverPart + "__" + toolPart
        // Short, readable names matter for small local models. Hash only lossy conversions.
        if server.name == serverPart, name == toolPart, !serverPart.contains("__"), !name.contains("__") {
            modelName = stem
        } else {
            let hashInput = Data((server.credentialID.uuidString + ":" + name).utf8)
            let digest = SHA256.hash(data: hashInput).prefix(6).map { String(format: "%02x", $0) }.joined()
            modelName = stem + "_" + digest
        }
        let details = entry["description"] as? String ?? entry["title"] as? String ?? name
        description = "[\(server.name)] \(String(details.prefix(2_000)))"
        inputSchema = entry["inputSchema"] as? [String: Any] ?? [:]
    }

    private static func slug(_ string: String, limit: Int) -> String {
        let bytes = string.utf8.prefix(limit).map { byte -> UInt8 in
            if (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) { return byte }
            return 95
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

@MainActor
final class MCPManager: ObservableObject {
    @Published private(set) var servers: [DesktopMCPServer]
    @Published private var toolsByServer: [UUID: [MCPToolDescriptor]] = [:]
    private var connections: [UUID: MCPConnection] = [:]
    private var discoveryRevisions: [UUID: Int] = [:]
    private var stopped = false
    private let defaults: UserDefaults
    private let storageKey = "supergem.desktop.mcpServers.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        servers = defaults.data(forKey: storageKey)
            .flatMap { try? JSONDecoder().decode([DesktopMCPServer].self, from: $0) }?
            .filter { Self.validName($0.name) && validMCPEndpoint($0.url) } ?? []
    }

    var enabledNames: [String] { servers.filter(\.enabled).map(\.name) }

    var discoveredTools: [MCPToolDescriptor] {
        servers.filter(\.enabled).flatMap { server -> [MCPToolDescriptor] in
            guard let connection = connections[server.id], connection.isUsable,
                  discoveryRevisions[server.id] == connection.toolsRevision else { return [] }
            return toolsByServer[server.id] ?? []
        }
    }

    func approvalIdentity(server: String) -> UUID? {
        servers.first { $0.enabled && $0.name == server }?.id
    }

    func summary(server: String) -> String? {
        servers.first { $0.enabled && $0.name == server }?.approvalContext
    }

    func discover(server: String) async throws -> [MCPToolDescriptor] {
        try await discoverEntries(server: server).descriptors
    }

    func list(server: String) async throws -> String {
        try toolJSON(["tools": try await discoverEntries(server: server).entries])
    }

    func call(server: String, tool: String, arguments: [String: Any],
              expectedServerID: UUID? = nil) async throws -> String {
        let config = try enabledServer(server, expectedID: expectedServerID)
        let connection = try connection(for: config)
        defer { invalidateIfNeeded(config.id, connection: connection) }
        return try toolJSON(try await connection.call(tool, arguments: arguments))
    }

    private func discoverEntries(server: String) async throws -> (entries: [[String: Any]], descriptors: [MCPToolDescriptor]) {
        let config = try enabledServer(server)
        let connection = try connection(for: config)
        defer { invalidateIfNeeded(config.id, connection: connection) }
        let revision = connection.toolsRevision
        let entries = try await connection.list()
        guard approvalIdentity(server: server) == config.id else {
            throw SuperGemError("Настройки сервера MCP изменились. Запросите инструменты снова.")
        }
        let descriptors = entries.map { MCPToolDescriptor(server: config, entry: $0) }
        if revision == connection.toolsRevision {
            discoveryRevisions[config.id] = revision
            toolsByServer[config.id] = descriptors
        }
        return (entries, descriptors)
    }

    private func enabledServer(_ name: String, expectedID: UUID? = nil) throws -> DesktopMCPServer {
        guard !stopped, let server = servers.first(where: { $0.enabled && $0.name == name }) else {
            throw SuperGemError("Сервер MCP «\(name)» выключен или отсутствует.")
        }
        if let expectedID, expectedID != server.id {
            throw SuperGemError("Настройки сервера MCP изменились. Подтвердите новый вызов.")
        }
        return server
    }

    private func makeConnection(for server: DesktopMCPServer) throws -> MCPConnection {
        let token = server.hasToken ? try ToolSecrets.read(server.secretAccount) : nil
        if server.hasToken && token == nil {
            throw SuperGemError("Токен MCP отсутствует в Связке ключей. Обновите настройки сервера.")
        }
        return MCPConnection(transport: try MCPHTTPTransport(url: server.url, token: token))
    }

    private func connection(for server: DesktopMCPServer) throws -> MCPConnection {
        if let connection = connections[server.id], connection.isUsable { return connection }
        invalidate(server.id)
        let connection = try makeConnection(for: server)
        connections[server.id] = connection
        return connection
    }

    private func invalidateIfNeeded(_ id: UUID, connection: MCPConnection) {
        guard connections[id] === connection else { return }
        if !connection.isUsable {
            invalidate(id)
        } else if discoveryRevisions[id] != connection.toolsRevision {
            discoveryRevisions[id] = nil
            toolsByServer[id] = nil
        }
    }

    private func invalidate(_ id: UUID) {
        connections.removeValue(forKey: id)?.stop()
        discoveryRevisions[id] = nil
        toolsByServer[id] = nil
    }

    func shutdown() {
        stopped = true
        for connection in connections.values { connection.stop() }
        connections.removeAll()
        discoveryRevisions.removeAll()
        toolsByServer.removeAll()
    }

    func setEnabled(_ enabled: Bool, id: UUID) {
        guard let index = servers.firstIndex(where: { $0.id == id }), servers[index].enabled != enabled else { return }
        invalidate(id)
        var server = servers[index]
        server.id = UUID()
        server.enabled = enabled
        servers[index] = server
        save()
    }

    func check(id: UUID) async throws -> [MCPToolDescriptor] {
        guard !stopped, let config = servers.first(where: { $0.id == id }) else {
            throw SuperGemError("Сервер MCP отсутствует.")
        }
        if config.enabled { return try await discover(server: config.name) }
        let connection = try connection(for: config)
        defer {
            if connections[id] === connection { invalidate(id) }
        }
        do {
            let entries = try await connection.list()
            guard servers.contains(where: { $0.id == id }) else {
                throw SuperGemError("Настройки сервера MCP изменились. Повторите проверку.")
            }
            await connection.finish()
            return entries.map { MCPToolDescriptor(server: config, entry: $0) }
        } catch {
            if !Task.isCancelled { await connection.finish() }
            throw error
        }
    }

    func update(id: UUID?, name: String, address: String, token: String?) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validName(name) else {
            throw SuperGemError("Введите имя сервера длиной до 80 символов.")
        }
        guard !servers.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw SuperGemError("Сервер с таким именем уже есть.")
        }
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address), validMCPEndpoint(url) else {
            throw SuperGemError("Укажите полный HTTPS-адрес или адрес HTTP на этом Mac.")
        }
        let old = id.flatMap { value in servers.first { $0.id == value } }
        if id != nil && old == nil {
            throw SuperGemError("Настройки сервера уже изменились. Откройте редактор снова.")
        }
        if let old, old.name == name, old.url == url, token == nil { return }
        let credentialID = old?.credentialID ?? UUID()
        var new = DesktopMCPServer(credentialID: credentialID, name: name, url: url,
                                   enabled: old?.enabled ?? false, hasToken: old?.hasToken ?? false)
        if let token {
            let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.isEmpty || (url.scheme?.lowercased() == "https" && MCPHTTPTransport.validToken(value)) else {
                throw SuperGemError("Укажите корректный токен Bearer для HTTPS.")
            }
            if !value.isEmpty || new.hasToken {
                try ToolSecrets.set(value.isEmpty ? nil : value, account: new.secretAccount)
            }
            new.hasToken = !value.isEmpty
        } else if let old, old.url != url, old.hasToken {
            try ToolSecrets.set(nil, account: new.secretAccount)
            new.hasToken = false
        }
        if let id, let index = servers.firstIndex(where: { $0.id == id }) {
            invalidate(id)
            servers[index] = new
        } else {
            servers.append(new)
        }
        save()
    }

    func remove(id: UUID) throws {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        if server.hasToken { try ToolSecrets.set(nil, account: server.secretAccount) }
        invalidate(id)
        servers.removeAll { $0.id == id }
        save()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(servers), forKey: storageKey)
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 80
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}
