import ApolloMixerKit
import SwiftUI

extension Theme {
    static let stream = Color(red: 0.93, green: 0.42, blue: 0.62)
}

/// The Stream strip: a mix of Apollo inputs and CPU chains that goes to the "Apollo Mixer Stream" input,
/// for Discord, Voice Memos, OBS… It doesn't depend on the monitor mix.
struct StreamStrip: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let host = app.host
        let stream = host.settings.stream
        VStack(spacing: 8) {
            Text("STREAM")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.text)
            Text("REC")
                .font(.system(size: 8, weight: .heavy))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Theme.stream.opacity(0.25)))
                .foregroundStyle(Theme.stream)
                .help("A recordable input for other apps: pick “Apollo Mixer Stream” as the microphone in Discord, Voice Memos or OBS")

            if !host.loopback.ready {
                DriverPrompt()
            } else {
                Text("Apollo Mixer Stream")
                    .font(.system(size: 8))
                    .foregroundStyle(Theme.label)
                    .lineLimit(1)
                    .help("The input device to pick in the recording app")
            }

            ChipToggle(title: stream.enabled ? String(localized: "ON") : String(localized: "OFF"), isOn: stream.enabled, tint: Theme.stream) {
                host.updateStream { $0.enabled.toggle() }
            }

            VStack(spacing: 3) {
                SectionLabel(text: String(localized: "SOURCES"))
                ForEach(stream.sources) { source in
                    StreamSourceRow(source: source)
                }
                AddStreamSourceMenu()
            }

            Spacer(minLength: 4)

            HStack(alignment: .bottom, spacing: 6) {
                VerticalFader(value: Self.position(stream.gainDB), resetValue: Self.position(0)) { value in
                    host.updateStream { $0.gainDB = Self.gain(value) }
                }
                .frame(width: 34)
                HStack(alignment: .bottom, spacing: 3) {
                    StreamPeakBar(linear: host.streamPeaks.first ?? 0)
                    StreamPeakBar(linear: host.streamPeaks.last ?? 0)
                }
            }
            .frame(height: 110)
            EditableValue(text: formatDB(stream.gainDB) + " dB") { value in
                host.updateStream { $0.gainDB = min(12, max(-60, value)) }
            }
            if let error = host.loopbackError {
                Text(error)
                    .font(.system(size: 8))
                    .foregroundStyle(Theme.danger)
                    .lineLimit(3)
            }
        }
        .padding(8)
        .frame(width: 136)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.strip))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.stream.opacity(host.streamActive ? 0.55 : 0.12)))
        .agentTouch(HostToolbox.streamTouchPath)
        .onAppear { host.refreshLoopback() }
    }

    /// Fader position 0…1 ↔ −60…+12 dB; 0 dB sits at 5/6 of the travel.
    static func position(_ db: Double) -> Double { (min(12, max(-60, db)) + 60) / 72 }
    static func gain(_ position: Double) -> Double { (position * 72 - 60).rounded(toPlaces: 1) }
}

/// A source of the mix: the dot mutes it, the slider is its level, the menu removes it.
struct StreamSourceRow: View {
    @Environment(AppModel.self) private var app
    let source: StreamSource

    var body: some View {
        let host = app.host
        VStack(spacing: 1) {
            HStack(spacing: 4) {
                Circle()
                    .fill(source.mute ? Theme.well : Theme.stream)
                    .overlay(Circle().stroke(Color.white.opacity(0.2)))
                    .frame(width: 8, height: 8)
                    .padding(2)
                    .contentShape(Rectangle())
                    .onTapGesture { host.updateStreamSource(source.id) { $0.mute.toggle() } }
                    .help(source.mute ? String(localized: "Unmute in the Stream mix") : String(localized: "Mute in the Stream mix"))
                Text(host.streamSourceLabel(source))
                    .font(.system(size: 9))
                    .foregroundStyle(source.mute ? Theme.label : Theme.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if source.chain != nil {
                    Text("CPU").font(.system(size: 6, weight: .heavy)).foregroundStyle(Theme.cpu)
                }
                Text(formatDB(source.gainDB))
                    .font(.system(size: 8).monospacedDigit())
                    .foregroundStyle(Theme.label)
            }
            Slider(value: Binding(
                get: { source.gainDB },
                set: { value in host.updateStreamSource(source.id) { $0.gainDB = (value * 2).rounded() / 2 } }
            ), in: -60...12)
            .controlSize(.mini)
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 3).fill(Theme.well))
        .contextMenu {
            Button(source.mute ? String(localized: "Unmute") : String(localized: "Mute")) {
                host.updateStreamSource(source.id) { $0.mute.toggle() }
            }
            Button("Reset level to 0 dB") { host.updateStreamSource(source.id) { $0.gainDB = 0 } }
            Divider()
            Button("Remove from the mix", role: .destructive) { host.removeStreamSource(source.id) }
        }
    }
}

/// "+ source": Apollo inputs (mono or a stereo pair) and the CPU chains not yet in the mix.
struct AddStreamSourceMenu: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let host = app.host
        let inputs = (host.device ?? AudioDevices.apollo())?.inputChannels ?? []
        let used = Set(host.settings.stream.sources.compactMap(\.chain))
        Menu {
            Section("Apollo inputs") {
                ForEach(Array(inputs.enumerated()), id: \.offset) { index, name in
                    Button(HostToolbox.shortName(name)) { host.addStreamSource(inputs: [index]) }
                }
            }
            Menu("Stereo pair") {
                ForEach(Array(stride(from: 0, to: max(0, inputs.count - 1), by: 2)), id: \.self) { index in
                    Button("\(HostToolbox.shortName(inputs[index])) + \(HostToolbox.shortName(inputs[index + 1]))") {
                        host.addStreamSource(inputs: [index, index + 1])
                    }
                }
            }
            if !host.chains.isEmpty {
                Section("CPU chains") {
                    ForEach(host.chains.filter { !used.contains($0.id) }) { chain in
                        Button(chain.name) { host.addStreamSource(chain: chain.id) }
                    }
                }
            }
        } label: {
            Text("+ source")
                .font(.system(size: 9))
                .frame(maxWidth: .infinity, minHeight: 16)
                .background(RoundedRectangle(cornerRadius: 3).fill(Theme.well))
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .foregroundStyle(Theme.label)
        .help("Add an Apollo input (the vocal mic, say) or a CPU chain (guitar, an instrument) to the Stream mix")
    }
}

/// The driver isn't loaded: one button installs it.
struct DriverPrompt: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let host = app.host
        VStack(spacing: 4) {
            Text(host.loopback.installed ? "Driver isn't loaded" : "Driver not installed")
                .font(.system(size: 8, weight: .heavy))
                .foregroundStyle(Theme.danger)
                .multilineTextAlignment(.center)
            Button(host.loopback.installed ? String(localized: "Reinstall…") : String(localized: "Install…")) {
                Task { await host.installLoopback() }
            }
            .font(.system(size: 9, weight: .semibold))
            .disabled(host.loopbackBusy || !host.loopback.bundled)
            if host.loopbackBusy { ProgressView().controlSize(.mini) }
        }
        .padding(4)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.danger.opacity(0.12)))
        .help(host.loopback.bundled
              ? String(localized: "Installs the Apollo Mixer recording driver into /Library/Audio/Plug-Ins/HAL. macOS asks for the administrator password, and the sound of every program stops for a second while Core Audio restarts.")
              : String(localized: "This build doesn't carry the driver: build the app with scripts/bundle.sh"))
    }
}

struct StreamPeakBar: View {
    let linear: Float

    var body: some View {
        let db = linear > 0 ? 20 * log10(Double(linear)) : -144
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                Rectangle().fill(Theme.well)
                Rectangle()
                    .fill(db > -1 ? Theme.danger : (db > -12 ? Color.yellow : Color.green))
                    .frame(height: geo.size.height * MeterBar.fraction(db))
            }
        }
        .frame(width: 6)
    }
}

/// Settings → CPU plugins → Recording devices.
struct RecordingDevicesSection: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let host = app.host
        let status = host.loopback
        Section {
            LabeledContent("Driver") {
                if status.ready {
                    Text(status.outdated ? "installed, an update is available" : "installed").foregroundStyle(status.outdated ? .orange : .green)
                } else if status.installed {
                    Text("installed, but Core Audio hasn't loaded it").foregroundStyle(.orange)
                } else {
                    Text("not installed").foregroundStyle(.secondary)
                }
            }
            HStack {
                if !status.installed || !status.ready || status.outdated {
                    Button(status.installed ? String(localized: "Update / reinstall…") : String(localized: "Install…")) {
                        Task { await host.installLoopback() }
                    }
                    .disabled(host.loopbackBusy || !status.bundled)
                }
                if status.installed {
                    Button("Remove…", role: .destructive) { Task { await host.uninstallLoopback() } }
                        .disabled(host.loopbackBusy)
                }
                if host.loopbackBusy { ProgressView().controlSize(.small) }
            }
            if let error = host.loopbackError {
                Text(error).foregroundStyle(Theme.danger).font(.caption)
            }
            Toggle("A recording input for every CPU chain", isOn: Binding(
                get: { host.settings.stream.chainDevices },
                set: { value in host.updateStream { $0.chainDevices = value } }
            ))
            if status.ready {
                LabeledContent("Inputs") {
                    VStack(alignment: .trailing, spacing: 2) {
                        ForEach(host.loopbackDevices, id: \.uid) { Text($0.name) }
                    }
                }
            }
        } header: {
            Text("Recording devices")
        } footer: {
            Text("The driver adds inputs to macOS that any app records like a microphone: “Apollo Mixer Stream” carries the Stream mix (the strip after the CPU chains), and every CPU chain can have an input of its own. In Discord, turn off noise suppression and echo cancellation for music.\n\nInstalling needs the administrator password; the sound of every program stops for a second while Core Audio restarts.")
        }
        .onAppear { host.refreshLoopback() }
    }
}
