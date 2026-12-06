import AppKit
import ApolloMixerKit
import SwiftUI

@main
struct ApolloMixerApp: App {
    @State private var app = AppModel()

    init() {
        // Запуск через `swift run` без .app-бандла: без этого окно не получит фокус и Dock-иконку.
        NSApplication.shared.setActivationPolicy(.regular)
        DispatchQueue.main.async {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    var body: some Scene {
        WindowGroup("Apollo Mixer") {
            ContentView()
                .environment(app)
                .environment(app.mixer)
                .task { await app.start() }
                .frame(minWidth: 900, minHeight: 640)
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Проверить обновления…") {
                    Task { await app.updates.check() }
                }
            }
            StripCommands(app: app)
            CommandGroup(replacing: .newItem) {
                Button("Открыть сессию…") { app.openSession() }
                    .keyboardShortcut("o")
            }
            CommandGroup(replacing: .saveItem) {
                Button("Сохранить сессию") { app.saveSession() }
                    .keyboardShortcut("s")
                Button("Сохранить сессию как…") { app.saveSessionAs() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .undoRedo) {
                Button(app.mixer.undoLabel.map { "Отменить «\($0)»" } ?? "Отменить") { app.undo() }
                    .keyboardShortcut("z")
                Button(app.mixer.redoLabel.map { "Повторить «\($0)»" } ?? "Повторить") { app.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandMenu("Сцены") {
                Button("A/B") { Task { await app.sessions.toggleAB() } }
                    .keyboardShortcut("b")
                Button("Запомнить сцену…") {
                    if let name = AppModel.promptName("Новая сцена", initial: "Сцена \(app.sessions.scenes.count + 1)") {
                        app.sessions.saveScene(name)
                    }
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                ForEach(Array(app.sessions.scenes.prefix(9).enumerated()), id: \.element.id) { offset, scene in
                    Button(scene.name) { app.recallScene(scene.id) }
                        .keyboardShortcut(KeyEquivalent(Character("\(offset + 1)")))
                }
            }
            CommandMenu("ИИ") {
                Button("Забрать управление") { app.mixer.agent.takeBack() }
                    .keyboardShortcut(.escape, modifiers: [.command])
                Button("Вернуть ИИ") { app.mixer.agent.giveBack() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }

        WindowGroup("Плагин", id: "plugin", for: String.self) { $effectPath in
            if let effectPath {
                PluginEditor(effectPath: effectPath)
                    .environment(app)
                    .environment(app.mixer)
            }
        }
        .defaultSize(width: 680, height: 540)

        Window("Плагины", id: "plugins") {
            PluginBrowser()
                .environment(app)
                .environment(app.mixer)
        }
        .defaultSize(width: 980, height: 620)

        Settings {
            SettingsView()
                .environment(app)
                .environment(app.mixer)
        }
    }
}

/// Меню «Полоса» и «Монитор»: горячие клавиши для выбранной полосы и мониторов.
/// Комбинации с ⌥⌘, чтобы не перехватывать ввод в текстовых полях.
struct StripCommands: Commands {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Toggle("Показывать скрытые полосы", isOn: Binding(
                get: { app.showHiddenStrips },
                set: { app.showHiddenStrips = $0 }
            ))
            .keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Плагины на компьютере") { openWindow(id: "plugins") }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Divider()
        }
        CommandMenu("Полоса") {
            Button("Предыдущая полоса") { app.selectStrip(offset: -1) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("Следующая полоса") { app.selectStrip(offset: 1) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Divider()
            Button("Mute") { app.toggleOnSelected("Mute") }
                .keyboardShortcut("m", modifiers: [.command, .option])
                .disabled(app.selectedStrip == nil)
            Button("Solo") { app.toggleOnSelected("Solo") }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(!(app.selectedStrip.map { app.mixer.has($0 + "/Solo") } ?? false))
            Divider()
            Button("Переименовать…") { app.renamingStrip = app.selectedStrip }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(app.selectedStrip == nil)
            Button(selectedHidden ? "Показать полосу" : "Скрыть полосу") { app.hideSelected() }
                .keyboardShortcut("j", modifiers: [.command, .option])
                .disabled(!(app.selectedStrip.map { app.mixer.has($0 + "/ChannelHidden") } ?? false))
        }
        CommandMenu("Монитор") {
            Button("Mute мониторов") { app.toggleMonitor("Mute") }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Button("Dim") { app.toggleMonitor("DimOn") }
                .keyboardShortcut("d", modifiers: [.command])
            Button("Mono") { app.toggleMonitor("MixToMono") }
                .keyboardShortcut("d", modifiers: [.command, .shift])
        }
    }

    private var selectedHidden: Bool {
        app.selectedStrip.map { app.mixer.bool($0 + "/ChannelHidden") } ?? false
    }
}
