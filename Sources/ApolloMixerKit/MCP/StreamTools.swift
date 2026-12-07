import Foundation

/// MCP tools for the Stream mix and the recordable devices of the loopback driver.
extension HostToolbox {
    /// Path for highlighting the Stream strip in the UI.
    public static let streamTouchPath = "host/stream"

    func streamTools() -> [MCPTool] {
        [
            MCPTool(
                name: "get_stream_mix",
                title: "Stream mix and recording devices",
                description: "The recordable inputs that Apollo Mixer adds to macOS through its loopback driver. \"Apollo Mixer Stream\" carries the Stream mix: Apollo inputs (e.g. the vocal mic on ANALOG 2, with its UAD inserts if the strip is in REC) and CPU chains (guitar, MIDI instruments) summed with their own levels, independent of the monitor mix — pick it as the microphone in Discord, Voice Memos, OBS, Zoom. With chain_devices every CPU chain also gets an input of its own (\"Apollo Mixer – <chain>\"). driver: installed/loaded/outdated — only a human installs it (Settings → CPU plugins).",
                inputSchema: Schema.object([:]),
                readOnly: true
            ) { [unowned self] _, client in
                self.agent.noteRead(client: client)
                return self.streamSnapshot()
            },
            MCPTool(
                name: "set_stream_mix",
                title: "Stream mix: sources and levels",
                description: "enabled — whether the Stream input carries the mix (turns the CPU host on); gain_db — the mix level; chain_devices — one recordable input per CPU chain. add — a new source: an Apollo input (\"ANALOG 2\", with stereo for a pair) or a CPU chain name; add_gain_db — its level. source — an existing source (id or name from get_stream_mix) with source_gain_db, source_mute, or remove: true.",
                inputSchema: Schema.object([
                    "enabled": Schema.bool("The Stream input carries the mix"),
                    "gain_db": Schema.number("Mix level, dB (−60…+12)"),
                    "chain_devices": Schema.bool("Every CPU chain gets its own recordable input"),
                    "add": Schema.string("New source: Apollo input (ANALOG 1, ANALOG 2, S/PDIF L…) or CPU chain name"),
                    "stereo": Schema.bool("With add for an input: take it and the next one as a stereo pair"),
                    "add_gain_db": Schema.number("Level of the new source, dB"),
                    "source": Schema.string("Existing source: id or name"),
                    "source_gain_db": Schema.number("Level of that source, dB (−60…+12)"),
                    "source_mute": Schema.bool("Mute that source in the mix"),
                    "remove": Schema.bool("Remove that source from the mix"),
                ]),
                readOnly: false
            ) { [unowned self] args, client in try self.setStream(args, client: client) },
        ]
    }

    func streamSnapshot() -> JSONValue {
        let status = host.loopback
        let stream = host.settings.stream
        var driver: [String: JSONValue] = [
            "installed": .bool(status.installed),
            "loaded": .bool(status.loaded),
            "outdated": .bool(status.outdated),
        ]
        if !status.ready {
            driver["hint"] = .string("The loopback driver isn't loaded: the user installs it in Settings → CPU plugins → Recording devices (needs the administrator password).")
        }
        if let error = host.loopbackError { driver["error"] = .string(error) }
        return .object([
            "driver": .object(driver),
            "enabled": .bool(stream.enabled),
            "active": .bool(host.streamActive),
            "gain_db": .number(Self.round(stream.gainDB)),
            "chain_devices": .bool(stream.chainDevices),
            "peak_db": .array(host.streamPeaks.map { .number(Self.round(Self.dB($0))) }),
            "sources": .array(stream.sources.map { source in
                .object([
                    "id": .string(source.id.uuidString),
                    "name": .string(host.streamSourceLabel(source)),
                    "kind": .string(source.chain == nil ? "input" : "cpu_chain"),
                    "gain_db": .number(Self.round(source.gainDB)),
                    "mute": .bool(source.mute),
                ])
            }),
            "devices": .array(host.loopbackDevices.map { .string($0.name) }),
        ])
    }

    private func setStream(_ args: [String: JSONValue], client: String) throws -> JSONValue {
        var parts: [String] = []
        var apply: [() -> Void] = []
        let clamp = { (value: Double) in min(12, max(-60, value)) }

        if let enabled = args["enabled"]?.boolValue {
            parts.append(enabled ? "on" : "off")
            apply.append { self.host.updateStream { $0.enabled = enabled } }
        }
        if let gain = args["gain_db"]?.doubleValue.map(clamp) {
            parts.append("level \(MixerToolbox.db(gain))")
            apply.append { self.host.updateStream { $0.gainDB = gain } }
        }
        if let devices = args["chain_devices"]?.boolValue {
            parts.append(devices ? "chain devices on" : "chain devices off")
            apply.append { self.host.updateStream { $0.chainDevices = devices } }
        }
        if let name = args["add"]?.stringValue {
            let gain = clamp(args["add_gain_db"]?.doubleValue ?? 0)
            let lowered = name.trimmingCharacters(in: .whitespaces).lowercased()
            if let chain = host.chains.first(where: { $0.name.lowercased() == lowered || $0.id.uuidString.lowercased() == lowered }) {
                if host.settings.stream.sources.contains(where: { $0.chain == chain.id }) {
                    throw ToolError("\(chain.name) is already in the Stream mix.")
                }
                parts.append("add \(chain.name)")
                apply.append { self.host.addStreamSource(chain: chain.id, gainDB: gain) }
            } else {
                guard let device = host.device ?? AudioDevices.apollo() else { throw ToolError("Apollo was not found among the audio devices.") }
                guard let input = Self.channelIndex(name, in: device.inputChannels) else {
                    throw ToolError("“\(name)” is neither a CPU chain nor an Apollo input. Inputs: "
                        + device.inputChannels.map(Self.shortName).joined(separator: ", ")
                        + (host.chains.isEmpty ? "" : ". Chains: " + host.chains.map(\.name).joined(separator: ", ")))
                }
                let stereo = args["stereo"]?.boolValue ?? false
                if stereo, input + 1 >= device.inputChannels.count { throw ToolError("Stereo needs an input with a neighbor on the right.") }
                let inputs = stereo ? [input, input + 1] : [input]
                parts.append("add \(Self.shortName(device.inputChannels[input]))" + (stereo ? " (stereo)" : ""))
                apply.append { self.host.addStreamSource(inputs: inputs, gainDB: gain) }
            }
        }
        if let key = args["source"]?.stringValue {
            let source = try streamSource(key)
            let label = host.streamSourceLabel(source)
            if args["remove"]?.boolValue == true {
                parts.append("remove \(label)")
                apply.append { self.host.removeStreamSource(source.id) }
            } else {
                let gain = args["source_gain_db"]?.doubleValue.map(clamp)
                let mute = args["source_mute"]?.boolValue
                guard gain != nil || mute != nil else { throw ToolError("With source pass source_gain_db, source_mute or remove.") }
                if let gain { parts.append("\(label) \(MixerToolbox.db(gain))") }
                if let mute { parts.append("\(label) " + (mute ? "muted" : "unmuted")) }
                apply.append {
                    self.host.updateStreamSource(source.id) { item in
                        if let gain { item.gainDB = gain }
                        if let mute { item.mute = mute }
                    }
                }
            }
        }
        guard !apply.isEmpty else {
            throw ToolError("Nothing to change: pass enabled, gain_db, chain_devices, add, or source with source_gain_db/source_mute/remove.")
        }
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: "set_stream_mix", summary: "Stream: " + parts.joined(separator: ", "), outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
        for step in apply { step() }
        agent.record(AgentAction(client: client, tool: "set_stream_mix", summary: "Stream: " + parts.joined(separator: ", ")), paths: [Self.streamTouchPath])
        guard case .object(var result) = streamSnapshot() else { return .object(["ok": .bool(true)]) }
        result["ok"] = .bool(true)
        if !host.loopback.ready {
            result["warning"] = .string("Saved, but the loopback driver isn't loaded yet: the user installs it in Settings → CPU plugins → Recording devices.")
        }
        return .object(result)
    }

    private var agent: AgentControl { mixer.agent }

    private func streamSource(_ key: String) throws -> StreamSource {
        let sources = host.settings.stream.sources
        let lowered = key.trimmingCharacters(in: .whitespaces).lowercased()
        if let match = sources.first(where: { $0.id.uuidString.lowercased() == lowered })
            ?? sources.first(where: { host.streamSourceLabel($0).lowercased() == lowered }) {
            return match
        }
        let names = sources.map { host.streamSourceLabel($0) }
        throw ToolError("Stream source “\(key)” not found. " + (names.isEmpty ? "The mix has no sources yet: add one with add." : "Sources: " + names.joined(separator: ", ")))
    }
}
