import SwiftUI

@MainActor
struct DesktopCloudModelsSection: View {
    @ObservedObject var catalog: ModelCatalog
    @State private var expanded = false
    @State private var draft = RemoteProfile()
    @State private var apiKey = ""
    @State private var removeKey = false
    @State private var cloudSelection = ""
    @State private var refreshing = false
    @State private var status: String?

    private var base: String { draft.base.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var model: String { draft.model.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var savedKey: Bool { base == catalog.remoteProfile.base && catalog.hasProviderKey }
    private var canRefresh: Bool {
        catalog.providerConfigured && base == catalog.remoteProfile.base && apiKey.isEmpty && !removeKey
            && (!CloudDiscovery.isOpenAI(base) || catalog.hasProviderKey)
    }

    var body: some View {
        Section("Облачные модели") {
            DisclosureGroup(isExpanded: $expanded) {
                connectionFields
                serverModels
                if let status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("OpenAI-совместимый API")
                    if catalog.isRemote {
                        Text(catalog.remoteProfile.displayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear { syncDraft() }
    }

    private var connectionFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Адрес API").font(.caption).foregroundStyle(.secondary)
                TextField("Адрес API", text: baseInput, prompt: Text("https://server.example/v1"))
                    .labelsHidden()
                    .autocorrectionDisabled()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("API-ключ").font(.caption).foregroundStyle(.secondary)
                SecureField("API-ключ", text: $apiKey,
                            prompt: Text(savedKey && !removeKey ? "Ключ сохранён" : "Введите ключ при необходимости"))
                    .labelsHidden()
                    .disabled(removeKey)
            }
            if savedKey && apiKey.isEmpty { Toggle("Убрать сохранённый ключ", isOn: $removeKey) }

            VStack(alignment: .leading, spacing: 4) {
                Text("Идентификатор модели").font(.caption).foregroundStyle(.secondary)
                TextField("Идентификатор модели", text: modelInput, prompt: Text("Если модели нет в списке"))
                    .labelsHidden()
                    .autocorrectionDisabled()
            }
            if !CloudDiscovery.isOpenAI(base) && !model.isEmpty {
                DisclosureGroup("Возможности модели") {
                    Toggle("Изображения", isOn: $draft.vision)
                    Toggle("Вызовы инструментов", isOn: $draft.tools)
                    Picker("Рассуждения", selection: $draft.thinkingSupport) {
                        Text("Настраивает сервер").tag(ThinkingSupport.none)
                        Text("Переключатель").tag(ThinkingSupport.toggle)
                        Text("Всегда включены").tag(ThinkingSupport.always)
                        Text("Уровни усилия").tag(ThinkingSupport.effort)
                    }
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack { saveButton; chooseManualButton }
                VStack(alignment: .leading, spacing: 6) { saveButton; chooseManualButton }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private var saveButton: some View {
        Button("Сохранить настройки") { save() }.disabled(base.isEmpty || refreshing)
            .accessibilityIdentifier("saveCloudProvider")
    }

    private var chooseManualButton: some View {
        Button("Выбрать модель") {
            do {
                guard let profile = save() else { return }
                try catalog.selectRemote(profile)
                status = "\(profile.displayName) выбрана."
            } catch { status = error.localizedDescription }
        }
        .disabled(base.isEmpty || model.isEmpty || refreshing)
    }

    @ViewBuilder private var serverModels: some View {
        Divider()
        HStack {
            Button("Получить список моделей") { refresh() }.disabled(!canRefresh || refreshing)
            if refreshing { ProgressView().controlSize(.small) }
        }
        .controlSize(.small)
        if canRefresh && !catalog.cloudModels.isEmpty {
            Picker("Модель на сервере", selection: $cloudSelection) {
                Text("Выберите модель").tag("")
                ForEach(catalog.cloudModels, id: \.model) { profile in Text(profile.displayName).tag(profile.model) }
            }
            Button("Использовать эту модель") {
                guard let profile = catalog.cloudModels.first(where: { $0.model == cloudSelection }) else { return }
                do {
                    try catalog.selectRemote(profile)
                    syncDraft()
                    status = "\(profile.displayName) выбрана."
                } catch { status = error.localizedDescription }
            }
            .disabled(cloudSelection.isEmpty || refreshing)
            .controlSize(.small)
        }
    }

    private var baseInput: Binding<String> {
        Binding(get: { draft.base }, set: { value in
            let previous = base
            draft.base = value
            if previous != base {
                apiKey = ""
                removeKey = false
                cloudSelection = ""
                status = nil
                resetCapabilities()
            }
        })
    }

    private var modelInput: Binding<String> {
        Binding(get: { draft.model }, set: { value in
            let previous = model
            draft.model = value
            if previous != model { resetCapabilities() }
        })
    }

    private func inferredProfile() -> RemoteProfile {
        let saved = catalog.remoteProfile
        if saved.base == base && saved.model == model { return saved }
        return catalog.cloudModels.first { $0.base == base && $0.model == model }
            ?? CloudDiscovery.inferred(base: base, model: model)
    }

    private func resetCapabilities() {
        let inferred = inferredProfile()
        draft.vision = inferred.vision
        draft.tools = inferred.tools
        draft.thinkingSupport = inferred.thinkingSupport
    }

    private func syncDraft() {
        draft = catalog.remoteProfile
        apiKey = ""
        removeKey = false
        cloudSelection = catalog.cloudModels.contains { $0.model == draft.model } ? draft.model : ""
    }

    @discardableResult private func save() -> RemoteProfile? {
        var profile = inferredProfile()
        if !CloudDiscovery.isOpenAI(base) {
            profile.vision = draft.vision
            profile.tools = draft.tools
            if draft.thinkingSupport != profile.thinkingSupport {
                profile.thinkingSupport = draft.thinkingSupport
                profile.reasoning = .automatic
                profile.supportedEfforts = nil
            }
        }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try catalog.saveProvider(profile, newKey: removeKey ? "" : (key.isEmpty ? nil : key))
            syncDraft()
            status = "Настройки сохранены."
            return profile
        } catch {
            status = error.localizedDescription
            return nil
        }
    }

    private func refresh() {
        guard canRefresh, !refreshing else { return }
        refreshing = true
        status = nil
        Task {
            defer { refreshing = false }
            do {
                try await catalog.refreshCloudModels()
                if catalog.cloudModels.isEmpty { status = "Сервер не вернул модели для чата." }
            } catch is CancellationError {
            } catch {
                status = error.localizedDescription
            }
        }
    }
}
