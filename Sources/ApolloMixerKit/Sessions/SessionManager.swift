import Foundation
import Observation

/// Сцена — снимок микшера без CPU-цепочек, хранится в приложении и вызывается одним кликом.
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

/// Сессии (файлы), сцены и A/B, пресеты полос и плагинов. Общий для UI и MCP.
@MainActor
@Observable
public final class SessionManager {
    public enum Slot: String, Sendable { case a = "A", b = "B" }

    public let mixer: MixerState
    public let host: AudioHost?
    public let presets: PresetStore
    public let root: URL

    /// Файл открытой сессии.
    public private(set) var currentURL: URL?
    public private(set) var busy = false
    /// Итог последнего применения — для строки статуса.
    public private(set) var lastMessage: String?
    public private(set) var scenes: [MixerScene] = []
    public private(set) var activeScene: UUID?
    /// A/B: снимки двух вариантов микса и какой сейчас в микшере.
    public private(set) var slotA: [String: JSONValue]?
    public private(set) var slotB: [String: JSONValue]?
    public private(set) var activeSlot: Slot = .a
    /// Счётчик изменений пресетов — чтобы списки в UI перечитывались.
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

    // MARK: - Сессии

    public func makeSnapshot(name: String, includeHost: Bool = true) -> MixerSnapshot {
        MixerSnapshot(
            name: name,
            device: mixer.string("/devices/0/DeviceName"),
            values: mixer.captureSnapshotValues(),
            host: includeHost ? host?.snapshotChains() : nil
        )
    }

    public func save(to url: URL) throws {
        guard mixer.connection == .connected else { throw SnapshotError("Нет связи с Engine: сохранять нечего.") }
        let snapshot = makeSnapshot(name: url.deletingPathExtension().lastPathComponent)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try snapshot.encoded().write(to: url, options: .atomic)
        currentURL = url
        lastMessage = "Сессия «\(snapshot.name)» сохранена: \(snapshot.values.count) значений"
    }

    public func read(_ url: URL) throws -> MixerSnapshot {
        try MixerSnapshot.decode(Data(contentsOf: url))
    }

    /// Каналы, где загрузка включит 48V. Вызывающий спрашивает человека и передаёт `allowPhantom`.
    public func phantomChannels(in values: [String: JSONValue]) -> [String] {
        mixer.diff(to: values).all
            .filter { $0.path.hasSuffix("/48V") && $0.new.boolValue == true }
            .map { mixer.historyLabel($0.path).components(separatedBy: " · ").first ?? $0.path }
    }

    /// Загружает сессию: применяет только разницу, CPU-цепочки — если они есть в файле.
    @discardableResult
    public func load(_ snapshot: MixerSnapshot, url: URL? = nil, allowPhantom: Bool, source: WriteSource = .user) async -> ApplyReport {
        busy = true
        defer { busy = false }
        var report = await mixer.applyValues(snapshot.values, recordAs: "Загрузка «\(snapshot.name)»", source: source, allowPhantom: allowPhantom)
        if let chains = snapshot.host, let host {
            report.applied += await host.restoreChains(chains)
        }
        if let url { currentURL = url }
        activeScene = nil
        lastMessage = "«\(snapshot.name)»: \(report.summary)"
        return report
    }

    /// Сессии в папке приложения (для ИИ и меню «Недавние»).
    public func savedSessions() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == MixerSnapshot.fileExtension }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Путь сессии по имени: «Вокал» → `<root>/Sessions/Вокал.apollosession`. Абсолютный путь — как есть.
    public func sessionURL(_ nameOrPath: String) -> URL {
        if nameOrPath.hasPrefix("/") || nameOrPath.hasPrefix("~") {
            let url = URL(fileURLWithPath: (nameOrPath as NSString).expandingTildeInPath)
            return url.pathExtension.isEmpty ? url.appendingPathExtension(MixerSnapshot.fileExtension) : url
        }
        var name = PresetStore.fileName(nameOrPath)
        if name.hasSuffix("." + MixerSnapshot.fileExtension) { name = String(name.dropLast(MixerSnapshot.fileExtension.count + 1)) }
        return sessionsDirectory.appendingPathComponent(name).appendingPathExtension(MixerSnapshot.fileExtension)
    }

    // MARK: - Сцены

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
        lastMessage = "Сцена «\(name)» сохранена"
        return scenes.first { $0.name == name } ?? scene
    }

    @discardableResult
    public func recallScene(_ id: UUID, allowPhantom: Bool = false, source: WriteSource = .user) async -> ApplyReport? {
        guard let scene = scenes.first(where: { $0.id == id }) else { return nil }
        busy = true
        defer { busy = false }
        let report = await mixer.applyValues(scene.values, recordAs: "Сцена «\(scene.name)»", source: source, allowPhantom: allowPhantom)
        activeScene = id
        lastMessage = "Сцена «\(scene.name)»: \(report.summary)"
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

    /// Обновляет сцену текущим состоянием микшера.
    public func updateScene(_ id: UUID) {
        guard let index = scenes.firstIndex(where: { $0.id == id }) else { return }
        scenes[index].values = mixer.captureSnapshotValues()
        scenes[index].created = Date()
        persistScenes()
        lastMessage = "Сцена «\(scenes[index].name)» обновлена"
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
            lastMessage = "Сцены не сохранились: \(error.localizedDescription)"
        }
    }

    // MARK: - A/B

    /// Переключает A/B: текущий микс запоминается в активный слот, в микшер приходит другой.
    /// Первое нажатие копирует текущий микс в оба слота — дальше правки живут в B.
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
        lastMessage = "Вариант \(next.rawValue): \(report.summary)"
        return report
    }

    /// Копирует текущий микс в другой слот (A → B или B → A).
    public func copyToOtherSlot() {
        let current = mixer.captureSnapshotValues()
        if activeSlot == .a { slotB = current } else { slotA = current }
        lastMessage = "Вариант \(activeSlot.rawValue) скопирован в \(activeSlot == .a ? "B" : "A")"
    }

    // MARK: - Пресеты полос

    public func stripPresets() -> [StripPreset] { presets.stripPresets() }

    public func saveStripPreset(_ name: String, channel index: Int) throws -> StripPreset {
        let base = "/devices/0/inputs/\(index)"
        let preset = StripPreset.capture(name: name, base: base, from: mixer.captureSnapshotValues(), source: mixer.inputName(index))
        try presets.save(preset)
        presetsRevision += 1
        lastMessage = "Пресет полосы «\(name)» сохранён"
        return preset
    }

    @discardableResult
    public func applyStripPreset(_ preset: StripPreset, channel index: Int, source: WriteSource = .user) async -> ApplyReport {
        busy = true
        defer { busy = false }
        let report = await mixer.applyValues(preset.target(base: "/devices/0/inputs/\(index)"),
                                             recordAs: "Пресет «\(preset.name)» → \(mixer.inputName(index))", source: source)
        lastMessage = "\(mixer.inputName(index)) ← «\(preset.name)»: \(report.summary)"
        return report
    }

    public func deleteStripPreset(_ name: String) {
        try? presets.deleteStripPreset(name)
        presetsRevision += 1
    }

    // MARK: - Пресеты плагинов

    public func pluginPresets(for plugin: String) -> [PluginPreset] { presets.pluginPresets(for: plugin) }

    public func savePluginPreset(_ name: String, effect: String) throws -> PluginPreset {
        guard let preset = PluginPreset.capture(name: name, effect: effect, mixer: mixer) else {
            throw SnapshotError("Слот пуст: сохранять нечего.")
        }
        try presets.save(preset)
        presetsRevision += 1
        lastMessage = "Пресет «\(name)» для \(PresetStore.displayName(preset.plugin)) сохранён"
        return preset
    }

    @discardableResult
    public func applyPluginPreset(_ preset: PluginPreset, effect: String, source: WriteSource = .user) async throws -> ApplyReport {
        guard mixer.string(effect + "/EffectName") == preset.plugin else {
            throw SnapshotError("Пресет для \(PresetStore.displayName(preset.plugin)), а в слоте \(PresetStore.displayName(mixer.string(effect + "/EffectName") ?? "пусто")).")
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
