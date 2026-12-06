import Foundation

/// MCP tools for the mixer. Every write goes through `AgentControl`:
/// access check, confirmation of dangerous actions, the log and highlighting in the UI.
@MainActor
public final class MixerToolbox {
    public let mixer: MixerState
    public let catalog: PluginCatalog
    /// The app opens a plugin window by slot path. The core has no windows — only a request.
    public var openPluginWindow: (@MainActor (String) -> Void)?

    public init(mixer: MixerState, catalog: PluginCatalog) {
        self.mixer = mixer
        self.catalog = catalog
    }

    var agent: AgentControl { mixer.agent }
    static let device = "/devices/0"

    public static let instructions = """
    Apollo Mixer controls a Universal Audio Apollo audio interface through the UA Mixer Engine. \
    Start with get_mixer_state: it has strip names (channel), current values and plugin slots. \
    Levels are in dB, pan goes from -1 (left) to 1 (right). The user sees in the app what you are doing \
    and can take control back: then writes return an error, reads still work. \
    Enabling 48V, changing the sample rate/clock and abruptly raising the monitor volume require human confirmation in the app window. \
    Only UAD plugins go into the Apollo slots. Third-party Audio Units run on the Mac's CPU in CPU chains \
    (get_cpu_chains, create_cpu_chain, add_cpu_plugin, set_cpu_plugin): Apollo input → plugins → a VIRTUAL pair \
    that arrives in the mixer as its own strip. VST3/CLAP-only plugins aren't supported yet. \
    Headphone and LINE 3/4 mixes (cue): get_output_mix and set_output_mix; source MIX — the output listens to the main mix, \
    CUE — its own mix built from sends. ALT monitors: set_alt_monitor.
    """

    public func register(on server: MCPServer) {
        server.instructions = Self.instructions
        for tool in tools() { server.register(tool) }
    }

    // MARK: - Tool list

    func tools() -> [MCPTool] {
        [
            MCPTool(
                name: "get_mixer_state",
                title: "Mixer state",
                description: "A snapshot of the mixer: input strips (preamp, fader, pan, mute/solo, sends, inserts), AUX, monitor and global settings.",
                inputSchema: Schema.object([:]),
                readOnly: true
            ) { [unowned self] _, client in
                self.agent.noteRead(client: client)
                return try self.requireConnected { self.stateSnapshot() }
            },
            MCPTool(
                name: "get_meters",
                title: "Levels",
                description: "Current meter levels in dBFS (−77…0) for the input strips and the monitor, with peak and clip.",
                inputSchema: Schema.object([:]),
                readOnly: true
            ) { [unowned self] _, client in
                self.agent.noteRead(client: client)
                return try self.requireConnected { self.meterSnapshot() }
            },
            MCPTool(
                name: "set_preamp",
                title: "Preamp",
                description: "Strip preamp settings: gain_db, pad, phase (polarity flip), low_cut, phantom_48v, input_type (mic|line). Pass only what you change.",
                inputSchema: Schema.object([
                    "channel": Schema.channel,
                    "gain_db": Schema.number("Preamp gain, dB"),
                    "pad": Schema.bool("Pad −20 dB"),
                    "phase": Schema.bool("Polarity flip"),
                    "low_cut": Schema.bool("Low Cut 75 Hz"),
                    "phantom_48v": Schema.bool("Phantom power. Enabling requires human confirmation."),
                    "input_type": Schema.enumeration(["mic", "line"], "Input type"),
                ], required: ["channel"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setPreamp(args, client: client) },
            MCPTool(
                name: "set_channel",
                title: "Strip",
                description: "Fader (fader_db, −144…12), pan (−1…1), mute, solo and the strip's sends: sends — an object {\"AUX 1\": -10, \"HP\": -6} in dB. Also: name — rename (an empty string means the factory name), hidden — hide the strip from the mixer, color — the strip color.",
                inputSchema: Schema.object([
                    "channel": Schema.channel,
                    "name": Schema.string("New strip name. An empty string restores the factory one"),
                    "hidden": Schema.bool("Hide the strip in the mixer (as in Console)"),
                    "color": Schema.enumeration(["none"] + StripColor.allCases.map(\.rawValue), "Strip color, none — no color"),
                    "fader_db": Schema.number("Fader level, dB. 0 is nominal, −144 is silence"),
                    "pan": Schema.number("−1 left … 1 right"),
                    "mute": Schema.bool("Mute"),
                    "solo": Schema.bool("Solo"),
                    "sends": .object([
                        "type": .string("object"),
                        "description": .string("Sends by name: AUX 1, AUX 2, HP, LINE 3-4. The value is in dB."),
                        "additionalProperties": .object(["type": .string("number")]),
                    ]),
                ], required: ["channel"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setChannel(args, client: client) },
            MCPTool(
                name: "set_monitor",
                title: "Monitor",
                description: "Monitor output: level_db (−96…0), mute, dim, mono, headphone_mono. Headphone volume is only on the hardware knob.",
                inputSchema: Schema.object([
                    "level_db": Schema.number("Monitor volume, dB. Raising by more than 10 dB requires confirmation."),
                    "mute": Schema.bool("Mute the monitors"),
                    "dim": Schema.bool("Dim"),
                    "mono": Schema.bool("Mono on the monitors"),
                    "headphone_mono": Schema.bool("Mono in the headphones"),
                ]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setMonitor(args, client: client) },
            MCPTool(
                name: "set_aux",
                title: "AUX",
                description: "AUX return: fader_db, mute, mono, post_fader (sends after the fader).",
                inputSchema: Schema.object([
                    "aux": .object(["type": .array([.string("integer"), .string("string")]), "description": .string("1, 2 or \"AUX 1\"")]),
                    "fader_db": Schema.number("Return level, dB"),
                    "mute": Schema.bool("Mute"),
                    "mono": Schema.bool("Mono"),
                    "post_fader": Schema.bool("Sends after the fader"),
                ], required: ["aux"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setAux(args, client: client) },
            MCPTool(
                name: "set_talkback",
                title: "Talkback",
                description: "The Apollo's built-in talkback microphone (the TALK button). talk — turn the microphone on/off (while talkback is on, the Engine itself turns on the monitor DIM). level_db — the talkback strip fader, mute, sends — where talkback goes: {\"HP\": -6, \"LINE 3-4\": -144} in dB. TALK on means an open microphone in the headphones; don't leave it on unless asked.",
                inputSchema: Schema.object([
                    "talk": Schema.bool("TALK: talkback microphone on/off"),
                    "level_db": Schema.number("Talkback strip level, dB (−144…12)"),
                    "mute": Schema.bool("Mute the talkback strip"),
                    "sends": .object([
                        "type": .string("object"),
                        "description": .string("Talkback sends by name: HP, LINE 3-4, AUX 1, AUX 2. The value is in dB, −144 means off."),
                        "additionalProperties": .object(["type": .string("number")]),
                    ]),
                ]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setTalkback(args, client: client) },
            MCPTool(
                name: "set_insert_print",
                title: "Insert REC/MON",
                description: "Whether the strip's UAD inserts are printed to the recording: mode=rec — plugins are recorded into the DAW, mode=mon — plugins are in monitoring only, the DAW gets the dry signal. channel — a strip or \"all\" for all of them (Console's global switch). The Unison preamp is always printed.",
                inputSchema: Schema.object([
                    "channel": .object(["type": .array([.string("integer"), .string("string")]), "description": .string("Strip (name or index) or \"all\"")]),
                    "mode": Schema.enumeration(["rec", "mon"], "rec — print the inserts, mon — monitoring only"),
                ], required: ["channel", "mode"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setInsertPrint(args, client: client) },
            MCPTool(
                name: "list_plugins",
                title: "Plugin catalog",
                description: "All plugins on the computer: UAD (from the Engine, with license and Unison) and third-party AU/VST3/VST/CLAP. Third-party AUs go into CPU chains (add_cpu_plugin), not into the Apollo slots.",
                inputSchema: Schema.object([
                    "query": Schema.string("Search by name, vendor, category"),
                    "format": Schema.enumeration(PluginFormat.allCases.map(\.rawValue), "This format only"),
                    "usable_only": Schema.bool("Only UAD plugins that can be loaded now (owned or in demo)"),
                    "unison_only": Schema.bool("Unison preamps only"),
                    "limit": Schema.number("How many to return, 50 by default"),
                ]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                return await self.listPlugins(args)
            },
            MCPTool(
                name: "get_inserts",
                title: "Strip inserts",
                description: "The strip's plugin slots (1–4 and unison) with parameters: name, value as text, normalized 0…1, options for stepped ones.",
                inputSchema: Schema.object(["channel": Schema.channel], required: ["channel"]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                return try self.inserts(args)
            },
            MCPTool(
                name: "open_plugin_window",
                title: "Show plugin",
                description: "Opens the plugin window from a slot (all parameters) for the user. slot: 1–4 or \"unison\".",
                inputSchema: Schema.object(["channel": Schema.channel, "slot": Schema.slot], required: ["channel", "slot"]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                let index = try self.channel(args)
                let (effect, label, _) = try self.slot(args, channel: index)
                let plugin = Self.pluginName(self.mixer.string(effect + "/EffectName"))
                guard !plugin.isEmpty else { throw ToolError("Slot \(label) is empty.") }
                guard let open = self.openPluginWindow else { throw ToolError("Plugin windows are unavailable.") }
                open(effect)
                return .object(["ok": .bool(true), "opened": .string("\(self.mixer.inputName(index)) · \(plugin)")])
            },
            MCPTool(
                name: "load_plugin",
                title: "Insert a plugin",
                description: "Puts a UAD plugin into a strip slot. slot: 1–4 or \"unison\" (Unison plugins only). plugin — a name from list_plugins. A plugin with no license and no demo isn't loaded.",
                inputSchema: Schema.object([
                    "channel": Schema.channel,
                    "slot": Schema.slot,
                    "plugin": Schema.string("UAD plugin name, e.g. \"Pultec EQP-1A Legacy\""),
                ], required: ["channel", "slot", "plugin"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.loadPlugin(args, client: client) },
            MCPTool(
                name: "unload_plugin",
                title: "Remove a plugin",
                description: "Frees a strip slot. slot: 1–4 or \"unison\".",
                inputSchema: Schema.object(["channel": Schema.channel, "slot": Schema.slot], required: ["channel", "slot"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.unloadPlugin(args, client: client) },
            MCPTool(
                name: "set_plugin",
                title: "Plugin: power and parameters",
                description: "power — slot on/off. parameters — an object {parameter name or number: value}; the value is normalized 0…1 or the text of an option for stepped ones (e.g. \"Large Hall\").",
                inputSchema: Schema.object([
                    "channel": Schema.channel,
                    "slot": Schema.slot,
                    "power": Schema.bool("Slot power"),
                    "parameters": .object([
                        "type": .string("object"),
                        "additionalProperties": .object(["type": .array([.string("number"), .string("string")])]),
                    ]),
                ], required: ["channel", "slot"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setPlugin(args, client: client) },
            MCPTool(
                name: "set_setting",
                title: "Global settings",
                description: "Engine settings: MaxDelayComp (Off|Short|Medium|Medium-Long|Long — monitoring latency for plugins), ClipHold, PeakHold, PostFaderMetering, SampleRate, ClockSource. Device: DeviceName (the name), DigitalInput (S/PDIF|ADAT — changes the set of inputs), MonitorPlus20dBu (true — monitor output at +20 dBu), Line34Plus4dBu (true — LINE 3/4 at +4 dBu), Line2GainBypass (true — Line Input Gain of ANALOG 2 in BYPASS). The sample rate, clock and DigitalInput require confirmation.",
                inputSchema: Schema.object([
                    "name": Schema.enumeration(Self.settingNames, "Setting"),
                    "value": .object(["type": .array([.string("string"), .string("number"), .string("boolean")])]),
                ], required: ["name", "value"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setSetting(args, client: client) },
            MCPTool(
                name: "get_property",
                title: "Engine property",
                description: "Raw Engine properties by path prefix, e.g. /devices/0/inputs/0/preamps/0. For debugging and for what the other tools don't cover.",
                inputSchema: Schema.object(["path": Schema.string("Property or node path")], required: ["path"]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                return try self.getProperty(args)
            },
            MCPTool(
                name: "set_property",
                title: "Write an Engine property",
                description: "A raw property write under /devices/0 (the path without /value). continuous=true for knobs and faders. 48V through this tool also requires confirmation.",
                inputSchema: Schema.object([
                    "path": Schema.string("Property path, e.g. /devices/0/inputs/0/Pan"),
                    "value": .object(["type": .array([.string("string"), .string("number"), .string("boolean")])]),
                    "continuous": Schema.bool("A continuous knob (context_type=main)"),
                ], required: ["path", "value"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setProperty(args, client: client) },
        ] + outputMixTools()
    }

    // MARK: - Reading

    func requireConnected(_ body: () throws -> JSONValue) throws -> JSONValue {
        guard mixer.connection == .connected else { throw ToolError("No connection to the UA Mixer Engine (\(mixer.connection)).") }
        return try body()
    }

    func stateSnapshot() -> JSONValue {
        let d = Self.device
        var inputs: [JSONValue] = []
        for index in mixer.visibleInputs {
            let base = "\(d)/inputs/\(index)"
            var strip: [String: JSONValue] = [
                "channel": .string(mixer.inputName(index)),
                "index": .number(Double(index)),
                "stereo": .bool(mixer.bool(base + "/Stereo")),
                "fader_db": round(mixer.double(base + "/FaderLevel")),
                "pan": round(mixer.double(base + "/Pan"), places: 2),
                "mute": .bool(mixer.bool(base + "/Mute")),
                "solo": .bool(mixer.bool(base + "/Solo")),
                "latency_samples": round(mixer.double(base + "/Latency"), places: 0),
                "hidden": .bool(mixer.isHidden(index)),
            ]
            if let color = mixer.looks.color(of: base) { strip["color"] = .string(color.rawValue) }
            let preamp = base + "/preamps/0"
            if mixer.has(preamp + "/Gain") {
                strip["preamp"] = .object([
                    "gain_db": round(mixer.double(preamp + "/Gain")),
                    "input_type": .string(mixer.string(base + "/IOType") == "Line" ? "line" : "mic"),
                    "hi_z": .bool(mixer.bool(preamp + "/HiZ")),
                    "pad": .bool(mixer.bool(preamp + "/Pad")),
                    "phase": .bool(mixer.bool(preamp + "/Phase")),
                    "low_cut": .bool(mixer.bool(preamp + "/LowCut")),
                    "phantom_48v": .bool(mixer.bool(preamp + "/48V")),
                    "unison": .string(Self.pluginName(mixer.string(preamp + "/effects/0/EffectName"))),
                ])
            }
            var sends: [String: JSONValue] = [:]
            for send in mixer.childIndices(of: base + "/sends") {
                let sendBase = base + "/sends/\(send)"
                guard let name = mixer.string(sendBase + "/Name"), !name.hasPrefix("CUE ") else { continue }
                sends[name] = round(mixer.double(sendBase + "/Gain"))
            }
            if !sends.isEmpty { strip["sends_db"] = .object(sends) }
            strip["inserts"] = .array(insertSlots(base).map { slot in
                .object([
                    "slot": .number(Double(slot + 1)),
                    "plugin": .string(Self.pluginName(mixer.string(base + "/effects/\(slot)/EffectName"))),
                    "power": .bool(mixer.bool(base + "/effects/\(slot)/Power")),
                ])
            })
            if let print = mixer.insertPrint(index) { strip["inserts_print"] = .string(print.rawValue) }
            inputs.append(.object(strip))
        }

        let auxs: [JSONValue] = mixer.childIndices(of: "\(d)/auxs").map { index in
            let base = "\(d)/auxs/\(index)"
            return .object([
                "aux": .string(mixer.string(base + "/Name") ?? "AUX \(index + 1)"),
                "fader_db": round(mixer.double(base + "/FaderLevel")),
                "mute": .bool(mixer.bool(base + "/Mute")),
                "mono": .bool(mixer.bool(base + "/MixToMono")),
                "post_fader": .bool(mixer.bool(base + "/SendPostFader")),
            ])
        }

        let monitor = "\(d)/outputs/4"
        return .object([
            "device": .string(mixer.string("\(d)/DeviceName") ?? "Apollo"),
            "inputs": .array(inputs),
            "auxs": .array(auxs),
            "monitor": .object([
                "level_db": round(mixer.double(monitor + "/CRMonitorLevel")),
                "mute": .bool(mixer.bool(monitor + "/Mute")),
                "dim": .bool(mixer.bool(monitor + "/DimOn")),
                "mono": .bool(mixer.bool(monitor + "/MixToMono")),
                "headphone_mono": .bool(mixer.bool("\(d)/outputs/0/MixToMono")),
                "selected": .string(AltMonitors.label(mixer.altMonitors.selection)),
            ]),
            "output_mixes": .array(mixer.outputMixes.map { mix in
                .object(["output": .string(mix.name), "source": .string(mixer.source(of: mix).title)])
            }),
            "settings": .object([
                "sample_rate": mixer.value("/SampleRate") ?? .null,
                "clock_source": mixer.value("/ClockSource") ?? .null,
                "clock_locked": .bool(mixer.bool("/ClockLocked")),
                "delay_compensation": mixer.value("/MaxDelayComp") ?? .null,
                "dsp_load_percent": round(mixer.double("/TotalDSPLoad"), places: 0),
                "post_fader_metering": .bool(mixer.bool("/PostFaderMetering")),
                "clip_hold": mixer.value("/ClipHold") ?? .null,
                "peak_hold": mixer.value("/PeakHold") ?? .null,
            ].merging(Self.deviceSettings.compactMap { setting in
                guard let value = mixer.value(setting.path) else { return nil }
                if setting.boolInverted == true { return (setting.name, .bool(!(value.boolValue ?? false))) }
                return (setting.name, value)
            }, uniquingKeysWith: { a, _ in a })),
            "inserts_print_all": .string(mixer.globalInsertPrint.rawValue),
            "talkback": talkbackSnapshot(),
            "ai_access": .string(agent.access == .allowed ? "allowed" : "paused"),
        ])
    }

    func talkbackSnapshot() -> JSONValue {
        guard let input = mixer.talkbackInput else { return .null }
        let base = "\(Self.device)/inputs/\(input)"
        var sends: [String: JSONValue] = [:]
        for send in mixer.talkbackSends() {
            sends[send.name] = round(mixer.double(base + "/sends/\(send.index)/Gain"))
        }
        return .object([
            "talk": .bool(mixer.talkbackOn),
            "level_db": round(mixer.double(base + "/FaderLevel")),
            "mute": .bool(mixer.bool(base + "/Mute")),
            "sends_db": .object(sends),
        ])
    }

    func meterSnapshot() -> JSONValue {
        let d = Self.device
        func meters(_ base: String) -> JSONValue {
            .array(mixer.meters.meterIndices(of: base).map { meter in
                let path = base + "/meters/\(meter)"
                return .object([
                    "level_db": round(mixer.meters.level(path + "/MeterLevel")),
                    "peak_db": round(mixer.meters.level(path + "/MeterPeakLevel")),
                    "clip": .bool(mixer.meters.clip(path + "/MeterClip")),
                ])
            })
        }
        var result: [String: JSONValue] = [:]
        for index in mixer.visibleInputs {
            result[mixer.inputName(index)] = meters("\(d)/inputs/\(index)")
        }
        result["MONITOR"] = meters("\(d)/outputs/4")
        return .object(result)
    }

    private func insertSlots(_ base: String) -> [Int] {
        mixer.childIndices(of: base + "/effects").filter { $0 < 4 }
    }

    func inserts(_ args: [String: JSONValue]) throws -> JSONValue {
        let index = try channel(args)
        let base = "\(Self.device)/inputs/\(index)"
        var slots: [JSONValue] = []
        var effectBases: [(String, String)] = insertSlots(base).map { (String($0 + 1), base + "/effects/\($0)") }
        let unison = base + "/preamps/0/effects/0"
        if mixer.has(unison + "/EffectName") { effectBases.append(("unison", unison)) }
        for (label, effect) in effectBases {
            let name = mixer.string(effect + "/EffectName") ?? ""
            var item: [String: JSONValue] = [
                "slot": .string(label),
                "plugin": .string(Self.pluginName(name)),
                "power": .bool(mixer.bool(effect + "/Power")),
            ]
            if !name.isEmpty {
                item["parameters"] = .array(mixer.childIndices(of: effect + "/parameters").map { param in
                    let p = effect + "/parameters/\(param)"
                    var entry: [String: JSONValue] = [
                        "index": .number(Double(param)),
                        "name": .string(mixer.string(p + "/Name") ?? ""),
                        "value": .string(mixer.string(p + "/StringValue") ?? ""),
                        "normalized": round(mixer.double(p + "/NormalizedValue"), places: 4),
                    ]
                    let choices = (mixer.info(p + "/StepValue")?.choiceValues ?? []).compactMap(\.stringValue)
                    if !choices.isEmpty { entry["choices"] = .array(choices.map(JSONValue.string)) }
                    return .object(entry)
                })
            }
            slots.append(.object(item))
        }
        return .object(["channel": .string(mixer.inputName(index)), "slots": .array(slots)])
    }

    func listPlugins(_ args: [String: JSONValue]) async -> JSONValue {
        if catalog.entries.isEmpty { await catalog.scan(session: mixer.connection == .connected ? mixer.session : nil) }
        var formats: Set<PluginFormat>?
        if let raw = args["format"]?.stringValue, let format = PluginFormat.allCases.first(where: { $0.rawValue.lowercased() == raw.lowercased() }) {
            formats = [format]
        }
        let found = catalog.search(
            args["query"]?.stringValue ?? "",
            formats: formats,
            usableOnly: args["usable_only"]?.boolValue ?? false,
            unisonOnly: args["unison_only"]?.boolValue ?? false
        )
        let limit = max(1, Int(args["limit"]?.doubleValue ?? 50))
        let items: [JSONValue] = found.prefix(limit).map { entry in
            var item: [String: JSONValue] = [
                "name": .string(entry.name),
                "vendor": .string(entry.vendor),
                "format": .string(entry.format.rawValue),
                "runs_on_apollo": .bool(entry.runsOnApolloDSP),
            ]
            if let category = entry.category { item["category"] = .string(category) }
            if let uad = entry.uad {
                item["unison"] = .bool(uad.unison)
                item["license"] = .string(uad.licenseText)
                item["usable"] = .bool(uad.isUsable)
            }
            return .object(item)
        }
        var counts: [String: JSONValue] = [:]
        for (format, count) in catalog.counts() { counts[format.rawValue] = .number(Double(count)) }
        return .object([
            "total_found": .number(Double(found.count)),
            "returned": .number(Double(items.count)),
            "catalog_counts": .object(counts),
            "plugins": .array(items),
        ])
    }

    func getProperty(_ args: [String: JSONValue]) throws -> JSONValue {
        guard var path = args["path"]?.stringValue, path.hasPrefix("/") else { throw ToolError("path must start with /") }
        if path.hasSuffix("/value") { path = String(path.dropLast(6)) }
        if let info = mixer.info(path) { return .object([path: info.value]) }
        let prefix = path.hasSuffix("/") ? path : path + "/"
        let matches = mixer.properties.filter { $0.key.hasPrefix(prefix) }
        guard !matches.isEmpty else { throw ToolError("No properties at path \(path). The app mirrors /devices/0/inputs, outputs, auxs and the global settings.") }
        let limited = matches.keys.sorted().prefix(300)
        var result: [String: JSONValue] = [:]
        for key in limited { result[key] = matches[key]?.value }
        if matches.count > limited.count { result["_truncated"] = .number(Double(matches.count)) }
        return .object(result)
    }

    // MARK: - Writing

    private func setPreamp(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let index = try channel(args)
        let base = "\(Self.device)/inputs/\(index)"
        let preamp = base + "/preamps/0"
        guard mixer.has(preamp + "/Gain") else { throw ToolError("Strip \(mixer.inputName(index)) has no preamp.") }
        let name = mixer.inputName(index)
        var writes: [Write] = []
        if let type = args["input_type"]?.stringValue {
            guard ["mic", "line"].contains(type.lowercased()) else { throw ToolError("input_type: mic or line") }
            writes.append(Write(base + "/IOType", .string(type.lowercased() == "line" ? "Line" : "Mic"), label: "input \(type.uppercased())"))
        }
        if let gain = args["gain_db"]?.doubleValue {
            let info = mixer.info(preamp + "/Gain")
            let clamped = clamp(gain, info?.min ?? 10, info?.max ?? 65)
            writes.append(Write(preamp + "/Gain", .number(clamped), continuous: true, label: "gain \(Self.db(clamped))"))
        }
        for (key, prop, label) in [("pad", "Pad", "PAD"), ("phase", "Phase", "Ø"), ("low_cut", "LowCut", "Low Cut")] {
            if let on = args[key]?.boolValue { writes.append(Write(preamp + "/" + prop, .bool(on), label: "\(label) \(on ? "on" : "off")")) }
        }
        if let phantom = args["phantom_48v"]?.boolValue {
            if phantom, !mixer.bool(preamp + "/48V") {
                try await approve(client: client, title: "Enable 48V on \(name)?", detail: "The AI wants to apply phantom power. Ribbon microphones can be damaged; turn the monitors down.")
            }
            writes.append(Write(preamp + "/48V", .bool(phantom), label: "48V \(phantom ? "on" : "off")"))
        }
        return try await perform(writes, tool: "set_preamp", subject: name, client: client)
    }

    private func setChannel(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let index = try channel(args)
        let base = "\(Self.device)/inputs/\(index)"
        let name = mixer.inputName(index)
        var writes: [Write] = []
        if let fader = args["fader_db"]?.doubleValue {
            let value = clamp(fader, -144, 12)
            writes.append(Write(base + "/FaderLevel", .number(value), continuous: true, label: "fader \(Self.db(value))"))
        }
        if let pan = args["pan"]?.doubleValue {
            let value = clamp(pan, -1, 1)
            writes.append(Write(base + "/Pan", .number(value), continuous: true, label: "pan \(String(format: "%.2f", value))"))
        }
        if let mute = args["mute"]?.boolValue { writes.append(Write(base + "/Mute", .bool(mute), continuous: true, label: mute ? "mute" : "unmute")) }
        if let solo = args["solo"]?.boolValue { writes.append(Write(base + "/Solo", .bool(solo), continuous: true, label: solo ? "solo" : "solo off")) }
        if let newName = args["name"]?.stringValue {
            let path = mixer.inputNamePath(index)
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            let value: JSONValue = trimmed.isEmpty ? (mixer.info(path)?.defaultValue ?? .string(name)) : .string(trimmed)
            writes.append(Write(path, value, label: "name “\(value.stringValue ?? "")”"))
        }
        if let hidden = args["hidden"]?.boolValue {
            writes.append(Write(base + "/ChannelHidden", .bool(hidden), label: hidden ? "hidden" : "shown"))
        }
        var colorLabel: String?
        if let raw = args["color"]?.stringValue {
            let color = StripColor(rawValue: raw.lowercased())
            guard color != nil || raw.lowercased() == "none" else {
                throw ToolError("Colors: none, " + StripColor.allCases.map(\.rawValue).joined(separator: ", "))
            }
            if let refusal = agent.writeRefusal() { throw ToolError(refusal) }
            mixer.looks.setColor(color, of: base)
            colorLabel = "color \(color?.title.lowercased() ?? "none")"
            if writes.isEmpty, args["sends"] == nil {
                agent.record(AgentAction(client: client, tool: "set_channel", summary: "\(name): \(colorLabel!)"), paths: [base + "/"])
                return .object(["ok": .bool(true), "applied": .array([.string(colorLabel!)])])
            }
        }
        if case .object(let sends)? = args["sends"] {
            for (sendName, level) in sends {
                guard let db = level.doubleValue else { throw ToolError("Send \(sendName): a number in dB is required") }
                let send = mixer.childIndices(of: base + "/sends").first {
                    mixer.string(base + "/sends/\($0)/Name")?.lowercased() == sendName.lowercased()
                }
                guard let send else {
                    let names = mixer.childIndices(of: base + "/sends").compactMap { mixer.string(base + "/sends/\($0)/Name") }
                    throw ToolError("No send \(sendName). Available: \(names.joined(separator: ", "))")
                }
                let value = clamp(db, -144, 12)
                writes.append(Write(base + "/sends/\(send)/Gain", .number(value), continuous: true, label: "send \(sendName) \(Self.db(value))"))
            }
        }
        var result = try await perform(writes, tool: "set_channel", subject: name, client: client)
        if let colorLabel, case .object(var fields) = result, case .array(let applied)? = fields["applied"] {
            fields["applied"] = .array(applied + [.string(colorLabel)])
            result = .object(fields)
        }
        return result
    }

    private func setMonitor(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let monitor = "\(Self.device)/outputs/4"
        var writes: [Write] = []
        if let level = args["level_db"]?.doubleValue {
            let value = clamp(level, -96, 0)
            let current = mixer.double(monitor + "/CRMonitorLevel") ?? -96
            if value > current + 10, value > -30 {
                try await approve(client: client, title: "Raise the monitors to \(Self.db(value))?",
                                  detail: "It is \(Self.db(current)) now. An abrupt volume increase can be dangerous for ears and speakers.")
            }
            writes.append(Write(monitor + "/CRMonitorLevel", .number(value), continuous: true, label: "volume \(Self.db(value))"))
        }
        for (key, prop, label) in [("mute", "Mute", "MUTE"), ("dim", "DimOn", "DIM"), ("mono", "MixToMono", "MONO")] {
            if let on = args[key]?.boolValue { writes.append(Write(monitor + "/" + prop, .bool(on), label: "\(label) \(on ? "on" : "off")")) }
        }
        if let on = args["headphone_mono"]?.boolValue {
            writes.append(Write("\(Self.device)/outputs/0/MixToMono", .bool(on), label: "HP MONO \(on ? "on" : "off")"))
        }
        return try await perform(writes, tool: "set_monitor", subject: "Monitor", client: client)
    }

    private func setTalkback(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard let input = mixer.talkbackInput else { throw ToolError("This device has no talkback microphone.") }
        let base = "\(Self.device)/inputs/\(input)"
        var writes: [Write] = []
        if let level = args["level_db"]?.doubleValue {
            let value = clamp(level, -144, 12)
            writes.append(Write(base + "/FaderLevel", .number(value), continuous: true, label: "level \(Self.db(value))"))
        }
        if let mute = args["mute"]?.boolValue { writes.append(Write(base + "/Mute", .bool(mute), label: mute ? "mute" : "unmute")) }
        if case .object(let sends)? = args["sends"] {
            let known = mixer.talkbackSends()
            for (sendName, level) in sends {
                guard let db = level.doubleValue else { throw ToolError("Send \(sendName): a number in dB is required") }
                guard let send = known.first(where: { $0.name.lowercased() == sendName.lowercased() }) else {
                    throw ToolError("No send \(sendName). Available: \(known.map(\.name).joined(separator: ", "))")
                }
                let value = clamp(db, -144, 12)
                writes.append(Write(base + "/sends/\(send.index)/Gain", .number(value), continuous: true, label: "send \(send.name) \(Self.db(value))"))
            }
        }
        // TALK last: levels first, then open the microphone.
        if let talk = args["talk"]?.boolValue {
            writes.append(Write(MixerState.talkbackOnPath, .bool(talk), label: "TALK \(talk ? "on" : "off")"))
        }
        return try await perform(writes, tool: "set_talkback", subject: "Talkback", client: client)
    }

    private func setInsertPrint(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard let raw = args["mode"]?.stringValue?.lowercased(), let mode = MixerState.InsertPrint(rawValue: raw), mode != .mixed else {
            throw ToolError("mode: rec or mon")
        }
        let indices: [Int]
        let subject: String
        if args["channel"]?.stringValue?.lowercased() == "all" {
            indices = mixer.insertPrintInputs
            subject = "All strips"
        } else {
            let index = try channel(args)
            guard mixer.insertPrint(index) != nil else { throw ToolError("Strip \(mixer.inputName(index)) has no REC/MON switch.") }
            indices = [index]
            subject = mixer.inputName(index)
        }
        let label = mode == .rec ? "inserts REC (print to the recording)" : "inserts MON (monitoring only)"
        var writes: [Write] = []
        for index in indices {
            for (half, path) in mixer.recordPreEffectsPaths(index).enumerated() {
                writes.append(Write(path, .bool(mode == .mon), label: mixer.inputName(index) + (half == 0 ? "" : " R")))
            }
        }
        _ = try await perform(writes, tool: "set_insert_print", subject: label, client: client)
        return .object([
            "ok": .bool(true),
            "mode": .string(mode.rawValue),
            "channels": .array(indices.map { .string(mixer.inputName($0)) }),
        ])
    }

    private func setAux(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let auxIndices = mixer.childIndices(of: "\(Self.device)/auxs")
        var index: Int?
        if let number = args["aux"]?.doubleValue { index = Int(number) - 1 }
        if let text = args["aux"]?.stringValue {
            index = auxIndices.first { mixer.string("\(Self.device)/auxs/\($0)/Name")?.lowercased() == text.lowercased() } ?? Int(text).map { $0 - 1 }
        }
        guard let index, auxIndices.contains(index) else { throw ToolError("No such AUX. Available: 1…\(auxIndices.count)") }
        let base = "\(Self.device)/auxs/\(index)"
        var writes: [Write] = []
        if let fader = args["fader_db"]?.doubleValue {
            let value = clamp(fader, -144, 12)
            writes.append(Write(base + "/FaderLevel", .number(value), continuous: true, label: "fader \(Self.db(value))"))
        }
        if let mute = args["mute"]?.boolValue { writes.append(Write(base + "/Mute", .bool(mute), label: mute ? "mute" : "unmute")) }
        if let mono = args["mono"]?.boolValue { writes.append(Write(base + "/MixToMono", .bool(mono), label: "MONO \(mono ? "on" : "off")")) }
        // The Engine reads a bool but it's written as 0/1 — that's what Console does.
        if let post = args["post_fader"]?.boolValue { writes.append(Write(base + "/SendPostFader", .number(post ? 1 : 0), label: post ? "POST" : "PRE")) }
        return try await perform(writes, tool: "set_aux", subject: mixer.string(base + "/Name") ?? "AUX \(index + 1)", client: client)
    }

    private func loadPlugin(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let index = try channel(args)
        let (effect, slotLabel, isUnison) = try slot(args, channel: index)
        guard let query = args["plugin"]?.stringValue, !query.isEmpty else { throw ToolError("A plugin name is required.") }
        if catalog.uad.isEmpty { await catalog.scan(session: mixer.session) }
        guard let plugin = catalog.uadPlugin(named: query), let uad = plugin.uad else {
            let similar = catalog.search(query, formats: [.uad]).prefix(8).map(\.name)
            let third = catalog.search(query).first { $0.format != .uad }
            if similar.isEmpty, let third {
                throw ToolError("\(third.name) is a \(third.format.rawValue) plugin by \(third.vendor). It runs on the computer's CPU; only UAD plugins go into the Apollo slots.")
            }
            throw ToolError("UAD plugin “\(query)” was not found unambiguously. Similar: \(similar.joined(separator: ", "))")
        }
        guard uad.isUsable else {
            throw ToolError("\(plugin.name): \(uad.licenseText). I won't load it without a license or a running demo — the user starts the demo themselves.")
        }
        if isUnison, !uad.unison { throw ToolError("\(plugin.name) is not a Unison plugin: it can't go into the Unison slot.") }
        let name = mixer.inputName(index)
        let result = try await perform(
            [Write(effect + "/EffectName", .string(uad.engineName), label: "\(plugin.name) → slot \(slotLabel)")],
            tool: "load_plugin", subject: name, client: client
        )
        try? await Task.sleep(for: .milliseconds(400))
        try? await mixer.refresh(effect)
        let status = mixer.string(effect + "/Status") ?? ""
        let loaded = mixer.string(effect + "/EffectName") ?? ""
        if loaded != uad.engineName {
            throw ToolError("The Engine did not load the plugin (in the slot: “\(loaded)”, status: “\(status)”). There may not be enough DSP.")
        }
        _ = result
        return .object([
            "ok": .bool(true),
            "channel": .string(name),
            "slot": .string(slotLabel),
            "plugin": .string(plugin.name),
            "parameters": .number(Double(mixer.childIndices(of: effect + "/parameters").count)),
            "dsp_load_percent": round(mixer.double("/TotalDSPLoad"), places: 0),
        ])
    }

    private func unloadPlugin(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let index = try channel(args)
        let (effect, slotLabel, _) = try slot(args, channel: index)
        let current = Self.pluginName(mixer.string(effect + "/EffectName"))
        guard !current.isEmpty else { return .object(["ok": .bool(true), "note": .string("The slot is already empty")]) }
        let result = try await perform([Write(effect + "/EffectName", .string(""), label: "removed \(current) from slot \(slotLabel)")],
                                       tool: "unload_plugin", subject: mixer.inputName(index), client: client)
        try? await Task.sleep(for: .milliseconds(300))
        try? await mixer.refresh(effect)
        return result
    }

    private func setPlugin(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let index = try channel(args)
        let (effect, slotLabel, _) = try slot(args, channel: index)
        let plugin = Self.pluginName(mixer.string(effect + "/EffectName"))
        guard !plugin.isEmpty else { throw ToolError("Slot \(slotLabel) is empty.") }
        var writes: [Write] = []
        if let power = args["power"]?.boolValue {
            writes.append(Write(effect + "/Power", .bool(power), label: "\(plugin) \(power ? "on" : "off")"))
        }
        var parameterWrites: [(path: String, value: Double, label: String)] = []
        if case .object(let parameters)? = args["parameters"] {
            let indices = mixer.childIndices(of: effect + "/parameters")
            for (key, raw) in parameters {
                let param: Int? = Int(key).flatMap { indices.contains($0) ? $0 : nil }
                    ?? indices.first { mixer.string(effect + "/parameters/\($0)/Name")?.lowercased() == key.lowercased() }
                guard let param else {
                    let names = indices.prefix(60).compactMap { mixer.string(effect + "/parameters/\($0)/Name") }
                    throw ToolError("\(plugin) has no parameter “\(key)”. Available: \(names.joined(separator: ", "))")
                }
                let path = effect + "/parameters/\(param)"
                let paramName = mixer.string(path + "/Name") ?? key
                let normalized: Double
                if let number = raw.doubleValue {
                    normalized = clamp(number, 0, 1)
                } else if let text = raw.stringValue {
                    let choices = (mixer.info(path + "/StepValue")?.choiceValues ?? []).compactMap(\.stringValue)
                    guard let position = choices.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == text.lowercased() })
                            ?? choices.firstIndex(where: { $0.lowercased().contains(text.lowercased()) }) else {
                        throw ToolError("“\(text)” is not among the options of \(paramName): \(choices.joined(separator: ", "))")
                    }
                    normalized = choices.count > 1 ? Double(position) / Double(choices.count - 1) : 0
                } else {
                    throw ToolError("Value of \(paramName): a number 0…1 or the text of an option")
                }
                parameterWrites.append((path, normalized, "\(paramName) → \(raw.stringValue ?? String(format: "%.3f", normalized))"))
            }
        }
        if writes.isEmpty && parameterWrites.isEmpty { throw ToolError("Nothing to change: pass power or parameters.") }
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: "set_plugin", summary: "\(plugin): refused", outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
        mixer.history.begin("AI: \(mixer.inputName(index)) · \(plugin)", source: .agent(client))
        defer { mixer.history.end() }
        if !writes.isEmpty { _ = try await perform(writes, tool: "set_plugin", subject: mixer.inputName(index), client: client) }
        for item in parameterWrites {
            do {
                try await mixer.writePluginParameter(item.path, normalized: item.value, source: .agent(client))
            } catch {
                agent.record(AgentAction(client: client, tool: "set_plugin", summary: "\(plugin): \(item.label)", outcome: .failed("\(error)")))
                throw ToolError("The Engine rejected \(item.label): \(error)")
            }
        }
        if !parameterWrites.isEmpty {
            agent.record(AgentAction(client: client, tool: "set_plugin",
                                     summary: "\(mixer.inputName(index)) · \(plugin): " + parameterWrites.map(\.label).joined(separator: ", ")),
                         paths: parameterWrites.map(\.path))
            try? await Task.sleep(for: .milliseconds(150))
        }
        let shown: [JSONValue] = parameterWrites.map { item in
            .object(["parameter": .string(mixer.string(item.path + "/Name") ?? ""), "value": .string(mixer.string(item.path + "/StringValue") ?? "")])
        }
        return .object(["ok": .bool(true), "plugin": .string(plugin), "applied": .array(shown)])
    }

    private func setSetting(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard let name = args["name"]?.stringValue, let raw = args["value"] else { throw ToolError("name and value are required") }
        guard Self.settingNames.contains(name) else {
            throw ToolError("Setting \(name) is not supported")
        }
        let device = Self.deviceSettings.first { $0.name == name }
        let path = device?.path ?? "/" + name
        guard mixer.has(path) else { throw ToolError("This device has no setting \(name).") }
        var value = raw
        let choices = mixer.info(path)?.choiceValues ?? []
        if let device, let invert = device.boolInverted {
            guard let flag = raw.boolValue else { throw ToolError("\(name): true/false") }
            value = .bool(invert ? !flag : flag)
        } else if name == "PostFaderMetering" {
            guard let flag = raw.boolValue else { throw ToolError("PostFaderMetering: true/false") }
            value = .bool(flag)
        } else if name == "DeviceName" {
            guard let text = raw.stringValue?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { throw ToolError("DeviceName: a non-empty string is required") }
            value = .string(text)
        } else if !choices.isEmpty {
            let match = choices.first { choice in
                if let text = raw.stringValue { return choice.stringValue?.lowercased() == text.lowercased() }
                return choice == raw
            }
            guard let match else {
                throw ToolError("Allowed values of \(name): \(choices.map { $0.stringValue ?? $0.rendered() }.joined(separator: ", "))")
            }
            value = match
        }
        if name == "DigitalInput", value != mixer.value(path) {
            try await approve(client: client, title: "Switch the digital input to \(value.stringValue ?? "")?",
                              detail: "The set of Apollo inputs and driver channels changes: the DAW will see a different audio device.")
        }
        if name == "SampleRate" || name == "ClockSource" {
            try await approve(client: client, title: "Change \(name) to \(value.stringValue ?? value.rendered())?",
                              detail: "Changing the sample rate or clock restarts the audio in all applications.")
        }
        let shown = device?.boolInverted == true ? raw : value
        return try await perform([Write(path, value, label: "\(name) = \(shown.stringValue ?? shown.rendered())")],
                                 tool: "set_setting", subject: "Settings", client: client)
    }

    private func setProperty(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard var path = args["path"]?.stringValue, let value = args["value"] else { throw ToolError("path and value are required") }
        if path.hasSuffix("/value") { path = String(path.dropLast(6)) }
        guard path.hasPrefix("\(Self.device)/") else { throw ToolError("Raw writes are allowed only under /devices/0. Use set_setting for global settings.") }
        guard mixer.has(path) else { throw ToolError("The app doesn't know the property \(path).") }
        if mixer.info(path)?.readonly == true { throw ToolError("\(path) is read-only.") }
        if path.hasSuffix("/48V"), value.boolValue == true, !mixer.bool(path) {
            try await approve(client: client, title: "Enable 48V?", detail: "The AI wants to apply phantom power (\(path)).")
        }
        let continuous = args["continuous"]?.boolValue ?? false
        return try await perform([Write(path, value, continuous: continuous, label: "\(path) = \(value.rendered())")],
                                 tool: "set_property", subject: "Engine", client: client)
    }

    static let settingNames = ["MaxDelayComp", "ClipHold", "PeakHold", "PostFaderMetering", "SampleRate", "ClockSource"]
        + deviceSettings.map(\.name)

    /// Device settings for set_setting and the snapshot. `boolInverted`: a bool setting where `true` in the Engine
    /// means the opposite of the name (Pad = lowered level).
    struct DeviceSetting {
        let name: String
        let path: String
        var boolInverted: Bool?
    }

    static let deviceSettings = [
        DeviceSetting(name: "DeviceName", path: "\(device)/DeviceName"),
        DeviceSetting(name: "DigitalInput", path: "\(device)/TOSLink"),
        DeviceSetting(name: "MonitorPlus20dBu", path: "\(device)/outputs/4/Pad", boolInverted: true),
        DeviceSetting(name: "Line34Plus4dBu", path: "\(device)/outputs/6/Pad", boolInverted: true),
        DeviceSetting(name: "Line2GainBypass", path: "\(device)/inputs/1/PGADisabledInLineMode", boolInverted: false),
    ]

    // MARK: - Common write machinery

    struct Write {
        let path: String
        let value: JSONValue
        var continuous = false
        let label: String

        init(_ path: String, _ value: JSONValue, continuous: Bool = false, label: String) {
            self.path = path
            self.value = value
            self.continuous = continuous
            self.label = label
        }
    }

    func perform(_ writes: [Write], tool: String, subject: String, client: String) async throws -> JSONValue {
        guard mixer.connection == .connected else { throw ToolError("No connection to the UA Mixer Engine.") }
        guard !writes.isEmpty else { throw ToolError("Nothing to change: no parameters were passed.") }
        let summary = "\(subject): " + writes.map(\.label).joined(separator: ", ")
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: tool, summary: summary, outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
        mixer.history.begin("AI: \(summary)", source: .agent(client))
        defer { mixer.history.end() }
        for write in writes {
            do {
                try await mixer.write(write.path, write.value, continuous: write.continuous, source: .agent(client))
            } catch {
                agent.record(AgentAction(client: client, tool: tool, summary: summary, outcome: .failed("\(error)")), paths: [])
                throw ToolError("The Engine rejected \(write.label): \(error)")
            }
        }
        agent.record(AgentAction(client: client, tool: tool, summary: summary), paths: writes.map(\.path))
        return .object([
            "ok": .bool(true),
            "applied": .array(writes.map { .string($0.label) }),
        ])
    }

    func approve(client: String, title: String, detail: String) async throws {
        if let refusal = agent.writeRefusal() { throw ToolError(refusal) }
        let approved = await agent.requestApproval(AgentApprovalRequest(client: client, title: title, detail: detail))
        guard approved else {
            agent.record(AgentAction(client: client, tool: "approval", summary: title, outcome: .refused("the person declined")))
            throw ToolError("The user declined: \(title)")
        }
    }

    // MARK: - Argument parsing

    /// A strip by name (ANALOG 1, "analog 2", ADAT 1-2) or by Engine index.
    func channel(_ args: [String: JSONValue]) throws -> Int {
        guard let raw = args["channel"] else { throw ToolError("channel is required") }
        let visible = mixer.visibleInputs
        if let number = raw.doubleValue {
            let index = Int(number)
            guard visible.contains(index) else { throw ToolError("There is no visible strip with index \(index). \(channelList())") }
            return index
        }
        guard let text = raw.stringValue?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else { throw ToolError("channel is required") }
        if let match = visible.first(where: { mixer.inputName($0).lowercased() == text || mixer.string("\(Self.device)/inputs/\($0)/Name")?.lowercased() == text }) {
            return match
        }
        let squashed = text.replacingOccurrences(of: " ", with: "")
        if let match = visible.first(where: { mixer.inputName($0).lowercased().replacingOccurrences(of: " ", with: "") == squashed }) {
            return match
        }
        throw ToolError("Strip “\(text)” not found. \(channelList())")
    }

    private func channelList() -> String {
        "Strips: " + mixer.visibleInputs.map { mixer.inputName($0) }.joined(separator: ", ")
    }

    func slot(_ args: [String: JSONValue], channel index: Int) throws -> (path: String, label: String, isUnison: Bool) {
        let base = "\(Self.device)/inputs/\(index)"
        if let text = args["slot"]?.stringValue, text.lowercased() == "unison" {
            let path = base + "/preamps/0/effects/0"
            guard mixer.has(path + "/EffectName") else { throw ToolError("\(mixer.inputName(index)) has no Unison slot.") }
            return (path, "Unison", true)
        }
        let number = args["slot"]?.doubleValue ?? args["slot"]?.stringValue.flatMap(Double.init)
        guard let number, number >= 1, number <= 4, insertSlots(base).contains(Int(number) - 1) else {
            throw ToolError("slot: 1–4 or \"unison\"")
        }
        let slot = Int(number) - 1
        return (base + "/effects/\(slot)", String(slot + 1), false)
    }

    // MARK: - Odds and ends

    static func pluginName(_ engineName: String?) -> String {
        guard let engineName else { return "" }
        return engineName.hasPrefix("UAD ") ? String(engineName.dropFirst(4)) : engineName
    }

    static func db(_ value: Double) -> String {
        value <= -95.5 ? "−∞ dB" : String(format: "%.1f dB", value)
    }

    func round(_ value: Double?, places: Int = 1) -> JSONValue {
        guard let value else { return .null }
        let factor = pow(10, Double(places))
        return .number((value * factor).rounded() / factor)
    }

    func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double {
        min(high, max(low, value))
    }
}

/// Short JSON Schema constructors.
enum Schema {
    static func object(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties)]
        if !required.isEmpty { schema["required"] = .array(required.map(JSONValue.string)) }
        return .object(schema)
    }

    static func number(_ description: String) -> JSONValue {
        .object(["type": .string("number"), "description": .string(description)])
    }

    static func string(_ description: String) -> JSONValue {
        .object(["type": .string("string"), "description": .string(description)])
    }

    static func bool(_ description: String) -> JSONValue {
        .object(["type": .string("boolean"), "description": .string(description)])
    }

    static func enumeration(_ values: [String], _ description: String) -> JSONValue {
        .object(["type": .string("string"), "enum": .array(values.map(JSONValue.string)), "description": .string(description)])
    }

    static let channel: JSONValue = .object([
        "type": .array([.string("string"), .string("integer")]),
        "description": .string("Strip name from get_mixer_state (e.g. \"ANALOG 1\") or its index"),
    ])

    static let slot: JSONValue = .object([
        "type": .array([.string("integer"), .string("string")]),
        "description": .string("1–4 or \"unison\""),
    ])
}
