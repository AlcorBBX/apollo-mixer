import ApolloMixerKit
import SwiftUI

/// Полоса входа `/devices/0/inputs/N`.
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
            Text(stereo ? (mixer.string(base + "/StereoName") ?? "") : (mixer.string(base + "/Name") ?? "IN \(index + 1)"))
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.text)
                .lineLimit(1)

            if mixer.has(preamp + "/Gain") {
                preampSection
            } else {
                Spacer().frame(height: 4)
            }

            InsertList(base: base)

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

            FaderWithMeters(base: base, meterPaths: meterPaths)

            latencyLabel
        }
        .padding(8)
        .frame(width: 104)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.strip))
        .agentTouch(base + "/")
        .alert("Включить фантомное питание 48V?", isPresented: $confirmPhantom) {
            Button("Включить", role: .destructive) { mixer.set(preamp + "/48V", .bool(true)) }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Ленточные и некоторые динамические микрофоны можно повредить. Перед включением уберите громкость мониторов.")
        }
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
                .help(unison.isEmpty ? "Слот Unison пуст — клик, чтобы выбрать преамп" : "\(unison) — клик, чтобы открыть")
                .contextMenu {
                    if !unison.isEmpty {
                        Button("Открыть") { openWindow(id: "plugin", value: preamp + "/effects/0") }
                        Button("Заменить…") { pickingUnison = true }
                        Button("Убрать Unison", role: .destructive) { app.setPlugin(nil, at: preamp + "/effects/0") }
                    }
                }
                .popover(isPresented: $pickingUnison, arrowEdge: .trailing) {
                    PluginPicker(unison: true) { entry in
                        pickingUnison = false
                        app.setPlugin(entry, at: preamp + "/effects/0")
                    }
                }

            Knob(value: mixer.double(preamp + "/GainTapered") ?? 0) { v in
                mixer.set(preamp + "/GainTapered", .number(v), continuous: true)
            }
            Text(gainText)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.text)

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
                        .help("Hi-Z включается сам, когда в передний разъём вставлен штекер")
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
            .help("Задержка канала в сэмплах: инсерты плюс Input Delay Compensation")
    }
}

/// Слоты инсертов 0…3. Точка — питание, имя — выбор плагина, правый клик — меню.
struct InsertList: View {
    let base: String
    var slots = 4

    var body: some View {
        VStack(spacing: 3) {
            SectionLabel(text: "INSERTS")
            ForEach(0..<slots, id: \.self) { slot in
                InsertSlotRow(path: "\(base)/effects/\(slot)")
            }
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
                .help(name.isEmpty ? "" : (power ? "Выключить" : "Включить"))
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
        .help(name.isEmpty ? "Пустой слот — клик, чтобы поставить плагин" : "\(name) — клик, чтобы открыть")
        .contextMenu {
            if !name.isEmpty {
                Button("Открыть \(name)") { openWindow(id: "plugin", value: path) }
                Button(power ? "Выключить" : "Включить") { mixer.set(path + "/Power", .bool(!power)) }
                Button("Заменить…") { picking = true }
                Button("Убрать", role: .destructive) { app.setPlugin(nil, at: path) }
            } else {
                Button("Поставить плагин…") { picking = true }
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

/// Фейдер `FaderLevelTapered` с подписью `FaderLevel` в dB и метрами.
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
                HStack(spacing: 2) {
                    ForEach(meterPaths, id: \.self) { MeterBar(meterPath: $0) }
                }
            }
            .frame(minHeight: 160, maxHeight: .infinity)
            Text(formatDB(mixer.double(base + "/\(levelName)")))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.text)
        }
    }
}

/// Возврат AUX `/devices/0/auxs/N`.
struct AuxStrip: View {
    @Environment(MixerState.self) private var mixer
    let index: Int
    private var base: String { "/devices/0/auxs/\(index)" }

    var body: some View {
        VStack(spacing: 8) {
            Text(mixer.string(base + "/Name") ?? "AUX \(index + 1)")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.text)
            InsertList(base: base)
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
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.strip.opacity(0.85)))
        .agentTouch(base + "/")
    }
}

/// Мониторная секция `/devices/0/outputs/4` и выход наушников `outputs/0`.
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
            Text(formatDB(mixer.double(base + "/CRMonitorLevel")) + " dB")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(Theme.text)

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

            Divider().overlay(Color.white.opacity(0.06))
            SectionLabel(text: "HEADPHONES")
            ChipToggle(title: "HP MONO", isOn: mixer.bool("/devices/0/outputs/0/MixToMono")) {
                mixer.set("/devices/0/outputs/0/MixToMono", .bool(!mixer.bool("/devices/0/outputs/0/MixToMono")))
            }
            Text("Громкость — ручкой на приборе")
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

extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (self * scale).rounded() / scale
    }
}
