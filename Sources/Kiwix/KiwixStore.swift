import KiwixBridge
import Foundation
import Combine


struct KiwixArchive: Codable, Identifiable {
    let id: UUID
    let book: KiwixBook?
    let title: String
    let size: Int64
    let indexed: Bool
    var enabled: Bool

    var source: String {
        if let book, !book.issue.isEmpty { return title + " · " + book.issue }
        return title
    }
}

struct KiwixResult: Codable, Identifiable {
    let archive: String
    let title: String
    let text: String
    var id: String { archive + "\n" + title }
}

struct KiwixResults: Codable {
    var results: [KiwixResult]
    var unavailable: [String]
}

@MainActor
final class KiwixStore: NSObject, ObservableObject {
    static let sessionID = "com.khodyrev.supergemdesktop.kiwix"
    static let shared = KiwixStore(directory: DesktopPaths.root.appending(path: "Kiwix", directoryHint: .isDirectory),
                                  defaults: .standard, background: false)

    @Published private(set) var archives: [KiwixArchive]
    @Published private(set) var status = ""
    @Published private(set) var progress: Double?
    @Published private(set) var currentTitle = ""
    @Published var error: String?
    var backgroundCompletion: (() -> Void)?
    var busy: Bool { !status.isEmpty }
    var canPause: Bool { task != nil && transfer?.phase == .running }
    var canContinue: Bool { transfer?.phase == .paused }
    var canCancel: Bool { job != nil && transfer?.phase != .pausing && operation?.isCancelled != true }
    var canResume: Bool { canContinue && transfer?.resumeData != nil }
    var transferNote: String? {
        guard canContinue else { return nil }
        return canResume ? nil : "Докачка недоступна. Архив загрузится заново."
    }
    var enabledCount: Int { archives.filter(\.enabled).count }

    private struct Transfer: Codable {
        enum Phase: String, Codable { case running, pausing, paused, verifying }

        let id: UUID
        let download: KiwixDownload
        var mirror = 0
        // Optional fields keep downloads started by earlier versions restorable.
        var attempt: UUID?
        var phase: Phase?
        var resumeData: Data?
        var received: Int64?
        var resuming: Bool?
        var taskDescription: String { (attempt ?? id).uuidString }
    }

    private let directory: URL
    private let defaults: UserDefaults
    private let background: Bool
    private var transfer: Transfer? {
        didSet {
            if let transfer { defaults.set(try? JSONEncoder().encode(transfer), forKey: "kiwix.transfer") }
            else { defaults.removeObject(forKey: "kiwix.transfer") }
        }
    }
    private var operation: Task<Void, Never>?
    private var task: URLSessionDownloadTask?
    private(set) var job: UUID?
    private lazy var session: URLSession = {
        let config: URLSessionConfiguration = background ? .background(withIdentifier: Self.sessionID) : .ephemeral
        config.timeoutIntervalForResource = 7 * 86400
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    init(directory: URL, defaults: UserDefaults, background: Bool = false) {
        self.directory = directory
        self.defaults = defaults
        self.background = background
        archives = defaults.data(forKey: "kiwix.archives").flatMap { try? JSONDecoder().decode([KiwixArchive].self, from: $0) } ?? []
        super.init()
        transfer = defaults.data(forKey: "kiwix.transfer")
            .flatMap { try? JSONDecoder().decode(Transfer.self, from: $0) }
            .flatMap { $0.download.size > 0 && $0.download.mirrors.indices.contains($0.mirror) ? $0 : nil }
        if let transfer, archives.contains(where: { $0.id == transfer.id }) { self.transfer = nil }
        if transfer == nil { defaults.removeObject(forKey: "kiwix.transfer") }
        cleanStagedFiles()
        if background || transfer != nil { reconnect() }
    }

    private func cleanStagedFiles() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "part" && file != transfer.map({ staging($0.id) }) {
            guard UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil else { continue }
            removeUnfinishedFile(file)
        }
    }

    private func reconnect() {
        if let transfer {
            job = transfer.id
            currentTitle = transfer.download.book.label
            if let file = completedFile(transfer.id) {
                verify(transfer, at: file)
            } else if transfer.phase == .paused {
                showPaused(transfer)
            } else {
                status = "Восстанавливаю загрузку…"
            }
        }
        guard background else { reconcile([]); return }
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor in
                self?.reconcile(tasks)
            }
        }
    }

    private func reconcile(_ tasks: [URLSessionTask]) {
        // A callback or a user action can replace the active attempt while the list is in flight.
        let pending = transfer.flatMap { item in
            tasks.compactMap { $0 as? URLSessionDownloadTask }.first {
                $0.taskDescription == item.taskDescription && $0.state != .completed && $0.state != .canceling
            }
        }
        for orphan in tasks where orphan.taskIdentifier != pending?.taskIdentifier &&
            orphan.taskIdentifier != task?.taskIdentifier && orphan.state != .canceling {
            orphan.cancel()
        }
        guard task == nil, operation == nil, var item = transfer else { return }
        if let file = completedFile(item.id) {
            pending?.cancel()
            verify(item, at: file)
        } else if item.phase == .paused {
            pending?.cancel()
        } else if let pending {
            task = pending
            if item.phase == .pausing {
                savePause(from: pending, for: item)
            } else {
                item.phase = .running
                transfer = item
                status = "Загружаю"
                progress = fraction(pending.countOfBytesReceived, of: item)
                if pending.state == .suspended { pending.resume() }
            }
        } else {
            savePaused(item, data: item.resumeData, received: item.received ?? 0)
        }
    }

    private func completedFile(_ id: UUID) -> URL? {
        for url in [staging(id), location(id)] {
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    private func removeUnfinishedFile(_ url: URL) {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            if self.error == nil {
                self.error = error.localizedDescription
            }
        }
    }

    private func releaseResumeData(_ data: Data?) {
        if let data, !data.isEmpty {
            // URLSession owns the temporary file referenced by its opaque token.
            session.downloadTask(withResumeData: data).cancel()
        }
    }

    private func fraction(_ received: Int64, of item: Transfer) -> Double {
        min(1, Double(max(0, received)) / Double(item.download.size))
    }

    private func showPaused(_ item: Transfer) {
        status = "Загрузка приостановлена"
        progress = item.received.flatMap { $0 > 0 && item.resumeData != nil ? fraction($0, of: item) : nil }
    }

    private func savePaused(_ item: Transfer, data: Data?, received: Int64) {
        var paused = item
        paused.phase = .paused
        paused.resumeData = data.flatMap { $0.isEmpty ? nil : $0 }
        paused.received = received
        task = nil
        transfer = paused
        showPaused(paused)
    }

    func pause() {
        guard canPause, let task, var item = transfer else { return }
        item.phase = .pausing
        item.received = task.countOfBytesReceived
        transfer = item
        status = "Сохраняю загрузку…"
        savePause(from: task, for: item)
    }

    private func savePause(from task: URLSessionDownloadTask, for item: Transfer) {
        let received = max(task.countOfBytesReceived, item.received ?? 0)
        let attempt = item.taskDescription
        task.cancel { [weak self] data in
            Task { @MainActor in
                guard let self, let current = self.transfer, current.taskDescription == attempt,
                      current.phase == .pausing, self.operation == nil else { return }
                self.savePaused(current, data: data, received: received)
            }
        }
    }

    func continueDownload() {
        guard canContinue, let item = transfer else { return }
        error = nil
        if let file = completedFile(item.id) {
            verify(item, at: file)
        } else {
            do {
                if item.resumeData == nil { try prepare(bytes: item.download.size) }
                begin(item, using: item.resumeData, restarting: item.resumeData == nil)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func location(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".zim") }
    private func staging(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".part") }

    private func prepare(bytes: Int64) throws {
        var url = directory
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try url.setResourceValues(attributes)
        if let free = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           bytes > free - 128_000_000 {
            throw SuperGemError("На Mac недостаточно места для этого архива.")
        }
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(archives), forKey: "kiwix.archives")
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = archives.firstIndex(where: { $0.id == id }) else { return }
        archives[index].enabled = enabled
        save()
    }

    func remove(_ archive: KiwixArchive) {
        do {
            let url = location(archive.id)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            archives.removeAll { $0.id == archive.id }
            save()
        } catch { self.error = error.localizedDescription }
    }

    func download(_ book: KiwixBook) {
        guard !busy, !archives.contains(where: { $0.book?.id == book.id }) else { return }
        let id = UUID()
        error = nil
        job = id
        currentTitle = book.label
        status = "Проверяю выпуск…"
        operation = Task {
            do {
                try Task.checkCancellation()
                try prepare(bytes: book.size)
                let download = try await KiwixCatalog.download(book)
                try Task.checkCancellation()
                guard job == id else { return }
                operation = nil
                begin(Transfer(id: id, download: download))
            } catch { finishOperation(id, error: error) }
        }
    }

    private func begin(_ item: Transfer, using resumeData: Data? = nil, restarting: Bool = false) {
        var next = item
        next.attempt = UUID()
        next.phase = .running
        next.resumeData = nil
        next.received = resumeData == nil ? nil : item.received
        next.resuming = resumeData != nil
        transfer = next
        if resumeData != nil { status = "Продолжаю загрузку" }
        else if restarting { status = "Загружаю заново" }
        else { status = next.mirror == 0 ? "Загружаю" : "Другое зеркало" }
        progress = fraction(next.received ?? 0, of: next)
        let downloadTask = resumeData.map(session.downloadTask(withResumeData:)) ??
            session.downloadTask(with: next.download.mirrors[next.mirror])
        downloadTask.taskDescription = next.taskDescription
        task = downloadTask
        downloadTask.resume()
    }

    private func retryMirror(_ item: Transfer, after failure: Error) {
        var next = item
        next.mirror += 1
        guard next.mirror < next.download.mirrors.count else { fail(failure); return }
        begin(next)
    }

    func cancel(ifCurrent expectedJob: UUID? = nil) {
        guard canCancel, expectedJob == nil || expectedJob == job else { return }
        error = nil
        if let operation {
            status = "Отменяю…"
            progress = nil
            operation.cancel()
            return
        }
        task?.cancel()
        releaseResumeData(transfer?.resumeData)
        finish()
    }

    private func finishOperation(_ id: UUID, error: Error) {
        guard job == id else { return }
        if !Task.isCancelled { self.error = error.localizedDescription }
        finish()
    }

    private func fail(_ failure: Error) {
        error = failure.localizedDescription
        finish()
    }

    private func finish() {
        if let job {
            removeUnfinishedFile(staging(job))
            if transfer?.id == job && !archives.contains(where: { $0.id == job }) {
                removeUnfinishedFile(location(job))
            }
        }
        job = nil
        task = nil
        operation = nil
        transfer = nil
        progress = nil
        status = ""
        currentTitle = ""
    }

    func importArchive(_ source: URL) {
        guard !busy else { return }
        guard source.pathExtension.lowercased() == "zim" else { error = "Выберите файл .zim."; return }
        let id = UUID()
        error = nil
        job = id
        currentTitle = source.lastPathComponent
        status = "Копирую архив…"
        let target = staging(id)
        operation = Task {
            let access = source.startAccessingSecurityScopedResource()
            defer { if access { source.stopAccessingSecurityScopedResource() } }
            do {
                try Task.checkCancellation()
                let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                try prepare(bytes: Int64(size))
                let copy = Task.detached(priority: .userInitiated) {
                    try Self.copy(source, to: target)
                    try Task.checkCancellation()
                    return try ZIMReader.inspect(target)
                }
                let info = try await withTaskCancellationHandler(operation: { try await copy.value }, onCancel: { copy.cancel() })
                try Task.checkCancellation()
                let actual = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                try install(id: id, from: target, info: info, size: Int64(actual), book: nil)
            } catch { finishOperation(id, error: error) }
        }
    }

    private nonisolated static func copy(_ source: URL, to target: URL) throws {
        var issue: NSError?
        var copied: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &issue) { url in
            copied = Result {
                let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
                    throw SuperGemError("Выберите обычный файл ZIM.")
                }
                try Task.checkCancellation()
                try FileManager.default.copyItem(at: url, to: target)
            }
        }
        if let issue { throw issue }
        guard let copied else { throw SuperGemError("Файл недоступен.") }
        try copied.get()
    }

    private func verify(_ item: Transfer, at url: URL) {
        var verifying = item
        verifying.phase = .verifying
        verifying.resumeData = nil
        transfer = verifying
        status = "Проверяю SHA-256…"
        task = nil
        progress = nil
        operation = Task {
            do {
                let check = Task.detached(priority: .userInitiated) {
                    try Self.checkFile(url, against: item.download)
                    return try ZIMReader.inspect(url)
                }
                let info = try await withTaskCancellationHandler(operation: { try await check.value }, onCancel: { check.cancel() })
                try Task.checkCancellation()
                try install(id: item.id, from: url, info: info, size: item.download.size, book: item.download.book)
            } catch { finishOperation(item.id, error: error) }
        }
    }

    nonisolated static func checkFile(_ url: URL, against download: KiwixDownload) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard try file.seekToEnd() == download.size else { throw SuperGemError("Архив скачан не полностью.") }
        guard try file.sha256FromStart() == download.digest else {
            throw SuperGemError("Контрольная сумма ZIM не совпала. Обновите каталог и повторите загрузку.")
        }
    }

    private func install(id: UUID, from source: URL, info: ZIMInfo, size: Int64, book: KiwixBook?) throws {
        guard job == id else { return }
        let title = book?.label ?? (info.title.isEmpty || info.title == id.uuidString ? currentTitle : info.title)
        let old = book.flatMap { new in archives.first { $0.book?.series == new.series } }
        if source != location(id) { try FileManager.default.moveItem(at: source, to: location(id)) }
        let archive = KiwixArchive(id: id, book: book, title: title, size: size, indexed: info.hasFullText, enabled: old?.enabled ?? true)
        archives.insert(archive, at: 0)
        save()
        if let old { remove(old) }
        finish()
    }

    nonisolated static func matchesTitle(_ title: String, terms: [Substring]) -> Bool {
        ZIMReader.matchesTitle(title, terms: terms)
    }

    func quiz(topic: String) async throws -> QuizDeck {
        let active = archives.filter(\.enabled).map { ($0, location($0.id)) }
        guard !active.isEmpty else { return QuizDeck(notice: "Нет включённых архивов Kiwix.") }
        let topics = topic.split(whereSeparator: { ",;\n".contains($0) })
            .map { String($0.prefix(128)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.prefix(8)
        let work = Task.detached(priority: .userInitiated) {
            var articles: [QuizDeck.Article] = []
            var alternatives: [String] = []
            for (archive, url) in active {
                try Task.checkCancellation()
                let source = archive.source
                if topics.isEmpty {
                    let hits = (try? SGZIMBridge.sample(url, limit: 12)) ?? []
                    articles += hits.map { .init(title: $0.title, text: $0.text, archive: source) }
                } else {
                    for topic in topics {
                        try Task.checkCancellation()
                        let hits = (try? ZIMReader.search(url, query: topic, limit: 2)) ?? []
                        articles += hits.map { .init(title: $0.title, text: $0.text, archive: source) }
                    }
                    if topics.count == 1, let query = topics.first, archive.indexed {
                        let related = (try? SGZIMBridge.search(url, query: query, focus: [], limit: 10)) ?? []
                        articles += related.map { .init(title: $0.title, text: $0.text, archive: source) }
                    }
                    if !articles.isEmpty && articles.count < 6 {
                        alternatives = (try? SGZIMBridge.sample(url, limit: 6).map(\.title)) ?? []
                    }
                }
                if articles.count >= 10 { break }
            }
            return QuizDeck.make(articles: articles, alternatives: alternatives)
        }
        let deck = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        try Task.checkCancellation()
        guard active.allSatisfy({ entry in archives.contains { $0.id == entry.0.id && $0.enabled } }) else {
            throw SuperGemError("Список справочников изменился. Откройте викторину заново.")
        }
        return deck
    }

    func search(_ query: String, question: String? = nil, section: String? = nil) async throws -> KiwixResults {
        let active = archives.filter(\.enabled).map { ($0, location($0.id)) }
        guard !active.isEmpty else { throw SuperGemError("Включите справочник в разделе Kiwix.") }
        guard !query.isEmpty, query.count <= 256 else { throw SuperGemError("Для поиска Kiwix нужны ключевые слова до 256 символов.") }
        let section = section.map { String($0.prefix(128)) }
        let search = Task.detached(priority: .userInitiated) {
            var results = KiwixResults(results: [], unavailable: [])
            var ranked: [(priority: Int, result: KiwixResult)] = []
            for (archive, url) in active {
                try Task.checkCancellation()
                do {
                    let hits = try ZIMReader.search(url, query: query, question: question, section: section, limit: 3)
                    for (rank, hit) in hits.enumerated() {
                        let priority = hit.match.rawValue + (hit.match == .fullText ? rank : 0)
                        let result = KiwixResult(archive: archive.source, title: String(hit.title.prefix(160)), text: hit.text)
                        ranked.append((priority, result))
                    }
                } catch {
                    try Task.checkCancellation()
                    results.unavailable.append(archive.title)
                }
            }
            if results.unavailable.count == active.count { throw SuperGemError("Не удалось открыть выбранные архивы Kiwix.") }
            var seen = Set<String>()
            var remaining = 1_850
            let best = ranked.map(\.priority).min()
            for (priority, hit) in ranked.sorted(by: { $0.priority < $1.priority }) {
                if let best, best < ZIMHit.Match.fullText.rawValue && priority != best { break }
                guard seen.insert(hit.id).inserted else { continue }
                let length = hit.title.count + hit.archive.count + hit.text.count
                if length > remaining && !results.results.isEmpty { continue }
                results.results.append(hit)
                remaining -= length
                if results.results.count == 3 { break }
            }
            return results
        }
        let results = try await withTaskCancellationHandler(operation: { try await search.value }, onCancel: { search.cancel() })
        try Task.checkCancellation()
        guard active.allSatisfy({ entry in archives.contains { $0.id == entry.0.id && $0.enabled } }) else {
            throw SuperGemError("Список справочников изменился. Повторите поиск.")
        }
        return results
    }
}

// The delegate runs on OperationQueue.main. Move the temporary file before
// returning. Background verification can then be resumed from the staged file.
extension KiwixStore: @preconcurrency URLSessionDownloadDelegate {
    private func accepts(_ incoming: URLSessionTask) -> Bool {
        guard let transfer, incoming.taskDescription == transfer.taskDescription, operation == nil else { return false }
        return task == nil || task?.taskIdentifier == incoming.taskIdentifier
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard accepts(downloadTask), let transfer else { return }
        guard let http = downloadTask.response as? HTTPURLResponse, [200, 206].contains(http.statusCode),
              http.url?.scheme == "https",
              (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(transfer.download.size) else {
            if (transfer.phase ?? .running) == .running && transfer.resuming != true {
                retryMirror(transfer, after: SuperGemError("Зеркала Kiwix не вернули полный архив. Повторите загрузку позже."))
            } else {
                savePaused(transfer, data: nil, received: 0)
            }
            return
        }
        do {
            let file = staging(transfer.id)
            try FileManager.default.moveItem(at: location, to: file)
            verify(transfer, at: file)
        } catch { fail(error) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard accepts(downloadTask), let transfer, transfer.phase == .running else { return }
        let fraction = fraction(totalBytesWritten, of: transfer)
        if abs(fraction - (progress ?? 0)) >= 0.0001 || fraction == 1 { progress = fraction }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        guard accepts(downloadTask), let transfer, transfer.phase == .running else { return }
        if transfer.resuming == true && fileOffset == 0 { status = "Загружаю заново" }
        progress = fraction(fileOffset, of: transfer)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, accepts(task), let transfer else { return }
        let failure = error as NSError
        let data = failure.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let received = max(task.countOfBytesReceived, transfer.received ?? 0)
        if let data, !data.isEmpty {
            if transfer.resumeData == nil { savePaused(transfer, data: data, received: received) }
            return
        }
        // The separate pause callback can still provide data after cancellation.
        guard transfer.phase != .pausing && transfer.phase != .paused else { return }
        let code = failure.domain == NSURLErrorDomain ? URLError.Code(rawValue: failure.code) : nil
        switch code {
        case .cancelled, .networkConnectionLost, .notConnectedToInternet, .timedOut, .dataNotAllowed:
            savePaused(transfer, data: nil, received: 0)
        default:
            if transfer.resuming == true { savePaused(transfer, data: nil, received: 0) }
            else { retryMirror(transfer, after: error) }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        backgroundCompletion?()
        backgroundCompletion = nil
    }
}
