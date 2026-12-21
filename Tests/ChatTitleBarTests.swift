import SwiftUI
import XCTest
@testable import SuperGemDesktop

private final class DragRecordingWindow: NSWindow {
    var dragEvent: NSEvent?
    override func performDrag(with event: NSEvent) { dragEvent = event }
}

final class ChatTitleBarTests: XCTestCase {
    @MainActor func testHeaderPassesPressToWindowOnlyOnFreeSpace() async throws {
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([]))
        let app = ApplicationController()
        let window = DragRecordingWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 736),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        let content = NSHostingView(rootView: DesktopChat(workspace: workspace).environmentObject(app))
        content.sizingOptions = []
        window.contentView = content
        defer { window.contentView = nil }

        func target(_ x: CGFloat, _ y: CGFloat) -> NSView? {
            guard let frame = content.superview else { return nil }
            return frame.hitTest(content.convert(NSPoint(x: x, y: y), to: frame.superview))
        }

        for sidebar in [true, false, true] {
            workspace.sidebarVisible = sidebar
            let start: CGFloat = sidebar ? 229 : 72
            try await data.wait {
                content.layoutSubtreeIfNeeded()
                return target(start + 84, 25) is NSControl
            }
            XCTAssertFalse(window.isVisible)
            for x: CGFloat in sidebar ? [102, 670, 930] : [460, 750, 930] {
                for y: CGFloat in [5, 24, 31, 33, 45, 48] {
                    for _ in 0..<5 {
                        let view = try XCTUnwrap(target(x, y) as? ChatTitleBarBackground.DragView, "Header at \(x), \(y)")
                        XCTAssertTrue(view.acceptsFirstMouse(for: nil))
                        // The recording window receives an inert token. No events are posted to macOS.
                        let token = NSEvent()
                        view.mouseDown(with: token)
                        XCTAssertTrue(window.dragEvent === token)
                    }
                }
                XCTAssertFalse(target(x, 55) is ChatTitleBarBackground.DragView)
            }
            for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                let button = try XCTUnwrap(window.standardWindowButton(kind))
                let center = content.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), from: button)
                XCTAssertFalse(target(center.x, center.y) is ChatTitleBarBackground.DragView)
            }
            for x: CGFloat in sidebar ? [164, 202, start + 30, 1030] : [start + 30, 992, 1030] {
                XCTAssertFalse(target(x, 25) is ChatTitleBarBackground.DragView, "\(x)")
            }
        }
    }
}
