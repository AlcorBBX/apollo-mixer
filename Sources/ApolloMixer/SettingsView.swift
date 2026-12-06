import ApolloMixerKit
import SwiftUI

/// Настройки Engine.
/// Частота и клок только показываются: их смена перезапускает аудио у всех приложений.
struct SettingsView: View {
    var body: some View {
        TabView {
            MixerSettingsView()
                .tabItem { Label("Микшер", systemImage: "slider.vertical.3") }
            HostSettingsView()
                .tabItem { Label("Плагины CPU", systemImage: "cpu") }
            AISettingsView()
                .tabItem { Label("ИИ", systemImage: "sparkles") }
            UpdateSettingsView()
                .tabItem { Label("Обновления", systemImage: "arrow.down.circle") }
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
            Section("Прибор") {
                TextField("Имя устройства", text: $deviceName)
                    .onSubmit {
                        let name = deviceName.trimmingCharacters(in: .whitespaces)
                        if name.isEmpty {
                            deviceName = mixer.string(device + "/DeviceName") ?? ""
                        } else if name != mixer.string(device + "/DeviceName") {
                            mixer.set(device + "/DeviceName", .string(name))
                        }
                    }
                    .help("Return — сохранить в Engine")
                LabeledContent("Sample Rate", value: mixer.double("/SampleRate").map { "\(Int($0)) Hz" } ?? "—")
                LabeledContent("Clock Source", value: mixer.string("/ClockSource") ?? "—")
                LabeledContent("Engine", value: mixer.string("/Version") ?? "—")
            }

            Section("Входы и выходы") {
                if mixer.has(device + "/TOSLink") {
                    let choices = (mixer.info(device + "/TOSLink")?.choiceValues ?? []).compactMap(\.stringValue)
                    Picker("Digital Input", selection: Binding(
                        get: { mixer.string(device + "/TOSLink") ?? "" },
                        set: { if $0 != mixer.string(device + "/TOSLink") { pendingDigital = $0 } }
                    )) {
                        ForEach(choices, id: \.self) { Text($0).tag($0) }
                    }
                    .help("Оптический вход: S/PDIF (2 канала) или ADAT (до 8). Меняет набор входов и каналов драйвера")
                }
                if mixer.has(device + "/outputs/4/Pad") {
                    Toggle("MONITOR — +20 dBu", isOn: padBinding(device + "/outputs/4/Pad"))
                        .help("Опорный уровень мониторного выхода. Выключено — уровень ниже (Pad)")
                }
                if mixer.has(device + "/outputs/6/Pad") {
                    Toggle("LINE 3/4 — +4 dBu", isOn: padBinding(device + "/outputs/6/Pad"))
                        .help("Опорный уровень линейных выходов 3/4: +4 dBu или −10 dBV")
                }
                if mixer.has(device + "/inputs/1/PGADisabledInLineMode") {
                    Toggle("Line Input Gain ANALOG 2 — Bypass", isOn: Binding(
                        get: { mixer.bool(device + "/inputs/1/PGADisabledInLineMode") },
                        set: { mixer.set(device + "/inputs/1/PGADisabledInLineMode", .bool($0)) }
                    ))
                }
            }

            Section("Задержка мониторинга") {
                enumPicker("Input Delay Compensation", path: "/MaxDelayComp")
                ForEach(latencies, id: \.name) { item in
                    LabeledContent(item.name, value: "\(item.samples) smp · \(String(format: "%.2f", item.ms)) ms")
                }
                if latencies.isEmpty {
                    Text("У всех входов задержка 0.")
                        .foregroundStyle(.secondary)
                }
            }

            Section("Метры") {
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
        .alert("Переключить Digital Input на \(pendingDigital ?? "")?", isPresented: Binding(
            get: { pendingDigital != nil },
            set: { if !$0 { pendingDigital = nil } }
        )) {
            Button("Переключить", role: .destructive) {
                if let value = pendingDigital { mixer.set(device + "/TOSLink", .string(value)) }
                pendingDigital = nil
            }
            Button("Отмена", role: .cancel) { pendingDigital = nil }
        } message: {
            Text("Меняется набор цифровых входов и каналов драйвера: DAW увидит аудиоустройство заново.")
        }
    }

    /// `Pad` на выходе — пониженный опорный уровень, поэтому переключатель «+N dBu» — его отрицание.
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

/// I/O Matrix: каналы, которые Apollo отдаёт драйверу (Core Audio). Только просмотр:
/// смена карты перестраивает аудиоустройство для DAW. Читается по запросу, без подписки.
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
            if let preset { LabeledContent("Пресет", value: preset) }
            if let failed {
                Text(failed).foregroundStyle(.secondary)
            }
            if !inputs.isEmpty {
                DisclosureGroup("Входы драйвера · \(inputs.count)") { routeList(inputs) }
                DisclosureGroup("Выходы драйвера · \(outputs.count)") { routeList(outputs) }
            }
        } header: {
            Text("I/O Matrix")
        } footer: {
            Text("Каналы, которые видят DAW и Core Audio. Изменение карты пока делается в UAD Console.")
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
            failed = "Не удалось прочитать карту: \(error)"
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
