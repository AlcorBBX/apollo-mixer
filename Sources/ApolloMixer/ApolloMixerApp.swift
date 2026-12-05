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
