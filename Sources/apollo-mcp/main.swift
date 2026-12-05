import Foundation

// Мост MCP stdio → Apollo Mixer (Streamable HTTP на 127.0.0.1).
// Нужен клиентам, которые умеют запускать только stdio-серверы (Claude Desktop).
// Каждая строка stdin — JSON-RPC сообщение; ответ приложения пишется строкой в stdout.
// Порт: аргумент `--port N` или переменная APOLLO_MCP_PORT, по умолчанию 17410.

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

/// Синхронный POST: мосту некуда спешить, сообщения идут по одному.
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
configuration.timeoutIntervalForRequest = 120 // подтверждение человеком может ждать до минуты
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
        if id != nil { writeLine(errorReply(id: id, message: "Apollo Mixer не отвечает на 127.0.0.1:\(port). Запусти приложение. (\(error.localizedDescription))")) }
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
