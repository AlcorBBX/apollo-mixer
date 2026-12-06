import Foundation

/// Own panels for common UAD plugins. A panel describes the controls and looks up the plugin's parameters
/// by name (not by index): Legacy and Collection versions of the same device have different parameter order and sets.
/// If a required parameter isn't found, there is no panel and the window shows the ordinary grid.
public enum PluginPanels {
    /// Find a panel for the plugin in a slot. `effectName` is the Engine's `EffectName` ("UAD UA 1176SE Legacy"),
    /// `isUnison` — the preamp's Unison slot.
    public static func binding(effectName: String, isUnison: Bool, parameters: [(index: Int, name: String)]) -> PanelBinding? {
        let plugin = normalize(effectName.hasPrefix("UAD ") ? String(effectName.dropFirst(4)) : effectName)
        guard !plugin.isEmpty else { return nil }
        for spec in all where spec.matches(plugin, isUnison) {
            if let binding = bind(spec, parameters: parameters) { return binding }
        }
        return nil
    }

    /// Lowercase letters and digits only: "Peak Reduction" → "peakreduction", "Comp/Limit" → "complimit".
    public static func normalize(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Matching panel controls to parameters. First exact matches across all controls, then
    /// by name prefix for the rest ("Peak Red" ← "peakred"). Each parameter goes to one control only.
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

    /// Not shown anywhere on the panel: power is in the window header.
    static let hidden: Set<String> = ["power"]

    // MARK: - Panels

    public static let all: [PanelSpec] = [unison, ua1176, la2a, pultec]

    /// Shared layout for Unison preamps: input section, gain, output. Everything else
    /// (EQ and compressor of the channel strips) goes in a grid below it.
    static let unison = PanelSpec(
        id: "unison",
        title: String(localized: "Unison preamp"),
        sections: [
            .init(title: String(localized: "Input"), controls: [
                .init("inputSelect", String(localized: "Input"), ["inputselect", "input", "micline", "source"]),
                .init("impedance", String(localized: "Impedance"), ["impedance", "inputimpedance", "micimpedance", "imp", "z"]),
                .init("pad", "Pad", ["pad", "micpad"]),
                .init("lowCut", "Low Cut", ["lowcut", "hpf", "highpass", "lowcutfilter", "hipass"]),
                .init("phase", String(localized: "Phase"), ["phase", "polarity"]),
            ]),
            .init(title: String(localized: "Gain"), controls: [
                .init("gain", "Gain", ["gain", "micgain", "preampgain", "inputgain", "pregain"], required: true, style: .large),
                .init("drive", String(localized: "Drive"), ["drive", "heat", "saturation"], style: .large),
                .init("level", String(localized: "Level"), ["level", "preamplevel", "linelevel", "trim"], style: .large),
                .init("output", String(localized: "Output"), ["output", "outputlevel", "outputgain", "out", "master"], style: .large),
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
                .init("input", String(localized: "Input"), ["input", "inputgain"], required: true, style: .large),
                .init("output", String(localized: "Output"), ["output", "outputgain"], required: true, style: .large),
                .init("attack", String(localized: "Attack"), ["attack"], required: true),
                .init("release", String(localized: "Release"), ["release"], required: true),
            ]),
            .init(title: "", controls: [
                .init("ratio", "Ratio", ["ratio"], required: true, style: .buttons),
            ]),
            .init(title: "", controls: [
                .init("meter", String(localized: "Meter"), ["meter", "metermode", "vumeter"], style: .buttons),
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
            .init(title: String(localized: "Mode"), controls: [
                .init("mode", "Comp / Limit", ["complimit", "compressorlimiter", "compresslimit", "limit", "mode", "complim"], style: .buttons),
                .init("emphasis", "Emphasis", ["emphasis", "hfemphasis", "rlemphasis", "r37"]),
                .init("meter", String(localized: "Meter"), ["meter", "metermode", "vumeter"], style: .buttons),
                .init("mix", "Mix", ["mix", "wetdry", "drywet", "wetdrymix"]),
            ]),
        ],
        matches: { name, _ in name.contains("la2a") }
    )

    /// Pultec EQP-1A: Legacy and Collection.
    static let pultec = PanelSpec(
        id: "eqp1a",
        title: "EQP-1A",
        sections: [
            .init(title: String(localized: "Low"), controls: [
                .init("lfFreq", String(localized: "Frequency"), ["lowfreq", "lffreq", "lowfrequency", "lfcps", "cps"], style: .buttons),
                .init("lfBoost", "Boost", ["lfboost", "lowboost", "lowfreqboost"], required: true, style: .large),
                .init("lfAtten", "Atten", ["lfatten", "lowatten", "lfattenuation", "lowattenuation"], required: true, style: .large),
            ]),
            .init(title: String(localized: "High"), controls: [
                .init("hfFreq", String(localized: "Frequency"), ["highfreq", "hffreq", "hfboostfreq", "highfrequency", "hfkcs"], style: .buttons),
                .init("hfBoost", "Boost", ["hfboost", "highboost", "highfreqboost"], required: true, style: .large),
                .init("hfQ", String(localized: "Width"), ["hfq", "bandwidth", "hfbandwidth", "hfbw", "q"]),
            ]),
            .init(title: String(localized: "High cut"), controls: [
                .init("hfAttenFreq", "Atten Sel", ["hfattenfreq", "attensel", "attenfreq", "hfattensel", "attenselect"], style: .buttons),
                .init("hfAtten", "Atten", ["hfatten", "highatten", "hfattenuation", "highattenuation"], required: true, style: .large),
            ]),
            .init(title: "", controls: [
                .init("enable", "EQ", ["enable", "eqin", "in", "inout", "bypass"]),
                .init("output", String(localized: "Output"), ["output", "outputgain", "gain"]),
            ]),
        ],
        matches: { name, _ in name.contains("eqp1a") }
    )
}

public enum PanelControlStyle: Sendable, Equatable {
    /// A normal knob or switch.
    case standard
    /// A large knob: the device's main controls.
    case large
    /// A stepped parameter — a row of buttons (1176 ratio, Pultec frequencies).
    case buttons
}

public struct PanelControl: Sendable {
    public let key: String
    public let label: String
    /// Normalized parameter names (`PluginPanels.normalize`), in order of preference.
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
    /// By normalized plugin name and the Unison slot flag.
    public let matches: @Sendable (String, Bool) -> Bool
}

/// A panel bound to the parameters of a specific plugin.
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
    /// Parameters that aren't on the panel (except power) are shown as a grid below it.
    public let extras: [Int]

    /// Index of the parameter for the control `key`.
    public func index(_ key: String) -> Int? {
        sections.lazy.flatMap(\.items).first { $0.key == key }?.index
    }
}
