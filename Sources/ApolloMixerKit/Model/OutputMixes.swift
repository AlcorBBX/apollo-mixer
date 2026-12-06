import Foundation

/// Микс выхода (cue): HP, LINE 3/4, CUE 3/4. Собирается из посылов `inputs/N/sends/M` с `ID == cueK`.
///
/// Что лежит в Engine (Twin X Gen 2, проверено записью с возвратом):
/// - `outputs/K-1` — cue-выход: `MixInSource` `"mon"` (слушает основной микс) или `"cue"` (свой микс), `MixToMono`, метры;
/// - `inputs/N/sends/M`: `GainTapered`/`Gain`, `Pan`, `Bypass` (mute посыла);
/// - `auxs/A/sends/S` с тем же `ID` — возврат AUX в этот микс (pan у стерео-возврата нет);
/// - `/devices/0/HP{K}SendPostFader` — посылы на этот cue до или после фейдера.
public struct OutputMix: Identifiable, Hashable, Sendable {
    /// `cue1`…`cue4` — так посыл называет себя в `ID`.
    public let id: String
    /// Номер cue-шины с единицы.
    public let number: Int
    /// Индекс cue-выхода в `/devices/0/outputs`.
    public let output: Int
    public let name: String

    public var outputPath: String { "/devices/0/outputs/\(output)" }
    public var postFaderPath: String { "/devices/0/HP\(number)SendPostFader" }
}

/// Источник cue-выхода, переключатель MIX/CUE.
public enum OutputMixSource: String, Sendable, CaseIterable {
    /// Выход слушает основной (мониторный) микс.
    case mix = "mon"
    /// Выход слушает свой микс из посылов.
    case cue = "cue"

    public var title: String { self == .mix ? "MIX" : "CUE" }
}

/// ALT-мониторы. На Twin X один ALT — выход LINE 3/4 (`outputs/6`).
///
/// - `MaxAltMons` (readonly) — сколько ALT умеет прибор;
/// - `outputs/N/AltMonEnabled` — выход назначен ALT-монитором (в Console это «Alt Count»).
///   Пока он ALT, cue-микс этого выхода выключен (`Active=false`);
/// - `AltMonSelection` — что сейчас звучит: 0 = MAIN, 1 = ALT 1, 2 = ALT 2;
/// - `outputs/N/AltMonTrim` — подстройка уровня ALT, −30…30 dB.
public struct AltMonitors: Equatable, Sendable {
    public var maxAlts: Int
    /// Выходы, которые могут быть ALT, по порядку ALT 1, ALT 2.
    public var outputs: [Int]
    /// Какие из них сейчас назначены ALT.
    public var enabled: [Int]
    public var selection: Int

    public var isAvailable: Bool { maxAlts > 0 && !outputs.isEmpty }
    /// Сколько вариантов у переключателя: MAIN плюс назначенные ALT.
    public var choices: Int { 1 + enabled.count }

    public static func label(_ selection: Int) -> String { selection == 0 ? "MAIN" : "ALT \(selection)" }
}

extension MixerState {
    static let devicePath = "/devices/0"

    /// Активные cue-миксы прибора. LINE 3/4, назначенный ALT-монитором, сюда не попадает.
    public var outputMixes: [OutputMix] {
        allOutputMixes.filter { bool($0.outputPath + "/Active") }
    }

    /// Все cue-выходы, включая неактивные.
    public var allOutputMixes: [OutputMix] {
        let cueOutputs = childIndices(of: "\(Self.devicePath)/outputs").filter {
            string("\(Self.devicePath)/outputs/\($0)/IOType") == "Cue"
        }
        return cueOutputs.enumerated().map { position, index in
            let number = position + 1
            let name = string("\(Self.devicePath)/outputs/\(index)/Name") ?? "CUE \(number)"
            return OutputMix(id: "cue\(number)", number: number, output: index, name: name)
        }
    }

    /// Микс по имени выхода («HP», «line 3/4», «LINE 3-4»), по `cueN` или по номеру.
    public func outputMix(named raw: String) -> OutputMix? {
        let key = Self.mixKey(raw)
        return allOutputMixes.first {
            Self.mixKey($0.name) == key || $0.id == key || String($0.number) == key
        }
    }

    static func mixKey(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "/")
    }

    /// Путь посыла узла (`/devices/0/inputs/3` или `/devices/0/auxs/0`) в этот микс.
    public func sendPath(from node: String, to mix: OutputMix) -> String? {
        childIndices(of: node + "/sends")
            .first { string("\(node)/sends/\($0)/ID") == mix.id }
            .map { "\(node)/sends/\($0)" }
    }

    /// У посыла стерео-возврата AUX свойство `Pan` есть, но без значения: панорамы нет.
    public func sendHasPan(_ send: String) -> Bool { double(send + "/Pan") != nil }

    public func source(of mix: OutputMix) -> OutputMixSource {
        OutputMixSource(rawValue: string(mix.outputPath + "/MixInSource") ?? "") ?? .mix
    }

    /// Узлы, которые шлют в микс: видимые полосы входов, затем AUX-возвраты.
    public func mixSources(for mix: OutputMix) -> [(node: String, name: String, send: String)] {
        var result: [(String, String, String)] = []
        for index in visibleInputs {
            let node = "\(Self.devicePath)/inputs/\(index)"
            if let send = sendPath(from: node, to: mix) { result.append((node, inputName(index), send)) }
        }
        for index in childIndices(of: "\(Self.devicePath)/auxs") {
            let node = "\(Self.devicePath)/auxs/\(index)"
            if let send = sendPath(from: node, to: mix) { result.append((node, string(node + "/Name") ?? "AUX \(index + 1)", send)) }
        }
        return result
    }

    /// Записи «скопировать основной микс в cue»: уровень фейдера, pan и mute полос входов
    /// становятся уровнем, pan и mute посылов. AUX-возвраты берут свой фейдер и mute.
    public func copyMainMixWrites(to mix: OutputMix) -> [(path: String, value: JSONValue)] {
        var writes: [(String, JSONValue)] = []
        for source in mixSources(for: mix) {
            if let level = double(source.node + "/FaderLevel") { writes.append((source.send + "/Gain", .number(level))) }
            if sendHasPan(source.send), let pan = double(source.node + "/Pan") {
                writes.append((source.send + "/Pan", .number(pan)))
            }
            writes.append((source.send + "/Bypass", .bool(bool(source.node + "/Mute"))))
        }
        return writes
    }

    // MARK: - ALT

    public var altMonitors: AltMonitors {
        let outputs = childIndices(of: "\(Self.devicePath)/outputs").filter { has("\(Self.devicePath)/outputs/\($0)/AltMonEnabled") }
        return AltMonitors(
            maxAlts: Int(double("\(Self.devicePath)/MaxAltMons") ?? 0),
            outputs: outputs,
            enabled: outputs.filter { bool("\(Self.devicePath)/outputs/\($0)/AltMonEnabled") },
            selection: Int(double("\(Self.devicePath)/AltMonSelection") ?? 0)
        )
    }
}
