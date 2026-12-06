import Foundation

/// Insert printing (REC/MON) and Talkback.
///
/// REC/MON: the channel property `inputs/N/RecordPreEffects`. `true` — the pre-insert signal goes to the recording,
/// plugins are heard in monitoring only (MON). `false` — plugins are printed to the recording (REC).
/// This is the same property Console writes (`set …/RecordPreEffects/value?func_id=… true`).
/// There is no global property: Console's global switch writes to all strips.
/// For a stereo pair the Engine doesn't link the halves, so both are written.
///
/// Talkback: `/TalkbackOn` at the root turns on the Twin X built-in microphone (the strip with `IOType=TalkbackMic`).
/// The Engine itself turns on the monitor DIM for the duration of talkback and removes it afterwards.
/// Where talkback goes is set by this strip's fader and sends (HP and LINE 3-4 by default).
extension MixerState {
    public static let talkbackOnPath = "/TalkbackOn"

    // MARK: - Talkback

    /// Index of the built-in talkback microphone strip, if the device has one.
    public var talkbackInput: Int? {
        childIndices(of: "/devices/0/inputs").first { string("/devices/0/inputs/\($0)/IOType") == "TalkbackMic" }
    }

    public var talkbackOn: Bool { bool(Self.talkbackOnPath) }

    public func setTalkback(_ on: Bool) {
        set(Self.talkbackOnPath, .bool(on))
    }

    /// Talkback strip sends that the device has: (index, name). Twin X physically has no CUE 3/4 — hidden.
    public func talkbackSends() -> [(index: Int, name: String)] {
        guard let input = talkbackInput else { return [] }
        let base = "/devices/0/inputs/\(input)/sends"
        return childIndices(of: base).compactMap { send in
            guard let name = string("\(base)/\(send)/Name"), !name.hasPrefix("CUE ") else { return nil }
            return (send, name)
        }
    }

    // MARK: - Insert REC/MON

    public enum InsertPrint: String, Sendable, Equatable {
        /// Plugins are printed to the recording.
        case rec
        /// Plugins are in monitoring only, the dry signal goes to the recording.
        case mon
        /// Strips in different modes (for the global switch only).
        case mixed
    }

    /// `RecordPreEffects` paths of a strip: the left half and, for a stereo pair, the right half.
    public func recordPreEffectsPaths(_ index: Int) -> [String] {
        let base = "/devices/0/inputs/\(index)"
        guard has(base + "/RecordPreEffects") else { return [] }
        var paths = [base + "/RecordPreEffects"]
        let right = "/devices/0/inputs/\(index + 1)/RecordPreEffects"
        if bool(base + "/Stereo"), has(right) { paths.append(right) }
        return paths
    }

    /// Insert mode of a strip, `nil` — the strip has no such switch.
    public func insertPrint(_ index: Int) -> InsertPrint? {
        let path = "/devices/0/inputs/\(index)/RecordPreEffects"
        guard has(path) else { return nil }
        return bool(path) ? .mon : .rec
    }

    public func setInsertPrint(_ index: Int, _ mode: InsertPrint) {
        guard mode != .mixed else { return }
        for path in recordPreEffectsPaths(index) { set(path, .bool(mode == .mon)) }
    }

    /// Strips that have REC/MON: visible inputs (talkback isn't printed to the DAW with inserts).
    public var insertPrintInputs: [Int] {
        visibleInputs.filter { insertPrint($0) != nil }
    }

    /// Global mode as in Console: REC, MON or mixed.
    public var globalInsertPrint: InsertPrint {
        let modes = Set(insertPrintInputs.compactMap { insertPrint($0) })
        if modes.count == 1, let only = modes.first { return only }
        return modes.isEmpty ? .mon : .mixed
    }

    public func setAllInsertPrint(_ mode: InsertPrint) {
        for index in insertPrintInputs { setInsertPrint(index, mode) }
    }
}
