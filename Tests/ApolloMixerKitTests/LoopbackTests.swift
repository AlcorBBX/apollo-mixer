@testable import ApolloMixerKit
import AudioToolbox
import Foundation
import Testing

/// Writer on one clock, reader on another that runs `drift` slower: the reader has to absorb the difference
/// without a single underrun once it has settled, and play a clean sine.
@Test(arguments: [0.0, 80e-6, -80e-6])
func loopbackRingAbsorbsClockDrift(drift: Double) {
    let ring = LoopbackRing(channels: 2)
    ring.target = 64 + 256 + 128
    let writeChunk = 64, readChunk = 256
    let source = UnsafeMutablePointer<Float>.allocate(capacity: writeChunk)
    defer { source.deallocate() }
    let left = UnsafeMutablePointer<Float>.allocate(capacity: readChunk)
    let right = UnsafeMutablePointer<Float>.allocate(capacity: readChunk)
    defer { left.deallocate(); right.deallocate() }
    let output = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(output.unsafeMutablePointer) }
    output[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(readChunk * 4), mData: left)
    output[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(readChunk * 4), mData: right)

    let frequency = 441.0, rate = 48000.0
    var written = 0
    var writeTime = 0.0, readTime = 0.0
    let writePeriod = Double(writeChunk) / rate
    let readPeriod = Double(readChunk) / rate * (1 + drift)
    var previous: Float?
    var maxStep: Float = 0
    var resyncsAfterWarmup = 0
    let seconds = 60.0
    while readTime < seconds {
        if writeTime <= readTime {
            for i in 0..<writeChunk { source[i] = Float(0.5 * sin(2 * .pi * frequency * Double(written + i) / rate)) }
            ring.write(channel: 0, from: source, frames: writeChunk)
            ring.write(channel: 1, from: nil, frames: writeChunk)
            ring.commit(frames: writeChunk)
            written += writeChunk
            writeTime += writePeriod
        } else {
            let before = ring.resyncs
            ring.read(into: output, frames: readChunk)
            if readTime > 2 {
                if ring.resyncs != before { resyncsAfterWarmup += 1 }
                for i in 0..<readChunk {
                    if let previous { maxStep = max(maxStep, abs(left[i] - previous)) }
                    previous = left[i]
                    #expect(right[i] == 0)
                }
            }
            readTime += readPeriod
        }
    }
    #expect(resyncsAfterWarmup == 0, "drift \(drift): \(resyncsAfterWarmup) resyncs")
    // A 441 Hz sine at 0.5 moves at most 0.5 * 2π * 441 / 48000 ≈ 0.029 per sample; a click would be far more.
    #expect(maxStep < 0.035, "drift \(drift): step \(maxStep)")
    // The ratio follows the clock difference.
    #expect(abs(ring.ratio - (1 + drift)) < 40e-6, "drift \(drift): ratio \(ring.ratio)")
}

@Test func loopbackRingGoesSilentWhenTheWriterStops() {
    let ring = LoopbackRing(channels: 2)
    ring.target = 256
    let ones = [Float](repeating: 1, count: 512)
    ones.withUnsafeBufferPointer { ring.write(channel: 0, from: $0.baseAddress, frames: 512) }
    ring.commit(frames: 512)
    let left = UnsafeMutablePointer<Float>.allocate(capacity: 128)
    let right = UnsafeMutablePointer<Float>.allocate(capacity: 128)
    defer { left.deallocate(); right.deallocate() }
    let output = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(output.unsafeMutablePointer) }
    output[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 512, mData: left)
    output[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 512, mData: right)
    ring.read(into: output, frames: 128)
    #expect(left[64] == 1)
    // The writer is gone: after the buffered frames run out, only silence — the last frames are never replayed.
    var heard = 0
    for _ in 0..<20 {
        ring.read(into: output, frames: 128)
        heard += (0..<128).filter { left[$0] != 0 }.count
    }
    #expect(heard <= 128 + 4)
    ring.read(into: output, frames: 128)
    #expect((0..<128).allSatisfy { left[$0] == 0 })
}

/// The graph feeds slot 0 with the Stream mix (an input at −6 dB plus a chain) and slot 1 with the chain alone.
@Test func renderGraphFeedsStreamMixAndChainSlots() {
    let frames = 64
    let ring = LoopbackRing(channels: LoopbackDriver.slotCount * 2)
    let chain = RenderGraph.Chain(inputs: [0], outputs: [], stages: [], gain: 1)
    let tap = RenderGraph.Loopback(ring: ring, chainSlots: [1], sources: [
        .init(inputs: [1], gain: 0.5),
        .init(chain: 0, gain: 1),
    ], streamGain: 1)
    let graph = RenderGraph(chains: [chain], loopback: tap)

    let guitar = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let voice = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer { guitar.deallocate(); voice.deallocate() }
    guitar.initialize(repeating: 0.25, count: frames)
    voice.initialize(repeating: 0.5, count: frames)
    let input = AudioBufferList.allocate(maximumBuffers: 2)
    let output = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(input.unsafeMutablePointer); free(output.unsafeMutablePointer) }
    input[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: guitar)
    input[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: voice)
    var timestamp = AudioTimeStamp()
    graph.process(input: input, inputValid: true, output: output, frames: frames, timestamp: &timestamp)

    #expect(ring.framesWritten == Int64(frames))
    // Stream: 0.5 × 0.5 (voice) + 0.25 (guitar), the mono voice in both channels.
    #expect(abs(ring.sample(channel: 0, frame: 10) - 0.5) < 1e-6)
    #expect(abs(ring.sample(channel: 1, frame: 10) - 0.5) < 1e-6)
    // The chain's own device.
    #expect(ring.sample(channel: 2, frame: 10) == 0.25)
    #expect(ring.sample(channel: 3, frame: 10) == 0.25)
    // Unused slots are silent.
    #expect(ring.sample(channel: 4, frame: 10) == 0)
    #expect(tap.peaks[0] > 0.49)
}

@Test func renderGraphLeavesStreamSlotSilentWhenTheMixIsOff() {
    let ring = LoopbackRing(channels: LoopbackDriver.slotCount * 2)
    let chain = RenderGraph.Chain(inputs: [0], outputs: [], stages: [], gain: 1)
    let graph = RenderGraph(chains: [chain], loopback: RenderGraph.Loopback(ring: ring, chainSlots: [2], sources: nil, streamGain: 1))
    let data = UnsafeMutablePointer<Float>.allocate(capacity: 32)
    defer { data.deallocate() }
    data.initialize(repeating: 0.3, count: 32)
    let input = AudioBufferList.allocate(maximumBuffers: 1)
    let output = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(input.unsafeMutablePointer); free(output.unsafeMutablePointer) }
    input[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 128, mData: data)
    var timestamp = AudioTimeStamp()
    graph.process(input: input, inputValid: true, output: output, frames: 32, timestamp: &timestamp)
    #expect(ring.sample(channel: 0, frame: 5) == 0)
    #expect(abs(ring.sample(channel: 4, frame: 5) - 0.3) < 1e-6)
}

@Test func chainSlotsStayStableAndFillTheLowestFree() {
    let a = HostChainConfig(name: "A", inputs: [0], outputs: [4, 5])
    let b = HostChainConfig(name: "B", inputs: [1], outputs: [6, 7])
    let c = HostChainConfig(name: "C", inputs: [], midi: HostMIDISource(), outputs: [8, 9])
    var slots = AudioHost.assignSlots([a, b], existing: [:])
    #expect(slots == [a.id.uuidString: 1, b.id.uuidString: 2])
    // A is deleted: B keeps 2, the new C takes the freed 1.
    slots = AudioHost.assignSlots([b, c], existing: slots)
    #expect(slots == [b.id.uuidString: 2, c.id.uuidString: 1])
    // Invalid or clashing stored slots are reassigned.
    slots = AudioHost.assignSlots([a, b], existing: [a.id.uuidString: 99, b.id.uuidString: 3])
    #expect(slots == [b.id.uuidString: 3, a.id.uuidString: 1])
    // Past 16 chains there are no slots.
    let many = (0..<20).map { HostChainConfig(name: "\($0)", inputs: [0], outputs: [4, 5]) }
    #expect(AudioHost.assignSlots(many, existing: [:]).count == LoopbackDriver.slotCount - 1)
}

@Test func hostSettingsWithoutStreamStillLoad() throws {
    let old = #"{"bufferFrames": 128, "running": true, "chains": []}"#
    let settings = try JSONDecoder().decode(HostSettings.self, from: Data(old.utf8))
    #expect(settings.bufferFrames == 128 && settings.running)
    #expect(settings.stream == HostStreamConfig())
    #expect(settings.stream.chainDevices)

    var next = settings
    next.stream.enabled = true
    next.stream.sources = [StreamSource(inputs: [1], gainDB: -3), StreamSource(chain: UUID())]
    let decoded = try JSONDecoder().decode(HostSettings.self, from: JSONEncoder().encode(next))
    #expect(decoded == next)
}

/// The send device takes one interleaved buffer with every slot: channel N of the ring lands at offset N of each frame.
@Test func loopbackRingFillsAnInterleavedBuffer() {
    let channels = LoopbackDriver.slotCount * 2
    let ring = LoopbackRing(channels: channels)
    ring.target = 256
    let third = [Float](repeating: 0.75, count: 1024)
    for channel in 0..<channels {
        third.withUnsafeBufferPointer { ring.write(channel: channel, from: channel == 2 ? $0.baseAddress : nil, frames: 1024) }
    }
    ring.commit(frames: 1024)
    let frames = 128
    let data = UnsafeMutablePointer<Float>.allocate(capacity: frames * channels)
    defer { data.deallocate() }
    data.initialize(repeating: -1, count: frames * channels)
    let output = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(output.unsafeMutablePointer) }
    output[0] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(frames * channels * 4), mData: data)
    ring.read(into: output, frames: frames)
    for frame in [0, 64, 127] {
        #expect(abs(data[frame * channels + 2] - 0.75) < 1e-6)
        #expect(data[frame * channels + 3] == 0)
        #expect(data[frame * channels] == 0)
    }
}

/// The Stream strip refreshes the driver before the app starts the host. That must not mark the host as started:
/// start() would then skip loading the plugins (a MIDI chain stayed silent with no error).
@MainActor @Test func updateInputBeforeStartLeavesTheHostStopped() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("host-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    var saved = HostSettings()
    saved.running = true
    try JSONEncoder().encode(saved).write(to: url)
    let host = AudioHost(storeURL: url)
    #expect(host.isEnabled)
    host.refreshLoopback()
    await host.updateInput()
    #expect(host.state == .stopped)
}
