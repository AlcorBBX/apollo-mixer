import CoreAudio
import Foundation

/// A CoreAudio device with what the host needs: channels, sample rate, buffer, latencies.
public struct AudioDeviceInfo: Sendable, Equatable, Identifiable {
    public let id: AudioObjectID
    public let uid: String
    public let name: String
    public let inputChannels: [String]
    public let outputChannels: [String]
    public let sampleRate: Double
    public let bufferFrames: Int
    /// Driver latency and safety offset, in samples.
    public let inputLatency: Int
    public let outputLatency: Int

    /// Universal Audio driver (Thunderbolt or USB).
    public var isApollo: Bool { uid.hasPrefix("com_uaudio_driver") || name.hasPrefix("Universal Audio") }

    /// A device of our own loopback driver: never a place to play the chains to.
    public var isLoopback: Bool { uid.hasPrefix(LoopbackDriver.uidPrefix) }

    /// Can stand in for the Apollo when it isn't connected: has outputs and isn't the Apollo or our driver.
    public var canPlayChains: Bool { !outputChannels.isEmpty && !isApollo && !isLoopback }
}

public enum AudioDevices {
    public static func all() -> [AudioDeviceInfo] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(info)
    }

    public static func apollo() -> AudioDeviceInfo? {
        all().first { $0.isApollo && !$0.inputChannels.isEmpty && !$0.outputChannels.isEmpty }
    }

    /// UID of the system output device (System Settings → Sound → Output).
    public static func defaultOutputUID() -> String? {
        var id = AudioObjectID(kAudioObjectUnknown)
        guard get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return string(id, kAudioDevicePropertyDeviceUID)
    }

    public static func info(_ id: AudioObjectID) -> AudioDeviceInfo? {
        let name = string(id, kAudioObjectPropertyName) ?? "?"
        let uid = string(id, kAudioDevicePropertyDeviceUID) ?? ""
        let inputs = channelNames(id, scope: kAudioObjectPropertyScopeInput)
        let outputs = channelNames(id, scope: kAudioObjectPropertyScopeOutput)
        var rate: Float64 = 0
        _ = get(id, kAudioDevicePropertyNominalSampleRate, &rate)
        var frames: UInt32 = 0
        _ = get(id, kAudioDevicePropertyBufferFrameSize, &frames)
        return AudioDeviceInfo(
            id: id, uid: uid, name: name,
            inputChannels: inputs, outputChannels: outputs,
            sampleRate: rate, bufferFrames: Int(frames),
            inputLatency: latency(id, scope: kAudioObjectPropertyScopeInput),
            outputLatency: latency(id, scope: kAudioObjectPropertyScopeOutput)
        )
    }

    /// I/O buffer size. In the HAL this is a per-process setting: other programs don't see it.
    @discardableResult
    public static func setBufferFrames(_ id: AudioObjectID, _ frames: Int) -> Bool {
        var value = UInt32(frames)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    /// The device's own output volume (what the volume keys change when it is the system output), 0…1.
    /// `nil` when the device has no such control.
    public static func outputVolume(_ id: AudioObjectID) -> Double? {
        guard let element = volumeElements(id).first else { return nil }
        var address = volumeAddress(element)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return Double(value)
    }

    public static func setOutputVolume(_ id: AudioObjectID, _ volume: Double) {
        for element in volumeElements(id) {
            var address = volumeAddress(element)
            var value = Float32(min(max(volume, 0), 1))
            AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        }
    }

    private static func volumeAddress(_ element: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
    }

    /// The main control, or one per channel (some USB devices).
    private static func volumeElements(_ id: AudioObjectID) -> [UInt32] {
        let settable = [kAudioObjectPropertyElementMain, 1, 2].filter { element in
            var address = volumeAddress(element)
            var settable: DarwinBoolean = false
            return AudioObjectHasProperty(id, &address) && AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
        }
        return settable.first == kAudioObjectPropertyElementMain ? [kAudioObjectPropertyElementMain] : settable
    }

    public static func bufferRange(_ id: AudioObjectID) -> ClosedRange<Int> {
        var range = AudioValueRange()
        guard get(id, kAudioDevicePropertyBufferFrameSizeRange, &range) == noErr else { return 32...1024 }
        return Int(range.mMinimum)...Int(range.mMaximum)
    }

    // MARK: - Internals

    static func channelNames(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> [String] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let count = list.reduce(0) { $0 + Int($1.mNumberChannels) }
        guard count > 0 else { return [] }
        return (1...count).map { channel in
            let name = string(id, kAudioObjectPropertyElementName, scope: scope, element: UInt32(channel)) ?? ""
            return name.isEmpty ? "\(channel)" : name
        }
    }

    static func latency(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var latency: UInt32 = 0
        var safety: UInt32 = 0
        _ = get(id, kAudioDevicePropertyLatency, &latency, scope: scope)
        _ = get(id, kAudioDevicePropertySafetyOffset, &safety, scope: scope)
        return Int(latency + safety)
    }

    static func get<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, element: UInt32 = kAudioObjectPropertyElementMain) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
