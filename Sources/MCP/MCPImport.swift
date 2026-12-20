import Foundation

struct MCPImportCandidate: Identifiable {
    var id: String { name }
    let name: String
    let url: URL
    let token: String?

    var endpoint: String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.query = nil
        return parts?.string ?? url.host ?? ""
    }
}

struct MCPImportPreview: Identifiable {
    let id = UUID()
    let candidates: [MCPImportCandidate]
    let skipped: [String]
}

@MainActor
enum MCPImport {
    static func read(_ file: URL) throws -> MCPImportPreview {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let stream = try FileHandle(forReadingFrom: file)
        defer { try? stream.close() }
        let limit = 256 * 1024
        let data = try stream.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw SuperGemError("Файл настроек MCP превышает 256 КБ.") }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> MCPImportPreview {
        guard let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = document["mcpServers"] as? [String: Any] else {
            throw SuperGemError("Файл должен содержать объект mcpServers.")
        }
        guard servers.count <= 100 else { throw SuperGemError("В файле MCP больше 100 серверов.") }

        var candidates: [MCPImportCandidate] = []
        var skipped: [String] = []
        var names = Set<String>()
        for (originalName, entry) in servers.sorted(by: { $0.key < $1.key }) {
            let name = originalName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard MCPManager.validName(name) else {
                skipped.append("Запись с недопустимым именем.")
                continue
            }
            do {
                let candidate = try candidate(name: name, entry: entry)
                guard names.insert(name.lowercased()).inserted else {
                    skipped.append(name + " — повторяющееся имя")
                    continue
                }
                candidates.append(candidate)
            } catch {
                skipped.append(name + " — " + error.localizedDescription)
            }
        }
        return MCPImportPreview(candidates: candidates, skipped: skipped)
    }

    private static func candidate(name: String, entry: Any) throws -> MCPImportCandidate {
        guard let config = entry as? [String: Any] else { throw SuperGemError("некорректная запись") }
        if config["command"] != nil || config["args"] != nil || config["env"] != nil {
            throw SuperGemError("настройки запуска программ")
        }
        let type = config["type"] as? String ?? config["transport"] as? String
        if let type, !["http", "streamable-http", "streamableHttp"].contains(type) {
            throw SuperGemError("неподдерживаемый тип подключения")
        }
        guard let value = config["url"] as? String, !value.contains("${"), let url = URL(string: value),
              validMCPEndpoint(url) else {
            throw SuperGemError("неподдерживаемый адрес")
        }
        var token: String?
        if let headerConfig = config["headers"] {
            guard let headers = headerConfig as? [String: String] else {
                throw SuperGemError("некорректные HTTP-заголовки")
            }
            if !headers.isEmpty {
                guard headers.count == 1, let authorization = headers.first,
                      authorization.key.caseInsensitiveCompare("Authorization") == .orderedSame,
                      authorization.value.prefix(7).lowercased() == "bearer ",
                      url.scheme?.lowercased() == "https" else {
                    throw SuperGemError("допустим только заголовок Authorization Bearer для HTTPS")
                }
                let value = String(authorization.value.dropFirst(7))
                guard !value.contains("${"), MCPHTTPTransport.validToken(value) else {
                    throw SuperGemError("некорректный токен Bearer")
                }
                token = value
            }
        }
        return MCPImportCandidate(name: name, url: url, token: token)
    }
}
