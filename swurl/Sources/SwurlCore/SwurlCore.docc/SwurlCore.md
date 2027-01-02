# ``SwurlCore``

HTTP/1.1, HTTP/2, and HTTP/3, WebSockets, and WebTransport, over TLS, QUIC, and sockets that are all written in Swift.

## Overview

It's what `swurl` is made of, and a library of its own: for tasks, for threads that may wait, and for loops with thousands of connections.

```swift
import HTTPBytes
import SwurlCore

let client = AsyncClient()
let answer = try await client.response(to: HTTPURL("https://example.com/")).checkingStatus()
print(answer.header(.contentType) ?? "", answer.text)
```

One ``AsyncClient`` does for as long as a program runs: its requests share their connections, and what one connection learned (a TLS session, where HTTP/3 gets through) is there for the next. What a
request is like is in ``TransferOptions``: ``TransferOptions/api(http3:)`` for an app and its backend, which a client does unless it's told otherwise, and `TransferOptions()` for what curl does.

<doc:RequestsBodiesAndSockets> shows the most common tasks, one after the other.

Three families share all that's below them, and differ in how they wait:

| | Tasks | A thread that waits | A loop |
|---|---|---|---|
| HTTP | ``AsyncClient`` | ``Client`` | ``ParallelClient`` |
| WebSockets | ``AsyncWebSocket`` | ``WebSocketClient`` | ``WebSocketLoop``, servers too |
| WebTransport | ``AsyncWebTransport`` | ``WebTransportClient`` | |

Everything a server can do wrong is an error that's thrown, ``TransferError`` or ``WebSocketFailure`` or ``WebTransportFailure``, with its type: nothing it sends ends the program, and what it sends is
limited in size, in time, and in the memory it takes.

## Topics

### Start here

- <doc:RequestsBodiesAndSockets>
- ``AsyncClient``
- ``TransferOptions``
- ``TransferError``

### Requests

- ``RequestOptions``
- ``RequestBody``
- ``AsyncBody``
- ``BodySource``
- ``MultipartForm``
- ``CustomHeader``
- ``Credentials``
- ``AuthenticationSchemes``
- ``RedirectOptions``
- ``PacingOptions``

### Responses

- ``Response``
- ``StreamingResponse``
- ``ResponseBody``
- ``ServerSentEvents``
- ``TransferMetrics``
- ``TransferProgress``

### What lasts longer than a request

- ``AsyncClientLimits``
- ``ConnectionContext``
- ``CookieJar``
- ``StrictHosts``
- ``AlternativeServices``

### Connections

- ``ConnectionOptions``
- ``TLSOptions``
- ``ClientCertificate``
- ``ServerCertificates``
- ``ProxySettings``
- ``ProxyOptions``
- ``NameServiceOptions``
- ``HTTP3Use``

### WebSockets

- ``AsyncWebSocket``
- ``WebSocketClient``
- ``WebSocketClientOptions``
- ``WebSocketLoop``
- ``WebSocketHandler``
- ``WebSocketMailbox``
- ``WebSocketFailure``

### WebTransport

- ``AsyncWebTransport``
- ``WebTransportClient``
- ``WebTransportClientOptions``
- ``WebTransportFailure``

### For threads and loops

- ``Client``
- ``ResponseHandler``
- ``TransferObserver``
- ``ParallelClient``
- ``ParallelSupply``
- ``ParallelHandler``
