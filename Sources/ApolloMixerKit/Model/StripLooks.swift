import Foundation
import Observation

/// Цвет полосы. В Engine поля для цвета нет, поэтому цвета хранятся у нас:
/// `~/Library/Application Support/ApolloMixer/strips.json`, ключ — путь полосы в Engine.
public enum StripColor: String, CaseIterable, Codable, Sendable {
    case red, orange, yellow, green, teal, blue, purple, pink

    public var title: String {
        switch self {
        case .red: "Красный"
        case .orange: "Оранжевый"
        case .yellow: "Жёлтый"
        case .green: "Зелёный"
        case .teal: "Бирюзовый"
        case .blue: "Синий"
        case .purple: "Фиолетовый"
        case .pink: "Розовый"
        }
    }
}

@MainActor
@Observable
public final class StripLooks {
    public private(set) var colors: [String: StripColor] = [:]
    @ObservationIgnored private let fileURL: URL?

    /// `fileURL == nil` — только в памяти (тесты).
    public init(fileURL: URL? = StripLooks.defaultURL) {
        self.fileURL = fileURL
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        colors = stored.colors
    }

    public nonisolated static var defaultURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ApolloMixer/strips.json")
    }

    public func color(of strip: String) -> StripColor? { colors[strip] }

    public func setColor(_ color: StripColor?, of strip: String) {
        guard colors[strip] != color else { return }
        colors[strip] = color
        save()
    }

    private struct Stored: Codable {
        var colors: [String: StripColor]
    }

    private func save() {
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(Stored(colors: colors)).write(to: fileURL, options: .atomic)
        } catch {
            // Цвет — удобство: не сохранился, значит после перезапуска полоса будет без цвета.
        }
    }
}
