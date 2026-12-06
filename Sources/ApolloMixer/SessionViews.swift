import AppKit
import ApolloMixerKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sessions: open, save

extension AppModel {
    static var sessionType: UTType { UTType(filenameExtension: MixerSnapshot.fileExtension) ?? .json }

    func saveSession() {
        if let url = sessions.currentURL { save(to: url) } else { saveSessionAs() }
    }

    func saveSessionAs() {
        let panel = NSSavePanel()
        panel.title = String(localized: "Save Session")
        panel.allowedContentTypes = [Self.sessionType]
        panel.nameFieldStringValue = sessions.currentURL?.deletingPathExtension().lastPathComponent ?? String(localized: "Session")
        panel.directoryURL = sessions.currentURL?.deletingLastPathComponent() ?? sessions.sessionsDirectory
        try? FileManager.default.createDirectory(at: sessions.sessionsDirectory, withIntermediateDirectories: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        save(to: url)
    }

    private func save(to url: URL) {
        do {
            try sessions.save(to: url)
        } catch {
            Self.showError(String(localized: "Session could not be saved"), error)
        }
    }

    func openSession() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Open Session")
        panel.allowedContentTypes = [Self.sessionType, .json]
        panel.directoryURL = sessions.currentURL?.deletingLastPathComponent() ?? sessions.sessionsDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await openSession(url) }
    }

    func openSession(_ url: URL) async {
        let snapshot: MixerSnapshot
        do {
            snapshot = try sessions.read(url)
        } catch {
            Self.showError(String(localized: "Could not open the session"), error)
            return
        }
        let device = mixer.string("/devices/0/DeviceName")
        if let saved = snapshot.device, let device, saved != device {
            guard Self.confirm(String(localized: "Session was saved on \(saved)"), String(localized: "\(device) is connected now. Only what matches by channel will be applied."), action: String(localized: "Load")) else { return }
        }
        let allowPhantom = confirmPhantom(sessions.phantomChannels(in: snapshot.values))
        let report = await sessions.load(snapshot, url: url, allowPhantom: allowPhantom)
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
        if !report.isClean {
            Self.showMessage(String(localized: "Session was not fully loaded"), report.summary)
        }
    }

    func recallScene(_ id: UUID) {
        guard let scene = sessions.scenes.first(where: { $0.id == id }) else { return }
        let allowPhantom = confirmPhantom(sessions.phantomChannels(in: scene.values))
        Task { await sessions.recallScene(id, allowPhantom: allowPhantom) }
    }

    func recallScene(number: Int) {
        guard sessions.scenes.indices.contains(number - 1) else { NSSound.beep(); return }
        recallScene(sessions.scenes[number - 1].id)
    }

    /// 48V is only enabled on load with the person's consent.
    func confirmPhantom(_ channels: [String]) -> Bool {
        guard !channels.isEmpty else { return false }
        return Self.confirm(String(localized: "Enable 48V on \(channels.joined(separator: ", "))?"),
                            String(localized: "This is how it was in the saved state. Ribbon and some dynamic microphones can be damaged. ")
                                + String(localized: "“Without 48V” will load everything else."),
                            action: String(localized: "Enable"), cancel: String(localized: "Without 48V"))
    }

    // MARK: - Undo

    /// ⌘Z: in a text field — its own undo, otherwise the mixer history.
    func undo() {
        if forwardToText("undo:") { return }
        Task { await mixer.undo() }
    }

    func redo() {
        if forwardToText("redo:") { return }
        Task { await mixer.redo() }
    }

    private func forwardToText(_ action: String) -> Bool {
        guard let responder = NSApp.keyWindow?.firstResponder as? NSTextView, responder.isEditable else { return false }
        return NSApp.sendAction(Selector(action), to: nil, from: nil)
    }

    // MARK: - Dialogs

    static func promptName(_ title: String, initial: String = "", info: String? = nil) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        if let info { alert.informativeText = info }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    static func confirm(_ title: String, _ info: String, action: String, cancel: String = String(localized: "Cancel")) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.alertStyle = .warning
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: cancel)
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func showMessage(_ title: String, _ info: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.runModal()
    }

    static func showError(_ title: String, _ error: Error) {
        showMessage(title, (error as? SnapshotError)?.description ?? error.localizedDescription)
    }
}

// MARK: - Status row: session, scenes, A/B

struct SessionChip: View {
    @Environment(AppModel.self) private var app
    @State private var showScenes = false

    var body: some View {
        let sessions = app.sessions
        HStack(spacing: 6) {
            Button { showScenes.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.stack.3d.up")
                    Text(title)
                        .lineLimit(1)
                        .frame(maxWidth: 160)
                    if sessions.busy { ProgressView().controlSize(.mini) }
                }
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Capsule().fill(Theme.well))
            }
            .buttonStyle(.plain)
            .help(sessions.lastMessage ?? String(localized: "Sessions and scenes"))
            .popover(isPresented: $showScenes, arrowEdge: .bottom) { ScenesPanel() }

            Button { Task { await sessions.toggleAB() } } label: {
                HStack(spacing: 0) {
                    abLabel("A", sessions.activeSlot == .a)
                    abLabel("B", sessions.activeSlot == .b)
                }
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(sessions.busy)
            .help("A/B: compare two mix variants (⌘B)")
        }
    }

    private var title: String {
        let sessions = app.sessions
        if let id = sessions.activeScene, let scene = sessions.scenes.first(where: { $0.id == id }) { return scene.name }
        return sessions.currentURL?.deletingPathExtension().lastPathComponent ?? String(localized: "Scenes")
    }

    private func abLabel(_ text: String, _ active: Bool) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(active ? Color.black : Theme.label)
            .frame(width: 20, height: 20)
            .background(active ? Theme.accent : Theme.well)
    }
}

/// Scene list: recall by click, update, rename, delete.
struct ScenesPanel: View {
    @Environment(AppModel.self) private var app
    @State private var newName = ""

    var body: some View {
        let sessions = app.sessions
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Scenes").font(.headline)
                Spacer()
                Button("Open…") { app.openSession() }
                Button("Save…") { app.saveSessionAs() }
            }
            .controlSize(.small)
            if let url = sessions.currentURL {
                Text("Session: \(url.lastPathComponent)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if sessions.scenes.isEmpty {
                Text("A scene is a snapshot of the mix (without CPU chains). Recall it with a click or ⌘1…⌘9; only the difference is applied.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(sessions.scenes.enumerated()), id: \.element.id) { offset, scene in
                HStack(spacing: 8) {
                    Text(offset < 9 ? "⌘\(offset + 1)" : "")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 24, alignment: .leading)
                    Button {
                        app.recallScene(scene.id)
                    } label: {
                        Text(scene.name)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fontWeight(scene.id == sessions.activeScene ? .bold : .regular)
                    }
                    .buttonStyle(.plain)
                    .disabled(sessions.busy)
                    Menu {
                        Button("Update with the current mix") { sessions.updateScene(scene.id) }
                        Button("Rename…") {
                            if let name = AppModel.promptName(String(localized: "Scene name"), initial: scene.name) { sessions.renameScene(scene.id, to: name) }
                        }
                        Divider()
                        Button("Delete", role: .destructive) { sessions.deleteScene(scene.id) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
            Divider()
            HStack {
                TextField("New scene", text: $newName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addScene)
                Button("Remember", action: addScene)
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            HStack {
                Text("A/B: now \(sessions.activeSlot.rawValue)")
                Spacer()
                Button("Copy to \(sessions.activeSlot == .a ? "B" : "A")") { sessions.copyToOtherSlot() }
                Button("Switch") { Task { await sessions.toggleAB() } }
                    .disabled(sessions.busy)
            }
            .controlSize(.small)
            if let message = sessions.lastMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func addScene() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        app.sessions.saveScene(name)
        newName = ""
    }
}

// MARK: - Strip presets (context menu of the strip name)

struct StripPresetMenu: View {
    @Environment(AppModel.self) private var app
    let index: Int

    var body: some View {
        let sessions = app.sessions
        let _ = sessions.presetsRevision
        let presets = sessions.stripPresets()
        Button("Save Strip Preset…") {
            guard let name = AppModel.promptName(String(localized: "Strip preset \(app.mixer.inputName(index))"),
                                                 info: String(localized: "Preamp, Unison and inserts with their parameters. Fader, pan and sends are not included.")) else { return }
            do { _ = try sessions.saveStripPreset(name, channel: index) } catch { AppModel.showError(String(localized: "Preset could not be saved"), error) }
        }
        Menu("Apply Preset") {
            if presets.isEmpty { Text("No presets yet") }
            ForEach(presets) { preset in
                Button(presetTitle(preset)) {
                    Task { await sessions.applyStripPreset(preset, channel: index) }
                }
            }
        }
        .disabled(presets.isEmpty)
        Menu("Delete Preset") {
            ForEach(presets) { preset in
                Button(preset.name, role: .destructive) { sessions.deleteStripPreset(preset.name) }
            }
        }
        .disabled(presets.isEmpty)
    }

    private func presetTitle(_ preset: StripPreset) -> String {
        let plugins = preset.plugins
        return plugins.isEmpty ? preset.name : "\(preset.name) — \(plugins.joined(separator: ", "))"
    }
}

// MARK: - Plugin presets (header of the plugin window)

struct PluginPresetMenu: View {
    @Environment(AppModel.self) private var app
    let effectPath: String
    let engineName: String

    var body: some View {
        let sessions = app.sessions
        let _ = sessions.presetsRevision
        let presets = sessions.pluginPresets(for: engineName)
        Menu {
            ForEach(presets) { preset in
                Button(preset.name) {
                    Task {
                        do { try await sessions.applyPluginPreset(preset, effect: effectPath) } catch { AppModel.showError(String(localized: "Preset was not applied"), error) }
                    }
                }
            }
            if !presets.isEmpty { Divider() }
            Button("Save Preset…") {
                guard let name = AppModel.promptName(String(localized: "Preset \(PresetStore.displayName(engineName))")) else { return }
                do { _ = try sessions.savePluginPreset(name, effect: effectPath) } catch { AppModel.showError(String(localized: "Preset could not be saved"), error) }
            }
            if !presets.isEmpty {
                Menu("Delete") {
                    ForEach(presets) { preset in
                        Button(preset.name, role: .destructive) { sessions.deletePluginPreset(preset.name, plugin: engineName) }
                    }
                }
            }
        } label: {
            Label("Presets", systemImage: "list.star")
        }
        .fixedSize()
        .help("Presets for \(PresetStore.displayName(engineName)): stored in ~/Library/Application Support/ApolloMixer/Presets")
    }
}
