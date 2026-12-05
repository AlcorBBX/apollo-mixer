import ApolloMixerKit
import Foundation
import Testing

@Test func oneFrame() {
    var buffer = FrameBuffer()
    let frames = buffer.append(Data("{\"path\":\"/a\"}\0".utf8))
    #expect(frames.count == 1)
    #expect(frames[0] == Data("{\"path\":\"/a\"}".utf8))
    #expect(buffer.remainder.isEmpty)
}

@Test func severalFramesInOneChunk() {
    var buffer = FrameBuffer()
    let frames = buffer.append(Data("{\"a\":1}\0{\"b\":2}\0".utf8))
    #expect(frames.map { String(data: $0, encoding: .utf8) } == ["{\"a\":1}", "{\"b\":2}"])
    #expect(buffer.remainder.isEmpty)
}

@Test func frameSplitAcrossChunks() {
    var buffer = FrameBuffer()
    #expect(buffer.append(Data("{\"path\"".utf8)).isEmpty)
    #expect(String(data: buffer.remainder, encoding: .utf8) == "{\"path\"")
    let frames = buffer.append(Data(":\"/a\"}\0".utf8))
    #expect(frames.count == 1)
    #expect(String(data: frames[0], encoding: .utf8) == "{\"path\":\"/a\"}")
    #expect(buffer.remainder.isEmpty)
}

@Test func incompleteRemainderIsKept() {
    var buffer = FrameBuffer()
    _ = buffer.append(Data("{\"path\":\"/a\"}\0{\"path\"".utf8))
    #expect(String(data: buffer.remainder, encoding: .utf8) == "{\"path\"")
    let rest = buffer.append(Data(":1}\0".utf8))
    #expect(String(data: rest[0], encoding: .utf8) == "{\"path\":1}")
}

@Test func decodeSingleAndError() throws {
    let message = try MessageDecoder.decode(Data(#"{"path":"/Gain/value","data":46.0,"parameters":{"func_id":1}}"#.utf8))
    #expect(message.path == "/Gain/value")
    #expect(message.data == .number(46))
    #expect(message.parameters?["func_id"] == .number(1))
    #expect(message.error == nil)

    let failure = try MessageDecoder.decode(Data(#"{"path":"/ping","error":"Unable to resolve path for get."}"#.utf8))
    #expect(failure.error == "Unable to resolve path for get.")
}

@Test func decodeMulti() throws {
    let raw = #"{"path":"multi","data":[{"path":"/MeterPulse/value","data":1},{"path":"/devices/0/inputs/1/Gain/value","data":46}]}"#
    let message = try MessageDecoder.decode(Data(raw.utf8))
    #expect(message.isMulti)
    #expect(message.children.map(\.path) == ["/MeterPulse/value", "/devices/0/inputs/1/Gain/value"])
    let match = message.matching(path: "/devices/0/inputs/1/Gain/value")
    #expect(match?.data == .number(46))
}

@Test func invalidJSON() {
    #expect(throws: MessageDecodeError.self) {
        try MessageDecoder.decode(Data("not-json".utf8))
    }
}

@Test func encodeGetSubscribeUnsubscribe() {
    let get = MixerCommand(verb: .get, path: "/devices/0/inputs/1/preamps/0/GainTapered/value")
    #expect(get.encodedLine() == "get /devices/0/inputs/1/preamps/0/GainTapered/value ")
    #expect(get.encodedFrame().last == 0)
    #expect(!get.encodedLine().contains("set "))
    #expect(!get.encodedLine().contains("post "))

    let watch = MixerCommand(
        verb: .subscribe,
        path: "/devices/0/inputs/1/effects/2/controls",
        query: ["recursive": "1", "func_id": "3533"]
    )
    #expect(
        watch.encodedLine()
            == "subscribe /devices/0/inputs/1/effects/2/controls?func_id=3533&recursive=1 "
    )
    let stop = MixerCommand(
        verb: .unsubscribe,
        path: "/devices/0/inputs/1/effects/2/controls",
        query: ["func_id": "3533", "recursive": "1"]
    )
    #expect(stop.encodedLine().hasPrefix("unsubscribe "))
    #expect(!stop.encodedLine().contains("func_id=999"))
}

@Test func treeKeepsUnknownFieldsAndSortsChildren() {
    let value = JSONValue.object([
        "properties": .object([
            "Type": .object(["type": .string("input"), "value": .string("input")]),
            "Name": .object(["type": .string("string"), "value": .string("ANALOG 2")]),
            "ExtraFlag": .object(["type": .string("bool"), "value": .bool(true), "note": .string("keep")]),
        ]),
        "children": .object([
            "10": .object([:]),
            "2": .object([:]),
        ]),
        "vendor": .string("not-dropped"),
    ])
    let text = ObjectTree.render(value, rootPath: "/devices/0/inputs/1")
    #expect(text.contains("Name=\"ANALOG 2\""))
    #expect(text.contains("ExtraFlag:"))
    #expect(text.contains("note=\"keep\""))
    #expect(text.contains("+vendor: \"not-dropped\""))
    let child2 = text.range(of: "/devices/0/inputs/1/2")
    let child10 = text.range(of: "/devices/0/inputs/1/10")
    #expect(child2 != nil && child10 != nil && child2!.lowerBound < child10!.lowerBound)
}

@Test func propfilterQueryIsEncoded() {
    let command = MixerCommand(
        verb: .get,
        path: "/devices/0/inputs/1",
        query: ["recursive": "1", "propfilter": "Type,Name,Gain"]
    )
    #expect(command.encodedLine() == "get /devices/0/inputs/1?propfilter=Type%2CName%2CGain&recursive=1 ")
}

@Test func boolIsNotNumber() throws {
    let message = try MessageDecoder.decode(Data(#"{"path":"/48V/value","data":false}"#.utf8))
    #expect(message.data == .bool(false))
}
