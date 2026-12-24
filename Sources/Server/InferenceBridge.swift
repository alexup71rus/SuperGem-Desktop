import CoreFoundation
import Foundation

/// Adapts the selected local model to Chat Completions. Tool definitions go
/// to the model as prompt data, and generated calls go back to the client.
struct InferenceBridge {
    fileprivate typealias Object = [String: Any]

    let engine: any ChatInference
    let model: ModelFile
    let capabilities: ModelCapabilities
    var options = LocalOptions()
    var defaultThinking = false

    var modelID: String { Self.modelID(for: model) }

    static func modelID(for model: ModelFile) -> String {
        let slug = model.displayName.lowercased().split { character in
            !character.isASCII || (!character.isLetter && !character.isNumber)
        }.joined(separator: "-")
        let name = String(slug.prefix(48)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return (name.isEmpty ? "model" : name) + "-" + model.id.prefix(8)
    }

    private var contextLimit: Int {
        min(max(3072, options.contextLimit), 16384, capabilities.maxContext ?? 16384)
    }

    private var projector: URL? { capabilities.vision ? options.projector ?? model.projectorURL : nil }

    func listModels() throws -> Data {
        try Self.encode(["object": "list", "data": [[
            "id": modelID, "object": "model", "created": 0, "owned_by": "supergem",
            "name": model.displayName, "supports_chat_completions": true, "supports_streaming": true,
            "supports_tools": model.family.supportsTools, "supports_vision": projector != nil, "supports_temperature": true,
            "thinking_support": capabilities.thinking.rawValue, "context_length": contextLimit
        ] as Object]])
    }

    struct Failure: Error, Sendable {
        let status: Int
        let code: String
        let message: String
        var body: Data {
            let error = ["message": message, "code": code,
                         "type": status < 500 ? "invalid_request_error" : "server_error"]
            return (try? InferenceBridge.encode(["error": error])) ?? Data()
        }

        fileprivate static func invalid(_ message: String) -> Self {
            Self(status: 400, code: "invalid_request", message: message)
        }

        fileprivate static let context = Self(status: 400, code: "context_length_exceeded",
                                              message: "The messages and requested completion exceed the context window.")
        fileprivate static let inference = Self(status: 500, code: "inference_failed",
                                                message: "The local model could not complete the request.")
    }

    struct ChatRequest {
        let stream: Bool
        fileprivate let includeUsage: Bool
        fileprivate let messages: [Turn]
        fileprivate let tools: [ToolSpec]
        fileprivate let thinking: Bool
        fileprivate let forceTool: Bool
        fileprivate let temperature: Float?
        fileprivate let maxOutputTokens: Int?
    }

    func prepareChat(_ body: Data) throws -> ChatRequest {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? Object else {
            throw Failure.invalid("Expected a JSON request object.")
        }
        guard let id = json["model"] as? String else { throw Failure.invalid("Specify a model.") }
        guard id == modelID else {
            throw Failure(status: 404, code: "model_not_found", message: "The requested model is not served.")
        }
        guard let rawMessages = json["messages"] as? [Object], !rawMessages.isEmpty else {
            throw Failure.invalid("Specify at least one message.")
        }
        let messages: [Turn]
        if model.family == .joyCaption {
            guard let latestUser = rawMessages.last(where: { $0["role"] as? String == "user" }) else {
                throw Failure.invalid("Specify at least one user message.")
            }
            let user = try parseMessage(latestUser)
            guard user.images.count == 1 else { throw Failure.invalid("JoyCaption requires one image in the latest user message.") }
            let system = try rawMessages.filter { message in
                let role = message["role"] as? String
                return role == "system" || role == "developer"
            }.map(parseMessage)
            messages = system + [user]
        } else {
            messages = try rawMessages.map(parseMessage)
            guard messages.contains(where: { $0.role == "user" }) else {
                throw Failure.invalid("Specify at least one user message.")
            }
        }
        let images = messages.reduce(0) { $0 + $1.images.count }
        if images > 12 { throw Failure.context }

        let stream = try Self.bool(json["stream"], field: "stream") ?? false
        let streamOptions = try Self.object(json["stream_options"], field: "stream_options")
        let includeUsage = try Self.bool(streamOptions?["include_usage"], field: "include_usage") ?? false
        if let n = try Self.number(json["n"], field: "n"), n.doubleValue != 1 {
            throw Failure.invalid("Only one completion is supported.")
        }
        let temperature = try Self.number(json["temperature"], field: "temperature")
        if let temperature, !(0...2).contains(temperature.doubleValue) {
            throw Failure.invalid("Temperature must be between 0 and 2.")
        }
        let limit = try Self.number(json["max_completion_tokens"] ?? json["max_tokens"], field: "max_completion_tokens")
        if let limit {
            guard limit.doubleValue > 0, limit.doubleValue.rounded(.towardZero) == limit.doubleValue else {
                throw Failure.invalid("The completion limit must be a positive integer.")
            }
            guard limit.doubleValue <= Double(contextLimit) else { throw Failure.context }
        }

        let template = try Self.object(json["chat_template_kwargs"], field: "chat_template_kwargs")
        let toggle = try Self.bool(template?["enable_thinking"] ?? json["enable_thinking"], field: "enable_thinking")
        let effort = try Self.string(json["reasoning_effort"], field: "reasoning_effort")
        if let effort, !["automatic", "none", "minimal", "low", "medium", "high", "xhigh", "max"].contains(effort) {
            throw Failure.invalid("Unsupported reasoning_effort.")
        }
        let thinking = capabilities.thinking == .always ||
            (capabilities.thinking != .none && (toggle ?? effort.map { $0 != "none" && $0 != "automatic" } ?? defaultThinking))

        let (tools, forceTool) = try Self.parseTools(json)
        guard model.family.supportsTools || tools.isEmpty && !forceTool else {
            throw Failure.invalid("JoyCaption does not support tools.")
        }
        return ChatRequest(stream: stream, includeUsage: includeUsage, messages: messages, tools: tools, thinking: thinking,
                           forceTool: forceTool, temperature: temperature?.floatValue, maxOutputTokens: limit?.intValue)
    }

    func complete(_ request: ChatRequest) async throws -> Data {
        let response = Completion(modelID: modelID)
        let usage = Usage()
        let reply = try await generate(request, usage: usage, onText: { _ in }, onReasoning: { _ in })
        let calls = try Self.calls(reply.calls)
        var message: Object = ["role": "assistant", "content": reply.text.isEmpty ? NSNull() as Any : reply.text]
        if !reply.reasoning.isEmpty { message["reasoning_content"] = reply.reasoning }
        if !calls.isEmpty { message["tool_calls"] = calls }
        let choice: Object = ["index": 0, "message": message, "finish_reason": calls.isEmpty ? "stop" : "tool_calls"]
        var result = response.envelope(object: "chat.completion", choices: [choice])
        if let counts = usage.counts { result["usage"] = counts }
        return try Self.encode(result)
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let response = Completion(modelID: modelID)
            let output = StreamOutput(response: response, continuation: continuation)
            let usage = Usage()
            let task = Task {
                do {
                    let reply = try await generate(request, usage: usage,
                                                   onText: { output.emit($0, key: "content") },
                                                   onReasoning: { output.emit($0, key: "reasoning_content") })
                    let calls = try Self.calls(reply.calls).enumerated().map { index, call in
                        var delta = call
                        delta["index"] = index
                        return delta
                    }
                    try output.finish(reply: reply, calls: calls, counts: request.includeUsage ? usage.counts : nil)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func generate(_ request: ChatRequest, usage: Usage, onText: @escaping @Sendable (String) -> Void,
                          onReasoning: @escaping @Sendable (String) -> Void) async throws -> Reply {
        // Construct fresh callbacks. The server produces data for the caller
        // without forwarding any events to a chat or restoring conversation state.
        let runtime = LocalOptions(contextLimit: contextLimit, temperature: request.temperature ?? options.temperature,
                                   projector: projector, onReasoning: onReasoning, onUsage: { usage.record($0) },
                                   maxOutputTokens: request.maxOutputTokens ?? options.maxOutputTokens,
                                   adapter: options.adapter, compute: options.compute)
        do {
            try Task.checkCancellation()
            return try await engine.generate(file: model.localURL, family: model.family, messages: request.messages,
                                             tools: request.tools, thinking: request.thinking, forceTool: request.forceTool,
                                             options: runtime, onText: onText)
        } catch is CancellationError {
            throw CancellationError()
        } catch LocalEngineError.promptTooLong {
            throw Failure.context
        } catch LocalEngineError.invalidImage {
            throw Failure.invalid("An image could not be decoded.")
        } catch {
            throw Failure.inference
        }
    }

    private func parseMessage(_ json: Object) throws -> Turn {
        guard let role = json["role"] as? String, ["system", "developer", "user", "assistant", "tool"].contains(role) else {
            throw Failure.invalid("Unsupported message role.")
        }
        // The mobile client embeds its time labels in content. The local
        // engine leaves those labels alone when the turn has no sentAt.
        var turn = Turn(role: role == "developer" ? "system" : role, text: "")
        if let text = json["content"] as? String {
            turn.text = text
        } else if let parts = json["content"] as? [Object] {
            var text: [String] = []
            for part in parts {
                switch part["type"] as? String {
                case "text":
                    guard let value = part["text"] as? String else { throw Failure.invalid("Invalid text content.") }
                    text.append(value)
                case "image_url":
                    guard role == "user", projector != nil else {
                        throw Failure.invalid("Image input requires a user message and a model with a projector.")
                    }
                    guard let url = (part["image_url"] as? Object)?["url"] as? String else {
                        throw Failure.invalid("Invalid image content.")
                    }
                    turn.images.append(try Self.image(url))
                default: throw Failure.invalid("Unsupported message content type.")
                }
            }
            turn.text = text.joined(separator: "\n")
        } else if role != "assistant" || (json["content"] != nil && !(json["content"] is NSNull)) {
            throw Failure.invalid("Invalid message content.")
        }

        if role == "assistant" {
            turn.reasoning = try Self.string(json["reasoning_content"] ?? json["reasoning"], field: "reasoning_content") ?? ""
            if let value = json["tool_calls"], !(value is NSNull) {
                guard let records = value as? [Object], records.count <= ToolSpec.maximumCallsPerRequest else {
                    throw Failure.invalid("Invalid assistant tool_calls.")
                }
                turn.calls = try records.map(Self.parseCall)
            }
        }
        if role == "tool" {
            guard let id = json["tool_call_id"] as? String, !id.isEmpty else {
                throw Failure.invalid("A tool message requires tool_call_id.")
            }
            turn.callID = id
        }
        return turn
    }

    private static func image(_ url: String) throws -> Data {
        let parts = url.split(separator: ",", maxSplits: 1)
        let mediaTypes = ["data:image/jpeg;base64", "data:image/png;base64",
                          "data:image/webp;base64", "data:image/gif;base64"]
        guard parts.count == 2, mediaTypes.contains(parts[0].lowercased()),
              let image = Data(base64Encoded: String(parts[1])), !image.isEmpty else {
            throw Failure.invalid("Images must be local JPEG, PNG, WebP or GIF data URLs encoded with base64.")
        }
        return image
    }

    private static func parseTools(_ json: Object) throws -> ([ToolSpec], Bool) {
        let value = json["tools"]
        guard value == nil || value is NSNull || value is [Object] else { throw Failure.invalid("Invalid tools.") }
        let tools = try (value as? [Object] ?? []).map { record in
            guard record["type"] as? String == "function", let function = record["function"] as? Object,
                  let name = function["name"] as? String, validName(name) else {
                throw Failure.invalid("Invalid function tool definition.")
            }
            let summary = try string(function["description"], field: "description") ?? ""
            let schema = try object(function["parameters"], field: "parameters") ?? ["type": "object"]
            return ToolSpec(name: name, summary: summary, schema: schema)
        }
        guard Set(tools.map(\.name)).count == tools.count else { throw Failure.invalid("Tool names must be distinct.") }

        switch json["tool_choice"] {
        case nil, is NSNull: return (tools, false)
        case let choice as String where choice == "auto": return (tools, false)
        case let choice as String where choice == "none": return ([], false)
        case let choice as Object:
            guard choice["type"] as? String == "function", let function = choice["function"] as? Object,
                  let name = function["name"] as? String, let tool = tools.first(where: { $0.name == name }) else {
                throw Failure.invalid("The selected function must be defined in tools.")
            }
            return ([tool], true)
        default: throw Failure.invalid("Unsupported tool_choice.")
        }
    }

    private static func parseCall(_ record: Object) throws -> ToolCall {
        guard record["type"] as? String == "function", let id = record["id"] as? String, !id.isEmpty,
              let function = record["function"] as? Object, let name = function["name"] as? String, validName(name),
              let arguments = function["arguments"] as? String,
              let object = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? Object else {
            throw Failure.invalid("Invalid tool call.")
        }
        return ToolCall(id: id, name: name, arguments: object)
    }

    private static func validName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count) && name.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0))
        }
    }

    private static func object(_ value: Any?, field: String) throws -> Object? {
        guard let value, !(value is NSNull) else { return nil }
        guard let object = value as? Object else { throw Failure.invalid("Invalid \(field).") }
        return object
    }

    private static func string(_ value: Any?, field: String) throws -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let text = value as? String else { throw Failure.invalid("Invalid \(field).") }
        return text
    }

    private static func bool(_ value: Any?, field: String) throws -> Bool? {
        guard let value, !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw Failure.invalid("Invalid \(field).")
        }
        return number.boolValue
    }

    private static func number(_ value: Any?, field: String) throws -> NSNumber? {
        guard let value, !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else {
            throw Failure.invalid("Invalid \(field).")
        }
        return number
    }

    private static func calls(_ calls: [ToolCall]) throws -> [Object] {
        try calls.map { call in
            let arguments = String(decoding: try encode(call.arguments), as: UTF8.self)
            return ["id": call.id, "type": "function", "function": ["name": call.name, "arguments": arguments]]
        }
    }

    fileprivate static func encode(_ json: Object) throws -> Data {
        guard JSONSerialization.isValidJSONObject(json) else { throw Failure.inference }
        return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }
}

private struct Completion: Sendable {
    let modelID: String
    let id = "chatcmpl-" + UUID().uuidString.lowercased()
    let created = Int(Date.now.timeIntervalSince1970)

    func envelope(object: String, choices: [InferenceBridge.Object]) -> InferenceBridge.Object {
        ["id": id, "object": object, "created": created, "model": modelID, "choices": choices]
    }

    func chunk(delta: InferenceBridge.Object, reason: String? = nil) -> InferenceBridge.Object {
        let choice: InferenceBridge.Object = [
            "index": 0, "delta": delta, "finish_reason": reason as Any? ?? NSNull()
        ]
        return envelope(object: "chat.completion.chunk", choices: [choice])
    }
}

private final class Usage: @unchecked Sendable {
    private let lock = NSLock()
    private var prompt: Int?
    private var total: Int?

    func record(_ count: Int) {
        guard count > 0 else { return }
        lock.withLock {
            if prompt == nil {
                prompt = count
            } else {
                total = count
            }
        }
    }

    var counts: [String: Int]? {
        lock.withLock {
            guard let prompt, let total, total >= prompt else { return nil }
            return ["prompt_tokens": prompt, "completion_tokens": total - prompt, "total_tokens": total]
        }
    }
}

private final class StreamOutput: @unchecked Sendable {
    private let response: Completion
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var sentRole = false
    private var streamedFields: Set<String> = []

    init(response: Completion, continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.response = response
        self.continuation = continuation
    }

    func emit(_ text: String, key: String) {
        guard !text.isEmpty else { return }
        do {
            try lock.withLock {
                try delta([key: text])
                streamedFields.insert(key)
            }
        } catch { continuation.finish(throwing: error) }
    }

    func finish(reply: Reply, calls: [InferenceBridge.Object], counts: [String: Int]?) throws {
        try lock.withLock {
            if !streamedFields.contains("reasoning_content"), !reply.reasoning.isEmpty {
                try delta(["reasoning_content": reply.reasoning])
            }
            if !streamedFields.contains("content"), !reply.text.isEmpty {
                try delta(["content": reply.text])
            }
            if !calls.isEmpty { try delta(["tool_calls": calls]) }
            try delta([:], reason: calls.isEmpty ? "stop" : "tool_calls")
            if let counts {
                var chunk = response.envelope(object: "chat.completion.chunk", choices: [])
                chunk["usage"] = counts
                try yield(chunk)
            }
            continuation.yield(Data("data: [DONE]\n\n".utf8))
        }
    }

    private func delta(_ payload: InferenceBridge.Object, reason: String? = nil) throws {
        var record = payload
        if !sentRole {
            record["role"] = "assistant"
            sentRole = true
        }
        try yield(response.chunk(delta: record, reason: reason))
    }

    private func yield(_ json: InferenceBridge.Object) throws {
        var frame = Data("data: ".utf8)
        frame.append(try InferenceBridge.encode(json))
        frame.append(Data("\n\n".utf8))
        continuation.yield(frame)
    }
}
