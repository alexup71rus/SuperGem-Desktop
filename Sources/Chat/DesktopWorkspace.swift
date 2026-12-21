import Combine
import Foundation

struct Conversation: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var modified: Date
}

@MainActor
final class DesktopWorkspace: ObservableObject {
    struct Tab: Identifiable {
        let id: UUID
        let chat: ChatSession
    }

    private struct Draft {
        let text: String
        let attachments: [Attachment]
        let skill: String?
        let group: ToolGroup?
    }

    let models: ModelCatalog
    let skills: SkillLibrary
    let hub: ToolHub
    let engine: any ChatInference
    private let directory: URL
    private let adapters: URL
    private let defaults: UserDefaults
    private let selectionKey = "conversation.selected"
    private var drafts: [UUID: Draft] = [:]
    private var modelObservation: AnyCancellable?
    private var observations = Set<AnyCancellable>()
    @Published private(set) var conversations: [Conversation]
    @Published private(set) var tab: Tab
    @Published private(set) var switching = false
    @Published private(set) var reading = false
    @Published private(set) var generating = false
    @Published var focus = 0
    @Published var sidebarVisible = true
    @Published var message: String?
    var chat: ChatSession { tab.chat }
    var blocked: Bool { switching || generating || reading || chat.skillDraft != nil || chat.localGenerationActive }

    init(models: ModelCatalog, skills: SkillLibrary, hub: ToolHub, engine: any ChatInference = LocalEngine(),
         directory: URL = DesktopPaths.root.appending(path: "Conversations"),
         adapters: URL = ModelStudioAdapter.directory, defaults: UserDefaults = .standard) {
        self.models = models
        self.skills = skills
        self.hub = hub
        self.engine = engine
        self.directory = directory
        self.adapters = adapters
        self.defaults = defaults

        let folders = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)) ?? []
        let saved = folders.compactMap(Self.readTitle).sorted { $0.modified > $1.modified }
        conversations = saved
        let selected = defaults.string(forKey: selectionKey)
        let id = saved.first(where: { $0.id.uuidString == selected })?.id ?? UUID()
        let store = ChatStore(directory: directory.appending(path: id.uuidString))
        tab = Tab(id: id, chat: ChatSession(catalog: models, skills: skills, hub: hub, engine: engine,
                                            defaults: defaults, store: store, studioAdapterDirectory: adapters))
        observeChat()
        var localFile = models.current?.localURL
        modelObservation = models.$selection.combineLatest(models.remoteProfilePublisher, models.$installed)
            .dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.chat.syncModel()
                let nextFile = self.models.current?.localURL
                if localFile != nextFile {
                    localFile = nextFile
                    Task { [engine] in await engine.unload() }
                }
            }
    }

    private static func readTitle(_ directory: URL) -> Conversation? {
        guard let id = UUID(uuidString: directory.lastPathComponent),
              let values = try? directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
              values.isSymbolicLink != true, values.isDirectory == true else { return nil }
        if let data = try? Data(contentsOf: directory.appending(path: "Title.plist")),
           let heading = try? PropertyListDecoder().decode(Conversation.self, from: data), heading.id == id { return heading }
        let index = directory.appending(path: "Index.plist")
        guard let modified = try? index.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
        return Conversation(id: id, title: "Сохранённый чат", modified: modified)
    }

    private func persist(_ row: Conversation) {
        let folder = directory.appending(path: row.id.uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try PropertyListEncoder().encode(row).write(to: folder.appending(path: "Title.plist"), options: .atomic)
            conversations = ([row] + conversations.filter { $0.id != row.id }).sorted { $0.modified > $1.modified }
        } catch { message = "Не удалось сохранить название чата. \(error.localizedDescription)" }
    }

    private func observeChat() {
        observations.removeAll()
        defaults.set(tab.id.uuidString, forKey: selectionKey)
        chat.$busy.removeDuplicates().sink { [weak self] busy in
            guard let self else { return }
            self.generating = busy
            guard busy, let first = self.chat.items.first else { return }
            let title = first.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let previous = self.chat.items.count > 2 ? self.conversations.first { $0.id == self.tab.id }?.title : nil
            let name = previous ?? String(title.prefix(86))
            self.persist(.init(id: self.tab.id, title: name.isEmpty ? "Вложение" : name, modified: Date()))
        }.store(in: &observations)
    }

    func newChat() async {
        guard !blocked else { return }
        if chat.items.isEmpty && !chat.hasUnavailableHistory && chat.draft.isEmpty && chat.attachments.isEmpty {
            chat.selectedSkill = nil
            chat.selectedGroup = nil
            focus += 1
            return
        }
        await open(UUID())
    }

    func select(_ id: UUID) async {
        guard conversations.contains(where: { $0.id == id }) else { return }
        await open(id)
    }

    private func open(_ id: UUID) async {
        guard id != tab.id, !blocked else { return }
        switching = true
        defer { switching = false }
        let old = tab
        do { try await old.chat.pauseHistory(discarding: false) }
        catch { message = error.localizedDescription; return }
        if !old.chat.draft.isEmpty || !old.chat.attachments.isEmpty {
            drafts[old.id] = Draft(text: old.chat.draft, attachments: old.chat.attachments,
                                   skill: old.chat.selectedSkill, group: old.chat.selectedGroup)
            if !conversations.contains(where: { $0.id == old.id }) {
                conversations.insert(.init(id: old.id, title: "Черновик", modified: .now), at: 0)
            }
        } else if old.chat.items.isEmpty && !old.chat.hasUnavailableHistory {
            conversations.removeAll { $0.id == old.id }
        }
        await activate(id)
    }

    private func activate(_ id: UUID) async {
        await engine.resetConversation()
        hub.discovered.removeAll()
        hub.setSkillServers([])
        let store = ChatStore(directory: directory.appending(path: id.uuidString))
        let session = ChatSession(catalog: models, skills: skills, hub: hub, engine: engine, defaults: defaults,
                                  store: store, studioAdapterDirectory: adapters)
        if let draft = drafts.removeValue(forKey: id) {
            session.draft = draft.text
            session.attachments = draft.attachments
            if let skill = draft.skill, session.isSkillAvailable(skill) { session.selectedSkill = skill }
            session.selectedGroup = draft.group
        }
        tab = Tab(id: id, chat: session)
        observeChat()
        focus += 1
    }

    func rename(_ id: UUID, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !switching, !title.isEmpty, var entry = conversations.first(where: { $0.id == id }) else { return }
        entry.title = String(title.prefix(120))
        persist(entry)
    }

    func remove(_ id: UUID) async {
        guard conversations.contains(where: { $0.id == id }) else { return }
        await remove(ids: [id])
    }

    func removeAllChats() async {
        await remove(ids: Set(conversations.map(\.id)).union([tab.id]))
    }

    private func remove(ids: Set<UUID>) async {
        guard !blocked else { return }
        switching = true
        defer { switching = false }
        let current = tab.id
        if ids.contains(current) {
            do { try await chat.pauseHistory(discarding: true) }
            catch { message = error.localizedDescription; return }
        }
        let failed = await Self.delete(ids: ids, from: directory)
        let removed = ids.subtracting(failed)
        conversations.removeAll { removed.contains($0.id) }
        for id in removed { drafts[id] = nil }
        if removed.contains(current) {
            await activate(conversations.first?.id ?? UUID())
        } else if failed.contains(current) {
            chat.resumeHistory()
        }
        if !failed.isEmpty { message = "Не удалось удалить чаты (\(failed.count)). Повторите попытку." }
    }

    private nonisolated static func delete(ids: Set<UUID>, from directory: URL) async -> Set<UUID> {
        var failed = Set<UUID>()
        for id in ids {
            do { try FileManager.default.removeItem(at: directory.appending(path: id.uuidString)) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            catch { failed.insert(id) }
        }
        return failed
    }

    func submit() {
        guard !blocked, !chat.busy else { return }
        chat.send()
        focus += 1
    }

    func attachImage(_ data: Data) {
        readAttachments(count: 1) { [try Attachment.photo(data, name: "Из буфера.png")] }
    }

    func attach(_ urls: [URL]) {
        readAttachments(count: urls.count) { try urls.map { try Attachment.read($0) } }
    }

    private func readAttachments(count: Int, load: @escaping @Sendable () throws -> [Attachment]) {
        guard !blocked, count > 0 else { return }
        guard chat.attachments.count + count <= 8 else { message = "Можно прикрепить до восьми файлов."; return }
        reading = true
        Task {
            defer { reading = false; focus += 1 }
            do { chat.attachments += try await Task.detached(priority: .userInitiated, operation: load).value }
            catch { message = error.localizedDescription }
        }
    }
}
