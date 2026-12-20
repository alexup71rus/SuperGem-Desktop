import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct DesktopMCPSettings: View {
    @ObservedObject var mcp: MCPManager
    @ObservedObject var hub: ToolHub
    @State private var draft: Draft?
    @State private var selectingFile = false
    @State private var importPreview: MCPImportPreview?
    @State private var removal: DesktopMCPServer?
    @State private var result: TestResult?
    @State private var checking: UUID?
    @State private var checkTask: Task<Void, Never>?
    @State private var error: String?

    var body: some View {
        Form {
            Toggle("Разрешить MCP в чате", isOn: $hub.mcpEnabled)
            SkillServerPreferences(hub: hub)
            Section {
                if mcp.servers.isEmpty {
                    Text("Добавьте адрес сервера MCP или импортируйте настройки из JSON.")
                        .foregroundStyle(.secondary)
                }
                ForEach(mcp.servers) { server in
                    serverRow(server)
                }
            } header: {
                Text("Серверы MCP")
            } footer: {
                Text("Включённые серверы доступны в чате. Подключение открывается по запросу.")
            }
            Section {
                HStack {
                    Button("Добавить сервер…", systemImage: "plus") { draft = Draft() }
                    Button("Импорт JSON…", systemImage: "square.and.arrow.down") { selectingFile = true }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $draft) { item in
            MCPServerEditor(draft: item) { form in
                try mcp.update(id: form.server?.id, name: form.name, address: form.address,
                               token: form.changeToken ? form.token : nil)
            }
        }
        .fileImporter(isPresented: $selectingFile, allowedContentTypes: [.json]) { selection in
            do {
                importPreview = try MCPImport.read(selection.get())
            } catch {
                self.error = error.localizedDescription
            }
        }
        .sheet(item: $importPreview) { preview in
            MCPImportSheet(preview: preview, mcp: mcp)
        }
        .sheet(item: $result) { result in
            VStack(alignment: .leading, spacing: 12) {
                Text(result.server).font(.headline)
                if result.tools.isEmpty {
                    Text("Подключение установлено. Сервер не предоставил инструменты.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Инструменты · \(result.tools.count)").foregroundStyle(.secondary)
                    List(result.tools, id: \.name) { tool in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: tool.name).font(.system(.body, design: .monospaced))
                            Text(verbatim: tool.description).foregroundStyle(.secondary).font(.callout)
                                .lineLimit(4).help(tool.description)
                            if let fields = tool.inputSchema["required"] as? [String], !fields.isEmpty {
                                Text("Обязательные поля · " + fields.joined(separator: ", ")).font(.caption)
                            }
                        }.padding(.vertical, 4).textSelection(.enabled)
                    }
                    .frame(minHeight: 160, maxHeight: 290)
                }
                HStack {
                    Spacer()
                    Button("Готово") { self.result = nil }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 440)
        }
        .alert("Не удалось выполнить действие", isPresented: Binding(
            get: { error != nil },
            set: { if !$0 { error = nil } }
        )) {
            Button("Закрыть", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
        .confirmationDialog("Удалить сервер MCP?", isPresented: Binding(
            get: { removal != nil },
            set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { server in
            Button("Удалить «\(server.name)»", role: .destructive) {
                do {
                    try mcp.remove(id: server.id)
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } message: { server in
            Text(server.displayEndpoint)
        }
        .onDisappear {
            checkTask?.cancel()
        }
    }

    private func serverRow(_ server: DesktopMCPServer) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(server.name)
                Text(server.displayEndpoint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(server.displayEndpoint)
            }
            Spacer(minLength: 10)
            Toggle("Включить \(server.name)", isOn: Binding(
                get: { server.enabled },
                set: { mcp.setEnabled($0, id: server.id) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(checking == server.id)
            if checking == server.id {
                ProgressView().controlSize(.small)
                Button("Отменить") { checkTask?.cancel() }
            } else {
                Button("Проверить") { check(server) }
                    .disabled(checking != nil)
            }
            Menu {
                Button("Изменить…") { draft = Draft(server: server) }
                Button("Удалить…", role: .destructive) { removal = server }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Действия для \(server.name)")
            .disabled(checking == server.id)
        }
    }

    private func check(_ server: DesktopMCPServer) {
        checking = server.id
        checkTask = Task {
            defer {
                checking = nil
                checkTask = nil
            }
            do {
                let tools = try await mcp.check(id: server.id)
                try Task.checkCancellation()
                result = TestResult(server: server.name, tools: tools)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    fileprivate struct Draft: Identifiable {
        let id = UUID()
        var server: DesktopMCPServer?
        var name = ""
        var address = ""
        var token = ""
        var changeToken = false

        init(server: DesktopMCPServer? = nil) {
            self.server = server
            name = server?.name ?? ""
            address = server?.url.absoluteString ?? ""
            changeToken = server == nil || server?.hasToken == false
        }
    }

    private struct TestResult: Identifiable {
        let id = UUID()
        let server: String
        let tools: [MCPToolDescriptor]
    }
}

@MainActor
private struct MCPServerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: DesktopMCPSettings.Draft
    @State private var error: String?
    let save: (DesktopMCPSettings.Draft) throws -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(draft.server == nil ? "Новый сервер MCP" : "Настройки сервера MCP").font(.headline)
                .padding([.top, .horizontal], 20)
            Form {
                Section {
                    TextField("Имя", text: $draft.name)
                    TextField("Адрес", text: $draft.address, prompt: Text("https://example.com/mcp"))
                } footer: {
                    Text("Для локального сервера можно указать http://127.0.0.1:порт/mcp.")
                }
                Section {
                    if draft.server?.hasToken == true {
                        Toggle("Заменить сохранённый токен", isOn: $draft.changeToken)
                    }
                    if draft.changeToken {
                        SecureField("Токен Bearer", text: $draft.token, prompt: Text("Необязательно"))
                    }
                } footer: {
                    if draft.server?.hasToken == true {
                        Text("Пустое поле при замене удалит токен. При смене адреса укажите токен для нового адреса.")
                    } else {
                        Text("Токен хранится в Связке ключей и используется для HTTPS.")
                    }
                }
            }
            .formStyle(.grouped)
            .frame(height: 270)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
                    .padding(.horizontal, 20)
            }
            HStack {
                Spacer()
                Button("Отмена", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(draft.server == nil ? "Добавить" : "Сохранить") {
                    do {
                        try save(draft)
                        dismiss()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || draft.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 475)
    }
}

@MainActor
private struct MCPImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let preview: MCPImportPreview
    @ObservedObject var mcp: MCPManager
    @State private var excluded = Set<String>()
    @State private var errors: [String] = []

    private func nameTaken(_ name: String) -> Bool {
        mcp.servers.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private var selected: [MCPImportCandidate] {
        preview.candidates.filter { !excluded.contains($0.id) && !nameTaken($0.name) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Импорт серверов MCP").font(.headline)
            Text("Выбранные серверы будут добавлены выключенными.").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(preview.candidates) { entry in
                        let taken = nameTaken(entry.name)
                        Toggle(isOn: Binding(
                            get: { !taken && !excluded.contains(entry.id) },
                            set: { included in
                                if included { excluded.remove(entry.id) } else { excluded.insert(entry.id) }
                            }
                        )) {
                            VStack(alignment: .leading) {
                                Text(entry.name)
                                Text(entry.endpoint).font(.caption)
                                if taken {
                                    Text("Имя уже используется").font(.caption)
                                } else if entry.token != nil {
                                    Text("Токен Bearer").font(.caption)
                                }
                            }
                        }
                        .disabled(taken)
                    }
                    ForEach(Array((preview.skipped + errors).enumerated()), id: \.offset) { _, message in
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 225)
            HStack {
                Spacer()
                Button("Закрыть", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Добавить (\(selected.count))") { addSelected() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 470)
    }

    private func addSelected() {
        errors = []
        for entry in selected {
            do {
                try mcp.update(id: nil, name: entry.name, address: entry.url.absoluteString, token: entry.token)
            } catch {
                errors.append(entry.name + " — " + error.localizedDescription)
            }
        }
        if errors.isEmpty { dismiss() }
    }
}
