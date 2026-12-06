import Foundation

/// Печать вставок (REC/MON) и Talkback.
///
/// REC/MON: свойство канала `inputs/N/RecordPreEffects`. `true` — в запись идёт сигнал до вставок,
/// плагины звучат только в мониторинге (MON). `false` — плагины печатаются в запись (REC).
/// Это то же свойство, которое пишет Console (`set …/RecordPreEffects/value?func_id=… true`).
/// Глобального свойства нет: общий переключатель Console — запись во все полосы.
/// У стереопары Engine не связывает половины, поэтому пишутся обе.
///
/// Talkback: `/TalkbackOn` на корне включает встроенный микрофон Twin X (полоса с `IOType=TalkbackMic`).
/// Engine сам включает DIM мониторов на время talkback и снимает его после.
/// Куда идёт talkback, задают фейдер и посылы этой полосы (по умолчанию HP и LINE 3-4).
extension MixerState {
    public static let talkbackOnPath = "/TalkbackOn"

    // MARK: - Talkback

    /// Индекс полосы встроенного talkback-микрофона, если он есть у прибора.
    public var talkbackInput: Int? {
        childIndices(of: "/devices/0/inputs").first { string("/devices/0/inputs/\($0)/IOType") == "TalkbackMic" }
    }

    public var talkbackOn: Bool { bool(Self.talkbackOnPath) }

    public func setTalkback(_ on: Bool) {
        set(Self.talkbackOnPath, .bool(on))
    }

    /// Посылы полосы talkback, которые есть у прибора: (индекс, имя). CUE 3/4 у Twin X физически нет — скрыты.
    public func talkbackSends() -> [(index: Int, name: String)] {
        guard let input = talkbackInput else { return [] }
        let base = "/devices/0/inputs/\(input)/sends"
        return childIndices(of: base).compactMap { send in
            guard let name = string("\(base)/\(send)/Name"), !name.hasPrefix("CUE ") else { return nil }
            return (send, name)
        }
    }

    // MARK: - REC/MON вставок

    public enum InsertPrint: String, Sendable, Equatable {
        /// Плагины печатаются в запись.
        case rec
        /// Плагины только в мониторинге, в запись идёт сухой сигнал.
        case mon
        /// Полосы в разных режимах (только для общего переключателя).
        case mixed
    }

    /// Пути `RecordPreEffects` полосы: левая и, у стереопары, правая половина.
    public func recordPreEffectsPaths(_ index: Int) -> [String] {
        let base = "/devices/0/inputs/\(index)"
        guard has(base + "/RecordPreEffects") else { return [] }
        var paths = [base + "/RecordPreEffects"]
        let right = "/devices/0/inputs/\(index + 1)/RecordPreEffects"
        if bool(base + "/Stereo"), has(right) { paths.append(right) }
        return paths
    }

    /// Режим вставок полосы, `nil` — у полосы нет такого переключателя.
    public func insertPrint(_ index: Int) -> InsertPrint? {
        let path = "/devices/0/inputs/\(index)/RecordPreEffects"
        guard has(path) else { return nil }
        return bool(path) ? .mon : .rec
    }

    public func setInsertPrint(_ index: Int, _ mode: InsertPrint) {
        guard mode != .mixed else { return }
        for path in recordPreEffectsPaths(index) { set(path, .bool(mode == .mon)) }
    }

    /// Полосы, у которых есть REC/MON: видимые входы (talkback не печатается в DAW вставками).
    public var insertPrintInputs: [Int] {
        visibleInputs.filter { insertPrint($0) != nil }
    }

    /// Общий режим как у Console: REC, MON или смешанный.
    public var globalInsertPrint: InsertPrint {
        let modes = Set(insertPrintInputs.compactMap { insertPrint($0) })
        if modes.count == 1, let only = modes.first { return only }
        return modes.isEmpty ? .mon : .mixed
    }

    public func setAllInsertPrint(_ mode: InsertPrint) {
        for index in insertPrintInputs { setInsertPrint(index, mode) }
    }
}
