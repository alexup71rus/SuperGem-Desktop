import Foundation
import XCTest
@testable import SuperGemDesktop

private actor BridgeEngine: ChatInference {
    private let fail: Bool
    private(set) var thinkingFlags: [Bool] = []
    var requests: Int { thinkingFlags.count }

    init(fail: Bool = false) { self.fail = fail }

    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        thinkingFlags.append(thinking)
        if fail { throw LocalEngineError.promptTooLong }
        XCTAssertEqual(family, .qwen35)
        XCTAssertEqual(file.lastPathComponent, String(repeating: "a", count: 64) + ".gguf")
        XCTAssertEqual(messages.map(\.role), ["system", "user", "assistant", "tool"])
        XCTAssertEqual(messages[1].text, "[2026-12-20T14:00:00+03:00]\nCheck the photo.")
        XCTAssertNil(messages[1].sentAt)
        XCTAssertEqual(messages[1].images, [Data([1, 2, 3])])
        XCTAssertEqual(messages[2].calls.first?.id, "call_previous")
        XCTAssertEqual(messages[2].calls.first?.arguments["text"] as? String, "first")
        XCTAssertEqual(messages[2].reasoning, "Earlier reasoning")
        XCTAssertEqual(messages[3].callID, "call_previous")
        XCTAssertEqual(messages[3].text, "A result from the phone")
        XCTAssertEqual(tools.map(\.name), ["mobile_tool"])
        XCTAssertFalse(forceTool)
        XCTAssertEqual(options.temperature, 0.25)
        XCTAssertEqual(options.maxOutputTokens, 60)
        XCTAssertEqual(options.compute.mode, .gpu)
        XCTAssertEqual(options.compute.threads, 1)
        XCTAssertFalse(options.autoCompact)
        XCTAssertEqual(options.projector?.lastPathComponent, "projector.gguf")
        options.onLoad()
        options.onUsage(75)
        options.onReasoning("Considering")
        onText("A")
        onText(" reply")
        options.onUsage(84)
        return Reply(text: "A reply", calls: [ToolCall(id: "call_next", name: "mobile_tool", arguments: ["text": "next"])],
                     reasoning: "Considering")
    }
}

private actor CancellableBridgeEngine: ChatInference {
    let cancelled: XCTestExpectation

    init(cancelled: XCTestExpectation) { self.cancelled = cancelled }

    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        onText("Started")
        do {
            try await Task.sleep(for: .seconds(30))
        } catch is CancellationError {
            cancelled.fulfill()
            throw CancellationError()
        }
        return Reply(text: "Started")
    }
}

final class InferenceBridgeTests: XCTestCase {
    private typealias Object = [String: Any]

    private func bridge(_ engine: any ChatInference) -> InferenceBridge {
        let model = ModelFile(title: "Qwen 3.5 · тест", repo: "fixtures", file: "synthetic.gguf",
                              size: 1, sha256: String(repeating: "a", count: 64), family: .qwen35,
                              installedDirectory: URL(fileURLWithPath: "/synthetic"))
        return InferenceBridge(engine: engine, model: model,
                               capabilities: ModelCapabilities(thinking: .toggle, maxContext: 8192, vision: true),
                               options: LocalOptions(contextLimit: 8192, projector: URL(fileURLWithPath: "/synthetic/projector.gguf"),
                                                     autoCompact: true, onLoad: { XCTFail("Chat callback leaked") },
                                                     compute: DesktopCompute(mode: .gpu, threads: 1)))
    }

    private func mobileRequest(modelID: String, stream: Bool) -> Object {
        [
            "model": modelID, "stream": stream, "stream_options": ["include_usage": true],
            "chat_template_kwargs": ["enable_thinking": true], "max_completion_tokens": 60, "temperature": 0.25,
            "tools": [["type": "function", "function": [
                "name": "mobile_tool", "description": "A tool that the client can execute",
                "parameters": ["type": "object", "properties": ["text": ["type": "string"]]]
            ]]],
            "messages": [
                ["role": "developer", "content": "Answer briefly."],
                ["role": "user", "content": [
                    ["type": "text", "text": "[2026-12-20T14:00:00+03:00]\nCheck the photo."],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,AQID"]]
                ]],
                ["role": "assistant", "content": NSNull(), "reasoning_content": "Earlier reasoning", "tool_calls": [
                    ["id": "call_previous", "type": "function",
                     "function": ["name": "mobile_tool", "arguments": "{\"text\":\"first\"}"]]
                ]],
                ["role": "tool", "content": "A result from the phone", "tool_call_id": "call_previous"]
            ] as [Object]
        ]
    }

    private func json(_ data: Data) throws -> Object {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? Object)
    }

    private func prepare(_ payload: Object, for bridge: InferenceBridge) throws -> InferenceBridge.ChatRequest {
        try bridge.prepareChat(JSONSerialization.data(withJSONObject: payload))
    }

    func testModelThinkingDefaultAndExplicitOverride() async throws {
        let engine = BridgeEngine()
        var bridge = bridge(engine)
        bridge.defaultThinking = true
        var payload = mobileRequest(modelID: bridge.modelID, stream: false)
        payload.removeValue(forKey: "chat_template_kwargs")
        _ = try await bridge.complete(prepare(payload, for: bridge))
        payload["enable_thinking"] = false
        _ = try await bridge.complete(prepare(payload, for: bridge))
        let flags = await engine.thinkingFlags
        XCTAssertEqual(flags, [true, false])
    }

    func testModelListAndMobileChatCompletionRoundTrip() async throws {
        let engine = BridgeEngine()
        let bridge = bridge(engine)
        XCTAssertEqual(bridge.modelID, "qwen-3-5-aaaaaaaa")
        let list = try json(bridge.listModels())
        let models = try XCTUnwrap(list["data"] as? [Object])
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(models.first?["id"] as? String, bridge.modelID)
        XCTAssertEqual(models.first?["name"] as? String, "Qwen 3.5 · тест")
        XCTAssertEqual(models.first?["thinking_support"] as? String, "toggle")
        XCTAssertEqual(models.first?["supports_vision"] as? Bool, true)
        XCTAssertEqual(models.first?["supports_tools"] as? Bool, true)

        let request = try prepare(mobileRequest(modelID: bridge.modelID, stream: false), for: bridge)
        XCTAssertFalse(request.stream)
        let result = try await json(bridge.complete(request))
        XCTAssertEqual(result["object"] as? String, "chat.completion")
        XCTAssertEqual(result["model"] as? String, bridge.modelID)
        XCTAssertEqual(result["usage"] as? [String: Int], ["prompt_tokens": 75, "completion_tokens": 9, "total_tokens": 84])
        let choice = try XCTUnwrap((result["choices"] as? [Object])?.first)
        XCTAssertEqual(choice["finish_reason"] as? String, "tool_calls")
        let message = try XCTUnwrap(choice["message"] as? Object)
        XCTAssertEqual(message["content"] as? String, "A reply")
        XCTAssertEqual(message["reasoning_content"] as? String, "Considering")
        let call = try XCTUnwrap((message["tool_calls"] as? [Object])?.first)
        XCTAssertEqual(call["id"] as? String, "call_next")
        let function = try XCTUnwrap(call["function"] as? Object)
        XCTAssertEqual(function["name"] as? String, "mobile_tool")
        XCTAssertEqual(function["arguments"] as? String, "{\"text\":\"next\"}")
        let requests = await engine.requests
        XCTAssertEqual(requests, 1)
        let flags = await engine.thinkingFlags
        XCTAssertEqual(flags, [true])
    }

    func testSSEUsesMobileDeltaKeysAndStableCompletionID() async throws {
        let bridge = bridge(BridgeEngine())
        let request = try prepare(mobileRequest(modelID: bridge.modelID, stream: true), for: bridge)
        XCTAssertTrue(request.stream)
        var events: [Object] = []
        var done = false
        for try await data in bridge.stream(request) {
            let frame = String(decoding: data, as: UTF8.self)
            XCTAssertTrue(frame.hasPrefix("data: "))
            XCTAssertTrue(frame.hasSuffix("\n\n"))
            let content = frame.dropFirst(6).dropLast(2)
            if content == "[DONE]" {
                done = true
            } else {
                XCTAssertFalse(done)
                events.append(try json(Data(content.utf8)))
            }
        }
        XCTAssertTrue(done)
        XCTAssertEqual(events.count, 6)
        XCTAssertEqual(Set(events.compactMap { $0["id"] as? String }).count, 1)
        XCTAssertEqual(Set(events.compactMap { $0["object"] as? String }), ["chat.completion.chunk"])
        let choices = events.compactMap { ($0["choices"] as? [Object])?.first }
        let deltas = choices.compactMap { $0["delta"] as? Object }
        XCTAssertEqual(deltas.compactMap { $0["role"] as? String }, ["assistant"])
        XCTAssertEqual(deltas.compactMap { $0["reasoning_content"] as? String }, ["Considering"])
        XCTAssertEqual(deltas.compactMap { $0["content"] as? String }, ["A", " reply"])
        let calls = deltas.flatMap { $0["tool_calls"] as? [Object] ?? [] }
        XCTAssertEqual(calls.first?["id"] as? String, "call_next")
        XCTAssertEqual(calls.first?["index"] as? Int, 0)
        XCTAssertEqual(choices.last?["finish_reason"] as? String, "tool_calls")
        XCTAssertEqual((events.last?["usage"] as? [String: Int])?["total_tokens"], 84)
    }

    func testContextExceptionArrivesBeforeAnySSEFrame() async throws {
        let bridge = bridge(BridgeEngine(fail: true))
        let request = try prepare(mobileRequest(modelID: bridge.modelID, stream: true), for: bridge)
        var iterator = bridge.stream(request).makeAsyncIterator()
        do {
            _ = try await iterator.next()
            XCTFail("Expected context error before first frame")
        } catch let failure as InferenceBridge.Failure {
            XCTAssertEqual(failure.status, 400)
            XCTAssertEqual(failure.code, "context_length_exceeded")
            let error = try XCTUnwrap(json(failure.body)["error"] as? Object)
            XCTAssertEqual(error["code"] as? String, "context_length_exceeded")
        }
    }

    func testCancellingStreamCancelsInference() async throws {
        let cancelled = expectation(description: "Inference cancelled")
        let first = expectation(description: "First frame received")
        let bridge = bridge(CancellableBridgeEngine(cancelled: cancelled))
        let request = try prepare(mobileRequest(modelID: bridge.modelID, stream: true), for: bridge)
        let consumer = Task {
            var iterator = bridge.stream(request).makeAsyncIterator()
            if try await iterator.next() != nil {
                first.fulfill()
            }
            return try await iterator.next()
        }
        await fulfillment(of: [first], timeout: 3)
        consumer.cancel()
        await fulfillment(of: [cancelled], timeout: 3)
        _ = await consumer.result
    }

    func testRejectsWrongModelAndNetworkImageBeforeInference() async throws {
        let engine = BridgeEngine()
        let bridge = bridge(engine)
        var payload = mobileRequest(modelID: "different-model", stream: false)
        XCTAssertThrowsError(try prepare(payload, for: bridge)) {
            XCTAssertEqual(($0 as? InferenceBridge.Failure)?.status, 404)
        }
        payload["model"] = bridge.modelID
        payload["messages"] = [["role": "user", "content": [
            ["type": "image_url", "image_url": ["url": "https://example.invalid/private.png"]]
        ]]]
        XCTAssertThrowsError(try prepare(payload, for: bridge)) {
            XCTAssertEqual(($0 as? InferenceBridge.Failure)?.status, 400)
        }
        let requests = await engine.requests
        XCTAssertEqual(requests, 0)
    }
}
