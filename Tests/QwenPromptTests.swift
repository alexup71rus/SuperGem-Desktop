import XCTest
@testable import SuperGemDesktop

final class QwenPromptTests: XCTestCase {
    func testForcedCallTakesPrecedenceOverRequiredThinking() throws {
        let tool = CoreToolSpecs.webSearch(hasSearchProvider: true)
        XCTAssertTrue(LocalPrompt.shouldThink(requested: false, required: true, forcedTool: nil))
        for family in [ModelFamily.qwen3, .qwen3vl] {
            let thinking = LocalPrompt.shouldThink(requested: true, required: true, forcedTool: tool.name)
            let prompt = LocalPrompt(family: family, thinking: thinking, lfmThinking: false, forcedTool: tool.name)
            let rendered = try prompt.render(system: [], conversation: [.init(role: "user", text: "Поиск")], tools: [tool])
            XCTAssertFalse(prompt.startsInsideThought)
            XCTAssertTrue(rendered.hasSuffix("assistant\n" + (try XCTUnwrap(prompt.forcedToolPrefix))))
        }
    }

    func testInstructTemplateCanReadOldThoughtsWithoutStartingANewOne() throws {
        let template = "{% if '<think>' in content %}…{% endif %}{% if add_generation_prompt %}<|im_start|>assistant\\n{% endif %}"
        XCTAssertEqual(ModelMetadata.qwenThinking(template: template, name: "Qwen3", fineTune: "Instruct"), .none)
        var prompt = LocalPrompt(family: .qwen3, thinking: false, lfmThinking: false)
        let history: [Turn] = [.init(role: "user", text: "Вопрос"), .init(role: "assistant", text: "Ответ"),
                               .init(role: "user", text: "Уточнение")]
        let formatted = try prompt.render(system: [], conversation: history, tools: [])
        XCTAssertTrue(formatted.hasSuffix("<|im_start|>assistant\n"))
        XCTAssertFalse(formatted.contains("<think>"))
        prompt.forcedTool = "web_search"
        let forced = try prompt.render(system: [], conversation: history, tools: [CoreToolSpecs.webSearch(hasSearchProvider: true)])
        XCTAssertTrue(forced.hasSuffix("<|im_start|>assistant\n" + (try XCTUnwrap(prompt.forcedToolPrefix))))
    }

    func testOptionalAndRequiredReasoning() throws {
        XCTAssertEqual(ModelMetadata.qwenThinking(template: "enable_thinking <think>", name: "Qwen3", fineTune: ""), .toggle)
        XCTAssertEqual(ModelMetadata.qwenThinking(template: "<think>", name: "Qwen3", fineTune: "Thinking"), .always)
        let history: [Turn] = [.init(role: "user", text: "Привет")]
        let disabled = LocalPrompt(family: .qwen3, thinking: false, lfmThinking: false, qwen3EmptyThought: true)
        XCTAssertTrue(try disabled.render(system: [], conversation: history, tools: []).hasSuffix("assistant\n<think>\n\n</think>\n\n"))
        let enabled = LocalPrompt(family: .qwen3, thinking: true, lfmThinking: false)
        XCTAssertTrue(try enabled.render(system: [], conversation: history, tools: []).hasSuffix("assistant\n<think>\n"))
    }
}
