@testable import ApolloMixerKit
import Foundation
import Testing

@Test func propertyTreeKeepsDefaultValue() {
    let node: JSONValue = .object(["properties": .object([
        "Name": .object(["type": .string("string"), "default": .string("ANALOG 2"), "value": .string("Vox")]),
        "Pad": .object(["type": .string("bool"), "value": .bool(false)]),
    ])])
    let flat = PropertyTree.flatten(node, at: "/devices/0/inputs/1")
    #expect(flat["/devices/0/inputs/1/Name"]?.defaultValue == .string("ANALOG 2"))
    #expect(flat["/devices/0/inputs/1/Name"]?.value == .string("Vox"))
    #expect(flat["/devices/0/inputs/1/Pad"]?.defaultValue == nil)
}

@MainActor @Test func stripColorsPersistBetweenLaunches() {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("strips-\(UUID().uuidString)/strips.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let looks = StripLooks(fileURL: url)
    looks.setColor(.teal, of: "/devices/0/inputs/1")
    looks.setColor(.red, of: "/devices/0/auxs/0")
    looks.setColor(nil, of: "/devices/0/auxs/0")
    let reopened = StripLooks(fileURL: url)
    #expect(reopened.color(of: "/devices/0/inputs/1") == .teal)
    #expect(reopened.color(of: "/devices/0/auxs/0") == nil)
}

@MainActor @Test func stereoStripIsRenamedThroughStereoName() {
    let mixer = MixerState(looks: StripLooks(fileURL: nil))
    mixer.applyForTesting([
        "/devices/0/inputs/2/Stereo": .bool(true),
        "/devices/0/inputs/2/StereoName": .string("S/PDIF"),
        "/devices/0/inputs/2/Name": .string("S/PDIF L"),
        "/devices/0/inputs/1/Stereo": .bool(false),
        "/devices/0/inputs/1/Name": .string("ANALOG 2"),
    ])
    #expect(mixer.inputNamePath(2) == "/devices/0/inputs/2/StereoName")
    #expect(mixer.inputNamePath(1) == "/devices/0/inputs/1/Name")
}

@MainActor @Test func setChannelColorAndSnapshotShowLooks() async throws {
    let mixer = MixerState(looks: StripLooks(fileURL: nil))
    mixer.applyForTesting([
        "/devices/0/inputs/1/Active": .bool(true),
        "/devices/0/inputs/1/Name": .string("ANALOG 2"),
        "/devices/0/inputs/1/ChannelHidden": .bool(true),
    ])
    let toolbox = MixerToolbox(mixer: mixer, catalog: PluginCatalog())
    let setChannel = try #require(toolbox.tools().first { $0.name == "set_channel" })
    _ = try await setChannel.handler(["channel": .string("analog 2"), "color": .string("blue")], "test")
    #expect(mixer.looks.color(of: "/devices/0/inputs/1") == .blue)
    await #expect(throws: ToolError.self) {
        _ = try await setChannel.handler(["channel": .string("analog 2"), "color": .string("plaid")], "test")
    }

    guard case .object(let state) = toolbox.stateSnapshot(), case .array(let inputs)? = state["inputs"],
          case .object(let strip)? = inputs.first else { Issue.record("нет полос"); return }
    #expect(strip["hidden"] == .bool(true))
    #expect(strip["color"] == .string("blue"))
}

@MainActor @Test func deviceSettingsAreOfferedToAI() {
    let names = MixerToolbox.settingNames
    #expect(names.contains("DigitalInput"))
    #expect(names.contains("DeviceName"))
    #expect(names.contains("MonitorPlus20dBu"))
    #expect(names.contains("Line34Plus4dBu"))
}
