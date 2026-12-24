import Foundation

enum LocalEngineError: LocalizedError {
    case load, unsupported, context, promptTooLong, generation, invalidToolCall, emptyReply, missingProjector, invalidProjector, invalidImage
    case metalUnavailable, invalidToolArguments(String)

    static func unavailableTool(_ name: String, tools: [ToolSpec]) -> Self {
        // Only echo an identifier, never arbitrary generated text in a system message.
        let safe = !name.isEmpty && name.utf8.count <= 64 && name.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
        }
        let identifier = safe ? " «" + name + "»" : ""
        let available = tools.map(\.name).joined(separator: ", ")
        return .invalidToolArguments("Инструмент отсутствует в списке доступных" + identifier + "." +
                                     (available.isEmpty ? "" : " Доступны " + available + "."))
    }

    var errorDescription: String? {
        switch self {
        case .metalUnavailable: "Metal недоступен. Выберите CPU в меню модели."
        case .load: "Не удалось загрузить модель. Проверьте файл GGUF и доступную память."
        case .unsupported: "Архитектура модели не поддерживается локальным движком."
        case .context: "Не удалось выделить память для локального контекста."
        case .promptTooLong: "Последнее сообщение и инструкции не помещаются в контекст модели."
        case .generation: "Локальная модель прервала генерацию из-за ошибки."
        case .invalidToolCall: "Модель отправила некорректный запрос к инструменту."
        case .invalidToolArguments(let reason): reason
        case .emptyReply: "Модель не вернула текст ответа."
        case .missingProjector: "Для изображения нужен совместимый файл mmproj."
        case .invalidProjector: "Не удалось открыть vision-проектор. Проверьте, что файл mmproj подходит выбранной модели."
        case .invalidImage: "Не удалось подготовить изображение для модели."
        }
    }
}

struct LocalPrompt {
    // A forced tool call starts with its own prefix, outside a reasoning block.
    static func shouldThink(requested: Bool, required: Bool, forcedTool: String?) -> Bool {
        forcedTool == nil && (required || requested)
    }

    let family: ModelFamily
    let thinking: Bool
    let lfmThinking: Bool
    var continuesToolTurn = false
    var forcedTool: String?
    var mediaMarker: String?
    var qwen3EmptyThought = false
    var gemma4EmptyThought = false
    var lfm3AdditionalTools = false

    func imageMarkers(for turn: Turn) -> String {
        guard let mediaMarker, turn.role == "user" else { return "" }
        return String(repeating: mediaMarker, count: turn.images.count)
    }
    var firstStringArgument: String?
    var gigaSystem: String? = nil

    static let gigaMessageSeparatorToken = "<|message_sep|>"
    static let gigaMessageSeparator = gigaMessageSeparatorToken + "\n\n"
    private static let gigaRoleSeparator = "<|role_sep|>\n"
    private static let gigaCallMarker = "<|function_call|>"

    var forcedToolPrefix: String? {
        guard let forcedTool, !forcedTool.isEmpty,
              forcedTool.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }) else {
            return nil
        }
        if family == .gigachat {
            return Self.gigaCallMarker + "{\"name\": \"\(forcedTool)\", \"arguments\": {"
        }
        if family == .lfm { return callMarkers.0 + "[" + forcedTool + "(" }
        if (family == .lfm3 || family == .qwen35) && !thinking { return xmlToolCallStart(forcedTool) }
        if family == .gemma4 && !thinking { return callMarkers.0 + "call:" + forcedTool + "{" }
        if family == .gemma3 || (family.usesQwen3ChatTemplate && !thinking) {
            let opening = callMarkers.0 + "\n{\"name\":\"\(forcedTool)\",\"arguments\":{"
            if family == .gemma3, let firstStringArgument, let key = try? Self.json(firstStringArgument) {
                return opening + key + ":\""
            }
            return opening
        }
        return nil
    }

    var callMarkers: (String, String) {
        switch family {
        case .gigachat: (Self.gigaCallMarker, Self.gigaMessageSeparatorToken)
        case .lfm: ("<|tool_call_start|>", "<|tool_call_end|>")
        case .gemma4: ("<|tool_call>", "<tool_call|>")
        default: ("<tool_call>", "</tool_call>")
        }
    }

    var thoughtMarkers: (String, String) {
        family == .gemma4 ? ("<|channel>", "<channel|>") : ("<think>", "</think>")
    }

    var startsInsideThought: Bool {
        thinking && (family == .lfm3 || family.usesQwen3ChatTemplate || family == .qwen35 || (family == .gemma4 && continuesToolTurn))
    }

    static let joyCaptionSystem = "You are a helpful image captioner."
    static let joyCaptionRequest = "Write a detailed description for this image."

    func render(system: [Turn], conversation: [Turn], tools: [ToolSpec]) throws -> String {
        if family == .joyCaption {
            return try renderJoyCaption(system: system, conversation: conversation)
        }
        let conversation = Turn.withTimeContext(conversation, preciseForLatest: tools.contains(where: \.needsMessageTimes), keepRequestTimes: true)
        if family == .gigachat {
            return try renderGiga(system: system, conversation: conversation, tools: tools)
        }
        if family == .qwen35 {
            return try renderQwen35(system: system, conversation: conversation, tools: tools)
        }
        var instruction = system.map { Self.escape($0.text) }.joined(separator: "\n\n")
        if family == .gemma4 {
            return try LocalGemma4.render(system: instruction, conversation: conversation, tools: tools, prompt: self)
        }
        if family == .lfm3 {
            return try renderLFM3(system: instruction, conversation: conversation, tools: tools)
        }
        if !tools.isEmpty {
            let definitions = tools.map { tool -> [String: Any] in
                let definition: [String: Any] = [
                    "name": tool.name, "description": tool.summary, "parameters": tool.schema
                ]
                return family == .lfm ? definition : ["type": "function", "function": definition]
            }
            if family == .lfm {
                instruction += "\nList of tools: " + (try Self.json(definitions))
            } else if family.usesQwen3ChatTemplate {
                let declarations = try definitions.map(Self.json).joined(separator: "\n")
                instruction += """

                # Tools

                You may call one or more functions to assist with the user query.
                <tools>
                \(declarations)
                </tools>

                For each function call, return a JSON object with function name and arguments:
                <tool_call>
                {"name":"function_name","arguments":{"parameter":"value"}}
                </tool_call>
                """
            } else {
                let json = try Self.json(definitions)
                instruction += """

                Use a tool when it is needed to answer the user. When calling a tool, output only:
                <tool_call>{"name":"tool_name","arguments":{"parameter":"value"}}</tool_call>
                Tool responses provide data for your final answer. Do not invent a tool result.

                Available tools:
                <tools>
                \(json)
                </tools>
                """
            }
        }

        var messages: [(role: String, text: String)] = []
        for turn in conversation {
            switch turn.role {
            case "tool":
                let result = Self.escape(turn.text)
                if family == .lfm {
                    messages.append(("tool", result))
                } else {
                    Self.append(("user", "<tool_response>\n\(result)\n</tool_response>"), to: &messages)
                }
            case "assistant":
                let calls = try formatCalls(turn.calls)
                Self.append(("assistant", Self.escape(turn.text) + calls), to: &messages)
            case "user":
                Self.append(("user", imageMarkers(for: turn) + Self.escape(turn.text)), to: &messages)
            default: break
            }
        }

        switch family {
        case .lfm:
            var prompt = "<|startoftext|>"
            if !instruction.isEmpty {
                prompt += "<|im_start|>system\n\(instruction.trimmingCharacters(in: .whitespacesAndNewlines))<|im_end|>\n"
            }
            // Liquid's reasoning and instruction variants use the same chat prefix.
            if lfmThinking && !thinking {
                prompt += chatML(messages) + "<|im_start|>assistant\n<think></think>"
            } else {
                prompt += chatML(messages) + "<|im_start|>assistant\n"
            }
            return prompt + (forcedToolPrefix ?? "")
        case .qwen3, .qwen3vl:
            if !instruction.isEmpty { messages.insert(("system", instruction), at: 0) }
            let thoughtPrefix = thinking ? "<think>\n" : (qwen3EmptyThought ? "<think>\n\n</think>\n\n" : "")
            return chatML(messages) + "<|im_start|>assistant\n" + thoughtPrefix + (forcedToolPrefix ?? "")
        case .gemma3:
            if !instruction.isEmpty {
                if messages.first?.role == "user" {
                    messages[0].text = instruction + "\n\n" + messages[0].text
                } else {
                    messages.insert(("user", instruction), at: 0)
                }
            }
            return "<bos>" + messages.map {
                "<start_of_turn>\($0.role == "assistant" ? "model" : $0.role)\n\($0.text)<end_of_turn>\n"
            }.joined() + "<start_of_turn>model\n" + (forcedToolPrefix ?? "")
        case .lfm3, .gemma4, .qwen35, .gigachat, .joyCaption, .auto:
            throw LocalEngineError.unsupported
        }
    }

    private func renderJoyCaption(system: [Turn], conversation: [Turn]) throws -> String {
        guard let user = conversation.last(where: { $0.role == "user" }), user.images.count == 1,
              let mediaMarker else { throw LocalEngineError.invalidImage }
        func message(_ role: String, _ text: String) -> String {
            "<|start_header_id|>\(role)<|end_header_id|>\n\n\(text)<|eot_id|>"
        }
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "<|", with: "＜|")
                .replacingOccurrences(of: mediaMarker, with: "＜" + mediaMarker.dropFirst())
        }
        let instruction = system.map(\.text).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let request = user.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // mtmd replaces only the middle image slot with embeddings. The MLP projector supplies no boundary tokens.
        let image = "<|reserved_special_token_70|>" + mediaMarker + "<|reserved_special_token_71|>"
        let systemText = "Cutting Knowledge Date: December 2023\nToday Date: 26 July 2024\n\n"
            + escape(instruction.isEmpty ? Self.joyCaptionSystem : instruction)
        return "<|begin_of_text|>" + message("system", systemText)
            + message("user", image + escape(request.isEmpty ? Self.joyCaptionRequest : request))
            + "<|start_header_id|>assistant<|end_header_id|>\n\n"
    }

    private func renderGiga(system: [Turn], conversation: [Turn], tools: [ToolSpec]) throws -> String {
        func message(_ role: String, _ text: String) -> String {
            role + Self.gigaRoleSeparator + text + Self.gigaMessageSeparator
        }
        var prompt = "<s>" + message("developer system", Self.escapeGiga(gigaSystem ?? ""))
        prompt += message("system", Self.escapeGiga(system.map(\.text).joined(separator: "\n\n")))
        if !tools.isEmpty {
            let declarations = try tools.map(Self.gigaToolDefinition).joined(separator: "\n\n")
            prompt += message("function descriptions", Self.escapeGiga(
                "namespace functions {\n" + declarations + "\n\n} // namespace functions\n\n"
            ))
        }
        prompt += message("available functions", try Self.json(tools.map(\.name)))

        var history = conversation[...]
        while let turn = history.popFirst() {
            let content = Self.escapeGiga(turn.text)
            switch turn.role {
            case "user":
                prompt += message("user", content)
            case "tool":
                prompt += message("function result", content)
            case "assistant":
                if turn.calls.isEmpty {
                    prompt += message("assistant", content)
                    continue
                }
                // The native format has only one call per assistant message.
                // Older turns from another model may contain parallel calls.
                var results = Array(history.prefix { $0.role == "tool" })
                history = history.dropFirst(results.count)
                for (index, call) in turn.calls.enumerated() {
                    let name = try Self.json(call.name)
                    let arguments = try Self.json(call.arguments)
                    let body = Self.gigaCallMarker + "{\"name\": \(name), \"arguments\": \(arguments)}"
                    prompt += message("assistant", (index == 0 ? content : "") + body)
                    if let result = results.firstIndex(where: { $0.callID == call.id }) {
                        prompt += message("function result", Self.escapeGiga(results.remove(at: result).text))
                    }
                }
                for result in results {
                    prompt += message("function result", Self.escapeGiga(result.text))
                }
            default:
                break
            }
        }
        return prompt + "assistant" + Self.gigaRoleSeparator + (forcedToolPrefix ?? "")
    }

    private static func escapeGiga(_ text: String) -> String {
        text.replacingOccurrences(of: "<|", with: "＜|")
            .replacingOccurrences(of: "<s>", with: "＜s>")
            .replacingOccurrences(of: "</s>", with: "＜/s>")
    }

    private static func gigaToolDefinition(_ tool: ToolSpec) throws -> String {
        let notes = gigaComments(tool.summary, indent: "")
        let parameters: String
        if let properties = tool.schema["properties"] as? [String: Any], !properties.isEmpty {
            parameters = try "_: " + gigaType(tool.schema, indent: "  ")
        } else {
            parameters = ""
        }
        return notes + "type \(tool.name) = (\(parameters)) => any;"
    }

    private static func gigaComments(_ description: String, indent: String) -> String {
        description.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }
            .map { indent + "// " + $0 + "\n" }.joined()
    }

    private static func gigaType(_ schema: [String: Any], indent: String) throws -> String {
        switch schema["type"] as? String {
        case "object":
            let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
            let required = Set(schema["required"] as? [String] ?? [])
            var result = "{\n"
            for name in properties.keys.sorted() {
                guard let rule = properties[name] else { continue }
                result += gigaComments(rule["description"] as? String ?? "", indent: indent)
                for key in ["format", "maxItems", "maximum", "minItems", "minimum", "pattern"] {
                    if let value = rule[key] { result += try indent + "// \(key): " + json(value) + "\n" }
                }
                let plainName = name.range(of: #"^[a-zA-Z_$][a-zA-Z0-9_$]*$"#, options: .regularExpression) != nil
                let key = try plainName ? name : json(name)
                let type = try gigaType(rule, indent: indent + "  ")
                result += indent + key + (required.contains(name) ? "" : "?") + ": " + type + ","
                if let value = rule["default"] ?? rule["defalut_value"] {
                    result += try " // default: " + json(value)
                }
                result += "\n"
            }
            if let additional = schema["additionalProperties"] as? [String: Any] {
                result += try indent + "[key: string]: " + gigaType(additional, indent: indent + "  ") + "\n"
            } else if schema["additionalProperties"] as? Bool == true {
                result += indent + "[key: string]: any\n"
            }
            return result + indent.dropLast(2) + "}"
        case "string", "number", "integer":
            if let values = schema["enum"] as? [Any], !values.isEmpty {
                return try values.map(json).joined(separator: " | ")
            }
            if schema["type"] as? String != "string" { return "number" }
            return ["date-time", "date"].contains(schema["format"] as? String ?? "") ? "Date" : "string"
        case "boolean":
            return "boolean"
        case "array":
            guard let items = schema["items"] as? [String: Any] else { return "Array<any>" }
            let type = try gigaType(items, indent: indent)
            return type.contains(" | ") ? "(\(type))[]" : type + "[]"
        default:
            return "any"
        }
    }

    private func renderLFM3(system: String, conversation: [Turn], tools: [ToolSpec]) throws -> String {
        var instruction = system
        // Match Liquid's tool_to_json macro. A deferred declaration belongs
        // in the loader result, not at the start of an already cached chat.
        var introducedAt: [String: Int] = [:]
        if lfm3AdditionalTools {
            for (index, turn) in conversation.enumerated() where turn.role == "tool" {
                for name in turn.introducedTools ?? [] where introducedAt[name] == nil {
                    introducedAt[name] = index
                }
            }
        }
        var definitions = [String]()
        var additional = [Int: [String]]()
        for tool in tools {
            let declaration = try "{\"name\": " + Self.json(tool.name) + ", \"description\": " +
                Self.json(tool.summary) + ", \"parameters\": " + Self.json(tool.schema) + "}"
            if let index = introducedAt[tool.name] {
                additional[index, default: []].append(declaration)
            } else {
                definitions.append(declaration)
            }
        }
        if !definitions.isEmpty {
            if !instruction.isEmpty { instruction += "\n\n" }
            instruction += "<tools>\n" + definitions.joined(separator: "\n") + "\n</tools>"
        }
        var messages: [(role: String, text: String)] = []
        if !instruction.isEmpty { messages.append(("system", instruction)) }
        let latestUser = conversation.lastIndex(where: { $0.role == "user" }) ?? 0
        for (index, turn) in conversation.enumerated() {
            switch turn.role {
            case "assistant":
                let reasoning = index > latestUser ? Self.escape(turn.reasoning) : ""
                let calls = try turn.calls.map(xmlToolCall).joined(separator: "\n\n")
                messages.append(("assistant", "<think>" + reasoning + "</think>" + Self.escape(turn.text) + calls))
            case "tool":
                var result = Self.escape(turn.text)
                if let newTools = additional[index] {
                    result += "\n<additional_tools>\n" + newTools.joined(separator: "\n") + "\n</additional_tools>"
                }
                messages.append(("tool", "<tool_response>\n" + result + "\n</tool_response>"))
            case "user":
                messages.append(("user", imageMarkers(for: turn) + Self.escape(turn.text)))
            default: break
            }
        }
        let thought = thinking ? "<think>" : "<think></think>"
        return "<|startoftext|>" + chatML(messages) + "<|im_start|>assistant\n" + thought + (forcedToolPrefix ?? "")
    }

    // Qwen3.5-9B's chat template keeps reasoning only after the latest user
    // query and represents consecutive tool results as one user message.
    private func renderQwen35(system: [Turn], conversation: [Turn], tools: [ToolSpec]) throws -> String {
        let systemText = escapeQwen35(system.map(\.text).joined(separator: "\n\n"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var messages: [(role: String, text: String)] = []
        if !tools.isEmpty {
            let definitions = try tools.map(Self.qwen35ToolDefinition).joined(separator: "\n")
            var instruction = Self.qwen35ToolCatalogOpening + definitions + "\n" + """
            </tools>

            If you choose to call a function ONLY reply in the following format with NO suffix:

            <tool_call>
            <function=example_function_name>
            <parameter=example_parameter_1>
            value_1
            </parameter>
            <parameter=example_parameter_2>
            This is the value for the second parameter
            that can span
            multiple lines
            </parameter>
            </function>
            </tool_call>

            <IMPORTANT>
            Reminder:
            - Function calls MUST follow the specified format: an inner <function=...></function> block must be nested within <tool_call></tool_call> XML tags
            - Required parameters MUST be specified
            - You may provide optional reasoning for your function call in natural language BEFORE the function call, but NOT after
            - If there is no function call available, answer the question like normal with your current knowledge and do not tell the user about function calls
            </IMPORTANT>
            """
            if !systemText.isEmpty { instruction += "\n\n" + systemText }
            messages.append(("system", instruction))
        } else if !system.isEmpty {
            messages.append(("system", systemText))
        }

        let latestUser = conversation.lastIndex(where: { $0.role == "user" }) ?? conversation.endIndex
        for (index, turn) in conversation.enumerated() {
            // mtmd supplies the model's vision tokens around each image.
            let content = (imageMarkers(for: turn) + escapeQwen35(turn.text))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            switch turn.role {
            case "assistant":
                var response = ""
                if index > latestUser {
                    let reasoning = escapeQwen35(turn.reasoning).trimmingCharacters(in: .whitespacesAndNewlines)
                    response = "<think>\n" + reasoning + "\n</think>\n\n"
                }
                response += try qwen35Response(content: content, calls: turn.calls)
                messages.append(("assistant", response))
            case "tool":
                let result = "<tool_response>\n" + content + "\n</tool_response>"
                if index > 0, conversation[index - 1].role == "tool", let last = messages.indices.last {
                    messages[last].text += "\n" + result
                } else {
                    messages.append(("user", result))
                }
            case "user":
                messages.append(("user", content))
            default: break
            }
        }
        let thought = thinking ? "<think>\n" : "<think>\n\n</think>\n\n"
        return chatML(messages) + "<|im_start|>assistant\n" + thought + (forcedToolPrefix ?? "")
    }

    private static let qwen35ToolCatalogOpening = """
        # Tools

        You have access to the following functions:

        <tools>

        """

    private func qwen35Response(content: String, calls: [ToolCall]) throws -> String {
        guard !calls.isEmpty else { return content }
        return try content + (content.isEmpty ? "" : "\n\n") + calls.map(xmlToolCall).joined(separator: "\n")
    }

    private static func qwen35ToolDefinition(_ tool: ToolSpec) throws -> String {
        try json(["type": "function", "function": [
            "name": tool.name, "description": tool.summary, "parameters": tool.schema
        ]])
    }

    func qwen35StableToolCatalogPrefix(tools: [ToolSpec]) throws -> String? {
        // Loaded groups follow the loader. Temporary renderers can disappear
        // or move when more skills activate. Leave those declarations out.
        let boundary = tools.firstIndex {
            $0.isTemporary || $0.name == ToolSpec.loaderName
        }.map { tools[$0].isTemporary ? $0 : $0 + 1 }
        guard let count = boundary ?? (tools.contains { $0.name == ToolSpec.activationName } ? tools.count : nil),
              count > 0 else { return nil }
        let definitions = try tools.prefix(count).map(Self.qwen35ToolDefinition).joined(separator: "\n")
        return "<|im_start|>system\n" + Self.qwen35ToolCatalogOpening + definitions + "\n"
    }

    private func xmlToolCallStart(_ name: String) -> String { callMarkers.0 + "\n<function=" + name + ">\n" }

    private func xmlToolCall(_ call: ToolCall) throws -> String {
        func identifier(_ value: String) -> String {
            guard family == .qwen35 else { return value }
            return value.replacingOccurrences(of: "<", with: "＜").replacingOccurrences(of: ">", with: "＞")
        }
        let arguments = try call.arguments.sorted(by: { $0.key < $1.key }).map { key, value in
            let body: String
            if let text = value as? String {
                body = family == .qwen35 ? escapeQwen35(text) : Self.escape(text)
            } else {
                let json = try Self.json(value)
                // The Qwen template stringifies scalars and JSON-encodes containers.
                body = family == .qwen35 ? (["true": "True", "false": "False", "null": "None"][json] ?? json) : json
            }
            return "<parameter=" + identifier(key) + ">\n" + body + "\n</parameter>\n"
        }
        return xmlToolCallStart(identifier(call.name)) + arguments.joined() + "</function>\n" + callMarkers.1
    }

    private func escapeQwen35(_ text: String) -> String {
        let markers = [
            "<IMPORTANT>", "</IMPORTANT>", "<|object_ref_start|>", "<|object_ref_end|>",
            "<|box_start|>", "<|box_end|>", "<|quad_start|>", "<|quad_end|>",
            "<|vision_pad|>", "<|image_pad|>", "<|video_pad|>", "<|audio_start|>", "<|audio_end|>",
            "<|audio_pad|>", "<tts_pad>", "<tts_text_bos>", "<tts_text_eod>", "<tts_text_bos_single>"
        ] + (mediaMarker.map { [$0] } ?? [])
        return markers.filter { !$0.isEmpty }.reduce(Self.escape(text)) { value, marker in
            value.replacingOccurrences(of: marker, with: "＜" + marker.dropFirst())
        }
    }

    private func chatML(_ messages: [(role: String, text: String)]) -> String {
        messages.map { "<|im_start|>\($0.role)\n\($0.text)<|im_end|>\n" }.joined()
    }

    private func formatCalls(_ calls: [ToolCall]) throws -> String {
        guard !calls.isEmpty else { return "" }
        let (open, close) = callMarkers
        if family == .lfm {
            let records = try calls.map { call in
                let arguments = try call.arguments.keys.sorted().map { key in
                    let value = try Self.json(call.arguments[key] ?? NSNull())
                    return "\(key)=\(value)"
                }
                return "\(call.name)(\(arguments.joined(separator: ", ")))"
            }
            return open + "[" + records.joined(separator: ", ") + "]" + close
        }
        return try calls.map {
            open + (try Self.json(["name": $0.name, "arguments": $0.arguments])) + close
        }.joined()
    }

    private static func append(
        _ message: (role: String, text: String), to messages: inout [(role: String, text: String)]
    ) {
        if let last = messages.indices.last, messages[last].role == message.role {
            messages[last].text += "\n\n" + message.text
        } else {
            messages.append(message)
        }
    }

    static func escape(_ text: String) -> String {
        // Only alter spellings that the tokenizer could interpret as role or control delimiters.
        let markers = [
            "<|im_start|>", "<|im_end|>", "<|startoftext|>", "<|endoftext|>",
            "<|tool_call_start|>", "<|tool_call_end|>", "<tool_call>", "</tool_call>",
            "<|tool_list_start|>", "<|tool_list_end|>", "<|tool_response_start|>", "<|tool_response_end|>",
            "<tool_response>", "</tool_response>", "<tools>", "</tools>", "<additional_tools>", "</additional_tools>", "<bos>", "<eos>",
            "<start_of_turn>", "<end_of_turn>", "<|turn>", "<turn|>", "<|channel>", "<channel|>",
            "<|think|>", "<think>", "</think>", "<|tool_call>", "<tool_call|>",
            "<|tool_response>", "<tool_response|>", "<|tool>", "<tool|>", "<|\"|>",
            "<__media__>", "<|vision_start|>", "<|vision_end|>", "<|image|>", "<function=", "</function>",
            "<parameter=", "</parameter>",
        ]
        return markers.reduce(text) { value, marker in
            value.replacingOccurrences(of: marker, with: "＜" + marker.dropFirst())
        }
    }

    static func json(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
        return String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "<", with: "\\u003c")
    }
}
