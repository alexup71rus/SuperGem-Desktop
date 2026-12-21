import XCTest
@testable import SuperGemDesktop

private actor ComputeRecordingEngine: ChatInference {
    private(set) var modes: [DesktopCompute.Mode] = []

    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        modes.append(options.compute)
        if modes.count == 1 {
            return Reply(text: "", calls: [.init(name: "fact_add", arguments: ["text": "Test"])])
        }
        let text = "Done"
        onText(text)
        return Reply(text: text)
    }
}

final class ComputeModeTests: XCTestCase {
    @MainActor func testComputeModePersistsPerModelAndStaysStableAcrossToolRounds() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let first = try XCTUnwrap(data.models.current)
        let engine = ComputeRecordingEngine()
        let session = data.session(engine)

        XCTAssertEqual(session.computeMode(for: first), .cpu)
        session.setComputeMode(.gpu, for: first)
        XCTAssertEqual(data.session(engine).computeMode(for: first), .gpu)

        let otherFile = data.root.appending(path: "Other.gguf")
        try modelFixture(strings: ["general.architecture": "qwen35moe", "general.name": "Other"],
                         integers: ["qwen35moe.context_length": 32768]).write(to: otherFile)
        try await data.models.importModel(otherFile)
        try await data.wait { !data.models.checkingModel }
        let other = try XCTUnwrap(data.models.installed.first { $0.id != first.id })
        data.models.selectLocal(other)
        XCTAssertEqual(session.computeMode(for: other), .cpu)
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

        session.toolsEnabled = false
        session.draft = "Answer again"
        session.send()
        try await data.wait { !session.busy }
        let modes = await engine.modes
        XCTAssertEqual(modes, [.gpu, .gpu, .cpu])
    }
}
