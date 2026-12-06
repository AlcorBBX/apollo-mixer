import Foundation

/// MCP tool description and its handler.
public struct MCPTool: Sendable {
    public typealias Handler = @MainActor @Sendable (_ arguments: [String: JSONValue], _ client: String) async throws -> JSONValue

    public let name: String
    public let title: String
    public let description: String
    public let inputSchema: JSONValue
    public let readOnly: Bool
    public let handler: Handler

    public init(name: String, title: String, description: String, inputSchema: JSONValue, readOnly: Bool, handler: @escaping Handler) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.readOnly = readOnly
        self.handler = handler
    }
}

/// An error the AI sees as a tool result with `isError: true`.
public struct ToolError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ message: String) { description = message }
}

/// MCP over Streamable HTTP (spec 2025-06-18): POST /mcp with JSON-RPC, the reply is JSON.
/// There are no SSE streams: all tools reply immediately (human confirmation is awaited inside the call).
@MainActor
public final class MCPServer {
    public static let supportedVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    public static let defaultPort: UInt16 = 17410

    public let serverName = "apollo-mixer"
    public let serverVersion: String
    public private(set) var tools: [String: MCPTool] = [:]
    private var toolOrder: [String] = []
    private var sessions: [String: String] = [:]
    private var http: HTTPServer?
    public private(set) var boundPort: UInt16?
    public var instructions: String?

    public init(version: String) {
        serverVersion = version
    }

    public func register(_ tool: MCPTool) {
        if tools[tool.name] == nil { toolOrder.append(tool.name) }
        tools[tool.name] = tool
    }

    public func start(port: UInt16 = MCPServer.defaultPort) async throws {
        guard http == nil else { return }
        let server = HTTPServer(port: port) { [weak self] request in
            guard let self else { return HTTPResponse(status: 404) }
            return await self.handleHTTP(request)
        }
        boundPort = try await server.start()
        http = server
    }

    public func stop() {
        http?.stop()
        http = nil
        boundPort = nil
    }

    // MARK: - HTTP

    func handleHTTP(_ request: HTTPRequest) async -> HTTPResponse {
        // DNS rebinding protection: browser requests are allowed only from local pages.
        if let origin = request.header("origin"), !Self.isLocalOrigin(origin) {
            return .json(#"{"error":"forbidden origin"}"#, status: 403)
        }
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        guard path == "/mcp" || path == "/" else { return HTTPResponse(status: 404) }
        switch request.method {
        case "POST":
            break
        case "DELETE":
            if let id = request.header("mcp-session-id") { sessions[id] = nil }
            return HTTPResponse(status: 200)
        default:
            // GET (a server-to-client notification stream) isn't supported — the spec allows that.
            return HTTPResponse(status: 405, headers: ["Allow": "POST, DELETE"])
        }

        guard let object = try? JSONSerialization.jsonObject(with: request.body, options: [.fragmentsAllowed]) else {
            return .json(Self.errorResponse(id: .null, code: -32700, message: "Parse error").rendered(), status: 400)
        }
        let sessionID = request.header("mcp-session-id")
        let message = JSONValue(jsonObject: object)

        if case .array(let batch) = message {
            var replies: [JSONValue] = []
            for item in batch {
                if let reply = await handleMessage(item, sessionID: sessionID).reply { replies.append(reply) }
            }
            return replies.isEmpty ? HTTPResponse(status: 202) : .json(JSONValue.array(replies).rendered())
        }
        let result = await handleMessage(message, sessionID: sessionID)
        guard let reply = result.reply else { return HTTPResponse(status: 202) }
        var headers: [String: String] = [:]
        if let newSession = result.newSession { headers["Mcp-Session-Id"] = newSession }
        return .json(reply.rendered(), headers: headers)
    }

    static func isLocalOrigin(_ origin: String) -> Bool {
        guard let url = URL(string: origin), let host = url.host else { return origin == "null" ? false : false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    // MARK: - JSON-RPC

    public func handleMessage(_ message: JSONValue, sessionID: String?) async -> (reply: JSONValue?, newSession: String?) {
        guard case .object(let fields) = message, let method = fields["method"]?.stringValue else {
            if case .object(let fields) = message, fields["result"] != nil || fields["error"] != nil {
                return (nil, nil) // the client's reply to our request — we don't use it
            }
            return (Self.errorResponse(id: .null, code: -32600, message: "Invalid Request"), nil)
        }
        let id = fields["id"]
        let params: [String: JSONValue]
        if case .object(let p)? = fields["params"] { params = p } else { params = [:] }

        // Notifications (without an id) get no reply.
        guard let id else { return (nil, nil) }

        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.stringValue ?? Self.supportedVersions[0]
            let version = Self.supportedVersions.contains(requested) ? requested : Self.supportedVersions[0]
            var client = String(localized: "AI")
            if case .object(let info)? = params["clientInfo"], let name = info["name"]?.stringValue, !name.isEmpty {
                client = Self.prettyClientName(name)
            }
            let session = UUID().uuidString
            sessions[session] = client
            var result: [String: JSONValue] = [
                "protocolVersion": .string(version),
                "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
                "serverInfo": .object([
                    "name": .string(serverName),
                    "title": .string("Apollo Mixer"),
                    "version": .string(serverVersion),
                ]),
            ]
            if let instructions { result["instructions"] = .string(instructions) }
            return (Self.success(id: id, result: .object(result)), session)

        case "ping":
            return (Self.success(id: id, result: .object([:])), nil)

        case "tools/list":
            let list = toolOrder.compactMap { tools[$0] }.map { tool -> JSONValue in
                .object([
                    "name": .string(tool.name),
                    "title": .string(tool.title),
                    "description": .string(tool.description),
                    "inputSchema": tool.inputSchema,
                    "annotations": .object([
                        "readOnlyHint": .bool(tool.readOnly),
                        "destructiveHint": .bool(false),
                        "openWorldHint": .bool(false),
                    ]),
                ])
            }
            return (Self.success(id: id, result: .object(["tools": .array(list)])), nil)

        case "tools/call":
            guard let name = params["name"]?.stringValue, let tool = tools[name] else {
                return (Self.errorResponse(id: id, code: -32602, message: "Unknown tool"), nil)
            }
            var arguments: [String: JSONValue] = [:]
            if case .object(let args)? = params["arguments"] { arguments = args }
            let client = sessionID.flatMap { sessions[$0] } ?? String(localized: "AI")
            do {
                let value = try await tool.handler(arguments, client)
                return (Self.success(id: id, result: Self.toolResult(value, isError: false)), nil)
            } catch {
                return (Self.success(id: id, result: Self.toolResult(.string(String(describing: error)), isError: true)), nil)
            }

        case "resources/list":
            return (Self.success(id: id, result: .object(["resources": .array([])])), nil)
        case "prompts/list":
            return (Self.success(id: id, result: .object(["prompts": .array([])])), nil)

        default:
            return (Self.errorResponse(id: id, code: -32601, message: "Method not found: \(method)"), nil)
        }
    }

    static func toolResult(_ value: JSONValue, isError: Bool) -> JSONValue {
        let text: String
        if case .string(let plain) = value { text = plain } else { text = value.rendered() }
        var result: [String: JSONValue] = [
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "isError": .bool(isError),
        ]
        if case .object = value { result["structuredContent"] = value }
        return .object(result)
    }

    static func success(id: JSONValue, result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    static func errorResponse(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(Double(code)), "message": .string(message)])])
    }

    static func prettyClientName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "claude-code": return "Claude Code"
        case "claude-ai", "claude desktop", "claude": return "Claude"
        default: return raw
        }
    }
}
