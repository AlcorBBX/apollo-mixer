import ApolloMixerKit
import Darwin
import Foundation
import Testing

@Test func twoFramedMessagesArriveInOneWrite() async throws {
    let server = MockEngine()
    let port = try server.start()
    let client = MixerClient(host: "127.0.0.1", port: port, responseTimeout: .seconds(2))
    try await client.connect()
    server.send(Data("{\"path\":\"/a\",\"data\":1}\0{\"path\":\"/b\",\"data\":2}\0".utf8))
    let first = try await client.nextIncoming()
    let second = try await client.nextIncoming()
    guard case .message(let a) = first, case .message(let b) = second else {
        Issue.record("\(first) \(second)")
        await client.disconnect()
        server.stop()
        return
    }
    #expect(a.path == "/a")
    #expect(b.path == "/b")
    #expect(b.data == .number(2))
    await client.disconnect()
    server.stop()
}

@Test func messageSplitAcrossReceives() async throws {
    let server = MockEngine()
    let port = try server.start()
    let client = MixerClient(host: "127.0.0.1", port: port, responseTimeout: .seconds(2))
    try await client.connect()
    server.send(Data("{\"path\":\"/Gain".utf8))
    server.send(Data("/value\",\"data\":46}\0".utf8))
    let incoming = try await client.nextIncoming()
    guard case .message(let message) = incoming else {
        Issue.record("\(incoming)")
        await client.disconnect()
        server.stop()
        return
    }
    #expect(message.path == "/Gain/value")
    #expect(message.data == .number(46))
    await client.disconnect()
    server.stop()
}

@Test func incompleteFrameIsNotDelivered() async throws {
    let server = MockEngine()
    let port = try server.start()
    let client = MixerClient(host: "127.0.0.1", port: port, responseTimeout: .milliseconds(200))
    try await client.connect()
    server.send(Data("{\"path\":\"/a\"".utf8))
    do {
        _ = try await client.awaitMatching(path: "/a")
        Issue.record("an incomplete frame must not become a reply")
    } catch MixerClientError.timeout {
    }
    server.send(Data(",\"data\":true}\0".utf8))
    let result = try await client.awaitMatching(path: "/a")
    #expect(result.message.data == .bool(true))
    await client.disconnect()
    server.stop()
}

@Test func getAndSubscribeFramesRoundTrip() async throws {
    let server = MockEngine()
    let port = try server.start()
    let client = MixerClient(host: "127.0.0.1", port: port, responseTimeout: .seconds(2))
    try await client.connect()
    let received = ServerCapture()
    server.onData = { received.append($0) }

    async let got = client.get(path: "/devices/0/inputs/1/preamps/0/Gain/value")
    let request = try await received.nextFrame()
    #expect(String(data: request, encoding: .utf8) == "get /devices/0/inputs/1/preamps/0/Gain/value ")
    server.send(Data(#"{"path":"/devices/0/inputs/1/preamps/0/Gain/value","data":46}"#.utf8 + [0]))
    let result = try await got
    #expect(result.message.data == .number(46))
    #expect(!result.viaMulti)

    try await client.subscribe(
        path: "/devices/0/inputs/1/effects/2/controls",
        query: ["recursive": "1"]
    )
    let sub = try await received.nextFrame()
    #expect(String(data: sub, encoding: .utf8) == "subscribe /devices/0/inputs/1/effects/2/controls?recursive=1 ")
    try await client.unsubscribe(
        path: "/devices/0/inputs/1/effects/2/controls",
        query: ["recursive": "1"]
    )
    let unsub = try await received.nextFrame()
    #expect(String(data: unsub, encoding: .utf8)?.hasPrefix("unsubscribe ") == true)
    await client.disconnect()
    server.stop()
}

@Test func multiIsMatchedInsideBatch() async throws {
    let server = MockEngine()
    let port = try server.start()
    let client = MixerClient(host: "127.0.0.1", port: port, responseTimeout: .seconds(2))
    try await client.connect()
    server.onData = { _ in
        server.send(Data(
            #"{"path":"multi","data":[{"path":"/MeterPulse/value","data":1},{"path":"/devices/0/inputs/1/preamps/0/48V/value","data":false}]}"#
                .utf8 + [0]
        ))
    }
    let result = try await client.get(path: "/devices/0/inputs/1/preamps/0/48V/value")
    #expect(result.viaMulti)
    #expect(result.message.data == .bool(false))
    #expect(result.message.error == nil)
    await client.disconnect()
    server.stop()
}

@Test func invalidJSONOnTheWireIsMalformed() async throws {
    let server = MockEngine()
    let port = try server.start()
    let client = MixerClient(host: "127.0.0.1", port: port, responseTimeout: .seconds(2))
    try await client.connect()
    server.send(Data("not-json\0".utf8))
    let incoming = try await client.nextIncoming()
    guard case .malformed = incoming else {
        Issue.record("\(incoming)")
        await client.disconnect()
        server.stop()
        return
    }
    await client.disconnect()
    server.stop()
}

@Test func disconnectFailsTheWait() async throws {
    let server = MockEngine()
    let port = try server.start()
    let client = MixerClient(host: "127.0.0.1", port: port, responseTimeout: .seconds(2))
    try await client.connect()
    server.drop()
    do {
        _ = try await client.get(path: "/devices/0/inputs/1/preamps/0/Gain/value")
        Issue.record("a dropped connection must not look like a success")
    } catch MixerClientError.disconnected {
    } catch {
        Issue.record("unexpected error \(error)")
    }
    server.stop()
}

@Test func connectSendsNoBytes() async throws {
    let server = MockEngine()
    let port = try server.start()
    let capture = ServerCapture()
    server.onData = { capture.append($0) }
    let connection = EngineConnection(host: "127.0.0.1", port: port)
    try await connection.connect()
    try await Task.sleep(for: .milliseconds(150))
    #expect(capture.snapshot().isEmpty)
    await connection.cancel()
    server.stop()
}

final class ServerCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var waiters: [(Result<Data, Error>) -> Void] = []

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        var ready: [((Result<Data, Error>) -> Void, Data)] = []
        var still: [(Result<Data, Error>) -> Void] = []
        for waiter in waiters {
            if let frame = takeFrameUnlocked() {
                ready.append((waiter, frame))
            } else {
                still.append(waiter)
            }
        }
        waiters = still
        lock.unlock()
        for (waiter, frame) in ready {
            waiter(.success(frame))
        }
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }

    func nextFrame() async throws -> Data {
        let once = Once()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            lock.lock()
            if let frame = takeFrameUnlocked() {
                lock.unlock()
                cont.resume(returning: frame)
                return
            }
            waiters.append { result in
                once.run { cont.resume(with: result) }
            }
            lock.unlock()
            Task {
                try? await Task.sleep(for: .seconds(2))
                once.run { cont.resume(throwing: MixerClientError.timeout) }
            }
        }
    }

    private func takeFrameUnlocked() -> Data? {
        guard let index = data.firstIndex(of: 0) else { return nil }
        let frame = Data(data[..<index])
        data.removeSubrange(...index)
        return frame
    }
}

final class MockEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var pending = Data()
    var onData: (@Sendable (Data) -> Void)?

    func start() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { throw POSIXError(.ENODEV) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bound != 0 || listen(fd, 1) != 0 {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        if named != 0 {
            close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        lock.lock()
        listenFD = fd
        lock.unlock()
        Thread.detachNewThread { [weak self] in
            self?.acceptLoop(fd)
        }
        return UInt16(bigEndian: actual.sin_port)
    }

    func send(_ data: Data) {
        lock.lock()
        let fd = clientFD
        if fd < 0 {
            pending.append(data)
            lock.unlock()
            return
        }
        lock.unlock()
        writeAll(fd, data)
    }

    func drop() {
        lock.lock()
        let fd = clientFD
        clientFD = -1
        lock.unlock()
        if fd >= 0 { close(fd) }
    }

    func stop() {
        drop()
        lock.lock()
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 { close(fd) }
    }

    private func acceptLoop(_ fd: Int32) {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return }
        lock.lock()
        clientFD = client
        let queued = pending
        pending.removeAll()
        lock.unlock()
        if !queued.isEmpty { writeAll(client, queued) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(client, &buffer, buffer.count, 0)
            if count <= 0 { break }
            let chunk = Data(buffer.prefix(count))
            onData?(chunk)
        }
    }

    private func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let wrote = write(fd, base.advanced(by: sent), data.count - sent)
                if wrote <= 0 { return }
                sent += wrote
            }
        }
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        done = true
        body()
    }
}
