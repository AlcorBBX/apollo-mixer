@testable import ApolloMixerKit
import Observation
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

private final class Flag: @unchecked Sendable { var value = false }

/// A bar is redrawn only when its own level changes visibly, and not at all while the window is hidden.
@MainActor @Test func barsAreRedrawnOnlyForTheirOwnVisibleChanges() {
    let meters = MeterState()
    let own = "/devices/0/inputs/0/meters/0/MeterLevel", other = "/devices/0/inputs/1/meters/0/MeterLevel"
    func redraws(_ path: String, _ level: Double) -> Bool {
        let flag = Flag()
        withObservationTracking { _ = meters.shownLevel(own) } onChange: { flag.value = true }
        meters.stage(path, .number(level))
        meters.flush()
        return flag.value
    }
    #expect(redraws(own, -20))
    #expect(!redraws(own, -20))
    #expect(!redraws(other, -10))
    #expect(redraws(own, -100))
    // Noise below the bottom of the bar.
    #expect(!redraws(own, -95))
    #expect(meters.level(own) == -95)

    meters.isVisible = false
    #expect(!redraws(own, -6))
    #expect(meters.level(own) == -6)
    meters.isVisible = true
    #expect(meters.shownLevel(own) == -6)
}
