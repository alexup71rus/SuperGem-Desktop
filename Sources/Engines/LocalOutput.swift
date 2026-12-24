import Foundation

struct LocalOutput {
    static let maximumCalls = 8
    private enum State { case text, thought, channel, hidden, call, thoughtTool, afterCall, stopped }
    private enum LeadingToolJSON { case prefix, candidate }
    private static let bareCallKeys = [#""name""#, #""arguments""#, #""function""#, #""type""#, #""id""#, #""tool_calls""#]

    private let callStart: String
    private let callEnd: String
    private let thoughtStart: String
    private let thoughtEnd: String
    private let family: ModelFamily
    private let stopsAfterCall: Bool
    private let tools: [ToolSpec]
    private let reasoningEnabled: Bool
    private let emitReasoning: (String) -> Void
    private var reasoning = ""
    private var bytes: [UInt8] = []
    private var pending = ""
    private var callBody = ""
    private var state: State
    private var leadingToolJSON: LeadingToolJSON?
    private var bufferedText = ""
    private(set) var text = ""
    private var calls: [ToolCall] = []
    var generatingToolCall: Bool { state == .call }
    var stopped: Bool { state == .stopped }

    init(prompt: LocalPrompt, tools: [ToolSpec], latestUserText: String? = nil,
         onReasoning: @escaping (String) -> Void = { _ in }) {
        (callStart, callEnd) = prompt.callMarkers
        (thoughtStart, thoughtEnd) = prompt.thoughtMarkers
        family = prompt.family
        stopsAfterCall = prompt.forcedToolPrefix != nil
        self.tools = tools
        reasoningEnabled = prompt.thinking
        emitReasoning = onReasoning
        state = prompt.startsInsideThought ? .thought : .text
        if family == .lfm3, !tools.isEmpty, let latestUserText, !Self.mentionsJSON(latestUserText) {
            leadingToolJSON = .prefix
        }
        if family == .gigachat, !Self.mentionsJSON(latestUserText ?? "") {
            leadingToolJSON = .prefix
        }
    }

    mutating func append(_ piece: [UInt8], emit: (String) -> Void) throws {
        bytes.append(contentsOf: piece)
        if let decoded = String(validating: bytes, as: UTF8.self) {
            bytes.removeAll(keepingCapacity: true)
            pending += decoded
        } else {
            // A token can end inside a Cyrillic character or emoji.
            let incomplete = (1...3).first { count in
                count < bytes.count && String(validating: bytes.dropLast(count), as: UTF8.self) != nil
            }
            if let incomplete {
                pending += String(decoding: bytes.dropLast(incomplete), as: UTF8.self)
                bytes = Array(bytes.suffix(incomplete))
            } else if bytes.count > 3 {
                pending += String(decoding: bytes, as: UTF8.self)
                bytes.removeAll(keepingCapacity: true)
            }
        }
        try drain(emit: emit)
    }

    mutating func finish(emit: (String) -> Void) throws -> Reply {
        try append([], emit: emit)
        if state == .call { throw LocalEngineError.invalidToolCall }
        if leadingToolJSON != nil {
            if Self.isToolJSON(bufferedText, tools: tools, allowUnknownNames: family == .gigachat) {
                throw LocalEngineError.invalidToolCall
            }
            releaseBufferedText(emit: emit)
        }
        // Any suffix left in pending could be the start of a private protocol marker.
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !calls.isEmpty else {
            throw LocalEngineError.emptyReply
        }
        return Reply(text: text, calls: calls, reasoning: reasoning)
    }

    // Mobile QAT can close a complete Python-style call with the model's
    // end-of-turn token. Cancellation and output limits never reach this path.
    mutating func endGemmaTurn() throws {
        guard family == .gemma4, state == .call, pending.isEmpty, bytes.isEmpty else { return }
        try acceptCalls()
        state = .stopped
    }

    // GigaChat closes a native call with the same separator or EOS as prose.
    // Only the engine's definitive end of turn may accept an unclosed call.
    mutating func endGigaTurn() throws {
        guard family == .gigachat else { return }
        if state == .call {
            guard pending.isEmpty, bytes.isEmpty else { throw LocalEngineError.invalidToolCall }
            try acceptCalls()
        }
        state = .stopped
    }

    private mutating func drain(emit: (String) -> Void) throws {
        if family == .joyCaption {
            consume(pending, emit: emit)
            pending = ""
            return
        }
        while !pending.isEmpty, state != .stopped {
            if state == .afterCall {
                // Qwen3.5 allows more calls in the same turn, with no prose suffix.
                pending = String(pending.drop(while: \.isWhitespace))
                if pending.hasPrefix(callStart) {
                    pending = String(pending.dropFirst(callStart.count))
                    state = .call
                } else {
                    if !callStart.hasPrefix(pending) { state = .stopped }
                    return
                }
                continue
            }
            if state == .channel {
                if let close = pending.range(of: thoughtEnd),
                   pending.firstIndex(of: "\n").map({ close.lowerBound < $0 }) ?? true {
                    pending = String(pending[close.upperBound...])
                    state = .text
                } else if let end = pending.firstIndex(of: "\n") {
                    let channel = pending[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
                    pending = String(pending[pending.index(after: end)...])
                    state = channel == "thought" ? .thought : .hidden
                } else {
                    if pending.utf8.count > 32 { state = .hidden; continue }
                    return
                }
                continue
            }
            let markers: [String]
            switch state {
            case .text:
                let boundaries: [String]
                switch family {
                case .gigachat: boundaries = [callEnd, "<|role_sep|>", "<s>", "</s>"]
                case .gemma4: boundaries = ["<|turn>", "<bos>", "<tool_response|>"]
                case .qwen35: boundaries = ["<|im_start|>", "<tool_response>"]
                default: boundaries = []
                }
                markers = [thoughtStart, thoughtEnd, callStart, "<|im_end|>", "<|endoftext|>",
                           "<end_of_turn>", "<turn|>", "<eos>", "<|tool_response>"] + boundaries
            case .thought: markers = [thoughtEnd, callStart]
            case .hidden: markers = [thoughtEnd]
            case .call, .thoughtTool: markers = [callEnd]
            case .channel, .afterCall, .stopped: return
            }
            if let match = markers.compactMap({ marker in
                pending.range(of: marker).map { (marker: marker, range: $0) }
            }).min(by: { $0.range.lowerBound < $1.range.lowerBound }) {
                consume(String(pending[..<match.range.lowerBound]), emit: emit)
                pending = String(pending[match.range.upperBound...])
                if match.marker == thoughtStart {
                    state = family == .gemma4 ? .channel : .thought
                } else if match.marker == thoughtEnd {
                    state = .text
                } else if match.marker == callStart {
                    state = state == .thought ? .thoughtTool : .call
                } else if match.marker == callEnd && (state == .call || state == .thoughtTool) {
                    if state == .thoughtTool {
                        state = .thought
                    } else {
                        try acceptCalls()
                        if stopsAfterCall || family == .gigachat { state = .stopped }
                        else { state = family == .qwen35 ? .afterCall : .text }
                    }
                } else {
                    state = .stopped
                }
            } else {
                let maxPrefix = min(pending.count, (markers.map(\.count).max() ?? 1) - 1)
                let held = stride(from: maxPrefix, through: 1, by: -1).first { length in
                    markers.contains { $0.hasPrefix(pending.suffix(length)) }
                } ?? 0
                consume(String(pending.dropLast(held)), emit: emit)
                pending = String(pending.suffix(held))
                return
            }
        }
    }

    private mutating func consume(_ value: String, emit: (String) -> Void) {
        guard !value.isEmpty else { return }
        if state == .text {
            consumeText(value, emit: emit)
        } else if state == .call {
            callBody += value
        } else if state == .thought && reasoningEnabled {
            reasoning += value
            emitReasoning(value)
        }
    }

    private mutating func consumeText(_ value: String, emit: (String) -> Void) {
        guard let leadingToolJSON else {
            text += value
            emit(value)
            return
        }
        // The end of the reply distinguishes a bare call from accompanying prose.
        // Hold only a potential call and pass through other output as soon as possible.
        bufferedText += value
        guard leadingToolJSON == .prefix else { return }
        let content = bufferedText.drop(while: \.isWhitespace)
        guard let first = content.first else { return }
        if first == "`" {
            let fence = "```json"
            let start = String(content.prefix(fence.count)).lowercased()
            if fence.hasPrefix(start) {
                if start == fence { self.leadingToolJSON = .candidate }
                return
            }
        }
        if first == "[" {
            let rest = content.dropFirst().drop(while: \.isWhitespace)
            guard let next = rest.first else { return }
            if next == "{" { self.leadingToolJSON = .candidate; return }
        }
        if first == "{" {
            let body = content.dropFirst().drop(while: \.isWhitespace)
            let keyPrefix = body.prefix { $0 != "\\" }
            if Self.bareCallKeys.contains(where: { keyPrefix.hasPrefix($0) }) ||
                (keyPrefix.endIndex != body.endIndex && Self.bareCallKeys.contains(where: { $0.hasPrefix(keyPrefix) })) {
                // Escaped JSON keys also need to be decoded before classification.
                self.leadingToolJSON = .candidate
                return
            }
            if Self.bareCallKeys.contains(where: { $0.hasPrefix(keyPrefix) }) { return }
        }
        releaseBufferedText(emit: emit)
    }

    private mutating func releaseBufferedText(emit: (String) -> Void) {
        leadingToolJSON = nil
        guard !bufferedText.isEmpty else { return }
        text += bufferedText
        emit(bufferedText)
        bufferedText = ""
    }

    static func mentionsJSON(_ text: String) -> Bool {
        text.range(of: #"\b(jsonl?|javascript|markdown|пример кода|напиши код|code example|source code)\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Reject a protocol-shaped answer for repair. Never convert model text to
    /// an executable call. The normal allowlist and approval checks still apply.
    static func isToolJSON(_ text: String, tools: [ToolSpec], allowUnknownNames: Bool = false) -> Bool {
        guard (allowUnknownNames || !tools.isEmpty), let first = text.first(where: { !$0.isWhitespace }),
              "{[`".contains(first) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fenced = trimmed.prefix(7).lowercased() == "```json"
        let body: Substring
        if fenced {
            let rest = trimmed.dropFirst(7)
            guard let end = rest.range(of: "```") else { return false }
            body = rest[..<end.lowerBound]
        } else { body = trimmed[...] }
        guard let value = try? JSONSerialization.jsonObject(with: Data(body.utf8)) else { return false }
        typealias Object = [String: Any]
        func invocation(_ obj: Object) -> Bool {
            let fn: Object
            if let nested = obj["function"] as? Object,
               Set(obj.keys).isSubset(of: ["id", "type", "function"]) {
                fn = nested
            } else { fn = obj }
            guard fn.count == 2, let name = fn["name"] as? String,
                  allowUnknownNames || tools.contains(where: { $0.name == name }) else {
                return false
            }
            if fn["arguments"] is Object { return true }
            guard let raw = fn["arguments"] as? String else { return false }
            return (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) is Object
        }
        if let obj = value as? Object {
            if invocation(obj) { return true }
            if obj.count == 1, let calls = obj["tool_calls"] as? [Object] {
                return !calls.isEmpty && calls.allSatisfy(invocation)
            }
            // LFM can emit only the argument object in a JSON code fence.
            // Limit this check to the complete parameter schema of a visible tool.
            if fenced && !obj.isEmpty {
                return tools.contains { tool in
                    guard let required = tool.schema["required"] as? [String], !required.isEmpty,
                          let properties = tool.schema["properties"] as? Object else { return false }
                    return Set(required).isSubset(of: obj.keys) && Set(obj.keys).isSubset(of: properties.keys)
                }
            }
        }
        guard let calls = value as? [Object] else { return false }
        return !calls.isEmpty && calls.allSatisfy(invocation)
    }

    private mutating func acceptCalls() throws {
        let parsed: [ToolCall]
        if family == .lfm || family == .gemma4 {
            var parser = LocalCallLiterals(callBody, gemma: family == .gemma4)
            parsed = family == .lfm ? try parser.liquidCalls() : [try parser.gemmaCall()]
        } else if family == .lfm3 || family == .qwen35 {
            parsed = [try xmlCall()]
        } else if family == .gigachat {
            parsed = [try gigaCall()]
        } else {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(callBody.utf8))) as? [String: Any],
                  let name = object["name"] as? String,
                  let arguments = object["arguments"] as? [String: Any] else {
                throw LocalEngineError.invalidToolCall
            }
            parsed = [ToolCall(name: name, arguments: arguments)]
        }
        guard !parsed.isEmpty, calls.count + parsed.count <= Self.maximumCalls else {
            throw LocalEngineError.invalidToolCall
        }
        let validated = try parsed.map { call in
            guard let tool = tools.first(where: { $0.name == call.name }) else {
                throw LocalEngineError.unavailableTool(call.name, tools: tools)
            }
            let normalized = normalized(call, tool: tool)
            let required = tool.schema["required"] as? [String] ?? []
            let missing = required.filter { normalized.arguments[$0] == nil }
            guard missing.isEmpty else {
                let fields = missing.map { "«\($0)»" }.joined(separator: ", ")
                throw LocalEngineError.invalidToolArguments(
                    "В вызове инструмента «\(tool.name)» отсутствуют обязательные поля: \(fields)."
                )
            }
            return normalized
        }
        calls += validated
        callBody.removeAll(keepingCapacity: true)
    }

    private func gigaCall() throws -> ToolCall {
        guard let call = Self.gigaObject(callBody), call.count == 2, let name = call["name"] as? String, !name.isEmpty else {
            throw LocalEngineError.invalidToolCall
        }
        if let arguments = call["arguments"] as? [String: Any] {
            return ToolCall(name: name, arguments: arguments)
        }
        if let encoded = call["arguments"] as? String, let arguments = Self.gigaObject(encoded) {
            return ToolCall(name: name, arguments: arguments)
        }
        throw LocalEngineError.invalidToolCall
    }

    private static func gigaObject(_ text: String) -> [String: Any]? {
        let data = Data(text.utf8)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        // Foundation accepts trailing commas and silently resolves duplicate
        // keys. Check those two cases after it validates the rest of the grammar.
        let decoder = JSONDecoder()
        var objectKeys: [Set<String>] = []
        var keyRange = 0..<0
        var stringStart: Int?
        var escaped = false
        var previous: UInt8 = 0
        for (index, byte) in data.enumerated() {
            if let start = stringStart {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // backslash
                    escaped = true
                } else if byte == 0x22 { // quotation mark
                    keyRange = start..<(index + 1)
                    stringStart = nil
                }
                continue
            }
            switch byte {
            case 0x09, 0x0A, 0x0D, 0x20: continue // JSON whitespace
            case 0x22: stringStart = index
            case 0x7B: objectKeys.append([]) // {
            case 0x7D, 0x5D: // } or ]
                guard previous != 0x2C else { return nil } // comma
                if byte == 0x7D { objectKeys.removeLast() }
            case 0x3A: // colon following an object key
                guard let last = objectKeys.indices.last, let key = try? decoder.decode(String.self, from: data[keyRange]),
                      objectKeys[last].insert(key).inserted else { return nil }
            default: break
            }
            previous = byte
        }
        return object
    }

    private func xmlCall() throws -> ToolCall {
        var input = callBody[...]
        func take(_ prefix: String) throws {
            input = input.drop(while: \.isWhitespace)
            guard input.hasPrefix(prefix) else { throw LocalEngineError.invalidToolCall }
            input = input.dropFirst(prefix.count)
        }
        func read(until delimiter: String) throws -> String {
            guard let range = input.range(of: delimiter) else { throw LocalEngineError.invalidToolCall }
            let value = String(input[..<range.lowerBound])
            input = input[range.upperBound...]
            return value
        }
        try take("<function=")
        let name = try read(until: ">").trimmingCharacters(in: .whitespacesAndNewlines)
        let properties = tools.first(where: { $0.name == name })?.schema["properties"] as? [String: [String: Any]] ?? [:]
        var arguments: [String: Any] = [:]
        while true {
            input = input.drop(while: \.isWhitespace)
            if input.hasPrefix("</function>") { break }
            try take("<parameter=")
            let key = try read(until: ">").trimmingCharacters(in: .whitespacesAndNewlines)
            var value = try read(until: "</parameter>")
            // Both native XML templates frame the parameter with one
            // newline on either side. Spaces inside a string are payload.
            if family == .qwen35 || (family == .lfm3 && value.first?.isNewline == true && value.last?.isNewline == true) {
                if value.first?.isNewline == true { value.removeFirst() }
                if value.last?.isNewline == true { value.removeLast() }
            } else {
                value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !key.isEmpty, arguments[key] == nil else { throw LocalEngineError.invalidToolCall }
            if properties[key]?["type"] as? String == "string" {
                arguments[key] = value
            } else {
                let literal = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let json = family == .qwen35 ? (["True": "true", "False": "false", "None": "null"][literal] ?? value) : value
                arguments[key] = (try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])) ?? value
            }
        }
        try take("</function>")
        guard input.allSatisfy(\.isWhitespace) else { throw LocalEngineError.invalidToolCall }
        return ToolCall(name: name, arguments: arguments)
    }

    private func normalized(_ call: ToolCall, tool: ToolSpec) -> ToolCall {
        let arguments = unwrappedArguments(call, schema: tool.schema)
        let filtered = Self.declaredValue(arguments, schema: tool.schema) as? [String: Any] ?? arguments
        return ToolCall(id: call.id, name: call.name, arguments: filtered)
    }

    private func unwrappedArguments(_ call: ToolCall, schema: [String: Any]) -> [String: Any] {
        // Some Liquid checkpoints repeat the declaration's name and parameters in the call.
        guard family == .lfm, let properties = schema["properties"] as? [String: Any] else {
            return call.arguments
        }
        let required = schema["required"] as? [String] ?? []
        let closed = schema["additionalProperties"] as? Bool == false
        for key in ["parameters", "arguments"] where properties[key] == nil {
            guard let nested = call.arguments[key] as? [String: Any],
                  required.allSatisfy({ nested[$0] != nil }),
                  nested.isEmpty || nested.keys.contains(where: { properties[$0] != nil }) else { continue }
            let declarationOnly = call.arguments.keys.filter { $0 != key }.allSatisfy { field in
                if field == "name" { return call.arguments[field] as? String == call.name }
                return closed && properties[field] == nil
            }
            if declarationOnly { return nested }
        }
        return call.arguments
    }

    private static func declaredValue(_ value: Any, schema: [String: Any]) -> Any {
        if let source = value as? [String: Any] {
            let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
            var filtered: [String: Any] = [:]
            for (key, field) in source {
                if let rule = properties[key] {
                    filtered[key] = declaredValue(field, schema: rule)
                } else if schema["additionalProperties"] as? Bool != false {
                    filtered[key] = field
                }
            }
            return filtered
        }
        if let array = value as? [Any], let items = schema["items"] as? [String: Any] {
            return array.map { declaredValue($0, schema: items) }
        }
        return value
    }
}

/// Accepts the native Liquid and Gemma 4 data literals without evaluating model output.
private struct LocalCallLiterals {
    private var input: Substring
    private let gemma: Bool
    private static let gemmaQuote = "<|\"|>"

    init(_ input: String, gemma: Bool) {
        self.input = input[...]
        self.gemma = gemma
    }

    mutating func gemmaCall() throws -> ToolCall {
        skipSpace()
        guard input.hasPrefix("call:") else { throw LocalEngineError.invalidToolCall }
        input = input.dropFirst("call:".count)
        let name = try identifier()
        let arguments: [String: Any]
        if take("(") {
            var fields: [String: Any] = [:]
            if !take(")") {
                while true {
                    let key = try identifier()
                    try expect("=")
                    guard fields[key] == nil else { throw LocalEngineError.invalidToolCall }
                    fields[key] = try value()
                    if take(")") { break }
                    try expect(",")
                }
            }
            arguments = fields
        } else {
            guard let object = try value() as? [String: Any] else { throw LocalEngineError.invalidToolCall }
            arguments = object
        }
        skipSpace()
        guard input.isEmpty else { throw LocalEngineError.invalidToolCall }
        return ToolCall(name: name, arguments: arguments)
    }

    mutating func liquidCalls() throws -> [ToolCall] {
        try expect("[")
        var calls: [ToolCall] = []
        while !take("]") {
            let name = try identifier()
            try expect("(")
            var arguments: [String: Any] = [:]
            while !take(")") {
                let key = try identifier()
                try expect("=")
                guard arguments[key] == nil else { throw LocalEngineError.invalidToolCall }
                arguments[key] = try value()
                if take(")") { break }
                try expect(",")
            }
            calls.append(ToolCall(name: name, arguments: arguments))
            if take("]") { break }
            try expect(",")
        }
        skipSpace()
        guard input.isEmpty else { throw LocalEngineError.invalidToolCall }
        return calls
    }

    private mutating func value(depth: Int = 0) throws -> Any {
        guard depth < 16 else { throw LocalEngineError.invalidToolCall }
        skipSpace()
        if startsWithQuote { return try quoted() }
        if take("[") {
            var values: [Any] = []
            while !take("]") {
                values.append(try value(depth: depth + 1))
                if take("]") { break }
                try expect(",")
            }
            return values
        }
        if take("{") {
            var object: [String: Any] = [:]
            while !take("}") {
                skipSpace()
                let key = gemma && !startsWithQuote ? try identifier() : try quoted()
                try expect(":")
                guard object[key] == nil else { throw LocalEngineError.invalidToolCall }
                object[key] = try value(depth: depth + 1)
                if take("}") { break }
                try expect(",")
            }
            return object
        }
        let literal = input.prefix { !$0.isWhitespace && !",)]}".contains($0) }
        input = input.dropFirst(literal.count)
        switch literal.lowercased() {
        case "true": return true
        case "false": return false
        case "null", "none": return NSNull()
        default:
            if let number = Int(literal) { return number }
            if let number = Double(literal), number.isFinite { return number }
            throw LocalEngineError.invalidToolCall
        }
    }

    private var startsWithQuote: Bool {
        input.first == "'" || input.first == "\"" || (gemma && input.hasPrefix(Self.gemmaQuote))
    }

    private mutating func quoted() throws -> String {
        skipSpace()
        if gemma, input.hasPrefix(Self.gemmaQuote) {
            input = input.dropFirst(Self.gemmaQuote.count)
            guard let end = input.range(of: Self.gemmaQuote) else { throw LocalEngineError.invalidToolCall }
            let value = String(input[..<end.lowerBound])
            input = input[end.upperBound...]
            return value
        }
        guard let quote = input.popFirst(), quote == "'" || quote == "\"" else {
            throw LocalEngineError.invalidToolCall
        }
        // Translate single-quoted Python-style strings to JSON to decode escaped scalars.
        var json = "\""
        while let character = input.popFirst() {
            if character == quote {
                json += "\""
                guard let decoded = (try? JSONSerialization.jsonObject(
                    with: Data(json.utf8), options: [.fragmentsAllowed]
                )) as? String else { throw LocalEngineError.invalidToolCall }
                return decoded
            }
            if character == "\\" {
                guard let escaped = input.popFirst() else { break }
                json += escaped == "'" ? "'" : "\\" + String(escaped)
            } else if character == "\"" {
                json += "\\\""
            } else {
                json.append(character)
            }
        }
        throw LocalEngineError.invalidToolCall
    }

    private mutating func identifier() throws -> String {
        skipSpace()
        let name = input.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
        guard !name.isEmpty else { throw LocalEngineError.invalidToolCall }
        input = input.dropFirst(name.count)
        return String(name)
    }

    private mutating func skipSpace() { input = input.drop(while: \.isWhitespace) }

    private mutating func take(_ character: Character) -> Bool {
        skipSpace()
        guard input.first == character else { return false }
        input = input.dropFirst()
        return true
    }

    private mutating func expect(_ character: Character) throws {
        guard take(character) else { throw LocalEngineError.invalidToolCall }
    }
}
