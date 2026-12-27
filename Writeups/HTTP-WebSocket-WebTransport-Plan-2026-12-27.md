# HTTP performance, WebSocket, WebTransport: plan (2026-12-27)

The user's goals: (1) HTTPBytes' types and functions as fast as or faster than every tool and language known for fast HTTP, the C libraries
again and Rust among them; (2) then WebSocket and WebTransport on HTTPBytes and the networking modules; (3) with the usual aims: no or few
allocations and system calls, little memory, the fewest instructions, vectorized where it fits; (4) faster than other implementations,
URLSession, JavaScript, and Rust included. Machine: Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1, Swift 6.4.4.

## What there is

- `HTTPBytes`: HTTP/1 heads and chunked bodies, HPACK, QPACK, HTTP/2 and HTTP/3 **client** connections, field values, URLs, content codings; no
  I/O. Compared with picohttpparser, llhttp, cursed-http, ls-hpack, ls-qpack, NIOHPACK, swift-http-types, never with Rust, Zig, or C++. On the
  M1 Max in November: ahead of all on requests, HPACK, QPACK; behind cursed-http on real response heads (53 against 45 µs).
- `SwurlCore` (package `swurl`): the client that does I/O: names, races, proxies, TLS, kept connections. In September–December's tables it leads
  libcurl, URLSession, and AsyncHTTPClient on small requests, and is within noise of the best on large bodies. Never compared with Rust's.
- `BytesQUIC`, `BytesTLS`: clients only. No QUIC datagrams (RFC 9221), no RESET_STREAM_AT.
- Bytes has UTF-8 validation (vectorized), SHA-1, Base64, `EventQueue`; BytesCompression a DEFLATE encoder with sync flushes. No masking.

## Part 1: HTTP against everybody

**1a. `HTTPComparison/`**, built like `JSONComparison`: one Swift program, `http-compare`, with the rivals linked in (Rust as a static library, C, C++,
Zig), so that all run on the same bytes in one process, in alternating rounds, with time, instructions, cycles, and mallocs. Each rival is checked
to give the same answer before it's timed, and does the same work (fields delivered as slices; none may skip validation unnoticed: what each
doesn't check is written down).

| Rows | Rivals |
|---|---|
| Request and response heads (real, top-1k, tiny, long fields) | cursed-http, picohttpparser, llhttp, httparse, hparse (Zig), verilith-http |
| Chunked bodies | llhttp, picohttpparser, httparse's `parse_chunk_size` loop |
| HPACK, both ways | ls-hpack, nghttp2, cursed-http, loona-hpack, httlib-hpack, the `h2` crate through its codec |
| QPACK, both ways | ls-qpack, nghttp3, cursed-http, quiche's |
| Dates, URLs, cookies, Structured Fields | httpdate; ada (C++), `url`; `cookie`; `sfv` |
| HTTP/2 connection in memory: 1,000 exchanges, 16 MB each way | nghttp2 (its memory API), `h2` over an in-memory duplex |
| HTTP/3 connection in memory: the same | nghttp3, quiche's h3 where it can run without its QUIC |

**1b. Whole clients.** A Rust program with hyper, reqwest, ureq, h2, and quinn with h3 doing `swurl/Benchmarks`' library cases against the same nginx
(`./servers`), with the same checks; CPU time, instructions, wall, peak memory, mallocs, system calls.

**1c. The pass.** Every row where HTTPBytes isn't first, by cycles or by time, is work: profile, prototype, keep what measures. Known already:
response heads against cursed-http. Where it is first, look for what is still wasted (`Tools/loops`, `Tools/calls`, `Tools/mca`), biggest share of a
real exchange first. The rows' instruction counts become the `codegen-gates` and thresholds. A row that can't be won is explained by what the rival
doesn't do.

## Part 2: WebSocket

Two stages: over HTTP/1.1 (RFC 6455, 7692), whole, compared, and clean in Autobahn's suite; then over HTTP/2 and HTTP/3 (RFC 8441, 9220).

**2a. In Bytes: `MutableRawSpan.xor(repeating:from:)`** and a copying form: a 4-byte key over any number of bytes from any phase, 64 bytes a turn, a masked
tail without a byte loop. Rivals: fastwebsockets, tungstenite, sockudo-ws, uWebSockets, `bufferutil`.

**2b. `WebSocket`, a module of HTTPBytes, without I/O.**
- `WebSocketConnection: ~Copyable`: a role, limits, the agreed extension. **It consumes everything it's given**, and carries a header cut in two (14 bytes at most) and a control payload (125) itself, since HTTP/2's DATA
  frames and QUIC's ring cut anywhere and can't show bytes again. Two entries: `RawSpan` for a client, whose server doesn't mask, and `MutableRawSpan` for a server, which unmasks in place; bytes are given once.
- Events: a message begins, its bytes where they lie, its end; ping, pong, close. A message whole in the buffer has a path of its own: header, length, mask, and payload with one bounds check. Text is validated as it streams, across cuts.
- Sending: frames into the connection's own queue (a client copies and masks in one pass); a server's large payloads stay the caller's and are gathered. Fragments for messages of unknown length.
- Masking keys come from the system's generator, some hundreds at a time (RFC 6455, 10.3): no system call per frame.
- Rules: shortest lengths, no reserved bits or opcodes, control frames whole and at most 125 bytes, masks required from clients and refused from servers, close codes, one close each way.
- `WebSocketUpgrade`: both sides' HTTP/1 heads written and checked, over `HTTP1`'s parsers.

**2c. permessage-deflate needs work in BytesCompression**, before the module uses it:
- The encoder has one window, 32 KB; a peer may ask for less. First version: a server declines offers with `server_max_window_bits` under 15, and a client doesn't offer `client_max_window_bits` (RFC 7692, 7.1.2 allows both). A window limit in the match finder after that.
- The decoder stops at a final block; a sender may use them (7.2.3.4), and the history has to outlive them.
- An empty message after another gives no flush, so no tail to take off: `0x00` is sent (7.2.3.6).
- An encoder's context is about 1.5 MB, a decoder's 160 KB. Without context takeover one of each per thread serves all connections. With takeover, a compact context: smaller staging and sequences, tables for the window. Budgets: bytes per idle connection, and instructions for a 64-byte message; both measured and gated.

**2d. With I/O, in SwurlCore**, where names, races, proxies, TLS, and kept connections are:
- `WebSocketClient`: `ws:`, `wss:`; messages read in place from one receive buffer, writes gathered into one `send`; blocking calls, and an `AsyncSequence` on top. New connections offer only `http/1.1`.
- An event-driven client for many connections (one kqueue, as `ParallelClient`), without which 1,000 connections would be 1,000 threads.
- `WebSocketServer` for plain TCP on kqueue: for tests and for comparing servers. No TLS server exists here, and none is planned.

**2e. Over HTTP/2 and HTTP/3**, which needs of both client connections:
- `:protocol` with CONNECT's scheme and path (`HTTPRequestRules` refuses them today), never before the server's SETTINGS allow it, never in early data. Only on a connection that's there and allows it, or when asked for.
- HTTP/2: receive windows that open as the application consumes (today they open as DATA arrives), DATA of several streams queued together (`splicedStream` allows one), and idle credit for frames sent and for time: today a client that only sends small messages is cut off after some 10,000 window updates.
- Peers: Node's `http2` and the `h2` crate for RFC 8441, both of which have the setting; `h3` for RFC 9220.

**2f. Compared** with fastwebsockets, tungstenite, tokio-websockets, sockudo-ws, uWebSockets (C++), libcurl's `curl_ws_*`, URLSessionWebSocketTask, Node's built-in client and `ws`, NIO's: (i) in memory: parse, mask, frame, deflate, 16 B to 1 MB; (ii) echo over loopback as a client against one server for all and as a server against one load
generator for all: one message in flight, 64 in flight, 1,000 connections, 1 MB messages. Conformance: Autobahn's suite, both roles (its container image, amd64 through Rosetta).

## Part 3: WebTransport over HTTP/3 (draft-ietf-webtrans-http3-17)

Over HTTP/2 (draft-ietf-webtrans-http2) is out of scope. First one session a connection, which needs no session flow control (5.1); its capsules and more sessions after.

**3a. In BytesQUIC**
- **Datagrams** (RFC 9221): `max_datagram_frame_size`, a bounded queue each way, the oldest dropped when full and counted, never sent again, congestion-controlled, several to a packet. The largest payload now, which moves with the path's, is readable, and a larger one is refused.
- **RESET_STREAM_AT** (draft-ietf-quic-reliable-stream-reset-11; parameter 0x1d, before -08 0x17f7586d2cb571; frame 0x24). Today a reset lets go of the send buffer at once and a received one discards what came. Now: bytes up to the reliable size are kept and sent again, or delivered; a later frame may only lower the size; a changed code or final size is an error.
- **Streams for a message each.** Lookups and the sender's loops are linear in open streams today, and a stream stays until it's acknowledged. Lookup by stream number, lists of streams with something to send, first rings smaller than 16 KB, rings kept when a stream is reset (`discard` frees them). Zero mallocs at N streams at once in order; loss has a bounded row of its own.
- Remembered for early data: `max_datagram_frame_size` and `reset_stream_at` may not be lowered. No datagrams or RESET_STREAM_AT are sent in early data.
- `QUICSession` gets a way to give these options.

**3b. In HTTP3**: SETTINGS_H3_DATAGRAM; WT_ENABLED (0x2c7cf000 in drafts 15 and 16, 0x20b8933b in 17) and the older drafts' settings, none of them remembered; `:protocol`; streams of type 0x54 and those beginning with 0x41, handed to their session and kept out of the table of requests; capsules on the CONNECT stream (RFC 9297): unknown ones of any
length skipped without buffering, known ones over their own maximum refused by length alone.

**3c. `WebTransport`, a module of HTTPBytes, without I/O.** The rules beside the obvious ones:
- CONNECT (`webtransport-h3`, or `webtransport` to older drafts) waits for SETTINGS and both transport parameters. Redirects aren't followed.
- A session ID that isn't a client's two-way stream: H3_ID_ERROR. 0x41 anywhere but first: H3_FRAME_UNEXPECTED. A WT_MAX_STREAM_DATA capsule: a session error.
- A session's end resets all its streams with WT_SESSION_GONE. The close message: at most 1,024 bytes of valid UTF-8, then FIN; data after it is an error.
- Streams and datagrams before their session: bounded in count and bytes; past it WT_BUFFERED_STREAM_REJECTED, and datagrams dropped.
- Session flow control only if both ends gave limits; else its capsules are ignored. A limit that doesn't grow or passes 2^60 ends the session.
- Error-code mapping, `WT-Available-Protocols`, draining. Exporters (4.8) are left out: BytesTLS has none, and QUIC forgets the secrets.
- Stream data is never copied here: QUIC's ring to the caller.

**3d. With I/O**: `WebTransportClient` in SwurlCore over `QUICSession`.

**3e. Peers.** Read from their sources (2026-12-27): `web-transport-quinn` 0.15.1 speaks drafts 15 and 16 and older, one session, without `reset_stream_at` and without flow control; `wtransport` 0.7.2 the old settings (0x2b603742, 0xc671706a) only. webtransport-go is said to require `reset_stream_at`; to be checked, as is what Chrome 159 sends. So the client asks for
what a server has, and falls back to plain resets without the parameter. **What only our own other half has spoken is marked untested for interoperability** (draft 17's code points, if no peer has them).

**3f. Compared** with `web-transport-quinn`, `wtransport`, webtransport-go, Chrome's API, and Node's packages, against two servers (a Rust one and the Go one, so that nobody has their own library at both ends): session setup, round trips by datagram and by stream, datagrams a second as delivered, streams a second, bytes a second over one and over 100
streams. URLSession has no WebTransport: its row is a dash.

## Limits against hostile input

| What | Limit |
|---|---|
| A message, decompressed, whole or in fragments | the caller's maximum (16 MB unless set), checked as it grows, before memory is taken |
| Pings to answer | one pong waiting, the latest's (RFC 6455, 5.5.3) |
| Frames that carry nothing (empty fragments, pings) | a budget that data sent, data received, and time refill |
| Capsules | known ones by their own maximum; unknown ones skipped |
| Early WebTransport streams; datagrams | 16 streams and 64 KB; 32 datagrams |
| Peer streams opened by a high number | the limit granted, no more than 128 at first |

## Honest comparisons

- One server for all becomes the limit at 64 in flight: rows give the client's CPU time and instructions a message, and the server's load. Where the server is saturated nothing is called faster.
- Tokio's rivals run on a current-thread runtime and on the default one; blocking calls are compared with blocking rivals (tungstenite, ureq).
- Each row says what a rival doesn't do: where masking keys come from, UTF-8 checks, compression, a copy or in place.

## Gates

- 0 mallocs per exchange, message, datagram, and stream once warm; thresholds recorded. System calls per message no more than the best rival's.
- Every hot loop in `codegen-gates.tsv`. HTTP rows never slower than today's (`perf-1227-before`).
- Each new parser: input cut at every byte, a byte at a time, hostile sizes, random and mutated input, and a differential against a rival.
- BytesCrypto, BytesCompression, QUIC, and TLS suites stay green, the portable builds included.

## Who does what

Three agents at most build at once (10 cores). WebSocket's core and QUIC's additions are in files the HTTP pass doesn't touch, so they run beside it.

| Step | Work | Edits |
|---|---|---|
| 1 | `HTTPComparison` and the Rust clients' program | `HTTPComparison/` (new), `Tools/test-data` |
| 1 | WebSocket's core without compression (2a, 2b); masking lands first | `Bytes/Sources/Bytes/Masking.swift`, `HTTPBytes/Sources/WebSocket/`, `HTTPBytes/Package.swift`, tests |
| 1 | QUIC (3a, but for `QUICSession`) | `Bytes/Sources/BytesQUIC/`, tests |
| 2 | The HTTP pass (1c), by what step 1 measured | `HTTPBytes/Sources/{HTTPBytes,HTTP1,HTTP2,HTTP3}` |
| 2 | DEFLATE for permessage-deflate (2c) | `BytesCompression/`, then `HTTPBytes/Sources/WebSocket/` |
| 3 | The client and server with I/O (2d); Autobahn; comparisons (2f) | `swurl/Sources/SwurlCore/`, `HTTPComparison/` |
| 4 | Extended CONNECT, tunnels, settings, capsules (2e, 3b) | `HTTPBytes/Sources/{HTTPBytes/RequestRules.swift,HTTPBytes/ResponseSection.swift,HTTP2,HTTP3}` |
| 5 | WebTransport's core and client (3c, 3d); comparisons (3f) | `HTTPBytes/Sources/WebTransport/`, `HTTPBytes/Package.swift`, `swurl/Sources/SwurlCore/` |
| 6 | A review of the code, final timings on a quiet machine, documentation | |

## The review (2026-12-27)

A read-only reviewer held the first version against the specifications and the code: 14 findings, all taken up above; those about the code were confirmed in it. The largest: permessage-deflate's needs of the encoder and decoder and the size of their contexts, a core that assumed mutable, contiguous bytes, HTTP/2 windows that reopen without the
reader, linear stream tables, resets that drop data, limits without numbers, and rows in which every client would tie at the server's speed.
