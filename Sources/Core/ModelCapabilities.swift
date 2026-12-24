import Foundation

enum ModelMetadata {
    struct Inspection: Sendable {
        let family: ModelFamily
        let capabilities: ModelCapabilities
    }

    static func capabilities(weight: URL, projector: URL?) throws -> ModelCapabilities {
        try inspect(weight: weight, projector: projector).capabilities
    }

    static func inspect(weight: URL, projector: URL?) throws -> Inspection {
        let model = try GGUFHeader(url: weight)
        guard let architecture = model.text("general.architecture"), architecture != "clip",
              !["adapter", "mmproj"].contains(model.text("general.type") ?? "") else {
            throw SuperGemError("Этот файл GGUF не содержит языковую модель.")
        }
        let template = model.text("tokenizer.chat_template") ?? ""
        let name = model.text("general.basename") ?? model.text("general.name") ?? ""
        let normalizedName = compact(name)
        let fineTune = compact(model.text("general.finetune") ?? "")
        let thinking: ThinkingSupport
        switch architecture {
        case "lfm3" where !normalizedName.contains("omni") && !normalizedName.contains("audio"):
            thinking = template.contains("enable_thinking") && template.contains("<think>") ? .toggle : .none
        case "gemma4":
            thinking = template.contains("<|think|>") ? .toggle : .none
        case "qwen3", "qwen3moe", "qwen3vl", "qwen35", "qwen35moe":
            thinking = qwenThinking(template: template, name: name, fineTune: fineTune)
        case "lfm2" where normalizedName.contains("thinking") || fineTune.contains("thinking"):
            thinking = .always
        default:
            thinking = .none
        }
        let family = try ModelFamily.localFormat(architecture: architecture,
                                                 tokenizer: model.text("tokenizer.ggml.pre") ?? "",
                                                 template: template, name: name).family
        let vision = projector.flatMap { try? GGUFHeader(url: $0) }
            .map { supportsImages(model: model, projector: $0, architecture: architecture, family: family) } ?? false
        let maxContext = model.integer(architecture + ".context_length")
            .flatMap { $0 > 0 ? Int(exactly: $0) : nil }
        let defaultTemperature: Float?
        switch family {
        case .gigachat: defaultTemperature = 0
        case .qwen35: defaultTemperature = ModelFamily.qwen35Temperature(thinking: thinking == .always)
        default: defaultTemperature = model.float("general.sampling.temp")
        }
        return Inspection(family: family, capabilities: ModelCapabilities(
            thinking: thinking, maxContext: maxContext, vision: vision,
            details: model.text("general.name") ?? architecture,
            defaultTemperature: defaultTemperature,
            hasExperts: (model.integer(architecture + ".expert_count") ?? 0) > 1
        ))
    }

    // Instruct templates can strip thoughts from history without ever
    // requesting a thought prefix for the next assistant turn.
    static func qwenThinking(template: String, name: String, fineTune: String) -> ThinkingSupport {
        guard template.contains("<think>") else { return .none }
        if template.contains("enable_thinking") { return .toggle }
        return compact(name).contains("thinking") || compact(fineTune).contains("thinking") ? .always : .none
    }

    private static func supportsImages(model: GGUFHeader, projector: GGUFHeader, architecture: String, family: ModelFamily) -> Bool {
        guard projector.text("general.architecture") == "clip",
              projector.integer("clip.has_vision_encoder") == 1,
              let projectorType = projector.text("clip.vision.projector_type") ?? projector.text("clip.projector_type")
        else { return false }
        // The published JoyCaption projector has the generic name "vit".
        if family == .joyCaption {
            return projectorType == "mlp" && projector.integer("clip.has_llava_projector") == 1
                && projector.integer("clip.vision.image_size") == 384 && projector.integer("clip.vision.patch_size") == 14
                && projector.integer("clip.vision.embedding_length") == 1152 && projector.integer("clip.vision.block_count") == 26
        }
        guard let name = model.text("general.basename") ?? model.text("general.name"),
              let projectorName = projector.text("general.basename") ?? projector.text("general.name") else { return false }
        let weightName = compact(name)
        let visionName = compact(projectorName)
        let matchesName = weightName == visionName
            || (architecture == "qwen3vl" && weightName == "qwen3vl4binstructuncensored" && visionName == "qwen3vl4binstruct")
        guard matchesName else { return false }
        switch architecture {
        case "lfm3": return projectorType == "lfm3vl"
        case "gemma4": return projectorType == "gemma4v" || projectorType == "gemma4"
        case "qwen3vl", "qwen35", "qwen35moe": return projectorType == "qwen3vl_merger"
        default: return false
        }
    }

    private static func compact(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

private struct GGUFHeader {
    private var strings: [String: String] = [:]
    private var integers: [String: UInt64] = [:]
    private var floats: [String: Float] = [:]
    private static let textKeys: Set<String> = [
        "general.architecture", "general.type", "general.name", "general.basename", "general.finetune",
        "tokenizer.chat_template", "tokenizer.ggml.pre", "clip.vision.projector_type", "clip.projector_type"
    ]

    private static let projectorIntegerKeys: Set<String> = [
        "clip.has_vision_encoder", "clip.has_llava_projector", "clip.vision.image_size",
        "clip.vision.patch_size", "clip.vision.embedding_length", "clip.vision.block_count"
    ]

    init(url: URL) throws {
        let reader = try HeaderReader(url: url)
        guard try reader.take(4).elementsEqual("GGUF".utf8),
              (2...3).contains(try reader.integer(4)) else { throw HeaderReader.invalid }
        _ = try reader.integer(8) // Tensor count
        let count = try reader.integer(8)
        guard count <= 65_536 else { throw HeaderReader.invalid }
        for _ in 0..<count {
            try Task.checkCancellation()
            let key = try reader.string(maxLength: 1024)
            let type = try reader.integer(4)
            if type == 6 && key == "general.sampling.temp" {
                let value = Float(bitPattern: UInt32(try reader.integer(4)))
                if value.isFinite && (0...2).contains(value) { floats[key] = value }
            } else if type == 8 && Self.textKeys.contains(key) {
                strings[key] = try reader.string(maxLength: 256_000)
            } else if key.hasSuffix(".context_length") || key.hasSuffix(".expert_count") || Self.projectorIntegerKeys.contains(key) {
                switch type {
                case 0, 1, 7: integers[key] = try reader.integer(1)
                case 2, 3: integers[key] = try reader.integer(2)
                case 4, 5: integers[key] = try reader.integer(4)
                case 10, 11: integers[key] = try reader.integer(8)
                default: try reader.skipValue(type)
                }
            } else {
                try reader.skipValue(type)
            }
        }
    }

    func text(_ key: String) -> String? { strings[key] }
    func integer(_ key: String) -> UInt64? { integers[key] }
    func float(_ key: String) -> Float? { floats[key] }
}

private final class HeaderReader {
    static var invalid: SuperGemError { SuperGemError("Не удалось прочитать заголовок GGUF.") }
    private let file: FileHandle
    private let end: UInt64
    private var offset: UInt64 = 0
    private var buffer = Data()
    private var bufferStart: UInt64 = 0

    init(url: URL) throws {
        file = try FileHandle(forReadingFrom: url)
        end = min(try file.seekToEnd(), 128 * 1024 * 1024)
    }

    deinit { try? file.close() }

    func take(_ size: UInt64) throws -> Data.SubSequence {
        guard size <= end - offset else { throw Self.invalid }
        if offset < bufferStart || offset + size > bufferStart + UInt64(buffer.count) {
            try file.seek(toOffset: offset)
            bufferStart = offset
            buffer = try file.read(upToCount: Int(min(end - offset, max(64 * 1024, size)))) ?? Data()
        }
        let start = Int(offset - bufferStart)
        let length = Int(size)
        guard start + length <= buffer.count else { throw Self.invalid }
        offset += size
        return buffer[start..<(start + length)]
    }

    func integer(_ bytes: UInt64) throws -> UInt64 {
        try take(bytes).enumerated().reduce(0) { $0 | (UInt64($1.element) << ($1.offset * 8)) }
    }

    func string(maxLength: UInt64) throws -> String {
        let length = try integer(8)
        guard length <= maxLength, let string = String(bytes: try take(length), encoding: .utf8) else { throw Self.invalid }
        return string
    }

    private func skip(_ size: UInt64) throws {
        guard size <= end - offset else { throw Self.invalid }
        offset += size
    }

    private func width(_ type: UInt64) -> UInt64? {
        switch type {
        case 0, 1, 7: return 1
        case 2, 3: return 2
        case 4, 5, 6: return 4
        case 10, 11, 12: return 8
        default: return nil
        }
    }

    func skipValue(_ type: UInt64) throws {
        if let size = width(type) { try skip(size); return }
        if type == 8 { try skip(integer(8)); return }
        guard type == 9 else { throw Self.invalid }
        let item = try integer(4)
        let count = try integer(8)
        if let size = width(item) {
            guard count <= (end - offset) / size else { throw Self.invalid }
            try skip(count * size)
        } else {
            guard item == 8, count <= 2_000_000, count <= (end - offset) / 8 else { throw Self.invalid }
            for index in 0..<count {
                if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                try skip(integer(8))
            }
        }
    }
}
