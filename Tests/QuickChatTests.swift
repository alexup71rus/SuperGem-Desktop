import AppKit
import SwiftUI
import XCTest
@testable import SuperGemDesktop

private actor PanelStream: ChatInference {
    let chunks = AsyncStream<String>.makeStream()

    func unload() { chunks.continuation.finish() }

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        var reply = ""
        for await chunk in chunks.stream {
            reply += chunk
            onText(chunk)
        }
        return Reply(text: reply)
    }
}

@MainActor
final class QuickChatTests: XCTestCase {
    func testScrollAwayDuringStreaming() async throws {
        _ = NSApplication.shared
        let fixture = try ChatFixture()
        defer { fixture.close() }
        try await fixture.withModel()
        let engine = PanelStream()
        let stream = engine.chunks.continuation
        defer { stream.finish() }
        let workspace = fixture.workspace(engine)
        let chat = workspace.chat
        chat.toolsEnabled = false
        chat.draft = "Проверка прокрутки"
        chat.send()
        let app = ApplicationController()
        let size = QuickPanelLayout.size(available: CGSize(width: 800, height: 900),
                                         controls: QuickPanelLayout.initialControls, transcript: 406)
        let window = QuickPanel(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: QuickChat(workspace: workspace).environmentObject(app))
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let paragraph = String(repeating: "Строка для проверки длинного ответа.\n", count: 32)
        stream.yield(paragraph)
        try await fixture.wait { chat.items.last?.text == paragraph }
        try await fixture.wait { self.history(in: host) != nil }
        let scroll = try XCTUnwrap(history(in: host))
        let clip = scroll.contentView
        try await fixture.wait { clip.documentRect.height > 600 && abs(clip.documentRect.maxY - clip.bounds.maxY) < 1 }
        let start = clip.bounds.minY
        XCTAssertFalse(window.isVisible)

        // Pass a two-point scroll directly to the hit view in this hidden window.
        // No events are posted to AppKit or the system queue.
        let point = scroll.convert(NSPoint(x: 120, y: 170), to: host)
        for i in 0...8 {
            let hit = try XCTUnwrap(host.hitTest(point))
            XCTAssertTrue(hit.isDescendant(of: scroll))
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                             wheel1: 2, wheel2: 0, wheel3: 0))
            let phase: CGScrollPhase = i == 0 ? .began : i == 8 ? .ended : .changed
            wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            hit.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
            try await Task.sleep(for: .milliseconds(16))
        }
        try await fixture.wait { clip.bounds.minY < start - 10 }
        let offset = clip.bounds.minY
        let height = clip.documentRect.height
        stream.yield(paragraph)
        try await fixture.wait { clip.documentRect.height > height + 200 }
        stream.finish()
        try await fixture.wait { !chat.busy }
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(clip.bounds.minY, offset, accuracy: 1)
        XCTAssertFalse(window.isVisible)
    }

    private func history(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.bounds.height > 150 { return scroll }
        for child in view.subviews {
            if let scroll = history(in: child) { return scroll }
        }
        return nil
    }
}
