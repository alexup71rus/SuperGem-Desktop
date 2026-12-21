import SwiftUI

struct ConversationSidebar: View {
    @EnvironmentObject private var app: ApplicationController
    @ObservedObject var workspace: DesktopWorkspace
    @State private var query = ""
    @State private var remove: Conversation?
    @State private var clearAll = false
    @State private var rename: Conversation?
    @State private var title = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                ClearChatsButton(workspace: workspace, chat: workspace.chat) { clearAll = true }
                RoundButton("square.and.pencil", "Новый чат  ⌘N") { app.startChat() }
                    .disabled(workspace.blocked)
            }.frame(height: 49).padding(.trailing, 11)
            .background { ChatTitleBarBackground() }
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Поиск чатов", text: $query).textFieldStyle(.plain)
                if !query.isEmpty { RoundButton("xmark.circle.fill", "Сбросить поиск", diameter: 20) { query = "" } }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, 12).padding(.bottom, 14)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if workspace.conversations.isEmpty {
                        Button { app.startChat() } label: {
                            Label("Новый чат", systemImage: "bubble.left")
                                .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain).padding(.horizontal, 10)
                    } else {
                        let found = workspace.conversations.filter { query.isEmpty || $0.title.localizedStandardContains(query) }
                        if found.isEmpty { Text("Ничего не найдено").foregroundStyle(.secondary).padding(.horizontal, 18) }
                        ForEach(Array(found.enumerated()), id: \.element.id) { index, item in
                            if index == 0 || day(item.modified) != day(found[index - 1].modified) {
                                Text(day(item.modified))
                                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 19).padding(.top, index == 0 ? 2 : 16).padding(.bottom, 5)
                            }
                            row(item)
                        }
                    }
                }.padding(.bottom, 14)
            }
            VStack(spacing: 0) {
                sectionButton("Навыки", icon: "square.stack.3d.up", page: .skills)
                sectionButton("Настройки", icon: "gearshape", page: .models)
            }
            .padding(10)
        }
        .background(MaterialBackdrop(material: .sidebar))
        .alert("Удалить все чаты?", isPresented: $clearAll) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить все", role: .destructive) {
                app.voice.stop()
                Task {
                    await workspace.removeAllChats()
                    if workspace.conversations.isEmpty { query = "" }
                }
            }
        } message: {
            Text("Все переписки, черновики и копии вложений на этом Mac удалятся безвозвратно. Исходные файлы, модели и факты в памяти сохранятся.")
        }
        .alert("Удалить чат?", isPresented: show($remove), presenting: remove) { item in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) { Task { await workspace.remove(item.id) } }
        } message: { item in Text("«\(item.title)» и вложения будут удалены с этого Mac.") }
        .alert("Название чата", isPresented: show($rename), presenting: rename) { item in
            TextField("Название", text: $title)
            Button("Отмена", role: .cancel) {}
            Button("Сохранить") { workspace.rename(item.id, to: title) }
        }
    }

    private func show(_ item: Binding<Conversation?>) -> Binding<Bool> {
        .init(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func day(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Сегодня" }
        if Calendar.current.isDateInYesterday(date) { return "Вчера" }
        return date.formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: "ru_RU")))
    }

    private func sectionButton(_ text: String, icon: String, page: PreferencesPage) -> some View {
        Button { app.openSettings(page) } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 17)
                Text(text)
                Spacer()
            }.padding(.horizontal, 10).frame(height: 35).contentShape(Rectangle())
        }.buttonStyle(SidebarStyle())
    }

    @ViewBuilder private func actions(_ item: Conversation) -> some View {
        Button("Переименовать…") { title = item.title; rename = item }
        Divider()
        Button("Удалить…", role: .destructive) { remove = item }.disabled(workspace.blocked)
    }

    private func row(_ item: Conversation) -> some View {
        let active = item.id == workspace.tab.id
        return HStack(spacing: 1) {
            Button {
                guard !workspace.blocked else { return }
                app.voice.stop()
                Task { await workspace.select(item.id) }
            } label: {
                Text(item.title).lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                    .padding(.leading, 10).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(workspace.blocked && !active)
            .help(workspace.blocked && !active ? "Дождитесь конца ответа или остановите его" : item.title)
            Menu { actions(item) } label: {
                Image(systemName: "ellipsis").foregroundStyle(.secondary)
                    .frame(width: 25, height: 25).contentShape(Circle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.trailing, 4)
            .accessibilityLabel("Действия с чатом")
        }
        .background(.primary.opacity(active ? 0.083 : 0), in: RoundedRectangle(cornerRadius: 9))
        .contextMenu { actions(item) }
        .padding(.horizontal, 10)
    }
}

private struct ClearChatsButton: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var chat: ChatSession
    let action: () -> Void

    var body: some View {
        let empty = workspace.conversations.isEmpty && chat.items.isEmpty && !chat.hasUnavailableHistory &&
            chat.draft.isEmpty && chat.attachments.isEmpty
        RemoveButton("Удалить все чаты", action: action)
            .disabled(empty || workspace.blocked)
            .accessibilityIdentifier("deleteAllChats")
    }
}

private struct SidebarStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.primary.opacity(configuration.isPressed ? 0.1 : hovered ? 0.055 : 0),
                        in: RoundedRectangle(cornerRadius: 9))
            .onHover { hovered = $0 }
    }
}
