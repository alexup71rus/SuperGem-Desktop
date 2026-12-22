import XCTest
@testable import SuperGemDesktop
import Foundation

@MainActor
func runDesktopModelSmoke() async throws {
    let identity = "SuperGemDesktop.ModelSmoke." + UUID().uuidString
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(identity, isDirectory: true)
    let directory = scratch.appendingPathComponent("Models", isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    guard let defaults = UserDefaults(suiteName: identity) else { throw SuperGemError("Test defaults unavailable") }
    defer {
        defaults.removePersistentDomain(forName: identity)
        try? FileManager.default.removeItem(at: scratch)
    }

    var keys: [String: String] = [:]
    let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
    let weight = scratch.appendingPathComponent("Synthetic Qwen.gguf")
    let projector = scratch.appendingPathComponent("Synthetic mmproj.gguf")
    let mismatched = scratch.appendingPathComponent("Mismatched.gguf")
    try modelFixture(strings: [
        "general.architecture": "qwen35moe",
        "general.name": "Synthetic Qwen",
        "tokenizer.chat_template": "enable_thinking <think>"
    ], integers: ["qwen35moe.context_length": 32768]).write(to: weight)
    try modelFixture(strings: [
        "general.architecture": "clip",
        "general.name": "Synthetic Qwen",
        "clip.vision.projector_type": "qwen3vl_merger"
    ], integers: ["clip.has_vision_encoder": 1]).write(to: projector)
    try modelFixture(strings: ["general.architecture": "clip", "general.name": "Unrelated"],
                     integers: ["clip.has_vision_encoder": 1]).write(to: mismatched)

    let configured = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
    try expectModel(!configured.providerConfigured && !configured.isRemote, "Fresh installation needs explicit provider setup")
    try await configured.importModel(weight)
    guard let initial = configured.current else { throw SuperGemError("Import did not select the model") }
    try expectModel(initial.localURL == weight.resolvingSymlinksInPath(), "Weight URL points to the exact original")
    try expectModel(configured.installedWeightURL(initial) == initial.localURL, "Chat receives the original path")
    try expectModel(initial.family == .qwen35 && configured.capabilities.thinking == .toggle
                    && configured.capabilities.maxContext == 32768 && !configured.capabilities.vision,
                    "Local capabilities come from GGUF metadata")
    try expectModel(!FileManager.default.fileExists(atPath: directory.path), "Reference import does not create weight storage")
    let incompatible = scratch.appendingPathComponent("Other.gguf")
    for metadata in [
        ["general.architecture": "qwen35", "general.type": "adapter"],
        ["general.architecture": "deepseek2", "general.name": "GigaChat"],
        ["general.architecture": "unknown"]
    ] {
        try modelFixture(strings: metadata, integers: [:]).write(to: incompatible)
        do {
            try await configured.importModel(incompatible)
            XCTFail("An unsupported weight should fail before selection")
        } catch LocalEngineError.unsupported {
        } catch let error as SuperGemError where error.message.contains("не содержит") {}
        XCTAssertEqual(configured.current?.id, initial.id)
    }

    do {
        try await configured.setProjector(mismatched, for: initial)
        throw SuperGemError("Wrong vision projector was accepted")
    } catch let error as SuperGemError where error.message.contains("не подходит") {}
    try expectModel(configured.current?.projectorURL == nil, "A rejected projector leaves the model unchanged")
    try await configured.setProjector(projector, for: initial)
    try expectModel(configured.current?.projectorURL == projector.resolvingSymlinksInPath()
                    && configured.capabilities.vision, "Vision projector reaches GenerationRequest without copying")

    let reloaded = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
    await waitForModelMetadata(reloaded)
    guard let restored = reloaded.current else { throw SuperGemError("Saved selection was not restored") }
    try expectModel(restored.id == initial.id && reloaded.capabilities.vision, "Projector and selection survive restart")
    try await reloaded.setProjector(nil, for: restored)
    try expectModel(!reloaded.capabilities.vision && reloaded.current?.projectorURL == nil, "Removing a projector updates capabilities")
    try expectModel(FileManager.default.fileExists(atPath: projector.path), "Removing a projector keeps the original")

    let moved = scratch.appendingPathComponent("Moved Qwen.gguf")
    try FileManager.default.moveItem(at: weight, to: moved)
    let afterMove = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
    await waitForModelMetadata(afterMove)
    guard let movedModel = afterMove.current else { throw SuperGemError("Bookmark did not follow renamed file") }
    try expectModel(movedModel.localURL == moved.resolvingSymlinksInPath(), "Bookmark uses the physical destination")
    try await afterMove.importModel(moved, projector: projector)
    try expectModel(afterMove.installed.count == 1 && afterMove.current?.id == initial.id,
                    "Same content produces one reference and a stable model ID")
    try modelFixture(strings: ["general.architecture": "gemma4"], integers: [:]).write(to: moved, options: .atomic)
    try expectModel(afterMove.current == nil, "A replaced weight needs reimport before generation")
    try await afterMove.importModel(moved)
    try expectModel(afterMove.installed.count == 1 && afterMove.current?.family == .gemma4, "Reimport replaces the stale reference")
    guard let replacement = afterMove.current else { throw SuperGemError("Missing replacement model") }
    afterMove.remove(replacement)
    try expectModel(afterMove.installed.isEmpty && FileManager.default.fileExists(atPath: moved.path),
                    "Removing a reference leaves the original intact")

    var profile = RemoteProfile()
    profile.base = "http://localhost:9000/v1"
    profile.model = "synthetic-chat"
    do {
        try afterMove.selectRemote(profile)
        throw SuperGemError("A provider was selected before explicit setup")
    } catch let error as SuperGemError where error.message.contains("устарел") {}
    try afterMove.saveProvider(profile, newKey: "synthetic-key-sentinel")
    try expectModel(afterMove.providerConfigured && afterMove.hasProviderKey && !afterMove.isRemote,
                    "Saving the credential does not select cloud generation")
    try expectModel(defaults.data(forKey: "savedCloudProviders").flatMap { String(data: $0, encoding: .utf8) }?
        .contains("synthetic-key-sentinel") == false, "Profile defaults do not contain the Keychain secret")
    try afterMove.selectRemote(profile)
    try expectModel(afterMove.isRemote, "A configured model can be explicitly selected")
    let providerReload = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
    try expectModel(providerReload.isRemote && providerReload.remoteProfile.model == profile.model,
                    "Explicit cloud selection survives restart")
    profile.base = "http://localhost:9001/v1"
    try providerReload.saveProvider(profile, newKey: nil)
    try expectModel(keys.isEmpty && !providerReload.isRemote, "Changing endpoints clears the old credential and selection")

    let known = ModelFile.gigaChatLightning.last
    try expectModel(known?.family == .gigachat && known?.isLiteRT == false,
                    "Curated GigaChat Q6 uses GGUF")
    try expectModel(configured.recommendations.allSatisfy { !$0.isLiteRT }, "Desktop offers only GGUF")
    XCTAssertTrue(configured.recommendations.allSatisfy { $0.projector != nil || $0.family == .gigachat })
    try expectModel(!HuggingFace.validRepository("org/..") && !HuggingFace.validAssetPath("../model.gguf"),
                    "Catalogue paths stay inside Hugging Face repositories")
    try await checkDesktopModelCatalogue()

    let staging = ModelDownloadStaging(modelDirectory: directory)
    var managed = replacement
    managed = ModelFile(title: "Managed synthetic", repo: "synthetic/model", file: "weights.gguf",
                        size: managed.size, sha256: managed.sha256, family: .gemma4)
    try staging.prepare(managed)
    let partial = staging.partialURL(for: managed, sha256: managed.sha256)
    try Data("GGUF".utf8).write(to: partial)
    let unrelated = partial.deletingLastPathComponent().appendingPathComponent("keep.txt")
    try Data("keep".utf8).write(to: unrelated)
    try expectModel(staging.restore().first?.bytes == 4, "Restores only the known partial bytes")
    try staging.discard(managed)
    try expectModel(!FileManager.default.fileExists(atPath: partial.path)
                    && FileManager.default.fileExists(atPath: unrelated.path) && staging.restore().isEmpty,
                    "Discard removes only app-managed partial files and the model manifest")

    let managedURL = managed.weight.localURL(in: directory)
    try FileManager.default.copyItem(at: moved, to: managedURL)
    defaults.set(try JSONEncoder().encode([managed]), forKey: "modelIndex")
    defaults.set(managed.id, forKey: "selectedModel")
    let managedCatalog = ModelCatalog(defaults: defaults, directory: directory, credential: credential)
    await waitForModelMetadata(managedCatalog)
    try expectModel(managedCatalog.current?.localURL == managedURL, "Downloaded path honors the configured directory")
    managedCatalog.remove(managed)
    try expectModel(!FileManager.default.fileExists(atPath: managedURL.path)
                    && FileManager.default.fileExists(atPath: moved.path), "Deleting a managed copy keeps the original")
}

private func checkDesktopModelCatalogue() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ModelCatalogueFixtures.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let repos = try await HuggingFace.search("synthetic", session: session)
    try expectModel(repos == ["test/synthetic"], "HF search filters and deduplicates results")
    let models = try await HuggingFace.files("test/synthetic", session: session)
    do {
        _ = try await HuggingFace.files("test/unsupported", session: session)
        XCTFail("Repositories with unsupported GGUF architectures should fail before the download")
    } catch LocalEngineError.unsupported {}
    try expectModel(models.count == 1 && models[0].file == "model-Q4_K_M.gguf",
                    "HF catalog includes single-file GGUF with published checksums")
    let range = HTTPURLResponse(url: models[0].downloadURL, statusCode: 206, httpVersion: nil,
                                headerFields: ["Content-Range": "bytes 64-127/128", "Content-Length": "64"])!
    let end = try AssetTransfer.responseEnd(range, offset: 64, size: 128)
    try expectModel(end == 128, "Transfer resume accepts the precise requested byte range")
}

private final class ModelCatalogueFixtures: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "huggingface.co" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let body: String
        switch url.path {
        case "/api/models":
            body = #"[{"id":"test/synthetic"},{"id":"test/synthetic"},{"id":"test/.."}]"#
        case "/api/models/test/unsupported":
            body = #"{"gguf":{"architecture":"unsupported"},"siblings":[]}"#
        case "/api/models/test/synthetic":
            let sha = String(repeating: "a", count: 64)
            let files = ["model-Q4_K_M.gguf", "model-00001-of-00002.gguf", "../unrelated.gguf", "model.litertlm"]
            let entries = files.map { #"{"rfilename":"\#($0)","lfs":{"sha256":"\#(sha)","size":128}}"# }
            body = #"{"siblings":[\#(entries.joined(separator: ","))]}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func expectModel(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw SuperGemError(message) }
}

@MainActor
private func waitForModelMetadata(_ catalog: ModelCatalog) async {
    for _ in 0..<100 where catalog.checkingModel {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

func modelFixture(strings: [String: String], integers: [String: UInt32]) -> Data {
    var data = Data("GGUF".utf8)
    func number<T: FixedWidthInteger>(_ number: T) {
        var value = number.littleEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
    func string(_ string: String) {
        number(UInt64(string.utf8.count))
        data.append(contentsOf: string.utf8)
    }
    number(UInt32(3))
    number(UInt64(1))
    number(UInt64(strings.count + integers.count))
    for (key, value) in strings.sorted(by: { $0.key < $1.key }) {
        string(key)
        number(UInt32(8))
        string(value)
    }
    for (key, value) in integers.sorted(by: { $0.key < $1.key }) {
        string(key)
        number(UInt32(4))
        number(value)
    }
    return data
}

final class ModelCatalogTests: XCTestCase {
    @MainActor func testCatalog() async throws {
        try await runDesktopModelSmoke()
    }

    @MainActor func testReferencedQwen3VLUsesChatMLWithOptionalVision() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let weight = fixture.root.appending(path: "Qwen3-VL-4B-Instruct-Uncensored-Q8_0.gguf")
        let projector = fixture.root.appending(path: "mmproj-Qwen3-VL-4B-Instruct.gguf")
        try modelFixture(strings: [
            "general.architecture": "qwen3vl",
            "general.name": "Qwen3-VL-4B-Instruct-Uncensored",
            "tokenizer.ggml.pre": "qwen2"
        ], integers: ["qwen3vl.context_length": 32768]).write(to: weight)
        try modelFixture(strings: [
            "general.architecture": "clip",
            "general.basename": "Qwen3-Vl-4B-Instruct",
            "clip.projector_type": "qwen3vl_merger"
        ], integers: ["clip.has_vision_encoder": 1]).write(to: projector)

        try await fixture.models.importModel(weight)
        let model = try XCTUnwrap(fixture.models.current)
        XCTAssertEqual(model.family, .qwen3vl)
        XCTAssertEqual(model.localURL, weight.resolvingSymlinksInPath())
        XCTAssertEqual(fixture.models.capabilities.thinking, .none)
        XCTAssertFalse(fixture.models.capabilities.vision)

        var prompt = LocalPrompt(family: model.family, thinking: false, lfmThinking: false)
        let text = try prompt.render(system: [], conversation: [.init(role: "user", text: "Опиши изображение")], tools: [])
        XCTAssertEqual(text, "<|im_start|>user\nОпиши изображение<|im_end|>\n<|im_start|>assistant\n")

        try await fixture.models.setProjector(projector, for: model)
        XCTAssertTrue(fixture.models.capabilities.vision)
        XCTAssertEqual(fixture.models.current?.projectorURL, projector.resolvingSymlinksInPath())
        XCTAssertEqual(fixture.models.installed.map(\.id), [model.id])
        prompt.mediaMarker = "<__media__>"
        let image = Turn(role: "user", text: "Опиши изображение", images: [Data([0])])
        let vision = try prompt.render(system: [], conversation: [image], tools: [])
        XCTAssertEqual(vision, "<|im_start|>user\n<__media__>Опиши изображение<|im_end|>\n<|im_start|>assistant\n")
    }
}
