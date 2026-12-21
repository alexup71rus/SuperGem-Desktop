import Foundation

struct ChatSnapshot {
    var items: [ChatItem]
    var contextStart: Int
    var currentScope: String
    var memory: ContextMemory
    var usage: Int
    var generating: Bool

    mutating func markInterrupted() {
        guard generating, let index = items.indices.last, !items[index].user else { return }
        items[index].status = nil
        items[index].isReasoning = false
        items[index].markInterrupted(.closed)
        for activity in items[index].activities.indices where items[index].activities[activity].result.isEmpty {
            items[index].activities[activity].failed = true
            items[index].activities[activity].result = "Выполнение прервано."
        }
        generating = false
    }
}

final class ChatStore: @unchecked Sendable {
    private struct Row: Codable {
        var item: ChatItem
        let photos: [UUID]
    }

    private struct Manifest: Codable {
        var version = 1
        var rows: [UUID]
        var contextStart: Int
        var currentScope: String
        var memory: ContextMemory
        var usage: Int
        var generating: Bool
    }

    private let directory: URL
    private let queue = DispatchQueue(label: "SuperGem.chat-history", qos: .utility)
    // Access only on queue.
    private var manifest: Manifest?
    private var firstUncommittedRow: Int?
    private var loadFailed = false

    init(directory: URL = DesktopPaths.root.appending(path: "ChatHistory", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    func load() throws -> ChatSnapshot? {
        try queue.sync {
            do {
                let decoder = PropertyListDecoder()
                let data: Data
                do {
                    data = try Data(contentsOf: indexURL)
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    pruneOrphans(rows: [], photos: [])
                    return nil
                }
                let index = try decoder.decode(Manifest.self, from: data)
                guard index.version == 1, index.rows.count.isMultiple(of: 2),
                      index.contextStart >= 0, index.contextStart <= index.rows.count,
                      index.contextStart.isMultiple(of: 2),
                      (index.contextStart...index.rows.count).contains(index.memory.start),
                      index.memory.start.isMultiple(of: 2) else {
                    throw SuperGemError("История чата сохранена в неподдерживаемом формате.")
                }
                var retainedPhotos = Set<UUID>()
                let rows = try index.rows.enumerated().map { position, row in
                    let data = try Data(contentsOf: rowURL(row), options: .mappedIfSafe)
                    var stored = try decoder.decode(Row.self, from: data)
                    guard stored.item.user == position.isMultiple(of: 2) else {
                        throw SuperGemError("Повреждена запись истории чата.")
                    }
                    let photos = Set(stored.photos)
                    for attachmentIndex in stored.item.attachments.indices {
                        let id = stored.item.attachments[attachmentIndex].id
                        if photos.contains(id) {
                            stored.item.attachments[attachmentIndex].jpeg = try Data(contentsOf: photoURL(id),
                                                                                     options: .alwaysMapped)
                        }
                    }
                    retainedPhotos.formUnion(photos)
                    return stored.item
                }
                manifest = index
                pruneOrphans(rows: Set(index.rows), photos: retainedPhotos)
                var result = ChatSnapshot(items: rows, contextStart: index.contextStart,
                                          currentScope: index.currentScope, memory: index.memory,
                                          usage: index.usage, generating: index.generating)
                result.markInterrupted()
                if index.generating, !result.generating, let last = rows.indices.last {
                    firstUncommittedRow = min(last, firstUncommittedRow ?? last)
                }
                return result
            } catch {
                loadFailed = true
                throw error
            }
        }
    }

    func save(_ snapshot: ChatSnapshot, changedFrom row: Int,
              completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async { completion(Result { try self.commit(snapshot, changedFrom: row) }) }
    }

    private func commit(_ snapshot: ChatSnapshot, changedFrom row: Int) throws {
        guard !loadFailed else { throw SuperGemError("Историю чата не удалось открыть.") }
        let first = min(row, firstUncommittedRow ?? row, manifest?.rows.count ?? 0)
        firstUncommittedRow = first
        try write(snapshot, from: first)
        firstUncommittedRow = nil
    }

    // Drain queued writes before a move or deletion. A recovered interrupted answer
    // and a failed checkpoint both leave a dirty row even when generation has stopped.
    func finishWrites(recovering snapshot: ChatSnapshot?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(with: Result {
                    guard let row = self.firstUncommittedRow, let snapshot else { return }
                    try self.commit(snapshot, changedFrom: row)
                })
            }
        }
    }

    func clear(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            let result = Result {
                do {
                    try FileManager.default.removeItem(at: self.directory)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // Clearing a new chat needs no disk write.
                }
                self.manifest = nil
                self.firstUncommittedRow = nil
                self.loadFailed = false
            }
            completion(result)
        }
    }

    private var indexURL: URL { directory.appending(path: "Index.plist") }

    private func rowURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".plist")
    }

    private func photoURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".jpeg")
    }

    private func pruneOrphans(rows: Set<UUID>, photos: Set<UUID>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            if (file.pathExtension == "plist" && !rows.contains(id)) || (file.pathExtension == "jpeg" && !photos.contains(id)) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func write(_ snapshot: ChatSnapshot, from changedRow: Int) throws {
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var privateDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try privateDirectory.setResourceValues(values)

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let options: Data.WritingOptions = [.atomic]
        let oldRows = manifest?.rows ?? []
        var rows = Array(oldRows.prefix(changedRow))
        var staged: [UUID] = []
        do {
            for var item in snapshot.items.dropFirst(changedRow) {
                var photos: [UUID] = []
                for attachmentIndex in item.attachments.indices {
                    guard let jpeg = item.attachments[attachmentIndex].jpeg else { continue }
                    let id = item.attachments[attachmentIndex].id
                    let url = photoURL(id)
                    if !FileManager.default.fileExists(atPath: url.path) {
                        try jpeg.write(to: url, options: options)
                    }
                    photos.append(id)
                    item.attachments[attachmentIndex].jpeg = nil
                }
                let id = UUID()
                staged.append(id)
                try encoder.encode(Row(item: item, photos: photos)).write(to: rowURL(id), options: options)
                rows.append(id)
            }
            let index = Manifest(rows: rows, contextStart: snapshot.contextStart, currentScope: snapshot.currentScope,
                                 memory: snapshot.memory, usage: snapshot.usage, generating: snapshot.generating)
            try encoder.encode(index).write(to: indexURL, options: options)
            manifest = index
        } catch {
            for id in staged { try? FileManager.default.removeItem(at: rowURL(id)) }
            throw error
        }
        for id in oldRows.dropFirst(changedRow) { try? FileManager.default.removeItem(at: rowURL(id)) }
    }
}
