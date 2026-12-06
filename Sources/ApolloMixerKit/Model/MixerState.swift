import Foundation
import Observation

/// Метры отдельно от остального состояния: они приходят ~30 раз в секунду на каждый лист,
/// и смешивать их с ручками значит перерисовывать весь микшер на каждый кадр.
@MainActor
@Observable
public final class MeterState {
    public private(set) var levels: [String: Double] = [:]
    public private(set) var clips: [String: Bool] = [:]

    @ObservationIgnored private var pendingLevels: [String: Double] = [:]
    @ObservationIgnored private var pendingClips: [String: Bool] = [:]

    public init() {}

    /// `path` — путь свойства метра, например `/devices/0/inputs/0/meters/0/MeterLevel`.
    public func level(_ path: String) -> Double { levels[path] ?? -144 }
    public func clip(_ path: String) -> Bool { clips[path] ?? false }

    /// Номера метров узла: `meterIndices(of: "/devices/0/inputs/0")` → [0] или [0, 1].
    public func meterIndices(of base: String) -> [Int] {
        let prefix = base + "/meters/"
        var result = Set<Int>()
        for key in levels.keys where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/"), let index = Int(rest[..<slash]) { result.insert(index) }
        }
        return result.sorted()
    }

    func stage(_ path: String, _ value: JSONValue) {
        if let number = value.doubleValue, path.hasSuffix("Level") {
            pendingLevels[path] = number
        } else if let flag = value.boolValue, path.hasSuffix("Clip") {
            pendingClips[path] = flag
        }
    }

    /// Публикует накопленное. Вызывается таймером ~30 Гц.
    func flush() {
        if !pendingLevels.isEmpty {
            levels.merge(pendingLevels) { _, new in new }
            pendingLevels.removeAll(keepingCapacity: true)
        }
        if !pendingClips.isEmpty {
            clips.merge(pendingClips) { _, new in new }
            pendingClips.removeAll(keepingCapacity: true)
        }
    }
}

/// Зеркало нужной части дерева Engine. Заполняется `get` с `recursive=1`,
/// дальше живёт на подписках. Запись идёт через `EngineSession` с локальным
/// оптимистичным обновлением, эхо Engine затем подтверждает значение.
@MainActor
@Observable
public final class MixerState {
    public enum Connection: Equatable, Sendable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    public private(set) var connection: Connection = .idle
    public private(set) var properties: [String: PropertyInfo] = [:]
    public private(set) var lastError: String?
    public let meters = MeterState()
    /// ИИ-управление: доступ, журнал, подсветка того, что менял ИИ.
    public let agent = AgentControl()
    /// Цвета полос: в Engine для них поля нет, хранятся локально.
    public let looks: StripLooks
    /// История отмены (⌘Z/⇧⌘Z) для записей человека и ИИ. Эхо Engine и чужие изменения сюда не попадают.
    public var history = MixerHistory()

    @ObservationIgnored public let session: EngineSession
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var meterTimer: Task<Void, Never>?
    @ObservationIgnored private var subscribed: [(path: String, recursive: Bool)] = []

    public init(session: EngineSession = EngineSession(), looks: StripLooks = StripLooks()) {
        self.session = session
        self.looks = looks
    }

    // MARK: - Чтение

    public func value(_ path: String) -> JSONValue? { properties[path]?.value }
    public func info(_ path: String) -> PropertyInfo? { properties[path] }
    public func bool(_ path: String) -> Bool { properties[path]?.value.boolValue ?? false }
    public func double(_ path: String) -> Double? { properties[path]?.value.doubleValue }
    public func string(_ path: String) -> String? { properties[path]?.value.stringValue }
    public func has(_ path: String) -> Bool { properties[path] != nil }

    /// Индексы детей узла по уже известным путям свойств: `children(of: "/devices/0/inputs")` → [0, 1, …].
    public func childIndices(of path: String) -> [Int] {
        let prefix = path + "/"
        var result = Set<Int>()
        for key in properties.keys where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/"), let index = Int(rest[..<slash]) {
                result.insert(index)
            }
        }
        return result.sorted()
    }

    /// Те же полосы, что показывает Console: активные входы без talkback,
    /// стереопара — одной полосой по левому каналу.
    public var visibleInputs: [Int] {
        // Стереопара — две соседние полосы с Stereo, левая показывается, правая нет.
        // Пары идут по порядку: S/PDIF R не должен «съесть» следующий VIRTUAL 1/2.
        var result: [Int] = []
        var rightHalf: Int?
        for index in childIndices(of: "/devices/0/inputs") {
            let base = "/devices/0/inputs/\(index)"
            if index == rightHalf { continue }
            let stereo = bool(base + "/Stereo")
            if stereo { rightHalf = index + 1 }
            guard bool(base + "/Active") else { continue }
            if string(base + "/IOType") == "TalkbackMic" { continue }
            result.append(index)
        }
        return result
    }

    /// Свойство, где Engine хранит имя полосы: у стереопары — `StereoName`, иначе `Name`.
    public func inputNamePath(_ index: Int) -> String {
        let base = "/devices/0/inputs/\(index)"
        return bool(base + "/Stereo") ? base + "/StereoName" : base + "/Name"
    }

    /// Переименование полосы. Пустое имя — вернуть заводское (`default` из Engine).
    public func renameInput(_ index: Int, to name: String) {
        let path = inputNamePath(index)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let value: JSONValue = trimmed.isEmpty ? (info(path)?.defaultValue ?? .string(inputName(index))) : .string(trimmed)
        set(path, value)
    }

    /// Скрыта ли полоса (`ChannelHidden` в Engine, его же читает Console).
    public func isHidden(_ index: Int) -> Bool { bool("/devices/0/inputs/\(index)/ChannelHidden") }

    /// Имя полосы так, как его видит пользователь: для стереопары — `StereoName`.
    public func inputName(_ index: Int) -> String {
        let base = "/devices/0/inputs/\(index)"
        if bool(base + "/Stereo"), let stereo = string(base + "/StereoName"), !stereo.isEmpty { return stereo }
        return string(base + "/Name") ?? "IN \(index + 1)"
    }

    // MARK: - Подключение

    public func start() async {
        guard connection != .connecting, connection != .connected else { return }
        connection = .connecting
        listen()
        do {
            try await session.connect()
            try await loadAndSubscribe()
            connection = .connected
            startMeterTimer()
        } catch {
            connection = .failed(String(describing: error))
        }
    }

    public func stop() async {
        for item in subscribed {
            try? await session.unsubscribe(item.path, recursive: item.recursive)
        }
        subscribed.removeAll()
        meterTimer?.cancel()
        eventTask?.cancel()
        await session.disconnect()
        connection = .idle
    }

    /// Узлы, которые зеркалируются рекурсивно. Метры приходят внутри них.
    static let recursiveNodes = [
        "/devices/0/inputs",
        "/devices/0/outputs",
        "/devices/0/auxs",
    ]

    /// Глобальные настройки на корне. Корень целиком не подписывается: там счётчик `MeterPulse`.
    public static let rootSettings = [
        "SampleRate", "ClockSource", "ClockLocked", "MaxDelayComp", "ClipHold", "PeakHold",
        "PostFaderMetering", "TotalDSPLoad", "TotalPGMLoad", "Version", "AudioStreaming",
        "TalkbackOn",
    ]

    /// Настройки прибора на `/devices/0`: сам узел рекурсивно не подписан.
    public static let deviceSettings = ["DeviceName", "TOSLink"]

    private func loadAndSubscribe() async throws {
        let device = try await session.get("/devices/0")
        if let data = device.data { merge(PropertyTree.flatten(data, at: "/devices/0")) }

        for node in Self.recursiveNodes {
            let message = try await session.get(node, query: ["recursive": "1"])
            if let data = message.data { merge(PropertyTree.flatten(data, at: node)) }
        }
        let root = try await session.get("/")
        if let data = root.data {
            let all = PropertyTree.flatten(data, at: "/")
            let wanted = Set(Self.rootSettings.map { "/" + $0 })
            merge(all.filter { wanted.contains($0.key) })
        }

        for node in Self.recursiveNodes {
            try await session.subscribe(node, recursive: true)
            subscribed.append((node, true))
        }
        // Свойства самого прибора (AltMonSelection, HP1SendPostFader…): подписка на узел без детей.
        try await session.subscribe("/devices/0")
        subscribed.append(("/devices/0", false))
        for name in Self.rootSettings {
            try await session.subscribe("/\(name)/value")
            subscribed.append(("/\(name)/value", false))
        }
        for name in Self.deviceSettings {
            try await session.subscribe("/devices/0/\(name)/value")
            subscribed.append(("/devices/0/\(name)/value", false))
        }
    }

    private func merge(_ incoming: [String: PropertyInfo]) {
        for (key, info) in incoming {
            if Self.isMeter(key) {
                meters.stage(key, info.value)
            } else {
                properties[key] = info
            }
        }
        meters.flush()
    }

    private func listen() {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            guard let stream = await self?.session.events() else { return }
            for await event in stream {
                self?.handle(event)
            }
        }
    }

    private func handle(_ event: SessionEvent) {
        switch event {
        case .message(let message):
            guard message.error == nil, let data = message.data,
                  let path = PropertyTree.propertyPath(fromMessagePath: message.path) else { return }
            apply(path, data)
        case .disconnected(let reason):
            connection = .failed("соединение закрыто: \(reason)")
            meterTimer?.cancel()
        case .connected, .malformed:
            break
        }
    }

    /// Для тестов: значения без Engine.
    func applyForTesting(_ values: [String: JSONValue]) {
        for (path, value) in values { apply(path, value) }
    }

    private func apply(_ path: String, _ value: JSONValue) {
        if Self.isMeter(path) {
            meters.stage(path, value)
            return
        }
        if var info = properties[path] {
            guard info.value != value else { return }
            info.value = value
            properties[path] = info
        } else {
            properties[path] = PropertyInfo(value: value)
        }
    }

    /// Локальное оптимистичное обновление без записи в Engine (запись делает вызывающий).
    func applyLocal(_ path: String, _ value: JSONValue) { apply(path, value) }

    static func isMeter(_ path: String) -> Bool {
        path.contains("/meters/") || path == "/MeterPulse"
    }

    private func startMeterTimer() {
        meterTimer?.cancel()
        meterTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                self?.meters.flush()
            }
        }
    }

    // MARK: - Запись

    typealias Write = @Sendable (EngineSession) async throws -> Void

    /// Одна очередь на все записи из UI: отдельные `Task` на каждую запись не гарантируют порядок,
    /// а для параметров плагина порядок «касание → значения → отпускание» обязателен.
    @ObservationIgnored private var writeQueue: AsyncStream<(label: String, op: Write)>.Continuation?

    private func enqueue(_ label: String, _ op: @escaping Write) {
        if writeQueue == nil {
            let (stream, continuation) = AsyncStream<(label: String, op: Write)>.makeStream()
            writeQueue = continuation
            let session = self.session
            Task { @MainActor [weak self] in
                for await item in stream {
                    do {
                        try await item.op(session)
                    } catch {
                        self?.lastError = "\(item.label): \(error)"
                    }
                }
            }
        }
        writeQueue?.yield((label, op))
    }

    /// Запись свойства с оптимистичным локальным обновлением.
    public func set(_ path: String, _ value: JSONValue, continuous: Bool = false) {
        remember(path, value, source: .user)
        apply(path, value)
        enqueue(path) { try await $0.set(path, value, continuous: continuous) }
    }

    // MARK: - Параметры плагина из UI (жест: касание, значения, отпускание)

    public func beginParameterTouch(_ parameterPath: String) {
        enqueue(parameterPath) { try await $0.touch(parameterPath, true) }
    }

    public func setParameterValue(_ parameterPath: String, normalized: Double) {
        remember(parameterPath + "/NormalizedValue", .number(normalized), source: .user)
        apply(parameterPath + "/NormalizedValue", .number(normalized))
        enqueue(parameterPath) { try await $0.setParameterValue(parameterPath, normalized: normalized) }
    }

    public func endParameterTouch(_ parameterPath: String) {
        enqueue(parameterPath) { try await $0.touch(parameterPath, false) }
    }

    /// Запись, которая ждёт отправки и возвращает ошибку. Для MCP: ИИ должен знать, прошло ли.
    public func write(_ path: String, _ value: JSONValue, continuous: Bool = false, source: WriteSource = .agent("ИИ")) async throws {
        remember(path, value, source: source)
        apply(path, value)
        try await session.set(path, value, continuous: continuous)
    }

    public func writePluginParameter(_ parameterPath: String, normalized: Double, source: WriteSource = .agent("ИИ")) async throws {
        remember(parameterPath + "/NormalizedValue", .number(normalized), source: source)
        apply(parameterPath + "/NormalizedValue", .number(normalized))
        try await session.setPluginParameter(parameterPath, normalized: normalized)
    }

    /// Перечитывает узел целиком: после загрузки плагина у слота появляются параметры.
    /// Старые свойства под узлом убираются, чтобы не висели параметры прошлого плагина.
    public func refresh(_ node: String) async throws {
        let message = try await session.get(node, query: ["recursive": "1"])
        guard let data = message.data else { return }
        let prefix = node + "/"
        for key in properties.keys where key.hasPrefix(prefix) { properties[key] = nil }
        merge(PropertyTree.flatten(data, at: node))
        // Рекурсивная подписка на входы не захватывает узлы, появившиеся позже
        // (параметры только что поставленного плагина), — подписываемся на узел отдельно.
        if !subscribed.contains(where: { $0.path == node && $0.recursive }) {
            try await session.subscribe(node, recursive: true)
            subscribed.append((node, true))
        }
    }

    /// Разовая запись параметра (клик по варианту, ввод значения): касание вокруг одной записи.
    public func setPluginParameter(_ parameterPath: String, normalized: Double) {
        remember(parameterPath + "/NormalizedValue", .number(normalized), source: .user)
        apply(parameterPath + "/NormalizedValue", .number(normalized))
        enqueue(parameterPath) { try await $0.setPluginParameter(parameterPath, normalized: normalized) }
    }

    // MARK: - История

    /// Кладёт запись в историю. Пишутся только свойства устройства: общие настройки (частота, клок)
    /// отменять ⌘Z опасно. При смене плагина в «до» попадают параметры и питание старого плагина,
    /// чтобы отмена вернула его целиком.
    func remember(_ path: String, _ value: JSONValue, source: WriteSource) {
        guard path.hasPrefix("/devices/"), !history.isSuspended else { return }
        var before: [String: JSONValue] = [:]
        if let old = properties[path]?.value { before[path] = old }
        if path.hasSuffix("/EffectName"), !SnapshotDiff.same(properties[path]?.value, value) {
            let node = String(path.dropLast("/EffectName".count))
            if let power = properties[node + "/Power"]?.value { before[node + "/Power"] = power }
            let prefix = node + "/parameters/"
            for (key, info) in properties where key.hasPrefix(prefix) && key.hasSuffix("/NormalizedValue") {
                before[key] = info.value
            }
        }
        history.record(label: historyLabel(path), before: before, after: [path: value], source: source)
    }

    /// «ANALOG 1 · FaderLevel» — подпись шага для меню «Отменить».
    public func historyLabel(_ path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        var subject = ""
        if parts.count > 3, let index = Int(parts[3]) {
            switch parts[2] {
            case "inputs": subject = inputName(index)
            case "auxs": subject = string("/devices/0/auxs/\(index)/Name") ?? "AUX \(index + 1)"
            case "outputs": subject = string("/devices/0/outputs/\(index)/Name") ?? "выход \(index + 1)"
            default: break
            }
        }
        var property = parts.last ?? path
        if SnapshotScope.isParameter(path), parts.count >= 2 {
            property = string(SnapshotScope.parameterPath(path) + "/Name") ?? "параметр"
        }
        return subject.isEmpty ? property : "\(subject) · \(property)"
    }
}
