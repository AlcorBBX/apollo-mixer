import ApolloMixerKit
import SwiftUI

/// Вкладки над микшером, как в Console: основной микс и миксы выходов (HP, LINE 3/4).
/// `selection` — `nil` для основного микса или `OutputMix.id` (`cue1`…).
struct MixTabBar: View {
    @Environment(MixerState.self) private var mixer
    @Binding var selection: String?

    var body: some View {
        HStack(spacing: 4) {
            tab(title: "МИКС", subtitle: nil, isSelected: selection == nil) { selection = nil }
            ForEach(mixer.outputMixes) { mix in
                let source = mixer.source(of: mix)
                tab(title: mix.name, subtitle: source.title, isSelected: selection == mix.id) { selection = mix.id }
                    .help(source == .cue
                          ? "\(mix.name) слушает свой микс (CUE)"
                          : "\(mix.name) сейчас слушает основной микс (MIX)")
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
    }

    private func tab(title: String, subtitle: String?, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 11, weight: .bold))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 8, weight: .bold))
                        .padding(.horizontal, 3)
                        .background(RoundedRectangle(cornerRadius: 2).fill(subtitle == "CUE" ? Theme.power.opacity(0.35) : Color.white.opacity(0.08)))
                }
            }
            .foregroundStyle(isSelected ? Color.black : Theme.text)
            .padding(.horizontal, 10)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 4).fill(isSelected ? Theme.accent : Theme.strip))
        }
        .buttonStyle(.plain)
    }
}

/// Микс одного выхода: посылы всех полос и AUX-возвратов как фейдеры с pan и mute.
struct OutputMixBody: View {
    @Environment(MixerState.self) private var mixer
    let mix: OutputMix

    var body: some View {
        VStack(spacing: 0) {
            if mixer.source(of: mix) == .mix {
                SourceHint(mix: mix)
            }
            HStack(alignment: .top, spacing: 8) {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 6) {
                        let sources = mixer.mixSources(for: mix)
                        ForEach(sources, id: \.send) { item in
                            if item.node.contains("/auxs/"), item.send == sources.first(where: { $0.node.contains("/auxs/") })?.send {
                                Rectangle().fill(Color.black.opacity(0.4)).frame(width: 2)
                            }
                            CueSendStrip(node: item.node, name: item.name, send: item.send)
                        }
                    }
                    .padding(8)
                    .frame(maxHeight: .infinity)
                }
                OutputMixMaster(mix: mix)
                    .padding(.vertical, 8)
            }
        }
    }
}

/// Плашка «выход слушает основной микс»: правки посылов не слышны, пока источник MIX.
private struct SourceHint: View {
    @Environment(MixerState.self) private var mixer
    let mix: OutputMix

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
            Text("\(mix.name) сейчас слушает основной микс (MIX). Правки здесь будут слышны после переключения на CUE.")
                .font(.system(size: 11))
            Spacer()
            Button("Слушать CUE") { mixer.set(mix.outputPath + "/MixInSource", .string(OutputMixSource.cue.rawValue)) }
                .controlSize(.small)
        }
        .foregroundStyle(Theme.text)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.power.opacity(0.15))
    }
}

/// Посыл одной полосы в микс выхода.
struct CueSendStrip: View {
    @Environment(MixerState.self) private var mixer
    let node: String
    let name: String
    let send: String

    var body: some View {
        let muted = mixer.bool(send + "/Bypass")
        VStack(spacing: 8) {
            Text(name)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.text)
                .lineLimit(1)

            if mixer.sendHasPan(send) {
                Knob(value: ((mixer.double(send + "/Pan") ?? 0) + 1) / 2, size: 30, tint: Theme.power, bipolar: true, resetValue: 0.5) { v in
                    mixer.set(send + "/Pan", .number((v * 2 - 1).rounded(toPlaces: 2)), continuous: true)
                }
                .help("Pan в этом миксе")
            } else {
                Text("стерео")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.label)
                    .frame(height: 30)
            }

            ChipToggle(title: "M", isOn: muted, tint: Theme.danger) {
                mixer.set(send + "/Bypass", .bool(!muted), continuous: true)
            }
            .help("Mute посыла: только в этом миксе")

            VStack(spacing: 4) {
                HStack(alignment: .bottom, spacing: 6) {
                    VerticalFader(value: mixer.double(send + "/GainTapered") ?? 0, resetValue: 0.7818182110786438) { v in
                        mixer.set(send + "/GainTapered", .number(v), continuous: true)
                    }
                    .frame(width: 34)
                    .opacity(muted ? 0.45 : 1)
                    HStack(spacing: 2) {
                        ForEach(meterPaths, id: \.self) { MeterBar(meterPath: $0) }
                    }
                }
                .frame(minHeight: 160, maxHeight: .infinity)
                Text(formatDB(mixer.double(send + "/Gain")))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(muted ? Theme.label : Theme.text)
            }
        }
        .padding(8)
        .frame(width: 86)
        .background(RoundedRectangle(cornerRadius: 6).fill(node.contains("/auxs/") ? Theme.strip.opacity(0.85) : Theme.strip))
        .agentTouch(send + "/")
    }

    private var meterPaths: [String] {
        if node.contains("/auxs/") || mixer.bool(node + "/Stereo") { return [node + "/meters/0", node + "/meters/1"] }
        return [node + "/meters/0"]
    }
}

/// Мастер микса выхода: источник MIX/CUE, моно, PRE/POST, метры выхода, копия основного микса.
struct OutputMixMaster: View {
    @Environment(MixerState.self) private var mixer
    let mix: OutputMix
    @State private var confirmCopy = false

    var body: some View {
        let source = mixer.source(of: mix)
        let post = mixer.bool(mix.postFaderPath)
        VStack(spacing: 10) {
            Text(mix.name)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Theme.text)

            HStack(alignment: .bottom, spacing: 3) {
                MeterBar(meterPath: mix.outputPath + "/meters/0")
                MeterBar(meterPath: mix.outputPath + "/meters/1")
            }
            .frame(width: 20)
            .frame(maxHeight: .infinity)

            SectionLabel(text: "ИСТОЧНИК")
            HStack(spacing: 4) {
                ForEach(OutputMixSource.allCases, id: \.self) { option in
                    ChipToggle(title: option.title, isOn: source == option, tint: option == .cue ? Theme.power : Theme.accent) {
                        mixer.set(mix.outputPath + "/MixInSource", .string(option.rawValue))
                    }
                }
            }
            .help("MIX — выход слушает основной микс, CUE — этот микс")

            ChipToggle(title: "MONO", isOn: mixer.bool(mix.outputPath + "/MixToMono")) {
                mixer.set(mix.outputPath + "/MixToMono", .bool(!mixer.bool(mix.outputPath + "/MixToMono")))
            }
            ChipToggle(title: post ? "POST" : "PRE", isOn: post, tint: Theme.power) {
                mixer.set(mix.postFaderPath, .bool(!post))
            }
            .help("Посылы в \(mix.name) до или после фейдера полосы")

            Button("Копировать основной микс") { confirmCopy = true }
                .controlSize(.small)
                .help("Уровни, pan и mute основного микса станут посылами этого микса")
        }
        .padding(10)
        .frame(width: 130)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.strip))
        .agentTouch(mix.outputPath + "/")
        .alert("Скопировать основной микс в \(mix.name)?", isPresented: $confirmCopy) {
            Button("Копировать") {
                for (path, value) in mixer.copyMainMixWrites(to: mix) {
                    mixer.set(path, value, continuous: !path.hasSuffix("/Bypass"))
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text(source == .cue
                 ? "Текущие посылы будут заменены, и это сразу будет слышно на выходе \(mix.name)."
                 : "Текущие посылы будут заменены.")
        }
    }
}

/// Переключатель MAIN/ALT в мониторной секции. На Twin X ALT один — выход LINE 3/4.
struct AltMonitorControl: View {
    @Environment(MixerState.self) private var mixer
    @State private var confirmAssign = false

    var body: some View {
        let alt = mixer.altMonitors
        if alt.isAvailable {
            VStack(spacing: 6) {
                if alt.enabled.isEmpty {
                    Button("Назначить ALT…") { confirmAssign = true }
                        .controlSize(.small)
                        .help("Сделать \(altName(alt)) вторыми мониторами (ALT)")
                } else {
                    HStack(spacing: 4) {
                        ForEach(0..<alt.choices, id: \.self) { choice in
                            ChipToggle(title: AltMonitors.label(choice), isOn: alt.selection == choice, tint: Theme.power) {
                                mixer.set("/devices/0/AltMonSelection", .number(Double(choice)))
                            }
                        }
                    }
                    .help("Какие мониторы звучат")
                    if let output = alt.enabled.first {
                        let trim = "/devices/0/outputs/\(output)/AltMonTrim"
                        HStack(spacing: 6) {
                            Knob(value: ((mixer.double(trim) ?? 0) + 30) / 60, size: 24, tint: Theme.power, bipolar: true, resetValue: 0.5) { v in
                                mixer.set(trim, .number((v * 60 - 30).rounded(toPlaces: 1)), continuous: true)
                            }
                            VStack(alignment: .leading, spacing: 0) {
                                Text("ALT TRIM").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.label)
                                Text(formatDB(mixer.double(trim)) + " dB")
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(Theme.text)
                            }
                        }
                        .help("Подстройка уровня ALT-мониторов")
                    }
                }
            }
            .contextMenu {
                if !alt.enabled.isEmpty {
                    Button("Вернуть \(altName(alt)) обычным выходом") { unassign(alt) }
                }
            }
            .alert("Сделать \(altName(alt)) ALT-мониторами?", isPresented: $confirmAssign) {
                Button("Назначить") {
                    if let output = alt.outputs.first { mixer.set("/devices/0/outputs/\(output)/AltMonEnabled", .bool(true)) }
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Выход \(altName(alt)) будет звучать как вторые мониторы с общей громкостью MONITOR. Его отдельный микс (cue) на это время выключится. Вернуть можно правым кликом по переключателю.")
            }
        }
    }

    private func altName(_ alt: AltMonitors) -> String {
        alt.outputs.first.flatMap { mixer.string("/devices/0/outputs/\($0)/Name") } ?? "ALT"
    }

    private func unassign(_ alt: AltMonitors) {
        if alt.selection != 0 { mixer.set("/devices/0/AltMonSelection", .number(0)) }
        for output in alt.enabled { mixer.set("/devices/0/outputs/\(output)/AltMonEnabled", .bool(false)) }
    }
}
