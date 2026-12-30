import AppKit
import ApolloMixerKit
import Observation

/// Everything that lives as long as the app: the Engine connection, the plugin catalog,
/// the MCP server for the AI, and updates.
@MainActor
@Observable
final class AppModel {
    let mixer = MixerState()
    let catalog = PluginCatalog()
    let updates = UpdateManager()
    let host = AudioHost()
    /// Sessions, scenes, A/B, presets.
    let sessions: SessionManager
    /// Keeps the strips that are off for the speakers out of them.
    @ObservationIgnored private let speakerStrips: SpeakerStrips
    @ObservationIgnored let mcp: MCPServer
    @ObservationIgnored private let toolbox: MixerToolbox
    @ObservationIgnored private let hostTools: HostToolbox
    @ObservationIgnored private let sessionTools: SessionToolbox
    /// Request to open a plugin window (from the AI). The main window catches it and calls openWindow.
    var pluginWindowRequest: String?
    /// Selected strip (Engine path, `/devices/0/inputs/3`) — keyboard shortcuts act on it.
    var selectedStrip: String?
    /// Strip whose rename field is currently open.
    var renamingStrip: String?
    /// Show strips hidden via `ChannelHidden`.
    var showHiddenStrips = false

    enum ServerState: Equatable {
        case stopped
        case running(UInt16)
        case failed(String)
    }

    private(set) var server: ServerState = .stopped
    var port: UInt16 = UInt16(UserDefaults.standard.integer(forKey: "mcpPort")).nonZero ?? MCPServer.defaultPort
    var aiEnabled: Bool = UserDefaults.standard.object(forKey: "aiEnabled") as? Bool ?? true

    private var started = false

    init() {
        mcp = MCPServer(version: updates.current.version)
        toolbox = MixerToolbox(mixer: mixer, catalog: catalog)
        hostTools = HostToolbox(host: host, mixer: mixer, catalog: catalog)
        sessions = SessionManager(mixer: mixer, host: host)
        speakerStrips = SpeakerStrips(host: host, mixer: mixer)
        sessionTools = SessionToolbox(sessions: sessions, channels: toolbox)
        toolbox.register(on: mcp)
        toolbox.openPluginWindow = { [weak self] path in self?.pluginWindowRequest = path }
        hostTools.register(on: mcp)
        sessionTools.register(on: mcp)
        hostTools.openPluginWindow = { [weak self] id in
            guard let self else { return }
            HostPluginWindows.shared.open(id, host: self.host)
        }
        // The meters aren't redrawn while no window is on screen: hidden, minimized or covered.
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [mixer] _ in
            MainActor.assumeIsolated {
                mixer.meters.isVisible = NSApplication.shared.windows.contains { $0.occlusionState.contains(.visible) }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [host] _ in
            MainActor.assumeIsolated { host.shutdown() }
            // `terminate` ends with exit(), which runs the global destructors of every loaded plugin while the
            // plugins' own threads (JUCE timers, Auto-Tune workers) are still alive: they crash on destroyed mutexes.
            // Exit handlers run last-registered first, so this one ends the process before any plugin's.
            atexit { AppModel.exitSkippingDestructors() }
        }
    }

    /// Ends the process without running global destructors, see `init`.
    nonisolated private static func exitSkippingDestructors() -> Never {
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        _exit(0)
    }

    // MARK: - Strips

    /// Inputs currently visible in the mixer.
    var shownInputs: [Int] {
        mixer.visibleInputs.filter { showHiddenStrips || !mixer.isHidden($0) }
    }

    /// Strip order left to right: inputs, then AUX. For ⌥⌘← / ⌥⌘→.
    var stripOrder: [String] {
        shownInputs.map { "/devices/0/inputs/\($0)" } + mixer.childIndices(of: "/devices/0/auxs").map { "/devices/0/auxs/\($0)" }
    }

    func selectStrip(offset: Int) {
        let order = stripOrder
        guard !order.isEmpty else { return }
        guard let current = selectedStrip, let position = order.firstIndex(of: current) else {
            selectedStrip = offset >= 0 ? order.first : order.last
            return
        }
        selectedStrip = order[min(order.count - 1, max(0, position + offset))]
    }

    func toggleOnSelected(_ property: String) {
        guard let strip = selectedStrip, mixer.has(strip + "/" + property) else { return }
        mixer.set(strip + "/" + property, .bool(!mixer.bool(strip + "/" + property)), continuous: true)
    }

    func hideSelected() {
        guard let strip = selectedStrip, mixer.has(strip + "/ChannelHidden") else { return }
        let hidden = !mixer.bool(strip + "/ChannelHidden")
        mixer.set(strip + "/ChannelHidden", .bool(hidden))
        if hidden, !showHiddenStrips { selectedStrip = nil }
    }

    func toggleMonitor(_ property: String) {
        let path = "/devices/0/outputs/4/" + property
        mixer.set(path, .bool(!mixer.bool(path)))
    }

    var bridgePath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/apollo-mcp").path
    }

    var endpoint: String { "http://127.0.0.1:\(port)/mcp" }

    func start() async {
        guard !started else { return }
        started = true
        if aiEnabled { await startServer() } else { mixer.agent.access = .off }
        updates.startWatching()
        await mixer.start()
        await catalog.scan(session: mixer.connection == .connected ? mixer.session : nil)
        keepConnected()
        speakerStrips.start()
        // The plugin host starts on its own if it was enabled last time.
        if host.settings.running { await host.start() }
    }

    /// The Engine can be unavailable for a few seconds (UA Connect restart, sample-rate change, the
    /// previous client has just disconnected). While there is no connection, retry every 3 seconds.
    private func keepConnected() {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self else { return }
                if case .failed = self.mixer.connection {
                    await self.reconnect()
                }
            }
        }
    }

    func reconnect() async {
        await mixer.stop()
        await mixer.start()
        if catalog.uad.isEmpty, mixer.connection == .connected {
            await catalog.scan(session: mixer.session)
        }
    }

    func setAIEnabled(_ enabled: Bool) async {
        aiEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "aiEnabled")
        if enabled {
            mixer.agent.access = .allowed
            await startServer()
        } else {
            mixer.agent.access = .off
            mixer.agent.resolveApproval(false)
            mcp.stop()
            server = .stopped
        }
    }

    func applyPort(_ newPort: UInt16) async {
        port = newPort
        UserDefaults.standard.set(Int(newPort), forKey: "mcpPort")
        mcp.stop()
        server = .stopped
        if aiEnabled { await startServer() }
    }

    private func startServer() async {
        do {
            try await mcp.start(port: port)
            server = .running(mcp.boundPort ?? port)
        } catch {
            server = .failed(String(localized: "Port \(String(port)) is busy or unavailable: \(String(describing: error))"))
        }
    }

    func rescanPlugins() async {
        await catalog.scan(session: mixer.connection == .connected ? mixer.session : nil)
    }

    /// New chain of CPU plugins. The VIRTUAL strip it writes to becomes stereo, and the host is enabled.
    func createChain(name: String, inputs: [Int], outputs: [Int], midi: HostMIDISource? = nil) {
        HostToolbox.createChain(host: host, mixer: mixer, name: name, inputs: inputs, outputs: outputs, midi: midi)
    }

    /// Puts the new build in place of the current one and restarts the app.
    func installUpdate() {
        do {
            host.captureStates()
            try updates.installAndRelaunch()
            // An open sheet cancels terminate ("User canceled"): close the sheets first,
            // and if the app still doesn't quit, exit hard — the replacer waits for exactly that.
            for window in NSApplication.shared.windows {
                if let sheet = window.attachedSheet { window.endSheet(sheet) }
            }
            DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [host] in
                host.shutdown()
                Self.exitSkippingDestructors()
            }
        } catch {
            NSSound.beep()
        }
    }
}

private extension UInt16 {
    var nonZero: UInt16? { self == 0 ? nil : self }
}
