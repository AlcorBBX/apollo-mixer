import ApolloMixerKit
import SwiftUI

extension Theme {
    static let cpu = Color(red: 0.36, green: 0.86, blue: 0.62)
}

/// Полоса цепочки сторонних плагинов: вход Apollo → AU-плагины на процессоре → VIRTUAL.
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
                    .help("Плагины работают на процессоре Mac, не на DSP Apollo")

                VStack(spacing: 2) {
                    routeLine("ВХОД", app.host.channelLabel(chain.inputs, output: false))
                    routeLine("ВЫХОД", app.host.channelLabel(chain.outputs, output: true))
                }

                if HostToolbox.outputActive(chain.outputs, host: host, mixer: app.mixer) == false {
                    inactiveOutputWarning(chain)
                }

                ChipToggle(title: chain.enabled ? "ВКЛ" : "ВЫКЛ", isOn: chain.enabled, tint: Theme.cpu) {
                    host.updateChain(chainID) { $0.enabled.toggle() }
                }

                if let source = sourceStrip(chain) {
                    ChipToggle(title: "ГЛУШИТЬ ВХОД", isOn: app.mixer.bool("/devices/0/inputs/\(source)/Mute"), tint: Theme.danger) {
                        app.mixer.set("/devices/0/inputs/\(source)/Mute", .bool(!app.mixer.bool("/devices/0/inputs/\(source)/Mute")), continuous: true)
                    }
                    .help("Выключает сухой \(app.mixer.inputName(source)) в мониторе, чтобы слышать только обработанный звук. В драйвер сигнал идёт как прежде.")
                }

                VStack(spacing: 3) {
                    SectionLabel(text: "ПЛАГИНЫ")
                    ForEach(chain.plugins) { slot in
                        HostPluginRow(slot: slot)
                    }
                    Button {
                        picking = true
                    } label: {
                        Text("+ плагин")
                            .font(.system(size: 9))
                            .frame(maxWidth: .infinity, minHeight: 16)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Theme.well))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.label)
                    .popover(isPresented: $picking, arrowEdge: .trailing) {
                        AUPluginPicker { entry in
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
                .help("Слева — вход цепочки, справа — выход")

                if let latency = host.latencyMS(chainID), host.isRunning {
                    Text(String(format: "%.1f ms", latency))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(Theme.label)
                        .help("Задержка вход → выход: драйвер, буферы и плагины")
                }
                Button("Удалить") { confirmRemove = true }
                    .buttonStyle(.plain)
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.label)
            }
            .padding(8)
            .frame(width: 118)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.strip))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.cpu.opacity(chain.enabled && host.isRunning ? 0.5 : 0.1)))
            .agentTouch(HostToolbox.touchPath(chain.id))
            .alert("Удалить цепочку «\(chain.name)»?", isPresented: $confirmRemove) {
                Button("Удалить", role: .destructive) { host.removeChain(chainID) }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Плагины и их настройки в этой цепочке будут потеряны.")
            }
        }
    }

    /// Полоса микшера с тем же входом: ANALOG 1/2 — входы 0/1 и в драйвере, и в Engine.
    private func sourceStrip(_ chain: HostChainConfig) -> Int? {
        guard let first = chain.inputs.first, first < 2, app.mixer.has("/devices/0/inputs/\(first)/Mute") else { return nil }
        return first
    }


    /// Выход цепочки — выключенная в Apollo полоса VIRTUAL: звук после плагинов не слышен.
    @ViewBuilder
    private func inactiveOutputWarning(_ chain: HostChainConfig) -> some View {
        let pairs = HostToolbox.activeFreeVirtualPairs(host: app.host, mixer: app.mixer, excluding: chain.id)
        VStack(spacing: 4) {
            Text("ВЫХОД ВЫКЛЮЧЕН")
                .font(.system(size: 8, weight: .heavy))
                .foregroundStyle(Theme.danger)
            if let pair = pairs.first {
                Button("→ \(app.host.channelLabel([pair, pair + 1], output: true))") {
                    HostToolbox.moveChain(host: app.host, mixer: app.mixer, id: chain.id, outputs: [pair, pair + 1])
                }
                .font(.system(size: 9, weight: .semibold))
                .help("Перенести цепочку на включённую пару VIRTUAL")
            } else {
                Text("включи VIRTUAL в Console")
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

/// Плагин в цепочке: точка — байпас, имя — открыть окно, меню — порядок и удаление.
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
                .help(slot.bypass ? "Включить" : "Байпас")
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
        .help(error ?? "\(slot.name) · \(slot.vendor) — клик, чтобы открыть")
        .contextMenu {
            Button("Открыть окно") { HostPluginWindows.shared.open(slot.id, host: host) }
            Button(slot.bypass ? "Включить" : "Байпас") { host.setBypass(slot.id, !slot.bypass) }
            Button("Выше") { host.movePlugin(slot.id, by: -1) }
            Button("Ниже") { host.movePlugin(slot.id, by: 1) }
            Divider()
            Button("Убрать", role: .destructive) {
                HostPluginWindows.shared.close(slot.id)
                host.removePlugin(slot.id)
            }
        }
    }
}

/// Выбор AU-эффекта. VST3/VST/CLAP-версии тех же плагинов не нужны: почти у всех есть AU.
struct AUPluginPicker: View {
    @Environment(AppModel.self) private var app
    let onPick: (PluginEntry) -> Void
    @State private var query = ""
    @State private var found: [PluginEntry] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Поиск: название или вендор", text: $query)
                .textFieldStyle(.roundedBorder)
            List(found) { entry in
                Button {
                    onPick(entry)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.name)
                        Text(entry.vendor).font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            Text("Audio Units-эффекты: \(found.count). Плагины UAD сюда не нужны — для них есть слоты Apollo.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(width: 320, height: 420)
        .task(id: query) {
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            found = app.catalog.search(query, formats: [.au]).filter { $0.isAudioEffect && !$0.vendor.hasPrefix("Universal Audio") }
        }
    }
}

/// Создание цепочки: откуда взять звук и куда вернуть.
struct NewChainSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var input = 0
    @State private var stereoInput = false
    @State private var output = 4

    var body: some View {
        let device = app.host.device ?? AudioDevices.apollo()
        let inputs = device?.inputChannels ?? []
        let outputs = device?.outputChannels ?? []
        VStack(alignment: .leading, spacing: 14) {
            Text("Новая цепочка сторонних плагинов").font(.headline)
            Text("Звук входа уходит из драйвера Apollo в плагины на процессоре Mac и возвращается на VIRTUAL-канал — в микшере это отдельная полоса.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                Picker("Вход", selection: $input) {
                    ForEach(Array(inputs.enumerated()), id: \.offset) { item in
                        Text(item.element).tag(item.offset)
                    }
                }
                Toggle("Стерео (вход и следующий за ним)", isOn: $stereoInput)
                Picker("Выход (стерео)", selection: $output) {
                    ForEach(Array(stride(from: 0, to: max(0, outputs.count - 1), by: 2)), id: \.self) { index in
                        let off = HostToolbox.outputActive([index, index + 1], host: app.host, mixer: app.mixer) == false
                        Text("\(outputs[index]) / \(outputs[index + 1])" + (off ? " — выключен в Apollo" : "")).tag(index)
                    }
                }
            }
            if device == nil {
                Text("Apollo не найден среди аудиоустройств.").foregroundStyle(Theme.danger)
            }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Создать") {
                    let ins = stereoInput ? [input, input + 1] : [input]
                    let name = inputs.indices.contains(input) ? Self.shortName(inputs[input]) : "CPU"
                    app.createChain(name: name, inputs: ins, outputs: [output, output + 1])
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(device == nil || outputs.count < 2)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            if let active = HostToolbox.activeFreeVirtualPairs(host: app.host, mixer: app.mixer).first {
                output = active
            } else if let virtual = outputs.firstIndex(where: { $0.hasPrefix("VIRTUAL") }) {
                output = virtual - virtual % 2
            }
        }
    }

    /// «MIC/LINE/HIZ 1» → «ANALOG 1», как в микшере.
    static func shortName(_ channel: String) -> String { HostToolbox.shortName(channel) }
}

/// Узкая полоса «+ CPU» в конце входов.
struct AddChainStrip: View {
    @Binding var showNew: Bool

    var body: some View {
        Button {
            showNew = true
        } label: {
            VStack(spacing: 6) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 18))
                Text("CPU-\nплагины")
                    .font(.system(size: 9, weight: .semibold))
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(Theme.cpu)
            .frame(width: 54)
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.cpu.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        }
        .buttonStyle(.plain)
        .help("Новая цепочка сторонних плагинов (AU) на процессоре Mac")
    }
}

/// Значок хоста в статус-баре.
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
        case .idle: return "CPU ждёт"
        case .stopped: return "CPU выкл"
        case .failed: return "CPU ошибка"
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
        case .running: return "Хост плагинов работает, буфер \(app.host.settings.bufferFrames). Перегрузок: \(app.host.overloads). Клик — выключить."
        case .idle: return "Хост включён, но все плагины в байпасе или цепочки пустые: вход Apollo закрыт, микрофон не используется. Откроется сам, как только понадобится. Клик — выключить."
        case .stopped: return "Хост сторонних плагинов выключен. Клик — включить."
        case .failed(let reason): return reason + " Клик — попробовать снова."
        }
    }
}

/// Настройки → Плагины CPU.
struct HostSettingsView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let host = app.host
        Form {
            Section {
                LabeledContent("Состояние") {
                    switch host.state {
                    case .running: Text("работает").foregroundStyle(.green)
                    case .idle: Text("ждёт: нет работающих плагинов, вход закрыт").foregroundStyle(.secondary)
                    case .stopped: Text("выключен").foregroundStyle(.secondary)
                    case .failed(let reason): Text(reason).foregroundStyle(Theme.danger)
                    }
                }
                HStack {
                    Button(host.isEnabled ? "Выключить" : "Включить") {
                        Task { if host.isEnabled { host.stop() } else { await host.start() } }
                    }
                }
                Picker("Буфер", selection: Binding(
                    get: { host.settings.bufferFrames },
                    set: { value in Task { await host.setBufferFrames(value) } }
                )) {
                    ForEach([32, 64, 128, 256, 512], id: \.self) { frames in
                        Text("\(frames) сэмплов · \(String(format: "%.1f", Double(frames) / (host.device?.sampleRate ?? 48000) * 1000)) ms").tag(frames)
                    }
                }
                if let device = host.device {
                    LabeledContent("Устройство", value: device.name)
                    LabeledContent("Задержка драйвера", value: "вход \(device.inputLatency), выход \(device.outputLatency) сэмплов")
                }
                LabeledContent("Нагрузка", value: String(format: "%.0f%% · перегрузок %d", host.load * 100, host.overloads))
            } header: {
                Text("Хост сторонних плагинов")
            } footer: {
                Text("Меньше буфер — меньше задержка, но выше нагрузка и риск щелчков. Для гитары вживую обычно 64. Буфер меняется только для Apollo Mixer, у DAW свой.\n\nВход Apollo (для macOS это «микрофон») открыт, только пока хоть один плагин в цепочке работает. Если всё в байпасе, цепочки выключены или пусты, вход закрывается через 2 секунды; полоса VIRTUAL при этом молчит, сухой сигнал остаётся на полосе входа.")
            }
        }
        .formStyle(.grouped)
    }
}
