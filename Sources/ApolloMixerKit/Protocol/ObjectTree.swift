import Foundation

/// Текстовая иерархия объекта Engine.
/// Ожидаемая форма узла: `properties` и `children`. Прочие ключи тоже печатаются.
public enum ObjectTree {
    public static func render(_ value: JSONValue, rootPath: String) -> String {
        var lines: [String] = []
        renderNode(value, path: rootPath, indent: 0, into: &lines)
        return lines.joined(separator: "\n")
    }

    /// Плоский список свойств. Длинное значение укорачивается только в этой строке.
    public static func propertyLines(_ value: JSONValue, rootPath: String) -> [String] {
        var lines: [String] = []
        collect(value, path: rootPath, into: &lines)
        return lines
    }

    private static func renderNode(_ value: JSONValue, path: String, indent: Int, into lines: inout [String]) {
        let pad = String(repeating: "  ", count: indent)
        guard case .object(let fields) = value else {
            lines.append("\(pad)\(path) \(preview(value))")
            return
        }
        let properties = fields["properties"]?.objectValue
        let children = fields["children"]?.objectValue
        var title = "\(pad)\(path)"
        if let type = properties?["Type"]?.propertyValue {
            title += "  Type=\(preview(type))"
        }
        if let name = properties?["Name"]?.propertyValue {
            title += "  Name=\(preview(name))"
        }
        if let effect = properties?["EffectName"]?.propertyValue {
            title += "  EffectName=\(preview(effect))"
        }
        lines.append(title)
        if let properties {
            for key in properties.keys.sorted() {
                lines.append("\(pad)  \(key): \(describeProperty(properties[key] ?? .null))")
            }
        }
        let known: Set<String> = ["properties", "children"]
        for key in fields.keys.sorted() where !known.contains(key) {
            lines.append("\(pad)  +\(key): \(preview(fields[key] ?? .null))")
        }
        if let children {
            for key in sortedChildKeys(children.keys) {
                let childPath = path == "/" ? "/\(key)" : "\(path)/\(key)"
                renderNode(children[key] ?? .object([:]), path: childPath, indent: indent + 1, into: &lines)
            }
        }
    }

    private static func collect(_ value: JSONValue, path: String, into lines: inout [String]) {
        guard case .object(let fields) = value else { return }
        if let properties = fields["properties"]?.objectValue {
            for key in properties.keys.sorted() {
                lines.append("\(path)/\(key)  \(describeProperty(properties[key] ?? .null))")
            }
        }
        if let children = fields["children"]?.objectValue {
            for key in sortedChildKeys(children.keys) {
                let childPath = path == "/" ? "/\(key)" : "\(path)/\(key)"
                collect(children[key] ?? .object([:]), path: childPath, into: &lines)
            }
        }
    }

    private static func describeProperty(_ value: JSONValue) -> String {
        guard case .object(let fields) = value else {
            return preview(value)
        }
        var parts: [String] = []
        if let type = fields["type"] {
            parts.append("type=\(preview(type))")
        }
        if let stored = fields["value"] {
            parts.append("value=\(preview(stored))")
        }
        for key in ["min", "max", "default", "readonly", "enabled"] {
            if let item = fields[key] {
                parts.append("\(key)=\(preview(item))")
            }
        }
        if let choices = fields["values"], case .array(let items) = choices, items.allSatisfy({ if case .string = $0 { return true }; return false }) {
            parts.append("values=\(preview(choices))")
        }
        let known: Set<String> = ["type", "value", "min", "max", "default", "readonly", "enabled", "values"]
        for key in fields.keys.sorted() where !known.contains(key) {
            parts.append("\(key)=\(preview(fields[key] ?? .null))")
        }
        return parts.joined(separator: " ")
    }

    private static func preview(_ value: JSONValue) -> String {
        let text = value.rendered()
        if text.count <= 180 { return text }
        return String(text.prefix(180)) + "…(\(text.count) chars)"
    }

    private static func sortedChildKeys(_ keys: Dictionary<String, JSONValue>.Keys) -> [String] {
        keys.sorted { lhs, rhs in
            switch (Int(lhs), Int(rhs)) {
            case let (left?, right?):
                return left < right
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs < rhs
            }
        }
    }
}

private extension JSONValue {
    var objectValue: [String: JSONValue]? {
        if case .object(let fields) = self { return fields }
        return nil
    }

    var propertyValue: JSONValue? {
        objectValue?["value"] ?? nil
    }
}
