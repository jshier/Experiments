import BytesSockets
import Foundation
import HTTPBytes
import HTTPPayload
import SwurlCore
import WebSocket

// The examples of `SwurlCore.docc/RequestsBodiesAndSockets.md`, as they stand there: that they compile is what's tested. Nobody calls them.

private let client = AsyncClient(.api(http3: true), cookies: CookieJar())

private func asking(json: [UInt8], key: String, token: String) async throws {
    let url = try HTTPURL("https://api.example.com/posts")
    let posts = try await client.response(to: url).checkingStatus()

    var options = client.defaults
    options.request.method = .post
    options.request.contentType = "application/json"
    options.request.body = .bytes(json)
    try options.request.setHeader("Idempotency-Key", key)
    try options.request.setBearerToken(token)
    let created = try await client.response(to: url, options).checkingStatus()
    _ = (posts, created)
}

private func failing(_ url: HTTPURL, _ options: TransferOptions) async throws(TransferError) -> Response {
    do throws(TransferError) {
        return try await client.response(to: url, options)
    } catch {
        guard !error.mayHaveReachedServer else { throw error }
        return try await client.response(to: url, options)
    }
}

private func reading(_ url: HTTPURL, _ log: HTTPURL, _ file: Int32) async throws {
    let response = try await client.open(url).checkingStatus()
    try await response.body.write(to: file) // all of it, to a file's descriptor

    for try await line in try await client.open(log).body.lines { print(line) }
}

private func listening(_ url: HTTPURL, _ handle: (String, String) -> Void) async throws {
    var lastEventID = ""
    let events = try await client.events(from: url, after: lastEventID)
    for try await event in events { handle(event.name, event.data) }
    lastEventID = events.lastEventID
    _ = lastEventID
}

private func writing(_ url: HTTPURL, _ rows: [[UInt8]]) async throws {
    var options = client.defaults
    let body = AsyncBody()
    options.request.body = .source(body, byteCount: nil)
    async let answer = client.response(to: url, options)
    do {
        for row in rows { try await body.write(row.span.bytes) }
        body.finish()
    } catch AsyncBody.Failure.notWanted {}
    let response = try await answer
    _ = response
}

private func talking() async throws {
    let socket = try await AsyncWebSocket.connect(to: "wss://example.com/feed")
    try await socket.send("hello")
    for try await message in socket { print(message.text) }
}

private struct Echo: WebSocketHandler {
    mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
        sockets.send(message.bytes, as: message.kind, to: id)
    }
}

private func serving() throws {
    var loop = try WebSocketLoop()
    let port = try loop.listen(on: .loopback(v6: false, port: 0))
    let mailbox = try WebSocketLoop.start(loop, Echo())
    _ = (port, mailbox)
}

private func many(_ urls: [HTTPURL], _ store: @escaping @Sendable (Response) async throws -> Void) async throws {
    try await withTaskExecutorPreference(client.executor) {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for url in urls { group.addTask { try await store(client.response(to: url)) } }
            try await group.waitForAll()
        }
    }
}

private func first() async throws {
    let client = AsyncClient()
    let answer = try await client.response(to: HTTPURL("https://example.com/")).checkingStatus()
    print(answer.header(.contentType) ?? "", answer.text)
}
