@testable import ApolloMixerKit
import Foundation
import Testing

// MARK: - HTTP

@Test func httpParserWaitsForFullBodyAndKeepsRest() {
    var buffer = Data("POST /mcp HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nabc".utf8)
    guard case .incomplete = HTTPServer.parse(&buffer) else { Issue.record("expected incomplete"); return }
    buffer.append(Data("deGET".utf8))
    guard case .request(let request) = HTTPServer.parse(&buffer) else { Issue.record("expected a request"); return }
    #expect(request.method == "POST")
    #expect(request.path == "/mcp")
    #expect(request.header("Content-Length") == "5")
    #expect(String(decoding: request.body, as: UTF8.self) == "abcde")
    #expect(String(decoding: buffer, as: UTF8.self) == "GET")
}

// MARK: - MCP JSON-RPC

@MainActor
private func makeServer() -> MCPServer {
    let server = MCPServer(version: "9.9")
    server.register(MCPTool(
        name: "echo", title: "Echo", description: "Returns the arguments",
        inputSchema: .object(["type": .string("object")]), readOnly: true
    ) { args, client in
        .object(["client": .string(client), "args": .object(args)])
    })
    server.register(MCPTool(
        name: "fail", title: "Fail", description: "Error", inputSchema: .object([:]), readOnly: false
    ) { _, _ in throw ToolError("not allowed") })
    return server
}

private func json(_ text: String) throws -> JSONValue {
    JSONValue(jsonObject: try JSONSerialization.jsonObject(with: Data(text.utf8)))
}

@MainActor
@Test func mcpInitializeNegotiatesVersionAndNamesClient() async throws {
    let server = makeServer()
    let (reply, session) = await server.handleMessage(try json(#"""
    {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"claude-code","version":"2"},"capabilities":{}}}
    """#), sessionID: nil)
    guard case .object(let fields)? = reply, case .object(let result)? = fields["result"] else { Issue.record("no result"); return }
    #expect(result["protocolVersion"] == .string("2025-03-26"))
    #expect(session != nil)

    // A client that identified itself at initialize is visible in tool calls via Mcp-Session-Id.
    let (call, _) = await server.handleMessage(try json(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"a":1}}}"#), sessionID: session)
    guard case .object(let callFields)? = call, case .object(let callResult)? = callFields["result"],
          case .object(let structured)? = callResult["structuredContent"] else { Issue.record("no structuredContent"); return }
    #expect(structured["client"] == .string("Claude Code"))
    #expect(callResult["isError"] == .bool(false))
}

@MainActor
@Test func mcpUnknownVersionFallsBackToLatest() async throws {
    let server = makeServer()
    let (reply, _) = await server.handleMessage(try json(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#), sessionID: nil)
    guard case .object(let fields)? = reply, case .object(let result)? = fields["result"] else { Issue.record("no result"); return }
    #expect(result["protocolVersion"] == .string(MCPServer.supportedVersions[0]))
}

@MainActor
@Test func mcpToolsListAndErrors() async throws {
    let server = makeServer()
    let (list, _) = await server.handleMessage(try json(#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#), sessionID: nil)
    guard case .object(let fields)? = list, case .object(let result)? = fields["result"], case .array(let tools)? = result["tools"] else {
        Issue.record("no tools"); return
    }
    #expect(tools.count == 2)

    let (failed, _) = await server.handleMessage(try json(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"fail"}}"#), sessionID: nil)
    guard case .object(let failFields)? = failed, case .object(let failResult)? = failFields["result"] else { Issue.record("no result"); return }
    #expect(failResult["isError"] == .bool(true))

    let (notification, _) = await server.handleMessage(try json(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#), sessionID: nil)
    #expect(notification == nil)

    let (unknown, _) = await server.handleMessage(try json(#"{"jsonrpc":"2.0","id":5,"method":"nope"}"#), sessionID: nil)
    guard case .object(let unknownFields)? = unknown, case .object(let error)? = unknownFields["error"] else { Issue.record("no error"); return }
    #expect(error["code"] == .number(-32601))
}

@MainActor
@Test func mcpRejectsForeignOrigin() async {
    let server = makeServer()
    let request = HTTPRequest(method: "POST", path: "/mcp", headers: ["origin": "https://evil.example"], body: Data("{}".utf8))
    let response = await server.handleHTTP(request)
    #expect(response.status == 403)
    let local = HTTPRequest(method: "POST", path: "/mcp", headers: ["origin": "http://localhost:3000"],
                            body: Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8))
    #expect(await server.handleHTTP(local).status == 200)
}

@MainActor
@Test func mcpOverRealSocket() async throws {
    let server = makeServer()
    try await server.start(port: 0)
    defer { server.stop() }
    let port = try #require(server.boundPort)
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
    request.httpMethod = "POST"
    request.httpBody = Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"echo","arguments":{"x":"y"}}}"#.utf8)
    let (data, response) = try await URLSession.shared.data(for: request)
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    let reply = try json(String(decoding: data, as: UTF8.self))
    guard case .object(let fields) = reply else { Issue.record("not an object"); return }
    #expect(fields["id"] == .number(7))
}

// MARK: - AI access

@MainActor
@Test func agentPauseRefusesWritesAndClearsControl() {
    let agent = AgentControl()
    #expect(agent.writeRefusal() == nil)
    agent.record(AgentAction(client: "Claude", tool: "set_channel", summary: "ANALOG 1: fader −6 dB"), paths: ["/devices/0/inputs/0/FaderLevel"])
    #expect(agent.isInControl)
    #expect(agent.wasTouched(prefix: "/devices/0/inputs/0/"))
    #expect(!agent.wasTouched(prefix: "/devices/0/inputs/1/"))
    agent.takeBack()
    #expect(!agent.isInControl)
    #expect(agent.writeRefusal() != nil)
    agent.giveBack()
    #expect(agent.writeRefusal() == nil)
}

@MainActor
@Test func agentApprovalResolves() async {
    let agent = AgentControl()
    let task = Task { await agent.requestApproval(AgentApprovalRequest(client: "Claude", title: "48V?", detail: "")) }
    while agent.pendingApproval == nil { await Task.yield() }
    // A second request while the first is pending is declined immediately.
    #expect(await agent.requestApproval(AgentApprovalRequest(client: "Claude", title: "another", detail: "")) == false)
    agent.resolveApproval(true)
    #expect(await task.value == true)
    #expect(agent.pendingApproval == nil)
}

// MARK: - Plugins

@Test func uadEntriesFromEngineNode() throws {
    let node = try json(#"""
    {"children":{
      "0":{"properties":{"Name":{"value":"UAD 4K Buss Compressor"},"Categories":{"value":"Compressors & Limiters"},"Unison":{"value":false},"Authorized":{"value":false},"Demoing":{"value":false},"DemoAvailable":{"value":true},"DemoDaysRemaining":{"value":0},"Status":{"value":"Demo not started"}}},
      "1":{"properties":{"Name":{"value":"UAD Century Tube Channel Strip"},"Unison":{"value":true},"Authorized":{"value":false},"Demoing":{"value":true},"DemoDaysRemaining":{"value":13}}}
    }}
    """#)
    let entries = PluginScanner.uadEntries(from: node)
    #expect(entries.map(\.name) == ["4K Buss Compressor", "Century Tube Channel Strip"])
    #expect(entries[0].uad?.isUsable == false)
    #expect(entries[1].uad?.isUsable == true)
    #expect(entries[1].uad?.unison == true)
    #expect(entries[1].uad?.engineName == "UAD Century Tube Channel Strip")
    #expect(entries[1].runsOnApolloDSP)
}

@Test func vendorHeuristics() {
    #expect(PluginScanner.vendorFromCopyright("Copyright 2025 XLN Audio AB") == "XLN Audio")
    #expect(PluginScanner.vendorFromCopyright("© 2019-2024 FabFilter Software Instruments") == "FabFilter Software Instruments")
    #expect(PluginScanner.vendorFromBundleID("com.native-instruments.Massive") == "Native-instruments")
}

@MainActor
@Test func catalogFindsUADByLooseName() {
    let catalog = PluginCatalog()
    let entries = [
        PluginEntry(id: "uad:a", name: "Pultec EQP-1A Legacy", vendor: "UA", format: .uad,
                    uad: UADPluginInfo(engineIndex: 1, engineName: "UAD Pultec EQP-1A Legacy", unison: false, authorized: true, demoing: false, demoAvailable: false, demoDaysRemaining: 0, status: "")),
        PluginEntry(id: "uad:b", name: "Pultec EQP-1A", vendor: "UA", format: .uad,
                    uad: UADPluginInfo(engineIndex: 2, engineName: "UAD Pultec EQP-1A", unison: false, authorized: false, demoing: false, demoAvailable: true, demoDaysRemaining: 0, status: "")),
    ]
    catalog.setEntriesForTesting(entries)
    #expect(catalog.uadPlugin(named: "UAD Pultec EQP-1A")?.id == "uad:b")
    // Partial match: of the two Pultecs one is available — take it.
    #expect(catalog.uadPlugin(named: "pultec")?.id == "uad:a")
    #expect(catalog.search("pultec", usableOnly: true).count == 1)
}

// MARK: - Updates

@Test func changedFilesNewerThanBuild() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("apollo-update-\(UUID().uuidString)")
    let sources = root.appendingPathComponent("Sources/App")
    try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let old = sources.appendingPathComponent("Old.swift")
    let new = sources.appendingPathComponent("New.swift")
    try Data().write(to: old)
    try Data().write(to: new)
    try Data().write(to: root.appendingPathComponent("README.md"))
    let buildDate = Date().addingTimeInterval(-60)
    try FileManager.default.setAttributes([.modificationDate: buildDate.addingTimeInterval(-600)], ofItemAtPath: old.path)
    #expect(LocalSourceUpdater.changedFiles(root: root, since: buildDate) == ["Sources/App/New.swift"])
}
