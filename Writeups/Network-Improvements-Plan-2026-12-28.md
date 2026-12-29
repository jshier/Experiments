# Plan: the second network review's items (2026-12-28)

What: `Network-Survey-2026-12-28.md`, its order's groups 1 to 4. The user's decisions: TLS sessions, roots, and checked chains are shared by default, with an option to keep them apart; `contextSwitches: 0` goes from BytesCompression's thresholds, except where a benchmark is about switches
(none of the 26 is: all decode on one thread); no Foundation removal here (the other Mac); no E6: swurl is a command-line tool, so what only a library's caller would want stays small. Not in: P5, D3, a server, and what's "small" or "tidiness" in the leftovers.
Base: `fed4308`. Evidence with sites: `~/Scratch/survey-1228.noindex/{core,io,shape}/REPORT.md`. The probes' sources in `io/src` are patched for experiments; `io/SocketReadiness.new.swift` is the heap that was measured.

## What URLSession does (asked by the user; measured on macOS 27.3.1, `~/Scratch/tls-sharing.noindex`)

A local nginx that logs `$ssl_session_reused`, and a CONNECT relay that reads ClientHellos to cloudflare.com, google.com, apple.com (the system's trust, no override). TLS 1.2: a session is resumed within one `URLSession` (every second connection: a ticket is used once and a resumed handshake
isn't given another), never by another `URLSession`, `default` or `ephemeral`, nor by another process. TLS 1.3 over TCP: never, not in one session either, nor with `enablesEarlyData`; swurl resumes against the same servers. WebSocket tasks the same (local server only). HTTP/3 not looked at.
So Apple's unit is the session. Ours: a `Client` (which is what a `URLSession` is) has its own; WebSockets and WebTransport, which have no such object, share one for the process unless told otherwise.

## Group 1: bugs, and the gate

- **D1, B1.** BytesSockets: `Socket.open(_ family:, _ type:) -> Int32?`-like helper beside `SocketOptions`, which always sets close-on-exec. For the six places: `Connection.swift:297`, `QUICSession.swift:76`, `WebSocketLoop.swift:533`, swerf `Sockets.swift:48`, `:91`, swing `EchoSocket.swift:18`. What each sets besides stays its own.
  macOS has no `SOCK_CLOEXEC`, so it's one `fcntl` more a connection; no threshold covers one (swurl's two are in memory). Test: a client's TCP and UDP sockets have `FD_CLOEXEC`.
- **B2.** The budget counts the pages a buffer has, not what was announced: a buffer over `ByteBuffer`'s mapped threshold counts as far as it was *ever* filled, a mark in `ByteBuffer` that outlives `consume`, `compact`, `removeAll`, and a swap (the loop lends a finished frame's 4 MB to the next announcer, pages and all: 16 of them, 65 MB, would count as 14 bytes each). A smaller one counts its capacity.
  The same measure in `isSlow`, `held`, `message`, and the output. Order (largest first), `.tooSlow`, 1013, and the time limit for partial messages stay.
  Tests: announcers don't end the peer in the middle of its message; one 4 MB frame after another through the spare buffer is counted; peers that really send are still held to the budget.
- **B3.** `receive(_:_:into:)` makes room where there is none, as TLS's receives do (LESSONS: "whoever may find a buffer without memory has to look inside the call that uses it"). Test: a head in two pieces at every cut, for `receiveByteCount` 4 KB (the least there is), 16 KB, 256 KB.
- **B4.** `WebSocketFailure(_ error: TransferError)` and WebTransport's: `.timedOut` is `.timedOut` wherever it happens. The two `makeConnection`s use it. The cases' docs say what's left to use after it.
- **B5.** `count` says a limit only if it's higher. **B6.** `heldDatagrams` is freed with its last datagram. A test each, failing before.
- **B7** (found by the plan's review, probed). A resumed connection is never asked about its certificate, with a revocation list set too: a list that has come to name the certificate refuses a new `Client` and not the same one. No tickets are asked for, kept, or offered with `revocationFile`, for TCP and QUIC.
  Nor is a ticket offered past the end of the chain it was given with. Tests, failing before: a list replaced between two connections; a chain that ends between them.
- **B8** (found by the review of group 4's design, probed). A 417 that comes when some of `-T -` is out had the rest sent again as if it were all of it, exit code 0; curl fails with 65. The check that redirects and resends make is one function now, used by all four places. Two parity cases.
- **P7.** `Footprint` gets a mode, `./footprint --work`: server loop with an adopted client in one loop, 64 messages of 16 B in flight, and 1 KB; instructions a message there and back, against `work.tsv` (today's + 5% and 10%). They include the kernel's: the file names the machine and macOS they're from, and elsewhere they're only shown. Run by `mise run footprint` too.
  First, so that groups 2 and 3 are watched. Its numbers from the base commit go in the file.

## Group 2: speed

- **P1.** `public final class ConnectionContext: Sendable` in SwurlCore: a `SessionStore` and a `SharedTrust`; `static let shared`; `init()`. `Client.init(context: ConnectionContext = ConnectionContext())`: the client's own `roots`, `identity`, and optional `sharedTrust` go, all through the context (one lock taken a connection).
  `ConnectionMaker`'s helpers take the client's context. `WebSocketClientOptions.context` and `WebTransportClientOptions.context`, default `.shared`.
  Rules that stay: tickets are kept by `Route`, whole `TLSOptions` included, and used once; early data never carries a WebSocket's or a session's request. Checks: SecretScan's rows for sessions; two contexts never share; `-k` and a checked connection never share; a different client certificate never.
  From the review: (a) roots and lists, and identities, each in a small bounded table, an entry loaded once and outside the common lock (two sets by turns: 25 ms against 0.4); (b) an entry is known by its files' device, inode, size, and mtime too, so that a replaced file is read; (c) expired tickets are removed, `removeAll()`, and the documentation says what `.shared`
  keeps until the process ends and that connections to one server become linkable by it; `.shared` keeps no client identity (it's loaded for each connection maker instead); (d) connection numbers are the client's, not the store's; (e) a context's parts are made when they're first needed. Every test, benchmark, and `Footprint` kind has a context of its own.
  Gate (against nginx, not Firewalk, which takes no tickets; the first connection receives a message, or keeps none): a second `wss` connection at most half today's instructions; the command's `Allocations:` rows and its launch within 0.5%.
- **P2.** `SocketPoller`: a heap of (time, descriptor, identifier). A readiness remembers the earliest time it's queued for and is queued again only for an earlier one; what's due is taken out first, all of it, then each is asked (`expire(at:)`; its earliest time cleared before that) and queued for what it says; one whose identifier is gone is dropped. Stale entries are bounded (rebuilt from the watched, one entry each, past twice their number + 64).
  `call(at: 0)` keeps its way: due at once. The lock is held for the heap, never for a callback. A clock to inject is new (`package`). Tests: a deadline brought forward, put back, taken away, a descriptor used again, thousands of random steps against a plain list.
  Gate: 5,000 idle sockets beside it cost nothing measurable; one session and 100 streams no worse than 1% in instructions.
- **P3.** `sendToAll` compresses once for all peers that agreed on the same parameters without history. In a buffer of its own until the broadcast ends (the peers' scratch buffer is written by any peer with history). The key: level, sending window, no history, least size; "didn't get smaller" is remembered too. What a `WebSocketDeflate` agreed on becomes public in HTTPBytes; `send(_:as:isCompressed:)` is there. Gate: a compressed broadcast to 200 at most 45% of today's instructions; the same bytes as before for each peer.
- **P6.** `Connection.releaseMemory()` for a WebTransport session at rest, and at its resting turn; `ProxyTunnel.wire` and `frames` lent with TLS's. `footprint.tsv` goes down.
- **P4.** Find out what swurl waits for with 100 small HTTP/3 requests at a time (packets in each `sendmsg_x`, times between, acknowledgements, nginx's side). Fix it if it's small; else write it down.

## Group 3: shape

- **E2**, small, since only tests, `Footprint`, and `ws-ours` have servers: `didOpen` gets the request, `.refuse` a status (400 by default; HTTPBytes' `writeRefusal` for one is new).
- **E5**: the table in `shape/REPORT.md`, 6: one name, one default, one way to say that time is over. A proxy that applies to a WebTransport URL is an error, not passed by, unless `no_proxy` lets the URL go without.
- **E1**: defaults for `ResponseHandler`'s methods (the empty ones go) and `ParallelSupply`'s; a `Response` (status, version, fields, body) and `Client.response(to:_:atMost:)`; a header from two strings. No second set of request types beside `TransferOptions`.
- **D2**: curl's messages as static members of `TransferError`; the refused stream as a value, not an empty message; one "URL rejected"; one `strerror` in Bytes.
- **`--trace`'s hexadecimal column** from bytes, without a `String` each; parity tests as they are.
- **Records**: `swurl/RESULTS.md`'s sentence about 100 MB corrected; `swurl/turns ROW CLIENT…` runs library rows in turn. BytesCompression's 26 thresholds.

## Group 4: an HTTP client for tasks, and bodies made on the way

A design of its own, reviewed before it's built. The frame, with what the plan's review showed it must answer:
- **First, windows**: an HTTP/3 stream may hold 24 MB of its connection's 48, so two paused bodies stop everybody; HTTP/2 opens an ordinary stream's window as data comes, whether it's read or not. `AsyncClient` needs small stream windows, and HTTPBytes a stream whose window opens on `didConsume`.
- **Bounded**: `receiveBody` can't say "no room": a receive (256 KB, more once decoded) goes past the bound, which the documentation says honestly, or reading stops in the middle. **Limits**: paused transfers don't count against the 50; so many connections a host. **`run`** returns when it's idle: `.wait` changes that. **The thread** doesn't hold the client.
- **E4** (after E3's mailbox: a source that waits says "nothing yet" and wakes the loop, never blocks it). `RequestBody.source(BodySource)`: asked for the next bytes into a span, says when it's over, can throw (the request then fails; HTTP/1.1 closes, HTTP/2 and /3 reset the stream: never a body that looks whole), can be rewound or not (resends, redirects). Size known or not.
- **E3.** `AsyncClient` over one `ParallelClient` on a thread of its own. `ParallelNext.wait`; a mailbox (`EventQueue.Waker`) for new transfers, cancelled ones, and readers that have room again. First `response(to:)`, whole, with a limit; then a body as an `AsyncSequence` of chunks with a bounded buffer that stops only its own transfer
  (HTTP/1.1: its socket; HTTP/3 and HTTP/2: its stream's window). Cancelling a task ends its stream (HTTP/1.1: its connection), in every state a transfer can be in, listed in the design. Its context as `Client`'s. The thread ends with the client.
  Gate: the parallel rows of `-Z` within 0.5%; 1,000 small requests from tasks at less CPU than AsyncHTTPClient's row.

## Lanes

| | Lane A: swurl's WebSockets, WebTransport | Lane B: Bytes, HTTPBytes, then swurl's HTTP | Coordinator: live tree |
|---|---|---|---|
| 1 | B7, B3, B4, P7; then B2 | D1's helper and `ByteBuffer`'s mark first (A waits for the mark); B1 everywhere, swerf, swing; B5, B6; HTTPBytes' API for P3 and E2 | thresholds, records, `turns`; merges |
| 2 | P3, P6 | P2, then `--trace` | P4; reviews |
| 2b | P1, alone in `Client.swift` and `ConnectionMaker.swift` | (Bytes and HTTPBytes only: `strerror`, windows for E3) | review of P1 with P2 before either is merged |
| 3 | E2, E5 | E1, D2 | |
| 4 | tests of E3 by one who didn't write it | E3's mailbox, E3, then E4 | review of the design, then of the code |

A clone each (`~/Scratch/net-1228.noindex/LANE`), patches onto the live tree one item at a time after `Tools/check --quick` for the package and its clients; at a phase's end `Tools/check` with thresholds and `./footprint`, nothing else running. A test for each fix that fails without it.
Reviews by a reader who didn't write it: this plan; P1 with P2 (secrets, wake-ups); E3 with E4. Old program against new in turn for WebSocket, WebTransport, and `-Z` rows once at the end, on a quiet machine.

## What the review changed

B7 is new. B2 counts what was ever filled. P1 got its rules (a) to (e) and a slot of its own, reviewed before it's merged. P2's order of taking and asking. P3's own buffer and key. Group 4's windows, limits, and order. The API that lane A needs comes first in lane B. Its report: `~/Scratch/net-1228.noindex/review/REPORT.md`.
