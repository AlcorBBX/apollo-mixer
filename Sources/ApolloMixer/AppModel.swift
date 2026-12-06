import AppKit
import ApolloMixerKit
import Observation

/// Всё, что живёт столько же, сколько приложение: связь с Engine, каталог плагинов,
/// MCP-сервер для ИИ и обновления.
@MainActor
@Observable
final class AppModel {
    let mixer = MixerState()
    let catalog = PluginCatalog()
    let updates = UpdateManager()
    let host = AudioHost()
    /// Сессии, сцены, A/B, пресеты.
    let sessions: SessionManager
    @ObservationIgnored let mcp: MCPServer
    @ObservationIgnored private let toolbox: MixerToolbox
    @ObservationIgnored private let hostTools: HostToolbox
    @ObservationIgnored private let sessionTools: SessionToolbox
    /// Просьба открыть окно плагина (от ИИ). Главное окно ловит и вызывает openWindow.
    var pluginWindowRequest: String?
    /// Выбранная полоса (путь Engine, `/devices/0/inputs/3`) — к ней относятся горячие клавиши.
    var selectedStrip: String?
    /// Полоса, у которой сейчас открыто поле переименования.
    var renamingStrip: String?
    /// Показывать полосы, скрытые через `ChannelHidden`.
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
        sessionTools = SessionToolbox(sessions: sessions, channels: toolbox)
        toolbox.register(on: mcp)
        toolbox.openPluginWindow = { [weak self] path in self?.pluginWindowRequest = path }
        hostTools.register(on: mcp)
        sessionTools.register(on: mcp)
        hostTools.openPluginWindow = { [weak self] id in
            guard let self else { return }
            HostPluginWindows.shared.open(id, host: self.host)
        }
    }

    // MARK: - Полосы

    /// Входы, которые видны в микшере сейчас.
    var shownInputs: [Int] {
        mixer.visibleInputs.filter { showHiddenStrips || !mixer.isHidden($0) }
    }

    /// Порядок полос слева направо: входы, затем AUX. Для ⌥⌘← / ⌥⌘→.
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
        // Хост плагинов поднимается сам, если в прошлый раз был включён.
        if host.settings.running { await host.start() }
    }

    /// Engine бывает недоступен секунды (перезапуск UA Connect, смена частоты, только что отключился
    /// прошлый клиент). Пока связи нет — пробуем снова каждые 3 секунды.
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
            server = .failed("Порт \(port) занят или недоступен: \(error)")
        }
    }

    func rescanPlugins() async {
        await catalog.scan(session: mixer.connection == .connected ? mixer.session : nil)
    }

    /// Новая цепочка CPU-плагинов. Полоса VIRTUAL, куда она пишет, становится стерео, а хост включается.
    func createChain(name: String, inputs: [Int], outputs: [Int]) {
        HostToolbox.createChain(host: host, mixer: mixer, name: name, inputs: inputs, outputs: outputs)
    }

    /// Ставит новую сборку на место текущей и перезапускает приложение.
    func installUpdate() {
        do {
            host.captureStates()
            try updates.installAndRelaunch()
            // Открытый sheet отменяет terminate («User canceled»): сначала закрываем листы,
            // а если выход всё равно не случился — выходим жёстко, заменщик ждёт именно этого.
            for window in NSApplication.shared.windows {
                if let sheet = window.attachedSheet { window.endSheet(sheet) }
            }
            DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
        } catch {
            NSSound.beep()
        }
    }
}

private extension UInt16 {
    var nonZero: UInt16? { self == 0 ? nil : self }
}
