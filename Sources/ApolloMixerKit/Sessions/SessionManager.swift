import Foundation
import Observation

/// A scene is a mixer snapshot without CPU chains, stored in the app and recalled with one click.
public struct MixerScene: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var created = Date()
    public var values: [String: JSONValue]

    public init(name: String, values: [String: JSONValue]) {
        self.name = name
        self.values = values
    }
}

/// Sessions (files), scenes and A/B, strip and plugin presets. Shared by the UI and MCP.
@MainActor
@Observable
public final class SessionManager {
    public enum Slot: String, Sendable { case a = "A", b = "B" }

    public let mixer: MixerState
    public let host: AudioHost?
    public let presets: PresetStore
    public let root: URL

    /// File of the open session.
    public private(set) var currentURL: URL?
    public private(set) var busy = false
    /// Result of the last apply — for the status row.
    public private(set) var lastMessage: String?
    public private(set) var scenes: [MixerScene] = []
    public private(set) var activeScene: UUID?
    /// A/B: snapshots of the two mix variants and which one is in the mixer now.
    public private(set) var slotA: [String: JSONValue]?
    public private(set) var slotB: [String: JSONValue]?
    public private(set) var activeSlot: Slot = .a
    /// Counter of preset changes — so the lists in the UI re-read.
    public private(set) var presetsRevision = 0

    public init(mixer: MixerState, host: AudioHost?, root: URL = SessionManager.defaultRoot) {
        self.mixer = mixer
        self.host = host
        self.root = root
        self.presets = PresetStore(root: root)
        loadScenes()
    }

    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ApolloMixer", isDirectory: true)
    }

    public var sessionsDirectory: URL { root.appendingPathComponent("Sessions", isDirectory: true) }
    var scenesURL: URL { root.appendingPathComponent("scenes.json") }

    // MARK: - Sessions

    public func makeSnapshot(name: String, includeHost: Bool = true) -> MixerSnapshot {
        MixerSnapshot(
            name: name,
            device: mixer.string("/devices/0/DeviceName"),
            values: mixer.captureSnapshotValues(),
            host: includeHost ? host?.snapshotChains() : nil
        )
    }

    public func save(to url: URL) throws {
        guard mixer.connection == .connected else { throw SnapshotError(String(localized: "No connection to the Engine: nothing to save.")) }
        let snapshot = makeSnapshot(name: url.deletingPathExtension().lastPathComponent)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try snapshot.encoded().write(to: url, options: .atomic)
        currentURL = url
        lastMessage = String(localized: "Session “\(snapshot.name)” saved: \(snapshot.values.count) values")
    }

    public func read(_ url: URL) throws -> MixerSnapshot {
        try MixerSnapshot.decode(Data(contentsOf: url))
    }

    /// Channels where loading will turn on 48V. The caller asks the person and passes `allowPhantom`.
    public func phantomChannels(in values: [String: JSONValue]) -> [String] {
        mixer.diff(to: values).all
            .filter { $0.path.hasSuffix("/48V") && $0.new.boolValue == true }
            .map { mixer.historyLabel($0.path).components(separatedBy: " · ").first ?? $0.path }
    }

    /// Loads a session: applies only the difference, plus CPU chains if the file has them.
    @discardableResult
    public func load(_ snapshot: MixerSnapshot, url: URL? = nil, allowPhantom: Bool, source: WriteSource = .user) async -> ApplyReport {
        busy = true
        defer { busy = false }
        var report = await mixer.applyValues(snapshot.values, recordAs: String(localized: "Loading “\(snapshot.name)”"), source: source, allowPhantom: allowPhantom)
        if let chains = snapshot.host, let host {
            report.applied += await host.restoreChains(chains)
        }
        if let url { currentURL = url }
        activeScene = nil
        lastMessage = "«\(snapshot.name)»: \(report.summary)"
        return report
    }

    /// Sessions in the app folder (for the AI and the "Recent" menu).
    public func savedSessions() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == MixerSnapshot.fileExtension }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Session path by name: "Vocal" → `<root>/Sessions/Vocal.apollosession`. An absolute path is taken as is.
    public func sessionURL(_ nameOrPath: String) -> URL {
        if nameOrPath.hasPrefix("/") || nameOrPath.hasPrefix("~") {
            let url = URL(fileURLWithPath: (nameOrPath as NSString).expandingTildeInPath)
            return url.pathExtension.isEmpty ? url.appendingPathExtension(MixerSnapshot.fileExtension) : url
        }
        var name = PresetStore.fileName(nameOrPath)
        if name.hasSuffix("." + MixerSnapshot.fileExtension) { name = String(name.dropLast(MixerSnapshot.fileExtension.count + 1)) }
        return sessionsDirectory.appendingPathComponent(name).appendingPathExtension(MixerSnapshot.fileExtension)
    }

    // MARK: - Scenes

    @discardableResult
    public func saveScene(_ name: String) -> MixerScene {
        let scene = MixerScene(name: name, values: mixer.captureSnapshotValues())
        if let index = scenes.firstIndex(where: { $0.name == name }) {
            scenes[index].values = scene.values
            scenes[index].created = scene.created
            activeScene = scenes[index].id
        } else {
            scenes.append(scene)
            activeScene = scene.id
        }
        persistScenes()
        lastMessage = String(localized: "Scene “\(name)” saved")
        return scenes.first { $0.name == name } ?? scene
    }

    @discardableResult
    public func recallScene(_ id: UUID, allowPhantom: Bool = false, source: WriteSource = .user) async -> ApplyReport? {
        guard let scene = scenes.first(where: { $0.id == id }) else { return nil }
        busy = true
        defer { busy = false }
        let report = await mixer.applyValues(scene.values, recordAs: String(localized: "Scene “\(scene.name)”"), source: source, allowPhantom: allowPhantom)
        activeScene = id
        lastMessage = String(localized: "Scene “\(scene.name)”: \(report.summary)")
        return report
    }

    public func scene(named name: String) -> MixerScene? {
        scenes.first { $0.name.lowercased() == name.lowercased() }
    }

    public func renameScene(_ id: UUID, to name: String) {
        guard let index = scenes.firstIndex(where: { $0.id == id }), !name.isEmpty else { return }
        scenes[index].name = name
        persistScenes()
    }

    public func deleteScene(_ id: UUID) {
        scenes.removeAll { $0.id == id }
        if activeScene == id { activeScene = nil }
        persistScenes()
    }

    /// Updates the scene with the current mixer state.
    public func updateScene(_ id: UUID) {
        guard let index = scenes.firstIndex(where: { $0.id == id }) else { return }
        scenes[index].values = mixer.captureSnapshotValues()
        scenes[index].created = Date()
        persistScenes()
        lastMessage = String(localized: "Scene “\(scenes[index].name)” updated")
    }

    private func loadScenes() {
        guard let data = try? Data(contentsOf: scenesURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        scenes = (try? decoder.decode([MixerScene].self, from: data)) ?? []
    }

    private func persistScenes() {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(scenes).write(to: scenesURL, options: .atomic)
        } catch {
            lastMessage = String(localized: "Scenes could not be saved: \(error.localizedDescription)")
        }
    }

    // MARK: - A/B

    /// Toggles A/B: the current mix is remembered in the active slot, the other one comes into the mixer.
    /// The first press copies the current mix into both slots — after that, edits live in B.
    @discardableResult
    public func toggleAB(source: WriteSource = .user) async -> ApplyReport? {
        let current = mixer.captureSnapshotValues()
        let next: Slot = activeSlot == .a ? .b : .a
        switch activeSlot {
        case .a: slotA = current
        case .b: slotB = current
        }
        let target = (next == .a ? slotA : slotB) ?? current
        if next == .a { slotA = target } else { slotB = target }
        busy = true
        defer { busy = false }
        let report = await mixer.applyValues(target, recordAs: "A/B → \(next.rawValue)", source: source, allowPhantom: false)
        activeSlot = next
        lastMessage = String(localized: "Variant \(next.rawValue): \(report.summary)")
        return report
    }

    /// Copies the current mix to the other slot (A → B or B → A).
    public func copyToOtherSlot() {
        let current = mixer.captureSnapshotValues()
        if activeSlot == .a { slotB = current } else { slotA = current }
        lastMessage = String(localized: "Variant \(activeSlot.rawValue) copied to \(activeSlot == .a ? "B" : "A")")
    }

    // MARK: - Strip presets

    public func stripPresets() -> [StripPreset] { presets.stripPresets() }

    public func saveStripPreset(_ name: String, channel index: Int) throws -> StripPreset {
        let base = "/devices/0/inputs/\(index)"
        let preset = StripPreset.capture(name: name, base: base, from: mixer.captureSnapshotValues(), source: mixer.inputName(index))
        try presets.save(preset)
        presetsRevision += 1
        lastMessage = String(localized: "Strip preset “\(name)” saved")
        return preset
    }

    @discardableResult
    public func applyStripPreset(_ preset: StripPreset, channel index: Int, source: WriteSource = .user) async -> ApplyReport {
        busy = true
        defer { busy = false }
        let report = await mixer.applyValues(preset.target(base: "/devices/0/inputs/\(index)"),
                                             recordAs: String(localized: "Preset “\(preset.name)” → \(mixer.inputName(index))"), source: source)
        lastMessage = "\(mixer.inputName(index)) ← «\(preset.name)»: \(report.summary)"
        return report
    }

    public func deleteStripPreset(_ name: String) {
        try? presets.deleteStripPreset(name)
        presetsRevision += 1
    }

    // MARK: - Plugin presets

    public func pluginPresets(for plugin: String) -> [PluginPreset] { presets.pluginPresets(for: plugin) }

    public func savePluginPreset(_ name: String, effect: String) throws -> PluginPreset {
        guard let preset = PluginPreset.capture(name: name, effect: effect, mixer: mixer) else {
            throw SnapshotError(String(localized: "The slot is empty: nothing to save."))
        }
        try presets.save(preset)
        presetsRevision += 1
        lastMessage = String(localized: "Preset “\(name)” for \(PresetStore.displayName(preset.plugin)) saved")
        return preset
    }

    @discardableResult
    public func applyPluginPreset(_ preset: PluginPreset, effect: String, source: WriteSource = .user) async throws -> ApplyReport {
        guard mixer.string(effect + "/EffectName") == preset.plugin else {
            throw SnapshotError(String(localized: "The preset is for \(PresetStore.displayName(preset.plugin)), but the slot has \(PresetStore.displayName(mixer.string(effect + "/EffectName") ?? String(localized: "nothing"))).")) 
        }
        let names = Dictionary(uniqueKeysWithValues: mixer.pluginParameters(effect).map { ($0.index, $0.name) })
        busy = true
        defer { busy = false }
        let report = await mixer.applyValues(preset.target(effect: effect, names: names),
                                             recordAs: "\(PresetStore.displayName(preset.plugin)) ← «\(preset.name)»", source: source)
        lastMessage = "\(PresetStore.displayName(preset.plugin)) ← «\(preset.name)»: \(report.summary)"
        return report
    }

    public func deletePluginPreset(_ name: String, plugin: String) {
        try? presets.deletePluginPreset(name, plugin: plugin)
        presetsRevision += 1
    }
}
