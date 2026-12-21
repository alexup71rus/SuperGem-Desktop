import AppKit
import XCTest
@testable import SuperGemDesktop

final class ChatTitleBarTests: XCTestCase {
    @MainActor func testSystemToolbarKeepsChatOutsideWindowDragRegions() async throws {
        _ = NSApplication.shared
        let data = try ChatFixture()
        defer { data.close() }
        try await data.withModel()
        let workspace = data.workspace(ScriptedEngine([]))
        let app = ApplicationController()
        let window = DesktopChat.makeWindow(workspace: workspace, app: app)
        defer { window.contentViewController = nil }
        let content = try XCTUnwrap(window.contentView)
        let frame = try XCTUnwrap(content.superview)
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
        XCTAssertFalse(window.titlebarAppearsTransparent)
        XCTAssertTrue(window.isMovable)
        XCTAssertFalse(window.isMovableByWindowBackground)

        for (sidebar, width) in [(true, 1060), (false, 740), (true, 740), (true, 1440)] {
            workspace.sidebarVisible = sidebar
            window.setFrame(NSRect(x: 0, y: 0, width: width, height: 610), display: false)
            try await data.wait {
                frame.layoutSubtreeIfNeeded()
                let controls = window.toolbar?.visibleItems?.compactMap(\.view) ?? []
                return controls.count == (sidebar ? 5 : 4) &&
                    controls.allSatisfy { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }
            }
            XCTAssertFalse(window.isVisible)
            let toolbar = try XCTUnwrap(window.toolbar)
            XCTAssertTrue(toolbar.isVisible)
            let buttons = toolbar.items.compactMap(\.view)
            let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
            let zoomEdge = zoom.convert(zoom.bounds, to: frame).maxX
            let firstButton = try XCTUnwrap(buttons.first)
            let leftGap = (zoomEdge + firstButton.convert(firstButton.bounds, to: frame).minX) / 2
            let gap = try XCTUnwrap(toolbar.items.firstIndex { $0.itemIdentifier == .flexibleSpace })
            let model = try XCTUnwrap(toolbar.items.prefix(gap).last?.view)
            let action = try XCTUnwrap(toolbar.items.dropFirst(gap + 1).first?.view)
            let rightGap = (model.convert(model.bounds, to: frame).maxX + action.convert(action.bounds, to: frame).minX) / 2
            let top = frame.bounds.maxY
            let barHeight = top - content.frame.maxY
            XCTAssertGreaterThan(barHeight, 0)
            for x in [leftGap, rightGap] {
                for fraction: CGFloat in [0.2, 0.5, 0.8] {
                    let point = NSPoint(x: x, y: top - barHeight * fraction)
                    let target = try XCTUnwrap(frame.hitTest(frame.convert(point, to: frame.superview)))
                    XCTAssertFalse(target.isDescendant(of: content))
                    XCTAssertFalse(buttons.contains { target.isDescendant(of: $0) })
                    XCTAssertTrue(target.mouseDownCanMoveWindow)
                }
            }
        }
    }
}
