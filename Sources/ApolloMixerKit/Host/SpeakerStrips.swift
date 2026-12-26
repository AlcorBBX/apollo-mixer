import Accelerate
import Foundation
import Observation

/// Which strips are heard on the speakers.
///
/// The speakers get the finished monitor mix (`MON L/R`), so a strip can't be left out of it directly. The strips that
/// are switched off are also sent to AUX 2 (post-fader, 0 dB, the strip's pan) with its return muted, and the host
/// subtracts AUX 2 from the monitor mix (`RenderGraph.Mirror`). The monitors and headphones don't change.
/// Measured on a Twin X at 48 kHz: AUX 2 repeats the strip in the monitor mix 68 samples later, and the
/// subtraction leaves about −90 dB of it.
@MainActor
public final class SpeakerStrips {
    static let device = "/devices/0"
    static let aux = "/devices/0/auxs/1"
    static let sendID = "aux2"
    static let silence = -144.0

    /// The AUX 2 return's settings before the speakers took it over; they come back when it is released.
    public struct AuxClaim: Codable, Equatable, Sendable {
        public var mute: Bool
        public var postFader: Bool
        public var mono: Bool
    }

    struct Plan {
        var writes: [(path: String, value: JSONValue)] = []
        var claim: AuxClaim?
        var problem: String?
    }

    private let host: AudioHost
    private let mixer: MixerState
    private var pending = false
    private var watching = false

    public init(host: AudioHost, mixer: MixerState) {
        self.host = host
        self.mixer = mixer
    }

    /// Starts following the mixer: pan, mute, solo and the list of excluded strips.
    public func start() {
        guard !watching else { return }
        watching = true
        sync()
    }

    private func sync() {
        pending = false
        withObservationTracking {
            apply()
        } onChange: { [weak self] in
            Task { @MainActor in self?.schedule() }
        }
    }

    /// One pass for a burst of changes (a dragged knob, a loaded session).
    private func schedule() {
        guard !pending else { return }
        pending = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(20))
            self?.sync()
        }
    }

    private func apply() {
        let speakers = host.settings.speakers
        guard !speakers.excludedStrips.isEmpty || speakers.auxClaim != nil else {
            host.setStripCut(active: false, problem: nil)
            return
        }
        guard mixer.connection == .connected, mixer.has(Self.aux + "/Mute") else { return }
        let plan = Self.plan(mixer: mixer, excluded: speakers.excludedStrips, claim: speakers.auxClaim,
                             active: host.speakersActive, hasAuxInputs: host.auxInputs != nil)
        // The original values are remembered (on disk too) before the first write.
        if plan.claim != nil, plan.claim != speakers.auxClaim { host.updateSpeakers { $0.auxClaim = plan.claim } }
        mixer.snapshotOverrides = plan.claim.map { Self.originalValues(mixer: mixer, claim: $0) } ?? [:]
        host.setStripCut(active: plan.claim != nil, problem: plan.problem)
        for write in plan.writes { mixer.setAutomatically(write.path, write.value) }
        if plan.claim == nil, speakers.auxClaim != nil { host.updateSpeakers { $0.auxClaim = nil } }
    }

    // MARK: - Rules

    /// AUX 2 sends of all inputs, talkback and right halves of stereo pairs included.
    static func auxSends(_ mixer: MixerState) -> [(input: Int, path: String)] {
        mixer.childIndices(of: device + "/inputs").compactMap { index in
            let node = "\(device)/inputs/\(index)"
            return mixer.childIndices(of: node + "/sends")
                .first { mixer.string("\(node)/sends/\($0)/ID") == sendID }
                .map { (index, "\(node)/sends/\($0)") }
        }
    }

    /// What has to be written so that AUX 2 carries exactly the excluded strips, or is given back.
    static func plan(mixer: MixerState, excluded: [Int], claim: AuxClaim?, active: Bool, hasAuxInputs: Bool) -> Plan {
        var plan = Plan()
        let sends = auxSends(mixer)
        func put(_ path: String, _ value: JSONValue) {
            guard let old = mixer.value(path), !SnapshotDiff.same(old, value) else { return }
            plan.writes.append((path, value))
        }

        var wanted = active && !excluded.isEmpty
        if wanted {
            if !hasAuxInputs || sends.isEmpty {
                plan.problem = String(localized: "This Apollo has no AUX 2 inputs: SPK doesn't work")
            } else if mixer.childIndices(of: aux + "/effects").contains(where: { !(mixer.string("\(aux)/effects/\($0)/EffectName") ?? "").isEmpty }) {
                plan.problem = String(localized: "SPK needs AUX 2: remove its plugins")
            } else if claim == nil, sends.contains(where: { (mixer.double($0.path + "/Gain") ?? silence) > -100 }) {
                plan.problem = String(localized: "SPK needs AUX 2: turn its sends down")
            }
            wanted = plan.problem == nil
        }

        guard wanted else {
            guard let claim else { return plan }
            for send in sends {
                put(send.path + "/Gain", .number(silence))
                put(send.path + "/Pan", .number(0))
            }
            put(aux + "/MixToMono", .bool(claim.mono))
            put(aux + "/SendPostFader", .bool(claim.postFader))
            put(aux + "/Mute", .bool(claim.mute))
            return plan
        }

        plan.claim = claim ?? AuxClaim(mute: mixer.bool(aux + "/Mute"), postFader: mixer.bool(aux + "/SendPostFader"), mono: mixer.bool(aux + "/MixToMono"))
        // The return goes first: otherwise the strip would be heard twice for a moment.
        put(aux + "/Mute", .bool(true))
        put(aux + "/SendPostFader", .bool(true))
        put(aux + "/MixToMono", .bool(false))
        let visible = mixer.visibleInputs
        let soloed = visible.contains { mixer.bool("\(device)/inputs/\($0)/Solo") }
        for send in sends {
            let strip = "\(device)/inputs/\(send.input)"
            // A strip that isn't in the monitor mix must not be subtracted from it.
            let audible = !mixer.bool(strip + "/Mute") && (!soloed || mixer.bool(strip + "/Solo") || mixer.bool(strip + "/SoloSafe"))
            let on = excluded.contains(send.input) && visible.contains(send.input) && audible
            if on {
                // A stereo pair keeps its sides with the send in the centre.
                let pan = mixer.bool(strip + "/Stereo") ? 0 : mixer.double(strip + "/Pan") ?? 0
                put(send.path + "/Pan", .number(pan))
                put(send.path + "/Bypass", .bool(false))
            }
            put(send.path + "/Gain", .number(on ? 0 : silence))
        }
        return plan
    }

    /// AUX 2 as the user left it: saved sessions and scenes must not contain the borrowed state.
    static func originalValues(mixer: MixerState, claim: AuxClaim) -> [String: JSONValue] {
        var values: [String: JSONValue] = [
            aux + "/Mute": .bool(claim.mute),
            aux + "/SendPostFader": .bool(claim.postFader),
            aux + "/MixToMono": .bool(claim.mono),
        ]
        for send in auxSends(mixer) {
            values[send.path + "/Gain"] = .number(silence)
            values[send.path + "/Pan"] = .number(0)
        }
        return values
    }

    // MARK: - Alignment

    /// How many samples `aux` is behind the same sound in `mix`. `nil` when it can't be told for sure:
    /// the excluded strips are silent or something much louder plays.
    nonisolated static func estimateLag(mix: [Float], aux: [Float], maxLag: Int = RenderGraph.Mirror.maxLag) -> Int? {
        let count = min(mix.count, aux.count) - 1
        let window = count - maxLag
        guard window > 1024 else { return nil }
        // The difference of neighbouring samples flattens the spectrum: the correlation peak becomes one sample wide.
        func whiten(_ x: [Float]) -> [Float] { (0..<count).map { x[$0 + 1] - x[$0] } }
        let mixDiff = whiten(mix), auxDiff = whiten(aux)
        let mixEnergy = vDSP.sumOfSquares(mixDiff[0..<window])
        var best = (lag: 0, gain: Float(0), error: Float(0))
        var second: Float = 0
        var gains: [Float] = []
        for lag in 0..<maxLag {
            let part = auxDiff[lag..<(lag + window)]
            let energy = vDSP.sumOfSquares(part)
            guard energy > 1e-11 * Float(window) else {
                gains.append(0)
                continue
            }
            let gain = vDSP.dot(mixDiff[0..<window], part) / energy
            gains.append(gain)
            if gain > best.gain {
                let rest = max(0, mixEnergy - gain * gain * energy)
                best = (lag, gain, (rest / energy / Float(window)).squareRoot())
            }
        }
        for (lag, gain) in gains.enumerated() where lag != best.lag { second = max(second, gain) }
        guard abs(best.gain - 1) < 0.1, best.error * 6 < 0.1, second < best.gain - best.error * 6 else { return nil }
        return best.lag
    }
}
