import ApolloMixerKit
import SwiftUI

extension Theme {
    static let cpu = Color(red: 0.36, green: 0.86, blue: 0.62)
}

/// Third-party plugin chain strip: Apollo input (or MIDI) → AU plugins on the CPU → VIRTUAL.
struct HostChainStrip: View {
    @Environment(AppModel.self) private var app
    let chainID: UUID
    @State private var picking = false
    @State private var confirmRemove = false

    var body: some View {
        let host = app.host
        if let chain = host.chain(chainID) {
            VStack(spacing: 8) {
                Text(chain.name)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Text("CPU")
                    .font(.system(size: 8, weight: .heavy))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Theme.cpu.opacity(0.25)))
                    .foregroundStyle(Theme.cpu)
                    .help("Plugins run on the Mac's CPU, not on the Apollo DSP")

                VStack(spacing: 2) {
                    if let midi = chain.midi {
                        MIDISourceMenu(chainID: chainID, source: midi)
                    } else {
                        routeLine(String(localized: "INPUT"), app.host.channelLabel(chain.inputs, output: false))
                    }
                    routeLine(String(localized: "OUTPUT"), host.outputLabel(chain))
                        .help(host.onApollo || host.device == nil ? "" : String(localized: "Apollo is not connected: the chain plays here and goes back to \(host.channelLabel(chain.outputs, output: true)) once it is"))
                    if host.waitsForApollo(chain) {
                        Text("WAITS FOR APOLLO")
                            .font(.system(size: 8, weight: .heavy))
                            .foregroundStyle(.orange)
                            .help("This chain is fed by the Apollo inputs: it is silent until the Apollo is connected")
                    }
                    if let device = host.recordingDevice(for: chainID) {
                        routeLine(String(localized: "REC"), device.replacingOccurrences(of: "Apollo Mixer – ", with: ""))
                            .help(String(localized: "Other apps record this chain from the “\(device)” input"))
                    }
                }

                if HostToolbox.outputActive(chain.outputs, host: host, mixer: app.mixer) == false {
                    inactiveOutputWarning(chain)
                }

                ChipToggle(title: chain.enabled ? String(localized: "ON") : String(localized: "OFF"), isOn: chain.enabled, tint: Theme.cpu) {
                    host.updateChain(chainID) { $0.enabled.toggle() }
                }

                if let source = sourceStrip(chain) {
                    ChipToggle(title: String(localized: "MUTE INPUT"), isOn: app.mixer.bool("/devices/0/inputs/\(source)/Mute"), tint: Theme.danger) {
                        app.mixer.set("/devices/0/inputs/\(source)/Mute", .bool(!app.mixer.bool("/devices/0/inputs/\(source)/Mute")), continuous: true)
                    }
                    .help("Mutes the dry \(app.mixer.inputName(source)) in the monitor so only the processed sound is heard. The signal still goes to the driver as before.")
                }

                VStack(spacing: 3) {
                    SectionLabel(text: String(localized: "PLUGINS"))
                    ForEach(chain.plugins) { slot in
                        HostPluginRow(slot: slot)
                    }
                    Button {
                        picking = true
                    } label: {
                        Text("+ plugin")
                            .font(.system(size: 9))
                            .frame(maxWidth: .infinity, minHeight: 16)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Theme.well))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.label)
                    .popover(isPresented: $picking, arrowEdge: .trailing) {
                        CPUPluginPicker(instruments: chain.isMIDI) { entry in
                            picking = false
                            Task { await host.addPlugin(entry, to: chainID) }
                        }
                    }
                }

                Spacer(minLength: 4)

                HStack(alignment: .bottom, spacing: 3) {
                    peakBar(host.peaks[chainID]?.first ?? 0)
                    peakBar(host.peaks[chainID]?.last ?? 0)
                }
                .frame(height: 90)
                .help(chain.isMIDI ? String(localized: "Left is MIDI activity (note velocity), right is the output") : String(localized: "Left is the chain input, right is the output"))

                if let latency = host.latencyMS(chainID), host.isRunning {
                    Text(String(format: "%.1f ms", latency))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(Theme.label)
                        .help(chain.isMIDI ? String(localized: "Key → sound latency: buffers, output driver and plugins") : String(localized: "Input → output latency: driver, buffers and plugins"))
                }
                Button("Delete") { confirmRemove = true }
                    .buttonStyle(.plain)
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.label)
            }
            .padding(8)
            .frame(width: 118)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.strip))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.cpu.opacity(chain.enabled && host.isRunning ? 0.5 : 0.1)))
            .agentTouch(HostToolbox.touchPath(chain.id))
            .alert("Delete chain “\(chain.name)”?", isPresented: $confirmRemove) {
                Button("Delete", role: .destructive) { host.removeChain(chainID) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The plugins and their settings in this chain will be lost.")
            }
        }
    }

    /// Mixer strip with the same input: ANALOG 1/2 are inputs 0/1 in both the driver and the Engine.
    private func sourceStrip(_ chain: HostChainConfig) -> Int? {
        guard let first = chain.inputs.first, first < 2, app.mixer.has("/devices/0/inputs/\(first)/Mute") else { return nil }
        return first
    }


    /// The chain output is a VIRTUAL strip switched off in Apollo: sound after the plugins is not audible.
    @ViewBuilder
    private func inactiveOutputWarning(_ chain: HostChainConfig) -> some View {
        let pairs = HostToolbox.activeFreeVirtualPairs(host: app.host, mixer: app.mixer, excluding: chain.id)
        VStack(spacing: 4) {
            Text("OUTPUT OFF")
                .font(.system(size: 8, weight: .heavy))
                .foregroundStyle(Theme.danger)
            if let pair = pairs.first {
                Button("→ \(app.host.channelLabel([pair, pair + 1], output: true))") {
                    HostToolbox.moveChain(host: app.host, mixer: app.mixer, id: chain.id, outputs: [pair, pair + 1])
                }
                .font(.system(size: 9, weight: .semibold))
                .help("Move the chain to an enabled VIRTUAL pair")
            } else {
                Text("enable VIRTUAL in Console")
                    .font(.system(size: 8))
                    .foregroundStyle(Theme.label)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(4)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.danger.opacity(0.12)))
        .help(HostToolbox.inactiveOutputHint)
    }
    private func routeLine(_ title: String, _ value: String) -> some View {
        HStack(spacing: 3) {
            Text(title).font(.system(size: 7, weight: .bold)).foregroundStyle(Theme.label)
            Spacer(minLength: 0)
            Text(value).font(.system(size: 9)).foregroundStyle(Theme.text).lineLimit(1)
        }
    }

    private func peakBar(_ linear: Float) -> some View {
        let db = linear > 0 ? 20 * log10(Double(linear)) : -144
        return GeometryReader { geo in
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

/// Plugin in the chain: the dot is bypass, the name opens the window, the menu is order and removal.
struct HostPluginRow: View {
    @Environment(AppModel.self) private var app
    let slot: HostPluginSlot

    var body: some View {
        let host = app.host
        let error = host.pluginErrors[slot.id]
        let loading = host.loading.contains(slot.id)
        HStack(spacing: 4) {
            Circle()
                .fill(slot.bypass ? Theme.well : Theme.cpu)
                .overlay(Circle().stroke(Color.white.opacity(0.2)))
                .frame(width: 8, height: 8)
                .padding(3)
                .contentShape(Rectangle())
                .onTapGesture { host.setBypass(slot.id, !slot.bypass) }
                .help(slot.bypass ? String(localized: "Enable") : String(localized: "Bypass"))
            Text(slot.name)
                .font(.system(size: 9))
                .foregroundStyle(error != nil ? Theme.danger : (slot.bypass ? Theme.label : Theme.text))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { HostPluginWindows.shared.open(slot.id, host: host) }
            if loading { ProgressView().controlSize(.mini) }
        }
        .padding(.horizontal, 1)
        .frame(height: 16)
        .background(RoundedRectangle(cornerRadius: 3).fill(Theme.well))
        .help(error ?? String(localized: "\(slot.name) · \(slot.vendor) — click to open"))
        .contextMenu {
            Button("Open window") { HostPluginWindows.shared.open(slot.id, host: host) }
            Button(slot.bypass ? String(localized: "Enable") : String(localized: "Bypass")) { host.setBypass(slot.id, !slot.bypass) }
            Button("Move up") { host.movePlugin(slot.id, by: -1) }
            Button("Move down") { host.movePlugin(slot.id, by: 1) }
            Divider()
            Button("Remove", role: .destructive) {
                HostPluginWindows.shared.close(slot.id)
                host.removePlugin(slot.id)
            }
        }
    }
}

/// MIDI source of a chain: the device and the channel, changed from a menu.
struct MIDISourceMenu: View {
    @Environment(AppModel.self) private var app
    let chainID: UUID
    let source: HostMIDISource

    var body: some View {
        let host = app.host
        let connected = host.midiSourceConnected(source)
        Menu {
            Button {
                set { $0.device = nil; $0.deviceName = nil }
            } label: {
                if source.device == nil { Label("All MIDI devices", systemImage: "checkmark") } else { Text("All MIDI devices") }
            }
            ForEach(host.midiSources) { device in
                Button {
                    set { $0.device = device.id; $0.deviceName = device.name }
                } label: {
                    if MIDIDeviceMatch.matches(source, device) { Label(device.name, systemImage: "checkmark") } else { Text(device.name) }
                }
            }
            Divider()
            Picker("Channel", selection: Binding(
                get: { source.channel ?? 0 },
                set: { value in set { $0.channel = value == 0 ? nil : value } }
            )) {
                Text("All channels").tag(0)
                ForEach(1...16, id: \.self) { Text("Channel \($0)").tag($0) }
            }
        } label: {
            HStack(spacing: 3) {
                Text("MIDI").font(.system(size: 7, weight: .bold)).foregroundStyle(Theme.label)
                Spacer(minLength: 0)
                Text(host.midiLabel(source))
                    .font(.system(size: 9))
                    .foregroundStyle(connected ? Theme.text : Theme.danger)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        // `.borderlessButton` renders only the first Text of a custom label; `.button` + `.plain` draws it as is.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help(connected ? String(localized: "MIDI source of the chain: the device and the channel") : String(localized: "The MIDI device isn't connected"))
        .onAppear { host.refreshMIDISources() }
    }

    private func set(_ change: (inout HostMIDISource) -> Void) {
        var next = source
        change(&next)
        app.host.updateChain(chainID) { $0.midi = next }
    }
}

enum MIDIDeviceMatch {
    static func matches(_ source: HostMIDISource, _ device: MIDISourceInfo) -> Bool {
        source.device == device.id || (source.deviceName != nil && source.deviceName == device.name)
    }
}

/// Plugin picker for the CPU host (AU, VST3, CLAP): effects, and for a MIDI chain instruments too.
struct CPUPluginPicker: View {
    @Environment(AppModel.self) private var app
    var instruments = false
    let onPick: (PluginEntry) -> Void
    @State private var query = ""
    @State private var found: [PluginEntry] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search: name or vendor", text: $query)
                .textFieldStyle(.roundedBorder)
            List(found) { entry in
                Button {
                    onPick(entry)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(entry.name)
                            Text(verbatim: entry.format.rawValue)
                                .font(.system(size: 7, weight: .heavy))
                                .foregroundStyle(.secondary)
                            if entry.isInstrument {
                                Text("INSTRUMENT")
                                    .font(.system(size: 7, weight: .heavy))
                                    .foregroundStyle(Theme.cpu)
                            }
                        }
                        Text(entry.vendor).font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            Text(instruments
                 ? String(localized: "Instruments and effects: \(found.count). Put the instrument first.")
                 : String(localized: "Effects: \(found.count). UAD plugins aren't needed here — Apollo has slots for them."))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(width: 320, height: 420)
        .task(id: query) {
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            found = HostToolbox.cpuPlugins(app.catalog, query: query, instruments: instruments)
        }
    }
}

/// Creating a chain: where the sound (or MIDI) comes from and where it goes back.
struct NewChainSheet: View {
    enum Source: Hashable { case audio, midi }

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var source = Source.audio
    @State private var input = 0
    @State private var stereoInput = false
    @State private var output = 4
    /// 0 is "all devices", otherwise the source's unique ID.
    @State private var midiDevice: Int32 = 0
    @State private var midiChannel = 0

    var body: some View {
        let device = app.host.apollo
        let inputs = device?.inputChannels ?? []
        let outputs = device?.outputChannels ?? []
        VStack(alignment: .leading, spacing: 14) {
            Text("New third-party plugin chain").font(.headline)
            Picker("Source", selection: $source) {
                // Audio chains are fed by the Apollo inputs: without it only an instrument can be made.
                if device != nil { Text("Apollo input").tag(Source.audio) }
                Text("MIDI instrument").tag(Source.midi)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(source == .audio
                 ? String(localized: "The input sound leaves the Apollo driver into plugins on the Mac's CPU and returns on a VIRTUAL channel — in the mixer it is a separate strip.")
                 : String(localized: "A MIDI keyboard connected to the Mac plays an instrument plugin on the CPU; its sound comes back on a VIRTUAL channel — in the mixer it is a separate strip. The Apollo input and the microphone aren't used."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                if source == .audio {
                    Picker("Input", selection: $input) {
                        ForEach(Array(inputs.enumerated()), id: \.offset) { item in
                            Text(item.element).tag(item.offset)
                        }
                    }
                    Toggle("Stereo (input and the one after it)", isOn: $stereoInput)
                } else {
                    Picker("MIDI device", selection: $midiDevice) {
                        Text("All MIDI devices").tag(Int32(0))
                        ForEach(app.host.midiSources) { Text($0.name).tag($0.id) }
                    }
                    Picker("Channel", selection: $midiChannel) {
                        Text("All channels").tag(0)
                        ForEach(1...16, id: \.self) { Text("Channel \($0)").tag($0) }
                    }
                    if app.host.midiSources.isEmpty {
                        Text("No MIDI devices found. Connect the keyboard to the Mac by USB (or through a USB-MIDI adapter); it will appear here.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if device != nil {
                    Picker("Output (stereo)", selection: $output) {
                        ForEach(Array(stride(from: 0, to: max(0, outputs.count - 1), by: 2)), id: \.self) { index in
                            let off = HostToolbox.outputActive([index, index + 1], host: app.host, mixer: app.mixer) == false
                            Text("\(outputs[index]) / \(outputs[index + 1])" + (off ? String(localized: " — off in Apollo") : "")).tag(index)
                        }
                    }
                }
            }
            if device == nil {
                Text(String(localized: "Apollo is not connected: the instrument plays on “\(app.host.device?.name ?? String(localized: "the system output"))” and moves to VIRTUAL 1/2 by itself once the Apollo is connected."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") {
                    if source == .midi {
                        let device = app.host.midiSources.first { $0.id == midiDevice }
                        let midi = HostMIDISource(device: device?.id, deviceName: device?.name, channel: midiChannel == 0 ? nil : midiChannel)
                        app.createChain(name: device?.name ?? "MIDI", inputs: [], outputs: [output, output + 1], midi: midi)
                    } else {
                        let ins = stereoInput ? [input, input + 1] : [input]
                        let name = inputs.indices.contains(input) ? Self.shortName(inputs[input]) : "CPU"
                        app.createChain(name: name, inputs: ins, outputs: [output, output + 1])
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(device == nil ? source == .audio : outputs.count < 2)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            app.host.refreshMIDISources()
            if device == nil {
                source = .midi
                output = AudioHost.defaultOutputs[0]
            }
            if let active = HostToolbox.activeFreeVirtualPairs(host: app.host, mixer: app.mixer).first {
                output = active
            } else if let virtual = outputs.firstIndex(where: { $0.hasPrefix("VIRTUAL") }) {
                output = virtual - virtual % 2
            }
        }
    }

    /// "MIC/LINE/HIZ 1" → "ANALOG 1", as in the mixer.
    static func shortName(_ channel: String) -> String { HostToolbox.shortName(channel) }
}

/// Narrow "+ CPU" strip at the end of the inputs.
struct AddChainStrip: View {
    @Binding var showNew: Bool

    var body: some View {
        Button {
            showNew = true
        } label: {
            VStack(spacing: 6) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 18))
                Text("CPU\nplugins")
                    .font(.system(size: 9, weight: .semibold))
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(Theme.cpu)
            .frame(width: 54)
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.cpu.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        }
        .buttonStyle(.plain)
        .help("New third-party plugin (AU) chain on the Mac's CPU")
    }
}

/// Host badge in the status bar.
struct HostStatusChip: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let host = app.host
        if !host.chains.isEmpty || host.isEnabled {
            Button {
                Task {
                    if host.isEnabled { host.stop() } else { await host.start() }
                }
            } label: {
                HStack(spacing: 4) {
                    Circle().fill(color).frame(width: 6, height: 6)
                    Text(text).font(.system(size: 10, weight: .semibold).monospacedDigit())
                }
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Capsule().fill(Theme.well))
            }
            .buttonStyle(.plain)
            .help(help)
        }
    }

    private var text: String {
        switch app.host.state {
        case .running: return String(format: "CPU %.0f%%", app.host.load * 100)
        case .idle: return String(localized: "CPU waiting")
        case .stopped: return String(localized: "CPU off")
        case .failed: return String(localized: "CPU error")
        }
    }

    private var color: Color {
        switch app.host.state {
        case .running: return app.host.load > 0.7 ? .orange : Theme.cpu
        case .idle: return Theme.cpu.opacity(0.4)
        case .stopped: return Theme.label
        case .failed: return Theme.danger
        }
    }

    private var help: String {
        switch app.host.state {
        case .running: return String(localized: "Plugin host is running, buffer \(app.host.settings.bufferFrames). Overloads: \(app.host.overloads). Click to turn off.")
        case .idle: return String(localized: "Host is on, but all plugins are bypassed or the chains are empty: the Apollo input is closed and the microphone is not in use. It will open by itself as soon as it's needed. Click to turn off.")
        case .stopped: return String(localized: "The third-party plugin host is off. Click to turn on.")
        case .failed(let reason): return reason + String(localized: " Click to try again.")
        }
    }
}

/// Settings → CPU plugins.
struct HostSettingsView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let host = app.host
        Form {
            Section {
                LabeledContent("State") {
                    switch host.state {
                    case .running: Text("running").foregroundStyle(.green)
                    case .idle: Text("idle: no active plugins, input closed").foregroundStyle(.secondary)
                    case .stopped: Text("off").foregroundStyle(.secondary)
                    case .failed(let reason): Text(reason).foregroundStyle(Theme.danger)
                    }
                }
                HStack {
                    Button(host.isEnabled ? String(localized: "Turn off") : String(localized: "Turn on")) {
                        Task { if host.isEnabled { host.stop() } else { await host.start() } }
                    }
                }
                Picker("Buffer", selection: Binding(
                    get: { host.settings.bufferFrames },
                    set: { value in Task { await host.setBufferFrames(value) } }
                )) {
                    ForEach([32, 64, 128, 256, 512], id: \.self) { frames in
                        Text("\(frames) samples · \(String(format: "%.1f", Double(frames) / (host.device?.sampleRate ?? 48000) * 1000)) ms").tag(frames)
                    }
                }
                if let device = host.device {
                    LabeledContent("Device", value: host.onApollo ? device.name : String(localized: "\(device.name) (Apollo is not connected)"))
                    LabeledContent("Driver latency", value: String(localized: "input \(device.inputLatency), output \(device.outputLatency) samples"))
                }
                Picker("Without Apollo, play on", selection: Binding(
                    get: { host.settings.fallbackOutputUID },
                    set: { host.setFallbackOutput($0) }
                )) {
                    Text("System output").tag(String?.none)
                    ForEach(host.fallbackDevices) { device in
                        Text(device.name).tag(Optional(device.uid))
                    }
                    // The chosen device is unplugged now: keep it in the list, it is used again once it's back.
                    if let uid = host.settings.fallbackOutputUID, !host.fallbackDevices.contains(where: { $0.uid == uid }) {
                        Text("Disconnected device").tag(Optional(uid))
                    }
                }
                LabeledContent("CPU load", value: String(format: String(localized: "%.0f%% · overloads %d"), host.load * 100, host.overloads))
            } header: {
                Text("Third-party plugin host")
            } footer: {
                Text("A smaller buffer means lower latency but higher load and a risk of clicks. For live guitar, 64 is usually right. The buffer changes only for Apollo Mixer; a DAW has its own.\n\nThe Apollo input (macOS sees it as a “microphone”) is open only while at least one plugin in a chain is active. If everything is bypassed, chains are off or empty, the input closes after 2 seconds; the VIRTUAL strip then goes silent, and the dry signal stays on the input strip.\n\nWithout the Apollo the host keeps working on the output chosen above: MIDI instruments and the Stream mix play there, chains fed by the Apollo inputs wait for it. Connecting or disconnecting the Apollo switches the host on the fly.")
            }
            RecordingDevicesSection()
        }
        .formStyle(.grouped)
    }
}
