import Foundation
import CryptoKit

extension FileHandle {
    func sha256FromStart() throws -> String {
        try seek(toOffset: 0)
        var hash = SHA256()
        // Foundation can retain autoreleased read buffers for the entire detached task.
        // Drain each chunk before reading the next one, even for multi-GB downloads.
        while true {
            try Task.checkCancellation()
            let finished = try autoreleasepool {
                guard let block = try read(upToCount: 2 * 1024 * 1024), !block.isEmpty else { return true }
                hash.update(data: block)
                return false
            }
            if finished { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct ModelProjector: Codable, Hashable, Sendable {
    let file: String
    let size: Int64
    let sha256: String
}

struct ModelAsset: Sendable {
    enum Format: String {
        case gguf, litertlm

        var title: String { self == .gguf ? "GGUF" : "LiteRT-LM" }
        var header: Data { Data((self == .gguf ? "GGUF" : "LITERTLM").utf8) }
    }

    let repo: String
    let file: String
    let size: Int64
    let sha256: String
    var format: Format { file.lowercased().hasSuffix(".litertlm") ? .litertlm : .gguf }

    var hasValidSHA256: Bool { Self.validSHA256(sha256) }

    static func validSHA256(_ sha256: String) -> Bool {
        sha256.utf8.count == 64 && sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func localURL(in directory: URL) -> URL { directory.appendingPathComponent(sha256 + "." + format.rawValue) }
    var downloadURL: URL { URL(string: "https://huggingface.co")!.appending(path: repo).appending(path: "resolve/main").appending(path: file) }
    func isInstalled(in directory: URL) -> Bool {
        guard hasValidSHA256 else { return false }
        let localURL = localURL(in: directory)
        guard let values = try? localURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == Int(exactly: size),
              let handle = try? FileHandle(forReadingFrom: localURL) else { return false }
        defer { try? handle.close() }
        let header = format.header
        return (try? handle.read(upToCount: header.count)) == header
    }

    func verify(at url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try handle.seekToEnd() == size else { throw ModelIntegrityError.incomplete }
        try handle.seek(toOffset: 0)
        let header = format.header
        guard try handle.read(upToCount: header.count) == header else { throw ModelIntegrityError.invalidFormat(format) }
        guard try handle.sha256FromStart() == sha256 else { throw ModelIntegrityError.checksum }
    }
}

struct ModelFile: Identifiable, Codable, Hashable, Sendable {
    let title: String
    let repo: String
    let file: String
    let size: Int64
    let sha256: String
    var family: ModelFamily
    var projector: ModelProjector? = nil
    var referencedWeight: ReferencedGGUF? = nil
    var referencedProjector: ReferencedGGUF? = nil
    var installedDirectory: URL? = nil
    var isReferenced: Bool { referencedWeight != nil }
    var id: String { sha256 }
    var formattedSize: String { Self.format(size + (projector?.size ?? 0)) }
    var formattedWeightSize: String { Self.format(size) }
    var formattedProjectorSize: String? { projector.map { Self.format($0.size) } }
    var formattedInstalledSize: String { Self.format(size + (projectorURL == nil ? 0 : (projector?.size ?? 0))) }
    var downloadURL: URL { weight.downloadURL }
    var localURL: URL { referencedWeight?.url ?? weight.localURL(in: installedDirectory ?? Self.directory) }
    var projectorURL: URL? { projectorURL(in: installedDirectory ?? Self.directory) }
    var isAvailable: Bool {
        referencedWeight?.isAvailable ?? weight.isInstalled(in: installedDirectory ?? Self.directory)
    }
    var requiresDownload: Bool { !isReferenced && (!isAvailable || (projector != nil && projectorURL == nil)) }
    func projectorURL(in directory: URL) -> URL? {
        if let referencedProjector { return referencedProjector.isAvailable ? referencedProjector.url : nil }
        return projection.flatMap { $0.isInstalled(in: directory) ? $0.localURL(in: directory) : nil }
    }
    var weight: ModelAsset { .init(repo: repo, file: file, size: size, sha256: sha256) }
    var projection: ModelAsset? {
        projector.map { .init(repo: repo, file: $0.file, size: $0.size, sha256: $0.sha256) }
    }
    var assets: [ModelAsset] { [weight] + (projection.map { [$0] } ?? []) }
    static var directory: URL {
        DesktopPaths.root.appendingPathComponent("Models", isDirectory: true)
    }

    static func format(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file).locale(Locale(identifier: "ru_RU")))
    }

    var isLiteRT: Bool { weight.format == .litertlm }
    var displayName: String {
        if file == "gemma-4-E4B-it-Q8_0.gguf" { return title + " Q8" }
        return title
    }
    static let featured = [
        ModelFile(title: "Gemma 4 · E2B", repo: "unsloth/gemma-4-E2B-it-GGUF", file: "gemma-4-E2B-it-Q4_K_M.gguf", size: 3106738272, sha256: "740185b21d22ceb83a11c3aa62ad5842ef32c70f6096d756bbee85a1e4ec34b8", family: .gemma4,
                  projector: .init(file: "mmproj-F16.gguf", size: 985654080, sha256: "140be8d7849741f88c50757d529b84373ee8e27052cc2236855b537f4a8215fa")),
        ModelFile(title: "LFM 3 VL · 2B", repo: "LiquidAI/LFM3-VL-2B-GGUF", file: "LFM3-VL-2B-Q4_K_M.gguf", size: 1099627808, sha256: "56dac2e192ff0d9ab8507f4f1aeb4aed0463449bbbefaac79497f041c95f21eb", family: .lfm3,
                  projector: .init(file: "mmproj-LFM3-VL-2B-Q8_0.gguf", size: 203031872, sha256: "c5c5b58d544a18da919172d2d0368090ea1a4a351b6feb7f8a326a264a5918ab")),
        ModelFile(title: "Qwen 3.5 · 4B", repo: "unsloth/Qwen3.5-4B-GGUF",
                  file: "Qwen3.5-4B-Q4_K_M.gguf", size: 2740937888,
                  sha256: "00fe7986ff5f6b463e62455821146049db6f9313603938a70800d1fb69ef11a4", family: .qwen35,
                  projector: .init(file: "mmproj-F16.gguf", size: 672423616,
                                   sha256: "cd88edcf8d031894960bb0c9c5b9b7e1fea6ebee02b9f7ce925a00d12891f864")),
        ModelFile(title: "Gemma 4 · E4B", repo: "unsloth/gemma-4-E4B-it-GGUF", file: "gemma-4-E4B-it-Q4_K_M.gguf", size: 4977171584, sha256: "85a896a047553e842f25297ee5b031d64ff30147d9c4af17b1e4b394cd1fab87", family: .gemma4,
                  projector: .init(file: "mmproj-F16.gguf", size: 990372672, sha256: "ddf46c21d7078e95338cfc22306b19b276a29a5ad089023449dd54d4b6170a51")),
        ModelFile(title: "Qwen 3.5 · 9B", repo: "unsloth/Qwen3.5-9B-GGUF",
                  file: "Qwen3.5-9B-Q4_K_S.gguf", size: 5394097376,
                  sha256: "023713a5240bf58a84d2890a30deb2e0485abb5b9b9c33ba67596e9248b35f80", family: .qwen35,
                  projector: .init(file: "mmproj-F16.gguf", size: 918166080,
                                   sha256: "f70dc3509053962b0d0d3ee8a7eacebf5d60aa560cad78254ae8698516ae029f")),
        ModelFile(title: "JoyCaption Beta One · Q4_K",
                  repo: "concedo/llama-joycaption-beta-one-hf-llava-mmproj-gguf",
                  file: "Llama-Joycaption-Beta-One-Hf-Llava-Q4_K.gguf", size: 4_920_735_936,
                  sha256: "e8ae55dd07e61d541ab741d6ed63e7810192cea65d7ef8cda69b2a99fb06dc15", family: .joyCaption,
                  projector: .init(file: "llama-joycaption-beta-one-llava-mmproj-model-f16.gguf", size: 877_771_808,
                                   sha256: "94002cb5c354c7c9e538e64f37d593db9eceeca2e94573bae6cd3b2bd8bb1952")),
        ModelFile(title: "Gemma 4 · E4B", repo: "unsloth/gemma-4-E4B-it-GGUF",
                  file: "gemma-4-E4B-it-Q8_0.gguf", size: 8192953472,
                  sha256: "f8854aa4480df62585a279e7ca0a881554fc18a41c59c4f62642d16a2ae47012", family: .gemma4),
        ModelFile(title: "LFM 3 · 1.7B", repo: "LiquidAI/LFM3-1.7B-GGUF", file: "LFM3-1.7B-Q4_K_M.gguf", size: 1099627808, sha256: "3793e1e6e2266919d6e015287221b41100175a98eddaba92e111aed3b05c93c4", family: .lfm3),
        ModelFile(title: "LFM 2.5 · 1.2B", repo: "LiquidAI/LFM2.5-1.2B-Instruct-GGUF", file: "LFM2.5-1.2B-Instruct-Q4_K_M.gguf", size: 730895168, sha256: "b1b3de114215d9507409a662a501a631095a479a419584e8a2ded6304b19b4f5", family: .lfm),
        ModelFile(title: "Qwen 3 · 1.7B", repo: "unsloth/Qwen3-1.7B-GGUF", file: "Qwen3-1.7B-Q4_K_M.gguf", size: 1107409472, sha256: "b139949c5bd74937ad8ed8c8cf3d9ffb1e99c866c823204dc42c0d91fa181897", family: .qwen3),
        ModelFile(title: "Gemma 3 · 1B", repo: "unsloth/gemma-3-1b-it-GGUF", file: "gemma-3-1b-it-Q4_K_M.gguf", size: 806058272, sha256: "8270790f3ab69fdfe860b7b64008d9a19986d8df7e407bb018184caa08798ebd", family: .gemma3),
        ModelFile(title: "LFM 2.5 · 350M", repo: "LiquidAI/LFM2.5-350M-GGUF", file: "LFM2.5-350M-Q4_K_M.gguf", size: 229312224, sha256: "7e6f72643caafc9a68256686638c4d7916f2cec76d1df478d4c3ddcd95a6aed4", family: .lfm)
    ]

    static let gigaChatLightning = [
        ModelFile(title: "GigaChat 3.1 Lightning · Q4_K_M", repo: "ai-sage/GigaChat3.1-10B-A1.8B-GGUF",
                  file: "GigaChat3.1-10B-A1.8B-q4_K_M.gguf", size: 6_474_702_976,
                  sha256: "68a8732fb5cee04f83ebffd7924e15c534d4442c5a43d2ba9e2041fe310b8deb", family: .gigachat),
        ModelFile(title: "GigaChat 3.1 Lightning · Q6_K", repo: "ai-sage/GigaChat3.1-10B-A1.8B-GGUF",
                  file: "GigaChat3.1-10B-A1.8B-q6_K.gguf", size: 8_782_243_456,
                  sha256: "26da505491dae300f6521c669e2de582f576957eff355b534b8dae387d2ac9cc", family: .gigachat)
    ]

    static let knownModels = featured + gigaChatLightning

    static func guess(_ name: String) -> ModelFamily {
        if ModelFamily.isJoyCaptionName(name) { return .joyCaption }
        let compact = name.lowercased().filter { $0.isLetter || $0.isNumber }
        if compact.contains("lfm3") { return .lfm3 }
        if compact.contains("lfm2") { return .lfm }
        if compact.contains("gemma4") { return .gemma4 }
        if compact.contains("gemma3") { return .gemma3 }
        if compact.contains("qwen35") { return .qwen35 }
        if compact.contains("qwen3vl") { return .qwen3vl }
        if compact.contains("qwen3") { return .qwen3 }
        if compact.contains("gigachat3110ba18b") || compact.contains("gigachat31lightning") { return .gigachat }
        return .auto
    }
}

struct ReferencedGGUF: Codable, Hashable, Sendable {
    let url: URL
    let bookmark: Data?
    let identity: Identity

    struct Identity: Codable, Hashable, Sendable {
        let size: Int64
        let modification: Date
        let inode: UInt64?
        let device: UInt64?

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.int64Value, size >= 24,
                  let modification = attributes[.modificationDate] as? Date else {
                throw SuperGemError("Выберите обычный файл GGUF.")
            }
            self.size = size
            self.modification = modification
            inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            device = (attributes[.systemNumber] as? NSNumber)?.uint64Value
        }
    }

    init(_ url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "gguf" else {
            throw SuperGemError("Выберите файл с расширением .gguf.")
        }
        let url = url.resolvingSymlinksInPath().standardizedFileURL
        self.url = url
        identity = try Identity(url)
        bookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    var isAvailable: Bool { (try? Identity(url)) == identity }

    func restored() -> Self {
        guard !isAvailable, let bookmark else { return self }
        var stale = false
        guard let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                      relativeTo: nil, bookmarkDataIsStale: &stale),
              let moved = try? Self(resolved), moved.identity == identity else { return self }
        return moved
    }

    func checksum() throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 4) == ModelAsset.Format.gguf.header else {
            throw ModelIntegrityError.invalidFormat(.gguf)
        }
        let digest = try handle.sha256FromStart()
        guard isAvailable else { throw SuperGemError("Файл изменился во время проверки.") }
        return digest
    }
}

enum ModelIntegrityError: LocalizedError {
    case incomplete, invalidFormat(ModelAsset.Format), checksum

    var errorDescription: String? {
        switch self {
        case .incomplete: "Файл модели загружен не полностью."
        case .invalidFormat(let format): "Файл не в формате \(format.title)."
        case .checksum: "Контрольная сумма файла не совпала. Обновите результаты поиска."
        }
    }
}
