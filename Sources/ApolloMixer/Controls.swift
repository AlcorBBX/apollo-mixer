import AppKit
import ApolloMixerKit
import SwiftUI

enum Theme {
    static let panel = Color(white: 0.16)
    static let strip = Color(white: 0.21)
    static let well = Color(white: 0.11)
    static let label = Color(white: 0.62)
    static let text = Color(white: 0.92)
    static let accent = Color(red: 0.98, green: 0.72, blue: 0.24)
    static let danger = Color(red: 0.92, green: 0.30, blue: 0.26)
    static let solo = Color(red: 0.98, green: 0.84, blue: 0.25)
    static let power = Color(red: 0.35, green: 0.78, blue: 0.95)
}

/// Keeps the knob from sending more than ~25 commands per second. The last value always goes out.
@MainActor
final class SendThrottle {
    private var last = Date.distantPast
    private let interval: TimeInterval

    init(hz: Double = 25) { interval = 1 / hz }

    func allow() -> Bool {
        let now = Date()
        guard now.timeIntervalSince(last) >= interval else { return false }
        last = now
        return true
    }

    func reset() { last = .distantPast }
}

struct ChipToggle: View {
    let title: String
    let isOn: Bool
    var tint: Color = Theme.accent
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 2)
                .frame(maxWidth: .infinity, minHeight: 20)
                .foregroundStyle(isOn ? Color.black : Theme.text)
                .background(RoundedRectangle(cornerRadius: 4).fill(isOn ? tint : Theme.well))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

/// Rotary knob: value 0…1, vertical drag, double-click — `resetValue`.
struct Knob: View {
    let value: Double
    var size: CGFloat = 44
    var tint: Color = Theme.accent
    var bipolar = false
    var resetValue: Double?
    /// Start and end of a gesture: for plugin parameters this is SetTouch true/false.
    var onBegin: (() -> Void)?
    var onEnd: (() -> Void)?
    let onChange: (Double) -> Void

    @State private var dragStart: Double?
    @State private var local: Double?
    @State private var throttle = SendThrottle()

    private var shown: Double { local ?? value }

    var body: some View {
        ZStack {
            Circle().fill(Theme.well)
            Circle()
                .trim(from: 0, to: 0.75)
                .stroke(Color.white.opacity(0.08), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(135))
                .padding(3)
            arc
                .stroke(tint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(135))
                .padding(3)
            Capsule()
                .fill(Theme.text)
                .frame(width: 2, height: size * 0.3)
                .offset(y: -size * 0.18)
                .rotationEffect(.degrees(-135 + 270 * shown))
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    let start = dragStart ?? value
                    if dragStart == nil {
                        dragStart = start
                        onBegin?()
                    }
                    let fine = NSEvent.modifierFlags.contains(.option) ? 0.2 : 1.0
                    let next = min(1, max(0, start - Double(drag.translation.height) / 200 * fine))
                    local = next
                    if throttle.allow() { onChange(next) }
                }
                .onEnded { drag in
                    // ⌥-click without movement resets to default (⌥ with movement is fine adjustment).
                    if let resetValue, isOptionClick(drag) {
                        onChange(resetValue)
                    } else if let local {
                        onChange(local)
                    }
                    if dragStart != nil { onEnd?() }
                    dragStart = nil
                    local = nil
                    throttle.reset()
                }
        )
        .onTapGesture(count: 2) {
            if let resetValue {
                onBegin?()
                onChange(resetValue)
                onEnd?()
            }
        }
    }

    private var arc: some Shape {
        let total = 0.75
        if bipolar {
            let center = 0.5 * total
            let point = shown * total
            return Circle().trim(from: min(center, point), to: max(center, point))
        }
        return Circle().trim(from: 0, to: shown * total)
    }
}

/// Vertical fader 0…1.
struct VerticalFader: View {
    let value: Double
    var resetValue: Double?
    let onChange: (Double) -> Void

    @State private var local: Double?
    @State private var dragStart: Double?
    @State private var throttle = SendThrottle()

    var body: some View {
        GeometryReader { geo in
            let travel = max(1, geo.size.height - 24)
            let shown = local ?? value
            ZStack(alignment: .top) {
                Capsule()
                    .fill(Theme.well)
                    .frame(width: 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                RoundedRectangle(cornerRadius: 3)
                    .fill(LinearGradient(colors: [Color(white: 0.85), Color(white: 0.55)], startPoint: .top, endPoint: .bottom))
                    .overlay(Rectangle().fill(Color.black.opacity(0.6)).frame(height: 1))
                    .frame(width: 30, height: 24)
                    .offset(y: (1 - shown) * travel)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    // Relative movement, as in Console: a click doesn't move the fader, Option is fine adjustment.
                    .onChanged { drag in
                        let start = dragStart ?? value
                        if dragStart == nil { dragStart = start }
                        let fine = NSEvent.modifierFlags.contains(.option) ? 0.2 : 1.0
                        let next = min(1, max(0, start - Double(drag.translation.height / travel) * fine))
                        local = next
                        if throttle.allow() { onChange(next) }
                    }
                    .onEnded { drag in
                        if let resetValue, isOptionClick(drag) {
                            onChange(resetValue)
                        } else if let local {
                            onChange(local)
                        }
                        local = nil
                        dragStart = nil
                        throttle.reset()
                    }
            )
            .onTapGesture(count: 2) {
                if let resetValue { onChange(resetValue) }
            }
        }
    }
}

/// Meter bar: level, held peak and Clip. Engine meter range: −77…0 dBFS.
struct MeterBar: View {
    @Environment(MixerState.self) private var mixer
    let meterPath: String

    var body: some View {
        let meters = mixer.meters
        let level = meters.shownLevel(meterPath + "/MeterLevel")
        let peak = meters.shownLevel(meterPath + "/MeterPeakLevel")
        let clip = meters.shownClip(meterPath + "/MeterClip")
        VStack(spacing: 2) {
            Rectangle()
                .fill(clip ? Theme.danger : Theme.well)
                .frame(height: 4)
            GeometryReader { geo in
                let h = geo.size.height
                ZStack(alignment: .bottom) {
                    Rectangle().fill(Theme.well)
                    Rectangle()
                        .fill(LinearGradient(
                            stops: [
                                .init(color: .green, location: 0),
                                .init(color: .green, location: 0.7),
                                .init(color: .yellow, location: 0.88),
                                .init(color: .red, location: 1),
                            ],
                            startPoint: .bottom, endPoint: .top))
                        .mask(alignment: .bottom) {
                            Rectangle().frame(height: h * Self.fraction(level))
                        }
                    Rectangle()
                        .fill(Color.white.opacity(0.85))
                        .frame(height: 1)
                        .offset(y: -h * Self.fraction(peak))
                        .opacity(peak > -76 ? 1 : 0)
                }
            }
        }
        .frame(width: 6)
    }

    static func fraction(_ db: Double) -> Double {
        min(1, max(0, (db + 77) / 77))
    }
}

/// Click with ⌥ without dragging.
@MainActor
func isOptionClick(_ drag: DragGesture.Value) -> Bool {
    NSEvent.modifierFlags.contains(.option) && abs(drag.translation.width) < 2 && abs(drag.translation.height) < 2
}

/// An editable value label: double-click or ⌘-click → input field,
/// Return commits, Esc cancels. `parse` receives the number the user typed.
struct EditableValue: View {
    let text: String
    var font: Font = .system(size: 11, weight: .medium).monospacedDigit()
    var help = String(localized: "Double-click or ⌘-click to enter a value")
    let commit: (Double) -> Void

    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        if editing {
            TextField("", text: $draft)
                .textFieldStyle(.plain)
                .font(font)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(Theme.well))
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Theme.accent.opacity(0.7)))
                .frame(maxWidth: 70)
                .focused($focused)
                .onAppear { focused = true }
                .onSubmit {
                    if let value = parseNumber(draft) { commit(value) }
                    editing = false
                }
                .onExitCommand { editing = false }
                .onChange(of: focused) { _, now in if !now { editing = false } }
        } else {
            Text(text)
                .font(font)
                .foregroundStyle(Theme.text)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { begin() }
                .simultaneousGesture(TapGesture().modifiers(.command).onEnded { begin() })
                .help(help)
        }
    }

    private func begin() {
        draft = text.replacingOccurrences(of: " dB", with: "").replacingOccurrences(of: "−∞", with: "-inf")
        editing = true
    }
}

/// "−12,5", "-12.5 dB", "+3", "-inf" → number. "-inf" is the minimum (−1000; the caller will clamp it to the range).
func parseNumber(_ text: String) -> Double? {
    var cleaned = text.lowercased()
        .replacingOccurrences(of: "−", with: "-")
        .replacingOccurrences(of: ",", with: ".")
        .replacingOccurrences(of: "db", with: "")
        .trimmingCharacters(in: .whitespaces)
    if cleaned.hasPrefix("+") { cleaned.removeFirst() }
    if cleaned == "-inf" || cleaned == "-∞" { return -1000 }
    return Double(cleaned)
}

func formatDB(_ value: Double?) -> String {
    guard let value else { return "—" }
    if value <= -95.5 { return "−∞" }
    return String(format: "%.1f", value).replacingOccurrences(of: "-", with: "−")
}

struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(Theme.label)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
