import Foundation

/// Итог применения снимка, пресета или шага истории.
public struct ApplyReport: Sendable, Equatable {
    public var applied = 0
    /// Записи, которые Engine отклонил: «путь: ошибка».
    public var failed: [String] = []
    /// Свойства из снимка, которых нет в этом микшере.
    public var missing = 0
    /// Сознательно пропущенное (48V без подтверждения).
    public var skipped: [String] = []
    /// Слоты, где Engine не поставил плагин (нет лицензии, не хватило DSP).
    public var pluginFailures: [String] = []
    /// Записанные пути — для подсветки в UI.
    public var paths: [String] = []

    public var isClean: Bool { failed.isEmpty && pluginFailures.isEmpty }

    public var summary: String {
        var parts = [applied == 0 ? "изменений нет" : "изменено \(applied)"]
        if !pluginFailures.isEmpty { parts.append("плагины не встали: \(pluginFailures.joined(separator: ", "))") }
        if !failed.isEmpty { parts.append("ошибок \(failed.count)") }
        if !skipped.isEmpty { parts.append("пропущено: \(skipped.joined(separator: ", "))") }
        if missing > 0 { parts.append("нет в микшере: \(missing)") }
        return parts.joined(separator: "; ")
    }
}

extension MixerState {
    /// Текущие значения всего, что входит в снимок.
    public func captureSnapshotValues() -> [String: JSONValue] {
        SnapshotScope.capture(properties.mapValues(\.value))
    }

    /// Разница между микшером и целевыми значениями (без записи).
    public func diff(to target: [String: JSONValue]) -> SnapshotDiff {
        SnapshotDiff.compute(current: properties.mapValues(\.value), target: target)
    }

    /// Приводит микшер к целевым значениям, записывая только разницу.
    ///
    /// Порядок: стерео и тип входа → смена плагинов (с ожиданием загрузки и перечитыванием слота) →
    /// второй расчёт разницы → обычные значения и параметры плагинов. Параметры нового плагина
    /// появляются только после загрузки, поэтому их разница считается заново.
    ///
    /// - Parameters:
    ///   - recordAs: подпись шага истории; `nil` — не писать в историю (сама отмена/повтор).
    ///   - allowPhantom: можно ли включать 48V. Если нет — такие записи пропускаются и попадают в `skipped`.
    public func applyValues(_ target: [String: JSONValue], recordAs historyLabel: String?, source: WriteSource = .user,
                            allowPhantom: Bool = false) async -> ApplyReport {
        var report = ApplyReport()
        guard connection == .connected else {
            report.failed.append("нет связи с Engine")
            return report
        }
        var before: [String: JSONValue] = [:]
        var after: [String: JSONValue] = [:]

        func send(_ change: SnapshotDiff.Change) async {
            if change.path.hasSuffix("/48V"), change.new.boolValue == true, !allowPhantom {
                report.skipped.append("48V \(self.historyLabel(change.path).components(separatedBy: " · ").first ?? "")")
                return
            }
            do {
                if SnapshotScope.isParameter(change.path), let normalized = change.new.doubleValue {
                    rememberOld(change, into: &before)
                    applyLocal(change.path, change.new)
                    try await session.setPluginParameter(SnapshotScope.parameterPath(change.path), normalized: normalized)
                } else {
                    rememberOld(change, into: &before)
                    applyLocal(change.path, change.new)
                    try await session.set(change.path, Self.wireValue(change.path, change.new))
                }
                after[change.path] = change.new
                report.applied += 1
                report.paths.append(change.path)
            } catch {
                report.failed.append("\(change.path): \(error)")
            }
        }

        let first = diff(to: target)
        report.missing = first.missing.count

        for change in first.structure { await send(change) }
        if !first.structure.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }

        if !first.plugins.isEmpty {
            // Параметры старых плагинов — в «до», чтобы отмена вернула их вместе с плагином.
            for change in first.plugins {
                let node = String(change.path.dropLast("/EffectName".count))
                for (key, info) in properties where key.hasPrefix(node + "/parameters/") && key.hasSuffix("/NormalizedValue") {
                    if before[key] == nil { before[key] = info.value }
                }
                if before[node + "/Power"] == nil, let power = properties[node + "/Power"]?.value { before[node + "/Power"] = power }
                await send(change)
            }
            try? await Task.sleep(for: .milliseconds(500))
            for change in first.plugins {
                let node = String(change.path.dropLast("/EffectName".count))
                try? await refresh(node)
                let loaded = string(change.path) ?? ""
                if loaded != (change.new.stringValue ?? "") {
                    report.pluginFailures.append("\(self.historyLabel(change.path).components(separatedBy: " · ").first ?? node): \(change.new.stringValue ?? "")")
                }
            }
        }

        // Второй проход: после загрузки плагинов у слотов есть параметры.
        let second = first.plugins.isEmpty && first.structure.isEmpty ? first : diff(to: target)
        if second.missing.count > report.missing { report.missing = second.missing.count }
        for change in second.values { await send(change) }
        for change in second.parameters { await send(change) }

        if let historyLabel, !after.isEmpty {
            history.begin(historyLabel, source: source)
            history.record(label: historyLabel, before: before, after: after, source: source)
            history.end()
        }
        return report
    }

    private func rememberOld(_ change: SnapshotDiff.Change, into before: inout [String: JSONValue]) {
        if before[change.path] == nil, let old = change.old { before[change.path] = old }
    }

    /// Как значение уходит в Engine. `SendPostFader` читается как bool, а пишется 0/1 — так делает Console.
    nonisolated static func wireValue(_ path: String, _ value: JSONValue) -> JSONValue {
        if path.hasSuffix("/SendPostFader"), let flag = value.boolValue { return .number(flag ? 1 : 0) }
        return value
    }

    // MARK: - Отмена и повтор

    public var canUndo: Bool { history.canUndo }
    public var canRedo: Bool { history.canRedo }
    public var undoLabel: String? { history.undoStack.last?.label }
    public var redoLabel: String? { history.redoStack.last?.label }

    /// Отменяет последний шаг: возвращает значения «до». Сама отмена в историю не пишется.
    @discardableResult
    public func undo() async -> ApplyReport? {
        guard let entry = history.popUndo() else { return nil }
        return await applyHistory(entry.before)
    }

    @discardableResult
    public func redo() async -> ApplyReport? {
        guard let entry = history.popRedo() else { return nil }
        return await applyHistory(entry.after)
    }

    private func applyHistory(_ values: [String: JSONValue]) async -> ApplyReport {
        // 48V через отмену не включается без человека: шаг «выключил 48V» отменяется явно, кнопкой.
        await applyValues(values, recordAs: nil, allowPhantom: false)
    }
}
