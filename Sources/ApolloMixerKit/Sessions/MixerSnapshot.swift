import Foundation

/// A mixer snapshot: Engine property values by path and the host's CPU chains.
///
/// Paths are absolute (`/devices/0/inputs/0/FaderLevel`), values are as the Engine reports them.
/// Plugin parameters are stored by `.../parameters/N/NormalizedValue`; the snapshot also holds
/// the slot's `EffectName`, so on load parameters are applied only to the same plugin.
public struct MixerSnapshot: Codable, Equatable, Sendable {
    public static let currentFormat = 1
    public static let fileExtension = "apollosession"

    public var format = MixerSnapshot.currentFormat
    public var name: String
    public var created: Date
    public var device: String?
    public var values: [String: JSONValue]
    /// CPU chains (the AU host). `nil` — a snapshot without the host (scenes).
    public var host: [HostChainConfig]?

    public init(name: String, created: Date = Date(), device: String? = nil, values: [String: JSONValue], host: [HostChainConfig]? = nil) {
        self.name = name
        self.created = created
        self.device = device
        self.values = values
        self.host = host
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> MixerSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(MixerSnapshot.self, from: data)
        guard snapshot.format <= currentFormat else {
            throw SnapshotError(String(localized: "The file was saved by a newer version of Apollo Mixer (format \(snapshot.format))."))
        }
        return snapshot
    }
}

public struct SnapshotError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ message: String) { description = message }
}

// MARK: - What goes into a snapshot

/// Snapshot rules: a whitelist of properties. The Engine's `readonly` flag is unreliable (`Name`, `Type` don't have it),
/// so only what the user changes in the mixer is taken.
public enum SnapshotScope {
    static let device = "/devices/0"
    /// Insert slots the mixer shows (the Engine has 8, Console shows 4).
    static let insertSlots = 0..<4

    static let inputProperties: Set<String> = ["FaderLevel", "Pan", "Pan2", "Mute", "Solo"]
    static let preampProperties: Set<String> = ["Gain", "Pad", "Phase", "LowCut", "48V"]
    static let sendProperties: Set<String> = ["Gain", "Pan", "Bypass"]
    static let effectProperties: Set<String> = ["EffectName", "Power"]
    static let auxProperties: Set<String> = ["FaderLevel", "Mute", "MixToMono", "SendPostFader"]
    static let outputProperties: Set<String> = ["CRMonitorLevel", "Mute", "DimOn", "MixToMono"]
    /// Headphone/LINE 3/4 source (MIX/CUE) — only on outputs 0 and 1. On 5 and 6 the Engine sends "default" after ALT.
    static let cueSourceOutputs: Set<Int> = [0, 1]

    /// Takes everything that belongs in the snapshot from the Engine mirror.
    public static func capture(_ properties: [String: JSONValue]) -> [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        for (path, value) in properties where includes(path, in: properties) {
            result[path] = value
        }
        return result
    }

    /// Whether the property belongs in the snapshot. `properties` is needed for conditions like "IOType — only on inputs with a preamp".
    public static func includes(_ path: String, in properties: [String: JSONValue]) -> Bool {
        guard path.hasPrefix(device + "/") else { return false }
        let parts = path.dropFirst(device.count + 1).split(separator: "/").map(String.init)
        guard parts.count >= 3, let index = Int(parts[1]) else { return false }
        let rest = Array(parts.dropFirst(2))
        switch parts[0] {
        case "inputs":
            let base = "\(device)/inputs/\(index)"
            // A strip without IOType is a service one (N/A); talkback lives its own life.
            guard let type = properties[base + "/IOType"]?.stringValue, type != "TalkbackMic" else { return false }
            return channelIncludes(rest, base: base, index: index, properties: properties)
        case "auxs":
            if rest.count == 1 { return auxProperties.contains(rest[0]) }
            if rest.count == 3, rest[0] == "sends" { return rest[2] == "Gain" || rest[2] == "Bypass" }
            return effectIncludes(rest)
        case "outputs":
            guard rest.count == 1 else { return false }
            return outputProperties.contains(rest[0]) || (rest[0] == "MixInSource" && cueSourceOutputs.contains(index))
        default:
            return false
        }
    }

    /// `rest` — the path inside an input strip: `["FaderLevel"]`, `["preamps", "0", "Gain"]`, `["effects", "1", "parameters", "3", "NormalizedValue"]`.
    static func channelIncludes(_ rest: [String], base: String, index: Int, properties: [String: JSONValue]) -> Bool {
        let hasPreamp = properties[base + "/preamps/0/Gain"] != nil
        if rest.count == 1 {
            if inputProperties.contains(rest[0]) { return true }
            if rest[0] == "IOType" { return hasPreamp }
            // Stereo is written by the left half of the pair, the right one follows it.
            if rest[0] == "Stereo" { return index % 2 == 0 }
            return false
        }
        if rest[0] == "sends", rest.count == 3 { return sendProperties.contains(rest[2]) }
        if rest[0] == "preamps", rest.count >= 3, rest[1] == "0" {
            if rest.count == 3 { return preampProperties.contains(rest[2]) }
            // Unison slot: preamps/0/effects/0/…
            if rest[2] == "effects", rest.count >= 5, rest[3] == "0" { return effectIncludes(Array(rest.dropFirst(2))) }
            return false
        }
        return effectIncludes(rest)
    }

    /// `rest` starts with `effects`.
    static func effectIncludes(_ rest: [String]) -> Bool {
        guard rest.count >= 3, rest[0] == "effects", let slot = Int(rest[1]), insertSlots.contains(slot) else { return false }
        if rest.count == 3 { return effectProperties.contains(rest[2]) }
        return rest.count == 5 && rest[2] == "parameters" && Int(rest[3]) != nil && rest[4] == "NormalizedValue"
    }

    // MARK: - Path parsing

    /// The slot node for a parameter or slot property path: `…/effects/1/parameters/3/NormalizedValue` → `…/effects/1`.
    public static func effectNode(of path: String) -> String? {
        guard let range = path.range(of: "/effects/", options: .backwards) else { return nil }
        let tail = path[range.upperBound...]
        let slot = tail.prefix { $0.isNumber }
        guard !slot.isEmpty else { return nil }
        return String(path[..<range.upperBound]) + slot
    }

    public static func isParameter(_ path: String) -> Bool {
        path.hasSuffix("/NormalizedValue") && path.contains("/parameters/")
    }

    /// Parameter path without `/NormalizedValue` — that's what `SetTouch` and the parameter write expect.
    public static func parameterPath(_ path: String) -> String {
        String(path.dropLast("/NormalizedValue".count))
    }
}

// MARK: - Difference

/// What needs to be written for the mixer to reach the target values. Writes are split into phases:
/// first structure (stereo, input type), then plugin swaps, then ordinary values and parameters.
/// Parameters of slots where the plugin changes aren't included: they appear only after loading,
/// and the second pass computes them.
public struct SnapshotDiff: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        public let path: String
        public let old: JSONValue?
        public let new: JSONValue
    }

    public var structure: [Change] = []
    public var plugins: [Change] = []
    public var values: [Change] = []
    public var parameters: [Change] = []
    /// Paths that aren't in the current mixer (a different device, the parameter didn't arrive): not applied.
    public var missing: [String] = []
    /// Parameters deferred until the plugin is loaded.
    public var deferred: [String] = []

    public var all: [Change] { structure + plugins + values + parameters }
    public var isEmpty: Bool { all.isEmpty }
    public var count: Int { all.count }

    public static let tolerance = 1e-4

    public static func compute(current: [String: JSONValue], target: [String: JSONValue]) -> SnapshotDiff {
        var diff = SnapshotDiff()
        var changingSlots = Set<String>()
        for (path, value) in target where path.hasSuffix("/EffectName") {
            if !same(current[path], value) { changingSlots.insert(String(path.dropLast("/EffectName".count))) }
        }
        for path in target.keys.sorted() {
            let value = target[path]!
            let isParameter = SnapshotScope.isParameter(path)
            if isParameter, let node = SnapshotScope.effectNode(of: path), changingSlots.contains(node) {
                diff.deferred.append(path)
                continue
            }
            guard let old = current[path] else {
                diff.missing.append(path)
                continue
            }
            guard !same(old, value) else { continue }
            let change = Change(path: path, old: old, new: value)
            if path.hasSuffix("/Stereo") || path.hasSuffix("/IOType") {
                diff.structure.append(change)
            } else if path.hasSuffix("/EffectName") {
                diff.plugins.append(change)
            } else if isParameter {
                diff.parameters.append(change)
            } else {
                diff.values.append(change)
            }
        }
        return diff
    }

    /// Numbers are compared with a tolerance: the Engine rounds floats, and a bool sometimes arrives as a number.
    public static func same(_ a: JSONValue?, _ b: JSONValue?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (.number(let x)?, .number(let y)?): return abs(x - y) <= tolerance
        case (.bool(let x)?, .number(let y)?), (.number(let y)?, .bool(let x)?): return x == (y != 0)
        default: return a == b
        }
    }
}
