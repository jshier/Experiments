# Requests, bodies, and sockets

What programs do most, by tasks.

## One client for the program

```swift
let client = AsyncClient(.api(http3: true), cookies: CookieJar())
```

What it's given is how its requests are made, unless one brings its own options. Leave `http3` out if the backend doesn't speak it, and `cookies` if it sets none. ``AsyncClient/prepareConnection(to:_:)`` has a
connection made before there's anything to ask, when the app comes to the front, say.

## Asking, and sending something

``AsyncClient/response(to:_:atMost:progress:)`` gives a response whole. A status is no error until it's asked for one:

```swift
let url = try HTTPURL("https://api.example.com/posts")
let posts = try await client.response(to: url).checkingStatus()

var options = client.defaults
options.request.method = .post
options.request.contentType = "application/json"
options.request.body = .bytes(json)
try options.request.setHeader("Idempotency-Key", key)
try options.request.setBearerToken(token)
let created = try await client.response(to: url, options).checkingStatus()
```

Text that comes from anywhere is safe here: what would be another header, or another request, is refused before anything is sent.

## When it fails

``TransferError/mayHaveReachedServer`` says whether trying again could do something twice. A request that only asks can always be repeated; another only if it's `false`, or if the server knows it again:

```swift
do throws(TransferError) {
    return try await client.response(to: url, options)
} catch {
    guard !error.mayHaveReachedServer else { throw error }
    return try await client.response(to: url, options)
}
```

(A body of an ``AsyncBody`` or of ``RequestBody/pieces(_:byteCount:)`` is one request's: another try needs another.) ``TransferError/isTimeout``, ``TransferError/code``, and ``TransferError/status`` say what it was, ``TransferError/message`` says it in a sentence.

## A body as it comes

``AsyncClient/open(_:_:progress:)`` gives a response once its head is there. Its ``StreamingResponse/body`` is read in pieces, in lines, or whole, and the server waits for whoever reads:

```swift
let response = try await client.open(url).checkingStatus()
try await response.body.write(to: file)                       // all of it, to a file's descriptor

for try await line in try await client.open(log).body.lines { print(line) }
```

Cancelling the task ends the request. So does ``ResponseBody/cancel()``, from anywhere, and letting go of the body.

## Server-sent events

``AsyncClient/events(from:_:after:)`` opens a stream of them, and takes nothing else for one. (An event is HTTPBytes': `import HTTPPayload`.) It ends when the server or the network wants it to: who wants to go on asks again, and says what they have.

```swift
let events = try await client.events(from: url, after: lastEventID)
for try await event in events { handle(event.name, event.data) }
lastEventID = events.lastEventID
```

## A body that's made on the way

``RequestBody/pieces(_:byteCount:)`` sends what a sequence gives, another response's body too. ``AsyncBody`` is for tasks that write when they have something:

```swift
let body = AsyncBody()
options.request.body = .source(body, byteCount: nil)
async let answer = client.response(to: url, options)
do {
    for row in rows { try await body.write(row.span.bytes) }
    body.finish()
} catch AsyncBody.Failure.notWanted {}
let response = try await answer
```

A server that has heard enough ends the writing: ``AsyncBody/write(_:)`` throws then, and the answer says why.

## WebSockets

```swift
let socket = try await AsyncWebSocket.connect(to: "wss://example.com/feed")
try await socket.send("hello")
for try await message in socket { print(message.text) }
```

Any number of tasks may send and receive at once. Somebody has to receive for pings to be answered and for the server's end to be seen.

A server, or many connections on one thread, is a ``WebSocketLoop``:

```swift
struct Echo: WebSocketHandler {
    mutating func didReceive(_ message: WebSocketMessage, from id: WebSocketID, _ sockets: inout WebSocketSet) {
        sockets.send(message.bytes, as: message.kind, to: id)
    }
}

var loop = try WebSocketLoop()
let port = try loop.listen(on: .loopback(v6: false, port: 0))
let mailbox = try WebSocketLoop.start(loop, Echo())
```

``WebSocketMailbox/perform(_:)`` does something on its thread, sending to everybody, say, and ``WebSocketMailbox/stop()`` ends it.

## Many small requests

A task of its own for each, on the client's own thread, costs the least:

```swift
try await withTaskExecutorPreference(client.executor) {
    try await withThrowingTaskGroup(of: Void.self) { group in
        for url in urls { group.addTask { try await store(client.response(to: url)) } }
        try await group.waitForAll()
    }
}
```

What such a task does holds up all the others: what computes, or waits by blocking, belongs elsewhere (``AsyncClient/executor``).
