import Foundation

/// Output mix (cue): HP, LINE 3/4, CUE 3/4. Built from the sends `inputs/N/sends/M` with `ID == cueK`.
///
/// What lives in the Engine (Twin X Gen 2, verified by a write with read-back):
/// - `outputs/K-1` — the cue output: `MixInSource` `"mon"` (listens to the main mix) or `"cue"` (its own mix), `MixToMono`, meters;
/// - `inputs/N/sends/M`: `GainTapered`/`Gain`, `Pan`, `Bypass` (send mute);
/// - `auxs/A/sends/S` with the same `ID` — the AUX return into this mix (a stereo return has no pan);
/// - `/devices/0/HP{K}SendPostFader` — sends to this cue before or after the fader.
public struct OutputMix: Identifiable, Hashable, Sendable {
    /// `cue1`…`cue4` — that's how a send names itself in `ID`.
    public let id: String
    /// Cue bus number, one-based.
    public let number: Int
    /// Index of the cue output in `/devices/0/outputs`.
    public let output: Int
    public let name: String

    public var outputPath: String { "/devices/0/outputs/\(output)" }
    public var postFaderPath: String { "/devices/0/HP\(number)SendPostFader" }
}

/// Source of a cue output, the MIX/CUE switch.
public enum OutputMixSource: String, Sendable, CaseIterable {
    /// The output listens to the main (monitor) mix.
    case mix = "mon"
    /// The output listens to its own mix built from sends.
    case cue = "cue"

    public var title: String { self == .mix ? "MIX" : "CUE" }
}

/// ALT monitors. On Twin X the single ALT is the LINE 3/4 output (`outputs/6`).
///
/// - `MaxAltMons` (readonly) — how many ALTs the device supports;
/// - `outputs/N/AltMonEnabled` — the output is assigned as an ALT monitor (in Console it's "Alt Count").
///   While it is ALT, this output's cue mix is off (`Active=false`);
/// - `AltMonSelection` — what is playing now: 0 = MAIN, 1 = ALT 1, 2 = ALT 2;
/// - `outputs/N/AltMonTrim` — ALT level trim, −30…30 dB.
public struct AltMonitors: Equatable, Sendable {
    public var maxAlts: Int
    /// Outputs that can be ALT, in order ALT 1, ALT 2.
    public var outputs: [Int]
    /// Which of them are currently assigned as ALT.
    public var enabled: [Int]
    public var selection: Int

    public var isAvailable: Bool { maxAlts > 0 && !outputs.isEmpty }
    /// How many options the switch has: MAIN plus the assigned ALTs.
    public var choices: Int { 1 + enabled.count }

    public static func label(_ selection: Int) -> String { selection == 0 ? "MAIN" : "ALT \(selection)" }
}

extension MixerState {
    static let devicePath = "/devices/0"

    /// Active cue mixes of the device. LINE 3/4 assigned as an ALT monitor doesn't appear here.
    public var outputMixes: [OutputMix] {
        allOutputMixes.filter { bool($0.outputPath + "/Active") }
    }

    /// All cue outputs, including inactive ones.
    public var allOutputMixes: [OutputMix] {
        let cueOutputs = childIndices(of: "\(Self.devicePath)/outputs").filter {
            string("\(Self.devicePath)/outputs/\($0)/IOType") == "Cue"
        }
        return cueOutputs.enumerated().map { position, index in
            let number = position + 1
            let name = string("\(Self.devicePath)/outputs/\(index)/Name") ?? "CUE \(number)"
            return OutputMix(id: "cue\(number)", number: number, output: index, name: name)
        }
    }

    /// A mix by output name ("HP", "line 3/4", "LINE 3-4"), by `cueN` or by number.
    public func outputMix(named raw: String) -> OutputMix? {
        let key = Self.mixKey(raw)
        return allOutputMixes.first {
            Self.mixKey($0.name) == key || $0.id == key || String($0.number) == key
        }
    }

    static func mixKey(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "/")
    }

    /// Send path of a node (`/devices/0/inputs/3` or `/devices/0/auxs/0`) into this mix.
    public func sendPath(from node: String, to mix: OutputMix) -> String? {
        childIndices(of: node + "/sends")
            .first { string("\(node)/sends/\($0)/ID") == mix.id }
            .map { "\(node)/sends/\($0)" }
    }

    /// The send of a stereo AUX return has a `Pan` property, but without a value: there is no pan.
    public func sendHasPan(_ send: String) -> Bool { double(send + "/Pan") != nil }

    public func source(of mix: OutputMix) -> OutputMixSource {
        OutputMixSource(rawValue: string(mix.outputPath + "/MixInSource") ?? "") ?? .mix
    }

    /// Nodes that send into the mix: visible input strips, then AUX returns.
    public func mixSources(for mix: OutputMix) -> [(node: String, name: String, send: String)] {
        var result: [(String, String, String)] = []
        for index in visibleInputs {
            let node = "\(Self.devicePath)/inputs/\(index)"
            if let send = sendPath(from: node, to: mix) { result.append((node, inputName(index), send)) }
        }
        for index in childIndices(of: "\(Self.devicePath)/auxs") {
            let node = "\(Self.devicePath)/auxs/\(index)"
            if let send = sendPath(from: node, to: mix) { result.append((node, string(node + "/Name") ?? "AUX \(index + 1)", send)) }
        }
        return result
    }

    /// Writes for "copy the main mix into the cue": the fader level, pan and mute of the input strips
    /// become the level, pan and mute of the sends. AUX returns take their own fader and mute.
    public func copyMainMixWrites(to mix: OutputMix) -> [(path: String, value: JSONValue)] {
        var writes: [(String, JSONValue)] = []
        for source in mixSources(for: mix) {
            if let level = double(source.node + "/FaderLevel") { writes.append((source.send + "/Gain", .number(level))) }
            if sendHasPan(source.send), let pan = double(source.node + "/Pan") {
                writes.append((source.send + "/Pan", .number(pan)))
            }
            writes.append((source.send + "/Bypass", .bool(bool(source.node + "/Mute"))))
        }
        return writes
    }

    // MARK: - ALT

    public var altMonitors: AltMonitors {
        let outputs = childIndices(of: "\(Self.devicePath)/outputs").filter { has("\(Self.devicePath)/outputs/\($0)/AltMonEnabled") }
        return AltMonitors(
            maxAlts: Int(double("\(Self.devicePath)/MaxAltMons") ?? 0),
            outputs: outputs,
            enabled: outputs.filter { bool("\(Self.devicePath)/outputs/\($0)/AltMonEnabled") },
            selection: Int(double("\(Self.devicePath)/AltMonSelection") ?? 0)
        )
    }
}
