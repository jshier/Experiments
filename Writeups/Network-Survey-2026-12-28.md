# HTTP, WebSocket, WebTransport: a second review (2026-12-28), with what's left of all earlier surveys

Of the code as committed in `fed4308`, after nearly everything in `Network-Survey-2026-12-27.md` was built. Nothing was changed. Evidence, sites, and what was rejected: `~/Scratch/survey-1228.noindex/{core,io,shape,download}/REPORT.md`.
**Probed**: a change tried in a copy, without the test suites. **Read**: only from the code. S, M, L: small, a few hours, a day or more. Apple M1 Max, load 3 to 7: instructions hold, times are indicative.

## Bugs

| | What | Evidence | Size |
|---|---|---|---|
| B1 | Client sockets aren't close-on-exec, so a child process keeps them open (`Connection.swift:297`, `QUICSession.swift:76`). Programs that use `SwurlCore` and start children; not the command | TCP reproduced, QUIC read | S |
| B2 | Clients that only announce large frames (14 bytes each) have an honest one ended by the memory budget: what's announced counts as held (`WebSocketLoop.swift:783`, `:1020`) | reproduced: 31 of them, 512 MB budget | S–M |
| B3 | A WebSocket handshake in two pieces is cut without an answer if its first is over a quarter of `receiveByteCount`. Not with the default of 256 KB (`WebSocketLoop.swift:697`, `:783`) | reproduced at 16 KB and 4 KB | S |
| B4 | A connect whose time is over throws `.transfer(TransferError(.timedOut))` up to and including TLS, and `.timedOut` after | WebSocket reproduced, WebTransport read | S |
| B5 | A WebTransport client that allows no data announces the same limit again, which webtransport-go ends a session for (`Session.swift:582`). swurl never calls it so | reproduced | S |
| B6 | Datagrams from before a session was accepted keep their memory, up to about 64 KB, until its end (`Session.swift:703`) | probed | S |

## Speed and memory

| | What | Gain | Size |
|---|---|---|---|
| P1 | Every WebSocket and WebTransport connection makes a new `Client()`: roots read, chain checked, no TLS session resumed. A shared `ConnectionContext` over `SessionStore` and `SharedTrust`, which exist. By default or by request is a choice: a resumed session lets a server link two connections | 2.67 → 0.89 M instructions a connection, under half the cycles (measured with HTTPS on the same connecting path) | M |
| P2 | The poller looks at every watched socket at each timer (`SocketReadiness.swift:370`): a heap of times | 400 WebTransport sessions in use: −41% instructions, −12% cycles; 1,000: −60%, −18%; nothing at 100 (probed). A call beside 5,000 idle sockets 1.94 M → 30 K | M |
| P3 | `sendToAll` compresses a message once for each peer (`WebSocketLoop.swift:208`) | up to 60% of a compressed broadcast without history (computed) | S–M |
| P4 | HTTP/3, 13 B, 100 at a time: swurl 41–45 ms, `h3` 35–37, in turn, with 13–18% fewer cycles: it waits. Cause unknown | up to 20% of the time | S to find out |
| P5 | HTTP/3's `nextSegment` walks every open stream (`HTTP3/ClientConnection.swift:512`) | `hasOutput` at 100 streams 256 → about 10 cycles; hardly visible in swurl, more in a server | S–M |
| P6 | `Connection.releaseMemory()` for a resting WebTransport session; `ProxyTunnel.wire` lent like TLS's buffers | 10.8 KB a session, 9% (measured); 64 KB of capacity a tunnelled peer (read) | S |
| P7 | A gate for WebSockets: both ends in one loop, 64 messages of 16 B in flight | six runs within 1.7%, so a limit of 5% holds; today only a comparison by hand finds a slowdown. None that's stable was found for WebTransport | S |

## Ergonomics

| | What | Size |
|---|---|---|
| E1 | Simple requests: a GET and a JSON POST take 34 lines. Defaults for `ResponseHandler`'s five methods (S), then `Request` and `Response` types (M) | S, M |
| E2 | A WebSocket server can't tie a request to its connection: `answer` gets no id or address, `didOpen` no request; `.refuse` is always 400 | S–M |
| E3 | No HTTP client for tasks: `Client` and `ParallelClient` block a thread. An `AsyncClient` over `ParallelClient` with a mailbox | L |
| E4 | A request's body can't be made on the way, and a writer can't report its failure | M |
| E5 | Siblings that differ for no reason (table in `shape/REPORT.md`, 6). WebTransport goes around a configured proxy without saying so | S |
| E6 | `SwurlCore` in a package of its own: its users resolve argument-parser's local branch, through a mirror each | M |

## Duplication

D1: opening sockets in six places (B1's cause). D2: four "URL rejected" throws, curl's messages written up to six times, an empty message as a signal (`HTTP2Exchange.swift:258`), eight copies of `strerror`. D3: `Client.swift`, `WebSocketLoop.swift`, `AsyncWebTransport.swift` split by what they hold. S each.
The queue of own and caller's bytes in WebSocket and HTTP/2 (50 lines each): only with a server as its third user. TLS 1.2 with 1.3: not worth it.

## A server

HTTPBytes has no HTTP/2 or HTTP/3 server connection, BytesTLS and BytesQUIC no server. L three times over: HTTP/2 without TLS, a TLS 1.3 server, QUIC with HTTP/3. A project of its own.

## Settled

- **100 MB over plain HTTP/1.1 isn't slower than ureq or libcurl.** The rows ran one after another, and this transfer drifts between 14 and 24 ms for everybody. In turn: swurl 16, 19, 15 ms, ureq 16, 19, 20; whole programs 21.3, both curls 21.4 and 21.6. Uploads level with AsyncHTTPClient (22 ms).
  `swurl/RESULTS.md` is wrong about it, and `mise run libraries` should run large transfers in turn (S).
- 16 KB sent by a WebSocket server, 285 ns against 205: `memmove` takes another path from 16,384 bytes and varies with the memory. No regression.
- WebTransport's 100 streams at once with tasks: 31–40 µs of CPU a stream, quinn's client 47–75 on the same server. The 29 on record didn't come back.
- 1 MB messages over HTTP/3 go through whole (32 echoes of 64 KB to 4 MB). Why a test server once cut them isn't known.

## Left of earlier surveys

Done: 2026-12-26's 15 to 20 and 23 to 25, and 21 but for two symbols that only tests use; 22 is settled by the prebuilt swift-syntax; all of 2026-12-27 but P3 (a spare UDP socket: only for servers on the same Mac). Open:

| | Worth it? | Size |
|---|---|---|
| `--trace`'s hexadecimal column: a `String` for each byte | yes: 137 → 6 ms a MB in the probe of the 24th | S |
| `contextSwitches: 0` in 26 BytesCompression thresholds | drop it: a different row fails by a switch each time | S |
| PBKDF2-SHA1 two at a time | if encrypted ZIPs matter: 1.3–1.5× (estimated on the 24th) | M |
| `unwrap` without Foundation | about 11 M instructions fewer to launch (estimated on the 24th); localized numbers and sizes need a decision | L |
| RAR and cabinet sets: an unreadable folder is called a missing volume | small | S |
| v6 RPM's payload SHA3-256; seeded NIST handshakes in tests | small; the first needs a sample | S |
| A path buffer round `EntryPath.sanitize`; `PathRef` from C strings; `ThreadLock` to `Mutex`; `ParallelClient`'s state in locals | tidiness, or a few percent | S–M |

## Order

1. B1–B6 with D1, and P7, so that what follows is watched.
2. P1, then P2, P3, P6. P4: find the cause.
3. E2, E1, E5, D2; the records' correction; `--trace`.
4. E3, which E1's types prepare; E4 with it.
5. A server, if wanted. E6 before a release of the library.

Not covered: HTTP/2 tunnels under load, networks with loss, more than 1,000 QUIC connections, most of the parallel exchanges, the WebTransport drafts' text (no network), swurl's command.
