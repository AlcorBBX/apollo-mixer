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

    var body: some View {
        Form {
            Section("Прибор") {
                LabeledContent("Устройство", value: mixer.string("/devices/0/DeviceName") ?? "—")
                LabeledContent("Sample Rate", value: mixer.double("/SampleRate").map { "\(Int($0)) Hz" } ?? "—")
                LabeledContent("Clock Source", value: mixer.string("/ClockSource") ?? "—")
                LabeledContent("Engine", value: mixer.string("/Version") ?? "—")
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

            Section("Входы") {
                Toggle("Line Input Gain ANALOG 2 — Bypass", isOn: Binding(
                    get: { mixer.bool("/devices/0/inputs/1/PGADisabledInLineMode") },
                    set: { mixer.set("/devices/0/inputs/1/PGADisabledInLineMode", .bool($0)) }
                ))
            }
        }
        .formStyle(.grouped)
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
