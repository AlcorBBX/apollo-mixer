@preconcurrency import AVFoundation
import Foundation

/// Инструменты MCP для CPU-цепочек: сторонние Audio Units на процессоре Mac.
/// Звук идёт со входа Apollo через цепочку в пару VIRTUAL и возвращается в микшер её полосой.
@MainActor
public final class HostToolbox {
    public let host: AudioHost
    public let mixer: MixerState
    public let catalog: PluginCatalog
    /// Приложение открывает родное окно плагина по его id.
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

    /// Путь для подсветки полосы цепочки в UI.
    public static func touchPath(_ chainID: UUID) -> String { "host/\(chainID.uuidString)" }

    // MARK: - Создание цепочки (общая с UI)

    /// Новая цепочка. Полоса VIRTUAL, куда она пишет, становится стерео, хост включается.
    @discardableResult
    public static func createChain(host: AudioHost, mixer: MixerState, name: String, inputs: [Int], outputs: [Int]) -> UUID {
        let id = host.addChain(name: name, inputs: inputs, outputs: outputs)
        makeStereo(host: host, mixer: mixer, outputs: outputs)
        if !host.isEnabled { Task { await host.start() } }
        return id
    }

    /// Переводит цепочку на другую пару выходов. Полоса новой пары становится стерео.
    public static func moveChain(host: AudioHost, mixer: MixerState, id: UUID, outputs: [Int]) {
        host.updateChain(id) { $0.outputs = outputs }
        makeStereo(host: host, mixer: mixer, outputs: outputs)
    }

    private static func makeStereo(host: AudioHost, mixer: MixerState, outputs: [Int]) {
        guard outputs.count == 2, let strip = mixerStrip(forOutput: outputs[0], host: host, mixer: mixer),
              !mixer.bool("/devices/0/inputs/\(strip)/Stereo") else { return }
        mixer.set("/devices/0/inputs/\(strip)/Stereo", .bool(true))
    }

    /// Полоса микшера, в которую приходит канал выхода устройства (VIRTUAL 3 → полоса «VIRTUAL 3»).
    public static func mixerStrip(forOutput channel: Int, host: AudioHost, mixer: MixerState) -> Int? {
        guard let device = host.device ?? AudioDevices.apollo(), device.outputChannels.indices.contains(channel) else { return nil }
        let name = device.outputChannels[channel]
        return mixer.childIndices(of: "/devices/0/inputs").first { mixer.string("/devices/0/inputs/\($0)/Name") == name }
    }

    /// Слышен ли выход цепочки в микшере. `false` — полоса VIRTUAL есть, но Engine её выключил
    /// (на Twin X VIRTUAL-каналы делят ресурсы с Channel DSP Pairing). `nil` — полосы нет совсем
    /// (например, выход MON или HP).
    public static func outputActive(_ outputs: [Int], host: AudioHost, mixer: MixerState) -> Bool? {
        guard let first = outputs.first, let strip = mixerStrip(forOutput: first, host: host, mixer: mixer) else { return nil }
        return mixer.bool("/devices/0/inputs/\(strip)/Active")
    }

    /// Пары VIRTUAL (номер левого канала выхода), чья полоса в микшере включена и которые не заняты
    /// другими цепочками.
    public static func activeFreeVirtualPairs(host: AudioHost, mixer: MixerState, excluding chainID: UUID? = nil) -> [Int] {
        guard let device = host.device ?? AudioDevices.apollo() else { return [] }
        let used = Set(host.chains.filter { $0.id != chainID }.flatMap(\.outputs))
        return device.outputChannels.indices.filter { index in
            index + 1 < device.outputChannels.count
                && device.outputChannels[index].hasPrefix("VIRTUAL")
                && device.outputChannels[index + 1].hasPrefix("VIRTUAL")
                && !used.contains(index) && !used.contains(index + 1)
                && outputActive([index, index + 1], host: host, mixer: mixer) == true
        }
    }

    /// Подсказка, если выход цепочки в микшере не слышен.
    public static let inactiveOutputHint = "Полоса этой пары VIRTUAL выключена в Apollo, обработанный звук в микшер не попадает. Включи VIRTUAL-каналы: UAD Console → Settings → Hardware → Channel DSP Pairing → VIRTUAL CHANNELS — или перенеси цепочку на включённую пару."

    /// «MIC/LINE/HIZ 1» → «ANALOG 1»: так вход называется в микшере.
    public static func shortName(_ channel: String) -> String {
        if channel.hasPrefix("MIC/LINE"), let number = channel.split(separator: " ").last { return "ANALOG \(number)" }
        return channel
    }

    // MARK: - Список инструментов

    func tools() -> [MCPTool] {
        [
            MCPTool(
                name: "get_cpu_chains",
                title: "CPU-цепочки",
                description: "Цепочки сторонних плагинов (Audio Units) на процессоре Mac: вход Apollo → плагины → пара VIRTUAL, которая приходит в микшер своей полосой. Плюс состояние хоста: enabled — хост включён, running — вход Apollo открыт и звук идёт (вход открывается, только пока есть плагин не в байпасе), буфер, загрузка, задержка, входы и выходы устройства.",
                inputSchema: Schema.object([:]),
                readOnly: true
            ) { [unowned self] _, client in
                self.agent.noteRead(client: client)
                return self.snapshot()
            },
            MCPTool(
                name: "create_cpu_chain",
                title: "Новая CPU-цепочка",
                description: "Создаёт цепочку для сторонних плагинов и запускает хост. input — вход Apollo (\"ANALOG 1\", \"MIC/LINE 2\", \"S/PDIF L\"…). Выход — свободная пара VIRTUAL (или output). Сухой сигнал входа в микшере остаётся: если нужен только обработанный, приглуши полосу входа через set_channel.",
                inputSchema: Schema.object([
                    "input": Schema.string("Вход Apollo: ANALOG 1, ANALOG 2, S/PDIF L, AUX1 L…"),
                    "stereo": Schema.bool("Брать два соседних входа (input и следующий)"),
                    "output": Schema.string("Левый канал выхода: VIRTUAL 1, VIRTUAL 3. По умолчанию — первая свободная пара VIRTUAL"),
                    "name": Schema.string("Имя цепочки; по умолчанию имя входа"),
                ], required: ["input"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.createChain(args, client: client) },
            MCPTool(
                name: "remove_cpu_chain",
                title: "Удалить CPU-цепочку",
                description: "Удаляет цепочку вместе с её плагинами и их настройками.",
                inputSchema: Schema.object(["chain": Self.chainSchema], required: ["chain"]),
                readOnly: false
            ) { [unowned self] args, client in
                let chain = try self.chain(args)
                return try self.perform(tool: "remove_cpu_chain", summary: "CPU \(chain.name): удалить цепочку", chain: chain.id, client: client) {
                    self.host.removeChain(chain.id)
                    return ["removed": .string(chain.name)]
                }
            },
            MCPTool(
                name: "set_cpu_chain",
                title: "CPU-цепочка: вкл и уровень",
                description: "enabled — пропускать ли звук через цепочку; gain_db — выходной уровень цепочки (−60…+12 dB); output — перенести на другую пару (левый канал: VIRTUAL 1, VIRTUAL 3). Выход должен быть включённой полосой микшера (output_active в get_cpu_chains).",
                inputSchema: Schema.object([
                    "chain": Self.chainSchema,
                    "enabled": Schema.bool("Цепочка работает"),
                    "gain_db": Schema.number("Выходной уровень, dB"),
                    "output": Schema.string("Левый канал новой пары выходов: VIRTUAL 1, VIRTUAL 3"),
                ], required: ["chain"]),
                readOnly: false
            ) { [unowned self] args, client in
                let chain = try self.chain(args)
                var parts: [String] = []
                let enabled = args["enabled"]?.boolValue
                let gain = args["gain_db"]?.doubleValue.map { min(12, max(-60, $0)) }
                if let enabled { parts.append(enabled ? "вкл" : "выкл") }
                if let gain { parts.append("уровень \(MixerToolbox.db(gain))") }
                var newOutputs: [Int]?
                if let name = args["output"]?.stringValue {
                    guard let device = self.host.device ?? AudioDevices.apollo(),
                          let index = Self.channelIndex(name, in: device.outputChannels), index + 1 < device.outputChannels.count else {
                        throw ToolError("Выход «\(name)» не найден.")
                    }
                    let outputs = [index, index + 1]
                    if let clash = self.host.chains.first(where: { $0.id != chain.id && !Set($0.outputs).isDisjoint(with: outputs) }) {
                        throw ToolError("Выход \(device.outputChannels[index]) уже занят цепочкой «\(clash.name)».")
                    }
                    newOutputs = outputs
                    parts.append("выход \(self.host.channelLabel(outputs, output: true))")
                }
                guard !parts.isEmpty else { throw ToolError("Нечего менять: передай enabled, gain_db или output.") }
                return try self.perform(tool: "set_cpu_chain", summary: "CPU \(chain.name): " + parts.joined(separator: ", "), chain: chain.id, client: client) {
                    self.host.updateChain(chain.id) { config in
                        if let enabled { config.enabled = enabled }
                        if let gain { config.gainDB = gain }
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
                title: "Плагины для CPU",
                description: "Audio Units-эффекты, которые можно поставить в CPU-цепочку (UAD сюда не входят — для них слоты Apollo).",
                inputSchema: Schema.object([
                    "query": Schema.string("Поиск по названию, вендору, категории"),
                    "limit": Schema.number("Сколько вернуть, по умолчанию 50"),
                ]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                let found = self.effects(args["query"]?.stringValue ?? "")
                let limit = Int(args["limit"]?.doubleValue ?? 50)
                return .object([
                    "total": .number(Double(found.count)),
                    "plugins": .array(found.prefix(max(1, limit)).map { entry in
                        .object(["name": .string(entry.name), "vendor": .string(entry.vendor), "category": .string(entry.category ?? "")])
                    }),
                ])
            },
            MCPTool(
                name: "add_cpu_plugin",
                title: "Поставить плагин в CPU-цепочку",
                description: "Ставит Audio Unit в цепочку: в конец или на position (1 — первым). plugin — имя из list_cpu_plugins, можно с вендором.",
                inputSchema: Schema.object([
                    "chain": Self.chainSchema,
                    "plugin": Schema.string("Имя плагина, например \"TONE3000\" или \"FabFilter: Pro-Q 4\""),
                    "position": Schema.number("Место в цепочке, с 1"),
                ], required: ["chain", "plugin"]),
                readOnly: false
            ) { [unowned self] args, client in try await self.addPlugin(args, client: client) },
            MCPTool(
                name: "remove_cpu_plugin",
                title: "Убрать плагин из CPU-цепочки",
                description: "Убирает плагин из цепочки. plugin — id из get_cpu_chains или имя.",
                inputSchema: Schema.object(["chain": Self.chainSchema, "plugin": Self.pluginSchema], required: ["chain", "plugin"]),
                readOnly: false
            ) { [unowned self] args, client in
                let (chain, slot) = try self.plugin(args)
                return try self.perform(tool: "remove_cpu_plugin", summary: "CPU \(chain.name): убрать \(slot.name)", chain: chain.id, client: client) {
                    self.host.removePlugin(slot.id)
                    return ["removed": .string(slot.name)]
                }
            },
            MCPTool(
                name: "get_cpu_plugin",
                title: "Параметры CPU-плагина",
                description: "Параметры Audio Unit: id, имя, значение в его единицах, диапазон, единицы, варианты для ступенчатых. Многие плагины показывают тут не всё — остальное только в их окне.",
                inputSchema: Schema.object([
                    "chain": Self.chainSchema,
                    "plugin": Self.pluginSchema,
                    "query": Schema.string("Только параметры, в имени которых есть это"),
                ], required: ["chain", "plugin"]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                let (_, slot) = try self.plugin(args)
                let unit = try self.unit(slot)
                let query = args["query"]?.stringValue?.lowercased() ?? ""
                let parameters = Self.parameters(unit).filter { query.isEmpty || $0.displayName.lowercased().contains(query) }
                return .object([
                    "plugin": .string(slot.name),
                    "bypass": .bool(slot.bypass),
                    "latency_ms": .number(Self.round(unit.auAudioUnit.latency * 1000)),
                    "parameters": .array(parameters.prefix(300).map(Self.describe)),
                ])
            },
            MCPTool(
                name: "set_cpu_plugin",
                title: "CPU-плагин: обход и параметры",
                description: "bypass — обход плагина. parameters — {id или имя параметра: значение}; число — в единицах параметра (как value в get_cpu_plugin), текст — вариант ступенчатого.",
                inputSchema: Schema.object([
                    "chain": Self.chainSchema,
                    "plugin": Self.pluginSchema,
                    "bypass": Schema.bool("Обход плагина"),
                    "parameters": .object([
                        "type": .string("object"),
                        "additionalProperties": .object(["type": .array([.string("number"), .string("string")])]),
                    ]),
                ], required: ["chain", "plugin"]),
                readOnly: false
            ) { [unowned self] args, client in try self.setPlugin(args, client: client) },
            MCPTool(
                name: "open_cpu_plugin_window",
                title: "Показать CPU-плагин",
                description: "Открывает у пользователя родное окно стороннего плагина.",
                inputSchema: Schema.object(["chain": Self.chainSchema, "plugin": Self.pluginSchema], required: ["chain", "plugin"]),
                readOnly: true
            ) { [unowned self] args, client in
                self.agent.noteRead(client: client)
                let (chain, slot) = try self.plugin(args)
                _ = try self.unit(slot)
                guard let open = self.openPluginWindow else { throw ToolError("Окна плагинов недоступны.") }
                open(slot.id)
                return .object(["ok": .bool(true), "opened": .string("\(chain.name) · \(slot.name)")])
            },
        ]
    }

    static let chainSchema: JSONValue = .object([
        "type": .string("string"),
        "description": .string("Имя цепочки из get_cpu_chains (например \"ANALOG 1\") или её id"),
    ])

    static let pluginSchema: JSONValue = .object([
        "type": .array([.string("string"), .string("integer")]),
        "description": .string("Плагин в цепочке: id, имя или номер (с 1)"),
    ])

    // MARK: - Снимок

    func snapshot() -> JSONValue {
        let device = host.device ?? AudioDevices.apollo()
        var result: [String: JSONValue] = [
            "enabled": .bool(host.isEnabled),
            "running": .bool(host.isRunning),
            "buffer_frames": .number(Double(host.settings.bufferFrames)),
            "cpu_load": .number(Self.round(host.load * 100)),
            "overloads": .number(Double(host.overloads)),
        ]
        if case .failed(let reason) = host.state { result["error"] = .string(reason) }
        if let device {
            result["device_inputs"] = .array(device.inputChannels.map { .string(Self.shortName($0)) })
            result["device_outputs"] = .array(device.outputChannels.map(JSONValue.string))
        }
        result["chains"] = .array(host.chains.map { chain in
            var item: [String: JSONValue] = [
                "id": .string(chain.id.uuidString),
                "name": .string(chain.name),
                "input": .string(host.channelLabel(chain.inputs, output: false)),
                "output": .string(host.channelLabel(chain.outputs, output: true)),
                "output_active": Self.outputActive(chain.outputs, host: host, mixer: mixer).map(JSONValue.bool) ?? .null,
                "enabled": .bool(chain.enabled),
                "gain_db": .number(Self.round(chain.gainDB)),
                "plugins": .array(chain.plugins.enumerated().map { index, slot in
                    var plugin: [String: JSONValue] = [
                        "position": .number(Double(index + 1)),
                        "id": .string(slot.id.uuidString),
                        "name": .string(slot.name),
                        "vendor": .string(slot.vendor),
                        "bypass": .bool(slot.bypass),
                        "loaded": .bool(host.unit(for: slot.id) != nil),
                    ]
                    if let error = host.pluginErrors[slot.id] { plugin["error"] = .string(error) }
                    return .object(plugin)
                }),
            ]
            if let latency = host.latencyMS(chain.id) { item["latency_ms"] = .number(Self.round(latency)) }
            if let peaks = host.peaks[chain.id] { item["peak_db"] = .array(peaks.map { .number(Self.round(Self.dB($0))) }) }
            return .object(item)
        })
        return .object(result)
    }

    // MARK: - Действия

    private func createChain(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        guard let device = host.device ?? AudioDevices.apollo() else { throw ToolError("Apollo не найден среди аудиоустройств.") }
        guard let inputName = args["input"]?.stringValue else { throw ToolError("Нужен input") }
        guard let input = Self.channelIndex(inputName, in: device.inputChannels) else {
            throw ToolError("Вход «\(inputName)» не найден. Входы: " + device.inputChannels.map(Self.shortName).joined(separator: ", "))
        }
        let stereo = args["stereo"]?.boolValue ?? false
        if stereo, input + 1 >= device.inputChannels.count { throw ToolError("Для стерео нужен вход с соседом справа.") }
        let inputs = stereo ? [input, input + 1] : [input]

        let output: Int
        if let name = args["output"]?.stringValue {
            guard let index = Self.channelIndex(name, in: device.outputChannels), index + 1 < device.outputChannels.count else {
                throw ToolError("Выход «\(name)» не найден. Выходы: " + device.outputChannels.joined(separator: ", "))
            }
            output = index
        } else {
            // Сначала пара, чья полоса в микшере включена: в выключенную звук уйдёт в никуда.
            let used = Set(host.chains.flatMap(\.outputs))
            let virtual = device.outputChannels.indices.filter { device.outputChannels[$0].hasPrefix("VIRTUAL") }
            let free = stride(from: virtual.first ?? 0, through: (virtual.last ?? 0) - 1, by: 2)
                .filter { virtual.contains($0) && !used.contains($0) && !used.contains($0 + 1) }
            guard let pick = Self.activeFreeVirtualPairs(host: host, mixer: mixer).first ?? free.first else {
                throw ToolError("Свободных пар VIRTUAL нет: укажи output или удали цепочку.")
            }
            output = pick
        }
        let outputs = [output, output + 1]
        if let clash = host.chains.first(where: { !Set($0.outputs).isDisjoint(with: outputs) }) {
            throw ToolError("Выход \(device.outputChannels[output]) уже занят цепочкой «\(clash.name)».")
        }
        let name = args["name"]?.stringValue ?? Self.shortName(device.inputChannels[input])
        let summary = "CPU: новая цепочка \(name) (\(Self.shortName(device.inputChannels[input])) → \(device.outputChannels[output])/\(device.outputChannels[output + 1]))"
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: "create_cpu_chain", summary: summary, outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
        let id = Self.createChain(host: host, mixer: mixer, name: name, inputs: inputs, outputs: outputs)
        agent.record(AgentAction(client: client, tool: "create_cpu_chain", summary: summary), paths: [Self.touchPath(id)])
        var result: [String: JSONValue] = ["ok": .bool(true), "id": .string(id.uuidString), "name": .string(name),
                                           "mixer_strip": .string("VIRTUAL — полоса \(device.outputChannels[output]) в микшере")]
        if Self.outputActive(outputs, host: host, mixer: mixer) == false { result["warning"] = .string(Self.inactiveOutputHint) }
        return .object(result)
    }

    private func addPlugin(_ args: [String: JSONValue], client: String) async throws -> JSONValue {
        let chain = try chain(args)
        guard let query = args["plugin"]?.stringValue, !query.isEmpty else { throw ToolError("Нужен plugin") }
        guard let entry = findEffect(query) else {
            let close = effects(query).prefix(8).map { "\($0.vendor): \($0.name)" }
            throw ToolError("Плагин «\(query)» не найден среди AU-эффектов." + (close.isEmpty ? "" : " Похожие: " + close.joined(separator: ", ")))
        }
        let position = args["position"]?.doubleValue.map { max(0, Int($0) - 1) }
        let summary = "CPU \(chain.name): поставить \(entry.name)"
        if let refusal = agent.writeRefusal() {
            agent.record(AgentAction(client: client, tool: "add_cpu_plugin", summary: summary, outcome: .refused(refusal)))
            throw ToolError(refusal)
        }
        guard let id = await host.addPlugin(entry, to: chain.id, at: position) else {
            let reason = host.pluginErrors[chain.id] ?? "не удалось"
            agent.record(AgentAction(client: client, tool: "add_cpu_plugin", summary: summary, outcome: .failed(reason)))
            throw ToolError(reason)
        }
        if let error = host.pluginErrors[id] {
            agent.record(AgentAction(client: client, tool: "add_cpu_plugin", summary: summary, outcome: .failed(error)), paths: [Self.touchPath(chain.id)])
            throw ToolError("\(entry.name) добавлен, но не загрузился: \(error)")
        }
        agent.record(AgentAction(client: client, tool: "add_cpu_plugin", summary: summary), paths: [Self.touchPath(chain.id)])
        return .object(["ok": .bool(true), "id": .string(id.uuidString), "plugin": .string(entry.name), "loaded": .bool(host.unit(for: id) != nil)])
    }

    private func setPlugin(_ args: [String: JSONValue], client: String) throws -> JSONValue {
        let (chain, slot) = try plugin(args)
        var labels: [String] = []
        var apply: [() -> Void] = []
        if let bypass = args["bypass"]?.boolValue {
            labels.append(bypass ? "обход" : "в работе")
            apply.append { self.host.setBypass(slot.id, bypass) }
        }
        if case .object(let requested)? = args["parameters"], !requested.isEmpty {
            let unit = try unit(slot)
            let all = Self.parameters(unit)
            for (key, raw) in requested.sorted(by: { $0.key < $1.key }) {
                guard let parameter = Self.findParameter(key, in: all) else {
                    throw ToolError("У \(slot.name) нет параметра «\(key)». Смотри get_cpu_plugin.")
                }
                let value = try Self.value(raw, for: parameter)
                labels.append("\(parameter.displayName) = \(Self.render(value, parameter))")
                apply.append { parameter.setValue(value, originator: nil) }
            }
        }
        guard !apply.isEmpty else { throw ToolError("Нечего менять: передай bypass или parameters.") }
        return try perform(tool: "set_cpu_plugin", summary: "CPU \(chain.name) · \(slot.name): " + labels.joined(separator: ", "), chain: chain.id, client: client) {
            for step in apply { step() }
            self.host.captureStates()
            return ["applied": .array(labels.map(JSONValue.string))]
        }
    }

    private func perform(tool: String, summary: String, chain: UUID, client: String, _ body: () throws -> [String: JSONValue]) throws -> JSONValue {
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

    // MARK: - Разбор аргументов

    func chain(_ args: [String: JSONValue]) throws -> HostChainConfig {
        guard let text = args["chain"]?.stringValue?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { throw ToolError("Нужен chain") }
        if let id = UUID(uuidString: text), let chain = host.chain(id) { return chain }
        let lowered = text.lowercased()
        if let chain = host.chains.first(where: { $0.name.lowercased() == lowered }) { return chain }
        let names = host.chains.map(\.name)
        throw ToolError("Цепочка «\(text)» не найдена. " + (names.isEmpty ? "Цепочек нет: создай через create_cpu_chain." : "Цепочки: " + names.joined(separator: ", ")))
    }

    func plugin(_ args: [String: JSONValue]) throws -> (HostChainConfig, HostPluginSlot) {
        let chain = try chain(args)
        guard let raw = args["plugin"] else { throw ToolError("Нужен plugin") }
        if let number = raw.doubleValue {
            let index = Int(number) - 1
            guard chain.plugins.indices.contains(index) else { throw ToolError("В цепочке \(chain.name) нет плагина №\(Int(number)).") }
            return (chain, chain.plugins[index])
        }
        let text = (raw.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        if let id = UUID(uuidString: text), let slot = chain.plugins.first(where: { $0.id == id }) { return (chain, slot) }
        if let number = Int(text), chain.plugins.indices.contains(number - 1) { return (chain, chain.plugins[number - 1]) }
        let lowered = text.lowercased()
        if let slot = chain.plugins.first(where: { $0.name.lowercased() == lowered }) ?? chain.plugins.first(where: { $0.name.lowercased().contains(lowered) }) {
            return (chain, slot)
        }
        throw ToolError("В цепочке \(chain.name) нет «\(text)». Плагины: " + chain.plugins.map(\.name).joined(separator: ", "))
    }

    private func unit(_ slot: HostPluginSlot) throws -> AVAudioUnit {
        guard let unit = host.unit(for: slot.id) else {
            throw ToolError(host.pluginErrors[slot.id].map { "\(slot.name) не загружен: \($0)" } ?? "\(slot.name) не загружен: хост выключен.")
        }
        return unit
    }

    func effects(_ query: String) -> [PluginEntry] {
        catalog.search(query, formats: [.au]).filter { $0.isAudioEffect && !$0.vendor.hasPrefix("Universal Audio") }
    }

    func findEffect(_ query: String) -> PluginEntry? {
        let all = effects("")
        let lowered = query.lowercased().trimmingCharacters(in: .whitespaces)
        let full = { (entry: PluginEntry) in "\(entry.vendor): \(entry.name)".lowercased() }
        return all.first { $0.name.lowercased() == lowered || full($0) == lowered }
            ?? effects(query).first
    }

    static func channelIndex(_ name: String, in channels: [String]) -> Int? {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        return channels.firstIndex { $0.lowercased() == wanted || shortName($0).lowercased() == wanted }
            ?? channels.firstIndex { $0.lowercased().replacingOccurrences(of: " ", with: "") == wanted.replacingOccurrences(of: " ", with: "") }
    }

    // MARK: - Параметры AU

    static func parameters(_ unit: AVAudioUnit) -> [AUParameter] {
        unit.auAudioUnit.parameterTree?.allParameters ?? []
    }

    static func findParameter(_ key: String, in parameters: [AUParameter]) -> AUParameter? {
        let lowered = key.lowercased()
        return parameters.first { $0.identifier.lowercased() == lowered }
            ?? parameters.first { $0.displayName.lowercased() == lowered }
            ?? UInt64(key).flatMap { address in parameters.first { $0.address == address } }
            ?? parameters.first { $0.displayName.lowercased().contains(lowered) }
    }

    static func value(_ raw: JSONValue, for parameter: AUParameter) throws -> AUValue {
        if let number = raw.doubleValue {
            return min(parameter.maxValue, max(parameter.minValue, AUValue(number)))
        }
        if let text = raw.stringValue {
            if let strings = parameter.valueStrings,
               let index = strings.firstIndex(where: { $0.lowercased() == text.lowercased() }) {
                return parameter.minValue + AUValue(index)
            }
            if let number = Double(text) { return min(parameter.maxValue, max(parameter.minValue, AUValue(number))) }
            if let strings = parameter.valueStrings {
                throw ToolError("\(parameter.displayName): нет варианта «\(text)». Есть: " + strings.joined(separator: ", "))
            }
        }
        throw ToolError("\(parameter.displayName): нужно число \(parameter.minValue)…\(parameter.maxValue)")
    }

    static func describe(_ parameter: AUParameter) -> JSONValue {
        var item: [String: JSONValue] = [
            "id": .string(parameter.identifier),
            "name": .string(parameter.displayName),
            "value": .number(round(Double(parameter.value))),
            "min": .number(round(Double(parameter.minValue))),
            "max": .number(round(Double(parameter.maxValue))),
            "text": .string(render(parameter.value, parameter)),
        ]
        if let unit = parameter.unitName, !unit.isEmpty { item["unit"] = .string(unit) }
        if let strings = parameter.valueStrings, !strings.isEmpty { item["choices"] = .array(strings.map(JSONValue.string)) }
        if !parameter.flags.contains(.flag_IsWritable) { item["readonly"] = .bool(true) }
        return .object(item)
    }

    static func render(_ value: AUValue, _ parameter: AUParameter) -> String {
        var copy = value
        let text = parameter.string(fromValue: &copy)
        if !text.isEmpty { return text + (parameter.unitName.map { $0.isEmpty ? "" : " \($0)" } ?? "") }
        return String(format: "%.3g", value)
    }

    static func dB(_ amplitude: Float) -> Double {
        amplitude > 0 ? max(-120, 20 * log10(Double(amplitude))) : -120
    }

    static func round(_ value: Double) -> Double { (value * 100).rounded() / 100 }
}
