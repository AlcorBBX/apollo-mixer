import Foundation

/// Свои панели для частых UAD-плагинов. Панель описывает органы управления и ищет параметры плагина
/// по именам (а не по индексам): у Legacy- и Collection-версий одного прибора порядок и набор параметров разные.
/// Если обязательный параметр не нашёлся — панели нет, окно показывает обычную сетку.
public enum PluginPanels {
    /// Найти панель для плагина в слоте. `effectName` — `EffectName` из Engine («UAD UA 1176SE Legacy»),
    /// `isUnison` — слот Unison у преампа.
    public static func binding(effectName: String, isUnison: Bool, parameters: [(index: Int, name: String)]) -> PanelBinding? {
        let plugin = normalize(effectName.hasPrefix("UAD ") ? String(effectName.dropFirst(4)) : effectName)
        guard !plugin.isEmpty else { return nil }
        for spec in all where spec.matches(plugin, isUnison) {
            if let binding = bind(spec, parameters: parameters) { return binding }
        }
        return nil
    }

    /// Только буквы и цифры в нижнем регистре: «Peak Reduction» → «peakreduction», «Comp/Limit» → «complimit».
    public static func normalize(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Сопоставление органов панели с параметрами. Сначала точные совпадения по всем органам, потом —
    /// по началу имени для оставшихся («Peak Red» ← «peakred»). Каждый параметр достаётся одному органу.
    static func bind(_ spec: PanelSpec, parameters: [(index: Int, name: String)]) -> PanelBinding? {
        let names = parameters.map { (index: $0.index, key: normalize($0.name)) }
        var used = Set<Int>()
        var found: [String: Int] = [:]
        let controls = spec.sections.flatMap(\.controls)

        func take(_ control: PanelControl, _ test: (String, String) -> Bool) {
            guard found[control.key] == nil else { return }
            for alias in control.aliases {
                if let hit = names.first(where: { !used.contains($0.index) && test($0.key, alias) }) {
                    found[control.key] = hit.index
                    used.insert(hit.index)
                    return
                }
            }
        }
        for control in controls { take(control, ==) }
        for control in controls { take(control) { $1.count >= 4 && $0.hasPrefix($1) } }

        guard controls.allSatisfy({ !$0.required || found[$0.key] != nil }) else { return nil }
        let sections = spec.sections.compactMap { section -> PanelBinding.Section? in
            let items = section.controls.compactMap { control in
                found[control.key].map { PanelBinding.Item(key: control.key, label: control.label, index: $0, style: control.style) }
            }
            return items.isEmpty ? nil : PanelBinding.Section(title: section.title, items: items)
        }
        let extras = names.filter { !used.contains($0.index) && !hidden.contains($0.key) }.map(\.index)
        return PanelBinding(id: spec.id, title: spec.title, sections: sections, extras: extras)
    }

    /// Не показываются нигде на панели: питание есть в шапке окна.
    static let hidden: Set<String> = ["power"]

    // MARK: - Панели

    public static let all: [PanelSpec] = [unison, ua1176, la2a, pultec]

    /// Общая раскладка для Unison-преампов: входная секция, усиление, выход. Всё остальное
    /// (EQ и компрессор канальных линеек) — сеткой под ней.
    static let unison = PanelSpec(
        id: "unison",
        title: "Unison-преамп",
        sections: [
            .init(title: "Вход", controls: [
                .init("inputSelect", "Вход", ["inputselect", "input", "micline", "source"]),
                .init("impedance", "Импеданс", ["impedance", "inputimpedance", "micimpedance", "imp", "z"]),
                .init("pad", "Pad", ["pad", "micpad"]),
                .init("lowCut", "Low Cut", ["lowcut", "hpf", "highpass", "lowcutfilter", "hipass"]),
                .init("phase", "Фаза", ["phase", "polarity"]),
            ]),
            .init(title: "Усиление", controls: [
                .init("gain", "Gain", ["gain", "micgain", "preampgain", "inputgain", "pregain"], required: true, style: .large),
                .init("drive", "Драйв", ["drive", "heat", "saturation"], style: .large),
                .init("level", "Уровень", ["level", "preamplevel", "linelevel", "trim"], style: .large),
                .init("output", "Выход", ["output", "outputlevel", "outputgain", "out", "master"], style: .large),
            ]),
        ],
        matches: { _, isUnison in isUnison }
    )

    /// UA 1176: Legacy (SE/LN), Rev A, Rev E, AE.
    static let ua1176 = PanelSpec(
        id: "1176",
        title: "1176",
        sections: [
            .init(title: "", controls: [
                .init("input", "Вход", ["input", "inputgain"], required: true, style: .large),
                .init("output", "Выход", ["output", "outputgain"], required: true, style: .large),
                .init("attack", "Атака", ["attack"], required: true),
                .init("release", "Отпускание", ["release"], required: true),
            ]),
            .init(title: "", controls: [
                .init("ratio", "Ratio", ["ratio"], required: true, style: .buttons),
            ]),
            .init(title: "", controls: [
                .init("meter", "Метр", ["meter", "metermode", "vumeter"], style: .buttons),
                .init("mix", "Mix", ["mix", "wetdry", "drywet", "wetdrymix"]),
            ]),
        ],
        matches: { name, _ in name.contains("1176") }
    )

    /// Teletronix LA-2A: Legacy, Gray, Silver.
    static let la2a = PanelSpec(
        id: "la2a",
        title: "LA-2A",
        sections: [
            .init(title: "", controls: [
                .init("gain", "Gain", ["gain", "outputgain", "makeup", "output"], required: true, style: .large),
                .init("peakReduction", "Peak Reduction", ["peakreduction", "peakreduct", "peakred", "reduction", "peak"], required: true, style: .large),
            ]),
            .init(title: "Режим", controls: [
                .init("mode", "Comp / Limit", ["complimit", "compressorlimiter", "compresslimit", "limit", "mode", "complim"], style: .buttons),
                .init("emphasis", "Emphasis", ["emphasis", "hfemphasis", "rlemphasis", "r37"]),
                .init("meter", "Метр", ["meter", "metermode", "vumeter"], style: .buttons),
                .init("mix", "Mix", ["mix", "wetdry", "drywet", "wetdrymix"]),
            ]),
        ],
        matches: { name, _ in name.contains("la2a") }
    )

    /// Pultec EQP-1A: Legacy и Collection.
    static let pultec = PanelSpec(
        id: "eqp1a",
        title: "EQP-1A",
        sections: [
            .init(title: "Низ", controls: [
                .init("lfFreq", "Частота", ["lowfreq", "lffreq", "lowfrequency", "lfcps", "cps"], style: .buttons),
                .init("lfBoost", "Boost", ["lfboost", "lowboost", "lowfreqboost"], required: true, style: .large),
                .init("lfAtten", "Atten", ["lfatten", "lowatten", "lfattenuation", "lowattenuation"], required: true, style: .large),
            ]),
            .init(title: "Верх", controls: [
                .init("hfFreq", "Частота", ["highfreq", "hffreq", "hfboostfreq", "highfrequency", "hfkcs"], style: .buttons),
                .init("hfBoost", "Boost", ["hfboost", "highboost", "highfreqboost"], required: true, style: .large),
                .init("hfQ", "Ширина", ["hfq", "bandwidth", "hfbandwidth", "hfbw", "q"]),
            ]),
            .init(title: "Срез верха", controls: [
                .init("hfAttenFreq", "Atten Sel", ["hfattenfreq", "attensel", "attenfreq", "hfattensel", "attenselect"], style: .buttons),
                .init("hfAtten", "Atten", ["hfatten", "highatten", "hfattenuation", "highattenuation"], required: true, style: .large),
            ]),
            .init(title: "", controls: [
                .init("enable", "EQ", ["enable", "eqin", "in", "inout", "bypass"]),
                .init("output", "Выход", ["output", "outputgain", "gain"]),
            ]),
        ],
        matches: { name, _ in name.contains("eqp1a") }
    )
}

public enum PanelControlStyle: Sendable, Equatable {
    /// Обычная ручка или переключатель.
    case standard
    /// Крупная ручка: главные органы прибора.
    case large
    /// Ступенчатый параметр — ряд кнопок (ratio 1176, частоты Pultec).
    case buttons
}

public struct PanelControl: Sendable {
    public let key: String
    public let label: String
    /// Нормализованные имена параметра (`PluginPanels.normalize`), по порядку предпочтения.
    public let aliases: [String]
    public let required: Bool
    public let style: PanelControlStyle

    init(_ key: String, _ label: String, _ aliases: [String], required: Bool = false, style: PanelControlStyle = .standard) {
        self.key = key
        self.label = label
        self.aliases = aliases
        self.required = required
        self.style = style
    }
}

public struct PanelSection: Sendable {
    public let title: String
    public let controls: [PanelControl]
}

public struct PanelSpec: Sendable {
    public let id: String
    public let title: String
    public let sections: [PanelSection]
    /// По нормализованному имени плагина и признаку слота Unison.
    public let matches: @Sendable (String, Bool) -> Bool
}

/// Панель, привязанная к параметрам конкретного плагина.
public struct PanelBinding: Sendable, Equatable {
    public struct Item: Sendable, Equatable, Identifiable {
        public let key: String
        public let label: String
        public let index: Int
        public let style: PanelControlStyle
        public var id: String { key }
    }

    public struct Section: Sendable, Equatable, Identifiable {
        public let title: String
        public let items: [Item]
        public var id: String { items.map(\.key).joined(separator: ",") }
    }

    public let id: String
    public let title: String
    public let sections: [Section]
    /// Параметры, которых нет на панели (кроме питания), — показываются сеткой под ней.
    public let extras: [Int]

    /// Индекс параметра органа `key`.
    public func index(_ key: String) -> Int? {
        sections.lazy.flatMap(\.items).first { $0.key == key }?.index
    }
}
