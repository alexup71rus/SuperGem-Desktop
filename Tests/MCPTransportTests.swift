import Foundation
import XCTest
@testable import SuperGemDesktop

private struct AssertionFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

final class MCPTransportTests: XCTestCase {
    @MainActor
    private func withServer(_ body: @MainActor (URL) async throws -> Void) async throws {
        let python = URL(fileURLWithPath: "/usr/bin/python3")
        guard FileManager.default.isExecutableFile(atPath: python.path) else {
            throw XCTSkip("The synthetic MCP HTTP fixture requires python3.")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "MCPTransportTests." + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let portFile = folder.appending(path: "port")
        _ = FileManager.default.createFile(atPath: portFile.path, contents: nil)
        let output = try FileHandle(forWritingTo: portFile)
        defer { try? output.close() }
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "MCPHTTPFixture", withExtension: "py"))
        let process = Process()
        process.executableURL = python
        process.arguments = ["-I", "-B", fixture.path]
        process.standardOutput = output
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let port = try await Self.fixturePort(portFile, process: process)
        let base = URL(string: "http://127.0.0.1:\(port)")!
        try await body(base)
    }

    @MainActor
    func testStreamableHTTP() async throws {
        try await withServer { base in try await self.checkTransport(base) }
    }

    @MainActor
    private func checkTransport(_ base: URL) async throws {
        let url = base.appending(path: "mcp")
        let suite = "MCPTransportTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = MCPManager(defaults: defaults)
        defer { manager.shutdown() }
        try manager.update(id: nil, name: "Synthetic", address: url.absoluteString, token: nil)
        try require(manager.enabledNames.isEmpty, "New server must be disabled")
        let before = try await observations(base)
        try require(before["/mcp initialize"] == nil, "Adding a server must not contact it")
        let settingsCheck = try await manager.check(id: manager.servers[0].id)
        try require(settingsCheck.count == 2 && manager.discoveredTools.isEmpty, "Disabled settings discovery")
        try require(manager.enabledNames.isEmpty, "Checking a server must not enable it")

        manager.setEnabled(true, id: manager.servers[0].id)
        let identity = manager.approvalIdentity(server: "Synthetic")!
        let tools = try await manager.discover(server: "Synthetic")
        try require(tools.count == 2, "All pages should be read")
        try require(Set(tools.map(\.modelName)).count == 2, "Namespaced identifiers must not collide")
        try require(tools.allSatisfy { $0.modelName.range(of: "^[A-Za-z0-9_]{1,64}$",
                                                        options: .regularExpression) != nil }, "Invalid model names")
        try require(tools[0].serverID == identity && manager.discoveredTools.count == 2, "Tool routing identity")
        let schema = tools[0].inputSchema
        let properties = schema["properties"] as? [String: [String: Any]]
        try require(properties?["input"]?["items"] as? [String: String] == ["type": "integer"], "Nested input schema")

        let result = try await manager.call(server: "Synthetic", tool: "echo-list", arguments: ["input": [1, 2]],
                                            expectedServerID: identity)
        let resultObject = try Self.parse(result)
        let structured = resultObject["structuredContent"] as? [String: [String: [Int]]]
        try require(structured?["echo"]?["input"] == [1, 2], "Structured SSE tool output")
        try require(manager.discoveredTools.isEmpty, "List change invalidates cached descriptors")
        let toolError = try await manager.call(server: "Synthetic", tool: "toolError", arguments: [:])
        let toolErrorObject = try Self.parse(toolError)
        try require(toolErrorObject["isError"] as? Bool == true, "MCP tool isError")
        try await rejects("Synthetic params") {
            try await manager.call(server: "Synthetic", tool: "rpcError", arguments: [:])
        }
        try await rejects("1 МБ") {
            try await manager.call(server: "Synthetic", tool: "oversize", arguments: [:])
        }
        try await rejects("сеанс") {
            try await manager.call(server: "Synthetic", tool: "expire", arguments: [:])
        }
        _ = try await manager.discover(server: "Synthetic")
        let resumed = try await manager.call(server: "Synthetic", tool: "resume", arguments: [:])
        let resumedContent = try Self.parse(resumed)["structuredContent"] as? [String: Bool]
        try require(resumedContent?["resumed"] == true, "SSE resumption with Last-Event-ID and retry")
        let sessions = try await observations(base)
        try require(sessions["/mcp initialize"] == 3, "Must reuse sessions and reconnect after expiry")
        try require(sessions["/mcp None"] == 2, "Must answer MCP ping over HTTP")
        try require(sessions["resumed"] == 1 && sessions["/mcp tools/call"] == 6, "Original RPC must not be replayed")

        let persisted = MCPManager(defaults: defaults)
        try require(persisted.approvalIdentity(server: "Synthetic") == identity, "Persisted approval identity")
        manager.setEnabled(false, id: identity)
        manager.setEnabled(true, id: manager.servers[0].id)
        try await rejects("Настройки") {
            try await manager.call(server: "Synthetic", tool: "echo-list", arguments: [:], expectedServerID: identity)
        }

        try await rejects("перенаправил") {
            try await MCPHTTP.list(url: base.appending(path: "redirect"), token: nil)
        }
        try await rejects("курсор") {
            try await MCPHTTP.list(url: base.appending(path: "repeat"), token: nil)
        }
        try await rejects("HTTPS") { try await MCPHTTP.list(url: url, token: "SYNTHETIC") }

        let delayedInit = Task { try await MCPHTTP.list(url: base.appending(path: "slow-init"), token: nil) }
        try await Task.sleep(for: .milliseconds(150))
        var cancelledAt = Date()
        delayedInit.cancel()
        switch await delayedInit.result {
        case .failure(let error) where error is CancellationError: break
        default: throw AssertionFailure("Cancelling initialize must cancel the caller")
        }
        try require(Date().timeIntervalSince(cancelledAt) < 1, "Initialize cancellation must be prompt")
        _ = try await manager.discover(server: "Synthetic")
        let delayedCall = Task { try await manager.call(server: "Synthetic", tool: "delay", arguments: [:]) }
        try await Task.sleep(for: .milliseconds(150))
        cancelledAt = Date()
        delayedCall.cancel()
        switch await delayedCall.result {
        case .failure(let error) where error is CancellationError: break
        default: throw AssertionFailure("Cancelling a call must cancel the caller")
        }
        try require(Date().timeIntervalSince(cancelledAt) < 1, "Call cancellation must be prompt")
        try await Task.sleep(for: .milliseconds(150))

        let final = try await observations(base)
        try require(final["/mcp notifications/cancelled"] == 1, "MCP cancellation notification")
        try require(final["DELETE"] == 2, "Temporary sessions should close on success and handled failure")
        try require(final["/must-not-follow initialize"] == nil, "Redirect must never be followed")
        try require(!validMCPEndpoint(URL(string: "http://127.0.0.1.example:1111")!), "Non-local HTTP")
        try require(validMCPEndpoint(URL(string: "http://[::1]:1111/mcp")!), "IPv6 loopback")
        try require(!validMCPEndpoint(URL(string: "https://user@example.com/mcp")!), "Credentials in URL")

        let preview = try MCPImport.parse(Data("""
        {"mcpServers":{
            "ignored":{"command":"fixture","args":[]},
            "accepted":{"url":"\(url.absoluteString)"},
            "Bearer":{"url":"https://example.invalid/mcp","headers":{"Authorization":"Bearer SYNTHETIC"}},
            "unsupported":{"url":"http://192.0.2.1/mcp"}
        }}
        """.utf8))
        try require(preview.candidates.count == 2 && preview.candidates.first?.token == "SYNTHETIC" &&
                    preview.skipped.count == 2, "Import filters local commands and supports HTTPS Bearer preview")

        manager.shutdown()
        try await rejects("выключен") { try await manager.list(server: "Synthetic") }
    }

    @MainActor
    func testSkillWithLocalServer() async throws {
        try await withServer { base in
            let data = try ChatFixture()
            defer { data.close() }
            try await data.withModel()
            let folder = data.root.appending(path: "inventory")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let manifest = """
            {"title":"Остатки","description":"Проверить остаток товара",
             "servers":[{"name":"warehouse","url":"\(base.appending(path: "inventory").absoluteString)"}],
             "tools":[{"name":"stock","description":"Проверить остаток","server":"warehouse","tool":"check_stock",
                       "schema":{"type":"object","properties":{"sku":{"type":"string"}},
                                 "required":["sku"],"additionalProperties":false}}]}
            """
            try manifest.write(to: folder.appending(path: "manifest.json"), atomically: true, encoding: .utf8)
            let preview = try data.skills.previewImport(from: folder)
            try data.skills.install(preview)
            data.skills.setEnabled(true, for: "inventory")
            let script = ScriptedEngine([
                { _, tools in
                    XCTAssertTrue(tools.contains { $0.name == "stock" })
                    return Reply(text: "", calls: [.init(name: "stock", arguments: ["sku": "SG42"])])
                },
                { messages, _ in
                    XCTAssertEqual(messages.last?.text, "SG42: 37 шт.")
                    return Reply(text: "37")
                }
            ])
            let chat = data.session(script)
            XCTAssertFalse(chat.isSkillAvailable("inventory"))
            let server = try XCTUnwrap(preview.skills.first?.servers.first)
            data.hub.setApproval(true, for: server)
            XCTAssertTrue(chat.isSkillAvailable("inventory"))
            chat.selectedSkill = "inventory"
            chat.draft = "Сколько осталось SG42?"
            chat.send()
            try await data.wait { chat.approval != nil || !chat.busy }
            let proposal = try XCTUnwrap(chat.approval)
            XCTAssertTrue(proposal.detail.contains("check_stock"))
            XCTAssertTrue(proposal.detail.contains(server.displayEndpoint))
            let before = try await self.observations(base)
            XCTAssertTrue(before.isEmpty)
            chat.answer(true)
            try await data.wait { !chat.busy }
            XCTAssertEqual(chat.items.last?.text, "37")
            let after = try await self.observations(base)
            XCTAssertEqual(after["/inventory tools/call"], 1)
        }
    }

    @MainActor
    func testLargeCatalogAndVisiblePage() async throws {
        try await withServer { base in
            let data = try ChatFixture()
            defer { data.close() }
            let hub = data.hub
            let server = "Catalog"
            try hub.mcp.update(id: nil, name: server, address: base.appending(path: "catalog").absoluteString, token: nil)
            hub.mcp.setEnabled(true, id: hub.mcp.servers[0].id)
            let first = try await hub.discoverMCP(server: server, query: nil)
            XCTAssertEqual(try Self.parse(first)["next_offset"] as? Int, 8)
            XCTAssertEqual(hub.typedMCPTools.count, 8)
            let stale = try XCTUnwrap(hub.typedMCPTools.first)
            let second = try await hub.execute(.init(name: "mcp_list", arguments: ["server": server, "offset": 8]))
            XCTAssertNil(try Self.parse(second)["next_offset"])
            XCTAssertEqual(hub.typedMCPTools.count, 2)
            XCTAssertTrue(hub.typedMCPTools.last?.name.hasSuffix("tool_9") == true)
            XCTAssertNil(try hub.proposal(for: .init(name: stale.name, arguments: ["input": [1]])))
            _ = try await hub.discoverMCP(server: server, query: "Product 9")
            XCTAssertEqual(hub.typedMCPTools.count, 1)
            hub.discovered.removeAll()
            hub.exposeCachedLocalTools()
            XCTAssertTrue(hub.typedMCPTools.isEmpty)
        }
    }

    @MainActor
    func testChatDiscoveryAndPermissionRevocation() async throws {
        try await withServer { base in
            let data = try ChatFixture()
            defer { data.close() }
            try await data.withModel()
            let hub = data.hub
            let manager = hub.mcp
            let address = base.appending(path: "inventory").absoluteString
            try manager.update(id: nil, name: "Warehouse", address: address, token: nil)
            XCTAssertNil(hub.serverForDiscovery(question: "MCP Warehouse", pinned: nil))
            manager.setEnabled(true, id: manager.servers[0].id)
            XCTAssertNil(hub.serverForDiscovery(question: "MCP Warehouse2", pinned: nil))
            XCTAssertNil(hub.serverForDiscovery(question: "MCP Warehouse", pinned: .files))
            XCTAssertNil(hub.serverForDiscovery(question: "Warehouse", pinned: nil))
            XCTAssertEqual(hub.serverForDiscovery(question: "Через MCP warehouse.", pinned: nil), "Warehouse")
            XCTAssertEqual(hub.serverForDiscovery(question: "", pinned: .mcp), "Warehouse")
            XCTAssertThrowsError(try hub.proposal(for: ToolCall(name: "mcp_call", arguments: [
                "server": "Warehouse", "tool": "check_stock", "arguments": ["sku": "SG42"]
            ])))
            let stock: ScriptedEngine.Step = { _, tools in
                let lookup = try XCTUnwrap(tools.first { $0.name.hasSuffix("check_stock") })
                XCTAssertEqual(lookup.schema["required"] as? [String], ["sku"])
                return Reply(text: "", calls: [.init(name: lookup.name, arguments: ["sku": "SG42"])])
            }
            let engine = ScriptedEngine([
                { _, tools in
                    XCTAssertTrue(tools.contains { $0.name == "mcp_list" })
                    return Reply(text: "", calls: [.init(name: "mcp_list", arguments: ["server": "Warehouse"])])
                },
                stock,
                { messages, _ in
                    XCTAssertEqual(messages.last?.role, "tool")
                    XCTAssertEqual(messages.last?.text, "SG42: 37 шт.")
                    return Reply(text: "37")
                }
            ])
            let session = data.session(engine)
            session.draft = "Проверь остаток"
            session.send()
            try await data.wait { session.approval != nil || !session.busy }
            let proposal = try XCTUnwrap(session.approval)
            XCTAssertTrue(proposal.title.contains("check_stock"))
            XCTAssertTrue(proposal.detail.contains("SG42"))
            let before = try await self.observations(base)
            XCTAssertNil(before["/inventory tools/call"])
            session.answer(true)
            try await data.wait { !session.busy }
            XCTAssertEqual(session.items.last?.text, "37")
            XCTAssertTrue(hub.typedMCPTools.isEmpty)
            await session.saveForBackground()

            let followUp = data.session(ScriptedEngine([stock]), history: "cached")
            followUp.draft = "Сколько на складе?"
            followUp.send()
            try await data.wait { followUp.approval != nil || !followUp.busy }
            XCTAssertTrue(followUp.approval?.title.contains("check_stock") == true)
            followUp.answer(false)
            try await data.wait { !followUp.busy }
            let cached = try await self.observations(base)
            XCTAssertEqual(cached["/inventory tools/list"], 1)
            XCTAssertEqual(cached["/inventory tools/call"], 1)

            for action in ["deny", "cancel", "edit", "disable", "bad"] {
                let script = ScriptedEngine([stock, { _, _ in Reply(text: "No result") }])
                let pending = data.session(script, history: action)
                pending.draft = "Проверь через MCP Warehouse"
                pending.send()
                try await data.wait { pending.approval != nil || !pending.busy }
                XCTAssertNotNil(pending.approval)
                switch action {
                case "deny": pending.answer(false)
                case "cancel": pending.stop()
                case "edit":
                    let identity = manager.servers[0].id
                    try manager.update(id: identity, name: "Warehouse", address: address + "/changed", token: nil)
                    XCTAssertNotEqual(manager.servers[0].id, identity)
                    pending.answer(true)
                    try manager.update(id: manager.servers[0].id, name: "Warehouse", address: address, token: nil)
                case "disable":
                    hub.mcpEnabled = false
                    hub.mcpEnabled = true
                    pending.answer(true)
                default:
                    let spec = try XCTUnwrap(hub.typedMCPTools.first)
                    XCTAssertThrowsError(try hub.proposal(for: .init(name: spec.name, arguments: ["sku": 5])))
                    pending.answer(false)
                }
                try await data.wait { !pending.busy }
                XCTAssertTrue(hub.typedMCPTools.isEmpty)
                await pending.saveForBackground()
                let observed = try await self.observations(base)
                XCTAssertEqual(observed["/inventory tools/call"], 1, action)
                XCTAssertNil(observed["/inventory/changed tools/call"])
            }
            let final = try await self.observations(base)
            XCTAssertEqual(final["/inventory tools/call"], 1)
        }
    }

    private static func fixturePort(_ file: URL, process: Process) async throws -> UInt16 {
        for _ in 0..<100 {
            if let value = try? String(contentsOf: file, encoding: .utf8), value.hasSuffix("\n"),
               let port = UInt16(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return port
            }
            guard process.isRunning else { throw AssertionFailure("MCP fixture exited before binding a port.") }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw AssertionFailure("MCP fixture did not bind a loopback port within 2 seconds.")
    }

    private static func parse(_ json: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw AssertionFailure("Expected a JSON object")
        }
        return object
    }

    private func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw AssertionFailure(message) }
    }

    private func rejects(_ text: String, _ operation: () async throws -> String) async throws {
        do {
            _ = try await operation()
        } catch {
            if error.localizedDescription.localizedCaseInsensitiveContains(text) { return }
            throw AssertionFailure("Expected error containing \(text), got \(error.localizedDescription)")
        }
        throw AssertionFailure("Expected an error containing \(text)")
    }

    private func observations(_ url: URL) async throws -> [String: Int] {
        let (bytes, _) = try await URLSession.shared.data(from: url.appending(path: "observations"))
        return try JSONDecoder().decode([String: Int].self, from: bytes)
    }
}
