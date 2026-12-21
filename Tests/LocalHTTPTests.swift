import Foundation
import Network
import XCTest
@testable import SuperGemDesktop

final class LocalHTTPTests: XCTestCase {
    private let key = String(repeating: "5", count: 64)

    @MainActor private func start(_ bridge: InferenceBridge) async throws -> (LocalHTTPServer, String) {
        let server = try LocalHTTPServer(address: .loopback, port: 0, key: key) { _ in bridge }
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            var returned = false
            server.start { state in
                guard !returned else { return }
                returned = true
                switch state {
                case .ready(let port): continuation.resume(returning: port)
                case .failed(let reason): continuation.resume(throwing: SuperGemError(reason))
                }
            }
        }
        return (server, "http://127.0.0.1:\(port)/v1")
    }

    private func fixture(_ engine: any ChatInference) -> InferenceBridge {
        InferenceBridge(engine: engine, model: ModelFile.featured[0],
                        capabilities: .init(thinking: .toggle, maxContext: 8192))
    }

    func testAddressScopeAndHeaderBounds() throws {
        let local = LocalAddress(interface: "en0", ip: "192.168.10.8", mask: 0xffffff00)
        XCTAssertTrue(local.accepts(try XCTUnwrap(IPv4Address("192.168.10.54"))))
        XCTAssertFalse(local.accepts(try XCTUnwrap(IPv4Address("192.168.9.4"))))
        XCTAssertFalse(local.accepts(try XCTUnwrap(IPv4Address("203.0.113.1"))))
        XCTAssertFalse(LocalAddress.loopback.accepts(try XCTUnwrap(IPv4Address("192.168.10.54"))))
        let head = "POST /v1/chat/completions HTTP/1.1\r\nAuthorization: Bearer \(key)\r\nContent-Type: application/json; charset=utf-8\r\n"
        func parse(_ rest: String) throws -> LocalRequest { try LocalRequest(header: Data((head + rest).utf8), key: key) }
        XCTAssertEqual(try parse("Content-Length: 9").length, 9)
        for value in ["Content-Length: 0", "Content-Length: -1", "Content-Length: 1000000000",
                      "Content-Length: 1\r\nContent-Length: 2", "Content-Length: 1\r\nTransfer-Encoding: chunked",
                      "Content-Length: 1\r\nOrigin: https://example.com"] {
            XCTAssertThrowsError(try parse(value))
        }
    }

    @MainActor func testMobileDiscoveryStreamingAndToolRoundTrip() async throws {
        let bridge = fixture(ScriptedEngine([
            { turns, specs in
                XCTAssertEqual(specs.map(\.name), ["sample"])
                XCTAssertEqual(turns.last?.text, "Сколько осталось?")
                return Reply(text: "", calls: [ToolCall(id: "one", name: "sample", arguments: [:])])
            },
            { turns, _ in
                XCTAssertEqual(turns.last?.callID, "one")
                XCTAssertEqual(turns.last?.text, "4")
                return Reply(text: "Осталось четыре.")
            }
        ]))
        let (server, base) = try await start(bridge)
        defer { server.stop() }
        let models = try await CloudDiscovery.list(base: base, key: key)
        let model = try XCTUnwrap(models.first)
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(model.model, bridge.modelID)
        XCTAssertEqual(model.displayName, bridge.model.displayName)
        XCTAssertEqual(model.thinkingSupport, .toggle)
        XCTAssertTrue(model.tools)
        var messages = [Turn(role: "user", text: "Сколько осталось?")]
        func send() async throws -> Reply {
            let request = try RemoteEngine.request(profile: model, key: key, messages: messages,
                tools: [.object("sample", "Тестовый счётчик")])
            return try await RemoteEngine.send(request, configuration: .ephemeral, onText: { _ in })
        }
        let first = try await send()
        let call = try XCTUnwrap(first.calls.first)
        XCTAssertEqual(call.name, "sample")
        messages += [Turn(role: "assistant", text: "", calls: first.calls), Turn(role: "tool", text: "4", callID: call.id)]
        let final = try await send()
        XCTAssertEqual(final.text, "Осталось четыре.")
    }

    @MainActor func testRequiresKeyIsolatedModelAndJSON() async throws {
        let bridge = fixture(ScriptedEngine([{ _, _ in Reply(text: "Готово") }]))
        let (server, base) = try await start(bridge)
        defer { server.stop() }
        let url = try XCTUnwrap(URL(string: base))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        func request(_ path: String, _ token: String?, _ model: String? = nil) async throws -> (Int, Data) {
            var req = URLRequest(url: url.appending(path: path), timeoutInterval: 4)
            if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
            if let model {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: [
                    "model": model, "messages": [["role": "user", "content": "Проверка"]]
                ] as [String: Any])
            }
            let (data, response) = try await session.data(for: req)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        }
        let noToken = try await request("models", nil)
        let wrongToken = try await request("chat/completions", "bad", bridge.modelID)
        let otherEndpoint = try await request("completions", key)
        let wrongModel = try await request("chat/completions", key, "missing")
        let correct = try await request("chat/completions", key, bridge.modelID)
        XCTAssertEqual(noToken.0, 401)
        XCTAssertEqual(wrongToken.0, 401)
        XCTAssertEqual(otherEndpoint.0, 404)
        XCTAssertEqual(wrongModel.0, 404)
        XCTAssertEqual(correct.0, 200)
        XCTAssertTrue(String(decoding: correct.1, as: UTF8.self).contains("Готово"))
    }

    @MainActor func testLocalModelOverHTTP() async throws {
        guard let path = ProcessInfo.processInfo.environment["SUPERGEM_TEST_SERVER"], path.hasPrefix("/") else {
            throw XCTSkip("Set SUPERGEM_TEST_SERVER to an isolated local GGUF folder")
        }
        let files = URL(filePath: path, directoryHint: .isDirectory)
        var model = try XCTUnwrap(ModelFile.knownModels.filter { $0.weight.isInstalled(in: files) }.min { $0.size < $1.size })
        model.installedDirectory = files
        let capabilities = try ModelMetadata.capabilities(weight: model.localURL, projector: model.projectorURL)
        let compute: DesktopCompute.Mode = ProcessInfo.processInfo.environment["SUPERGEM_TEST_GPU"] == "1" ? .gpu : .cpu
        let engine = LocalEngine()
        let bridge = InferenceBridge(engine: engine, model: model, capabilities: capabilities,
                                     options: LocalOptions(temperature: 0, compute: DesktopCompute(mode: compute)))
        let (server, base) = try await start(bridge)
        defer { server.stop() }
        let models = try await CloudDiscovery.list(base: base, key: key)
        let profile = try XCTUnwrap(models.first)
        XCTAssertEqual(profile.thinkingSupport, capabilities.thinking)
        XCTAssertEqual(profile.vision, capabilities.vision)
        let request = try RemoteEngine.request(profile: profile, key: key,
            messages: [Turn(role: "user", text: "Как называется столица Италии? Одним словом.")], tools: [])
        let reply = try await RemoteEngine.send(request, configuration: .ephemeral, onText: { _ in })
        XCTAssertTrue(reply.text.lowercased().contains("рим"))
        await engine.unload()
    }
}
