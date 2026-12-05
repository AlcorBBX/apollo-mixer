import AppKit
import ApolloMixerKit
import SwiftUI

/// Окно плагина в слоте: питание, все параметры, замена и удаление.
/// Родной интерфейс UAD рисует только Console, здесь — параметры как их отдаёт Engine.
struct PluginEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let effectPath: String
    @State private var filter = ""
    @State private var picking = false
    @State private var confirmRemove = false

    private var mixer: MixerState { app.mixer }
    private var engineName: String { mixer.string(effectPath + "/EffectName") ?? "" }
    private var displayName: String { engineName.hasPrefix("UAD ") ? String(engineName.dropFirst(4)) : engineName }
    private var isUnison: Bool { effectPath.contains("/preamps/") }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if mixer.connection != .connected {
                placeholder("Нет связи с Engine", system: "bolt.horizontal.circle")
            } else if engineName.isEmpty {
                VStack(spacing: 12) {
                    placeholder("Слот пуст", system: "square.dashed")
                    Button("Поставить плагин…") { picking = true }
                        .popover(isPresented: $picking) { picker }
                }
                .frame(maxHeight: .infinity)
            } else {
                parameters
            }
        }
        .frame(minWidth: 420, idealWidth: 640, minHeight: 300, idealHeight: 520)
        .background(Theme.panel)
        .preferredColorScheme(.dark)
        .navigationTitle(engineName.isEmpty ? "Плагин" : "\(displayName) — \(location)")
        .alert("Убрать \(displayName) из слота?", isPresented: $confirmRemove) {
            Button("Убрать", role: .destructive) { app.setPlugin(nil, at: effectPath) }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Настройки плагина в слоте будут потеряны.")
        }
    }

    /// «ANALOG 1 · слот 2» или «ANALOG 1 · Unison».
    private var location: String {
        let parts = effectPath.split(separator: "/")
        guard let inputIndex = parts.firstIndex(of: "inputs").flatMap({ Int(parts[$0 + 1]) }) else { return effectPath }
        let channel = mixer.inputName(inputIndex)
        if isUnison { return "\(channel) · Unison" }
        let slot = parts.last.flatMap { Int($0) }.map { "слот \($0 + 1)" } ?? ""
        return "\(channel) · \(slot)"
    }

    // MARK: - Шапка

    private var header: some View {
        let power = mixer.bool(effectPath + "/Power")
        let latency = Int(mixer.double(effectPath + "/Latency") ?? 0)
        let status = mixer.string(effectPath + "/Status") ?? ""
        return HStack(spacing: 12) {
            if !engineName.isEmpty {
                Button {
                    mixer.set(effectPath + "/Power", .bool(!power))
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(power ? Color.black : Theme.label)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(power ? Theme.power : Theme.well))
                }
                .buttonStyle(.plain)
                .help(power ? "Выключить плагин" : "Включить плагин")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(engineName.isEmpty ? "Пустой слот" : displayName)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(power || engineName.isEmpty ? Theme.text : Theme.label)
                HStack(spacing: 8) {
                    Text(location)
                    if latency > 0 { Text("· \(latency) smp") }
                    if !status.isEmpty { Text("· \(status)").foregroundStyle(.orange) }
                }
                .font(.system(size: 11))
                .foregroundStyle(Theme.label)
            }
            Spacer()
            if !engineName.isEmpty {
                if mixer.pluginParameters(effectPath).count > 12 {
                    TextField("Параметр", text: $filter)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                }
                Button("Заменить…") { picking = true }
                    .popover(isPresented: $picking) { picker }
                Button {
                    confirmRemove = true
                } label: {
                    Image(systemName: "trash")
                }
                .help("Убрать плагин из слота")
            }
        }
        .controlSize(.small)
        .padding(12)
        .background(Color(white: 0.12))
        .agentTouch(effectPath + "/Power")
    }

    private var picker: some View {
        PluginPicker(unison: isUnison) { entry in
            picking = false
            app.setPlugin(entry, at: effectPath)
        }
    }

    // MARK: - Параметры

    private var parameters: some View {
        let all = mixer.pluginParameters(effectPath)
        let byIndex = Dictionary(uniqueKeysWithValues: all.map { ($0.index, $0) })
        let words = filter.lowercased().split(separator: " ").map(String.init)
        let visible = words.isEmpty ? all : all.filter { p in words.allSatisfy { p.name.lowercased().contains($0) } }
        let groups = ParameterGrouping.group(visible.map { ($0.index, $0.name) })
        return ScrollView {
            if all.isEmpty {
                placeholder("Параметры ещё не пришли от Engine", system: "hourglass")
                    .padding(.top, 40)
            }
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        if !group.title.isEmpty {
                            SectionLabel(text: group.title.uppercased())
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96, maximum: 140), spacing: 8)], alignment: .leading, spacing: 8) {
                            ForEach(group.items, id: \.index) { item in
                                if let parameter = byIndex[item.index] {
                                    ParameterCell(parameter: parameter, label: item.label)
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    private func placeholder(_ text: String, system: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: system).font(.largeTitle).foregroundStyle(Theme.label)
            Text(text).foregroundStyle(Theme.label)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Одна ручка или переключатель параметра.
struct ParameterCell: View {
    @Environment(AppModel.self) private var app
    let parameter: PluginParameter
    let label: String

    var body: some View {
        let mixer = app.mixer
        VStack(spacing: 5) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.label)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(height: 26, alignment: .bottom)
                .help(parameter.name)
            control(mixer)
                .frame(height: 44)
            Text(parameter.text.trimmingCharacters(in: .whitespaces))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.strip))
        .agentTouch(parameter.path + "/")
    }

    @ViewBuilder
    private func control(_ mixer: MixerState) -> some View {
        let choices = parameter.choices
        if choices.count == 2 {
            // Вкл/выкл и подобные: одна кнопка-переключатель.
            let on = parameter.choiceIndex == 1
            ChipToggle(title: choices[parameter.choiceIndex ?? 0].trimmingCharacters(in: .whitespaces), isOn: on, tint: Theme.power) {
                mixer.setPluginParameter(parameter.path, normalized: on ? 0 : 1)
            }
            .frame(width: 80)
        } else if !choices.isEmpty {
            Menu {
                ForEach(Array(choices.enumerated()), id: \.offset) { item in
                    Button {
                        mixer.setPluginParameter(parameter.path, normalized: PluginParameter.normalized(choice: item.offset, count: choices.count))
                    } label: {
                        if item.offset == parameter.choiceIndex {
                            Label(item.element, systemImage: "checkmark")
                        } else {
                            Text(item.element)
                        }
                    }
                }
            } label: {
                Text(choices[parameter.choiceIndex ?? 0].trimmingCharacters(in: .whitespaces))
                    .font(.system(size: 10))
            }
            .menuStyle(.borderlessButton)
            .frame(maxWidth: 120)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 4).fill(Theme.well))
        } else {
            Knob(
                value: parameter.normalized,
                size: 40,
                onBegin: { mixer.beginParameterTouch(parameter.path) },
                onEnd: { mixer.endParameterTouch(parameter.path) }
            ) { value in
                mixer.setParameterValue(parameter.path, normalized: value)
            }
            .help("Тяните вверх/вниз, ⌥ — точнее")
        }
    }
}
