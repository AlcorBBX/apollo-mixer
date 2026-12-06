import Foundation
import Observation

/// Whose hands made the change. User edits go without a log,
/// AI actions are visible in the app and written to the log.
public enum WriteSource: Sendable, Equatable {
    case user
    case agent(String)
}

/// A single entry in the AI action log.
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

/// An AI request for a dangerous action (48V, sample rate, clock) that waits for a human decision in the app.
public struct AgentApprovalRequest: Identifiable, Sendable {
    public let id = UUID()
    public let client: String
    public let title: String
    public let detail: String
}

/// State of AI control: who is connected, what it did, whether it may write right now.
///
/// "The AI is in control" means the `activeWindow` after the last write-tool call.
/// The "Take back control" button sets `paused`: all AI writes are rejected until the person gives access back.
@MainActor
@Observable
public final class AgentControl {
    public enum Access: Sendable, Equatable {
        /// The AI can read and change the mixer.
        case allowed
        /// The person took control back: the AI only reads.
        case paused
        /// The MCP server is off entirely.
        case off
    }

    public var access: Access = .allowed
    public private(set) var log: [AgentAction] = []
    public private(set) var lastClient: String?
    public private(set) var lastActivity: Date?
    public private(set) var lastWriteActivity: Date?
    /// Property paths the AI changed recently: for strip highlighting.
    public private(set) var touched: [String: Date] = [:]
    public private(set) var pendingApproval: AgentApprovalRequest?
    /// Counter for redrawing "activity" without a timer in every view.
    public private(set) var tick = 0

    public var activeWindow: TimeInterval = 8
    public var touchHighlight: TimeInterval = 2.5
    public static let logLimit = 500

    @ObservationIgnored private var approvalContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    public init() {}

    /// The AI currently "holds" the mixer: it changed something recently and access hasn't been revoked.
    public var isInControl: Bool {
        guard access == .allowed, let lastWriteActivity else { return false }
        return Date().timeIntervalSince(lastWriteActivity) < activeWindow
    }

    /// There was any request recently, even a read.
    public var isConnected: Bool {
        guard let lastActivity else { return false }
        return Date().timeIntervalSince(lastActivity) < 120
    }

    public var lastAction: AgentAction? { log.last }

    public func wasTouched(prefix: String) -> Bool {
        let now = Date()
        return touched.contains { $0.key.hasPrefix(prefix) && now.timeIntervalSince($0.value) < touchHighlight }
    }

    // MARK: - Events from MCP

    public func noteRead(client: String) {
        lastClient = client
        lastActivity = Date()
        startTicker()
    }

    /// Whether writing is allowed right now. If not, returns the reason for the AI's reply.
    public func writeRefusal() -> String? {
        switch access {
        case .allowed: return nil
        case .paused: return "The user took control back in Apollo Mixer. Ask them to give access back (the “Give back to AI” button)."
        case .off: return "AI control is turned off in Apollo Mixer."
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

    // MARK: - Control by the person

    public func takeBack() {
        access = .paused
        lastWriteActivity = nil
        resolveApproval(false)
    }

    public func giveBack() {
        access = .allowed
    }

    // MARK: - Confirmations

    /// Waits for a human decision. Only one request is pending at a time; a second one is declined immediately.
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

    /// While there is something to show (activity, highlights), pokes `tick` twice a second
    /// so the banner and highlights fade out on their own.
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
