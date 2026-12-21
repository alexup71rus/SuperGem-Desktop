import SwiftUI

extension SavedProvider {
    var chatModels: [RemoteProfile] {
        let saved = profile
        if saved.model.isEmpty { return models }
        return [saved] + models.filter { $0.model != saved.model }
    }
}

@MainActor
struct DesktopCloudModelsSection: View {
    private struct Edit: Identifiable {
        let id = UUID()
        let provider: SavedProvider?
    }

    private struct Refresh: Equatable {
        let id = UUID()
        let provider: UUID
    }

    @ObservedObject var catalog: ModelCatalog
    @State private var browsing: UUID?
    @State private var editing: Edit?
    @State private var removing: SavedProvider?
    @State private var query = ""
    @State private var status: String?
    @State private var refresh: Refresh?

    private var provider: SavedProvider? {
        catalog.providers.first { $0.id == (browsing ?? catalog.activeProviderID) } ?? catalog.providers.first
    }

    var body: some View {
        Group {
            if let provider {
                Section {
                    HStack(spacing: 7) {
                        Picker("Провайдер", selection: Binding(
                            get: { provider.id },
                            set: { browsing = $0; status = nil; refresh = nil; query = "" }
                        )) {
                            ForEach(catalog.providers) { entry in Text(entry.name).tag(entry.id) }
                        }
                        .labelsHidden()
                        .accessibilityLabel("Провайдер")
                        .accessibilityIdentifier("cloudProviderPicker")
                        Spacer(minLength: 4)
                        RoundButton("plus", "Добавить провайдера") { editing = Edit(provider: nil) }
                            .accessibilityIdentifier("addCloudProvider")
                        RoundButton("pencil", "Изменить провайдера") { editing = Edit(provider: provider) }
                            .accessibilityIdentifier("editCloudProvider")
                        RemoveButton("Удалить провайдера") { removing = provider }
                            .accessibilityIdentifier("removeCloudProvider")
                    }
                    Text(provider.profile.base).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .font(.callout).foregroundStyle(.secondary)
                }
                modelList(provider)
            } else {
                Section {
                    VStack(alignment: .leading, spacing: 9) {
                        Label("Подключите провайдера", systemImage: "cloud").font(.headline)
                        Text("Можно добавить OpenAI, другой совместимый сервис или сервер в вашей сети.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button { editing = Edit(provider: nil) } label: {
                            Label("Добавить провайдера…", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("addCloudProvider")
                    }.padding(.vertical, 8)
                }
            }
        }
        .sheet(item: $editing) { item in
            ProviderEditor(catalog: catalog, provider: item.provider) { id, discover in
                browsing = id
                query = ""
                status = nil
                refresh = discover ? Refresh(provider: id) : nil
            }
        }
        .alert("Удалить провайдера?", isPresented: Binding(get: { removing != nil },
                    set: { if !$0 { removing = nil } }), presenting: removing) { entry in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                do {
                    try catalog.removeProvider(entry.id)
                    browsing = catalog.activeProviderID
                    refresh = nil
                    status = nil
                    query = ""
                } catch { catalog.error = error.localizedDescription }
            }
        } message: { entry in
            Text("С этого Mac удалятся подключение «\(entry.name)», список моделей и сохранённый ключ. Чаты сохранятся.")
        }
        .task(id: refresh) {
            guard let request = refresh else { return }
            defer { if refresh == request { refresh = nil } }
            do {
                try await catalog.refreshCloudModels(for: request.provider)
                guard !Task.isCancelled, refresh == request else { return }
                if provider?.models.isEmpty == true { status = "Сервер не вернул модели. Можно указать имя модели вручную." }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled && refresh == request { status = error.localizedDescription }
            }
        }
    }

    private func modelList(_ provider: SavedProvider) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = provider.chatModels.filter {
            term.isEmpty || $0.displayName.localizedStandardContains(term) || $0.model.localizedStandardContains(term)
        }
        return Section("Модели провайдера") {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Поиск моделей", text: $query).labelsHidden().textFieldStyle(.plain)
                    .multilineTextAlignment(.leading).accessibilityIdentifier("cloudModelSearch")
                if !query.isEmpty {
                    RoundButton("xmark.circle.fill", "Сбросить поиск", diameter: 22) { query = "" }
                }
                if refresh != nil { ProgressView().controlSize(.small) }
                Button {
                    status = nil
                    refresh = Refresh(provider: provider.id)
                } label: { Label("Обновить", systemImage: "arrow.clockwise") }
                .disabled(refresh != nil).accessibilityIdentifier("refreshCloudModels")
            }
            if let status {
                Text(status).foregroundStyle(.secondary).textSelection(.enabled)
            } else if visible.isEmpty && refresh == nil {
                Text(term.isEmpty ? "Нажмите «Обновить», чтобы получить модели сервера." : "Ничего не найдено.")
                    .foregroundStyle(.secondary)
            }
            ForEach(visible, id: \.model) { profile in
                let selected = catalog.isRemote && catalog.activeProviderID == provider.id
                    && catalog.remoteProfile.model == profile.model
                Button {
                    do { try catalog.selectRemote(profile, providerID: provider.id) }
                    catch { catalog.error = error.localizedDescription }
                } label: {
                    HStack(spacing: 10) {
                        Text(profile.displayName).lineLimit(2).truncationMode(.middle)
                        Spacer(minLength: 6)
                        ModelFeatures(profile)
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? Color.accentForeground : Color.secondary.opacity(0.5))
                            .font(.title3)
                    }
                    .contentShape(Rectangle()).padding(.vertical, 3)
                }
                .buttonStyle(.plain).help(profile.model)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("cloudModel." + profile.model)
            }
        }
    }
}

@MainActor
private struct ProviderEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var catalog: ModelCatalog
    let provider: SavedProvider?
    let onSave: (UUID, Bool) -> Void
    @State private var name: String
    @State private var draft: RemoteProfile
    @State private var apiKey = ""
    @State private var removeKey = false
    @State private var status: String?
    @State private var modelVisible: Bool

    init(catalog: ModelCatalog, provider: SavedProvider?, onSave: @escaping (UUID, Bool) -> Void) {
        self.catalog = catalog
        self.provider = provider
        self.onSave = onSave
        _name = State(initialValue: provider?.name ?? "")
        _draft = State(initialValue: provider?.profile ?? CloudDiscovery.inferred(base: "", model: ""))
        _modelVisible = State(initialValue: provider?.profile.model.isEmpty == false)
    }

    private var base: String { draft.base.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var model: String { draft.model.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasKey: Bool {
        guard let provider, provider.profile.endpoint == draft.endpoint else { return false }
        return catalog.hasKey(for: provider.id)
    }
    private var isOpenAI: Bool { CloudDiscovery.isOpenAI(base) }
    private var key: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(provider == nil ? "Новый провайдер" : "Изменить провайдера").font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 6) {
                Text("Название")
                TextField("Например, домашний Mac", text: $name)
                    .accessibilityIdentifier("cloudProviderName")
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Базовый адрес API")
                    Spacer()
                    Button("Подставить OpenAI") {
                        draft = CloudDiscovery.inferred(base: RemoteProfile().base, model: "")
                        apiKey = ""
                        removeKey = false
                        status = nil
                        if name.isEmpty { name = "OpenAI" }
                    }.buttonStyle(AccentLinkStyle())
                }
                TextField("https://…/v1", text: baseInput)
                    .accessibilityIdentifier("cloudProviderBase")
                if base.hasPrefix("http://") {
                    Text("HTTP передаёт запросы и ключ без шифрования. Используйте доверенную сеть.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Ключ API")
                SecureField(hasKey ? "Ключ сохранён в Связке ключей" : (isOpenAI ? "Введите ключ" : "Если требуется"), text: $apiKey)
                    .disabled(removeKey).accessibilityIdentifier("cloudProviderKey")
                if hasKey { Toggle("Убрать сохранённый ключ", isOn: $removeKey).toggleStyle(.checkbox) }
            }
            DisclosureGroup("Модель вручную", isExpanded: $modelVisible) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Идентификатор модели", text: modelInput).accessibilityIdentifier("cloudProviderManualModel")
                    if !isOpenAI && !model.isEmpty {
                        Toggle("Зрение", isOn: $draft.vision)
                        Toggle("Вызовы инструментов", isOn: $draft.tools)
                        Picker("Рассуждения", selection: $draft.thinkingSupport) {
                            Text("Настраивает сервер").tag(ThinkingSupport.none)
                            Text("Переключатель").tag(ThinkingSupport.toggle)
                            Text("Всегда включены").tag(ThinkingSupport.always)
                            Text("Уровни усилия").tag(ThinkingSupport.effort)
                        }
                    }
                }
                .padding(.top, 6)
            }
            if let status { Text(status).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(model.isEmpty ? "Сохранить и получить модели" : "Сохранить", action: save)
                    .disabled(base.isEmpty || (isOpenAI && (removeKey || !hasKey && key.isEmpty)))
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier("saveCloudProvider")
            }
        }
        .textFieldStyle(.roundedBorder)
        .autocorrectionDisabled().multilineTextAlignment(.leading)
        .padding(23).frame(width: 472)
    }

    private var baseInput: Binding<String> {
        Binding(get: { draft.base }, set: { value in
            if value.trimmingCharacters(in: .whitespacesAndNewlines) != base {
                apiKey = ""
                removeKey = false
                draft.model = ""
                status = nil
            }
            draft.base = value
            resetCapabilities()
        })
    }

    private var modelInput: Binding<String> {
        Binding(get: { draft.model }, set: { value in
            draft.model = value
            resetCapabilities()
        })
    }

    private func inferredProfile() -> RemoteProfile {
        if let saved = provider?.profile, saved.base == base && saved.model == model { return saved }
        return provider?.models.first { $0.base == base && $0.model == model }
            ?? CloudDiscovery.inferred(base: base, model: model)
    }

    private func resetCapabilities() {
        let inferred = inferredProfile()
        draft.vision = inferred.vision
        draft.tools = inferred.tools
        draft.thinkingSupport = inferred.thinkingSupport
    }

    private func save() {
        var profile = inferredProfile()
        if !isOpenAI {
            profile.vision = draft.vision
            profile.tools = draft.tools
            if draft.thinkingSupport != profile.thinkingSupport {
                profile.thinkingSupport = draft.thinkingSupport
                profile.reasoning = .automatic
                profile.supportedEfforts = nil
            }
        }
        let display = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let id = try catalog.saveProvider(profile, newKey: removeKey ? "" : (key.isEmpty ? nil : key),
                                              name: display.isEmpty ? SavedProviderState.defaultName(for: profile) : display,
                                              editing: provider?.id)
            onSave(id, model.isEmpty)
            dismiss()
        } catch { status = error.localizedDescription }
    }
}
