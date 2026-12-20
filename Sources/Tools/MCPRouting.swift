import Foundation

// A plan is bound to the exact endpoint and generation of its credentials.
// A chat response cannot introduce servers or grant access to new commands.
enum MCPRoute: Equatable {
    case manual(String, UUID)
    case skill(SkillServer)

    var server: String {
        switch self {
        case .manual(let name, _): return name
        case .skill(let server): return server.name
        }
    }
}

struct MCPCommand {
    let route: MCPRoute
    let name: String
    let description: String
    let schema: [String: Any]
    let typed: ToolSpec?
}

struct PendingMCPCall {
    let command: MCPCommand
    let arguments: [String: Any]
    let destination: String
    let revision: UUID
}

extension ToolHub {
    /// Discover schemas only. User text is never included in an implicit list request.
    /// Ambiguous mentions leave the choice to the explicit, bounded mcp_list tool.
    func serverForDiscovery(question: String, pinned: ToolGroup?) -> String? {
        guard mcpEnabled, pinned == nil || pinned == .mcp else { return nil }
        let names = mcp.enabledNames.filter { genericMCPRoute($0) != nil }
        if pinned == .mcp && names.count == 1 { return names.first }
        func mentions(_ value: String) -> Bool {
            let pattern = #"(?<![\p{L}\d_])"# + NSRegularExpression.escapedPattern(for: value) + #"(?![\p{L}\d_])"#
            return question.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        guard !names.isEmpty, pinned == .mcp || mentions("MCP") else { return nil }
        let matches = names.filter(mentions)
        return matches.count == 1 ? matches.first : nil
    }

    func genericMCPRoute(_ name: String) -> MCPRoute? {
        guard mcpEnabled else { return nil }
        let matching = Set(skillServers.filter { $0.name == name })
        if let id = mcp.approvalIdentity(server: name) {
            guard matching.isEmpty else { return nil }
            return .manual(name, id)
        }
        guard matching.count == 1, let server = matching.first,
              genericSkillServers.contains(server), isApproved(server) else { return nil }
        return .skill(server)
    }

    private func valid(_ command: MCPCommand) -> Bool {
        guard genericMCPRoute(command.route.server) == command.route else { return false }
        if case .manual(_, let id) = command.route {
            return mcp.discoveredTools.contains { $0.serverID == id && $0.name == command.name }
        }
        return true
    }

    var typedMCPTools: [ToolSpec] {
        discovered.keys.sorted().flatMap { discovered[$0, default: []] }
            .filter(valid).compactMap(\.typed)
    }

    // Make small catalogs from a live session usable without another round trip.
    // Large servers stay behind mcp_list so they cannot crowd out the conversation.
    func exposeCachedLocalTools() {
        guard mcpEnabled, discovered.isEmpty else { return }
        let tools = mcp.discoveredTools
        guard tools.count <= 4 else { return }
        var budget = 1_800
        for tool in tools {
            guard let route = genericMCPRoute(tool.server), route == .manual(tool.server, tool.serverID) else { continue }
            let command = manualCommand(tool, route: route, budget: &budget)
            if command.typed != nil { discovered[tool.server, default: []].append(command) }
        }
    }

    private func manualCommand(_ info: MCPToolDescriptor, route: MCPRoute, budget: inout Int) -> MCPCommand {
        let description = String(info.description.prefix(220))
        var typed: ToolSpec?
        var schema = info.inputSchema
        // JSON Schema identifiers are annotations. Preserve constraints and references.
        schema.removeValue(forKey: "$schema")
        schema.removeValue(forKey: "$id")
        let cost = ((try? toolJSON(schema))?.utf8.count ?? Int.max / 2) + description.utf8.count
        if cost <= budget, (try? SkillSchema.check(schema)) != nil {
            typed = ToolSpec(name: info.modelName, summary: description, schema: schema, isTemporary: true)
            budget -= cost
        }
        return MCPCommand(route: route, name: info.name, description: description, schema: schema, typed: typed)
    }

    func discoverMCP(server: String, query: String?, offset: Int = 0) async throws -> String {
        let revision = permissionRevision
        guard let route = genericMCPRoute(server) else { throw Self.unavailableMCP }
        guard offset >= 0 else { throw SuperGemError("Укажите неотрицательный offset.") }
        let filter = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        func matches(_ name: String, _ detail: String) -> Bool {
            filter.isEmpty || name.localizedStandardContains(filter) || detail.localizedStandardContains(filter)
        }
        let page: [MCPCommand]
        let count: Int
        switch route {
        case .manual:
            let tools = try await mcp.discover(server: server).filter { matches($0.name, $0.description) }
            count = tools.count
            var budget = 3_600
            page = tools.dropFirst(offset).prefix(8).map { manualCommand($0, route: route, budget: &budget) }
        case .skill(let endpoint):
            let token = endpoint.url.scheme?.lowercased() == "https" ? try ToolSecrets.read(skillSecretAccount(endpoint.url)) : nil
            let response = try await MCPHTTP.list(url: endpoint.url, token: token)
            let json = try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any]
            guard let tools = json?["tools"] as? [[String: Any]] else { throw Self.unavailableMCP }
            let commands = tools.compactMap { entry -> MCPCommand? in
                guard let name = entry["name"] as? String, let schema = entry["inputSchema"] as? [String: Any] else { return nil }
                let description = entry["description"] as? String ?? name
                guard matches(name, description) else { return nil }
                return MCPCommand(route: route, name: name, description: String(description.prefix(220)), schema: schema, typed: nil)
            }
            count = commands.count
            page = Array(commands.dropFirst(offset).prefix(8))
        }
        try Task.checkCancellation()
        guard revision == permissionRevision, route == genericMCPRoute(server) else { throw Self.unavailableMCP }
        // Discovery is scoped to the current answer. Only expose the last page.
        discovered = [server: page]
        let records = page.map { command -> [String: Any] in
            var item: [String: Any] = ["name": command.name, "description": command.description]
            if let typed = command.typed { item["function"] = typed.name }
            else {
                let properties = command.schema["properties"] as? [String: Any] ?? [:]
                item["arguments"] = Array(properties.keys.sorted().prefix(24))
                item["required"] = command.schema["required"] as? [String] ?? []
            }
            return item
        }
        let next = min(offset, count) + page.count
        var result: [String: Any] = ["server": server, "tools": records, "truncated": next < count]
        if next < count { result["next_offset"] = next }
        return try toolJSON(result)
    }

    func proposal(for call: ToolCall) throws -> PendingMCPCall? {
        let arguments: [String: Any]
        let command: MCPCommand
        if call.name == "mcp_call" {
            guard let server = call.arguments["server"] as? String, let tool = call.arguments["tool"] as? String,
                  let args = call.arguments["arguments"] as? [String: Any],
                  let selected = discovered[server]?.first(where: { $0.name == tool }) else { throw Self.unavailableMCP }
            command = selected
            arguments = args
        } else if let selected = discovered.values.joined().first(where: { $0.typed?.name == call.name }) {
            command = selected
            arguments = call.arguments
        } else { return nil }
        guard valid(command) else { throw Self.unavailableMCP }
        if (try? SkillSchema.check(command.schema)) != nil {
            try SkillSchema.validate(arguments, against: command.schema, path: command.name)
        }
        let destination: String
        switch command.route {
        case .manual(let name, _): destination = mcp.summary(server: name) ?? name
        case .skill(let server): destination = server.displayEndpoint
        }
        return PendingMCPCall(command: command, arguments: arguments, destination: destination, revision: permissionRevision)
    }

    func executeApproved(_ approval: PendingMCPCall) async throws -> String {
        let command = approval.command
        try Task.checkCancellation()
        guard approval.revision == permissionRevision, valid(command) else { throw Self.unavailableMCP }
        let result: String
        switch command.route {
        case .manual(let name, let id):
            result = try await mcp.call(server: name, tool: command.name, arguments: approval.arguments, expectedServerID: id)
        case .skill(let endpoint):
            result = try await callSkillMCP(endpoint, tool: command.name, arguments: approval.arguments)
        }
        try Task.checkCancellation()
        guard approval.revision == permissionRevision, genericMCPRoute(command.route.server) == command.route else { throw Self.unavailableMCP }
        return try SkillToolOutput.mcp(result).text
    }

    private static var unavailableMCP: SuperGemError {
        SuperGemError("Команда недоступна. Проверь подключение и запроси актуальные команды через mcp_list.")
    }
}
