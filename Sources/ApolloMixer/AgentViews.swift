import ApolloMixerKit
import SwiftUI

extension Theme {
    static let ai = Color(red: 0.62, green: 0.48, blue: 1.0)
    static let aiDeep = Color(red: 0.36, green: 0.22, blue: 0.85)
}

/// Плашка под статус-баром: ИИ сейчас управляет / на паузе / ждёт подтверждения.
struct AgentBanner: View {
    @Environment(AppModel.self) private var app
    @Binding var showLog: Bool

    var body: some View {
        let agent = app.mixer.agent
        let _ = agent.tick
        if agent.access == .paused {
            bar(tint: Color(white: 0.3)) {
                Image(systemName: "hand.raised.fill")
                Text("Управление у вас. ИИ может только смотреть.")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Журнал") { showLog = true }
                Button("Вернуть ИИ") { agent.giveBack() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        } else if agent.isInControl {
            bar(tint: Theme.aiDeep) {
                PulsingSparkle()
                Text("\(agent.lastClient ?? "ИИ") управляет микшером")
                    .font(.system(size: 12, weight: .bold))
                if let action = agent.lastAction {
                    Text("· " + action.summary)
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .opacity(0.85)
                }
                Spacer()
                Button("Журнал") { showLog = true }
                Button("Забрать управление") { agent.takeBack() }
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

/// Рамка вокруг окна, пока ИИ держит управление.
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

/// Подсветка полосы, которую только что менял ИИ.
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

/// Значок ИИ в статус-баре: состояние сервера и подключения.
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
        case .stopped: return "ИИ выкл"
        case .failed: return "ИИ ошибка"
        case .running:
            if agent.access == .paused { return "ИИ пауза" }
            if agent.isInControl { return agent.lastClient ?? "ИИ" }
            if agent.isConnected { return "ИИ на связи" }
            return "ИИ готов"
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
        case .running(let port): return "MCP-сервер на 127.0.0.1:\(port). Клик — журнал действий ИИ."
        case .stopped: return "MCP-сервер выключен (Настройки → ИИ)"
        case .failed(let reason): return reason
        }
    }
}

/// Журнал действий ИИ.
struct AgentLogView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let agent = app.mixer.agent
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Действия ИИ").font(.headline)
                Spacer()
                switch agent.access {
                case .allowed:
                    Button("Забрать управление") { agent.takeBack() }
                case .paused:
                    Button("Вернуть ИИ") { agent.giveBack() }
                case .off:
                    Text("ИИ выключен").foregroundStyle(.secondary)
                }
                Button("Очистить") { agent.clearLog() }
                    .disabled(agent.log.isEmpty)
                Button("Готово") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            if agent.log.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(Theme.ai)
                    Text("ИИ пока ничего не менял.")
                    Text("Подключение: Настройки → ИИ.").font(.caption).foregroundStyle(.secondary)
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

/// Окно подтверждения опасного действия ИИ.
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
                    Text("\(request.client) просит разрешения").font(.caption).foregroundStyle(.secondary)
                    Text(request.title).font(.headline)
                }
            }
            Text(request.detail).font(.callout)
            Text("Без ответа через минуту запрос отклонится.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Отклонить") { app.mixer.agent.resolveApproval(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Разрешить") { app.mixer.agent.resolveApproval(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
