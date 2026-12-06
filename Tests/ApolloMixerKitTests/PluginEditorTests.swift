@testable import ApolloMixerKit
import Foundation
import Testing

@Test func groupingBySharedPrefix() {
    let groups = ParameterGrouping.group([
        (0, "EQ 1 Gain"), (1, "EQ 1 Freq"), (2, "Input"), (3, "EQ 2 Gain"), (4, "EQ 2 Freq"), (5, "Comp Ratio"), (6, "Output"),
    ])
    #expect(groups.map(\.title) == ["", "EQ 1", "EQ 2"])
    // "Comp Ratio" without a pair doesn't form a group and keeps its full name.
    #expect(groups[0].items.map(\.label) == ["Input", "Comp Ratio", "Output"])
    #expect(groups[1].items.map(\.label) == ["Gain", "Freq"])
    #expect(groups[2].items.map(\.index) == [3, 4])
}

@Test func stepParameterMapping() {
    #expect(PluginParameter.choiceIndex(normalized: 0, count: 5) == 0)
    #expect(PluginParameter.choiceIndex(normalized: 0.5, count: 5) == 2)
    #expect(PluginParameter.choiceIndex(normalized: 1, count: 5) == 4)
    #expect(PluginParameter.choiceIndex(normalized: 0.2857142984867096, count: 15) == 4)
    #expect(PluginParameter.normalized(choice: 1, count: 2) == 1)
    #expect(PluginParameter.normalized(choice: 0, count: 1) == 0)
}

@Test func searchKeyIsFoldedOnce() {
    let entry = PluginEntry(id: "x", name: "Pultec EQP-1A", vendor: "Universal Audio", format: .uad, category: "Équalization")
    #expect(entry.searchKey.contains("equalization"))
    #expect(entry.matches("pultec  UNIVERSAL"))
    #expect(entry.matches(words: PluginEntry.queryWords("eqp equal")))
    #expect(!entry.matches("fabfilter"))
}

@MainActor
@Test func parameterGestureIsSentInOrder() async throws {
    let server = MockEngine()
    let port = try server.start()
    let received = ServerCapture()
    server.onData = { received.append($0) }
    let session = EngineSession(host: "127.0.0.1", port: port, responseTimeout: .seconds(2))
    try await session.connect()
    let mixer = MixerState(session: session)

    let path = "/devices/0/inputs/0/effects/1/parameters/0"
    mixer.beginParameterTouch(path)
    mixer.setParameterValue(path, normalized: 0.25)
    mixer.setParameterValue(path, normalized: 0.5)
    mixer.endParameterTouch(path)

    var lines: [String] = []
    for _ in 0..<4 { lines.append(String(decoding: try await received.nextFrame(), as: UTF8.self)) }
    #expect(lines[0].hasPrefix("post /SetTouch") && lines[0].contains(#""value":true"#))
    #expect(lines[1] == "set \(path)/NormalizedValue/value 0.25")
    #expect(lines[2] == "set \(path)/NormalizedValue/value 0.5")
    #expect(lines[3].hasPrefix("post /SetTouch") && lines[3].contains(#""value":false"#))
    #expect(mixer.double(path + "/NormalizedValue") == 0.5)
    await session.disconnect()
    server.stop()
}
