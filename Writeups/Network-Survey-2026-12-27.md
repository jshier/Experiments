# HTTP, WebSocket, WebTransport: what's left to improve (2026-12-27), with what was left of the survey of 2026-12-26

A review of the code of 2026-12-27 for performance, memory for each connection, duplication, and ergonomics. Nothing was changed. Evidence, sites, and what was rejected: `~/Scratch/survey-1227.noindex/`
(`core`, `io`, `shape`, `layout`: a `REPORT.md` each; prototypes in `patches/`). **Probed**: built in a copy and measured there. **Read**: only from the code. S is under an hour, M a few hours. Apple M1 Max; other builds
ran meanwhile, so counts and footprints hold, times don't.

## Bugs

| | What | Size |
|---|---|---|
| B1 | A cancelled connect over QUIC keeps its thread and socket (29.8 s for `AsyncWebTransport`, 2.8 s for `AsyncWebSocket` with `offersHTTP3`): the abort learns of the socket after the handshake (`WebTransportConnecting.swift:33`, `connectHTTP3`) | S–M |
| B2 | `WebTransportClient.connect` without a deadline waits forever for a server that sends no SETTINGS (still there after 330 s): `Deadline(after: 0)` is "never" | S |
| B3 | swurl never calls HTTP/2's `passTime`, so a WebSocket in an HTTP/2 tunnel that only gets pings ends at the 10,000th (probed on the connection without I/O; the missing call is from a search) | S |
| B4 | A blocking WebTransport client that isn't called again leaves its last acknowledgements unsent: many such sessions to quinn slow down to 1.3 s each, and fail | S |
| B5 | `--sanitize=thread` doesn't build (`WebTransportClient.swift:533`, `:666`); `let state = state` first does it (built, not run) | S |

## Memory for each connection

Physical footprint, KB, idle after small messages, at 1,000 connections unless the report says otherwise:

| Loop's server | Loop's client; TLS | Blocking client; TLS | Task client | WebSocket over HTTP/3 | WebTransport | Kept HTTP/1.1; 2; 3 |
|--:|--:|--:|--:|--:|--:|--:|
| 2 | 5; 65 | 20; 81 | 23 | 235 | 214–280 | 20; 81; 208 |

| | What | Gain | Size |
|---|---|---|---|
| M1 | Large buffers from `mmap`: `ByteBuffer` of 256 KB and up. malloc never gives a freed one back (plain C: 64 KB to 8 MB, nothing after 6 s nor after `malloc_zone_pressure_relief`) | after a 1 MB message: blocking client 2,112 → 21 KB, loop's 1,203 → 6 (probed); 7% more instructions in a 1 MB echo | M |
| M2 | TLS's record buffers lent while in use, the sealer's 64 KB made when needed | loop's client over TLS 65 → 16 KB; 10,000 of them 636 → 155 MB (probed) | M |
| M3 | QUIC's datagram batches lent | WebTransport 280 → 170 KB; a quarter of that off loopback (probed) | S–M |
| M4 | HTTP/3: what a burst left given back, QPACK's tables and the instruction buffer made when needed | after 100 heads of 12 KB: 1.71 → 0.45 MB (probed); tables ~60 KB (measured by turning them off) | M |
| M5 | The loop's peers in boxes or chunks, `splices` and `waitingPong` made when needed | server's connection 2.5–4.3 → 1.1 KB (probed) | M |
| M6 | `permessage-deflate` without takeover: one coder for the loop (a decoder stays with a fragmented message) | 55–65 KB → 0 each, 16–32% fewer cycles (probed) | M |
| M7 | Handshake-only state in a block of its own that's freed: it's erased today, but inline | up to 6.2 of 7.9 KB (TLS 1.3), more than half of about 13 KB (QUIC); sizes measured, saving computed | M |
| M8 | Packing: `SentPacket`'s four Bools in a byte, `QUICStream`, `PeerStream`, `PeerConnectionID` sorted | 40 → 32, 336 → 296, 64 → 48, 80 → 64 bytes; connections themselves only 1–4% | S |
| M9 | A budget over all of a loop's connections: only each one is bounded (64 MB queued) | a bound, not a saving | M |

Not recommended alone: a 16 KB hash table for deflate with takeover (137 KB a connection; output up to 3% larger). HTTP content decoders allocate at `init` (gzip 207 KB, Brotli 819 KB asked for): resident size not measured.

## Speed

| | What | Gain | Size |
|---|---|---|---|
| P1 | HTTP/2 and HTTP/3 find a frame's stream from the first slot when streams take turns | 100 streams, a 1 KB frame: HTTP/2 149 → 25 cycles, HTTP/3 180 → 52 (probed). HTTP/3's exchange cost 4% more with M4's trimming in the same probe: separate them | S–M |
| P2 | A read that ends with a whole WebSocket message makes a second call | client 31 → 14 cycles, server 35 → 19 (probed) | S |
| P3 | A spare UDP socket for the next WebTransport session | 190 → up to 520 sessions a second (quinn's server; quinn 368), CPU halved; servers on the same machine only (probed) | M |

## Duplication and ergonomics

| | What | Size |
|---|---|---|
| D1 | Writing an HTTP/3 segment to QUIC, and "read all there is on a stream", each in four files; `HTTP3Tunnel.waitForAnswer` differs already | S |
| D2 | Idle frames' allowance and `passTime` three times (35 lines); HPACK's and QPACK's decoded field twice (80 lines; item 20 of the 26th) | M |
| E1 | Text and arrays into `send`, `write`, `sendToAll`, and `HTTPURL("…")`; `WebSocketMessage.text` | S |
| E2 | A blocking `receive() -> Message?`, and answering inside `receive`'s closure; `sendPing`'s pong, promised and dropped | S–M |
| E3 | WebTransport's tasks API: deadlines after `connect`; `write`'s 0 for both "no room" and "over"; `readToEnd(atMost:)` says `.ended` for "too long" | M |
| E4 | Errors, `HTTPURL`, and `SocketAddress` that print; `Deadline` whose 0 isn't "never" (item 15 of the 26th, and B2's cause) | S–M |

## Left of 2026-12-26

Checked against today's code: 16 (copies before text: 15 sites), 17 (decoders' outer code), 18 (extraction and failure types), 19 (BytesJSON's repeats), 21 (unused symbols, `RESULTS.md.orig`), 24 (`Tools/check`), 25 (`AGENTS.md`'s M3 Ultra limits) are open.
15 is in E4, 20 in D2. 22 is mostly settled by `Tools/swift-syntax-prebuilt`.

## Order

1. B1–B5, with E4's `Deadline`, P1, and P2.
2. Memory: M1 and M2 first, then M5, M6, M4, M3, M7 and M8, M9.
3. D1, D2, E1–E3, then what's left of the 26th. P3 when somebody needs it.

Not covered: HTTP/2 tunnels under load, 10,000 QUIC connections, many WebTransport sessions active at once, 1 MB messages over HTTP/3 (the test server cut the connection; not looked into).
