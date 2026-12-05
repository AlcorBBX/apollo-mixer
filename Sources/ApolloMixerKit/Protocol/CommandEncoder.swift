import Foundation

public enum MixerVerb: String, Sendable, Equatable {
    case get
    case subscribe
    case unsubscribe
    case set
    case post
}

/// Текстовая команда Console → Engine.
///
/// Без значения: `verb SP path ["?" query] SP NUL` (так Console шлёт `get` / `subscribe`).
/// Со значением: `verb SP path ["?" query] SP value NUL` (так Console шлёт `set` и `post`).
/// Значение — JSON-текст: `true`, `0.5`, `"Mic"`, `{"path":...}`.
/// `func_id` добавляется только если его передал вызывающий код.
public struct MixerCommand: Sendable, Equatable {
    public var verb: MixerVerb
    public var path: String
    public var query: [String: String]
    public var value: String?

    public init(verb: MixerVerb, path: String, query: [String: String] = [:], value: String? = nil) {
        self.verb = verb
        self.path = path
        self.query = query
        self.value = value
    }

    /// Порядок ключей query как у Console: `context_type` раньше `func_id`.
    public func encodedLine() -> String {
        var line = "\(verb.rawValue) \(path)"
        if !query.isEmpty {
            let pairs = query.keys.sorted().map { key in
                "\(Self.percentEncode(key))=\(Self.percentEncode(query[key] ?? ""))"
            }
            line += "?" + pairs.joined(separator: "&")
        }
        line += " "
        if let value {
            line += value
        }
        return line
    }

    public func encodedFrame() -> Data {
        var data = Data(encodedLine().utf8)
        data.append(0)
        return data
    }

    static func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
