import Foundation
import Observation

/// What is known about the build we're running in. Written by `scripts/bundle.sh` into Info.plist.
public struct BuildInfo: Sendable, Equatable {
    public var version: String
    public var build: String
    /// The moment the build started. A newer source means the build is out of date.
    public var builtAt: Date?
    /// The source folder (root of the Swift package) the app was built from.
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

/// A found update.
public struct UpdateOffer: Sendable, Equatable {
    public var title: String
    public var details: [String]
}

/// Update source. For now — local sources; later GitHub Releases will go here
/// (download the signed .app, verify, unpack into a temp folder — then the same replacement path).
public protocol UpdateSource: Sendable {
    var name: String { get }
    func check(current: BuildInfo) async throws -> UpdateOffer?
    /// Prepares a new .app in a temporary location and returns the path to it. `log` receives progress lines.
    func prepare(current: BuildInfo, log: @escaping @Sendable (String) -> Void) async throws -> URL
}

public struct UpdateError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Update from sources: files newer than the build → `scripts/bundle.sh release` into `build/.staging`.
public struct LocalSourceUpdater: UpdateSource {
    public let name = String(localized: "Local sources")
    /// What counts as the app's sources.
    static let watched = ["Sources", "Driver", "Package.swift", "Package.resolved", "scripts/bundle.sh", "VERSION"]

    public init() {}

    public func check(current: BuildInfo) async throws -> UpdateOffer? {
        guard let root = current.sourceRoot else { throw UpdateError(String(localized: "The build doesn't know where the sources are (no ApolloSourceRoot). Build via scripts/bundle.sh.")) }
        guard let builtAt = current.builtAt else { return nil }
        let changed = Self.changedFiles(root: root, since: builtAt)
        guard !changed.isEmpty else { return nil }
        let shown = changed.prefix(12).map { $0 }
        var details = shown
        if changed.count > shown.count { details.append(String(localized: "…and \(changed.count - shown.count) more")) }
        return UpdateOffer(title: String(localized: "Sources changed: \(changed.count)"), details: details)
    }

    public static func changedFiles(root: URL, since date: Date) -> [String] {
        let fileManager = FileManager.default
        var result: [String] = []
        // A small margin: files saved in the same second the build started are already in it.
        let threshold = date.addingTimeInterval(1)
        // /var and /private/var: the enumerator returns paths without symlinks.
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
        guard let root = current.sourceRoot else { throw UpdateError(String(localized: "Source folder is unknown.")) }
        let staging = root.appendingPathComponent("build/.staging/ApolloMixer.app")
        try? FileManager.default.removeItem(at: staging)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [root.appendingPathComponent("scripts/bundle.sh").path, "release"]
        process.currentDirectoryURL = root
        var environment = ProcessInfo.processInfo.environment
        // An app launched from Finder has a short PATH: swift and codesign are in /usr/bin.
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
        guard status == 0 else { throw UpdateError(String(localized: "The build finished with code \(Int(status)). See the build log for details.")) }
        guard FileManager.default.fileExists(atPath: staging.appendingPathComponent("Contents/MacOS/ApolloMixer").path) else {
            throw UpdateError(String(localized: "The build succeeded, but \(staging.path) did not appear."))
        }
        return staging
    }
}

/// Splits a byte stream into lines for the log.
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

/// Checking, building and replacing the app. The UI only shows the state and presses buttons.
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

    /// Background check once per `interval`. During and after a build it doesn't touch the state.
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
        buildLog = [String(localized: "▶︎ \(source.name): building release…")]
        do {
            let url = try await source.prepare(current: current) { line in
                Task { @MainActor [weak self] in self?.append(line) }
            }
            append(String(localized: "✓ Done: \(url.path)"))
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

    /// Starts the replacer: it waits for the app to exit, puts the new .app in place of the current one and opens it.
    /// After the call the app must terminate itself (`NSApp.terminate`).
    public func installAndRelaunch(currentBundle: URL = Bundle.main.bundleURL) throws {
        guard case .ready(let staged) = phase else { throw UpdateError(String(localized: "The new build isn't ready.")) }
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
