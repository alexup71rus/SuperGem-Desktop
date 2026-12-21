import XCTest
@testable import SuperGemDesktop

actor ScriptedEngine: ChatInference {
    typealias Step = ([Turn], [ToolSpec]) throws -> Reply
    var steps: [Step]
    private(set) var sessions = 0

    init(_ steps: [Step]) { self.steps = steps }
    func unload() {}
    func resetConversation() async { sessions += 1 }

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        try Task.checkCancellation()
        guard !steps.isEmpty else { throw SuperGemError("Unexpected generation") }
        let reply = try steps.removeFirst()(messages, tools)
        if !reply.text.isEmpty { onText(reply.text) }
        return reply
    }
}

final class SessionTests: XCTestCase {
    @MainActor func testSwitchImmediatelyAfterInterruptedResponse() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        let directory = data.root.appending(path: "chat")
        let snapshot = ChatSnapshot(items: [ChatItem(user: true, text: "Вопрос"), ChatItem(user: false, text: "Начало")],
                                    contextStart: 0, currentScope: "local", memory: ContextMemory(), usage: 5, generating: true)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ChatStore(directory: directory).save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
        let session = data.session(ScriptedEngine([]))
        XCTAssertEqual(session.items.last?.interruption, .closed)
        try await session.pauseHistory(discarding: false)
        let manifest = try Data(contentsOf: directory.appending(path: "Index.plist"))
        let state = try PropertyListSerialization.propertyList(from: manifest, format: nil) as? [String: Any]
        XCTAssertEqual(state?["generating"] as? Bool, false)
        XCTAssertEqual(try ChatStore(directory: directory).load()?.items.last?.interruption, .closed)
    }

    @MainActor func testClearAllKeepsModelsAndMemoryAndCannotRestoreAnOldChat() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let selected = try XCTUnwrap(data.models.current)
        try data.hub.saveFact(id: nil, text: "Отдельный факт")
        let engine = ScriptedEngine([{ _, _ in Reply(text: "Один") }, { _, _ in Reply(text: "Два") }])
        let app = data.workspace(engine)
        app.chat.toolsEnabled = false
        let first = app.chat
        first.draft = "Первый"
        app.submit()
        try await data.wait { !first.busy }
        await app.newChat()
        app.chat.draft = "Незавершённое"
        await app.newChat()
        let second = app.chat
        second.draft = "Второй"
        app.submit()
        await app.removeAllChats()
        XCTAssertTrue(app.chat === second)
        try await data.wait { !second.busy }
        XCTAssertEqual(app.conversations.count, 3)
        second.draft = "Остаток"
        let oldIDs = Set(app.conversations.map(\.id))
        let unrelated = data.root.appending(path: "conversations/README.txt")
        try Data([42]).write(to: unrelated)
        await app.removeAllChats()
        await first.saveForBackground()
        await second.saveForBackground()
        XCTAssertNil(app.message)
        XCTAssertFalse(oldIDs.contains(app.tab.id))
        XCTAssertTrue(app.conversations.isEmpty)
        XCTAssertTrue(app.chat.items.isEmpty && app.chat.draft.isEmpty)
        XCTAssertTrue(data.workspace(engine).conversations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([42]))
        XCTAssertEqual(data.hub.facts.count, 1)
        XCTAssertEqual(app.models.current?.id, selected.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: selected.localURL.path))
    }

    @MainActor func testSwitchPreservesHistoryAndDrafts() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.last?.text, "First")
                return Reply(text: "One")
            },
            { messages, _ in
                XCTAssertFalse(messages.contains { $0.text.contains("First") })
                return Reply(text: "Two")
            }
        ])
        let app = data.workspace(engine)
        let first = app.tab.id
        app.chat.toolsEnabled = false
        app.chat.draft = "First"
        app.submit()
        try await data.wait { !app.chat.busy }
        XCTAssertEqual(app.chat.items.last?.text, "One")
        app.rename(first, to: "Retitled")
        app.chat.draft = "In progress"
        await app.newChat()
        let second = app.tab.id
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(app.chat.draft.isEmpty)
        app.chat.draft = "Another"
        app.submit()
        try await data.wait { !app.chat.busy }
        XCTAssertEqual(app.chat.items.last?.text, "Two")
        await app.select(first)
        XCTAssertEqual(app.chat.items.map(\.text), ["First", "One"])
        XCTAssertEqual(app.chat.draft, "In progress")
        await app.chat.saveForBackground()
        let restored = data.workspace(engine)
        XCTAssertEqual(restored.tab.id, first)
        XCTAssertEqual(restored.conversations.count, 2)
        XCTAssertEqual(restored.conversations.first(where: { $0.id == first })?.title, "Retitled")
        XCTAssertTrue(restored.chat.draft.isEmpty)
        XCTAssertEqual(restored.chat.items.last?.text, "One")
        await restored.remove(first)
        XCTAssertEqual(restored.tab.id, second)
        XCTAssertEqual(restored.chat.items.last?.text, "Two")
        await restored.remove(second)
        XCTAssertTrue(restored.conversations.isEmpty)
        XCTAssertTrue(restored.chat.items.isEmpty)
        XCTAssertTrue(data.workspace(engine).conversations.isEmpty)
    }

    @MainActor func testToolsStayOffAndInvalidCallsNeverExecute() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([
            { _, tools in
                XCTAssertFalse(tools.contains { ["shell", "exec", "terminal", "run_command"].contains($0.name) })
                return Reply(text: "", calls: [
                    ToolCall(name: "fact_add", arguments: ["text": "Uncommitted"]),
                    ToolCall(name: "unknown", arguments: [:])
                ])
            },
            { _, _ in Reply(text: "Unavailable") },
            { _, tools in XCTAssertTrue(tools.isEmpty); return Reply(text: "Offline") }
        ])
        let session = data.session(engine)
        session.draft = "Test invalid batch"
        session.send()
        try await data.wait { !session.busy || session.approval != nil }
        XCTAssertNil(session.approval)
        if session.busy { session.stop() }
        XCTAssertTrue(data.hub.facts.isEmpty)
        XCTAssertEqual(session.items.last?.text, "Unavailable")
        session.selectedGroup = .facts
        session.toolsEnabled = false
        XCTAssertNil(session.selectedGroup)
        session.draft = "No tools"
        session.send()
        try await data.wait { !session.busy }
        XCTAssertEqual(session.items.last?.text, "Offline")
        await session.saveForBackground()
    }

    @MainActor func testApprovalRequiredForFactAndRestoredHistoryNeverExecutes() async throws {
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let engine = ScriptedEngine([
            { _, _ in Reply(text: "", calls: [.init(name: "fact_add", arguments: ["text": "Red"])]) },
            { messages, _ in
                XCTAssertEqual(messages.last?.role, "tool")
                return Reply(text: "Saved")
            }
        ])
        let session = data.session(engine)
        session.draft = "Remember"
        session.send()
        try await data.wait { session.approval != nil || !session.busy }
        XCTAssertNotNil(session.approval)
        XCTAssertTrue(data.hub.facts.isEmpty)
        await session.saveForBackground()
        let snapshot = data.session(engine)
        XCTAssertEqual(snapshot.items.last?.interruption, .approvalNotGranted)
        XCTAssertNil(snapshot.approval)
        XCTAssertTrue(data.hub.facts.isEmpty)
        session.answer(true)
        try await data.wait { !session.busy }
        XCTAssertEqual(data.hub.facts.map(\.text), ["Red"])
        await session.saveForBackground()
        let reopened = data.session(engine)
        XCTAssertEqual(reopened.items.last?.text, "Saved")
        XCTAssertEqual(data.hub.facts.count, 1)
    }
}
