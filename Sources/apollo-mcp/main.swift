import Foundation

// MCP stdio → Apollo Mixer bridge (Streamable HTTP on 127.0.0.1).
// Needed by clients that can only launch stdio servers (Claude Desktop).
// Every stdin line is a JSON-RPC message; the app's reply is written as a line to stdout.
// Port: the `--port N` argument or the APOLLO_MCP_PORT variable, 17410 by default.

setvbuf(stdout, nil, _IOLBF, 0)

let port: Int = {
    let arguments = CommandLine.arguments
    if let flag = arguments.firstIndex(of: "--port"), flag + 1 < arguments.count, let value = Int(arguments[flag + 1]) {
        return value
    }
    return ProcessInfo.processInfo.environment["APOLLO_MCP_PORT"].flatMap(Int.init) ?? 17410
}()
let endpoint = URL(string: "http://127.0.0.1:\(port)/mcp")!

final class Reply: @unchecked Sendable {
    var data: Data?
    var response: HTTPURLResponse?
    var error: Error?
}

/// Synchronous POST: the bridge has nowhere to hurry, messages go one at a time.
func post(_ request: URLRequest, using session: URLSession) -> Reply {
    let reply = Reply()
    let semaphore = DispatchSemaphore(value: 0)
    session.dataTask(with: request) { data, response, error in
        reply.data = data
        reply.response = response as? HTTPURLResponse
        reply.error = error
        semaphore.signal()
    }.resume()
    semaphore.wait()
    return reply
}

var sessionID: String?

let configuration = URLSessionConfiguration.ephemeral
configuration.timeoutIntervalForRequest = 120 // a human confirmation can wait up to a minute
let urlSession = URLSession(configuration: configuration)

func writeLine(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

func errorReply(id: Any?, message: String) -> String {
    var object: [String: Any] = ["jsonrpc": "2.0", "error": ["code": -32000, "message": message]]
    object["id"] = id ?? NSNull()
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty { continue }
    let body = Data(trimmed.utf8)
    let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    let id = parsed?["id"]

    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }

    let reply = post(request, using: urlSession)
    if let error = reply.error {
        if id != nil { writeLine(errorReply(id: id, message: "Apollo Mixer is not responding at 127.0.0.1:\(port). Start the app. (\(error.localizedDescription))")) }
        continue
    }
    guard let http = reply.response else { continue }
    if let session = http.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = session }
    guard http.statusCode == 200, let data = reply.data, !data.isEmpty else {
        if id != nil, http.statusCode != 202 { writeLine(errorReply(id: id, message: "Apollo Mixer: HTTP \(http.statusCode)")) }
        continue
    }
    writeLine(String(decoding: data, as: UTF8.self))
}
