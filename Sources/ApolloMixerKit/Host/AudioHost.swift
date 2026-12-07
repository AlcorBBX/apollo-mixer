@preconcurrency import AVFoundation
import AudioToolbox
import Foundation
import Observation

/// Third-party plugin in a chain.
public struct HostPluginSlot: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var vendor: String
    public var codes: [UInt32]
    public var bypass = false
    /// `AUAudioUnit.fullState` as a plist: the preset and all of the plugin's settings.
    public var state: Data?

    public var componentDescription: AudioComponentDescription {
        AudioComponentDescription(componentType: codes[0], componentSubType: codes[1], componentManufacturer: codes[2], componentFlags: 0, componentFlagsMask: 0)
    }

    /// An instrument or a MIDI-controlled effect: it gets the chain's MIDI.
    public var acceptsMIDI: Bool {
        codes.first == kAudioUnitType_MusicDevice || codes.first == kAudioUnitType_MusicEffect
    }
}

/// Processing chain on the CPU: Apollo input channels (or MIDI) → plugins → Apollo output channels.
public struct HostChainConfig: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    /// Device input channels, zero-based (0 = MIC/LINE/HIZ 1). One is mono, two is stereo. Empty for a MIDI chain.
    public var inputs: [Int]
    /// MIDI chain: the source is a MIDI device, the first plugin is an instrument, the Apollo input isn't used.
    /// `nil` — an audio chain fed by `inputs`.
    public var midi: HostMIDISource?
    /// Device output channels, zero-based (4, 5 = VIRTUAL 1, 2).
    public var outputs: [Int]
    public var plugins: [HostPluginSlot] = []
    public var enabled = true
    public var gainDB: Double = 0

    public var isMIDI: Bool { midi != nil }
}

public struct HostSettings: Codable, Equatable, Sendable {
    public var bufferFrames = 64
    public var running = false
    public var chains: [HostChainConfig] = []
}

/// Host for third-party AU plugins. Apollo can't load them into its DSP, so the input sound
/// is taken from the driver, processed on the CPU and returned on the VIRTUAL channels,
/// which show up in the mixer as ordinary strips.
@MainActor
@Observable
public final class AudioHost {
    public enum State: Equatable, Sendable {
        case stopped
        /// The host is on, but no plugin is running: the Apollo input is closed and the microphone isn't touched.
        case idle
        case running
        case failed(String)
    }

    public private(set) var state: State = .stopped
    public private(set) var settings = HostSettings()
    public private(set) var device: AudioDeviceInfo?
    public private(set) var pluginErrors: [UUID: String] = [:]
    /// Plugins that are being created right now.
    public private(set) var loading: Set<UUID> = []
    public private(set) var load: Double = 0
    public private(set) var overloads = 0
    /// Chain peaks [input, output], linear 0…1. For a MIDI chain the input is the note-on velocity.
    public private(set) var peaks: [UUID: [Float]] = [:]
    /// Connected MIDI sources; filled while the host has a MIDI chain.
    public private(set) var midiSources: [MIDISourceInfo] = []

    @ObservationIgnored private var io: HALIO?
    @ObservationIgnored private var units: [UUID: AVAudioUnit] = [:]
    @ObservationIgnored private var bypassFlags: [UUID: UnsafeMutablePointer<Bool>] = [:]
    @ObservationIgnored private var graphChains: [UUID: RenderGraph.Chain] = [:]
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?
    /// Deferred closing of the input when no running plugins are left.
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    /// The input is being opened right now (waiting for the access reply or AUHAL).
    @ObservationIgnored private var opening = false
    @ObservationIgnored private var midiInput: MIDIInput?
    /// MIDI queue for each MIDI chain. Lives as long as the chain: graphs and routes hold references to it.
    @ObservationIgnored private var midiRings: [UUID: MIDIRing] = [:]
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
    /// The Apollo input is open and sound goes through the chains.
    public var isRunning: Bool { state == .running }
    /// The host is on (the switch). The input may still be closed if there is nothing to process.
    public var isEnabled: Bool { settings.running }

    /// Whether the Apollo input is needed now: there is an enabled audio chain with at least one non-bypassed plugin.
    /// Empty chains and chains where everything is bypassed don't change the sound, so we don't hold
    /// the input (and with it the microphone access). MIDI chains don't need the input.
    public var needsInput: Bool {
        settings.chains.contains { !$0.isMIDI && isActive($0) }
    }

    /// Whether the device needs to be open at all: input for audio chains, output only for MIDI chains.
    public var needsDevice: Bool {
        settings.chains.contains { isActive($0) }
    }

    private func isActive(_ chain: HostChainConfig) -> Bool {
        settings.running && chain.enabled && chain.plugins.contains { !$0.bypass && units[$0.id] != nil }
    }

    /// How long to wait before closing the input once it's no longer needed: a quick bypass back and forth
    /// shouldn't poke the device.
    public var closeDelay: Duration = .seconds(2)

    public func unit(for pluginID: UUID) -> AVAudioUnit? { units[pluginID] }

    /// "MIC/LINE/HIZ 1" or "VIRTUAL 1/2" by device channel numbers.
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

    /// Chain latency "input → output" in milliseconds: driver, two buffers, plugins.
    public func latencyMS(_ chainID: UUID) -> Double? {
        guard let device, let chain = chain(chainID) else { return nil }
        let buffer = max(settings.bufferFrames, device.bufferFrames)
        // A MIDI chain has no audio input: MIDI arrives at the next cycle, then one output buffer and the driver.
        let frames = chain.isMIDI
            ? Double(device.outputLatency + 2 * buffer)
            : Double(device.inputLatency + device.outputLatency + 2 * buffer)
        let plugins = chain.plugins.filter { !$0.bypass }.compactMap { units[$0.id]?.auAudioUnit.latency }.reduce(0, +)
        return frames / max(device.sampleRate, 1) * 1000 + plugins * 1000
    }

    // MARK: - Start

    /// Turns the host on. Plugins are created right away (that doesn't need the input), and the Apollo input
    /// is opened only when there is at least one running plugin.
    public func start() async {
        guard !isEnabled || state == .stopped || isFailed else { return }
        guard let apollo = AudioDevices.apollo() else {
            state = .failed(String(localized: "Apollo was not found among the audio devices"))
            return
        }
        device = AudioDevices.info(apollo.id) ?? apollo
        settings.running = true
        persist()
        if !isRunning { state = .idle }
        for chain in settings.chains {
            for plugin in chain.plugins where units[plugin.id] == nil {
                await instantiate(plugin)
            }
        }
        updateMIDI()
        await updateInput()
    }

    public func stop(remember: Bool = true) {
        captureStates()
        closeInput()
        stopMIDI()
        state = .stopped
        if remember {
            settings.running = false
            persist()
        }
    }

    public func setBufferFrames(_ frames: Int) async {
        settings.bufferFrames = frames
        persist()
        if io != nil {
            closeInput()
            await updateInput()
        }
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    /// Opens or closes the device according to `needsDevice` and `needsInput`. Call after any change to chains and bypass.
    public func updateInput() async {
        guard isEnabled else { return }
        if needsDevice {
            if let io, needsInput, !io.hasInput {
                // An audio chain appeared while only the output was open: reopen with the input right away.
                closeInput()
                await openInput()
                return
            }
            if let io, !needsInput, io.hasInput {
                // Only MIDI chains are left: the input is released later, like a full close.
                rebuild()
                scheduleClose()
                return
            }
            closeTask?.cancel()
            closeTask = nil
            if io == nil { await openInput() } else { rebuild() }
        } else if io != nil {
            rebuild()
            scheduleClose()
        } else if !isFailed {
            state = .idle
        }
    }

    private func openInput() async {
        guard !opening, io == nil else { return }
        opening = true
        defer { opening = false }
        guard let apollo = AudioDevices.apollo() else {
            state = .failed(String(localized: "Apollo was not found among the audio devices"))
            return
        }
        let withInput = needsInput
        if withInput {
            guard await Self.requestInputAccess() else {
                state = .failed(String(localized: "No access to the inputs: System Settings → Privacy → Microphone → Apollo Mixer"))
                return
            }
        }
        // While we waited for the reply, everything could have been turned off.
        guard needsDevice, io == nil else {
            if io == nil { state = .idle }
            return
        }
        let io = HALIO(device: apollo, input: withInput && needsInput)
        do {
            try io.start(bufferFrames: settings.bufferFrames)
        } catch {
            state = .failed(String(localized: "Could not open Apollo: \(String(describing: error))"))
            return
        }
        self.io = io
        device = AudioDevices.info(apollo.id) ?? apollo
        state = .running
        rebuild()
        startMeters()
    }

    private func scheduleClose() {
        guard closeTask == nil else { return }
        let delay = closeDelay
        closeTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.closeTask = nil
            guard let io = self.io else { return }
            if self.needsDevice {
                // MIDI chains still play: keep only the output open, so the microphone is released.
                guard io.hasInput, !self.needsInput else { return }
                self.closeInput()
                await self.openInput()
                return
            }
            self.captureStates()
            self.closeInput()
            if self.isEnabled { self.state = .idle }
        }
    }

    private func closeInput() {
        closeTask?.cancel()
        closeTask = nil
        io?.setGraph(nil)
        io?.stop()
        io = nil
        graphChains.removeAll()
        peaks = [:]
        load = 0
        meterTask?.cancel()
        meterTask = nil
    }

    static func requestInputAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    // MARK: - Chains

    @discardableResult
    public func addChain(name: String, inputs: [Int], outputs: [Int], midi: HostMIDISource? = nil) -> UUID {
        let chain = HostChainConfig(name: name, inputs: midi == nil ? inputs : [], midi: midi, outputs: outputs)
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

    // MARK: - Plugins

    /// Puts an AU effect at the end of a chain (or at position `at`).
    @discardableResult
    public func addPlugin(_ entry: PluginEntry, to chainID: UUID, at position: Int? = nil) async -> UUID? {
        guard let codes = entry.componentCodes, codes.count == 3 else {
            pluginErrors[chainID] = String(localized: "\(entry.name): this is not an Audio Unit")
            return nil
        }
        let slot = HostPluginSlot(name: entry.name, vendor: entry.vendor, codes: codes)
        guard let index = settings.chains.firstIndex(where: { $0.id == chainID }) else { return nil }
        let insertAt = min(position ?? settings.chains[index].plugins.count, settings.chains[index].plugins.count)
        settings.chains[index].plugins.insert(slot, at: insertAt)
        persist()
        if isEnabled {
            await instantiate(slot)
            await updateInput()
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
                // The instrument missed the note-offs while bypassed: silence hanging notes before it plays again.
                let chain = settings.chains[index]
                if !bypass, chain.plugins[slot].acceptsMIDI { midiRings[chain.id]?.pushPanic() }
            }
        }
        // Bypass is a flag the audio thread reads itself: the graph isn't rebuilt.
        bypassFlags[pluginID]?.pointee = bypass
        persist()
        Task { await updateInput() }
    }

    public func plugin(_ pluginID: UUID) -> (chain: HostChainConfig, slot: HostPluginSlot)? {
        for chain in settings.chains {
            if let slot = chain.plugins.first(where: { $0.id == pluginID }) { return (chain, slot) }
        }
        return nil
    }

    /// Captures the state of all plugins into the settings and writes them to disk.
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

    /// Chains with fresh plugin states — for the session snapshot.
    public func snapshotChains() -> [HostChainConfig] {
        captureStates()
        return settings.chains
    }

    /// Brings the chains in line with those saved in the session. If the composition is the same (chains, plugins, channels),
    /// the plugins aren't recreated: only their states, bypass and gain change.
    /// Returns the number of changed chains/plugins.
    @discardableResult
    public func restoreChains(_ target: [HostChainConfig]) async -> Int {
        captureStates()
        func layout(_ chains: [HostChainConfig]) -> [[String]] {
            chains.map { [$0.id.uuidString, "\($0.inputs)", "\($0.outputs)", "\(String(describing: $0.midi))"] + $0.plugins.map { "\($0.id)|\($0.codes)" } }
        }
        var changes = 0
        if layout(settings.chains) == layout(target) {
            for (chainIndex, chain) in target.enumerated() {
                let current = settings.chains[chainIndex]
                if current.name != chain.name || current.enabled != chain.enabled || current.gainDB != chain.gainDB {
                    settings.chains[chainIndex].name = chain.name
                    settings.chains[chainIndex].enabled = chain.enabled
                    settings.chains[chainIndex].gainDB = chain.gainDB
                    changes += 1
                }
                for (slotIndex, slot) in chain.plugins.enumerated() {
                    let old = current.plugins[slotIndex]
                    if old.bypass != slot.bypass {
                        settings.chains[chainIndex].plugins[slotIndex].bypass = slot.bypass
                        bypassFlags[slot.id]?.pointee = slot.bypass
                        changes += 1
                    }
                    if let data = slot.state, data != old.state {
                        settings.chains[chainIndex].plugins[slotIndex].state = data
                        if let state = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                            units[slot.id]?.auAudioUnit.fullState = state
                        }
                        changes += 1
                    }
                }
            }
            if changes > 0 { changed() }
            return changes
        }
        // A different composition: old plugins are released, new ones are created from the saved states.
        for chain in settings.chains {
            for plugin in chain.plugins { release(plugin.id) }
        }
        settings.chains = target
        changes = max(1, target.count)
        persist()
        if isRunning {
            for chain in target {
                for plugin in chain.plugins { await instantiate(plugin) }
            }
        } else if !target.isEmpty {
            await start()
            return changes
        }
        updateMIDI()
        rebuild()
        return changes
    }

    // MARK: - Internals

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

    /// Stereo on input and output; if the plugin can't, mono variants.
    static func configure(_ au: AUAudioUnit, sampleRate: Double) throws {
        au.maximumFramesToRender = AUAudioFrameCount(RenderGraph.maxFrames)
        let stereo = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let mono = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        guard au.outputBusses.count > 0 else { throw HostError(String(localized: "the plugin has no audio output")) }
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
        throw HostError(String(localized: "the plugin accepts neither stereo nor mono"))
    }

    private func release(_ pluginID: UUID) {
        if let unit = units.removeValue(forKey: pluginID) {
            unit.auAudioUnit.deallocateRenderResources()
        }
        // The bypass flag may still be read by the old graph for ~2 s: release later.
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
        updateMIDI()
        rebuild()
        Task { await updateInput() }
    }

    /// Builds the graph from the settings and created plugins and swaps it into the audio thread.
    private func rebuild() {
        guard let io else { return }
        var built: [RenderGraph.Chain] = []
        var map: [UUID: RenderGraph.Chain] = [:]
        for config in settings.chains where config.enabled {
            let midi = config.isMIDI ? midiRings[config.id] : nil
            let stages: [RenderGraph.Stage] = config.plugins.compactMap { slot in
                guard let unit = units[slot.id], let flag = bypassFlags[slot.id] else { return nil }
                let au = unit.auAudioUnit
                guard au.renderResourcesAllocated else { return nil }
                let inputChannels = au.inputBusses.count > 0 ? Int(au.inputBusses[0].format.channelCount) : 0
                let outputChannels = Int(au.outputBusses[0].format.channelCount)
                return RenderGraph.Stage(unit: unit.audioUnit, hasInput: au.inputBusses.count > 0, inputChannels: max(1, inputChannels), outputChannels: max(1, min(2, outputChannels)), bypass: flag, acceptsMIDI: slot.acceptsMIDI)
            }
            let chain = RenderGraph.Chain(inputs: config.inputs, outputs: config.outputs, stages: stages, gain: Float(pow(10, config.gainDB / 20)), midi: midi)
            built.append(chain)
            map[config.id] = chain
        }
        graphChains = map
        io.setGraph(RenderGraph(chains: built))
    }

    // MARK: - MIDI

    /// Starts CoreMIDI while the host is on and has a MIDI chain, and points the sources at the chains' queues.
    private func updateMIDI() {
        let midiChains = settings.chains.filter(\.isMIDI)
        for chain in midiChains where midiRings[chain.id] == nil { midiRings[chain.id] = MIDIRing() }
        // Queues of deleted chains: the old graph and routes hold their own references for ~2 s.
        midiRings = midiRings.filter { id, _ in midiChains.contains { $0.id == id } }
        guard isEnabled, !midiChains.isEmpty else {
            stopMIDI()
            return
        }
        if midiInput == nil {
            do {
                let input = try MIDIInput()
                input.onSourcesChanged = { [weak self] in self?.refreshMIDIRoutes() }
                midiInput = input
            } catch {
                state = .failed(String(localized: "MIDI is unavailable: \(String(describing: error))"))
                return
            }
        }
        refreshMIDIRoutes()
    }

    private func refreshMIDIRoutes() {
        guard let midiInput else { return }
        let sources = MIDIInput.sources()
        midiSources = sources
        let routes = settings.chains.compactMap { chain -> MIDIRoutes.Route? in
            guard chain.enabled, let filter = chain.midi, let ring = midiRings[chain.id] else { return nil }
            return MIDIRoutes.Route(filter: filter, device: MIDIInput.resolve(filter, in: sources), ring: ring)
        }
        midiInput.setRoutes(MIDIRoutes(routes))
    }

    private func stopMIDI() {
        midiInput?.dispose()
        midiInput = nil
    }

    /// Lists MIDI sources for the UI without starting the host's MIDI input.
    public func refreshMIDISources() {
        midiSources = MIDIInput.sources()
    }

    /// Whether the chain's MIDI device is connected now (`true` for "all devices").
    public func midiSourceConnected(_ source: HostMIDISource) -> Bool {
        guard source.device != nil else { return true }
        let sources = midiSources.isEmpty ? MIDIInput.sources() : midiSources
        guard let resolved = MIDIInput.resolve(source, in: sources) else { return true }
        return sources.contains { $0.id == resolved }
    }

    /// "All MIDI · ch 1" — how the chain source is shown.
    public func midiLabel(_ source: HostMIDISource) -> String {
        let device = source.device == nil ? String(localized: "All MIDI") : (source.deviceName ?? "MIDI \(source.device ?? 0)")
        guard let channel = source.channel else { return device }
        return String(localized: "\(device) · ch \(channel)")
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
                // Every 30 seconds we save whatever was tweaked in the plugin windows.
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
            // Not critical: it'll be saved next time.
        }
    }
}
