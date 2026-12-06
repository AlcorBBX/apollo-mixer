import Foundation

/// Пресет полосы: преамп, Unison и вставки с параметрами. Пути — относительно полосы
/// (`preamps/0/Gain`, `effects/1/parameters/3/NormalizedValue`), поэтому пресет ложится на любую полосу.
/// Фейдер, pan, посылы, mute/solo, стерео и 48V в пресет не входят: это микс, а не звук полосы.
public struct StripPreset: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var created: Date
    /// Полоса, с которой снят пресет («ANALOG 1»), — для подсказки.
    public var source: String?
    public var values: [String: JSONValue]

    public var id: String { name }

    public init(name: String, created: Date = Date(), source: String? = nil, values: [String: JSONValue]) {
        self.name = name
        self.created = created
        self.source = source
        self.values = values
    }

    /// Свойства полосы, которые не входят в пресет.
    static let excluded: Set<String> = ["FaderLevel", "Pan", "Pan2", "Mute", "Solo", "Stereo", "preamps/0/48V"]

    /// Пресет из значений снимка полосы `base` (`/devices/0/inputs/0`).
    public static func capture(name: String, base: String, from snapshot: [String: JSONValue], source: String? = nil) -> StripPreset {
        let prefix = base + "/"
        var values: [String: JSONValue] = [:]
        for (path, value) in snapshot where path.hasPrefix(prefix) {
            let relative = String(path.dropFirst(prefix.count))
            if excluded.contains(relative) || relative.hasPrefix("sends/") { continue }
            values[relative] = value
        }
        return StripPreset(name: name, source: source, values: values)
    }

    /// Абсолютные пути для полосы `base`.
    public func target(base: String) -> [String: JSONValue] {
        Dictionary(uniqueKeysWithValues: values.map { (base + "/" + $0.key, $0.value) })
    }

    /// Имена плагинов пресета — для списка.
    public var plugins: [String] {
        values.filter { $0.key.hasSuffix("/EffectName") }
            .sorted { $0.key < $1.key }
            .compactMap { $0.value.stringValue.flatMap { $0.isEmpty ? nil : PresetStore.displayName($0) } }
    }
}

/// Пресет UAD-плагина: нормированные значения параметров по номеру и имени.
public struct PluginPreset: Codable, Equatable, Sendable, Identifiable {
    public struct Parameter: Codable, Equatable, Sendable {
        public var index: Int
        public var name: String
        public var normalized: Double
    }

    public var name: String
    /// Имя плагина в Engine (`UAD 1176LN`).
    public var plugin: String
    public var created: Date
    public var parameters: [Parameter]

    public var id: String { plugin + "/" + name }

    public init(name: String, plugin: String, created: Date = Date(), parameters: [Parameter]) {
        self.name = name
        self.plugin = plugin
        self.created = created
        self.parameters = parameters
    }

    /// Пресет из параметров слота `effect`.
    @MainActor
    public static func capture(name: String, effect: String, mixer: MixerState) -> PluginPreset? {
        guard let plugin = mixer.string(effect + "/EffectName"), !plugin.isEmpty else { return nil }
        let parameters = mixer.pluginParameters(effect).map { Parameter(index: $0.index, name: $0.name, normalized: $0.normalized) }
        return PluginPreset(name: name, plugin: plugin, parameters: parameters)
    }

    /// Целевые значения для слота `effect`. Параметр ищется по номеру, если имя совпадает, иначе по имени:
    /// так пресет переживает обновление плагина, где параметры сдвинулись.
    public func target(effect: String, names: [Int: String]) -> [String: JSONValue] {
        var byName: [String: Int] = [:]
        for (index, name) in names where byName[name] == nil { byName[name] = index }
        var result: [String: JSONValue] = [:]
        for parameter in parameters {
            let index: Int?
            if names[parameter.index] == parameter.name { index = parameter.index } else { index = byName[parameter.name] }
            guard let index else { continue }
            result[effect + "/parameters/\(index)/NormalizedValue"] = .number(parameter.normalized)
        }
        return result
    }
}

/// Файлы пресетов: `<root>/Presets/Strips/*.json` и `<root>/Presets/Plugins/<плагин>/*.json`.
public struct PresetStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    var stripsDirectory: URL { root.appendingPathComponent("Presets/Strips", isDirectory: true) }
    func pluginDirectory(_ plugin: String) -> URL {
        root.appendingPathComponent("Presets/Plugins", isDirectory: true)
            .appendingPathComponent(Self.fileName(PresetStore.displayName(plugin)), isDirectory: true)
    }

    /// «UAD 1176LN» → «1176LN».
    public static func displayName(_ engineName: String) -> String {
        engineName.hasPrefix("UAD ") ? String(engineName.dropFirst(4)) : engineName
    }

    /// Имя файла без символов, которые мешают файловой системе.
    static func fileName(_ name: String) -> String {
        let cleaned = name.map { "/:\\".contains($0) ? "-" : $0 }
        let result = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? "Без имени" : result
    }

    // MARK: - Полосы

    public func stripPresets() -> [StripPreset] {
        load(StripPreset.self, in: stripsDirectory).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func save(_ preset: StripPreset) throws {
        try write(preset, to: stripsDirectory.appendingPathComponent(Self.fileName(preset.name) + ".json"))
    }

    public func deleteStripPreset(_ name: String) throws {
        try FileManager.default.removeItem(at: stripsDirectory.appendingPathComponent(Self.fileName(name) + ".json"))
    }

    // MARK: - Плагины

    public func pluginPresets(for plugin: String) -> [PluginPreset] {
        load(PluginPreset.self, in: pluginDirectory(plugin)).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Все пресеты плагинов, по имени плагина.
    public func allPluginPresets() -> [PluginPreset] {
        let base = root.appendingPathComponent("Presets/Plugins", isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
        return folders.flatMap { load(PluginPreset.self, in: $0) }
            .sorted { ($0.plugin, $0.name) < ($1.plugin, $1.name) }
    }

    public func save(_ preset: PluginPreset) throws {
        try write(preset, to: pluginDirectory(preset.plugin).appendingPathComponent(Self.fileName(preset.name) + ".json"))
    }

    public func deletePluginPreset(_ name: String, plugin: String) throws {
        try FileManager.default.removeItem(at: pluginDirectory(plugin).appendingPathComponent(Self.fileName(name) + ".json"))
    }

    // MARK: - Файлы

    private func load<T: Decodable>(_ type: T.Type, in directory: URL) -> [T] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(T.self, from: data)
        }
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
