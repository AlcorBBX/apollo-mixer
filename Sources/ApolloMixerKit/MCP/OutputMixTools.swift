import Foundation

/// MCP: output mixes (HP, LINE 3/4) and ALT monitors.
extension MixerToolbox {
    func outputMixTools() -> [MCPTool] {
        [
            MCPTool(
                name: "get_output_mix",
                title: "Output mix",
                description: "Headphone and LINE 3/4 mixes (cue): source (MIX — the output listens to the main mix, CUE — to its own mix), mono, PRE/POST and the send of each strip and AUX return (level_db, pan, mute). Without output — all active mixes. Also the state of the ALT monitors.",
                inputSchema: Schema.object(["output": Schema.string("Output name: \"HP\", \"LINE 3/4\" (or cue1, cue2)")]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                return try self.requireConnected {
                    let mixes: [OutputMix]
                    if let name = args["output"]?.stringValue {
                        mixes = [try self.outputMix(name)]
                    } else {
                        mixes = self.mixer.outputMixes
                    }
                    return .object([
                        "mixes": .array(mixes.map(self.mixSnapshot)),
                        "alt_monitors": self.altSnapshot(),
                    ])
                }
            },
            MCPTool(
                name: "set_output_mix",
                title: "Edit an output mix",
                description: """
                Mix of the HP or LINE 3/4 output. channels — {"ANALOG 1": {"level_db": -6, "pan": -0.3, "mute": false}, "AUX 1": -10} \
                (a number is the level only). source: mix|cue — what is audible on the output: the main mix or this cue mix. \
                copy_from_main — first copy the main mix's levels, pan and mute into the cue. post_fader — sends after the fader. \
                If the mix is audible (source=cue), raising a send by more than 10 dB above −30 dB requires human confirmation.
                """,
                inputSchema: Schema.object([
                    "output": Schema.string("\"HP\" or \"LINE 3/4\""),
                    "source": Schema.enumeration(["mix", "cue"], "MIX — the main mix, CUE — this mix"),
                    "mono": Schema.bool("Mono on the output"),
                    "post_fader": Schema.bool("Sends to this cue are after the strip fader"),
                    "copy_from_main": Schema.bool("Copy the main mix into this cue before the other changes"),
                    "channels": .object([
                        "type": .string("object"),
                        "description": .string("Strip or AUX → {level_db (−144…12), pan (−1…1), mute} or just a number in dB"),
                        "additionalProperties": .object(["type": .array([.string("number"), .string("object")])]),
                    ]),
                ], required: ["output"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setOutputMix(args, client: client) },
            MCPTool(
                name: "set_alt_monitor",
                title: "ALT monitors",
                description: """
                Switching monitors MAIN/ALT. monitor: main | alt1 (alt2 on devices with two ALTs). alt_count — how many outputs \
                are assigned as ALT (on Twin X at most 1: ALT is the LINE 3/4 output, and while it is ALT, the LINE 3/4 cue mix is off). \
                alt_trim_db — ALT level trim (−30…30); raising by more than 10 dB requires confirmation.
                """,
                inputSchema: Schema.object([
                    "monitor": Schema.enumeration(["main", "alt1", "alt2"], "What plays"),
                    "alt_count": Schema.number("How many ALT monitors are enabled, 0…MaxAltMons"),
                    "alt_trim_db": Schema.number("ALT 1 level trim, dB"),
                ]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setAltMonitor(args, client: client) },
        ]
    }

    // MARK: - Reading

    func outputMix(_ name: String) throws -> OutputMix {
        guard let mix = mixer.outputMix(named: name) else {
            throw ToolError("No output “\(name)”. Available: \(mixer.outputMixes.map(\.name).joined(separator: ", "))")
        }
        guard mixer.bool(mix.outputPath + "/Active") else {
            throw ToolError("Mix \(mix.name) is currently off (the output is assigned as an ALT monitor). You can bring it back: set_alt_monitor alt_count=0.")
        }
        return mix
    }

    func mixSnapshot(_ mix: OutputMix) -> JSONValue {
        let source = mixer.source(of: mix)
        let channels: [JSONValue] = mixer.mixSources(for: mix).map { item in
            var entry: [String: JSONValue] = [
                "channel": .string(item.name),
                "level_db": round(mixer.double(item.send + "/Gain")),
                "mute": .bool(mixer.bool(item.send + "/Bypass")),
            ]
            if mixer.sendHasPan(item.send) { entry["pan"] = round(mixer.double(item.send + "/Pan"), places: 2) }
            return .object(entry)
        }
        return .object([
            "output": .string(mix.name),
            "cue": .string(mix.id),
            "source": .string(source.title),
            "audible": .bool(source == .cue),
            "mono": .bool(mixer.bool(mix.outputPath + "/MixToMono")),
            "post_fader": .bool(mixer.bool(mix.postFaderPath)),
            "channels": .array(channels),
        ])
    }

    func altSnapshot() -> JSONValue {
        let alt = mixer.altMonitors
        return .object([
            "max_alts": .number(Double(alt.maxAlts)),
            "alt_count": .number(Double(alt.enabled.count)),
            "alt_outputs": .array(alt.outputs.map { .string(mixer.string("\(Self.device)/outputs/\($0)/Name") ?? "OUT \($0)") }),
            "selected": .string(AltMonitors.label(alt.selection)),
            "alt_trim_db": round(alt.outputs.first.flatMap { mixer.double("\(Self.device)/outputs/\($0)/AltMonTrim") }),
        ])
    }

    // MARK: - Writing

    private func setOutputMix(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard let name = args["output"]?.stringValue else { throw ToolError("output is required") }
        let mix = try outputMix(name)
        var writes: [Write] = []
        if args["copy_from_main"]?.boolValue == true {
            for (path, value) in mixer.copyMainMixWrites(to: mix) {
                writes.append(Write(path, value, continuous: !path.hasSuffix("/Bypass"), label: "copy of the main mix"))
            }
            // One line in the log, not one per send.
            if !writes.isEmpty { writes[0] = Write(writes[0].path, writes[0].value, continuous: writes[0].continuous, label: "copy of the main mix (\(writes.count) writes)") }
        }

        var raised: [String] = []
        let sources = mixer.mixSources(for: mix)
        if case .object(let channels)? = args["channels"] {
            for (channelName, raw) in channels.sorted(by: { $0.key < $1.key }) {
                let item = try mixSource(channelName, in: sources)
                var level = raw.doubleValue
                var pan: Double?
                var mute: Bool?
                if case .object(let fields) = raw {
                    level = fields["level_db"]?.doubleValue
                    pan = fields["pan"]?.doubleValue
                    mute = fields["mute"]?.boolValue
                }
                if let level {
                    let value = clamp(level, -144, 12)
                    let current = mixer.double(item.send + "/Gain") ?? -144
                    if value > max(current, -40) + 10, value > -30 { raised.append("\(item.name) \(Self.db(max(current, -144))) → \(Self.db(value))") }
                    writes.append(Write(item.send + "/Gain", .number(value), continuous: true, label: "\(item.name) \(Self.db(value))"))
                }
                if let pan {
                    guard mixer.sendHasPan(item.send) else { throw ToolError("\(item.name) has no pan in the cue (stereo return).") }
                    let value = clamp(pan, -1, 1)
                    writes.append(Write(item.send + "/Pan", .number(value), continuous: true, label: "\(item.name) pan \(String(format: "%.2f", value))"))
                }
                if let mute { writes.append(Write(item.send + "/Bypass", .bool(mute), label: "\(item.name) \(mute ? "mute" : "unmute")")) }
            }
        }
        if let mono = args["mono"]?.boolValue {
            writes.append(Write(mix.outputPath + "/MixToMono", .bool(mono), label: "MONO \(mono ? "on" : "off")"))
        }
        if let post = args["post_fader"]?.boolValue {
            writes.append(Write(mix.postFaderPath, .bool(post), label: post ? "POST" : "PRE"))
        }
        var finalSource = mixer.source(of: mix)
        if let raw = args["source"]?.stringValue {
            guard let source = OutputMixSource.allCases.first(where: { $0.title.lowercased() == raw.lowercased() || $0.rawValue == raw.lowercased() }) else {
                throw ToolError("source: mix or cue")
            }
            finalSource = source
            // Source last: first build the mix, then switch the output to it.
            writes.append(Write(mix.outputPath + "/MixInSource", .string(source.rawValue), label: "source \(source.title)"))
        }
        if finalSource == .cue, !raised.isEmpty {
            try await approve(client: client, title: "Raise the sends in \(mix.name)?",
                              detail: "The mix is audible on the \(mix.name) output: " + raised.joined(separator: ", ") + ".")
        }
        return try await perform(writes, tool: "set_output_mix", subject: mix.name, client: client)
    }

    private func mixSource(_ name: String, in sources: [(node: String, name: String, send: String)]) throws -> (node: String, name: String, send: String) {
        let key = name.lowercased().replacingOccurrences(of: " ", with: "")
        if let match = sources.first(where: { $0.name.lowercased().replacingOccurrences(of: " ", with: "") == key }) { return match }
        // Left name of a stereo pair ("ANALOG 1" for "ANALOG 1/2") and the strip number — via the shared strip parsing.
        if let index = try? channel(["channel": .string(name)]),
           let match = sources.first(where: { $0.node == "\(Self.device)/inputs/\(index)" }) {
            return match
        }
        throw ToolError("There is no “\(name)” in the mix. Available: \(sources.map(\.name).joined(separator: ", "))")
    }

    private func setAltMonitor(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let alt = mixer.altMonitors
        guard alt.isAvailable else { throw ToolError("The device has no ALT monitors.") }
        var writes: [Write] = []
        var enabledCount = alt.enabled.count
        var selection = alt.selection

        var wanted: Int?
        if let raw = args["monitor"]?.stringValue?.lowercased().replacingOccurrences(of: " ", with: "") {
            switch raw {
            case "main", "0": wanted = 0
            case "alt", "alt1", "1": wanted = 1
            case "alt2", "2": wanted = 2
            default: throw ToolError("monitor: main, alt1 or alt2")
            }
        } else if let number = args["monitor"]?.doubleValue {
            wanted = Int(number)
        }

        if let count = args["alt_count"]?.doubleValue.map({ Int($0) }) {
            let limit = min(alt.maxAlts, alt.outputs.count)
            guard (0...limit).contains(count) else { throw ToolError("alt_count: 0…\(limit)") }
            // An ALT being switched off must not stay selected.
            if selection > count, (wanted ?? selection) > count {
                writes.append(Write("\(Self.device)/AltMonSelection", .number(0), label: "MAIN monitor"))
                selection = 0
            }
            for (position, output) in alt.outputs.enumerated() where position < limit {
                let on = position < count
                let path = "\(Self.device)/outputs/\(output)/AltMonEnabled"
                if mixer.bool(path) != on {
                    let outputName = mixer.string("\(Self.device)/outputs/\(output)/Name") ?? "OUT \(output)"
                    writes.append(Write(path, .bool(on), label: on ? "\(outputName) → ALT \(position + 1)" : "\(outputName) is a normal output again"))
                }
            }
            enabledCount = count
        }

        if let trim = args["alt_trim_db"]?.doubleValue, let output = alt.outputs.first {
            let path = "\(Self.device)/outputs/\(output)/AltMonTrim"
            let value = clamp(trim, -30, 30)
            let current = mixer.double(path) ?? 0
            if value > current + 10 {
                try await approve(client: client, title: "Raise ALT by \(String(format: "%.0f", value - current)) dB?",
                                  detail: "ALT monitor trim: \(Self.db(current)) → \(Self.db(value)).")
            }
            writes.append(Write(path, .number(value), continuous: true, label: "ALT trim \(Self.db(value))"))
        }

        if let wanted {
            guard wanted <= enabledCount else {
                throw ToolError(enabledCount == 0
                    ? "No ALT monitors are assigned. First alt_count=1 (on Twin X the ALT is the LINE 3/4 output)."
                    : "Only ALT 1…\(enabledCount) exist.")
            }
            writes.append(Write("\(Self.device)/AltMonSelection", .number(Double(wanted)), label: "monitor \(AltMonitors.label(wanted))"))
        }
        return try await perform(writes, tool: "set_alt_monitor", subject: "Monitors", client: client)
    }
}
