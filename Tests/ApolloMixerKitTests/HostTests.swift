@testable import ApolloMixerKit
import AudioToolbox
import Foundation
import Testing

/// VIRTUAL 1/2 comes right after S/PDIF L/R: both pairs are stereo, but the right half of S/PDIF
/// must not hide the left half of VIRTUAL.
@MainActor @Test func stereoPairsDoNotSwallowNextPair() {
    let mixer = MixerState()
    var values: [String: JSONValue] = [:]
    let strips: [(Int, Bool, Bool)] = [
        (0, false, true), (1, false, true),    // ANALOG 1, 2
        (10, true, true), (11, true, false),   // S/PDIF L/R
        (12, true, true), (13, true, false),   // VIRTUAL 1/2
        (14, false, false),                    // VIRTUAL 3 is off
    ]
    for (index, stereo, active) in strips {
        values["/devices/0/inputs/\(index)/Stereo"] = .bool(stereo)
        values["/devices/0/inputs/\(index)/Active"] = .bool(active)
    }
    mixer.applyForTesting(values)
    #expect(mixer.visibleInputs == [0, 1, 10, 12])
}

@MainActor @Test func deviceChannelNamesResolve() {
    let inputs = ["MIC/LINE/HIZ 1", "MIC/LINE 2", "MON L", "MON R", "S/PDIF L", "S/PDIF R"]
    #expect(HostToolbox.shortName("MIC/LINE/HIZ 1") == "ANALOG 1")
    #expect(HostToolbox.shortName("S/PDIF L") == "S/PDIF L")
    #expect(HostToolbox.channelIndex("analog 2", in: inputs) == 1)
    #expect(HostToolbox.channelIndex("S/PDIF L", in: inputs) == 4)
    #expect(HostToolbox.channelIndex("spdif l", in: inputs) == nil)
    #expect(HostToolbox.channelIndex("VIRTUAL 3", in: ["MON L", "VIRTUAL 3"]) == 1)
}

@MainActor @Test func auParameterValuesParse() throws {
    let gain = AUParameterTree.createParameter(withIdentifier: "gain", name: "Gain", address: 0, min: -24, max: 24, unit: .decibels, unitName: nil, flags: [.flag_IsReadable, .flag_IsWritable], valueStrings: nil, dependentParameters: nil)
    let mode = AUParameterTree.createParameter(withIdentifier: "mode", name: "Mode", address: 1, min: 0, max: 2, unit: .indexed, unitName: nil, flags: [.flag_IsReadable, .flag_IsWritable], valueStrings: ["Clean", "Crunch", "Lead"], dependentParameters: nil)
    let all = [gain, mode]

    #expect(HostToolbox.findParameter("GAIN", in: all) === gain)
    #expect(HostToolbox.findParameter("1", in: all) === mode)
    #expect(try HostToolbox.value(.number(6), for: gain) == 6)
    #expect(try HostToolbox.value(.number(99), for: gain) == 24)
    #expect(try HostToolbox.value(.string("crunch"), for: mode) == 1)
    #expect(throws: ToolError.self) { try HostToolbox.value(.string("Fuzz"), for: mode) }
}

@MainActor @Test func hostSettingsSurviveRelaunch() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("host-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let host = AudioHost(storeURL: url)
    let id = host.addChain(name: "ANALOG 1", inputs: [0], outputs: [4, 5])
    host.updateChain(id) { $0.gainDB = -3 }

    let reopened = AudioHost(storeURL: url)
    #expect(reopened.chains.count == 1)
    #expect(reopened.chain(id)?.outputs == [4, 5])
    #expect(reopened.chain(id)?.gainDB == -3)
}

@MainActor @Test func cpuToolsAreRegisteredAndResolveChains() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("host-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let host = AudioHost(storeURL: url)
    let tools = HostToolbox(host: host, mixer: MixerState(), catalog: PluginCatalog())
    let names = Set(tools.tools().map(\.name))
    #expect(names.isSuperset(of: ["get_cpu_chains", "create_cpu_chain", "add_cpu_plugin", "set_cpu_plugin", "open_cpu_plugin_window"]))

    let id = host.addChain(name: "ANALOG 2", inputs: [1], outputs: [6, 7])
    #expect(try tools.chain(["chain": .string("analog 2")]).id == id)
    #expect(throws: ToolError.self) { try tools.chain(["chain": .string("nope")]) }
}

/// The Apollo input (a microphone to macOS) isn't needed while no plugin is running.
@MainActor @Test func inputIsNotNeededWithoutActivePlugins() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("host-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let host = AudioHost(storeURL: url)
    #expect(!host.needsInput)
    let chain = host.addChain(name: "Guitar", inputs: [0], outputs: [4, 5])
    // Empty chain: nothing to process.
    #expect(!host.needsInput)
    host.updateChain(chain) {
        $0.plugins.append(HostPluginSlot(name: "Fake", vendor: "Test", codes: [1, 2, 3], bypass: true))
    }
    // The plugin is bypassed and the host is off.
    #expect(!host.needsInput)
    #expect(host.state == .stopped)
    #expect(!host.isEnabled)
}

private func device(_ uid: String, _ name: String, inputs: Int = 0, outputs: Int = 2) -> AudioDeviceInfo {
    AudioDeviceInfo(id: AudioObjectID(abs(uid.hashValue) % 10_000), uid: uid, name: name,
                    inputChannels: (0..<inputs).map { "IN \($0 + 1)" }, outputChannels: (0..<outputs).map { "OUT \($0 + 1)" },
                    sampleRate: 48000, bufferFrames: 64, inputLatency: 0, outputLatency: 0)
}

/// The Apollo always wins; without it the chosen output, then the system one, and never our own loopback devices.
@Test func hostPicksApolloThenFallbackOutput() {
    let apollo = device("com_uaudio_driver_1", "Universal Audio Thunderbolt", inputs: 10, outputs: 12)
    let speakers = device("BuiltInSpeakerDevice", "MacBook Pro Speakers")
    let usb = device("AppleUSBAudioEngine:Focusrite", "Scarlett 2i2", inputs: 2, outputs: 2)
    let mic = device("BuiltInMicrophoneDevice", "MacBook Pro Microphone", inputs: 1, outputs: 0)
    let send = device(LoopbackDriver.sendUID, "Apollo Mixer Send")
    let all = [send, mic, speakers, usb, apollo]

    #expect(AudioHost.pickDevice(all, preferredUID: usb.uid, defaultUID: speakers.uid)?.uid == apollo.uid)
    let unplugged = all.filter { $0.uid != apollo.uid }
    #expect(AudioHost.pickDevice(unplugged, preferredUID: usb.uid, defaultUID: speakers.uid)?.uid == usb.uid)
    #expect(AudioHost.pickDevice(unplugged, preferredUID: nil, defaultUID: speakers.uid)?.uid == speakers.uid)
    // The chosen device is gone: the system output takes over.
    #expect(AudioHost.pickDevice([send, mic, speakers], preferredUID: usb.uid, defaultUID: speakers.uid)?.uid == speakers.uid)
    // The system output is our send device (or unknown): any real output will do.
    #expect(AudioHost.pickDevice([send, mic, speakers], preferredUID: nil, defaultUID: send.uid)?.uid == speakers.uid)
    #expect(AudioHost.pickDevice([send, mic], preferredUID: nil, defaultUID: send.uid) == nil)
    // An Apollo whose channels aren't published yet doesn't count.
    let starting = device("com_uaudio_driver_1", "Universal Audio Thunderbolt", inputs: 0, outputs: 0)
    #expect(AudioHost.pickDevice([starting, speakers], preferredUID: nil, defaultUID: nil)?.uid == speakers.uid)
}

/// On the Apollo a chain keeps its channels; on a fallback device it plays to the first pair.
@Test func chainOutputsFollowTheDevice() {
    #expect(AudioHost.playbackOutputs([4, 5], onApollo: true, deviceOutputs: 12) == [4, 5])
    #expect(AudioHost.playbackOutputs([4, 5], onApollo: false, deviceOutputs: 2) == [0, 1])
    #expect(AudioHost.playbackOutputs([4, 5], onApollo: false, deviceOutputs: 8) == [0, 1])
    #expect(AudioHost.playbackOutputs([4, 5], onApollo: false, deviceOutputs: 1) == [0])
}

@MainActor @Test func fallbackOutputSurvivesRelaunch() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("host-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let host = AudioHost(storeURL: url)
    host.setFallbackOutput("AppleUSBAudioEngine:Focusrite")
    #expect(AudioHost(storeURL: url).settings.fallbackOutputUID == "AppleUSBAudioEngine:Focusrite")
    // An older host.json without the field still loads.
    let old = try JSONDecoder().decode(HostSettings.self, from: Data(#"{"bufferFrames":128}"#.utf8))
    #expect(old.fallbackOutputUID == nil)
    #expect(old.bufferFrames == 128)
}

/// The speakers play on the chosen device, or on the system output when none is chosen; never the Apollo,
/// our own driver, or another device in place of an unplugged one.
@Test func speakersPickTheirDevice() {
    let apollo = device("com_uaudio_driver_1", "Universal Audio Thunderbolt", inputs: 16, outputs: 10)
    let speakers = device("BuiltInSpeakerDevice", "MacBook Pro Speakers")
    let usb = device("AppleUSBAudioEngine:Focusrite", "Scarlett 2i2", inputs: 2, outputs: 2)
    let send = device(LoopbackDriver.sendUID, "Apollo Mixer Send")
    let all = [apollo, speakers, usb, send]

    #expect(AudioHost.pickSpeakers(all, preferredUID: usb.uid, defaultUID: speakers.uid)?.uid == usb.uid)
    #expect(AudioHost.pickSpeakers(all, preferredUID: nil, defaultUID: speakers.uid)?.uid == speakers.uid)
    // The system output is the Apollo: that would just double the monitors.
    #expect(AudioHost.pickSpeakers(all, preferredUID: nil, defaultUID: apollo.uid) == nil)
    #expect(AudioHost.pickSpeakers(all, preferredUID: apollo.uid, defaultUID: nil) == nil)
    #expect(AudioHost.pickSpeakers(all, preferredUID: send.uid, defaultUID: nil) == nil)
    // The chosen device is unplugged: silence, not some other device.
    #expect(AudioHost.pickSpeakers([apollo, speakers], preferredUID: usb.uid, defaultUID: speakers.uid) == nil)
}

/// The monitor mix comes from the Apollo's MON L/R driver inputs.
@Test func monitorMixInputsAreFoundByName() {
    let twinX = ["MIC/LINE/HIZ 1", "MIC/LINE 2", "MON L", "MON R", "VIRTUAL 1", "VIRTUAL 2"]
    #expect(AudioHost.monitorInputs(in: twinX) == [2, 3])
    #expect(AudioHost.monitorInputs(in: ["MIC/LINE/HIZ 1", "MIC/LINE 2"]) == nil)
}

@MainActor @Test func speakersSurviveRelaunch() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("host-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let host = AudioHost(storeURL: url)
    host.updateSpeakers {
        $0.deviceUID = "BuiltInSpeakerDevice"
        $0.gainDB = 40
    }
    let saved = AudioHost(storeURL: url).settings.speakers
    #expect(saved.deviceUID == "BuiltInSpeakerDevice")
    // The level is clamped to the range.
    #expect(saved.gainDB == HostSpeakersConfig.gainRange.upperBound)
    #expect(saved.route == .monitors)
    // An older host.json without the field still loads, with the speakers off.
    let old = try JSONDecoder().decode(HostSettings.self, from: Data(#"{"bufferFrames":128}"#.utf8))
    #expect(old.speakers == HostSpeakersConfig())
}

/// The mirror copies the MON L/R inputs into the speakers' ring at its level; an invalid input is silence.
@Test func mirrorCopiesMonitorMixIntoRing() {
    let frames = 32
    let ring = LoopbackRing(channels: 2)
    let mirror = RenderGraph.Mirror(ring: ring, inputs: [2, 3], gain: 0.5)
    let input = AudioBufferList.allocate(maximumBuffers: 4)
    let storage = (0..<4).map { channel -> UnsafeMutablePointer<Float> in
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        buffer.initialize(repeating: Float(channel + 1) * 0.1, count: frames)
        return buffer
    }
    defer {
        storage.forEach { $0.deallocate() }
        free(input.unsafeMutablePointer)
    }
    for (index, buffer) in storage.enumerated() {
        input[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: buffer)
    }
    mirror.process(input: input, inputValid: true, frames: frames)
    #expect(ring.framesWritten == Int64(frames))
    #expect(abs(ring.sample(channel: 0, frame: 5) - 0.15) < 1e-6)
    #expect(abs(ring.sample(channel: 1, frame: 5) - 0.2) < 1e-6)
    #expect(abs(mirror.peaks[1] - 0.2) < 1e-6)

    mirror.gain.pointee = 1
    mirror.process(input: input, inputValid: false, frames: frames)
    #expect(ring.sample(channel: 0, frame: Int64(frames + 5)) == 0)
}

/// Plugins that don't sound aren't loaded in advance: some take seconds to create.
@Test func onlySoundingPluginsAreLoadedInAdvance() {
    var chain = HostChainConfig(name: "Keys", inputs: [0], outputs: [4, 5])
    var slot = HostPluginSlot(name: "Fake", vendor: "Test", codes: [1, 2, 3])
    #expect(AudioHost.isNeeded(slot, in: chain))
    slot.bypass = true
    #expect(!AudioHost.isNeeded(slot, in: chain))
    slot.bypass = false
    chain.enabled = false
    #expect(!AudioHost.isNeeded(slot, in: chain))
}
