import Foundation
import Network

/// The Engine's TCP client. A single `receive` is not counted as a single protocol message.
public actor EngineConnection {
    private let endpoint: NWEndpoint
    private var connection: NWConnection?
    private var frameBuffer = FrameBuffer()
    private var stream: AsyncThrowingStream<Data, Error>?
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var finished = false

    public init(host: String, port: UInt16) {
        endpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 4710)
    }

    public func connect() async throws {
        if connection != nil {
            return
        }
        let connection = NWConnection(to: endpoint, using: .tcp)
        self.connection = connection
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        self.stream = stream
        self.continuation = continuation

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let gate = ResumeOnce()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.run { cont.resume() }
                case .failed(let error):
                    gate.run { cont.resume(throwing: error) }
                case .cancelled:
                    gate.run { cont.resume(throwing: MixerClientError.disconnected) }
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
        }
        scheduleReceive()
    }

    public func frames() -> AsyncThrowingStream<Data, Error> {
        stream ?? AsyncThrowingStream { $0.finish(throwing: MixerClientError.notConnected) }
    }

    public func send(_ data: Data) async throws {
        guard let connection else { throw MixerClientError.notConnected }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            })
        }
    }

    public func cancel() {
        connection?.cancel()
        finish(MixerClientError.disconnected)
        connection = nil
    }

    private func scheduleReceive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            Task {
                await self.consume(data: data, isComplete: isComplete, error: error)
            }
        }
    }

    private func consume(data: Data?, isComplete: Bool, error: NWError?) {
        if let data, !data.isEmpty {
            let frames = frameBuffer.append(data)
            for frame in frames {
                continuation?.yield(frame)
            }
        }
        if let error {
            finish(error)
            return
        }
        if isComplete {
            finish(MixerClientError.disconnected)
            return
        }
        scheduleReceive()
    }

    private func finish(_ error: Error) {
        guard !finished else { return }
        finished = true
        continuation?.finish(throwing: error)
        continuation = nil
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func run(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        body()
    }
}
