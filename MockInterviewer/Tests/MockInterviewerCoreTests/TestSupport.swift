import Foundation
@testable import MockInterviewerCore

enum Fixtures {
    static func url(_ name: String) -> URL {
        Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)!
    }

    static func lines(_ name: String) throws -> [String] {
        try String(contentsOf: url(name), encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    static func json(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    /// Package root, derived from this file's location (Tests/MockInterviewerCoreTests/...).
    static var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}

/// Mutable fake clock for deterministic elapsed-time tests.
final class FakeClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

/// 24 kHz mono PCM16 silence of the given length.
func pcm(milliseconds: Int) -> Data {
    Data(count: milliseconds * 24 * 2)
}

extension Array where Element == ControllerAction {
    var sentCommands: [ProviderCommand] {
        compactMap { if case .send(let command) = $0 { command } else { nil } }
    }

    var createResponses: [ResponseRequest] {
        sentCommands.compactMap { if case .createResponse(let request) = $0 { request } else { nil } }
    }

    func scheduled(_ kind: TimerKind) -> (token: Int, milliseconds: Int)? {
        for action in self {
            if case .schedule(let scheduledKind, let token, let ms) = action, scheduledKind == kind {
                return (token, ms)
            }
        }
        return nil
    }
}

/// Scripted in-memory WebSocket: records what the client sends and replays
/// synthetic server frames. No network.
final class FakeTransport: WebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var inbound: [String] = []
    private var waiters: [CheckedContinuation<String, Error>] = []
    private var closed = false
    private var failure: Error?

    private(set) var openedURL: URL?
    private(set) var openedHeaders: [String: String] = [:]
    private var _sent: [String] = []
    private var _log: [String] = []
    var openError: Error?
    /// Simulates a slow handshake so close() can race open().
    var openDelayNanoseconds: UInt64 = 0

    /// Ordered record of open/close calls.
    var log: [String] { lock.withLock { _log } }

    var sent: [String] { lock.withLock { _sent } }
    var isClosed: Bool { lock.withLock { closed } }

    func open(url: URL, headers: [String: String]) async throws {
        lock.withLock { _log.append("open-begin") }
        if openDelayNanoseconds > 0 { try? await Task.sleep(nanoseconds: openDelayNanoseconds) }
        if let openError { throw openError }
        lock.withLock {
            openedURL = url
            openedHeaders = headers
            _log.append("open-end")
        }
    }

    func send(text: String) async throws {
        try lock.withLock {
            if closed { throw TransportError.notOpen }
            _sent.append(text)
        }
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !inbound.isEmpty {
                let next = inbound.removeFirst()
                lock.unlock()
                continuation.resume(returning: next)
            } else if closed || failure != nil {
                let error = failure ?? TransportError.closed(nil)
                lock.unlock()
                continuation.resume(throwing: error)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func deliver(_ frames: [String]) {
        for frame in frames {
            lock.lock()
            if let waiter = waiters.first {
                waiters.removeFirst()
                lock.unlock()
                waiter.resume(returning: frame)
            } else {
                inbound.append(frame)
                lock.unlock()
            }
        }
    }

    func fail(_ error: Error) {
        let pending = lock.withLock { () -> [CheckedContinuation<String, Error>] in
            failure = error
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in pending { waiter.resume(throwing: error) }
    }

    func close() {
        let pending = lock.withLock { () -> [CheckedContinuation<String, Error>] in
            _log.append("close")
            closed = true
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in pending { waiter.resume(throwing: TransportError.closed(nil)) }
    }
}
