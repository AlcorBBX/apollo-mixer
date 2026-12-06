import ApolloMixerKit
import SwiftUI

extension Theme {
    static let ai = Color(red: 0.62, green: 0.48, blue: 1.0)
    static let aiDeep = Color(red: 0.36, green: 0.22, blue: 0.85)
}

/// Banner under the status bar: the AI is in control / paused / waiting for approval.
struct AgentBanner: View {
    @Environment(AppModel.self) private var app
    @Binding var showLog: Bool

    var body: some View {
        let agent = app.mixer.agent
        let _ = agent.tick
        if agent.access == .paused {
            bar(tint: Color(white: 0.3)) {
                Image(systemName: "hand.raised.fill")
                Text("You are in control. The AI can only look.")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Log") { showLog = true }
                Button("Give back to AI") { agent.giveBack() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        } else if agent.isInControl {
            bar(tint: Theme.aiDeep) {
                PulsingSparkle()
                Text("\(agent.lastClient ?? String(localized: "AI")) is controlling the mixer")
                    .font(.system(size: 12, weight: .bold))
                if let action = agent.lastAction {
                    Text("· " + action.summary)
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .opacity(0.85)
                }
                Spacer()
                Button("Log") { showLog = true }
                Button("Take back control") { agent.takeBack() }
                    .keyboardShortcut(.escape, modifiers: [.command])
                    .buttonStyle(.borderedProminent)
                    .tint(.white.opacity(0.25))
            }
        }
    }

    private func bar<Content: View>(tint: Color, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) { content() }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .foregroundStyle(.white)
            .background(LinearGradient(colors: [tint, tint.opacity(0.75)], startPoint: .leading, endPoint: .trailing))
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}

struct PulsingSparkle: View {
    @State private var on = false
    var body: some View {
        Image(systemName: "sparkles")
            .symbolRenderingMode(.hierarchical)
            .scaleEffect(on ? 1.15 : 0.9)
            .opacity(on ? 1 : 0.6)
            .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: on)
            .onAppear { on = true }
    }
}

/// Frame around the window while the AI holds control.
struct AgentGlow: ViewModifier {
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        let agent = app.mixer.agent
        let _ = agent.tick
        content.overlay {
            RoundedRectangle(cornerRadius: 2)
                .strokeBorder(
                    LinearGradient(colors: [Theme.ai, Theme.aiDeep, Theme.ai], startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 3
                )
                .opacity(agent.isInControl ? 1 : 0)
                .animation(.easeInOut(duration: 0.4), value: agent.isInControl)
                .allowsHitTesting(false)
        }
    }
}

/// Highlight on a strip the AI has just changed.
struct AgentTouchHighlight: ViewModifier {
    @Environment(AppModel.self) private var app
    let prefix: String

    func body(content: Content) -> some View {
        let agent = app.mixer.agent
        let _ = agent.tick
        let lit = agent.wasTouched(prefix: prefix)
        content
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Theme.ai, lineWidth: lit ? 2 : 0)
                    .shadow(color: Theme.ai.opacity(lit ? 0.8 : 0), radius: 6)
                    .animation(.easeOut(duration: 0.3), value: lit)
                    .allowsHitTesting(false)
            )
    }
}

extension View {
    func agentTouch(_ prefix: String) -> some View { modifier(AgentTouchHighlight(prefix: prefix)) }
}

/// AI badge in the status bar: server and connection state.
struct AgentStatusChip: View {
    @Environment(AppModel.self) private var app
    @Binding var showLog: Bool

    var body: some View {
        let agent = app.mixer.agent
        let _ = agent.tick
        Button { showLog = true } label: {
            HStack(spacing: 5) {
                Image(systemName: agent.isInControl ? "sparkles" : "brain")
                    .foregroundStyle(color)
                Text(label)
                    .font(.system(size: 10, weight: .semibold))
            }
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Capsule().fill(Theme.well))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var label: String {
        let agent = app.mixer.agent
        switch app.server {
        case .stopped: return String(localized: "AI off")
        case .failed: return String(localized: "AI error")
        case .running:
            if agent.access == .paused { return String(localized: "AI paused") }
            if agent.isInControl { return agent.lastClient ?? String(localized: "AI") }
            if agent.isConnected { return String(localized: "AI online") }
            return String(localized: "AI ready")
        }
    }

    private var color: Color {
        let agent = app.mixer.agent
        switch app.server {
        case .stopped: return Theme.label
        case .failed: return Theme.danger
        case .running:
            if agent.access == .paused { return .orange }
            if agent.isInControl || agent.isConnected { return Theme.ai }
            return .green
        }
    }

    private var help: String {
        switch app.server {
        case .running(let port): return String(localized: "MCP server at 127.0.0.1:\(String(port)). Click for the AI action log.")
        case .stopped: return String(localized: "MCP server is off (Settings → AI)")
        case .failed(let reason): return reason
        }
    }
}

/// AI action log.
struct AgentLogView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let agent = app.mixer.agent
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("AI actions").font(.headline)
                Spacer()
                switch agent.access {
                case .allowed:
                    Button("Take back control") { agent.takeBack() }
                case .paused:
                    Button("Give back to AI") { agent.giveBack() }
                case .off:
                    Text("AI is off").foregroundStyle(.secondary)
                }
                Button("Clear") { agent.clearLog() }
                    .disabled(agent.log.isEmpty)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            if agent.log.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(Theme.ai)
                    Text("The AI hasn't changed anything yet.")
                    Text("To connect: Settings → AI.").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(agent.log.reversed()) { action in
                    HStack(alignment: .top, spacing: 8) {
                        icon(action.outcome)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(action.summary).font(.system(size: 12))
                            HStack(spacing: 6) {
                                Text(action.date, style: .time)
                                Text(action.client)
                                Text(action.tool).monospaced()
                            }
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            if let reason = reason(action.outcome) {
                                Text(reason).font(.system(size: 10)).foregroundStyle(.orange)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .frame(width: 560, height: 440)
    }

    private func icon(_ outcome: AgentAction.Outcome) -> some View {
        switch outcome {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.ai)
        case .refused: Image(systemName: "hand.raised.circle.fill").foregroundStyle(.orange)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.danger)
        }
    }

    private func reason(_ outcome: AgentAction.Outcome) -> String? {
        switch outcome {
        case .done: nil
        case .refused(let text), .failed(let text): text
        }
    }
}

/// Confirmation window for a dangerous AI action.
struct AgentApprovalSheet: View {
    @Environment(AppModel.self) private var app
    let request: AgentApprovalRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(request.client) is asking for permission").font(.caption).foregroundStyle(.secondary)
                    Text(request.title).font(.headline)
                }
            }
            Text(request.detail).font(.callout)
            Text("With no answer within a minute, the request is declined.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Decline") { app.mixer.agent.resolveApproval(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Allow") { app.mixer.agent.resolveApproval(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
