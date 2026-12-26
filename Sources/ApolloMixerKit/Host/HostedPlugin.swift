@preconcurrency import AVFoundation
import AudioToolbox
import CPluginHost
import Foundation

/// A plugin created by the host, whatever its format.
@MainActor
public protocol HostedPlugin: AnyObject {
    /// Processing delay, in seconds.
    var latency: TimeInterval { get }
    /// All the plugin's settings, as stored in `HostPluginSlot.state`.
    var stateData: Data? { get }
    func restore(_ state: Data)
    var parameters: [any HostParameter] { get }
}

/// What the host itself needs from a plugin.
@MainActor
protocol HostedPluginEngine: HostedPlugin {
    /// Chooses the channel layout and prepares the plugin for this rate. Called again when the rate changes.
    func configure(sampleRate: Double) throws
    /// The plugin's place in a render graph; `nil` if it isn't ready to process.
    func makeStage(bypass: UnsafeMutablePointer<Bool>, slot: HostPluginSlot) -> RenderGraph.Stage?
    /// The plugin is removed. An old graph may hold it for a while longer.
    func unload()
}

/// A plugin parameter in the plugin's own units.
public protocol HostParameter: AnyObject {
    var identifier: String { get }
    var displayName: String { get }
    var address: UInt64 { get }
    var minValue: Float { get }
    var maxValue: Float { get }
    var unitName: String? { get }
    /// Options of a stepped parameter.
    var valueStrings: [String]? { get }
    var isWritable: Bool { get }
    var currentValue: Float { get }
    func apply(_ value: Float)
    /// The value as the plugin writes it, without the unit; empty if the plugin doesn't say.
    func text(for value: Float) -> String
    /// The value of the option number `index` in `valueStrings`.
    func value(ofOption index: Int) -> Float
    /// Text in the plugin's own notation ("-12 dB") → value.
    func parse(_ text: String) -> Float?
}

// MARK: - Audio Units

extension AUParameter: HostParameter {
    public var isWritable: Bool { flags.contains(.flag_IsWritable) }
    public var currentValue: Float { value }
    public func apply(_ value: Float) { setValue(value, originator: nil) }
    public func text(for value: Float) -> String {
        var copy = value
        return string(fromValue: &copy)
    }
    public func value(ofOption index: Int) -> Float { minValue + Float(index) }
    public func parse(_ text: String) -> Float? { nil }
}

@MainActor
public final class AudioUnitPlugin: HostedPluginEngine {
    public let unit: AVAudioUnit

    init(_ slot: HostPluginSlot) async throws {
        unit = try await AVAudioUnit.instantiate(with: slot.componentDescription, options: [])
    }

    public var latency: TimeInterval { unit.auAudioUnit.latency }

    public var stateData: Data? {
        guard let state = unit.auAudioUnit.fullState else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
    }

    public func restore(_ state: Data) {
        guard let state = try? PropertyListSerialization.propertyList(from: state, format: nil) as? [String: Any] else { return }
        unit.auAudioUnit.fullState = state
    }

    public var parameters: [any HostParameter] { unit.auAudioUnit.parameterTree?.allParameters ?? [] }

    func configure(sampleRate: Double) throws {
        try AudioHost.configure(unit.auAudioUnit, sampleRate: sampleRate)
    }

    func makeStage(bypass: UnsafeMutablePointer<Bool>, slot: HostPluginSlot) -> RenderGraph.Stage? {
        let au = unit.auAudioUnit
        guard au.renderResourcesAllocated else { return nil }
        let inputChannels = au.inputBusses.count > 0 ? Int(au.inputBusses[0].format.channelCount) : 0
        let outputChannels = Int(au.outputBusses[0].format.channelCount)
        return RenderGraph.Stage(unit: unit.audioUnit, hasInput: au.inputBusses.count > 0, inputChannels: max(1, inputChannels), outputChannels: max(1, min(2, outputChannels)), bypass: bypass, acceptsMIDI: slot.acceptsMIDI)
    }

    func unload() { unit.auAudioUnit.deallocateRenderResources() }
}

// MARK: - VST3 and CLAP

/// Where a VST3 or CLAP plugin is on disk.
public struct PluginBundle: Codable, Hashable, Sendable {
    public var format: PluginFormat
    public var path: String
    /// Which plugin of the bundle: a VST3 class ID or a CLAP plugin ID.
    /// `nil` — not known yet: the host picks it when it loads the bundle.
    public var classID: String?

    public init(format: PluginFormat, path: String, classID: String? = nil) {
        self.format = format
        self.path = path
        self.classID = classID
    }

    var engineFormat: APHFormat { format == .clap ? APHFormatCLAP : APHFormatVST3 }
}

/// Owns the C handle. The render graph keeps it too, so the memory outlives the last audio cycle that may use it.
final class BundleHandle: @unchecked Sendable {
    let raw: OpaquePointer
    init(_ raw: OpaquePointer) { self.raw = raw }

    deinit {
        // Plugins expect to be destroyed on the main thread.
        if Thread.isMainThread {
            aph_free(raw)
        } else {
            nonisolated(unsafe) let raw = raw
            DispatchQueue.main.async { aph_free(raw) }
        }
    }
}

/// A VST3 or CLAP plugin.
@MainActor
public final class BundlePlugin: HostedPluginEngine {
    public let bundle: PluginBundle
    let handle: BundleHandle
    private var sampleRate: Double = 48000
    private var closed = false

    /// Loads the plugin's code into the process. `bundle.classID` of the result is always set.
    init(_ bundle: PluginBundle, name: String) throws {
        var bundle = bundle
        if bundle.classID == nil {
            let classes = try Self.classes(in: bundle)
            guard let match = classes.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) ?? classes.first else {
                throw HostError(String(localized: "the file has no plugins"))
            }
            bundle.classID = match.id
        }
        var error = [CChar](repeating: 0, count: 1024)
        guard let raw = aph_create(bundle.engineFormat, bundle.path, bundle.classID, &error, error.count) else {
            throw HostError(Self.message(error))
        }
        self.bundle = bundle
        handle = BundleHandle(raw)
    }

    struct ClassInfo { var id: String, name: String, vendor: String, instrument: Bool }

    static func classes(in bundle: PluginBundle) throws -> [ClassInfo] {
        var error = [CChar](repeating: 0, count: 1024)
        var list = [APHClassInfo](repeating: APHClassInfo(), count: 256)
        let count = aph_list_classes(bundle.engineFormat, bundle.path, &list, Int32(list.count), &error, error.count)
        guard count >= 0 else { throw HostError(message(error)) }
        return list.prefix(Int(count)).map {
            ClassInfo(id: string(tuple: $0.id), name: string(tuple: $0.name), vendor: string(tuple: $0.vendor), instrument: $0.instrument)
        }
    }

    public var latency: TimeInterval { Double(aph_latency_samples(handle.raw)) / sampleRate }

    public var stateData: Data? {
        var size = 0
        guard !closed, let bytes = aph_copy_state(handle.raw, &size) else { return nil }
        defer { aph_free_state(bytes) }
        return Data(bytes: bytes, count: size)
    }

    public func restore(_ state: Data) {
        guard !closed else { return }
        state.withUnsafeBytes { buffer in
            _ = aph_set_state(handle.raw, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
        }
    }

    public var parameters: [any HostParameter] {
        guard !closed else { return [] }
        return (0..<aph_parameter_count(handle.raw)).compactMap { index in
            var info = APHParameterInfo()
            guard aph_parameter_info(handle.raw, index, &info), !info.hidden else { return nil }
            return BundleParameter(handle: handle, info: info)
        }
    }

    func configure(sampleRate: Double) throws {
        var error = [CChar](repeating: 0, count: 1024)
        guard aph_activate(handle.raw, sampleRate, Int32(RenderGraph.maxFrames), &error, error.count) else {
            throw HostError(Self.message(error))
        }
        self.sampleRate = sampleRate
    }

    func makeStage(bypass: UnsafeMutablePointer<Bool>, slot: HostPluginSlot) -> RenderGraph.Stage? {
        guard aph_is_active(handle.raw) else { return nil }
        return RenderGraph.Stage(plugin: handle, bypass: bypass)
    }

    func unload() {
        guard !closed else { return }
        closed = true
        aph_close(handle.raw)
    }

    // MARK: Editor

    /// Called when the plugin wants another editor size; returns whether the window took it.
    public var onEditorResize: ((CGSize) -> Bool)?

    /// Puts the plugin's own interface into the view. `nil` — the plugin has none.
    public func openEditor(in view: UnsafeMutableRawPointer) -> CGSize? {
        guard !closed else { return nil }
        // The plugin object outlives its editor: `closeEditor` is called before it goes away, and `unload` closes it too.
        aph_set_resize_callback(handle.raw, { context, width, height in
            guard let context else { return false }
            let plugin = Unmanaged<BundlePlugin>.fromOpaque(context).takeUnretainedValue()
            return MainActor.assumeIsolated { plugin.onEditorResize?(CGSize(width: Int(width), height: Int(height))) ?? false }
        }, Unmanaged.passUnretained(self).toOpaque())
        var width: Int32 = 0, height: Int32 = 0
        guard aph_editor_open(handle.raw, view, &width, &height) else {
            aph_set_resize_callback(handle.raw, nil, nil)
            return nil
        }
        return CGSize(width: Int(width), height: Int(height))
    }

    public func closeEditor() {
        guard !closed else { return }
        aph_editor_close(handle.raw)
        aph_set_resize_callback(handle.raw, nil, nil)
        onEditorResize = nil
    }

    public var editorResizable: Bool { !closed && aph_editor_resizable(handle.raw) }

    public func constrainEditor(_ size: CGSize) -> CGSize {
        guard !closed else { return size }
        var width = Int32(size.width), height = Int32(size.height)
        aph_editor_constrain(handle.raw, &width, &height)
        return CGSize(width: Int(width), height: Int(height))
    }

    public func setEditorSize(_ size: CGSize) {
        guard !closed else { return }
        aph_editor_set_size(handle.raw, Int32(size.width), Int32(size.height))
    }

    /// Hands the processor's meters to the editor: call it regularly while the window is open.
    public func idle() {
        guard !closed else { return }
        aph_idle(handle.raw)
    }

    // MARK: Strings

    /// An error of the C side: English text that is also the key of its translation. System messages pass as they are.
    private static func message(_ buffer: [CChar]) -> String {
        String(localized: String.LocalizationValue(string(buffer)))
    }

    nonisolated static func string(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// A fixed-size C array, which Swift sees as a tuple.
    nonisolated static func string<T>(tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

final class BundleParameter: HostParameter {
    private let handle: BundleHandle
    private let id: UInt32
    private let steps: Int
    private let low: Double
    private let high: Double
    let displayName: String
    let unitName: String?
    let isWritable: Bool
    /// More options than this are a range, not a list.
    private static let maxOptions = 64

    init(handle: BundleHandle, info: APHParameterInfo) {
        self.handle = handle
        id = info.id
        steps = Int(info.steps)
        low = info.minimum
        high = info.maximum
        displayName = BundlePlugin.string(tuple: info.name)
        unitName = BundlePlugin.string(tuple: info.unit)
        isWritable = !info.readOnly
    }

    var identifier: String { String(id) }
    var address: UInt64 { UInt64(id) }
    var minValue: Float { Float(low) }
    var maxValue: Float { Float(high) }
    var currentValue: Float { Float(aph_parameter_value(handle.raw, id)) }

    lazy var valueStrings: [String]? = {
        guard steps > 0, steps < Self.maxOptions else { return nil }
        let options = (0...steps).map { text(for: value(ofOption: $0)) }
        // Plain numbers aren't names of options.
        return options.contains("") || options.allSatisfy { Double($0) != nil } ? nil : options
    }()

    func apply(_ value: Float) {
        // The ends are exact: Float must not push the value outside the plugin's range.
        aph_set_parameter(handle.raw, id, min(max(Double(value), min(low, high)), max(low, high)))
    }

    func text(for value: Float) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard aph_parameter_text(handle.raw, id, Double(value), &buffer, buffer.count) else { return "" }
        return BundlePlugin.string(buffer)
    }

    func value(ofOption index: Int) -> Float { Float(low + (high - low) * Double(index) / Double(max(steps, 1))) }

    func parse(_ text: String) -> Float? {
        var value = 0.0
        return aph_parameter_from_text(handle.raw, id, text, &value) ? Float(value) : nil
    }
}
