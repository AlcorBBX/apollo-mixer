import AppKit
import ApolloMixerKit
import SwiftUI

/// Settings → AI: the MCP server and how to connect to it.
struct AISettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var portText = ""

    var body: some View {
        let agent = app.mixer.agent
        Form {
            Section {
                Toggle("Allow the AI to control the mixer", isOn: Binding(
                    get: { app.aiEnabled },
                    set: { value in Task { await app.setAIEnabled(value) } }
                ))
                LabeledContent("Server") {
                    switch app.server {
                    case .running(let port): Text("running · 127.0.0.1:\(String(port))").foregroundStyle(.green)
                    case .stopped: Text("off").foregroundStyle(.secondary)
                    case .failed(let reason): Text(reason).foregroundStyle(Theme.danger)
                    }
                }
                HStack {
                    TextField("Port", text: $portText)
                        .frame(width: 90)
                    Button("Apply") {
                        if let port = UInt16(portText) { Task { await app.applyPort(port) } }
                    }
                    .disabled(UInt16(portText) == nil || UInt16(portText) == app.port)
                }
                LabeledContent("Access") {
                    switch agent.access {
                    case .allowed:
                        Button("Take back control") { agent.takeBack() }
                    case .paused:
                        Button("Give back to AI") { agent.giveBack() }
                    case .off:
                        Text("off")
                    }
                }
            } header: {
                Text("MCP server")
            } footer: {
                Text("The server listens on this computer only. The AI performs 48V, sample-rate/clock changes and sudden monitor volume jumps only after your “Allow”.")
            }

            Section("Claude Code") {
                CopyRow(text: "claude mcp add --transport http --scope user apollo-mixer \(app.endpoint)")
            }

            Section {
                CopyRow(text: desktopConfig, lines: 7)
            } header: {
                Text("Claude Desktop")
            } footer: {
                Text("Add this to the mcpServers section of ~/Library/Application Support/Claude/claude_desktop_config.json and restart Claude. The apollo-mcp bridge is inside the app.")
            }
        }
        .formStyle(.grouped)
        .onAppear { portText = String(app.port) }
    }

    private var desktopConfig: String {
        """
        "apollo-mixer": {
          "command": "\(app.bridgePath)",
          "args": ["--port", "\(app.port)"]
        }
        """
    }
}

struct CopyRow: View {
    let text: String
    var lines = 1
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top) {
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(lines...max(lines, 10))
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(copied ? String(localized: "Copied") : String(localized: "Copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
        }
    }
}

/// Settings → Updates.
struct UpdateSettingsView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let updates = app.updates
        Form {
            Section("This build") {
                LabeledContent("Version", value: "\(updates.current.version) (\(updates.current.build))")
                if let date = updates.current.builtAt {
                    LabeledContent("Built", value: date.formatted(date: .abbreviated, time: .shortened))
                }
                LabeledContent("Source", value: updates.current.sourceRoot?.path ?? String(localized: "unknown"))
                LabeledContent("Update source", value: updates.source.name)
            }
            Section {
                UpdateStatusRow()
            } footer: {
                Text("Every 15 seconds the app compares the sources with its own build. “Update” builds a release via scripts/bundle.sh, swaps the app and restarts it. GitHub Releases will be added here later.")
            }
        }
        .formStyle(.grouped)
    }
}

/// Status row with buttons — shared by settings and the update window.
struct UpdateStatusRow: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let updates = app.updates
        VStack(alignment: .leading, spacing: 8) {
            switch updates.phase {
            case .idle, .checking:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking…")
                }
            case .upToDate:
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Build is up to date")
                    Spacer()
                    Button("Check") { Task { await updates.check() } }
                    Button("Rebuild anyway") { Task { await updates.build() } }
                }
            case .available(let offer):
                HStack {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
                    Text(offer.title)
                    Spacer()
                    Button("Update") { Task { await updates.build() } }
                        .buttonStyle(.borderedProminent)
                }
                Text(offer.details.joined(separator: "\n"))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            case .building:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Building release… The app works as usual.")
                }
            case .ready:
                HStack {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    Text("New build is ready")
                    Spacer()
                    Button("Restart") { app.installUpdate() }
                        .buttonStyle(.borderedProminent)
                }
            case .failed(let reason):
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(reason).font(.caption)
                    Spacer()
                    Button("Again") { Task { await updates.check() } }
                }
            }
        }
    }
}

/// Update window from the status bar: status and build log.
struct UpdateView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Updating Apollo Mixer").font(.headline)
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            UpdateStatusRow()
            if !app.updates.buildLog.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(app.updates.buildLog.enumerated()), id: \.offset) { item in
                                Text(item.element)
                                    .font(.system(size: 10, design: .monospaced))
                                    .textSelection(.enabled)
                                    .id(item.offset)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.35)))
                    .onChange(of: app.updates.buildLog.count) { _, count in
                        proxy.scrollTo(count - 1, anchor: .bottom)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 620, height: app.updates.buildLog.isEmpty ? 200 : 460)
    }
}
