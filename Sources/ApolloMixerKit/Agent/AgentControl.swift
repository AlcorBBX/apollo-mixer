import Foundation
import Observation

/// Чьими руками сделано изменение. Пользовательские правки идут без журнала,
/// действия ИИ видны в приложении и пишутся в журнал.
public enum WriteSource: Sendable, Equatable {
    case user
    case agent(String)
}

/// Одна запись журнала действий ИИ.
public struct AgentAction: Identifiable, Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case done
        case refused(String)
        case failed(String)
    }

    public let id = UUID()
    public let date: Date
    public let client: String
    public let tool: String
    public let summary: String
    public var outcome: Outcome

    public init(date: Date = Date(), client: String, tool: String, summary: String, outcome: Outcome = .done) {
        self.date = date
        self.client = client
        self.tool = tool
        self.summary = summary
        self.outcome = outcome
    }
}

/// Запрос ИИ на опасное действие (48V, частота, клок), который ждёт решения человека в приложении.
public struct AgentApprovalRequest: Identifiable, Sendable {
    public let id = UUID()
    public let client: String
    public let title: String
    public let detail: String
}

/// Состояние ИИ-управления: кто подключён, что сделал, можно ли ему сейчас писать.
///
/// «Управление у ИИ» — это окно `activeWindow` после последнего вызова инструмента записи.
/// Кнопка «Забрать управление» ставит `paused`: все записи ИИ отклоняются, пока человек не вернёт доступ.
@MainActor
@Observable
public final class AgentControl {
    public enum Access: Sendable, Equatable {
        /// ИИ может читать и менять микшер.
        case allowed
        /// Человек забрал управление: ИИ только читает.
        case paused
        /// MCP-сервер выключен целиком.
        case off
    }

    public var access: Access = .allowed
    public private(set) var log: [AgentAction] = []
    public private(set) var lastClient: String?
    public private(set) var lastActivity: Date?
    public private(set) var lastWriteActivity: Date?
    /// Пути свойств, которые ИИ менял недавно: для подсветки полос.
    public private(set) var touched: [String: Date] = [:]
    public private(set) var pendingApproval: AgentApprovalRequest?
    /// Счётчик для перерисовки «активности» без таймера в каждой вьюхе.
    public private(set) var tick = 0

    public var activeWindow: TimeInterval = 8
    public var touchHighlight: TimeInterval = 2.5
    public static let logLimit = 500

    @ObservationIgnored private var approvalContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    public init() {}

    /// ИИ сейчас «держит» микшер: недавно что-то менял и доступ не отобран.
    public var isInControl: Bool {
        guard access == .allowed, let lastWriteActivity else { return false }
        return Date().timeIntervalSince(lastWriteActivity) < activeWindow
    }

    /// Недавно было любое обращение, хоть чтение.
    public var isConnected: Bool {
        guard let lastActivity else { return false }
        return Date().timeIntervalSince(lastActivity) < 120
    }

    public var lastAction: AgentAction? { log.last }

    public func wasTouched(prefix: String) -> Bool {
        let now = Date()
        return touched.contains { $0.key.hasPrefix(prefix) && now.timeIntervalSince($0.value) < touchHighlight }
    }

    // MARK: - События от MCP

    public func noteRead(client: String) {
        lastClient = client
        lastActivity = Date()
        startTicker()
    }

    /// Можно ли сейчас писать. Если нет — возвращает причину для ответа ИИ.
    public func writeRefusal() -> String? {
        switch access {
        case .allowed: return nil
        case .paused: return "Пользователь забрал управление в Apollo Mixer. Попросите вернуть доступ (кнопка «Вернуть ИИ»)."
        case .off: return "ИИ-управление выключено в Apollo Mixer."
        }
    }

    public func record(_ action: AgentAction, paths: [String] = []) {
        let now = Date()
        lastClient = action.client
        lastActivity = now
        if action.outcome == .done {
            lastWriteActivity = now
            for path in paths { touched[path] = now }
        }
        log.append(action)
        if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
        startTicker()
    }

    public func clearLog() { log.removeAll() }

    // MARK: - Управление человеком

    public func takeBack() {
        access = .paused
        lastWriteActivity = nil
        resolveApproval(false)
    }

    public func giveBack() {
        access = .allowed
    }

    // MARK: - Подтверждения

    /// Ждёт решения человека. Одновременно висит один запрос; второй сразу получает отказ.
    public func requestApproval(_ request: AgentApprovalRequest, timeout: Duration = .seconds(60)) async -> Bool {
        guard pendingApproval == nil else { return false }
        pendingApproval = request
        startTicker()
        let id = request.id
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, self.pendingApproval?.id == id else { return }
            self.resolveApproval(false)
        }
        return await withCheckedContinuation { continuation in
            approvalContinuation = continuation
        }
    }

    public func resolveApproval(_ approved: Bool) {
        pendingApproval = nil
        let continuation = approvalContinuation
        approvalContinuation = nil
        continuation?.resume(returning: approved)
    }

    /// Пока есть что показывать (активность, подсветки), раз в полсекунды дёргает `tick`,
    /// чтобы плашка и подсветки гасли сами.
    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                self.tick &+= 1
                let now = Date()
                self.touched = self.touched.filter { now.timeIntervalSince($0.value) < self.touchHighlight }
                let busy = self.isInControl || !self.touched.isEmpty || self.pendingApproval != nil || self.isConnected
                if !busy {
                    self.ticker = nil
                    return
                }
            }
        }
    }
}
