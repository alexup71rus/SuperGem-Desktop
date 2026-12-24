import Foundation

enum HuggingFace {
    static func validRepository(_ repository: String) -> Bool {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && part.utf8.count <= 96
                && part.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                    || (97...122).contains($0) || [45, 46, 95].contains($0) }
        }
    }

    static func validAssetPath(_ path: String) -> Bool {
        path.lowercased().hasSuffix(".gguf") && !path.contains("\\")
            && path.rangeOfCharacter(from: .controlCharacters) == nil
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
    }

    private struct Repository: Decodable { let id: String }
    private struct Metadata: Decodable {
        struct GGUF: Decodable { let architecture: String? }
        let gguf: GGUF?
        struct Entry: Decodable {
            struct LFS: Decodable {
                let sha256: String
                let size: Int64
                var isValid: Bool {
                    size > 0 && size < 1_000_000_000_000 && sha256.utf8.count == 64
                        && sha256.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
                }
            }
            let rfilename: String
            let lfs: LFS?
        }
        let siblings: [Entry]
    }

    static func search(_ query: String, session: URLSession = .shared) async throws -> [String] {
        let url = URL(string: "https://huggingface.co/api/models")!.appending(queryItems: [
            .init(name: "search", value: query), .init(name: "filter", value: "gguf"),
            .init(name: "limit", value: "25"), .init(name: "sort", value: "downloads"),
            .init(name: "direction", value: "-1")
        ])
        let repositories = try await fetch([Repository].self, from: url, session: session).map(\.id)
            .filter(validRepository)
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }
        let known = ModelFile.knownModels.filter { file in
            let name = (file.title + " " + file.repo).lowercased()
            return !file.isLiteRT && (repositories.contains(file.repo) || (!words.isEmpty && words.allSatisfy { name.contains($0) }))
        }
        var seen = Set<String>()
        let promoted = known.map(\.repo).filter { seen.insert($0).inserted }
        return promoted + repositories.filter { seen.insert($0).inserted }
    }

    static func files(_ repository: String, session: URLSession = .shared) async throws -> [ModelFile] {
        guard validRepository(repository) else { throw SuperGemError("Укажите репозиторий в формате автор/модель.") }
        let url = URL(string: "https://huggingface.co/api/models")!.appending(path: repository)
            .appending(queryItems: [.init(name: "blobs", value: "true")])
        let metadata = try await fetch(Metadata.self, from: url, session: session)
        let knownRepository = ModelFile.featured.first { $0.repo.caseInsensitiveCompare(repository) == .orderedSame }
        if let architecture = metadata.gguf?.architecture, !architecture.isEmpty,
           architecture != "deepseek2", ModelFamily.localFamily(architecture: architecture) == nil,
           !(architecture == "llama" && knownRepository?.family == .joyCaption) {
            throw LocalEngineError.unsupported
        }
        let candidates = metadata.siblings.filter { entry in
            let name = entry.rfilename.lowercased()
            return validAssetPath(name) && !name.contains("-of-") && !name.contains("lora")
                && !name.contains("adapter")
                && !name.hasPrefix("mtp/") && !name.contains("mtp-") && !name.contains("-mtp.")
                && entry.lfs?.isValid == true
        }
        let projectorEntries = candidates.filter { $0.rfilename.lowercased().contains("mmproj") }
        var seen = Set<String>()
        return candidates.compactMap { entry -> ModelFile? in
            let name = entry.rfilename.lowercased()
            guard !name.contains("mmproj"), let lfs = entry.lfs, seen.insert(lfs.sha256.lowercased()).inserted else { return nil }
            if let known = ModelFile.knownModels.first(where: { $0.sha256 == lfs.sha256.lowercased() }) {
                return known.isLiteRT ? nil : known
            }
            let title = String((entry.rfilename as NSString).lastPathComponent.dropLast(5))
            let family = ModelFile.guess(repository + "/" + name)
            let projector = knownRepository?.projector ?? searchProjector(projectorEntries, repository: repository, family: family)
            return .init(title: title, repo: repository, file: entry.rfilename, size: lfs.size,
                         sha256: lfs.sha256.lowercased(), family: family, projector: projector)
        }.sorted {
            let priority = ($0.file.localizedCaseInsensitiveContains("Q4_K_M"), $1.file.localizedCaseInsensitiveContains("Q4_K_M"))
            return priority.0 == priority.1 ? $0.size < $1.size : priority.0
        }
    }

    private static func searchProjector(_ entries: [Metadata.Entry], repository: String, family: ModelFamily) -> ModelProjector? {
        let repo = repository.lowercased()
        guard (family == .lfm3 && repo.contains("lfm3-vl") || family == .gemma4 || family == .qwen35) else { return nil }
        // Only choose recognized projector variants from a single-model repository.
        let preferred = family == .lfm3 ? ["-q8_0.gguf", "-f16.gguf", "-bf16.gguf"] : ["-f16.gguf", "-bf16.gguf"]
        for suffix in preferred {
            let matching = entries.filter { $0.rfilename.lowercased().hasSuffix(suffix) }
            guard matching.count == 1, let entry = matching.first, let lfs = entry.lfs else { continue }
            return ModelProjector(file: entry.rfilename, size: lfs.size, sha256: lfs.sha256.lowercased())
        }
        return nil
    }

    private static func fetch<T: Decodable>(_ type: T.Type, from url: URL, session: URLSession) async throws -> T {
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw SuperGemError("Не удалось получить каталог Hugging Face.")
        }
        return try JSONDecoder().decode(type, from: data)
    }
}

private enum TransferError: LocalizedError {
    case http(Int)
    case badRange
    case incomplete
    case rangeIgnored

    var canRetry: Bool {
        switch self {
        case .http(let code): return code == 408 || code == 429 || (500...599).contains(code)
        case .incomplete: return true
        case .badRange, .rangeIgnored: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .http(let code): return "Не удалось скачать файл с Hugging Face (HTTP \(code))."
        case .badRange, .rangeIgnored: return "Сервер вернул неверный диапазон файла. Обновите результаты поиска."
        case .incomplete: return "Соединение прервалось до окончания загрузки. Попробуйте ещё раз."
        }
    }
}

final class AssetTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let output: FileHandle
    private let size: Int64
    private let start: Int64
    private let update: @Sendable (Int64) -> Void
    private var completion: CheckedContinuation<Void, Error>?
    private var written: Int64
    private var lastUpdate: Int64
    private var failure: Error?
    private var responseEnd: Int64 = 0

    init(output: FileHandle, size: Int64, offset: Int64, update: @escaping @Sendable (Int64) -> Void) {
        self.output = output
        self.size = size
        start = offset
        written = offset
        lastUpdate = offset
        self.update = update
    }

    static func fetch(from url: URL, size: Int64, to partial: URL, offset: Int64,
                      configuration: URLSessionConfiguration = .ephemeral,
                      update: @escaping @Sendable (Int64) -> Void) async throws {
        if let values = try? partial.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw SuperGemError("Путь к файлу загрузки уже занят.")
            }
        } else if offset != 0 || !FileManager.default.createFile(atPath: partial.path, contents: nil) {
            throw SuperGemError("Не удалось создать файл загрузки.")
        }
        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }
        if offset == 0 { try output.truncate(atOffset: 0) }
        try output.seek(toOffset: UInt64(offset))
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 600
        configuration.urlCache = nil
        var stalled = 0
        var restarted = false
        while true {
            try Task.checkCancellation()
            let offset = Int64(try output.offset())
            if offset == size { return }
            do {
                let transfer = AssetTransfer(output: output, size: size, offset: offset, update: update)
                try await transfer.fetchRange(url, configuration: configuration)
                stalled = 0
            } catch TransferError.rangeIgnored where !restarted {
                try Task.checkCancellation()
                try output.truncate(atOffset: 0)
                try output.seek(toOffset: 0)
                update(0)
                restarted = true
                stalled = 0
            } catch {
                try Task.checkCancellation()
                guard shouldRetry(error) else { throw error }
                if Int64(try output.offset()) > offset { stalled = 0 } else { stalled += 1 }
                guard stalled < 4 else { throw error }
                try await Task.sleep(for: .milliseconds(stalled == 0 ? 150 : 600 * stalled))
            }
        }
    }

    private static func shouldRetry(_ error: Error) -> Bool {
        if let transfer = error as? TransferError { return transfer.canRetry }
        let network = error as NSError
        guard network.domain == NSURLErrorDomain else { return false }
        return [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed].contains(URLError.Code(rawValue: network.code))
    }

    // Each attempt resumes at the last byte written. Delegate callbacks serialize disk access.
    private func fetchRange(_ url: URL, configuration: URLSessionConfiguration) async throws {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: rangeRequest(URLRequest(url: url)))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending in
                session.delegateQueue.addOperation { [self] in
                    completion = pending
                    if task.state == .canceling || task.state == .completed {
                        completion = nil
                        pending.resume(throwing: CancellationError())
                    } else { task.resume() }
                }
            }
        } onCancel: {
            session.delegateQueue.addOperation { task.cancel() }
        }
    }

    private func rangeRequest(_ original: URLRequest) -> URLRequest {
        var request = original
        if start > 0 { request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range") }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? rangeRequest(request) : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = URLError(.badServerResponse)
            completionHandler(.cancel)
            return
        }
        do { responseEnd = try Self.responseEnd(http, offset: start, size: size) }
        catch { failure = error }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    static func responseEnd(_ response: HTTPURLResponse, offset: Int64, size: Int64) throws -> Int64 {
        let status = response.statusCode
        if status == 416 { throw TransferError.badRange }
        guard status == 200 || status == 206 else { throw TransferError.http(status) }
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity" else { throw TransferError.badRange }
        let range = response.value(forHTTPHeaderField: "Content-Range")
        let length = response.expectedContentLength
        if status == 200 {
            guard range == nil, length < 0 || length == size else { throw TransferError.badRange }
            guard offset == 0 else { throw TransferError.rangeIgnored }
            return size
        }
        guard let range, range.lowercased().hasPrefix("bytes ") else { throw TransferError.badRange }
        let parts = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, Int64(parts[1]) == size else { throw TransferError.badRange }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, Int64(bounds[0]) == offset,
              let last = Int64(bounds[1]), (offset..<size).contains(last),
              length < 0 || length == last - offset + 1 else { throw TransferError.badRange }
        return last + 1
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard Int64(data.count) <= responseEnd - written else {
            failure = TransferError.badRange
            dataTask.cancel()
            return
        }
        do {
            try output.write(contentsOf: data)
            written += Int64(data.count)
            if written - lastUpdate >= 512_000 || written == size {
                lastUpdate = written
                update(written)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let completion else { return }
        self.completion = nil
        if let error = failure ?? error {
            completion.resume(throwing: error)
        } else if written == responseEnd {
            completion.resume()
        } else {
            completion.resume(throwing: TransferError.incomplete)
        }
    }
}
