import CoreMIDI
import Foundation
import os

/// Where a chain takes MIDI from: a CoreMIDI source (or all of them) and a channel (or all of them).
public struct HostMIDISource: Codable, Equatable, Hashable, Sendable {
    /// `kMIDIPropertyUniqueID` of the source; `nil` means every connected source.
    public var device: Int32?
    /// The source name at the time it was picked: shown while the device is unplugged and used to find it again
    /// if its unique ID changed.
    public var deviceName: String?
    /// MIDI channel 1…16; `nil` means all channels (omni).
    public var channel: Int?

    public init(device: Int32? = nil, deviceName: String? = nil, channel: Int? = nil) {
        self.device = device
        self.deviceName = deviceName
        self.channel = channel
    }

    /// Whether a channel voice message from `source` with this status byte passes the filter.
    func accepts(source: Int32, status: UInt8, resolvedDevice: Int32?) -> Bool {
        if device != nil, resolvedDevice != source { return false }
        guard status >= 0x80, status < 0xF0 else { return false }
        if let channel, Int(status & 0x0F) + 1 != channel { return false }
        return true
    }
}

/// A CoreMIDI source as the UI and MCP see it.
public struct MIDISourceInfo: Identifiable, Equatable, Hashable, Sendable {
    public var id: Int32
    public var name: String
}

/// A short MIDI 1.0 channel message packed into a word: status << 16 | data1 << 8 | data2.
typealias MIDIWord = UInt32

/// Queue of MIDI messages from the CoreMIDI thread to the audio thread, one per chain.
///
/// The writer (CoreMIDI) takes the lock; the reader (audio thread) only tries it and, if it's busy,
/// takes the messages on the next cycle: the audio thread never waits.
final class MIDIRing: @unchecked Sendable {
    static let capacity = 1024

    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let storage = UnsafeMutablePointer<MIDIWord>.allocate(capacity: MIDIRing.capacity)
    private var count = 0
    /// Where `drain` copies messages to: allocated once, the audio thread doesn't allocate.
    let drained = UnsafeMutablePointer<MIDIWord>.allocate(capacity: MIDIRing.capacity)

    init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        storage.initialize(repeating: 0, count: Self.capacity)
        drained.initialize(repeating: 0, count: Self.capacity)
    }

    deinit {
        lock.deallocate()
        storage.deallocate()
        drained.deallocate()
    }

    /// CoreMIDI or main thread. Messages beyond the capacity are dropped: that's ~20 ms of a very dense stream.
    func push(_ word: MIDIWord) {
        os_unfair_lock_lock(lock)
        if count < Self.capacity {
            storage[count] = word
            count += 1
        }
        os_unfair_lock_unlock(lock)
    }

    /// Audio thread: moves everything queued into `drained` and returns how many there are.
    func drain() -> Int {
        guard os_unfair_lock_trylock(lock) else { return 0 }
        let taken = count
        if taken > 0 { drained.update(from: storage, count: taken) }
        count = 0
        os_unfair_lock_unlock(lock)
        return taken
    }

    /// "All notes off" and "sustain off" on every channel: sent when an instrument comes back from bypass,
    /// because it missed the note-offs while it was bypassed.
    func pushPanic() {
        for channel in 0..<16 {
            let cc = MIDIWord(0xB0 | channel) << 16
            push(cc | 64 << 8)        // Sustain off
            push(cc | 123 << 8)       // All notes off
        }
    }

    static func pack(_ status: UInt8, _ data1: UInt8, _ data2: UInt8) -> MIDIWord {
        MIDIWord(status) << 16 | MIDIWord(data1 & 0x7F) << 8 | MIDIWord(data2 & 0x7F)
    }
}

/// Which chain queue a message from which source goes to. Built on the main thread and swapped in with a pointer,
/// like `RenderGraph`; the CoreMIDI thread only reads it.
final class MIDIRoutes: @unchecked Sendable {
    struct Route {
        let filter: HostMIDISource
        /// The unique ID the filter's device resolved to among the connected sources.
        let device: Int32?
        let ring: MIDIRing
    }

    let routes: [Route]
    init(_ routes: [Route]) { self.routes = routes }

    /// CoreMIDI thread: one Universal MIDI Packet word. Only MIDI 1.0 channel voice messages (type 2) are taken.
    func deliver(_ word: UInt32, from source: Int32) {
        guard word >> 28 == 0x2 else { return }
        let status = UInt8((word >> 16) & 0xFF)
        let packed = MIDIRing.pack(status, UInt8((word >> 8) & 0xFF), UInt8(word & 0xFF))
        for route in routes where route.filter.accepts(source: source, status: status, resolvedDevice: route.device) {
            route.ring.push(packed)
        }
    }
}

/// CoreMIDI input: one client and one port connected to every source. Messages are spread over the chains'
/// queues by `MIDIRoutes`.
@MainActor
final class MIDIInput {
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var connected: [MIDIEndpointRef] = []
    /// Current routes: the CoreMIDI thread reads the pointer, the main thread swaps it.
    nonisolated(unsafe) private var routesPointer: UnsafeMutableRawPointer?
    private var current: MIDIRoutes?
    /// Old routes are kept while the CoreMIDI thread might still read them.
    private var retired: [(MIDIRoutes, Date)] = []
    /// Called on the main thread when devices appear or disappear.
    var onSourcesChanged: (() -> Void)?

    init() throws {
        var client = MIDIClientRef()
        let status = MIDIClientCreateWithBlock("Apollo Mixer" as CFString, &client) { [weak self] notification in
            guard notification.pointee.messageID == .msgSetupChanged else { return }
            Task { @MainActor in
                self?.connectAll()
                self?.onSourcesChanged?()
            }
        }
        guard status == noErr else { throw HostError("MIDI client: OSStatus \(status)") }
        self.client = client

        var port = MIDIPortRef()
        let context = Unmanaged.passUnretained(self).toOpaque()
        let portStatus = MIDIInputPortCreateWithProtocol(client, "Apollo Mixer In" as CFString, ._1_0, &port) { list, refCon in
            // CoreMIDI thread: the connection refCon carries the source's unique ID.
            let source = Int32(truncatingIfNeeded: Int(bitPattern: refCon) & 0xFFFF_FFFF)
            Unmanaged<MIDIInput>.fromOpaque(context).takeUnretainedValue().receive(list, source: source)
        }
        guard portStatus == noErr else {
            MIDIClientDispose(client)
            throw HostError("MIDI port: OSStatus \(portStatus)")
        }
        self.port = port
        connectAll()
    }

    func dispose() {
        setRoutes(nil)
        for source in connected { MIDIPortDisconnectSource(port, source) }
        connected = []
        MIDIPortDispose(port)
        MIDIClientDispose(client)
    }

    /// Every MIDI source of the system, except our own virtual ones.
    nonisolated static func sources() -> [MIDISourceInfo] {
        (0..<MIDIGetNumberOfSources()).compactMap { index in
            let endpoint = MIDIGetSource(index)
            guard endpoint != 0 else { return nil }
            return MIDISourceInfo(id: uniqueID(endpoint), name: displayName(endpoint))
        }
    }

    /// Finds the unique ID of a filter's device among the connected sources: by ID, then by name.
    nonisolated static func resolve(_ filter: HostMIDISource, in sources: [MIDISourceInfo]) -> Int32? {
        guard let device = filter.device else { return nil }
        if sources.contains(where: { $0.id == device }) { return device }
        if let name = filter.deviceName, let match = sources.first(where: { $0.name == name }) { return match.id }
        return device
    }

    func setRoutes(_ routes: MIDIRoutes?) {
        if let current { retired.append((current, Date())) }
        current = routes
        routesPointer = routes.map { Unmanaged.passUnretained($0).toOpaque() }
        retired.removeAll { Date().timeIntervalSince($0.1) > 2 }
    }

    private func connectAll() {
        for source in connected { MIDIPortDisconnectSource(port, source) }
        connected = []
        for index in 0..<MIDIGetNumberOfSources() {
            let endpoint = MIDIGetSource(index)
            guard endpoint != 0 else { continue }
            // The refCon is a pointer-sized value: the unique ID, with a high bit so that ID 0 isn't a null pointer.
            let tag = Int(UInt32(bitPattern: Self.uniqueID(endpoint))) | (1 << 40)
            if MIDIPortConnectSource(port, endpoint, UnsafeMutableRawPointer(bitPattern: tag)) == noErr {
                connected.append(endpoint)
            }
        }
    }

    nonisolated private func receive(_ list: UnsafePointer<MIDIEventList>, source: Int32) {
        guard let pointer = routesPointer else { return }
        let routes = Unmanaged<MIDIRoutes>.fromOpaque(pointer).takeUnretainedValue()
        // Packets are variable-length: only `wordCount` words after the header are valid memory.
        let wordsOffset = MemoryLayout<MIDIEventPacket>.offset(of: \.words) ?? 12
        for packet in list.unsafeSequence() {
            let count = min(Int(packet.pointee.wordCount), 64)
            let words = (UnsafeRawPointer(packet) + wordsOffset).assumingMemoryBound(to: UInt32.self)
            for index in 0..<count {
                routes.deliver(words[index], from: source)
            }
        }
    }

    nonisolated static func uniqueID(_ endpoint: MIDIEndpointRef) -> Int32 {
        var value: Int32 = 0
        MIDIObjectGetIntegerProperty(endpoint, kMIDIPropertyUniqueID, &value)
        return value
    }

    nonisolated static func displayName(_ endpoint: MIDIEndpointRef) -> String {
        var name: Unmanaged<CFString>?
        if MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &name) == noErr, let value = name?.takeRetainedValue() {
            return value as String
        }
        if MIDIObjectGetStringProperty(endpoint, kMIDIPropertyName, &name) == noErr, let value = name?.takeRetainedValue() {
            return value as String
        }
        return "MIDI \(uniqueID(endpoint))"
    }
}
