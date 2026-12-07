import Foundation

/// The monitor mix on a second output device ("speakers"), shared by the UI and the MCP tools.
extension HostToolbox {
    /// Path for highlighting the speakers control in the UI.
    public static let speakersTouchPath = "host/speakers"
    /// The Apollo MONITOR output's mute: "only speakers" turns it on.
    public static let monitorMutePath = "/devices/0/outputs/4/Mute"

    /// Changes where the monitor mix plays. Switching to `.speakers` mutes the Apollo monitors; switching away from it
    /// unmutes them again, so the monitors never stay silent by surprise.
    public static func setSpeakers(host: AudioHost, mixer: MixerState, route: SpeakerRoute? = nil, deviceUID: String?? = nil, gainDB: Double? = nil) {
        let old = host.settings.speakers.route
        host.updateSpeakers { speakers in
            if let route { speakers.route = route }
            if let deviceUID { speakers.deviceUID = deviceUID }
            if let gainDB { speakers.gainDB = gainDB }
        }
        let new = host.settings.speakers.route
        guard new != old, mixer.has(monitorMutePath) else { return }
        if new == .speakers, !mixer.bool(monitorMutePath) {
            mixer.set(monitorMutePath, .bool(true))
        } else if old == .speakers, new != .speakers, mixer.bool(monitorMutePath) {
            mixer.set(monitorMutePath, .bool(false))
        }
    }

    func speakerTools() -> [MCPTool] {
        [
            MCPTool(
                name: "get_speakers",
                title: "Speakers (second output)",
                description: "Where the monitor mix is heard: route monitors — only the Apollo MONITOR outputs; both — the monitors and a second output device (\"speakers\": the MacBook speakers, a USB or Bluetooth speaker…); speakers — only that device, the Apollo monitors are muted. The host reads the monitor mix from the Apollo's MON L/R inputs and plays it on the device, so it needs the CPU host and the Apollo. devices — the devices to choose from; active — whether the speakers play now; problem — why not.",
                inputSchema: Schema.object([:]),
                readOnly: true
            ) { [unowned self] _, client in
                self.mixer.agent.noteRead(client: client)
                return self.speakersSnapshot()
            },
            MCPTool(
                name: "set_speakers",
                title: "Speakers: route, device, level",
                description: "route — monitors (Apollo monitors only), both (monitors and speakers), speakers (speakers only: mutes the Apollo MONITOR output; leaving it unmutes them). device — the output device name from get_speakers, or \"system\" for the system output. gain_db — the speakers level (−60…+6 dB). Raising the level by more than 6 dB at once needs a human's approval.",
                inputSchema: Schema.object([
                    "route": Schema.string("monitors, both or speakers"),
                    "device": Schema.string("Output device name, or \"system\""),
                    "gain_db": Schema.number("Speakers level, dB (−60…+6)"),
                ]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setSpeakersTool(args, client: client) },
        ]
    }

    func speakersSnapshot() -> JSONValue {
        let speakers = host.settings.speakers
        var result: [String: JSONValue] = [
            "route": .string(speakers.route.rawValue),
            "device": .string(speakers.deviceUID.flatMap { uid in host.fallbackDevices.first { $0.uid == uid }?.name } ?? (speakers.deviceUID == nil ? "system" : "disconnected device")),
            "gain_db": .number(Self.round(speakers.gainDB)),
            "active": .bool(host.speakersActive),
            "monitors_muted": .bool(mixer.bool(Self.monitorMutePath)),
            "devices": .array(host.fallbackDevices.map { .string($0.name) }),
        ]
        if let playing = host.speakersDevice { result["plays_on"] = .string(playing.name) }
        if let problem = host.speakersProblem { result["problem"] = .string(problem) }
        if host.speakersActive { result["peak_db"] = .array(host.speakersPeaks.map { .number(Self.round(Self.dB($0))) }) }
        return .object(result)
    }

    private func setSpeakersTool(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let agent = mixer.agent
        var parts: [String] = []
        var route: SpeakerRoute?
        var deviceUID: String??
        var gain: Double?
        if let raw = args["route"]?.stringValue {
            guard let value = SpeakerRoute(rawValue: raw.trimmingCharacters(in: .whitespaces).lowercased()) else {
                throw ToolError("route is monitors, both or speakers.")
            }
            route = value
            parts.append("route \(value.rawValue)")
        }
        if let name = args["device"]?.stringValue {
            let lowered = name.trimmingCharacters(in: .whitespaces).lowercased()
            if lowered == "system" || lowered == "system output" {
                deviceUID = .some(nil)
                parts.append("system output")
            } else if let device = host.fallbackDevices.first(where: { $0.name.lowercased() == lowered })
                        ?? host.fallbackDevices.first(where: { $0.name.lowercased().contains(lowered) }) {
                deviceUID = .some(device.uid)
                parts.append(device.name)
            } else {
                throw ToolError("Device “\(name)” not found. Devices: " + (["system"] + host.fallbackDevices.map(\.name)).joined(separator: ", "))
            }
        }
        if let value = args["gain_db"]?.doubleValue {
            gain = min(max(value, HostSpeakersConfig.gainRange.lowerBound), HostSpeakersConfig.gainRange.upperBound)
            parts.append("level \(MixerToolbox.db(gain ?? 0))")
        }
        guard route != nil || deviceUID != nil || gain != nil else {
            throw ToolError("Nothing to change: pass route, device or gain_db.")
        }
        let summary = "Speakers: " + parts.joined(separator: ", ")
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: "set_speakers", summary: summary, outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
        // An abrupt jump in loudness, like the monitor level: a human confirms it.
        let current = host.settings.speakers
        let louder = (gain ?? current.gainDB) - current.gainDB > 6
            || (route?.usesSpeakers == true && !current.route.usesSpeakers && (gain ?? current.gainDB) > 0)
        if louder {
            let request = AgentApprovalRequest(client: client, title: "\(summary)?", detail: "The AI wants to make the speakers louder. Check their volume first.")
            guard await agent.requestApproval(request) else {
                agent.record(AgentAction(client: client, tool: "set_speakers", summary: summary, outcome: .refused("the person declined")))
                throw ToolError("The user declined: \(summary).")
            }
        }
        Self.setSpeakers(host: host, mixer: mixer, route: route, deviceUID: deviceUID, gainDB: gain)
        agent.record(AgentAction(client: client, tool: "set_speakers", summary: summary), paths: [Self.speakersTouchPath, Self.monitorMutePath])
        guard case .object(var result) = speakersSnapshot() else { return .object(["ok": .bool(true)]) }
        result["ok"] = .bool(true)
        return .object(result)
    }
}
