import Foundation

/// Шаг истории: какие свойства были какими до изменения и какими стали.
public struct HistoryEntry: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public var label: String
    public var date: Date
    /// Значения до изменения. Для смены плагина сюда же кладутся параметры старого плагина.
    public var before: [String: JSONValue]
    public var after: [String: JSONValue]
    /// Кто менял: человек или ИИ (имя клиента).
    public var source: WriteSource

    public static func == (lhs: HistoryEntry, rhs: HistoryEntry) -> Bool {
        lhs.id == rhs.id && lhs.before == rhs.before && lhs.after == rhs.after && lhs.label == rhs.label
    }
}

/// История отмены для всех записей в микшер — своих и ИИ.
///
/// Записи одного жеста (фейдер тянут — десятки `set`) склеиваются: если тот же набор путей меняется
/// снова в пределах `coalesceWindow`, последний шаг обновляет «после», не создавая новый.
/// Группа (`begin`/`end`) — один шаг на много записей: загрузка сессии, вызов инструмента ИИ.
public struct MixerHistory: Sendable {
    public private(set) var undoStack: [HistoryEntry] = []
    public private(set) var redoStack: [HistoryEntry] = []
    public var limit = 200
    public var coalesceWindow: TimeInterval = 1.0

    private var group: HistoryEntry?
    private var groupDepth = 0
    /// Пока применяется отмена/повтор, записи в историю не идут.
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

    /// Запоминает изменение. `before` — значения до записи (по всем путям, которые затронет запись).
    public mutating func record(label: String, before: [String: JSONValue], after: [String: JSONValue],
                                source: WriteSource = .user, date: Date = Date()) {
        guard !isSuspended, !after.isEmpty else { return }
        if groupDepth > 0, var current = group {
            for (path, value) in before where current.before[path] == nil { current.before[path] = value }
            current.after.merge(after) { _, new in new }
            group = current
            return
        }
        // Склеиваются только числа (фейдеры, ручки): два быстрых клика по MUTE — это два шага.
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
        // Шаг, который ничего не меняет (вернули фейдер на место), не нужен.
        if entry.before.allSatisfy({ SnapshotDiff.same($0.value, entry.after[$0.key]) }) && entry.after.keys.allSatisfy({ entry.before[$0] != nil }) {
            return
        }
        undoStack.append(entry)
        if undoStack.count > limit { undoStack.removeFirst(undoStack.count - limit) }
        redoStack.removeAll()
    }

    /// Снимает шаг для отмены: применить его `before`.
    public mutating func popUndo() -> HistoryEntry? {
        guard let entry = undoStack.popLast() else { return nil }
        redoStack.append(entry)
        return entry
    }

    /// Снимает шаг для повтора: применить его `after`.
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
