import Foundation

/// A history step: which properties had which values before the change and which after.
public struct HistoryEntry: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public var label: String
    public var date: Date
    /// Values before the change. For a plugin swap, the old plugin's parameters are put here too.
    public var before: [String: JSONValue]
    public var after: [String: JSONValue]
    /// Who made the change: the person or the AI (client name).
    public var source: WriteSource

    public static func == (lhs: HistoryEntry, rhs: HistoryEntry) -> Bool {
        lhs.id == rhs.id && lhs.before == rhs.before && lhs.after == rhs.after && lhs.label == rhs.label
    }
}

/// Undo history for all writes into the mixer — the person's and the AI's.
///
/// Writes of a single gesture (dragging a fader produces dozens of `set`s) are coalesced: if the same set of paths changes
/// again within `coalesceWindow`, the last step updates "after" instead of creating a new one.
/// A group (`begin`/`end`) is a single step for many writes: loading a session, an AI tool call.
public struct MixerHistory: Sendable {
    public private(set) var undoStack: [HistoryEntry] = []
    public private(set) var redoStack: [HistoryEntry] = []
    public var limit = 200
    public var coalesceWindow: TimeInterval = 1.0

    private var group: HistoryEntry?
    private var groupDepth = 0
    /// While undo/redo is being applied, nothing goes into the history.
    public var isSuspended = false

    public init() {}

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public mutating func begin(_ label: String, source: WriteSource = .user, date: Date = Date()) {
        if groupDepth == 0 {
            group = HistoryEntry(label: label, date: date, before: [:], after: [:], source: source)
        }
        groupDepth += 1
    }

    public mutating func end() {
        guard groupDepth > 0 else { return }
        groupDepth -= 1
        guard groupDepth == 0, let finished = group else { return }
        group = nil
        if !finished.after.isEmpty { push(finished) }
    }

    /// Remembers a change. `before` holds the values before the write (for all paths the write will touch).
    public mutating func record(label: String, before: [String: JSONValue], after: [String: JSONValue],
                                source: WriteSource = .user, date: Date = Date()) {
        guard !isSuspended, !after.isEmpty else { return }
        if groupDepth > 0, var current = group {
            for (path, value) in before where current.before[path] == nil { current.before[path] = value }
            current.after.merge(after) { _, new in new }
            group = current
            return
        }
        // Only numbers are coalesced (faders, knobs): two quick clicks on MUTE are two steps.
        let continuous = after.values.allSatisfy { if case .number = $0 { return true } else { return false } }
        if continuous, var last = undoStack.last, last.source == source, Set(last.after.keys) == Set(after.keys),
           date.timeIntervalSince(last.date) < coalesceWindow {
            last.after = after
            last.date = date
            undoStack[undoStack.count - 1] = last
            redoStack.removeAll()
            return
        }
        push(HistoryEntry(label: label, date: date, before: before, after: after, source: source))
    }

    private mutating func push(_ entry: HistoryEntry) {
        // A step that changes nothing (the fader was put back) isn't needed.
        if entry.before.allSatisfy({ SnapshotDiff.same($0.value, entry.after[$0.key]) }) && entry.after.keys.allSatisfy({ entry.before[$0] != nil }) {
            return
        }
        undoStack.append(entry)
        if undoStack.count > limit { undoStack.removeFirst(undoStack.count - limit) }
        redoStack.removeAll()
    }

    /// Takes a step for undo: apply its `before`.
    public mutating func popUndo() -> HistoryEntry? {
        guard let entry = undoStack.popLast() else { return nil }
        redoStack.append(entry)
        return entry
    }

    /// Takes a step for redo: apply its `after`.
    public mutating func popRedo() -> HistoryEntry? {
        guard let entry = redoStack.popLast() else { return nil }
        undoStack.append(entry)
        return entry
    }

    public mutating func clear() {
        undoStack.removeAll()
        redoStack.removeAll()
    }
}
