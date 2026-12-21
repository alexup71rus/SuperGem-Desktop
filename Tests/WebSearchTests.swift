import XCTest
@testable import SuperGemDesktop

final class WebSearchTests: XCTestCase {
    func testOrganicResultsKeepSnippetsAndUnwrapOnlySearchRedirects() throws {
        let html = """
        <div class="result result--ad"><a class="result__a" href="https://ads.example.org/">Ad</a></div>
        <div class="result"><a class="result__a" href="javascript:void()">Bad link</a></div>
        <div class="result"><a class="result__a" href="https://127.0.0.1/">Local</a></div>
        <div class="result web-result"><h2>
        <a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2Fa%3Fx%3D1%26y%3D2&amp;rut=ignored">Один &amp; два</a></h2>
        <a class="result__snippet">Текст <b>сайта</b></a></div>
        <div class="result"><a class="result__a" href="https://example.net/?uddg=other">Second</a></div>
        """
        let pages = try DuckDuckGoSearch.parse(Data(html.utf8))
        XCTAssertEqual(pages.map(\.url.absoluteString), ["https://example.org/a?x=1&y=2", "https://example.net/?uddg=other"])
        XCTAssertEqual(pages.first?.title, "Один & два")
        XCTAssertEqual(pages.first?.snippet, "Текст сайта")
        XCTAssertNil(pages.last?.snippet)
        XCTAssertThrowsError(try DuckDuckGoSearch.parse(Data("<form>Challenge</form>".utf8)))
        XCTAssertTrue(try DuckDuckGoSearch.parse(Data("<div class='no-results'>None</div>".utf8)).isEmpty)
        let url = try DuckDuckGoSearch.url("C++ & Swift", russian: true)
        XCTAssertTrue(url.absoluteString.contains("C%2B%2B%20%26%20Swift"))
        XCTAssertTrue(url.absoluteString.contains("kl=ru-ru"))
    }

    @MainActor func testProviderSelectionAndToolDescription() throws {
        let data = try ChatFixture()
        defer { data.close() }
        data.hub.webEnabled = true
        let hub = data.hub
        XCTAssertEqual(hub.webSearchProvider, .duckDuckGo)
        XCTAssertEqual(hub.searchProviders, [.duckDuckGo, .wikipedia])
        XCTAssertTrue(try XCTUnwrap(hub.specs().first { $0.name == "web_search" }).summary.contains("интернету"))
        hub.webSearchProvider = .wikipedia
        XCTAssertTrue(try XCTUnwrap(hub.specs().first { $0.name == "web_search" }).summary.contains("Википедии"))
        let reopened = ToolHub(defaults: data.defaults, kiwix: hub.kiwix, mcp: hub.mcp,
                               documentDirectory: data.root, hasSecret: { _ in false })
        XCTAssertEqual(reopened.webSearchProvider, .wikipedia)
        reopened.webEnabled = false
        XCTAssertFalse(reopened.specs().contains(where: ToolGroup.web.includes))
    }

    @MainActor func testChangingProviderInvalidatesPendingApproval() async throws {
        let data = try ChatFixture(webSearch: { _, _, _ in
            XCTFail("Search sent to a different provider")
            return ""
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        let chat = data.session(ScriptedEngine([
            { _, _ in Reply(text: "", calls: [ToolCall(name: "web_search", arguments: ["query": "Swift"])]) },
            { _, _ in Reply(text: "Поиск отменён.") }
        ]))
        chat.toolsEnabled = true
        chat.selectedGroup = .web
        chat.draft = "Swift"
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertNotNil(chat.approval)
        data.hub.webSearchProvider = .wikipedia
        chat.answer(true)
        try await data.wait { !chat.busy }
        XCTAssertTrue(chat.items.last?.activities.first?.failed == true)
    }

    @MainActor func testApprovedSearchProvidesEvidenceAndClickableSources() async throws {
        let live = ProcessInfo.processInfo.environment["SUPERGEM_TEST_SEARCH"] == "1"
        let query = "как включить режим энергосбережения на макбуке"
        let data = try ChatFixture(webSearch: { input, provider, russian in
            XCTAssertEqual(input, query)
            XCTAssertEqual(provider, .duckDuckGo)
            XCTAssertTrue(russian)
            if live { return try await PublicTools.search(input, provider: provider, preferRussianDomains: russian) }
            return try toolJSON(["provider": provider.rawValue, "results": [
                ["url": "https://support.apple.com/example", "title": "Mac", "snippet": "Режим питания"]
            ]])
        })
        defer { data.close() }
        try await data.withModel()
        data.hub.webEnabled = true
        let chat = data.session(ScriptedEngine([
            { _, tools in
                XCTAssertEqual(tools.map(\.name), ["web_search"])
                return Reply(text: "", calls: [ToolCall(name: "web_search", arguments: ["query": query])])
            },
            { messages, _ in
                let evidence = try XCTUnwrap(messages.last { $0.role == "tool" })
                XCTAssertTrue(evidence.text.contains("DuckDuckGo"), String(evidence.text.prefix(130)))
                XCTAssertTrue(evidence.text.contains("[1]"))
                return Reply(text: "Готово")
            }
        ]))
        chat.toolsEnabled = true
        chat.selectedGroup = .web
        chat.draft = query
        chat.send()
        try await data.wait { chat.approval != nil || !chat.busy }
        XCTAssertTrue(try XCTUnwrap(chat.approval).detail.contains("DuckDuckGo"))
        chat.answer(true)
        try await data.wait(seconds: 30) { !chat.busy }
        let answer = try XCTUnwrap(chat.items.last)
        XCTAssertEqual(answer.text, "Готово")
        XCTAssertFalse(answer.sources.isEmpty)
        XCTAssertTrue(answer.sources.contains { $0.snippet?.isEmpty == false })
        XCTAssertEqual(answer.activities.first?.search?.provider, "DuckDuckGo")
        if live { print("Search hosts", answer.sources.compactMap(\.url.host)) }
    }
}
