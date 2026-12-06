import Foundation

/// MCP: миксы выходов (HP, LINE 3/4) и ALT-мониторы.
extension MixerToolbox {
    func outputMixTools() -> [MCPTool] {
        [
            MCPTool(
                name: "get_output_mix",
                title: "Микс выхода",
                description: "Миксы наушников и LINE 3/4 (cue): источник (MIX — выход слушает основной микс, CUE — свой микс), моно, PRE/POST и посыл каждой полосы и AUX-возврата (level_db, pan, mute). Без output — все активные миксы. Ещё состояние ALT-мониторов.",
                inputSchema: Schema.object(["output": Schema.string("Имя выхода: \"HP\", \"LINE 3/4\" (или cue1, cue2)")]),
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
                title: "Править микс выхода",
                description: """
                Микс выхода HP или LINE 3/4. channels — {"ANALOG 1": {"level_db": -6, "pan": -0.3, "mute": false}, "AUX 1": -10} \
                (число — только уровень). source: mix|cue — что слышно на выходе: основной микс или этот cue-микс. \
                copy_from_main — сначала скопировать в cue уровни, pan и mute основного микса. post_fader — посылы после фейдера. \
                Если микс слышен (source=cue), подъём посыла больше чем на 10 dB выше −30 dB требует подтверждения человека.
                """,
                inputSchema: Schema.object([
                    "output": Schema.string("\"HP\" или \"LINE 3/4\""),
                    "source": Schema.enumeration(["mix", "cue"], "MIX — основной микс, CUE — этот микс"),
                    "mono": Schema.bool("Моно на выходе"),
                    "post_fader": Schema.bool("Посылы на этот cue после фейдера полосы"),
                    "copy_from_main": Schema.bool("Скопировать основной микс в этот cue перед остальными изменениями"),
                    "channels": .object([
                        "type": .string("object"),
                        "description": .string("Полоса или AUX → {level_db (−144…12), pan (−1…1), mute} или просто число dB"),
                        "additionalProperties": .object(["type": .array([.string("number"), .string("object")])]),
                    ]),
                ], required: ["output"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setOutputMix(args, client: client) },
            MCPTool(
                name: "set_alt_monitor",
                title: "ALT-мониторы",
                description: """
                Переключение мониторов MAIN/ALT. monitor: main | alt1 (alt2 у приборов с двумя ALT). alt_count — сколько выходов \
                назначено ALT (на Twin X максимум 1: ALT — выход LINE 3/4, и пока он ALT, cue-микс LINE 3/4 выключен). \
                alt_trim_db — подстройка уровня ALT (−30…30); подъём больше чем на 10 dB требует подтверждения.
                """,
                inputSchema: Schema.object([
                    "monitor": Schema.enumeration(["main", "alt1", "alt2"], "Что звучит"),
                    "alt_count": Schema.number("Сколько ALT-мониторов включено, 0…MaxAltMons"),
                    "alt_trim_db": Schema.number("Подстройка уровня ALT 1, dB"),
                ]),
                readOnly: false
            ) { [unowned self] args, client in try await self.setAltMonitor(args, client: client) },
        ]
    }

    // MARK: - Чтение

    func outputMix(_ name: String) throws -> OutputMix {
        guard let mix = mixer.outputMix(named: name) else {
            throw ToolError("Нет выхода «\(name)». Есть: \(mixer.outputMixes.map(\.name).joined(separator: ", "))")
        }
        guard mixer.bool(mix.outputPath + "/Active") else {
            throw ToolError("Микс \(mix.name) сейчас выключен (выход назначен ALT-монитором). Его можно вернуть: set_alt_monitor alt_count=0.")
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

    // MARK: - Запись

    private func setOutputMix(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard let name = args["output"]?.stringValue else { throw ToolError("Нужен output") }
        let mix = try outputMix(name)
        var writes: [Write] = []
        if args["copy_from_main"]?.boolValue == true {
            for (path, value) in mixer.copyMainMixWrites(to: mix) {
                writes.append(Write(path, value, continuous: !path.hasSuffix("/Bypass"), label: "копия основного микса"))
            }
            // В журнал — одна строка, а не по строке на посыл.
            if !writes.isEmpty { writes[0] = Write(writes[0].path, writes[0].value, continuous: writes[0].continuous, label: "копия основного микса (\(writes.count) записей)") }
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
                    guard mixer.sendHasPan(item.send) else { throw ToolError("У \(item.name) в cue нет панорамы (стерео-возврат).") }
                    let value = clamp(pan, -1, 1)
                    writes.append(Write(item.send + "/Pan", .number(value), continuous: true, label: "\(item.name) pan \(String(format: "%.2f", value))"))
                }
                if let mute { writes.append(Write(item.send + "/Bypass", .bool(mute), label: "\(item.name) \(mute ? "mute" : "unmute")")) }
            }
        }
        if let mono = args["mono"]?.boolValue {
            writes.append(Write(mix.outputPath + "/MixToMono", .bool(mono), label: "MONO \(mono ? "вкл" : "выкл")"))
        }
        if let post = args["post_fader"]?.boolValue {
            writes.append(Write(mix.postFaderPath, .bool(post), label: post ? "POST" : "PRE"))
        }
        var finalSource = mixer.source(of: mix)
        if let raw = args["source"]?.stringValue {
            guard let source = OutputMixSource.allCases.first(where: { $0.title.lowercased() == raw.lowercased() || $0.rawValue == raw.lowercased() }) else {
                throw ToolError("source: mix или cue")
            }
            finalSource = source
            // Источник последним: сначала собрать микс, потом переключить выход на него.
            writes.append(Write(mix.outputPath + "/MixInSource", .string(source.rawValue), label: "источник \(source.title)"))
        }
        if finalSource == .cue, !raised.isEmpty {
            try await approve(client: client, title: "Поднять посылы в \(mix.name)?",
                              detail: "Микс слышен на выходе \(mix.name): " + raised.joined(separator: ", ") + ".")
        }
        return try await perform(writes, tool: "set_output_mix", subject: mix.name, client: client)
    }

    private func mixSource(_ name: String, in sources: [(node: String, name: String, send: String)]) throws -> (node: String, name: String, send: String) {
        let key = name.lowercased().replacingOccurrences(of: " ", with: "")
        if let match = sources.first(where: { $0.name.lowercased().replacingOccurrences(of: " ", with: "") == key }) { return match }
        // Левое имя стереопары («ANALOG 1» для «ANALOG 1/2») и номер полосы — через общий разбор полос.
        if let index = try? channel(["channel": .string(name)]),
           let match = sources.first(where: { $0.node == "\(Self.device)/inputs/\(index)" }) {
            return match
        }
        throw ToolError("В миксе нет «\(name)». Есть: \(sources.map(\.name).joined(separator: ", "))")
    }

    private func setAltMonitor(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let alt = mixer.altMonitors
        guard alt.isAvailable else { throw ToolError("У прибора нет ALT-мониторов.") }
        var writes: [Write] = []
        var enabledCount = alt.enabled.count
        var selection = alt.selection

        var wanted: Int?
        if let raw = args["monitor"]?.stringValue?.lowercased().replacingOccurrences(of: " ", with: "") {
            switch raw {
            case "main", "0": wanted = 0
            case "alt", "alt1", "1": wanted = 1
            case "alt2", "2": wanted = 2
            default: throw ToolError("monitor: main, alt1 или alt2")
            }
        } else if let number = args["monitor"]?.doubleValue {
            wanted = Int(number)
        }

        if let count = args["alt_count"]?.doubleValue.map({ Int($0) }) {
            let limit = min(alt.maxAlts, alt.outputs.count)
            guard (0...limit).contains(count) else { throw ToolError("alt_count: 0…\(limit)") }
            // Выключаемый ALT не должен оставаться выбранным.
            if selection > count, (wanted ?? selection) > count {
                writes.append(Write("\(Self.device)/AltMonSelection", .number(0), label: "монитор MAIN"))
                selection = 0
            }
            for (position, output) in alt.outputs.enumerated() where position < limit {
                let on = position < count
                let path = "\(Self.device)/outputs/\(output)/AltMonEnabled"
                if mixer.bool(path) != on {
                    let outputName = mixer.string("\(Self.device)/outputs/\(output)/Name") ?? "OUT \(output)"
                    writes.append(Write(path, .bool(on), label: on ? "\(outputName) → ALT \(position + 1)" : "\(outputName) снова обычный выход"))
                }
            }
            enabledCount = count
        }

        if let trim = args["alt_trim_db"]?.doubleValue, let output = alt.outputs.first {
            let path = "\(Self.device)/outputs/\(output)/AltMonTrim"
            let value = clamp(trim, -30, 30)
            let current = mixer.double(path) ?? 0
            if value > current + 10 {
                try await approve(client: client, title: "Поднять ALT на \(String(format: "%.0f", value - current)) dB?",
                                  detail: "Подстройка ALT-мониторов: \(Self.db(current)) → \(Self.db(value)).")
            }
            writes.append(Write(path, .number(value), continuous: true, label: "ALT trim \(Self.db(value))"))
        }

        if let wanted {
            guard wanted <= enabledCount else {
                throw ToolError(enabledCount == 0
                    ? "ALT-мониторы не назначены. Сначала alt_count=1 (на Twin X ALT — выход LINE 3/4)."
                    : "Есть только ALT 1…\(enabledCount).")
            }
            writes.append(Write("\(Self.device)/AltMonSelection", .number(Double(wanted)), label: "монитор \(AltMonitors.label(wanted))"))
        }
        return try await perform(writes, tool: "set_alt_monitor", subject: "Мониторы", client: client)
    }
}
