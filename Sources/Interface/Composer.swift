import SwiftUI
import UniformTypeIdentifiers

struct Composer: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession
    @ObservedObject var models: ModelCatalog
    @ObservedObject var voice: VoiceInput
    var quick = false
    @State private var height: CGFloat = 23
    @State private var adding = false
    @State private var picking = false

    private var canSend: Bool {
        !workspace.blocked && !models.checkingModel &&
        (!chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.attachments.isEmpty)
    }

    private func send() {
        if !models.hasSelection { app.openSettings(.models); return }
        guard canSend else { return }
        voice.stop()
        workspace.submit()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: quick ? 7 : 10) {
            if chat.modelSupportsTools && (chat.selectedGroup != nil || chat.selectedSkill != nil) {
                selection
            }
            if !chat.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(chat.attachments) { file in
                            HStack(spacing: 5) {
                                Image(systemName: file.jpeg == nil ? "doc.text" : "photo")
                                Text(file.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 140)
                                RoundButton("xmark", "Открепить файл", diameter: 19) {
                                    chat.attachments.removeAll { $0.id == file.id }
                                }
                            }.font(.caption).padding(.leading, 9).padding(.trailing, 4).padding(.vertical, 4)
                            .background(.primary.opacity(0.06), in: Capsule())
                            .help(file.summary)
                        }
                    }
                }
                .frame(height: 29)
                .padding(.horizontal, 4)
            }
            if quick {
                HStack(alignment: .bottom, spacing: 6) {
                    options
                    editor.padding(.vertical, 5)
                    thinkingControl
                    microphone
                    control
                }
            } else {
                editor.padding(.horizontal, 8).padding(.top, 5)
                HStack(spacing: 6) {
                    options
                    if chat.modelSupportsTools && chat.toolsEnabled {
                        Button { picking.toggle() } label: {
                            Label("Навыки", systemImage: "square.stack.3d.up")
                                .font(.system(size: 12.5, weight: .medium))
                                .padding(.horizontal, 10).frame(height: 29)
                                .background(.indigo.opacity(0.075), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(workspace.blocked)
                        .accessibilityIdentifier("ChooseSkill")
                        .popover(isPresented: $picking, arrowEdge: .top) {
                            SkillPicker(chat: chat, skills: workspace.skills, hub: workspace.hub)
                                .environmentObject(app)
                        }
                    } else if chat.modelSupportsTools {
                        Button { chat.toolsEnabled = true } label: {
                            Label("Выкл.", systemImage: "slash.circle")
                                .font(.callout.weight(.medium))
                                .padding(.horizontal, 10).frame(height: 29)
                                .background(.secondary.opacity(0.07), in: Capsule())
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .disabled(workspace.blocked)
                        .help("Включить инструменты")
                        .accessibilityLabel("Включить инструменты")
                    }
                    thinkingControl
                    Spacer(minLength: 2)
                    if chat.usage > 0 {
                        ContextGauge(usage: chat.usage, limit: chat.contextLimit, compactions: chat.memory.compressions)
                    }
                    microphone
                    control
                }
            }
        }
        .padding(.horizontal, quick ? 6 : 12)
        .padding(.vertical, quick ? 4 : 12)
        .background {
            let frame = RoundedRectangle(cornerRadius: quick ? 20 : 23, style: quick ? .circular : .continuous)
            frame.fill(quick ? Color.primary.opacity(0.065) : Color(nsColor: .controlBackgroundColor))
                .overlay(frame.strokeBorder(.primary.opacity(quick ? 0.19 : 0.13), lineWidth: quick ? 0.75 : 1))
                .shadow(color: .black.opacity(quick ? 0 : 0.045), radius: 8, y: 3)
        }
        .fileImporter(isPresented: $adding, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): workspace.attach(urls)
            case .failure(let error): workspace.message = error.localizedDescription
            }
        }
    }

    @ViewBuilder private var thinkingControl: some View {
        switch chat.capabilities.thinking {
        case .toggle:
            Button { chat.settings.thinking.toggle() } label: { thinkingIcon(enabled: chat.settings.thinking) }
                .buttonStyle(.plain)
                .help(chat.settings.thinking ? "Отключить рассуждения" : "Включить рассуждения")
                .accessibilityLabel("Рассуждения")
                .accessibilityValue(chat.settings.thinking ? "Включены" : "Выключены")
                .accessibilityIdentifier("ThinkingToggle")
        case .effort:
            Menu {
                Picker("Усилие", selection: $chat.settings.effort) {
                    ForEach(models.remoteProfile.reasoningLevels, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.inline)
            } label: {
                thinkingIcon(enabled: chat.settings.effort != .none && chat.settings.effort != .automatic)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Усилие рассуждений · \(chat.settings.effort.title)")
            .accessibilityLabel("Усилие рассуждений")
            .accessibilityValue(chat.settings.effort.title)
        case .always:
            thinkingIcon(enabled: true)
                .help("Рассуждения всегда включены для этой модели")
                .accessibilityLabel("Рассуждения всегда включены")
        case .none:
            EmptyView()
        }
    }

    private func thinkingIcon(enabled: Bool) -> some View {
        Image(systemName: "brain.head.profile")
            .font(.system(size: 15, weight: .medium))
            .frame(width: quick ? 32 : 30, height: quick ? 32 : 30)
            .foregroundStyle(enabled ? Color.white : .secondary)
            .background(enabled ? Color.indigo : Color.secondary.opacity(0.07), in: Circle())
            .contentShape(Circle())
    }

    private var editorPlaceholder: String {
        if voice.listening { return "Слушаю…" }
        guard models.current?.family == .joyCaption else { return "Сообщение" }
        return chat.attachments.contains(where: { $0.jpeg != nil }) ? "Как описать фото" : "Прикрепите одно фото"
    }

    private var editor: some View {
        MessageEditor(text: $chat.draft, height: $height, focus: workspace.focus,
                      maximumHeight: quick ? 94 : 144, editable: !workspace.switching && !voice.listening,
                      submit: send, attach: workspace.attach, pasteImage: workspace.attachImage)
            .frame(height: height)
            .overlay(alignment: .topLeading) {
                if chat.draft.isEmpty {
                    Text(editorPlaceholder)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary).padding(.top, 2).allowsHitTesting(false)
                }
            }
            .help("Return — отправить, Shift + Return — новая строка")
    }

    @ViewBuilder private var selection: some View {
        let skill = chat.availableSkills.first { $0.id == chat.selectedSkill }
        HStack(spacing: 5) {
            Image(systemName: chat.selectedGroup?.icon ?? skill?.icon ?? "puzzlepiece.extension")
            Text(chat.selectedGroup?.rawValue ?? skill?.title ?? "Навык").lineLimit(1)
            RoundButton("xmark", "Снять выбор", diameter: 18) { chat.selectedSkill = nil; chat.selectedGroup = nil }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Color.accentForeground)
        .padding(.vertical, 3).padding(.leading, 10).padding(.trailing, 5)
        .background(Color.accentForeground.opacity(0.1), in: Capsule()).padding(.leading, 4)
    }

    private var options: some View {
        Menu {
            Button { adding = true } label: { Label("Прикрепить файл…", systemImage: "paperclip") }
            if chat.modelSupportsTools && chat.toolsEnabled {
                if quick {
                    Menu("Навыки", systemImage: "square.stack.3d.up") {
                        ForEach(chat.availableSkills) { skill in
                            Button { chat.selectedSkill = skill.id; chat.selectedGroup = nil; workspace.focus += 1 } label: {
                                Label(skill.title, systemImage: skill.icon)
                            }.disabled(!chat.isSkillAvailable(skill.id))
                        }
                        Divider()
                        Button("Управление навыками…") { app.openSettings(.skills) }
                    }
                }
                Section("Инструмент на следующий ответ") {
                    ForEach(ToolGroup.allCases, id: \.self) { group in
                        if chat.availableTools.contains(where: group.includes) {
                            Button { chat.selectedGroup = group; chat.selectedSkill = nil; workspace.focus += 1 } label: {
                                Label(group.rawValue, systemImage: group.icon)
                            }
                        }
                    }
                }
            }
            if chat.modelSupportsTools {
                Divider()
                Toggle("Инструменты", isOn: $chat.toolsEnabled)
                Button("Настроить инструменты…") { app.openSettings(.tools) }
            }
        } label: {
            Group {
                if workspace.reading { ProgressView().controlSize(.small) }
                else {
                    Image(systemName: "plus").font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Color.accentForeground)
                }
            }
            .frame(width: 32, height: 32)
            .background(quick ? Color.clear : Color.primary.opacity(0.05), in: Circle())
            .contentShape(Circle())
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .tint(.accentForeground)
        .fixedSize()
        .frame(width: 32, height: 32)
        .disabled(workspace.blocked)
        .help("Вложения и инструменты")
        .accessibilityLabel("Вложения и инструменты")
    }

    private var microphone: some View {
        RoundButton(voice.listening ? "waveform" : "mic", voice.listening ? "Завершить диктовку" : "Диктовать", diameter: 32) {
            // A system permission dialog dismisses the nonactivating panel and cancels dictation.
            if quick && !voice.listening && voice.needsPermissionPrompt { app.showMain() }
            voice.toggle(in: workspace)
        }
        .foregroundStyle(voice.listening ? Color.accentForeground : .primary)
        .disabled(workspace.blocked && !voice.listening)
    }

    private var control: some View {
        let active = chat.busy || canSend || !models.hasSelection
        let label = chat.busy ? "Остановить ответ" : (!models.hasSelection ? "Выбрать модель" : "Отправить")
        return Button {
            if chat.busy { chat.stop() } else { send() }
        } label: {
            Image(systemName: chat.busy ? "stop.fill" : "arrow.up")
                .font(.system(size: chat.busy ? 14 : 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 33, height: 33)
                .background(Color.accentColor.opacity(active ? 1 : 0.44), in: Circle())
                .contentShape(Circle())
        }.buttonStyle(.plain)
        .disabled(!active)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("SendMessage")
    }
}

private struct ContextGauge: View {
    let usage: Int
    let limit: Int
    let compactions: Int
    var body: some View {
        let progress = min(1.0, Double(usage) / Double(max(1, limit)))
        let help = "Контекст \(usage) из \(limit) токенов. Сжатий \(compactions)"
        Circle()
            .stroke(Color.secondary.opacity(0.22), lineWidth: 2.5)
            .overlay(Circle().trim(from: 0, to: progress)
                .stroke(progress > 0.8 ? Color.orange : .secondary, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90)))
            .frame(width: 13, height: 13).padding(5).help(help).accessibilityLabel(help)
    }
}
