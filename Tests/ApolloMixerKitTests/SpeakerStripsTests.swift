@testable import ApolloMixerKit
import CoreAudio
import Foundation
import Testing

private let aux = "/devices/0/auxs/1"
private func send(_ strip: Int) -> String { "/devices/0/inputs/\(strip)/sends/1" }

@MainActor private func mixer() -> MixerState {
    let mixer = MixerState()
    var v: [String: JSONValue] = [
        aux + "/Mute": .bool(false), aux + "/SendPostFader": .bool(true), aux + "/MixToMono": .bool(false),
        aux + "/FaderLevel": .number(0), aux + "/effects/0/EffectName": .string(""),
    ]
    for (index, stereo) in [(0, false), (1, false), (14, true), (15, true)] {
        let base = "/devices/0/inputs/\(index)"
        v[base + "/Active"] = .bool(true)
        v[base + "/IOType"] = .string("Mic")
        v[base + "/Stereo"] = .bool(stereo)
        v[base + "/Mute"] = .bool(false)
        v[base + "/Solo"] = .bool(false)
        v[base + "/Pan"] = .number(stereo ? -1 : 0.25)
        v[send(index) + "/ID"] = .string("aux2")
        v[send(index) + "/Gain"] = .number(-144)
        v[send(index) + "/Pan"] = .number(0)
        v[send(index) + "/Bypass"] = .bool(false)
    }
    mixer.applyForTesting(v)
    return mixer
}

@MainActor private func plan(_ mixer: MixerState, _ excluded: [Int], claim: SpeakerStrips.AuxClaim? = nil, active: Bool = true) -> SpeakerStrips.Plan {
    SpeakerStrips.plan(mixer: mixer, excluded: excluded, claim: claim, active: active, hasAuxInputs: true)
}

@MainActor private func run(_ plan: SpeakerStrips.Plan, on mixer: MixerState) {
    mixer.applyForTesting(Dictionary(plan.writes.map { ($0.path, $0.value) }) { _, new in new })
}

/// The excluded strips go to a muted AUX 2 with the strip's pan, and everything is put back afterwards.
@MainActor @Test func excludedStripsBorrowAux2() throws {
    let mixer = mixer()
    let before = mixer.captureSnapshotValues()
    let taken = plan(mixer, [1, 14])
    let claim = try #require(taken.claim)
    #expect(taken.writes.first?.path == aux + "/Mute")
    run(taken, on: mixer)
    #expect(mixer.bool(aux + "/Mute"))
    #expect(mixer.double(send(0) + "/Gain") == -144)
    #expect(mixer.double(send(1) + "/Gain") == 0)
    #expect(mixer.double(send(1) + "/Pan") == 0.25)
    #expect(mixer.double(send(14) + "/Gain") == 0)
    #expect(mixer.double(send(14) + "/Pan") == 0)
    #expect(mixer.double(send(15) + "/Gain") == -144)
    #expect(plan(mixer, [1, 14], claim: claim).writes.isEmpty)

    // A saved session has the user's AUX 2, not the borrowed one.
    mixer.snapshotOverrides = SpeakerStrips.originalValues(mixer: mixer, claim: claim)
    #expect(mixer.captureSnapshotValues() == before)
    mixer.snapshotOverrides = [:]

    // The speakers are switched off: AUX 2 is given back.
    let released = plan(mixer, [1, 14], claim: claim, active: false)
    #expect(released.claim == nil)
    run(released, on: mixer)
    #expect(mixer.captureSnapshotValues() == before)
}

/// A strip that isn't in the monitor mix must not be subtracted from it.
@MainActor @Test func silentStripsAreNotSubtracted() {
    let mixer = mixer()
    let first = plan(mixer, [1])
    run(first, on: mixer)
    mixer.applyForTesting(["/devices/0/inputs/1/Mute": .bool(true)])
    run(plan(mixer, [1], claim: first.claim), on: mixer)
    #expect(mixer.double(send(1) + "/Gain") == -144)
    mixer.applyForTesting(["/devices/0/inputs/1/Mute": .bool(false), "/devices/0/inputs/0/Solo": .bool(true)])
    run(plan(mixer, [1], claim: first.claim), on: mixer)
    #expect(mixer.double(send(1) + "/Gain") == -144)
    mixer.applyForTesting(["/devices/0/inputs/1/Solo": .bool(true)])
    run(plan(mixer, [1], claim: first.claim), on: mixer)
    #expect(mixer.double(send(1) + "/Gain") == 0)
}

/// The user's own AUX 2 is never taken away.
@MainActor @Test func busyAux2IsLeftAlone() {
    let sends = mixer()
    sends.applyForTesting([send(0) + "/Gain": .number(-10)])
    let refused = plan(sends, [1])
    #expect(refused.problem != nil && refused.claim == nil && refused.writes.isEmpty)
    let plugins = mixer()
    plugins.applyForTesting([aux + "/effects/0/EffectName": .string("UAD EMT 140")])
    #expect(plan(plugins, [1]).problem != nil)
}

private func noise(_ count: Int, seed: UInt64) -> [Float] {
    var state = seed
    return (0..<count).map { _ in
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(state >> 40) / Float(1 << 23) - 1
    }
}

@Test func auxLagIsMeasured() {
    let count = RenderGraph.Mirror.captureSize
    let strip = noise(count + 100, seed: 7).map { $0 * 0.01 }
    let aux = Array(strip[0..<count])
    let mix = Array(strip[68..<(count + 68)])
    #expect(SpeakerStrips.estimateLag(mix: mix, aux: aux) == 68)
    // Music plays much louder than the strip: no guess instead of a wrong one.
    let loud = zip(mix, noise(count, seed: 99)).map { $0 + $1 * 0.5 }
    #expect(SpeakerStrips.estimateLag(mix: loud, aux: aux) == nil)
    #expect(SpeakerStrips.estimateLag(mix: mix, aux: [Float](repeating: 0, count: count)) == nil)
}

/// Mix = music + strip, AUX 2 = the strip `lag` samples later: only the (delayed) music is left, across buffer borders.
@Test func mirrorSubtractsLateAux() {
    let frames = 64, blocks = 200, lag = 68
    let music = noise(frames * blocks, seed: 3), strip = noise(frames * blocks, seed: 5)
    let ring = LoopbackRing(channels: 2)
    let mirror = RenderGraph.Mirror(ring: ring, inputs: [0, 1], gain: 1, auxInputs: [2, 3], cut: true, lag: lag)
    let input = AudioBufferList.allocate(maximumBuffers: 4)
    let storage = (0..<4).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: frames) }
    defer {
        storage.forEach { $0.deallocate() }
        free(input.unsafeMutablePointer)
    }
    for index in 0..<4 { input[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: storage[index]) }
    var worst: Float = 0
    for block in 0..<blocks {
        for i in 0..<frames {
            let t = block * frames + i
            for side in 0..<2 {
                storage[side][i] = music[t] + strip[t]
                storage[2 + side][i] = t >= lag ? strip[t - lag] : 0
            }
        }
        mirror.process(input: input, inputValid: true, frames: frames)
        for i in 0..<frames where block * frames + i >= lag {
            let t = block * frames + i
            worst = max(worst, abs(ring.sample(channel: 1, frame: Int64(t)) - music[t - lag]))
        }
    }
    #expect(worst < 1e-5)
}
