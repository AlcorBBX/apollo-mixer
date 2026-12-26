import AVFoundation
import Foundation
import Observation

public enum PluginFormat: String, Sendable, CaseIterable, Codable {
    /// A UAD plugin that the Engine loads into the Apollo DSP.
    case uad = "UAD"
    case au = "AU"
    case vst3 = "VST3"
    case vst = "VST"
    case clap = "CLAP"
}

/// Information about a UAD plugin from `/plugins/N` in the Engine.
public struct UADPluginInfo: Sendable, Hashable, Codable {
    public var engineIndex: Int
    /// The exact name for writing to `effects/S/EffectName`.
    public var engineName: String
    public var unison: Bool
    public var authorized: Bool
    public var demoing: Bool
    public var demoAvailable: Bool
    public var demoDaysRemaining: Int
    public var status: String

    /// Whether it can be put into an Apollo slot right now without running into the license.
    public var isUsable: Bool { authorized || demoing }

    public var licenseText: String {
        if authorized { return String(localized: "owned") }
        if demoing { return String(localized: "demo, days left: \(demoDaysRemaining)") }
        if demoAvailable { return String(localized: "demo can be started") }
        return status.isEmpty ? String(localized: "no license") : status
    }
}

public struct PluginEntry: Identifiable, Sendable, Hashable, Codable {
    public var id: String
    public var name: String
    public var vendor: String
    public var format: PluginFormat
    public var category: String?
    public var version: String?
    public var path: String?
    public var uad: UADPluginInfo?
    /// For AU: type, subtype, manufacturer — the host creates the plugin from them.
    public var componentCodes: [UInt32]?
    /// For VST3/CLAP: which plugin of the bundle, if the scan could tell (`PluginBundle.classID`).
    public var classID: String?
    /// For VST3/CLAP: an instrument, as far as the scan could tell without loading the plugin.
    var bundleIsInstrument = false

    /// For VST3/CLAP: what the CPU host loads.
    public var bundle: PluginBundle? {
        guard format == .vst3 || format == .clap, let path else { return nil }
        return PluginBundle(format: format, path: path, classID: classID)
    }

    /// An effect (processes sound), not an instrument or a MIDI processor.
    public var isAudioEffect: Bool {
        if bundle != nil { return !bundleIsInstrument }
        guard let type = componentCodes?.first else { return false }
        return type == kAudioUnitType_Effect || type == kAudioUnitType_MusicEffect
    }
    /// An instrument, played by a MIDI chain.
    public var isInstrument: Bool {
        bundleIsInstrument || componentCodes?.first == kAudioUnitType_MusicDevice
    }

    /// UAD plugins in other formats: they have the Apollo slots.
    public var isUniversalAudio: Bool {
        vendor.hasPrefix("Universal Audio") || (path?.contains("/Universal Audio/") ?? false)
    }
    /// A ready-made search string: lowercase, without diacritics. Computed once at creation,
    /// otherwise every keystroke in the search re-joined and lowercased 1000+ strings.
    public private(set) var searchKey: String = ""

    public init(id: String, name: String, vendor: String, format: PluginFormat, category: String? = nil, version: String? = nil, path: String? = nil, uad: UADPluginInfo? = nil) {
        self.id = id
        self.name = name
        self.vendor = vendor
        self.format = format
        self.category = category
        self.version = version
        self.path = path
        self.uad = uad
        searchKey = Self.fold([name, vendor, format.rawValue, category ?? "", uad?.engineName ?? ""].joined(separator: " "))
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
    }

    /// Only UAD runs on the Apollo DSP. Third-party plugins run on the computer's CPU, in the app's own host.
    public var runsOnApolloDSP: Bool { format == .uad }

    public func matches(_ query: String) -> Bool {
        matches(words: Self.queryWords(query))
    }

    /// The query words are already normalized by `queryWords`: so they're computed once per search, not per entry.
    public func matches(words: [String]) -> Bool {
        words.allSatisfy { searchKey.contains($0) }
    }

    public static func queryWords(_ query: String) -> [String] {
        fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

/// Scanners. They load nothing into the process: they only read Info.plist, moduleinfo.json and the AU registry.
public enum PluginScanner {
    public static var standardFolders: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [URL(fileURLWithPath: "/Library/Audio/Plug-Ins"), home.appendingPathComponent("Library/Audio/Plug-Ins")]
    }

    /// UAD from the reply to `get /plugins?recursive=1`.
    public static func uadEntries(from node: JSONValue) -> [PluginEntry] {
        guard case .object(let root) = node, case .object(let children)? = root["children"] else { return [] }
        var result: [PluginEntry] = []
        for (key, child) in children {
            guard let index = Int(key), case .object(let fields) = child, case .object(let props)? = fields["properties"] else { continue }
            func value(_ name: String) -> JSONValue? {
                if case .object(let meta)? = props[name] { return meta["value"] }
                return nil
            }
            guard let engineName = value("Name")?.stringValue, !engineName.isEmpty else { continue }
            let info = UADPluginInfo(
                engineIndex: index,
                engineName: engineName,
                unison: value("Unison")?.boolValue ?? false,
                authorized: value("Authorized")?.boolValue ?? false,
                demoing: value("Demoing")?.boolValue ?? false,
                demoAvailable: value("DemoAvailable")?.boolValue ?? false,
                demoDaysRemaining: Int(value("DemoDaysRemaining")?.doubleValue ?? 0),
                status: value("Status")?.stringValue ?? ""
            )
            let display = engineName.hasPrefix("UAD ") ? String(engineName.dropFirst(4)) : engineName
            result.append(PluginEntry(
                id: "uad:\(engineName)",
                name: display,
                vendor: "Universal Audio",
                format: .uad,
                category: value("Categories")?.stringValue,
                uad: info
            ))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Audio Units from the system registry: the same as Logic and FL Studio see, including AUv3 from apps.
    public static func audioUnits() -> [PluginEntry] {
        let manager = AVAudioUnitComponentManager.shared()
        let components = manager.components(matching: AudioComponentDescription())
        var seen = Set<String>()
        var result: [PluginEntry] = []
        for component in components {
            let description = component.audioComponentDescription
            let id = "au:\(fourCC(description.componentType)):\(fourCC(description.componentSubType)):\(fourCC(description.componentManufacturer))"
            guard seen.insert(id).inserted else { continue }
            // System converters, outputs and mixers aren't plugins.
            let skipTypes: Set<OSType> = [kAudioUnitType_Output, kAudioUnitType_FormatConverter, kAudioUnitType_Mixer, kAudioUnitType_Panner, kAudioUnitType_OfflineEffect]
            if skipTypes.contains(description.componentType) { continue }
            var entry = PluginEntry(
                id: id,
                name: component.name,
                vendor: component.manufacturerName,
                format: .au,
                category: component.typeName,
                version: component.versionString,
                path: component.componentURL?.path
            )
            entry.componentCodes = [description.componentType, description.componentSubType, description.componentManufacturer]
            result.append(entry)
        }
        return result
    }

    /// VST3, VST2 and CLAP by folders. Nested folders too: many vendors put plugins in a subfolder.
    public static func bundles(in folders: [URL] = standardFolders) -> [PluginEntry] {
        let fileManager = FileManager.default
        var result: [PluginEntry] = []
        var seenPaths = Set<String>()
        let kinds: [(folder: String, ext: String, format: PluginFormat)] = [("VST3", "vst3", .vst3), ("VST", "vst", .vst), ("CLAP", "clap", .clap)]
        for base in folders {
            for kind in kinds {
                let folder = base.appendingPathComponent(kind.folder)
                guard let enumerator = fileManager.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { continue }
                for case let url as URL in enumerator where url.pathExtension.lowercased() == kind.ext {
                    enumerator.skipDescendants()
                    let resolved = url.resolvingSymlinksInPath().path
                    guard seenPaths.insert(resolved).inserted else { continue }
                    result += entries(forBundle: url, format: kind.format)
                }
            }
        }
        return result
    }

    /// One entry per plugin of the bundle: a few vendors pack many VST3 plugins into one file.
    /// Only moduleinfo.json tells that without loading the code; without it the bundle is one entry.
    static func entries(forBundle url: URL, format: PluginFormat) -> [PluginEntry] {
        let classes = format == .vst3 ? vst3Classes(url) : []
        guard classes.count > 1 else {
            var single = entry(forBundle: url, format: format)
            single.classID = classes.first?.id
            single.bundleIsInstrument = single.category?.hasPrefix("Instrument") ?? false
            return [single]
        }
        let shared = entry(forBundle: url, format: format)
        return classes.map { item in
            var result = PluginEntry(id: "\(shared.id)#\(item.id)", name: item.name, vendor: item.vendor ?? shared.vendor, format: format,
                                     category: item.category, version: shared.version, path: shared.path)
            result.classID = item.id
            result.bundleIsInstrument = item.category.hasPrefix("Instrument")
            return result
        }
    }

    /// Many VST3 and CLAP plugins don't say what they are until they are loaded. The Audio Unit of the same plugin does.
    static func markInstruments(_ entries: [PluginEntry]) -> [PluginEntry] {
        let instruments = Set(entries.filter { $0.format == .au && $0.isInstrument }.map { PluginEntry.fold($0.name) })
        return entries.map { entry in
            guard entry.bundle != nil, entry.category == nil, instruments.contains(PluginEntry.fold(entry.name)) else { return entry }
            var marked = entry
            marked.bundleIsInstrument = true
            return marked
        }
    }

    static func entry(forBundle url: URL, format: PluginFormat) -> PluginEntry {
        let plist = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        let fileName = url.deletingPathExtension().lastPathComponent
        var name = (plist["CFBundleDisplayName"] as? String) ?? (plist["CFBundleName"] as? String) ?? fileName
        if name.isEmpty { name = fileName }
        var vendor: String?
        var category: String?
        if format == .vst3, let module = vst3ModuleInfo(url) {
            vendor = module.vendor
            category = module.category
        }
        if vendor == nil, let copyright = plist["NSHumanReadableCopyright"] as? String {
            vendor = vendorFromCopyright(copyright)
        }
        if vendor == nil, let identifier = plist["CFBundleIdentifier"] as? String {
            vendor = vendorFromBundleID(identifier)
        }
        return PluginEntry(
            id: "\(format.rawValue.lowercased()):\(url.path)",
            name: name,
            vendor: vendor ?? "—",
            format: format,
            category: category,
            version: plist["CFBundleShortVersionString"] as? String,
            path: url.path
        )
    }

    /// `Contents/Resources/moduleinfo.json` from VST3 SDK 3.7+: it has the vendor and subcategories without loading the plugin.
    static func vst3ModuleInfo(_ url: URL) -> (vendor: String?, category: String?)? {
        guard let object = moduleInfo(url) else { return nil }
        let factory = object["Factory Info"] as? [String: Any]
        let classes = object["Classes"] as? [[String: Any]] ?? []
        let audio = classes.first { ($0["Category"] as? String) == "Audio Module Class" }
        let sub = (audio?["Sub Categories"] as? [String])?.joined(separator: "|")
        let vendor = (audio?["Vendor"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (factory?["Vendor"] as? String)
        return (vendor, sub)
    }

    static func vst3Classes(_ url: URL) -> [(id: String, name: String, vendor: String?, category: String)] {
        let classes = moduleInfo(url)?["Classes"] as? [[String: Any]] ?? []
        return classes.compactMap { item in
            guard item["Category"] as? String == "Audio Module Class", let id = item["CID"] as? String, let name = item["Name"] as? String else { return nil }
            let vendor = (item["Vendor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return (id, name, vendor, (item["Sub Categories"] as? [String])?.joined(separator: "|") ?? "")
        }
    }

    private static func moduleInfo(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Resources/moduleinfo.json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed, .json5Allowed]) as? [String: Any]
    }

    static func vendorFromCopyright(_ text: String) -> String? {
        var cleaned = text
        for token in ["Copyright", "copyright", "(c)", "(C)", "©", "All rights reserved.", "All rights reserved", "Inc.", "GmbH", "Ltd.", "LLC", "AB"] {
            cleaned = cleaned.replacingOccurrences(of: token, with: " ")
        }
        cleaned = cleaned.replacingOccurrences(of: #"\b\d{4}(\s*[-–]\s*\d{4})?\b"#, with: " ", options: .regularExpression)
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " ,.").union(.whitespacesAndNewlines))
        cleaned = cleaned.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard cleaned.count >= 2, cleaned.count <= 40 else { return nil }
        return cleaned
    }

    static func vendorFromBundleID(_ identifier: String) -> String? {
        let parts = identifier.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        let name = String(parts[1])
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    static func fourCC(_ code: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            return String(decoding: bytes, as: UTF8.self)
        }
        return String(format: "%08x", code)
    }
}

/// All plugins on the computer: UAD from the Engine and third-party ones from the system folders.
@MainActor
@Observable
public final class PluginCatalog {
    public private(set) var entries: [PluginEntry] = []
    public private(set) var isScanning = false
    public private(set) var lastScan: Date?
    public private(set) var lastError: String?

    public init() {}

    public var uad: [PluginEntry] { entries.filter { $0.format == .uad } }

    func setEntriesForTesting(_ list: [PluginEntry]) { publish(list) }

    private func publish(_ list: [PluginEntry]) {
        entries = list
        formatCounts = Dictionary(grouping: list, by: \.format).mapValues(\.count)
    }

    /// Counters by format, computed during scanning.
    public private(set) var formatCounts: [PluginFormat: Int] = [:]

    public func counts() -> [PluginFormat: Int] { formatCounts }

    public func search(_ query: String = "", formats: Set<PluginFormat>? = nil, usableOnly: Bool = false, unisonOnly: Bool = false) -> [PluginEntry] {
        let words = PluginEntry.queryWords(query)
        return entries.filter { entry in
            if let formats, !formats.contains(entry.format) { return false }
            if usableOnly, let uad = entry.uad, !uad.isUsable { return false }
            if unisonOnly, entry.uad?.unison != true { return false }
            return entry.matches(words: words)
        }
    }

    /// A UAD plugin by name: the exact Engine name, the name without "UAD ", then a single partial match.
    public func uadPlugin(named query: String) -> PluginEntry? {
        let lower = query.lowercased().trimmingCharacters(in: .whitespaces)
        let list = uad
        if let exact = list.first(where: { $0.uad?.engineName.lowercased() == lower || $0.name.lowercased() == lower }) { return exact }
        let partial = list.filter { $0.matches(lower) }
        let usable = partial.filter { $0.uad?.isUsable == true }
        if usable.count == 1 { return usable[0] }
        return partial.count == 1 ? partial[0] : nil
    }

    public func scan(session: EngineSession?) async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        lastError = nil

        var found: [PluginEntry] = []
        if let session {
            do {
                let message = try await session.get("/plugins", query: [
                    "recursive": "1",
                    "propfilter": "Name,Categories,Unison,Authorized,Demoing,DemoAvailable,DemoDaysRemaining,Status",
                ])
                if let data = message.data { found += PluginScanner.uadEntries(from: data) }
            } catch {
                lastError = "UAD: \(error)"
            }
        }
        let thirdParty = await Task.detached(priority: .utility) {
            PluginScanner.markInstruments(PluginScanner.audioUnits() + PluginScanner.bundles())
        }.value
        found += thirdParty.sorted {
            ($0.vendor, $0.name).0.localizedCaseInsensitiveCompare($1.vendor) == .orderedAscending
                || ($0.vendor == $1.vendor && $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending)
        }
        publish(found)
        lastScan = Date()
    }
}
