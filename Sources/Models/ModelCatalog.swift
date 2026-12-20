import Foundation
import Combine

struct ProviderCredential {
    var read: () -> String?
    var write: (String?) throws -> Void

    static let keychain = Self(read: { ToolSecrets.get("chatProvider") },
                               write: { try ToolSecrets.set($0, account: "chatProvider") })
}

@MainActor
final class ModelCatalog: ObservableObject {
    @Published private(set) var installed: [ModelFile] = []
    @Published private(set) var downloading: ModelFile?
    @Published private(set) var paused: [PausedModelDownload] = []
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
    @Published private(set) var remoteProfile: RemoteProfile
    @Published private(set) var cloudModels: [RemoteProfile] = []
    @Published private(set) var providerRevision = 0
    private let credential: ProviderCredential
    private var cloudRefresh: UUID?
    @Published private(set) var hasProviderKey: Bool
    @Published private(set) var providerConfigured: Bool
    @Published var selection: String {
        didSet {
            defaults.set(selection, forKey: "selectedModel")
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
    var current: ModelFile? {
        guard var model = installed.first(where: { $0.id == selection }), canUse(model) else { return nil }
        if let inspection = profiles[model.id] { model.family = inspection.family }
        return model
    }
    var capabilities: ModelCapabilities {
        current.flatMap(installedCapabilities) ?? ModelCapabilities()
    }
    var isRemote: Bool {
        selection == Self.remote && providerConfigured && remoteProfile.endpoint != nil
            && CloudDiscovery.isChatModel(base: remoteProfile.base, model: remoteProfile.model)
            && (!CloudDiscovery.isOpenAI(remoteProfile.base) || hasProviderKey)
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
        let provider = RemoteProfile.load(defaults: defaults)
        let configured = defaults.data(forKey: "remoteProfile").flatMap {
            try? JSONDecoder().decode(RemoteProfile.self, from: $0)
        }?.endpoint != nil
        remoteProfile = provider
        providerConfigured = configured
        hasProviderKey = configured && credential.read() != nil
        selection = defaults.string(forKey: "selectedModel") ?? ""
        if configured, let data = defaults.data(forKey: "cloudModels"),
           let models = try? JSONDecoder().decode([RemoteProfile].self, from: data) {
            cloudModels = models.filter {
                $0.base == provider.base && CloudDiscovery.isChatModel(base: $0.base, model: $0.model)
            }
        }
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

    func selectRemote(_ profile: RemoteProfile) throws {
        guard providerConfigured, !profile.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              profile.endpoint != nil, profile.base == remoteProfile.base else {
            throw SuperGemError("Этот список устарел. Обновите модели сервера.")
        }
        guard profile.model.rangeOfCharacter(from: .controlCharacters) == nil,
              CloudDiscovery.isChatModel(base: profile.base, model: profile.model) else {
            throw SuperGemError("Эта модель не поддерживает чат.")
        }
        if CloudDiscovery.isOpenAI(profile.base), !hasProviderKey {
            throw SuperGemError("В настройках сервера укажите API-ключ OpenAI.")
        }
        // Selection only updates defaults. Tapping a row must never rewrite the API key.
        defaults.set(try JSONEncoder().encode(profile), forKey: "remoteProfile")
        remoteProfile = profile
        selection = Self.remote
    }

    func saveProvider(_ profile: RemoteProfile, newKey: String?) throws {
        guard let endpoint = profile.endpoint else {
            throw SuperGemError("Укажите полный HTTPS-адрес API или адрес сервера в локальной сети.")
        }
        guard profile.model.rangeOfCharacter(from: .controlCharacters) == nil,
              profile.model.isEmpty || CloudDiscovery.isChatModel(base: profile.base, model: profile.model) else {
            throw SuperGemError("Для переписки нужна чат-модель.")
        }
        let changed = endpoint != remoteProfile.endpoint
        let encoded = try JSONEncoder().encode(profile)
        if let newKey {
            let value = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw SuperGemError("Проверьте формат ключа API.")
            }
            try credential.write(value.isEmpty ? nil : value)
        } else if changed {
            try credential.write(nil)
        }
        if profile.base != remoteProfile.base || newKey != nil {
            cloudModels = []
            defaults.removeObject(forKey: "cloudModels")
        }
        cloudRefresh = nil
        defaults.set(encoded, forKey: "remoteProfile")
        let previousModel = remoteProfile.model
        remoteProfile = profile
        providerConfigured = true
        hasProviderKey = credential.read() != nil
        if selection == Self.remote && (!isRemote || changed || previousModel != profile.model) {
            selection = installed.first(where: canUse)?.id ?? ""
        }
        providerRevision += 1
    }

    func refreshCloudModels(configuration: URLSessionConfiguration = .ephemeral) async throws {
        guard providerConfigured else { throw SuperGemError("Сначала сохраните настройки сервера.") }
        let token = UUID()
        cloudRefresh = token
        let base = remoteProfile.base
        let key = credential.read()
        if CloudDiscovery.isOpenAI(base), key == nil {
            throw SuperGemError("Укажите ключ OpenAI в настройках сервера.")
        }
        let profiles = try await CloudDiscovery.list(base: base, key: key, configuration: configuration)
        try Task.checkCancellation()
        guard cloudRefresh == token else { throw CancellationError() }
        defaults.set(try JSONEncoder().encode(profiles), forKey: "cloudModels")
        cloudModels = profiles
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

    private func deleteManaged(_ asset: ModelAsset) throws {
        let url = asset.localURL(in: directory)
        if references.contains(where: { $0.localURL == url || $0.referencedProjector?.url == url }) { return }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return }
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw SuperGemError("Путь к файлу модели уже занят.")
        }
        try FileManager.default.removeItem(at: url)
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
