import Foundation

/// Strip preset: preamp, Unison and inserts with parameters. Paths are relative to the strip
/// (`preamps/0/Gain`, `effects/1/parameters/3/NormalizedValue`), so a preset fits any strip.
/// Fader, pan, sends, mute/solo, stereo and 48V aren't part of a preset: that's the mix, not the strip's sound.
public struct StripPreset: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var created: Date
    /// The strip the preset was taken from ("ANALOG 1") — for a hint.
    public var source: String?
    public var values: [String: JSONValue]

    public var id: String { name }

    public init(name: String, created: Date = Date(), source: String? = nil, values: [String: JSONValue]) {
        self.name = name
        self.created = created
        self.source = source
        self.values = values
    }

    /// Strip properties that aren't part of a preset.
    static let excluded: Set<String> = ["FaderLevel", "Pan", "Pan2", "Mute", "Solo", "Stereo", "preamps/0/48V"]

    /// A preset from the values of the `base` strip snapshot (`/devices/0/inputs/0`).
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

    /// Absolute paths for the `base` strip.
    public func target(base: String) -> [String: JSONValue] {
        Dictionary(uniqueKeysWithValues: values.map { (base + "/" + $0.key, $0.value) })
    }

    /// Names of the preset's plugins — for the list.
    public var plugins: [String] {
        values.filter { $0.key.hasSuffix("/EffectName") }
            .sorted { $0.key < $1.key }
            .compactMap { $0.value.stringValue.flatMap { $0.isEmpty ? nil : PresetStore.displayName($0) } }
    }
}

/// UAD plugin preset: normalized parameter values by number and name.
public struct PluginPreset: Codable, Equatable, Sendable, Identifiable {
    public struct Parameter: Codable, Equatable, Sendable {
        public var index: Int
        public var name: String
        public var normalized: Double
    }

    public var name: String
    /// Plugin name in the Engine (`UAD 1176LN`).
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

    /// A preset from the parameters of the `effect` slot.
    @MainActor
    public static func capture(name: String, effect: String, mixer: MixerState) -> PluginPreset? {
        guard let plugin = mixer.string(effect + "/EffectName"), !plugin.isEmpty else { return nil }
        let parameters = mixer.pluginParameters(effect).map { Parameter(index: $0.index, name: $0.name, normalized: $0.normalized) }
        return PluginPreset(name: name, plugin: plugin, parameters: parameters)
    }

    /// Target values for the `effect` slot. A parameter is looked up by number if the name matches, otherwise by name:
    /// that way a preset survives a plugin update in which parameters shifted.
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

/// Preset files: `<root>/Presets/Strips/*.json` and `<root>/Presets/Plugins/<plugin>/*.json`.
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

    /// File name without characters that bother the file system.
    static func fileName(_ name: String) -> String {
        let cleaned = name.map { "/:\\".contains($0) ? "-" : $0 }
        let result = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? "Untitled" : result
    }

    // MARK: - Strips

    public func stripPresets() -> [StripPreset] {
        load(StripPreset.self, in: stripsDirectory).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func save(_ preset: StripPreset) throws {
        try write(preset, to: stripsDirectory.appendingPathComponent(Self.fileName(preset.name) + ".json"))
    }

    public func deleteStripPreset(_ name: String) throws {
        try FileManager.default.removeItem(at: stripsDirectory.appendingPathComponent(Self.fileName(name) + ".json"))
    }

    // MARK: - Plugins

    public func pluginPresets(for plugin: String) -> [PluginPreset] {
        load(PluginPreset.self, in: pluginDirectory(plugin)).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// All plugin presets, by plugin name.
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

    // MARK: - Files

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
