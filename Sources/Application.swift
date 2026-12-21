import AppKit
import Combine
import SwiftUI

@main
@MainActor
enum SuperGemDesktopApplication {
    static func main() {
        let application = NSApplication.shared
        let controller = ApplicationController()
        application.setActivationPolicy(.accessory)
        application.delegate = controller
        withExtendedLifetime(controller) { application.run() }
    }
}

enum QuickPanelLayout {
    static let width: CGFloat = 394
    static let top: CGFloat = 9
    static let bottom: CGFloat = 12
    static let side: CGFloat = 12
    static let header: CGFloat = 32
    static let gap: CGFloat = 6
    static let initialControls: CGFloat = 51

    static func size(available: CGSize, controls: CGFloat, transcript: CGFloat?) -> CGSize {
        let body = transcript.map { $0 + gap } ?? 0
        let height = top + header + gap + controls + bottom + body
        return CGSize(width: min(available.width - 16, transcript == nil ? width : 440),
                      height: min(available.height - 16, 650, height))
    }
}

final class QuickPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var dismiss: (() -> Void)?

    override func cancelOperation(_ sender: Any?) { dismiss?() }

    func position(below button: NSStatusBarButton) {
        guard let source = button.window, let screen = source.screen ?? NSScreen.main else { return }
        let anchor = source.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let x = min(max(visible.minX, anchor.midX - frame.width / 2), visible.maxX - frame.width)
        let top = min(visible.maxY, anchor.minY - 5)
        setFrameTopLeftPoint(NSPoint(x: x.rounded(), y: top.rounded()))
    }
}

@MainActor
final class ApplicationController: NSObject, NSApplicationDelegate, ObservableObject, NSWindowDelegate {
    private(set) lazy var workspace = DesktopWorkspace(models: ModelCatalog(), skills: SkillLibrary(), hub: ToolHub())
    private(set) lazy var localServer = LocalModelServer(workspace: workspace)
    private var statusItem: NSStatusItem!
    private var chatWindow: NSWindow?
    private var panel: QuickPanel?
    private var settingsWindow: NSWindow?
    private var observations = Set<AnyCancellable>()
    private var panelObservers = Set<AnyCancellable>()
    private var closing = false
    private var eventMonitor: Any?
    private var transcriptHeight: CGFloat = 135
    private var quickControlsHeight = QuickPanelLayout.initialControls
    let voice = VoiceInput()
    @Published var preferences = PreferencesPage.models

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try FileManager.default.createDirectory(at: DesktopPaths.root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { NSApp.presentError(error) }
        NSApp.mainMenu = makeMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("SuperGem")
        }
        workspace.$tab.sink { [weak self] tab in self?.watch(tab.chat) }.store(in: &observations)
        localServer.launch()
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.resizePanel() }.store(in: &observations)
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window?.attachedSheet == nil, !event.isARepeat,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return event }
            switch event.charactersIgnoringModifiers {
            case ",": self.openSettings(self.preferences)
            case "n": self.startChat()
            case "w": self.closeActiveWindow()
            case "q": NSApp.terminate(nil)
            default: return event
            }
            return nil
        }
        if !CommandLine.arguments.contains("--background") { showMain() }
    }

    private func watch(_ chat: ChatSession) {
        panelObservers.removeAll()
        voice.stop()
        chat.$busy.combineLatest(chat.$approval).receive(on: DispatchQueue.main)
            .sink { [weak self] busy, approval in
                guard let self, let button = self.statusItem.button else { return }
                let pending = approval != nil
                let label = pending ? "SuperGem ждёт подтверждения" : (busy ? "SuperGem отвечает…" : "SuperGem")
                button.image = NSImage(systemSymbolName: pending ? "questionmark.bubble.fill" :
                    (busy ? "ellipsis.bubble.fill" : "hexagon"), accessibilityDescription: label)
                if !busy && !pending { button.image = Self.statusIcon() }
                button.toolTip = label
                self.resizePanel()
            }.store(in: &panelObservers)
        chat.$items.map(\.isEmpty).removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.resizePanel() }.store(in: &panelObservers)
        chat.$skillDraft.compactMap { $0?.id }.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.showMain() }.store(in: &panelObservers)
    }

    private static func statusIcon() -> NSImage {
        let image = NSImage(size: .init(width: 19, height: 19), flipped: false) { _ in
            let path = NSBezierPath()
            for i in 0..<6 {
                let angle = Double.pi * (Double(i) / 3 + 0.5)
                let point = NSPoint(x: 9.5 + 9 * cos(angle), y: 9.5 + 9 * sin(angle))
                if i == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            path.close()
            let cutout = NSBezierPath()
            cutout.move(to: .init(x: 9.5, y: 16))
            cutout.curve(to: .init(x: 15.5, y: 9.5), controlPoint1: .init(x: 10.7, y: 11.6), controlPoint2: .init(x: 11.3, y: 10.8))
            cutout.curve(to: .init(x: 9.5, y: 3), controlPoint1: .init(x: 11.3, y: 8.2), controlPoint2: .init(x: 10.7, y: 7.4))
            cutout.curve(to: .init(x: 3.5, y: 9.5), controlPoint1: .init(x: 8.3, y: 7.4), controlPoint2: .init(x: 7.7, y: 8.2))
            cutout.curve(to: .init(x: 9.5, y: 16), controlPoint1: .init(x: 7.7, y: 10.8), controlPoint2: .init(x: 8.3, y: 11.6))
            cutout.close()
            path.append(cutout)
            path.windingRule = .evenOdd
            NSColor.black.setFill()
            path.fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc func togglePanel() {
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            guard let button = statusItem.button else { return }
            let menu = NSMenu()
            menu.addItem(action("Открыть SuperGem", #selector(showMain), ""))
            menu.addItem(action("Новый чат", #selector(startChat), "n"))
            menu.addItem(action("Настройки…", #selector(showSettings), ","))
            menu.addItem(.separator())
            menu.addItem(action("Завершить SuperGem", #selector(quit), "q"))
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
            return
        }
        if panel?.isVisible == true { hidePanel(); return }
        showPanel()
    }

    func showPanel() {
        if chatWindow?.attachedSheet != nil { showMain(); return }
        if panel == nil {
            let window = QuickPanel(contentRect: .init(origin: .zero, size: QuickPanelLayout.size(
                available: .init(width: 640, height: 720), controls: quickControlsHeight, transcript: nil)),
                                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isFloatingPanel = true
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            window.dismiss = { [weak self] in self?.hidePanel() }
            window.delegate = self
            panel = window
        }
        guard let panel else { return }

        let content = NSHostingView(rootView: QuickChat(workspace: workspace).environmentObject(self))
        content.sizingOptions = []
        panel.contentView = content
        resizePanel()
        panel.makeKeyAndOrderFront(nil)
        workspace.focus += 1
    }

    func fitTranscript(_ height: CGFloat) {
        let next = min(406, max(125, ceil(height) + 10))
        guard next != transcriptHeight else { return }
        transcriptHeight = next
        resizePanel()
    }

    func fitQuickControls(_ height: CGFloat) {
        let measured = ceil(height)
        guard measured > 0, measured != quickControlsHeight, panel?.contentView != nil else { return }
        quickControlsHeight = measured
        resizePanel()
    }

    func resizePanel() {
        guard let panel, let button = statusItem.button else { return }
        let chat = workspace.chat
        let available = button.window?.screen?.visibleFrame.size ?? .init(width: 640, height: 720)
        let size = QuickPanelLayout.size(available: available, controls: quickControlsHeight,
                                         transcript: chat.items.isEmpty ? nil : transcriptHeight)
        if panel.frame.size != size { panel.setContentSize(size) }
        panel.position(below: button)
        panel.invalidateShadow()
    }

    func hidePanel() {
        guard let panel, panel.isVisible else { return }
        voice.stop()
        panel.orderOut(nil)
        panel.contentView = nil
        quickControlsHeight = QuickPanelLayout.initialControls
        transcriptHeight = 135
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel, !panel.isKeyWindow, panel.attachedSheet == nil,
                  NSApp.modalWindow == nil, NSApp.keyWindow?.isKind(of: NSOpenPanel.self) != true else { return }
            self.hidePanel()
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === chatWindow { voice.stop() }
    }

    @objc func showMain() {
        hidePanel()
        if chatWindow == nil {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1060, height: 736),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = "SuperGem"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.minSize = .init(width: 740, height: 510)
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("SuperGem Main")
            let content = NSHostingView(rootView: DesktopChat(workspace: workspace).environmentObject(self))
            content.sizingOptions = []
            window.contentView = content
            chatWindow = window
        }
        chatWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        workspace.focus += 1
    }

    @objc private func showSettings() { openSettings(preferences) }

    func openSettings(_ page: PreferencesPage) {
        hidePanel()
        preferences = page
        if settingsWindow == nil {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 858, height: 632),
                                  styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Настройки SuperGem"
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            let initialFrame = window.frame
            let content = NSHostingController(rootView: DesktopPreferences(workspace: workspace).environmentObject(self))
            content.sizingOptions = []
            window.contentViewController = content
            window.minSize = .init(width: 738, height: 498)
            window.setFrame(initialFrame, display: false)
            window.center()
            window.setFrameAutosaveName("SuperGem Settings")
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func openCard(_ id: String) {
        Task {
            do { present(try await workspace.chat.openCard(id)) }
            catch { workspace.message = error.localizedDescription }
        }
    }

    func present(_ card: Artifact) {
        hidePanel()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 540, height: min(660, max(490, card.height))),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = card.title
        window.minSize = .init(width: 402, height: 385)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ArtifactCard(card: card, expanded: true).environmentObject(self))
        host.sizingOptions = []
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc func startChat() {
        guard !workspace.blocked else { NSSound.beep(); return }
        if panel?.isVisible != true { showMain() }
        voice.stop()
        Task { await workspace.newChat() }
    }

    @objc private func closeActiveWindow() {
        if panel?.isKeyWindow == true { hidePanel() }
        else { NSApp.keyWindow?.performClose(nil) }
    }

    @objc func quit() { NSApp.terminate(nil) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMain()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if closing { return .terminateLater }
        closing = true
        localServer.shutdown()
        voice.stop()
        workspace.chat.stop()
        workspace.hub.mcp.shutdown()
        Task {
            await workspace.chat.saveForBackground()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func action(_ title: String, _ selector: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    private func makeMenu() -> NSMenu {
        let bar = NSMenu()
        let app = NSMenu()
        app.addItem(action("Настройки…", #selector(showSettings), ","))
        app.addItem(.separator())
        app.addItem(action("Завершить SuperGem", #selector(quit), "q"))
        let file = NSMenu(title: "Файл")
        file.addItem(action("Новый чат", #selector(startChat), "n"))
        file.addItem(action("Закрыть окно", #selector(closeActiveWindow), "w"))
        let edit = NSMenu(title: "Правка")
        edit.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Повторить", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Скопировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Выбрать всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        for submenu in [app, file, edit] {
            let item = NSMenuItem()
            item.submenu = submenu
            bar.addItem(item)
        }
        return bar
    }
}
