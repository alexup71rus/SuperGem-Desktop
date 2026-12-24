import XCTest
@testable import SuperGemDesktop

private actor ComputeRecordingEngine: ChatInference {
    private(set) var modes: [DesktopCompute.Mode] = []
    private(set) var threads: [Int32] = []

    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        modes.append(options.compute.mode)
        threads.append(options.compute.threads)
        options.onDecode(.init(tokens: 2, seconds: 0.1))
        if modes.count == 1 {
            options.onDecode(.init(tokens: 8, seconds: 0.5))
            return Reply(text: "", calls: [.init(name: "fact_add", arguments: ["text": "Test"])])
        }
        options.onDecode(.init(tokens: 12, seconds: 1.5))
        let text = "Done"
        onText(text)
        return Reply(text: text)
    }
}

final class ComputeModeTests: XCTestCase {
    @MainActor func testImmediateEditAfterSelectionAndReopeningCatalog() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let first = try XCTUnwrap(data.models.current)
        let engine = ComputeRecordingEngine()
        let workspace = data.workspace(engine)
        let session = workspace.chat
        let custom = GenerationSettings(contextLimit: 4096, autoCompact: false, temperature: 0.35, thinking: true)
        session.settings = custom
        session.setComputeMode(.cpu, for: first)
        let url = data.root.appending(path: "Second.gguf")
        try modelFixture(strings: ["general.architecture": "qwen35", "general.name": "Second"],
                         integers: ["qwen35.context_length": 32768]).write(to: url)
        try await data.models.importModel(url)
        let second = try XCTUnwrap(data.models.current)
        XCTAssertEqual(session.settings, GenerationSettings())
        session.settings.temperature = 0.8
        session.draft = "Draft"
        await workspace.newChat()
        XCTAssertEqual(workspace.chat.settings.temperature, 0.8)
        data.models.selectLocal(first)
        XCTAssertEqual(workspace.chat.settings, custom)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: data.identity))
        let models = ModelCatalog(defaults: defaults, directory: data.root.appending(path: "Models"))
        let restored = ChatSession(catalog: models, skills: data.skills, hub: data.hub, engine: engine,
                                   defaults: defaults, studioAdapterDirectory: data.root.appending(path: "Adapters"))
        XCTAssertEqual(models.current?.id, first.id)
        XCTAssertEqual(restored.settings, custom)
        XCTAssertEqual(restored.computeMode(for: first), .cpu)
        restored.setComputeMode(.gpu, for: first)
        models.selectLocal(second)
        XCTAssertEqual(restored.settings.temperature, 0.8)
        XCTAssertFalse(restored.settings.thinking)
        models.selectLocal(first)
        XCTAssertEqual(restored.settings, custom)
        XCTAssertEqual(data.session(engine).computeMode(for: first), .gpu)
    }

    @MainActor func testComputeModePersistsPerModelAndStaysStableAcrossToolRounds() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let first = try XCTUnwrap(data.models.current)
        let engine = ComputeRecordingEngine()
        let session = data.session(engine)

        XCTAssertEqual(session.computeModes(for: first), [.cpu, .gpu])
        session.setComputeMode(.hybrid, for: first)
        XCTAssertEqual(session.computeMode(for: first), .gpu)
        session.setComputeMode(.cpu, for: first)
        let legacy = min(3, DesktopCompute.maximum)
        data.defaults.set(legacy, forKey: "local.cpuThreads")
        let picker = CPUThreadPicker(chat: session, model: first)
        XCTAssertEqual(picker.selection.wrappedValue, legacy)
        picker.selection.wrappedValue = 1
        XCTAssertEqual(data.session(engine).computeSettings(for: first).threads, 1)
        XCTAssertEqual(session.computeMode(for: first), .cpu)
        session.setComputeMode(.gpu, for: first)
        picker.selection.wrappedValue = DesktopCompute.maximum
        XCTAssertEqual(session.computeSettings(for: first).threads, Int32(legacy))
        XCTAssertEqual(data.session(engine).computeMode(for: first), .gpu)

        let otherFile = data.root.appending(path: "Other.gguf")
        try modelFixture(strings: ["general.architecture": "qwen35moe", "general.name": "Other"],
                         integers: ["qwen35moe.context_length": 32768, "qwen35moe.expert_count": 64]).write(to: otherFile)
        try await data.models.importModel(otherFile)
        try await data.wait { !data.models.checkingModel }
        let other = try XCTUnwrap(data.models.installed.first { $0.id != first.id })
        data.models.selectLocal(other)
        XCTAssertEqual(session.computeMode(for: other), .gpu)
        XCTAssertEqual(session.computeSettings(for: other).threads, Int32(legacy))
        XCTAssertTrue(session.computeModes(for: other).contains(.hybrid))
        session.setComputeMode(.hybrid, for: other)
        XCTAssertEqual(data.session(engine).computeMode(for: other), .hybrid)
        session.setCPUThreads(DesktopCompute.maximum, for: other)
        session.setCPUThreads(0, for: other)
        XCTAssertEqual(session.computeSettings(for: other).threads, Int32(DesktopCompute.maximum))
        data.models.selectLocal(first)
        XCTAssertEqual(session.computeMode(for: first), .gpu)

        session.toolsEnabled = true
        session.draft = "Remember this"
        session.send()
        try await data.wait { session.approval != nil || !session.busy }
        XCTAssertNotNil(session.approval)
        session.setComputeMode(.cpu, for: first)
        XCTAssertEqual(session.computeMode(for: first), .gpu)
        DesktopCompute.setMode(.cpu, for: first.id, defaults: data.defaults)
        session.answer(true)
        try await data.wait { !session.busy }
        XCTAssertEqual(session.items.last?.text, "Done")
        let answer = try XCTUnwrap(session.items.last)
        XCTAssertEqual(answer.decode?.rate, 10)
        XCTAssertEqual(try JSONDecoder().decode(ChatItem.self, from: JSONEncoder().encode(answer)).decode,
                       DecodeSample(tokens: 20, seconds: 2))

        session.toolsEnabled = false
        session.draft = "Answer again"
        session.send()
        try await data.wait { !session.busy }
        XCTAssertEqual(session.items.last?.decode?.rate, 8)
        let modes = await engine.modes
        XCTAssertEqual(modes, [.gpu, .gpu, .cpu])
        let counts = await engine.threads
        XCTAssertEqual(counts, [Int32(legacy), Int32(legacy), 1])
    }

    #if DEBUG
    @MainActor func testThreadChangeOnLoadedCPUModel() async throws {
        guard let path = ProcessInfo.processInfo.environment["SUPERGEM_TEST_CPU"], path.hasPrefix("/") else {
            throw XCTSkip("Set SUPERGEM_TEST_CPU to test thread changes on a local GGUF")
        }
        let directory = URL(filePath: path, directoryHint: .isDirectory)
        let file = try XCTUnwrap(ModelFile.knownModels.filter { $0.weight.isInstalled(in: directory) }
            .min { $0.size < $1.size })
        let data = try ChatFixture(weights: [file.weight.localURL(in: directory), file.projectorURL(in: directory)].compactMap { $0 })
        defer { data.close() }
        data.models.selectLocal(file)
        try await data.wait { !data.models.checkingModel }
        let model = try XCTUnwrap(data.models.current)
        let engine = LocalEngine()
        let chat = data.session(engine)
        chat.setComputeMode(.cpu, for: model)
        chat.settings.temperature = 0
        chat.toolsEnabled = false
        let picker = CPUThreadPicker(chat: chat, model: model)
        for (index, count) in [DesktopCompute.defaultThreads, DesktopCompute.maximum, min(4, DesktopCompute.maximum)].enumerated() {
            picker.selection.wrappedValue = count
            chat.draft = "Сколько будет \(index + 2) + 2? Ответь только цифрой."
            chat.send()
            try await data.wait(seconds: 90) { !chat.busy }
            XCTAssertNil(chat.error)
            XCTAssertFalse(chat.items.last?.text.isEmpty ?? true)
            let actual = await engine.textThreadCounts
            let loads = await engine.weightLoadCount
            let reuse = await engine.reusedTokenCount
            print("CPU \(model.displayName) · decode/batch \(actual) · weight loads \(loads) · reused tokens \(reuse)")
            XCTAssertEqual(actual, [Int32(count), Int32(count)])
            XCTAssertEqual(loads, 1)
            if index > 0 { XCTAssertGreaterThan(reuse, 0) }
        }
        await engine.unload()
    }
    #endif
}
