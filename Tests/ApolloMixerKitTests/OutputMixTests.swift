@testable import ApolloMixerKit
import Foundation
import Testing

/// A piece of the Twin X Gen 2 tree: ANALOG 1 (mono), VIRTUAL 1/2 (stereo), AUX 1, cue outputs HP and LINE 3/4, ALT on outputs/6.
@MainActor
private func twinX(lineIsAlt: Bool = false) -> MixerState {
    let mixer = MixerState()
    var v: [String: JSONValue] = [
        "/devices/0/MaxAltMons": .number(1),
        "/devices/0/AltMonSelection": .number(0),
        "/devices/0/HP1SendPostFader": .bool(false),
        "/devices/0/HP2SendPostFader": .bool(true),
        "/devices/0/outputs/6/AltMonEnabled": .bool(lineIsAlt),
        "/devices/0/outputs/6/AltMonTrim": .number(0),
        "/devices/0/outputs/6/IOType": .string("Headphone"),
        "/devices/0/outputs/4/IOType": .string("Monitor"),
    ]
    for (index, name, active) in [(0, "HP", true), (1, "LINE 3/4", !lineIsAlt), (2, "CUE 3", false), (3, "CUE 4", false)] {
        v["/devices/0/outputs/\(index)/IOType"] = .string("Cue")
        v["/devices/0/outputs/\(index)/Name"] = .string(name)
        v["/devices/0/outputs/\(index)/Active"] = .bool(active)
        v["/devices/0/outputs/\(index)/MixInSource"] = .string(index == 0 ? "cue" : "mon")
    }
    let ids = ["aux1", "aux2", "cue1", "cue2", "cue3", "cue4"]
    for (index, name, stereo, fader, pan, mute) in [(0, "ANALOG 1", false, -4.5, -0.25, false), (12, "VIRTUAL 1", true, 0.0, 0.0, true), (13, "VIRTUAL 2", false, 0.0, 0.0, false)] {
        let base = "/devices/0/inputs/\(index)"
        v[base + "/Name"] = .string(name)
        v[base + "/StereoName"] = .string(stereo ? "VIRTUAL 1/2" : name)
        v[base + "/Stereo"] = .bool(stereo || index == 13)
        v[base + "/Active"] = .bool(true)
        v[base + "/FaderLevel"] = .number(fader)
        v[base + "/Pan"] = .number(pan)
        v[base + "/Mute"] = .bool(mute)
        for (send, id) in ids.enumerated() {
            v[base + "/sends/\(send)/ID"] = .string(id)
            v[base + "/sends/\(send)/Gain"] = .number(-144)
            v[base + "/sends/\(send)/Pan"] = .number(0)
            v[base + "/sends/\(send)/Bypass"] = .bool(false)
        }
    }
    v["/devices/0/auxs/0/Name"] = .string("AUX 1")
    v["/devices/0/auxs/0/FaderLevel"] = .number(-10)
    v["/devices/0/auxs/0/Mute"] = .bool(false)
    for (send, id) in ["cue1", "cue2"].enumerated() {
        v["/devices/0/auxs/0/sends/\(send)/ID"] = .string(id)
        v["/devices/0/auxs/0/sends/\(send)/Gain"] = .number(-144)
        v["/devices/0/auxs/0/sends/\(send)/Pan"] = .null
        v["/devices/0/auxs/0/sends/\(send)/Bypass"] = .bool(false)
    }
    mixer.applyForTesting(v)
    return mixer
}

@MainActor @Test func outputMixesFollowCueOutputs() {
    let mixer = twinX()
    #expect(mixer.outputMixes.map(\.name) == ["HP", "LINE 3/4"])
    #expect(mixer.outputMixes.map(\.id) == ["cue1", "cue2"])
    #expect(mixer.outputMix(named: "line 3-4")?.output == 1)
    #expect(mixer.outputMix(named: "cue1")?.name == "HP")
    #expect(mixer.outputMix(named: "hp")?.postFaderPath == "/devices/0/HP1SendPostFader")
    #expect(mixer.source(of: mixer.outputMixes[0]) == .cue)
    #expect(mixer.source(of: mixer.outputMixes[1]) == .mix)

    // LINE 3/4 assigned as ALT disappears from the mixes (the Engine clears its Active).
    #expect(twinX(lineIsAlt: true).outputMixes.map(\.name) == ["HP"])
}

@MainActor @Test func mixSourcesFindSendsByID() throws {
    let mixer = twinX()
    let line = try #require(mixer.outputMix(named: "LINE 3/4"))
    let sources = mixer.mixSources(for: line)
    #expect(sources.map(\.name) == ["ANALOG 1", "VIRTUAL 1/2", "AUX 1"])
    #expect(sources.map(\.send) == ["/devices/0/inputs/0/sends/3", "/devices/0/inputs/12/sends/3", "/devices/0/auxs/0/sends/1"])
    #expect(mixer.sendHasPan(sources[0].send))
    #expect(!mixer.sendHasPan(sources[2].send))
}

@MainActor @Test func copyMainMixMirrorsFaderPanMute() throws {
    let mixer = twinX()
    let hp = try #require(mixer.outputMix(named: "HP"))
    let writes = Dictionary(uniqueKeysWithValues: mixer.copyMainMixWrites(to: hp).map { ($0.path, $0.value) })
    #expect(writes["/devices/0/inputs/0/sends/2/Gain"] == .number(-4.5))
    #expect(writes["/devices/0/inputs/0/sends/2/Pan"] == .number(-0.25))
    #expect(writes["/devices/0/inputs/12/sends/2/Bypass"] == .bool(true))
    #expect(writes["/devices/0/auxs/0/sends/0/Gain"] == .number(-10))
    #expect(writes["/devices/0/auxs/0/sends/0/Pan"] == nil)
}

@MainActor @Test func altMonitorsReadTwinXLayout() {
    let plain = twinX().altMonitors
    #expect(plain.isAvailable)
    #expect(plain.outputs == [6])
    #expect(plain.enabled.isEmpty)
    #expect(plain.choices == 1)

    let alt = twinX(lineIsAlt: true).altMonitors
    #expect(alt.enabled == [6])
    #expect(alt.choices == 2)
    #expect(AltMonitors.label(0) == "MAIN")
    #expect(AltMonitors.label(1) == "ALT 1")
}

@MainActor @Test func outputMixToolsAreRegisteredAndDescribeMix() throws {
    let mixer = twinX()
    let toolbox = MixerToolbox(mixer: mixer, catalog: PluginCatalog())
    let names = Set(toolbox.tools().map(\.name))
    #expect(names.isSuperset(of: ["get_output_mix", "set_output_mix", "set_alt_monitor"]))

    guard case .object(let snapshot) = toolbox.mixSnapshot(try toolbox.outputMix("HP")) else { Issue.record("no object"); return }
    #expect(snapshot["source"] == .string("CUE"))
    #expect(snapshot["audible"] == .bool(true))
    guard case .array(let channels)? = snapshot["channels"] else { Issue.record("no channels"); return }
    #expect(channels.count == 3)

    // A switched-off mix (LINE 3/4 became ALT) gives a clear error, not silence.
    let altToolbox = MixerToolbox(mixer: twinX(lineIsAlt: true), catalog: PluginCatalog())
    #expect(throws: ToolError.self) { try altToolbox.outputMix("LINE 3/4") }
    #expect(throws: ToolError.self) { try toolbox.outputMix("CUE 9") }
}
