import Foundation

/// MCP tools for CPU chains: third-party plugins (Audio Units, VST3, CLAP) on the Mac's CPU.
/// Sound goes from the Apollo input through the chain into a VIRTUAL pair and returns to the mixer on its strip.
@MainActor
public final class HostToolbox {
    public let host: AudioHost
    public let mixer: MixerState
    public let catalog: PluginCatalog
    /// The app opens a plugin's native window by its id.
    public var openPluginWindow: (@MainActor (UUID) -> Void)?

    public init(host: AudioHost, mixer: MixerState, catalog: PluginCatalog) {
        self.host = host
        self.mixer = mixer
        self.catalog = catalog
    }

    private var agent: AgentControl { mixer.agent }

    public func register(on server: MCPServer) {
        for tool in tools() { server.register(tool) }
    }

    /// Path for highlighting the chain's strip in the UI.
    public static func touchPath(_ chainID: UUID) -> String { "host/\(chainID.uuidString)" }

    // MARK: - Chain creation (shared with the UI)

    /// New chain. The VIRTUAL strip it writes to becomes stereo, and the host is turned on.
    @discardableResult
    public static func createChain(host: AudioHost, mixer: MixerState, name: String, inputs: [Int], outputs: [Int], midi: HostMIDISource? = nil) -> UUID {
        let id = host.addChain(name: name, inputs: inputs, outputs: outputs, midi: midi)
        makeStereo(host: host, mixer: mixer, outputs: outputs)
        if !host.isEnabled { Task { await host.start() } }
        return id
    }

    /// Moves a chain to another output pair. The new pair's strip becomes stereo.
    public static func moveChain(host: AudioHost, mixer: MixerState, id: UUID, outputs: [Int]) {
        host.updateChain(id) { $0.outputs = outputs }
        makeStereo(host: host, mixer: mixer, outputs: outputs)
    }

    private static func makeStereo(host: AudioHost, mixer: MixerState, outputs: [Int]) {
        guard outputs.count == 2, let strip = mixerStrip(forOutput: outputs[0], host: host, mixer: mixer),
              !mixer.bool("/devices/0/inputs/\(strip)/Stereo") else { return }
        mixer.set("/devices/0/inputs/\(strip)/Stereo", .bool(true))
    }

    /// The mixer strip that receives a device output channel (VIRTUAL 3 → the "VIRTUAL 3" strip).
    public static func mixerStrip(forOutput channel: Int, host: AudioHost, mixer: MixerState) -> Int? {
        guard let device = host.apollo, device.outputChannels.indices.contains(channel) else { return nil }
        let name = device.outputChannels[channel]
        return mixer.childIndices(of: "/devices/0/inputs").first { mixer.string("/devices/0/inputs/\($0)/Name") == name }
    }

    /// Whether the chain output is audible in the mixer. `false` — the VIRTUAL strip exists but the Engine switched it off
    /// (on Twin X the VIRTUAL channels share resources with Channel DSP Pairing). `nil` — there is no strip at all
    /// (for example the MON or HP output).
    public static func outputActive(_ outputs: [Int], host: AudioHost, mixer: MixerState) -> Bool? {
        guard let first = outputs.first, let strip = mixerStrip(forOutput: first, host: host, mixer: mixer) else { return nil }
        return mixer.bool("/devices/0/inputs/\(strip)/Active")
    }

    /// VIRTUAL pairs (number of the left output channel) whose mixer strip is enabled and which aren't taken
    /// by other chains.
    public static func activeFreeVirtualPairs(host: AudioHost, mixer: MixerState, excluding chainID: UUID? = nil) -> [Int] {
        guard let device = host.apollo else { return [] }
        let used = Set(host.chains.filter { $0.id != chainID }.flatMap(\.outputs))
        return device.outputChannels.indices.filter { index in
            index + 1 < device.outputChannels.count
                && device.outputChannels[index].hasPrefix("VIRTUAL")
                && device.outputChannels[index + 1].hasPrefix("VIRTUAL")
                && !used.contains(index) && !used.contains(index + 1)
                && outputActive([index, index + 1], host: host, mixer: mixer) == true
        }
    }

    /// Hint for when the chain output isn't audible in the mixer.
    public static let inactiveOutputHint = "The strip for this VIRTUAL pair is switched off in Apollo, so the processed sound doesn't reach the mixer. Enable the VIRTUAL channels: UAD Console → Settings → Hardware → Channel DSP Pairing → VIRTUAL CHANNELS — or move the chain to an enabled pair."

    /// "MIC/LINE/HIZ 1" → "ANALOG 1": that's what the input is called in the mixer.
    public static func shortName(_ channel: String) -> String {
        if channel.hasPrefix("MIC/LINE"), let number = channel.split(separator: " ").last { return "ANALOG \(number)" }
        return channel
    }

    // MARK: - Tool list

    func tools() -> [MCPTool] {
        chainTools() + streamTools() + speakerTools()
    }

    private func chainTools() -> [MCPTool] {
        [
            MCPTool(
                name: "get_cpu_chains",
                title: "CPU chains",
                description: "Chains of third-party plugins (Audio Units, VST3, CLAP) on the Mac's CPU: Apollo input (or a MIDI device for an instrument chain) → plugins → a VIRTUAL pair that arrives in the mixer as its own strip. Also the host state: enabled — the host is on, running — the device is open and sound is flowing (it opens only while there is a non-bypassed plugin; MIDI chains open only the output), buffer, load, latency, device inputs and outputs, connected MIDI sources. loaded: false on a plugin of a switched-off chain or a bypassed one is normal: it loads when it is enabled, opened or its parameters are read.",
                inputSchema: Schema.object([:]),
                readOnly: true
            ) { [unowned self] _, client in
                self.agent.noteRead(client: client)
                return self.snapshot()
            },
            MCPTool(
                name: "create_cpu_chain",
                title: "New CPU chain",
                description: "Creates a chain for third-party plugins and starts the host. Either input — an Apollo input (\"ANALOG 1\", \"MIC/LINE 2\", \"S/PDIF L\"…) — or midi — a MIDI device connected to the Mac (a name from midi_sources in get_cpu_chains, or \"all\"): a MIDI chain plays an instrument plugin (add it with add_cpu_plugin as the first plugin) and doesn't use the Apollo input. The output is a free VIRTUAL pair (or output). For an audio chain the dry input signal stays in the mixer: if you want only the processed one, mute the input strip via set_channel.",
                inputSchema: Schema.object([
                    "input": Schema.string("Apollo input: ANALOG 1, ANALOG 2, S/PDIF L, AUX1 L…"),
                    "stereo": Schema.bool("Take two adjacent inputs (input and the next one)"),
                    "midi": Schema.string("Instead of input: MIDI device name, or \"all\" for every connected device"),
                    "midi_channel": Schema.number("MIDI channel 1…16; all channels by default"),
                    "output": Schema.string("Left output channel: VIRTUAL 1, VIRTUAL 3. Defaults to the first free VIRTUAL pair"),
                    "name": Schema.string("Chain name; defaults to the input or MIDI device name"),
                ]),
                readOnly: false
            ) { [unowned self] args, client in try await self.createChain(args, client: client) },
            MCPTool(
                name: "remove_cpu_chain",
                title: "Delete CPU chain",
                description: "Deletes the chain together with its plugins and their settings.",
                inputSchema: Schema.object(["chain": Self.chainSchema], required: ["chain"]),
                readOnly: false
            ) { [unowned self] args, client in
                let chain = try self.chain(args)
                return try self.perform(tool: "remove_cpu_chain", summary: "CPU \(chain.name): delete the chain", chain: chain.id, client: client) {
                    self.host.removeChain(chain.id)
                    return ["removed": .string(chain.name)]
                }
            },
            MCPTool(
                name: "set_cpu_chain",
                title: "CPU chain: on/off and level",
                description: "enabled — whether sound passes through the chain; gain_db — the chain's output level (−60…+12 dB); output — move to another pair (left channel: VIRTUAL 1, VIRTUAL 3). The output must be an enabled mixer strip (output_active in get_cpu_chains). For a MIDI chain: midi — another device (or \"all\"), midi_channel — 1…16, 0 for all.",
                inputSchema: Schema.object([
                    "chain": Self.chainSchema,
                    "enabled": Schema.bool("The chain is active"),
                    "gain_db": Schema.number("Output level, dB"),
                    "output": Schema.string("Left channel of the new output pair: VIRTUAL 1, VIRTUAL 3"),
                    "midi": Schema.string("MIDI chain only: device name or \"all\""),
                    "midi_channel": Schema.number("MIDI chain only: channel 1…16, 0 for all"),
                ], required: ["chain"]),
                readOnly: false
            ) { [unowned self] args, client in
                let chain = try self.chain(args)
                var parts: [String] = []
                let enabled = args["enabled"]?.boolValue
                let gain = args["gain_db"]?.doubleValue.map { min(12, max(-60, $0)) }
                if let enabled { parts.append(enabled ? "on" : "off") }
                if let gain { parts.append("level \(MixerToolbox.db(gain))") }
                var newOutputs: [Int]?
                if let name = args["output"]?.stringValue {
                    guard let device = self.host.apollo,
                          let index = Self.channelIndex(name, in: device.outputChannels), index + 1 < device.outputChannels.count else {
                        throw ToolError("Output “\(name)” not found.")
                    }
                    let outputs = [index, index + 1]
                    if let clash = self.host.chains.first(where: { $0.id != chain.id && !Set($0.outputs).isDisjoint(with: outputs) }) {
                        throw ToolError("Output \(device.outputChannels[index]) is already used by the chain “\(clash.name)”.")
                    }
                    newOutputs = outputs
                    parts.append("output \(self.host.channelLabel(outputs, output: true))")
                }
                var newMIDI: HostMIDISource?
                if args["midi"] != nil || args["midi_channel"] != nil {
                    guard var midi = chain.midi else { throw ToolError("\(chain.name) is an audio chain: midi applies to MIDI chains only.") }
                    if let name = args["midi"]?.stringValue {
                        let device = try self.midiDevice(name)
                        midi.device = device?.id
                        midi.deviceName = device?.name
                    }
                    if let channel = args["midi_channel"]?.doubleValue {
                        midi.channel = try Self.midiChannel(channel)
                    }
                    newMIDI = midi
                    parts.append("MIDI \(self.host.midiLabel(midi))")
                }
                guard !parts.isEmpty else { throw ToolError("Nothing to change: pass enabled, gain_db, output, midi or midi_channel.") }
                return try self.perform(tool: "set_cpu_chain", summary: "CPU \(chain.name): " + parts.joined(separator: ", "), chain: chain.id, client: client) {
                    self.host.updateChain(chain.id) { config in
                        if let enabled { config.enabled = enabled }
                        if let gain { config.gainDB = gain }
                        if let newMIDI { config.midi = newMIDI }
                    }
                    if let newOutputs { Self.moveChain(host: self.host, mixer: self.mixer, id: chain.id, outputs: newOutputs) }
                    var result: [String: JSONValue] = [:]
                    if Self.outputActive(self.host.chain(chain.id)?.outputs ?? [], host: self.host, mixer: self.mixer) == false {
                        result["warning"] = .string(Self.inactiveOutputHint)
                    }
                    return result
                }
            },
            MCPTool(
                name: "list_cpu_plugins",
                title: "Plugins for the CPU",
                description: "Audio Units, VST3 and CLAP effects that can be put into a CPU chain (UAD is not included — it has the Apollo slots). The same plugin is often installed in several formats: prefer AU, and take VST3 or CLAP when there is no AU. instruments: true adds instruments (for MIDI chains), listed first.",
                inputSchema: Schema.object([
                    "query": Schema.string("Search by name, vendor, category"),
                    "format": Self.formatSchema,
                    "instruments": Schema.bool("Include instruments (for MIDI chains)"),
                    "limit": Schema.number("How many to return, 50 by default"),
                ]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                let found = self.effects(args["query"]?.stringValue ?? "", instruments: args["instruments"]?.boolValue ?? false, format: try Self.format(args))
                let limit = Int(args["limit"]?.doubleValue ?? 50)
                return .object([
                    "total": .number(Double(found.count)),
                    "plugins": .array(found.prefix(max(1, limit)).map { entry in
                        .object(["name": .string(entry.name), "vendor": .string(entry.vendor), "format": .string(entry.format.rawValue), "category": .string(entry.category ?? ""),
                                 "kind": .string(entry.isInstrument ? "instrument" : "effect")])
                    }),
                ])
            },
            MCPTool(
                name: "add_cpu_plugin",
                title: "Add a plugin to a CPU chain",
                description: "Puts an Audio Unit, VST3 or CLAP plugin into the chain: at the end or at position (1 — first). plugin — a name from list_cpu_plugins, optionally with the vendor. If it is installed in several formats, AU is taken first, then VST3, then CLAP; format picks another one. A MIDI chain also takes instruments: put the instrument first, effects after it.",
                inputSchema: Schema.object([
                    "chain": Self.chainSchema,
                    "plugin": Schema.string("Plugin name, e.g. \"TONE3000\" or \"FabFilter: Pro-Q 4\""),
                    "format": Self.formatSchema,
                    "position": Schema.number("Position in the chain, starting at 1"),
                ], required: ["chain", "plugin"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.addPlugin(args, client: client) },
            MCPTool(
                name: "remove_cpu_plugin",
                title: "Remove a plugin from a CPU chain",
                description: "Removes the plugin from the chain. plugin — an id from get_cpu_chains or a name.",
                inputSchema: Schema.object(["chain": Self.chainSchema, "plugin": Self.pluginSchema], required: ["chain", "plugin"]),
                readOnly: false
            ) { [unowned self] args, client in
                let (chain, slot) = try self.plugin(args)
                return try self.perform(tool: "remove_cpu_plugin", summary: "CPU \(chain.name): remove \(slot.name)", chain: chain.id, client: client) {
                    self.host.removePlugin(slot.id)
                    return ["removed": .string(slot.name)]
                }
            },
            MCPTool(
                name: "get_cpu_plugin",
                title: "CPU plugin parameters",
                description: "Plugin parameters: id, name, value in its units, range, units, options for stepped ones. In VST3 plugins the values often go from 0 to 1, and text shows what they mean. Many plugins don't expose everything here — the rest is only in their window.",
                inputSchema: Schema.object([
                    "chain": Self.chainSchema,
                    "plugin": Self.pluginSchema,
                    "query": Schema.string("Only parameters whose name contains this"),
                ], required: ["chain", "plugin"]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                let (_, slot) = try self.plugin(args)
                let hosted = try await self.hosted(slot)
                let query = args["query"]?.stringValue?.lowercased() ?? ""
                let parameters = hosted.parameters.filter { query.isEmpty || $0.displayName.lowercased().contains(query) }
                return .object([
                    "plugin": .string(slot.name),
                    "format": .string(slot.format.rawValue),
                    "bypass": .bool(slot.bypass),
                    "latency_ms": .number(Self.round(hosted.latency * 1000)),
                    "parameters": .array(parameters.prefix(300).map(Self.describe)),
                ])
            },
            MCPTool(
                name: "set_cpu_plugin",
                title: "CPU plugin: bypass and parameters",
                description: "bypass — bypass the plugin. parameters — {parameter id or name: value}; a number is in the parameter's units (as value in get_cpu_plugin), text is an option of a stepped parameter or, in VST3 and CLAP plugins, a value as in text (\"-12 dB\").",
                inputSchema: Schema.object([
                    "chain": Self.chainSchema,
                    "plugin": Self.pluginSchema,
                    "bypass": Schema.bool("Bypass the plugin"),
                    "parameters": .object([
                        "type": .string("object"),
                        "additionalProperties": .object(["type": .array([.string("number"), .string("string")])]),
                    ]),
                ], required: ["chain", "plugin"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setPlugin(args, client: client) },
            MCPTool(
                name: "open_cpu_plugin_window",
                title: "Show CPU plugin",
                description: "Opens the native window of a third-party plugin for the user.",
                inputSchema: Schema.object(["chain": Self.chainSchema, "plugin": Self.pluginSchema], required: ["chain", "plugin"]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                let (chain, slot) = try self.plugin(args)
                _ = try await self.hosted(slot)
                guard let open = self.openPluginWindow else { throw ToolError("Plugin windows are unavailable.") }
                open(slot.id)
                return .object(["ok": .bool(true), "opened": .string("\(chain.name) · \(slot.name)")])
            },
        ]
    }

    static let chainSchema: JSONValue = .object([
        "type": .string("string"),
        "description": .string("Chain name from get_cpu_chains (e.g. \"ANALOG 1\") or its id"),
    ])

    static let pluginSchema: JSONValue = .object([
        "type": .array([.string("string"), .string("integer")]),
        "description": .string("Plugin in the chain: id, name or number (starting at 1)"),
    ])

    // MARK: - Snapshot

    func snapshot() -> JSONValue {
        let device = host.apollo
        var result: [String: JSONValue] = [
            "enabled": .bool(host.isEnabled),
            "running": .bool(host.isRunning),
            "buffer_frames": .number(Double(host.settings.bufferFrames)),
            "cpu_load": .number(Self.round(host.load * 100)),
            "overloads": .number(Double(host.overloads)),
        ]
        if case .failed(let reason) = host.state { result["error"] = .string(reason) }
        result["apollo_connected"] = .bool(host.apollo != nil)
        if let playing = host.device { result["plays_on"] = .string(playing.name) }
        if let device {
            result["device_inputs"] = .array(device.inputChannels.map { .string(Self.shortName($0)) })
            result["device_outputs"] = .array(device.outputChannels.map(JSONValue.string))
        }
        result["midi_sources"] = .array(MIDIInput.sources().map { .string($0.name) })
        result["chains"] = .array(host.chains.map { chain in
            var item: [String: JSONValue] = [
                "id": .string(chain.id.uuidString),
                "name": .string(chain.name),
                "input": .string(chain.midi.map { "MIDI: " + host.midiLabel($0) } ?? host.channelLabel(chain.inputs, output: false)),
                "output": .string(host.outputLabel(chain)),
                "output_active": Self.outputActive(chain.outputs, host: host, mixer: mixer).map(JSONValue.bool) ?? .null,
                "enabled": .bool(chain.enabled),
                "waits_for_apollo": .bool(host.waitsForApollo(chain)),
                "gain_db": .number(Self.round(chain.gainDB)),
                "plugins": .array(chain.plugins.enumerated().map { index, slot in
                    var plugin: [String: JSONValue] = [
                        "position": .number(Double(index + 1)),
                        "id": .string(slot.id.uuidString),
                        "name": .string(slot.name),
                        "vendor": .string(slot.vendor),
                        "format": .string(slot.format.rawValue),
                        "bypass": .bool(slot.bypass),
                        "loaded": .bool(host.hosted(slot.id) != nil),
                    ]
                    if let error = host.pluginErrors[slot.id] { plugin["error"] = .string(error) }
                    return .object(plugin)
                }),
            ]
            if let midi = chain.midi {
                var info: [String: JSONValue] = [
                    "device": .string(midi.device == nil ? "all" : (midi.deviceName ?? "")),
                    "connected": .bool(host.midiSourceConnected(midi)),
                ]
                info["channel"] = midi.channel.map { .number(Double($0)) } ?? .string("all")
                item["midi"] = .object(info)
            }
            if let latency = host.latencyMS(chain.id) { item["latency_ms"] = .number(Self.round(latency)) }
            if let peaks = host.peaks[chain.id] { item["peak_db"] = .array(peaks.map { .number(Self.round(Self.dB($0))) }) }
            return .object(item)
        })
        return .object(result)
    }

    // MARK: - Actions

    private func createChain(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard let device = host.apollo else { return try createChainWithoutApollo(args, client: client) }
        let inputName = args["input"]?.stringValue
        let midiName = args["midi"]?.stringValue
        guard (inputName == nil) != (midiName == nil) else { throw ToolError("Pass either input (an Apollo input) or midi (a MIDI device).") }
        var inputs: [Int] = []
        var midi: HostMIDISource?
        let sourceLabel: String
        if let midiName {
            let source = try midiDevice(midiName)
            midi = HostMIDISource(device: source?.id, deviceName: source?.name,
                                  channel: try args["midi_channel"]?.doubleValue.map(Self.midiChannel) ?? nil)
            sourceLabel = "MIDI " + host.midiLabel(midi!)
        } else {
            let inputName = inputName ?? ""
            guard let input = Self.channelIndex(inputName, in: device.inputChannels) else {
                throw ToolError("Input “\(inputName)” not found. Inputs: " + device.inputChannels.map(Self.shortName).joined(separator: ", "))
            }
            let stereo = args["stereo"]?.boolValue ?? false
            if stereo, input + 1 >= device.inputChannels.count { throw ToolError("Stereo needs an input with a neighbor on the right.") }
            inputs = stereo ? [input, input + 1] : [input]
            sourceLabel = Self.shortName(device.inputChannels[input])
        }

        let output: Int
        if let name = args["output"]?.stringValue {
            guard let index = Self.channelIndex(name, in: device.outputChannels), index + 1 < device.outputChannels.count else {
                throw ToolError("Output “\(name)” not found. Outputs: " + device.outputChannels.joined(separator: ", "))
            }
            output = index
        } else {
            // First a pair whose mixer strip is enabled: sound sent to a disabled one goes nowhere.
            let used = Set(host.chains.flatMap(\.outputs))
            let virtual = device.outputChannels.indices.filter { device.outputChannels[$0].hasPrefix("VIRTUAL") }
            let free = stride(from: virtual.first ?? 0, through: (virtual.last ?? 0) - 1, by: 2)
                .filter { virtual.contains($0) && !used.contains($0) && !used.contains($0 + 1) }
            guard let pick = Self.activeFreeVirtualPairs(host: host, mixer: mixer).first ?? free.first else {
                throw ToolError("There are no free VIRTUAL pairs: specify output or delete a chain.")
            }
            output = pick
        }
        let outputs = [output, output + 1]
        if let clash = host.chains.first(where: { !Set($0.outputs).isDisjoint(with: outputs) }) {
            throw ToolError("Output \(device.outputChannels[output]) is already used by the chain “\(clash.name)”.")
        }
        let name = args["name"]?.stringValue ?? (midi.map { $0.deviceName ?? "MIDI" } ?? sourceLabel)
        let summary = "CPU: new chain \(name) (\(sourceLabel) → \(device.outputChannels[output])/\(device.outputChannels[output + 1]))"
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: "create_cpu_chain", summary: summary, outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
        let id = Self.createChain(host: host, mixer: mixer, name: name, inputs: inputs, outputs: outputs, midi: midi)
        agent.record(AgentAction(client: client, tool: "create_cpu_chain", summary: summary), paths: [Self.touchPath(id)])
        var result: [String: JSONValue] = ["ok": .bool(true), "id": .string(id.uuidString), "name": .string(name),
                                           "mixer_strip": .string("VIRTUAL — strip \(device.outputChannels[output]) in the mixer")]
        if Self.outputActive(outputs, host: host, mixer: mixer) == false { result["warning"] = .string(Self.inactiveOutputHint) }
        if midi != nil { result["next"] = .string("Add an instrument: list_cpu_plugins instruments=true, then add_cpu_plugin.") }
        return .object(result)
    }

    /// Without the Apollo only a MIDI chain makes sense: it plays on the fallback output now
    /// and on VIRTUAL 1/2 once the Apollo is connected.
    private func createChainWithoutApollo(_ args: [String: JSONValue], client: String) throws -> JSONValue {
        guard let midiName = args["midi"]?.stringValue, args["input"] == nil else {
            throw ToolError("Apollo is not connected: audio chains need its inputs. A MIDI chain (midi) works without it and plays on the Mac's output.")
        }
        let source = try midiDevice(midiName)
        let midi = HostMIDISource(device: source?.id, deviceName: source?.name,
                                  channel: try args["midi_channel"]?.doubleValue.map(Self.midiChannel) ?? nil)
        let name = args["name"]?.stringValue ?? (midi.deviceName ?? "MIDI")
        let summary = "CPU: new chain \(name) (MIDI \(host.midiLabel(midi)))"
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: "create_cpu_chain", summary: summary, outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
        let id = Self.createChain(host: host, mixer: mixer, name: name, inputs: [], outputs: AudioHost.defaultOutputs, midi: midi)
        agent.record(AgentAction(client: client, tool: "create_cpu_chain", summary: summary), paths: [Self.touchPath(id)])
        return .object([
            "ok": .bool(true), "id": .string(id.uuidString), "name": .string(name),
            "plays_on": .string(host.device?.name ?? "the system output"),
            "note": .string("Apollo is not connected: the chain plays on the Mac's output and moves to VIRTUAL 1/2 when the Apollo is connected."),
            "next": .string("Add an instrument: list_cpu_plugins instruments=true, then add_cpu_plugin."),
        ])
    }

    /// A MIDI device by name; `nil` means all devices ("all", "any", "*").
    func midiDevice(_ name: String) throws -> MIDISourceInfo? {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        if ["all", "any", "*", ""].contains(wanted) { return nil }
        let sources = MIDIInput.sources()
        if let match = sources.first(where: { $0.name.lowercased() == wanted }) ?? sources.first(where: { $0.name.lowercased().contains(wanted) }) {
            return match
        }
        throw ToolError("MIDI device “\(name)” not found. " + (sources.isEmpty
            ? "No MIDI devices are connected: plug the keyboard into the Mac (USB, or a USB-MIDI adapter)."
            : "Devices: " + sources.map(\.name).joined(separator: ", ")))
    }

    /// 1…16 → that channel; 0 → all channels.
    static func midiChannel(_ value: Double) throws -> Int? {
        let channel = Int(value)
        if channel == 0 { return nil }
        guard (1...16).contains(channel) else { throw ToolError("midi_channel must be 1…16, or 0 for all channels.") }
        return channel
    }

    private func addPlugin(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let chain = try chain(args)
        guard let query = args["plugin"]?.stringValue, !query.isEmpty else { throw ToolError("plugin is required") }
        let format = try Self.format(args)
        guard let entry = findEffect(query, instruments: chain.isMIDI, format: format) else {
            let close = effects(query, instruments: chain.isMIDI).prefix(8).map { "\($0.vendor): \($0.name) (\($0.format.rawValue))" }
            let kind = (format.map { $0.rawValue + " " } ?? "") + (chain.isMIDI ? "instruments and effects" : "effects")
            throw ToolError("Plugin “\(query)” not found among the \(kind)." + (close.isEmpty ? "" : " Similar: " + close.joined(separator: ", ")))
        }
        let position = args["position"]?.doubleValue.map { max(0, Int($0) - 1) }
        let summary = "CPU \(chain.name): add \(entry.name)" + (entry.format == .au ? "" : " (\(entry.format.rawValue))")
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: "add_cpu_plugin", summary: summary, outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
        guard let id = await host.addPlugin(entry, to: chain.id, at: position) else {
            let reason = host.pluginErrors[chain.id] ?? "failed"
            agent.record(AgentAction(client: client, tool: "add_cpu_plugin", summary: summary, outcome: .failed(reason)))
            throw ToolError(reason)
        }
        if let error = host.pluginErrors[id] {
            agent.record(AgentAction(client: client, tool: "add_cpu_plugin", summary: summary, outcome: .failed(error)), paths: [Self.touchPath(chain.id)])
            throw ToolError("\(entry.name) was added but failed to load: \(error)")
        }
        agent.record(AgentAction(client: client, tool: "add_cpu_plugin", summary: summary), paths: [Self.touchPath(chain.id)])
        return .object(["ok": .bool(true), "id": .string(id.uuidString), "plugin": .string(entry.name), "format": .string(entry.format.rawValue), "loaded": .bool(host.hosted(id) != nil)])
    }

    private func setPlugin(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let (chain, slot) = try plugin(args)
        var labels: [String] = []
        var apply: [() -> Void] = []
        if let bypass = args["bypass"]?.boolValue {
            labels.append(bypass ? "bypassed" : "active")
            apply.append { self.host.setBypass(slot.id, bypass) }
        }
        if case .object(let requested)? = args["parameters"], !requested.isEmpty {
            let all = try await hosted(slot).parameters
            for (key, raw) in requested.sorted(by: { $0.key < $1.key }) {
                guard let parameter = Self.findParameter(key, in: all) else {
                    throw ToolError("\(slot.name) has no parameter “\(key)”. See get_cpu_plugin.")
                }
                let value = try Self.value(raw, for: parameter)
                labels.append("\(parameter.displayName) = \(Self.render(value, parameter))")
                apply.append { parameter.apply(value) }
            }
        }
        guard !apply.isEmpty else { throw ToolError("Nothing to change: pass bypass or parameters.") }
        return try perform(tool: "set_cpu_plugin", summary: "CPU \(chain.name) · \(slot.name): " + labels.joined(separator: ", "), chain: chain.id, client: client) {
            for step in apply { step() }
            self.host.captureStates()
            return ["applied": .array(labels.map(JSONValue.string))]
        }
    }

    func perform(tool: String, summary: String, chain: UUID, client: String, _ body: () throws -> [String: JSONValue]) throws -> JSONValue {
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: tool, summary: summary, outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
        do {
            var result = try body()
            agent.record(AgentAction(client: client, tool: tool, summary: summary), paths: [Self.touchPath(chain)])
            result["ok"] = .bool(true)
            return .object(result)
        } catch {
            agent.record(AgentAction(client: client, tool: tool, summary: summary, outcome: .failed("\(error)")))
            throw error
        }
    }

    // MARK: - Argument parsing

    func chain(_ args: [String: JSONValue]) throws -> HostChainConfig {
        guard let text = args["chain"]?.stringValue?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { throw ToolError("chain is required") }
        if let id = UUID(uuidString: text), let chain = host.chain(id) { return chain }
        let lowered = text.lowercased()
        if let chain = host.chains.first(where: { $0.name.lowercased() == lowered }) { return chain }
        let names = host.chains.map(\.name)
        throw ToolError("Chain “\(text)” not found. " + (names.isEmpty ? "There are no chains: create one with create_cpu_chain." : "Chains: " + names.joined(separator: ", ")))
    }

    func plugin(_ args: [String: JSONValue]) throws -> (HostChainConfig, HostPluginSlot) {
        let chain = try chain(args)
        guard let raw = args["plugin"] else { throw ToolError("plugin is required") }
        if let number = raw.doubleValue {
            let index = Int(number) - 1
            guard chain.plugins.indices.contains(index) else { throw ToolError("Chain \(chain.name) has no plugin #\(Int(number)).") }
            return (chain, chain.plugins[index])
        }
        let text = (raw.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        if let id = UUID(uuidString: text), let slot = chain.plugins.first(where: { $0.id == id }) { return (chain, slot) }
        if let number = Int(text), chain.plugins.indices.contains(number - 1) { return (chain, chain.plugins[number - 1]) }
        let lowered = text.lowercased()
        if let slot = chain.plugins.first(where: { $0.name.lowercased() == lowered }) ?? chain.plugins.first(where: { $0.name.lowercased().contains(lowered) }) {
            return (chain, slot)
        }
        throw ToolError("Chain \(chain.name) has no “\(text)”. Plugins: " + chain.plugins.map(\.name).joined(separator: ", "))
    }

    private func hosted(_ slot: HostPluginSlot) async throws -> any HostedPlugin {
        guard let plugin = await host.load(slot.id) else {
            throw ToolError(host.pluginErrors[slot.id].map { "\(slot.name) is not loaded: \($0)" } ?? "\(slot.name) is not loaded: the host is off.")
        }
        return plugin
    }

    static let formatSchema: JSONValue = .object([
        "type": .string("string"),
        "enum": .array(cpuFormats.map { .string($0.rawValue) }),
        "description": .string("Plugin format; any by default"),
    ])

    /// What the CPU host loads, in the order of preference when a plugin is installed in several formats.
    static let cpuFormats: [PluginFormat] = [.au, .vst3, .clap]

    static func format(_ args: [String: JSONValue]) throws -> PluginFormat? {
        guard let text = args["format"]?.stringValue, !text.isEmpty else { return nil }
        guard let format = cpuFormats.first(where: { $0.rawValue == text.uppercased() }) else {
            throw ToolError("format must be one of: " + cpuFormats.map(\.rawValue).joined(separator: ", "))
        }
        return format
    }

    func effects(_ query: String, instruments: Bool = false, format: PluginFormat? = nil) -> [PluginEntry] {
        Self.cpuPlugins(catalog, query: query, instruments: instruments, format: format)
    }

    /// Plugins a CPU chain can take: effects, and with `instruments` also instruments (listed first).
    /// UAD is left out: it has the Apollo slots.
    public static func cpuPlugins(_ catalog: PluginCatalog, query: String, instruments: Bool, format: PluginFormat? = nil) -> [PluginEntry] {
        let found = catalog.search(query, formats: format.map { [$0] } ?? Set(cpuFormats)).filter {
            ($0.isAudioEffect || (instruments && $0.isInstrument)) && !$0.isUniversalAudio
        }
        guard instruments else { return found }
        return found.filter(\.isInstrument) + found.filter { !$0.isInstrument }
    }

    func findEffect(_ query: String, instruments: Bool = false, format: PluginFormat? = nil) -> PluginEntry? {
        let lowered = query.lowercased().trimmingCharacters(in: .whitespaces)
        let full = { (entry: PluginEntry) in "\(entry.vendor): \(entry.name)".lowercased() }
        let exact = effects("", instruments: instruments, format: format).filter { $0.name.lowercased() == lowered || full($0) == lowered }
        let candidates = exact.isEmpty ? effects(query, instruments: instruments, format: format) : exact
        guard let first = candidates.first else { return nil }
        // The same plugin in the preferred format; the search order decides between different plugins.
        return Self.cpuFormats.lazy.compactMap { format in
            candidates.first { $0.format == format && $0.name.lowercased() == first.name.lowercased() }
        }.first ?? first
    }

    static func channelIndex(_ name: String, in channels: [String]) -> Int? {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        return channels.firstIndex { $0.lowercased() == wanted || shortName($0).lowercased() == wanted }
            ?? channels.firstIndex { $0.lowercased().replacingOccurrences(of: " ", with: "") == wanted.replacingOccurrences(of: " ", with: "") }
    }

    // MARK: - Plugin parameters

    static func findParameter(_ key: String, in parameters: [any HostParameter]) -> (any HostParameter)? {
        let lowered = key.lowercased()
        return parameters.first { $0.identifier.lowercased() == lowered }
            ?? parameters.first { $0.displayName.lowercased() == lowered }
            ?? UInt64(key).flatMap { address in parameters.first { $0.address == address } }
            ?? parameters.first { $0.displayName.lowercased().contains(lowered) }
    }

    static func value(_ raw: JSONValue, for parameter: any HostParameter) throws -> Float {
        func clamp(_ number: Double) -> Float { min(parameter.maxValue, max(parameter.minValue, Float(number))) }
        if let number = raw.doubleValue { return clamp(number) }
        if let text = raw.stringValue {
            if let strings = parameter.valueStrings,
               let index = strings.firstIndex(where: { $0.lowercased() == text.lowercased() }) {
                return parameter.value(ofOption: index)
            }
            if let number = Double(text) { return clamp(number) }
            if let strings = parameter.valueStrings {
                throw ToolError("\(parameter.displayName): no option “\(text)”. Options: " + strings.joined(separator: ", "))
            }
            if let value = parameter.parse(text) { return clamp(Double(value)) }
        }
        throw ToolError("\(parameter.displayName): a number \(parameter.minValue)…\(parameter.maxValue) is required")
    }

    static func describe(_ parameter: any HostParameter) -> JSONValue {
        // VST3 parameters often go from 0 to 1: two decimals would be too coarse there.
        let fine = parameter.maxValue - parameter.minValue <= 2
        func number(_ value: Float) -> JSONValue { .number(fine ? (Double(value) * 10_000).rounded() / 10_000 : round(Double(value))) }
        let value = parameter.currentValue
        var item: [String: JSONValue] = [
            "id": .string(parameter.identifier),
            "name": .string(parameter.displayName),
            "value": number(value),
            "min": number(parameter.minValue),
            "max": number(parameter.maxValue),
            "text": .string(render(value, parameter)),
        ]
        if let unit = parameter.unitName, !unit.isEmpty { item["unit"] = .string(unit) }
        if let strings = parameter.valueStrings, !strings.isEmpty { item["choices"] = .array(strings.map(JSONValue.string)) }
        if !parameter.isWritable { item["readonly"] = .bool(true) }
        return .object(item)
    }

    public static func render(_ value: Float, _ parameter: any HostParameter) -> String {
        let text = parameter.text(for: value)
        guard !text.isEmpty else { return String(format: "%.3g", value) }
        // Some plugins already put the unit into the text.
        guard let unit = parameter.unitName, !unit.isEmpty, !text.hasSuffix(unit) else { return text }
        return "\(text) \(unit)"
    }

    static func dB(_ amplitude: Float) -> Double {
        amplitude > 0 ? max(-120, 20 * log10(Double(amplitude))) : -120
    }

    static func round(_ value: Double) -> Double { (value * 100).rounded() / 100 }
}
