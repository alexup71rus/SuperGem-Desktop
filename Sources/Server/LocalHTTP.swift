import Foundation
import Network

// Single-request HTTP/1.x connections. A client gets no information about
// models until it presents the key. Browser access and proxying are unsupported.
struct LocalRequest {
    typealias Failure = InferenceBridge.Failure

    static let maxHeader = 16 * 1024
    static let maxBody = 24 * 1024 * 1024
    static let separator = Data("\r\n\r\n".utf8)
    static let malformed = Failure(status: 400, code: "bad_request", message: "Invalid request.")
    static let tooLarge = Failure(status: 413, code: "request_too_large", message: "Request is too large.")
    static let unauthorized = Failure(status: 401, code: "unauthorized", message: "A valid server key is required.")
    static let busy = Failure(status: 429, code: "busy", message: "The model is busy. Please try again.")
    static let unavailable = Failure(status: 503, code: "unavailable", message: "The model is unavailable.")

    let length: Int
    let expectContinue: Bool
    var isList: Bool { length == 0 }

    init(header: Data, key: String) throws {
        guard header.count <= Self.maxHeader else { throw Self.tooLarge }
        guard let input = String(data: header, encoding: .utf8) else { throw Self.malformed }
        let lines = input.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard start.count == 3, start[2] == "HTTP/1.1" || start[2] == "HTTP/1.0" else { throw Self.malformed }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  !line.utf8.contains(where: { $0 < 32 && $0 != 9 || $0 == 127 }) else { throw Self.malformed }
            let name = line[..<colon].lowercased()
            guard name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  fields[name] == nil else { throw Self.malformed }
            fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard fields["origin"] == nil, fields["transfer-encoding"] == nil, fields["content-encoding"] == nil,
              fields["upgrade"] == nil else { throw Self.malformed }
        guard let auth = fields["authorization"], auth.lowercased().hasPrefix("bearer "),
              key.utf8.count == 64, String(auth.dropFirst(7)) == key else { throw Self.unauthorized }
        let bytes = fields["content-length"] ?? "0"
        guard bytes.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int(bytes) else { throw Self.malformed }
        guard length <= Self.maxBody else { throw Self.tooLarge }
        self.length = length
        expectContinue = fields["expect"]?.lowercased() == "100-continue"
        switch (start[0], start[1]) {
        case ("GET", "/v1/models"), ("GET", "/v1/models/"):
            guard length == 0 else { throw Self.malformed }
        case ("POST", "/v1/chat/completions"), ("POST", "/v1/chat/completions/"):
            guard length > 0 else { throw Self.malformed }
            guard fields["content-type"]?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "application/json" else {
                throw Failure(status: 415, code: "unsupported_media_type", message: "Send application/json.")
            }
        default:
            throw Failure(status: 404, code: "not_found", message: "Unknown endpoint.")
        }
    }
}

@MainActor
final class LocalHTTPServer {
    private let listener: NWListener
    private let address: LocalAddress
    private let key: String
    private let resolve: @MainActor (Bool) throws -> InferenceBridge
    private var connections: [UUID: LocalHTTPClient] = [:]
    private var generating = false
    private var stopped = false

    enum State {
        case ready(UInt16)
        case failed(String)
    }

    init(address: LocalAddress, port: UInt16, key: String,
         resolve: @escaping @MainActor (Bool) throws -> InferenceBridge) throws {
        guard key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let local = IPv4Address(address.ip), address.accepts(local) else { throw LocalRequest.malformed }
        self.address = address
        self.key = key
        self.resolve = resolve
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: NWEndpoint.Port(rawValue: port) ?? .any)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
    }

    func start(onState: @escaping @MainActor (State) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                switch state {
                case .ready:
                    if let port = self.listener.port { onState(.ready(port.rawValue)) }
                    else { onState(.failed("Не удалось определить порт сервера.")) }
                case .failed(let error), .waiting(let error):
                    if case .posix(.EADDRINUSE) = error {
                        onState(.failed("Порт занят. Выберите другой порт."))
                    } else { onState(.failed("Не удалось открыть сервер. Проверьте адрес и разрешение локальной сети.")) }
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.stopped, self.address.accepts(connection.endpoint),
                      self.connections.count < 6 else { connection.cancel(); return }
                let client = LocalHTTPClient(connection)
                let id = UUID()
                self.connections[id] = client
                client.start { [weak self] client in
                    guard let self else { return }
                    defer { self.connections[id] = nil }
                    try await self.respond(to: client)
                }
            }
        }
        listener.start(queue: .main)
    }

    func stop() {
        stopped = true
        listener.cancel()
        for client in connections.values { client.cancel() }
        connections.removeAll()
    }

    private func respond(to client: LocalHTTPClient) async throws {
        let (request, first) = try await client.readHeader(key: key)
        if request.isList {
            let bridge = try resolve(false)
            try await client.sendJSON(bridge.listModels())
            return
        }
        guard !generating else { throw LocalRequest.busy }
        generating = true
        defer { generating = false }
        let bytes = try await client.readBody(request: request, first: first)
        let bridge = try resolve(true)
        let chat = try await Task.detached(priority: .userInitiated) { try bridge.prepareChat(bytes) }.value
        try Task.checkCancellation()
        // The socket may close while a prompt is being evaluated, before any text is emitted.
        client.watchForDisconnect()
        if chat.stream {
            for try await data in bridge.stream(chat) {
                try Task.checkCancellation()
                try await client.sendEvent(data)
            }
        } else {
            let data = try await bridge.complete(chat)
            try Task.checkCancellation()
            try await client.sendJSON(data)
        }
    }
}

@MainActor
private final class LocalHTTPClient {
    private let connection: NWConnection
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var streaming = false

    init(_ connection: NWConnection) { self.connection = connection }

    func start(_ operation: @escaping @MainActor (LocalHTTPClient) async throws -> Void) {
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { @MainActor in self?.cancel() } }
        }
        connection.start(queue: .main)
        setTimeout(15)
        work = Task {
            defer { timeout?.cancel(); connection.cancel(); work = nil }
            do {
                try await operation(self)
            } catch let failure as InferenceBridge.Failure {
                guard !Task.isCancelled else { return }
                if streaming {
                    try? await sendEvent(Data("data: ".utf8) + failure.body + Data("\n\n".utf8))
                } else {
                    try? await sendJSON(failure.body, status: failure.status)
                }
            } catch {
                guard !Task.isCancelled, !streaming else { return }
                try? await sendJSON(LocalRequest.unavailable.body, status: 503)
            }
            try? await send(nil)
        }
    }

    func cancel() {
        timeout?.cancel()
        work?.cancel()
        connection.cancel()
    }

    private func setTimeout(_ seconds: Int) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.cancel()
        }
    }

    func watchForDisconnect() {
        setTimeout(300)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            Task { @MainActor in self?.cancel() }
        }
    }

    private func receive(_ limit: Int) async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: limit) { data, _, _, error in
                if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error as Error? ?? CancellationError()) }
            }
        }
    }

    func readHeader(key: String) async throws -> (LocalRequest, Data) {
        var buffer = Data()
        while buffer.count < LocalRequest.maxHeader {
            let start = max(0, buffer.count - 3)
            buffer.append(try await receive(LocalRequest.maxHeader - buffer.count))
            if let range = buffer.range(of: LocalRequest.separator, in: start..<buffer.count) {
                let request = try LocalRequest(header: buffer[..<range.lowerBound], key: key)
                let bytes = buffer.suffix(from: range.upperBound)
                guard bytes.count <= request.length else { throw LocalRequest.malformed }
                return (request, Data(bytes))
            }
        }
        throw LocalRequest.tooLarge
    }

    func readBody(request: LocalRequest, first: Data) async throws -> Data {
        setTimeout(45)
        if request.expectContinue && first.isEmpty { try await send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
        var data = first
        data.reserveCapacity(request.length)
        while data.count < request.length { data.append(try await receive(min(65536, request.length - data.count))) }
        return data
    }

    func sendJSON(_ body: Data, status: Int = 200) async throws {
        let title = status == 200 ? "OK" : "Error"
        let challenge = status == 401 ? "WWW-Authenticate: Bearer\r\n" : ""
        let header = "HTTP/1.1 \(status) \(title)\r\nContent-Type: application/json\r\n\(challenge)Content-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        try await send(Data(header.utf8) + body)
    }

    func sendEvent(_ data: Data) async throws {
        if !streaming {
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            try await send(Data(header.utf8))
            streaming = true
        }
        try await send(data)
    }

    private func send(_ data: Data?) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: data == nil ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }
}
