import AppKit
import XCTest
@testable import SuperGemDesktop

/// Opt in with an absolute path to the model library. No network, downloads or personal chat state.
final class LiveModelsTests: XCTestCase {
    @MainActor func testInstalledGGUF() async throws {
        guard let path = ProcessInfo.processInfo.environment["SUPERGEM_TEST_MODELS"], path.hasPrefix("/") else {
            throw XCTSkip("Set SUPERGEM_TEST_MODELS to test local inference")
        }
        let directory = URL(filePath: path, directoryHint: .isDirectory)
        let known = ModelFile.knownModels.filter { $0.weight.isInstalled(in: directory) }
        let assets = Set(known.flatMap { [$0.weight.localURL(in: directory), $0.projectorURL(in: directory)].compactMap { $0 } })
        let fixture = try ChatFixture(weights: Array(assets))
        defer { fixture.close() }
        XCTAssertFalse(known.isEmpty)
        let models = fixture.models
        XCTAssertEqual(Set(models.installed.map(\.id)), Set(known.map(\.id)))
        try fixture.hub.saveFact(id: nil, text: "Код посылки — 6742.")
        let engine = LocalEngine()
        for model in models.installed.sorted(by: { $0.size < $1.size }) {
            models.selectLocal(model)
            try await fixture.wait { !models.checkingModel }
            XCTAssertEqual(models.current?.id, model.id, model.displayName)
            guard models.current?.id == model.id else { continue }
            let chat = fixture.session(engine, history: model.id)
            chat.settings.temperature = 0
            chat.toolsEnabled = false

            func ask(_ prompt: String) async throws -> ChatItem {
                let start = ContinuousClock.now
                chat.draft = prompt
                chat.send()
                do {
                    try await fixture.wait(seconds: 140) {
                        if chat.approval != nil { chat.answer(false) }
                        return !chat.busy
                    }
                } catch { chat.stop(); throw error }
                let reply = try XCTUnwrap(chat.items.last)
                let reuse = await engine.reusedTokenCount
                print("Live \(model.displayName) · \(DesktopCompute.threads) threads · \(start.duration(to: .now)) · reused \(reuse) · \(reply.activities.map(\.name)) · \(reply.text.prefix(180))")
                XCTAssertNil(chat.error, chat.error ?? "")
                XCTAssertFalse(reply.user)
                XCTAssertNil(reply.problem, reply.problem ?? "")
                XCTAssertFalse(reply.text.isEmpty)
                return reply
            }

            let short = try await ask("Напиши одним словом, как называется столица Италии.")
            XCTAssertTrue(short.text.lowercased().contains("рим"), model.displayName)
            chat.toolsEnabled = true
            chat.selectedGroup = .facts
            let lookup = try await ask("Найди в моей памяти код посылки. Ответь только цифрами.")
            XCTAssertTrue(lookup.toolTurns.flatMap(\.calls).contains { $0.name == "fact_search" }, model.displayName)
            XCTAssertTrue(lookup.text.contains("6742"), model.displayName)
            if model.family == .lfm3 && model.projectorURL != nil {
                XCTAssertTrue(chat.capabilities.vision)
                let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
                    bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: 0, bitsPerPixel: 0))
                let data = try XCTUnwrap(image.bitmapData)
                for y in 0..<image.pixelsHigh {
                    for x in 0..<image.pixelsWide {
                        let i = y * image.bytesPerRow + x * 3
                        data[i] = 255
                        data[i + 1] = 0
                        data[i + 2] = 0
                    }
                }
                chat.toolsEnabled = false
                chat.attachments = [Attachment(name: "sample.jpg", text: "", jpeg: try XCTUnwrap(image.representation(using: .jpeg, properties: [:])))]
                let vision = try await ask("Какого цвета картинка? Ответь одним словом.")
                XCTAssertTrue(vision.text.lowercased().contains("красн") || vision.text.lowercased().contains("red"))
            }
            await chat.saveForBackground()
            let restored = fixture.session(engine, history: model.id)
            XCTAssertEqual(restored.items.map(\.text), chat.items.map(\.text))
            XCTAssertEqual(restored.items.dropFirst(3).first?.toolTurns.count, lookup.toolTurns.count)
            await engine.unload()
        }
    }
}
