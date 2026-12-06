import AppKit
import ApolloMixerKit
import SwiftUI

@main
struct ApolloMixerApp: App {
    @State private var app = AppModel()

    init() {
        // Launched via `swift run` without an .app bundle: otherwise the window gets neither focus nor a Dock icon.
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
                Button("Check for Updates…") {
                    Task { await app.updates.check() }
                }
            }
            StripCommands(app: app)
            CommandGroup(replacing: .newItem) {
                Button("Open Session…") { app.openSession() }
                    .keyboardShortcut("o")
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save Session") { app.saveSession() }
                    .keyboardShortcut("s")
                Button("Save Session As…") { app.saveSessionAs() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .undoRedo) {
                Button(app.mixer.undoLabel.map { String(localized: "Undo “\($0)”") } ?? String(localized: "Undo")) { app.undo() }
                    .keyboardShortcut("z")
                Button(app.mixer.redoLabel.map { String(localized: "Redo “\($0)”") } ?? String(localized: "Redo")) { app.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandMenu("Scenes") {
                Button("A/B") { Task { await app.sessions.toggleAB() } }
                    .keyboardShortcut("b")
                Button("Save Scene…") {
                    if let name = AppModel.promptName(String(localized: "New scene"), initial: String(localized: "Scene \(app.sessions.scenes.count + 1)")) {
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
            CommandMenu("AI") {
                Button("Take back control") { app.mixer.agent.takeBack() }
                    .keyboardShortcut(.escape, modifiers: [.command])
                Button("Give back to AI") { app.mixer.agent.giveBack() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }

        WindowGroup("Plugin", id: "plugin", for: String.self) { $effectPath in
            if let effectPath {
                PluginEditor(effectPath: effectPath)
                    .environment(app)
                    .environment(app.mixer)
            }
        }
        .defaultSize(width: 680, height: 540)

        Window("Plugins", id: "plugins") {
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

/// "Strip" and "Monitor" menus: hotkeys for the selected strip and the monitors.
/// Combinations use ⌥⌘ so they don't intercept input in text fields.
struct StripCommands: Commands {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Toggle("Show hidden strips", isOn: Binding(
                get: { app.showHiddenStrips },
                set: { app.showHiddenStrips = $0 }
            ))
            .keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Plugins on this computer") { openWindow(id: "plugins") }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Divider()
        }
        CommandMenu("Strip") {
            Button("Previous strip") { app.selectStrip(offset: -1) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("Next strip") { app.selectStrip(offset: 1) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Divider()
            Button("Mute") { app.toggleOnSelected("Mute") }
                .keyboardShortcut("m", modifiers: [.command, .option])
                .disabled(app.selectedStrip == nil)
            Button("Solo") { app.toggleOnSelected("Solo") }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(!(app.selectedStrip.map { app.mixer.has($0 + "/Solo") } ?? false))
            Divider()
            Button("Rename…") { app.renamingStrip = app.selectedStrip }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(app.selectedStrip == nil)
            Button(selectedHidden ? String(localized: "Show strip") : String(localized: "Hide strip")) { app.hideSelected() }
                .keyboardShortcut("j", modifiers: [.command, .option])
                .disabled(!(app.selectedStrip.map { app.mixer.has($0 + "/ChannelHidden") } ?? false))
        }
        CommandMenu("Monitor") {
            Button("Mute monitors") { app.toggleMonitor("Mute") }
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
