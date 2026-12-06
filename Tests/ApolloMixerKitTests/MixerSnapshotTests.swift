@testable import ApolloMixerKit
import Foundation
import Testing

private let in0 = "/devices/0/inputs/0"
private let in1 = "/devices/0/inputs/1"
private let in2 = "/devices/0/inputs/2"

/// Кусок зеркала Engine: аналоговый вход с преампом, ADAT без преампа, talkback, AUX и монитор.
private func sampleProperties() -> [String: JSONValue] {
    [
        in0 + "/IOType": .string("Mic"),
        in0 + "/Name": .string("ANALOG 1"),
        in0 + "/FaderLevel": .number(-6.5),
        in0 + "/FaderLevelTapered": .number(0.7),
        in0 + "/Pan": .number(0),
        in0 + "/Mute": .bool(false),
        in0 + "/Solo": .bool(false),
        in0 + "/Stereo": .bool(false),
        in0 + "/Latency": .number(0),
        in0 + "/preamps/0/Gain": .number(20),
        in0 + "/preamps/0/GainTapered": .number(0.4),
        in0 + "/preamps/0/48V": .bool(false),
        in0 + "/preamps/0/Pad": .bool(false),
        in0 + "/preamps/0/HiZ": .bool(false),
        in0 + "/preamps/0/effects/0/EffectName": .string(""),
        in0 + "/preamps/0/effects/0/Power": .bool(false),
        in0 + "/effects/0/EffectName": .string("UAD 1176LN"),
        in0 + "/effects/0/Power": .bool(true),
        in0 + "/effects/0/parameters/0/Name": .string("Input"),
        in0 + "/effects/0/parameters/0/NormalizedValue": .number(0.5),
        in0 + "/effects/0/parameters/1/Name": .string("Output"),
        in0 + "/effects/0/parameters/1/NormalizedValue": .number(0.25),
        in0 + "/effects/1/EffectName": .string(""),
        in0 + "/effects/1/Power": .bool(false),
        in0 + "/effects/5/EffectName": .string(""),
        in0 + "/sends/0/Gain": .number(-12),
        in0 + "/sends/0/Name": .string("AUX 1"),
        in0 + "/sends/0/GainTapered": .number(0.3),
        in1 + "/IOType": .string("Mic"),
        in1 + "/Stereo": .bool(false),
        in1 + "/FaderLevel": .number(0),
        in2 + "/IOType": .string("ADAT"),
        in2 + "/Stereo": .bool(true),
        in2 + "/FaderLevel": .number(-10),
        "/devices/0/inputs/20/IOType": .string("TalkbackMic"),
        "/devices/0/inputs/20/FaderLevel": .number(0),
        "/devices/0/inputs/21/FaderLevel": .number(0),
        "/devices/0/auxs/0/FaderLevel": .number(-3),
        "/devices/0/auxs/0/Name": .string("AUX 1"),
        "/devices/0/auxs/0/SendPostFader": .bool(true),
        "/devices/0/auxs/0/sends/0/Gain": .number(0),
        "/devices/0/outputs/4/CRMonitorLevel": .number(-30),
        "/devices/0/outputs/4/DimOn": .bool(false),
        "/devices/0/outputs/4/Name": .string("MONITOR"),
        "/devices/0/outputs/0/MixInSource": .string("cue"),
        "/devices/0/outputs/5/MixInSource": .string("cue1"),
        "/devices/0/inputs/0/meters/0/MeterLevel": .number(-40),
        "/SampleRate": .number(48000),
    ]
}

// MARK: - Что попадает в снимок

@Test func snapshotCapturesMixButNotNamesTaperedOrSettings() {
    let captured = SnapshotScope.capture(sampleProperties())
    for path in [
        in0 + "/FaderLevel", in0 + "/Pan", in0 + "/Mute", in0 + "/IOType", in0 + "/Stereo",
        in0 + "/preamps/0/Gain", in0 + "/preamps/0/48V", in0 + "/preamps/0/effects/0/EffectName",
        in0 + "/effects/0/EffectName", in0 + "/effects/0/Power", in0 + "/effects/0/parameters/1/NormalizedValue",
        in0 + "/effects/1/EffectName", in0 + "/sends/0/Gain",
        in2 + "/Stereo", in2 + "/FaderLevel",
        "/devices/0/auxs/0/FaderLevel", "/devices/0/auxs/0/SendPostFader", "/devices/0/auxs/0/sends/0/Gain",
        "/devices/0/outputs/4/CRMonitorLevel", "/devices/0/outputs/4/DimOn", "/devices/0/outputs/0/MixInSource",
    ] {
        #expect(captured[path] != nil, "должно быть в снимке: \(path)")
    }
    for path in [
        in0 + "/Name", in0 + "/FaderLevelTapered", in0 + "/Latency", in0 + "/preamps/0/GainTapered", in0 + "/preamps/0/HiZ",
        in0 + "/effects/0/parameters/0/Name", in0 + "/effects/5/EffectName", in0 + "/sends/0/Name", in0 + "/sends/0/GainTapered",
        in1 + "/Stereo", // правая половина пары
        "/devices/0/inputs/20/FaderLevel", "/devices/0/inputs/21/FaderLevel",
        "/devices/0/auxs/0/Name", "/devices/0/outputs/4/Name", "/devices/0/outputs/5/MixInSource",
        "/devices/0/inputs/0/meters/0/MeterLevel", "/SampleRate",
    ] {
        #expect(captured[path] == nil, "не должно быть в снимке: \(path)")
    }
    // IOType только у входов с преампом: у ADAT это тип разъёма, а не переключатель MIC/LINE.
    #expect(captured[in2 + "/IOType"] == nil)
}

@Test func snapshotRoundTripsThroughFile() throws {
    let chain = HostChainConfig(name: "Vox", inputs: [0], outputs: [4, 5], plugins: [HostPluginSlot(name: "AUDelay", vendor: "Apple", codes: [1, 2, 3], state: Data([1, 2]))])
    let snapshot = MixerSnapshot(name: "Вокал", created: Date(timeIntervalSince1970: 1_800_000_000), device: "Apollo Twin X",
                                 values: SnapshotScope.capture(sampleProperties()), host: [chain])
    let data = try snapshot.encoded()
    let decoded = try MixerSnapshot.decode(data)
    #expect(decoded == snapshot)
    #expect(decoded.values[in0 + "/Mute"] == .bool(false))
    #expect(decoded.values[in0 + "/FaderLevel"] == .number(-6.5))
    #expect(decoded.values[in0 + "/effects/0/EffectName"] == .string("UAD 1176LN"))
    // Файл читается человеком: ключи отсортированы, пути целиком.
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"\(in0)/FaderLevel\""))
}

@Test func snapshotFromNewerFormatIsRejected() throws {
    var snapshot = MixerSnapshot(name: "x", values: [:])
    snapshot.format = MixerSnapshot.currentFormat + 1
    #expect(throws: SnapshotError.self) { try MixerSnapshot.decode(try snapshot.encoded()) }
}

@Test func jsonValueCodableKeepsTypes() throws {
    let value: JSONValue = .object(["b": .bool(true), "n": .number(1), "s": .string("1"), "a": .array([.null, .number(0.5)])])
    let decoded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    #expect(decoded == value)
}

// MARK: - Разница

@Test func diffWritesOnlyChangedValuesInPhases() {
    let current = sampleProperties()
    var target = SnapshotScope.capture(current)
    target[in0 + "/FaderLevel"] = .number(-6.50001)        // в пределах допуска
    target[in0 + "/Mute"] = .bool(true)
    target[in2 + "/Stereo"] = .bool(false)
    target[in0 + "/IOType"] = .string("Line")
    target[in0 + "/effects/1/EffectName"] = .string("UAD Pultec EQP-1A")
    target[in0 + "/effects/1/parameters/0/NormalizedValue"] = .number(0.3)  // параметр нового плагина
    target[in0 + "/effects/0/parameters/1/NormalizedValue"] = .number(0.75)
    target["/devices/0/inputs/9/FaderLevel"] = .number(0)   // такой полосы нет

    let diff = SnapshotDiff.compute(current: current, target: target)
    #expect(diff.structure.map(\.path).sorted() == [in0 + "/IOType", in2 + "/Stereo"])
    #expect(diff.plugins.map(\.path) == [in0 + "/effects/1/EffectName"])
    #expect(diff.values.map(\.path) == [in0 + "/Mute"])
    #expect(diff.parameters.map(\.path) == [in0 + "/effects/0/parameters/1/NormalizedValue"])
    #expect(diff.parameters.first?.old == .number(0.25))
    #expect(diff.deferred == [in0 + "/effects/1/parameters/0/NormalizedValue"])
    #expect(diff.missing == ["/devices/0/inputs/9/FaderLevel"])
    #expect(diff.count == 5)
}

@Test func diffOfIdenticalStateIsEmpty() {
    let current = sampleProperties()
    let diff = SnapshotDiff.compute(current: current, target: SnapshotScope.capture(current))
    #expect(diff.isEmpty)
    #expect(diff.missing.isEmpty)
}

@Test func diffTreatsBoolAndNumberAlike() {
    #expect(SnapshotDiff.same(.bool(true), .number(1)))
    #expect(SnapshotDiff.same(.number(0), .bool(false)))
    #expect(!SnapshotDiff.same(.bool(true), .number(0)))
    #expect(!SnapshotDiff.same(.number(-6), .number(-6.01)))
    #expect(MixerState.wireValue("/devices/0/auxs/0/SendPostFader", .bool(true)) == .number(1))
    #expect(MixerState.wireValue(in0 + "/Mute", .bool(true)) == .bool(true))
}

@Test func effectNodeAndParameterPaths() {
    let p = in0 + "/preamps/0/effects/0/parameters/12/NormalizedValue"
    #expect(SnapshotScope.effectNode(of: p) == in0 + "/preamps/0/effects/0")
    #expect(SnapshotScope.effectNode(of: in0 + "/effects/3/EffectName") == in0 + "/effects/3")
    #expect(SnapshotScope.isParameter(p))
    #expect(SnapshotScope.parameterPath(p) == in0 + "/preamps/0/effects/0/parameters/12")
    #expect(SnapshotScope.effectNode(of: in0 + "/FaderLevel") == nil)
}

// MARK: - Пресеты

@Test func stripPresetMovesBetweenStrips() {
    let captured = SnapshotScope.capture(sampleProperties())
    let preset = StripPreset.capture(name: "Вокал", base: in0, from: captured, source: "ANALOG 1")
    #expect(preset.values["preamps/0/Gain"] == .number(20))
    #expect(preset.values["effects/0/parameters/1/NormalizedValue"] == .number(0.25))
    #expect(preset.values["IOType"] == .string("Mic"))
    // Микс и опасное в пресет полосы не входят.
    for key in ["FaderLevel", "Pan", "Mute", "Solo", "Stereo", "preamps/0/48V", "sends/0/Gain"] {
        #expect(preset.values[key] == nil, "\(key)")
    }
    #expect(preset.plugins == ["1176LN"])
    let target = preset.target(base: in1)
    #expect(target[in1 + "/effects/0/EffectName"] == .string("UAD 1176LN"))
    #expect(target.keys.allSatisfy { $0.hasPrefix(in1 + "/") })
}

@Test func pluginPresetMatchesParametersByNameWhenIndicesMoved() {
    let preset = PluginPreset(name: "Мягко", plugin: "UAD 1176LN", parameters: [
        .init(index: 0, name: "Input", normalized: 0.6),
        .init(index: 1, name: "Output", normalized: 0.4),
        .init(index: 2, name: "Gone", normalized: 1),
    ])
    let effect = in0 + "/effects/0"
    // В новой версии плагина Output переехал на 3, а на 1 — другой параметр.
    let target = preset.target(effect: effect, names: [0: "Input", 1: "Attack", 3: "Output"])
    #expect(target == [
        effect + "/parameters/0/NormalizedValue": .number(0.6),
        effect + "/parameters/3/NormalizedValue": .number(0.4),
    ])
}

@Test func presetStoreSavesAndListsByPlugin() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("apollo-presets-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PresetStore(root: root)
    try store.save(PluginPreset(name: "Мягко", plugin: "UAD 1176LN", parameters: [.init(index: 0, name: "Input", normalized: 0.5)]))
    try store.save(PluginPreset(name: "A/B: жёстко", plugin: "UAD 1176LN", parameters: []))
    try store.save(PluginPreset(name: "Воздух", plugin: "UAD Pultec EQP-1A", parameters: []))
    try store.save(StripPreset(name: "Бас", values: ["preamps/0/Gain": .number(30)]))

    #expect(store.pluginPresets(for: "UAD 1176LN").map(\.name) == ["A/B: жёстко", "Мягко"])
    #expect(store.allPluginPresets().count == 3)
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Presets/Plugins/1176LN/Мягко.json").path))
    #expect(store.stripPresets().first?.values["preamps/0/Gain"] == .number(30))
    try store.deletePluginPreset("Мягко", plugin: "UAD 1176LN")
    #expect(store.pluginPresets(for: "UAD 1176LN").map(\.name) == ["A/B: жёстко"])
}

// MARK: - История

@Test func historyCoalescesDragsButNotToggles() {
    var history = MixerHistory()
    let t = Date()
    let f = in0 + "/FaderLevelTapered"
    history.record(label: "fader", before: [f: .number(0.5)], after: [f: .number(0.55)], date: t)
    history.record(label: "fader", before: [f: .number(0.55)], after: [f: .number(0.6)], date: t.addingTimeInterval(0.1))
    history.record(label: "fader", before: [f: .number(0.6)], after: [f: .number(0.7)], date: t.addingTimeInterval(0.2))
    #expect(history.undoStack.count == 1)
    #expect(history.undoStack[0].before == [f: .number(0.5)])
    #expect(history.undoStack[0].after == [f: .number(0.7)])

    let m = in0 + "/Mute"
    history.record(label: "mute", before: [m: .bool(false)], after: [m: .bool(true)], date: t.addingTimeInterval(0.3))
    history.record(label: "mute", before: [m: .bool(true)], after: [m: .bool(false)], date: t.addingTimeInterval(0.4))
    #expect(history.undoStack.count == 3)

    // Через паузу тот же фейдер — новый шаг.
    history.record(label: "fader", before: [f: .number(0.7)], after: [f: .number(0.2)], date: t.addingTimeInterval(5))
    #expect(history.undoStack.count == 4)
}

@Test func historyGroupsAndRedo() {
    var history = MixerHistory()
    let a = in0 + "/FaderLevel", b = in0 + "/Mute"
    history.begin("Загрузка", source: .agent("claude"))
    history.record(label: "x", before: [a: .number(0)], after: [a: .number(-10)])
    history.record(label: "y", before: [b: .bool(false)], after: [b: .bool(true)])
    history.record(label: "x", before: [a: .number(-10)], after: [a: .number(-20)])
    history.end()
    #expect(history.undoStack.count == 1)
    let entry = history.undoStack[0]
    #expect(entry.label == "Загрузка")
    #expect(entry.source == .agent("claude"))
    #expect(entry.before == [a: .number(0), b: .bool(false)])
    #expect(entry.after == [a: .number(-20), b: .bool(true)])

    #expect(history.popUndo()?.label == "Загрузка")
    #expect(history.canRedo)
    #expect(history.popRedo()?.label == "Загрузка")
    // Новая запись стирает ветку повтора.
    _ = history.popUndo()
    history.record(label: "z", before: [a: .number(0)], after: [a: .number(3)])
    #expect(!history.canRedo)

    // Шаг, который ничего не изменил, не нужен.
    history.record(label: "noop", before: [b: .bool(true)], after: [b: .bool(true)])
    #expect(history.undoStack.last?.label == "z")

    history.isSuspended = true
    history.record(label: "hidden", before: [b: .bool(true)], after: [b: .bool(false)])
    #expect(history.undoStack.last?.label == "z")
}

@MainActor
@Test func replacingPluginRemembersOldParameters() {
    let mixer = MixerState()
    mixer.applyForTesting(sampleProperties())
    mixer.remember(in0 + "/effects/0/EffectName", .string("UAD Pultec EQP-1A"), source: .user)
    let entry = mixer.history.undoStack.last
    #expect(entry?.after == [in0 + "/effects/0/EffectName": .string("UAD Pultec EQP-1A")])
    #expect(entry?.before[in0 + "/effects/0/EffectName"] == .string("UAD 1176LN"))
    #expect(entry?.before[in0 + "/effects/0/parameters/1/NormalizedValue"] == .number(0.25))
    #expect(entry?.before[in0 + "/effects/0/Power"] == .bool(true))
    #expect(entry?.label == "ANALOG 1 · EffectName")

    // Общие настройки в историю не попадают.
    mixer.remember("/SampleRate", .number(96000), source: .user)
    #expect(mixer.history.undoStack.count == 1)
}

// MARK: - Сцены

@MainActor
@Test func scenesPersistAcrossManagers() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("apollo-scenes-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let mixer = MixerState()
    mixer.applyForTesting(sampleProperties())
    let sessions = SessionManager(mixer: mixer, host: nil, root: root)
    let scene = sessions.saveScene("Запись")
    #expect(scene.values[in0 + "/FaderLevel"] == .number(-6.5))
    sessions.saveScene("Запись") // та же сцена перезаписывается
    sessions.saveScene("Сведение")
    #expect(sessions.scenes.map(\.name) == ["Запись", "Сведение"])

    let reopened = SessionManager(mixer: mixer, host: nil, root: root)
    #expect(reopened.scenes.map(\.name) == ["Запись", "Сведение"])
    #expect(reopened.scene(named: "запись")?.values == scene.values)
    #expect(reopened.sessionURL("Вокал").path == root.appendingPathComponent("Sessions/Вокал.apollosession").path)
    #expect(reopened.sessionURL("/tmp/x").path == "/tmp/x.apollosession")
}
