import SwiftUI

struct SkillServerPreferences: View {
    @ObservedObject var hub: ToolHub

    private var endpoints: [SkillServer] {
        var seen = Set<URL>()
        return hub.registeredSkillServers.filter { seen.insert($0.url).inserted }
    }

    var body: some View {
        if !endpoints.isEmpty {
            Section {
                ForEach(endpoints, id: \.url) { server in
                    VStack(alignment: .leading, spacing: 7) {
                        Toggle(isOn: Binding(get: { hub.isApproved(server) }, set: { hub.setApproval($0, for: server) })) {
                            VStack(alignment: .leading) {
                                Text(server.name)
                                Text(server.displayEndpoint).foregroundStyle(.secondary).font(.caption).textSelection(.enabled)
                            }
                        }
                        if server.url.scheme?.lowercased() == "https" && hub.isApproved(server) {
                            SecretEditor(provider: "Bearer", saved: ToolSecrets.get(hub.skillSecretAccount(server.url)) != nil) {
                                try hub.setSkillBearer($0, for: server)
                            }
                        }
                    }
                }
            } header: {
                Text("Серверы из навыков")
            } footer: {
                Text("Включайте только знакомые адреса. Разрешение действует для навыков с этим адресом. Каждый вызов потребует отдельного подтверждения.")
            }.disabled(!hub.mcpEnabled)
        }
    }
}

struct ToolsPreferences: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var hub: ToolHub

    var body: some View {
        Form {
            Section {
                Toggle("Использовать инструменты и навыки", isOn: $chat.toolsEnabled)
            } footer: {
                Text("Модель видит только включённые источники. Запуск программ и команд из чата недоступен.")
            }
            Section {
                Toggle("Память", isOn: $hub.factsEnabled)
                Toggle("Документы", isOn: $hub.libraryEnabled)
                Toggle("Знания Kiwix", isOn: $hub.kiwixEnabled)
                Toggle("Серверы MCP", isOn: $hub.mcpEnabled)
            }.disabled(!chat.toolsEnabled)
            Section {
                Toggle("Искать и читать ссылки", isOn: $hub.webEnabled)
                if hub.webEnabled {
                    Picker("Поиск", selection: $hub.webSearchProvider) {
                        ForEach(hub.searchProviders, id: \.self) { provider in
                            Text(provider.rawValue).tag(provider)
                        }
                    }
                    if hub.webSearchProvider == .duckDuckGo || hub.webSearchProvider == .langSearch {
                        Toggle("Предпочитать русскоязычные сайты", isOn: $hub.preferRussianSearchDomains)
                    }
                    DisclosureGroup("Ключи API") {
                        SecretEditor(provider: "LangSearch", saved: hub.hasLangSearchKey, save: hub.setLangSearchKey)
                        SecretEditor(provider: "Brave Search", saved: hub.hasBraveKey, save: hub.setBraveKey)
                    }
                }
            } header: {
                Text("Интернет")
            } footer: {
                Text("DuckDuckGo и Википедия работают без ключа. LangSearch и Brave Search появятся в списке после сохранения ключа в Связке ключей macOS.")
            }.disabled(!chat.toolsEnabled)
        }.formStyle(.grouped)
    }
}

private struct SecretEditor: View {
    let provider: String
    let saved: Bool
    var save: (String) throws -> Void
    @State private var key = ""
    @State private var installed: Bool?
    @State private var confirm = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                SecureField((installed ?? saved) ? "Новый ключ \(provider)" : "Ключ \(provider)", text: $key)
                    .textFieldStyle(.roundedBorder)
                Button("Сохранить") { update(key) }.disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if installed ?? saved {
                    Button("Удалить…", role: .destructive) { confirm = true }
                }
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        .alert("Удалить ключ \(provider) с Mac?", isPresented: $confirm) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) { update("") }
        }
    }

    private func update(_ value: String) {
        do {
            try save(value)
            installed = !value.isEmpty
            problem = nil
            key = ""
        } catch { problem = error.localizedDescription }
    }
}

struct FactsPreferences: View {
    @ObservedObject var hub: ToolHub
    @State private var value = ""
    @State private var editing: UUID?
    @State private var removing: PersonalFact?
    @State private var problem: String?
    @FocusState private var writing: Bool

    private var factEditor: some View {
        VStack(alignment: .leading, spacing: 9) {
            TextEditor(text: $value)
                .focused($writing)
                .font(.body)
                .multilineTextAlignment(.leading)
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, minHeight: 86, alignment: .topLeading)
                .overlay(alignment: .topLeading) {
                    if value.isEmpty {
                        Text("Что нужно запомнить?")
                            .foregroundStyle(.secondary).padding(.leading, 5)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .padding(8)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(writing ? Color.accentForeground : Color.secondary.opacity(0.25), lineWidth: writing ? 2 : 1)
                        .allowsHitTesting(false)
                }
                .accessibilityLabel("Что нужно запомнить?")
                .accessibilityIdentifier("FactEditor")
            HStack {
                Text("\(value.count) / 400")
                    .monospacedDigit().foregroundStyle(value.count > 400 ? Color.red : Color.secondary)
                Spacer()
                if editing != nil { Button("Отмена") { clear() } }
                Button("Сохранить") {
                    do { try hub.saveFact(id: editing, text: value); clear() }
                    catch { problem = error.localizedDescription }
                }
                .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || value.count > 400)
                .accessibilityIdentifier("SaveFact")
            }
        }
        .padding(.vertical, 4)
        .id("fact-editor")
    }

    var body: some View {
        ScrollViewReader { reader in
            facts(reader)
        }
    }

    private func facts(_ reader: ScrollViewProxy) -> some View {
        Form {
            Section {
                Toggle("Искать и сохранять факты", isOn: $hub.factsEnabled)
            } footer: {
                Text("Факты доступны во всех чатах. Изменения из чата требуют разрешения.")
            }
            Section(editing == nil ? "Новый факт" : "Редактирование") {
                factEditor
                if let problem { Text(problem).foregroundStyle(.red) }
                if editing == nil, hub.facts.count == ToolHub.factLimit {
                    Text("Память заполнена. Новый факт заменит самый старый.").foregroundStyle(.secondary)
                }
            }
            Section("Сохранено \(hub.facts.count) из \(ToolHub.factLimit)") {
                ForEach(hub.facts) { fact in
                    HStack {
                        Text(fact.text).textSelection(.enabled)
                        Spacer()
                        RoundButton("pencil", "Изменить") {
                            problem = nil
                            editing = fact.id
                            value = fact.text
                            reader.scrollTo("fact-editor", anchor: .center)
                            writing = true
                        }
                        RemoveButton("Удалить факт") { removing = fact }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .alert("Удалить факт?", isPresented: .init(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { fact in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                do {
                    try hub.deleteFact(fact.id)
                    if fact.id == editing { clear() }
                } catch { problem = error.localizedDescription }
            }
        } message: { fact in Text(fact.text) }
    }

    private func clear() {
        value = ""
        editing = nil
        problem = nil
    }
}
