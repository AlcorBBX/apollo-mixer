import Foundation

/// Connection to the UA Mixer Engine for the app: reading, writing and the event stream.
///
/// Unlike `MixerClient` (a simple request-response client), the session doesn't queue incoming frames.
/// Every incoming message (and every `multi` element) goes to all `events()` listeners.
/// `get` waits for a reply by path without blocking the event stream.
///
/// Write grammar:
/// - `set <path>/value?func_id=N <json>` for switches;
/// - `set <path>/value?context_type=main&func_id=N <json>` for continuous knobs;
/// - plugin parameter: `post /SetTouch {path,value:true}`, `set .../NormalizedValue/value x`, `post /SetTouch {…false}`.
public actor EngineSession {
    public let host: String
    public let port: UInt16
    public let responseTimeout: Duration

    private var connection: EngineConnection?
    private var reader: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<SessionEvent>.Continuation] = [:]
    private var pendingGets: [String: [(id: UUID, continuation: CheckedContinuation<EngineMessage, Error>)]] = [:]
    private var nextFuncID = 1
    private(set) public var isConnected = false

    public init(host: String = "127.0.0.1", port: UInt16 = 4710, responseTimeout: Duration = .seconds(10)) {
        self.host = host
        self.port = port
        self.responseTimeout = responseTimeout
    }

    // MARK: - Connection

    public func connect() async throws {
        guard connection == nil else { return }
        let connection = EngineConnection(host: host, port: port)
        try await connection.connect()
        self.connection = connection
        isConnected = true
        let frames = await connection.frames()
        reader = Task { [weak self] in
            do {
                for try await frame in frames {
                    await self?.ingest(frame)
                }
                await self?.closed(MixerClientError.disconnected)
            } catch {
                await self?.closed(error)
            }
        }
        broadcast(.connected)
    }

    public func disconnect() async {
        reader?.cancel()
        reader = nil
        await connection?.cancel()
        closed(MixerClientError.disconnected)
    }

    /// Event stream. Every call is a separate listener.
    public func events() -> AsyncStream<SessionEvent> {
        let (stream, continuation) = AsyncStream<SessionEvent>.makeStream(bufferingPolicy: .bufferingNewest(4096))
        let id = UUID()
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeListener(id) }
        }
        if isConnected {
            continuation.yield(.connected)
        }
        return stream
    }

    // MARK: - Verbs

    /// `get` and waiting for a reply with the same path (a standalone object or a `multi` element).
    public func get(_ path: String, query: [String: String] = [:]) async throws -> EngineMessage {
        let id = UUID()
        let timeout = responseTimeout
        return try await withCheckedThrowingContinuation { continuation in
            pendingGets[path, default: []].append((id, continuation))
            Task {
                do {
                    try await self.send(MixerCommand(verb: .get, path: path, query: query))
                } catch {
                    self.failGet(path: path, id: id, error: error)
                    return
                }
                try? await Task.sleep(for: timeout)
                self.failGet(path: path, id: id, error: MixerClientError.timeout)
            }
        }
    }

    /// `get` without waiting: the reply arrives in `events()` as a node message (its path has no `/value`).
    func request(_ path: String, query: [String: String] = [:]) async throws {
        try await send(MixerCommand(verb: .get, path: path, query: query))
    }

    public func subscribe(_ path: String, recursive: Bool = false) async throws {
        try await send(MixerCommand(verb: .subscribe, path: path, query: recursive ? ["recursive": "1"] : [:]))
    }

    public func unsubscribe(_ path: String, recursive: Bool = false) async throws {
        try await send(MixerCommand(verb: .unsubscribe, path: path, query: recursive ? ["recursive": "1"] : [:]))
    }

    /// Writing a property. `propertyPath` is the path without `/value`, e.g. `/devices/0/inputs/0/preamps/0/Pad`.
    /// `continuous` adds `context_type=main`, as Console does for knobs and faders.
    public func set(_ propertyPath: String, _ value: JSONValue, continuous: Bool = false) async throws {
        var query = ["func_id": String(takeFuncID())]
        if continuous {
            query["context_type"] = "main"
        }
        try await send(MixerCommand(verb: .set, path: Self.valuePath(propertyPath), query: query, value: value.rendered()))
    }

    public func post(_ path: String, body: JSONValue) async throws {
        try await send(MixerCommand(verb: .post, path: path, query: ["func_id": String(takeFuncID())], value: body.rendered()))
    }

    /// Plugin parameter: `parameterPath` like `/devices/0/inputs/1/effects/2/parameters/27`.
    public func setPluginParameter(_ parameterPath: String, normalized: Double) async throws {
        try await touch(parameterPath, true)
        try await setParameterValue(parameterPath, normalized: normalized)
        try await touch(parameterPath, false)
    }

    /// Parameter value without SetTouch: for dragging, where the touch is opened once at the start of the gesture.
    public func setParameterValue(_ parameterPath: String, normalized: Double) async throws {
        try await send(MixerCommand(verb: .set, path: parameterPath + "/NormalizedValue/value", value: JSONValue.number(normalized).rendered()))
    }

    public func touch(_ parameterPath: String, _ touching: Bool) async throws {
        try await post("/SetTouch", body: .object(["path": .string(parameterPath), "value": .bool(touching)]))
    }

    // MARK: - Internals

    public static func valuePath(_ propertyPath: String) -> String {
        propertyPath.hasSuffix("/value") ? propertyPath : propertyPath + "/value"
    }

    private func takeFuncID() -> Int {
        defer { nextFuncID += 1 }
        return nextFuncID
    }

    private func send(_ command: MixerCommand) async throws {
        guard let connection, isConnected else { throw MixerClientError.notConnected }
        do {
            try await connection.send(command.encodedFrame())
        } catch {
            closed(error)
            throw MixerClientError.disconnected
        }
    }

    private func ingest(_ frame: Data) {
        let message: EngineMessage
        do {
            message = try MessageDecoder.decode(frame)
        } catch {
            broadcast(.malformed(String(decoding: frame.prefix(200), as: UTF8.self)))
            return
        }
        resolveGets(with: message)
        if message.isMulti {
            for child in message.children {
                broadcast(.message(child))
            }
        } else {
            broadcast(.message(message))
        }
    }

    private func resolveGets(with message: EngineMessage) {
        let candidates = message.isMulti ? message.children : [message]
        for candidate in candidates {
            guard var waiters = pendingGets[candidate.path], !waiters.isEmpty else { continue }
            let waiter = waiters.removeFirst()
            pendingGets[candidate.path] = waiters.isEmpty ? nil : waiters
            if let error = candidate.error, candidate.data == nil {
                waiter.continuation.resume(throwing: SessionError.engine(path: candidate.path, message: error))
            } else {
                waiter.continuation.resume(returning: candidate)
            }
        }
    }

    private func failGet(path: String, id: UUID, error: Error) {
        guard var waiters = pendingGets[path], let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        pendingGets[path] = waiters.isEmpty ? nil : waiters
        waiter.continuation.resume(throwing: error)
    }

    private func broadcast(_ event: SessionEvent) {
        for continuation in listeners.values {
            continuation.yield(event)
        }
    }

    private func removeListener(_ id: UUID) {
        listeners[id] = nil
    }

    private func closed(_ error: Error) {
        guard isConnected || connection != nil else { return }
        isConnected = false
        connection = nil
        let pending = pendingGets
        pendingGets.removeAll()
        for waiters in pending.values {
            for waiter in waiters {
                waiter.continuation.resume(throwing: MixerClientError.disconnected)
            }
        }
        broadcast(.disconnected(String(describing: error)))
    }
}

public enum SessionEvent: Sendable, Equatable {
    case connected
    case disconnected(String)
    case message(EngineMessage)
    case malformed(String)
}

public enum SessionError: Error, Equatable, Sendable, CustomStringConvertible {
    case engine(path: String, message: String)

    public var description: String {
        switch self {
        case .engine(let path, let message):
            return "\(path): \(message)"
        }
    }
}
