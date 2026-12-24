import Combine
import Foundation
import Network
import Security

struct ServerCredential {
    static let account = "supergem.local-api"
    var read: () throws -> String?
    var write: (String) throws -> Void
    static let keychain = Self(read: { try ToolSecrets.read(account) }, write: { try ToolSecrets.set($0, account: account) })

    func newKey() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw SuperGemError("Не удалось создать ключ подключения.")
        }
        let key = bytes.map { String(format: "%02x", $0) }.joined()
        try write(key)
        return key
    }
}

@MainActor
final class LocalModelServer: ObservableObject {
    enum Phase: Equatable {
        case off, waiting, starting, running(String), error(String)
    }

    private enum Keys {
        static let auto = "localServer.autostart"
        static let model = "localServer.model"
        static let port = "localServer.port"
        static let interface = "localServer.interface"
    }

    @Published private(set) var phase: Phase = .off
    @Published private(set) var addresses: [LocalAddress]
    @Published var automatic: Bool {
        didSet {
            if automatic {
                // Remember the displayed defaults even if the user never opened either picker.
                defaults.set(modelID, forKey: Keys.model)
                defaults.set(interface, forKey: Keys.interface)
            }
            defaults.set(automatic, forKey: Keys.auto)
        }
    }
    @Published var modelID: String { didSet { defaults.set(modelID, forKey: Keys.model) } }
    @Published var interface: String { didSet { defaults.set(interface, forKey: Keys.interface) } }
    @Published var portText: String { didSet { defaults.set(portText, forKey: Keys.port) } }

    let models: ModelCatalog
    private let workspace: DesktopWorkspace
    private let defaults: UserDefaults
    private let credential: ServerCredential
    private var service: LocalHTTPServer?
    private var activeKey: String?
    private var boundAddress: LocalAddress?
    private var observing: AnyCancellable?
    private var monitor: NWPathMonitor?
    private var requested = false

    init(workspace: DesktopWorkspace, defaults: UserDefaults = .standard, credential: ServerCredential = .keychain,
         addresses: [LocalAddress] = LocalAddress.available()) {
        self.workspace = workspace
        self.models = workspace.models
        self.defaults = defaults
        self.credential = credential
        self.addresses = addresses
        self.interface = defaults.string(forKey: Keys.interface) ?? addresses.first?.interface ?? ""
        self.modelID = defaults.string(forKey: Keys.model) ?? workspace.models.current?.id ?? workspace.models.installed.first?.id ?? ""
        self.portText = defaults.string(forKey: Keys.port) ?? "12478"
        self.automatic = defaults.bool(forKey: Keys.auto)
        observing = models.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.catalogChanged()
        }
    }

    var model: ModelFile? { models.usableModel(id: modelID) }
    var address: LocalAddress? { addresses.first { $0.id == interface } }
    var port: UInt16? { UInt16(portText).flatMap { $0 >= 1024 ? $0 : nil } }
    var canStart: Bool { address != nil && model != nil && port != nil && !requested }
    var enabled: Bool { requested }
    var base: String? { if case .running(let base) = phase { return base }; return nil }
    var modelName: String? { model.map(InferenceBridge.modelID(for:)) }

    func launch() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.monitor != nil else { return }
                self.updateAddresses(LocalAddress.available())
            }
        }
        monitor.start(queue: .main)
        if automatic { start() }
    }

    func shutdown() {
        monitor?.cancel()
        monitor = nil
        stop()
    }

    func start() {
        guard !requested else { return }
        requested = true
        reconcile()
    }

    func stop() {
        requested = false
        releaseListener()
        phase = .off
    }

    private func releaseListener() {
        service?.stop()
        service = nil
        boundAddress = nil
        activeKey = nil
    }

    func updateAddresses(_ available: [LocalAddress]) {
        guard available != addresses else { return }
        addresses = available
        if let boundAddress, address != boundAddress { releaseListener() }
        if requested { reconcile() }
    }

    private func catalogChanged() {
        if !requested && modelID.isEmpty, let first = models.current ?? models.installed.first {
            modelID = first.id
        }
        if requested { reconcile() }
    }

    private func failed(_ message: String) {
        stop()
        phase = .error(message)
    }

    private func reconcile() {
        guard requested else { return }
        guard let model else {
            failed("Выберите доступную локальную модель.")
            return
        }
        guard let port else { failed("Укажите порт от 1024 до 65535."); return }
        guard let address else {
            releaseListener()
            phase = .waiting
            return
        }
        guard let capabilities = models.installedCapabilities(model) else {
            if service == nil { phase = .starting }
            return
        }
        if model.family == .joyCaption && !capabilities.vision {
            failed("Подключите модуль зрения JoyCaption в списке моделей.")
            return
        }
        guard service == nil else { return }
        phase = .starting
        do {
            let key = try credential.read() ?? credential.newKey()
            let serving = model.id
            let server = try LocalHTTPServer(address: address, port: port, key: key) { [weak self] inference in
                guard let self, self.modelID == serving, self.requested,
                      let selected = self.model, let capabilities = self.models.installedCapabilities(selected),
                      selected.family != .joyCaption || capabilities.vision
                else { throw LocalRequest.unavailable }
                if inference && self.workspace.chat.localGenerationActive { throw LocalRequest.busy }
                // A server request shares the weight cache, never a ChatSession, its prompt or its tools.
                let settings = GenerationSettings.load(GenerationSettings.key(fileID: serving, remote: nil),
                                                       remote: nil, defaults: self.defaults)
                let options = LocalOptions(contextLimit: settings.effectiveLimit(capabilities),
                                           temperature: settings.temperature, projector: selected.projectorURL,
                                           compute: DesktopCompute.load(for: serving, defaults: self.defaults))
                return InferenceBridge(engine: self.workspace.engine, model: selected,
                                       capabilities: capabilities, options: options, defaultThinking: settings.thinking)
            }
            service = server
            boundAddress = address
            activeKey = key
            defaults.set(serving, forKey: Keys.model)
            defaults.set(interface, forKey: Keys.interface)
            server.start { [weak self, weak server] state in
                guard let self, let server, server === self.service else { return }
                switch state {
                case .ready(let actual): self.phase = .running("http://\(address.ip):\(actual)/v1")
                case .failed(let reason): self.failed(reason)
                }
            }
        } catch {
            failed("Не удалось запустить сервер. Проверьте доступ к Связке ключей и доступность порта.")
        }
    }

    func regenerateKey() {
        do {
            _ = try credential.newKey()
            releaseListener()
            if requested { reconcile() }
        } catch {
            failed("Не удалось обновить ключ. Проверьте доступ к Связке ключей.")
        }
    }

    func connectionCode() -> String? {
        guard let base, let activeKey, let modelName, address?.isLoopback == false else { return nil }
        let fields = ["format": "supergem.provider.v1", "name": "SuperGem Desktop",
                      "base": base, "key": activeKey, "model": modelName]
        return (try? JSONEncoder().encode(fields)).flatMap { String(data: $0, encoding: .utf8) }
    }

    func currentKey() -> String? { base == nil ? nil : activeKey }
}
