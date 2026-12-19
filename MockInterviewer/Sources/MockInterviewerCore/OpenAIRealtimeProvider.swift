import Foundation

/// Minimal text WebSocket abstraction so the provider can be tested offline.
public protocol WebSocketTransport: AnyObject, Sendable {
    func open(url: URL, headers: [String: String]) async throws
    func send(text: String) async throws
    /// Returns the next text frame. Throws when the socket closes or fails.
    func receive() async throws -> String
    func close()
}

public enum TransportError: Error, Equatable, LocalizedError {
    case notOpen
    case closed(String?)
    case unexpectedFrame

    public var errorDescription: String? {
        switch self {
        case .notOpen: "The connection is not open."
        case .closed(let reason): reason.map { "Connection closed: \(SecretRedactor.redact($0))" }
            ?? "Connection closed."
        case .unexpectedFrame: "Received an unexpected binary frame."
        }
    }
}

/// URLSession-backed WebSocket using an ephemeral session: no cookies, cache or
/// credential storage are shared with any other app or with PermanentUnderclass.
public final class URLSessionWebSocketTransport: WebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?

    public init() {}

    public func open(url: URL, headers: [String: String]) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 16 * 1_024 * 1_024
        lock.withLock {
            self.session = session
            self.task = task
        }
        task.resume()
    }

    public func send(text: String) async throws {
        guard let task = lock.withLock({ self.task }) else { throw TransportError.notOpen }
        try await task.send(.string(text))
    }

    public func receive() async throws -> String {
        guard let task = lock.withLock({ self.task }) else { throw TransportError.notOpen }
        switch try await task.receive() {
        case .string(let text):
            return text
        case .data(let data):
            guard let text = String(data: data, encoding: .utf8) else {
                throw TransportError.unexpectedFrame
            }
            return text
        @unknown default:
            throw TransportError.unexpectedFrame
        }
    }

    public func close() {
        let (task, session) = lock.withLock { () -> (URLSessionWebSocketTask?, URLSession?) in
            defer {
                self.task = nil
                self.session = nil
            }
            return (self.task, self.session)
        }
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
    }
}

/// OpenAI Realtime speech-to-speech provider over WebSocket.
public final class OpenAIRealtimeProvider: InterviewVoiceProvider, @unchecked Sendable {
    public let kind: ProviderKind = .openAIRealtime
    public let events: AsyncStream<ProviderEvent>

    private let continuation: AsyncStream<ProviderEvent>.Continuation
    private let transport: WebSocketTransport
    private let lock = NSLock()
    private var apiKey: String?
    private var receiveTask: Task<Void, Never>?
    private var isClosed = false

    public init(apiKey: String, transport: WebSocketTransport = URLSessionWebSocketTransport()) {
        self.apiKey = apiKey
        self.transport = transport
        var continuation: AsyncStream<ProviderEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .unbounded) { continuation = $0 }
        self.continuation = continuation
    }

    public func connect(configuration: ProviderSessionConfiguration) async throws {
        if lock.withLock({ isClosed }) { throw TransportError.closed("Practice ended before connecting.") }
        guard let key = lock.withLock({ apiKey }), !key.isEmpty else {
            throw ProviderErrorInfo(code: "missing_api_key", message: "No OpenAI API key is saved for Mock Interviewer.")
        }
        try await transport.open(
            url: OpenAIRealtimeCodec.endpoint(model: configuration.model),
            headers: ["Authorization": "Bearer \(key)"]
        )
        // The key is only needed for the handshake; drop our copy.
        let closedDuringOpen = lock.withLock { () -> Bool in
            apiKey = nil
            return isClosed
        }
        if closedDuringOpen {
            // close() ran while open() was in flight: make sure the socket
            // that open() just created does not linger.
            transport.close()
            throw TransportError.closed("Practice ended before connecting.")
        }

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.receiveLoop()
        }
        lock.withLock { receiveTask = task }

        try await sendObject(OpenAIRealtimeCodec.sessionUpdate(configuration))
    }

    public func send(_ command: ProviderCommand) async throws {
        try await sendObject(OpenAIRealtimeCodec.encode(command))
    }

    public func close() async {
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard !isClosed else { return nil }
            isClosed = true
            apiKey = nil
            return receiveTask
        }
        transport.close()
        task?.cancel()
        continuation.yield(.closed(reason: nil))
        continuation.finish()
    }

    private func sendObject(_ object: [String: Any]) async throws {
        guard !lock.withLock({ isClosed }) else { throw TransportError.notOpen }
        try await transport.send(text: OpenAIRealtimeCodec.serialize(object))
    }

    private func receiveLoop() async {
        while !Task.isCancelled {
            do {
                let text = try await transport.receive()
                if let event = OpenAIRealtimeCodec.decode(text) {
                    continuation.yield(event)
                }
            } catch {
                let alreadyClosed = lock.withLock { () -> Bool in
                    let was = isClosed
                    isClosed = true
                    apiKey = nil
                    return was
                }
                if !alreadyClosed {
                    let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    continuation.yield(.closed(reason: SecretRedactor.redact(reason)))
                    continuation.finish()
                }
                return
            }
        }
    }
}
