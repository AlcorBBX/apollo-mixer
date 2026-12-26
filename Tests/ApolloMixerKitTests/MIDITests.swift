@testable import ApolloMixerKit
@preconcurrency import AVFoundation
import AudioToolbox
import Foundation
import Testing

@Test func midiRingDrainsInOrderAndEmpties() {
    let ring = MIDIRing()
    ring.push(MIDIRing.pack(0x90, 60, 100))
    ring.push(MIDIRing.pack(0x80, 60, 0))
    #expect(ring.drain() == 2)
    #expect(ring.drained[0] == 0x90_3C64)
    #expect(ring.drained[1] == 0x80_3C00)
    #expect(ring.drain() == 0)

    ring.pushPanic()
    #expect(ring.drain() == 32)
    // Sustain off and all notes off on channel 16.
    #expect(ring.drained[30] == MIDIRing.pack(0xBF, 64, 0))
    #expect(ring.drained[31] == MIDIRing.pack(0xBF, 123, 0))
}

@Test func midiRoutesFilterByDeviceAndChannel() {
    let omni = MIDIRing(), keys = MIDIRing(), channel2 = MIDIRing()
    let routes = MIDIRoutes([
        .init(filter: HostMIDISource(), device: nil, ring: omni),
        .init(filter: HostMIDISource(device: 7, deviceName: "Keys"), device: 7, ring: keys),
        .init(filter: HostMIDISource(channel: 2), device: nil, ring: channel2),
    ])
    // UMP type 2 (MIDI 1.0 channel voice), group 0: note on, channel 1.
    routes.deliver(0x2090_3C64, from: 7)
    // Note on, channel 2, from another device.
    routes.deliver(0x2091_4050, from: 9)
    // Type 1 (system: clock) is ignored.
    routes.deliver(0x10F8_0000, from: 7)

    #expect(omni.drain() == 2)
    #expect(keys.drain() == 1)
    #expect(keys.drained[0] == MIDIRing.pack(0x90, 60, 100))
    #expect(channel2.drain() == 1)
    #expect(channel2.drained[0] == MIDIRing.pack(0x91, 64, 80))
}

@Test func midiDeviceResolvesByNameWhenIDChanged() {
    let sources = [MIDISourceInfo(id: 42, name: "Keystation 49")]
    #expect(MIDIInput.resolve(HostMIDISource(), in: sources) == nil)
    #expect(MIDIInput.resolve(HostMIDISource(device: 42), in: sources) == 42)
    #expect(MIDIInput.resolve(HostMIDISource(device: 5, deviceName: "Keystation 49"), in: sources) == 42)
}

/// host.json from before MIDI chains has no `midi` key: it must still load as audio chains.
@Test func chainsWithoutMIDIKeyStillDecode() throws {
    let json = #"{"bufferFrames":64,"running":false,"chains":[{"id":"6F0B1B5C-1D5A-4C55-9C1E-2B0B9E7B8A11","name":"ANALOG 1","inputs":[0],"outputs":[4,5],"plugins":[],"enabled":true,"gainDB":0}]}"#
    let settings = try JSONDecoder().decode(HostSettings.self, from: Data(json.utf8))
    #expect(settings.chains.first?.midi == nil)
    #expect(settings.chains.first?.isMIDI == false)
}

@MainActor @Test func midiChainNeedsNoApolloInput() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("host-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let host = AudioHost(storeURL: url)
    let id = host.addChain(name: "Piano", inputs: [0], outputs: [4, 5], midi: HostMIDISource(channel: 1))
    #expect(host.chain(id)?.inputs == [])
    #expect(host.chain(id)?.isMIDI == true)
    #expect(!host.needsInput)
    #expect(!host.needsDevice)
    #expect(host.midiLabel(HostMIDISource(channel: 3)).hasSuffix("3"))

    let reopened = AudioHost(storeURL: url)
    #expect(reopened.chain(id)?.midi?.channel == 1)
    #expect(HostPluginSlot(name: "DLS", vendor: "Apple", codes: [kAudioUnitType_MusicDevice, 1, 2]).acceptsMIDI)
    #expect(!HostPluginSlot(name: "Delay", vendor: "Apple", codes: [kAudioUnitType_Effect, 1, 2]).acceptsMIDI)
}

/// Apple's DLS synth in a MIDI chain: silence without notes, sound after a note-on from the queue.
@MainActor @Test func instrumentPlaysMIDIFromChainQueue() async throws {
    let description = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice, componentSubType: kAudioUnitSubType_DLSSynth, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    let unit = try await AVAudioUnit.instantiate(with: description, options: [])
    let au = unit.auAudioUnit
    try AudioHost.configure(au, sampleRate: 48000)
    let bypass = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    bypass.initialize(to: false)
    defer { bypass.deallocate() }
    let stage = RenderGraph.Stage(unit: unit.audioUnit, hasInput: au.inputBusses.count > 0, inputChannels: 1, outputChannels: min(2, Int(au.outputBusses[0].format.channelCount)), bypass: bypass, acceptsMIDI: true)
    let ring = MIDIRing()
    let chain = RenderGraph.Chain(inputs: [], outputs: [0, 1], stages: [stage], gain: 1, midi: ring)
    let graph = RenderGraph(chains: [chain])

    let frames = 256
    let input = AudioBufferList.allocate(maximumBuffers: 1)
    let output = AudioBufferList.allocate(maximumBuffers: 2)
    let left = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let right = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer {
        free(input.unsafeMutablePointer); free(output.unsafeMutablePointer)
        left.deallocate(); right.deallocate()
    }
    var timestamp = AudioTimeStamp()
    timestamp.mFlags = .sampleTimeValid
    var cycle = 0
    func run(_ cycles: Int) -> Float {
        var peak: Float = 0
        for _ in 0..<cycles {
            left.update(repeating: 0, count: frames)
            right.update(repeating: 0, count: frames)
            output[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: left)
            output[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: right)
            timestamp.mSampleTime = Double(cycle * frames)
            cycle += 1
            graph.process(input: input, inputValid: false, output: output, frames: frames, timestamp: &timestamp)
            peak = max(peak, RenderGraph.peak(left, frames), RenderGraph.peak(right, frames))
        }
        return peak
    }

    #expect(run(20) < 0.0001)
    ring.push(MIDIRing.pack(0x90, 60, 110))
    #expect(run(40) > 0.001)
    #expect(chain.peaks[0] > 0.8)
    _ = unit
}
