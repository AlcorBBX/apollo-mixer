import Foundation

public struct EngineMessage: Sendable, Equatable {
    public var path: String
    public var data: JSONValue?
    public var parameters: [String: JSONValue]?
    public var error: String?
    public var children: [EngineMessage]
    public var rawText: String

    public var isMulti: Bool { path == "multi" }

    public init(
        path: String,
        data: JSONValue? = nil,
        parameters: [String: JSONValue]? = nil,
        error: String? = nil,
        children: [EngineMessage] = [],
        rawText: String
    ) {
        self.path = path
        self.data = data
        self.parameters = parameters
        self.error = error
        self.children = children
        self.rawText = rawText
    }

    /// Request path match: the object itself or a `multi` element.
    public func matching(path requested: String) -> EngineMessage? {
        if path == requested {
            return self
        }
        if isMulti {
            return children.first { $0.path == requested }
        }
        return nil
    }
}

public enum MessageDecodeError: Error, Equatable, Sendable {
    case empty
    case invalidUTF8
    case invalidJSON(String)
    case missingPath
    case invalidMulti
}

public enum MessageDecoder {
    public static func decode(_ frame: Data) throws -> EngineMessage {
        guard !frame.isEmpty else { throw MessageDecodeError.empty }
        guard let text = String(data: frame, encoding: .utf8) else {
            throw MessageDecodeError.invalidUTF8
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: frame, options: [.fragmentsAllowed])
        } catch {
            throw MessageDecodeError.invalidJSON(error.localizedDescription)
        }
        guard let fields = object as? [String: Any] else {
            throw MessageDecodeError.invalidJSON("the reply root is not an object")
        }
        guard let path = fields["path"] as? String else {
            throw MessageDecodeError.missingPath
        }

        let data = fields["data"].map(JSONValue.init(jsonObject:))
        let errorText = fields["error"] as? String
        let parameters = (fields["parameters"] as? [String: Any]).map {
            $0.mapValues(JSONValue.init(jsonObject:))
        }

        var children: [EngineMessage] = []
        if path == "multi" {
            guard let items = fields["data"] as? [Any] else {
                throw MessageDecodeError.invalidMulti
            }
            for item in items {
                guard let itemFields = item as? [String: Any],
                      let itemPath = itemFields["path"] as? String
                else {
                    throw MessageDecodeError.invalidMulti
                }
                let itemData = try JSONSerialization.data(withJSONObject: itemFields, options: [.sortedKeys])
                let itemText = String(data: itemData, encoding: .utf8) ?? ""
                children.append(
                    EngineMessage(
                        path: itemPath,
                        data: itemFields["data"].map(JSONValue.init(jsonObject:)),
                        parameters: (itemFields["parameters"] as? [String: Any]).map {
                            $0.mapValues(JSONValue.init(jsonObject:))
                        },
                        error: itemFields["error"] as? String,
                        rawText: itemText
                    )
                )
            }
        }

        return EngineMessage(
            path: path,
            data: path == "multi" ? nil : data,
            parameters: parameters,
            error: errorText,
            children: children,
            rawText: text
        )
    }
}
