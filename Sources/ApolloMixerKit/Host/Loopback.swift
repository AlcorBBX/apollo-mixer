import AudioToolbox
import CApolloLoopback
import CoreAudio
import Foundation

/// The loopback HAL driver (`Driver/ApolloMixerLoopback`): recordable inputs for the Stream mix and the CPU chains.
///
/// The app plays into the hidden "send" device; slot N of it comes out of the visible input device of slot N,
/// which Discord, Voice Memos or OBS pick like a microphone.
public enum LoopbackDriver {
    public static let bundleID = AL_BUNDLE_ID
    public static let driverName = AL_DRIVER_NAME
    public static let sendUID = AL_SEND_DEVICE_UID
    public static let streamUID = AL_STREAM_DEVICE_UID
    /// Every device of the driver has a UID with this prefix.
    public static let uidPrefix = AL_DEVICE_UID_PREFIX
    /// Slot 0 is the Stream mix, 1… are chains.
    public static let slotCount = Int(AL_MAX_SLOTS)
    public static let installURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/\(AL_DRIVER_NAME)")

    public static func chainUID(_ chainID: UUID) -> String { AL_DEVICE_UID_PREFIX + chainID.uuidString }

    /// A recordable input device: what goes into `slot` of the send device.
    public struct Device: Equatable, Sendable {
        public var slot: Int
        public var uid: String
        public var name: String
        public init(slot: Int, uid: String, name: String) {
            self.slot = slot
            self.uid = uid
            self.name = name
        }
    }

    public struct Status: Equatable, Sendable {
        /// The bundle is in /Library/Audio/Plug-Ins/HAL.
        public var installed = false
        /// Core Audio has loaded it: the send device exists.
        public var loaded = false
        /// The installed build differs from the one inside the app.
        public var outdated = false
        /// The app carries the driver (a bundled build, not `swift run`).
        public var bundled = false

        public var ready: Bool { loaded }
        public init() {}
    }

    /// The driver inside the app bundle: `Contents/Resources/ApolloMixerLoopback.driver`.
    public static var bundledURL: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent(driverName),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    static func build(of driver: URL) -> String? {
        let plist = driver.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return info["CFBundleVersion"] as? String
    }

    public static func status() -> Status {
        var status = Status()
        status.installed = FileManager.default.fileExists(atPath: installURL.path)
        status.loaded = deviceID(uid: sendUID) != nil
        if let bundled = bundledURL {
            status.bundled = true
            if status.installed, let have = build(of: installURL), let want = build(of: bundled) { status.outdated = have != want }
        }
        return status
    }

    /// The plug-in object in Core Audio, if the driver is loaded.
    public static func pluginID() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateBundleIDToPlugIn, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var bundle = bundleID as CFString
        var plugin = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &bundle) { qualifier in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), qualifier, &size, &plugin)
        }
        return status == noErr && plugin != kAudioObjectUnknown ? plugin : nil
    }

    /// A device by UID, hidden ones included (the send device is hidden from device lists).
    public static func deviceID(uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var string = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &string) { qualifier in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), qualifier, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    public static func sendDevice() -> AudioDeviceInfo? {
        deviceID(uid: sendUID).flatMap(AudioDevices.info)
    }

    /// Publishes exactly these input devices. The driver keeps the list across restarts.
    @discardableResult
    public static func configure(_ devices: [Device]) -> Bool {
        guard let plugin = pluginID() else { return false }
        let list: [[String: Any]] = devices.map { ["slot": $0.slot, "uid": $0.uid, "name": $0.name] }
        var config = ["devices": list] as CFPropertyList
        var address = AudioObjectPropertyAddress(mSelector: AudioObjectPropertySelector(AL_CONFIG_SELECTOR), mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(plugin, &address, 0, nil, UInt32(MemoryLayout<CFPropertyList>.size), &config) == noErr
    }

    /// Asks the send device to run at the Apollo rate, so the HAL doesn't convert. The change is asynchronous.
    static func setSampleRate(_ device: AudioObjectID, _ rate: Double) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = rate
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &value)
    }

    // MARK: - Install

    /// Copies the bundled driver into /Library/Audio/Plug-Ins/HAL and restarts Core Audio.
    /// macOS asks for an administrator password; every program's sound stops for a second or two.
    public static func install() async throws {
        guard let source = bundledURL else {
            throw HostError(String(localized: "This build doesn't carry the driver: build the app with scripts/bundle.sh"))
        }
        let destination = installURL.path
        try await runPrivileged("""
            rm -rf \(quote(destination)) && \
            cp -R \(quote(source.path)) \(quote(installURL.deletingLastPathComponent().path))/ && \
            chown -R root:wheel \(quote(destination)) && \
            \(restartCoreAudio)
            """)
    }

    public static func uninstall() async throws {
        try await runPrivileged("rm -rf \(quote(installURL.path)) && \(restartCoreAudio)")
    }

    static let restartCoreAudio = "(launchctl kickstart -k system/com.apple.audio.coreaudiod || killall coreaudiod)"

    static func quote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A shell command with the administrator password, through the standard macOS dialog.
    static func runPrivileged(_ command: String) async throws {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            let errors = Pipe()
            process.standardError = errors
            process.standardOutput = FileHandle.nullDevice
            process.terminationHandler = { process in
                if process.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    let text = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    // -128: the user pressed Cancel in the password dialog.
                    continuation.resume(throwing: HostError(text.contains("-128") ? String(localized: "Cancelled") : text))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

/// Planar ring from the Apollo audio thread (writer) to the send device's audio thread (reader).
///
/// The two devices run on different clocks: the Apollo crystal and the host clock the driver uses. The reader
/// resamples (cubic Hermite) at a ratio that it nudges to keep the fill around `target`, so the drift of a few
/// dozen ppm never adds up to a click.
final class LoopbackRing: @unchecked Sendable {
    static let capacity = 16384
    static let mask = capacity - 1

    let channels: Int
    private let storage: UnsafeMutablePointer<Float>
    /// Frames committed by the writer, ever. Atomic: the reader loads it with acquire.
    private let written = UnsafeMutablePointer<Int64>.allocate(capacity: 1)

    // Reader state: touched only by the reader thread.
    private var position: Double = 0
    private var averageFill: Double = 0
    private var synced = false
    private var waiting = false
    /// Frames of latency the reader keeps between itself and the writer.
    var target: Double = 512
    /// The current ratio (writer frames per reader frame), for the UI and tests.
    private(set) var ratio: Double = 1
    /// Writer rate / reader rate, when the two devices don't run at the same nominal rate.
    var baseRatio: Double = 1
    nonisolated(unsafe) private(set) var resyncs = 0

    init(channels: Int) {
        self.channels = channels
        storage = .allocate(capacity: channels * Self.capacity)
        storage.initialize(repeating: 0, count: channels * Self.capacity)
        written.initialize(to: 0)
    }

    deinit {
        storage.deallocate()
        written.deallocate()
    }

    // MARK: Writer

    /// Writes one channel of the next `frames` frames (not visible to the reader until `commit`). `nil` is silence.
    func write(channel: Int, from source: UnsafePointer<Float>?, gain: Float = 1, frames: Int) {
        guard channel < channels else { return }
        let base = storage + channel * Self.capacity
        let start = Int(al_atomic_load_i64(written)) & Self.mask
        var done = 0
        while done < frames {
            let index = (start + done) & Self.mask
            let run = min(frames - done, Self.capacity - index)
            if let source {
                if gain == 1 {
                    (base + index).update(from: source + done, count: run)
                } else {
                    for i in 0..<run { base[index + i] = source[done + i] * gain }
                }
            } else {
                (base + index).update(repeating: 0, count: run)
            }
            done += run
        }
    }

    /// A committed frame of one channel, by absolute frame number (tests).
    func sample(channel: Int, frame: Int64) -> Float {
        storage[channel * Self.capacity + Int(frame) & Self.mask]
    }

    var framesWritten: Int64 { al_atomic_load_i64(written) }

    func commit(frames: Int) {
        al_atomic_store_i64(written, al_atomic_load_i64(written) + Int64(frames))
    }

    // MARK: Reader

    /// Fills `frames` frames of every channel of `output` (buffers planar or interleaved, channels counted
    /// across the buffers). Underrun → silence until the writer has refilled the target.
    func read(into output: UnsafeMutableAudioBufferListPointer, frames: Int) {
        let end = Double(al_atomic_load_i64(written))
        if !synced {
            position = end - target
            averageFill = target
            synced = true
        }
        var fill = end - position
        if waiting {
            // After an underrun: silence until the writer has refilled the target, so nothing old is replayed.
            guard fill >= target else {
                silence(output)
                return
            }
            position = end - target
            averageFill = target
            fill = target
            waiting = false
        }
        averageFill += (fill - averageFill) * 0.02
        // ~2 ppm per frame of error, at most ±0.2 %: a 64-frame error is gone in about ten seconds.
        let correction = min(max((averageFill - target) * 2e-6, -2e-3), 2e-3)
        ratio = baseRatio * (1 + correction)
        let needed = Double(frames) * ratio + 4
        if fill < needed {
            // The writer stopped or stalled.
            position = end
            waiting = true
            resyncs &+= 1
            silence(output)
            return
        }
        if fill > Double(Self.capacity - 4 * frames - 8) {
            // The reader stalled: jump to the target behind the writer.
            position = end - target
            averageFill = target
            resyncs &+= 1
        }
        var first = 0
        for buffer in output {
            let width = max(1, Int(buffer.mNumberChannels))
            defer { first += width }
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self),
                  Int(buffer.mDataByteSize) >= frames * width * MemoryLayout<Float>.size else { continue }
            for offset in 0..<width {
                let channel = first + offset
                guard channel < channels else {
                    for i in 0..<frames { data[i * width + offset] = 0 }
                    continue
                }
                let base = storage + channel * Self.capacity
                var at = position
                for i in 0..<frames {
                    let whole = at.rounded(.down)
                    let t = Float(at - whole)
                    let n = Int(whole)
                    let y0 = base[(n - 1) & Self.mask], y1 = base[n & Self.mask]
                    let y2 = base[(n + 1) & Self.mask], y3 = base[(n + 2) & Self.mask]
                    let c1 = 0.5 * (y2 - y0)
                    let c2 = y0 - 2.5 * y1 + 2 * y2 - 0.5 * y3
                    let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
                    data[i * width + offset] = ((c3 * t + c2) * t + c1) * t + y1
                    at += ratio
                }
            }
        }
        position += Double(frames) * ratio
    }

    /// Next read starts again at `target` frames behind the writer.
    func resync() {
        synced = false
        waiting = false
    }

    private func silence(_ output: UnsafeMutableAudioBufferListPointer) {
        for buffer in output {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
    }
}

/// Plays a ring into a device with a plain IOProc: the driver's hidden send device (AUHAL refuses hidden devices,
/// kAudioUnitErr_InvalidPropertyValue on CurrentDevice, the HAL itself doesn't) or the speakers.
/// The HAL mixes the IOProc with other programs playing on the same device.
final class LoopbackIO: @unchecked Sendable {
    let ring: LoopbackRing
    let device: AudioDeviceInfo
    private var procID: AudioDeviceIOProcID?
    /// Peak of what was really handed to the device, for diagnostics: written by its thread, reset by the main one.
    let playedPeak = UnsafeMutablePointer<Float>.allocate(capacity: 1)

    init(device: AudioDeviceInfo, ring: LoopbackRing) {
        self.device = device
        self.ring = ring
        playedPeak.initialize(to: 0)
    }

    deinit {
        stop()
        playedPeak.deallocate()
    }

    /// `rate` is the Apollo rate the ring holds. With `matchRate` the device is asked to switch to it; if it runs at
    /// another rate, the ring resamples by the ratio of the two.
    func start(rate: Double, bufferFrames: Int, sourceBufferFrames: Int, matchRate: Bool = true) throws {
        var deviceRate = device.sampleRate
        if matchRate, deviceRate != rate {
            LoopbackDriver.setSampleRate(device.id, rate)
            // The change is asynchronous: give the driver a moment.
            for _ in 0..<20 {
                deviceRate = AudioDevices.info(device.id)?.sampleRate ?? deviceRate
                if deviceRate == rate { break }
                usleep(25_000)
            }
        }
        AudioDevices.setBufferFrames(device.id, bufferFrames)
        ring.baseRatio = deviceRate > 0 ? rate / deviceRate : 1
        // Enough for one write burst of the Apollo and one read burst of the device, plus jitter.
        // The device may have refused the size: a target below its real burst would mean endless underruns.
        let burst = max(bufferFrames, AudioDevices.info(device.id)?.bufferFrames ?? bufferFrames)
        ring.target = Double(sourceBufferFrames) + Double(burst) * max(ring.baseRatio, 1) + 128
        ring.resync()
        var procID: AudioDeviceIOProcID?
        let proc: AudioDeviceIOProc = { _, _, _, _, output, _, client in
            guard let client else { return noErr }
            let list = UnsafeMutableAudioBufferListPointer(output)
            guard let first = list.first, first.mNumberChannels > 0 else { return noErr }
            let frames = Int(first.mDataByteSize) / (Int(first.mNumberChannels) * MemoryLayout<Float>.size)
            guard frames > 0, frames <= RenderGraph.maxFrames else { return noErr }
            let io = Unmanaged<LoopbackIO>.fromOpaque(client).takeUnretainedValue()
            io.ring.read(into: list, frames: frames)
            if let data = first.mData?.assumingMemoryBound(to: Float.self) {
                io.playedPeak.pointee = max(io.playedPeak.pointee, RenderGraph.peak(data, frames * Int(first.mNumberChannels)))
            }
            return noErr
        }
        try check(AudioDeviceCreateIOProcID(device.id, proc, Unmanaged.passUnretained(self).toOpaque(), &procID), "loopback IOProc")
        self.procID = procID
        try check(AudioDeviceStart(device.id, procID), "loopback start")
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(device.id, procID)
        AudioDeviceDestroyIOProcID(device.id, procID)
        self.procID = nil
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else {
            stop()
            throw HostError("\(what): OSStatus \(status)")
        }
    }
}
