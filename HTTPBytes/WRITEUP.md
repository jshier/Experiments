# Fast HTTP networking in Swift: from a URL to its bytes

A program asks for a URL and gets bytes. In between are a name, a handshake or two, a cipher, compressed headers,
packets that get lost, and a kernel that wants to be asked for everything. This page follows a request through all of
it, explains each protocol where the request meets it, and shows how we wrote the whole stack in Swift so that it needs
less of the processor than the code in C, C++, and Rust that we compared it with, in nearly every comparison.

**What is described here.** HTTPBytes, our Swift package for HTTP/1.1, HTTP/2, HTTP/3, WebSocket, and WebTransport; the
TLS and QUIC clients of Bytes, our package for binary data, on which it runs; and swurl, a curl in Swift whose library
puts them on sockets. None of it uses Foundation or Network.framework, and no protocol and no cipher in it is a C
library's.

**How to read it.** §2 explains what happens between a program and a server, from the beginning. §3 has
the layers. §4 to §9 take the protocols one at a time, from text to packets; each begins with the problem and can be
read alone. §10 puts them together and follows whole transfers, §13 collects what Swift contributes and what has to be
kept away from it, and §15 has the measurements. The layer below, sockets and waiting, is in [Fast Networking in
Swift](../Bytes/NETWORKING.md), and the ciphers are in [Fast, Safe Cryptography in
Swift](../Bytes/CRYPTO-OPTIMIZATION.md). Terms are in **bold** where they are explained, and in the
[glossary](#glossary).

**The machines.** Numbers are from an Apple M3 Ultra (24 performance and 8 efficiency cores, 256 GB), macOS 27.3.1,
Swift 6.4.4, unless a table or sentence names the other one, an Apple M1 Max (8 performance and 2 efficiency cores) with
the same software. Numbers of the two are never compared with each other. Nearly all transfers go over the **loopback**
interface, the one by which a computer talks to itself: it shows what software costs, not what a network allows.
<!-- src: HTTPComparison/RESULTS.md, swurl/RESULTS.md, WebSocketComparison/RESULTS.md, WebTransportComparison/RESULTS.md (2026-12-31 sections, headings from Tools/machine); HTTPBytes/Package.swift; swurl/ARCHITECTURE.md "Where things are" -->

## Contents

- [1. At a glance](#1-at-a-glance)
- [2. What happens when a program asks for a URL](#2-what-happens-when-a-program-asks-for-a-url)
- [3. Layers without I/O](#3-layers-without-io)
- [4. HTTP/1.1: text as masks](#4-http11-text-as-masks)
- [5. Field names and values](#5-field-names-and-values)
- [6. HPACK and QPACK: fields, compressed](#6-hpack-and-qpack-fields-compressed)
- [7. HTTP/2 and HTTP/3 connections](#7-http2-and-http3-connections)
- [8. TLS for a request](#8-tls-for-a-request)
- [9. QUIC in depth](#9-quic-in-depth)
- [10. A transfer from end to end](#10-a-transfer-from-end-to-end)
- [11. WebSocket and WebTransport](#11-websocket-and-webtransport)
- [12. Content codings](#12-content-codings)
- [13. How Swift made it fast](#13-how-swift-made-it-fast)
- [14. How correctness is established](#14-how-correctness-is-established)
- [15. Measurements](#15-measurements)
- [16. Limits and open ends](#16-limits-and-open-ends)
- [Glossary](#glossary)
- [Further reading](#further-reading)

## 1. At a glance

### 1.1 What it looks like

There are two ways in. A program that wants a response uses swurl's library, whose client for Swift's tasks is two
calls:

```swift
let client = AsyncClient()
let answer = try await client.response(to: url)      // whole, at most 16 MB unless told otherwise

let response = try await client.open(url)            // once its head is there
for try await piece in response.body { hash.update(piece) }
```

A program that has its own sockets, a server for example, uses the protocols alone. They are given bytes and return what
the bytes mean:

```swift
var parser = HTTP1RequestParser()
loop: while true {
    switch try parser.next(in: received) {
    case .requestLine(let line): if line.knownMethod == .connect { … }
    case .field(let field): if field.knownName == .host { … }
    case .end(let headByteCount): body = received.extracting(droppingFirst: headByteCount); break loop
    case .needsMore: received = await more(); continue  // the same bytes, with more after them
    }
}
```

Nothing is allocated in that loop. `line` and `field` are addresses and lengths within `received`, and the compiler
rejects code that would keep one for longer than the bytes are there.
<!-- src: swurl/Sources/SwurlCore/AsyncClient.swift (response(to:_:atMost:progress:), open(_:_:progress:)); ResponseBody.swift; HTTPBytes/Sources/HTTP1/RequestParser.swift (HTTP1RequestEvent, doc example) -->

### 1.2 The results in brief

Two kinds of comparison matter. The first is of the protocol code by itself: about twenty libraries in C, C++, Rust, and
Zig that are written to be fast read and write the same bytes in one process, and the table has the processor cycles for
one unit of work. (At the M3 Ultra's clock, 210 cycles are 52 ns.) The second is of whole clients that make the same
requests to the same server. What to look for in the first is the last column: which library is next, and by how much.

| Protocol code, cycles | HTTPBytes | The fastest other |
|---|--:|--:|
| A request's head, HTTP/1.1, 580 bytes on average | **210** | verilith-http 290 |
| A response's head, HTTP/1.1, 953 bytes | **354** | cursed-http 403 |
| A chunk of 1 KB in a chunked body | **7.1** | httparse, sizes only, 20.1 |
| A request's fields decoded, HPACK | **940** | cursed-http 1,260 |
| A request's fields encoded, HPACK | **735** | nghttp2 1,155 |
| HTTP/2 client: a request and its response | 692 | **cursed-http 690** |
| HTTP/3 client: a request and its response | **794** | nghttp3 1,802 |
| A usual URL | **148** | ada 201 |
<!-- src: HTTPComparison/RESULTS.md "2026-12-31: everything on the M3 Ultra", rows 401 requests, 383 responses, chunks of 1 KB (httparse's sizes), HPACK decoded 401, HPACK encoded 401 from text, HTTP/2 client 1,000 exchanges, HTTP/3 client 1,000 exchanges, URLs of requests -->

HTTPBytes is first in 35 of the 39 rows of that comparison. §15.1 has the others, and where it isn't first.

For whole clients, the figure shows the processor time of a job in one process, against nginx on the same computer.
Choose a job:

<!-- viz: http-glance -->
Processor time of all threads, in ms, for each client's best way to do the job. Lower is better. A dash is what a client
can't do.

| Job | swurl | libcurl (brew) | hyper | h3 | URLSession | AsyncHTTPClient |
|---|--:|--:|--:|--:|--:|--:|
| 1,000 small GETs, HTTP/1.1 | 9.69 | 19.4 | 13.6 | – | 192 | 52.2 |
| 1,000 small GETs, HTTP/2 | 12.4 | 29.2 | 18.0 | – | 208 | 68.8 |
| 1,000 small GETs, HTTP/3 | 14.5 | 33.2 | – | 19.0 | 230 | – |
| 100 MB down, TLS | 17.8 | 46.9 | 49.9 | – | 76.7 | 67.8 |
| 100 MB down, HTTP/3 | 25.7 | 64.8 | – | 78.5 | 121 | – |
| 20 MB up, HTTP/3 | 12.9 | 46.2 | – | 61.4 | 14.9 | – |
<!-- /viz -->
<!-- src: swurl/RESULTS.md "2026-12-31: against everybody again", "In one process": GET 13 B ×1000 (HTTP/1.1, /2, /3), TLS GET 100 MB, HTTP/3 GET 100 MB, POST 20 MB -->

swurl's blocking client needs the least processor time, or is within 2% of the least, in 59 of the 60 rows of that
comparison. By the clock it is first or level nearly everywhere that the client decides, and for large transfers the
clock belongs to the server. What gets it there is the same in every layer: bytes stay where they arrived, the usual
case is recognized at once and handled whole, memory is made once and reused, and the kernel is asked as seldom as
possible.
<!-- src: swurl/RESULTS.md, same section, closing bullets -->

## 2. What happens when a program asks for a URL

### 2.1 A name, a connection, a request

Take `https://example.com/a`. Four things have to happen before the first byte of the page arrives.

1. **The name becomes an address.** `example.com` is for people; the network delivers to numbers. The system's resolver
   asks a name server (**DNS**) and returns one or more **IP addresses**. That is a question over the network itself,
   and its answer is usually remembered for a while.
2. **A transport is set up.** The network moves **packets** of up to about 1,500 bytes each, and may lose, repeat, or
   reorder them. A **transport protocol** makes something usable of that. **TCP** makes a **byte stream**: what one side
   writes, the other reads, in order and complete, with no trace of where one write ended and the next began. TCP lives
   in the kernel. **QUIC** is its younger relative: it makes many byte streams at once, encrypts them, and lives in the
   program, which sends its packets as plain **UDP datagrams** (a datagram is a packet that the network delivers whole
   or not at all, and that nobody repeats).
3. **Both sides agree on keys.** **TLS** is the protocol behind the `s` in `https`. In its **handshake**, the two sides
   agree on secret keys that nobody listening can compute, and the server proves with a **certificate** that it is
   `example.com`. With TCP, TLS runs on top of the byte stream. In QUIC it is built in.
4. **The request goes out.** It is an **HTTP message**: a **method** (`GET`), a path (`/a`), **fields** (names with
   values, such as `Host: example.com`; many call them headers), and perhaps a **body**. The answer has a **status**
   (200 for "here it is"), fields of its own, and the body that the program wanted.

Here is that request as HTTP/1.1 writes it, with its line ends shown:

```text
GET /a HTTP/1.1␍␊
Host: example.com␍␊
Accept: */*␍␊
␍␊
```

The part up to the empty line is the **head**. What follows it, if anything, is the body.
<!-- src: RFC 9110 (https://www.rfc-editor.org/rfc/rfc9110.txt), section 3 (terminology); RFC 9112 section 2.1 (message format); RFC 9000 section 1 (streams, in user space over UDP), RFC 8446 section 2 -->

### 2.2 Round trips, counted

On a real network most of the wait isn't work. A message to a server in the same part of the world and back takes
perhaps 20 ms, however fast both computers are. That is a **round trip**, and during it one core runs some 80 million
cycles. So the first question about any protocol is how many round trips pass before the first byte of the answer.

Each step above that needs the other side's reply costs one. TCP's own handshake is one: "may I?", "yes". TLS 1.3's is
another, TLS 1.2's two. The request and its answer are the last. QUIC joins the first two: its very first packet has the
beginning of the TLS handshake in it. And a client that has been to the server before can send its request along with
that first packet, encrypted with a key remembered from the last visit. TLS calls this **early data**, QUIC **0-RTT**
(RTT is round-trip time).

<!-- viz: http-round-trips -->
Round trips from the first packet to the first byte of the answer, without the name's lookup:

| | Transport | Keys | Request | Together |
|---|--:|--:|--:|--:|
| HTTP/1.1 without TLS | 1 | | 1 | 2 |
| HTTP/1.1 or HTTP/2, TLS 1.2 | 1 | 2 | 1 | 4 |
| HTTP/1.1 or HTTP/2, TLS 1.3 | 1 | 1 | 1 | 3 |
| The same, with early data | 1 | | 1 | 2 |
| HTTP/3 | | 1 | 1 | 2 |
| HTTP/3, with 0-RTT | | | 1 | 1 |

What travels, in order, a half round trip each:

- HTTP/1.1 without TLS: SYN; SYN-ACK; `GET /a`; 200 OK.
- TLS 1.2: SYN; SYN-ACK; ClientHello; ServerHello with the certificate; the client's half of the key; Finished; `GET
  /a`; 200 OK.
- TLS 1.3: SYN; SYN-ACK; ClientHello with key shares; ServerHello with the certificate; Finished with `GET /a`; 200 OK.
- TLS 1.3 with early data: SYN; SYN-ACK; ClientHello with a ticket and `GET /a`; ServerHello and 200 OK.
- HTTP/3: an Initial packet with the ClientHello; ServerHello with the certificate; Finished with `GET /a`; 200 OK.
- HTTP/3 with 0-RTT: ClientHello with a ticket and `GET /a`; ServerHello and 200 OK.
<!-- /viz -->
<!-- src: RFC 8446 section 2 (figure 1: full handshake, 1-RTT; 2.3: 0-RTT); RFC 5246 is two; RFC 9000 section 1 and 7 (combined handshake), RFC 9001 section 4 -->

This is what it amounts to. Through a relay that adds 20 ms to every round trip, a new client's first answer took 63 ms
over HTTP/2 and 43 ms over HTTP/3, on the M1 Max; with sessions remembered and early data allowed, 41 ms and 22 ms.
Those are three, two, two, and one round trips, and up to three milliseconds of everything else. Everything in this
section that isn't a round trip is what the rest of the page makes small.
<!-- src: swurl/RESULTS.md "2026-12-29: `AsyncClient` for an app and its one backend" (near: new client, first answer: HTTP/2 63, HTTP/1.1 62, HTTP/3 43; early 41 and 22; doc comment of AsyncClient: 62 and 43) -->

### 2.3 Three versions of HTTP

HTTP means the same in all its versions: methods, statuses, and fields didn't change. What changed is how messages are
laid out as bytes, and how many can be under way at once.

**HTTP/1.1** is text, as above. One connection carries one exchange at a time: a second request waits until the first
response is over, or takes another connection. So browsers open several connections to a server, and still queue.

**HTTP/2** cuts messages into **frames**: small binary packages with a header that says how long the frame is, of what
kind, and to which **stream** it belongs. A stream is one exchange. Frames of many streams are mixed on one connection,
so a hundred requests can share one TCP connection and one TLS handshake. Fields are compressed, since requests to one
server repeat nearly all of theirs. One weakness is left. TCP knows nothing of streams. If one packet is lost, TCP holds
back everything after it until it has come again, for all hundred of them. This is **head-of-line blocking**.

**HTTP/3** is HTTP/2's idea on QUIC. Streams are the transport's own, so a lost packet delays only the streams whose
bytes were in it.

<!-- viz: http-streams -->
**Three responses on one connection, and one lost packet.** A sketch, not a measurement. Time goes from left to right,
in units of one packet.

| | What is delivered to the program |
|---|---|
| HTTP/1.1 | A's four packets, then B's, then C's. When A's second packet is lost, everything waits until it has come again: B and C haven't begun. |
| HTTP/2 over TCP | A, B, and C take turns, a packet each. When A's second packet is lost, B's and C's packets arrive behind it, and TCP holds them back until A's has come again. |
| HTTP/3 over QUIC | The same packets, the same loss. B's and C's go to the program as they arrive. Only A waits. |
<!-- /viz -->
<!-- src: RFC 9112 section 9.3 (one exchange at a time without pipelining); RFC 9113 section 1 ("Note, however, that TCP head-of-line blocking is not addressed by this protocol"); RFC 9000 section 2.2/13 ("One of the benefits of QUIC is avoidance of head-of-line blocking across multiple streams") https://www.rfc-editor.org/rfc/rfc9000.txt -->

### 2.4 Where the time goes

Away from the network, a transfer spends the processor's time on four things. Their proportions decide what is worth
optimizing.

- **System calls.** A program reaches the network by asking the kernel. Each **system call** crosses into it, takes the
  socket's lock, copies bytes, and comes back. Small requests are mostly this.
- **Wake-ups.** A thread that waits for an answer is put to sleep, and has to be scheduled again. On the M3 Ultra waking
  a thread takes 3.5 µs, where all of a small request takes about 10 µs of processor time.
- **Encryption.** Every byte of a TLS or QUIC transfer passes through a cipher once. It runs at several GB/s on one core
  and is still the largest part of our own work in a large transfer.
- **The protocol itself**: finding lines, decoding fields, framing. Done byte by byte, with a string for every field, it
  can cost more than all the others together. Done as below it hardly shows in a profile. On an M1 Max the call that
  sends was 40% of an HTTP/2 upload, and the one that receives was 53% of a download before we began to wait for larger
  pieces (§8.4).
<!-- src: swurl/RESULTS.md "2026-12-30: the wait for small responses" (3.5 µs on the M3 Ultra, Tools/probes/results/M3-Ultra-2026-12-30); old text "What's left is the kernel's" (notes/HTTP-2026-12-31/old.md, M1 Max profile) -->

That is why the numbers on this page are processor time, cycles, instructions, and allocations as often as milliseconds.
A client that needs half the cycles may finish no earlier, since it waits for the server either way. But it leaves the
core to somebody else.

## 3. Layers without I/O

### 3.1 The layers

Each layer knows its own protocol and nothing of its neighbors. The table is in the order in which a received byte
passes, from the bottom up.

| Layer | Module | What it knows | What it doesn't |
|---|---|---|---|
| Sockets | BytesSockets | system calls, waiting, batches of datagrams | any protocol |
| Ciphers | BytesCrypto | AES-GCM, key exchange, signatures, certificates' syntax | what they protect |
| Security and transport | BytesTLS, BytesQUIC | handshakes, records, packets, loss, congestion | sockets; the time, unless told |
| HTTP | HTTPBytes: HTTP1, HTTP2, HTTP3, WebSocket, WebTransport, HTTPPayload | heads, frames, streams, fields, content codings | sockets, clocks, encryption |
| The driver | swurl's library (SwurlCore) | connections, redirects, cookies, retries, files | how any of it is laid out in bytes |

The way of a received byte shows who does what. It is in a buffer of the driver's from beginning to end, and the layers
say where in it the payload lies:

<!-- viz: http-layers -->
**The way of a piece of a response's body, by protocol**

| | Received by | Decrypted by | Framed by | Copies besides decryption |
|---|---|---|---|---|
| HTTP/1.1 | `recv` into the receive buffer | | HTTP1, in place | none |
| HTTP/2 over TLS | `recv` into a ciphertext buffer | BytesTLS, into the receive buffer | HTTP2, in place | none |
| HTTP/3 | `recvmsg_x` into datagram slots | BytesQUIC, in the slot | HTTP3, in the stream's ring | one, from the slot to the ring |

In each case the program is given slices of the last buffer, and the buffer is used again once it is done with them.
<!-- /viz -->
<!-- src: swurl/ARCHITECTURE.md "Where things are", "Nothing is copied between recv and write", "HTTP/3 is a Connection whose socket is QUIC's"; BytesQUIC QUICClientConnection.swift header comment ("Where bytes live") -->

### 3.2 Why no protocol touches a socket

`HTTP2ClientConnection`, `QUICClientConnection`, and the others never receive or send, and never ask for the time.
Received bytes go in and events come out. Requests go in and bytes to send come out. Whoever has the socket, the clock,
and the body is called the **driver**. People call this style **sans I/O**. It has four consequences, and performance is
the third.

1. **Tests need no network.** Input can be cut at every byte, a clock can jump half a minute, and a lost packet is one
   that the test doesn't deliver. §14 depends on it.
2. **One implementation serves every driver.** swurl's blocking client, its loop for a hundred transfers on one thread,
   and its client for tasks all use the same connections. So does TLS: the handshake that runs over TCP is the one
   inside QUIC.
3. **The driver decides how often the kernel is asked**, and that is where most of the time goes. A library that owned
   its socket would have to choose for everybody.
4. **Nothing is copied to cross a boundary.** The driver lends its buffer, and a layer lends slices of it back. A
   library with a socket has buffers of its own in between.

The price is that the driver has more to do, and has to follow rules about when a buffer may change. §3.3 shows how the
compiler enforces those rules.

### 3.3 The shape of the API

**Views, not copies.** A parsed field is an `HTTPFieldView`: a span for the name, a span for the value, and, where the
name is a known one, its number. A **span** (`RawSpan`) is an address and a length. It owns nothing, and the compiler
knows what it depends on. This is how the HTTP/2 connection's main call is declared:

```swift
@_lifetime(copy bytes, &self)
public mutating func next(in bytes: RawSpan, consumed: inout Int) throws(HTTP2Error) -> HTTP2ClientEvent
```

The first line says that the event depends on the bytes that were given and on the connection itself. A field may lie in
the caller's receive buffer or in the decoder's table, and the next call may change the table. So while an event is in
use, neither another call to `next` nor a receive into that buffer compiles. In C this is a sentence in the
documentation, and a careful programmer copies the field to be safe. Here there is nothing to copy for, and the check
costs nothing when the program runs.
<!-- src: HTTPBytes/Sources/HTTP2/ClientConnection.swift lines 641-642; HTTPBytes/Sources/HTTPBytes/FieldView.swift -->

It also gives drivers their form. This is the loop around an HTTP/2 connection, without its error handling:

```swift
while true {
    var consumed = 0
    switch try connection.next(in: received.unread, consumed: &consumed) {
    case .field(let stream, let field): …
    case .data(let stream, let bytes): output.write(bytes)   // a slice of `received`
    case .end(let stream): …
    case .needsMore: …                                       // drop `consumed`, flush the output, receive again
    …
    }
    received.consume(consumed)
}
```

**Events, not callbacks.** `next` returns an enum, and your `switch` is the loop. You can act on the method, the path,
or one field as soon as it is there, and stop reading. There is no delegate to call and no closure to allocate. In the
HTTP/1 parser `next` is compiled into that loop, so its few numbers can stay in registers.

**Owned storage, when you need it, is reused.** `HTTPFieldStore` holds fields that have to outlive the input, all in one
array of bytes, and is emptied without giving up its memory. Encoders and decoders are made once for a connection.

**Errors carry no payload.** `HTTP1Error` is a small enum that knows its status (400, 414, 431, 501, 505), and
`HTTP2Error` its error code. Every function says which error type it throws, so nothing is boxed and no message is
built.

**Names are swift-http-types' with a prefix.** That package is the common vocabulary of Swift's HTTP libraries. Ours has
the same words (method, status, field name, pseudo-header, never-indexed), called `HTTPMethod`, `HTTPFieldStore`, and so
on, so that code can import both. `HTTPBytesHTTPTypes` converts between them.

HTTPBytes is nine library products in about 25,600 lines:

| Product | Contents |
|---|---|
| `HTTPBytes` | methods, statuses, about 120 known field names, field values (dates, cookies, caching, ranges, …), structured fields, priorities, URLs, the tables that both field compressors share |
| `HTTP1` | parsers for heads, rules for where a body ends, chunked bodies both ways, a writer for heads |
| `HTTP2`, `HTTP3` | every frame, HPACK or QPACK, a client's connection |
| `WebSocket`, `WebSocketDeflate` | both ends of a WebSocket, and its compression |
| `WebTransport` | a client's session over HTTP/3 |
| `HTTPPayload` | content codings: gzip, deflate, Brotli, Zstandard |
| `HTTPBytesHTTPTypes` | conversions to and from swift-http-types |
<!-- src: HTTPBytes/Package.swift products; `find Sources -name '*.swift' | xargs cat | wc -l` = 25,588 (2026-12-31); Sources/HTTP1/HTTP1Error.swift -->

## 4. HTTP/1.1: text as masks

### 4.1 The problem: many short lines

An HTTP/1.1 head is lines of text. Each has a name, a colon, a value, and an end (carriage return and line feed, written
CR LF, the bytes 0x0D and 0x0A). Parsing it means finding those ends and colons, and checking that nothing forbidden is
in between.

The obvious parser looks at one byte after another. For a head of 580 bytes that is some 580 rounds of a loop, each with
a few comparisons. llhttp, the parser inside Node.js, works like that, as a generated state machine, and takes 697
cycles for such a head.

The next idea is a vector instruction. **SIMD** registers hold 16 bytes, and one instruction compares all of them with a
colon. So you look for the colon 16 bytes at a time, then for the line's end, then for the next colon. That is better,
and there is a catch. Lines in heads are 15 to 40 bytes long, all different. Each search is a loop of one, two, or three
rounds, and the processor has to guess how many before it knows (**branch prediction**). A wrong guess throws away about
17 cycles of work. With a head of ten lines and two searches a line, the guesses cost more than the searching.

Before we had an API we tried three throwaway parsers on 401 real heads. On the M1 Max the one that searched from each
delimiter to the next ran 2.62 instructions a byte and took 0.93 cycles. The third ran more, 3.18, and took 0.62.
<!-- src: HTTPComparison/RESULTS.md 2026-12-31 (llhttp 697); HTTPBytes/RESULTS.md "The design, from three prototypes (phase 0.5)"; LESSONS.md "HTTP/1 heads against cursed-http" -->

### 4.2 The walk, line by line

The third idea is called a **structural index**, and comes from simdjson, a JSON parser. Classify first, and walk
afterwards. Take 64 bytes at once, and make one 64-bit number in which bit *i* says whether byte *i* is a **stop**: a
control character (CR and LF are among them) or DEL. That takes the same few instructions whatever the bytes are. From
then on, finding the end of a line is two instructions on that number: shift away what is already done, and count the
zeros before the next 1.

<!-- viz: http-masks -->
**One block of 64 bytes.** A head of 58 bytes and the first 6 of the next request (`r` and `n` stand for CR and LF):

```text
bytes  0-31   GET /a HTTP/1.1rnHost: example.c
stops         ...............11...............
bytes 32-63   omrnAccept: */*rnTE: xrnrnGET /b
stops         ..11...........11.....1111......
```

1. The text, 64 bytes in four registers.
2. The stops: two comparisons and an OR for each 16 bytes, then gathered into one 64-bit mask.
3. The first line: the mask's lowest 1 is at 15. CR LF is there, so the request line is bytes 0 to 15.
4. `Host`: the mask shifted right by 17 has its lowest 1 at 17, so the line ends at 34. The first byte from 17 on that
   can't be in a name is byte 21, and it is the colon. The value is bytes 23 to 34.
5. `Accept`: from 36, the next stop is at 47. The colon is at 42, the value is bytes 44 to 47.
6. `TE`: from 49, the next stop is at 54. The colon is at 51, the value is byte 53.
7. From 56, the stop is the line's own first byte: the empty line. The head is over, and the next request begins at 58.
<!-- /viz -->
<!-- src: HTTPBytes/Sources/HTTP1/HeadScanner.swift: nextStop, walkedField, blockMask; offsets computed from the text (G=0 … rn at 15,16; Host 17–20, colon 21; r at 34; Accept 36–41, colon 42; r at 47; TE 49–50, colon 51; r at 54; r at 56) -->

This is the function that finds a line's end, as it is in the library but for two paths that are cut:

```swift
mutating func nextStop(_ bytes: RawSpan, from start: Int) -> Int {
    let count = bytes.byteCount
    let block = start & ~63
    if block != blockStart {
        guard start < count else { return start }
        stops = …                                         // test 64 bytes
        blockStart = block
    }
    // The bits past the end are set, so nothing here is past it.
    let bits = stops &>> UInt64(start & 63)
    if _fastPath(bits != 0) { return start &+ bits.trailingZeroBitCount }
    …                                                     // no stop left here: the next block
}
```

A field's line then takes four steps, here with `Host`, which starts at byte 17:

1. **Its end.** The stop is at byte 34. Two bytes loaded there and compared with `0x0A0D` say that it is CR LF.
2. **Its name.** 16 bytes from byte 17 on are looked up in a table of the characters that names may have, all at once.
   The first that isn't one is byte 21, and it has to be the colon. Nearly every name is shorter than 16 bytes, so this
   is one step without a loop.
3. **Its value.** The colon and the space after it are compared as one 16-bit word. If the value's first and last bytes
   aren't spaces there is nothing to trim. Nothing else in the value is looked at: it can't have a control character,
   because the line's end was the first one.
4. **The next line** starts at the stop plus two.

**Why this is fast isn't the number of instructions.** Step 4 needs only step 1's result, and step 1 only the mask. So
the processor goes on to the next line's end, and the one after, while it is still checking this line's name.
Consecutive lines overlap. And there is no branch whose outcome depends on how long a line is, except where a line
leaves its block.

**The first line** is made of known words. `GET `, `POST`, and the like are compared as one 32-bit word, ` HTTP/1.1` as
a 64-bit one, and the path between them is scanned once for characters it can't have. That scan sees the block's bytes
anyway, so it makes the first mask of stops on the way.

**The last block** usually isn't whole. Reading past the end isn't allowed, and copying 64 bytes elsewhere is slow. So
when there are 64 bytes before the end, the block that *ends* there is tested, and its mask is shifted into place. Bits
past the end are set, so that every search stops there by itself.

**Anything unusual leaves the walk.** A bare LF, a tab, a name with a space in it, a line that the input's end cuts off:
the walk decides none of these. It calls one function, out of line, that reads the line again by the letter of the RFC
and returns the exact result or the exact error. The fast path stays small enough to live in registers, and there is one
place where the rules are written down in full.

Our parser of JSON reads the same way, with more masks: [Vectorized JSON in Swift](../Bytes/JSON.md).
<!-- src: HTTPBytes/Sources/HTTP1/HeadScanner.swift (nextStop, walkedField, tokenEnd, blockMask, exactFieldLine), RequestParser.swift -->

**Getting a mask out of a vector register** is the one thing that Swift's SIMD types can't say. Other processors have an
instruction for it; on ARM it is a small computation. Each of the 64 comparison results is a byte of ones or zeros. AND
leaves in each byte only the bit for its place, and three rounds of adding neighbors (`addp`) gather eight bytes into
one. That is nine vector instructions for 64 bytes, in a C header as one-line wrappers, and `ByteBlock` in Bytes offers
it to Swift: `bytes.byteBlock(at: 0).mask { $0.matching(0x0A) }`. A loading instruction that deals bytes out to four
registers (`ld4`) would save work here: 5% fewer instructions, and on the M1 Max 5 to 16% more cycles. The mask is what
the next step waits for, and `ld4` delivers it later.
<!-- src: Bytes/Sources/Bytes/ByteBlock.swift (doc: 9 vector instructions; gather); HTTPBytes/RESULTS.md "HTTP/1 heads against cursed-http" (ld4: 5% fewer instructions, 5–16% more cycles) -->

### 4.3 Where a line crosses a block

One unpredictable branch is left: whether the line runs on into the next 64 bytes. Nothing makes it predictable, so a
wrong guess has to be cheap. The function above tests the next block right there, and only a line of several blocks
makes a call. The last block of a head, which isn't whole, is the other one that gets a call, once a head.

Several ways to avoid the branch were slower. Masks for five blocks made ahead of time cost short heads more than they
saved long ones: tiny heads took 86 cycles instead of 55, on the M1 Max. One unaligned load of 64 bytes for every line,
choosing instead of branching, and a walk chosen by what the last head was like didn't pay either.
<!-- src: HTTPBytes/RESULTS.md "Tried and not kept" (55 → 86), "2026-12-27: every hot path" (tried and not kept) -->

### 4.4 Heads in pieces

A head may come in several pieces, cut anywhere. The simple answer, to parse from the start each time more has come, is
quadratic: a client that sends one byte at a time makes the server read the first byte as often as there are bytes.

So the parser remembers a line that was cut: where it starts, how far it was checked, and where its colon is, if that
was found. It keeps offsets and not bytes, so the caller has to keep the bytes until the head is whole. Resuming costs
the usual path nothing: remembering a line sets the walk's mask to a single bit at the line's start, and the walk's own
test then sends that line to the exact path. A value of 60 KB fed one byte at a time took 0.13 s before, and takes 0.48
ms (M1 Max).
<!-- src: HTTPBytes/RESULTS.md "review fixes, HTTP/1 heads in pieces" ; HeadScanner.swift rememberFieldLine -->

### 4.5 Where a body ends

After the head comes the body, and the program has to know where it ends, or it will take the next response for part of
this one. HTTP/1.1 has three ways to say so, and disagreement about them is a classic attack. If a proxy believes one
and the server behind it the other, an attacker can hide a second request inside the body of the first (**request
smuggling**). `HTTP1Framing` is shown each field and applies the rules of [RFC
9112](https://www.rfc-editor.org/rfc/rfc9112), §6.3:

- `Content-Length` says how many bytes. `Content-Length: ,` and two that differ are errors.
- `Transfer-Encoding: chunked` says that the body comes in pieces that each say their own length. It is for senders that
  don't know the length yet. Together with a `Content-Length` it wins, and the connection is closed afterwards.
- Without either, a response goes on until the connection closes.
- Some messages have no body whatever their fields say: answers to `HEAD`, and statuses 1xx, 204, and 304. So reading a
  response needs the request's method.
<!-- src: HTTPBytes/Sources/HTTP1/Framing.swift (observe, requestBody, responseBody, isPersistent); https://www.rfc-editor.org/rfc/rfc9112.txt section 6.3 -->

### 4.6 Chunk sizes: a guess is cheaper than a calculation

A chunk is its size in hexadecimal, CR LF, that many bytes, CR LF, and then the next chunk:

```text
400␍␊  … 1,024 bytes …  ␍␊400␍␊  … 1,024 bytes …
```

Where the next size stands depends on this one's digits, and how many digits there are. Our first fast version read them
without a branch: load eight bytes, find the CR, shift, turn characters into values, combine them. Every step waits for
the one before, and the next chunk's load waits for all of them. That chain is 24 cycles a chunk, however many
instructions the processor could run side by side.

<!-- viz: http-chunks -->
**Two ways to go from one chunk to the next.** A sketch: time goes from left to right.

| | Chunk 1 | Chunk 2 | Chunk 3 |
|---|---|---|---|
| Calculated | load, find the CR, shift, values, combine | begins when chunk 1's size is known | begins when chunk 2's is known |
| Guessed | the size is taken to be the last one; the check runs beside what follows | begins at once | begins at once |

The calculated chain can't overlap. In the other, each chunk's check overlaps the next chunk's work, and only a wrong
guess costs anything.
<!-- /viz -->

Two things break the chain:

- **The last size line is remembered.** Most senders use one chunk size over and over. The next eight bytes are compared
  with the last line, and if they are the same, so is the size. The processor guesses that they will be, goes on to the
  next chunk, and checks meanwhile.
- **A new size is read by its number of digits**, two, three, or four, chosen by branches. A shift by a calculated
  amount has to wait for the amount. A branch is guessed.

With equal chunks that makes 6 to 7 cycles a chunk. With sizes that vary from 16 bytes to 4 KB the guesses fail, and it
takes 28.4. There httparse's function for sizes is ahead, at 20.6, though it only reads sizes: limits, trailers, and
bodies that come in pieces are left to its caller.

Code without branches is right for what can't be predicted. Here it could.

The decoder returns slices of the input, never copies. What surrounds the data has limits of its own: a size line may
carry extensions, which are parsed to their grammar, and they and the fields after the last chunk (**trailers**) may
only have so many bytes.
<!-- src: HTTPBytes/Sources/HTTP1/ChunkedDecoder.swift (next, lineSize, shortSize, init's limits); LESSONS.md "HTTP past the fastest libraries" (24 cycles a chunk computed); HTTPComparison/RESULTS.md 2026-12-31: chunks of 64 B 6.02, 1 KB 7.06, 4 KB 6.39, varied 28.4; httparse's sizes 20.6 -->

## 5. Field names and values

### 5.1 Names: a perfect hash on two words

A server wants to know whether a field is `host` or `content-length`, and names come in any case: `Host`, `HOST`.
Lowercasing each name and looking it up in a dictionary means touching every byte twice and hashing a string. In
`HTTPFields`, the field storage of swift-http-types, 3,000 such lookups took 634 µs on the M1 Max. Ours took 8.1.

About 120 names are known: those of HPACK's and QPACK's tables and the common ones of the official registry. Since they
never change, a **perfect hash** serves them: a function, found by trying, that gives each of them a place of its own,
so a lookup never has to look at a second one. The key is the name's length and two 8-byte words, one from its start and
one from its end:

| Name | Length | First word | Last word |
|---|--:|---|---|
| `host` | 4 | `host` | `host` |
| `content-type` | 12 | `content-` | `ent-type` |
| `content-length` | 14 | `content-` | `t-length` |

ORing each byte with 0x20 turns capitals into small letters, eight at once. For a name of up to 16 bytes the two words
cover everything, so the lookup is one multiplication, one load from the table, and one comparison. There is no loop
over bytes and no separate lowercasing.

The words are read by four 4-byte loads, whose places are *selected* by the length and not branched on. An earlier
version had a branch: short names here, long ones there. `Host`, `Accept`, `Connection` alternate between the two, so
the branch was guessed wrong whenever consecutive names changed class, and it cost 38 cycles a head on the M1 Max. This
is the opposite of the chunk sizes of §4.6, and the reason is the same: what can't be predicted is calculated.

Names are looked up only when somebody asks (`field.knownName`). Looking up all of them for callers who never ask had
cost a fifth of the parse. In `HTTPFieldStore` the numbers of known names are kept together, a byte each, so finding a
field by name compares 16 fields at once.
<!-- src: HTTPBytes/Sources/HTTPBytes/FieldName.swift (words, lookUp); HTTPBytes/RESULTS.md "2026-11-23: HTTP/1 heads against cursed-http" (38 cycles; a fifth); "the whole suite" (8.1 µs against 634 µs), M1 Max; FieldStore.swift -->

### 5.2 Dates

`Date: Tue, 15 Nov 1994 08:12:31 GMT` is in nearly every response. It is always 29 bytes in the same places, and that is
how it is read: as four 8-byte words. Masks check the fixed characters. One comparison of a whole word checks several
digits together (**SWAR**: an ordinary register used as a small vector). The month's three letters, multiplied by a
constant, give one of 16 places in a table. Then a few multiplications without branches turn year, month, and day into a
number of days, and the name of the day has to be the right one for it.

That is 34 cycles a date, 8.7 ns, where the Rust library `httpdate` takes 141. Foundation's formatter for HTTP dates
took 457 ns on the M1 Max, and ours 13 there. Writing one takes 53 cycles. A server sends the same second many times, so
`HTTPDateCache` keeps the last one. Two older formats that the RFC still allows take a slower path. The tests convert
every day from the year 0 to 9999 there and back in all three.
<!-- src: HTTPBytes/Sources/HTTPBytes/HTTPDate.swift; HTTPComparison/RESULTS.md 2026-12-31 (dates read 8.73/222/34.0, httpdate 141; written 53.1); HTTPBytes/RESULTS.md "round 2, dates and field values" (13 ns, 457 ns; every day 0–9999) -->

### 5.3 Lists, cookies, and the other grammars

Many fields have a small language of their own. `Accept: text/html, */*;q=0.8` is a list with parameters.
`Cache-Control: max-age=60, no-store` is a list of directives. Quoted strings have escapes. Parsers usually return an
array of strings for these. Ours return **iterators**: each step gives the next element as a view of the bytes. Nothing
is built, and a caller that looks for one cookie stops when it has it. There are parsers for media types and `Accept`
negotiation, byte ranges, entity tags and the conditions on them, caching, cookies both ways, credentials, `Forwarded`,
and file names.

Scanning uses the same 16 bytes at a time as names do. A `Cookie` field takes 244 cycles, where Rust's `cookie` takes
1,070.

Two findings are worth knowing for anybody who writes such parsers:

- **One bad element shouldn't spoil the list.** A `Cache-Control` with a malformed `max-age` was refused as a whole, and
  with it went its `no-store`. So a page that must not be stored would have been. That parser now skips what it can't
  read.
- **Merging ranges needs more room than the answer.** A client may ask for bytes 0–10, 20–30, and 5–25, which together
  are one range. Merged as they come, two are needed on the way to one. The resolver keeps up to 256 of them sorted on the
  stack while it reads, and then goes over them once, joining what touches. So the caller needs room for the answer
  only, and a request for more ranges than that is ignored, as the standard allows.
<!-- src: HTTPBytes/Sources/HTTPBytes (FieldLists, MediaType, Ranges, EntityTags, CacheControl, Cookies, Credentials, FieldValues); HTTPComparison/RESULTS.md 2026-12-31 (cookies 244, 1,070); HTTPBytes/RESULTS.md round 2 defects -->

### 5.4 Structured fields

Newer fields share one grammar, **structured fields** ([RFC 9651](https://www.rfc-editor.org/rfc/rfc9651)): lists,
dictionaries, numbers, strings, and byte sequences, always written the same way. `Priority: u=2, i`, which says how
urgent a response is, is a dictionary with two members. Our parser walks these too and never builds them. Strings and
byte sequences come as spans, and are unescaped or decoded when you ask.

A dictionary of six members takes 383 cycles, and 605 in `sfv`, the Rust library, with one allocation. Swift's own
library for them builds a tree of values: 1,000 dictionaries took it 22 ms on the M1 Max, where ours took 196 µs. The
comparison isn't quite fair, since a tree can be kept and asked twice. But most callers want one member, once.
<!-- src: HTTPBytes/Sources/HTTPBytes/StructuredFields.swift, Priority.swift; HTTPComparison/RESULTS.md 2026-12-31 (383; sfv 605, 1.00 mallocs); HTTPBytes/RESULTS.md final-1 rows (196 µs, 22,000 µs) -->

### 5.5 URLs as they stand

A URL has parts: scheme, host, port, path, query, fragment. And it may need cleaning up: spaces encoded, `/a/../b`
turned into `/b`, a missing `/` added. `HTTPURL` reads what people type and what servers send in `Location`, with the
leniency that curl has. Done naively that is a pass for each part and one for each rule.

Nearly every URL needs none of it. So one pass answers the only question that usually matters: **is there anything to
change?** It takes 64 bytes at a time. The masks give the end of the host, the first `?`, and whether there is anything
unusual. If there isn't, the parts' places are the result. A `#`, a `%`, or a dot after a slash gets a second look. A
space, a control character, or a byte beyond ASCII sends the URL the old, complete way from the start.

That takes 148 cycles for a usual URL. ada, the C++ library inside Node.js, takes 201 for the same ones, and it does
more: it normalizes as browsers do. For URLs of 65 to 512 bytes ada was ahead on the M1 Max, with 185 and 237 cycles to
210 and 247.

A URL of up to 64 bytes is kept inside the `HTTPURL` value, so it needs no memory of its own. One with a password never
is, since copies of the value would leave it behind in memory.
<!-- src: HTTPBytes/Sources/HTTPBytes/URLAsItStands.swift, URL.swift; HTTPComparison/RESULTS.md 2026-12-31 (148, ada 201); HTTPBytes/RESULTS.md "2026-12-27: every hot path" (65 to 512 bytes: ada 185 and 237, HTTPBytes 210 and 247) -->

## 6. HPACK and QPACK: fields, compressed

### 6.1 Saying it once

A browser that loads a page may send eighty requests to one server, and nearly everything in their heads is the same:
the same `user-agent` of 120 bytes, the same cookies. HTTP/2 compresses heads with **HPACK**, which has two ideas.

**Tables.** Both sides have a **static table** of 61 common fields, fixed for ever: entry 2 is `:method: GET`. (HTTP/2
writes a request's method, scheme, server, and path as fields too, with names that begin with a colon.) And both keep a
**dynamic table** of fields that were sent lately on this connection. A field that is in either is sent as its number,
in one byte or two. One that isn't is sent in full, and may be added to the table on both sides.

**A Huffman code.** Strings that are sent in full use a code in which frequent characters take few bits: 5 for `e`, 8
for `X`, up to 30 for a control character.

The RFC has an example of three requests to `www.example.com`. What to look at is how the table fills, and how the
requests shrink:

<!-- viz: http-hpack-table -->
| Request | Its fields | As HTTP/1.1, bytes | Sent, bytes | The dynamic table afterwards, newest first |
|---|---|--:|--:|---|
| 1 | GET, http, `/`, www.example.com | 41 | 17 | 62: `:authority: www.example.com` |
| 2 | the same, and `cache-control: no-cache` | 66 | 12 | 62: `cache-control: no-cache`; 63: `:authority: www.example.com` |
| 3 | GET, https, `/index.html`, the same server, `custom-key: custom-value` | 77 | 24 | 62: `custom-key: custom-value`; 63: `cache-control: no-cache`; 64: `:authority: www.example.com` |

In request 1 three fields are single bytes from the static table (`82`, `86`, `84`), and the server's name is sent in
full, 14 bytes with its length, and added to the table. In request 2 that name is the single byte `BE`, which is entry 62.
New entries get number 62 and push the others up. In request 3 the name has number 63 (`BF`).
<!-- /viz -->
<!-- src: RFC 7541 Appendix C.4 (https://www.rfc-editor.org/rfc/rfc7541.txt): 8286 8441 8cf1 … (17 bytes), 8286 84be 5886 … (12), 8287 85bf 4088 … (24); HTTP/1.1 sizes computed: 16 + 23 + 2 = 41, + 25 = 66, 26 + 23 + 26 + 2 = 77 (the scheme isn't in them); Huffman lengths Appendix B: 'e' 5, 'X' 8 -->

Compression has a danger that shaped it. If an attacker can add text to a request and see its compressed size, they can
find out a secret in the same request letter by letter. That is why HPACK only ever matches whole fields, and why
passwords are sent as **never indexed**, which forbids everyone on the way to put them into a table.

### 6.2 Huffman decoding, two characters a step

A Huffman code is a tree: read a bit, go left or right, and at a leaf you have a character. Bit by bit that is five to
eight unpredictable branches a character. The usual remedy is a table that takes the next few bits as an index and
answers with a character and its length. Ours takes 14 bits. That is enough for two characters of 5 to 7 bits each, so
most lookups give two:

<!-- viz: http-huffman -->
**`www.example.com` in HPACK's Huffman code.** Type a text of your own in the figure. For this one:

| Lookup | The next 14 bits | Characters | Bits used |
|---|---|---|--:|
| 1 | `11110001111000` | `w` `w` | 14 |
| 2 | `11110000101110` | `w` `.` | 13 |
| 3 | `00101111100100` | `e` `x` | 12 |
| 4 | `00011101001101` | `a` `m` | 11 |
| 5 | `10101110100000` | `p` `l` | 12 |
| 6 | `00101010111001` | `e` `.` | 11 |
| 7 | `00100001111010` | `c` `o` | 10 |
| 8 | `10100111111111` | `m` | 6 |

15 characters, 89 bits, and 7 bits of ones to fill the last byte: 12 bytes. Each lookup takes two characters if both
codes fit in 14 bits.
<!-- /viz -->
<!-- src: RFC 7541 Appendix B and C.4.1 (f1e3 c2e5 f23a 6ba0 ab90 f4ff, 12 bytes); HTTPBytes/Sources/HTTPBytes/Huffman/HPACKHuffman.swift (decodeTableBits 14, up to two symbols an entry). The lookups computed by a script from the code table -->

Three details make the loop short:

- **Four lookups for each refill.** A 64-bit register is filled with at least 56 bits, and four lookups take 14 each at
  most. So within the four nothing has to be checked.
- **The end looks like more input.** A string's last byte is filled up with ones, and the decoder reads on as if ones
  followed for ever. They are the beginning of a special code that means "end", so the last characters take the same
  path as all others.
- **Validation rides along.** Each entry of the table has a bit that is set if one of its characters is forbidden in a
  field (NUL, CR, LF). All entries are ORed together, and one look at the result at the end replaces a second pass over
  the string.

Encoding goes the other way: up to eight characters' codes are merged into one word and then stored at once. If the code
turns out no shorter than the text, the text is sent as it is.
<!-- src: HPACKHuffman.swift header comment, huffmanDecodeLoop -->

### 6.3 The dynamic table: one piece, and no renumbering

The table is a queue: new entries at one end, old ones evicted at the other when it is full (4,096 bytes unless agreed
otherwise). The obvious form is an array of pairs of strings, with two allocations for each new field. And since a new
entry gets number 62 and all others move up, an index by number seems to need renumbering.

- **All strings are in one block of memory twice the table's size.** An entry that wouldn't fit before the block's end
  goes to its beginning and leaves a gap. With twice the room there is always space for that, so an entry is never in
  two pieces, and can be handed out as one span. In a plain ring any string may wrap, and every reader needs a second
  case or a copy.
- **Entries are numbered by when they came**, and that number never changes. HPACK's number is a subtraction from the
  newest.
- **The encoder finds a field through two hash chains**, one for name and value together and one for the name alone.
  Chains are linked by those numbers. Evicting an entry costs nothing: a chain ends where it reaches a number older than
  the oldest entry still there.
- **What is known about a field is kept with it**: the name's number among the known ones, and that its characters are
  valid. A server that sends the same `content-type` in a thousand responses has it checked once.

What to put in is a choice, and we made nghttp2's: paths, lengths, and dates stay out, as they won't come again, and
short cookies and credentials are never indexed.
<!-- src: HTTPBytes/Sources/HTTPBytes/FieldTables/DynamicFieldTable.swift (byteCapacity = 2 × capacity; place), DynamicFieldIndex.swift, FieldIndexingStrategy.swift; RFC 9113 6.5.2 (4,096) -->

### 6.4 Where a decoded field lives

HTTP/1.1's fields are in the receive buffer, as they were sent. A compressed field has to be somewhere else, and there
are five cases. The view that the caller gets looks the same for all:

| How the field was sent | Where its bytes are | Copied |
|---|---|---|
| A number in the static table | constant data in the program | no |
| A number in the dynamic table | the decoder's table | no, only when it was added |
| In full, as plain bytes | the received block | no |
| In full, Huffman coded | the decoder's scratch buffer | decoded into it |
| In full, and added to the table | the table | once, into it |

The memory is made once for the connection, and nothing is allocated for a block or a field. ls-hpack, in C, allocates
up to four times for each block of these rows, and nghttp2 two to ten times. A request's fields take us 940 cycles to
decode, cursed-http 1,260, nghttp2 2,270, and the two Rust libraries we tried 6,765 and 157,734.
<!-- src: HTTPBytes/Sources/HTTP2/HPACKDecoder.swift; HTTPComparison/RESULTS.md 2026-12-31, HPACK decoded (ls-hpack 0.35–4.09 mallocs, nghttp2 2.39–9.64; 940, 1,260, 2,270, httlib-hpack 6,765, loona-hpack 157,734) -->

### 6.5 Writing fields straight from text

For a while our encoder was the fastest we knew, and the measurement behind that was wrong. It encoded from an
`HTTPFieldStore`, which already knows each name's number. A program has names and values as text. It had to fill the
store first, and that took longer than encoding. Once every library was given the same text, nghttp2 was ahead.

So there is a path from text now. The four fields that every request has are written at once, with `GET`, `https`, and
`/` recognized as the single bytes that they become. The others are looked up and written one by one from wherever they
are. A request takes 735 cycles that way, and 1,648 through a store made for it; nghttp2 takes 1,155.

Strings are encoded in place. A string is never written longer than it is, and an integer has a largest size. So room
for the whole block is made once, the block is written into it, and the frame's header is filled in before it
afterwards.
<!-- src: HTTPBytes/Sources/HTTP2/HPACKEncoder.swift (encodeRequest, encodePseudo); HTTPComparison/RESULTS.md 2026-12-31 (735; store made too 1,648; nghttp2 1,155); HTTPBytes/RESULTS.md "2026-12-27: every hot path" -->

### 6.6 QPACK: a table that arrives separately

HPACK needs everything to arrive in order, since each block may change the table for the next. QUIC's streams are
independent, so a response could arrive before the one that filled its table. HTTP/3 therefore has **QPACK**. Changes to
the table travel on a stream of their own, and each block says how many insertions it needs to have seen (its **Required
Insert Count**). If they haven't come, the block is **blocked** and has to wait.

- **The caller keeps what waits.** `begin(_:stream:)` returns `false` for a block that came too early, and the decoder
  notes two words about the stream. The bytes stay in the transport's buffer. Copying them into a pool would be a second
  copy of what QUIC already holds.
- **No request of ours waits.** The encoder treats the server as if it allowed no blocked streams. A field goes into the
  table, and is referred to only once the server has said that it arrived.
- **Insert on the second sighting.** In HPACK adding a field is free; in QPACK its value goes out on the other stream as
  well. Values that come once would push out entries that were still useful. So a field is added the second time it is
  seen.
- **Entries near the end of their life aren't used.** One that will be evicted soon is copied to the front first, by a
  short instruction, and the copy is used. So nobody refers to it when its room is needed.

With these, 383 real responses take 53,137 bytes with a table of 4,096, and 53,087 from ls-qpack, the library whose
ideas the last two are. When acknowledgements come late, ours are up to 35% smaller. Decoding shares HPACK's Huffman
code and tables: a request takes 885 cycles, cursed-http 1,288, and ls-qpack 1,630.

Acknowledgements for the table go into a buffer that is made with the decoder and can't be skipped. A dropped one would
have stopped the server from ever evicting that entry. A reviewer found that, not a test.
<!-- src: HTTPBytes/Sources/HTTP3/QPACKDecoder.swift (begin(_:stream:)), QPACKEncoder.swift; HTTPBytes/RESULTS.md "2026-11-23: QPACK encoder: draining, Duplicate, names alone" (bytes); HTTPComparison/RESULTS.md 2026-12-31 (401 requests, 4 KB table: 885, 1,288, 1,630); https://www.rfc-editor.org/rfc/rfc9204.txt section 2 -->

## 7. HTTP/2 and HTTP/3 connections

### 7.1 From frames to events

An HTTP/2 frame is 9 bytes of header and a payload:

| Bytes | 0–2 | 3 | 4 | 5–8 | 9 and on |
|---|---|---|---|---|---|
| Holds | payload's length | type | flags | stream | the payload |

Most frames are the protocol talking to itself. `HTTP2ClientConnection` deals with those and goes on, and the caller
sees only what belongs to a response:

| Frame | What the connection does | What the caller sees |
|---|---|---|
| DATA | checks both windows and the `Content-Length`, from the header alone | slices of its own buffer, as they arrive |
| HEADERS, CONTINUATION | joins the pieces: 64 at most, and twice the limit for fields in bytes | a status, then one field at a time |
| WINDOW_UPDATE | adds to a window (§7.3) | nothing |
| SETTINGS, PING | applies them, and queues the answer | nothing |
| RST_STREAM | forgets the stream | a reset |
| GOAWAY | opens no new streams | the last stream served, then a reset for each one past it |

**A DATA frame needn't be whole.** Only its header must be. A frame of 16 KB that comes in three receives is three
events, and nothing waits for the rest.

**A block of fields is copied once**, into a buffer of the connection's own. It may come in several frames and has to be
decoded in one piece. The copy also means that the caller's buffer is free again before the first field is handed out.

An error in one response resets its stream, and the connection goes on. An error in the connection is thrown, and every
later call throws it again.
<!-- src: HTTPBytes/Sources/HTTP2/ClientConnection.swift, ClientConnectionFrames.swift (advance, receiveData, receiveFrame), FieldBlockBuffer.swift, ClientTypes.swift; RFC 9113 section 4.1 -->

### 7.2 The usual frame first, whole

Read by the book, a frame's header is four fields, and each has to be tested: is the length allowed, is the type known,
which flags are set, is the stream open? For DATA without padding, which is nearly every frame of a download, all those
tests say yes. So they are asked together. Eight bytes are loaded as one word, and one comparison says whether type and
flags are the usual ones:

```swift
struct HTTP2FrameHeader {
    /// The payload's length, the type, the flags, and the stream but for its last byte.
    private let word: UInt64
    let stream: UInt32
    …
    /// DATA, with no flag but END_STREAM.
    @inline(__always) var isPlainData: Bool { word & 0xFF_FE00_0000 == 0 }
}
```

And `next` begins with a function that handles only this: more of a DATA frame that has begun, or a new one. It checks
the windows and the length, returns the slice, and is done. Anything it doesn't recognize goes the long way, where all
the rules are. On the M1 Max that took a frame of 16 KB from 61 cycles to 28. Here it takes 26.3, and cursed-http, in C,
takes 25.1.

Fields get the same treatment. Each one of a response would have to be tested for the names that mean something to the
protocol and for those that HTTP/2 forbids. The name's number says at once that none of this applies, and if the decoder
knows its characters to be good, the field goes straight to the caller.

In HTTP/3, `next` is a small choice, inlined into the caller, between that quick function and a call to the rest.
Registers that the long way needs are then saved only when it is taken. The same split in HTTP/2 made requests dearer,
because there most calls go the long way, so `next` stayed whole. Nobody would have guessed that; we measured both.
<!-- src: HTTPBytes/Sources/HTTP2/FrameParser.swift (HTTP2FrameHeader), ClientConnectionFrames.swift (takeData), HTTP3/ClientConnection.swift (next, nextEvent), HTTPBytes/ResponseSection.swift (takesPlainly); HTTPBytes/RESULTS.md "2026-12-27: every hot path" (61 → 28, M1 Max); HTTPComparison/RESULTS.md 2026-12-31 (26.3, 25.1) -->

### 7.3 Flow control: how much may be on its way

If a server sends faster than the program reads, the bytes have to be somewhere. **Flow control** limits them: the
receiver grants a **window**, a number of bytes that may be sent before it says more. TCP has one for the connection.
HTTP/2 needs one for each stream too, or a body that nobody reads would stop all the others.

Our connection buffers nothing, so its windows cost no memory, and they are large: 32 MB for a stream and 64 MB for the
connection. The connection subtracts what arrives, and when half of a window is used it opens it again with one frame of
13 bytes. Downloading 1 GiB in frames of 16 KB took 65 such messages. With windows of 1 MB it took 2,049, and about the
same time.

**A reader that keeps data opens the window itself.** Opening on arrival suits whoever is done with the bytes at once. A
program that may stop in the middle of a body sets `opensWindowsOnArrival` to `false`. Then a stream's window opens only
as the program says that it has consumed something, and the server stops sending that one body. The connection's window
still opens on arrival, so the others go on.

**A window can also be too large for the neighbors.** On a slow link the whole window of a download waits in some
router's queue, and a small answer that comes after it waits behind it: 1 MB at 20 Mbit/s is 0.4 seconds. For clients
that share a connection among many requests, `ReceiveWindow` in Bytes therefore watches how fast bytes are consumed.
Each body begins with its whole window, so short ones never wait. Once a long one has stopped getting faster, its server
is told of less, until about one and a half times as much is on its way as the path holds. On the M1 Max, through a
relay with 50 Mbit/s and 70 ms, a small answer beside a download took 169 ms over HTTP/2 before and 84 to 91 after, and
the download was as fast.
<!-- src: HTTPBytes/Sources/HTTP2/ClientTypes.swift (streamWindowSize, connectionWindowSize, opensWindowsOnArrival, windowsFollowPath); HTTPBytes/RESULTS.md "2026-12-23: an HTTP/2 client connection" (M3 Ultra; 2,049, 257, 65, 2 sends); Bytes ReceiveWindow.swift; swurl/RESULTS.md "2026-12-29: windows that follow the path" (M1 Max) -->

### 7.4 Streams that take turns

Each frame names its stream, and the connection has to find what it knows about it. A hash table would do. But the
stream is nearly always the one of the frame before, so we looked there first and then searched from the beginning of
the list.

Then we looked at what servers do with several responses at once: they send one frame of each in turn. The first look
was wrong every time, and the search grew with the number of streams. Now `takeData` looks at the last stream's place,
and then at **the one after it**. If neither is right, the search begins there and goes around. The table has millions
of instructions for the same number of frames of 1 KB, on the M1 Max:

| Streams taking turns | HTTP/2, before | HTTP/2, now | HTTP/3, before | HTTP/3, now |
|---|--:|--:|--:|--:|
| 2 | 4.17 | **1.68** | 6.23 | **3.14** |
| 10 | 4.53 | **1.68** | 6.59 | **3.14** |
| 100 | 8.59 | **1.68** | 10.64 | **3.14** |
| 100, in random order | 8.48 | **7.48** | 10.52 | **9.65** |

With turns, the number of streams no longer matters. The second look is written out where it is needed. As a function
call it made HTTP/3's small exchanges 1.6% dearer, since a call has registers to save on every frame, even when it isn't
made.
<!-- src: HTTPBytes/RESULTS.md "A frame's stream is searched from the slot after the last one" (M1 Max, instructions) -->

### 7.5 Sending around bytes that stay put

An upload's body has to be cut into frames, with a header before each. Copying header and body together into an output
buffer is the simple way, and for 100 MB it is 100 MB of copying.

Instead the connection keeps its own bytes in one small buffer, and a list of **splices**: so many bytes of its own,
then so many of the caller's. The driver sends one after another, each from two places at once, and says how many bytes
the socket took. Here is a POST of 40,000 bytes to a server that takes frames of 16,384:

<!-- viz: http-splices -->
| Step | The queue: own bytes + body's | Waiting, bytes |
|---|---|--:|
| The stream is opened: a head of 70 bytes | 70 | 70 |
| `sendData(40,000)`: three frames, each with a header of 9 bytes | 79 + 16,384, 9 + 16,384, 9 + 7,232 | 40,097 |
| A PING arrives, and its answer of 17 bytes is queued | 79 + 16,384, 9 + 16,384, 9 + 7,232, 17 | 40,114 |
| The socket takes 30,000 bytes | 0 + 2,856, 9 + 7,232, 17 | 10,114 |
| It takes the rest | none | 0 |

The head's size is an example. The rest follows from the protocol. The body's bytes never move: each block of them in
the queue is a count.
<!-- /viz -->

- **The body is never copied here.** The caller keeps it where it is until `didSend` has counted it.
- **A frame that was begun is finished**, even if the stream is cancelled meanwhile. Otherwise the server would read the
  next frame's header as part of this one's payload.
- **There are at most 16 frames in the queue**, 256 KB of the usual size, which is about what a socket takes. The list
  is an `InlineArray` inside the connection, so it is never allocated. An answer to a PING has to wait behind a frame
  that has begun, so frames are never larger than 256 KB, whatever the server allows.
- **A window is used up when a frame is queued.** `sendData` returns how much it framed. If that is less than it was
  asked for and the queue is empty, a window is shut, and the thing to do is *receive*.

A frame of 16 KB costs 44 cycles to send, where nghttp2 takes 93, h2 630, and cursed-http 933.
<!-- src: HTTPBytes/Sources/HTTP2/ClientConnection.swift (Splice, maximumSplices 16, maximumDataFrameSize 256 << 10, openStream, sendData, segment(at:), didSend); figures computed: 70+9+16384, 9+16384, 9+7232, 17 = 40,114; after 30,000: 2,856 / 7,241 / 17; HTTPComparison/RESULTS.md 2026-12-31 (16 MB sent: 44.4, nghttp2 93.3, h2 630, cursed-http 933) -->

### 7.6 HTTP/3: the same, stream by stream

In HTTP/3 the streams are QUIC's, so there are more places where bytes can wait, and fewer rules about them.

- **Each stream has its own output.** The control stream's comes first, then QPACK's two, then the requests'. A stream
  whose send buffer is full is passed over, and holds up no other.
- **There are no windows here**, as flow control is QUIC's. And a DATA frame may have any length, so a large upload
  needs few headers.
- **A frame's header can be cut anywhere.** It is two integers of 1 to 8 bytes each. If they don't end in what has come,
  they are collected in 16 bytes inside the stream's state, and the caller's bytes are used up as always.
- **A block of fields is copied into its own stream's buffer**, since several responses can be in the middle of their
  heads at once. HTTP/2 needs one such buffer: there a head can't be interrupted.
- **A response whose fields wait for QPACK's table** leaves its bytes unconsumed, so the transport's flow control holds
  the server back by itself.

An exchange takes 794 cycles here and 1,802 in nghttp3, the C library behind curl.
<!-- src: HTTPBytes/Sources/HTTP3/ClientConnection.swift (Output, nextSegment, sendData), ClientConnectionFrames.swift (HTTP3PartialHeader); HTTPComparison/RESULTS.md 2026-12-31 -->

### 7.7 What a server can't make it do

A connection that answers has to be careful whom it answers. Each of these limits exists because an attack does:

- **Answers waiting to be sent** may take 16 KB. A server that sends PINGs and reads nothing loses the connection, with
  an error that the protocol calls ENHANCE_YOUR_CALM.
- **Frames that carry nothing** are counted: 10,000 without progress between them. Data earns some back, and so does
  time.
- **Blocks of fields** may have 300 KB, and come in at most 64 pieces. A flood of CONTINUATION frames, each nearly
  empty, is a known attack.
- **A cancelled stream is remembered for a while**, so that what was on its way is skipped and still counted. Otherwise
  both sides would disagree about the window for ever.
<!-- src: HTTPBytes/Sources/HTTP2/ClientTypes.swift (maximumPendingReplyByteCount, maximumIdleFrameCount, maximumHeaderListSize), ClientConnectionFrames.swift (abandon) -->

## 8. TLS for a request

### 8.1 The handshake

TLS 1.3 takes one round trip. The client's first message, the **ClientHello**, has everything the server needs to answer
with keys: which ciphers the client has, the server's name, the protocols it would like to speak (**ALPN**: `h2`,
`http/1.1`), and its halves of one or more **key exchanges**. In a key exchange each side makes a secret number and
sends something computed from it. From its own secret and the other's message, each computes the same key, and a
listener who has both messages can't.

The server answers with its half, and from there on everything is encrypted: its certificate, a signature that proves
that it has the certificate's private key, and a **Finished** message that authenticates all that was said before. The
client checks these, sends its own Finished, and the request can go out in the same packet.

`TLSClientConnection` offers a **hybrid** exchange first: X25519, an elliptic curve, together with ML-KEM-768, which a
quantum computer shouldn't be able to break. Recorded traffic is then safe even if one of the two falls. X25519 by
itself goes along for servers that don't know the hybrid.

A small request on a connection of its own costs swurl 161 µs of processor time over TLS, and 10 µs on a connection that
is there already. So a client that opens a connection for every request spends most of its time here. Three cures are
worth having: keep connections, resume sessions (§8.3), and check a certificate once (§8.2).

After the handshake the connection is small. The key shares, the transcript, and the handshake's keys live in a block of
their own, which is cleared and released as soon as they are no longer needed. That took the structure from 7,840 bytes
to 1,872.
<!-- src: Bytes/Sources/BytesTLS/TLSClientHandshake.swift (offers X25519MLKEM768 first), TLSKeyShares.swift, TLSHandshakeWork.swift; Bytes/Benchmarks/RESULTS.md "2026-12-23: a TLS 1.3 client" and "2026-12-27: memory of connections", M7 (sizes); https://www.rfc-editor.org/rfc/rfc8446.txt section 2; swurl/RESULTS.md 2026-12-31: TLS, GET 13 B, new connections ×100: 16.1 ms of CPU; ×1000 on one: 9.95 -->

### 8.2 Certificates

A **certificate** says "this public key belongs to example.com", and is signed by somebody else, whose certificate is
signed in turn, up to a **root** that the computer trusts. Checking the chain means one signature for each step, and the
names, dates, and permitted uses of each. BytesTLS does all of it in Swift, against the roots that are named or those of
the system's file.

Only if it finds no way to a root does swurl ask macOS, which has newer roots and those an administrator added.
Security.framework is loaded at that moment, so no other launch pays for it.

Signatures are the expensive part, and a server that doesn't support resumption sends the same chain with every
connection. So a chain that was found good is remembered for five minutes. It counts again only for the same host, if
every byte of it is the same, and if the time is still within the validity of every certificate in it. Refusals are
never remembered, nor is a chain that was checked against a list of revoked certificates. That the server has the
private key is checked every time. With 500 connections to such a server it took the instructions from 1,070 to 798
million (M1 Max).
<!-- src: swurl/ARCHITECTURE.md ("macOS is asked about trust only when …", "A chain found good isn't checked again for five minutes"); swurl/RESULTS.md "2026-12-26: … certificates checked once" (M1 Max); SystemTrust.swift -->

### 8.3 Resumption and early data

After a handshake the server may send a **ticket**. Shown on the next connection, it lets both sides derive keys from
the last one: no certificate, no signature, and much less work. And with the ticket the client can send **early data**
in its very first packet.

That last step has a catch. Somebody who records the first packet can send it to the server again, and the server can't
tell. So only what is safe to do twice goes early: a `GET` or `HEAD` without a body. If the server refuses early data,
the request is sent after the handshake. If it answers 425 (Too Early), it is made again. If it only hangs up, it may
have acted on it, and the request isn't repeated by itself.

**A ticket is judged before it is used.** On a resumed connection the server shows no certificate, so one that has
expired or been revoked since would go unnoticed. swurl keeps the chain with the ticket and checks it again by the time
and the roots of now. A ticket is filed under everything that makes a connection usable for another request, so one from
a connection that checked nothing is no use to one that does. And each ticket is used once, since somebody on the way
could recognize a client by it. What one connection leaves for the next is kept by a context: a client has one of its
own, and WebSockets and WebTransport sessions share one for the process unless they're given another. The shared one
never keeps what proves who the client is.

What each costs, in millions of instructions for a new connection with a small request (M1 Max):

| | swurl | brew's curl |
|---|--:|--:|
| TLS 1.2, full handshake | 1.35 | 5.76 |
| TLS 1.2, resumed by ticket | 0.53 | 5.75 |
| HTTP/3, full | 1.71 | 6.55 |
| HTTP/3, resumed | 1.23 | 5.85 |
| HTTP/3, resumed with early data | 1.41 | 6.29 |

Early data costs instructions and saves a round trip. Through a relay that adds 20 ms to each, a request over HTTP/3
took 58 ms without it and 32 with it. curl was ahead there, with 27. (curl resumed nothing with that TLS 1.2 server's
tickets.)
<!-- src: swurl/RESULTS.md "2026-12-24: resumed TLS sessions and early data" (M1 Max, second run); swurl/ARCHITECTURE.md "TLS sessions are resumed by Route", "Early data waits for its request" -->

### 8.4 Records in batches

TLS cuts its stream into **records** of up to 16 KB, each encrypted and authenticated by itself. A record can be read
only when it is complete. Records are opened from the buffer they were received into straight into the one they are
parsed in. Decryption has to write its output somewhere, so writing it where it is wanted makes that the only pass over
the data. In memory, a connection receives 4 MB in 525 µs and sends it in 609, and allocates nothing.

That leaves the question of how much to ask for. A fast server's bytes wake a client for every 20 KB or so, and each
time costs a wake-up, a receive, and a round of everything. So over TLS swurl waits until more is there:

- **The wait is given a time, not a size**: what comes in a millisecond at the rate at which bytes have been coming,
  rounded down to a power of two between 8 and 192 KB. Below 8 MB/s that isn't worth a wait.
- **A wrong guess can't hang it.** The kernel is asked to wake us when so many bytes are there *or* 2 ms have passed.
- **It waits only for bytes that are sure to come**: the rest of a body whose length is known, or more of one that has
  already passed 1 MB. Only the HTTP layer knows that, so it tells the connection.

A download of 1 GB over TLS took 1,510 million cycles before and 671 after, on the M1 Max. On slower links the gain is
larger, since there the client woke for nearly every packet: at 40 MB/s, a third of the cycles and 8 context switches
where there had been 11,248. [Fast Networking in Swift](../Bytes/NETWORKING.md#48-waiting-for-enough-not-for-any) has
the rule in detail, with the same figures at any speed.

In the other direction, a body in memory is sealed from where it is. An upload starts with 128 KB of records for each
`send` and grows to 512 KB once the socket has taken a full batch whole. A slow server gets no larger ones: they would
be sealed long before they are sent.

With both, a 100 MB download over TLS costs swurl 17.8 ms of processor time. The next best client needs 46.9.
<!-- src: Bytes/Benchmarks/RESULTS.md "a TLS 1.3 client" (M3 Ultra); BytesSockets/ReceiveBatching.swift; swurl/RESULTS.md "2026-12-24: TLS downloads in batches" (M1 Max); swurl/ARCHITECTURE.md "An upload's batches of records grow"; 2026-12-31 table, TLS GET 100 MB: swurl 17.8, libcurl (brew) 46.9 -->

## 9. QUIC in depth

### 9.1 Why it exists

TCP is more than forty years old and lives in kernels and in every router that looks at packets on the way. Nobody can
change it any more. Three things about it couldn't be repaired from above: it takes a round trip before TLS can begin,
it makes one stream, so that one loss stops everything (§2.3), and a connection is tied to the addresses of both ends,
so that it dies when a phone leaves the house.

QUIC starts again on UDP, which promises nothing and is let through nearly everywhere. Everything that TCP and TLS do
together happens in the program: numbering packets, noticing losses, keeping to the speed of the path, encryption,
streams. Nearly all of it is encrypted, so no router can come to depend on it.

That moves work, too. With TCP, the kernel cuts the stream into packets, acknowledges them, and repeats them, and the
program calls `send` with half a megabyte. With QUIC every packet is the program's. A download of 100 MB in packets of
1,452 bytes is about 70,000 packets, each to be received, decrypted, checked, and put in its place. So the questions of
this chapter are always the same two: how to have few of something, and how to make each one cheap.
<!-- src: https://www.rfc-editor.org/rfc/rfc9000.txt section 1; 100,000,000 / 1,400 bytes of stream data ≈ 71,000 -->

### 9.2 What is in a packet

A **packet** is a header, **frames**, and a tag that authenticates all of it. Frames are what one side says: STREAM
carries bytes of a stream, ACK says what has arrived, MAX_DATA opens a window. A packet has as many as fit. One or more
packets travel in a UDP datagram, normally one.

Each packet has a **number**, and it never comes again. If a packet is lost, its contents go out again in a *new* packet
with a new number. This sounds like a detail, and it is what makes everything after it simpler than in TCP. When a
number is acknowledged, there's no doubt which sending of the bytes arrived.

What a packet number is for, a **stream offset** isn't. "Bytes 4,000 to 5,300 of stream 4" says where bytes belong,
whatever packet brings them. So packets can arrive in any order, and each stream is put together by itself.

Here is a packet being made. We follow `writePacket` in BytesQUIC; the sizes are an example's:

<!-- viz: http-packet -->
| Step | What is written | Where |
|---|---|---|
| 1. The header | first byte `41`, the server's connection ID (8 bytes), and the low 2 bytes of packet number 91,210 | bytes 0–10 |
| 2. An acknowledgement, if one is owed | ACK: 6 bytes that say which packets arrived | 11–16 |
| 3. Stream data, until the packet is full | STREAM: type, stream, offset, length (8 bytes), then 1,400 bytes copied from the send buffer | 17–1,424 |
| 4. Encryption | AES-GCM encrypts bytes 11 to 1,424 where they are, and authenticates the header along with them | 11–1,424 |
| 5. The tag | 16 bytes by which the server sees that nothing was changed | 1,425–1,440 |
| 6. Header protection | 16 bytes of ciphertext, from byte 13 on, are encrypted once more; the result masks 5 bits of the first byte and the packet number | 0, 9–10 |

The whole packet is 1,441 bytes. Up to 1,452 fit an Ethernet frame, and what is left is too little for another stream's
data. It is written once, in the slot of a batch that the next system call sends.
<!-- /viz -->
<!-- src: Bytes/Sources/BytesQUIC/Sending.swift (startPacket, writePacket, writeStream, finishPacket), PacketHeader.swift (numberByteCount), PathSize.swift (ethernet 1452); sizes computed: header 1+8+2 = 11; ACK 1+2+1+1+1 = 6; STREAM 1+1+4+2 = 8, its data at most end − position − 19 = 1,436 − 17 − 19 = 1,400; the rest, 11, is under minimumStreamRoom 32 -->

Only the low bytes of the number are sent, as many as are needed for the other side to know the rest: twice as much as
is still unacknowledged must fit. And the record that is kept of a packet says "bytes so many to so many of stream 4",
never the bytes. That record takes 32 bytes, and if the packet is lost it says what to send again.
<!-- src: PacketHeader.swift numberByteCount (RFC 9000 A.2); PacketSpace.swift SentPacket (32 bytes), SentFrame -->

### 9.3 Protecting a packet

Each packet is encrypted by itself, with AES-GCM or ChaCha20-Poly1305, since it must be readable whatever became of the
others. The cipher needs a **nonce**, a number that is never used twice with the same key, and the packet's number
provides it. This is the whole of it in BytesCrypto:

```swift
package mutating func seal(_ payload: inout MutableRawSpan, number: UInt64, header: RawSpan) -> InlineArray<16, UInt8> {
    let nonce = nonce(number)
    return aead.seal(&payload, nonce: nonce.span.bytes, authenticating: header)
}
```

**Inside a packet, eight blocks go at once.** AES encrypts 16 bytes in ten rounds, each of which has to wait for the one
before. A modern core can begin several rounds in every cycle, so a single block leaves it nearly idle. AES-GCM's
counter mode makes the blocks independent, and its checksum (**GHASH**) can be computed for eight at a time as well. The
figure shows one group of 128 bytes. A packet of 1,441 has eleven.

<!-- viz: http-seal -->
**One group of a packet: eight blocks of 16 bytes, side by side.** One column is one block.

| Step | Row | What it holds | Instruction |
|---|---|---|---|
| 1 | the counters | n, n+1, … n+7 | `add` |
| 2 | ten rounds | each counter is mixed with the key ten times; all eight take a round before any takes the next | `aese`, `aesmc` |
| 3 | the packet | P0 … P7, 128 bytes of frames | `ldp` |
| 4 | the ciphertext | each block of frames XORed with its encrypted counter | `eor` |
| 5 | the products | each ciphertext block times a power of the hash key: H⁸ for the first, H¹ for the last | `pmull` |
| 6 | the sum | all eight products added and reduced once: the checksum so far | `eor` |

Steps 5 and 6 belong to a group that was written two groups earlier, and run in between the rounds of this one: on the
same vector units, in the places that stay free while each round waits for the one before.
<!-- /viz -->
<!-- src: Bytes/Sources/BytesCrypto/AESGCM.swift sealBatches, stitchGroups (groups of 128 bytes, lag 2 when sealing); QUICPacketProtection.swift seal; 1,414 / 128 = 11.05 -->

[Fast, Safe Cryptography in Swift](../Bytes/CRYPTO-OPTIMIZATION.md) explains how this is written in Swift and made to
stay that way. Packets themselves are sealed one after another: each is complete before the next begins, and the batch
is formed by the system call.

**The header is protected too.** The packet number would tell an observer how much was sent, and which packets on two
networks belong to one connection. So it is masked. 16 bytes of the ciphertext, which look random, are encrypted with a
second key, and the result is XORed over the number and five bits of the first byte. The receiver does the same to read
them: the ciphertext is there, so it can compute the same mask.

```swift
let sample = draft.numberOffset &+ 4
let mask = …mask(sample: packet.bytes.extracting(sample..<(sample &+ 16)))
let first = packet.bytes.byte(at: 0) ^ (UInt8(truncatingIfNeeded: mask) & (draft.lengthOffset == nil ? 0x1F : 0x0F))
```

One block of AES is about thirty cycles. An early version held the two possible ciphers in an enum, and finding out
which one it was, with a copy of the key, took as long again. Now both are stored and a flag says which is in use.

In memory, one core receives 5.4 GB/s in packets of 1,452 bytes with AES-128-GCM and sends 3.4. That was measured before
the cipher became faster, and nothing is allocated. ChaCha20, for which processors have no instruction, makes 1.16 and
0.95.
<!-- src: Bytes/Sources/BytesQUIC/Sending.swift finishPacket; BytesCrypto/QUICPacketProtection.swift (QUICHeaderProtection's comment: "a mask is about 30 cycles of AES …"); Bytes/Benchmarks/RESULTS.md "2026-12-23: a QUIC v1 client transport" (M3 Ultra); https://www.rfc-editor.org/rfc/rfc9001.txt sections 5.3, 5.4 -->

### 9.4 Acknowledgements, and why fewer are better

The receiver tells the sender which packets arrived with an **ACK frame**: ranges of numbers, the newest first. The
standard advises one after every second packet, as TCP does. For a fast download that is 35,000 packets a 100 MB that
carry nothing else, each with its encryption and system call here, and its interrupt and decryption there.

What is an acknowledgement for? It tells the sender that there is room for more, and that nothing was lost. The sender
has a whole window on its way. If it hears from us when an eighth of that has arrived, seven eighths keep it busy. So
BytesQUIC counts what arrives in a round trip and acknowledges after an eighth of it, between every 2nd packet and every
64th:

```swift
threshold = roundTrip == 0 || now &- roundStart >= 2 &* max(roundTrip, Recovery.granularity) ? 2 : min(max(count / 8, 2), 64)
```

Three cases are acknowledged at once all the same: a packet that came out of order, since the sender needs to know of
gaps; the end of a stream on a path of 2 ms or more, since the program may not come back for a while, and the server
would send the end again; and two or more packets that have waited a quarter of a round trip.

The same number decides how long to sleep. While a body streams, the socket wakes the program once about as many bytes
are there as one acknowledgement covers. For 160 downloads of 500 KB that took the waits from 14,089 to 1,207 (M1 Max).

**A server can lie.** One that acknowledges packets it can't have received makes a client send faster than the network
allows. So now and then a packet number is left out. An honest server can't acknowledge it. One that does has broken the
protocol, and the connection ends before anything else in that frame is believed. The first is between 64 and 320
packets in, and the distance grows to between 32,768 and 163,840.
<!-- src: Bytes/Sources/BytesQUIC/PacketSpace.swift (AcknowledgementFrequency, didReceive), NumberSkips.swift, Receiving.swift (checkHonesty); https://www.rfc-editor.org/rfc/rfc9000.txt 13.2.2, 21.4; swurl/RESULTS.md "2026-12-24: HTTP/3, one request at a time and many" (kevent 14,089 → 1,207, M1 Max) -->

### 9.5 A loss, noticed and repaired

Nobody tells a sender that a packet was lost. It has to conclude it from silence, and silence has two forms.

**Later packets were acknowledged, and this one wasn't.** Packets may overtake each other, so one missing number proves
nothing. If one that was sent three numbers later has arrived, the packet counts as lost. So does one that is older than
9/8 of a round trip when something after it was acknowledged.

**Nothing comes at all.** If the last packets of a request are lost, nothing after them can be acknowledged. Then a
timer runs out: the **probe timeout**, which is the average round trip and four times what it usually varies by. The
sender repeats what is oldest in two new packets, to provoke an answer, and doubles the time if none comes. Before
anything was measured, a round trip is taken to be 333 ms.

The figure follows the first form, with an upload whose packet 12 is lost:

<!-- viz: http-loss -->
1. Packets 10 to 13 leave, each with the next bytes of stream 4. The record says: 10 has bytes 0 to 1,400, 11 has 1,400
   to 2,800, 12 has 2,800 to 4,200, 13 has 4,200 to 5,600. The bytes stay in the send buffer.
2. Packet 12 is dropped by a router whose queue is full. The others arrive. The server puts 13's bytes behind a gap and
   can't hand them on.
3. The server acknowledges 10, 11, and 13. The client removes the bytes of 10 and 11 from the send buffer. 12 isn't lost
   yet: only one later packet has arrived.
4. Packets 14 and 15 arrive, and an acknowledgement says so. 15 is three after 12, so 12 is lost. The window becomes 0.7
   of what it was, once for this round trip.
5. The record says which bytes 12 had. They go out again in packet 16, before anything new.
6. Packet 16 arrives and closes the gap. The server hands on bytes 2,800 to 8,400 at once, and acknowledges. The
   client's send buffer is empty.
<!-- /viz -->
<!-- src: Bytes/Sources/BytesQUIC/Receiving.swift (receiveAcknowledgement, acknowledge, detectLoss, frameWasLost), Recovery.swift (packetThreshold 3, lossDelay 9/8, probeTimeout, initialRTT), QUICClientConnection.swift (timeout, repeatOldest), StreamBuffers.swift SendBuffer; https://www.rfc-editor.org/rfc/rfc9002.txt 6.1, 6.2 -->

The receiving side has a lesson of its own. While a lost packet is on its way again, nothing after it can be read, so
everything that arrives in that round trip waits in the receive window, and the next round trip's on top of it. With a
window of 8 MB a server with a long, fast path stood still for a whole round trip after its first loss. It is 24 MB for
a stream now and 48 for the connection, and the memory is taken only as bytes come.
<!-- src: QUICClientConnection.swift QUICConfiguration.streamReceiveWindow (comment), swurl/RESULTS.md "2026-12-24: HTTP/3 over a network with delay and loss" -->

### 9.6 How fast to send

No one tells a sender how much the path can carry, either. If it sends too much, a queue at the narrowest place fills
and then drops packets. **Congestion control** is the art of guessing. The **congestion window** is how many bytes may
be unacknowledged at once. Dividing it by the round trip gives the speed.

**At first the window doubles** each round trip, from about 12,000 bytes: **slow start**, which is slow only by name.
The traditional signal to stop is a loss, by which time a whole queue's worth is about to be lost. HyStart++ stops
earlier. When the shortest round trip of a round is clearly longer than the last round's, a queue has begun to form.
Then the window grows a quarter as fast for five rounds, to see whether it was that.

**After a loss, CUBIC.** The window drops to 0.7 of what it was, and then follows a cubic curve: quickly back towards
the old size, slowly around it, and faster again beyond, if the path has more now. For a window of 1,000 packets that
means 700 after the loss and nine seconds until it is back at 1,000, whatever the round trip is. That is fair to
connections with a long path, and it is also why a path that loses packets by chance stays slow: each loss is taken for
a full queue.

**Packets are spread over the round trip.** If a whole window leaves at once, it arrives as one burst in front of the
narrowest place. The **pacer** lets packets go at 1.25 times the average speed (twice, in slow start), in groups of ten
packets or two milliseconds' worth, whichever is more. On paths under 2 ms there is no pacing, as timers are coarser
than the gaps would be.

**One acknowledgement shouldn't release one packet.** When the window is full, each acknowledgement opens it by a packet
or two. If those leave at once they are acknowledged alone too, and it stays that way for the rest of the transfer: a
wake-up and a system call for each packet, 39,561 calls for 64 MB. So with a full window, data waits until an eighth of
it is open, or eight packets, if that is less. More acknowledgements are sure to come, since most of the window is on
its way. On the M1 Max this and some smaller rules of the kind took the processor time of an upload from 5.4 µs a KB to
between 2.0 and 2.2.

The rule has an exception, and we found it the hard way. A client may send data right after its last handshake message.
If that message is lost, the server can't read the data, and acknowledges nothing. The data had filled the window, and
the lost message waited for room in it that only an acknowledgement could make. After forty seconds the connection timed
out. What the handshake has to say doesn't wait for the window.
<!-- src: Bytes/Sources/BytesQUIC/Congestion.swift (CongestionWindow: decrease 0.7, steepness 0.4, initial min(10 × size, max(14720, 2 × size)) = 12,000 at 1,200 bytes; SlowStart; Pacer), Recovery.swift updateHold; cube root of (300 / 0.4) = 9.09 s; RFC 9438, RFC 9406; Bytes/Benchmarks/RESULTS.md "2026-12-27: QUIC's sending in bursts" (M1 Max); LESSONS.md "One session for many tasks, and QUIC in bursts" -->

### 9.7 Streams

Every request of HTTP/3 is a stream of its own, and a program that uses WebTransport may open one for every message. So
a connection may have thousands that carry a hundred bytes each, and opening, finding, and ending a stream is the work
then, not its data.

- **A stream is found by one lookup** in a hash table of stream IDs, and the one used last is tried before that. The
  server chooses some of the IDs and could pick many that fall on the same place, which would make each lookup a search.
  So 47 bits of the table's multiplier are random, and new for each connection.
- **Only streams with something to send are looked at.** They are in queues: one for data, one for data that waits for
  the connection's window, and one for control frames. A stream that still has data when a packet is full goes to the
  back, so all get their turn.
- **Memory comes with the first bytes, and small**: 1 KB from a pool, where it once was 16 KB for every stream.

Receiving 1,000 streams of 90 bytes that are all open at once took 7.5 million instructions before and takes 2.0 now,
about as many as with eleven at a time. 744 allocations became none (M1 Max).
<!-- src: Bytes/Sources/BytesQUIC/StreamTable.swift, Streams.swift, Sending.swift writeStreams; Bytes/Benchmarks/RESULTS.md "2026-12-27: a stream a message, datagrams, reliable resets" (M1 Max) -->

### 9.8 The send buffer, in blocks

What a stream sends has to be kept until it is acknowledged, since it may have to go out again. With TCP the kernel does
that. Here it's the connection's memory, and its obvious form is a **ring** for each stream: a buffer whose size is a
power of two, written at one end and drained at the other, and doubled when it is full.

Doubling has two costs. The contents are copied, and the old ring is freed. One upload hardly notices. With a hundred at
once, rings of 16, 32, 64, and 128 KB were made and freed all the time, and `malloc` kept pages of every size for the
next one that would need them. The process held 23 to 45 MB where 7 were in use. This is **fragmentation**.

Now all streams of a connection take their memory from one pool, in **blocks** of 16 KB. A stream's bytes are in as many
as it takes, and a small table has their addresses.

<!-- viz: http-blocks -->
One stream that sends 60,000 bytes. Blocks are 16,384 bytes each.

| Step | The stream's blocks | Blocks in the pool |
|---|---|--:|
| The program writes 60,000 bytes | four: three full, the fourth with 10,848 bytes | 0 |
| The first 40,000 are sent | the same four: sent bytes stay | 0 |
| 20,000 are acknowledged | three: the first block has nothing left that is kept, and goes back | 1 |
| The program writes 20,000 more | four: 5,536 bytes fill the last block, and the rest needs one from the pool | 0 |
| All is sent, and 50,000 are acknowledged | two | 2 |
| Everything is acknowledged | none | 4 |

Growing copies nothing, and the pool and `malloc` see only one size. A stream with few bytes gets a block of 1 or 4 KB
instead.
<!-- /viz -->

- **Growing copies nothing.** Another block is added to the table. A ring of 1 MB had copied 1 MB on its way there.
- **Memory follows what is kept.** An acknowledgement that empties a block gives it back at once, and the next stream
  takes it.
- **A block has no header.** With one it would be a few bytes larger than a size that `malloc` has, and take the next. A
  free block holds the address of the next free one in its own first bytes.
- **Most packets are copied from one block.** One in twelve or so crosses a border, and that case is a function of its
  own, out of line.

Uploading on 100 streams takes 11 MB now, with the same instructions as before, and runs at 323 MB/s, where the Rust
clients make 225 and 214 with 5 to 6 MB. What is left is mostly the limit that all streams share: 4 MB of unacknowledged
data at first, up to 64 MB on a long path.
<!-- src: Bytes/Sources/BytesQUIC/SendBlocks.swift (BlockPool: 1 KB, 4 KB, 16 KB; SendBlocks: room, grow, growTable, trimStart, copy, copyRest); Writeups/Comparisons-Plan-2026-12-30.md NET1 and LESSONS.md "Where ours lost on the M3 Ultra" (23 to 45 MB, 7 in use, 68% fragmentation, 8 to 12 MB after); WebTransportComparison/RESULTS.md 2026-12-31 (upload on 100 streams: 323 MB/s, 11.0 MB; 225, 5.53; 214, 5.23); 16,384 / 1,400 = 11.7; figures computed: 60,000 = 3 × 16,384 + 10,848; room 65,536 − 60,000 = 5,536 -->

### 9.9 Larger packets

A packet may be as large as the path carries, and the path doesn't say how much that is. Every path for QUIC carries
1,200 bytes. To find out more, a connection sends a **probe**: a packet of a larger size with nothing in it. If it is
acknowledged, that size works. If it is lost, this isn't taken for congestion, and after three losses the size isn't
tried again. `PathSize` tries 1,452 bytes first, which is what Ethernet leaves, and then up to what the socket takes.

It does so only with 32 KB or more to send, so a small request never pays for a probe. For 20 MB the larger size took
the number of packets from 18,401 to 15,080, and the system time from 0.11 to 0.06 s. Over loopback, where packets may
have 9,216 bytes, it is about 2,360. When packets of the size in use keep vanishing, because a route has changed, the
size goes back to 1,200.
<!-- src: Bytes/Sources/BytesQUIC/PathSize.swift; Bytes/Benchmarks/RESULTS.md "2026-12-23: a QUIC v1 client transport" (M3 Ultra: 18,401, 15,080, about 2,360); RFC 9000 14, RFC 8899 -->

### 9.10 Connection IDs, and moving

TCP knows a connection by its four numbers: two addresses and two ports. QUIC gives a connection an ID of its own, which
each side chooses for the packets it wants to receive. Two things follow. Many connections can share one socket, since
the ID says whose a packet is. And a connection can survive a change of address (**migration**): a phone that goes from
Wi-Fi to the mobile network sends its next packet from there, and the server recognizes the ID.

We use the first and not the second. A connection with a socket of its own needs no ID, and the server's packets are 8
bytes shorter. One that shares a socket gets 8 random bytes. Sharing isn't the default: every connection would come from
one port, by which those on the way could link them, and a socket of its own costs only some 8 µs (M1 Max). Migration
isn't built: a client of ours whose network goes away makes a new connection, resumes its session, and sends the request
again if that is safe. swurl's client for tasks notices a dead path when what it sent stays unacknowledged for half a
second. In a test that took the network away, the next answer came after 0.54 s, and after 6.9 s from URLSession (M1
Max).
<!-- src: Bytes/Sources/BytesQUIC/ConnectionIDs.swift, QUICClientConnection.swift (header comment: out of it, by design: migration and preferred addresses); swurl/ARCHITECTURE.md "A connection that has died without a word"; swurl/RESULTS.md "2026-12-29: AsyncClient for an app and its one backend" (0.54 s, 6.93 s) -->

### 9.11 Messages that may be lost, and data before the handshake

**Datagrams.** Some data is worthless when it is late: a position in a game, a moment of sound. QUIC's DATAGRAM frames
([RFC 9221](https://www.rfc-editor.org/rfc/rfc9221)) arrive whole or not at all and are never repeated, but are
encrypted and count against the congestion window like the rest. They have one buffer each way, which drops its oldest
when it is full. They and streams take turns at beginning a packet, so neither can shut the other out. WebTransport
hands them to programs (§11.3).

**0-RTT.** With a ticket from an earlier connection, packets with the request go out along with the ClientHello, under a
key that the ticket gives. What §8.3 says about early data holds here too. One more thing can go wrong, and we met it
with nginx. Its first answer takes two packets; if the second is lost, it has filled its congestion window with an
answer that the client can't yet acknowledge, and doesn't repeat the lost packet before there is room. So a handshake
with early data that isn't over a second after the server's first word is given up, and the request is made again
without.
<!-- src: Bytes/Sources/BytesQUIC/Datagrams.swift, EarlyData.swift; swurl/RESULTS.md "2026-12-29" (Early data over HTTP/3 to nginx could hang) -->

### 9.12 What makes it fast, in one list

| Few of them | Each one cheap |
|---|---|
| system calls: batches of up to 64 datagrams in one `sendmsg_x` or `recvmsg_x` (§10.3) | decrypted in the slot where they were received, copied once, into the stream's ring |
| acknowledgements: one for an eighth of a round trip's packets | eight blocks of AES in flight, interleaved with the checksum |
| wake-ups: for as much as one acknowledgement covers; a full window opens in groups | the usual frame, STREAM, is tested for first, with one comparison |
| packets: as large as the path carries | records of 32 bytes for what was sent, never the bytes |
| sizes of memory: blocks of 16 KB from one pool | no allocation for a packet, a stream, or a datagram |

What it adds up to, against the other ways to download 100 MB over HTTP/3, in ms of processor time:

| Packets of | swurl | libcurl (ngtcp2) | reqwest (quinn) | h3 (quinn) | URLSession |
|---|--:|--:|--:|--:|--:|
| the largest each client takes, over loopback | **25.7** | 64.8 | 342 | 78.5 | 121 |
| 1,452 bytes, as on an Ethernet | **48.1** | 342 | 424 | 397 | 790 |

The second row is closer to what a program sees on a real network. There the number of packets counts, and with it every
item in the left column.
<!-- src: swurl/RESULTS.md 2026-12-31, "In one process": HTTP/3 GET 100 MB; GET 100 MB in datagrams of 1,452 B; BytesSockets DatagramBatch.swift (up to 64 slots: NETWORKING.md §7) -->

## 10. A transfer from end to end

### 10.1 A small request

`socket`, `connect`, `send`, `recv`, `write`: five system calls, and the page is on the screen. With TLS there is a
`send` and a `recv` or two more for the handshake, whose last message leaves together with the request. Around them are
a few that every connection has once: the name's lookup, options, and `close`. A second request on the same connection
needs only the last three.

The head is written into one buffer that the client keeps. The response's head is parsed where it was received, and the
body's bytes, which usually came with it, are written from there.

That makes the kernel most of a small request. In one process, 1,000 of them over HTTP/1.1 cost swurl 9.7 ms of
processor time and 40 ms on the clock, and nearly all of the difference is waiting for nginx and for threads to be
woken.
<!-- src: swurl/ARCHITECTURE.md "The engine"; swurl/RESULTS.md 2026-12-31 (GET 13 B ×1000: 39.9–40.8 · 9.69) -->

### 10.2 One response, receive by receive

A small chunked response that comes in three pieces shows the rules by which buffers are used. Chunked is the hardest of
the framings, as the program can't know what a byte is before it has read the ones before it.

| Step | What the parser does | Unread bytes | Handed to the output |
|---|---|---|---|
| `recv` brings 61 bytes | gives the status line and `Content-Type`. The next line isn't whole: it notes that the line starts at 43, its colon is at 60, and it has been read up to 61 | 0 to 61 | |
| `recv` brings 21, behind them | goes on at 61. Gives `Transfer-Encoding: chunked`, then the head's end at 73 | 73 to 82 | |
| | the chunk's size line is 73 to 76, its data 76 to 82 | none | `Hello `, bytes 76 to 82 |
| The output is written | | none | |
| `recv` brings 17, at the front again | the end of the last chunk, a size line, data, the last chunk, no trailers | none | `world`, bytes 5 to 10 |
| The output is written | the response is over, and the connection can take the next request | none | |

- **Part of a line isn't read twice.** The parser keeps offsets, so the bytes have to stay, and they do, because a head
  is consumed only once it is whole.
- **Consumed bytes stay readable until the next receive.** So the body can be handed on as a slice and consumed at once.
  The third receive then writes over the head and the first chunk.
- **Hence the one rule that makes it safe not to copy:** the output is written before the buffer that its slices are in
  is received into, grown, or left, on every path, errors too. The first version did so on some paths only, and showed a
  piece of another response.
<!-- src: swurl/Sources/SwurlCore/ResponseReader.swift (process, readHead, readChunks); HeadScanner.swift; ChunkedDecoder.swift; swurl/ARCHITECTURE.md "Nothing is copied between recv and write"; offsets computed from the response's text, 99 bytes, cut at 61 and 82 -->

### 10.3 A large response, buffer by buffer

| | Received into | Decrypted | Framing | Written from | Copies |
|---|---|---|---|---|---|
| HTTP/1.1 | the receive buffer | | slices of the buffer | the receive buffer | none |
| HTTP/1.1, TLS | a ciphertext buffer, 64 to 256 KB | into the receive buffer | the same | the receive buffer | none |
| HTTP/2, TLS | the same | the same | DATA payloads, slices of the buffer | the receive buffer | none for the body |
| HTTP/3 | datagram slots, a batch a call | in the slot | DATA payloads, slices of the stream's ring | the ring | one, slot to ring |

One reader serves all three protocols. `ResponseReader` takes HTTP/1.1's bytes itself, and for the other two it is given
events: a status, fields, data, an end. Everything after that (redirects, limits, decompression) is the same code.

What differs is how often the output has to be written. With HTTP/2 a receive of 256 KB can hold fifteen DATA frames.
Their payloads aren't next to each other, since there is a frame header between any two. They become fifteen entries in
the list for one `writev`, and the headers are left out of the list. In HTTP/3 a stream's bytes are next to each other
already, in the ring. But once they are given back QUIC may write there again, so the output goes first, and more often.

Datagrams are received in batches. macOS has no public call for that, but its kernel has `recvmsg_x` and `sendmsg_x`,
which we look up when the program runs; without them each datagram takes a call of its own. 100 MB took 2,260 calls that
way, and 45,773 before (M1 Max). Batches begin small and grow when one comes back full, so an exchange of three packets
doesn't pay for sixty-four. [Fast Networking in Swift](../Bytes/NETWORKING.md#7-datagrams-many-at-a-time) has the
details.

We tried to decrypt packets straight into the ring and save the copy. It wasn't faster. Packets arrive in any order, and
a slot that is used again by the next batch stays in the cache.
<!-- src: swurl/ARCHITECTURE.md; HTTP3Exchange.swift, HTTP2Exchange.swift; swurl/RESULTS.md "2026-12-24: HTTP/3 …" (45,773 recvfrom → 2,260 recvmsg_x; rejected: opening packets straight into the stream's ring), M1 Max; 256 KB / (16,384 + 9) = 15.99: fifteen whole frames -->

### 10.4 A large request

| | The body comes from | On its way | System calls |
|---|---|---|---|
| HTTP/1.1, a file | the file | not through the program | `sendfile` |
| HTTP/1.1, memory | where it is | sent with the head | one `sendmsg` for both |
| TLS, HTTP/1.1 or HTTP/2 | memory, or a file read into a buffer of 256 KB | sealed from there into records | `send`, 128 to 512 KB each |
| HTTP/3 | the same | copied into the send buffer's blocks, encrypted from there | `sendmsg_x`, a batch each |

**The client never waits on the socket alone while it sends.** A server may answer before it has read everything, or
send back what it gets, and two programs that both only write wait for each other for ever. And with HTTP/2 an upload
may be stopped by a shut window. Then the thing to wait for is something to *receive*.

**Written isn't sent** when the transport lives in the process. TCP's buffer empties after the program has gone. QUIC's
empties only while somebody runs its loop, so an upload over HTTP/3 is over when the server has acknowledged it.

**A body can be made while it is sent.** A program gives a request a source, which writes the next bytes into the buffer
they are sent from, or a task writes to an `AsyncBody` and waits while that is full. If the source fails, or gives fewer
bytes than it promised, the connection is closed or the stream reset. There is a trap in that: once the last promised
byte is out, the server has a complete request, whatever the source says afterwards. So the last bytes are held back
until the source has said that they are the last.

**What can't be read twice is sent once.** A redirect or a lost connection can mean making the request again. A file is
read again from its start; standard input can't be. If some of such a body has gone out, the transfer fails, because a
second try would send the rest as if it were everything, and succeed.
<!-- src: swurl Upload.swift, UploadWindow.swift, BodySource.swift, AsyncBody.swift, RequestHead.swift checkBodyIsWhole; swurl/ARCHITECTURE.md -->

### 10.5 Whose memory it is

This is the memory between the socket and the output, with how long it lasts:

| Memory | Size | Made | Then |
|---|---|---|---|
| The receive buffer | 16 KB, up to 256 KB for a large response | with the connection | reused; doubled for a head that doesn't fit |
| The request's head | 512 bytes and twice the URL | with the first request | emptied and reused |
| HTTP/2: what is to be sent | 4 KB | with the connection | grows to the largest heads |
| HPACK's table | twice the setting: 8 KB | with the first field added to it | never grows by itself |
| HPACK's strings | the limit for fields: 300 KB, whose pages are touched only as far as they're used | with the decoder | the same |
| HTTP/3: a request's buffers | 1 KB and 512 bytes | with the first request in that place | kept for the next one |
| QUIC: what is to be sent | blocks of 1, 4, or 16 KB | with the first bytes | given back to the pool as they're acknowledged |
| A decompressor and its output | 256 KB of output | with the first compressed body | reset for the next one |

Three rules stand behind it:

1. **Memory belongs to the connection or the client, not to the request.** The first request pays, and later ones find
   buffers of the right size.
2. **A size comes from what is needed, not from what is claimed.** A `Content-Length` of a terabyte allocates nothing.
   It is a number to count down. Limits hold for what has to be collected: heads, trailers, chunk extensions.
3. **What is rare is made late.** Someone who never asks for compression never makes a decompressor.

**An idle connection can give most of it back.** After 100 requests at once with heads of 12 KB each, an HTTP/2
connection held 1,921 KB, and after `releaseMemory()` 30 KB. We first freed a request's buffers when the request ended.
The next burst had to make them again, and took 3.7% more instructions. Only the owner knows that a connection is idle,
so the owner has to say it.
<!-- src: swurl Connection.swift, Client.swift, RequestHead.swift; HTTP2/ClientConnection.swift (init), ClientTypes.swift; HPACKDecoder.init; HTTP3/ClientConnection.swift (Stream.init); SendBlocks.swift; HTTPBytes/RESULTS.md "An idle connection's memory" (M1 Max), "Tried and dropped: giving back a request's buffers" -->

### 10.6 Allocations, counted

"No allocations" is measured, and it is a limit: a check of the benchmarks fails when the count goes up.

| | Allocations | Held by |
|---|--:|---|
| Heads, field stores, HPACK and QPACK both ways, chunked and coded bodies, field values, both connections, WebSocket messages | 0 | 61 limits in HTTPBytes |
| QUIC packets, streams, and datagrams; TLS records | 0 | limits in Bytes |
| swurl, HTTP/1.1: a small GET, 100 MB, 100 MB in chunks, a request's head, a response read | 0 | 5 limits in swurl |
| swurl, HTTP/2, for each request | 1 | counted, no limit |
| swurl, HTTP/3, for each request | 4 | counted, no limit |

The counts are for a connection that has been used before. The same 1,000 small requests over HTTP/1.1 took libcurl
32,000 allocations, AsyncHTTPClient 59,000, and URLSession 409,000.
<!-- src: HTTPBytes/Benchmarks/Thresholds (61 files named Allocations:, all mallocCountTotal 0, 2026-12-31); Bytes/Benchmarks/Thresholds CryptoBenchmarks.Allocations:QUIC_client_*, TLS_client_records; swurl/Benchmarks/Thresholds (5); swurl/RESULTS.md "2026-12-23: in one process" (M3 Ultra, mallocs) -->

### 10.7 Many at once

A thread for each transfer is the simple way to have many. swurl's loop has one thread for all of them. It waits with
`kqueue`, the kernel's list of what a program wants to hear about, and each transfer is a small state machine. Only
making a connection can block (the name's lookup, certificates), so helper threads do that and wake the loop. Transfers
to one HTTP/2 server share a connection, and so do up to a hundred over QUIC.

One turn of the loop receives, hands out events, settles what has ended, starts new requests, and only then sends, once
for everybody. So acknowledgements leave along with requests. Two refinements came from looking at who waits for whom.

**Gather small responses.** With fifty small requests under way, each response used to wake the loop, which sent one
request in its place. Every request paid for a wake-up, a receive, and a send of its own. Now the loop waits until
several responses are there: about as many bytes as half of the open requests will bring, and 0.2 ms at most. What to
look for is the cycles; the clock hardly changes:

| Requests over HTTP/2 | Without the wait: M cycles, ms | With it |
|---|--:|--:|
| 10,000 × 13 bytes, 50 at once | 428, 176 | **241**, 170 |
| 5,000 × 13 bytes, 8 at once | 226, 92 | **142**, 95 |
| 4,000 × 2 KB, 50 at once | 202, 79 | **137**, 80 |

When the guess is wrong the wait runs out, and the next receives go without one, twice as many after each failure. The
first version turned itself off. It looked at the time only after it had used what the wait had brought, so waits that
had brought everything counted as expired. All tests passed. Counting both kinds of ending showed it.

**Don't send everything at once.** When a hundred responses came together, all of them were dealt with, and then a
hundred requests left. The server slept until they came, and then the client slept until the answers did. Now requests
leave in groups of 25, and both work at the same time: 2,000 requests, 100 at a time over HTTP/3, took 34 ms and not 45
(M1 Max, medians of 300 runs). The sign to look for had been a client that used fewer cycles than another and still took
longer.
<!-- src: swurl/RESULTS.md "2026-12-30: the wait for small responses, on the M3 Ultra" (none against 0.2 ms); "2026-12-26: many small responses at once"; "2026-12-28: after the second review" (groups of 25: 44.9 → 34.2, M1 Max); swurl/ARCHITECTURE.md "-Z is one thread and one kqueue"; ParallelClient.swift gatherResponses, settle -->

### 10.8 Requests from tasks

`AsyncClient`, from the beginning of this page, is that loop on a thread of its own. Tasks never touch a socket. They
leave a command in a **mailbox** (start, go on, cancel) and suspend:

<!-- viz: http-tasks -->
1. Three tasks ask for a URL each. Each leaves a *start* in the mailbox, an array behind a lock, and suspends.
2. Only the first finds the mailbox empty, and only it wakes the client's thread, with one system call.
3. The thread exchanges the full array for its own empty one, and starts all three requests. They go to the server
   together, on one connection.
4. The answers come. The thread parses them and notes which tasks they are for.
5. When it has nothing left to do and is about to wait, it resumes the three tasks together.
<!-- /viz -->

- **One wake-up for many commands.** A hundred tasks that start at once needn't cost a hundred system calls, and neither
  side allocates once the arrays have grown.
- **The wake-up is sent while the lock is held.** It goes to a number, the descriptor of the thread's queue. If the
  thread closed its queue between the look and the call, that number could belong to another file by then. The thread
  takes the same lock before it closes the queue.
- **A body is held back at its server, not in memory.** What arrives goes into the request's buffer. Once 256 KB lie
  there unread the thread stops that one body: it doesn't read the socket, or doesn't open the stream's window. The
  reader takes everything by exchanging its empty buffer for the full one, and that lets the server go on.
- **The reader decompresses.** Zstandard can describe 128 KB in 4 bytes, so what one receive brings could decode to
  gigabytes. On the shared thread that would keep everybody waiting. So bytes are passed on as they were sent, and the
  reader's task decodes them as it asks for them.
- **Limits don't wait for themselves.** If a program opens as many responses as are allowed at once and wants one more
  before it reads any, it would wait for ever. So responses that stand still don't count. They have a limit of their
  own, 256, beyond which `open` fails and says why.
- **Cancelling a task ends its request where it is**: in a list, it is taken out; under way, its stream is reset, or
  over HTTP/1.1 its connection closed.

A task costs something. With one request after another, each takes 22 µs of processor time where the blocking client's
takes 10: the loop's thread is woken for it, and then the task. That is still less than half of what the next client for
tasks takes (52 µs, AsyncHTTPClient), and about a ninth of URLSession's.
<!-- src: swurl AsyncClient.swift, AsyncClientMailbox.swift, ResponseBody.swift; swurl/ARCHITECTURE.md "AsyncClient is that loop on a thread of its own", "A streamed body is kept as it was sent"; swurl/RESULTS.md 2026-12-31 (GET 13 B ×1000, HTTP/1.1: 9.69, 22.4, 52.2, 192) -->

### 10.9 Racing QUIC and TCP

A client can't know whether a server speaks QUIC, or whether UDP gets through at all. Some networks drop it without a
word. So with HTTP/3 as a wish, both are tried. What matters is the order, and who may win:

<!-- viz: http-race -->
Time in ms from the start; a model with a round trip of 30 ms.

| | QUIC | TCP | Used |
|---|---|---|---|
| The server answers over QUIC | starts at 0, answers at 30, done at 60 | never starts, as the answer came before 100 | QUIC |
| UDP goes unanswered | starts at 0, silence | starts at 100, connected at 130 | TCP, at 130 |
| UDP is slow to answer | starts at 0, first answer at 110, done at 220 | starts at 100, connected at 130, and is kept without TLS | QUIC, at 220 |
| The same server the next time, after silence | starts at 0, silence | starts at 0, connected at 30 | TCP, at 30 |
<!-- /viz -->

- **QUIC starts first**, and TCP 0.1 s later, or at once if QUIC fails.
- **An answer holds TCP back but doesn't win.** Anybody on the way can write a first packet, and the rest of the
  handshake can be lost. So TCP's connection is kept, without TLS, until QUIC's handshake is over, and used if that
  fails or isn't over a second after the first answer. It has to be the *first* answer. Counted from the last, somebody
  who repeats one packet would hold TCP back for good.
- **Silence is remembered.** Where TCP won and nothing had come over QUIC, both start together for the next five
  minutes.
- **A certificate that isn't trusted ends the race**, since TCP leads to the same server.

All of that is one value that is told the time and what happened, and says what to do next. So its cases are tests that
take microseconds. With github.com, which doesn't answer over UDP, a connection took 0.34 to 0.37 s before and 0.14
after, as curl's does (M1 Max).
<!-- src: swurl/Sources/SwurlCore/ProtocolRace.swift (answerPatience 1 s; TCP waits half of happyEyeballsDelay = 0.1 s); BlockedDatagrams; swurl/ARCHITECTURE.md "--http3 races QUIC and TCP", "UDP that doesn't get through is remembered"; swurl/RESULTS.md "2026-12-23: the internet, uploads, and QUIC against TCP" -->

### 10.10 Again, and never again

When a connection is lost, may the request be sent again by itself? If the server acted on it, a second time may be a
second order.

- It may if the server can't have acted on it: HTTP/2's REFUSED_STREAM, HTTP/3's H3_REQUEST_REJECTED, or a GOAWAY that
  leaves the stream out say exactly that.
- It may if doing it twice is the same as once (**idempotent**: GET, HEAD, PUT, DELETE).
- Otherwise it fails, and the program decides.

Passwords and tokens are in a request's head, so the head is cleared once it has gone, along with what the buffers had
of it. HPACK and QPACK are told never to index them, or the table would keep them for as long as the connection lives.

Through a proxy that speaks HTTP/2, the way to the server is a stream of the proxy's connection, opened with CONNECT. To
everything above, that stream looks like a socket: it has `recv` and `send`, with `errno`. One difference shows: a shut
flow-control window looks like a full socket, but only something received opens it.
<!-- src: swurl/ARCHITECTURE.md ("A request goes out again by itself only if …", "What's sent again is one rule", "--proxy-http2 is a third layer"); HTTPBytes ClientConnection docs; RFC 9110 9.2.2 (idempotent methods) -->

### 10.11 Around the transfer

A client that replaces curl does more than move bytes, and some of that cost more than the bytes did. Four examples, all
from the M1 Max:

- **Lists of revoked certificates** can hold a million entries. An index would make each question fast, but the list's
  signature has to be checked first, and that takes longer than one pass over all entries. So nothing is indexed: the
  list stays as it was read, and each question passes over it. A request with a list of 47 MB took 0.06 s and 90 MB of
  memory, and curl 0.54 s and 417 MB.
- **Files that a command keeps** (cookies, and what it learned about servers) have to be safe if the command is cut
  short, so curl writes them after every transfer. That is thirty times the work of a small request. swurl looks after
  every transfer too, but writes only if the contents would differ or somebody else has changed the file: 300 requests
  with a cookie file went from 774 to 90 million instructions.
- **A list of 2,000 URLs** took 3.2 billion instructions. The parser for the command line copied a set of all earlier
  values for each new one, so the work grew with the square of their number. Taking the URLs out before the parser sees
  them made it 0.3 billion, and curl takes 0.7.
- **A proxy's tunnel over HTTP/2** keeps a download of 1 GB at 3.6 MB of memory, where curl takes 15.5, since its bytes
  pass through the same buffers as everybody's.
<!-- src: swurl/RESULTS.md "2026-12-24: revocation lists", "TLS downloads in batches, and less work a request" (300 requests with -c; 30 times: old text, KeptFile), "thousands of URLs in a file of options" (3,192, 313, 722 M), "through a proxy that speaks HTTP/2"; all M1 Max -->

## 11. WebSocket and WebTransport

### 11.1 WebSocket: messages both ways

HTTP answers questions. A program that wants to be told something when it happens, a chat or a price, needs a connection
on which both sides may speak. A **WebSocket** begins as an HTTP request that asks to upgrade, and after that both ends
send **messages** of text or bytes whenever they like. `WebSocketConnection` is both ends of it ([RFC
6455](https://www.rfc-editor.org/rfc/rfc6455)), without I/O like the rest:

```swift
switch try connection.next(in: &bytes) {
case .message(let part): …      // `part.bytes`, where they lie in the buffer
case .ping, .pong: break        // answered already
case .close(let code): …
case .needsMore: …              // all of `bytes` is used: receive again
}
```

A message has a header of 2 to 14 bytes: its kind, its length, and from a client a **mask**, a key of four random bytes
that every byte of the payload is XORed with. The mask protects old proxies, which might take a payload for a request
and store the answer. So on the server's side every byte has to be touched.

**Receiving.** A whole message is found by one small check, inlined into the caller: first byte, length, and whether the
end is here. For a client that is 36 to 74 instructions for binary messages of 16 bytes to 16 KB, since nobody reads the
payload. A server removes the mask in place, 256 bytes a step. Text has to be valid UTF-8, and most of it is ASCII,
which always is. So the unmasking loop also ORs all bytes together, and if no top bit was set there is nothing more to
check.

**Sending.** A short message is one path without a call: its header, mask included, is one number written with one
store, and the payload is copied behind it and masked on the way, 72 instructions for 16 bytes. Keys have to be
unpredictable, and asking the system for four bytes each time is slow. So the system is asked for one AES key, and AES
in counter mode makes 64 masking keys from it, or 1,024 for a client that sends much.

**Everything waits in one queue**, so that many small messages leave in one `send`. A server can also leave a large
payload where it is, and then the queue holds its header and its length, as with HTTP/2's bodies.
<!-- src: HTTPBytes/Sources/WebSocket: Connection.swift, ConnectionOutput.swift, MaskingKeys.swift, StreamedUTF8.swift; WebSocketComparison/RESULTS.md 2026-12-31 (36.0–74.0 instructions; client sends 16 B 72.0); Bytes/Sources/Bytes/Masking.swift -->

**On sockets** there are three drivers: one that waits, one for tasks, and `WebSocketLoop`, which runs thousands of
connections on one thread. The loop has one receive buffer for all of them. Messages are handed over where they lie in
it, and only a connection whose last frame isn't all there gets memory of its own. An idle connection takes 1.1 KB that
way, where six of the seven other servers take 6 to 144, and uWebSockets, in C++, 0.2. A WebSocket can also be a stream
of an HTTP/2 or HTTP/3 connection, if both sides want that; one alone gains nothing from it.

**Compression** is an extension (`WebSocketDeflate`). Each side may keep what it has seen, so that a message can refer
to earlier ones. That makes messages smaller, and costs memory for each connection: 100 of them hold 14.8 MB. A server
with many clients can agree to do without history. Then a connection needs its coders only while it handles a message,
and all share a few: 100 hold 124 KB. And a message for everybody is compressed once: for 200 connections, 18,450
instructions each and not 61,840 (M1 Max).
<!-- src: WebSocketComparison/RESULTS.md 2026-12-31 "Idle" (1.1, 0.2, 5.9–144.1); HTTPBytes/RESULTS.md "Deflate coders lent to connections"; swurl/RESULTS.md "2026-12-28: after the second review" (sendToAll) -->

### 11.2 What a peer can't do

A message may have 16 MB unless the program says otherwise, checked when its header has come, and again as a compressed
one is opened. Pings and empty fragments cost the sender nothing and the receiver work, so 1,000 of them are allowed,
and data earns some back. Every ping is answered, but only 2 KB of answers may wait to be sent; after that only the
latest is kept.

Those are limits for one peer. All loops of a process also share a budget for messages on their way, a sixteenth of the
machine's memory. Over it, the peers that hold the most are closed first. What counts is memory that has been filled,
not the length that a frame announces.
<!-- src: HTTPBytes/Sources/WebSocket/Types.swift (WebSocketOptions), Connection.swift; swurl/ARCHITECTURE.md "A loop's peers have a budget together" -->

### 11.3 WebTransport: QUIC's streams for a program

**WebTransport** gives a program what HTTP/3 uses internally: any number of streams in both directions, and datagrams.
Many messages are under way at once, and one that is lost doesn't hold up the others. A session begins as a CONNECT
request on an HTTP/3 connection.

```swift
let session = try await AsyncWebTransport.connect(to: "https://example.com/game")
try await session.sendDatagram(position)            // arrives whole or not at all
let stream = try await session.openStream()
try await stream.write(request, isLast: true)
let answer = try await stream.readToEnd()
```

The protocol adds very little of its own: a stream begins with a few bytes that say whose it is, a datagram with one
number. So `WebTransportSession` never sees the data. That goes from QUIC's memory to the program, and the module only
counts.

Any number of tasks may use one session, without a thread each. One thread waits for all sockets of the process. The
task that sends makes the system call itself, under the session's lock, and the thread that sees packets arrive decrypts
them itself if the lock is free, and wakes only the tasks that the data is for. [Fast Networking in
Swift](../Bytes/NETWORKING.md#104-many-tasks-one-connection) explains how that is done without losing a wake-up.
<!-- src: HTTPBytes/Sources/WebTransport/Session.swift; swurl/Sources/SwurlCore/WebTransport/AsyncWebTransport.swift (connect(to:), sendDatagram, openStream); swurl/ARCHITECTURE.md "WebSockets and WebTransport" -->

## 12. Content codings

A server may compress a body and say so in `Content-Encoding`: gzip, deflate, Brotli, or Zstandard. `HTTPContentDecoder`
undoes them with the decoders of our package BytesCompression, all in Swift. Two details are HTTP's:

- **Input comes in any pieces, each passed once.** A chunked body's pieces aren't next to each other, as size lines sit
  between them. When a decoder stops short at a piece's end, the few bytes left go into a small buffer, and the next
  piece continues from there. The usual case, a piece decoded to its end, copies nothing. 1 MB of gzip that arrived in
  chunks of 4 KB took 530 µs, and 526 as a whole. The system's zlib took 627 for the whole (M1 Max).
- **Framing and decompression are one step.** It is tempting to chain two: take the chunks apart, then decompress. Such
  a chain is finished when its last part is. If the gzip stream ended before the chunked body did, the rest of the body
  was left in the buffer, to be read as the next response. `HTTPBodyDecoder` does both and ends only where the *framing*
  ends, and the compressed stream has to end exactly there.

`maximumDecodedByteCount` stops a small body that decodes to gigabytes. A connection keeps one decoder and resets it for
each body, so after the first body of each kind nothing is allocated.

In the other direction, `HTTPContentEncoder` offers Zstandard at level 3 for bodies made on the fly: 1 MB took 1.7 ms,
where gzip at its usual level took 11 (M1 Max). Its frames are byte for byte those of libzstd, which made libzstd's
output the test.

In a client it looks like this: 100 MB of text, sent as gzip, take swurl 79 ms of processor time. URLSession takes 99,
libcurl 139, AsyncHTTPClient 251, and reqwest and ureq, in Rust, 294.
<!-- src: HTTPBytes/Sources/HTTPPayload/ContentCoding.swift, BodyDecoder.swift; HTTPBytes/RESULTS.md "2026-11-23: the whole suite" (530, 526, 627 µs), "round 2, bodies as pipeline stages", "round 2, Zstandard bodies" (1.7 ms, 11 ms), all M1 Max; swurl/RESULTS.md 2026-12-31 (GET 100 MB, gzip: 79.2, 98.5, 139, 251, 294) -->

## 13. How Swift made it fast

A parser in C passes pointers around and trusts itself. Written the usual way, the same parser in Swift makes a string
for each field, counts references to it, and takes several times as long. This chapter is about the distance between the
two. §13.1 is what the language offers that C doesn't. §13.2 is what it does unasked, and how to keep it out of a loop
that runs for every packet. Each has a measurement, and each was found by one. Many of them were made on the M1 Max, and
say so.

### 13.1 What the language gives

**Spans with a lifetime.** A field is an address and a length, as in C, and the compiler checks that it isn't used after
its bytes have changed (§3.3). So the fast way is also the way that can't go wrong. Parsing 401 heads and keeping their
fields in an `HTTPFieldStore` took 111 µs and no allocation, where `HTTPFields`, with a string for each name and value,
took 604 µs and 3,669 (M1 Max).

**One owner.** Connections, decoders, and buffers are `~Copyable` structs: they can be moved and lent, but never copied.
Each has one owner, and a `deinit` that frees what it has. There is no reference count, and no question whether somebody
else has a copy. An `Array` always has that question: before every change it checks whether its storage is shared. For
the queues and tables of QUIC's streams we use `UniqueArray`, which can't be shared. With `Array`s, receiving a thousand
small streams took 2,679 K instructions, and with `UniqueArray`s 2,179 K (M1 Max).

**Typed throws.** A function that `throws(HTTP2Error)` returns its error in registers, like any small value. A plain
`throws` puts it into a box on the heap. How small matters, though: up to four words fit in registers. When an error
type in swurl got a fifth, every function on its way moved it through memory, thrown or not, and reading a response took
1% more instructions.

**Generics that disappear.** Parsers of field values are generic over what they look for, and readers over the order of
bytes. The compiler makes a version for each use, so nothing of that is left at run time. If it doesn't, the difference
is large: a generic function for negotiating `Accept-Encoding` that stayed unspecialized allocated six times for each
value.

**Arrays inside a value.** `InlineArray<16, Splice>` is sixteen splices inside the connection: no allocation, no
indirection, and a fixed limit that the protocol wanted anyway.

**SIMD types.** `SIMD16<UInt8>` is a vector register, and comparisons, XORs, and shuffles on it are instructions. Two
things can't be said with them: gathering a mask (§4.2), and the instructions for AES and carry-less multiplication.
Those are one-line wrappers in a C header. No algorithm is in C.

**Structured waiting without an allocation for each request.** Tasks and the client's thread exchange whole arrays and
whole buffers (§10.8). Once they have grown, a body can be read with `read(into:)` from beginning to end without
allocating. The more convenient `for` loop makes an array for each piece.
<!-- src: HTTPBytes/RESULTS.md "2026-11-23: the whole suite" (111 µs, 604 µs; 3,669 mallocs, M1 Max); Bytes/Benchmarks/RESULTS.md "2026-12-27: a stream a message …" (2,679 K and 2,179 K); LESSONS.md 5178 (an error of more than four words); HTTPBytes/RESULTS.md "round 2, dates and field values" (allocated 6 times); ClientConnection.swift maximumSplices; ResponseBody.swift read(into:) -->

### 13.2 What has to be kept away

**A call where there should be none.** Small functions are free only if they are compiled into their caller
(**inlining**), and the compiler stops doing so when the caller has grown too large. Then trivial things become calls.
In the HTTP/1 parser, `RawSpan.byteCount`, a getter of two instructions, turned into a call three times for each field,
and every call threw away the vector registers with the tables for names. The cause was an innocent loop in another part
of the same function. Moving it out of line took 16% off short fields. All such changes together took the first version
from 1.12 to 0.84 cycles a byte (M1 Max).

**A buffer's rare part.** The clearest case is a recent one. A buffer moves its unread bytes to the front when it needs
room. That function was small, and compiled into the one that appends. Then it gained four instructions, for a count
that is needed only for large buffers. With them the appending function was too large to be inlined, and every frame
header of nine bytes became two calls:

| Instructions, cycles for one unit | Before | After |
|---|--:|--:|
| HTTP/2: a frame of 16 KB sent | 426, 55.4 | **336, 44.3** |
| HTTP/3: a frame of 16 KB sent | 538, 77.1 | **454, 68.0** |
| HTTP/3: an exchange | 5,588, 840 | **5,345, 797** |

Making the four instructions cheaper changed nothing. What helped was to put the rare part, moving the bytes, into a
function of its own, and to inline what remained. Four instructions had cost ninety.
<!-- src: HTTPBytes/RESULTS.md "2026-12-31: a buffer's rare part out of line" (M3 Ultra; exchange 797–828 cycles after); LESSONS.md "Where ours lost on the M3 Ultra" -->

**A copy that nobody wrote.** A method that only asks something, such as `isEmpty`, doesn't change its structure. For
such a call Swift 6.4 may pass a *copy*, if the structure could be loaded whole and belongs to a class or was lent. For
a small one that is the right thing. A QUIC connection had 7 KB, and each question to it was a `memcpy` of 7 KB, which
made 30% of a profile. Nothing in the source showed it. A structure that contains an **existential** (`any P`, a value
whose type is known only at run time) can't be loaded whole, so its address is passed. `StaysInPlace` in Bytes is a
stored property of that kind, and its only purpose is that:

```swift
public struct Connection: ~Copyable {
    private let staysInPlace = StaysInPlace()
```

It took 1,000 small requests over HTTP/3 from 148 to 93 million instructions (M1 Max). It costs 40 bytes, so it's for
large structures.
<!-- src: Bytes/Sources/Bytes/StaysInPlace.swift; swurl/RESULTS.md "2026-12-24: HTTP/3 …"; LESSONS.md 2026-12-24 -->

**Reference counts.** Copying a structure retains everything in it. A transfer's options are some forty arrays and
references, and were copied five times for each request. Each `retain` costs little and shows up nowhere in particular;
together they were a third of a small request. The options' large parts are now in objects that copies share until one
of them is changed (**copy on write**), and they are read once. The work of a request went from 116 K to 81 K
instructions. In another place an ordinary reference replaced a weak one, which took 2% off a small upload (both M1
Max).

**A box for a variable.** A `var` that holds a pointer, is set in the branches of an `if`, and is then borrowed by a
span was moved to the heap by the compiler: one allocation for every literal field of QPACK. A limit of zero allocations
failed and named the row. As `let`s that each path sets once, the box was gone, and decoding went from 5.2 to 2.5
million instructions (M1 Max).

**A type whose size is known only at run time.** One stored `ContinuousClock.Instant?` in `WebSocketConnection` put a
call for **metadata** into every function that touched the connection, since the layout of that type isn't fixed for
code outside the system's library. A `Duration` is, and is what is stored now. All tests had passed. A check on the
machine code failed.

**`inout` in a hot loop.** A variable that is passed `inout` anywhere lives in memory everywhere, and each round of a
loop waits for its own last store to come back, four or five cycles. The decoder for chunks gives its slow path a
variable of its own and copies the result.

**Bounds checks and lazy globals.** An offset is compared with the count once, and the loads after it aren't checked
again. A debug build still asserts each. Tables are written as literals, so that they are constant data; a global that
is computed would be checked for having been computed at every use.
<!-- src: swurl/RESULTS.md "2026-12-24: what the options cost each transfer" (116 K → 81 K), "TLS downloads in batches, and less work a request" (weak reference 2%); LESSONS.md "Every TLS method …" ("a third of a small request"), "HTTP past the fastest libraries" (inout: 4 to 5 cycles), "WebSocket's frames and masks" (Instant); HTTPBytes/RESULTS.md "2026-11-23: QPACK" (5.2 M → 2.5 M) and "HTTP/1 heads against cursed-http" (−16%; 1.12, 0.84) -->

### 13.3 Keeping it that way

None of these show in the source, and a compiler's update or one more field can bring any of them back. So they are
checked. 61 limits say that a path allocates nothing. Eleven checks read the machine code of the hottest functions of
HTTPBytes: this loop must be vectorized, that function must contain no call to `swift_retain`, `swift_allocObject`, or
metadata. Instructions have limits with a tolerance of a percent or so, since unlike time they hardly vary. When a limit
fails, the code is changed and not the limit.

[Fast Swift for Binary Data](../Bytes/OPTIMIZATION.md) has these techniques at length, and [Inside Swift's
Inliners](../Writeups/INLINERS.md) explains the first of them from the compiler's side.
<!-- src: HTTPBytes/codegen-gates.tsv (11 rows); HTTPBytes/Benchmarks/Thresholds; AGENTS.md "Thresholds are gates" -->

## 14. How correctness is established

Network code reads what strangers send. A parser that is fast and wrong is worse than none, and the bugs that matter
aren't the ones that a page's examples would show.

**Other people's tests.** Every serious HTTP library has a suite, and the suites know things that their authors learned
the hard way. We run those of llhttp, Go, h11, httparse, http-parser, picohttpparser, and cursed-http, research
collections on request smuggling, and 1,972 inputs from h2o's fuzzer, and compare the outcome with the suite's. Where we
differ on purpose there is an entry with the reason, such as "a transfer coding other than `chunked` gets 501". In most
suites an entry that no longer differs fails as well. The suites found 11 real gaps: an empty `Transfer-Encoding`,
`CONNECT` with a body, `100-continue` for HTTP/1.0, and others. For HPACK and QPACK there are the RFCs' examples and 528
encodings by six implementations, and for structured fields the 2,160 cases of the working group.

**Cut everywhere.** Since no protocol does I/O, a test can cut its input at every byte, or feed one byte at a time with
a time limit. The latter found four places that read their input again and again, and one that looped for ever.

**A reviewer who wants to break it.** After each larger piece of work somebody who hasn't seen the reasons reads the
code and tries to find what is wrong. The first two rounds found 15 defects that the tests had passed over: a field from
HTTP/2 that could inject a line into an HTTP/1.1 head, `Content-Length: ,`, trailers without a limit. Each became a
test.

**Whole networks, made up.** QUIC has a simulation: connections at random on a network that loses, delays, reorders, and
doubles packets, in which every count is recomputed after each step. It came out of a review that had found a handshake
that waited for itself.

**Fuzzing.** Changed inputs are run through every parser here, HTTP/1 heads and chunks, HPACK, QPACK, frames, WebSocket,
guided by which code they reach, under a tool that notices reads out of bounds. Millions of QUIC packets had once passed
without it over a read 8 MB past the end, because that memory happened to be there.

**Curl beside it.** swurl has curl's command line, so about 1,000 commands run through both, and requests, output,
messages, files, and exit codes are compared. The first run found 90 differences in code that had been written with
curl's source open. WebSocket has an independent suite, Autobahn: of its 517 cases the client and the loop pass 512
each, two are passed "non-strictly", and three judge nothing.
<!-- src: HTTPBytes/Tests (HTTP1Tests: Conformance.swift, LLHTTPDifferentialTests.swift, LLHTTPMessageTests.swift); HTTPBytes/RESULTS.md "Conformance", "Structured fields" (1,607 + 553 = 2,160); old text "Correctness" (notes/HTTP-2026-12-31/old.md); Bytes/Tests/BytesQUICTests/SendingSimulationTests.swift; Fuzzing/Sources/FuzzTargets/Protocols.swift; swurl/ARCHITECTURE.md "Tests"; WebSocketComparison/RESULTS.md "Autobahn's testsuite" -->

## 15. Measurements

All of this section is from the M3 Ultra, except §15.4. In each comparison everybody takes turns, results are checked
before anything is timed, and nothing else was running.

### 15.1 The protocol code, against C, C++, Rust, and Zig

Everybody reads the same bytes in one process, and has to give the same result first: every field's place and length,
every slice of a body. Cycles for one unit of work, the least of 15 rounds. What to look for is who is first, and how
far the order depends on the job. Libraries that build something new for each message are far behind throughout.

<!-- viz: http-framing -->
| Work, per unit | HTTPBytes | Others, best first |
|---|--:|---|
| HTTP/1.1: 401 request heads | 210 | verilith-http 290, cursed-http 297, httparse 449, picohttpparser 674, llhttp 697, hparse 994 |
| HTTP/1.1: 383 response heads | 354 | cursed-http 403, verilith-http 536, httparse 741, picohttpparser 1,023, llhttp 1,096, hparse 1,977 |
| HTTP/1.1: requests to the top 1,000 sites | 435 | cursed-http 640, httparse 1,015, picohttpparser 1,451, llhttp 1,471 |
| HTTP/1.1: responses of the top 1,000 sites | 612 | cursed-http 673, verilith-http 931, httparse 1,349, llhttp 1,916, picohttpparser 2,097 |
| HTTP/1.1: tiny requests of 38 bytes | 44.8 | hparse 22.5, cursed-http 41.3, verilith-http 48.7, httparse 53.1, picohttpparser 55.7, llhttp 149 |
| Chunks of 1 KB | 7.06 | httparse (sizes only) 20.1, llhttp 29.4, cursed-http (copies) 53.0, picohttpparser (copies) 124, verilith-http (copies) 150 |
| Chunks of 16 B to 4 KB, varied | 28.4 | httparse (sizes only) 20.6, cursed-http (copies) 52.0, picohttpparser (copies) 78.5, llhttp 81.3, verilith-http (copies) 133 |
| HPACK: a request's fields decoded | 940 | cursed-http 1,260, ls-hpack 1,683, nghttp2 2,270, httlib-hpack 6,765 |
| HPACK: a response's fields decoded | 1,613 | cursed-http 2,219, ls-hpack 2,968, nghttp2 3,954, httlib-hpack 10,487 |
| HPACK: a request's fields encoded | 735 | nghttp2 1,155, ls-hpack 1,555, cursed-http 1,704, loona-hpack 2,194, httlib-hpack 7,523 |
| HPACK: a response's fields encoded | 1,269 | ls-hpack 2,494, cursed-http 2,659, nghttp2 2,892, loona-hpack 3,479, httlib-hpack 10,770 |
| QPACK: a request's fields decoded, 4 KB table | 885 | cursed-http 1,288, ls-qpack 1,630, nghttp3 2,474 |
| QPACK: a request's fields encoded, 4 KB table | 852 | nghttp3 1,477, cursed-http 1,654, ls-qpack 5,640 |
| HTTP/2 client: an exchange | 692 | cursed-http 690, nghttp2 1,481, h2 4,074 |
| HTTP/2 client: 16 KB received | 26.3 | cursed-http 25.1, nghttp2 74.4, h2 2,192 |
| HTTP/2 client: 16 KB sent | 44.4 | nghttp2 93.3, h2 630, cursed-http 933 |
| HTTP/3 client: an exchange | 794 | nghttp3 1,802 |
| HTTP/3 client: 16 KB received | 20.2 | nghttp3 35.4 |
| HTTP/3 client: 16 KB sent | 69.0 | nghttp3 182 |
| A `Date` read | 34.0 | httpdate 141 |
| A usual URL | 148 | ada 201, url 1,675 |
| A `Cookie` field read | 244 | cookie 1,070 |
| A dictionary of 6 members | 383 | sfv 605 |
<!-- /viz -->
<!-- src: HTTPComparison/RESULTS.md "2026-12-31: everything on the M3 Ultra", third figure of each cell (cycles); loona-hpack's decoder (157,734 and 377,322) left out of the decoding rows -->

Against picohttpparser and llhttp, the parsers most used in servers, HTTPBytes takes a third of the cycles on real
heads: 2.9 to 3.4 times as fast on each of the four collections. cursed-http is a C library on the same idea as ours,
and the one to watch.

**Where others are ahead:**

- **Tiny requests** of 38 bytes: hparse, in Zig, takes half our cycles. It checks less: nine methods, and little of
  names.
- **Chunks of varied sizes**: httparse's function for sizes, as §4.6 explains.
- **Receiving HTTP/2 data**: cursed-http by a cycle or so for a frame of 16 KB. Exchanges are level, though ours take
  19% more instructions, since fields come out one at a time.
<!-- src: HTTPComparison/RESULTS.md 2026-12-31, "Where it isn't, by cycles"; ratios 674/210 = 3.2, 697/210 = 3.3, 1,023/354 = 2.9, 1,096/354 = 3.1, 1,451/435 = 3.3, 1,471/435 = 3.4, 2,097/612 = 3.4, 1,916/612 = 3.1 -->

### 15.2 Whole programs

swurl beside macOS's curl, Homebrew's curl, wget, xh (in Rust), and nscurl, which is Apple's own on URLSession. nginx is
the server. Wall time, then processor time, in seconds, the least of 5 runs (25 for 13 bytes) in each of two passes.
Everybody uses AES-128-GCM. A dash is what a tool can't do. For large transfers look at the second number: the first is
nginx's speed.

<!-- viz: http-programs -->
| | swurl | macOS's curl | brew's curl | wget | xh | nscurl |
|---|--:|--:|--:|--:|--:|--:|
| HTTP/1.1: 13 bytes | 0.008–0.009 | 0.011 | 0.015 | 0.012 | 0.012 | 0.023 |
| HTTP/1.1: 100 requests | 0.017 | 0.025 | 0.029–0.030 | 0.022 | – | – |
| HTTP/1.1: 1 GB, thrown away | 0.17, 0.07 | 0.16, 0.11 | 0.16–0.17, 0.11 | 0.16–0.17, 0.09 | 0.18, 0.16 | 0.20, 0.25 |
| HTTP/1.1: 1 GB into a pipe | 0.19–0.20, 0.12 | 0.22–0.23, 0.16 | 0.23, 0.16 | 0.16–0.18, 0.12 | 0.20, 0.20 | 0.22–0.23, 0.15 |
| HTTP/1.1: 100 MB of gzip | 0.10, 0.09 | 0.19, 0.18 | 0.20, 0.18 | 0.13, 0.11 | 0.33–0.34, 0.32 | 0.14, 0.12 |
| HTTP/1.1: 1 GB uploaded | 0.16–0.17, 0.15 | 0.52–0.53, 0.32 | 0.29, 0.27 | 0.56–0.57, 0.55 | 1.24–1.26, 1.66 | 0.16, 0.19 |
| TLS: 13 bytes | 0.009 | 0.011–0.012 | 0.016–0.017 | 0.018 | 0.031–0.032 | 0.025–0.026 |
| TLS: 1 GB, thrown away | 0.58–0.59, 0.17 | 5.79, 5.77 | 0.61–0.63, 0.49 | 0.60, 0.53 | 0.61–0.63, 0.66 | 0.63–0.65, 0.80 |
| TLS: 1 GB uploaded | 0.47, 0.24 | 7.42–7.43, 7.19 | 0.52–0.65, 0.41 | 0.83–0.86, 0.82 | 1.24–1.27, 1.73 | 0.49, 0.35 |
| HTTP/2: 1 GB, thrown away | 0.62–0.63, 0.18 | 5.91–5.92, 5.89 | 0.65–0.66, 0.54 | – | 0.66, 0.95 | 0.66–0.67, 0.78 |
| HTTP/2: 20 MB uploaded | 0.02, 0.00 | 0.16, 0.14 | 0.04, 0.02 | – | 0.06, 0.05 | 0.04, 0.02 |
| HTTP/3: 13 bytes | 0.009 | – | 0.017 | – | – | 0.026 |
| HTTP/3: 1 GB, thrown away | 1.06, 0.28 | – | 1.16–1.17, 0.81 | – | – | 1.19–1.20, 1.52 |
| HTTP/3: 1 GB to a file | 1.01–1.03, 0.35 | – | 1.24–1.25, 1.05 | – | – | 1.17–1.18, 1.68 |
| HTTP/3: 20 MB uploaded | 0.04, 0.01 | – | 0.09, 0.04 | – | – | 0.06, 0.02 |
<!-- /viz -->
<!-- src: swurl/RESULTS.md "2026-12-31", "Whole programs" -->

swurl is first or level in every row of the full comparison but two: wget is faster into a pipe, and 1 GB without TLS is
nginx's speed, where all tools are within 5%. Three things to know when reading this:

- **macOS's curl is slow with TLS because its AES is.** Left to itself it takes ChaCha20, which suits it better: 2.3 s
  for the gigabyte and not 5.8. That is the fair number to quote for it.
- **nscurl does less**: it can't be given a root certificate, so it leaves the server's unchecked. It uploads without
  TLS as fast as swurl, with 6% fewer instructions.
- **Memory**: swurl needs 2.1 to 4.9 MB at its peak, curl up to 44, nscurl up to 74, and xh up to 109.

### 15.3 Clients in one process

The same server, and everybody in one process, so that starting a program doesn't count. Each column is a library's best
way to do the job. Wall time, then processor time of all threads, in ms; "new" means a connection for each request. In
rows with "(server)" a process of nginx was busy nearly all the time, so the first number is the server's, and clients
differ in the second only.

<!-- viz: http-clients -->
| | swurl | swurl, tasks | libcurl (brew) | hyper | reqwest | ureq | h3 | URLSession | AsyncHTTPClient |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| HTTP/1.1: 13 B, 1,000 in turn | 39.9–40.8 · 9.69 | 54.0–54.5 · 22.4 | 66.7–67.4 · 19.4 | 51.5–51.6 · 13.6 | 56.1–58.9 · 17.9 | 44.6–46.0 · 12.7 | – | 195 · 192 | 73.7–74.9 · 52.2 |
| HTTP/1.1: 13 B, 100 new | 13.1–20.6 · 5.19 | 20.6–28.9 · 10.8 | 16.1–16.2 · 6.46 | 16.1–17.0 · 6.52 | 13.5–23.2 · 5.63 | 14.4–27.2 · 5.93 | – | 46.0–51.3 · 42.5 | 17.1–23.8 · 12.5 |
| HTTP/1.1: 1 KB sent, 1,000 in turn | 23.5–23.9 · 10.4 | 38.0 · 23.0 | 51.9–52.6 · 18.9 | 35.1–35.2 · 11.1 | 39.6–40.0 · 14.9 | 27.1–27.3 · 15.4 | – | 234–236 · 256 | 61.2–61.3 · 60.0 |
| HTTP/1.1: 100 MB down (server) | 14.0–14.2 · 7.28 | 14.2–17.1 · 13.0 | 13.5–13.7 · 8.17 | 13.1–13.6 · 7.99 | 13.3–13.4 · 8.14 | 13.7–14.2 · 8.67 | – | 14.6–18.3 · 21.1 | 14.1–14.2 · 12.7 |
| HTTP/1.1: 100 MB up | 14.6–15.6 · 14.5 | 14.6–14.9 · 14.6 | 21.8 · 21.7 | 14.9–15.3 · 14.8 | 15.0–15.8 · 14.9 | 16.0 · 15.9 | – | 12.8–12.9 · 14.5 | 14.6–14.8 · 14.5 |
| TLS: 13 B, 100 new | 41.6–42.0 · 16.1 | 41.9–58.6 · 19.0 | 69.7–74.8 · 44.5 | 54.8–59.8 · 27.9 | 40.9–43.4 · 20.1 | 36.5–46.8 · 18.0 | – | 198–209 · 116 | 54.5–55.5 · 36.6 |
| TLS: 100 MB down (server) | 54.7–56.1 · 17.8 | 55.1–56.1 · 22.3 | 57.4–58.8 · 46.9 | 55.5–56.4 · 49.9 | 55.1–57.7 · 49.5 | 55.7–56.6 · 52.6 | – | 58.9–61.2 · 76.7 | 58.6–58.7 · 67.8 |
| TLS: 100 MB up (server) | 45.7–45.8 · 17.9 | 45.7–47.1 · 18.3 | 57.3–61.1 · 57.1 | 46.3–46.4 · 26.3 | 45.9–46.0 · 26.9 | 50.7–52.9 · 50.7 | – | 46.2–46.3 · 30.6 | 47.4–47.5 · 27.2 |
| HTTP/2: 13 B, 1,000 in turn | 43.0–43.7 · 12.4 | 57.8–58.3 · 25.8 | 79.6–81.7 · 29.2 | 58.0–58.2 · 18.0 | 61.2–61.5 · 21.2 | – | – | 217–228 · 208 | 90.3–91.2 · 68.8 |
| HTTP/2: 13 B, 100 at a time (server) | 33.0 · 13.2 | 33.3 · 27.2 | 33.9 · 33.8 | 34.0–34.1 · 21.9 | 31.7–32.8 · 26.2 | – | – | 136–140 · 272 | 56.0 · 347 |
| HTTP/2: 100 MB down (server) | 60.1–60.4 · 18.4 | 61.2–61.4 · 26.9 | 62.1–62.4 · 50.7 | 59.2–59.6 · 54.5 | 59.1–61.6 · 55.8 | – | – | 64.1–64.3 · 80.5 | 60.6–63.6 · 68.1 |
| HTTP/2: 20 MB up (server) | 7.61–7.66 · 4.45 | 7.65–7.77 · 3.97 | 15.4–16.7 · 12.9 | 8.86–8.95 · 6.24 | 8.95 · 6.24 | – | – | 12.5–12.7 · 10.6 | 10.3 · 7.52 |
| HTTP/3: 13 B, 1,000 in turn | 45.7–48.1 · 14.5 | 59.9–60.5 · 27.2 | 82.9–83.0 · 33.2 | – | 83.7–86.3 · 46.6 | – | 63.6–64.0 · 19.0 | 263–265 · 230 | – |
| HTTP/3: 13 B, 100 new | 39.5–39.8 · 15.5 | – | 78.2–83.0 · 49.3 | – | 73.7–75.6 · 43.4 | – | 60.8–62.6 · 31.6 | – | – |
| HTTP/3: 13 B, 100 at a time (server) | 23.0–27.1 · 7.15 | 24.1–24.9 · 19.8 | 28.2 · 27.3 | – | 26.5–27.2 · 15.8 | – | 23.6–23.8 · 7.72 | 168–169 · 343 | – |
| HTTP/3: 100 MB down (server) | 85.1–87.1 · 25.7 | 85.7–88.5 · 30.9 | 96.0–98.5 · 64.8 | – | 372–373 · 342 | – | 95.3–96.6 · 78.5 | 94.2–96.5 · 121 | – |
| HTTP/3: 100 MB down, packets of 1,452 B (server) | 492–499 · 48.1 | 499–502 · 84.9 | 626–628 · 342 | – | 577–578 · 424 | – | 620–624 · 397 | 644–665 · 790 | – |
| HTTP/3: 20 MB up (server) | 28.1–28.3 · 12.9 | 27.7–28.2 · 12.9 | 62.3–62.7 · 46.2 | – | 91.2–94.2 · 86.7 | – | 71.1 · 61.4 | 29.1–30.4 · 14.9 | – |
| HTTP/3: 20 MB up, packets of 1,452 B (server) | 89.6–91.2 · 53.2 | 87.6–91.8 · 51.3 | 95.9–97.7 · 52.1 | – | 94.8–98.6 · 85.1 | – | 96.8–99.5 · 64.8 | – | – |
<!-- /viz -->
<!-- src: swurl/RESULTS.md "2026-12-31", "In one process" (the full table has 60 rows, and macOS's libcurl) -->

- **Processor time**: in the middle row of the full comparison the best of the others needs 1.5 times as much as swurl's
  blocking client, in 18 of 60 rows 2 to 3.8 times, and 7.1 times at the most. The one row that it loses is the last of
  this table, to libcurl by 2%.
- **The clock**: 100 MB sent without TLS is URLSession's, 13 ms to 16. It spreads the work over more than one thread.
  Everybody on one thread takes the same. The other narrow losses turned out to be ties when they were run again in
  turns.
- **Dashes** are what a client can't do, or didn't. URLSession failed in rows where the server ends HTTP/3 connections,
  and didn't finish 20 MB in small packets within 40 seconds.
<!-- src: swurl/RESULTS.md 2026-12-31, closing bullets -->

### 15.4 HTTP/3 over delay and loss

Loopback has no distance. These runs go through a relay that adds delay, a narrowest place with a queue, and random
loss, against Homebrew's curl, which uses ngtcp2. They are from the **M1 Max**. Medians of 3 to 11 transfers, in ms.
Look at the uploads: a download's speed is decided by the server's congestion control, an upload's by ours.

<!-- viz: http-paths -->
| Path: delay each way, rate, queue, loss | Transfer | curl | swurl |
|---|---|--:|--:|
| 20 ms, 100 Mbit/s, 50 ms queue, no loss | 13 bytes | 95 | 93 |
| 20 ms, 100 Mbit/s, 50 ms queue, no loss | 40 MB down | 3,695 | 3,676 |
| 20 ms, 100 Mbit/s, 50 ms queue, no loss | 100 × 10 KB at once | 441 | 423 |
| 20 ms, 100 Mbit/s, 50 ms queue, no loss | 5 MB up | 2,256 | 876 |
| 20 ms, 20 Mbit/s, 100 ms queue, no loss | 5 MB up | 2,743 | 2,333 |
| 10 ms, 500 Mbit/s, 20 ms queue, no loss | 20 MB up | 3,124 | 2,176 |
| 50 ms, 500 Mbit/s, 50 ms queue, no loss | 20 MB up | 12,402 | 3,669 |
| 50 ms, 50 Mbit/s, 100 ms queue, 0.1% loss | 5 MB up | 6,969 | 1,852 |
| 20 ms, 100 Mbit/s, 50 ms queue, 0.5% loss | 5 MB up | 8,187 | 9,272 |
| 5 ms, no limit, 1% loss | 5 MB up | 4,733 | 4,408 |
| 20 ms, 100 Mbit/s, 50 ms queue, 1% loss | 100 × 10 KB at once | 3,402 | 2,626 |
<!-- /viz -->

Without loss, leaving slow start at the right time and pacing make uploads up to three times as fast. Loss changes that.
At 0.5% the two ranges overlap (curl 7,012 to 10,126, swurl 6,282 to 12,088), and the run settles nothing. Both use
CUBIC and take each random loss for a full queue (§9.6). Another algorithm, such as BBR, would be needed to do better.
<!-- src: swurl/RESULTS.md "2026-12-24: HTTP/3 over a network with delay and loss" (M1 Max) -->

### 15.5 WebSocket

First the protocol alone, without a connection, in ns for a message. HTTPBytes is the fastest in 26 of the 40 rows that
were measured. These are ten of them:

<!-- viz: http-websocket -->
| ns a message | HTTPBytes | uWebSockets | sockudo-ws | fastwebsockets | tungstenite | tokio-websockets | ws (Node) |
|---|--:|--:|--:|--:|--:|--:|--:|
| A client receives binary, 125 B | 2.4 | 2.1 | 9.6 | 18.8 | 17.6 | 31.8 | 92.5 |
| A client receives binary, 16 KB | 2.2 | 2.9 | 10.6 | 329 | 1,442 | 254 | 181 |
| A client receives text, 16 KB | 152 | 390 | 167 | 466 | 998 | 374 | 309 |
| A server receives binary, 125 B | 3.8 | 3.4 | 13.9 | 27.7 | 22.3 | 30.3 | 161 |
| A server receives binary, 16 KB | 244 | 290 | 256 | 586 | 872 | 528 | 504 |
| A server receives text, 1 KB | 19.3 | 36.1 | 36.7 | 67.0 | 72.9 | 61.9 | 217 |
| A client sends 16 B | 2.2 | 7.9 | 3.5 | 36.3 | 22.9 | 23.3 | 72.6 |
| A client sends 16 KB | 242 | 4,926 | 286 | 366 | 472 | 471 | 592 |
| A client sends 1 MB | 20,600 | 365,100 | 23,800 | 27,300 | 28,200 | 28,500 | 16,300 |
| A server sends 125 B | 3.4 | 2.4 | 4.6 | 10.3 | 12.3 | 10.8 | 49.5 |
<!-- /viz -->
<!-- src: WebSocketComparison/RESULTS.md "In memory, 2026-12-31" -->

uWebSockets, in C++, reads and frames short messages faster by up to a nanosecond. It doesn't check that a client's
frames are masked and a server's aren't, nor that a length is as short as it can be, both of which the RFC demands, and
it writes into the bytes around the message. Node's `ws` masks 1 MB 20% faster.

On sockets the kernel is most of it. This is what a message costs a server with one thread, in ns of processor time:

| | One of 16 B at a time | 64 in flight | 1,000 connections | 1 MB | An idle connection, KB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 6,374 | **124** | 3,759 | **188,262** | 1.1 |
| uWebSockets | **6,034** | **124** | **3,668** | 218,446 | **0.2** |
| fastwebsockets | 6,785 | 2,316 | 4,001 | 200,105 | 22.9 |
| tokio-websockets | 6,898 | 2,460 | 4,056 | 193,975 | 23.3 |
| tokio-tungstenite | 7,923 | 197 | 7,613 | 227,558 | 144.1 |
| sockudo-ws | 7,283 | 193 | 3,952 | 409,411 | 48.8 |
| SwiftNIO | 9,230 | 839 | 6,510 | 1,480,368 | 5.9 |
| ws (Node) | 13,010 | 3,113 | 7,294 | 422,386 | 22.3 |
| a server that only echoes bytes | 6,030 | 106 | 3,685 | | |

The last row says how little there is to win: a server that doesn't look at what it sends back takes 6,030 ns. With 64
messages in flight one system call carries dozens, and libraries that write each frame by itself take nearly twenty
times as long. As a client, over TLS, with one small message at a time, swurl isn't the cheapest: 7.80 µs to
fastwebsockets' 7.40, in twelve rounds in turn.
<!-- src: WebSocketComparison/RESULTS.md "2026-12-31", Servers, Idle, and the second paragraph (7.80, 7.40, 7.48) -->

### 15.6 WebTransport

swurl's two clients beside two in Rust, a package for Node, and Chrome, with a server in Rust. Processor time of the
client in µs for each unit of work:

<!-- viz: http-webtransport -->
| µs of processor time | swurl, blocking | swurl, tasks | web-transport-quinn | wtransport | Node | Chrome |
|---|--:|--:|--:|--:|--:|--:|
| A session, full handshake | 194 | 277 | 629 | 882 | 666 | 2,804 |
| A session, resumed | 174 | 257 | 590 | 617 | – | – |
| A datagram of 32 B there and back | 9.18 | 14.0 | 16.8 | 18.0 | 37.1 | 66.0 |
| 32 B there and back, a stream each | 10.6 | 15.7 | 19.6 | 18.2 | 95.0 | 163 |
| 1 KB echoed, 100 streams at a time | 9.93 | 40.3 | 17.2 | 16.2 | 83.5 | 146 |
| 1 KB received, one stream | 1.67 | 2.58 | 3.27 | 3.20 | 7.59 | 6.67 |
| 1 KB received, 100 streams | 1.69 | 6.64 | 3.31 | 3.65 | 7.73 | 10.2 |
| 1 KB sent, one stream | 3.00 | 3.53 | 4.36 | 4.69 | 13.5 | 3.60 |
| 1 KB sent, 100 streams | 3.17 | 3.65 | 4.55 | 4.77 | 13.8 | 4.04 |
| A datagram of 1,000 B received | 2.30 | 3.81 | 4.46 | 4.59 | 12.4 | 14.1 |
| A datagram of 1,000 B sent | 3.72 | 5.00 | 5.97 | 5.90 | 21.9 | 33.1 |
<!-- /viz -->

The blocking client takes the least in every row, and by the clock it is first or level in all of them: 1,321 full
sessions a second, where the next opens 909, and 342 MB/s up, as Chrome does. With a server in Go, and Go's own client
beside it, it is first again.

**Behind is the client for tasks where a hundred streams are busy at once.** Each of them wakes a task of its own, and
they all need the session's lock: 40.3 µs for an echo where the Rust clients take 16 to 17, and 6.6 for a received KB
where they take 3.3.
<!-- src: WebTransportComparison/RESULTS.md "2026-12-31: everyone on the M3 Ultra, with the new send buffer", tables against web-transport-quinn and the summary -->

### 15.7 How it was measured

- **Instructions and cycles before time.** Instructions hardly vary, and cycles by about a percent, where the time of a
  transfer over loopback can drift by half within seconds.
- **In turn.** Everybody takes a turn in each round, somebody else first each time. An early run had each client's rows
  together, and one of ours seemed to lose clearly. It was the computer that had changed.
- **Check what was computed.** Our first baseline was 3.4 times as fast as picohttpparser, because a limit that was set
  wrong made most heads fail at once. Since then every setup verifies every result.
- **The best interface of each library.** A delegate that counts bytes for URLSession, not one that gathers the body;
  AsyncHTTPClient on both of its transports.
- **Connections of their own are measured apart.** The kernel keeps closed ones for 30 seconds, and `connect` slows down
  as they gather. Whoever ran last looked slow.
<!-- src: HTTPBytes/RESULTS.md "A bad first baseline"; swurl/RESULTS.md "2026-12-28: with Rust 1.101 …" ("By the clock"), "2026-12-23: in one process" (fresh connections: 44 µs to 185 µs) -->

## 16. Limits and open ends

- **Only a client.** HTTP/2, HTTP/3, QUIC, and WebTransport have a client's side here. HTTP/1.1 and WebSocket have both.
- **QUIC**: no migration, no marks for congestion from routers (ECN), and CUBIC as the only congestion control, so paths
  with random loss are slow. Packet sizes at or above one that failed aren't tried again.
- **Fields**: continued parameters (RFC 2231) aren't read, and a policy for `Host` beyond the grammar is left to the
  program. Upgrading to HTTP/2 without TLS and the ORIGIN and ALTSVC frames are left out.
- **QPACK** is at most 2.1% larger than ls-qpack in the settings we recorded.
- **WebTransport** has one session on a connection, and its newest draft has only been tested against our own code.
  Sessions for tasks wait for one lock.
- **WebSocket**: the speed of compression hasn't been measured.
- **Zstandard** encoding stops at level 4, which suits bodies made on the fly and not files prepared ahead.
- **Names** beyond ASCII aren't converted, and passwords for proxies with NTLM or Kerberos aren't supported, by swurl.
- **Loopback is most of what was measured.** §15.4 and the examples with a relay are what we know about distance, and
  they are from the other machine.
<!-- src: HTTPBytes/RESULTS.md; Bytes/Sources/BytesQUIC/QUICClientConnection.swift header comment, PathSize.swift; swurl/ARCHITECTURE.md "Left out on purpose"; HTTPBytes/RESULTS.md QPACK table (1.021); Writeups/Open-Work.md; WebTransport/Session.swift ("One session on a connection") -->

## Glossary

- **0-RTT**: QUIC's name for early data: packets with a request that go out with the first handshake message.
- **acknowledgement (ACK)**: a receiver's word on which packets have arrived.
- **ALPN**: the part of the TLS handshake in which both sides agree on `h2`, `h3`, or `http/1.1`.
- **authenticated encryption**: a cipher that also makes a tag by which changes are noticed; AES-GCM and
  ChaCha20-Poly1305 here.
- **certificate**: a signed statement that a public key belongs to a name.
- **chunked**: HTTP/1.1's way to send a body whose length isn't known yet, in pieces that each say their own.
- **congestion control, congestion window**: how a sender guesses what the path can carry, and how many bytes it lets be
  unacknowledged for it.
- **copy on write**: several owners share memory until one changes it, and then gets a copy.
- **CUBIC**: the usual congestion control: 0.7 of the window after a loss, then a cubic curve back.
- **datagram**: a packet that is delivered whole or not at all.
- **driver**: the code that has the socket and the clock and moves bytes between them and a protocol.
- **dynamic table**: HPACK's and QPACK's list of fields sent lately on a connection.
- **early data**: what a client sends with its first message, under a key from an earlier connection.
- **existential**: a Swift value whose type is known only at run time, written `any P`.
- **field**: a name and a value in a message's head; also called a header.
- **flow control**: a receiver's limit on what may be sent before it says more.
- **fragmentation**: memory that is free but in pieces that nobody can use.
- **frame**: a small binary package of a protocol: a header that says what and how long, and a payload.
- **GHASH**: the checksum of AES-GCM.
- **head**: a message's first part, up to the empty line: request or status line, and fields.
- **head-of-line blocking**: everything waits because what is first in line is missing.
- **header protection**: QUIC's masking of the packet number, so that an observer can't read it.
- **HPACK, QPACK**: the compression of fields in HTTP/2, and in HTTP/3.
- **Huffman code**: a code in which frequent characters take fewer bits.
- **idempotent**: a request that does the same when it is made twice.
- **inlining**: compiling a function into its caller, so that there is no call.
- **loopback**: the interface by which a computer talks to itself.
- **metadata**: what Swift knows about a type at run time; looking for it costs a call.
- **migration**: a QUIC connection that goes on from another address.
- **nonce**: a number that is used once with a key.
- **pacing**: spreading packets over a round trip.
- **packet number**: counts a side's QUIC packets; never used twice.
- **perfect hash**: a hash function without collisions for a fixed set of keys.
- **probe timeout**: how long QUIC waits for an acknowledgement before it sends something to provoke one.
- **QUIC**: a transport over UDP with many encrypted streams.
- **record**: TLS's unit: up to 16 KB, encrypted and authenticated by itself.
- **request smuggling**: hiding a request in another's body, where two servers disagree about where that ends.
- **ring**: a buffer whose end continues at its beginning.
- **round trip (RTT)**: the time for a message to the other side and its answer.
- **sans I/O**: a protocol written without sockets or clocks.
- **SIMD**: one instruction on several values side by side.
- **slow start**: the phase in which the congestion window doubles each round trip.
- **span**: an address and a length, whose use the compiler checks against its owner.
- **splice**: here, so many bytes of the connection's own followed by so many of the caller's, sent together.
- **stream**: a sequence of bytes, in order; in HTTP/2 and QUIC one of many on a connection.
- **structural index**: marks for the places that matter in a text, made before it is parsed.
- **SWAR**: several small values in one ordinary register, worked on together.
- **system call**: a request to the kernel.
- **ticket**: what a TLS server gives a client so that the next handshake is short.
- **TLS**: the protocol that encrypts a connection and proves who the server is.
- **window**: see flow control, congestion control.

## Further reading

- [RFC 9110](https://www.rfc-editor.org/rfc/rfc9110): what HTTP means, in any version;
  [9112](https://www.rfc-editor.org/rfc/rfc9112), [9113](https://www.rfc-editor.org/rfc/rfc9113), and
  [9114](https://www.rfc-editor.org/rfc/rfc9114): how versions 1.1, 2, and 3 write it.
- [RFC 7541](https://www.rfc-editor.org/rfc/rfc7541) and [9204](https://www.rfc-editor.org/rfc/rfc9204): HPACK and
  QPACK. The examples in the appendix of the first are the best way in.
- [RFC 9000](https://www.rfc-editor.org/rfc/rfc9000), [9001](https://www.rfc-editor.org/rfc/rfc9001), and
  [9002](https://www.rfc-editor.org/rfc/rfc9002): QUIC, its encryption, and its handling of loss.
  [9438](https://www.rfc-editor.org/rfc/rfc9438) is CUBIC and [9406](https://www.rfc-editor.org/rfc/rfc9406) HyStart++.
- [RFC 8446](https://www.rfc-editor.org/rfc/rfc8446): TLS 1.3. Its section 2 is an overview that can be read by itself.
- [RFC 6455](https://www.rfc-editor.org/rfc/rfc6455): WebSocket.
- [Fast Networking in Swift](../Bytes/NETWORKING.md): sockets, waiting, and batches, the layer below this page.
- [Fast, Safe Cryptography in Swift](../Bytes/CRYPTO-OPTIMIZATION.md) and [From Bits to
  Ciphertext](../Bytes/CRYPTO-FOUNDATIONS.md): the ciphers and signatures, and the mathematics behind them.
- [Vectorized JSON in Swift](../Bytes/JSON.md): the structural index at its fullest.
- [Fast Swift for Binary Data](../Bytes/OPTIMIZATION.md): the techniques of §13 in detail.
- [Every core, no waiting](../Bytes/CONCURRENCY.md): tasks, executors, and what a hop costs.
