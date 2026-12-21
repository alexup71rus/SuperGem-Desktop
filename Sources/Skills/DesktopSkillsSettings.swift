import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SkillSwitch: View {
    @ObservedObject var skills: SkillLibrary
    var scope: SkillLibrary.Scope = .all

    var selection: Binding<Bool> {
        Binding(
            get: { !skills.skillIDs(in: scope).isSubset(of: skills.disabledSkillIDs) },
            set: { skills.setSkillsEnabled($0, in: scope) }
        )
    }

    var body: some View {
        let enableAll = !selection.wrappedValue && skills.savedSelection(in: scope).isEmpty
        let title = switch scope {
        case .all: enableAll ? "Включить все" : "Навыки"
        case .user: "Пользовательские"
        case .bundled: "Встроенные"
        }
        HStack(spacing: 8) {
            Text(title).lineLimit(1)
            Toggle(title, isOn: selection)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .disabled(skills.skillIDs(in: scope).isEmpty)
        .help(enableAll ? "Включить все навыки этой группы во всех чатах" : "При включении вернётся прежний выбор навыков во всех чатах")
    }
}

struct SkillGroupSwitches: View {
    @ObservedObject var skills: SkillLibrary

    var body: some View {
        if !skills.skillIDs(in: .user).isEmpty && !skills.skillIDs(in: .bundled).isEmpty {
            HStack {
                SkillSwitch(skills: skills, scope: .user)
                Spacer(minLength: 16)
                SkillSwitch(skills: skills, scope: .bundled)
            }
        }
    }
}

struct DesktopSkillsSettings: View {
    @ObservedObject var skills: SkillLibrary
    @State private var search = ""
    @State private var picker: PickerPurpose = .importSkills
    @State private var showingPicker = false
    @State private var sheet: Sheet?
    @State private var problem: String?
    @State private var status: String?

    private enum PickerPurpose {
        case chooseDirectory
        case importSkills
        case export(String)

        var contentTypes: [UTType] {
            switch self {
            case .importSkills: return [.folder, .json]
            case .chooseDirectory, .export: return [.folder]
            }
        }
    }

    private enum Sheet: Identifiable {
        case edit(SkillDraft)
        case importSkills(SkillLibrary.ImportPreview)

        var id: UUID {
            switch self {
            case .edit(let draft): return draft.id
            case .importSkills(let preview): return preview.id
            }
        }
    }

    private var results: [SkillInfo] {
        let query = SkillDraft.clean(search)
        return skills.skills.filter {
            query.isEmpty || [$0.title, $0.summary, $0.id].contains { $0.localizedStandardContains(query) }
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(skills.usesDefaultDirectory ? "Папка SuperGem" : skills.directory.lastPathComponent)
                            .fontWeight(.medium)
                        Text((skills.directory.path as NSString).abbreviatingWithTildeInPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Menu("Папка") {
                        Button("Выбрать папку…", systemImage: "folder") { open(.chooseDirectory) }
                        Button("Показать в Finder", systemImage: "magnifyingglass") { reveal(skills.directory) }
                        if !skills.usesDefaultDirectory {
                            Button("Вернуть папку SuperGem", systemImage: "arrow.uturn.backward") {
                                skills.resetDirectory()
                                status = nil
                            }
                        }
                    }
                    .fixedSize()
                }
                .padding(.vertical, 3)
            } header: {
                Text("Папка пользовательских навыков")
            }

            Section {
                HStack {
                    Text("Включено \(skills.enabledSkills.count) из \(skills.skills.count)")
                        .monospacedDigit()
                    Spacer()
                    SkillSwitch(skills: skills)
                }
                SkillGroupSwitches(skills: skills)
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Поиск навыков", text: $search, prompt: Text("Поиск навыков"))
                        .labelsHidden()
                        .accessibilityLabel("Поиск навыков")
                        .textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button("Очистить поиск", systemImage: "xmark.circle.fill") { search = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                    Spacer(minLength: 4)
                    Button("Создать", systemImage: "plus") { sheet = .edit(SkillDraft()) }
                        .help("Создать навык")
                    Button("Импорт…", systemImage: "square.and.arrow.down") { open(.importSkills) }
                        .help("Импортировать папку навыка или файл JSON")
                    Button("Обновить список", systemImage: "arrow.clockwise") {
                        skills.reload()
                        status = nil
                    }
                    .labelStyle(.iconOnly)
                    .help("Обновить список")
                }
                .padding(.vertical, 2)
                if let status {
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
                if results.isEmpty {
                    Text(search.isEmpty ? "Навыков пока нет." : "Ничего не найдено.")
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("Отключение действует во всех чатах. Память, поиск и другие системные инструменты настраиваются отдельно.")
            }

            let authored = results.filter(\.isAuthored)
            let local = results.filter { !$0.isAuthored && !skills.isBundled($0.id) }
            let bundled = results.filter { skills.isBundled($0.id) }
            if !authored.isEmpty {
                Section("Созданные") {
                    ForEach(authored, content: row)
                }
            }
            if !local.isEmpty {
                Section("Из папки навыков") {
                    ForEach(local, content: row)
                }
            }
            if !bundled.isEmpty {
                Section("Встроенные") {
                    ForEach(bundled, content: row)
                }
            }
            if !skills.errors.isEmpty {
                Section("Ошибки загрузки") {
                    ForEach(Array(skills.errors.enumerated()), id: \.offset) { _, error in
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $showingPicker, allowedContentTypes: picker.contentTypes) { result in
            performPickerAction(result)
        }
        .sheet(item: $sheet) { content in
            switch content {
            case .edit(let draft):
                DesktopSkillEditor(skills: skills, draft: draft)
            case .importSkills(let preview):
                importReview(preview)
            }
        }
        .alert("Не удалось выполнить действие", isPresented: Binding(
            get: { problem != nil }, set: { if !$0 { problem = nil } }
        )) {
            Button("ОК", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    private func row(_ skill: SkillInfo) -> some View {
        HStack(alignment: .center, spacing: 12) {
            skillDetails(skill)
            Spacer(minLength: 4)
            if skill.isAuthored {
                Button("Редактировать \(skill.title)", systemImage: "pencil") {
                    do { sheet = .edit(try skills.draft(for: skill.id)) }
                    catch { problem = error.localizedDescription }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Редактировать")
            }
            if !skills.isBundled(skill.id) {
                Menu {
                    Button("Показать в Finder", systemImage: "magnifyingglass") {
                        if let location = skills.fileLocation(for: skill.id) { reveal(location) }
                    }
                    Button("Экспортировать…", systemImage: "square.and.arrow.up") { open(.export(skill.id)) }
                } label: {
                    Label("Действия с навыком \(skill.title)", systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            Toggle("Включить \(skill.title)", isOn: Binding(
                get: { skills.isEnabled(skill.id) },
                set: { skills.setEnabled($0, for: skill.id) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private func skillDetails(_ skill: SkillInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(skill.title)
            } icon: {
                Image(systemName: skill.icon).foregroundStyle(Color.accentForeground)
            }
            .font(.headline)
            Text(skill.summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !skill.servers.isEmpty {
                Label(skill.servers.map(\.name).joined(separator: ", "), systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func importReview(_ preview: SkillLibrary.ImportPreview) -> some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ForEach(preview.skills) { skill in
                        VStack(alignment: .leading, spacing: 6) {
                            skillDetails(skill)
                            ForEach(skill.servers, id: \.self) { server in
                                Text(server.displayEndpoint)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                            if skill.artifactTool != nil {
                                Label("Содержит интерактивную карточку", systemImage: "rectangle.on.rectangle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("Импорт навыков")
                } footer: {
                    Text("После импорта включите нужные навыки в списке. Доступ к серверам настраивается в разделе «Серверы MCP».")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Отмена", role: .cancel) { sheet = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Импортировать") {
                    do {
                        let ids = try skills.install(preview)
                        status = ids.count == 1 ? "Навык импортирован." : "Импортировано навыков: \(ids.count)."
                        search = ""
                        sheet = nil
                    } catch {
                        sheet = nil
                        problem = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 520, height: 360)
    }

    private func open(_ purpose: PickerPurpose) {
        picker = purpose
        showingPicker = true
    }

    private func performPickerAction(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            switch picker {
            case .chooseDirectory:
                try skills.selectDirectory(url)
                status = nil
                search = ""
            case .importSkills:
                sheet = .importSkills(try skills.previewImport(from: url))
            case .export(let id):
                try skills.export(id, to: url)
                status = "Навык экспортирован в «\(url.lastPathComponent)»."
            }
        } catch {
            if (error as NSError).code != NSUserCancelledError { problem = error.localizedDescription }
        }
    }

    private func reveal(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            problem = "Не удалось найти «\(url.lastPathComponent)»."
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
