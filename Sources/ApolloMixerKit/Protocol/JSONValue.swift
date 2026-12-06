import Foundation

public enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(jsonObject any: Any) {
        if any is NSNull {
            self = .null
            return
        }
        if let number = any as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
            return
        }
        if let string = any as? String {
            self = .string(string)
            return
        }
        if let array = any as? [Any] {
            self = .array(array.map(JSONValue.init(jsonObject:)))
            return
        }
        if let object = any as? [String: Any] {
            self = .object(object.mapValues(JSONValue.init(jsonObject:)))
            return
        }
        self = .string(String(describing: any))
    }

    public func rendered() -> String {
        switch self {
        case .null:
            return "null"
        case .bool(let value):
            return value ? "true" : "false"
        case .number(let value):
            return Self.renderNumber(value)
        case .string(let value):
            return Self.renderString(value)
        case .array(let values):
            return "[" + values.map { $0.rendered() }.joined(separator: ",") + "]"
        case .object(let fields):
            let body = fields.keys.sorted().map { key in
                Self.renderString(key) + ":" + (fields[key]?.rendered() ?? "null")
            }
            return "{" + body.joined(separator: ",") + "}"
        }
    }

    private static func renderNumber(_ value: Double) -> String {
        if value.isNaN || value.isInfinite {
            return "null"
        }
        // Double(Int64.max) rounds up to 2^63, and Int64(2^63) crashes.
        // Only exactly representable numbers (|x| <= 2^53) are printed as integers.
        if value.rounded() == value, abs(value) <= 9_007_199_254_740_992 {
            return String(Int64(value))
        }
        return String(value)
    }

    private static func renderString(_ value: String) -> String {
        var escaped = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default:
                if scalar.value < 0x20 {
                    escaped += String(format: "\\u%04x", scalar.value)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        escaped += "\""
        return escaped
    }
}
