@testable import ApolloMixerKit
import Foundation
import Testing

/// ANALOG 1 (MON), ANALOG 2 (REC), VIRTUAL 1/2 (стерео, MON) и TALKBACK с посылами.
@MainActor
private func makeMixer() -> MixerState {
    let mixer = MixerState()
    var values: [String: JSONValue] = [:]
    for (index, stereo, active, type, recordPre) in [
        (0, false, true, "Mic", true),
        (1, false, true, "Mic", false),
        (12, true, true, "Virtual", true),
        (13, true, false, "Virtual", true),
        (20, false, true, "TalkbackMic", true),
    ] {
        let base = "/devices/0/inputs/\(index)"
        values[base + "/Stereo"] = .bool(stereo)
        values[base + "/Active"] = .bool(active)
        values[base + "/IOType"] = .string(type)
        values[base + "/RecordPreEffects"] = .bool(recordPre)
    }
    for (send, name, gain) in [(0, "AUX 1", -144.0), (2, "HP", -6), (3, "LINE 3-4", -6), (4, "CUE 3", -6)] {
        values["/devices/0/inputs/20/sends/\(send)/Name"] = .string(name)
        values["/devices/0/inputs/20/sends/\(send)/Gain"] = .number(gain)
    }
    values["/devices/0/inputs/20/FaderLevel"] = .number(-6)
    values["/TalkbackOn"] = .bool(false)
    mixer.applyForTesting(values)
    return mixer
}

@MainActor @Test func talkbackStripIsFoundAndHiddenFromInputs() {
    let mixer = makeMixer()
    #expect(mixer.talkbackInput == 20)
    #expect(!mixer.visibleInputs.contains(20))
    #expect(mixer.talkbackSends().map(\.name) == ["AUX 1", "HP", "LINE 3-4"])
    #expect(mixer.talkbackOn == false)
    mixer.setTalkback(true)
    #expect(mixer.talkbackOn)
}

@MainActor @Test func insertPrintFollowsRecordPreEffects() {
    let mixer = makeMixer()
    #expect(mixer.insertPrint(0) == .mon)
    #expect(mixer.insertPrint(1) == .rec)
    #expect(mixer.insertPrint(5) == nil)
    #expect(mixer.insertPrintInputs == [0, 1, 12])
    #expect(mixer.globalInsertPrint == .mixed)
    #expect(mixer.recordPreEffectsPaths(12) == ["/devices/0/inputs/12/RecordPreEffects", "/devices/0/inputs/13/RecordPreEffects"])

    mixer.setInsertPrint(12, .rec)
    #expect(mixer.bool("/devices/0/inputs/12/RecordPreEffects") == false)
    #expect(mixer.bool("/devices/0/inputs/13/RecordPreEffects") == false)

    mixer.setAllInsertPrint(.mon)
    #expect(mixer.globalInsertPrint == .mon)
    // Talkback общим переключателем не трогается.
    #expect(mixer.bool("/devices/0/inputs/20/RecordPreEffects"))
}

@MainActor @Test func snapshotReportsTalkbackAndPrint() {
    let mixer = makeMixer()
    let toolbox = MixerToolbox(mixer: mixer, catalog: PluginCatalog())
    guard case .object(let state) = toolbox.stateSnapshot() else { Issue.record("нет объекта"); return }
    #expect(state["inserts_print_all"] == .string("mixed"))
    guard case .object(let talkback)? = state["talkback"] else { Issue.record("нет talkback"); return }
    #expect(talkback["talk"] == .bool(false))
    #expect(talkback["level_db"] == .number(-6))
    guard case .object(let sends)? = talkback["sends_db"] else { Issue.record("нет посылов"); return }
    #expect(sends["HP"] == .number(-6))
    #expect(sends["CUE 3"] == nil)
    #expect(toolbox.tools().contains { $0.name == "set_talkback" })
    #expect(toolbox.tools().contains { $0.name == "set_insert_print" })
}
