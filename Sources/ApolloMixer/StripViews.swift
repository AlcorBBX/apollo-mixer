import ApolloMixerKit
import SwiftUI

/// Input strip `/devices/0/inputs/N`.
struct InputStrip: View {
    @Environment(MixerState.self) private var mixer
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    let index: Int
    @State private var confirmPhantom = false
    @State private var pickingUnison = false

    private var base: String { "/devices/0/inputs/\(index)" }
    private var preamp: String { base + "/preamps/0" }
    private var stereo: Bool { mixer.bool(base + "/Stereo") }

    var body: some View {
        VStack(spacing: 8) {
            StripHeader(base: base, namePath: mixer.inputNamePath(index), fallback: "IN \(index + 1)")

            if mixer.has(preamp + "/Gain") {
                preampSection
            } else {
                Spacer().frame(height: 4)
            }

            InsertList(base: base, printIndex: index)

            Divider().overlay(Color.white.opacity(0.06))

            Knob(value: ((mixer.double(base + "/Pan") ?? 0) + 1) / 2, size: 30, tint: Theme.power, bipolar: true, resetValue: 0.5) { v in
                mixer.set(base + "/Pan", .number((v * 2 - 1).rounded(toPlaces: 2)), continuous: true)
            }
            .help("Pan")

            HStack(spacing: 4) {
                ChipToggle(title: "S", isOn: mixer.bool(base + "/Solo"), tint: Theme.solo) {
                    mixer.set(base + "/Solo", .bool(!mixer.bool(base + "/Solo")), continuous: true)
                }
                ChipToggle(title: "M", isOn: mixer.bool(base + "/Mute"), tint: Theme.danger) {
                    mixer.set(base + "/Mute", .bool(!mixer.bool(base + "/Mute")), continuous: true)
                }
            }

            if app.host.settings.speakers.route.usesSpeakers { speakersToggle }

            FaderWithMeters(base: base, meterPaths: meterPaths)

            latencyLabel
        }
        .padding(8)
        .frame(width: 104)
        .stripChrome(base)
        .agentTouch(base + "/")
        .alert("Enable 48V phantom power?", isPresented: $confirmPhantom) {
            Button("Enable", role: .destructive) { mixer.set(preamp + "/48V", .bool(true)) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Ribbon and some dynamic microphones can be damaged. Turn down the monitor volume before enabling.")
        }
    }

    /// Whether the strip is heard on the speakers (the second output device).
    private var speakersToggle: some View {
        let host = app.host
        let on = HostToolbox.isOnSpeakers(host: host, strip: index)
        return ChipToggle(title: "SPK", isOn: on, tint: Theme.power) {
            HostToolbox.setOnSpeakers(host: host, strip: index, !on)
        }
        .help(on ? String(localized: "The strip is heard on the speakers. Click — remove it from the speakers only")
                 : String(localized: "The strip is not heard on the speakers, only in the monitors and headphones. Click — bring it back"))
    }

    private var meterPaths: [String] {
        if stereo { return [base + "/meters/0", base + "/meters/1"] }
        return [base + "/meters/0"]
    }

    @ViewBuilder
    private var preampSection: some View {
        let custom = mixer.string(preamp + "/PreampGainCustomDisplayText")
        let gainText = (custom != nil && custom != "---") ? custom! : "\(Int(mixer.double(preamp + "/Gain") ?? 0)) dB"
        let unison = mixer.string(preamp + "/effects/0/EffectName") ?? ""
        let line = mixer.string(base + "/IOType") == "Line"
        let hiZ = mixer.bool(preamp + "/HiZ")

        VStack(spacing: 6) {
            Text(unison.isEmpty ? "UNISON —" : unison.replacingOccurrences(of: "UAD ", with: ""))
                .font(.system(size: 9))
                .foregroundStyle(unison.isEmpty ? Theme.label : Theme.accent)
                .lineLimit(1)
                .contentShape(Rectangle())
                .onTapGesture {
                    if unison.isEmpty { pickingUnison = true } else { openWindow(id: "plugin", value: preamp + "/effects/0") }
                }
                .help(unison.isEmpty ? String(localized: "Unison slot is empty — click to choose a preamp") : String(localized: "\(unison) — click to open"))
                .contextMenu {
                    if !unison.isEmpty {
                        Button("Open") { openWindow(id: "plugin", value: preamp + "/effects/0") }
                        Button("Replace…") { pickingUnison = true }
                        Button("Remove Unison", role: .destructive) { app.setPlugin(nil, at: preamp + "/effects/0") }
                    }
                }
                .popover(isPresented: $pickingUnison, arrowEdge: .trailing) {
                    PluginPicker(unison: true) { entry in
                        pickingUnison = false
                        app.setPlugin(entry, at: preamp + "/effects/0")
                    }
                }

            Knob(value: mixer.double(preamp + "/GainTapered") ?? 0,
                 resetValue: mixer.info(preamp + "/GainTapered")?.defaultValue?.doubleValue) { v in
                mixer.set(preamp + "/GainTapered", .number(v), continuous: true)
            }
            .help("Gain. Double-click or ⌥-click — default")
            EditableValue(text: gainText) { db in
                mixer.set(preamp + "/Gain", .number(mixer.clamped(preamp + "/Gain", db).rounded()), continuous: true)
            }

            HStack(spacing: 4) {
                ChipToggle(title: line ? "LINE" : "MIC", isOn: line, tint: Theme.power) {
                    mixer.set(base + "/IOType", .string(line ? "Mic" : "Line"))
                }
                if mixer.has(preamp + "/HiZ") {
                    Text("Hi-Z")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(hiZ ? Color.black : Theme.label)
                        .frame(maxWidth: .infinity, minHeight: 20)
                        .background(RoundedRectangle(cornerRadius: 4).fill(hiZ ? Theme.accent : Theme.well))
                        .help("Hi-Z switches on by itself when a plug is inserted in the front jack")
                }
            }
            HStack(spacing: 4) {
                ChipToggle(title: "48V", isOn: mixer.bool(preamp + "/48V"), tint: Theme.danger, enabled: !line) {
                    if mixer.bool(preamp + "/48V") {
                        mixer.set(preamp + "/48V", .bool(false))
                    } else {
                        confirmPhantom = true
                    }
                }
                ChipToggle(title: "PAD", isOn: mixer.bool(preamp + "/Pad")) {
                    mixer.set(preamp + "/Pad", .bool(!mixer.bool(preamp + "/Pad")))
                }
            }
            HStack(spacing: 4) {
                ChipToggle(title: "Ø", isOn: mixer.bool(preamp + "/Phase")) {
                    mixer.set(preamp + "/Phase", .bool(!mixer.bool(preamp + "/Phase")))
                }
                ChipToggle(title: "LC", isOn: mixer.bool(preamp + "/LowCut")) {
                    mixer.set(preamp + "/LowCut", .bool(!mixer.bool(preamp + "/LowCut")))
                }
            }
        }
    }

    @ViewBuilder
    private var latencyLabel: some View {
        let samples = Int(mixer.double(base + "/Latency") ?? 0)
        Text(samples > 0 ? "\(samples) smp" : " ")
            .font(.system(size: 9).monospacedDigit())
            .foregroundStyle(Theme.label)
            .help("Channel delay in samples: inserts plus Input Delay Compensation")
    }
}

/// Insert slots 0…3. The dot is power, the name picks a plugin, right-click opens a menu.
struct InsertList: View {
    let base: String
    var slots = 4
    /// Input index for the REC/MON switch. AUX has none.
    var printIndex: Int?

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                SectionLabel(text: "INSERTS")
                if let printIndex { InsertPrintToggle(index: printIndex) }
            }
            ForEach(0..<slots, id: \.self) { slot in
                InsertSlotRow(path: "\(base)/effects/\(slot)")
            }
        }
    }
}

/// REC/MON of the strip's inserts: print plugins to the recording or to monitoring only.
struct InsertPrintToggle: View {
    @Environment(MixerState.self) private var mixer
    let index: Int

    var body: some View {
        if let mode = mixer.insertPrint(index) {
            let rec = mode == .rec
            Text(rec ? "REC" : "MON")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(rec ? Color.black : Theme.label)
                .padding(.horizontal, 4)
                .frame(height: 14)
                .background(RoundedRectangle(cornerRadius: 3).fill(rec ? Theme.danger : Theme.well))
                .contentShape(Rectangle())
                .onTapGesture { mixer.setInsertPrint(index, rec ? .mon : .rec) }
                .help(rec ? String(localized: "REC: inserts are printed to the recording. Click — monitoring only (MON)")
                          : String(localized: "MON: inserts in monitoring only, the dry signal goes to the recording. Click — print (REC)"))
        }
    }
}

struct InsertSlotRow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    let path: String
    @State private var picking = false

    var body: some View {
        let mixer = app.mixer
        let name = (mixer.string(path + "/EffectName") ?? "").replacingOccurrences(of: "UAD ", with: "")
        let power = mixer.bool(path + "/Power")
        HStack(spacing: 4) {
            Circle()
                .fill(name.isEmpty ? Color.clear : (power ? Theme.power : Theme.well))
                .overlay(Circle().stroke(Color.white.opacity(name.isEmpty ? 0 : 0.2)))
                .frame(width: 8, height: 8)
                .padding(3)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !name.isEmpty else { return }
                    mixer.set(path + "/Power", .bool(!power))
                }
                .help(name.isEmpty ? "" : (power ? String(localized: "Turn off") : String(localized: "Turn on")))
            Text(name.isEmpty ? "+" : name)
                .font(.system(size: 9))
                .foregroundStyle(name.isEmpty ? Theme.label.opacity(0.5) : (power ? Theme.text : Theme.label))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    if name.isEmpty { picking = true } else { openWindow(id: "plugin", value: path) }
                }
        }
        .padding(.horizontal, 1)
        .frame(height: 16)
        .background(RoundedRectangle(cornerRadius: 3).fill(Theme.well))
        .help(name.isEmpty ? String(localized: "Empty slot — click to put in a plugin") : String(localized: "\(name) — click to open"))
        .contextMenu {
            if !name.isEmpty {
                Button("Open \(name)") { openWindow(id: "plugin", value: path) }
                Button(power ? String(localized: "Turn off") : String(localized: "Turn on")) { mixer.set(path + "/Power", .bool(!power)) }
                Button("Replace…") { picking = true }
                Button("Remove", role: .destructive) { app.setPlugin(nil, at: path) }
            } else {
                Button("Put in a plugin…") { picking = true }
            }
        }
        .popover(isPresented: $picking, arrowEdge: .trailing) {
            PluginPicker(unison: false) { entry in
                picking = false
                app.setPlugin(entry, at: path)
            }
        }
    }
}

/// `FaderLevelTapered` fader with the `FaderLevel` label in dB and meters.
struct FaderWithMeters: View {
    @Environment(MixerState.self) private var mixer
    let base: String
    let meterPaths: [String]
    var levelName = "FaderLevel"

    var body: some View {
        VStack(spacing: 4) {
            HStack(alignment: .bottom, spacing: 6) {
                VerticalFader(value: mixer.double(base + "/\(levelName)Tapered") ?? 0, resetValue: 0.7818182110786438) { v in
                    mixer.set(base + "/\(levelName)Tapered", .number(v), continuous: true)
                }
                .frame(width: 34)
                .help("Double-click or ⌥-click — 0 dB")
                HStack(spacing: 2) {
                    ForEach(meterPaths, id: \.self) { MeterBar(meterPath: $0) }
                }
            }
            .frame(minHeight: 160, maxHeight: .infinity)
            EditableValue(text: formatDB(mixer.double(base + "/\(levelName)"))) { db in
                let path = base + "/\(levelName)"
                mixer.set(path, .number(mixer.clamped(path, db).rounded(toPlaces: 1)), continuous: true)
            }
        }
    }
}

/// AUX return `/devices/0/auxs/N`.
struct AuxStrip: View {
    @Environment(MixerState.self) private var mixer
    @Environment(AppModel.self) private var app
    let index: Int
    private var base: String { "/devices/0/auxs/\(index)" }

    var body: some View {
        VStack(spacing: 8) {
            StripHeader(base: base, namePath: base + "/Name", fallback: "AUX \(index + 1)")
            InsertList(base: base)
            if index == 1, app.host.stripCutActive {
                Text("USED BY SPK")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Theme.power)
                    .help("AUX 2 carries the strips that are off for the speakers. It is released when SPK is on for all strips.")
            }
            HStack(spacing: 4) {
                let post = mixer.bool(base + "/SendPostFader")
                ChipToggle(title: post ? "POST" : "PRE", isOn: post, tint: Theme.power) {
                    mixer.set(base + "/SendPostFader", .number(post ? 0 : 1))
                }
            }
            HStack(spacing: 4) {
                ChipToggle(title: "MONO", isOn: mixer.bool(base + "/MixToMono")) {
                    mixer.set(base + "/MixToMono", .bool(!mixer.bool(base + "/MixToMono")))
                }
                ChipToggle(title: "M", isOn: mixer.bool(base + "/Mute"), tint: Theme.danger) {
                    mixer.set(base + "/Mute", .bool(!mixer.bool(base + "/Mute")))
                }
            }
            FaderWithMeters(base: base, meterPaths: [base + "/meters/0", base + "/meters/1"])
        }
        .padding(8)
        .frame(width: 104)
        .stripChrome(base, fill: Theme.strip.opacity(0.85))
        .agentTouch(base + "/")
    }
}

/// Strip of the built-in talkback microphone: TALK, level and sends (where talkback goes).
struct TalkbackStrip: View {
    @Environment(MixerState.self) private var mixer
    let index: Int
    private var base: String { "/devices/0/inputs/\(index)" }

    var body: some View {
        VStack(spacing: 8) {
            Text("TALKBACK")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.text)
            TalkButton()
            SectionLabel(text: String(localized: "SENDS"))
            ForEach(mixer.talkbackSends(), id: \.index) { send in
                let path = base + "/sends/\(send.index)"
                VStack(spacing: 1) {
                    Knob(value: mixer.double(path + "/GainTapered") ?? 0, size: 26, resetValue: 0.7818182110786438) { v in
                        mixer.set(path + "/GainTapered", .number(v), continuous: true)
                    }
                    Text("\(send.name) \(formatDB(mixer.double(path + "/Gain")))")
                        .font(.system(size: 8).monospacedDigit())
                        .foregroundStyle(Theme.label)
                        .lineLimit(1)
                }
                .help("Talkback send to \(send.name)")
            }
            ChipToggle(title: "M", isOn: mixer.bool(base + "/Mute"), tint: Theme.danger) {
                mixer.set(base + "/Mute", .bool(!mixer.bool(base + "/Mute")))
            }
            FaderWithMeters(base: base, meterPaths: [])
                .help("Talkback level")
        }
        .padding(8)
        .frame(width: 104)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.strip.opacity(0.85)))
        .agentTouch(base + "/")
    }
}

/// TALK button: short click — latch, hold — only while held.
struct TalkButton: View {
    @Environment(MixerState.self) private var mixer
    /// Hold threshold: longer than this and the button works as "push to talk".
    static let holdThreshold: TimeInterval = 0.4
    @State private var pressStart: Date?
    @State private var wasOnAtPress = false

    var body: some View {
        let on = mixer.talkbackOn
        Text("TALK")
            .font(.system(size: 12, weight: .heavy))
            .foregroundStyle(on ? Color.black : Theme.text)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(RoundedRectangle(cornerRadius: 5).fill(on ? Theme.accent : Theme.well))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(on ? 0 : 0.15)))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard pressStart == nil else { return }
                        pressStart = Date()
                        wasOnAtPress = on
                        if !on { mixer.setTalkback(true) }
                    }
                    .onEnded { _ in
                        let held = Date().timeIntervalSince(pressStart ?? Date())
                        pressStart = nil
                        if wasOnAtPress || held >= Self.holdThreshold { mixer.setTalkback(false) }
                    }
            )
            .help("Click — turn on and keep on, click again — turn off. Hold — talkback while held. The monitors are dimmed (DIM) in the meantime.")
    }
}

/// Monitor section `/devices/0/outputs/4` and the headphone output `outputs/0`.
struct MonitorSection: View {
    @Environment(MixerState.self) private var mixer
    private let base = "/devices/0/outputs/4"

    var body: some View {
        VStack(spacing: 10) {
            Text("MONITOR")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.text)

            HStack(alignment: .bottom, spacing: 3) {
                MeterBar(meterPath: base + "/meters/0")
                MeterBar(meterPath: base + "/meters/1")
            }
            .frame(width: 20)
            .frame(maxHeight: .infinity)

            Knob(value: mixer.double(base + "/CRMonitorLevelTapered") ?? 0, size: 64) { v in
                mixer.set(base + "/CRMonitorLevelTapered", .number(v), continuous: true)
            }
            EditableValue(text: formatDB(mixer.double(base + "/CRMonitorLevel")) + " dB",
                          font: .system(size: 12, weight: .semibold).monospacedDigit()) { db in
                // Keyboard input doesn't raise the monitors abruptly: no higher than the current level + 10 dB.
                let current = mixer.double(base + "/CRMonitorLevel") ?? -96
                let value = min(mixer.clamped(base + "/CRMonitorLevel", db), max(current + 10, -30))
                mixer.set(base + "/CRMonitorLevel", .number(value.rounded(toPlaces: 1)), continuous: true)
            }

            HStack(spacing: 4) {
                ChipToggle(title: "DIM", isOn: mixer.bool(base + "/DimOn"), tint: Theme.solo) {
                    mixer.set(base + "/DimOn", .bool(!mixer.bool(base + "/DimOn")))
                }
                ChipToggle(title: "MUTE", isOn: mixer.bool(base + "/Mute"), tint: Theme.danger) {
                    mixer.set(base + "/Mute", .bool(!mixer.bool(base + "/Mute")))
                }
            }
            ChipToggle(title: "MONO", isOn: mixer.bool(base + "/MixToMono")) {
                mixer.set(base + "/MixToMono", .bool(!mixer.bool(base + "/MixToMono")))
            }
            AltMonitorControl()

            Divider().overlay(Color.white.opacity(0.06))
            SpeakersControl()

            Divider().overlay(Color.white.opacity(0.06))
            SectionLabel(text: "HEADPHONES")
            if let hp = mixer.outputMixes.first {
                let source = mixer.source(of: hp)
                HStack(spacing: 4) {
                    ForEach(OutputMixSource.allCases, id: \.self) { option in
                        ChipToggle(title: option.title, isOn: source == option, tint: option == .cue ? Theme.power : Theme.accent) {
                            mixer.set(hp.outputPath + "/MixInSource", .string(option.rawValue))
                        }
                    }
                }
                .help("Headphones listen to the main mix (MIX) or to their own mix (CUE, tab \(hp.name))")
            }
            ChipToggle(title: "HP MONO", isOn: mixer.bool("/devices/0/outputs/0/MixToMono")) {
                mixer.set("/devices/0/outputs/0/MixToMono", .bool(!mixer.bool("/devices/0/outputs/0/MixToMono")))
            }
            Text("Volume — with the knob on the device")
                .font(.system(size: 9))
                .foregroundStyle(Theme.label)
                .multilineTextAlignment(.center)
        }
        .padding(10)
        .frame(width: 130)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.strip))
        .agentTouch("/devices/0/outputs/")
    }
}

/// The monitor mix on a second device (speakers): off, also, or only there (the Apollo monitors are muted).
struct SpeakersControl: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let host = app.host
        let speakers = host.settings.speakers
        VStack(spacing: 6) {
            SectionLabel(text: String(localized: "SPEAKERS"))
            HStack(spacing: 4) {
                ForEach(SpeakerRoute.allCases, id: \.self) { route in
                    ChipToggle(title: Self.title(route), isOn: speakers.route == route, tint: route == .speakers ? Theme.danger : Theme.power) {
                        HostToolbox.setSpeakers(host: host, mixer: app.mixer, route: route)
                    }
                    .help(Self.help(route))
                }
            }
            if speakers.route.usesSpeakers {
                Menu {
                    Button("System output") { HostToolbox.setSpeakers(host: host, mixer: app.mixer, deviceUID: .some(nil)) }
                    Divider()
                    ForEach(host.fallbackDevices) { device in
                        Button(device.name) { HostToolbox.setSpeakers(host: host, mixer: app.mixer, deviceUID: .some(device.uid)) }
                    }
                } label: {
                    Text(deviceLabel)
                        .font(.system(size: 10))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .menuStyle(.borderlessButton)
                .controlSize(.small)
                .help("The device that plays the monitor mix")

                let range = HostSpeakersConfig.gainRange
                HStack(spacing: 6) {
                    Knob(value: (speakers.gainDB - range.lowerBound) / (range.upperBound - range.lowerBound), size: 24, tint: Theme.power,
                         resetValue: -range.lowerBound / (range.upperBound - range.lowerBound)) { v in
                        let db = range.lowerBound + v * (range.upperBound - range.lowerBound)
                        HostToolbox.setSpeakers(host: host, mixer: app.mixer, gainDB: db.rounded(toPlaces: 1))
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        Text("LEVEL").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.label)
                        Text(formatDB(speakers.gainDB) + " dB")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(Theme.text)
                    }
                    Circle()
                        .fill(host.speakersActive && (host.speakersPeaks.max() ?? 0) > 0.001 ? Color.green : Theme.well)
                        .frame(width: 6, height: 6)
                }
                .help("Speakers level in the mix: 0 dB is the same as in the monitors")
                if let volume = host.speakersVolume {
                    HStack(spacing: 6) {
                        Knob(value: volume, size: 24, tint: Theme.power) { host.setSpeakersVolume($0) }
                        VStack(alignment: .leading, spacing: 0) {
                            Text("VOLUME").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.label)
                            Text("\(Int((volume * 100).rounded()))%")
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(Theme.text)
                        }
                        Spacer().frame(width: 6)
                    }
                    .help("The volume of the device itself. The volume keys on the Mac change the system output, so they don't work here while it is the Apollo.")
                }
                if let problem = host.speakersProblem ?? host.stripsProblem {
                    Text(problem)
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .agentTouch(HostToolbox.speakersTouchPath)
    }

    private var deviceLabel: String {
        let host = app.host
        guard let uid = host.settings.speakers.deviceUID else { return String(localized: "System output") }
        return host.fallbackDevices.first { $0.uid == uid }?.name ?? String(localized: "Disconnected device")
    }

    static func title(_ route: SpeakerRoute) -> String {
        switch route {
        case .monitors: String(localized: "OFF")
        case .both: String(localized: "ALSO")
        case .speakers: String(localized: "ONLY")
        }
    }

    static func help(_ route: SpeakerRoute) -> String {
        switch route {
        case .monitors: String(localized: "The monitor mix plays only on the Apollo monitors")
        case .both: String(localized: "The monitor mix plays on the Apollo monitors and on the speakers")
        case .speakers: String(localized: "The monitor mix plays only on the speakers: the Apollo monitors are muted (MUTE)")
        }
    }
}

extension MixerState {
    /// Value within the `min`…`max` of the Engine property.
    func clamped(_ path: String, _ value: Double) -> Double {
        let info = info(path)
        return min(info?.max ?? .infinity, max(info?.min ?? -.infinity, value))
    }
}

extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (self * scale).rounded() / scale
    }
}

// MARK: - Name, color, strip selection

extension Theme {
    static func color(_ color: StripColor) -> Color {
        switch color {
        case .red: Color(red: 0.90, green: 0.32, blue: 0.30)
        case .orange: Color(red: 0.96, green: 0.58, blue: 0.22)
        case .yellow: Color(red: 0.95, green: 0.83, blue: 0.27)
        case .green: Color(red: 0.40, green: 0.80, blue: 0.40)
        case .teal: Color(red: 0.25, green: 0.78, blue: 0.75)
        case .blue: Color(red: 0.35, green: 0.55, blue: 0.95)
        case .purple: Color(red: 0.65, green: 0.45, blue: 0.92)
        case .pink: Color(red: 0.93, green: 0.45, blue: 0.70)
        }
    }
}

/// Strip header: a colored bar and the name. Click selects the strip, double-click renames,
/// right-click gives name, color, hiding. The name is written to the Engine (Console shows the same),
/// the color is stored locally.
struct StripHeader: View {
    @Environment(AppModel.self) private var app
    let base: String
    let namePath: String
    let fallback: String

    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        let mixer = app.mixer
        let name = mixer.string(namePath) ?? fallback
        let color = mixer.looks.color(of: base)
        let renaming = app.renamingStrip == base
        VStack(spacing: 4) {
            Capsule()
                .fill(color.map(Theme.color) ?? Color.white.opacity(0.08))
                .frame(height: 3)
            if renaming {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, weight: .bold))
                    .multilineTextAlignment(.center)
                    .background(RoundedRectangle(cornerRadius: 3).fill(Theme.well))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Theme.accent.opacity(0.7)))
                    .focused($focused)
                    .onAppear {
                        draft = name
                        focused = true
                    }
                    .onSubmit { commit() }
                    .onExitCommand { app.renamingStrip = nil }
                    .onChange(of: focused) { _, now in if !now, app.renamingStrip == base { commit() } }
            } else {
                Text(name)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        app.selectedStrip = base
                        app.renamingStrip = base
                    }
                    .onTapGesture { app.selectedStrip = base }
                    .help("\(name) — click: select, double-click: rename")
            }
        }
        .contextMenu { StripMenu(base: base, namePath: namePath, fallback: fallback) }
    }

    private func commit() {
        guard app.renamingStrip == base else { return }
        app.renamingStrip = nil
        let current = app.mixer.string(namePath) ?? fallback
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != current else { return }
        rename(trimmed)
    }

    private func rename(_ text: String) {
        StripMenu.rename(app.mixer, base: base, namePath: namePath, fallback: fallback, to: text)
    }
}

/// Strip menu: in the context menu of the header.
struct StripMenu: View {
    @Environment(AppModel.self) private var app
    let base: String
    let namePath: String
    let fallback: String

    /// "/devices/0/inputs/3" → 3: strip presets exist only for inputs.
    static func inputIndex(_ base: String) -> Int? {
        let parts = base.split(separator: "/")
        guard parts.count == 4, parts[2] == "inputs" else { return nil }
        return Int(parts[3])
    }

    var body: some View {
        let mixer = app.mixer
        let current = mixer.looks.color(of: base)
        Button("Rename…") {
            app.selectedStrip = base
            app.renamingStrip = base
        }
        if let factory = Self.factoryName(mixer, namePath: namePath, fallback: fallback), factory != mixer.string(namePath) {
            Button("Restore name “\(factory)”") { Self.rename(mixer, base: base, namePath: namePath, fallback: fallback, to: "") }
        }
        if let index = Self.inputIndex(base) {
            Divider()
            StripPresetMenu(index: index)
            Divider()
        }
        Menu("Color") {
            ForEach(StripColor.allCases, id: \.self) { color in
                Toggle(color.title, isOn: Binding(
                    get: { current == color },
                    set: { mixer.looks.setColor($0 ? color : nil, of: base) }
                ))
            }
            Divider()
            Button("No color") { mixer.looks.setColor(nil, of: base) }
                .disabled(current == nil)
        }
        if mixer.has(base + "/ChannelHidden") {
            Divider()
            let hidden = mixer.bool(base + "/ChannelHidden")
            Button(hidden ? String(localized: "Show strip") : String(localized: "Hide strip")) {
                mixer.set(base + "/ChannelHidden", .bool(!hidden))
                if !hidden, app.selectedStrip == base, !app.showHiddenStrips { app.selectedStrip = nil }
            }
        }
    }

    /// Factory name: `default` from the Engine, or, if absent, a name by number.
    static func factoryName(_ mixer: MixerState, namePath: String, fallback: String) -> String? {
        mixer.info(namePath)?.defaultValue?.stringValue ?? fallback
    }

    @MainActor
    static func rename(_ mixer: MixerState, base: String, namePath: String, fallback: String, to text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.isEmpty ? (factoryName(mixer, namePath: namePath, fallback: fallback) ?? fallback) : trimmed
        mixer.set(namePath, .string(value))
    }
}

/// Strip background: color tint, selected-strip border, translucency of a hidden one. A click on an empty area selects.
struct StripChrome: ViewModifier {
    @Environment(AppModel.self) private var app
    let base: String
    var fill: Color = Theme.strip

    func body(content: Content) -> some View {
        let color = app.mixer.looks.color(of: base).map(Theme.color)
        let selected = app.selectedStrip == base
        content
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(fill)
                    .overlay(RoundedRectangle(cornerRadius: 6).fill((color ?? .clear).opacity(0.07)))
                    .contentShape(Rectangle())
                    .onTapGesture { app.selectedStrip = base }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(selected ? (color ?? Theme.accent).opacity(0.9) : .clear, lineWidth: 1.5)
            )
            .opacity(app.mixer.bool(base + "/ChannelHidden") ? 0.5 : 1)
    }
}

extension View {
    func stripChrome(_ base: String, fill: Color = Theme.strip) -> some View {
        modifier(StripChrome(base: base, fill: fill))
    }
}
