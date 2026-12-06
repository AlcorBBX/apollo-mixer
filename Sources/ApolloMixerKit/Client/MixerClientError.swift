public enum MixerClientError: Error, Equatable, Sendable, CustomStringConvertible {
    case notConnected
    case timeout
    case disconnected
    case emptyPath
    case invalidJSON(String)

    public var description: String {
        switch self {
        case .notConnected:
            return String(localized: "not connected")
        case .timeout:
            return String(localized: "no reply before the timeout")
        case .disconnected:
            return String(localized: "connection closed")
        case .emptyPath:
            return String(localized: "empty path")
        case .invalidJSON(let detail):
            return String(localized: "invalid JSON: \(detail)")
        }
    }
}
