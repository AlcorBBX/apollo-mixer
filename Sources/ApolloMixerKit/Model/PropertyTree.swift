import Foundation

/// Свойство объекта Engine вместе с метаданными из `get`.
public struct PropertyInfo: Sendable, Equatable {
    public var value: JSONValue
    public var type: String?
    public var min: Double?
    public var max: Double?
    public var choices: [JSONValue]?
    public var readonly: Bool
    /// Значение по умолчанию из Engine (`default`): у имени полосы это заводское имя.
    public var defaultValue: JSONValue?

    public init(value: JSONValue, type: String? = nil, min: Double? = nil, max: Double? = nil, choices: [JSONValue]? = nil, readonly: Bool = false, defaultValue: JSONValue? = nil) {
        self.value = value
        self.defaultValue = defaultValue
        self.type = type
        self.min = min
        self.max = max
        self.choices = choices
        self.readonly = readonly
    }

    /// Строковые варианты enum. Для `SampleRate` и подобных вариант — объект с `value`.
    public var choiceValues: [JSONValue] {
        (choices ?? []).map { item in
            if case .object(let fields) = item, let inner = fields["value"] { return inner }
            return item
        }
    }
}

public enum PropertyTree {
    /// Раскладывает узел `{properties, children}` в словарь `путь свойства → PropertyInfo`.
    /// Путь свойства — без `/value`: `/devices/0/inputs/0/preamps/0/Pad`.
    public static func flatten(_ node: JSONValue, at path: String) -> [String: PropertyInfo] {
        var result: [String: PropertyInfo] = [:]
        collect(node, path: normalized(path), into: &result)
        return result
    }

    /// Путь свойства из пути сообщения подписки: `.../Pad/value` → `.../Pad`.
    /// Другие хвосты (`/enabled`, `/values`) — не значение, возвращается nil.
    public static func propertyPath(fromMessagePath path: String) -> String? {
        guard path.hasSuffix("/value") else { return nil }
        return String(path.dropLast("/value".count))
    }

    private static func normalized(_ path: String) -> String {
        if path.count > 1, path.hasSuffix("/") { return String(path.dropLast()) }
        return path
    }

    private static func join(_ base: String, _ key: String) -> String {
        base == "/" ? "/\(key)" : "\(base)/\(key)"
    }

    private static func collect(_ node: JSONValue, path: String, into result: inout [String: PropertyInfo]) {
        guard case .object(let fields) = node else { return }
        if case .object(let properties)? = fields["properties"] {
            for (name, raw) in properties {
                guard case .object(let meta) = raw else { continue }
                result[join(path, name)] = PropertyInfo(
                    value: meta["value"] ?? .null,
                    type: meta["type"]?.stringValue,
                    min: meta["min"]?.doubleValue,
                    max: meta["max"]?.doubleValue,
                    choices: meta["values"]?.arrayValue,
                    readonly: meta["readonly"]?.boolValue ?? false,
                    defaultValue: meta["default"]
                )
            }
        }
        if case .object(let children)? = fields["children"] {
            for (key, child) in children {
                collect(child, path: join(path, key), into: &result)
            }
        }
    }
}

public extension JSONValue {
    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var doubleValue: Double? {
        switch self {
        case .number(let value): return value
        case .bool(let value): return value ? 1 : 0
        default: return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case .bool(let value): return value
        case .number(let value): return value != 0
        default: return nil
        }
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }
}
