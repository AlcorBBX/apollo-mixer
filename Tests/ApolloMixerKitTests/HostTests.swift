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
