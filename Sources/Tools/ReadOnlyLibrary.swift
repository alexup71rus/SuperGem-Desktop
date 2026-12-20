import CryptoKit
import Darwin
import Foundation

enum ReadOnlyLibrary {
    private static let textExtensions: Set<String> = [
        "", "txt", "md", "markdown", "csv", "tsv", "json", "jsonl", "xml", "html", "htm",
        "yaml", "yml", "org", "ini", "toml", "rst", "log", "text", "swift", "py", "js", "ts", "css", "sql"
    ]
    private static let documentExtensions: Set<String> = ["pdf", "xlsx"]
    private static let itemKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey
    ]
    private static let fileKeys: Set<URLResourceKey> = itemKeys.union([
        .fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
    ])
    private static let textLimit = 2_000_000
    private static let documentLimit = 32_000_000
    private static let listLimit = 60

    struct Result: Sendable {
        let json: String
        var openedSources: Set<String> = []
        var unavailableSources: Set<String> = []
    }

    struct UnavailableSource: LocalizedError {
        let id: String
        let name: String
        var errorDescription: String? {
            "Источник «\(name)» недоступен. Проверьте его в Finder или выберите заново."
        }
    }

    private struct Root {
        let original: URL
        let canonicalPath: [String]
    }

    private struct Target {
        let source: DocumentSource
        let components: [String]

        var path: String { ([source.id] + components).joined(separator: "/") }

        func child(_ component: String) -> Self {
            Self(source: source, components: components + [component])
        }

        func item(name: String, kind: DocumentSource.Kind) -> [String: String] {
            ["name": name, "kind": kind.rawValue, "path": path, "source": source.name]
        }

        var unavailable: UnavailableSource { UnavailableSource(id: source.id, name: source.name) }
    }

    private struct Entry {
        let url: URL
        let kind: DocumentSource.Kind
        var name: String { url.lastPathComponent }
    }

    static var defaultURL: URL {
        DesktopPaths.root.appendingPathComponent("Library", isDirectory: true)
    }

    static func createDefault(at url: URL = defaultURL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func bookmark(_ url: URL, kind: DocumentSource.Kind) throws -> (source: DocumentSource, location: String) {
        guard url.isFileURL else {
            throw SuperGemError("Не удалось получить доступ к источнику.")
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: itemKeys)
        guard info.isSymbolicLink != true, matches(kind, info: info) else {
            throw SuperGemError("Выберите папку или обычный файл в Finder.")
        }
        guard kind != .file || canRead(url) else {
            throw SuperGemError("Выберите текстовый файл, PDF или XLSX.")
        }
        let data = try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        let name = url.lastPathComponent.isEmpty ? "Выбранная папка" : url.lastPathComponent
        return (DocumentSource(id: "source-" + UUID().uuidString.lowercased(), name: name,
                               kind: kind, enabled: true, bookmark: data), canonical(url).path)
    }

    static func sourceLocations(_ sources: [DocumentSource], localURL: URL) -> [String: String] {
        var locations = [canonical(localURL).path: DocumentSource.localID]
        for source in sources where !source.isLocal && !Task.isCancelled {
            if let bookmark = source.bookmark, let location = try? resolvedBookmark(bookmark, allowStale: true) {
                locations[canonical(location).path] = source.id
            }
        }
        return locations
    }

    static func unavailableSources(_ sources: [DocumentSource], localURL: URL) -> Set<String> {
        var failed: Set<String> = []
        for source in sources where !Task.isCancelled {
            if (try? withSource(source, localURL: localURL) { _ in true }) == nil { failed.insert(source.id) }
        }
        return failed
    }

    static func execute(name: String, path: String, query: String, offset: Int, cursor: String,
                        sources: [DocumentSource], localURL: URL) throws -> Result {
        try Task.checkCancellation()
        guard offset >= 0 else { throw SuperGemError("offset должен быть неотрицательным.") }
        guard name == "library_list" || name == "library_read" || name == "library_search" else {
            throw SuperGemError("Неизвестный инструмент библиотеки.")
        }
        let target = try resolveTarget(path, sources: sources)
        if name == "library_search" {
            return try search(targets: target.map { [$0] } ?? sources.map { Target(source: $0, components: []) },
                              query: query, cursor: cursor, localURL: localURL)
        }
        if name == "library_list", target == nil {
            return try Result(json: listPage(sources.map {
                Target(source: $0, components: []).item(name: $0.name, kind: $0.kind)
            }, offset: offset))
        }
        guard let target else { throw SuperGemError("Укажите путь к файлу из списка источников.") }
        do {
            let json = try withSource(target.source, localURL: localURL) { root in
                let url = try selection(root, target: target)
                if name == "library_read" { return try read(url, root: root, target: target, offset: offset) }
                if try url.resourceValues(forKeys: itemKeys).isRegularFile == true {
                    let displayName = target.components.last ?? target.source.name
                    return try listPage([target.item(name: displayName, kind: .file)], offset: offset)
                }
                let directory = try children(url, root: root, target: target)
                let entries = directory.entries.map { target.child($0.name).item(name: $0.name, kind: $0.kind) }
                return try listPage(entries, offset: offset, unreadable: directory.unreadable)
            }
            return Result(json: json, openedSources: [target.source.id])
        } catch let error as UnavailableSource { throw error }
        catch is CancellationError { throw CancellationError() }
        catch let error as SuperGemError { throw error }
        catch {
            if target.components.isEmpty { throw target.unavailable }
            throw SuperGemError("Не удалось открыть выбранный путь. Проверьте, что он доступен в Finder.")
        }
    }

    private static func resolveTarget(_ path: String, sources: [DocumentSource]) throws -> Target? {
        if path.isEmpty || path == "." { return nil }
        guard path.utf8.count <= 8_192 else { throw SuperGemError("Путь к файлу слишком длинный.") }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy(validComponent), let first = parts.first else {
            throw SuperGemError("Укажите относительный путь из списка источников.")
        }
        if let source = sources.first(where: { $0.id == first }) {
            return Target(source: source, components: Array(parts.dropFirst()))
        }
        // Earlier messages may still contain relative paths from the original single-folder library.
        let isSourceID = first.hasPrefix("source-") && UUID(uuidString: String(first.dropFirst("source-".count))) != nil
        guard first != DocumentSource.localID, !isSourceID, let source = sources.first else {
            throw SuperGemError("Источник отключён или удалён. Запросите список доступных источников.")
        }
        return Target(source: source, components: parts)
    }

    private static func validComponent(_ component: String) -> Bool {
        !component.isEmpty && !component.hasPrefix(".") && !component.contains("\u{0000}") && !component.contains("/")
    }

    private static func canonical(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    private static func resolvedBookmark(_ bookmark: Data, allowStale: Bool = false) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard url.isFileURL, !stale || allowStale else { throw SuperGemError("Доступ к источнику истёк.") }
        return url
    }

    private static func matches(_ kind: DocumentSource.Kind, info: URLResourceValues) -> Bool {
        kind == .folder ? info.isDirectory == true : info.isRegularFile == true
    }

    private static func withSource<T>(_ source: DocumentSource, localURL: URL, body: (Root) throws -> T) throws -> T {
        try Task.checkCancellation()
        let failure = UnavailableSource(id: source.id, name: source.name)
        let url: URL
        var scoped = false
        if source.isLocal {
            do { try createDefault(at: localURL) } catch { throw failure }
            url = localURL
        } else {
            guard let bookmark = source.bookmark, let resolved = try? resolvedBookmark(bookmark) else { throw failure }
            url = resolved
            scoped = url.startAccessingSecurityScopedResource()
        }
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let info = try? url.resourceValues(forKeys: itemKeys),
              info.isSymbolicLink != true, matches(source.kind, info: info) else { throw failure }
        return try body(Root(original: url, canonicalPath: canonical(url).pathComponents))
    }

    private static func selection(_ root: Root, target: Target) throws -> URL {
        guard target.source.kind != .file || target.components.isEmpty else {
            throw SuperGemError("Этот источник содержит один файл.")
        }
        let url = try target.components.reduce(root.original) { parent, component in
            let child = parent.appendingPathComponent(component)
            let info = try child.resourceValues(forKeys: itemKeys)
            guard info.isSymbolicLink != true, info.isPackage != true else {
                throw SuperGemError("Этот путь недоступен для чтения.")
            }
            return child
        }
        try checkPhysicalPath(url, root: root, target: target)
        return url
    }

    private static func checkPhysicalPath(_ url: URL, root: Root, target: Target) throws {
        guard canonical(url).pathComponents == root.canonicalPath + target.components else {
            throw SuperGemError("Этот путь недоступен для чтения.")
        }
    }

    private static func coordinated<T>(_ url: URL, options: NSFileCoordinator.ReadingOptions,
                                       body: (URL) throws -> T) throws -> T {
        try Task.checkCancellation()
        var result: Swift.Result<T, Error>?
        var error: NSError?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: options, error: &error) { url in
            result = Swift.Result {
                try Task.checkCancellation()
                return try body(url)
            }
        }
        if let error { throw error }
        guard let result else { throw SuperGemError("Не удалось открыть источник.") }
        return try result.get()
    }

    private static func children(_ url: URL, root: Root, target: Target) throws -> (entries: [Entry], unreadable: Int) {
        try coordinated(url, options: [.immediatelyAvailableMetadataOnly, .withoutChanges]) { coordinatedURL in
            try checkPhysicalPath(coordinatedURL, root: root, target: target)
            let urls = try FileManager.default.contentsOfDirectory(
                at: coordinatedURL, includingPropertiesForKeys: Array(itemKeys), options: [.skipsHiddenFiles]
            )
            var unreadable = 0
            let entries: [Entry] = try urls.compactMap { child in
                try Task.checkCancellation()
                guard validComponent(child.lastPathComponent) else { return nil }
                guard let info = try? child.resourceValues(forKeys: itemKeys) else {
                    unreadable += 1
                    return nil
                }
                guard info.isSymbolicLink != true, info.isPackage != true else { return nil }
                if info.isDirectory == true { return Entry(url: child, kind: .folder) }
                if info.isRegularFile == true { return Entry(url: child, kind: .file) }
                return nil
            }.sorted { ordered($0.name, before: $1.name) }
            return (entries, unreadable)
        }
    }

    private static func ordered(_ lhs: String, before rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    private static func listPage(_ entries: [[String: String]], offset: Int, unreadable: Int = 0) throws -> String {
        let start = min(entries.count, offset)
        let page = Array(entries.dropFirst(start).prefix(listLimit))
        let end = start + page.count
        return try toolJSON(["entries": page, "next_offset": end < entries.count ? end as Any : NSNull(),
                             "truncated": end < entries.count, "skipped_unreadable_items": unreadable])
    }

    private static func canRead(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return textExtensions.contains(ext) || documentExtensions.contains(ext)
    }

    private static func canSearchLocally(_ url: URL, info: URLResourceValues) throws -> Bool {
        if info.isUbiquitousItem == true && info.ubiquitousItemDownloadingStatus != .current { return false }
        // File Provider items may use APFS dataless files without iCloud URL metadata.
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { throw SuperGemError("Файл недоступен.") }
        return metadata.st_flags & UInt32(SF_DATALESS) == 0
    }

    private static func text(_ url: URL, root: Root, target: Target, isSearch: Bool) throws -> (contents: String, omittedPDFPages: Int) {
        guard canRead(url) else { throw SuperGemError("Поддерживаются текстовые файлы, PDF и XLSX.") }
        let extensionType = url.pathExtension.lowercased()
        let isDocument = documentExtensions.contains(extensionType)
        let limit = isDocument ? documentLimit : textLimit
        return try coordinated(url, options: [.withoutChanges]) { file in
            try checkPhysicalPath(file, root: root, target: target)
            let info = try file.resourceValues(forKeys: fileKeys)
            guard info.isRegularFile == true, info.isSymbolicLink != true else {
                throw SuperGemError("Укажите обычный файл.")
            }
            guard (info.fileSize ?? 0) <= limit else {
                throw SuperGemError(isDocument ? "Файл больше 32 МБ." : "Текстовый файл больше 2 МБ.")
            }
            if isDocument {
                let attachment = try Attachment.read(file, recognizeScannedPDF: !isSearch)
                return (attachment.text, attachment.omittedPDFPages)
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw SuperGemError("Текстовый файл больше 2 МБ.") }
            let encoding: String.Encoding = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) ? .utf16 : .utf8
            guard let text = String(data: data, encoding: encoding), !text.contains("\0") else {
                throw SuperGemError("Поддерживается текст в UTF-8 или UTF-16 с BOM.")
            }
            return (text, 0)
        }
    }

    private static func read(_ url: URL, root: Root, target: Target, offset: Int) throws -> String {
        let contents = try text(url, root: root, target: target, isSearch: false).contents
        let start = min(contents.count, offset)
        let remaining = contents.dropFirst(start)
        let page = remaining.prefix(6_000)
        let end = start + page.count
        let hasNext = page.endIndex < remaining.endIndex
        return try toolJSON(["path": target.path, "source": target.source.name, "text": String(page),
                             "next_offset": hasNext ? end as Any : NSNull(), "truncated": hasNext])
    }

    private struct Position: Codable {
        let source: String
        let components: [String]
        let line: Int

        init(_ target: Target, line: Int = 0) {
            source = target.source.id
            components = target.components
            self.line = line
        }
    }

    private struct Cursor: Codable {
        let signature: String
        let position: Position
    }

    private static func search(targets: [Target], query: String, cursor: String, localURL: URL) throws -> Result {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, query.utf8.count <= 1024 else {
            throw SuperGemError("Укажите искомый текст длиной до 1024 байт.")
        }
        let scope = try JSONEncoder().encode([query] + targets.map(\.path))
        let signature = Data(SHA256.hash(data: scope)).base64EncodedString()
        var startingIndex = 0
        var resume: Position?
        if !cursor.isEmpty {
            guard cursor.utf8.count <= 16_384, let data = Data(base64Encoded: cursor),
                  let decoded = try? JSONDecoder().decode(Cursor.self, from: data), decoded.signature == signature,
                  let index = targets.firstIndex(where: { $0.source.id == decoded.position.source }),
                  decoded.position.components.starts(with: targets[index].components),
                  decoded.position.components.allSatisfy(validComponent), decoded.position.line >= 0 else {
                throw SuperGemError("Указатель поиска недействителен. Запустите поиск без cursor.")
            }
            startingIndex = index
            resume = decoded.position
        }

        var search = SearchPage(query: query, resume: resume)
        var opened: Set<String> = []
        var unavailable: Set<String> = []
        var problems: [[String: String]] = []
        for target in targets.dropFirst(startingIndex) {
            try Task.checkCancellation()
            do {
                try withSource(target.source, localURL: localURL) { root in
                    let url = try selection(root, target: target)
                    let kind: DocumentSource.Kind = try url.resourceValues(forKeys: itemKeys).isDirectory == true ? .folder : .file
                    try search.visit(url, kind: kind, root: root, target: target, isTop: true)
                }
                opened.insert(target.source.id)
            } catch is CancellationError { throw CancellationError() }
            catch {
                if error is UnavailableSource || target.components.isEmpty { unavailable.insert(target.source.id) }
                problems.append(["source": target.source.name, "path": target.path,
                                 "message": "Не удалось открыть. Проверьте доступ в Finder."])
            }
            if search.next != nil { break }
            search.resume = nil
        }

        let next = try search.next.map {
            try JSONEncoder().encode(Cursor(signature: signature, position: $0)).base64EncodedString()
        }
        var response: [String: Any] = [
            "matches": search.matches, "next_cursor": next.map { $0 as Any } ?? NSNull(), "truncated": next != nil,
            "skipped_cloud_files": search.skippedCloud, "skipped_unreadable_items": search.skippedUnreadable,
            "skipped_pdf_scan_pages": search.skippedPDFPages,
            "partial": next != nil || search.skippedCloud > 0 || search.skippedUnreadable > 0
                || search.skippedPDFPages > 0 || !problems.isEmpty
        ]
        if !problems.isEmpty { response["unavailable"] = problems }
        return try Result(json: toolJSON(response), openedSources: opened, unavailableSources: unavailable)
    }

    private struct SearchPage {
        var query: String
        var resume: Position?
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        var next: Position?
        var matches: [[String: Any]] = []
        var skippedCloud = 0
        var skippedUnreadable = 0
        var skippedPDFPages = 0
        private var visited = 0
        private var bytes = 0
        private let entryLimit = 1_000
        private let byteLimit = 16_000_000
        private let matchLimit = 12

        mutating func visit(_ url: URL, kind: DocumentSource.Kind, root: Root, target: Target, isTop: Bool = false) throws {
            try Task.checkCancellation()
            let components = target.components
            let position = resume
            let resumeParts = position?.components ?? []
            let before = position != nil && components.lexicographicallyPrecedes(resumeParts, by: ordered)
            if before && !resumeParts.starts(with: components) { return }
            if !before {
                if visited > 0 && (visited >= entryLimit || bytes >= byteLimit || ContinuousClock.now >= deadline || matches.count >= matchLimit) {
                    next = Position(target)
                    return
                }
                visited += 1
            }
            if kind == .file {
                guard !before else { return }
                let firstLine = position.flatMap { $0.components == components ? $0.line : nil } ?? 0
                try visitFile(url, root: root, target: target, firstLine: firstLine)
                return
            }
            do {
                let directory = try children(url, root: root, target: target)
                skippedUnreadable += directory.unreadable
                for entry in directory.entries {
                    try visit(entry.url, kind: entry.kind, root: root, target: target.child(entry.name))
                    if next != nil { break }
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                if isTop { throw error }
                skippedUnreadable += 1
            }
        }

        private mutating func visitFile(_ url: URL, root: Root, target: Target, firstLine: Int) throws {
            let name = target.components.last ?? target.source.name
            if firstLine == 0, name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                matches.append(["path": target.path, "source": target.source.name, "kind": "name", "text": name])
                if matches.count == matchLimit {
                    if canRead(url) { next = Position(target, line: 1) }
                    return
                }
            }
            guard canRead(url) else { return }
            do {
                let metadata = try url.resourceValues(forKeys: fileKeys)
                guard try canSearchLocally(url, info: metadata) else {
                    skippedCloud += 1
                    return
                }
                let size = max(0, metadata.fileSize ?? 0)
                guard size <= (documentExtensions.contains(url.pathExtension.lowercased()) ? documentLimit : textLimit) else {
                    skippedUnreadable += 1
                    return
                }
                bytes += size
                let extraction = try autoreleasepool { try text(url, root: root, target: target, isSearch: true) }
                skippedPDFPages += extraction.omittedPDFPages
                let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
                let query = query
                let budget = matchLimit - matches.count
                var fileMatches: [[String: Any]] = []
                var nextLine: Int?
                var line = 0
                extraction.contents.enumerateLines { value, stop in
                    line += 1
                    if Task.isCancelled { stop = true; return }
                    guard line >= firstLine, let range = value.range(of: query, options: options) else { return }
                    let snippet = String(value[..<range.lowerBound].suffix(75)) + String(value[range.lowerBound...].prefix(175))
                    fileMatches.append(["path": target.path, "source": target.source.name, "kind": "content",
                                        "line": line, "text": snippet])
                    if fileMatches.count == budget {
                        nextLine = line + 1
                        stop = true
                    }
                }
                try Task.checkCancellation()
                matches.append(contentsOf: fileMatches)
                if let nextLine { next = Position(target, line: nextLine) }
            } catch is CancellationError { throw CancellationError() }
            catch { skippedUnreadable += 1 }
        }
    }
}
