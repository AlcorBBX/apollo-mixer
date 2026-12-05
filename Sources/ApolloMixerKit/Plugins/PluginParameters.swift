import Foundation

/// Параметр плагина в слоте, как его отдаёт Engine: `effects/S/parameters/N/{Name,StringValue,NormalizedValue,StepValue}`.
public struct PluginParameter: Identifiable, Sendable, Equatable {
    public let index: Int
    public let path: String
    public let name: String
    public let text: String
    public let normalized: Double
    /// Варианты ступенчатого параметра (`StepValue.values`). Пусто — параметр плавный.
    public let choices: [String]

    public var id: Int { index }

    /// Текущий вариант ступенчатого параметра по нормированному значению.
    public var choiceIndex: Int? {
        guard !choices.isEmpty else { return nil }
        return Self.choiceIndex(normalized: normalized, count: choices.count)
    }

    public static func choiceIndex(normalized: Double, count: Int) -> Int {
        guard count > 1 else { return 0 }
        return min(count - 1, max(0, Int((normalized * Double(count - 1)).rounded())))
    }

    public static func normalized(choice: Int, count: Int) -> Double {
        count > 1 ? Double(choice) / Double(count - 1) : 0
    }
}

/// Группа параметров для окна плагина.
public struct ParameterGroup: Identifiable, Sendable, Equatable {
    public let title: String
    /// Индекс параметра и подпись внутри группы («Gain» вместо «EQ 1 Gain»).
    public let items: [(index: Int, label: String)]

    public var id: String { title }

    public static func == (lhs: ParameterGroup, rhs: ParameterGroup) -> Bool {
        lhs.title == rhs.title && lhs.items.map(\.index) == rhs.items.map(\.index) && lhs.items.map(\.label) == rhs.items.map(\.label)
    }
}

extension MixerState {
    /// Параметры плагина в слоте `effectPath` (`/devices/0/inputs/0/effects/1` или слот Unison).
    public func pluginParameters(_ effectPath: String) -> [PluginParameter] {
        childIndices(of: effectPath + "/parameters").map { index in
            let path = effectPath + "/parameters/\(index)"
            return PluginParameter(
                index: index,
                path: path,
                name: string(path + "/Name") ?? "#\(index)",
                text: string(path + "/StringValue") ?? "",
                normalized: double(path + "/NormalizedValue") ?? 0,
                choices: (info(path + "/StepValue")?.choiceValues ?? []).compactMap(\.stringValue)
            )
        }
    }
}

public enum ParameterGrouping {
    /// Группирует по общему началу имени: «EQ 1 Gain», «EQ 1 Freq» → группа «EQ 1» с «Gain», «Freq».
    /// Всё, что не набрало пары, идёт в первую группу без названия. Порядок — как у плагина.
    public static func group(_ parameters: [(index: Int, name: String)]) -> [ParameterGroup] {
        func split(_ name: String) -> (prefix: String, label: String)? {
            let words = name.split(separator: " ")
            guard words.count >= 2 else { return nil }
            return (words.dropLast().joined(separator: " "), String(words.last!))
        }
        var counts: [String: Int] = [:]
        for item in parameters {
            if let parts = split(item.name) { counts[parts.prefix, default: 0] += 1 }
        }
        var order: [String] = []
        var buckets: [String: [(index: Int, label: String)]] = [:]
        for item in parameters {
            let key: String
            let label: String
            if let parts = split(item.name), (counts[parts.prefix] ?? 0) >= 2 {
                key = parts.prefix
                label = parts.label
            } else {
                key = ""
                label = item.name
            }
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append((item.index, label))
        }
        // Безымянная группа — первой: там обычно главные ручки (Input, Output, Mix).
        if let unnamed = order.firstIndex(of: ""), unnamed != 0 {
            order.remove(at: unnamed)
            order.insert("", at: 0)
        }
        return order.map { ParameterGroup(title: $0, items: buckets[$0] ?? []) }
    }
}
