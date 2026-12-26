import Foundation
import Combine

struct ProviderCredential {
    static let legacyAccount = "chatProvider"
    var read: (String) -> String?
    var write: (String?, String) throws -> Void

    static let keychain = Self(read: ToolSecrets.get, write: ToolSecrets.set)
}

struct SavedProvider: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var profile: RemoteProfile
    var models: [RemoteProfile]
    fileprivate var credentialID: UUID
    fileprivate var legacyKeyPending = false
    // A manually entered model must still work when the server does not list it.
    fileprivate var selectedFromCatalog: Bool?
    var hasCatalogSelection: Bool {
        !profile.model.isEmpty && (selectedFromCatalog ?? models.contains(profile))
    }

    fileprivate var account: String {
        "chatProvider." + id.uuidString + "." + credentialID.uuidString
    }

    fileprivate func key(using credential: ProviderCredential) -> String? {
        credential.read(account) ?? (legacyKeyPending ? credential.read(ProviderCredential.legacyAccount) : nil)
    }

    fileprivate func tag(_ value: RemoteProfile, session: UUID? = nil) -> RemoteProfile {
        var value = value
        value.providerID = id
        value.providerSession = session
        value.usesLegacyGenerationSettings = profile.usesLegacyGenerationSettings
        return value
    }
}

struct SavedProviderState: Codable {
    private static let storageKey = "savedCloudProviders"
    var providers: [SavedProvider] = []
    var activeID: UUID?
    var session = UUID()

    var active: SavedProvider? {
        providers.first { $0.id == activeID }
    }

    var activeProfile: RemoteProfile {
        guard let active else { return RemoteProfile() }
        return active.tag(active.profile, session: session)
    }

    static func open(defaults: UserDefaults, credential: ProviderCredential) -> Self {
        var store: Self
        if let data = defaults.data(forKey: storageKey) {
            store = (try? JSONDecoder().decode(Self.self, from: data)) ?? .init()
        } else {
            store = .init()
            guard let legacy = defaults.data(forKey: "remoteProfile"),
                  (try? JSONDecoder().decode(RemoteProfile.self, from: legacy)) != nil else { return store }
            var profile = RemoteProfile.load(defaults: defaults)
            guard let endpoint = profile.endpoint else { return store }
            profile.usesLegacyGenerationSettings = true
            let id = UUID()
            let models = defaults.data(forKey: "cloudModels")
                .flatMap { try? JSONDecoder().decode([RemoteProfile].self, from: $0) } ?? []
            var migrated = SavedProvider(id: id, name: Self.defaultName(for: profile),
                                         profile: profile, models: [], credentialID: UUID(),
                                         legacyKeyPending: true)
            migrated.models = models.filter {
                $0.endpoint == endpoint && CloudDiscovery.isChatModel(base: $0.base, model: $0.model)
            }.map { migrated.tag($0) }
            store.providers = [migrated]
            store.activeID = id
            guard (try? store.persist(in: defaults)) != nil else { return store }
            defaults.removeObject(forKey: "remoteProfile")
            defaults.removeObject(forKey: "cloudModels")
        }
        if let index = store.providers.firstIndex(where: \.legacyKeyPending),
           let old = credential.read(ProviderCredential.legacyAccount) {
            // Commit the new account before releasing the legacy key. A failed
            // Keychain migration can be retried on the next launch.
            let provider = store.providers[index]
            do {
                try credential.write(old, provider.account)
                try credential.write(nil, ProviderCredential.legacyAccount)
                store.providers[index].legacyKeyPending = false
                try store.persist(in: defaults)
            } catch {
                store.providers[index].legacyKeyPending = true
            }
        }
        return store
    }

    func persist(in defaults: UserDefaults) throws {
        let data = try JSONEncoder().encode(self)
        defaults.set(data, forKey: Self.storageKey)
    }

    static func defaultName(for profile: RemoteProfile) -> String {
        CloudDiscovery.isOpenAI(profile.base) ? "OpenAI" : profile.endpoint?.host ?? "Сервер"
    }

    static func key(for profile: RemoteProfile, defaults: UserDefaults = .standard,
                    credential: ProviderCredential = .keychain) throws -> String? {
        guard defaults.string(forKey: "selectedModel") == "external",
              let data = defaults.data(forKey: storageKey),
              let store = try? JSONDecoder().decode(Self.self, from: data),
              let provider = store.active, profile.providerID == provider.id,
              profile.providerSession == store.session, profile.base == provider.profile.base,
              profile.endpoint == provider.profile.endpoint, profile.model == provider.profile.model else {
            throw SuperGemError("Сервер изменился. Выберите модель заново.")
        }
        let key = provider.key(using: credential)
        if CloudDiscovery.isOpenAI(profile.base), key == nil {
            throw SuperGemError("Укажите ключ OpenAI в настройках сервера.")
        }
        return key
    }
}

@MainActor
final class ModelCatalog: ObservableObject {
    @Published private(set) var installed: [ModelFile] = []
    @Published private(set) var downloading: ModelFile?
    @Published private(set) var paused: [PausedModelDownload] = []
    @Published private var incompleteCleanup = false
    var hasModelDownloads: Bool {
        !downloaded.isEmpty || !paused.isEmpty || downloading != nil || incompleteCleanup
    }
    @Published private(set) var progress: Double = 0
    @Published private(set) var transferPart = ""
    @Published private(set) var isVerifying = false
    @Published private(set) var isCancelling = false
    @Published private(set) var isPausing = false
    @Published private var inspecting = Set<String>()
    var checkingModel: Bool { inspecting.contains(selection) }
    @Published private var profiles: [String: ModelMetadata.Inspection] = [:]
    @Published private(set) var inspectionErrors: [String: String] = [:]
    @Published private(set) var importingFilename: String?
    @Published var error: String?
    // @Published emits before assignment. Chat settings must follow the committed selection synchronously.
    let selectionChanged = PassthroughSubject<Void, Never>()
    @Published private var providerState: SavedProviderState {
        didSet { selectionChanged.send() }
    }
    var providers: [SavedProvider] { providerState.providers }
    var activeProviderID: UUID? { providerState.activeID }
    var remoteProfile: RemoteProfile { providerState.activeProfile }
    var cloudModels: [RemoteProfile] { providerState.active?.models ?? [] }
    var hasProviderKey: Bool { providerState.active?.key(using: credential) != nil }
    var providerConfigured: Bool { providerState.active != nil }
    @Published private(set) var providerRevision = 0
    private let credential: ProviderCredential
    private var cloudRefresh: [UUID: UUID] = [:]
    private var localSelectionAfterProviderChange: String {
        installed.first(where: canUse)?.id ?? ""
    }
    @Published var selection: String {
        didSet {
            defaults.set(selection, forKey: "selectedModel")
            selectionChanged.send()
        }
    }
    private var transfer: Task<Void, Never>?
    private var transferID: UUID?
    private var inspection: Task<Void, Never>?
    private let defaults: UserDefaults
    private let directory: URL
    private let staging: ModelDownloadStaging
    private var downloaded: [ModelFile] = []
    private var references: [ModelFile] = []
    static let remote = "external"
    var current: ModelFile? { usableModel(id: selection) }

    func usableModel(id: String) -> ModelFile? {
        guard var model = installed.first(where: { $0.id == id }), canUse(model) else { return nil }
        if let inspection = profiles[model.id] { model.family = inspection.family }
        return model
    }
    var capabilities: ModelCapabilities {
        current.flatMap(installedCapabilities) ?? ModelCapabilities()
    }
    var isRemote: Bool {
        selection == Self.remote && providerConfigured && remoteProfile.endpoint != nil
            && CloudDiscovery.isChatModel(base: remoteProfile.base, model: remoteProfile.model)
    }
    var selectionID: String {
        isRemote ? GenerationSettings.key(fileID: selection, remote: remoteProfile) : selection
    }
    var formattedProgress: String {
        progress.formatted(.percent.precision(.fractionLength(2)).locale(Locale(identifier: "ru_RU")))
    }

    init(defaults: UserDefaults = .standard, directory: URL = ModelFile.directory,
         credential: ProviderCredential = .keychain) {
        self.defaults = defaults
        self.directory = directory
        self.credential = credential
        staging = ModelDownloadStaging(modelDirectory: directory)
        providerState = SavedProviderState.open(defaults: defaults, credential: credential)
        selection = defaults.string(forKey: "selectedModel") ?? ""
        let index = defaults.data(forKey: "modelIndex").flatMap {
            try? JSONDecoder().decode([ModelFile].self, from: $0)
        } ?? []
        if ModelDownloadStaging.isDirectory(directory) {
            downloaded = (index + ModelFile.knownModels).filter {
                ModelDownloadStaging.valid($0) && $0.weight.isInstalled(in: directory)
            }.map { model in
                var model = model
                model.installedDirectory = directory
                return model
            }
            var seen = Set<String>()
            downloaded = downloaded.filter { seen.insert($0.id).inserted }
            paused = staging.restore()
        }
        let storedReferences = defaults.data(forKey: "referencedModelIndex").flatMap {
            try? JSONDecoder().decode([ModelFile].self, from: $0)
        } ?? []
        var seen = Set<String>()
        references = storedReferences.filter {
            $0.isReferenced && !$0.isLiteRT && $0.weight.hasValidSHA256 && seen.insert($0.id).inserted
        }.map { model in
            var model = model
            model.referencedWeight = model.referencedWeight?.restored()
            model.referencedProjector = model.referencedProjector?.restored()
            return model
        }
        updateInstalled()
        if !isRemote && !installed.contains(where: { $0.id == selection }) {
            selection = installed.first(where: \.isAvailable)?.id ?? ""
        }
        if references != storedReferences { saveReferences() }
        refreshCapabilities()
    }

    func installedCapabilities(_ model: ModelFile) -> ModelCapabilities? {
        guard var result = profiles[model.id]?.capabilities else { return nil }
        if result.vision && model.projectorURL == nil { result.vision = false }
        return result
    }
    func installedWeightURL(_ model: ModelFile) -> URL { model.localURL }
    func canUse(_ model: ModelFile) -> Bool { model.isAvailable && inspectionErrors[model.id] == nil }

    var recommendations: [ModelFile] {
        ModelFile.featured.filter { $0.projector != nil } + ModelFile.gigaChatLightning
    }

    func missingProjector(for model: ModelFile) -> ModelFile? {
        guard let installed = downloaded.first(where: { $0.id == model.id }),
              downloading?.id != model.id, !paused.contains(where: { $0.id == model.id }) else { return nil }
        let bundle = installed.projector == nil ? model : installed
        return bundle.projector != nil && bundle.projectorURL(in: directory) == nil ? bundle : nil
    }

    func selectLocal(_ model: ModelFile) {
        guard let stored = installed.first(where: { $0.id == model.id }), canUse(stored) else { return }
        selection = stored.id
    }

    func hasKey(for providerID: UUID) -> Bool {
        providers.first { $0.id == providerID }?.key(using: credential) != nil
    }

    func selectRemote(_ profile: RemoteProfile) throws {
        guard let id = activeProviderID else { throw Self.staleProvider }
        try selectRemote(profile, providerID: id, requireSavedModel: false)
    }

    func selectRemote(_ profile: RemoteProfile, providerID: UUID) throws {
        try selectRemote(profile, providerID: providerID, requireSavedModel: true)
    }

    private func selectRemote(_ profile: RemoteProfile, providerID: UUID, requireSavedModel: Bool) throws {
        guard let index = providers.firstIndex(where: { $0.id == providerID }) else { throw Self.staleProvider }
        let provider = providers[index]
        guard !profile.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              profile.endpoint != nil, profile.base == provider.profile.base,
              profile.providerID == nil || profile.providerID == providerID else { throw Self.staleProvider }
        guard profile.model.rangeOfCharacter(from: .controlCharacters) == nil,
              CloudDiscovery.isChatModel(base: profile.base, model: profile.model) else {
            throw SuperGemError("Эта модель не поддерживает чат.")
        }
        if CloudDiscovery.isOpenAI(profile.base), provider.key(using: credential) == nil {
            throw SuperGemError("В настройках сервера укажите API-ключ OpenAI.")
        }
        var model = profile
        if requireSavedModel {
            let saved = provider.profile.model == profile.model ? provider.profile
                : provider.models.first(where: { $0.model == profile.model })
            guard let saved else { throw Self.staleProvider }
            model = saved
        }
        var next = providerState
        let changedProvider = next.activeID != providerID
        let changedModel = next.active?.profile.model != model.model
        if changedProvider || changedModel { next.session = UUID() }
        next.activeID = providerID
        model.providerID = providerID
        model.providerSession = nil
        model.usesLegacyGenerationSettings = provider.profile.usesLegacyGenerationSettings
        next.providers[index].profile = model
        next.providers[index].selectedFromCatalog = requireSavedModel &&
            (provider.profile.model != model.model || provider.hasCatalogSelection)
        try publish(next)
        if changedProvider {
            cloudRefresh = [:]
            providerRevision += 1
        }
        selection = Self.remote
    }

    func saveProvider(_ profile: RemoteProfile, newKey: String?) throws {
        try saveProvider(profile, newKey: newKey,
                         name: providerState.active?.name ?? SavedProviderState.defaultName(for: profile),
                         editing: activeProviderID)
    }

    @discardableResult
    func saveProvider(_ profile: RemoteProfile, newKey: String?, name: String, editing id: UUID?) throws -> UUID {
        guard let endpoint = profile.endpoint else {
            throw SuperGemError("Укажите полный HTTPS-адрес API или адрес сервера в локальной сети.")
        }
        guard profile.model.rangeOfCharacter(from: .controlCharacters) == nil,
              profile.model.isEmpty || CloudDiscovery.isChatModel(base: profile.base, model: profile.model) else {
            throw SuperGemError("Для переписки нужна чат-модель.")
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SuperGemError("Введите название сервера.")
        }
        let value = newKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value?.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SuperGemError("Проверьте формат ключа API.")
        }
        let index = id.flatMap { id in providers.firstIndex { $0.id == id } }
        if id != nil && index == nil { throw Self.staleProvider }
        let previous = index.map { providers[$0] }
        let changedEndpoint = previous?.profile.endpoint != endpoint
        let changedBase = previous?.profile.base != profile.base
        let replaceKey = value != nil || changedEndpoint
        let invalidatesModels = changedBase || replaceKey

        var saved = SavedProvider(id: previous?.id ?? UUID(), name: name, profile: profile,
                                  models: invalidatesModels ? [] : previous?.models ?? [],
                                  credentialID: replaceKey ? UUID() : previous?.credentialID ?? UUID(),
                                  legacyKeyPending: !replaceKey && previous?.legacyKeyPending == true)
        saved.profile.providerID = saved.id
        saved.profile.providerSession = nil
        saved.profile.usesLegacyGenerationSettings = previous?.profile.usesLegacyGenerationSettings
        saved.selectedFromCatalog = previous?.hasCatalogSelection == true && previous?.profile == saved.profile

        var next = providerState
        if let index { next.providers[index] = saved }
        else { next.providers.append(saved) }
        if next.activeID == nil { next.activeID = saved.id }
        let changedActive = next.activeID == saved.id && (previous == nil || changedEndpoint || changedBase
            || replaceKey || previous?.profile.model != profile.model)
        if changedActive { next.session = UUID() }

        if let value, !value.isEmpty { try credential.write(value, saved.account) }
        do {
            if let previous, replaceKey { try deleteKey(previous) }
            if changedActive && selection == Self.remote { selection = localSelectionAfterProviderChange }
            try publish(next)
        } catch {
            if let value, !value.isEmpty { try? credential.write(nil, saved.account) }
            throw error
        }
        if invalidatesModels { cloudRefresh.removeValue(forKey: saved.id) }
        if changedActive { providerRevision += 1 }
        return saved.id
    }

    func activateProvider(_ id: UUID) throws {
        guard providers.contains(where: { $0.id == id }) else { throw Self.staleProvider }
        guard activeProviderID != id else { return }
        var next = providerState
        next.activeID = id
        next.session = UUID()
        if selection == Self.remote { selection = localSelectionAfterProviderChange }
        try publish(next)
        cloudRefresh = [:]
        providerRevision += 1
    }

    func removeProvider(_ id: UUID) throws {
        guard let provider = providers.first(where: { $0.id == id }) else { throw Self.staleProvider }
        var next = providerState
        next.providers.removeAll { $0.id == id }
        let wasActive = next.activeID == id
        if wasActive {
            next.activeID = next.providers.first?.id
            next.session = UUID()
        }
        try deleteKey(provider)
        if wasActive && selection == Self.remote { selection = localSelectionAfterProviderChange }
        try publish(next)
        cloudRefresh.removeValue(forKey: id)
        if wasActive { providerRevision += 1 }
    }

    func refreshCloudModels(configuration: URLSessionConfiguration = .ephemeral) async throws {
        guard let id = activeProviderID else { throw SuperGemError("Сначала сохраните настройки сервера.") }
        try await refreshCloudModels(for: id, configuration: configuration)
    }

    func refreshCloudModels(for id: UUID, configuration: URLSessionConfiguration = .ephemeral) async throws {
        guard let provider = providers.first(where: { $0.id == id }) else { throw Self.staleProvider }
        let token = UUID()
        let key = provider.key(using: credential)
        if CloudDiscovery.isOpenAI(provider.profile.base), key == nil {
            throw SuperGemError("Укажите ключ OpenAI в настройках сервера.")
        }
        cloudRefresh[id] = token
        defer { if cloudRefresh[id] == token { cloudRefresh.removeValue(forKey: id) } }
        let models = try await CloudDiscovery.list(base: provider.profile.base, key: key, configuration: configuration)
        try Task.checkCancellation()
        guard cloudRefresh[id] == token, let index = providers.firstIndex(where: { $0.id == id }) else {
            throw CancellationError()
        }
        var next = providerState
        // Selection may have changed while the server was answering. Resolve
        // against the current profile, keeping manual IDs and overrides intact.
        let current = next.providers[index]
        let refreshed = models.map { current.tag($0) }
        next.providers[index].models = refreshed
        var lostActiveModel = false
        if current.hasCatalogSelection {
            if let updated = refreshed.first(where: { $0.model == current.profile.model }) {
                next.providers[index].profile = updated
            } else {
                let empty = CloudDiscovery.inferred(base: current.profile.base, model: "")
                next.providers[index].profile = current.tag(empty)
                next.providers[index].selectedFromCatalog = false
                if next.activeID == id {
                    next.session = UUID()
                    lostActiveModel = true
                }
            }
        }
        try publish(next)
        if lostActiveModel {
            if selection == Self.remote { selection = "" }
            providerRevision += 1
        }
    }

    private static var staleProvider: SuperGemError {
        SuperGemError("Этот список устарел. Обновите модели сервера.")
    }

    private func deleteKey(_ provider: SavedProvider) throws {
        try credential.write(nil, provider.account)
        if provider.legacyKeyPending { try credential.write(nil, ProviderCredential.legacyAccount) }
    }

    private func publish(_ next: SavedProviderState) throws {
        try next.persist(in: defaults)
        providerState = next
    }

    private func refreshCapabilities(invalidating id: String? = nil, with value: ModelMetadata.Inspection? = nil) {
        inspection?.cancel()
        let currentID = selection
        let available = installed.filter(\.isAvailable)
        let ids = Set(available.map(\.id))
        profiles = profiles.filter { ids.contains($0.key) }
        inspectionErrors = inspectionErrors.filter { ids.contains($0.key) }
        if let id {
            profiles[id] = value
            inspectionErrors[id] = nil
        }
        let queue = available.filter { profiles[$0.id] == nil && inspectionErrors[$0.id] == nil }.sorted {
            $0.id == currentID && $1.id != currentID
        }
        inspecting = Set(queue.map(\.id))
        inspection = Task { [weak self] in
            for model in queue {
                guard !Task.isCancelled else { return }
                let reader = Task.detached(priority: .userInitiated) {
                    try ModelMetadata.inspect(weight: model.localURL, projector: model.projectorURL)
                }
                let result = await withTaskCancellationHandler { await reader.result } onCancel: { reader.cancel() }
                guard let self, !Task.isCancelled else { return }
                switch result {
                case .success(let value):
                    self.profiles[model.id] = value
                case .failure(let error):
                    self.inspectionErrors[model.id] = error.localizedDescription
                }
                self.inspecting.remove(model.id)
            }
        }
    }

    func importModel(_ url: URL, projector: URL? = nil) async throws {
        guard importingFilename == nil else { throw SuperGemError("Дождитесь проверки открытого файла GGUF.") }
        importingFilename = url.lastPathComponent
        defer { importingFilename = nil }
        let previous = references
        let job = Task.detached(priority: .userInitiated) {
            let weight = try ReferencedGGUF(url)
            let existing = previous.first { $0.referencedWeight?.identity == weight.identity }
            let projection = try projector.map(ReferencedGGUF.init) ?? existing?.referencedProjector
            let inspection = try ModelMetadata.inspect(weight: weight.url, projector: projection?.isAvailable == true ? projection?.url : nil)
            if projector != nil && !inspection.capabilities.vision { throw Self.incompatibleProjector }
            let sha256 = try existing?.sha256 ?? weight.checksum()
            let known = ModelFile.knownModels.first { $0.id == sha256 }
            let title = known?.displayName ?? weight.url.deletingPathExtension().lastPathComponent
            let model = ModelFile(title: title, repo: "", file: weight.url.lastPathComponent,
                                  size: weight.identity.size, sha256: sha256, family: inspection.family,
                                  projector: try Self.projectorAsset(projection, previous: existing),
                                  referencedWeight: weight, referencedProjector: projection)
            return (model, inspection)
        }
        let (model, inspection) = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard model.isAvailable else { throw SuperGemError("Файл изменился во время проверки.") }
        references.removeAll { $0.id == model.id || $0.localURL == model.localURL }
        references.append(model)
        saveReferences()
        updateInstalled()
        refreshCapabilities(invalidating: model.id, with: inspection)
        selection = model.id
    }

    func setProjector(_ url: URL?, for model: ModelFile) async throws {
        guard importingFilename == nil, var model = references.first(where: { $0.id == model.id }), model.isAvailable else {
            throw SuperGemError("Сначала откройте файл модели GGUF.")
        }
        importingFilename = url?.lastPathComponent ?? model.file
        defer { importingFilename = nil }
        let weightURL = model.localURL
        let job = Task.detached(priority: .userInitiated) { [model] in
            let reference = try url.map(ReferencedGGUF.init)
            let inspection = try ModelMetadata.inspect(weight: weightURL, projector: reference?.url)
            if reference != nil && !inspection.capabilities.vision { throw Self.incompatibleProjector }
            let asset = try Self.projectorAsset(reference, previous: model)
            return (reference, asset, inspection)
        }
        let (reference, asset, inspection) = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard model.isAvailable, reference?.isAvailable != false,
              let index = references.firstIndex(where: { $0.id == model.id }) else {
            throw SuperGemError("Файлы модели изменились во время проверки.")
        }
        model.referencedProjector = reference
        model.projector = asset
        references[index] = model
        saveReferences()
        updateInstalled()
        refreshCapabilities(invalidating: model.id, with: inspection)
    }

    nonisolated private static var incompatibleProjector: SuperGemError {
        SuperGemError("Модуль зрения GGUF не подходит к этой модели.")
    }

    nonisolated private static func projectorAsset(_ reference: ReferencedGGUF?, previous: ModelFile?) throws -> ModelProjector? {
        guard let reference else { return nil }
        if previous?.referencedProjector?.identity == reference.identity { return previous?.projector }
        return ModelProjector(file: reference.url.lastPathComponent, size: reference.identity.size,
                              sha256: try reference.checksum())
    }

    func download(_ choice: ModelFile) {
        guard transfer == nil else { return }
        guard ModelDownloadStaging.valid(choice) else {
            error = "Неверные данные загрузки модели."
            return
        }
        let incumbent = downloaded.first { $0.id == choice.id }
        let bundle = incumbent?.projector == nil && choice.projector != nil ? choice : incumbent ?? choice
        let model = paused.first(where: { $0.id == choice.id })?.model
            ?? ModelFile.knownModels.first { $0.id == choice.id }
            ?? bundle
        let missing = model.assets.filter { !$0.isInstalled(in: directory) }
        guard !missing.isEmpty else {
            if incumbent != model { finishInstallation(model) }
            updatePaused(model)
            return
        }
        let id = UUID()
        transferID = id
        downloading = model
        progress = 0
        error = nil
        transfer = Task { [self] in
            var verified: [(ModelAsset, URL)] = []
            var committing = false
            defer {
                if isCancelling {
                    do { try staging.discard(model) }
                    catch { self.error = error.localizedDescription }
                }
                updatePaused(model)
                downloading = nil
                transfer = nil
                transferID = nil
                isVerifying = false
                isCancelling = false
                isPausing = false
                transferPart = ""
            }
            do {
                try Task.checkCancellation()
                try staging.prepare(model)
                let size = missing.reduce(Int64.zero) { $0 + $1.size }
                let offsets = missing.map { staging.savedBytes(for: $0, in: model) }
                let saved = offsets.reduce(0, +)
                try Self.prepareStorage(in: directory, expectedBytes: size - saved)
                var completed: Int64 = 0
                for (index, asset) in missing.enumerated() {
                    try Task.checkCancellation()
                    isVerifying = false
                    transferPart = asset.sha256 == model.weight.sha256 ? "Модель" : "Модуль зрения"
                    let earlier = completed
                    let laterSaved = offsets.dropFirst(index + 1).reduce(0, +)
                    let alreadySaved = earlier + laterSaved
                    let part = transferPart
                    let partial = staging.partialURL(for: model, sha256: asset.sha256)
                    progress = Double(alreadySaved + offsets[index]) / Double(size)
                    try await AssetTransfer.fetch(from: asset.downloadURL, size: asset.size, to: partial,
                                                  offset: offsets[index]) { [weak self] bytes in
                        let fraction = Double(alreadySaved + bytes) / Double(size)
                        Task { @MainActor in
                            guard let self, self.transferID == id, self.transferPart == part, !self.isVerifying else { return }
                            self.progress = fraction
                        }
                    }
                    completed += asset.size
                    progress = Double(completed + laterSaved) / Double(size)
                    isVerifying = true
                    do {
                        try await Self.check(partial, asset: asset)
                    } catch let invalid as ModelIntegrityError {
                        try FileManager.default.removeItem(at: partial)
                        throw invalid
                    }
                    verified.append((asset, partial))
                }
                try Task.checkCancellation()
                // Recover a published weight if the app stops between the file moves.
                save(pending: model)
                committing = true
                try Self.commit(verified, in: directory)
                finishInstallation(model)
                try staging.discard(model)
            } catch {
                if committing {
                    if model.weight.isInstalled(in: directory) { finishInstallation(model) }
                    else { save() }
                }
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func pause() {
        guard let transfer, !isCancelling, !isPausing else { return }
        isPausing = true
        transfer.cancel()
    }

    func cancel() {
        guard let transfer, let downloading, !isCancelling, !isPausing else { return }
        isCancelling = true
        transfer.cancel()
        // Unlink staging immediately so a relaunch during cancellation cannot restore the transfer.
        // An open file handle remains valid until the transfer closes it.
        try? staging.discard(downloading)
    }

    func deletePartial(_ model: ModelFile) {
        guard downloading?.id != model.id else { return }
        do {
            try staging.discard(model)
            updatePaused(model)
        } catch { self.error = error.localizedDescription }
    }

    private func updatePaused(_ model: ModelFile) {
        paused.removeAll { $0.id == model.id }
        if let item = staging.recover(model) { paused.append(item) }
        paused.sort { $0.model.title.localizedStandardCompare($1.model.title) == .orderedAscending }
    }

    func trashReference(_ model: ModelFile, moveToTrash: (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) {
        guard importingFilename == nil else {
            error = "Дождитесь проверки открытого файла GGUF."
            return
        }
        // The reference or the file itself may have changed while the dialog was open.
        guard let weight = model.referencedWeight,
              references.contains(where: { $0.id == model.id && $0.referencedWeight == weight }),
              weight.isAvailable else {
            error = "Файл модели изменился или недоступен. Проверьте его расположение."
            return
        }
        do {
            try moveToTrash(weight.url)
            // A user can also open a downloaded GGUF directly from the Models folder.
            if let index = downloaded.firstIndex(where: { $0.localURL == weight.url }) {
                downloaded.remove(at: index)
                save()
            }
            remove(model)
        } catch {
            self.error = "Не удалось переместить файл в Корзину. " + error.localizedDescription
        }
    }

    func remove(_ model: ModelFile) {
        if model.isReferenced {
            guard importingFilename == nil else { return }
            references.removeAll { $0.id == model.id }
            saveReferences()
        } else {
            // A transfer can share its projector with an installed model.
            guard downloading == nil, ModelDownloadStaging.isDirectory(directory),
                  let stored = downloaded.first(where: { $0.id == model.id }) else { return }
            do {
                try deleteManaged(stored.weight)
                downloaded.removeAll { $0.id == model.id }
                save()
                if let projection = stored.projection,
                   !downloaded.contains(where: { $0.projector?.sha256 == projection.sha256 }),
                   !paused.contains(where: { $0.model.projector?.sha256 == projection.sha256 }) {
                    try deleteManaged(projection)
                }
            } catch { self.error = error.localizedDescription }
        }
        updateInstalled()
        refreshCapabilities(invalidating: model.id)
        if selection == model.id && current == nil { selection = installed.first(where: canUse)?.id ?? "" }
    }

    func removeAllModels() {
        guard transfer == nil, importingFilename == nil else {
            error = "Дождитесь окончания загрузки или проверки файла GGUF."
            return
        }
        let index = defaults.data(forKey: "modelIndex").flatMap {
            try? JSONDecoder().decode([ModelFile].self, from: $0)
        } ?? []
        // A digest-shaped filename alone cannot identify a downloaded copy on macOS.
        let models = (downloaded + index + paused.map(\.model) + ModelFile.knownModels).filter(ModelDownloadStaging.valid)
        let externalFiles = references.flatMap { [$0.referencedWeight, $0.referencedProjector].compactMap { $0 } }
        let protected = Set(externalFiles.flatMap { [$0.url, $0.restored().url] }
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() })
        let assets = models.flatMap(\.assets)
        var failures: [String] = []
        var failedPaths = Set<String>()
        var seen = Set<String>()
        do {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw SuperGemError("Папка скачанных моделей недоступна.")
            }
            for asset in assets {
                let url = asset.localURL(in: directory)
                let path = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
                guard !protected.contains(path), seen.insert(url.path).inserted else { continue }
                do { try deleteManaged(asset) }
                catch {
                    failures.append(error.localizedDescription)
                    failedPaths.insert(url.path)
                }
            }
            failures.append(contentsOf: staging.discardAll())
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        } catch {
            // An inaccessible model folder may still contain all its downloads.
            self.error = error.localizedDescription
            return
        }

        downloaded = downloaded.filter { failedPaths.contains($0.weight.localURL(in: directory).path) }
        var retained = downloaded
        var retainedIDs = Set(retained.map(\.id))
        for model in models where model.assets.contains(where: { failedPaths.contains($0.localURL(in: directory).path) })
            && retainedIDs.insert(model.id).inserted {
            retained.append(model)
        }
        defaults.set(try? JSONEncoder().encode(retained), forKey: "modelIndex")
        paused = staging.restore()
        updateInstalled()
        if selection != Self.remote && current == nil { selection = installed.first(where: canUse)?.id ?? "" }
        refreshCapabilities()
        incompleteCleanup = !failures.isEmpty
        error = failures.isEmpty ? nil : "Не удалось полностью очистить модели.\n" + failures.joined(separator: "\n")
    }

    private func deleteManaged(_ asset: ModelAsset) throws {
        let url = asset.localURL(in: directory)
        if references.contains(where: { $0.localURL == url || $0.referencedProjector?.url == url }) { return }
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw SuperGemError("Путь «\(url.lastPathComponent)» занят.")
            }
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
        }
    }

    private func finishInstallation(_ model: ModelFile) {
        var stored = model
        stored.installedDirectory = directory
        if let index = downloaded.firstIndex(where: { $0.id == model.id }) { downloaded[index] = stored }
        else { downloaded.append(stored) }
        save()
        updateInstalled()
        if selection.isEmpty { selection = model.id }
        refreshCapabilities(invalidating: model.id)
    }

    private func updateInstalled() {
        let downloadedIDs = Set(downloaded.map(\.id))
        let visibleReferences = references.filter { !downloadedIDs.contains($0.id) || $0.isAvailable }
        let referencedIDs = Set(visibleReferences.map(\.id))
        installed = (visibleReferences + downloaded.filter { !referencedIDs.contains($0.id) }).sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private func save(pending: ModelFile? = nil) {
        var items = downloaded.filter { $0.id != pending?.id }
        if let pending { items.append(pending) }
        defaults.set(try? JSONEncoder().encode(items), forKey: "modelIndex")
    }

    private func saveReferences() {
        defaults.set(try? JSONEncoder().encode(references), forKey: "referencedModelIndex")
    }

    nonisolated private static func prepareStorage(in directory: URL, expectedBytes: Int64) throws {
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        if expectedBytes > 0,
           let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           available < expectedBytes + 100_000_000 { throw SuperGemError("Недостаточно места для загрузки модели.") }
    }

    nonisolated private static func check(_ url: URL, asset: ModelAsset) async throws {
        let job = Task.detached(priority: .utility) { try asset.verify(at: url) }
        try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }

    nonisolated private static func commit(_ staging: [(ModelAsset, URL)], in directory: URL) throws {
        for (asset, temp) in staging where !asset.isInstalled(in: directory) {
            let destination = asset.localURL(in: directory)
            if let values = try? destination.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw SuperGemError("Путь к файлу модели уже занят.")
                }
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: destination)
            }
        }
    }

    nonisolated static func verify(_ url: URL, model: ModelFile) throws {
        try model.weight.verify(at: url)
    }
}
