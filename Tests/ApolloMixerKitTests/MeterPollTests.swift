@testable import ApolloMixerKit
import Testing

@MainActor @Test func meterNodesAreRecognized() {
    #expect(MixerState.meterNode("/devices/0/inputs/1/meters/0") == "/devices/0/inputs/1/meters/0")
    #expect(MixerState.meterNode("/devices/0/inputs/1/meters/0/MeterLevel/value") == nil)
    #expect(MixerState.meterNode("/devices/0/inputs/1") == nil)
}

/// Only what the mixer shows is polled: not the hidden right halves, not the sends' meters.
@MainActor @Test func onlyShownMetersArePolled() {
    let mixer = MixerState()
    var v: [String: JSONValue] = [:]
    for (index, stereo) in [(0, false), (14, true), (15, true)] {
        v["/devices/0/inputs/\(index)/Active"] = .bool(true)
        v["/devices/0/inputs/\(index)/Stereo"] = .bool(stereo)
    }
    v["/devices/0/outputs/4/Mute"] = .bool(false)
    for meter in 0..<4 { v["/devices/0/outputs/4/meters/\(meter)/MeterLevel"] = .number(-20) }
    mixer.applyForTesting(v)
    mixer.meters.flush()
    #expect(mixer.metersToPoll() == [
        "/devices/0/inputs/0/meters/0", "/devices/0/inputs/14/meters/0", "/devices/0/inputs/14/meters/1",
        "/devices/0/outputs/4/meters/0", "/devices/0/outputs/4/meters/1",
    ])
}
