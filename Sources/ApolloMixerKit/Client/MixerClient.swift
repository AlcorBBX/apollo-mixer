import Foundation

public struct ReadResult: Sendable, Equatable {
    public var message: EngineMessage
    /// The reply was inside `{"path":"multi"}` rather than a standalone object.
    public var viaMulti: Bool
}

/// Read-only client: `get`, `subscribe`, `unsubscribe`.
public actor MixerClient {
    public let responseTimeout: Duration

    private let connection: EngineConnection
    private var reader: Task<Void, Never>?
    private var queue: [Inbound] = []
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Inbound, Error>)] = []
    private var failure: MixerClientError?
    private var started = false

    public init(host: String = "127.0.0.1", port: UInt16 = 4710, responseTimeout: Duration = .seconds(3)) {
        self.connection = EngineConnection(host: host, port: port)
        self.responseTimeout = responseTimeout
    }

    public func connect() async throws {
        guard !started else { return }
        try await connection.connect()
        started = true
        let frames = await connection.frames()
        reader = Task { [weak self] in
            guard let self else { return }
            do {
                for try await frame in frames {
                    await self.ingest(frame)
                }
                await self.fail(.disconnected)
            } catch let error as MixerClientError {
                await self.fail(error)
            } catch {
                await self.fail(.disconnected)
            }
        }
    }

    public func disconnect() async {
        reader?.cancel()
        reader = nil
        await connection.cancel()
        fail(.disconnected)
    }

    public func get(path: String, query: [String: String] = [:]) async throws -> ReadResult {
        try await send(.get, path: path, query: query)
        return try await readMatching(path: path)
    }

    public func subscribe(path: String, query: [String: String] = [:]) async throws {
        try await send(.subscribe, path: path, query: query)
    }

    public func unsubscribe(path: String, query: [String: String] = [:]) async throws {
        try await send(.unsubscribe, path: path, query: query)
    }

    /// Waits for a reply by path. Sends nothing.
    public func awaitMatching(path: String) async throws -> ReadResult {
        try await readMatching(path: path)
    }

    /// The next stream event: JSON, `multi` or a broken frame.
    public func nextIncoming() async throws -> Incoming {
        try await next()
    }

    public func nextIncoming(within timeout: Duration) async throws -> Incoming {
        try await next(within: timeout)
    }

    private func send(_ verb: MixerVerb, path: String, query: [String: String]) async throws {
        guard !path.isEmpty else { throw MixerClientError.emptyPath }
        guard started, failure == nil else { throw failure ?? MixerClientError.notConnected }
        let frame = MixerCommand(verb: verb, path: path, query: query).encodedFrame()
        do {
            try await connection.send(frame)
        } catch let error as MixerClientError {
            throw error
        } catch {
            fail(.disconnected)
            throw MixerClientError.disconnected
        }
    }

    private func readMatching(path: String) async throws -> ReadResult {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: responseTimeout)
        while true {
            let remaining = clock.now.duration(to: deadline)
            if remaining <= .zero {
                throw MixerClientError.timeout
            }
            switch try await next(within: remaining) {
            case .malformed:
                continue
            case .message(let message):
                if let match = message.matching(path: path) {
                    let viaMulti = message.isMulti && match.path == path && message.path != path
                    return ReadResult(message: match, viaMulti: viaMulti)
                }
            }
        }
    }

    public enum Incoming: Sendable {
        case message(EngineMessage)
        case malformed(String)
    }

    private func ingest(_ frame: Data) {
        switch Result(catching: { try MessageDecoder.decode(frame) }) {
        case .success(let message):
            deliver(.message(message))
        case .failure(let error):
            deliver(.malformed(String(describing: error)))
        }
    }

    private typealias Inbound = Incoming

    private func next() async throws -> Inbound {
        if let failure { throw failure }
        if !queue.isEmpty { return queue.removeFirst() }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append((UUID(), continuation))
        }
    }

    private func next(within timeout: Duration) async throws -> Inbound {
        if let failure { throw failure }
        if !queue.isEmpty { return queue.removeFirst() }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append((id, continuation))
            Task {
                try? await Task.sleep(for: timeout)
                self.expire(id)
            }
        }
    }

    private func expire(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: MixerClientError.timeout)
    }

    private func deliver(_ item: Inbound) {
        if waiters.isEmpty {
            queue.append(item)
            return
        }
        let waiter = waiters.removeFirst()
        waiter.continuation.resume(returning: item)
    }

    private func fail(_ error: MixerClientError) {
        if failure == nil {
            failure = error
        }
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(throwing: failure ?? error)
        }
    }
}
