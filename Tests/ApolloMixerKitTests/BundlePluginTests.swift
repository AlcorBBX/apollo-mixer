@testable import ApolloMixerKit
import AudioToolbox
import Foundation
import Testing

/// Test plugins, built once from Fixtures/ with the system compiler: the tests need nothing installed.
private enum Fixture {
    static let vst3 = Result { try build("GainVST3.cpp", format: .vst3, include: "vst3") }
    static let clap = Result { try build("GainCLAP.c", format: .clap, include: "clap") }

    static func bundle(_ format: PluginFormat) throws -> PluginBundle { try format == .vst3 ? vst3.get() : clap.get() }

    private static func build(_ source: String, format: PluginFormat, include: String) throws -> PluginBundle {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let root = tests.deletingLastPathComponent().deletingLastPathComponent()
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("apollo-fixtures-\(UUID().uuidString)/Test Gain.\(format.rawValue.lowercased())")
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleExecutable": "Gain", "CFBundleIdentifier": "test.gain.\(format.rawValue)", "CFBundleName": "Test Gain", "CFBundlePackageType": "BNDL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = [source.hasSuffix(".cpp") ? "clang++" : "clang"] + (source.hasSuffix(".cpp") ? ["-std=c++17"] : [])
            + ["-bundle", "-w", "-I", root.appendingPathComponent("Sources/CPluginHost/vendor/\(include)").path,
               tests.appendingPathComponent("Fixtures/\(source)").path, "-o", contents.appendingPathComponent("MacOS/Gain").path]
        try compiler.run()
        compiler.waitUntilExit()
        guard compiler.terminationStatus == 0 else { throw HostError("fixture \(source) did not compile") }
        return PluginBundle(format: format, path: bundle.path)
    }
}

/// Runs blocks of a constant 0.1 / 0.2 (left / right) through a one-plugin chain, as the host's audio thread does.
private final class Runner {
    let midi = MIDIRing()
    let bypass = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    private let graph: RenderGraph
    private let frames: Int
    private let input = AudioBufferList.allocate(maximumBuffers: 2)
    private let output = AudioBufferList.allocate(maximumBuffers: 2)
    private let buffers: [UnsafeMutablePointer<Float>]
    private var time = 0.0

    @MainActor init(_ plugin: BundlePlugin, frames: Int = 64, midi useMIDI: Bool = false) throws {
        bypass.initialize(to: false)
        self.frames = frames
        let slot = HostPluginSlot(name: "Gain", vendor: "Test", codes: HostPluginSlot.noCodes, bundle: plugin.bundle)
        let stage = try #require(plugin.makeStage(bypass: bypass, slot: slot))
        graph = RenderGraph(chains: [RenderGraph.Chain(inputs: [0, 1], outputs: [0, 1], stages: [stage], gain: 1, midi: useMIDI ? midi : nil)])
        buffers = (0..<4).map { _ in .allocate(capacity: frames) }
    }

    /// The last sample of the block: [left, right].
    func block() -> [Float] {
        for (index, value) in [Float(0.1), 0.2, 0, 0].enumerated() { buffers[index].update(repeating: value, count: frames) }
        for index in 0..<2 {
            input[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: buffers[index])
            output[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: buffers[index + 2])
        }
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        timestamp.mSampleTime = time
        time += Double(frames)
        graph.process(input: input, inputValid: true, output: output, frames: frames, timestamp: &timestamp)
        return [buffers[2][frames - 1], buffers[3][frames - 1]]
    }

    deinit {
        buffers.forEach { $0.deallocate() }
        bypass.deallocate()
        free(input.unsafeMutablePointer)
        free(output.unsafeMutablePointer)
    }
}

private func near(_ a: [Float], _ b: [Float]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) < 1e-5 } }

@MainActor private func load(_ format: PluginFormat) throws -> BundlePlugin {
    let plugin = try BundlePlugin(try Fixture.bundle(format), name: "Test Gain")
    try plugin.configure(sampleRate: 48000)
    return plugin
}

@MainActor @Test(arguments: [PluginFormat.vst3, .clap])
func bundlePluginProcessesAndTakesParameters(_ format: PluginFormat) throws {
    let plugin = try load(format)
    defer { plugin.unload() }
    #expect(plugin.bundle.classID != nil)
    #expect(abs(plugin.latency - 32.0 / 48000) < 1e-9)
    let runner = try Runner(plugin)
    #expect(near(runner.block(), [0.1, 0.2]))

    let gain = try #require(HostToolbox.findParameter("gain", in: plugin.parameters))
    gain.apply(gain.minValue + (gain.maxValue - gain.minValue) * 0.75)
    #expect(near(runner.block(), [0.15, 0.3]))
    // The plugin's own notation.
    gain.apply(try HostToolbox.value(.string("unity"), for: gain))
    #expect(near(runner.block(), [0.1, 0.2]))
    #expect(HostToolbox.render(gain.currentValue, gain).hasPrefix("unity"))

    runner.bypass.pointee = true
    gain.apply(gain.minValue)
    #expect(near(runner.block(), [0.1, 0.2]))
}

/// A parameter changed while no sound flows still gets into the state, and the state comes back in a new instance.
@MainActor @Test(arguments: [PluginFormat.vst3, .clap])
func bundlePluginStateRoundTrips(_ format: PluginFormat) throws {
    let plugin = try load(format)
    let gain = try #require(plugin.parameters.first)
    gain.apply(gain.maxValue)
    let state = try #require(plugin.stateData)
    plugin.unload()
    // A closed plugin answers nothing instead of crashing.
    #expect(plugin.stateData == nil)
    #expect(plugin.parameters.isEmpty)

    let restored = try load(format)
    defer { restored.unload() }
    restored.restore(state)
    #expect(restored.parameters.first?.currentValue == gain.maxValue)
    #expect(near(try Runner(restored).block(), [0.2, 0.4]))
}

/// The old graph may run for one more cycle after the plugin is removed: the signal passes it by.
@MainActor @Test(arguments: [PluginFormat.vst3, .clap])
func closedBundlePluginPassesSignal(_ format: PluginFormat) throws {
    let plugin = try load(format)
    plugin.parameters.first?.apply(0)
    let runner = try Runner(plugin)
    #expect(near(runner.block(), [0, 0]))
    plugin.unload()
    #expect(near(runner.block(), [0.1, 0.2]))
}

/// The main thread restarts the plugin and reads its state while another thread keeps rendering.
@MainActor @Test(arguments: [PluginFormat.vst3, .clap])
func bundlePluginSurvivesRestartsUnderAudio(_ format: PluginFormat) async throws {
    let plugin = try load(format)
    let handle = plugin.handle
    let stop = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    stop.initialize(to: false)
    nonisolated(unsafe) let flag = stop
    let audio = Task.detached { () -> Int in
        let bypass = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        bypass.initialize(to: false)
        let stage = RenderGraph.Stage(plugin: handle, bypass: bypass)
        let source = RenderGraph.StereoBuffer()
        var timestamp = AudioTimeStamp()
        var done = 0
        while !flag.pointee {
            stage.source[0] = source.left
            stage.source[1] = source.right
            if stage.render(&timestamp, frames: 64) == noErr { done += 1 }
            usleep(100)
        }
        return done
    }
    for index in 0..<100 {
        plugin.parameters.first?.apply(Float(index % 2))
        if index % 10 == 0 { try plugin.configure(sampleRate: index % 20 == 0 ? 44100 : 48000) }
        _ = plugin.stateData
        try await Task.sleep(for: .milliseconds(1))
    }
    plugin.unload()
    stop.pointee = true
    #expect(await audio.value > 0)
}

/// VST3 has no "all notes off": the host releases the held notes itself.
@MainActor @Test func vst3GetsNotesAndPanic() throws {
    let plugin = try load(.vst3)
    defer { plugin.unload() }
    let direct = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    direct.initialize(to: false)
    defer { direct.deallocate() }
    let stage = RenderGraph.Stage(plugin: plugin.handle, bypass: direct)
    #expect(stage.acceptsMIDI)
    let source = RenderGraph.StereoBuffer()
    source.left.update(repeating: 0.1, count: 64)
    stage.source[0] = source.left
    stage.source[1] = source.left
    var timestamp = AudioTimeStamp()
    func send(_ words: [MIDIWord]) -> Float {
        var words = words
        stage.sendMIDI(&words, count: words.count)
        #expect(stage.render(&timestamp, frames: 64) == noErr)
        return stage.scratch.left[0]
    }
    #expect(send([]) == 0.1)
    #expect(send([MIDIRing.pack(0x90, 60, 100), MIDIRing.pack(0x90, 64, 100)]) == 0)
    #expect(send([MIDIRing.pack(0x90, 60, 0)]) == 0)
    #expect(send([MIDIRing.pack(0xB0, 123, 0)]) == 0.1)
}

@MainActor @Test func bundleSlotSurvivesRelaunchAndOldFilesLoad() throws {
    let slot = HostPluginSlot(name: "VoxD Thicken", vendor: "Sonnox", codes: HostPluginSlot.noCodes, state: Data([1, 2]),
                              bundle: PluginBundle(format: .vst3, path: "/x.vst3", classID: "AB"))
    let copy = try JSONDecoder().decode(HostPluginSlot.self, from: JSONEncoder().encode(slot))
    #expect(copy == slot)
    #expect(copy.format == .vst3)
    let old = try JSONDecoder().decode(HostPluginSlot.self, from: Data(#"{"id":"EC4F0BC6-90DE-43C4-BAE3-4DA8DEC55EB1","name":"A","vendor":"B","codes":[1,2,3],"bypass":false}"#.utf8))
    #expect(old.bundle == nil)
    #expect(old.format == .au)
}

@MainActor @Test func missingBundleReportsAnError() {
    #expect(throws: HostError.self) { try BundlePlugin(PluginBundle(format: .vst3, path: "/nope.vst3"), name: "Nope") }
    #expect(throws: HostError.self) { try BundlePlugin(PluginBundle(format: .clap, path: "/nope.clap"), name: "Nope") }
}

@MainActor @Test func cpuPluginPrefersAudioUnitAmongFormats() throws {
    let host = AudioHost(storeURL: FileManager.default.temporaryDirectory.appendingPathComponent("host-\(UUID().uuidString).json"))
    let catalog = PluginCatalog()
    var unit = PluginEntry(id: "au", name: "Thicken", vendor: "Sonnox", format: .au)
    unit.componentCodes = [kAudioUnitType_Effect, 1, 2]
    var synth = PluginEntry(id: "au2", name: "Massive", vendor: "NI", format: .au)
    synth.componentCodes = [kAudioUnitType_MusicDevice, 1, 2]
    catalog.setEntriesForTesting(PluginScanner.markInstruments([
        PluginEntry(id: "v", name: "Thicken", vendor: "Sonnox", format: .vst3, path: "/a.vst3"), unit,
        PluginEntry(id: "c", name: "Tone", vendor: "T", format: .clap, path: "/t.clap"),
        PluginEntry(id: "u", name: "Pultec", vendor: "Uaudio", format: .vst3, path: "/Library/Audio/Plug-Ins/VST3/Universal Audio/p.vst3"),
        PluginEntry(id: "m", name: "Massive", vendor: "NI", format: .vst3, path: "/m.vst3"), synth,
    ]))
    let tools = HostToolbox(host: host, mixer: MixerState(), catalog: catalog)
    #expect(tools.findEffect("thicken")?.format == .au)
    #expect(tools.findEffect("thicken", format: .vst3)?.format == .vst3)
    #expect(tools.findEffect("tone")?.format == .clap)
    #expect(tools.findEffect("pultec") == nil)
    #expect(tools.findEffect("massive", format: .vst3) == nil)
    #expect(tools.findEffect("massive", instruments: true, format: .vst3)?.isInstrument == true)
    #expect(throws: ToolError.self) { try HostToolbox.format(["format": .string("RTAS")]) }
}

/// The whole MCP path: the tool puts a VST3 into the chain, and the slot survives in host.json.
@MainActor @Test func addCPUPluginToolTakesVST3() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("host-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let host = AudioHost(storeURL: url)
    let chain = host.addChain(name: "Vox", inputs: [0], outputs: [4, 5])
    let catalog = PluginCatalog()
    let path = try Fixture.bundle(.vst3).path
    catalog.setEntriesForTesting([PluginEntry(id: "g", name: "Test Gain", vendor: "Test", format: .vst3, path: path)])
    let mixer = MixerState()
    let tools = HostToolbox(host: host, mixer: mixer, catalog: catalog)
    let add = try #require(tools.tools().first { $0.name == "add_cpu_plugin" })
    guard case .object(let result) = try await add.handler(["chain": .string("Vox"), "plugin": .string("test gain"), "format": .string("VST3")], "test") else {
        Issue.record("not an object")
        return
    }
    #expect(result["format"]?.stringValue == "VST3")
    #expect(AudioHost(storeURL: url).chain(chain)?.plugins.first?.bundle?.path == path)
}

/// Real plugins, if installed: a sine goes in, something comes out and doesn't clip.
@MainActor @Test(arguments: [
    PluginBundle(format: .vst3, path: "/Library/Audio/Plug-Ins/VST3/Sonnox/VoxD Thicken.vst3"),
    PluginBundle(format: .vst3, path: "/Library/Audio/Plug-Ins/VST3/Sonnox/VoxD Widen.vst3"),
    PluginBundle(format: .clap, path: "/Library/Audio/Plug-Ins/CLAP/TONE3000.clap"),
])
func installedBundlePluginRuns(_ bundle: PluginBundle) throws {
    guard ProcessInfo.processInfo.environment["APOLLO_TEST_INSTALLED"] != nil, FileManager.default.fileExists(atPath: bundle.path) else { return }
    let name = URL(fileURLWithPath: bundle.path).deletingPathExtension().lastPathComponent
    let plugin = try BundlePlugin(bundle, name: name)
    try plugin.configure(sampleRate: 48000)
    print(name, "latency", plugin.latency * 48000, "state", plugin.stateData?.count ?? -1)
    for parameter in plugin.parameters.prefix(20) {
        print("  ", parameter.identifier, parameter.displayName, parameter.minValue, parameter.maxValue, HostToolbox.render(parameter.currentValue, parameter), parameter.valueStrings ?? [])
    }
    let bypass = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
    bypass.initialize(to: false)
    let stage = RenderGraph.Stage(plugin: plugin.handle, bypass: bypass)
    let source = RenderGraph.StereoBuffer()
    var timestamp = AudioTimeStamp()
    var peaks: [Float] = [0, 0]
    var phase = 0.0
    for cycle in 0..<1500 {
        for i in 0..<64 {
            source.left[i] = Float(0.1 * sin(phase))
            phase += 2 * .pi * 220 / 48000
        }
        stage.source[0] = source.left
        stage.source[1] = source.left
        #expect(stage.render(&timestamp, frames: 64) == noErr)
        if cycle > 750 {
            peaks[0] = max(peaks[0], RenderGraph.peak(stage.scratch.left, 64))
            peaks[1] = max(peaks[1], RenderGraph.peak(stage.scratch.right, 64))
        }
    }
    print("  peaks", peaks)
    #expect(peaks[0] > 0.001 && peaks[0] < 1)
    plugin.unload()
}
