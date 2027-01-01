import Foundation

public enum MixerVerb: String, Sendable, Equatable {
    case get
    case subscribe
    case unsubscribe
    case set
    case post
}

/// A text command Console → Engine.
///
/// Without a value: `verb SP path ["?" query] SP NUL` (this is how Console sends `get` / `subscribe`).
/// With a value: `verb SP path ["?" query] SP value NUL` (this is how Console sends `set` and `post`).
/// The value is JSON text: `true`, `0.5`, `"Mic"`, `{"path":...}`.
/// `func_id` is added only if the calling code passed it.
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

    /// Query key order as in Console: `context_type` before `func_id`.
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

    /// Built once: making the set is far slower than encoding, and meter polling sends hundreds of commands a second.
    private static let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }
}
