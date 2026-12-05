import Foundation
import Observation

/// Что известно о сборке, в которой мы сейчас работаем. Пишется `scripts/bundle.sh` в Info.plist.
public struct BuildInfo: Sendable, Equatable {
    public var version: String
    public var build: String
    /// Момент начала сборки. Исходник новее — значит, сборка устарела.
    public var builtAt: Date?
    /// Папка с исходниками (корень Swift-пакета), из которой собрано приложение.
    public var sourceRoot: URL?

    public init(version: String, build: String, builtAt: Date?, sourceRoot: URL?) {
        self.version = version
        self.build = build
        self.builtAt = builtAt
        self.sourceRoot = sourceRoot
    }

    public static func fromBundle(_ bundle: Bundle = .main) -> BuildInfo {
        let info = bundle.infoDictionary ?? [:]
        let stamp = (info["ApolloBuildDate"] as? String).flatMap(TimeInterval.init)
            ?? (info["ApolloBuildDate"] as? NSNumber)?.doubleValue
        return BuildInfo(
            version: info["CFBundleShortVersionString"] as? String ?? "dev",
            build: info["CFBundleVersion"] as? String ?? "0",
            builtAt: stamp.map { Date(timeIntervalSince1970: $0) },
            sourceRoot: (info["ApolloSourceRoot"] as? String).map { URL(fileURLWithPath: $0) }
        )
    }
}

/// Найденное обновление.
public struct UpdateOffer: Sendable, Equatable {
    public var title: String
    public var details: [String]
}

/// Источник обновлений. Сейчас — локальные исходники; позже сюда встанет GitHub Releases
/// (скачать подписанный .app, проверить, распаковать во временную папку — дальше тот же путь замены).
public protocol UpdateSource: Sendable {
    var name: String { get }
    func check(current: BuildInfo) async throws -> UpdateOffer?
    /// Готовит новый .app во временном месте и возвращает путь к нему. `log` получает строки прогресса.
    func prepare(current: BuildInfo, log: @escaping @Sendable (String) -> Void) async throws -> URL
}

public struct UpdateError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Обновление из исходников: файлы новее сборки → `scripts/bundle.sh release` в `build/.staging`.
public struct LocalSourceUpdater: UpdateSource {
    public let name = "Локальные исходники"
    /// Что считается исходником приложения.
    static let watched = ["Sources", "Package.swift", "Package.resolved", "scripts/bundle.sh", "VERSION"]

    public init() {}

    public func check(current: BuildInfo) async throws -> UpdateOffer? {
        guard let root = current.sourceRoot else { throw UpdateError("Сборка не знает, где исходники (нет ApolloSourceRoot). Соберите через scripts/bundle.sh.") }
        guard let builtAt = current.builtAt else { return nil }
        let changed = Self.changedFiles(root: root, since: builtAt)
        guard !changed.isEmpty else { return nil }
        let shown = changed.prefix(12).map { $0 }
        var details = shown
        if changed.count > shown.count { details.append("…и ещё \(changed.count - shown.count)") }
        return UpdateOffer(title: "Изменены исходники: \(changed.count)", details: details)
    }

    public static func changedFiles(root: URL, since date: Date) -> [String] {
        let fileManager = FileManager.default
        var result: [String] = []
        // Небольшой запас: файлы, сохранённые в ту же секунду, что и начало сборки, уже в ней.
        let threshold = date.addingTimeInterval(1)
        // /var и /private/var: перечислитель отдаёт пути без симлинков.
        let rootPath = root.resolvingSymlinksInPath().path
        for item in watched {
            let url = root.appendingPathComponent(item)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            let files: [URL]
            if isDirectory.boolValue {
                let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey], options: [.skipsHiddenFiles])
                files = (enumerator?.allObjects as? [URL]) ?? []
            } else {
                files = [url]
            }
            for file in files {
                let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true, let modified = values?.contentModificationDate, modified > threshold else { continue }
                let path = file.resolvingSymlinksInPath().path
                result.append(path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : file.lastPathComponent)
            }
        }
        return result.sorted()
    }

    public func prepare(current: BuildInfo, log: @escaping @Sendable (String) -> Void) async throws -> URL {
        guard let root = current.sourceRoot else { throw UpdateError("Неизвестна папка исходников.") }
        let staging = root.appendingPathComponent("build/.staging/ApolloMixer.app")
        try? FileManager.default.removeItem(at: staging)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [root.appendingPathComponent("scripts/bundle.sh").path, "release"]
        process.currentDirectoryURL = root
        var environment = ProcessInfo.processInfo.environment
        // У приложения из Finder короткий PATH: swift и codesign лежат в /usr/bin.
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "")
        environment["APP_OUT"] = staging.path
        process.environment = environment

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let reader = LineReader(log: log)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { reader.feed(data) }
        }

        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        pipe.fileHandleForReading.readabilityHandler = nil
        reader.flush()
        guard status == 0 else { throw UpdateError("Сборка завершилась с кодом \(status). Подробности в журнале сборки.") }
        guard FileManager.default.fileExists(atPath: staging.appendingPathComponent("Contents/MacOS/ApolloMixer").path) else {
            throw UpdateError("Сборка прошла, но \(staging.path) не появился.")
        }
        return staging
    }
}

/// Режет поток байтов на строки для журнала.
final class LineReader: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private let log: @Sendable (String) -> Void

    init(log: @escaping @Sendable (String) -> Void) { self.log = log }

    func feed(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            lines.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
            buffer = Data(buffer[buffer.index(after: newline)...])
        }
        lock.unlock()
        lines.forEach(log)
    }

    func flush() {
        lock.lock()
        let rest = buffer
        buffer.removeAll()
        lock.unlock()
        if !rest.isEmpty { log(String(decoding: rest, as: UTF8.self)) }
    }
}

/// Проверка, сборка и замена приложения. UI только показывает состояние и жмёт кнопки.
@MainActor
@Observable
public final class UpdateManager {
    public enum Phase: Equatable, Sendable {
        case idle
        case checking
        case upToDate
        case available(UpdateOffer)
        case building
        case ready(URL)
        case failed(String)
    }

    public private(set) var phase: Phase = .idle
    public private(set) var buildLog: [String] = []
    public private(set) var lastCheck: Date?
    public let current: BuildInfo
    public let source: any UpdateSource

    @ObservationIgnored private var watcher: Task<Void, Never>?

    public init(current: BuildInfo = .fromBundle(), source: any UpdateSource = LocalSourceUpdater()) {
        self.current = current
        self.source = source
    }

    public var isBusy: Bool {
        if case .building = phase { return true }
        return phase == .checking
    }

    public var offer: UpdateOffer? {
        if case .available(let offer) = phase { return offer }
        return nil
    }

    /// Фоновая проверка раз в `interval`. Во время сборки и после неё не трогает состояние.
    public func startWatching(every interval: Duration = .seconds(15)) {
        watcher?.cancel()
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check(quiet: true)
                try? await Task.sleep(for: interval)
            }
        }
    }

    public func check(quiet: Bool = false) async {
        switch phase {
        case .building, .ready: return
        default: break
        }
        if !quiet { phase = .checking }
        do {
            let offer = try await source.check(current: current)
            lastCheck = Date()
            phase = offer.map(Phase.available) ?? .upToDate
        } catch {
            phase = .failed(String(describing: error))
        }
    }

    public func build() async {
        if case .building = phase { return }
        phase = .building
        buildLog = ["▶︎ \(source.name): сборка release…"]
        do {
            let url = try await source.prepare(current: current) { line in
                Task { @MainActor [weak self] in self?.append(line) }
            }
            append("✓ Готово: \(url.path)")
            phase = .ready(url)
        } catch {
            append("✗ \(error)")
            phase = .failed(String(describing: error))
        }
    }

    private func append(_ line: String) {
        buildLog.append(line)
        if buildLog.count > 2000 { buildLog.removeFirst(buildLog.count - 2000) }
    }

    /// Запускает заменщик: он ждёт выхода приложения, ставит новый .app на место текущего и открывает его.
    /// После вызова приложение должно завершиться само (`NSApp.terminate`).
    public func installAndRelaunch(currentBundle: URL = Bundle.main.bundleURL) throws {
        guard case .ready(let staged) = phase else { throw UpdateError("Новая сборка не готова.") }
        let script = """
        PID=\(ProcessInfo.processInfo.processIdentifier)
        DEST=\(Self.shellQuote(currentBundle.path))
        NEW=\(Self.shellQuote(staged.path))
        while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
        rm -rf "$DEST.old"
        mv "$DEST" "$DEST.old" && mv "$NEW" "$DEST" && rm -rf "$DEST.old" || { [ -d "$DEST.old" ] && [ ! -d "$DEST" ] && mv "$DEST.old" "$DEST"; }
        open "$DEST"
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
