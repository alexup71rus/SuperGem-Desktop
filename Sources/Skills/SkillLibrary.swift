import Foundation
import Combine
import CoreFoundation

extension ToolSpec {
    static func object(_ name: String, _ summary: String, _ required: [String] = [],
                       optional: [String] = [], typed: [String: String] = [:],
                       needsMessageTimes: Bool = false) -> ToolSpec {
        let properties = Dictionary(uniqueKeysWithValues: (required + optional).map { ($0, ["type": typed[$0] ?? "string"]) })
        return ToolSpec(name: name, summary: summary, schema: [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false
        ], needsMessageTimes: needsMessageTimes)
    }
}

enum SkillCatalogSpecs {
    static let listingName = "list_skills"

    static func activation(names: [String]) -> ToolSpec {
        // Keep descriptions and arbitrary user collections out of this short index.
        var index = ""
        for name in names {
            guard index.count + name.count + 2 <= 156 else { continue }
            index += (index.isEmpty ? "" : ", ") + name
        }
        let hint = index.isEmpty ? "" : " " + index + "."
        return .object(ToolSpec.activationName,
            "Подключить навык или карточку по имени.\(hint) Все навыки через list_skills.", ["name"])
    }

    static let listing = ToolSpec(
        name: listingName,
        summary: "Список навыков с описаниями. Без query — весь каталог по страницам. Для запуска используй activate_skill.",
        schema: ["type": "object", "additionalProperties": false, "properties": [
            "query": ["type": "string", "maxLength": 120] as [String: Any],
            "page": ["type": "integer", "minimum": 1, "maximum": 100000] as [String: Any]
        ]]
    )

    static let creation = ToolSpec.object("create_skill",
        "Создать черновик нового многоразового навыка только по прямой просьбе создать навык.",
        ["title", "instructions"])

    static func card(name: String, description: String, schema: [String: Any], instant: Bool) -> ToolSpec {
        let acceptsEmpty = !instant && (try? SkillSchema.validate([String: Any](), against: schema)) != nil
        let suffix = acceptsEmpty ? ". Можно открыть без аргументов." : ""
        return ToolSpec(name: name, summary: description + suffix, schema: schema)
    }
}

struct Artifact: Identifiable, Codable {
    private(set) var id = UUID()
    let title: String
    let height: Double
    let html: String
    var qr: QRSeed?
    var initialResult: String?
}

struct QRSeed: Codable {
    enum Kind: String, Codable, CaseIterable { case url, text, wifi, contact, scan }
    let kind: Kind
    let value: String
}

struct SkillInfo: Identifiable {
    let id: String
    let title: String
    let summary: String
    let servers: [SkillServer]
    let artifactTool: String?
    let instant: Bool
    let isAuthored: Bool
    let cardSkillID: String?
    var tools: [SkillTool] = []
    var uses: [String] = []
    var example: SkillExample? = nil
}

struct ActiveSkill {
    let id: String
    let instructions: String
    let isAuthored: Bool
    let source: ToolGroup?
    let servers: [SkillServer]
    let tool: ToolSpec?
    let instant: Bool
    let cardSkillID: String?
    var tools: [SkillTool] = []
    var uses: [String] = []
    fileprivate let checkRenderAvailability: @MainActor () throws -> Void
    fileprivate let title: String
    fileprivate let cardTitle: String?
    fileprivate let template: String?
    fileprivate let height: Double

    var renderer: ToolSpec? {
        tools.contains(where: { $0.render == "self" }) ? nil : tool
    }

    // Keep multi-tool procedures and authored workflows in the system turn.
    // For a standalone card the instructions describe just one function.
    var scopesInstructionsToRenderer: Bool {
        !isAuthored && !instant && servers.isEmpty && tools.isEmpty && uses.isEmpty && renderer != nil &&
            instructions.utf8.count <= 2048
    }

    @MainActor
    func render(_ arguments: [String: Any], quiz: QuizDeck? = nil) throws -> Artifact {
        try checkRenderAvailability()
        guard let tool else {
            throw SuperGemError("У навыка «\(title)» нет карточки.")
        }
        try SkillSchema.validate(arguments, against: tool.schema)
        let rendererID = cardSkillID ?? id
        if rendererID == "qr", tool.name == "render_qr", template == nil {
            let seed = QRSeed(kind: QRSeed.Kind(rawValue: arguments["kind"] as? String ?? "") ?? .url,
                              value: arguments["value"] as? String ?? "")
            return Artifact(title: title, height: height, html: "", qr: seed)
        }
        guard let template else { throw SuperGemError("Шаблон карточки недоступен.") }
        guard JSONSerialization.isValidJSONObject(arguments) else {
            throw SuperGemError("Данные карточки должны быть в формате JSON.")
        }
        var payload = arguments
        var initialResult: String?
        if rendererID == "randomizer", tool.name == "render_randomizer",
           arguments["mode"] as? String == "dice" || (arguments["mode"] == nil && arguments["sides"] != nil) {
            // Only dice have sides. A count alone is also valid for draws and teams.
            payload["mode"] = "dice"
            let count = arguments["count"] as? Int ?? 2
            let sides = arguments["sides"] as? Int ?? 6
            guard (1...12).contains(count), (2...1000).contains(sides) else {
                throw SuperGemError("Допустимо от 1 до 12 кубиков с числом граней от 2 до 1000.")
            }
            // The original throw is reproducible when the chat is reopened.
            // Further throws happen locally in the card.
            let roll = (0..<count).map { _ in Int.random(in: 1...sides) }
            payload["initialRoll"] = roll
            initialResult = "Первый бросок: " + roll.map(String.init).joined(separator: ", ") +
                ". Сумма: " + String(roll.reduce(0, +)) + ". Повторный бросок доступен в карточке."
        }
        if rendererID == "quiz", tool.name == "render_quiz" {
            // Only archive excerpts read on this device can supply Kiwix attribution.
            payload["kiwixQuestions"] = quiz?.questions.map(\.payload) ?? []
            payload["kiwixNotice"] = quiz?.notice
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard data.count <= 256 * 1024 else {
            throw SuperGemError("Слишком много данных для карточки.")
        }

        // Base64 keeps untrusted JSON out of HTML parsing and JavaScript syntax.
        let html = """
        <!doctype html>
        <html lang="ru"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; form-action 'none'; base-uri 'none'; frame-src 'none'; object-src 'none'">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta name="color-scheme" content="light dark">
        </head><body>
        <script id="artifact-data" type="application/octet-stream">\(data.base64EncodedString())</script>
        <script>
        Object.defineProperty(window, 'artifactData', { value: JSON.parse(
          new TextDecoder().decode(Uint8Array.from(atob(document.getElementById('artifact-data').textContent), c => c.charCodeAt(0)))
        ) });
        </script>
        \(template)
        </body></html>
        """
        return Artifact(title: cardTitle ?? title, height: height, html: html, initialResult: initialResult)
    }
}

@MainActor
final class SkillLibrary: ObservableObject {
    nonisolated static let activationName = ToolSpec.activationName
    nonisolated static let listingName = SkillCatalogSpecs.listingName
    private static let directoryKey = "supergem.skills.directory"
    private static let folderDisabledKey = "supergem.skills.disabledByFolder"
    private static let disabledKey = "supergem.skills.disabled"
    private static let reservedToolNames = Set(
        [activationName, listingName, SkillDraft.creationTool.name, ToolSpec.loaderName] + ToolGroup.allCases.flatMap(\.toolNames)
    )
    private static let authoredPrefix = "custom_"
    private static let authoredFileLimit = 1024 * 1024

    @Published private(set) var disabledSkillIDs: Set<String>
    @Published private(set) var skills: [SkillInfo] = []
    @Published private(set) var errors: [String] = []
    @Published private(set) var directory: URL
    let defaultDirectory: URL

    private let bundledDirectory: URL?
    private let defaults: UserDefaults
    private var entries: [String: Entry] = [:]
    private var titleIDs: [String: String] = [:]
    private var catalogRevision = UUID()
    private let files = FileManager.default

    init(
        directory: URL = DesktopPaths.root.appending(path: "Skills", directoryHint: .isDirectory),
        bundledDirectory: URL? = Bundle.main.url(forResource: "Bundled", withExtension: nil),
        defaults: UserDefaults = .standard
    ) {
        let defaultDirectory = directory.standardizedFileURL
        let selected = defaults.string(forKey: Self.directoryKey)
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultDirectory
        self.defaultDirectory = defaultDirectory
        self.directory = selected
        self.bundledDirectory = bundledDirectory
        self.defaults = defaults
        self.disabledSkillIDs = Self.loadDisabledIDs(from: defaults, directory: selected)
        reload()
    }

    var enabledSkills: [SkillInfo] { skills.filter { !disabledSkillIDs.contains($0.id) } }

    var reusableCards: [SkillInfo] {
        skills.compactMap { reusableCard($0.id)?.info }
    }

    private func reusableCard(_ id: String) -> Entry? {
        guard let entry = entries[id], case .folder = entry.source,
              entry.tool != nil, entry.templateFile != nil, !entry.info.instant,
              entry.info.servers.isEmpty, entry.info.tools.isEmpty, entry.info.uses.isEmpty else { return nil }
        return entry
    }

    func isEnabled(_ id: String) -> Bool {
        entries[id] != nil && !disabledSkillIDs.contains(id)
    }

    enum Scope { case user, bundled, all }

    func skillIDs(in scope: Scope) -> Set<String> {
        let ids = Set(entries.keys)
        switch scope {
        case .user: return ids.subtracting(bundledIDs)
        case .bundled: return ids.intersection(bundledIDs)
        case .all: return ids
        }
    }

    private func selectionKey(_ scope: Scope) -> String {
        switch scope {
        case .bundled: "supergem.skills.selection.bundled"
        case .user: "supergem.skills.selection.user." + directory.path
        case .all: "supergem.skills.selection.all." + directory.path
        }
    }

    func savedSelection(in scope: Scope) -> Set<String> {
        let saved = defaults.stringArray(forKey: selectionKey(scope)) ?? []
        if scope == .all && saved.isEmpty {
            return savedSelection(in: .user).union(savedSelection(in: .bundled))
        }
        return skillIDs(in: scope).intersection(saved)
    }

    func setSkillsEnabled(_ enabled: Bool, in scope: Scope) {
        let ids = skillIDs(in: scope)
        let active = ids.subtracting(disabledSkillIDs)
        let isOn = !active.isEmpty
        guard !ids.isEmpty, isOn != enabled else { return }
        if enabled {
            let saved = savedSelection(in: scope)
            defaults.removeObject(forKey: selectionKey(.all))
            // Version 1.1.9 stored only disabled IDs. In that case the switch
            // explicitly offers to enable the entire group.
            storeDisabledIDs(disabledSkillIDs.subtracting(saved.isEmpty ? ids : saved))
        } else {
            if scope != .all { defaults.removeObject(forKey: selectionKey(.all)) }
            defaults.set(active.sorted(), forKey: selectionKey(scope))
            if scope == .all {
                for group in [Scope.user, .bundled] {
                    let subset = active.intersection(skillIDs(in: group))
                    if !subset.isEmpty { defaults.set(subset.sorted(), forKey: selectionKey(group)) }
                }
            }
            storeDisabledIDs(disabledSkillIDs.union(active))
        }
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        guard entries[id] != nil, isEnabled(id) != enabled else { return }
        defaults.removeObject(forKey: selectionKey(.all))
        defaults.removeObject(forKey: selectionKey(isBundled(id) ? .bundled : .user))
        var updated = disabledSkillIDs
        if enabled {
            updated.remove(id)
        } else {
            updated.insert(id)
        }
        storeDisabledIDs(updated)
    }

    var usesDefaultDirectory: Bool { directory.standardizedFileURL == defaultDirectory }

    func selectDirectory(_ url: URL) throws {
        let standardized = url.standardizedFileURL
        let selected = try SkillFolderFiles(standardized).canonicalURL()
        let currentDefault = try? SkillFolderFiles(defaultDirectory).canonicalURL()
        guard selected != directory else { return }
        if selected == currentDefault {
            resetDirectory()
        } else {
            defaults.set(selected.path, forKey: Self.directoryKey)
            changeDirectory(to: selected)
        }
    }

    func resetDirectory() {
        defaults.removeObject(forKey: Self.directoryKey)
        changeDirectory(to: defaultDirectory)
    }

    private func changeDirectory(to directory: URL) {
        self.directory = directory
        let disabled = Self.loadDisabledIDs(from: defaults, directory: directory)
        reload(disabled: disabled)
    }

    private func storeDisabledIDs(_ ids: Set<String>, notify: Bool = true) {
        // A folder switch must not re-enable a built-in skill the user turned off.
        defaults.set(ids.intersection(bundledIDs).sorted(), forKey: Self.disabledKey)
        var folders = defaults.dictionary(forKey: Self.folderDisabledKey) as? [String: [String]] ?? [:]
        let local = ids.subtracting(bundledIDs)
        folders[directory.path] = local.isEmpty ? nil : local.sorted()
        defaults.set(folders, forKey: Self.folderDisabledKey)
        if notify { disabledSkillIDs = ids }
    }

    private static func loadDisabledIDs(from defaults: UserDefaults, directory: URL) -> Set<String> {
        let folders = defaults.dictionary(forKey: folderDisabledKey) as? [String: [String]]
        return Set(defaults.stringArray(forKey: disabledKey) ?? []).union(folders?[directory.path] ?? [])
    }

    func draft(for id: String) throws -> SkillDraft {
        let file = try authoredFile(for: id)
        let record = try readAuthoredSkill(at: file)
        return record.draft(id: id)
    }

    @discardableResult
    func save(_ draft: SkillDraft) throws -> String {
        if let message = draft.validationMessage { throw SuperGemError(message) }
        _ = try SkillTool.parseUses(draft.uses)
        let id: String
        let file: URL
        if let existingID = draft.skillID {
            id = existingID
            file = try authoredFile(for: id)
            let existing = try readAuthoredSkill(at: file)
            guard existing.revision == draft.revision else { throw Self.staleDraft }
        } else {
            let folder = try authoredDirectory(create: true)
            var candidate: String
            repeat {
                candidate = Self.authoredPrefix + UUID().uuidString.lowercased()
            } while entries[candidate] != nil
            id = candidate
            file = folder.appending(path: id + ".json", directoryHint: .notDirectory)
        }

        let data = try JSONEncoder().encode(AuthoredSkill(
            revision: UUID(),
            title: SkillDraft.clean(draft.title), summary: SkillDraft.clean(draft.summary),
            instructions: SkillDraft.clean(draft.instructions), cardSkillID: draft.cardSkillID,
            source: draft.source?.rawValue, uses: draft.uses.isEmpty ? nil : draft.uses
        ))
        guard data.count <= Self.authoredFileLimit else { throw SuperGemError("Черновик слишком большой.") }
        if draft.skillID == nil {
            let staging = file.deletingLastPathComponent().appending(path: "." + UUID().uuidString)
            defer { try? files.removeItem(at: staging) }
            try data.write(to: staging, options: .withoutOverwriting)
            try files.moveItem(at: staging, to: file)
        } else {
            try data.write(to: file, options: .atomic)
        }
        reload()
        return id
    }

    func delete(_ draft: SkillDraft) throws {
        guard let id = draft.skillID else { throw SuperGemError("Навык ещё не сохранён.") }
        let file = try authoredFile(for: id)
        let existing = try readAuthoredSkill(at: file)
        guard existing.revision == draft.revision else { throw Self.staleDraft }
        try files.removeItem(at: file)
        reload()
        if disabledSkillIDs.contains(id) { storeDisabledIDs(disabledSkillIDs.subtracting([id])) }
    }

    func reload() {
        reload(disabled: nil)
    }

    private func reload(disabled: Set<String>?) {
        var next: [String: Entry] = [:]
        var problems: [String] = []
        if let bundledDirectory {
            do {
                let source = try SkillFolderFiles(bundledDirectory)
                try loadFolders(from: source, into: &next, errors: &problems)
            } catch {
                problems.append(error.localizedDescription)
            }
        }
        do {
            if usesDefaultDirectory {
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let source = try SkillFolderFiles(directory)
            try loadFolders(from: source, into: &next, errors: &problems)
            loadAuthoredSkills(into: &next, errors: &problems)
        } catch {
            problems.append(error.localizedDescription)
        }
        entries = next
        catalogRevision = UUID()
        let titles = Dictionary(grouping: next.values, by: { $0.info.title })
        titleIDs = titles.compactMapValues { $0.count == 1 ? $0.first?.info.id : nil }
        if let disabled { disabledSkillIDs = disabled }
        skills = next.values.map(\.info).sorted { $0.id < $1.id }
        errors = problems
    }

    private func loadFolders(from source: SkillFolderFiles, into entries: inout [String: Entry], errors: inout [String]) throws {
        for name in try source.names().sorted() where !name.hasPrefix(".") {
            do {
                guard let kind = try source.kind(name), kind != .file else { continue }
                guard kind == .directory else {
                    throw SuperGemError("Папка навыка должна находиться внутри Skills.")
                }
                let folder = try source.folder(name)
                guard try folder.kind("manifest.json") != nil else { continue }
                let entry = try readEntry(folder)
                try checkAvailability(entry, against: entries, allowOverride: true)
                entries[entry.info.id] = entry
            } catch {
                errors.append("\(name) — \(error.localizedDescription)")
            }
        }
    }

    private func checkAvailability(_ entry: Entry, against existing: [String: Entry], allowOverride: Bool = false) throws {
        let id = entry.info.id
        guard !existing.keys.contains(where: {
            $0.caseInsensitiveCompare(id) == .orderedSame && (!allowOverride || $0 != id)
        }) else {
            throw SuperGemError("Навык с идентификатором «\(id)» уже существует.")
        }
        let otherTools = Set(existing.values.filter { $0.info.id != id }.flatMap(registeredToolNames))
        if let conflict = registeredToolNames(entry).first(where: otherTools.contains) {
            throw SuperGemError("Название инструмента «\(conflict)» уже занято.")
        }
    }

    private func registeredToolNames(_ entry: Entry) -> [String] {
        entry.info.tools.filter { !$0.native }.map(\.name) + [entry.tool?.name].compactMap { $0 }
    }

    struct ImportPreview: Identifiable {
        let id = UUID()
        let skills: [SkillInfo]
        fileprivate let destination: URL
        fileprivate let files: [[String: Data]]
    }

    func previewImport(from url: URL) throws -> ImportPreview {
        let parent = try SkillFolderFiles(url.deletingLastPathComponent())
        let name = url.lastPathComponent
        var snapshots: [(Entry, [String: Data])] = []
        switch try parent.kind(name) {
        case .directory:
            let source = try parent.folder(name)
            if try source.kind("manifest.json") != nil {
                snapshots.append(try captureFolder(source))
            } else {
                for child in try source.names().sorted() where !child.hasPrefix(".") || child == ".authored" {
                    switch try source.kind(child) {
                    case .directory where child == ".authored":
                        let authored = try source.folder(child)
                        for file in try authored.names().sorted() where file.hasPrefix(Self.authoredPrefix) && file.hasSuffix(".json") {
                            guard snapshots.count < 64 else {
                                throw SuperGemError("За один раз можно импортировать до 64 навыков.")
                            }
                            snapshots.append(try captureAuthored(authored, name: file))
                        }
                    case .directory:
                        let folder = try source.folder(child)
                        if try folder.kind("manifest.json") != nil { snapshots.append(try captureFolder(folder)) }
                    case .file where child.hasPrefix(Self.authoredPrefix) && child.hasSuffix(".json"):
                        snapshots.append(try captureAuthored(source, name: child))
                    case .unsupported:
                        throw SuperGemError("«\(child)» — ссылка или неподдерживаемый файл в коллекции.")
                    default: break
                    }
                    guard snapshots.count <= 64 else {
                        throw SuperGemError("За один раз можно импортировать до 64 навыков.")
                    }
                }
            }
        case .file where url.pathExtension.lowercased() == "json" && name != "manifest.json":
            snapshots.append(try captureAuthored(parent, name: name))
        default: break
        }
        guard !snapshots.isEmpty else {
            throw SuperGemError("Выберите папку с manifest.json, папку с несколькими навыками или экспортированный файл навыка JSON.")
        }
        var available = entries
        for (entry, _) in snapshots {
            try checkAvailability(entry, against: available)
            available[entry.info.id] = entry
        }
        return ImportPreview(skills: snapshots.map { $0.0.info }, destination: directory, files: snapshots.map { $0.1 })
    }

    @discardableResult
    func install(_ preview: ImportPreview) throws -> [String] {
        guard preview.destination == directory else {
            throw SuperGemError("Папка навыков изменилась. Выберите файлы заново.")
        }
        reload()
        let root = try SkillFolderFiles(directory)
        let authored: SkillFolderFiles?
        if preview.skills.contains(where: \.isAuthored) {
            _ = try authoredDirectory(create: true)
            authored = try root.folder(".authored")
        } else {
            authored = nil
        }
        let stagingName = ".import-\(UUID().uuidString)"
        try root.createFolder(stagingName)
        let staging = try root.folder(stagingName)
        defer { try? files.removeItem(at: staging.url) }

        var available = entries
        var pending: [(name: String, destination: SkillFolderFiles)] = []
        for (info, snapshot) in zip(preview.skills, preview.files) {
            if info.isAuthored, let authored, let data = snapshot["skill.json"] {
                let name = info.id + ".json"
                try staging.writeNew(data, named: name)
                pending.append((name, authored))
            } else {
                try staging.createFolder(info.id)
                let folder = try staging.folder(info.id)
                for (name, data) in snapshot { try folder.writeNew(data, named: name) }
                let entry = try readEntry(folder)
                try checkAvailability(entry, against: available)
                available[entry.info.id] = entry
                pending.append((info.id, root))
            }
        }
        var installed: [(name: String, destination: SkillFolderFiles)] = []
        do {
            for item in pending {
                try staging.move(item.name, to: item.destination, as: item.name)
                installed.append(item)
            }
        } catch {
            for item in installed.reversed() {
                try? item.destination.move(item.name, to: staging, as: item.name)
            }
            throw error
        }
        let ids = preview.skills.map(\.id)
        let disabled = disabledSkillIDs.union(ids)
        storeDisabledIDs(disabled, notify: false)
        reload(disabled: disabled)
        return ids
    }

    func export(_ id: String, to destination: URL) throws {
        guard let entry = entries[id] else { throw SuperGemError("Навык недоступен.") }
        let target = try SkillFolderFiles(destination)
        let stagingName = ".export-\(UUID().uuidString)"
        try target.createFolder(stagingName)
        let staging = try target.folder(stagingName)
        defer { try? files.removeItem(at: staging.url) }

        switch entry.source {
        case .authored(let file):
            let data = try openSkillFolder(file.deletingLastPathComponent()).read(file.lastPathComponent,
                                                                               limit: Self.authoredFileLimit)
            _ = try decodeAuthoredSkill(data)
            try staging.writeNew(data, named: file.lastPathComponent)
            try staging.move(file.lastPathComponent, to: target, as: file.lastPathComponent)
        case .folder(let file):
            let (current, contents) = try captureFolder(openSkillFolder(file))
            try staging.createFolder(current.info.id)
            let folder = try staging.folder(current.info.id)
            for (name, data) in contents { try folder.writeNew(data, named: name) }
            try staging.move(current.info.id, to: target, as: current.info.id)
        }
    }

    private func captureFolder(_ source: SkillFolderFiles) throws -> (Entry, [String: Data]) {
        for name in try source.names() where try source.kind(name) == .unsupported {
            throw SuperGemError("«\(name)» — ссылка или неподдерживаемый файл в папке навыка.")
        }
        let manifest = try source.read("manifest.json", limit: 128 * 1024)
        let entry = try readEntry(source, manifestData: manifest)
        for tool in entry.info.tools {
            if tool.native, NativeSkillTools.definitions[tool.name]?.owner != entry.info.id {
                throw SuperGemError("Навыку недоступен обработчик «\(tool.name)».")
            }
            if !tool.native, NativeSkillTools.definitions[tool.name] != nil {
                throw SuperGemError("Название инструмента «\(tool.name)» уже занято.")
            }
        }
        if let tool = entry.tool, NativeSkillTools.definitions[tool.name] != nil {
            throw SuperGemError("Название инструмента «\(tool.name)» уже занято.")
        }
        var contents = ["manifest.json": manifest]
        if try source.kind("skill.md") != nil {
            let text = try source.readText("skill.md", limit: 128 * 1024)
            guard !SkillDraft.clean(text).isEmpty else { throw SuperGemError("Инструкции навыка пусты.") }
            contents["skill.md"] = Data(text.utf8)
        }
        if let name = entry.templateFile?.lastPathComponent {
            contents[name] = Data(try source.readText(name, limit: 512 * 1024).utf8)
        }
        return (entry, contents)
    }

    private func captureAuthored(_ source: SkillFolderFiles, name: String) throws -> (Entry, [String: Data]) {
        let record = try decodeAuthoredSkill(source.read(name, limit: Self.authoredFileLimit))
        let id = Self.authoredPrefix + UUID().uuidString.lowercased()
        let draft = record.draft(id: id)
        let imported = AuthoredSkill(revision: UUID(), title: record.title, summary: record.summary,
                                     instructions: record.instructions, cardSkillID: draft.cardSkillID,
                                     source: draft.source?.rawValue, uses: draft.uses)
        let file = authoredFolder.appending(path: id + ".json")
        let data = try JSONEncoder().encode(imported)
        guard data.count <= Self.authoredFileLimit else { throw SuperGemError("Навык слишком большой.") }
        return (authoredEntry(imported, id: id, file: file), ["skill.json": data])
    }

    func fileLocation(for id: String) -> URL? {
        guard let entry = entries[id] else { return nil }
        switch entry.source {
        case .folder(let folder): return folder
        case .authored(let file): return file
        }
    }

    func isBundled(_ id: String) -> Bool {
        guard let entry = entries[id], case .folder(let folder) = entry.source else { return false }
        return folder.deletingLastPathComponent().path == bundledDirectory?.path
    }

    // Expose the same names that users see. Keep IDs for collisions so a
    // custom title cannot shadow another skill or be mistaken for its ID.
    private func invocationName(_ info: SkillInfo) -> String {
        if entries[info.title] != nil || titleIDs[info.title] != info.id || info.title.count > 72 {
            return info.id
        }
        return info.title
    }

    // Only IDs shipped in the app may be used to rebuild Studio's built-in catalog.
    // User-authored titles and instructions stay on the device.
    private lazy var bundledIDs: Set<String> = {
        guard let bundledDirectory else { return [] }
        return Set((try? files.contentsOfDirectory(atPath: bundledDirectory.path)) ?? [])
    }()

    func bundledIDs(in ids: [String]) -> [String] { ids.filter(bundledIDs.contains) }

    func specs(excluding ignored: Set<String> = []) -> [ToolSpec] {
        let skills = enabledSkills.filter { !ignored.contains($0.id) }
        guard !skills.isEmpty else { return [] }
        return [SkillCatalogSpecs.activation(names: skills.map(invocationName)), SkillCatalogSpecs.listing]
    }

    func catalog(_ arguments: [String: Any], excluding ignored: Set<String> = []) -> String {
        let query = (arguments["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let page = max(1, min(100000, arguments["page"] as? Int ?? 1))
        let available = enabledSkills.filter { !ignored.contains($0.id) }
        let words = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        var matches = available.filter { info in
            let text = info.title + " " + info.summary + " " + info.id
            return words.isEmpty || words.contains(where: text.localizedStandardContains)
        }
        // An inflected search word can miss a good skill. The model can still
        // select from the short page of available titles.
        if matches.isEmpty { matches = available }
        let pageSize = 16
        let entries = matches.dropFirst((page - 1) * pageSize).prefix(pageSize)
        guard !entries.isEmpty else { return "На этой странице нет навыков." }
        var lines = entries.map { info -> String in
            let name = invocationName(info)
            let label = name == info.title ? name : name + " («" + String(info.title.prefix(72)) + "»)"
            return label + " — " + String(info.summary.prefix(72))
        }
        if page * pageSize < matches.count {
            lines.append("Показана только часть каталога. Далее list_skills, page=\(page + 1).")
        }
        lines.append("Подключи нужный навык через activate_skill с его точным именем.")
        return lines.joined(separator: "\n")
    }

    func canOpenCard(_ id: String) -> Bool {
        guard let entry = entries[id], isEnabled(id), !entry.info.isAuthored,
              entry.info.servers.isEmpty, !entry.info.tools.contains(where: { $0.render == "self" }),
              let tool = entry.tool else { return false }
        return (try? SkillSchema.validate([String: Any](), against: tool.schema)) != nil
    }

    func activate(_ call: ToolCall) throws -> ActiveSkill {
        guard call.name == Self.activationName, let name = call.arguments["name"] as? String,
              let entry = entries[name] ?? titleIDs[name].flatMap({ entries[$0] }) else {
            throw SuperGemError("Неизвестный навык. Уточни имя через list_skills.")
        }
        let id = entry.info.id
        guard isEnabled(id) else { throw SuperGemError("Навык «\(entry.info.title)» выключен.") }
        switch entry.source {
        case .folder(let folder):
            // Read at invocation time so ordinary file edits take effect immediately.
            let source = try openSkillFolder(folder)
            var instructions = ""
            if try source.kind("skill.md") != nil {
                instructions = try source.readText("skill.md", limit: 128 * 1024)
                guard !SkillDraft.clean(instructions).isEmpty else { throw SuperGemError("Инструкции навыка пусты.") }
            } else if entry.info.servers.isEmpty, entry.info.tools.isEmpty, entry.info.uses.isEmpty, entry.tool == nil {
                throw SuperGemError("Инструкции навыка недоступны.")
            }
            let template = try entry.templateFile.map { try source.readText($0.lastPathComponent, limit: 512 * 1024) }
            return ActiveSkill(
                id: id, instructions: instructions, isAuthored: false, source: nil, servers: entry.info.servers, tool: entry.tool,
                instant: entry.info.instant, cardSkillID: nil, tools: entry.info.tools, uses: entry.info.uses,
                checkRenderAvailability: renderAvailability(for: entry.info),
                title: entry.info.title, cardTitle: nil, template: template, height: entry.height
            )
        case .authored:
            return try activateAuthored(entry.info)
        }
    }

    func activateTextOnly(_ id: String) throws -> ActiveSkill {
        guard isEnabled(id), let info = entries[id]?.info, info.isAuthored else {
            throw SuperGemError("Навык недоступен.")
        }
        return try activateAuthored(info, cards: false)
    }

    private func activateAuthored(_ info: SkillInfo, cards: Bool = true) throws -> ActiveSkill {
        let draft = try draft(for: info.id)
        var card: Entry?
        var template: String?
        var instructions = draft.instructions
        if let cardID = draft.cardSkillID {
            if cards, isEnabled(cardID), let entry = reusableCard(cardID), let tool = entry.tool, let file = entry.templateFile,
               let html = try? openSkillFolder(file.deletingLastPathComponent()).readText(file.lastPathComponent, limit: 512 * 1024) {
                card = entry
                template = html
                instructions += """


                Карточка «\(entry.info.title)» доступна через \(tool.name). Если она нужна для выполнения инструкций, вызови инструмент и передай только известные значения. После вызова дай запрошенный текстовый результат.
                """
            } else {
                let title = entries[cardID]?.info.title ?? cardID
                instructions += "\n\nКарточка «\(title)» сейчас недоступна. Покажи результат текстом, числовые данные можно оформить таблицей."
            }
        }
        return ActiveSkill(
            id: info.id, instructions: instructions, isAuthored: true, source: draft.source, servers: [], tool: card?.tool,
            instant: false, cardSkillID: card?.info.id, uses: cards ? draft.uses : [],
            checkRenderAvailability: renderAvailability(for: info, card: card?.info),
            title: draft.title, cardTitle: card?.info.title, template: template, height: card?.height ?? 340
        )
    }

    private func renderAvailability(for info: SkillInfo, card: SkillInfo? = nil) -> @MainActor () throws -> Void {
        let revision = catalogRevision
        return { [weak self] in
            guard let self, self.catalogRevision == revision, self.isEnabled(info.id) else {
                throw SuperGemError("Навык «\(info.title)» больше не активен.")
            }
            if let card {
                guard self.isEnabled(card.id), self.reusableCard(card.id)?.tool?.name == card.artifactTool else {
                    throw SuperGemError("Карточка «\(card.title)» сейчас недоступна.")
                }
            }
        }
    }

    private struct Entry {
        let info: SkillInfo
        let source: Source
        let tool: ToolSpec?
        let templateFile: URL?
        let height: Double
    }

    private enum Source {
        case folder(URL)
        case authored(URL)
    }

    private struct AuthoredSkill: Codable {
        let revision: UUID
        let title: String
        let summary: String
        let instructions: String
        let cardSkillID: String?
        let source: String?
        let uses: [String]?

        // Builds before 18 stored these providers as system groups.
        static let legacySources = [
            "Напоминания": ["reminder_list", "reminder_add", "reminder_edit"],
            "Курсы валют": ["exchange_rates"]
        ]

        func draft(id: String) -> SkillDraft {
            var draft = SkillDraft(title: title, summary: summary, instructions: instructions,
                                   cardSkillID: cardSkillID, source: source.flatMap(ToolGroup.init(rawValue:)),
                                   skillID: id, revision: revision)
            draft.uses = uses ?? []
            if let source, let names = Self.legacySources[source] {
                draft.uses += names.filter { !draft.uses.contains($0) }
            }
            return draft
        }
    }

    private static var staleDraft: SuperGemError {
        SuperGemError("Навык изменился. Откройте его заново.")
    }

    private var authoredFolder: URL {
        directory.appending(path: ".authored", directoryHint: .isDirectory)
    }

    private func authoredDirectory(create: Bool = false) throws -> URL {
        let root = try SkillFolderFiles(directory)
        if create { try root.createFolder(".authored", allowExisting: true) }
        return try root.folder(".authored").url
    }

    private func authoredFile(for id: String) throws -> URL {
        guard let entry = entries[id], case .authored(let file) = entry.source else {
            throw SuperGemError("Этот навык доступен для редактирования в Finder.")
        }
        _ = try authoredDirectory()
        return file
    }

    private func readAuthoredSkill(at file: URL) throws -> AuthoredSkill {
        let source = try openSkillFolder(file.deletingLastPathComponent())
        return try decodeAuthoredSkill(source.read(file.lastPathComponent, limit: Self.authoredFileLimit))
    }

    private func decodeAuthoredSkill(_ data: Data) throws -> AuthoredSkill {
        let record = try JSONDecoder().decode(AuthoredSkill.self, from: data)
        if let source = record.source, ToolGroup(rawValue: source) == nil, AuthoredSkill.legacySources[source] == nil {
            throw SuperGemError("Неизвестный источник навыка.")
        }
        if let message = record.draft(id: "").validationMessage { throw SuperGemError(message) }
        _ = try SkillTool.parseUses(record.uses)
        return record
    }

    private func loadAuthoredSkills(into entries: inout [String: Entry], errors: inout [String]) {
        guard files.fileExists(atPath: authoredFolder.path) else { return }
        do {
            let folder = try SkillFolderFiles(directory).folder(".authored")
            for name in try folder.names() where name.hasSuffix(".json") && !name.hasPrefix(".") {
                let file = folder.url.appending(path: name, directoryHint: .notDirectory)
                let id = file.deletingPathExtension().lastPathComponent
                do {
                    guard id.hasPrefix(Self.authoredPrefix),
                          UUID(uuidString: String(id.dropFirst(Self.authoredPrefix.count))) != nil,
                          entries[id] == nil else { throw SuperGemError("Идентификатор навыка недоступен.") }
                    let record = try decodeAuthoredSkill(folder.read(name, limit: Self.authoredFileLimit))
                    entries[id] = authoredEntry(record, id: id, file: file)
                } catch {
                    errors.append("\(id) — \(error.localizedDescription)")
                }
            }
        } catch {
            errors.append(error.localizedDescription)
        }
    }

    private func authoredEntry(_ record: AuthoredSkill, id: String, file: URL) -> Entry {
        let draft = record.draft(id: id)
        let info = SkillInfo(id: id, title: record.title, summary: record.summary, servers: [],
                             artifactTool: nil, instant: false, isAuthored: true, cardSkillID: record.cardSkillID,
                             uses: draft.uses + (draft.source?.toolNames ?? []))
        return Entry(info: info, source: .authored(file), tool: nil, templateFile: nil, height: 0)
    }

    private func readEntry(_ source: SkillFolderFiles, manifestData snapshot: Data? = nil) throws -> Entry {
        let folder = source.url
        let id = folder.lastPathComponent
        guard Self.validIdentifier(id) else {
            throw SuperGemError("Идентификатор папки может содержать латинские буквы, цифры, дефис и подчёркивание.")
        }
        let manifestData = try snapshot ?? source.read("manifest.json", limit: 128 * 1024)
        guard let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
              let title = manifest["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let summary = manifest["description"] as? String, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 100, summary.count <= 240 else {
            throw SuperGemError("В manifest.json нужны название title и краткое описание description.")
        }
        let hasInstructions = try source.kind("skill.md") != nil
        if hasInstructions { try source.check("skill.md", limit: 128 * 1024) }
        let servers = try Self.parseServers(manifest["servers"])
        let tools = try SkillTool.parse(manifest["tools"], servers: servers)
        let uses = try SkillTool.parseUses(manifest["uses"])
        let example = try SkillExample.parse(manifest["example"])
        var tool: ToolSpec?
        var file: URL?
        var height: Double = 340
        var instant = false
        if let artifact = manifest["artifact"] {
            guard let config = artifact as? [String: Any], let name = config["tool"] as? String,
                  Self.validIdentifier(name),
                  let schema = config["schema"] as? [String: Any], schema["type"] as? String == "object" else {
                throw SuperGemError("У карточки должны быть tool, template и объектная schema.")
            }
            try SkillSchema.check(schema)
            if let value = config["instant"] {
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                    throw SuperGemError("Параметр instant должен быть true или false.")
                }
                instant = flag.boolValue
                if instant { try SkillSchema.validate([String: Any](), against: schema) }
            } else if (try? SkillSchema.validate([String: Any](), against: schema)) != nil {
                instant = bundledInstantDefault(id: id, tool: name)
            }
            if config["native"] as? String == "qr", id == "qr", name == "render_qr" {
                file = nil
            } else {
                guard let filename = config["template"] as? String, filename.hasSuffix(".html"),
                      Self.validIdentifier(String(filename.dropLast(5))) else {
                    throw SuperGemError("В карточке нужен HTML-шаблон.")
                }
                let templateFile = folder.appending(path: filename)
                try source.check(filename, limit: 512 * 1024)
                file = templateFile
            }
            tool = SkillCatalogSpecs.card(name: name, description: config["description"] as? String ?? summary,
                                          schema: schema, instant: instant)
            if let configuredHeight = config["height"] {
                guard let value = configuredHeight as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                      (180...720).contains(value.doubleValue) else {
                    throw SuperGemError("Высота карточки должна быть от 180 до 720.")
                }
                height = value.doubleValue
            }
        }
        guard hasInstructions || !servers.isEmpty || !tools.isEmpty || !uses.isEmpty || tool != nil else {
            throw SuperGemError("Добавь инструкции, инструменты, MCP-сервер или карточку навыка.")
        }
        var names = Self.reservedToolNames
        if let tool, !names.insert(tool.name).inserted {
            throw SuperGemError("Название инструмента «\(tool.name)» уже занято.")
        }
        for binding in tools {
            guard names.insert(binding.name).inserted else {
                throw SuperGemError("Название инструмента «\(binding.name)» уже занято.")
            }
            if binding.render == "self", tool == nil {
                throw SuperGemError("Для render: self нужна карточка навыка.")
            }
            if binding.render == id, binding.render != "self" {
                throw SuperGemError("Для карточки этого навыка используй render: self.")
            }
            if instant, binding.render != nil {
                throw SuperGemError("Карточка instant не поддерживает показ по результату инструмента.")
            }
        }
        return Entry(
            info: SkillInfo(id: id, title: title, summary: summary, servers: servers, artifactTool: tool?.name,
                            instant: instant, isAuthored: false, cardSkillID: nil, tools: tools, uses: uses, example: example),
            source: .folder(folder), tool: tool, templateFile: file, height: height
        )
    }

    // Existing Documents copies keep local edits when a bundled manifest gains this flag.
    private func bundledInstantDefault(id: String, tool: String) -> Bool {
        guard let bundledDirectory,
              let data = try? Data(contentsOf: bundledDirectory.appending(path: id).appending(path: "manifest.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let artifact = manifest["artifact"] as? [String: Any],
              artifact["tool"] as? String == tool else { return false }
        return artifact["instant"] as? Bool == true
    }

    private static func parseServers(_ source: Any?) throws -> [SkillServer] {
        guard let source else { return [] }
        guard let list = source as? [[String: Any]] else {
            throw SuperGemError("Поле servers должно быть списком MCP-серверов.")
        }
        var names: Set<String> = []
        return try list.map { item in
            guard let name = item["name"] as? String, validIdentifier(name), names.insert(name).inserted,
                  item["command"] == nil, item["args"] == nil, item["env"] == nil,
                  let address = item["url"] as? String, let url = URL(string: address),
                  validMCPEndpoint(url) else {
                throw SuperGemError("Укажите уникальное имя сервера MCP и адрес HTTPS или локальный HTTP на этом Mac.")
            }
            return SkillServer(name: name, url: url)
        }
    }

    private static func validIdentifier(_ text: String) -> Bool {
        SkillTool.validIdentifier(text)
    }

    private func openSkillFolder(_ folder: URL) throws -> SkillFolderFiles {
        let parent = folder.deletingLastPathComponent()
        guard parent.path == directory.path || parent.path == bundledDirectory?.path else {
            throw SuperGemError("Папка навыка находится вне выбранного каталога.")
        }
        return try SkillFolderFiles(parent).folder(folder.lastPathComponent)
    }
}
