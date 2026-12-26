import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct DesktopModelsSettings: View {
    @ObservedObject var catalog: ModelCatalog
    private enum Source: String, CaseIterable {
        case local = "На Mac", cloud = "Облако", download = "Загрузка"

        var symbol: String {
            switch self {
            case .local: "laptopcomputer"
            case .cloud: "cloud"
            case .download: "arrow.down.circle"
            }
        }
    }
    @State private var source: Source
    @State private var choosingFile = false

    init(catalog: ModelCatalog) {
        self.catalog = catalog
        _source = State(initialValue: catalog.isRemote ? .cloud : .local)
    }
    @State private var projectorTarget: ModelFile?
    @State private var confirmation: Confirmation?

    private enum Confirmation {
        case trashReference(ModelFile)
        case deleteModel(ModelFile)
        case deletePartial(ModelFile)
        case cancelDownload
        case deleteAllDownloads

        var title: String {
            switch self {
            case .trashReference(let model): "Переместить «\(model.displayName)» в Корзину?"
            case .deleteModel(let model): "Удалить «\(model.displayName)»?"
            case .deletePartial(let model): "Удалить незавершённую загрузку «\(model.displayName)»?"
            case .cancelDownload: "Отменить загрузку и удалить скачанную часть?"
            case .deleteAllDownloads: "Удалить все скачанные модели?"
            }
        }

        var button: String {
            switch self {
            case .trashReference: "Переместить в Корзину"
            case .cancelDownload: "Отменить загрузку"
            case .deleteAllDownloads: "Удалить скачанные модели"
            default: "Удалить"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ChoiceBar(title: "Источник модели", choices: Source.allCases, selection: $source) { item in
                HStack(spacing: 6) {
                    Image(systemName: item.symbol).accessibilityHidden(true)
                    Text(item.rawValue)
                }
            }
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 3)
            .accessibilityIdentifier("modelSourcePicker")
            Form {
                switch source {
                case .local:
                    installedModels
                    transfers
                case .cloud:
                    DesktopCloudModelsSection(catalog: catalog)
                case .download:
                    transfers
                    DesktopHuggingFaceSection(catalog: catalog)
                }
            }
            .formStyle(.grouped)
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [UTType(filenameExtension: "gguf") ?? .data]) { result in
            let model = projectorTarget
            projectorTarget = nil
            switch result {
            case .success(let url):
                Task {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do {
                        if let model { try await catalog.setProjector(url, for: model) }
                        else { try await catalog.importModel(url) }
                    } catch is CancellationError {
                    } catch {
                        catalog.error = error.localizedDescription
                    }
                }
            case .failure(let error):
                catalog.error = error.localizedDescription
            }
        }
        .confirmationDialog(confirmation?.title ?? "", isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { action in
            Button(action.button, role: .destructive) {
                switch action {
                case .trashReference(let model): catalog.trashReference(model)
                case .deleteModel(let model): catalog.remove(model)
                case .deletePartial(let model): catalog.deletePartial(model)
                case .cancelDownload: catalog.cancel()
                case .deleteAllDownloads: catalog.removeAllModels()
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: { action in
            if case .trashReference(let model) = action {
                Text("В Корзину попадёт исходный файл GGUF. Другие приложения потеряют к нему доступ. Модуль зрения останется на диске.\n\n\(model.localURL.path)")
            } else if case .deleteAllDownloads = action {
                Text("Удалятся скачанные модели, модули зрения и незавершённые загрузки. Подключённые файлы GGUF, чаты и облачные настройки сохранятся.")
            }
        }
        .alert("Не удалось выполнить действие", isPresented: Binding(
            get: { catalog.error != nil },
            set: { if !$0 { catalog.error = nil } }
        )) {
            Button("Закрыть") { catalog.error = nil }
        } message: {
            Text(catalog.error ?? "")
        }
    }

    private var installedModels: some View {
        Section("Локальные модели") {
            if catalog.installed.isEmpty {
                Text("Откройте модель GGUF с диска или скачайте её с Hugging Face.")
                    .foregroundStyle(.secondary)
            }
            ForEach(catalog.installed) { model in
                installedRow(model)
            }
            if let file = catalog.importingFilename {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Проверка «\(file)»…")
                }
            }
            HStack(spacing: 10) {
                Button {
                    chooseFile(projectorFor: nil)
                } label: {
                    Label("Открыть файл GGUF…", systemImage: "folder")
                }
                .disabled(catalog.importingFilename != nil)
                .accessibilityIdentifier("openModelFile")
                Spacer(minLength: 0)
                Button(role: .destructive) { confirmation = .deleteAllDownloads } label: {
                    Label("Удалить скачанные", systemImage: "trash")
                }
                .buttonStyle(RemovalStyle())
                .disabled(!catalog.hasModelDownloads || catalog.downloading != nil || catalog.importingFilename != nil)
                .accessibilityLabel("Удалить все скачанные модели")
                .accessibilityIdentifier("removeAllModels")
            }
        }
    }

    @ViewBuilder private var transfers: some View {
        if catalog.downloading != nil || !catalog.paused.isEmpty {
            Section("Загрузки") {
                if let model = catalog.downloading { activeDownload(model) }
                ForEach(catalog.paused) { item in
                    pausedDownload(item)
                }
            }
        }
    }

    private func chooseFile(projectorFor model: ModelFile?) {
        projectorTarget = model
        choosingFile = true
    }

    private func installedRow(_ model: ModelFile) -> some View {
        let selected = catalog.selection == model.id
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(model.displayName)
                    .fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                Spacer(minLength: 4)
                ModelFeatures(model, installed: true, capabilities: catalog.installedCapabilities(model))
                if selected && catalog.canUse(model) {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentForeground).accessibilityLabel("Выбрана")
                } else if catalog.canUse(model) {
                    Button("Выбрать") { catalog.selectLocal(model) }.controlSize(.small)
                }
                Menu {
                    Button("Показать в Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([model.localURL])
                    }
                    .disabled(!model.isAvailable)
                    Divider()
                    if model.isReferenced {
                        Button(model.projector == nil ? "Выбрать модуль зрения…" : "Заменить модуль зрения…") {
                            chooseFile(projectorFor: model)
                        }
                        .disabled(!model.isAvailable || catalog.importingFilename != nil)
                        if model.projector != nil {
                            Button("Отключить модуль зрения") {
                                Task {
                                    do { try await catalog.setProjector(nil, for: model) }
                                    catch { catalog.error = error.localizedDescription }
                                }
                            }
                            .disabled(!model.isAvailable || catalog.importingFilename != nil)
                        }
                        Divider()
                        Button("Убрать из списка") { catalog.remove(model) }
                            .disabled(catalog.importingFilename != nil)
                        Button("Переместить в Корзину…", role: .destructive) {
                            confirmation = .trashReference(model)
                        }
                        .disabled(!model.isAvailable || catalog.importingFilename != nil)
                    } else {
                        Button("Удалить файлы…", role: .destructive) { confirmation = .deleteModel(model) }
                            .disabled(catalog.downloading != nil)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Действия модели")
            }
            Text(modelInfo(model))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = catalog.inspectionErrors[model.id] {
                Text(error).font(.caption).foregroundStyle(.secondary)
            } else if !model.isAvailable {
                Text("Файл перемещён, изменён или недоступен. Откройте GGUF снова.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if model.projectorURL == nil && (model.projector != nil || model.family == .joyCaption) {
                HStack(spacing: 7) {
                    Text(model.family == .joyCaption ? "Нужен модуль зрения" : "Только текст")
                        .font(.caption).foregroundStyle(.secondary)
                    if let bundle = catalog.missingProjector(for: model) {
                        Button("Скачать модуль зрения" + (bundle.formattedProjectorSize.map { " · " + $0 } ?? "")) {
                            catalog.download(bundle)
                        }
                        .buttonStyle(AccentLinkStyle())
                        .font(.callout)
                        .controlSize(.small)
                        .disabled(catalog.downloading != nil || catalog.importingFilename != nil)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .help([model.localURL.path, catalog.installedCapabilities(model)?.details].compactMap { $0 }.joined(separator: "\n"))
    }

    private func modelInfo(_ model: ModelFile) -> String {
        var items = [model.formattedInstalledSize]
        items.append(model.isReferenced ? "Файл на диске" : "Хранится в приложении")
        if let capabilities = catalog.installedCapabilities(model) {
            if let context = capabilities.maxContext {
                let limit = min(GenerationSettings.windows.last ?? 16384, context)
                items.append("До " + limit.formatted(.number.locale(Locale(identifier: "ru_RU"))) + " токенов в чате")
            }
        }
        return items.joined(separator: " · ")
    }

    private func activeDownload(_ model: ModelFile) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(model.displayName).fontWeight(.medium)
            ProgressView(value: catalog.progress) {
                Text(transferStatus).font(.caption)
            } currentValueLabel: {
                Text(catalog.formattedProgress).monospacedDigit()
            }
            HStack {
                Button("Пауза") { catalog.pause() }
                Button("Отменить…") { confirmation = .cancelDownload }
            }
            .controlSize(.small)
            .disabled(catalog.isPausing || catalog.isCancelling)
        }
        .padding(.vertical, 3)
    }

    private var transferStatus: String {
        if catalog.isCancelling { return "Отмена…" }
        if catalog.isPausing { return "Приостановка…" }
        if catalog.isVerifying { return "Проверка файла…" }
        return catalog.transferPart.isEmpty ? "Подготовка…" : catalog.transferPart
    }

    private func pausedDownload(_ item: PausedModelDownload) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.model.displayName).fontWeight(.medium)
            Text("Скачано \(item.formattedBytes)").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Продолжить") { catalog.download(item.model) }.disabled(catalog.downloading != nil)
                Button("Удалить…") { confirmation = .deletePartial(item.model) }.disabled(catalog.downloading?.id == item.id)
            }
            .controlSize(.small)
        }
    }
}

@MainActor
private struct DesktopHuggingFaceSection: View {
    @ObservedObject var catalog: ModelCatalog
    @State private var recommendedExpanded = false
    @State private var query = ""
    @State private var repositories: [String] = []
    @State private var selectedRepository = ""
    @State private var models: [ModelFile] = []
    @State private var request: SearchRequest?
    @State private var status: String?

    private struct SearchRequest: Equatable {
        enum Kind: Equatable { case search(String), files(String) }
        let id = UUID()
        let kind: Kind
    }

    var body: some View {
        Section("Hugging Face") {
            HStack {
                TextField("Поиск GGUF", text: $query, prompt: Text("Модель или автор/репозиторий"))
                    .labelsHidden()
                    .autocorrectionDisabled()
                    .onSubmit(search)
                    .accessibilityIdentifier("huggingFaceSearch")
                Button("Найти", action: search)
                    .disabled(term.isEmpty)
            }
            if !repositories.isEmpty {
                Picker("Репозиторий", selection: $selectedRepository) {
                    ForEach(repositories, id: \.self) { Text($0).tag($0) }
                }
                .onChange(of: selectedRepository) { _, repository in
                    if !repository.isEmpty { load(repository) }
                }
            }
            if request != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Загрузка каталога…").foregroundStyle(.secondary)
                }
            }
            if let status { Text(status).foregroundStyle(.secondary) }
            ForEach(models) { downloadRow($0) }
            DisclosureGroup("Рекомендуемые модели", isExpanded: $recommendedExpanded) {
                ForEach(catalog.recommendations) { downloadRow($0) }
            }
        }
        .task(id: request) {
            if let request { await run(request) }
        }
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func search() {
        guard !term.isEmpty else { return }
        repositories = []
        selectedRepository = ""
        if HuggingFace.validRepository(term) { load(term) }
        else {
            models = []
            status = nil
            request = SearchRequest(kind: .search(term))
        }
    }

    private func load(_ repository: String) {
        guard request?.kind != .files(repository) else { return }
        models = []
        status = nil
        request = SearchRequest(kind: .files(repository))
    }

    private func run(_ action: SearchRequest) async {
        defer { if request == action { request = nil } }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            switch action.kind {
            case .search(let query):
                let result = try await HuggingFace.search(query, session: session)
                try Task.checkCancellation()
                guard request == action else { return }
                repositories = result
                if let first = result.first {
                    selectedRepository = first
                    load(first)
                } else { status = "Репозитории GGUF не найдены." }
            case .files(let repository):
                let result = try await HuggingFace.files(repository, session: session)
                try Task.checkCancellation()
                guard request == action else { return }
                models = result
                if result.isEmpty { status = "В репозитории нет отдельных файлов GGUF для чата." }
            }
        } catch {
            if !Task.isCancelled && request == action { status = error.localizedDescription }
        }
    }

    private func downloadRow(_ model: ModelFile) -> some View {
        let installed = catalog.installed.first { $0.id == model.id }
        let paused = catalog.paused.contains { $0.id == model.id }
        let active = catalog.downloading?.id == model.id
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.displayName).fixedSize(horizontal: false, vertical: true)
                Text(model.formattedSize + (model.projector == nil ? "" : " · с модулем зрения"))
                    .font(.caption).foregroundStyle(.secondary)
                if model.family == .auto && installed == nil {
                    Text("Совместимость можно проверить только после загрузки.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 3)
            ModelFeatures(model, installed: installed != nil, capabilities: installed.flatMap(catalog.installedCapabilities))
            if active {
                Text("Скачивается").font(.caption).foregroundStyle(.secondary)
            } else if paused {
                Button("Продолжить") { catalog.download(model) }
                    .disabled(catalog.downloading != nil)
            } else if let installed, catalog.canUse(installed) {
                if catalog.selection == model.id { Image(systemName: "checkmark").accessibilityLabel("Выбрана") }
                else { Button("Выбрать") { catalog.selectLocal(installed) } }
            } else {
                Button("Скачать") { catalog.download(model) }.disabled(catalog.downloading != nil)
            }
        }
        .controlSize(.small)
        .padding(.vertical, 2)
        .help(model.repo + "/" + model.file)
    }
}
