import Foundation

/// Result of applying a snapshot, a preset or a history step.
public struct ApplyReport: Sendable, Equatable {
    public var applied = 0
    /// Writes the Engine rejected: "path: error".
    public var failed: [String] = []
    /// Properties from the snapshot that this mixer doesn't have.
    public var missing = 0
    /// Deliberately skipped (48V without confirmation).
    public var skipped: [String] = []
    /// Slots where the Engine didn't load a plugin (no license, not enough DSP).
    public var pluginFailures: [String] = []
    /// Written paths — for highlighting in the UI.
    public var paths: [String] = []

    public var isClean: Bool { failed.isEmpty && pluginFailures.isEmpty }

    public var summary: String {
        var parts = [applied == 0 ? String(localized: "no changes") : String(localized: "changed \(applied)")]
        if !pluginFailures.isEmpty { parts.append(String(localized: "plugins failed to load: \(pluginFailures.joined(separator: ", "))")) }
        if !failed.isEmpty { parts.append(String(localized: "errors: \(failed.count)")) }
        if !skipped.isEmpty { parts.append(String(localized: "skipped: \(skipped.joined(separator: ", "))")) }
        if missing > 0 { parts.append(String(localized: "not in the mixer: \(missing)")) }
        return parts.joined(separator: "; ")
    }
}

extension MixerState {
    private var userValues: [String: JSONValue] {
        properties.mapValues(\.value).merging(snapshotOverrides) { _, own in own }
    }

    /// Current values of everything that belongs in the snapshot.
    public func captureSnapshotValues() -> [String: JSONValue] {
        SnapshotScope.capture(userValues)
    }

    /// The difference between the mixer and the target values (without writing).
    public func diff(to target: [String: JSONValue]) -> SnapshotDiff {
        SnapshotDiff.compute(current: userValues, target: target)
    }

    /// Brings the mixer to the target values, writing only the difference.
    ///
    /// Order: stereo and input type → plugin swaps (waiting for the load and re-reading the slot) →
    /// a second difference computation → ordinary values and plugin parameters. A new plugin's parameters
    /// appear only after it loads, so their difference is computed again.
    ///
    /// - Parameters:
    ///   - recordAs: the history step label; `nil` — don't write to the history (the undo/redo itself).
    ///   - allowPhantom: whether 48V may be turned on. If not, such writes are skipped and land in `skipped`.
    public func applyValues(_ target: [String: JSONValue], recordAs historyLabel: String?, source: WriteSource = .user,
                            allowPhantom: Bool = false) async -> ApplyReport {
        var report = ApplyReport()
        guard connection == .connected else {
            report.failed.append(String(localized: "no connection to the Engine"))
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
            // Old plugins' parameters go into "before", so that undo restores them together with the plugin.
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

        // Second pass: after the plugins load, the slots have parameters.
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

    /// How a value goes to the Engine. `SendPostFader` is read as a bool but written as 0/1 — that's what Console does.
    nonisolated static func wireValue(_ path: String, _ value: JSONValue) -> JSONValue {
        if path.hasSuffix("/SendPostFader"), let flag = value.boolValue { return .number(flag ? 1 : 0) }
        return value
    }

    // MARK: - Undo and redo

    public var canUndo: Bool { history.canUndo }
    public var canRedo: Bool { history.canRedo }
    public var undoLabel: String? { history.undoStack.last?.label }
    public var redoLabel: String? { history.redoStack.last?.label }

    /// Undoes the last step: restores the "before" values. The undo itself isn't written to the history.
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
        // 48V isn't turned on by undo without a person: the "turned 48V off" step is undone explicitly, with a button.
        await applyValues(values, recordAs: nil, allowPhantom: false)
    }
}
