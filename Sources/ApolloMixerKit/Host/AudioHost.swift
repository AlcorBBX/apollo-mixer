@preconcurrency import AVFoundation
import AudioToolbox
import Foundation
import Observation

/// Сторонний плагин в цепочке.
public struct HostPluginSlot: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var vendor: String
    public var codes: [UInt32]
    public var bypass = false
    /// `AUAudioUnit.fullState` в виде plist: пресет и все настройки плагина.
    public var state: Data?

    public var componentDescription: AudioComponentDescription {
        AudioComponentDescription(componentType: codes[0], componentSubType: codes[1], componentManufacturer: codes[2], componentFlags: 0, componentFlagsMask: 0)
    }
}

/// Цепочка обработки на процессоре: каналы входа Apollo → плагины → каналы выхода Apollo.
public struct HostChainConfig: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    /// Каналы входа устройства, с нуля (0 = MIC/LINE/HIZ 1). Один — моно, два — стерео.
    public var inputs: [Int]
    /// Каналы выхода устройства, с нуля (4, 5 = VIRTUAL 1, 2).
    public var outputs: [Int]
    public var plugins: [HostPluginSlot] = []
    public var enabled = true
    public var gainDB: Double = 0
}

public struct HostSettings: Codable, Equatable, Sendable {
    public var bufferFrames = 64
    public var running = false
    public var chains: [HostChainConfig] = []
}

/// Хост сторонних AU-плагинов. Apollo не умеет грузить их в свой DSP, поэтому звук входа
/// забирается из драйвера, обрабатывается на процессоре и возвращается на VIRTUAL-каналы,
/// которые в микшере видны обычными полосами.
@MainActor
@Observable
public final class AudioHost {
    public enum State: Equatable, Sendable {
        case stopped
        case running
        case failed(String)
    }

    public private(set) var state: State = .stopped
    public private(set) var settings = HostSettings()
    public private(set) var device: AudioDeviceInfo?
    public private(set) var pluginErrors: [UUID: String] = [:]
    /// Плагины, которые сейчас создаются.
    public private(set) var loading: Set<UUID> = []
    public private(set) var load: Double = 0
    public private(set) var overloads = 0
    /// Пики цепочек [вход, выход], линейные 0…1.
    public private(set) var peaks: [UUID: [Float]] = [:]

    @ObservationIgnored private var io: HALIO?
    @ObservationIgnored private var units: [UUID: AVAudioUnit] = [:]
    @ObservationIgnored private var bypassFlags: [UUID: UnsafeMutablePointer<Bool>] = [:]
    @ObservationIgnored private var graphChains: [UUID: RenderGraph.Chain] = [:]
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?
    @ObservationIgnored private let storeURL: URL

    public init(storeURL: URL = AudioHost.defaultStoreURL) {
        self.storeURL = storeURL
        if let data = try? Data(contentsOf: storeURL), let saved = try? JSONDecoder().decode(HostSettings.self, from: data) {
            settings = saved
        }
    }

    public static var defaultStoreURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("ApolloMixer/host.json")
    }

    public var chains: [HostChainConfig] { settings.chains }
    public var isRunning: Bool { state == .running }

    public func unit(for pluginID: UUID) -> AVAudioUnit? { units[pluginID] }

    /// «MIC/LINE/HIZ 1» или «VIRTUAL 1/2» по номерам каналов устройства.
    public func channelLabel(_ channels: [Int], output: Bool) -> String {
        let names = (device ?? AudioDevices.apollo()).map { output ? $0.outputChannels : $0.inputChannels } ?? []
        let labels = channels.map { names.indices.contains($0) ? names[$0] : "\($0 + 1)" }
        guard labels.count == 2 else { return labels.first ?? "—" }
        // «VIRTUAL 1» + «VIRTUAL 2» → «VIRTUAL 1/2».
        let a = labels[0].split(separator: " "), b = labels[1].split(separator: " ")
        if a.count > 1, a.dropLast() == b.dropLast() { return labels[0] + "/" + (b.last.map(String.init) ?? "") }
        return labels.joined(separator: " + ")
    }

    public func chain(_ id: UUID) -> HostChainConfig? { settings.chains.first { $0.id == id } }

    /// Задержка цепочки «вход → выход» в миллисекундах: драйвер, два буфера, плагины.
    public func latencyMS(_ chainID: UUID) -> Double? {
        guard let device, let chain = chain(chainID) else { return nil }
        let frames = Double(device.inputLatency + device.outputLatency + 2 * max(settings.bufferFrames, device.bufferFrames))
        let plugins = chain.plugins.filter { !$0.bypass }.compactMap { units[$0.id]?.auAudioUnit.latency }.reduce(0, +)
        return frames / max(device.sampleRate, 1) * 1000 + plugins * 1000
    }

    // MARK: - Запуск

    /// Включает звук хоста. Нужен доступ к микрофону: macOS спросит один раз.
    public func start() async {
        guard state != .running else { return }
        guard let apollo = AudioDevices.apollo() else {
            state = .failed("Apollo не найден среди аудиоустройств")
            return
        }
        guard await Self.requestInputAccess() else {
            state = .failed("Нет доступа к входам: Системные настройки → Конфиденциальность → Микрофон → Apollo Mixer")
            return
        }
        device = apollo
        let io = HALIO(device: apollo)
        do {
            try io.start(bufferFrames: settings.bufferFrames)
        } catch {
            state = .failed("Не удалось открыть Apollo: \(error)")
            return
        }
        self.io = io
        device = AudioDevices.info(apollo.id) ?? apollo
        state = .running
        settings.running = true
        persist()
        for chain in settings.chains {
            for plugin in chain.plugins where units[plugin.id] == nil {
                await instantiate(plugin)
            }
        }
        rebuild()
        startMeters()
    }

    public func stop(remember: Bool = true) {
        captureStates()
        io?.setGraph(nil)
        io?.stop()
        io = nil
        graphChains.removeAll()
        meterTask?.cancel()
        meterTask = nil
        state = .stopped
        if remember {
            settings.running = false
            persist()
        }
    }

    public func setBufferFrames(_ frames: Int) async {
        settings.bufferFrames = frames
        persist()
        if isRunning {
            stop(remember: false)
            await start()
        }
    }

    static func requestInputAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    // MARK: - Цепочки

    @discardableResult
    public func addChain(name: String, inputs: [Int], outputs: [Int]) -> UUID {
        let chain = HostChainConfig(name: name, inputs: inputs, outputs: outputs)
        settings.chains.append(chain)
        changed()
        return chain.id
    }

    public func updateChain(_ id: UUID, _ change: (inout HostChainConfig) -> Void) {
        guard let index = settings.chains.firstIndex(where: { $0.id == id }) else { return }
        change(&settings.chains[index])
        changed()
    }

    public func removeChain(_ id: UUID) {
        guard let chain = chain(id) else { return }
        settings.chains.removeAll { $0.id == id }
        for plugin in chain.plugins { release(plugin.id) }
        changed()
    }

    // MARK: - Плагины

    /// Ставит AU-эффект в конец цепочки (или на позицию `at`).
    @discardableResult
    public func addPlugin(_ entry: PluginEntry, to chainID: UUID, at position: Int? = nil) async -> UUID? {
        guard let codes = entry.componentCodes, codes.count == 3 else {
            pluginErrors[chainID] = "\(entry.name): это не Audio Unit"
            return nil
        }
        let slot = HostPluginSlot(name: entry.name, vendor: entry.vendor, codes: codes)
        guard let index = settings.chains.firstIndex(where: { $0.id == chainID }) else { return nil }
        let insertAt = min(position ?? settings.chains[index].plugins.count, settings.chains[index].plugins.count)
        settings.chains[index].plugins.insert(slot, at: insertAt)
        persist()
        if isRunning {
            await instantiate(slot)
            rebuild()
        }
        return slot.id
    }

    public func removePlugin(_ pluginID: UUID) {
        for index in settings.chains.indices {
            settings.chains[index].plugins.removeAll { $0.id == pluginID }
        }
        release(pluginID)
        changed()
    }

    public func movePlugin(_ pluginID: UUID, by offset: Int) {
        for index in settings.chains.indices {
            guard let from = settings.chains[index].plugins.firstIndex(where: { $0.id == pluginID }) else { continue }
            let to = min(max(0, from + offset), settings.chains[index].plugins.count - 1)
            guard to != from else { return }
            let item = settings.chains[index].plugins.remove(at: from)
            settings.chains[index].plugins.insert(item, at: to)
        }
        changed()
    }

    public func setBypass(_ pluginID: UUID, _ bypass: Bool) {
        for index in settings.chains.indices {
            if let slot = settings.chains[index].plugins.firstIndex(where: { $0.id == pluginID }) {
                settings.chains[index].plugins[slot].bypass = bypass
            }
        }
        // Байпас — флаг, который аудиопоток читает сам: граф не пересобирается.
        bypassFlags[pluginID]?.pointee = bypass
        persist()
    }

    public func plugin(_ pluginID: UUID) -> (chain: HostChainConfig, slot: HostPluginSlot)? {
        for chain in settings.chains {
            if let slot = chain.plugins.first(where: { $0.id == pluginID }) { return (chain, slot) }
        }
        return nil
    }

    /// Снимает состояние всех плагинов в настройки и пишет на диск.
    public func captureStates() {
        for index in settings.chains.indices {
            for slot in settings.chains[index].plugins.indices {
                let id = settings.chains[index].plugins[slot].id
                guard let state = units[id]?.auAudioUnit.fullState,
                      let data = try? PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0) else { continue }
                settings.chains[index].plugins[slot].state = data
            }
        }
        persist()
    }

    // MARK: - Внутреннее

    private func instantiate(_ slot: HostPluginSlot) async {
        guard let device else { return }
        loading.insert(slot.id)
        defer { loading.remove(slot.id) }
        pluginErrors[slot.id] = nil
        do {
            let unit = try await AVAudioUnit.instantiate(with: slot.componentDescription, options: [])
            let au = unit.auAudioUnit
            if let data = slot.state,
               let state = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                au.fullState = state
            }
            try Self.configure(au, sampleRate: device.sampleRate)
            units[slot.id] = unit
            let flag = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
            flag.initialize(to: slot.bypass)
            bypassFlags[slot.id] = flag
        } catch {
            pluginErrors[slot.id] = "\(slot.name): \(error.localizedDescription)"
        }
    }

    /// Стерео на входе и выходе; если плагин не умеет — моно-варианты.
    static func configure(_ au: AUAudioUnit, sampleRate: Double) throws {
        au.maximumFramesToRender = AUAudioFrameCount(RenderGraph.maxFrames)
        let stereo = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let mono = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        guard au.outputBusses.count > 0 else { throw HostError("у плагина нет аудиовыхода") }
        let hasInput = au.inputBusses.count > 0
        for (input, output) in [(stereo, stereo), (mono, stereo), (mono, mono)] {
            do {
                if hasInput { try au.inputBusses[0].setFormat(input) }
                try au.outputBusses[0].setFormat(output)
                if au.renderResourcesAllocated { au.deallocateRenderResources() }
                try au.allocateRenderResources()
                return
            } catch {
                continue
            }
        }
        throw HostError("плагин не принимает ни стерео, ни моно")
    }

    private func release(_ pluginID: UUID) {
        if let unit = units.removeValue(forKey: pluginID) {
            unit.auAudioUnit.deallocateRenderResources()
        }
        // Флаг байпаса может читать старый граф ещё ~2 с: освобождаем позже.
        if let flag = bypassFlags.removeValue(forKey: pluginID) {
            Task {
                try? await Task.sleep(for: .seconds(3))
                flag.deallocate()
            }
        }
        pluginErrors[pluginID] = nil
    }

    private func changed() {
        persist()
        rebuild()
    }

    /// Собирает граф из настроек и созданных плагинов и подменяет его в аудиопотоке.
    private func rebuild() {
        guard let io else { return }
        var built: [RenderGraph.Chain] = []
        var map: [UUID: RenderGraph.Chain] = [:]
        for config in settings.chains where config.enabled {
            let stages: [RenderGraph.Stage] = config.plugins.compactMap { slot in
                guard let unit = units[slot.id], let flag = bypassFlags[slot.id] else { return nil }
                let au = unit.auAudioUnit
                guard au.renderResourcesAllocated else { return nil }
                let inputChannels = au.inputBusses.count > 0 ? Int(au.inputBusses[0].format.channelCount) : 0
                let outputChannels = Int(au.outputBusses[0].format.channelCount)
                return RenderGraph.Stage(render: au.renderBlock, inputChannels: max(1, inputChannels), outputChannels: max(1, min(2, outputChannels)), bypass: flag)
            }
            let chain = RenderGraph.Chain(inputs: config.inputs, outputs: config.outputs, stages: stages, gain: Float(pow(10, config.gainDB / 20)))
            built.append(chain)
            map[config.id] = chain
        }
        graphChains = map
        io.setGraph(RenderGraph(chains: built))
    }

    private func startMeters() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, let io = self.io else { return }
                var next: [UUID: [Float]] = [:]
                for (id, chain) in self.graphChains {
                    next[id] = [chain.peaks[0], chain.peaks[1]]
                    chain.peaks[0] = 0
                    chain.peaks[1] = 0
                }
                self.peaks = next
                self.load = io.load
                self.overloads = io.overloads
                tick += 1
                // Раз в 30 секунд сохраняем, что накрутили в окнах плагинов.
                if tick % 300 == 0 { self.captureStates() }
            }
        }
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(settings).write(to: storeURL, options: .atomic)
        } catch {
            // Не критично: в следующий раз сохранится.
        }
    }
}
