import SwiftUI

struct DesktopChat: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace

    var body: some View {
        HStack(spacing: 0) {
            if workspace.sidebarVisible {
                ConversationSidebar(workspace: workspace).frame(width: 228)
                Divider().opacity(0.55)
            }
            MainConversation(workspace: workspace, chat: workspace.chat, models: workspace.models, skills: workspace.skills)
                .id(workspace.tab.id)
        }
        .ignoresSafeArea(.container, edges: .top)
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            workspace.attach(files)
            return true
        }
    }
}

struct ChatTitleBarBackground: NSViewRepresentable {
    final class DragView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        // Hand the original press to AppKit before SwiftUI can delay it for gesture recognition.
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) {}
}

private struct MainConversation: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession
    @ObservedObject var models: ModelCatalog
    @ObservedObject var skills: SkillLibrary

    var body: some View {
        let empty = chat.items.isEmpty
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !workspace.sidebarVisible { Color.clear.frame(width: 64) }
                RoundButton("sidebar.left", workspace.sidebarVisible ? "Скрыть чаты" : "Показать чаты") {
                    withAnimation(.easeInOut(duration: 0.16)) { workspace.sidebarVisible.toggle() }
                }
                ModelMenu(models: models, chat: chat)
                    .frame(maxWidth: 310, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                if !workspace.sidebarVisible {
                    RoundButton("square.and.pencil", "Новый чат  ⌘N") { app.startChat() }.disabled(workspace.blocked)
                }
                RoundButton("slider.horizontal.3", "Параметры ответа") { app.openSettings(.generation) }
            }
            .padding(.horizontal, 15).frame(height: 50)
            .background { ChatTitleBarBackground() }
            if empty {
                Spacer(minLength: 10)
                if models.hasSelection {
                    Prism(size: 66).shadow(color: Color.indigo.opacity(0.12), radius: 15, y: 7)
                    Text("Чем помочь?").font(.system(size: 28, weight: .semibold)).padding(.top, 17)
                } else {
                    Prism(size: 70)
                    Text("SuperGem").font(.system(size: 28, weight: .semibold)).padding(.top, 12)
                    Text("Выберите локальную модель или подключите сервер.")
                        .foregroundStyle(.secondary).padding(.top, 6)
                    Button("Выбрать модель…") { app.openSettings(.models) }.buttonStyle(.borderedProminent)
                        .controlSize(.large).padding(.top, 14)
                }
                Spacer().frame(height: 24)
            } else {
                Transcript(chat: chat, quick: false)
            }
            VStack(spacing: 10) {
                if let approval = chat.approval {
                    ApprovalBar(approval: approval, chat: chat)
                }
                Notice(workspace: workspace, chat: chat)
                Composer(workspace: workspace, chat: chat, models: models, voice: app.voice)
            }
            .frame(maxWidth: 716)
            .padding(.horizontal, 28).padding(.bottom, empty ? 0 : 20)
            .padding(.top, empty ? 0 : 6)
            if empty {
                if models.hasSelection && chat.toolsEnabled {
                    Shortcuts(skills: skills, chat: chat)
                        .padding(.horizontal, 18)
                        .padding(.top, 16)
                }
                Spacer(minLength: 18)
                Spacer().frame(height: 48)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .sheet(item: $chat.skillDraft) { draft in
            DesktopSkillEditor(skills: skills, draft: draft) { id in chat.didCreateSkill(id) }
        }
    }
}

private struct Shortcuts: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var skills: SkillLibrary
    @ObservedObject var chat: ChatSession

    var body: some View {
        let featured = ["reminders", "weather", "recipes", "converter"]
            .compactMap { key in skills.enabledSkills.first { $0.id == key && chat.isSkillAvailable(key) } }
        let visible = featured.isEmpty ? Array(skills.enabledSkills.filter { chat.isSkillAvailable($0.id) }.prefix(3)) : featured
        ViewThatFits(in: .horizontal) {
            shortcuts(visible)
            shortcuts(Array(visible.prefix(3)))
            shortcuts(Array(visible.prefix(2)))
            Color.clear.frame(height: 1)
        }
    }

    private func shortcuts(_ entries: [SkillInfo]) -> some View {
        HStack(spacing: 9) {
            ForEach(entries) { skill in
                Button {
                    if skills.canOpenCard(skill.id) { app.openCard(skill.id) }
                    else {
                        chat.selectedSkill = skill.id
                        chat.selectedGroup = nil
                        app.workspace.focus += 1
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: skill.icon).foregroundStyle(Color.accentForeground)
                        Text(skill.title)
                    }
                    .font(.system(size: 12.5))
                    .padding(.horizontal, 12).frame(height: 31)
                    .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(skills.canOpenCard(skill.id) ? "Открыть карточку" : skill.summary)
            }
        }.fixedSize()
    }
}

struct QuickChat: View {
    @ObservedObject var workspace: DesktopWorkspace
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        QuickContent(workspace: workspace, chat: workspace.chat)
            .id(workspace.tab.id)
            .padding(.horizontal, QuickPanelLayout.side)
            .padding(.top, QuickPanelLayout.top)
            .padding(.bottom, QuickPanelLayout.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .modifier(QuickSurface(solid: reduceTransparency))
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return false }
                workspace.attach(files)
                return true
            }
    }
}

private struct QuickSurface: ViewModifier {
    let solid: Bool

    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        if #available(macOS 26, *), !solid {
            content.glassEffect(.regular, in: shape)
        } else {
            content
                .background(Color(nsColor: .windowBackgroundColor).opacity(solid ? 1 : 0.65))
                .background(MaterialBackdrop(material: .popover))
                .clipShape(shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.15)))
        }
    }
}

private struct QuickContent: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession

    var body: some View {
        VStack(spacing: QuickPanelLayout.gap) {
            HStack(spacing: 6) {
                if chat.items.isEmpty {
                    RoundButton("gearshape", "Настройки") { app.openSettings(app.preferences) }
                } else {
                    RoundButton("square.and.pencil", "Новый чат") { app.startChat() }.disabled(workspace.blocked)
                }
                Spacer(minLength: 4)
                HStack(spacing: 7) {
                    Prism(size: 24)
                    ModelMenu(models: workspace.models, chat: chat, quick: true)
                        .frame(maxWidth: 206, alignment: .leading)
                }.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                RoundButton("arrow.up.left.and.arrow.down.right", "Открыть полное окно") { app.showMain() }
                    .accessibilityIdentifier("OpenMain")
            }.frame(height: QuickPanelLayout.header).padding(.horizontal, 3)
            if !chat.items.isEmpty {
                Transcript(chat: chat, quick: true)
            }
            VStack(spacing: 8) {
                if let approval = chat.approval { ApprovalBar(approval: approval, chat: chat) }
                if workspace.message != nil || chat.error != nil {
                    Notice(workspace: workspace, chat: chat)
                }
                Composer(workspace: workspace, chat: chat, models: workspace.models, voice: app.voice, quick: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                app.fitQuickControls(height)
            }
        }
    }
}

private struct ApprovalBar: View {
    let approval: ToolApproval
    @ObservedObject var chat: ChatSession

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(approval.title, systemImage: "hand.raised").font(.headline)
            if !approval.detail.isEmpty {
                ScrollView {
                    Text(approval.detail).font(.system(size: 12)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 105)
            }
            HStack {
                Spacer()
                Button("Отклонить") { chat.answer(false) }
                Button("Разрешить один раз") { chat.answer(true) }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("AllowOnce")
            }
        }
        .padding(13).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct Notice: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession

    var body: some View {
        if let message = workspace.message ?? chat.error {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(message).font(.callout).lineLimit(3).textSelection(.enabled).help(message)
                Spacer(minLength: 0)
                RoundButton("xmark", "Закрыть", diameter: 23) {
                    workspace.message = nil
                    chat.error = nil
                }
            }
            .padding(.horizontal, 10).frame(minHeight: 28)
        }
    }
}
