import ApolloMixerKit
import Foundation
import Testing

// MARK: - Кодирование команд записи

@Test func setFrameMatchesConsole() {
    let command = MixerCommand(
        verb: .set,
        path: "/devices/0/inputs/0/preamps/0/Pad/value",
        query: ["func_id": "3301"],
        value: "true"
    )
    #expect(command.encodedLine() == "set /devices/0/inputs/0/preamps/0/Pad/value?func_id=3301 true")
}

@Test func continuousSetPutsContextTypeFirst() {
    let command = MixerCommand(
        verb: .set,
        path: "/devices/0/inputs/0/FaderLevelTapered/value",
        query: ["func_id": "3355", "context_type": "main"],
        value: JSONValue.number(0.7085201740264893).rendered()
    )
    #expect(command.encodedLine() == "set /devices/0/inputs/0/FaderLevelTapered/value?context_type=main&func_id=3355 0.7085201740264893")
}

@Test func stringValueIsQuoted() {
    let command = MixerCommand(verb: .set, path: "/devices/0/inputs/0/IOType/value", query: ["func_id": "1"], value: JSONValue.string("Line").rendered())
    #expect(command.encodedLine() == #"set /devices/0/inputs/0/IOType/value?func_id=1 "Line""#)
}

@Test func getKeepsTrailingSpace() {
    #expect(MixerCommand(verb: .get, path: "/ping").encodedLine() == "get /ping ")
}

// MARK: - JSONValue

@Test func hugeIntegerDoesNotTrap() {
    // AppCommand.max и MeterPulse.max на корне Engine: 9.223372036854776e18.
    #expect(JSONValue.number(9.223372036854776e18).rendered() == "9.223372036854776e+18")
    #expect(JSONValue.number(49).rendered() == "49")
    #expect(JSONValue.number(-144).rendered() == "-144")
}

// MARK: - PropertyTree

@Test func flattenNodeIntoPropertyPaths() throws {
    let json = #"""
    {"properties":{"Name":{"type":"string","value":"ANALOG 1"},
                   "FaderLevel":{"type":"float","value":-4.77,"min":-144,"max":12}},
     "children":{"preamps":{"properties":{"Type":{"type":"string","value":"container"}},
                            "children":{"0":{"properties":{"Pad":{"type":"bool","value":false},
                                                           "ClipHold":{"type":"string","value":"3 SEC","values":["NONE","3 SEC"]}}}}}}}
    """#
    let node = JSONValue(jsonObject: try JSONSerialization.jsonObject(with: Data(json.utf8)))
    let flat = PropertyTree.flatten(node, at: "/devices/0/inputs/0")
    #expect(flat["/devices/0/inputs/0/Name"]?.value == .string("ANALOG 1"))
    #expect(flat["/devices/0/inputs/0/FaderLevel"]?.min == -144)
    #expect(flat["/devices/0/inputs/0/preamps/0/Pad"]?.value == .bool(false))
    #expect(flat["/devices/0/inputs/0/preamps/0/ClipHold"]?.choiceValues == [.string("NONE"), .string("3 SEC")])
}

@Test func flattenRootUsesSingleSlash() throws {
    let json = #"{"properties":{"SampleRate":{"type":"int","value":48000,"values":[{"value":44100,"string":"44.1 kHz"},{"value":48000,"string":"48 kHz"}]}}}"#
    let node = JSONValue(jsonObject: try JSONSerialization.jsonObject(with: Data(json.utf8)))
    let flat = PropertyTree.flatten(node, at: "/")
    #expect(flat["/SampleRate"]?.value == .number(48000))
    #expect(flat["/SampleRate"]?.choiceValues == [.number(44100), .number(48000)])
}

@Test func messagePathToPropertyPath() {
    #expect(PropertyTree.propertyPath(fromMessagePath: "/devices/0/inputs/0/Pad/value") == "/devices/0/inputs/0/Pad")
    #expect(PropertyTree.propertyPath(fromMessagePath: "/devices/0/inputs/0/Pad/enabled") == nil)
}

// MARK: - EngineSession на поддельном Engine

@Test func sessionSetSendsFuncIDAndContext() async throws {
    let server = MockEngine()
    let port = try server.start()
    let received = ServerCapture()
    server.onData = { received.append($0) }
    let session = EngineSession(host: "127.0.0.1", port: port, responseTimeout: .seconds(2))
    try await session.connect()

    try await session.set("/devices/0/outputs/4/Mute", .bool(true))
    try await session.set("/devices/0/inputs/0/FaderLevelTapered", .number(0.5), continuous: true)

    let first = String(decoding: try await received.nextFrame(), as: UTF8.self)
    let second = String(decoding: try await received.nextFrame(), as: UTF8.self)
    #expect(first == "set /devices/0/outputs/4/Mute/value?func_id=1 true")
    #expect(second == "set /devices/0/inputs/0/FaderLevelTapered/value?context_type=main&func_id=2 0.5")
    await session.disconnect()
    server.stop()
}

@Test func sessionPluginParameterIsWrappedInSetTouch() async throws {
    let server = MockEngine()
    let port = try server.start()
    let received = ServerCapture()
    server.onData = { received.append($0) }
    let session = EngineSession(host: "127.0.0.1", port: port)
    try await session.connect()

    let parameter = "/devices/0/inputs/1/effects/2/parameters/27"
    try await session.setPluginParameter(parameter, normalized: 0.177978515625)

    var lines: [String] = []
    for _ in 0..<3 {
        lines.append(String(decoding: try await received.nextFrame(), as: UTF8.self))
    }
    #expect(lines[0] == #"post /SetTouch?func_id=1 {"path":"/devices/0/inputs/1/effects/2/parameters/27","value":true}"#)
    #expect(lines[1] == "set /devices/0/inputs/1/effects/2/parameters/27/NormalizedValue/value 0.177978515625")
    #expect(lines[2] == #"post /SetTouch?func_id=2 {"path":"/devices/0/inputs/1/effects/2/parameters/27","value":false}"#)
    await session.disconnect()
    server.stop()
}

@Test func sessionGetResolvesInsideMultiAndEventsSeeChildren() async throws {
    let server = MockEngine()
    let port = try server.start()
    let received = ServerCapture()
    server.onData = { received.append($0) }
    let session = EngineSession(host: "127.0.0.1", port: port, responseTimeout: .seconds(2))
    try await session.connect()
    let events = await session.events()

    async let reply = session.get("/devices/0/inputs/0/preamps/0/Gain/value")
    _ = try await received.nextFrame()
    server.send(Data(#"{"path":"multi","data":[{"path":"/devices/0/inputs/0/Gain/value","data":49.0},{"path":"/devices/0/inputs/0/preamps/0/Gain/value","data":49.0}]}"#.utf8 + [0]))
    let message = try await reply
    #expect(message.data == .number(49))

    var seen: [String] = []
    for await event in events {
        if case .message(let item) = event { seen.append(item.path) }
        if seen.count == 2 { break }
    }
    #expect(seen == ["/devices/0/inputs/0/Gain/value", "/devices/0/inputs/0/preamps/0/Gain/value"])
    await session.disconnect()
    server.stop()
}

@Test func sessionGetReportsEngineError() async throws {
    let server = MockEngine()
    let port = try server.start()
    let received = ServerCapture()
    server.onData = { received.append($0) }
    let session = EngineSession(host: "127.0.0.1", port: port, responseTimeout: .seconds(2))
    try await session.connect()

    let reply = Task { try await session.get("/ping") }
    _ = try await received.nextFrame()
    server.send(Data(#"{"path":"/ping","error":"Unable to resolve path for get."}"#.utf8 + [0]))
    await #expect(throws: SessionError.engine(path: "/ping", message: "Unable to resolve path for get.")) {
        _ = try await reply.value
    }
    await session.disconnect()
    server.stop()
}
