import Foundation

/// A plugin parameter in a slot as the Engine reports it: `effects/S/parameters/N/{Name,StringValue,NormalizedValue,StepValue}`.
public struct PluginParameter: Identifiable, Sendable, Equatable {
    public let index: Int
    public let path: String
    public let name: String
    public let text: String
    public let normalized: Double
    /// Options of a stepped parameter (`StepValue.values`). Empty — the parameter is continuous.
    public let choices: [String]

    public var id: Int { index }

    /// Current option of a stepped parameter from the normalized value.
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

/// A group of parameters for the plugin window.
public struct ParameterGroup: Identifiable, Sendable, Equatable {
    public let title: String
    /// Parameter index and a label inside the group ("Gain" instead of "EQ 1 Gain").
    public let items: [(index: Int, label: String)]

    public var id: String { title }

    public static func == (lhs: ParameterGroup, rhs: ParameterGroup) -> Bool {
        lhs.title == rhs.title && lhs.items.map(\.index) == rhs.items.map(\.index) && lhs.items.map(\.label) == rhs.items.map(\.label)
    }
}

extension MixerState {
    /// Plugin parameters in the slot `effectPath` (`/devices/0/inputs/0/effects/1` or the Unison slot).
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
    /// Groups by a shared name prefix: "EQ 1 Gain", "EQ 1 Freq" → the group "EQ 1" with "Gain", "Freq".
    /// Whatever doesn't find a pair goes into the first group without a name. The order is the plugin's own.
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
        // The unnamed group goes first: it usually holds the main knobs (Input, Output, Mix).
        if let unnamed = order.firstIndex(of: ""), unnamed != 0 {
            order.remove(at: unnamed)
            order.insert("", at: 0)
        }
        return order.map { ParameterGroup(title: $0, items: buckets[$0] ?? []) }
    }
}
