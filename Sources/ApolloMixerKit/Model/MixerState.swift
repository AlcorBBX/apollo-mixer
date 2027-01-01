import Foundation
import Observation

/// Meters are kept apart from the rest of the state: they arrive ~30 times a second for every leaf,
/// and mixing them with the knobs would redraw the whole mixer on every frame.
///
/// Every meter is observed on its own, so a bar is redrawn only when its own level changes visibly.
@MainActor
public final class MeterState {
    /// What one bar shows.
    @MainActor
    @Observable
    final class Shown {
        var level: Double
        var clip: Bool
        init(level: Double, clip: Bool) {
            self.level = level
            self.clip = clip
        }
    }

    /// The bottom of the bars, dBFS. The noise of silent channels below it isn't worth redrawing.
    public nonisolated static let floor = -77.0

    private var levels: [String: Double] = [:]
    private var clips: [String: Bool] = [:]
    private var shown: [String: Shown] = [:]
    private var pendingLevels: [String: Double] = [:]
    private var pendingClips: [String: Bool] = [:]

    /// Whether anyone can see the bars. While it is off they aren't updated, but `level` and `clip` stay fresh.
    public var isVisible = true {
        didSet {
            guard isVisible, !oldValue else { return }
            for (path, item) in shown { update(item, path) }
        }
    }

    public init() {}

    /// The exact last value, not observed. `path` is the meter property path, e.g. `/devices/0/inputs/0/meters/0/MeterLevel`.
    public func level(_ path: String) -> Double { levels[path] ?? -144 }
    public func clip(_ path: String) -> Bool { clips[path] ?? false }

    /// For the bars: observed, in steps of 0.25 dB, not below `floor`.
    public func shownLevel(_ path: String) -> Double { item(path).level }
    public func shownClip(_ path: String) -> Bool { item(path).clip }

    private func item(_ path: String) -> Shown {
        if let item = shown[path] { return item }
        let item = Shown(level: Self.rounded(level(path)), clip: clip(path))
        shown[path] = item
        return item
    }

    private func update(_ item: Shown, _ path: String) {
        let level = Self.rounded(level(path)), clip = clip(path)
        if item.level != level { item.level = level }
        if item.clip != clip { item.clip = clip }
    }

    private static func rounded(_ level: Double) -> Double { max(floor, (level * 4).rounded() / 4) }

    /// Meter numbers of a node: `meterIndices(of: "/devices/0/inputs/0")` → [0] or [0, 1].
    public func meterIndices(of base: String) -> [Int] {
        let prefix = base + "/meters/"
        var result = Set<Int>()
        for key in levels.keys where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/"), let index = Int(rest[..<slash]) { result.insert(index) }
        }
        return result.sorted()
    }

    func stage(_ path: String, _ value: JSONValue) {
        if let number = value.doubleValue, path.hasSuffix("Level") {
            pendingLevels[path] = number
        } else if let flag = value.boolValue, path.hasSuffix("Clip") {
            pendingClips[path] = flag
        }
    }

    /// Publishes what has accumulated. Called by a ~30 Hz timer.
    func flush() {
        levels.merge(pendingLevels) { _, new in new }
        clips.merge(pendingClips) { _, new in new }
        if isVisible {
            for path in pendingLevels.keys { if let item = shown[path] { update(item, path) } }
            for path in pendingClips.keys { if let item = shown[path] { update(item, path) } }
        }
        pendingLevels.removeAll(keepingCapacity: true)
        pendingClips.removeAll(keepingCapacity: true)
    }
}

/// A mirror of the needed part of the Engine tree. Filled by `get` with `recursive=1`,
/// then kept up to date by subscriptions. Writes go through `EngineSession` with a local
/// optimistic update; the Engine's echo then confirms the value.
@MainActor
@Observable
public final class MixerState {
    public enum Connection: Equatable, Sendable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    public private(set) var connection: Connection = .idle
    public private(set) var properties: [String: PropertyInfo] = [:]
    public private(set) var lastError: String?
    public let meters = MeterState()
    /// AI control: access, log, highlighting of what the AI changed.
    public let agent = AgentControl()
    /// Strip colors: the Engine has no field for them, so they are stored locally.
    public let looks: StripLooks
    /// Undo history (⌘Z/⇧⌘Z) for the person's and the AI's writes. Engine echoes and other people's changes don't end up here.
    public var history = MixerHistory()

    @ObservationIgnored public let session: EngineSession
    /// Properties the app has borrowed (AUX 2 for the speakers) with the user's own values: these go into snapshots.
    @ObservationIgnored var snapshotOverrides: [String: JSONValue] = [:]
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var meterTimer: Task<Void, Never>?
    @ObservationIgnored private var subscribed: [(path: String, recursive: Bool)] = []

    public init(session: EngineSession = EngineSession(), looks: StripLooks = StripLooks()) {
        self.session = session
        self.looks = looks
    }

    // MARK: - Reading

    public func value(_ path: String) -> JSONValue? { properties[path]?.value }
    public func info(_ path: String) -> PropertyInfo? { properties[path] }
    public func bool(_ path: String) -> Bool { properties[path]?.value.boolValue ?? false }
    public func double(_ path: String) -> Double? { properties[path]?.value.doubleValue }
    public func string(_ path: String) -> String? { properties[path]?.value.stringValue }
    public func has(_ path: String) -> Bool { properties[path] != nil }

    /// Child indices of a node from the property paths already known: `children(of: "/devices/0/inputs")` → [0, 1, …].
    public func childIndices(of path: String) -> [Int] {
        let prefix = path + "/"
        var result = Set<Int>()
        for key in properties.keys where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/"), let index = Int(rest[..<slash]) {
                result.insert(index)
            }
        }
        return result.sorted()
    }

    /// The same strips that Console shows: active inputs without talkback,
    /// a stereo pair is a single strip by its left channel.
    public var visibleInputs: [Int] {
        // A stereo pair is two adjacent strips with Stereo, the left one is shown, the right one isn't.
        // Pairs go in order: S/PDIF R must not "eat" the following VIRTUAL 1/2.
        var result: [Int] = []
        var rightHalf: Int?
        for index in childIndices(of: "/devices/0/inputs") {
            let base = "/devices/0/inputs/\(index)"
            if index == rightHalf { continue }
            let stereo = bool(base + "/Stereo")
            if stereo { rightHalf = index + 1 }
            guard bool(base + "/Active") else { continue }
            if string(base + "/IOType") == "TalkbackMic" { continue }
            result.append(index)
        }
        return result
    }

    /// The property where the Engine stores the strip name: `StereoName` for a stereo pair, otherwise `Name`.
    public func inputNamePath(_ index: Int) -> String {
        let base = "/devices/0/inputs/\(index)"
        return bool(base + "/Stereo") ? base + "/StereoName" : base + "/Name"
    }

    /// Renaming a strip. An empty name restores the factory one (`default` from the Engine).
    public func renameInput(_ index: Int, to name: String) {
        let path = inputNamePath(index)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let value: JSONValue = trimmed.isEmpty ? (info(path)?.defaultValue ?? .string(inputName(index))) : .string(trimmed)
        set(path, value)
    }

    /// Whether the strip is hidden (`ChannelHidden` in the Engine; Console reads it too).
    public func isHidden(_ index: Int) -> Bool { bool("/devices/0/inputs/\(index)/ChannelHidden") }

    /// The strip name as the user sees it: `StereoName` for a stereo pair.
    public func inputName(_ index: Int) -> String {
        let base = "/devices/0/inputs/\(index)"
        if bool(base + "/Stereo"), let stereo = string(base + "/StereoName"), !stereo.isEmpty { return stereo }
        return string(base + "/Name") ?? "IN \(index + 1)"
    }

    // MARK: - Connection

    public func start() async {
        guard connection != .connecting, connection != .connected else { return }
        connection = .connecting
        listen()
        do {
            try await session.connect()
            try await loadAndSubscribe()
            connection = .connected
            startMeterTimer()
        } catch {
            connection = .failed(String(describing: error))
        }
    }

    public func stop() async {
        for item in subscribed {
            try? await session.unsubscribe(item.path, recursive: item.recursive)
        }
        subscribed.removeAll()
        meterTimer?.cancel()
        eventTask?.cancel()
        await session.disconnect()
        connection = .idle
    }

    /// Nodes that are mirrored recursively. Meters arrive inside them.
    static let recursiveNodes = [
        "/devices/0/inputs",
        "/devices/0/outputs",
        "/devices/0/auxs",
    ]

    /// Global settings at the root. The root as a whole isn't subscribed: it holds the `MeterPulse` counter.
    public static let rootSettings = [
        "SampleRate", "ClockSource", "ClockLocked", "MaxDelayComp", "ClipHold", "PeakHold",
        "PostFaderMetering", "TotalDSPLoad", "TotalPGMLoad", "Version", "AudioStreaming",
        "TalkbackOn",
    ]

    /// Device settings at `/devices/0`: the node itself isn't subscribed recursively.
    public static let deviceSettings = ["DeviceName", "TOSLink"]

    private func loadAndSubscribe() async throws {
        let device = try await session.get("/devices/0")
        if let data = device.data { merge(PropertyTree.flatten(data, at: "/devices/0")) }

        for node in Self.recursiveNodes {
            let message = try await session.get(node, query: ["recursive": "1"])
            if let data = message.data { merge(PropertyTree.flatten(data, at: node)) }
        }
        let root = try await session.get("/")
        if let data = root.data {
            let all = PropertyTree.flatten(data, at: "/")
            let wanted = Set(Self.rootSettings.map { "/" + $0 })
            merge(all.filter { wanted.contains($0.key) })
        }

        for node in Self.recursiveNodes {
            try await session.subscribe(node, recursive: true)
            subscribed.append((node, true))
        }
        // Properties of the device itself (AltMonSelection, HP1SendPostFader…): subscribe to the node without children.
        try await session.subscribe("/devices/0")
        subscribed.append(("/devices/0", false))
        for name in Self.rootSettings {
            try await session.subscribe("/\(name)/value")
            subscribed.append(("/\(name)/value", false))
        }
        for name in Self.deviceSettings {
            try await session.subscribe("/devices/0/\(name)/value")
            subscribed.append(("/devices/0/\(name)/value", false))
        }
    }

    private func merge(_ incoming: [String: PropertyInfo]) {
        for (key, info) in incoming {
            if Self.isMeter(key) {
                meters.stage(key, info.value)
            } else {
                properties[key] = info
            }
        }
        meters.flush()
    }

    private func listen() {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            guard let stream = await self?.session.events() else { return }
            for await event in stream {
                self?.handle(event)
            }
        }
    }

    private func handle(_ event: SessionEvent) {
        switch event {
        case .message(let message):
            if let node = Self.meterNode(message.path) {
                // A reply to `pollMeters`.
                polledMeters.remove(node)
                if let data = message.data {
                    for (key, info) in PropertyTree.flatten(data, at: node) { meters.stage(key, info.value) }
                }
                return
            }
            guard message.error == nil, let data = message.data,
                  let path = PropertyTree.propertyPath(fromMessagePath: message.path) else { return }
            apply(path, data)
        case .disconnected(let reason):
            connection = .failed(String(localized: "connection closed: \(reason)"))
            meterTimer?.cancel()
        case .connected, .malformed:
            break
        }
    }

    /// For tests: values without an Engine.
    func applyForTesting(_ values: [String: JSONValue]) {
        for (path, value) in values { apply(path, value) }
    }

    private func apply(_ path: String, _ value: JSONValue) {
        if Self.isMeter(path) {
            if path != "/MeterPulse" { lastMeterPush = .now }
            meters.stage(path, value)
            return
        }
        if var info = properties[path] {
            guard info.value != value else { return }
            info.value = value
            properties[path] = info
        } else {
            properties[path] = PropertyInfo(value: value)
        }
    }

    /// Local optimistic update without writing to the Engine (the caller does the write).
    func applyLocal(_ path: String, _ value: JSONValue) { apply(path, value) }

    static func isMeter(_ path: String) -> Bool {
        path.contains("/meters/") || path == "/MeterPulse"
    }

    private func startMeterTimer() {
        meterTimer?.cancel()
        polledMeters.removeAll()
        meterTimer = Task { [weak self] in
            var tick = 0
            var nodes: [String] = []
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let self else { return }
                if tick % 30 == 0 { nodes = self.metersToPoll() }
                // With the window hidden only the AI may ask for the levels: twice a second is enough.
                if tick % (self.meters.isVisible ? 2 : 15) == 0 { await self.pollMeters(nodes) }
                tick += 1
                self.meters.flush()
            }
        }
    }

    /// The Engine sometimes stops pushing meters to its subscribers (properties still come), while `get` returns
    /// fresh levels. After a second without a push the shown meters are asked for ~15 times a second.
    @ObservationIgnored private var lastMeterPush = ContinuousClock.now
    @ObservationIgnored private var polledMeters: Set<String> = []
    @ObservationIgnored private var lastPoll = ContinuousClock.now

    private func pollMeters(_ nodes: [String]) async {
        let now = ContinuousClock.now
        guard now - lastMeterPush > .seconds(1) else { return }
        // The previous round must be answered first; a lost reply holds the polling for a second at most.
        guard polledMeters.isEmpty || now - lastPoll > .seconds(1) else { return }
        lastPoll = now
        polledMeters = Set(nodes)
        for node in nodes {
            do { try await session.request(node, query: ["recursive": "1"]) } catch { return }
        }
    }

    /// Meters the mixer shows: visible strips, AUX returns and the first pair of every output.
    func metersToPoll() -> [String] {
        let device = "/devices/0"
        let strips = visibleInputs.flatMap { index in
            (bool("\(device)/inputs/\(index)/Stereo") ? [0, 1] : [0]).map { "\(device)/inputs/\(index)/meters/\($0)" }
        }
        let others = childIndices(of: device + "/auxs").map { "\(device)/auxs/\($0)" } + childIndices(of: device + "/outputs").map { "\(device)/outputs/\($0)" }
        return strips + others.flatMap { node in meters.meterIndices(of: node).prefix(2).map { "\(node)/meters/\($0)" } }
    }

    /// `…/meters/N` — the node itself, not one of its values.
    static func meterNode(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[parts.count - 2] == "meters", Int(parts[parts.count - 1]) != nil else { return nil }
        return path
    }

    // MARK: - Writing

    typealias Write = @Sendable (EngineSession) async throws -> Void

    /// A single queue for all writes from the UI: separate `Task`s per write don't guarantee order,
    /// and for plugin parameters the order "touch → values → release" is mandatory.
    @ObservationIgnored private var writeQueue: AsyncStream<(label: String, op: Write)>.Continuation?

    private func enqueue(_ label: String, _ op: @escaping Write) {
        if writeQueue == nil {
            let (stream, continuation) = AsyncStream<(label: String, op: Write)>.makeStream()
            writeQueue = continuation
            let session = self.session
            Task { @MainActor [weak self] in
                for await item in stream {
                    do {
                        try await item.op(session)
                    } catch {
                        self?.lastError = "\(item.label): \(error)"
                    }
                }
            }
        }
        writeQueue?.yield((label, op))
    }

    /// Property write with an optimistic local update.
    public func set(_ path: String, _ value: JSONValue, continuous: Bool = false) {
        remember(path, value, source: .user)
        apply(path, value)
        enqueue(path) { try await $0.set(path, value, continuous: continuous) }
    }

    /// A write the app makes by itself to follow another change: it isn't a step of the undo history.
    func setAutomatically(_ path: String, _ value: JSONValue) {
        apply(path, value)
        let wire = Self.wireValue(path, value)
        enqueue(path) { try await $0.set(path, wire) }
    }

    // MARK: - Plugin parameters from the UI (gesture: touch, values, release)

    public func beginParameterTouch(_ parameterPath: String) {
        enqueue(parameterPath) { try await $0.touch(parameterPath, true) }
    }

    public func setParameterValue(_ parameterPath: String, normalized: Double) {
        remember(parameterPath + "/NormalizedValue", .number(normalized), source: .user)
        apply(parameterPath + "/NormalizedValue", .number(normalized))
        enqueue(parameterPath) { try await $0.setParameterValue(parameterPath, normalized: normalized) }
    }

    public func endParameterTouch(_ parameterPath: String) {
        enqueue(parameterPath) { try await $0.touch(parameterPath, false) }
    }

    /// A write that waits to be sent and returns an error. For MCP: the AI must know whether it went through.
    public func write(_ path: String, _ value: JSONValue, continuous: Bool = false, source: WriteSource = .agent(String(localized: "AI"))) async throws {
        remember(path, value, source: source)
        apply(path, value)
        try await session.set(path, value, continuous: continuous)
    }

    public func writePluginParameter(_ parameterPath: String, normalized: Double, source: WriteSource = .agent(String(localized: "AI"))) async throws {
        remember(parameterPath + "/NormalizedValue", .number(normalized), source: source)
        apply(parameterPath + "/NormalizedValue", .number(normalized))
        try await session.setPluginParameter(parameterPath, normalized: normalized)
    }

    /// Re-reads a whole node: after a plugin is loaded, the slot gets parameters.
    /// Old properties under the node are removed so the previous plugin's parameters don't linger.
    public func refresh(_ node: String) async throws {
        let message = try await session.get(node, query: ["recursive": "1"])
        guard let data = message.data else { return }
        let prefix = node + "/"
        for key in properties.keys where key.hasPrefix(prefix) { properties[key] = nil }
        merge(PropertyTree.flatten(data, at: node))
        // A recursive subscription to inputs doesn't catch nodes that appear later
        // (parameters of a freshly inserted plugin), so we subscribe to the node separately.
        if !subscribed.contains(where: { $0.path == node && $0.recursive }) {
            try await session.subscribe(node, recursive: true)
            subscribed.append((node, true))
        }
    }

    /// A one-off parameter write (a click on an option, value entry): a touch around a single write.
    public func setPluginParameter(_ parameterPath: String, normalized: Double) {
        remember(parameterPath + "/NormalizedValue", .number(normalized), source: .user)
        apply(parameterPath + "/NormalizedValue", .number(normalized))
        enqueue(parameterPath) { try await $0.setPluginParameter(parameterPath, normalized: normalized) }
    }

    // MARK: - History

    /// Puts a write into the history. Only device properties are recorded: global settings (sample rate, clock)
    /// are dangerous to undo with ⌘Z. When a plugin is changed, the old plugin's parameters and power go into "before",
    /// so that undo restores it completely.
    func remember(_ path: String, _ value: JSONValue, source: WriteSource) {
        guard path.hasPrefix("/devices/"), !history.isSuspended else { return }
        var before: [String: JSONValue] = [:]
        if let old = properties[path]?.value { before[path] = old }
        if path.hasSuffix("/EffectName"), !SnapshotDiff.same(properties[path]?.value, value) {
            let node = String(path.dropLast("/EffectName".count))
            if let power = properties[node + "/Power"]?.value { before[node + "/Power"] = power }
            let prefix = node + "/parameters/"
            for (key, info) in properties where key.hasPrefix(prefix) && key.hasSuffix("/NormalizedValue") {
                before[key] = info.value
            }
        }
        history.record(label: historyLabel(path), before: before, after: [path: value], source: source)
    }

    /// "ANALOG 1 · FaderLevel" — the step label for the "Undo" menu.
    public func historyLabel(_ path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        var subject = ""
        if parts.count > 3, let index = Int(parts[3]) {
            switch parts[2] {
            case "inputs": subject = inputName(index)
            case "auxs": subject = string("/devices/0/auxs/\(index)/Name") ?? "AUX \(index + 1)"
            case "outputs": subject = string("/devices/0/outputs/\(index)/Name") ?? String(localized: "output \(index + 1)")
            default: break
            }
        }
        var property = parts.last ?? path
        if SnapshotScope.isParameter(path), parts.count >= 2 {
            property = string(SnapshotScope.parameterPath(path) + "/Name") ?? String(localized: "parameter")
        }
        return subject.isEmpty ? property : "\(subject) · \(property)"
    }
}
