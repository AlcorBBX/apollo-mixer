import AudioToolbox
import AVFoundation
import CApolloLoopback
import CPluginHost
import Foundation

/// Everything the audio thread touches in one cycle. Built entirely on the main thread, then swapped in
/// with a single pointer. The audio thread has no allocations, locks or Objective-C other than the plugins' renderBlock.
final class RenderGraph: @unchecked Sendable {
    static let maxFrames = 4096

    /// Buffer for two channels, allocated once.
    final class StereoBuffer: @unchecked Sendable {
        let left = UnsafeMutablePointer<Float>.allocate(capacity: RenderGraph.maxFrames)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: RenderGraph.maxFrames)
        init() {
            left.initialize(repeating: 0, count: RenderGraph.maxFrames)
            right.initialize(repeating: 0, count: RenderGraph.maxFrames)
        }
        deinit {
            left.deallocate()
            right.deallocate()
        }
    }

    /// A single plugin in a chain.
    ///
    /// Rendering goes through the v2 API (`AudioUnitRender` + an input callback on the unit itself), not through
    /// `AUAudioUnit.renderBlock`: the v3 bridge for some AUv2 plugins (Antares Auto-Tune and other JUCE ones)
    /// doesn't call the input pull block, and the plugin processes garbage — silence or pinning at 0 dBFS.
    ///
    /// VST3 and CLAP plugins are called directly (`aph_render`): it refuses instead of waiting while the main
    /// thread restarts the plugin, and then the signal passes it by.
    final class Stage: @unchecked Sendable {
        /// An Audio Unit, or `nil` for a VST3/CLAP plugin.
        let unit: AudioUnit?
        private let plugin: OpaquePointer?
        /// Keeps the VST3/CLAP plugin's memory while the graph is alive.
        private let owner: BundleHandle?
        let inputChannels: Int
        let outputChannels: Int
        /// Where the plugin pulls its input from: the pointers are set before render is called.
        let source: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>
        let output: UnsafeMutableAudioBufferListPointer
        let scratch = StereoBuffer()
        /// Input buffers, if the plugin asks us for them (mData == nil): one per channel, so that
        /// in-place processing doesn't corrupt the neighboring channel.
        let inputScratch = StereoBuffer()
        /// Bypass changes from the UI without rebuilding the graph.
        let bypass: UnsafeMutablePointer<Bool>
        /// An instrument or MIDI-controlled effect: the chain's MIDI is sent to it before render.
        let acceptsMIDI: Bool

        init(unit: AudioUnit, hasInput: Bool, inputChannels: Int, outputChannels: Int, bypass: UnsafeMutablePointer<Bool>, acceptsMIDI: Bool = false) {
            self.unit = unit
            plugin = nil
            owner = nil
            self.inputChannels = inputChannels
            self.outputChannels = outputChannels
            self.bypass = bypass
            self.acceptsMIDI = acceptsMIDI
            let source = UnsafeMutablePointer<UnsafeMutablePointer<Float>?>.allocate(capacity: 2)
            source.initialize(repeating: nil, count: 2)
            self.source = source
            output = AudioBufferList.allocate(maximumBuffers: outputChannels)
            guard hasInput else { return }
            // The callback is held by the unit, not the graph: on a rebuild the new Stage just re-points it at itself.
            // If the old graph manages to play one more cycle, it will pull input from the new one's buffers — they're alive.
            var callback = AURenderCallbackStruct(inputProc: { refCon, _, _, _, frames, ioData in
                guard let ioData else { return noErr }
                Unmanaged<Stage>.fromOpaque(refCon).takeUnretainedValue().provideInput(frames: Int(frames), ioData)
                return noErr
            }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        }

        /// A VST3 or CLAP plugin, already active.
        init(plugin: BundleHandle, bypass: UnsafeMutablePointer<Bool>) {
            unit = nil
            self.plugin = plugin.raw
            owner = plugin
            inputChannels = max(1, Int(aph_input_channels(plugin.raw)))
            outputChannels = max(1, Int(aph_output_channels(plugin.raw)))
            self.bypass = bypass
            acceptsMIDI = aph_accepts_midi(plugin.raw)
            source = .allocate(capacity: 2)
            source.initialize(repeating: nil, count: 2)
            output = AudioBufferList.allocate(maximumBuffers: outputChannels)
        }

        deinit {
            source.deallocate()
            free(output.unsafeMutablePointer)
        }

        fileprivate func provideInput(frames: Int, _ ioData: UnsafeMutablePointer<AudioBufferList>) {
            let list = UnsafeMutableAudioBufferListPointer(ioData)
            let count = min(frames, RenderGraph.maxFrames)
            for index in 0..<list.count {
                if list[index].mData == nil {
                    list[index].mData = UnsafeMutableRawPointer(index == 0 ? inputScratch.left : inputScratch.right)
                }
                let target = list[index].mData!.assumingMemoryBound(to: Float.self)
                if let from = source[min(index, 1)] {
                    target.update(from: from, count: count)
                } else {
                    target.update(repeating: 0, count: count)
                }
                list[index].mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
            }
        }

        /// Sends queued MIDI messages to the plugin; they take effect at the start of the next render.
        func sendMIDI(_ words: UnsafeMutablePointer<MIDIWord>, count: Int) {
            for index in 0..<count {
                let word = words[index]
                if let plugin {
                    aph_send_midi(plugin, UInt8((word >> 16) & 0xFF), UInt8((word >> 8) & 0x7F), UInt8(word & 0x7F))
                    continue
                }
                guard let unit else { return }
                MusicDeviceMIDIEvent(unit, (word >> 16) & 0xFF, (word >> 8) & 0x7F, word & 0x7F, 0)
            }
        }

        /// A single plugin call: the input is taken from `source`, the output goes to `output`.
        func render(_ timestamp: UnsafePointer<AudioTimeStamp>, frames: Int) -> OSStatus {
            if let plugin {
                return aph_render(plugin, source[0], source[1], scratch.left, scratch.right, Int32(frames))
            }
            guard let unit else { return kAudioUnitErr_Uninitialized }
            var flags = AudioUnitRenderActionFlags()
            return AudioUnitRender(unit, &flags, timestamp, 0, UInt32(frames), output.unsafeMutablePointer)
        }
    }

    /// Chain: device input channels (or MIDI) → plugins → device output channels.
    final class Chain: @unchecked Sendable {
        let inputs: [Int]
        let outputs: [Int]
        let stages: [Stage]
        let work = StereoBuffer()
        let gain: Float
        /// MIDI chain: messages for its instruments. Its audio input is silence.
        let midi: MIDIRing?
        /// Peaks for the UI: [input, output], written by the audio thread, read by a timer.
        /// For a MIDI chain the input peak is the loudest note-on velocity (0…1): MIDI activity.
        let peaks = UnsafeMutablePointer<Float>.allocate(capacity: 2)

        init(inputs: [Int], outputs: [Int], stages: [Stage], gain: Float, midi: MIDIRing? = nil) {
            self.inputs = inputs
            self.outputs = outputs
            self.stages = stages
            self.gain = gain
            self.midi = midi
            peaks.initialize(repeating: 0, count: 2)
        }

        deinit { peaks.deallocate() }
    }

    /// What goes into the loopback driver: the Stream mix on slot 0 and every chain on its own slot.
    final class Loopback: @unchecked Sendable {
        /// A Stream mix source: device input channels (one is mono, two is stereo) or a chain of the graph.
        struct Source: Sendable {
            var inputs: [Int] = []
            var chain: Int?
            var gain: Float
        }

        let ring: LoopbackRing
        /// Per graph chain (by index): its slot, or `nil` when the chain has no device of its own.
        let chainSlots: [Int?]
        /// `nil` — the Stream mix is off and slot 0 is silent.
        let sources: [Source]?
        let streamGain: Float
        let mix = StereoBuffer()
        /// Stream mix peaks [left, right] for the UI.
        let peaks = UnsafeMutablePointer<Float>.allocate(capacity: 2)
        private let slotUsed: UnsafeMutablePointer<Bool>

        init(ring: LoopbackRing, chainSlots: [Int?], sources: [Source]?, streamGain: Float) {
            self.ring = ring
            self.chainSlots = chainSlots
            self.sources = sources
            self.streamGain = streamGain
            peaks.initialize(repeating: 0, count: 2)
            slotUsed = .allocate(capacity: ring.channels / 2)
            slotUsed.initialize(repeating: false, count: ring.channels / 2)
        }

        deinit {
            peaks.deallocate()
            slotUsed.deallocate()
        }

        /// Runs after the chains: their `work` buffers hold the processed sound.
        func process(chains: [Chain], input: UnsafeMutableAudioBufferListPointer, inputValid: Bool, frames: Int) {
            let slots = ring.channels / 2
            slotUsed.update(repeating: false, count: slots)
            if let sources {
                let left = mix.left, right = mix.right
                left.update(repeating: 0, count: frames)
                right.update(repeating: 0, count: frames)
                for source in sources {
                    var sourceLeft: UnsafeMutablePointer<Float>?
                    var sourceRight: UnsafeMutablePointer<Float>?
                    if let index = source.chain {
                        guard index < chains.count else { continue }
                        sourceLeft = chains[index].work.left
                        sourceRight = chains[index].work.right
                    } else if inputValid, let first = source.inputs.first, first < input.count, let data = input[first].mData {
                        sourceLeft = data.assumingMemoryBound(to: Float.self)
                        sourceRight = sourceLeft
                        if source.inputs.count > 1, source.inputs[1] < input.count, let second = input[source.inputs[1]].mData {
                            sourceRight = second.assumingMemoryBound(to: Float.self)
                        }
                    }
                    guard let sourceLeft, let sourceRight else { continue }
                    let gain = source.gain * streamGain
                    for i in 0..<frames {
                        left[i] += sourceLeft[i] * gain
                        right[i] += sourceRight[i] * gain
                    }
                }
                peaks[0] = max(peaks[0], RenderGraph.peak(left, frames))
                peaks[1] = max(peaks[1], RenderGraph.peak(right, frames))
                ring.write(channel: 0, from: left, frames: frames)
                ring.write(channel: 1, from: right, frames: frames)
                slotUsed[0] = true
            }
            for (index, slot) in chainSlots.enumerated() {
                guard let slot, slot > 0, slot < slots, index < chains.count else { continue }
                ring.write(channel: slot * 2, from: chains[index].work.left, frames: frames)
                ring.write(channel: slot * 2 + 1, from: chains[index].work.right, frames: frames)
                slotUsed[slot] = true
            }
            for slot in 0..<slots where !slotUsed[slot] {
                ring.write(channel: slot * 2, from: nil, frames: frames)
                ring.write(channel: slot * 2 + 1, from: nil, frames: frames)
            }
            ring.commit(frames: frames)
        }
    }

    /// The monitor mix for the speakers: the Apollo's `MON L/R` inputs, scaled, into a ring that the speakers' IO reads.
    /// The strips that are off for the speakers arrive on `AUX2 L/R` and are subtracted (`SpeakerStrips`).
    final class Mirror: @unchecked Sendable {
        /// The longest delay of AUX 2 behind the monitor mix.
        static let maxLag = 1024
        private static let historySize = 8192 // a power of two, more than maxFrames + maxLag
        static let captureSize = 16384

        let ring: LoopbackRing
        /// Device input channels of the monitor mix: [left, right].
        let inputs: [Int]
        /// Device input channels with the sum of the strips to leave out: [left, right]. `nil` — nothing is subtracted.
        let auxInputs: [Int]?
        /// Subtract AUX 2. Off while AUX 2 belongs to the user.
        let cut = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        /// AUX 2 is this many samples behind the monitor mix, so the mix is delayed by as much.
        let lag = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        private let history: [UnsafeMutablePointer<Float>]
        private var historyPosition = 0
        private let scratch = StereoBuffer()
        /// A stretch of both signals for measuring `lag`: [mix, aux], left + right.
        private let capture: [UnsafeMutablePointer<Float>]
        private var captured = 0
        /// 0 — idle, 1 — the audio thread records, 2 — ready for the main thread.
        private let captureState = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        /// Linear level; the main thread changes it without rebuilding the graph.
        let gain = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        /// Peaks [left, right] for the UI.
        let peaks = UnsafeMutablePointer<Float>.allocate(capacity: 2)

        init(ring: LoopbackRing, inputs: [Int], gain: Float, auxInputs: [Int]? = nil, cut: Bool = false, lag: Int = 0) {
            self.ring = ring
            self.inputs = inputs
            self.auxInputs = auxInputs
            self.cut.initialize(to: cut)
            self.lag.initialize(to: min(max(0, lag), Self.maxLag))
            captureState.initialize(to: 0)
            func buffer(_ size: Int) -> UnsafeMutablePointer<Float> {
                let pointer = UnsafeMutablePointer<Float>.allocate(capacity: size)
                pointer.initialize(repeating: 0, count: size)
                return pointer
            }
            history = [buffer(Self.historySize), buffer(Self.historySize)]
            capture = [buffer(Self.captureSize), buffer(Self.captureSize)]
            self.gain.initialize(to: gain)
            peaks.initialize(repeating: 0, count: 2)
        }

        deinit {
            gain.deallocate()
            peaks.deallocate()
            cut.deallocate()
            lag.deallocate()
            captureState.deallocate()
            (history + capture).forEach { $0.deallocate() }
        }

        /// Main thread: asks the audio thread to record a stretch, unless one is under way or waits to be taken.
        func requestCapture() {
            guard al_atomic_load_i64(captureState) == 0 else { return }
            captured = 0
            al_atomic_store_i64(captureState, 1)
        }

        /// Main thread: the recorded stretch, once.
        func takeCapture() -> (mix: [Float], aux: [Float])? {
            guard al_atomic_load_i64(captureState) == 2 else { return nil }
            let result = (Array(UnsafeBufferPointer(start: capture[0], count: Self.captureSize)),
                          Array(UnsafeBufferPointer(start: capture[1], count: Self.captureSize)))
            al_atomic_store_i64(captureState, 0)
            return result
        }

        private func channel(_ index: Int, _ input: UnsafeMutableAudioBufferListPointer, _ valid: Bool) -> UnsafeMutablePointer<Float>? {
            guard valid, index < input.count else { return nil }
            return input[index].mData?.assumingMemoryBound(to: Float.self)
        }

        private func record(input: UnsafeMutableAudioBufferListPointer, inputValid: Bool, auxInputs: [Int], frames: Int) {
            guard al_atomic_load_i64(captureState) == 1 else { return }
            guard let mixL = channel(inputs[0], input, inputValid), let mixR = channel(inputs[1], input, inputValid),
                  let auxL = channel(auxInputs[0], input, inputValid), let auxR = channel(auxInputs[1], input, inputValid) else {
                captured = 0 // the stretch must have no gaps
                return
            }
            let count = min(frames, Self.captureSize - captured)
            for i in 0..<count {
                capture[0][captured + i] = mixL[i] + mixR[i]
                capture[1][captured + i] = auxL[i] + auxR[i]
            }
            captured += count
            if captured == Self.captureSize { al_atomic_store_i64(captureState, 2) }
        }

        /// The monitor mix of one side, delayed by `lag`, without the strips on AUX 2.
        private func subtract(side: Int, source: UnsafeMutablePointer<Float>?, aux: UnsafeMutablePointer<Float>?, frames: Int) -> UnsafeMutablePointer<Float> {
            let mask = Self.historySize - 1
            let past = history[side]
            let target = side == 0 ? scratch.left : scratch.right
            let delay = min(max(0, lag.pointee), Self.maxLag)
            let removing = cut.pointee ? aux : nil
            for i in 0..<frames {
                let position = historyPosition + i
                past[position & mask] = source?[i] ?? 0
                target[i] = past[(position - delay) & mask] - (removing?[i] ?? 0)
            }
            return target
        }

        func process(input: UnsafeMutableAudioBufferListPointer, inputValid: Bool, frames: Int) {
            let level = gain.pointee
            if let auxInputs { record(input: input, inputValid: inputValid, auxInputs: auxInputs, frames: frames) }
            defer { historyPosition = (historyPosition + frames) & (Self.historySize - 1) }
            for (side, index) in inputs.prefix(2).enumerated() {
                var source = channel(index, input, inputValid)
                if let auxInputs {
                    source = subtract(side: side, source: source, aux: channel(auxInputs[side], input, inputValid), frames: frames)
                }
                ring.write(channel: side, from: source, gain: level, frames: frames)
                if let source { peaks[side] = max(peaks[side], RenderGraph.peak(source, frames) * level) }
            }
            ring.commit(frames: frames)
        }
    }

    let chains: [Chain]
    let loopback: Loopback?
    let mirror: Mirror?

    init(chains: [Chain], loopback: Loopback? = nil, mirror: Mirror? = nil) {
        self.chains = chains
        self.loopback = loopback
        self.mirror = mirror
    }

    /// One cycle. `input` is all device input channels, `output` is all device output channels (already zeroed).
    func process(input: UnsafeMutableAudioBufferListPointer, inputValid: Bool, output: UnsafeMutableAudioBufferListPointer, frames: Int, timestamp: UnsafePointer<AudioTimeStamp>) {
        let bytes = frames * MemoryLayout<Float>.size
        for chain in chains {
            let left = chain.work.left
            let right = chain.work.right
            // Input: mono is duplicated into both channels.
            if inputValid, let first = chain.inputs.first, first < input.count, let data = input[first].mData {
                left.update(from: data.assumingMemoryBound(to: Float.self), count: frames)
                if chain.inputs.count > 1, chain.inputs[1] < input.count, let second = input[chain.inputs[1]].mData {
                    right.update(from: second.assumingMemoryBound(to: Float.self), count: frames)
                } else {
                    right.update(from: left, count: frames)
                }
            } else {
                left.update(repeating: 0, count: frames)
                right.update(repeating: 0, count: frames)
            }
            var midiCount = 0
            if let midi = chain.midi {
                midiCount = midi.drain()
                for index in 0..<midiCount {
                    let word = midi.drained[index]
                    // Note on with a non-zero velocity.
                    if (word >> 20) & 0xF == 0x9, word & 0x7F > 0 {
                        chain.peaks[0] = max(chain.peaks[0], Float(word & 0x7F) / 127)
                    }
                }
            } else {
                chain.peaks[0] = max(chain.peaks[0], Self.peak(left, frames))
            }

            for stage in chain.stages where !stage.bypass.pointee {
                // A bypassed instrument doesn't get the messages: AudioHost sends it "all notes off" when it comes back.
                if midiCount > 0, stage.acceptsMIDI, let midi = chain.midi {
                    stage.sendMIDI(midi.drained, count: midiCount)
                }
                stage.source[0] = left
                stage.source[1] = stage.inputChannels > 1 ? right : left
                for index in 0..<stage.outputChannels {
                    stage.output[index].mNumberChannels = 1
                    stage.output[index].mDataByteSize = UInt32(bytes)
                    stage.output[index].mData = UnsafeMutableRawPointer(index == 0 ? stage.scratch.left : stage.scratch.right)
                }
                let status = stage.render(timestamp, frames: frames)
                guard status == noErr else { continue } // the plugin didn't process — the signal bypasses it
                if let out = stage.output[0].mData {
                    left.update(from: out.assumingMemoryBound(to: Float.self), count: frames)
                }
                if stage.outputChannels > 1, let out = stage.output[1].mData {
                    right.update(from: out.assumingMemoryBound(to: Float.self), count: frames)
                } else {
                    right.update(from: left, count: frames)
                }
            }

            if chain.gain != 1 {
                for i in 0..<frames {
                    left[i] *= chain.gain
                    right[i] *= chain.gain
                }
            }
            chain.peaks[1] = max(chain.peaks[1], max(Self.peak(left, frames), Self.peak(right, frames)))

            for (position, channel) in chain.outputs.enumerated() where channel < output.count {
                guard let data = output[channel].mData else { continue }
                let target = data.assumingMemoryBound(to: Float.self)
                let source = position == 0 ? left : right
                for i in 0..<frames { target[i] += source[i] }
            }
        }
        loopback?.process(chains: chains, input: input, inputValid: inputValid, frames: frames)
        mirror?.process(input: input, inputValid: inputValid, frames: frames)
    }

    static func peak(_ buffer: UnsafeMutablePointer<Float>, _ frames: Int) -> Float {
        var value: Float = 0
        for i in 0..<frames { value = max(value, abs(buffer[i])) }
        return value
    }
}

/// I/O through AUHAL for a single device: the input callback collects all channels,
/// the output callback runs the graph and writes only to the chains' channels (the rest is silence,
/// the HAL mixes us with other programs).
final class HALIO: @unchecked Sendable {
    private var unit: AudioUnit?
    let device: AudioDeviceInfo
    private let inputList: UnsafeMutableAudioBufferListPointer
    private let inputStorage: [UnsafeMutablePointer<Float>]
    private var inputValid = false
    /// Whether the device input is open. A chain fed by MIDI needs only the output, and then the microphone isn't touched.
    let hasInput: Bool
    /// Current graph: the audio thread reads the pointer, the main thread swaps it.
    nonisolated(unsafe) private var graphPointer: UnsafeMutableRawPointer?
    /// Old graphs are kept while the audio thread might still read them.
    private var retired: [(RenderGraph, Date)] = []
    private var current: RenderGraph?

    /// Load: the share of the cycle time spent on processing (0…1). Written by the audio thread.
    nonisolated(unsafe) var load: Double = 0
    nonisolated(unsafe) var overloads = 0
    nonisolated(unsafe) var lastFrames = 0

    init(device: AudioDeviceInfo, input: Bool = true) {
        self.device = device
        hasInput = input
        // An output-only device (or a MIDI-only chain) has no input channels. allocate(maximumBuffers: 0)
        // traps, so reserve one slot and report the real (possibly zero) buffer count.
        let count = input ? device.inputChannels.count : 0
        inputList = AudioBufferList.allocate(maximumBuffers: max(count, 1))
        inputList.count = count
        inputStorage = (0..<count).map { _ in
            let buffer = UnsafeMutablePointer<Float>.allocate(capacity: RenderGraph.maxFrames)
            buffer.initialize(repeating: 0, count: RenderGraph.maxFrames)
            return buffer
        }
    }

    deinit {
        stop()
        inputStorage.forEach { $0.deallocate() }
        free(inputList.unsafeMutablePointer)
    }

    func setGraph(_ graph: RenderGraph?) {
        if let current { retired.append((current, Date())) }
        current = graph
        let pointer = graph.map { Unmanaged.passUnretained($0).toOpaque() }
        graphPointer = pointer
        // After 2 seconds nobody is certain to be reading the old graph.
        retired.removeAll { Date().timeIntervalSince($0.1) > 2 }
    }

    func start(bufferFrames: Int) throws {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw HostError("No AUHAL") }
        var unit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &unit), "AUHAL")
        guard let unit else { throw HostError("AUHAL was not created") }
        self.unit = unit

        var one: UInt32 = 1
        var inputFlag: UInt32 = hasInput ? 1 : 0
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &inputFlag, 4), "input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, 4), "output")
        var deviceID = device.id
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &deviceID, UInt32(MemoryLayout<AudioObjectID>.size)), "device")
        AudioDevices.setBufferFrames(device.id, bufferFrames)

        if hasInput {
            var inputFormat = Self.format(rate: device.sampleRate, channels: device.inputChannels.count)
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &inputFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "input format")
        }
        var outputFormat = Self.format(rate: device.sampleRate, channels: device.outputChannels.count)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &outputFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "output format")
        var maxFrames = UInt32(RenderGraph.maxFrames)
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, 4)

        let context = Unmanaged.passUnretained(self).toOpaque()
        if hasInput {
            var inputCallback = AURenderCallbackStruct(inputProc: { refCon, flags, timestamp, bus, frames, _ in
                Unmanaged<HALIO>.fromOpaque(refCon).takeUnretainedValue().captureInput(flags, timestamp, bus, frames)
            }, inputProcRefCon: context)
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &inputCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "input callback")
        }
        var renderCallback = AURenderCallbackStruct(inputProc: { refCon, _, timestamp, _, frames, ioData in
            Unmanaged<HALIO>.fromOpaque(refCon).takeUnretainedValue().renderOutput(timestamp, frames, ioData)
        }, inputProcRefCon: context)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &renderCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "output callback")

        try check(AudioUnitInitialize(unit), "initialization")
        try check(AudioOutputUnitStart(unit), "start")
    }

    func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }

    // MARK: - Audio thread

    private func captureInput(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ timestamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let unit, Int(frames) <= RenderGraph.maxFrames else { return noErr }
        let bytes = UInt32(Int(frames) * MemoryLayout<Float>.size)
        for index in 0..<inputStorage.count {
            inputList[index].mNumberChannels = 1
            inputList[index].mDataByteSize = bytes
            inputList[index].mData = UnsafeMutableRawPointer(inputStorage[index])
        }
        let status = AudioUnitRender(unit, flags, timestamp, 1, frames, inputList.unsafeMutablePointer)
        inputValid = status == noErr
        return noErr
    }

    private func renderOutput(_ timestamp: UnsafePointer<AudioTimeStamp>, _ frames: UInt32, _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let ioData else { return noErr }
        let start = mach_absolute_time()
        let output = UnsafeMutableAudioBufferListPointer(ioData)
        for buffer in output {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        let count = Int(frames)
        guard count <= RenderGraph.maxFrames, let pointer = graphPointer else { return noErr }
        let graph = Unmanaged<RenderGraph>.fromOpaque(pointer).takeUnretainedValue()
        graph.process(input: inputList, inputValid: inputValid, output: output, frames: count, timestamp: timestamp)
        inputValid = false

        // Cycle load: processing time / buffer duration.
        let elapsed = Double(mach_absolute_time() - start) * Self.ticksToSeconds
        let budget = Double(count) / max(device.sampleRate, 1)
        let ratio = elapsed / budget
        load = load * 0.9 + ratio * 0.1
        if ratio > 0.9 { overloads &+= 1 }
        lastFrames = count
        return noErr
    }

    nonisolated(unsafe) static let ticksToSeconds: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000_000
    }()

    static func format(rate: Double, channels: Int) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0
        )
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw HostError("\(what): OSStatus \(status)") }
    }
}

public struct HostError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}
