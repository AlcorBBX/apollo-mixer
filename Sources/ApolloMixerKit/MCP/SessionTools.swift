import Foundation

/// Инструменты MCP для сессий, сцен, A/B, пресетов и отмены. Записи идут через `AgentControl`
/// так же, как у остальных инструментов: проверка доступа, подтверждение опасного, журнал.
@MainActor
public final class SessionToolbox {
    public let sessions: SessionManager
    private var mixer: MixerState { sessions.mixer }
    private var agent: AgentControl { mixer.agent }
    private let channels: MixerToolbox

    public init(sessions: SessionManager, channels: MixerToolbox) {
        self.sessions = sessions
        self.channels = channels
    }

    public func register(on server: MCPServer) {
        for tool in tools() { server.register(tool) }
    }

    func tools() -> [MCPTool] {
        [
            MCPTool(
                name: "list_sessions",
                title: "Сессии и сцены",
                description: "Сохранённые сессии (файлы), сцены, состояние A/B и открытая сессия.",
                inputSchema: Schema.object([:]), readOnly: true
            ) { [unowned self] _, client in
                self.agent.noteRead(client: client)
                return self.listSessions()
            },
            MCPTool(
                name: "save_session",
                title: "Сохранить сессию",
                description: "Сохраняет весь микшер (полосы, посылы, вставки UAD с параметрами, монитор, AUX, CPU-цепочки) в файл. "
                    + "name — имя в папке приложения или абсолютный путь.",
                inputSchema: Schema.object(["name": Schema.string("Имя сессии или путь к .apollosession")], required: ["name"]),
                readOnly: false
            ) { [unowned self] args, client in
                try self.saveSession(args, client: client)
            },
            MCPTool(
                name: "load_session",
                title: "Загрузить сессию",
                description: "Загружает сессию: записывает только то, что отличается от текущего микшера, и восстанавливает CPU-цепочки. "
                    + "Включение 48V и резкий подъём мониторов подтверждает человек. dry_run: true — только показать разницу.",
                inputSchema: Schema.object([
                    "name": Schema.string("Имя из list_sessions или путь"),
                    "dry_run": Schema.bool("Только посчитать разницу, ничего не менять"),
                ], required: ["name"]),
                readOnly: false
            ) { [unowned self] args, client in
                try await self.loadSession(args, client: client)
            },
            MCPTool(
                name: "save_scene",
                title: "Сохранить сцену",
                description: "Запоминает текущий микс как сцену (без CPU-цепочек). Сцена с тем же именем перезаписывается.",
                inputSchema: Schema.object(["name": Schema.string("Имя сцены")], required: ["name"]),
                readOnly: false
            ) { [unowned self] args, client in
                try self.saveScene(args, client: client)
            },
            MCPTool(
                name: "recall_scene",
                title: "Вызвать сцену",
                description: "Применяет сцену (только разницу). Имя — из list_sessions.",
                inputSchema: Schema.object(["name": Schema.string("Имя сцены")], required: ["name"]),
                readOnly: false
            ) { [unowned self] args, client in
                try await self.recallScene(args, client: client)
            },
            MCPTool(
                name: "toggle_ab",
                title: "A/B",
                description: "Переключает вариант микса A/B: текущий запоминается, в микшер приходит другой. Первый вызов копирует текущий микс в оба варианта.",
                inputSchema: Schema.object([:]), readOnly: false
            ) { [unowned self] _, client in
                try await self.toggleAB(client: client)
            },
            MCPTool(
                name: "list_presets",
                title: "Пресеты",
                description: "Пресеты полос (kind=strip: преамп, Unison, вставки с параметрами) и UAD-плагинов (kind=plugin, можно отфильтровать plugin).",
                inputSchema: Schema.object([
                    "kind": Schema.enumeration(["strip", "plugin"], "Какие пресеты; без него — все"),
                    "plugin": Schema.string("Имя плагина для kind=plugin"),
                ]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                return self.listPresets(args)
            },
            MCPTool(
                name: "save_preset",
                title: "Сохранить пресет",
                description: "kind=strip — пресет полосы channel; kind=plugin — пресет плагина в слоте slot полосы channel.",
                inputSchema: Schema.object([
                    "kind": Schema.enumeration(["strip", "plugin"], "Тип пресета"),
                    "name": Schema.string("Имя пресета"),
                    "channel": Schema.channel,
                    "slot": Schema.slot,
                ], required: ["kind", "name", "channel"]),
                readOnly: false
            ) { [unowned self] args, client in
                try self.savePreset(args, client: client)
            },
            MCPTool(
                name: "apply_preset",
                title: "Применить пресет",
                description: "kind=strip — пресет полосы на channel (ставит плагины во вставки и Unison, крутит параметры); "
                    + "kind=plugin — пресет на плагин в slot (плагин в слоте должен совпадать).",
                inputSchema: Schema.object([
                    "kind": Schema.enumeration(["strip", "plugin"], "Тип пресета"),
                    "name": Schema.string("Имя пресета из list_presets"),
                    "channel": Schema.channel,
                    "slot": Schema.slot,
                ], required: ["kind", "name", "channel"]),
                readOnly: false
            ) { [unowned self] args, client in
                try await self.applyPreset(args, client: client)
            },
            MCPTool(
                name: "undo",
                title: "Отменить",
                description: "Отменяет последний шаг истории (свой или человека). steps — сколько шагов.",
                inputSchema: Schema.object(["steps": Schema.number("Сколько шагов, по умолчанию 1")]),
                readOnly: false
            ) { [unowned self] args, client in
                try await self.history(undo: true, args, client: client)
            },
            MCPTool(
                name: "redo",
                title: "Повторить",
                description: "Повторяет отменённый шаг истории.",
                inputSchema: Schema.object(["steps": Schema.number("Сколько шагов, по умолчанию 1")]),
                readOnly: false
            ) { [unowned self] args, client in
                try await self.history(undo: false, args, client: client)
            },
        ]
    }

    // MARK: - Чтение

    func listSessions() -> JSONValue {
        let files: [JSONValue] = sessions.savedSessions().map { url in
            .object(["name": .string(url.deletingPathExtension().lastPathComponent), "path": .string(url.path)])
        }
        let scenes: [JSONValue] = sessions.scenes.map { scene in
            .object([
                "name": .string(scene.name),
                "active": .bool(scene.id == sessions.activeScene),
                "values": .number(Double(scene.values.count)),
            ])
        }
        return .object([
            "sessions": .array(files),
            "current_session": sessions.currentURL.map { .string($0.path) } ?? .null,
            "scenes": .array(scenes),
            "ab_active": .string(sessions.activeSlot.rawValue),
            "undo": .array(mixer.history.undoStack.suffix(10).reversed().map { .string($0.label) }),
            "redo": .array(mixer.history.redoStack.suffix(10).reversed().map { .string($0.label) }),
        ])
    }

    func listPresets(_ args: [String: JSONValue]) -> JSONValue {
        let kind = args["kind"]?.stringValue
        var result: [String: JSONValue] = [:]
        if kind == nil || kind == "strip" {
            result["strip"] = .array(sessions.stripPresets().map { preset in
                .object([
                    "name": .string(preset.name),
                    "source": preset.source.map(JSONValue.string) ?? .null,
                    "plugins": .array(preset.plugins.map(JSONValue.string)),
                ])
            })
        }
        if kind == nil || kind == "plugin" {
            let filter = args["plugin"]?.stringValue?.lowercased()
            result["plugin"] = .array(sessions.presets.allPluginPresets()
                .filter { filter == nil || $0.plugin.lowercased().contains(filter!) }
                .map { preset in
                    .object([
                        "name": .string(preset.name),
                        "plugin": .string(PresetStore.displayName(preset.plugin)),
                        "parameters": .number(Double(preset.parameters.count)),
                    ])
                })
        }
        return .object(result)
    }

    // MARK: - Запись

    private func requireWrite(_ tool: String, _ summary: String, client: String) throws {
        guard mixer.connection == .connected else { throw ToolError("Нет связи с UA Mixer Engine.") }
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: tool, summary: summary, outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
    }

    private func saveSession(_ args: [String: JSONValue], client: String) throws -> JSONValue {
        guard let name = args["name"]?.stringValue, !name.isEmpty else { throw ToolError("Нужно name") }
        let url = sessions.sessionURL(name)
        do {
            try sessions.save(to: url)
        } catch {
            throw ToolError("Не сохранилось: \(error)")
        }
        agent.record(AgentAction(client: client, tool: "save_session", summary: "Сессия сохранена: \(url.lastPathComponent)"))
        return .object(["ok": .bool(true), "path": .string(url.path), "message": .string(sessions.lastMessage ?? "")])
    }

    /// Подтверждения перед применением чужих значений: 48V и резкий подъём мониторов.
    private func approveDangers(_ values: [String: JSONValue], client: String, what: String) async throws -> Bool {
        let diff = mixer.diff(to: values)
        for change in diff.all where change.path.hasSuffix("/CRMonitorLevel") {
            let old = change.old?.doubleValue ?? -96, new = change.new.doubleValue ?? -96
            if new > old + 10, new > -30 {
                try await approve(client: client, title: "\(what): поднять мониторы до \(MixerToolbox.db(new))?",
                                  detail: "Сейчас \(MixerToolbox.db(old)). Резкий подъём громкости может быть опасен для ушей и колонок.")
            }
        }
        let phantom = sessions.phantomChannels(in: values)
        guard !phantom.isEmpty else { return false }
        try await approve(client: client, title: "\(what): включить 48V на \(phantom.joined(separator: ", "))?",
                          detail: "Ленточные и некоторые динамические микрофоны можно повредить.")
        return true
    }

    private func approve(client: String, title: String, detail: String) async throws {
        let approved = await agent.requestApproval(AgentApprovalRequest(client: client, title: title, detail: detail))
        guard approved else {
            agent.record(AgentAction(client: client, tool: "approval", summary: title, outcome: .refused("человек отклонил")))
            throw ToolError("Пользователь отклонил: \(title)")
        }
    }

    private func finish(_ report: ApplyReport, tool: String, summary: String, client: String) -> JSONValue {
        let outcome: AgentAction.Outcome = report.isClean ? .done : .failed(report.summary)
        agent.record(AgentAction(client: client, tool: tool, summary: "\(summary): \(report.summary)", outcome: outcome), paths: report.paths)
        var result: [String: JSONValue] = [
            "ok": .bool(report.isClean),
            "changed": .number(Double(report.applied)),
            "summary": .string(report.summary),
        ]
        if !report.failed.isEmpty { result["errors"] = .array(report.failed.prefix(20).map(JSONValue.string)) }
        if !report.pluginFailures.isEmpty { result["plugins_not_loaded"] = .array(report.pluginFailures.map(JSONValue.string)) }
        if !report.skipped.isEmpty { result["skipped"] = .array(report.skipped.map(JSONValue.string)) }
        return .object(result)
    }

    private func loadSession(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard let name = args["name"]?.stringValue, !name.isEmpty else { throw ToolError("Нужно name") }
        let url = sessions.sessionURL(name)
        let snapshot: MixerSnapshot
        do {
            snapshot = try sessions.read(url)
        } catch {
            let known = sessions.savedSessions().map { $0.deletingPathExtension().lastPathComponent }
            throw ToolError("Не прочитать \(url.path): \(error). Есть: \(known.joined(separator: ", "))")
        }
        if args["dry_run"]?.boolValue == true {
            agent.noteRead(client: client)
            let diff = mixer.diff(to: snapshot.values)
            return .object([
                "session": .string(snapshot.name),
                "changes": .number(Double(diff.count)),
                "plugin_changes": .array(diff.plugins.map { .string("\(mixer.historyLabel($0.path)): \($0.new.stringValue ?? "")") }),
                "sample": .array(diff.all.prefix(40).map { .string("\(mixer.historyLabel($0.path)) → \($0.new.rendered())") }),
                "missing": .number(Double(diff.missing.count)),
                "cpu_chains": .number(Double(snapshot.host?.count ?? 0)),
            ])
        }
        try requireWrite("load_session", "Загрузка «\(snapshot.name)»", client: client)
        let phantom = try await approveDangers(snapshot.values, client: client, what: "Сессия «\(snapshot.name)»")
        let report = await sessions.load(snapshot, url: url, allowPhantom: phantom, source: .agent(client))
        return finish(report, tool: "load_session", summary: "Сессия «\(snapshot.name)»", client: client)
    }

    private func saveScene(_ args: [String: JSONValue], client: String) throws -> JSONValue {
        guard let name = args["name"]?.stringValue, !name.isEmpty else { throw ToolError("Нужно name") }
        guard mixer.connection == .connected else { throw ToolError("Нет связи с UA Mixer Engine.") }
        let scene = sessions.saveScene(name)
        agent.record(AgentAction(client: client, tool: "save_scene", summary: "Сцена «\(name)» сохранена"))
        return .object(["ok": .bool(true), "scene": .string(scene.name), "values": .number(Double(scene.values.count))])
    }

    private func recallScene(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard let name = args["name"]?.stringValue, let scene = sessions.scene(named: name) else {
            throw ToolError("Нет сцены «\(args["name"]?.stringValue ?? "")». Есть: \(sessions.scenes.map(\.name).joined(separator: ", "))")
        }
        try requireWrite("recall_scene", "Сцена «\(scene.name)»", client: client)
        let phantom = try await approveDangers(scene.values, client: client, what: "Сцена «\(scene.name)»")
        let report = await sessions.recallScene(scene.id, allowPhantom: phantom, source: .agent(client)) ?? ApplyReport()
        return finish(report, tool: "recall_scene", summary: "Сцена «\(scene.name)»", client: client)
    }

    private func toggleAB(client: String) async throws -> JSONValue {
        try requireWrite("toggle_ab", "A/B", client: client)
        let report = await sessions.toggleAB(source: .agent(client)) ?? ApplyReport()
        return finish(report, tool: "toggle_ab", summary: "A/B → \(sessions.activeSlot.rawValue)", client: client)
    }

    private func savePreset(_ args: [String: JSONValue], client: String) throws -> JSONValue {
        guard let name = args["name"]?.stringValue, !name.isEmpty else { throw ToolError("Нужно name") }
        let index = try channels.channel(args)
        do {
            if args["kind"]?.stringValue == "plugin" {
                let (effect, _, _) = try channels.slot(args, channel: index)
                let preset = try sessions.savePluginPreset(name, effect: effect)
                agent.record(AgentAction(client: client, tool: "save_preset", summary: "Пресет «\(name)» для \(PresetStore.displayName(preset.plugin))"))
                return .object(["ok": .bool(true), "plugin": .string(PresetStore.displayName(preset.plugin)), "parameters": .number(Double(preset.parameters.count))])
            }
            let preset = try sessions.saveStripPreset(name, channel: index)
            agent.record(AgentAction(client: client, tool: "save_preset", summary: "Пресет полосы «\(name)» с \(mixer.inputName(index))"))
            return .object(["ok": .bool(true), "plugins": .array(preset.plugins.map(JSONValue.string))])
        } catch let error as ToolError {
            throw error
        } catch {
            throw ToolError("Не сохранилось: \(error)")
        }
    }

    private func applyPreset(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard let name = args["name"]?.stringValue?.lowercased() else { throw ToolError("Нужно name") }
        let index = try channels.channel(args)
        if args["kind"]?.stringValue == "plugin" {
            let (effect, slotLabel, _) = try channels.slot(args, channel: index)
            let plugin = mixer.string(effect + "/EffectName") ?? ""
            guard !plugin.isEmpty else { throw ToolError("Слот \(slotLabel) пуст.") }
            let all = sessions.pluginPresets(for: plugin)
            guard let preset = all.first(where: { $0.name.lowercased() == name }) else {
                throw ToolError("Нет пресета «\(name)» для \(PresetStore.displayName(plugin)). Есть: \(all.map(\.name).joined(separator: ", "))")
            }
            try requireWrite("apply_preset", "«\(preset.name)» → \(PresetStore.displayName(plugin))", client: client)
            do {
                let report = try await sessions.applyPluginPreset(preset, effect: effect, source: .agent(client))
                return finish(report, tool: "apply_preset", summary: "\(mixer.inputName(index)) · \(PresetStore.displayName(plugin)) ← «\(preset.name)»", client: client)
            } catch {
                throw ToolError("\(error)")
            }
        }
        let all = sessions.stripPresets()
        guard let preset = all.first(where: { $0.name.lowercased() == name }) else {
            throw ToolError("Нет пресета полосы «\(name)». Есть: \(all.map(\.name).joined(separator: ", "))")
        }
        try requireWrite("apply_preset", "«\(preset.name)» → \(mixer.inputName(index))", client: client)
        let report = await sessions.applyStripPreset(preset, channel: index, source: .agent(client))
        return finish(report, tool: "apply_preset", summary: "\(mixer.inputName(index)) ← «\(preset.name)»", client: client)
    }

    private func history(undo: Bool, _ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let steps = max(1, min(20, Int(args["steps"]?.doubleValue ?? 1)))
        let tool = undo ? "undo" : "redo"
        try requireWrite(tool, undo ? "Отмена" : "Повтор", client: client)
        var labels: [String] = []
        var total = ApplyReport()
        for _ in 0..<steps {
            let label = undo ? mixer.undoLabel : mixer.redoLabel
            guard let label else { break }
            let next = undo ? await mixer.undo() : await mixer.redo()
            guard let report = next else { break }
            labels.append(label)
            total.applied += report.applied
            total.failed += report.failed
            total.skipped += report.skipped
            total.pluginFailures += report.pluginFailures
            total.paths += report.paths
        }
        guard !labels.isEmpty else { throw ToolError(undo ? "Отменять нечего." : "Повторять нечего.") }
        var result = finish(total, tool: tool, summary: (undo ? "Отменено: " : "Повторено: ") + labels.joined(separator: ", "), client: client)
        if case .object(var fields) = result {
            fields["steps"] = .array(labels.map(JSONValue.string))
            result = .object(fields)
        }
        return result
    }
}
