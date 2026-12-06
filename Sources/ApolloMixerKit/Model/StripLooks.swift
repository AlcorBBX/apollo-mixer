import Foundation
import Observation

/// Strip color. The Engine has no color field, so colors are stored by us:
/// `~/Library/Application Support/ApolloMixer/strips.json`, the key is the strip's Engine path.
public enum StripColor: String, CaseIterable, Codable, Sendable {
    case red, orange, yellow, green, teal, blue, purple, pink

    public var title: String {
        switch self {
        case .red: String(localized: "Red")
        case .orange: String(localized: "Orange")
        case .yellow: String(localized: "Yellow")
        case .green: String(localized: "Green")
        case .teal: String(localized: "Teal")
        case .blue: String(localized: "Blue")
        case .purple: String(localized: "Purple")
        case .pink: String(localized: "Pink")
        }
    }
}

@MainActor
@Observable
public final class StripLooks {
    public private(set) var colors: [String: StripColor] = [:]
    @ObservationIgnored private let fileURL: URL?

    /// `fileURL == nil` — in memory only (tests).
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
            // Color is a convenience: if it wasn't saved, the strip simply has no color after a restart.
        }
    }
}
