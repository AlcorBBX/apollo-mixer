public enum MixerClientError: Error, Equatable, Sendable, CustomStringConvertible {
    case notConnected
    case timeout
    case disconnected
    case emptyPath
    case invalidJSON(String)

    public var description: String {
        switch self {
        case .notConnected:
            return "нет соединения"
        case .timeout:
            return "нет ответа до таймаута"
        case .disconnected:
            return "соединение закрыто"
        case .emptyPath:
            return "пустой путь"
        case .invalidJSON(let detail):
            return "некорректный JSON: \(detail)"
        }
    }
}
