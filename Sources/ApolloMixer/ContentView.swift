import ApolloMixerKit
import SwiftUI

struct ContentView: View {
    @Environment(MixerState.self) private var mixer
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @State private var showLog = false
    @State private var showUpdate = false
    @State private var showNewChain = false
    /// Tab: `nil` — the main mix, otherwise `OutputMix.id` (`cue1` = HP, `cue2` = LINE 3/4).
    @State private var mixTab: String?

    var body: some View {
        VStack(spacing: 0) {
            StatusBar(showLog: $showLog, showUpdate: $showUpdate)
            AgentBanner(showLog: $showLog)
                .animation(.easeInOut(duration: 0.25), value: mixer.agent.isInControl)
            Divider().overlay(Color.black)
            switch mixer.connection {
            case .connected:
                mixerBody
            case .idle, .connecting:
                ProgressView("Connecting to UA Mixer Engine…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let reason):
                VStack(spacing: 12) {
                    Text("No connection to UA Mixer Engine")
                        .font(.headline)
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("The Engine must be running (port 127.0.0.1:4710). UA Connect or UAD Console usually starts it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Reconnect") {
                        Task { await app.reconnect() }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.panel)
        .modifier(AgentGlow())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showLog) { AgentLogView() }
        .onChange(of: app.pluginWindowRequest) { _, path in
            guard let path else { return }
            openWindow(id: "plugin", value: path)
            app.pluginWindowRequest = nil
        }
        .sheet(isPresented: $showUpdate) { UpdateView() }
        .sheet(isPresented: $showNewChain) { NewChainSheet() }
        .sheet(item: Binding(
            get: { mixer.agent.pendingApproval },
            set: { if $0 == nil, mixer.agent.pendingApproval != nil { mixer.agent.resolveApproval(false) } }
        )) { request in
            AgentApprovalSheet(request: request)
        }
    }

    @ViewBuilder
    private var mixerBody: some View {
        VStack(spacing: 0) {
            MixTabBar(selection: $mixTab)
            if let id = mixTab, let mix = mixer.outputMixes.first(where: { $0.id == id }) {
                HStack(alignment: .top, spacing: 8) {
                    OutputMixBody(mix: mix)
                    MonitorSection()
                        .padding(.vertical, 8)
                        .padding(.trailing, 8)
                }
            } else {
                mainMix
            }
        }
    }

    private var mainMix: some View {
        HStack(alignment: .top, spacing: 8) {
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 6) {
                    ForEach(visibleInputs, id: \.self) { InputStrip(index: $0) }
                    ForEach(app.host.chains) { HostChainStrip(chainID: $0.id) }
                    AddChainStrip(showNew: $showNewChain)
                    StreamStrip()
                    Rectangle().fill(Color.black.opacity(0.4)).frame(width: 2)
                    ForEach(mixer.childIndices(of: "/devices/0/auxs"), id: \.self) { AuxStrip(index: $0) }
                    if let talkback = mixer.talkbackInput { TalkbackStrip(index: talkback) }
                }
                .padding(8)
                .frame(maxHeight: .infinity)
            }
            MonitorSection()
                .padding(.vertical, 8)
                .padding(.trailing, 8)
        }
    }

    private var visibleInputs: [Int] { app.shownInputs }
}

struct StatusBar: View {
    @Environment(MixerState.self) private var mixer
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @Binding var showLog: Bool
    @Binding var showUpdate: Bool

    var body: some View {
        HStack(spacing: 16) {
            Circle()
                .fill(mixer.connection == .connected ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(mixer.string("/devices/0/DeviceName") ?? "Apollo")
                .font(.system(size: 12, weight: .semibold))
            item("RATE", rateText)
            item("CLOCK", (mixer.string("/ClockSource") ?? "—") + (mixer.bool("/ClockLocked") ? "" : " ⚠︎"))
            item("DSP", String(format: "%.0f%%", mixer.double("/TotalDSPLoad") ?? 0))
            item("DELAY COMP", mixer.string("/MaxDelayComp") ?? "—")
            InsertPrintAllToggle()
            Spacer()
            if let error = mixer.lastError {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.danger)
                    .lineLimit(1)
            }
            if app.updates.offer != nil || app.updates.isBusy || isReady {
                Button { showUpdate = true } label: {
                    Label(updateTitle, systemImage: "arrow.down.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(Capsule().fill(Color.green.opacity(0.25)))
                }
                .buttonStyle(.plain)
                .help("Update the app from source")
            }
            SessionChip()
            HostStatusChip()
            AgentStatusChip(showLog: $showLog)
            Button {
                openWindow(id: "plugins")
            } label: {
                Image(systemName: "puzzlepiece.extension")
            }
            .buttonStyle(.plain)
            .help("Plugins on this computer")
            SettingsLink {
                Image(systemName: "gearshape")
            }
            .help("Settings")
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .foregroundStyle(Theme.text)
        .background(Color(white: 0.12))
    }

    private var isReady: Bool {
        if case .ready = app.updates.phase { return true }
        return false
    }

    private var updateTitle: String {
        switch app.updates.phase {
        case .building: String(localized: "Building…")
        case .ready: String(localized: "Restart")
        default: String(localized: "Update available")
        }
    }

    private var rateText: String {
        guard let rate = mixer.double("/SampleRate") else { return "—" }
        return rate.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(rate / 1000)) kHz" : String(format: "%.1f kHz", rate / 1000)
    }

    private func item(_ title: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.label)
            Text(value).font(.system(size: 11).monospacedDigit())
        }
    }
}

/// Global REC/MON for inserts, like the INSERT EFFECTS button in Console: writes the mode to all strips.
struct InsertPrintAllToggle: View {
    @Environment(MixerState.self) private var mixer

    var body: some View {
        let mode = mixer.globalInsertPrint
        Menu {
            Button("REC — print inserts to the recording") { mixer.setAllInsertPrint(.rec) }
            Button("MON — inserts in monitoring only") { mixer.setAllInsertPrint(.mon) }
        } label: {
            HStack(spacing: 4) {
                Text("INSERTS").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.label)
                Text(mode == .mixed ? "REC/MON" : mode.rawValue.uppercased())
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(mode == .rec ? Theme.danger : Theme.text)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Print of UAD inserts for all strips: REC — to the recording, MON — monitoring only. Currently: ")
              + (mode == .mixed ? String(localized: "differs between strips") : mode.rawValue.uppercased()))
    }
}
