@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Observation

/// Third-party plugin in a chain.
public struct HostPluginSlot: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var vendor: String
    public var codes: [UInt32]
    public var bypass = false
    /// The preset and all of the plugin's settings: `AUAudioUnit.fullState` as a plist, or a VST3/CLAP state.
    public var state: Data?
    /// A VST3 or CLAP plugin; `nil` for an Audio Unit.
    public var bundle: PluginBundle?

    /// `codes` of a VST3/CLAP slot: an app version without their support finds no such Audio Unit and shows an error.
    static let noCodes: [UInt32] = [0, 0, 0]

    public var format: PluginFormat { bundle?.format ?? .au }

    public var componentDescription: AudioComponentDescription {
        AudioComponentDescription(componentType: codes[0], componentSubType: codes[1], componentManufacturer: codes[2], componentFlags: 0, componentFlagsMask: 0)
    }

    /// An instrument or a MIDI-controlled effect: it gets the chain's MIDI. A VST3/CLAP plugin tells by itself
    /// once it is created (`RenderGraph.Stage.acceptsMIDI`), so here it only may.
    public var acceptsMIDI: Bool {
        if bundle != nil { return true }
        return codes.first == kAudioUnitType_MusicDevice || codes.first == kAudioUnitType_MusicEffect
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

/// A source of the Stream mix: Apollo input channels or a CPU chain.
public struct StreamSource: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    /// Device input channels, zero-based: one is mono (heard in the middle), two is stereo. Empty for a chain.
    public var inputs: [Int] = []
    /// A CPU chain: its processed sound.
    public var chain: UUID?
    public var gainDB: Double = 0
    public var mute = false

    public init(inputs: [Int] = [], chain: UUID? = nil, gainDB: Double = 0) {
        self.inputs = inputs
        self.chain = chain
        self.gainDB = gainDB
    }
}

/// The Stream mix and the recordable devices of the loopback driver.
public struct HostStreamConfig: Codable, Equatable, Sendable {
    /// The "Apollo Mixer Stream" input carries the mix of `sources`.
    public var enabled = false
    public var sources: [StreamSource] = []
    public var gainDB: Double = 0
    /// Every CPU chain also gets an input device of its own.
    public var chainDevices = true
    /// Driver slot of each chain's device (chain id → 1…16): stable, so apps keep their selection.
    public var slots: [String: Int] = [:]

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        sources = try container.decodeIfPresent([StreamSource].self, forKey: .sources) ?? []
        gainDB = try container.decodeIfPresent(Double.self, forKey: .gainDB) ?? 0
        chainDevices = try container.decodeIfPresent(Bool.self, forKey: .chainDevices) ?? true
        slots = try container.decodeIfPresent([String: Int].self, forKey: .slots) ?? [:]
    }
}

/// Where the monitor mix is heard: the Apollo MONITOR outputs, a second device (speakers), or both.
public enum SpeakerRoute: String, Codable, CaseIterable, Sendable {
    /// Only the Apollo monitors: the speakers are off.
    case monitors
    /// The monitors and the speakers at once.
    case both
    /// Only the speakers: the Apollo MONITOR output is muted.
    case speakers

    /// The speakers play the monitor mix.
    public var usesSpeakers: Bool { self != .monitors }
}

/// The monitor mix on a second output device ("speakers"): the Apollo's `MON L/R` driver inputs carry
/// the monitor mix, the host reads them and plays them on the chosen device.
public struct HostSpeakersConfig: Codable, Equatable, Sendable {
    public var route: SpeakerRoute = .monitors
    /// The device to play on: a UID, `nil` for the system output.
    public var deviceUID: String?
    /// Speakers level, dB.
    public var gainDB: Double = 0
    /// Mixer strips (Engine input index, the left one of a pair) that aren't heard on the speakers.
    public var excludedStrips: [Int] = []
    /// AUX 2 is borrowed for `excludedStrips`: what to put back afterwards.
    public var auxClaim: SpeakerStrips.AuxClaim?
    /// Measured delay of AUX 2 behind the monitor mix in samples, by sample rate.
    public var auxLags: [String: Int] = [:]

    /// The delay measured on a Twin X at 48 kHz: the start value until the host measures it.
    static let defaultAuxLag = 68

    public static let gainRange: ClosedRange<Double> = -60...6

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        route = try container.decodeIfPresent(SpeakerRoute.self, forKey: .route) ?? .monitors
        deviceUID = try container.decodeIfPresent(String.self, forKey: .deviceUID)
        gainDB = try container.decodeIfPresent(Double.self, forKey: .gainDB) ?? 0
        excludedStrips = try container.decodeIfPresent([Int].self, forKey: .excludedStrips) ?? []
        auxClaim = try container.decodeIfPresent(SpeakerStrips.AuxClaim.self, forKey: .auxClaim)
        auxLags = try container.decodeIfPresent([String: Int].self, forKey: .auxLags) ?? [:]
    }
}

public struct HostSettings: Codable, Equatable, Sendable {
    public var bufferFrames = 64
    public var running = false
    public var chains: [HostChainConfig] = []
    public var stream = HostStreamConfig()
    /// Where the chains play while the Apollo isn't connected: a device UID, `nil` for the system output.
    public var fallbackOutputUID: String?
    /// The monitor mix on a second device (speakers).
    public var speakers = HostSpeakersConfig()

    public init() {}

    /// Fields added later are optional in the file: an older host.json still loads.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bufferFrames = try container.decodeIfPresent(Int.self, forKey: .bufferFrames) ?? 64
        running = try container.decodeIfPresent(Bool.self, forKey: .running) ?? false
        chains = try container.decodeIfPresent([HostChainConfig].self, forKey: .chains) ?? []
        stream = try container.decodeIfPresent(HostStreamConfig.self, forKey: .stream) ?? HostStreamConfig()
        fallbackOutputUID = try container.decodeIfPresent(String.self, forKey: .fallbackOutputUID)
        speakers = try container.decodeIfPresent(HostSpeakersConfig.self, forKey: .speakers) ?? HostSpeakersConfig()
    }
}

/// Host for third-party plugins (Audio Units, VST3, CLAP). Apollo can't load them into its DSP, so the input sound
/// is taken from the driver, processed on the CPU and returned on the VIRTUAL channels,
/// which show up in the mixer as ordinary strips.
///
/// Without the Apollo the host keeps working on another output device (the system one or the chosen one):
/// MIDI chains and the Stream mix play there, audio chains wait for the Apollo. Connecting or disconnecting
/// a device moves the host over on the fly; channel numbers in the chains always mean the Apollo layout.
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
    /// The device the host plays to now: the Apollo or the fallback output.
    public private(set) var device: AudioDeviceInfo?
    /// The connected Apollo, if any: its channel names give meaning to the chains' channel numbers.
    public private(set) var apollo: AudioDeviceInfo?
    /// Output devices that can stand in for the Apollo.
    public private(set) var fallbackDevices: [AudioDeviceInfo] = []
    public private(set) var pluginErrors: [UUID: String] = [:]
    /// Plugins that are being created right now.
    public private(set) var loading: Set<UUID> = []
    public private(set) var load: Double = 0
    public private(set) var overloads = 0
    /// Chain peaks [input, output], linear 0…1. For a MIDI chain the input is the note-on velocity.
    public private(set) var peaks: [UUID: [Float]] = [:]
    /// Connected MIDI sources; filled while the host has a MIDI chain.
    public private(set) var midiSources: [MIDISourceInfo] = []
    /// The loopback driver: installed, loaded by Core Audio, up to date.
    public private(set) var loopback = LoopbackDriver.Status()
    /// Driver install or removal is running (the password dialog is open).
    public private(set) var loopbackBusy = false
    public private(set) var loopbackError: String?
    /// Stream mix peaks [left, right], linear.
    public private(set) var streamPeaks: [Float] = [0, 0]
    /// The device the speakers play on now, if it is connected.
    public private(set) var speakersDevice: AudioDeviceInfo?
    /// Speakers peaks [left, right], linear.
    public private(set) var speakersPeaks: [Float] = [0, 0]
    /// Peak of what the speakers device really got, linear.
    public private(set) var speakersPlayedPeak: Float = 0
    /// The speakers device's own volume, 0…1; `nil` when it has no control. The Mac's volume keys don't reach it
    /// while the system output is another device (the Apollo).
    public private(set) var speakersVolume: Double?
    public private(set) var speakersError: String?
    /// Why the strips that are off for the speakers are still heard there.
    public private(set) var stripsProblem: String?
    /// AUX 2 is subtracted from the monitor mix now.
    public private(set) var stripCutActive = false

    @ObservationIgnored private var io: HALIO?
    @ObservationIgnored private var units: [UUID: any HostedPluginEngine] = [:]
    /// Plugins being created: whoever needs the same one waits for it instead of creating a second.
    @ObservationIgnored private var loadTasks: [UUID: Task<Void, Never>] = [:]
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
    /// Feed of the loopback driver: the Apollo thread writes, the send device's thread reads.
    @ObservationIgnored private let loopbackRing = LoopbackRing(channels: LoopbackDriver.slotCount * 2)
    @ObservationIgnored private var loopbackIO: LoopbackIO?
    @ObservationIgnored private var graphLoopback: RenderGraph.Loopback?
    /// The device list last sent to the driver: sent again only when it changes.
    @ObservationIgnored private var publishedDevices: [LoopbackDriver.Device]?
    /// Pending reaction to a change in the system's device list.
    @ObservationIgnored private var deviceCheckTask: Task<Void, Never>?
    @ObservationIgnored private var watchingDevices = false
    /// Feed of the speakers: the Apollo thread writes the monitor mix, the speakers' thread reads.
    @ObservationIgnored private let speakersRing = LoopbackRing(channels: 2)
    @ObservationIgnored private var speakersIO: LoopbackIO?
    @ObservationIgnored private var graphMirror: RenderGraph.Mirror?

    public init(storeURL: URL = AudioHost.defaultStoreURL) {
        self.storeURL = storeURL
        if let data = try? Data(contentsOf: storeURL), let saved = try? JSONDecoder().decode(HostSettings.self, from: data) {
            settings = saved
        }
        refreshDevices()
        watchDevices()
    }

    /// Outputs of a chain created while the Apollo isn't connected: VIRTUAL 1/2 once it is.
    public static let defaultOutputs = [4, 5]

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
        onApollo && settings.chains.contains { !$0.isMIDI && isActive($0) }
            || (streamActive && settings.stream.sources.contains { !$0.mute && $0.chain == nil && !$0.inputs.isEmpty })
            || speakersActive
    }

    /// Whether the device needs to be open at all: input for audio chains, output only for MIDI chains.
    /// The Stream mix keeps it open too: it is made in the Apollo cycle.
    public var needsDevice: Bool {
        settings.chains.contains { isActive($0) } || streamActive || speakersActive
    }

    /// The speakers play the monitor mix now: the route asks for them, the host is on the Apollo, the Apollo has
    /// the `MON L/R` inputs and the speakers device is connected.
    public var speakersActive: Bool {
        settings.running && settings.speakers.route.usesSpeakers && onApollo
            && monitorInputs != nil && speakersDevice != nil
    }

    /// Apollo driver inputs that carry the monitor mix (`MON L`, `MON R`).
    public var monitorInputs: [Int]? { apollo.flatMap { Self.monitorInputs(in: $0.inputChannels) } }

    /// Apollo driver inputs that carry AUX 2 (`AUX2 L`, `AUX2 R`), before its return's mute.
    public var auxInputs: [Int]? {
        guard let names = apollo?.inputChannels, let left = names.firstIndex(of: "AUX2 L"), let right = names.firstIndex(of: "AUX2 R") else { return nil }
        return [left, right]
    }

    nonisolated static func monitorInputs(in channels: [String]) -> [Int]? {
        guard let left = channels.firstIndex(of: "MON L"), let right = channels.firstIndex(of: "MON R") else { return nil }
        return [left, right]
    }

    /// Why the speakers are silent although the route asks for them; `nil` when they play or aren't asked for.
    public var speakersProblem: String? {
        guard settings.speakers.route.usesSpeakers else { return nil }
        if !settings.running { return String(localized: "The CPU host is off") }
        if apollo == nil { return String(localized: "Apollo is not connected") }
        if monitorInputs == nil { return String(localized: "This Apollo has no MON L/R inputs") }
        if speakersDevice == nil {
            return settings.speakers.deviceUID == nil
                ? String(localized: "The system output is the Apollo: choose the speakers")
                : String(localized: "The speakers device is disconnected")
        }
        return speakersError
    }

    /// The Stream mix is on, the driver is loaded and at least one source can sound.
    public var streamActive: Bool {
        settings.running && settings.stream.enabled && loopback.ready && settings.stream.sources.contains { source in
            guard !source.mute else { return false }
            guard let id = source.chain else { return !source.inputs.isEmpty }
            return chain(id)?.enabled == true
        }
    }

    /// Whether anything goes to the driver: the Stream mix or a chain's own device.
    private var loopbackWanted: Bool {
        loopback.ready && (streamActive || (settings.stream.chainDevices && !settings.chains.isEmpty))
    }

    private func isActive(_ chain: HostChainConfig) -> Bool {
        settings.running && chain.enabled && (chain.isMIDI || onApollo)
            && chain.plugins.contains { !$0.bypass && units[$0.id] != nil }
    }

    /// The host plays to the Apollo (not to a fallback device).
    public var onApollo: Bool { device?.isApollo == true }

    /// An audio chain is fed by the Apollo inputs: without the Apollo it stays silent.
    public func waitsForApollo(_ chain: HostChainConfig) -> Bool { !chain.isMIDI && device != nil && !onApollo }

    /// How long to wait before closing the input once it's no longer needed: a quick bypass back and forth
    /// shouldn't poke the device.
    public var closeDelay: Duration = .seconds(2)

    /// The plugin is about to be unloaded: its window must be closed.
    @ObservationIgnored public var onPluginRemoved: ((UUID) -> Void)?

    /// The created plugin of a slot: its parameters, latency and window. `nil` while it isn't loaded:
    /// plugins of switched-off chains and bypassed ones are loaded only when they are needed (`load`).
    public func hosted(_ pluginID: UUID) -> (any HostedPlugin)? { units[pluginID] }

    /// The plugin of a slot, loaded now if it wasn't: for its window and parameters.
    /// `nil` if the host is off or the plugin failed to load (see `pluginErrors`).
    public func load(_ pluginID: UUID) async -> (any HostedPlugin)? {
        if let unit = units[pluginID] { return unit }
        guard isEnabled, state != .stopped, let slot = plugin(pluginID)?.slot else { return nil }
        await instantiate(slot)
        return units[pluginID]
    }

    /// Whether the plugin takes part in the sound. Some plugins take seconds to create, block the main thread
    /// meanwhile and keep timers running afterwards, so the others aren't loaded in advance.
    nonisolated static func isNeeded(_ slot: HostPluginSlot, in chain: HostChainConfig) -> Bool {
        chain.enabled && !slot.bypass
    }

    /// Creates the plugins that are needed and not loaded yet. One that failed isn't tried again until `forgetLoadErrors`.
    private func loadNeeded() async {
        // The chains may change while a plugin is being created: look for the next one afresh every time.
        while isEnabled, state != .stopped, device != nil, let slot = nextToLoad() {
            await instantiate(slot)
        }
    }

    private func nextToLoad() -> HostPluginSlot? {
        for chain in settings.chains {
            if let slot = chain.plugins.first(where: {
                Self.isNeeded($0, in: chain) && units[$0.id] == nil && loadTasks[$0.id] == nil && pluginErrors[$0.id] == nil
            }) { return slot }
        }
        return nil
    }

    private func forgetLoadErrors() {
        for slot in settings.chains.flatMap(\.plugins) where units[slot.id] == nil && pluginErrors[slot.id] != nil {
            pluginErrors[slot.id] = nil
        }
    }

    /// "MIC/LINE/HIZ 1" or "VIRTUAL 1/2" by device channel numbers.
    public func channelLabel(_ channels: [Int], output: Bool) -> String {
        let names = apollo.map { output ? $0.outputChannels : $0.inputChannels } ?? []
        let labels = channels.map { names.indices.contains($0) ? names[$0] : "\($0 + 1)" }
        guard labels.count == 2 else { return labels.first ?? "—" }
        // «VIRTUAL 1» + «VIRTUAL 2» → «VIRTUAL 1/2».
        let a = labels[0].split(separator: " "), b = labels[1].split(separator: " ")
        if a.count > 1, a.dropLast() == b.dropLast() { return labels[0] + "/" + (b.last.map(String.init) ?? "") }
        return labels.joined(separator: " + ")
    }

    public func chain(_ id: UUID) -> HostChainConfig? { settings.chains.first { $0.id == id } }

    /// Where the chain is heard now: its Apollo channels, or the fallback device's name.
    public func outputLabel(_ chain: HostChainConfig) -> String {
        if let device, !onApollo { return device.name }
        return channelLabel(chain.outputs, output: true)
    }

    /// Output channels of the device the chain plays to now. On a fallback device every chain plays to its first
    /// pair: the Apollo channel numbers mean nothing there.
    nonisolated static func playbackOutputs(_ outputs: [Int], onApollo: Bool, deviceOutputs: Int) -> [Int] {
        if onApollo { return outputs }
        return Array(0..<min(2, deviceOutputs))
    }

    /// The device the host should play to: the Apollo if it's connected, otherwise the chosen output,
    /// otherwise the system output, otherwise any output that isn't ours.
    nonisolated static func pickDevice(_ devices: [AudioDeviceInfo], preferredUID: String?, defaultUID: String?) -> AudioDeviceInfo? {
        if let apollo = devices.first(where: { $0.isApollo && !$0.inputChannels.isEmpty && !$0.outputChannels.isEmpty }) {
            return apollo
        }
        let candidates = devices.filter(\.canPlayChains)
        if let uid = preferredUID, let chosen = candidates.first(where: { $0.uid == uid }) { return chosen }
        if let uid = defaultUID, let system = candidates.first(where: { $0.uid == uid }) { return system }
        return candidates.first
    }

    /// Chooses the device to play to when the Apollo isn't connected. `nil` is the system output.
    public func setFallbackOutput(_ uid: String?) {
        settings.fallbackOutputUID = uid
        persist()
        Task { await devicesChanged() }
    }

    /// The speakers device: the chosen one if it's connected, otherwise (only when none is chosen) the system output.
    /// Never the Apollo or our own driver, and never some other device in place of a chosen one that is unplugged.
    nonisolated static func pickSpeakers(_ devices: [AudioDeviceInfo], preferredUID: String?, defaultUID: String?) -> AudioDeviceInfo? {
        let candidates = devices.filter(\.canPlayChains)
        guard let uid = preferredUID ?? defaultUID else { return nil }
        return candidates.first { $0.uid == uid }
    }

    /// Changes the speakers: route, device, level. Turning them on also turns the host on: the monitor mix is
    /// read in its cycle. Muting the Apollo monitors for `.speakers` is the caller's job (`HostToolbox.setSpeakers`).
    public func updateSpeakers(_ change: (inout HostSpeakersConfig) -> Void) {
        let old = settings.speakers
        change(&settings.speakers)
        settings.speakers.gainDB = min(max(settings.speakers.gainDB, HostSpeakersConfig.gainRange.lowerBound), HostSpeakersConfig.gainRange.upperBound)
        guard settings.speakers != old else { return }
        persist()
        if settings.speakers.deviceUID != old.deviceUID {
            refreshDevices()
            // A new device: the IO is reopened on it.
            stopSpeakersIO()
        }
        if old.route == settings.speakers.route, old.deviceUID == settings.speakers.deviceUID, let graphMirror {
            // Only the level: the audio thread reads it, the graph isn't rebuilt.
            graphMirror.gain.pointee = Self.linear(settings.speakers.gainDB)
            return
        }
        if settings.speakers.route.usesSpeakers, !old.route.usesSpeakers, !isEnabled {
            Task { await start() }
            return
        }
        rebuild()
        Task { await updateInput() }
    }

    /// The speakers device's own volume: every program on that device gets louder or quieter.
    public func setSpeakersVolume(_ volume: Double) {
        guard let speakersDevice else { return }
        AudioDevices.setOutputVolume(speakersDevice.id, volume)
        refreshSpeakersVolume()
    }

    private func refreshSpeakersVolume() {
        let volume = speakersDevice.flatMap { AudioDevices.outputVolume($0.id) }
        if volume != speakersVolume { speakersVolume = volume }
    }

    /// Turns the subtraction of AUX 2 on or off; `SpeakerStrips` keeps the sends in line with it.
    func setStripCut(active: Bool, problem: String?) {
        if stripCutActive != active { stripCutActive = active }
        if stripsProblem != problem { stripsProblem = problem }
        graphMirror?.cut.pointee = active
    }

    private var auxLagKey: String { String(Int(device?.sampleRate ?? 0)) }

    /// Measures the delay of AUX 2 on the live sound: it may differ between models and sample rates.
    private func measureAuxLag(_ mirror: RenderGraph.Mirror, request: Bool) {
        guard stripCutActive else { return }
        if let stretch = mirror.takeCapture() {
            let key = auxLagKey
            Task { [weak self] in
                let lag = await Task.detached(priority: .utility) { SpeakerStrips.estimateLag(mix: stretch.mix, aux: stretch.aux) }.value
                guard let self, let lag, key == self.auxLagKey, self.graphMirror === mirror else { return }
                mirror.lag.pointee = lag
                guard self.settings.speakers.auxLags[key] != lag else { return }
                self.settings.speakers.auxLags[key] = lag
                self.persist()
            }
        } else if request {
            mirror.requestCapture()
        }
    }

    nonisolated static func linear(_ dB: Double) -> Float { Float(pow(10, dB / 20)) }
    /// Chain latency "input → output" in milliseconds: driver, two buffers, plugins.
    public func latencyMS(_ chainID: UUID) -> Double? {
        guard let device, let chain = chain(chainID) else { return nil }
        let buffer = max(settings.bufferFrames, device.bufferFrames)
        // A MIDI chain has no audio input: MIDI arrives at the next cycle, then one output buffer and the driver.
        let frames = chain.isMIDI || !onApollo
            ? Double(device.outputLatency + 2 * buffer)
            : Double(device.inputLatency + device.outputLatency + 2 * buffer)
        let active = chain.plugins.filter { !$0.bypass }
        // The latency of a plugin that isn't loaded is unknown.
        guard active.allSatisfy({ units[$0.id] != nil || pluginErrors[$0.id] != nil }) else { return nil }
        let plugins = active.compactMap { units[$0.id]?.latency }.reduce(0, +)
        return frames / max(device.sampleRate, 1) * 1000 + plugins * 1000
    }

    // MARK: - Start

    /// Turns the host on. The plugins that take part in the sound are created right away (that doesn't need the input),
    /// the others when they are needed. The Apollo input is opened only when there is at least one running plugin.
    public func start() async {
        guard !isEnabled || state == .stopped || isFailed else { return }
        watchDevices()
        settings.running = true
        persist()
        guard let target = refreshDevices() else {
            // Stays on: the host comes up by itself as soon as an output device appears.
            state = .failed(Self.noDeviceMessage)
            return
        }
        device = target
        if !isRunning { state = .idle }
        refreshLoopback()
        forgetLoadErrors()
        await loadNeeded()
        updateMIDI()
        await updateInput()
    }

    public func stop(remember: Bool = true) {
        deviceCheckTask?.cancel()
        deviceCheckTask = nil
        captureStates()
        closeInput()
        stopMIDI()
        state = .stopped
        if remember {
            settings.running = false
            persist()
        }
    }

    /// The app quits: saves plugin states and releases VST3 and CLAP plugins. If global destructors run at exit,
    /// some plugins (Sonnox VoxD) abort when an instance is still alive.
    public func shutdown() {
        if state != .stopped { stop(remember: false) } else { captureStates() }
        for (id, plugin) in units where plugin is BundlePlugin { release(id) }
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

    /// Loads the plugins that became needed and opens or closes the device according to `needsDevice` and `needsInput`.
    /// Call after any change to chains and bypass.
    public func updateInput() async {
        // Before start() has run, the host only remembers it was on: touching the state here would make
        // start() think it already ran and skip loading the plugins.
        guard isEnabled, state != .stopped else { return }
        await loadNeeded()
        // The host could have been stopped while the plugins were loading.
        guard isEnabled, state != .stopped else { return }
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
        guard let target = device else {
            state = .failed(Self.noDeviceMessage)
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
        // The device could have been switched too: the next updateInput() opens the new one.
        guard needsDevice, io == nil, device?.uid == target.uid else {
            if io == nil, !isFailed { state = .idle }
            return
        }
        let io = HALIO(device: target, input: withInput && needsInput)
        do {
            try io.start(bufferFrames: settings.bufferFrames)
        } catch {
            state = .failed(String(localized: "Could not open \(target.name): \(String(describing: error))"))
            return
        }
        self.io = io
        device = AudioDevices.info(target.id) ?? target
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
        loopbackIO?.stop()
        loopbackIO = nil
        graphLoopback = nil
        streamPeaks = [0, 0]
        stopSpeakersIO()
        graphMirror = nil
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
        settings.stream.sources.removeAll { $0.chain == id }
        settings.stream.slots[id.uuidString] = nil
        for plugin in chain.plugins { release(plugin.id) }
        changed()
    }

    // MARK: - Plugins

    /// Puts a plugin at the end of a chain (or at position `at`).
    @discardableResult
    public func addPlugin(_ entry: PluginEntry, to chainID: UUID, at position: Int? = nil) async -> UUID? {
        let slot: HostPluginSlot
        if let codes = entry.componentCodes, codes.count == 3 {
            slot = HostPluginSlot(name: entry.name, vendor: entry.vendor, codes: codes)
        } else if let bundle = entry.bundle {
            slot = HostPluginSlot(name: entry.name, vendor: entry.vendor, codes: HostPluginSlot.noCodes, bundle: bundle)
        } else {
            pluginErrors[chainID] = String(localized: "\(entry.name): the CPU host runs only Audio Units, VST3 and CLAP")
            return nil
        }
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
        // Enabling a plugin that failed to load tries again.
        if !bypass, units[pluginID] == nil, pluginErrors[pluginID] != nil { pluginErrors[pluginID] = nil }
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
                guard let data = units[id]?.stateData else { continue }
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
            chains.map { [$0.id.uuidString, "\($0.inputs)", "\($0.outputs)", "\(String(describing: $0.midi))"] + $0.plugins.map { "\($0.id)|\($0.codes)|\($0.bundle?.path ?? "")|\($0.bundle?.classID ?? "")" } }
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
                        units[slot.id]?.restore(data)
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
        if isEnabled, state != .stopped, !isFailed {
            // Running or idle: `start()` would do nothing.
            updateMIDI()
            await updateInput()
        } else if !target.isEmpty {
            await start()
        }
        return changes
    }

    // MARK: - Internals

    private func instantiate(_ slot: HostPluginSlot) async {
        if let task = loadTasks[slot.id] {
            await task.value
            return
        }
        guard device != nil else { return }
        loading.insert(slot.id)
        pluginErrors[slot.id] = nil
        let task = Task {
            // Creating a plugin may block the main thread for seconds: let the window draw the progress first.
            try? await Task.sleep(for: .milliseconds(20))
            await create(slot)
            loading.remove(slot.id)
            loadTasks[slot.id] = nil
        }
        loadTasks[slot.id] = task
        await task.value
    }

    private func create(_ slot: HostPluginSlot) async {
        do {
            let unit: any HostedPluginEngine
            if let bundle = slot.bundle {
                let plugin = try BundlePlugin(bundle, name: slot.name)
                // Which plugin of the bundle it is gets fixed on the first load.
                if bundle != plugin.bundle { remember(plugin.bundle, for: slot.id) }
                unit = plugin
            } else {
                unit = try await AudioUnitPlugin(slot)
            }
            // While it was being created, the slot could have changed or gone, and the device too.
            guard let current = self.plugin(slot.id)?.slot, let device else {
                unit.unload()
                return
            }
            if let data = current.state { unit.restore(data) }
            try unit.configure(sampleRate: device.sampleRate)
            units[slot.id] = unit
            let flag = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
            flag.initialize(to: current.bypass)
            bypassFlags[slot.id] = flag
        } catch {
            let reason = (error as? HostError)?.description ?? error.localizedDescription
            pluginErrors[slot.id] = "\(slot.name): \(reason)"
        }
    }

    private func remember(_ bundle: PluginBundle, for pluginID: UUID) {
        for index in settings.chains.indices {
            guard let slot = settings.chains[index].plugins.firstIndex(where: { $0.id == pluginID }) else { continue }
            settings.chains[index].plugins[slot].bundle = bundle
        }
        persist()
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
        onPluginRemoved?(pluginID)
        if let unit = units.removeValue(forKey: pluginID) {
            unit.unload()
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
        syncLoopbackDevices()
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
                return unit.makeStage(bypass: flag, slot: slot)
            }
            let outputs = Self.playbackOutputs(config.outputs, onApollo: onApollo, deviceOutputs: io.device.outputChannels.count)
            let chain = RenderGraph.Chain(inputs: config.inputs, outputs: outputs, stages: stages, gain: Float(pow(10, config.gainDB / 20)), midi: midi)
            built.append(chain)
            map[config.id] = chain
        }
        graphChains = map
        let tap = makeLoopbackTap(for: settings.chains.filter(\.enabled))
        graphLoopback = tap
        let mirror = speakersActive && io.hasInput
            ? monitorInputs.map { RenderGraph.Mirror(ring: speakersRing, inputs: $0, gain: Self.linear(settings.speakers.gainDB), auxInputs: auxInputs,
                                                        cut: stripCutActive, lag: settings.speakers.auxLags[auxLagKey] ?? HostSpeakersConfig.defaultAuxLag) }
            : nil
        graphMirror = mirror
        io.setGraph(RenderGraph(chains: built, loopback: tap, mirror: mirror))
        updateLoopbackIO()
        updateSpeakersIO()
    }

    // MARK: - Speakers

    /// The speakers' IO plays while the graph mirrors the monitor mix; it is reopened when the device changes.
    private func updateSpeakersIO() {
        guard io != nil, graphMirror != nil, let target = speakersDevice, let device else {
            stopSpeakersIO()
            return
        }
        if let speakersIO, speakersIO.device.uid == target.uid { return }
        stopSpeakersIO()
        let io = LoopbackIO(device: target, ring: speakersRing)
        do {
            // The speakers keep their own rate (other apps play there too): the ring resamples.
            try io.start(rate: device.sampleRate, bufferFrames: 256, sourceBufferFrames: max(settings.bufferFrames, device.bufferFrames), matchRate: false)
            speakersIO = io
            speakersError = nil
        } catch {
            speakersError = String(localized: "Could not open \(target.name): \(String(describing: error))")
        }
    }

    private func stopSpeakersIO() {
        speakersIO?.stop()
        speakersIO = nil
        speakersPeaks = [0, 0]
        speakersPlayedPeak = 0
    }

    // MARK: - Loopback driver and the Stream mix

    /// The graph's feed of the driver, in the order of the graph's chains (the enabled ones).
    private func makeLoopbackTap(for chains: [HostChainConfig]) -> RenderGraph.Loopback? {
        guard loopbackWanted else { return nil }
        let index = Dictionary(uniqueKeysWithValues: chains.enumerated().map { ($1.id, $0) })
        let stream = settings.stream
        let chainSlots: [Int?] = chains.map { stream.chainDevices ? stream.slots[$0.id.uuidString] : nil }
        let sources: [RenderGraph.Loopback.Source]? = streamActive ? stream.sources.compactMap { source in
            guard !source.mute else { return nil }
            let gain = Float(pow(10, source.gainDB / 20))
            if let id = source.chain {
                guard let position = index[id] else { return nil }
                return .init(chain: position, gain: gain)
            }
            return source.inputs.isEmpty ? nil : .init(inputs: source.inputs, gain: gain)
        } : nil
        return RenderGraph.Loopback(ring: loopbackRing, chainSlots: chainSlots, sources: sources, streamGain: Float(pow(10, stream.gainDB / 20)))
    }

    /// The send device plays while the Apollo is open and something goes to the driver.
    private func updateLoopbackIO() {
        let wanted = io != nil && graphLoopback != nil
        if !wanted {
            loopbackIO?.stop()
            loopbackIO = nil
            return
        }
        guard loopbackIO == nil, let device, let send = LoopbackDriver.sendDevice() else { return }
        let io = LoopbackIO(device: send, ring: loopbackRing)
        do {
            try io.start(rate: device.sampleRate, bufferFrames: 256, sourceBufferFrames: max(settings.bufferFrames, device.bufferFrames))
            loopbackIO = io
            loopbackError = nil
        } catch {
            loopbackError = String(localized: "Could not open the recording devices: \(String(describing: error))")
        }
    }

    /// Checks the driver again (after an install, or when the settings open) and publishes the devices.
    public func refreshLoopback() {
        let was = loopback.ready
        loopback = LoopbackDriver.status()
        if !loopback.ready { publishedDevices = nil }
        syncLoopbackDevices()
        if was != loopback.ready {
            rebuild()
            Task { await updateInput() }
        }
    }

    /// Chain → driver slot (1…16). Slots that are taken stay with their chains, new chains get the lowest free one,
    /// chains past the 16th get none.
    nonisolated static func assignSlots(_ chains: [HostChainConfig], existing: [String: Int]) -> [String: Int] {
        let range = 1..<LoopbackDriver.slotCount
        var result: [String: Int] = [:]
        var taken = Set<Int>()
        for chain in chains {
            let key = chain.id.uuidString
            if let slot = existing[key], range.contains(slot), !taken.contains(slot) {
                result[key] = slot
                taken.insert(slot)
            }
        }
        for chain in chains where result[chain.id.uuidString] == nil {
            guard let free = range.first(where: { !taken.contains($0) }) else { break }
            result[chain.id.uuidString] = free
            taken.insert(free)
        }
        return result
    }

    /// The input devices the driver should show: the Stream mix and, if on, one per chain.
    public var loopbackDevices: [LoopbackDriver.Device] {
        var list = [LoopbackDriver.Device(slot: 0, uid: LoopbackDriver.streamUID, name: String(localized: "Apollo Mixer Stream"))]
        guard settings.stream.chainDevices else { return list }
        for chain in settings.chains {
            guard let slot = settings.stream.slots[chain.id.uuidString] else { continue }
            list.append(.init(slot: slot, uid: LoopbackDriver.chainUID(chain.id), name: Self.deviceName(chain.name)))
        }
        return list
    }

    /// What recording apps call a chain's input.
    public static func deviceName(_ chainName: String) -> String {
        String(localized: "Apollo Mixer – \(chainName)")
    }

    /// The input device a chain is recorded from, if it has one now.
    public func recordingDevice(for chainID: UUID) -> String? {
        guard loopback.ready, settings.stream.chainDevices, settings.stream.slots[chainID.uuidString] != nil,
              let chain = chain(chainID) else { return nil }
        return Self.deviceName(chain.name)
    }

    private func syncLoopbackDevices() {
        let slots = Self.assignSlots(settings.chains, existing: settings.stream.slots)
        if slots != settings.stream.slots {
            settings.stream.slots = slots
            persist()
        }
        guard loopback.ready else { return }
        let devices = loopbackDevices
        guard devices != publishedDevices else { return }
        if LoopbackDriver.configure(devices) { publishedDevices = devices }
    }

    /// Changes the Stream mix settings. Turning the mix on also turns the host on: the mix is made in its cycle.
    public func updateStream(_ change: (inout HostStreamConfig) -> Void) {
        change(&settings.stream)
        changed()
        if settings.stream.enabled, !isEnabled { Task { await start() } }
    }

    @discardableResult
    public func addStreamSource(inputs: [Int] = [], chain: UUID? = nil, gainDB: Double = 0) -> UUID {
        let source = StreamSource(inputs: chain == nil ? inputs : [], chain: chain, gainDB: gainDB)
        updateStream { $0.sources.append(source) }
        return source.id
    }

    public func updateStreamSource(_ id: UUID, _ change: (inout StreamSource) -> Void) {
        updateStream { stream in
            guard let index = stream.sources.firstIndex(where: { $0.id == id }) else { return }
            change(&stream.sources[index])
        }
    }

    public func removeStreamSource(_ id: UUID) {
        updateStream { $0.sources.removeAll { $0.id == id } }
    }

    /// "ANALOG 2", "S/PDIF L/R" or the chain name.
    public func streamSourceLabel(_ source: StreamSource) -> String {
        if let id = source.chain { return chain(id)?.name ?? String(localized: "deleted chain") }
        let names = apollo?.inputChannels ?? []
        let labels = source.inputs.map { names.indices.contains($0) ? HostToolbox.shortName(names[$0]) : "\($0 + 1)" }
        guard labels.count == 2 else { return labels.first ?? "—" }
        let a = labels[0].split(separator: " "), b = labels[1].split(separator: " ")
        if a.count > 1, a.dropLast() == b.dropLast() { return labels[0] + "/" + (b.last.map(String.init) ?? "") }
        return labels.joined(separator: " + ")
    }

    /// Installs or updates the driver: the administrator password, then Core Audio restarts (every program's
    /// sound stops for a moment). The host is stopped around it and comes back by itself.
    public func installLoopback() async {
        await runLoopbackChange { try await LoopbackDriver.install() }
    }

    public func uninstallLoopback() async {
        await runLoopbackChange { try await LoopbackDriver.uninstall() }
    }

    private func runLoopbackChange(_ action: () async throws -> Void) async {
        guard !loopbackBusy else { return }
        loopbackBusy = true
        loopbackError = nil
        defer { loopbackBusy = false }
        let wasEnabled = isEnabled
        if wasEnabled { stop(remember: false) }
        do {
            try await action()
        } catch {
            loopbackError = String(describing: error)
        }
        // Core Audio comes back within a few seconds.
        publishedDevices = nil
        let wantLoaded = FileManager.default.fileExists(atPath: LoopbackDriver.installURL.path)
        for _ in 0..<24 {
            try? await Task.sleep(for: .milliseconds(500))
            loopback = LoopbackDriver.status()
            if loopback.ready == wantLoaded, refreshDevices() != nil { break }
        }
        syncLoopbackDevices()
        if wasEnabled { await start() }
    }

    // MARK: - Devices

    static var noDeviceMessage: String { String(localized: "No audio output device: the host waits for one to be connected") }

    /// Re-reads the device list and returns the device the host should play to.
    @discardableResult
    private func refreshDevices() -> AudioDeviceInfo? {
        let all = AudioDevices.all()
        apollo = all.first { $0.isApollo && !$0.inputChannels.isEmpty && !$0.outputChannels.isEmpty }
        fallbackDevices = all.filter(\.canPlayChains)
        let defaultUID = AudioDevices.defaultOutputUID()
        speakersDevice = Self.pickSpeakers(all, preferredUID: settings.speakers.deviceUID, defaultUID: defaultUID)
        refreshSpeakersVolume()
        return Self.pickDevice(all, preferredUID: settings.fallbackOutputUID, defaultUID: defaultUID)
    }

    /// Follows devices being connected and disconnected, and the system output being changed.
    private func watchDevices() {
        guard !watchingDevices else { return }
        watchingDevices = true
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.scheduleDeviceCheck() }
            }
        }
    }

    /// Core Audio sends a burst of notifications for one plug-in: react once they settle.
    private func scheduleDeviceCheck() {
        deviceCheckTask?.cancel()
        deviceCheckTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            // The UA driver publishes the device before its channels: wait for them a little.
            for _ in 0..<10 {
                guard !Task.isCancelled else { return }
                let pending = AudioDevices.all().contains { $0.isApollo && ($0.inputChannels.isEmpty || $0.outputChannels.isEmpty) }
                guard pending else { break }
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled else { return }
            await self.devicesChanged()
        }
    }

    /// Moves the host to the device it should play to now, without turning it off: plugins stay loaded,
    /// only the I/O is reopened (and the plugins are reconfigured if the sample rate differs).
    func devicesChanged() async {
        let target = refreshDevices()
        guard isEnabled, state != .stopped else { return }
        guard let target else {
            closeInput()
            device = nil
            state = .failed(Self.noDeviceMessage)
            return
        }
        if let device, device.uid == target.uid, device.sampleRate == target.sampleRate, !isFailed {
            // The host stays where it is, but the speakers may have come or gone.
            if speakersActive != (graphMirror != nil) || speakersIO.map({ $0.device.uid != speakersDevice?.uid }) == true {
                stopSpeakersIO()
                rebuild()
                await updateInput()
            }
            return
        }
        let rateChanged = device?.sampleRate != target.sampleRate
        closeInput()
        device = target
        if isFailed { state = .idle }
        if rateChanged { reconfigureUnits(sampleRate: target.sampleRate) }
        // Plugins that couldn't be created without a device or at the old rate are created now.
        forgetLoadErrors()
        await loadNeeded()
        refreshLoopback()
        updateMIDI()
        await updateInput()
    }

    /// The I/O is closed: no render is in flight, so the plugins can be reallocated at the new rate.
    private func reconfigureUnits(sampleRate: Double) {
        for chain in settings.chains {
            for slot in chain.plugins {
                guard let unit = units[slot.id] else { continue }
                do {
                    try unit.configure(sampleRate: sampleRate)
                } catch {
                    release(slot.id)
                    pluginErrors[slot.id] = "\(slot.name): \(String(describing: error))"
                }
            }
        }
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
                // Assigning redraws the strips even if nothing changed.
                if self.peaks != next { self.peaks = next }
                if let tap = self.graphLoopback {
                    self.streamPeaks = [tap.peaks[0], tap.peaks[1]]
                    tap.peaks[0] = 0
                    tap.peaks[1] = 0
                }
                if let mirror = self.graphMirror {
                    self.speakersPeaks = [mirror.peaks[0], mirror.peaks[1]]
                    mirror.peaks[0] = 0
                    mirror.peaks[1] = 0
                    self.speakersPlayedPeak = self.speakersIO?.playedPeak.pointee ?? 0
                    self.speakersIO?.playedPeak.pointee = 0
                    if tick % 10 == 0 { self.refreshSpeakersVolume() }
                    self.measureAuxLag(mirror, request: tick % 50 == 0)
                }
                // Whole percents, as it is shown.
                let load = (io.load * 100).rounded() / 100
                if self.load != load { self.load = load }
                if self.overloads != io.overloads { self.overloads = io.overloads }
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
