import XCTest
@testable import SuperGemDesktop

@MainActor
final class ChatFixture {
    let identity = "DesktopTests." + UUID().uuidString
    let root: URL
    let defaults: UserDefaults
    let skills: SkillLibrary
    let hub: ToolHub
    let models: ModelCatalog

    init(weights: [URL] = [], bundle: URL? = nil, mcp: MCPManager? = nil,
         webSearch: @escaping ToolHub.WebSearch = { _, _, _ in throw SuperGemError("No external HTTP during tests") }) throws {
        root = FileManager.default.temporaryDirectory.appending(path: identity, directoryHint: .isDirectory)
        defaults = try XCTUnwrap(UserDefaults(suiteName: identity))
        let directory = root.appending(path: "Models", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in weights {
            let copy = directory.appending(path: file.lastPathComponent)
            try FileManager.default.linkItem(at: file, to: copy)
        }
        skills = SkillLibrary(directory: root.appending(path: "Skills"), bundledDirectory: bundle, defaults: defaults)
        let kiwix = KiwixStore(directory: root.appending(path: "Kiwix"), defaults: defaults)
        hub = ToolHub(defaults: defaults, kiwix: kiwix, mcp: mcp, documentDirectory: root.appending(path: "Library"), hasSecret: { _ in false },
                      webSearch: webSearch,
                      webRead: { _ in throw SuperGemError("No external HTTP during tests") })
        models = ModelCatalog(defaults: defaults, directory: directory)
    }

    func withModel() async throws {
        let path = root.appending(path: "Synthetic.gguf")
        try modelFixture(strings: ["general.architecture": "qwen35moe", "general.name": "Fixture"],
                         integers: ["qwen35moe.context_length": 32768]).write(to: path)
        try await models.importModel(path)
        try await wait { !self.models.checkingModel }
        XCTAssertNotNil(models.current)
    }

    func workspace(_ engine: any ChatInference) -> DesktopWorkspace {
        DesktopWorkspace(models: models, skills: skills, hub: hub, engine: engine,
                         directory: root.appending(path: "conversations"), adapters: root.appending(path: "adapters"),
                         defaults: defaults)
    }

    func close() {
        hub.mcp.shutdown()
        defaults.removePersistentDomain(forName: identity)
        try? FileManager.default.removeItem(at: root)
    }

    func session(_ engine: any ChatInference, history: String = "chat") -> ChatSession {
        ChatSession(catalog: models, skills: skills, hub: hub, engine: engine, defaults: defaults,
                    store: ChatStore(directory: root.appending(path: history)),
                    studioAdapterDirectory: root.appending(path: "Adapters"))
    }

    func wait(seconds: Int = 6, for condition: () -> Bool) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition() {
            if ContinuousClock.now >= until { throw SuperGemError("Test timed out after \(seconds) seconds") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
