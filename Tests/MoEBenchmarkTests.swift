import Metal
import XCTest
@testable import SuperGemDesktop

/// Opt-in, one process per mode so that caches and peak allocations don't carry over.
final class MoEBenchmarkTests: XCTestCase {
    private final class Measurement: @unchecked Sendable {
        // Written synchronously on the engine actor, read only after generate returns.
        var first: Double?
        var sample: DecodeSample?
    }

    func testLocalExperts() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SUPERGEM_TEST_MOE"], path.hasPrefix("/"),
              let mode = DesktopCompute.Mode(rawValue: env["SUPERGEM_TEST_MODE"] ?? "") else {
            throw XCTSkip("Set SUPERGEM_TEST_MOE to a GGUF path and SUPERGEM_TEST_MODE to CPU, GPU or CPU + GPU")
        }
        let url = URL(fileURLWithPath: path)
        let metadata = try ModelMetadata.inspect(weight: url, projector: nil)
        guard metadata.capabilities.hasExperts else { return XCTFail("Expected MoE model") }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let baseline = device.currentAllocatedSize
        let engine = LocalEngine()
        let followUp = env["SUPERGEM_TEST_FOLLOWUP"] == "1"
        let prompts = [
            "Распиши по шагам, как приготовить яблочный пирог с корицей. Укажи ингредиенты и их количество.",
            "Объясни простыми словами, почему меняются времена года. Приведи три примера для разных стран.",
            "Составь план прогулки по центру Москвы на целый день с коротким описанием каждой остановки."
        ]
        var messages: [Turn] = []
        for (index, prompt) in (followUp ? [prompts[0], "А сколько нужно корицы?"] : prompts).enumerated() {
            if index == 0 || !followUp {
                await engine.resetConversation()
                messages = [.init(role: "system", text: ChatGuidance.base)]
            }
            messages.append(.init(role: "user", text: prompt))
            let measurement = Measurement()
            let start = ProcessInfo.processInfo.systemUptime
            let options = LocalOptions(contextLimit: 4096, temperature: 0, maxOutputTokens: 96,
                                       compute: .init(mode: mode, threads: 8), onDecode: { measurement.sample = $0 })
            let answer = try await engine.generate(file: url, family: metadata.family,
                messages: messages,
                tools: [], thinking: false, options: options) { _ in
                    if measurement.first == nil { measurement.first = ProcessInfo.processInfo.systemUptime - start }
                }
            messages.append(.init(role: "assistant", text: answer.text))
            #if DEBUG
            let load = await engine.lastLoadSeconds
            let prefill = await engine.lastPrefillSeconds
            let incoming = await engine.lastInputTokens
            let reused = await engine.reusedTokenCount
            print("PHASE mode=\(mode.rawValue) prompt=\(index) load=\(load) prefill=\(prefill) input=\(incoming) reused=\(reused)")
            if followUp && index > 0 { XCTAssertGreaterThan(reused, 0) }
            #endif
            let sample = try XCTUnwrap(measurement.sample)
            let first = try XCTUnwrap(measurement.first)
            let speed = try XCTUnwrap(sample.rate)
            let allocated = Int(device.currentAllocatedSize) - Int(baseline)
            XCTAssertFalse(answer.text.isEmpty)
            XCTAssertGreaterThan(speed, 0)
            if mode.usesGPU { XCTAssertGreaterThan(allocated, 0) }
            print("BENCH mode=\(mode.rawValue) prompt=\(index) intervals=\(sample.tokens) seconds=\(sample.seconds) tps=\(speed) first=\(first) metal=\(allocated)")
        }
        let loads = await engine.weightLoadCount
        XCTAssertEqual(loads, 1)
        await engine.unload()
    }
}
