import ApolloMixerKit
import SwiftUI
import AppKit

/// Engine settings.
/// Sample rate and clock are only displayed: changing them restarts audio in every app.
struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
            MixerSettingsView()
                .tabItem { Label("Mixer", systemImage: "slider.vertical.3") }
            HostSettingsView()
                .tabItem { Label("CPU Plugins", systemImage: "cpu") }
            AISettingsView()
                .tabItem { Label("AI", systemImage: "sparkles") }
            UpdateSettingsView()
                .tabItem { Label("Updates", systemImage: "arrow.down.circle") }
        }
        .frame(width: 560, height: 560)
    }
}

struct MixerSettingsView: View {
    @Environment(MixerState.self) private var mixer
    @State private var deviceName = ""
    @State private var pendingDigital: String?

    private let device = "/devices/0"

    var body: some View {
        Form {
            Section("Device") {
                TextField("Device name", text: $deviceName)
                    .onSubmit {
                        let name = deviceName.trimmingCharacters(in: .whitespaces)
                        if name.isEmpty {
                            deviceName = mixer.string(device + "/DeviceName") ?? ""
                        } else if name != mixer.string(device + "/DeviceName") {
                            mixer.set(device + "/DeviceName", .string(name))
                        }
                    }
                    .help("Return — save to the Engine")
                LabeledContent("Sample Rate", value: mixer.double("/SampleRate").map { "\(Int($0)) Hz" } ?? "—")
                LabeledContent("Clock Source", value: mixer.string("/ClockSource") ?? "—")
                LabeledContent("Engine", value: mixer.string("/Version") ?? "—")
            }

            Section("Inputs and Outputs") {
                if mixer.has(device + "/TOSLink") {
                    let choices = (mixer.info(device + "/TOSLink")?.choiceValues ?? []).compactMap(\.stringValue)
                    Picker("Digital Input", selection: Binding(
                        get: { mixer.string(device + "/TOSLink") ?? "" },
                        set: { if $0 != mixer.string(device + "/TOSLink") { pendingDigital = $0 } }
                    )) {
                        ForEach(choices, id: \.self) { Text($0).tag($0) }
                    }
                    .help("Optical input: S/PDIF (2 channels) or ADAT (up to 8). Changes the set of driver inputs and channels")
                }
                if mixer.has(device + "/outputs/4/Pad") {
                    Toggle("MONITOR — +20 dBu", isOn: padBinding(device + "/outputs/4/Pad"))
                        .help("Reference level of the monitor output. Off — the level is lower (Pad)")
                }
                if mixer.has(device + "/outputs/6/Pad") {
                    Toggle("LINE 3/4 — +4 dBu", isOn: padBinding(device + "/outputs/6/Pad"))
                        .help("Reference level of line outputs 3/4: +4 dBu or −10 dBV")
                }
                if mixer.has(device + "/inputs/1/PGADisabledInLineMode") {
                    Toggle("Line Input Gain ANALOG 2 — Bypass", isOn: Binding(
                        get: { mixer.bool(device + "/inputs/1/PGADisabledInLineMode") },
                        set: { mixer.set(device + "/inputs/1/PGADisabledInLineMode", .bool($0)) }
                    ))
                }
            }

            Section("Monitoring latency") {
                enumPicker("Input Delay Compensation", path: "/MaxDelayComp")
                ForEach(latencies, id: \.name) { item in
                    LabeledContent(item.name, value: "\(item.samples) smp · \(String(format: "%.2f", item.ms)) ms")
                }
                if latencies.isEmpty {
                    Text("All inputs have 0 latency.")
                        .foregroundStyle(.secondary)
                }
            }

            Section("Meters") {
                Toggle("Post-fader metering", isOn: Binding(
                    get: { mixer.bool("/PostFaderMetering") },
                    set: { mixer.set("/PostFaderMetering", .bool($0)) }
                ))
                enumPicker("Clip Hold", path: "/ClipHold")
                enumPicker("Peak Hold", path: "/PeakHold")
            }

            IOMatrixSection()
        }
        .formStyle(.grouped)
        .onAppear { deviceName = mixer.string(device + "/DeviceName") ?? "" }
        .onChange(of: mixer.string(device + "/DeviceName")) { _, name in deviceName = name ?? "" }
        .alert("Switch Digital Input to \(pendingDigital ?? "")?", isPresented: Binding(
            get: { pendingDigital != nil },
            set: { if !$0 { pendingDigital = nil } }
        )) {
            Button("Switch", role: .destructive) {
                if let value = pendingDigital { mixer.set(device + "/TOSLink", .string(value)) }
                pendingDigital = nil
            }
            Button("Cancel", role: .cancel) { pendingDigital = nil }
        } message: {
            Text("The set of digital inputs and driver channels changes: the DAW will see the audio device anew.")
        }
    }

    /// `Pad` on the output is a lowered reference level, so the "+N dBu" switch is its negation.
    private func padBinding(_ path: String) -> Binding<Bool> {
        Binding(get: { !mixer.bool(path) }, set: { mixer.set(path, .bool(!$0)) })
    }

    private func enumPicker(_ title: String, path: String) -> some View {
        let choices = (mixer.info(path)?.choiceValues ?? []).compactMap(\.stringValue)
        return Picker(title, selection: Binding(
            get: { mixer.string(path) ?? "" },
            set: { mixer.set(path, .string($0)) }
        )) {
            ForEach(choices, id: \.self) { Text($0).tag($0) }
        }
    }

    private var latencies: [(name: String, samples: Int, ms: Double)] {
        let rate = mixer.double("/SampleRate") ?? 48000
        return mixer.childIndices(of: "/devices/0/inputs").compactMap { index in
            let base = "/devices/0/inputs/\(index)"
            guard mixer.bool(base + "/Active"), let samples = mixer.double(base + "/Latency"), samples > 0 else { return nil }
            return (mixer.string(base + "/Name") ?? "IN \(index + 1)", Int(samples), samples / rate * 1000)
        }
    }
}

/// I/O Matrix: the channels Apollo hands to the driver (Core Audio). View only:
/// changing the map rebuilds the audio device for the DAW. Read on demand, without a subscription.
struct IOMatrixSection: View {
    @Environment(MixerState.self) private var mixer
    @State private var inputs: [Route] = []
    @State private var outputs: [Route] = []
    @State private var preset: String?
    @State private var failed: String?

    struct Route: Identifiable {
        let id: Int
        let name: String
        let type: String
        let active: Bool
    }

    var body: some View {
        Section {
            if let preset { LabeledContent("Preset", value: preset) }
            if let failed {
                Text(failed).foregroundStyle(.secondary)
            }
            if !inputs.isEmpty {
                DisclosureGroup("Driver inputs · \(inputs.count)") { routeList(inputs) }
                DisclosureGroup("Driver outputs · \(outputs.count)") { routeList(outputs) }
            }
        } header: {
            Text("I/O Matrix")
        } footer: {
            Text("Channels seen by the DAW and Core Audio. Changing the map is still done in UAD Console.")
                .foregroundStyle(.secondary)
        }
        .task(id: mixer.string("/devices/0/TOSLink")) { await load() }
    }

    private func routeList(_ routes: [Route]) -> some View {
        ForEach(routes) { route in
            LabeledContent {
                Text(route.type).foregroundStyle(.secondary)
            } label: {
                Text("\(route.id + 1). \(route.name)").opacity(route.active ? 1 : 0.45)
            }
        }
    }

    private func load() async {
        guard mixer.connection == .connected else { return }
        do {
            inputs = try await routes("/inputroutes")
            outputs = try await routes("/outputroutes")
            let root = try await mixer.session.get("/IOMapPreset")
            if case .object(let fields)? = root.data { preset = fields["value"]?.stringValue }
            failed = nil
        } catch {
            failed = String(localized: "Could not read the map: \(String(describing: error))")
        }
    }

    private func routes(_ node: String) async throws -> [Route] {
        let message = try await mixer.session.get(node, query: ["recursive": "1"])
        guard let data = message.data else { return [] }
        let flat = PropertyTree.flatten(data, at: node)
        let indices = Set(flat.keys.compactMap { key -> Int? in
            let rest = key.dropFirst(node.count + 1)
            return rest.firstIndex(of: "/").flatMap { Int(rest[..<$0]) }
        }).sorted()
        return indices.map { index in
            let base = "\(node)/\(index)"
            return Route(
                id: index,
                name: flat[base + "/Name"]?.value.stringValue ?? "—",
                type: flat[base + "/IOType"]?.value.stringValue ?? "",
                active: flat[base + "/Active"]?.value.boolValue ?? true
            )
        }
    }
}


/// Interface language: follows the system or is forced to English/Russian.
/// The choice is stored as the app's own `AppleLanguages` override, so it takes effect on the next launch.
struct GeneralSettingsView: View {
    private enum Language: String, CaseIterable, Identifiable {
        case system, en, ru
        var id: String { rawValue }
        var title: String {
            switch self {
            case .system: String(localized: "System")
            case .en: "English"
            case .ru: "Русский"
            }
        }
    }

    @State private var selection: Language = Self.current
    @State private var applied: Language = Self.current

    private static var current: Language {
        let forced = (UserDefaults.standard.array(forKey: "AppleLanguages") as? [String])?.first
        guard let code = forced, UserDefaults.standard.bool(forKey: "ApolloLanguageForced") else { return .system }
        return Language(rawValue: String(code.prefix(2))) ?? .system
    }

    var body: some View {
        Form {
            Section("Language") {
                Picker("Interface language", selection: $selection) {
                    ForEach(Language.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: selection) { _, new in store(new) }
                if selection != applied {
                    HStack {
                        Text("Restart the app to apply the language.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Restart") { relaunch() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func store(_ language: Language) {
        let defaults = UserDefaults.standard
        if language == .system {
            defaults.removeObject(forKey: "AppleLanguages")
            defaults.set(false, forKey: "ApolloLanguageForced")
        } else {
            defaults.set([language.rawValue], forKey: "AppleLanguages")
            defaults.set(true, forKey: "ApolloLanguageForced")
        }
    }

    private func relaunch() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$0\"", path]
        try? task.run()
        NSApplication.shared.terminate(nil)
    }
}
