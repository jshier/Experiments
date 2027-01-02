# HTTPBytes: measurements and decisions

M1 Max (8 performance and 2 efficiency cores), macOS 27.2, Swift 6.4 (Xcode 27.3). Benchmarks are in their own package,
`Benchmarks/` (C references and swift-http-types stay out of the library's build): baselines in
`Benchmarks/.benchmarkBaselines/HTTPBytesBenchmarks/`. Corpus: `Tools/test-data fetch qifs http-corpus` (qifs' real
HTTP/3 traffic as HTTP/1 heads: 401 requests, 580 B average; 383 responses, 953 B average). References: picohttpparser
(dd573d8) and llhttp (release 9.4.4), built -O3 with NDEBUG from `Tools/test-data fetch picohttpparser llhttp`.

## 2027-01-02: keys given more than once, server-sent events, text out of fields (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

Times of one build each of the old code and the new, the least of three runs; other builds ran beside them.

| Members, keys all different | Dictionary written | Parameters written | `Content-Disposition` checked |
|---|---:|---:|---:|
| 16 (nothing changed) | 2.56 → 2.57 µs | 1.83 → 1.96 µs | 2.44 → 2.39 µs |
| 17 | 2.88 → **0.87 µs** | 1.93 → **0.79 µs** | 2.46 → 2.96 µs |
| 100 | 91 → **4.7 µs** | 70 → **4.2 µs** | 92 → **5.6 µs** |
| 1,000 | 8.2 ms → **43 µs** | 7.5 ms → **40 µs** | 9.3 ms → **33 µs** |
| 8,000 (47 KB) | 557 ms → **0.37 ms** | 399 ms → **0.33 ms** | 594 ms → **0.26 ms** |

- **Every key was compared with every other**, by reading the field again. From 17 members on, one pass notes where the keys are, and they're sorted (`RepeatedKeys`): n log n. Up to 16 it's as before, without memory (a dictionary of
  seven: 17,599 → 17,662 instructions, the same cycles). No limit: RFC 9651 wants 1,024 members to be taken at least. Sorted rather than hashed, as a peer can choose keys with one hash. The old way is in the tests, and gives the same for 1,000 random fields, damaged ones and too little room among them.
- **`ServerSentEventParser`** (`text/event-stream`): 3,500 to 3,570 instructions and 628 cycles for an event of 250 bytes, 4,555 to 4,624 if it comes in pieces of 100 (by the build and the process), one allocation each (its text). It takes bytes from a span and gives one event, rather than taking all and keeping a queue: what wasn't read stays with whoever has the
  body, and an event that's too large is an error after those before it, however the stream was cut. `Tools/fuzz event-stream`, whole against pieces and against the specification by its letter: 1.8 million runs, nothing.
- **`next(in: &bytes)`** beside each `next(in:consumed:)` takes what was used from the span, which can't be forgotten. Both stay public: a chunk of 100 bytes costs 42 instructions and 5.3 cycles by the count, 51 and 6.2 by the span, a DATA frame 105 and 107;
  and whoever reads from a buffer that moves its bytes (swurl) has to let go of them by their number.
- **`requestBody(version:method:)` has no default for the method**: without it, a CONNECT with a `Content-Length` was framed as having a body. Our own comparison with llhttp had left it out.
- `HTTPFieldStore`: `text(of:)`, `texts(of:)`, `set(_:_:)`, `remove(_:)`. The bytes stay in order and without gaps, and what's vacated is cleared if the store has anything `neverIndexed`.

## 2027-01-01: bodies with several codings, loose chunk sizes, names in other scripts (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

The old code and the new, each in a program of its own: the least of seven runs, instructions / cycles; other builds ran beside them.

| | Before | Now |
|---|---:|---:|
| A reset, and 1,000 bytes of gzip | 12,874 / 3,050 | **9,533 / 2,205** |
| the same, Brotli | 19,294 / 3,865 | **15,954 / 2,990** |
| the same, Zstandard | 38,846 / 8,409 | **35,502 / 7,378** |
| 1 MB of gzip | 1,286 K / 284 K | 1,283 K / 288 K |
| gzip twice, 200 KB | 331 K / 85.0 K | 331 K / 84.3 K |
| 1 MB in chunks of 4 KB | 12,150 / 1,790 | 12,424 / 1,769 |
| 1 MB in chunks of 100 bytes | 462 K / 66.9 K | 473 K / 67.9 K |
| URLs of five kinds | 381–2,985 | the same |

- **Up to five codings** (curl's limit), each in an object that has the one around it (`OuterCoding`). The decoder had room for two within itself before, and is half as large now: a reset for one coding took 3,350 instructions more then, most likely for clearing the second.
- **What was wrong with two**: what the outer decoder still held when its input was used up was never asked for, nor its trailer and next member. What goes between two counts against the limit now (an eighth and 64 KB more than the body may have,
  for bytes that don't get smaller).
- **And with one** (`Tools/fuzz http-body`, new, found it in its first minute): a gzip member or Zstandard frame that ended exactly where the bytes kept between two pieces do was "malformed" if anything followed it in that piece, and bytes after the
  end of a Brotli or DEFLATE stream passed if they came with its last ones. After the fix: 583,000 runs, nothing.
- **A chunk costs an instruction more** in this loop (the compiler keeps another constant in a register) and no more cycles.
- **Names in other scripts are converted apart from the parser** (`HTTPURL.converting`): with the conversion passed down through it, every URL that had to be normalized took 65 instructions more.

## 2026-12-31: a buffer's rare part out of line (HTTP/2 and HTTP/3 client; Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

`HTTPComparison/compare --filter 'HTTP/[23] client'`, instructions / cycles a unit, old and new in one session. Sending over HTTP/2 took 426 instructions a frame where 327 were recorded without `ByteBuffer._noteEnd()` (added 2026-12-28) and 334 before it.

| | per | Before | Now | Best other |
|---|---|---:|---:|---:|
| HTTP/2, 1,000 exchanges | exchange | 4,758 / 715 | 4,625 / 692–707 | cursed-http 3,899 / 685–696 |
| HTTP/2, 16 MB received | 16 KB frame | 157 / 20.0 or 25.7 | 156 / 19.9 or 24.8 | cursed-http 148 / 24.3–24.6 |
| HTTP/2, 16 MB sent | 16 KB frame | 426 / 55.4 | **336 / 44.3** | nghttp2 620 / 93.0 |
| HTTP/3, 1,000 exchanges | exchange | 5,588 / 840 | **5,345 / 797–828** | nghttp3 10,132 / 1,831 |
| HTTP/3, 1,000 exchanges, table | exchange | 5,542 / 869 | **5,294 / 822** | nghttp3 8,784 / 1,608 |
| HTTP/3, 16 MB sent | 16 KB frame | 538 / 77.1 | **454 / 68.0** | nghttp3 1,134 / 182 |

- **Why**: `compact()` is inlined into `ByteBuffer.fill(_:)`, and the four instructions it gained made `withFreeCapacity` too large to be inlined into its callers: every nine-byte frame header became two calls. `compact()`'s work is
  `_moveToFront()` now, out of line, and `withFreeCapacity` is `@inline(__always)`. `usedCapacity` stays right for every size of buffer.
- **Tried**: the bookkeeping only for buffers over 256 KB (432 instructions), as a branch instead of a store (426): no gain, since it isn't what costs. `fill` `@inline(__always)` too: the same program.
- `didSend` doesn't consume 0 bytes after each frame any more, nor write a finished frame's record back (350 to 336).
- Receiving takes 20 or 25 cycles a frame from run to run at the same instructions, for cursed-http too: a tie.

## 2026-12-27: streams taking turns, reads of one message, and what a connection holds

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4. Other work ran beside it, so instructions and allocations only, no times: package-benchmark's
`Counts:` and `Held:` rows, p90.

### A frame's stream is searched from the slot after the last one

Servers that send several responses at once send a frame of each in turn. `takeData` looks at the last frame's slot, then at the one after it, wrapping, without a
call; whatever else comes is searched from there on (`nextSlot(of:)`). Millions of instructions for the same 1 KB DATA frames, by how many streams take turns:

| Row | Before | After | |
|---|---|---|---|
| HTTP/2, 2 streams | 4.170 | 1.678 | −59.8% |
| HTTP/2, 10 | 4.534 | 1.676 | −63.0% |
| HTTP/2, 100 | 8.585 | 1.676 | −80.5% |
| HTTP/2, 100 in random order | 8.477 | 7.479 | −11.8% |
| HTTP/2, exchanges | 4.739 | 4.738 | −0.03% |
| HTTP/3, 1 stream | 3.053 | 3.033 | −0.7% |
| HTTP/3, 2 | 6.230 | 3.144 | −49.5% |
| HTTP/3, 10 | 6.590 | 3.143 | −52.3% |
| HTTP/3, 100 | 10.641 | 3.143 | −70.5% |
| HTTP/3, 100 in random order | 10.519 | 9.650 | −8.3% |
| HTTP/3, 100 responses with 12 KB heads | 12.198 | 12.075 | −1.0% |
| HTTP/3, exchanges | 5.648 | 5.665 | +0.29% |
| HTTP/3, exchanges with the table | 5.624 | 5.636 | +0.22% |

HTTP/3's exchanges are inside the 0.5% allowed, and their thresholds stay as they were. A search called from `takeData` cost HTTP/3's exchanges 1.6%, and failed both codegen gates;
bounds checks in it cost random order 10–11%.

### A read of one whole WebSocket message

A read that holds one message ends with a second call of `next(in:)`, which has nothing to look at. Instructions a read (10,000 of 16 B):

| Row | Before | After | |
|---|---|---|---|
| Client, one message a read | 332 | 210 | −36.7% |
| Server, one message a read | 472 | 380 | −19.5% |
| Client, many in one read (40,000) | 36.1 | 36.1 | +0.01% |
| Server, many in one read (40,000) | 64.2 | 64.2 | 0 |

A client answers inline. In a server's `next(in:)` the same test took the loop over many messages from 64 to 86 instructions a message (+34%), so there it's the
first thing `nextOfAny` does; inline, one message a read would have been −22.0%.

### What a connection holds

Bytes and allocations held by a client connection (`Held:` rows), before; with the field tables' memory made at the first insertion, and the QPACK encoder's when a peer
allows it a table; and with the static tables' entries made once a process, not for each coder:

| Row | Before | Tables when used | Static entries once |
|---|---|---|---|
| HTTP/2, new | 362,432 B, 21 | 337,984 B, 19 | 333,248 B, 13 |
| HTTP/2, after 100 requests at once | 369,344 B, 32 | 357,120 B, 32 | 352,384 B, 26 |
| HTTP/3, new | 392,704 B, 35 | 325,184 B, 20 | 317,280 B, 14 |
| HTTP/3, after 100 requests at once | 574,976 B, 248 | 519,680 B, 235 | 511,776 B, 229 |
| HTTP/3, the same with 12 KB heads | 2,878,976 B, 448 | 2,823,680 B, 435 | 2,815,776 B, 429 |

307,216 bytes of a new HTTP/3 connection are the buffer for Huffman-coded strings (the field section limit, 300 KB), pages that nothing touches until a string is that
long. The rest is 85,488 → 17,968 → 10,064 bytes. Exchanges cost what they did: +0.20% (HTTP/2), +0.36% (HTTP/3), +0.29% (HTTP/3 with the table) of the thresholds, where
the lines before were +0.20–0.44% too.

A WebSocket connection's own value is 528 bytes, not 896 (its masking keys are in memory made with the first frame that needs one, and given back by `releaseMemory()`),
and an HTTP/3 server stream's 48, not 64 (the order of its fields).

**Tried and dropped: giving back a request's buffers when it ends.** With buffers over 4 KB freed, and places past the eighth, 100 requests with 12 KB heads left 351,744
bytes, not 2,823,680 (and without them 351,744, not 519,680). But the next burst makes them again: +3.7% instructions for bursts (0.5% is allowed), +0.44% for exchanges.
Freeing in the WebSocket's `didSend` broke six zero-allocation rows for the same reason. Only the owner knows that a connection is idle: `releaseMemory()` is for that (below).

Since `ByteBuffer` takes more than 256 KB in pages from the system, `Held:WebSocket_client_1_MB` and `_server_1_MB` say 0 bytes: the metric counts `malloc`'s only. What such a connection
has is measured by swurl's `./footprint`.

### An idle connection's memory: `releaseMemory()` on HTTP/2 and HTTP/3

After 100 requests at once with 12 KB heads, and `releaseMemory()`:

| Connection | Kept | After `releaseMemory()` |
|---|---:|---:|
| HTTP/2 | 1,921,152 B | 30,336 B |
| HTTP/3 | 2,815,776 B | 20,256 B |

It may be called between any two events: what's in a buffer stays, and so do the field tables. The next field section makes the decoder's scratch again. Exchanges against
their thresholds: +0.12% (HTTP/2), +0.44% (HTTP/3), +0.29% (HTTP/3 with the table).

### Deflate coders lent to connections (`WebSocketDeflateCoders`)

A connection that keeps no history between messages needs a coder only while it handles one. 100 server connections, each after an exchange:

| Connections | Held | Mallocs |
|---|---:|---:|
| Without history, before | 6,608,640 B | 1,812 |
| Without history, coders of their own | 6,603,904 B | 2,012 |
| Without history, coders lent | 123,904 B | 112 |
| With history, before | 14,787,840 B | 2,012 |
| With history | 14,783,104 B | 2,212 |

A connection's own coders are in boxes now, made with its first message: two more mallocs each. 1,000 exchanges: 44,695,551 → 44,723,387 instructions without history
(+0.06%), 45,182,230 with coders lent (+1.1% over a connection's own), 20,742,143 → 20,802,500 with history (+0.29%); no mallocs once the pool is warm.

### One `IdleFrames`, one `DecodedField`

HTTP/2, HTTP/3, and WebSocket count frames that carry nothing, and forgive them with time, in one type; what bytes earn stays each protocol's own. HPACK's and QPACK's
decoders return one `DecodedField`, and one public `HTTPDecodedField`. Instructions against the thresholds, before and after: HTTP/2 exchanges +0.12%, +0.12%; HTTP/3
exchanges +0.44%, +0.44%; with the table +0.29%, +0.29%; WebSocket messages −0.08 to +0.01%.

## 2026-12-27: every hot path against the fastest libraries (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

What was slower than some library in the first comparison (`../HTTPComparison/RESULTS.md`), and everything on the way. Cycles, with instructions in parentheses, the least of 9 to 15 interleaved rounds of `../HTTPComparison` or of a program with the old and the new sources in it, while other builds ran: cycles and instructions hold then, times don't.

| Work | Before | After | The fastest other |
|---|--:|--:|--:|
| HTTP/2 client: an exchange | 1,003 (6,530) | **706** (4,766) | cursed-http 746 |
| HTTP/2: a 16 KB DATA frame received | 61 (422) | 28 (159) | cursed-http 27.5 (148) |
| HTTP/2: a 16 KB DATA frame sent | 52 (345) | **49** (334) | nghttp2 97 |
| HTTP/3 client: an exchange | 960 (6,349) | **842** (5,583) | nghttp3 1,767 (10,134) |
| HTTP/3: the same with a dynamic table | 983 (6,272) | **871** (5,563) | nghttp3 1,555 (8,787) |
| HTTP/3: a 16 KB DATA frame received | 60 (411) | **31.5** (109) | nghttp3 37.1 (199) |
| HPACK, 401 requests written from text | 2,018 | **765** | nghttp2 1,286 |
| HPACK, 383 responses written from text | 2,828 | **1,330** | nghttp2 3,215 |
| QPACK, 401 requests from text | 2,466 | **1,152** | cursed-http 1,492 |
| QPACK, 383 responses from text | 3,318 | **1,722** | cursed-http 2,402 |
| Chunked body: chunks of 64 B; 1 KB; 4 KB | 11.1; 11.9; 11.6 | **6.8; 8.4; 7.3** | httparse's size loop alone 16; 24; 22 |
| Chunks of 16 B to 4 KB, varied | 52.7 | 36.6 (89) | httparse's size loop alone 31.4 (97), llhttp 77 |
| Response heads, 383 | 434 (2,110) | **371** (1,755) | cursed-http 371–436 |
| Request heads, 401 | 267 | **234** | cursed-http 278 |
| Request heads, top 1,000 sites (3,533) | 692 | **623** | cursed-http 771 |
| Response heads, top 1,000 sites (2,054) | 1,068 | **961** | cursed-http 988 |
| A URL, the usual kind | 529 | **161** | ada 246 |
| `Priority` | 86 | **50** (9 with `HTTPPriority(parsing:)`) | libsfv 69 |
| A structured dictionary; a list | 602; 428 | **404; 297** | libsfv 613; 398 |

(The heads' rows are from the old and the new scanner in one program: compared with each other. Tiny requests of 38 bytes are the one kind where another library is ahead, hparse with 41 cycles to 50: it checks less. URLs of 65 to 512 bytes: ada 185 and 237, HTTPBytes 210 and 247. Requests written from a field store made for each one, text to store to HPACK: 2,058 → 1,681, nghttp2 1,286, which checks nothing.)

The package's own rows from before and after are the baselines `perf-1227-before` and `perf-1227-after`: 10 to 86% fewer instructions in the hot paths changed, 1.5 to 5% more for heads of 38 bytes.

What did it:

- **`takeData`**: more of a DATA frame that's already begun is answered before anything else is looked at. HTTP/3's `next` is an inlinable choice between that and an out-of-line `nextEvent`; HTTP/2's stays whole, since there the call cost exchanges more than it saved frames.
- **A frame's header read as one word** (`HTTP2FrameHeader`), its usual kind (HEADERS, whole) recognised by one comparison.
- **Plain fields** (`HTTPResponseSection.takesPlainly`): a field whose name the tables know, that no rule is about, and whose characters are known to be good goes straight to the caller.
- **Fields a request always has are written at once** (`encodeRequest`, `encodePseudo`), and `encode(stream:into:instructions:fields:)` writes field by field from the caller's text, without a store.
- **Chunk sizes by their number of digits, with branches the predictor gets right**, rather than one computation for all: a chain of dependent instructions became a guess that's checked. The last size line is remembered: a body of equal chunks compares 8 bytes.
- **Heads**: names and lengths found from the block's masks while the next block loads (`walkedField`).
- **URLs as they stand** (`URLAsItStands.swift`): 64 bytes at a time, all of the delimiters and everything that needs rewriting in one pass; only what has something to rewrite takes the old way.

Tried and not kept: reading a head's lines with one unaligned 64-byte load each; the masks of the block ahead; selects instead of branches in the walk; a walk that chooses by what the last head was like; chunk digits with halves and letters apart (37.7 cycles for 36.6); an out-of-line `nextEvent` in HTTP/2.

The same behaviour: 808,000 rounds of both HTTP/2's and HTTP/3's mutators through the old and the new code, 420,577 different outcomes, no difference; the bulk sweeps in both. `codegen-gates.tsv` has the hot paths now, and every threshold is met as it was.

## 2026-12-23: an HTTP/3 client connection (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, under load)

`HTTP3ClientConnection` (HTTP3): requests and responses by stream, the control stream, QPACK's two streams and blocked responses,
GOAWAY, and RFC 9114's rules for a client, without I/O or QUIC. It shares HTTP/2's request rules (`HTTPRequestRules`) and the
tracking of a response's fields (`HTTPResponseSection`), both in HTTPBytes now. In memory (`HTTP3ClientBenchmarks.swift`, p50s; one
connection kept over all iterations; HTTP/2's rows from the same run):

| Row | Per iteration | Each | Time | Mallocs | HTTP/2 |
|---|---:|---:|---:|---:|---:|
| 1,000 exchanges (GET, five fields and 13 bytes back) | 7.20 M instructions | 7,200 an exchange | 318 µs | 0 | 6.37 M, 279 µs |
| The same, two of four fields from QPACK's table, each section acknowledged | 7.36 M | 7,360 | 337 µs | 0 | |
| 16 MB received in 1,008 DATA frames | 412 K | 409 a frame | 16 µs | 0 | 424 K, 18 µs |
| 16 MB framed in 1,008 DATA frames, each queued and written on its own | 1.14 M | 1,130 a frame | 52 µs | 0 | 608 K, 28 µs (16 at a time) |

The zeros are gated (`Thresholds/`: `Allocations:HTTP3_client_*`). A driver frames a body in larger pieces (HTTP/3 sets no limit on a DATA
frame), so the last row's cost is per piece, not per 16 KiB. Sharing the rules took HTTP/2's exchange from 6.85 M to 6.37 M; its
frame rows went up 3% (411 → 424 K, 591 → 608 K).

**Copies.** A field section is copied once, into its stream's buffer, so a stream may be cut anywhere (a transport's ring wraps, a
packet ends) and nothing must arrive whole. DATA is handed out where it is. Request bodies are never copied here.

**No request waits for QPACK's table**: the encoder is told the server allows no blocked streams whatever its settings say, so a field
goes into the table and is referred to once the server has acknowledged it.

**Limits** (`HTTP3ClientOptions`): field section 300 KiB, and HEADERS of twice that; 100 blocked responses; 16 KiB of QPACK
acknowledgments unsent; 10,000 frames or streams that carry nothing without progress between them; 100 interim responses; 16 KiB for a
control frame; 32 streams of the server's unidentified at once. Field sections and interim responses past theirs reset their stream, the
rest end the connection.

## 2026-12-23: an HTTP/2 client connection (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, under load)

`HTTP2ClientConnection` (HTTP2): streams, both directions' flow control, HPACK, SETTINGS, PING, GOAWAY, and RFC 9113's rules
for a client, without I/O. In memory (`HTTP2ClientBenchmarks.swift`, p50s; one connection kept over all iterations):

| Row | Per iteration | Each | Time | Mallocs |
|---|---:|---:|---:|---:|
| 1,000 exchanges (GET, five fields and 13 bytes back) | 6.85 M instructions | 6,850 an exchange | 305 µs | 0 |
| 16 MB received in 1,008 DATA frames | 411 K | 408 a frame | 18 µs | 0 |
| 16 MB framed in 1,008 DATA frames | 591 K | 586 a frame | 28 µs | 0 |

The zeros are gated (`Thresholds/`: `Allocations:HTTP2_client_*`).

On a socket: a synchronous driver (`~/Scratch/swurl.noindex/h2`, 256 KiB receive buffer, body discarded) against nghttpd 1.72.0 on
loopback without TLS, and curl 8.24.0 (`--http2-prior-knowledge -o /dev/null`) in the same minute. The machine was busy, so read the
instructions, which are the whole process's, kernel included:

| | Driver | curl |
|---|---:|---:|
| 1 GiB down | 889 M instructions, 0.38 s | 1,870 M, 0.42 s |
| 100 MiB up (curl reads it from a file first) | 285 M, 0.08 s | 879 M, 0.14 s |
| 20,000 small GETs on one connection | 1,172 M, 0.48 s | 9,734 M, 1.95 s |

**Windows.** The same download with stream and connection windows of 1 and 1 MiB, 8 and 16, 32 and 64, and 2 GiB: 2,049, 257, 65, and
2 sends (updates go out at half a window), and 0.38–0.49 s for all of them, no order that lasted from one round to the next. The windows
hold no memory here (nothing is buffered), so the default is 32 MiB and 64 MiB: updates that cost nothing and still bound what a
server may send unasked. Against nginx 1 GiB took 0.36 s, against Caddy 0.84 s.

**Limits** (`HTTP2ClientOptions`): header list 300 KiB; a field block of 64 fragments or twice the list limit; 16 KiB of replies unsent;
10,000 frames that carry nothing without progress between them; 100 interim responses; data on a stream given up only within the window
it had. All but the header list and the interim responses, which reset their stream, end the connection.

## 2026-12-21: the zero-allocation gates have thresholds (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

The `Allocations:` rows declared zero as their tolerance, but no threshold file was ever recorded, so nothing was checked
(`benchmark thresholds check` said "Could not find any matching absolute thresholds"). All 26 measure 0 mallocs at every
percentile, now recorded in `Benchmarks/Thresholds/`. Check them from `HTTPBytes/Benchmarks` (the benchmarks are their own
package): `swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:.*'`.

## 2026-12-11 sweep: everything since 26c0059 (baselines `sweep-before` → `sweep-after`, M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

A before/after sweep of the change set after 26c0059 (Bytes' cursors and shared primitives, BytesCompression's
decoder shape): the benchmark package's full suite in a worktree at 26c0059 and in a frozen copy of the working tree,
one after the other. Judged by instructions and mallocs only (Spotlight and another agent's tests were running). Of
209 rows, two moved more than 1% at the p50 (`Tools/bench-table Benchmarks sweep-before sweep-after`), and neither is
a change: the NIOHPACK row is bimodal (9.35–12.5 M in both runs) and its minimum moved +0.1%; it is swift-nio's code.
Every malloc count is the same. No thresholds here.

| Row (p50s) | Instructions before | after | change | Mallocs before | after |
|---|---:|---:|---:|---:|---:|
| HPACK decode (383 responses): NIOHPACK | 9 M | 9.363 M | +4.0% | 1,970 | 1,970 |
| HTTP/1 chunked body (1 MB, 4 KB chunks): HTTPBytes | 61 K | 60 K | -1.6% | 0 | 0 |

## 2026-11-25: Bytes' block loads and `cmeq` matching (baselines `scan-before` → `scan-after`)

Nothing in HTTPBytes changed for speed: Bytes' `byteBlock(at:)` loads its four vectors unchecked under its one
precondition (the checked loads kept a compare and a branch each in callers' loops), and its 16-byte scans load
unchecked and match with one `cmeq` (`../Bytes/Benchmarks/RESULTS.md`, 2026-11-25). `HeadScanner`'s 64-byte
`farStop` loop: 48 → 29 instructions a block. `HTTPCharacters.matches(_:)` is gone: its 16 callers take a comparison
with Bytes' `ByteMatches(_:)`, and the two uppercase tests are `matching(in: 0x41...0x5A)` (the same machine code).

| Row (HTTPBytes) | Instructions before | after | Time before (µs) | after |
|---|---|---|---|---|
| request heads, 401 requests, 232 KB | 586 K | 501 K (−15%) | 37 | 34 |
| request heads, top-1k, 4.1 MB | 9,765 K | 8,413 K (−14%) | 741 | 728 |
| response heads, 383 responses, 365 KB | 923 K | 815 K (−12%) | 54 | 52 |
| response heads, top-1k, 4.1 MB | 7,807 K | 6,603 K (−15%) | 660 | 657 |
| 1,000 × 20 fields of 128 B | 4,653 K | 3,809 K (−18%) | 261 | 272 |
| 1,000 × 20 fields of 8 B | 2,535 K | 2,380 K (−6%) | 138 | 133 |
| 1,000 tiny requests, 38 B | 394 K | 346 K (−12%) | 18 | 16 |

Every head row −3% to −18% in instructions; times within the runs' drift (one run each), the long-field rows not
faster for the instructions (the scan is a small part of a head's time, and branch-bound).

## 2026-11-24, E2: the dynamic table's ring on `MaskedTable`; docs (fix plan D9, D10; baselines `fix-E2-before` → `fix-E2-d9-http` → `fix-E2-after`)

Bytes' `MaskedTable` (Bytes/Benchmarks/RESULTS.md, "E2"), tried on
HPACK's and QPACK's tables, kept where the rows stayed flat.

- **Kept: the dynamic table's ring of entries** (`DynamicFieldTable.entries`, a `MaskedTable<DynamicFieldTableEntry>`;
  `entryMask` is its mask). `entry(at:)`, `entry(number:)`, and `insert`'s store index by insertion number with no
  `unsafe` and no hand mask, and the table frees one allocation fewer. Every HPACK and QPACK row, decoders and encoders:
  0.00% (one −0.09%).
- **Tried and reverted: the encoders' index** (`DynamicFieldIndex`). Six tables, one per array: HPACK encode +0.5 to
  +0.8%, QPACK encode +0.35 to +0.58% (each array's mask its own load, where one shared `bucketMask` and one `slot`
  served all six). One table of per-slot structs and one of interleaved field and name buckets: HPACK encode −0.4 to
  −0.6%, QPACK encode +0.17 to +0.36%. Not flat, so the index stays on its pointers. QPACK's history isn't a fit either
  (its live mask is smaller than its allocation and changes with the capacity), nor the static entries (62 and 99
  slots, not a power of two).
- So the four coders stay `@unchecked Sendable`: the byte store, the index, the static entries, and QPACK's section
  arrays are still raw allocations.
- Break check: with `entry(number:)` reading `number + 1`, HPACKExampleTests (17 issues), QPACKExampleTests (83), and
  QPACKRoundTripTests (11) fail.

D10: `HTTPContentEncoder.init`'s doc states the levels as they run (DEFLATE 0 stores, Brotli 0 runs as 1, levels above a
coding's highest run as it); `reset()`'s doc and the carry buffer's comment were already right (A3 and D10's first part).

## 2026-11-24, E1: a decoder's limit is its own error (fix plan D3; baselines `fix-E1-before` → `fix-E1-after`)

`Writeups/BytesCompression-Review-2026-11-23.md` §3.7. `ContentDecodingStage` told zstd's window limit
(RFC 9659's 8 MB) from a full output by looking at the output after the decoder threw `insufficientCapacity`: room
left meant the limit (`tooLarge`), none meant `outOfRoom`. BytesCompression's decoders now throw
`BytesError.limitExceeded` for the limits a caller sets (a window, a dictionary, a maximum size), and the stage maps the
errors by case: `limitExceeded` → `tooLarge`, `insufficientCapacity` → `outOfRoom`, the rest `malformed`.
`ContentCodingReviewTests.zstdWindowOverTheLimit` still reads `tooLarge` (with `limitExceeded` not mapped, it fails).

Instructions and mallocs: BytesCompression's E1 also made decoders cheaper to make (BytesCompression/RESULTS.md),
which the decoders made per body show: `Body 1 MB text, gzip, whole: HTTPBytes content decoder` 4,735 K → 4,694 K
(−0.9%), the chunked forms −0.8%, `br` 23 M → 22 M (−4.3%, three significant digits); zstd and the encoders equal;
mallocs unchanged (an intermediate version with the DEFLATE window allocated on first use made one more per body, and
was dropped).

## 2026-11-24, later: the content codings' decoding knowledge in BytesCompression (fix plan D5; baselines `fix-D-before` → `fix-D-after`)

`Writeups/BytesCompression-Review-2026-11-23.md` §3.9. What `ContentDecodingStage` knew about the codecs
moved to BytesCompression, where the other containers' mappings are:

- **`deflate`'s container**, zlib or raw DEFLATE (which some servers send under the name), is decided by
  `DeflateFormat(zlibOrRaw:)` from the first two bytes: the same rules as the sniff it replaces (method 8, a window of
  at most 32 KiB, a multiple of 31), shared with the DEFLATE decoder's zlib header check.
- **Whether a stream's end may be followed by another** (gzip members, zstd frames) is
  `DecompressionFormat.allowsConcatenation`, not a second list of codings here (`continuesAfterEnd` asks the format).
- **The coding-to-format mapping is one property**, `HTTPContentCoding.decompressionFormat` (`nil` for identity and for
  `deflate` until its bytes decide), used by the stage's reset; its untyped `do`/`catch` became `do throws(BytesError)`.
- **gzip's and deflate's bodies share one DEFLATE decoder**: `Decompressor` keeps one for raw, zlib, and gzip
  (`DeflateDecoder.reset(format:)`), 184 KiB each, so a connection that decodes both no longer holds two or three.

Test: `resetForEachBody` decodes gzip, zlib, raw-under-`deflate`, Brotli, and stacked bodies in turn through one
decoder, each first cut short, so every switch between DEFLATE's containers goes through the shared decoder mid-stream.

Instructions and mallocs: every payload row the same (the gzip body decoder −0.1%, within its spread); the zero-malloc
gates still zero.

| Benchmark | `fix-D-before` | `fix-D-after` | Change |
|---|---:|---:|---:|
| Body 1 MB text, gzip, whole: HTTPBytes content decoder | 4,735 K | 4,735 K | 0.0% |
| Body 1 MB text, gzip, chunked in 4 KB: HTTPBytes chunked → content decoder | 5,218 K | 5,218 K | 0.0% |
| Body 1 MB text, gzip, chunked in 4 KB: HTTPBytes body decoder (one stage) | 5,235 K | 5,231 K | −0.1% |
| Body 1 MB text, br, whole: HTTPBytes content decoder | 23.0 M | 23.0 M | 0.0% |
| Body 1 MB text, zstd, whole: HTTPBytes content decoder | 10.0 M | 10.0 M | 0.0% |

## 2026-11-24: A small body per message (baselines `fix-C-before` → `fix-C-after`)

A new row, `Body 1.6 KB JSON, encoded gzip (level 6), per message: HTTPBytes content encoder, reused`: an API's 1.6 KB
JSON response (BytesCompression's benchmarks' "JSON (1.6 KB)", made the same way) gzip-coded through one
`HTTPContentEncoder` reset per message, one message an iteration. Small bodies are where the encoder's per-stream setup
shows: BytesCompression's fix plan C2 (DEFLATE's reset clears only the tables a level reads, 64 bytes a store;
BytesCompression/RESULTS.md, 2026-11-24) took it from 207 K to 183 K instructions a message (−11.6%), with no
allocations before or after. The 1 MB rows are unchanged (gzip 138 M, br 182 M, zstd 26 M instructions). The library's
sources didn't change.

## 2026-11-24: `:status` below 100, HPACK's skipped literals in a loop, ranges read once (baselines `fix-B-http-before` → `fix-B-http-after`)

From the review of the unified compression package (`Writeups/BytesCompression-Review-2026-11-23.md`):

- **`:status` 000–099 refused.** HTTP/2 and HTTP/3 field validation accepted any three digits, while `HTTPStatus(code:)`
  reads 100–999: a client could take `000` for an interim response, and a proxy could forward `HTTP/1.1 000`. The first
  digit must be 1–9 (`FieldValidationTests`).
- **HPACK skips too-large literals in a loop.** Past the header list limit, each further literal too large for the
  scratch was skipped by a recursive call (`literal(continuing:)` → `decodeNext` → `literal`), one frame per literal:
  with both limits 0, a 1 MiB block of them (55,000 literals) overflowed a test's stack (signal 10 with the recursion
  put back). Now `literal` returns an internal `skipped` status and `decodeNext` goes on in its loop
  (`HardeningTests.manySkippedLiteralsDontRecurse`). HPACK decode rows: −0.6 to −0.9% instructions (1,906 K → 1,893 K
  for 383 responses); encode unchanged.
- **`HTTPRangeSet.resolve` reads the field once.** It swept the set by re-reading the field for every range it wrote
  and every time one grew (about 500 times an 8 KB field's length). Now the satisfiable ranges go into an
  `InlineArray<256, Range<Int>>` on the stack as they're read, kept sorted by insertion (at most 256), then one sweep
  merges them into the caller's storage, which still only has to hold the answer (`RangeTests.largestSets`: 256 ranges
  in descending order, merged and not; one more ignored; the random comparison with a plain sort-and-merge at every
  storage size passes unchanged).

All 62 tests pass (4 known issues, as before).

## 2026-11-23, latest: zstd through `Decompressor`; the fills; the input-conversion sweep (baselines `stage3-before` → `stage3-after`)

**zstd bodies through BytesCompression's `Decompressor`.** `DecompressionFormat.zstd` now carries a window limit
(`.zstd(maximumWindowSize:)`, BytesCompression/RESULTS.md stage 3), so `ContentDecodingStage` dropped its own
`ZstdDecoder?` and resets its one `Decompressor` for `.zstd(maximumWindowSize: 8 << 20)` (RFC 9659 §3); every coding
now decodes through it. New rows, added before `stage3-before`: "Body 1 MB text, zstd, whole: HTTPBytes content decoder"
(a decoder per body), the same with a decoder reset per body ("reused"), and the gate `Allocations:Body_zstd_reused`.

| Row | before | after |
|---|---:|---:|
| Body 1 MB text, zstd, whole: content decoder (made per body) | 10.0 M instr., 4 mallocs | 10.0 M, 4 |
| … reused (reset per body) | 10.0 M, 0 mallocs | 10.0 M, 0 |
| `Allocations:Body_zstd_reused` | 0 | 0 |
| Body rows gzip (whole, chunked, one stage), br; encode rows; every HPACK/QPACK row | | equal (within ±0.1%, references ±0.8%) |

Equal at bench-table's resolution: the dispatch is one `switch` per call, about 16 calls per 1 MB body (64 KB of output
each). The 16 MiB-window frame is still `tooLarge` (`ContentCodingTests`), now refused by `Decompressor`.

**The non-zero fills** (the follow-ups' §2: `DynamicFieldIndex`'s -1 buckets, `StaticFieldEntries`' `noIndex`): nothing to
convert. -1 in an `Int` and `0xFF` in a `UInt8` are byte splats, and LLVM already makes them `memset` calls:
`Tools/calls … 'DynamicFieldIndex.init|StaticFieldEntries.init'` shows `_memset` (2 and 1), and `Tools/loops` finds no fill
loop in either, in `HPACKEncoder.init`, or `reset`. Only multi-byte patterns that aren't splats (LZMA's `0x0400`) were
filled an element at a time. The rest of HTTPBytes' `repeating:` uses are `SIMD16` splats or small `InlineArray`s.

**The input-conversion sweep, HTTPBytes** (every checked conversion and checked arithmetic on peer input: prefix integers,
QUIC varints, QPACK's Required Insert Count and Base, HTTP/2 and HTTP/3 frame lengths and settings, Content-Length, chunk
sizes, ranges, dates, Structured Field numbers, cache directives): no reachable trap. Prefix integers stop at 5 bytes
(HPACK, then `<= UInt32.max`) or 62 bits (QPACK); QPACK's `encoded <= fullRange` comes before the division (MaxEntries 0
can't divide by zero) and its Base arithmetic is wrapping, then range-checked; Content-Length and chunk sizes are bounded by
digit count before multiplying; ranges and delta-seconds saturate. Not conversions, reported for later: `HTTPRangeSet.resolve`
re-parses the value per output range (a 64 KiB `Range` of 256 zero-padded ranges: about 500 full parses, CPU, not measured);
HPACK's literal path recurses once per oversized Huffman literal after the list limit is exceeded (bounded by the 1 MiB field
block buffer; a loop would remove it); HTTP/2 and HTTP/3 `:status` accept `000`–`099` (HTTP/1 requires a first digit of 1–9).

## 2026-11-23, later: safe forms where they're free (baselines `safe-http-before`, `safe-http-after-1`…`-5`, `safe-http-after`)

The library survey's unsafe audit (Writeups/Library-Survey-2026-11-23.md, "Unsafe code") marked about 220 of HTTPBytes'
506 `unsafe` lines as safe now at little or no cost: loads under a dominating count guard (probe P3: identical machine
code) and the coders' masked tables on `UniqueArray` (probe P5: +1–3 instructions a random access, free in loops). Each
was converted, measured by instructions on the HTTP/1, HPACK, QPACK, field store, date, field value, and Structured
Fields rows (taken with three other agents building: instructions only), and kept only if free. The pointer-and-count
HPACK/QPACK/Huffman decoders (the audit's K list) weren't touched.

**Kept** (45 lines of `unsafe` code gone, 2 added; one `@unchecked Sendable` of five gone). Every row of the final
baseline within ±0.3% of `safe-http-before` (73 instruction rows; the largest moves −0.3% Cache-Control, +0.1% HPACK
decode of 383 responses), every `Allocations:` gate at 0:

| Site | Form now | Evidence |
|---|---|---|
| `FieldNameLowercase.exactWords` (7), `FieldName.words`' 1–3-byte path (3), `HTTPDate.imfFixdate`'s four words, `HeadScanner.tokenEndNearEnd`'s last 16 bytes | checked `RawSpan.load` after the count test | `lookUpLowercase`, `lookUp`, `imfFixdate`, `tokenEndNearEnd` the same instructions in the benchmark binary (addresses aside) |
| `HTTPDate`'s RFC 850 day name, `HTTPToken.equalsIgnoringCase`'s literal | `immortalSpan(StaticString)` then checked loads (the one `unsafe` stays in `immortalSpan`) | same size; the generic `equalsIgnoringCase` gained one out-of-line trap, its loop the same 11 instructions |
| `QPACKDecoder`'s blocked streams (two pointer lists and a count) | `UniqueArray<QPACKBlockedStream>`, `append`/`remove(at:)` | QPACK decode rows −0.1 to −0.2%; `nextUnblockedStream` 55 → 27 instructions |
| `FieldNameLowercasing`'s scratch, and `HPACKEncoder`'s copy of the same code | `UniqueArray<UInt8>`; the HPACK encoder now uses `FieldNameLowercasing` | `Sendable` without `@unchecked`; the address it returns is still one `unsafe` (the encoders take pointers); off every benchmarked path (unknown names with uppercase letters), HPACK rows unchanged |

**Tried and reverted** (each a cost on a per-field row):

| Change | Rows, instructions against `safe-http-before` | Why |
|---|---|---|
| `FieldName.words`' 4-byte loads checked | HTTP/1 heads with known names +5 to +9% (`lookUp` 173 → 187) | the offsets are selected by `long` (`long ? count − 8 : count − 4`), which LLVM doesn't relate to the count: four checks stay |
| All the tables on `UniqueArray` (`DynamicFieldTable` ring and byte store, `DynamicFieldIndex` with its four per-slot arrays merged into one slot struct, `StaticFieldEntries` padded to powers of two, `QPACKEncoder`'s history, entry starts, sections), masks from the arrays' counts (`after-1`) | HPACK encode +6.7 to +8.8%, decode +2.1 to +2.8%; QPACK encode +0.5 to +5.9%, decode +0.6 to +2.3% | `HPACKEncoder.encodeField` 1,151 → 1,244 instructions, 1 → 25 trap sites. A mask from the count leaves `cbz count` per random access (in loops it's hoisted, as P5 found); a stored mask, or a `UInt8` index (LLVM narrows `count − 1` to 32 bits and loses the fold), `cmp` + `b.hs` |
| … with the byte store back on a pointer (`after-2`) | HPACK encode +3.8 to +5.2%, decode +1.2 to +1.8%; QPACK encode +0.5 to +5.3%, decode +0.6 to +1.4% | an address from `bytes.span.withUnsafeBytes` costs a `count >= 0` check (the buffer pointer's precondition) and a spill per address: the other 3 points of HPACK encoding |
| `StaticFieldEntries` as `InlineArray`s with a value-generic size (`StaticFieldEntries<64>`, `<128>`: every check folds) (`after-3`) | HPACK +39 to +257%, QPACK +114 to +1,005% | the 2–4 KB arrays are copied (`memcpy`) at every subscript through the coder's `let`: AGENTS.md's `InlineArray`-borrowing lesson, again |
| Only `QPACKEncoder`'s history, name history, entry starts, and sections (`after-4`) | QPACK encode −0.8 to +1.5% | |
| Only its sections (`after-5`) | QPACK encode +0.3 to +1.3% (16 in flight the most) | `UniqueArray.append` and `_RigidArray.remove(at:)` stay out-of-line specialized calls |

So the tables the coders read per field stay pointers in coder-owned memory, as do the K-list decoders' scratch and
decoder-stream buffers (written through pointers). Four `@unchecked Sendable`s remain (the two encoders and two
decoders, which hold those pointers). Not tried: `HeadScanner`'s `byte`/`word`/`slice` and `StructuredFieldScan.byte`,
whose callers' offsets have an unknown sign (the audit's P1: +18–23%; the HTTP/1 section below measured 3.71 → 3.43
instructions/B for making them unchecked).

Tests: `swift build --build-tests` without warnings; the default set (265 tests in 62 suites, the four known issues of
the conformance tables unchanged); `BULK_TESTS=1` for h2o's HTTP/1 fuzz corpus, the HPACK and QPACK bulk suites, and
dates (14 tests, h2o's one known issue unchanged).

## 2026-11-23, later: concatenated gzip members and zstd frames in a body

BytesCompression's gzip decoder now takes any number of members (Bytes' RESULTS.md, "one-shot reuse and gzip members"),
and its `decompress` reports `.finished` at each member's end: "complete if your input has ended". The content decoding
stage latched that first `.finished` and refused everything after it, so a gzip body of several members (or a zstd
body of several frames, RFC 8878 §3) whose piece ended exactly at a member boundary lost the rest. Now a stage at the end
of a gzip member or zstd frame decodes what follows as the next one; brotli and deflate still end for good, so bytes
after them are malformed, and so is anything after a gzip member that isn't another member (`1F 8B 08`): the smuggling
test (a request hidden after the gzip stream inside a chunked body) still fails as it should.
`BodyPipelineTests.concatenatedStreamsDecodeWhole` (gzip and zstd; four members, one empty; chunks ending at each
member's end and fixed-size ones; pieces whole, at the first member's size, odd, and a byte at a time; a body cut inside
the second member) failed against the old stage and passes now.

## 2026-11-23: HTTP/1 head parsing (baselines `http1-1`, `http1-2`)

### The design, from three prototypes (phase 0.5)

On the request corpus, per head and per byte (`proc_pid_rusage` instructions and cycles, a throwaway harness):

| Strategy | ns/head | instructions/B | cycles/B |
|---|---|---|---|
| A: scan each line with `firstByteOffset` (16-byte tests, overlapping short-span loads) | 168 | 2.62 | 0.93 |
| B: structural index: 64-byte blocks classified once into masks (CTL/DEL "stops", non-token bytes), walked with ctz | 112 | 3.18 | 0.62 |
| picohttpparser (scalar on ARM: its fast path is SSE4.2) | 225 | 7.81 | 1.23 |
| llhttp | 220 | 6.55 | 1.20 |

A runs fewer instructions and more cycles: its many short scans (header lines are 15–40 bytes) mispredict. B needs a
64-byte movemask, which Swift's SIMD can't express (NEON's `addp` reduction): Bytes now has `ByteBlock` and
`bytes_movemask64` in CBytesNEON (portable fallback: four `bitmask`s). With 16-byte nibble masks in Swift alone, B fell
to 0.87 cycles/B.

A field line is then: the name ends at the first non-token byte (which must be the colon: no other check of the name's
characters), the value at the first stop (which must be CR, then LF); two bit scans. The walk only moves forward, so the
parser keeps the current block's masks, not an index: no memory per head.

### Getting the library to the prototype's speed

| Change | ns/head | instructions/B | cycles/B |
|---|---|---|---|
| First library version (events, field-name lookup per field) | 202 | 6.69 | 1.12 |
| Scanner `next`/`fieldLine` `@inline(always)` (they were calls) | 202 | 5.78 | 1.09 |
| (lookup off, to measure it) | 187 | 4.73 | 1.00 |
| `next(in:)` `@inline(always)` into the caller's loop | 180 | 3.88 | 0.96 |
| Mask building a static function returning values (the out-of-line `mutating build` kept the scanner in memory for the whole loop: AGENTS.md's lesson) | 153 | 3.71 | 0.84 |
| Unchecked byte loads where the offset is proven < count | 150 | 3.43 | 0.80 |
| (lookup back on) | 165 | 4.51 | 0.88 |
| Field-name hash on two 8-byte words, compared against precomputed table words | 157 | 4.17 | 0.84 |

Forcing the mask builder itself inline made it worse (0.98): the mutating wrapper around it was then left out of line.

### A bad first baseline

`http1-1` measured failures: the request line checked the whole remaining buffer against the 64 KiB head limit, so with
more than 64 KiB after a head (the corpus is 232 KB) it threw `headTooLarge` at once, and the benchmark summed results
without checking them. Fixed (the limit is checked where a line ends and where more bytes are needed), with a test that a
small head followed by 100 KB parses, and every benchmark's setup now checks that every head parses. `http1-2` is the
first valid baseline.

### `http1-2` (before the lookup and the last two changes above)

| Row | HTTPBytes | picohttpparser | llhttp |
|---|---|---|---|
| 401 request heads (232 KB) | 65 µs, 1,052 K instructions | 91 µs, 1,820 K | 90 µs, 1,532 K |
| 383 response heads (365 KB) | 104 µs | 130 µs | 132 µs |
| 1,000 tiny requests (38 B) | 43 µs | 20 µs | 51 µs |
| 1,000 × 20 fields of 1 B | 265 µs | 208 µs | |
| … of 16 B | 282 µs | 270 µs | |
| … of 32 B | 336 µs | 348 µs | |
| … of 64 B | 441 µs | 521 µs | |
| … of 128 B | 553 µs | 825 µs | |
| 401 requests into owned fields | 125 µs, 0 mallocs (`HTTPFieldStore`, reused) | | swift-http-types `HTTPFields`: 643 µs, 3,669 mallocs (this table first said 1,018; the baseline has 3,669) |
| 3,000 lookups by name | 8.4 µs (`HTTPFieldStore`, a 16-lane scan of name indexes) | | `HTTPFields`: 647 µs |
| 1 MB chunked body, 4 KB chunks | 3.8 µs (data handed out as slices) | | 3.4 µs |

Every HTTPBytes row allocates nothing (`Allocations:` gates at 0). Open: the fixed cost per field (about 200
instructions with 1-byte values, picohttpparser's 195) and per head (tiny heads, 2.2x pico).

## 2026-11-23: HTTP/1 heads against cursed-http (baseline `http1-opt`)

cursed-http (github.com/public/cursed-http at 5e10ca8, MIT; `Tools/test-data fetch cursed-http`) is a C parser on this
same design whose README says it beats picohttpparser everywhere, Apple M5 included. Its `fbparse.h` and `fbresp.h`
are now a reference (`Benchmarks/Sources/CReferences/cursed_http.c`; they read up to 64 bytes past what they're given,
so the corpora carry 64 bytes of padding), and its `tests/top1k` (3,533 requests that Chromium sent loading the Tranco
top 1,000, 2,054 response heads, values scrubbed) is a corpus: `Tools/test-data fetch http-top1k`
(`Fixtures/top1k/make-top1k.sh`; request bodies left out). Measured with a harness reading `proc_pid_rusage`'s
instructions and cycles (best of 3 runs of about 40 ms; other agents were building, so cycles, not times, decided),
which checks before measuring that every parser gives every head its exact length and picohttpparser's field count, and
an old-versus-new differential (the previous `HTTP1` sources as a second module: events and errors equal on 1.6 million
inputs, corpus heads and their mutations, whole and fed 1, 7, and 64 bytes at a time, under four option sets).

Per head, cycles (instructions). `req`/`resp`: http-corpus; `treq`/`tresp`: top-1k; `tiny`: 38-byte requests;
`f1`/`f128`: 20 fields of 1 or 128 bytes. Each head is parsed from a span of everything after its start (a
connection's buffer). Up to step 4 HTTPBytes looked every field's name up; from step 5 it doesn't (as the C parsers
don't), and "known names" says what looking them up costs.

| Step | req | resp | treq | tresp | tiny | f1 | f128 |
|---|---|---|---|---|---|---|---|
| Start (`http1-2` code, names looked up) | 491 (2,407) | 807 | 1,116 | 1,755 | 107 (524) | 774 (3,926) | 1,714 |
| 1. The walk: a line's end first, from its start, in the block's stop mask; the name from one 16-byte nibble mask at the line start; value from the colon (`vs = colon + 1 + (byte == SP)`, trims with one `<= 0x20` compare); `GET `/`PUT `/`POST`/`HEAD` and `HTTP/1.x` CR LF as word compares; anything else to exact, stateless paths | 367 | 643 | 948 | 1,565 | 68 | 563 | 1,355 |
| 2. The exact paths take and return values; the walk, `fieldLine`, and the request and status lines `@inline(always)` (left out of line, each kept the parser in memory) | 333 | 590 | 907 | 1,504 | 61 | 495 | 1,221 |
| 3. Known names looked up only when asked (below) | 335 (1,584) | 529 | 834 | 1,263 | 62 | 520 | 1,363 |
| 4. The target's scan out of line: the inlined parse loop had grown past the SIL inliner's caller limit, and `RawSpan.byteCount` stayed a call (three per field) | 306 (1,308) | | | | 55 | 429 (2,342) | |
| 5. Line stops are controls or DEL (2 compares and an OR; `fieldValueStop` takes 5 to leave tabs out), a tab checked where the walk stops; a line running past its block in a loop of its own | 279 (1,143) | 447 | 703 | 1,045 | 55 | 406 | 913 |
| 6. The target's scan also builds its block's stop mask, which starts the walk; a partial block copied inline (no `memcpy`) | 274 (1,200) | 448 | 685 | 1,049 | 50 | 366 | 912 |
| 7. Masks gathered from four plain loads by weighted pairwise adds, the lanes' high bits not spread again (comparison lanes are full), instead of `ld4` and cursed-http's shift-right-insert packing | **258** (1,263) | **426** | **665** | **1,028** | **52** | **365** | **788** |
| cursed-http | 275 (1,057) | 366 | 724 | 912 | 47 | 353 | 1,028 |
| picohttpparser | 711 (4,538) | 1,055 | 1,579 | 2,447 | 62 | 651 | 2,590 |
| llhttp | 698 (3,814) | 1,058 | 1,566 | 2,128 | 158 | 1,119 | 1,525 |

Final, per head (ns, cycles); "alone" gives each tiny head only its 38 bytes, as a server that has read one request:

| Corpus | HTTPBytes | known names | cursed-http | picohttpparser | llhttp |
|---|---|---|---|---|---|
| 401 requests (580 B) | 85 ns, 258 | 96, 302 | 88, 275 | 230, 711 | 230, 698 |
| 383 responses (953 B) | 139, 426 | 170, 519 | 120, 366 | 348, 1,055 | 348, 1,058 |
| top-1k: 3,533 requests (1,162 B) | 219, 665 | 272, 827 | 239, 724 | 520, 1,579 | 500, 1,566 |
| top-1k: 2,054 responses (2,004 B) | 338, 1,028 | 444, 1,371 | 298, 912 | 774, 2,447 | 696, 2,128 |
| tiny requests (38 B) | 17.0, 52 | 19.1, 60 | 14.9, 47 | 20.3, 62 | 52, 158 |
| … alone | 23.9, 73 | 28.7, 87 | 15.5, 47 | 19.8, 63 | 54, 172 |
| tiny responses (38 B) | 16.7, 51 | 20.5, 62 | 20.9, 63 | 19.9, 62 | 47, 144 |
| 20 fields of 1 B | 120, 365 | 144, 437 | 116, 353 | 214, 651 | 369, 1,119 |
| … of 16 B | 155, 469 | 164, 519 | 155, 489 | 277, 840 | 373, 1,131 |
| … of 32 B | 199, 630 | 196, 621 | 199, 631 | 358, 1,094 | 379, 1,195 |
| … of 128 B | 256, 788 | 268, 830 | 333, 1,028 | 853, 2,590 | 487, 1,525 |

The benchmark package (`http1-opt`, p50 µs and instructions per iteration; rows for 8, 15, 16, 31, 32, 64 B fields too):

| Row | HTTPBytes | known names | cursed-http | picohttpparser | llhttp |
|---|---|---|---|---|---|
| 401 requests | 36 µs, 489 K | 41, 649 K | 39, 435 K | 95, 1,831 K | 93, 1,543 K |
| 383 responses | 55, 873 K | 66, 1,270 K | 48, 744 K | 134, 2,658 K | 137, 2,302 K |
| top-1k, 3,533 requests | 787, 8.2 M | 965, 11 M | 850, 7.5 M | 1,862, 32 M | 1,815, 26 M |
| top-1k, 2,054 responses | 686, 7.0 M | 931, 9.6 M | 609, 6.0 M | 1,663, 27 M | 1,444, 17 M |
| 1,000 tiny requests | 17, 347 K | 22, 404 K | 18, 325 K | 22, 487 K | 54, 908 K |
| … alone | 27, 432 K | 32, 489 K | 20, 349 K | 25, 516 K | 60, 1,063 K |
| 1,000 × 20 fields of 1 B | 127, 2.16 M | 148 | 119, 1.74 M | 216, 3.94 M | 370, 6.36 M |
| … of 16 B | 165, 2.42 M | 174 | 165, 1.95 M | 280, 5.54 M | 373, 6.68 M |
| … of 128 B | 265, 3.68 M | 294 | 343, 3.18 M | 856, 18 M | 504, 8.92 M |

HTTPBytes is 2.1–2.8x as fast as picohttpparser and llhttp on every real corpus (cycles per head above; 2.1–2.6x in
the benchmarks' times), ahead of cursed-http on requests (6% on
http-corpus, 8% on top-1k) and long fields (23% at 128 B), level with it at 16–32 B, and behind it on responses (14–17%),
on 1-byte fields (3%) and on tiny heads (10%; 55% given only the head's bytes, where cursed-http's contract lets it read
64 bytes past them and HTTPBytes copies the partial block). The response gap is mispredicts: CPU Counters put 42% of
HTTPBytes' cycles on top-1k responses in discarded work against cursed-http's 33% (on requests, 9% against 6%); 57% of
those heads' bytes are in lines of 256 bytes or more, and fbresp.h classifies 4 blocks ahead in a table so a line
crossing blocks takes no branch (two batched versions here, below, cost more than they saved).

What was kept and why:

- **Known names are looked up when asked** (`HTTPFieldView.knownName`, an API change): HTTP/1 fields carry their name's
  bytes and an index of 0xFE, "not looked up"; HPACK's and QPACK's keep theirs from their tables. Looking every name up
  while parsing cost 300–400 instructions a request head, a fifth of the parse, for callers that don't ask. Reading
  `knownName` for every field now costs 44 cycles a head (http-corpus requests; 162 on top-1k requests).
- **The lookup's words without branches**: the length class (`Host`, `Accept`, `Connection` alternate between 4–7 and
  8+) picked the loads with a branch, a mispredict whenever consecutive names changed class (in step 1's loop,
  looking names up cost 38 cycles a head: 367 against 329 without). Now four 4-byte loads at selected offsets, paired
  by a select. The lookup isn't inlined into the parser: from another module its `static let` tables are reached through addressor calls (4
  per lookup).
- **Request methods as words** (`GET `, `PUT `, `POST`/`HEAD` and a space), the version and CR LF as one 8-byte and one
  2-byte compare.
- **`ByteBlock` stays in byte order** (Bytes): `bytes_movemask64` now takes full lanes (the `sshr` spreading each lane's
  high bit is done in Swift, where LLVM drops it for comparison results: 8 vector instructions and a move, instead of
  12). cursed-http's `ld4` and shift-right-insert packing (5 instructions) was 5% fewer instructions and 5–16% more
  cycles here (tiny heads 4% fewer): the mask is on the walk's critical path, and `ld4` loads 64 bytes in 2 cycles
  against 1.33 for four plain loads (`Tools/cpu-probe insn ld4`, new rows) with more latency. A partial last block is
  copied inline in 16-, 8-, or 4-byte words (`memcpy` and a byte loop before); HTTP/1 also tests the block ending at the
  bytes' end and shifts its mask, copying nothing when there are 64 bytes.
- **Responses' `HTTP/1.2`–`HTTP/1.9` are HTTP/1.1** (RFC 9110 §2.5: processed as the highest minor version
  implemented), requests' too; `HTTP/1.32` is an invalid version (400), not an unsupported one.
- **Request-target validation is an option, off by default** (`HTTP1ParserOptions.validatesTargets`, calling the core's
  `HTTPRequestTarget.validate` out of line). On the heads it accepts it costs, per head: http-corpus requests 236 → 272
  cycles (+15%), top-1k requests 657 → 1,113 (+69%: long targets, many `%XX`), tiny 49 → 70 (+43%), 20 × 1-byte
  fields +2%, 20 × 128-byte +5%. And it rejects real traffic: 52 of http-corpus's 401 requests (Facebook's
  `?filter[0]=…`: brackets in a query) and 8 of top-1k's 3,533 (`|`, `^`, `{`, a bare `%`); enabled in the
  conformance harness, it also rejected targets those suites accept (`*` for `M-SEARCH` and `NOTIFY`, `#` fragments,
  quotes, `/_goRPC_` for CONNECT, WHATWG query characters), so the harness leaves it off and those known issues stay.

Tried and not kept (cycles per head):

| Change | Effect |
|---|---|
| Stop masks for 5 blocks at a time, a 64-bit window from the line start across two (fbresp.h's idea) | req 279 → 312, tiny 55 → 86, f1 406 → 484, f128 913 → 1,382: classifying blocks past a short head's end, and lines longer than the window tested again |
| A ring of 8 blocks' masks, 4 tested ahead | req 279 → 350, tiny 55 → 92, f128 913 → 1,414 |
| The first 32 bytes of a name without a branch on which half ends it (2 of 5 response names have 16+ bytes) | resp 426 → 427, f1 365 → 388, f128 788 → 913 |
| The stop-mask builder inlined into the walk | req 333 → 347: the loop's size again |
| The lookup inlined, from the parser's own loads | instructions −50 a head, cycles unchanged (the addressor calls) |

Not done: cursed-http's whole-head fast path (the head's end found from an LF mask first, then fields without
per-field checks): HTTPBytes' per-field checks are branches that predict, and finding the end first is a pass over
the head the walk then repeats. Its skip windows for long values (a cheap "any control in 256 bytes?" before exact
masks) are a candidate for the response gap.

The inliner's limit is worth knowing beyond this parser: with every per-field function `@inline(always)`, the parse
loop's SIL grew past the performance inliner's caller limit, after which it stopped inlining ordinary functions into
it, `RawSpan.byteCount` among them (a two-instruction call, three per field, each clobbering the vector registers the
name scan kept its tables in). Moving the once-per-head target scan out of line brought the loop back under it: −5%
cycles on requests, −16% on 1-byte fields (step 4).

## Conformance: llhttp's test suite

llhttp's markdown cases (`Tools/test-data fetch llhttp-tests llhttp-cases`: 258 cases, 211 in its strict modes) run
through HTTPBytes' parsers and framing (`LLHTTPDifferentialTests`). Agreement on all but 13, each a deliberate
difference listed in the test with its reason: extension methods are tokens (llhttp knows a fixed list), RTSP, ICE, and
HTTP/0.9 aren't HTTP/1.1, and a request naming a transfer coding besides `chunked` gets 501. The comparison found four
real gaps, fixed: raw UTF-8 in a request target (now rejected, as RFC 3986 and llhttp's strict mode do), an empty
`Transfer-Encoding` (now a framing error), CR LF before a status line (now skipped, as for requests), and a parse error
in the case generator.

## 2026-11-23: HPACK (baseline `hpack-1`)

HPACK (RFC 7541) and HTTP/2 field sections (RFC 9113 §8.2–8.3) in `HTTP2`; the Huffman code (prototype winner: 14-bit
two-symbol table, input read past its end as EOS's ones) and prefix integers in the core, for QPACK too. Each row is one
connection: a fresh 4,096-byte table and every field set of the corpus in order (http-corpus' QIF requests and responses;
hpack-test-case story 30, 646 responses, decoding nghttp2's own blocks). Decode rows decode HTTPBytes' encoder's blocks
(story 30: nghttp2's); every setup checks every block's fields byte for byte. Wall times were taken with other agents
running: judge by instructions.

| Row | HTTPBytes | cursed-http | ls-hpack | NIOHPACK |
|---|---|---|---|---|
| decode 401 requests | 1,067 K, 132 µs | 1,556 K, 169 µs | 2,152 K, 233 µs (139 mallocs) | 5,812 K, 574 µs (1,102) |
| decode 383 responses | 1,830 K, 211 µs | 2,664 K, 304 µs | 3,985 K, 408 µs (1,565) | 9,363 K, 929 µs (1,970) |
| decode story 30 | 2,093 K, 207 µs | 3,142 K, 306 µs | 4,817 K, 425 µs (1,980) | 11,000 K, 962 µs (2,416) |
| decode and validate 401 requests | 1,241 K, 135 µs | | | |
| decode and validate 383 responses | 1,974 K, 215 µs | | | |
| encode 401 requests | 1,615 K, 94 µs → 51,813 B | 2,978 K, 259 µs → 51,813 B | 3,281 K, 247 µs → 61,097 B (937) | 19 M, 1,489 µs → 61,097 B |
| encode 383 responses | 2,480 K, 161 µs → 80,966 B | 4,006 K, 385 µs → 80,966 B | 4,805 K, 392 µs → 83,388 B (1,912) | 27 M, 2,050 µs → 83,354 B |
| encode story 30 | 2,955 K, 196 µs → 66,752 B | 4,846 K, 476 µs → 66,752 B | 6,107 K, 514 µs → 67,398 B (2,933) | 36 M, 2,918 µs → 67,398 B |

HTTPBytes allocates nothing per block (`Allocations:HPACK_*` gates at 0; coders made once, `reset()` per connection).
HTTPBytes' decoder hands out views (known names resolved, characters checked once per literal); cursed-http's also
checks characters; ls-hpack copies every field out; NIOHPACK builds strings. The encoders' indexing policies differ:
HTTPBytes and cursed-http follow nghttp2's (no `:path`, `content-length`, dates-like fields in the table; short cookies and
credentials never indexed), ls-hpack and NIOHPACK index everything, and their requests come out 18% larger.

What it took, measured on the decoder and encoder alone (instructions per 401 requests):

| Change | decode | encode |
|---|---|---|
| First version | 1,124 K | 1,980 K |
| Static table entries as addresses in coder-owned memory, dynamic entries always storing names (the generated tables' accessors and `HTTPFieldName.lowercaseBytes` were cross-module calls per field: `Tools/calls`) | 992 K | 1,615 K |
| Characters checked once per literal, the verdict kept in dynamic entries (decoding and validating the responses: 1,974 K, against 2,408 K before, when validation added 43% to decoding; now 8%) | 1,124 K | |
| NUL, LF, CR flagged by the Huffman table (bit 24 of an entry, ORed per lookup: cursed-http's idea) instead of scanning decoded values | 1,061 K | |

Profile of the decoder (requests): the Huffman loop 66% of samples, `decodeNext` 28%. Of the encoder: Huffman coding 39%,
the field (static and dynamic matching, hashing, comparison) the rest.

Design notes: dynamic tables keep entries contiguous in a byte store twice the table's size (an entry that would straddle
the end goes to 0; live bytes plus the gap always fit), entries numbered by insertion so nothing renumbers; the encoder
finds entries through two hash chains (name and value; name) linked by insertion number, so evictions cost nothing (a
chain ends at the first number older than the oldest entry). The decoder's `next(in:)` returns fields whose views borrow
the block and the decoder (`@_lifetime(copy block, &self)`), so a field can't outlive the next call (the compiler rejects
it). Blocks split across CONTINUATION frames are joined in an `HTTP2FieldBlockBuffer` (one copy, only for split blocks).

## 2026-11-23: QPACK (baseline `qpack-1`)

QPACK (RFC 9204) and HTTP/3 field sections (RFC 9114 §4.2–4.3) in `HTTP3`: `QPACKDecoder` (field sections, the encoder
stream applied as its bytes arrive, the decoder stream's acknowledgments, cancellations, and increments, blocked streams)
and `QPACKEncoder` (static only until the peer's settings give a table; then the dynamic table with acknowledgment and
blocked-stream accounting). Each row is one connection from a fresh table: every field set of the corpus in order, each
section after the encoder stream bytes it needs, each section that used the table acknowledged at once (the encoders
take the peer's Section Acknowledgment; the decoders write their decoder stream). Static rows are static-only encodings;
"4,096" rows a 4,096-byte table and 100 blocked streams allowed; the qifs row decodes nghttp3's encoding of
`fb-resp-hq` (4,096 bytes, never blocking). Decode rows decode HTTPBytes' encoder's output (all three decoders decode the
same bytes). Every setup checks every section: HTTPBytes' decoder must give every field byte for byte (of its own
encoder's output and of each C encoder's), and each C decoder every section's field count and the corpus' total bytes
(the differential test against ls-qpack and cursed-http). References: ls-qpack 2.7.1 (`Tools/test-data fetch ls-qpack`,
`lsqpack_unity.c`, its xxhash shared with ls-hpack's: the files are identical) and cursed-http's `qpack.h` (5e10ca8). Wall
times taken with other agents building: judge by instructions.

| Row | HTTPBytes | cursed-http | ls-qpack |
|---|---|---|---|
| decode 401 requests, static | 2,333 K, 265 µs | 3,402 K, 421 µs | 3,693 K, 402 µs |
| decode 383 responses, static | 3,246 K, 381 µs | 4,370 K, 542 µs | 4,719 K, 556 µs |
| decode 401 requests, 4,096 | 1,211 K, 123 µs | 1,624 K, 176 µs | 2,165 K, 231 µs (89 mallocs) |
| decode 383 responses, 4,096 | 1,498 K, 143 µs | 2,191 K, 238 µs | 2,777 K, 300 µs (325) |
| decode qifs fb-resp-hq (nghttp3), 4,096 | 2,460 K, 287 µs | 3,537 K, 437 µs | 4,596 K, 524 µs (1,167) |
| encode 401 requests, static | 2,839 K, 152 µs → 149,146 B | 3,285 K, 198 µs → 149,146 B | 5,485 K, 332 µs → 149,146 B (3) |
| encode 383 responses, static | 3,879 K, 209 µs → 207,109 B | 4,526 K, 305 µs → 207,109 B | 7,127 K, 448 µs → 207,109 B (3) |
| encode 401 requests, 4,096 | 2,056 K, 112 µs → 55,074 B | 2,939 K, 252 µs → 52,874 B | 9,273 K, 780 µs → 53,439 B (119) |
| encode 383 responses, 4,096 | 2,533 K, 147 µs → 62,241 B | 3,910 K, 366 µs → 77,790 B | 14,000 K, 1,227 µs → 53,087 B (318) |

HTTPBytes allocates nothing per section (`Allocations:QPACK_*` gates at 0 for decoding static, dynamic, and the qifs file,
and encoding static and dynamic; coders made once, `reset()` per connection). Encoded sizes include the encoder stream.

What moved the numbers (decode instructions, 401 requests static / 4,096 / qifs):

| Change | static | 4,096 | qifs |
|---|---|---|---|
| First version | 5,190 K | 1,770 K | 3,832 K |
| The literal step's name as `let`s set once per path: a `var name: UnsafeRawPointer` assigned in branches and borrowed by a span was heap-boxed, a `swift_allocObject` per literal field (AGENTS.md's trap; found by the malloc gates, then `Tools/calls --callee swift_allocObject`) | 2,505 K | 1,229 K | 2,540 K |
| The literal step `@inline(always)` (`@inline(__always)` left it a call from three sites) | 2,333 K | 1,194 K | 2,460 K |

Before the box was found, a head-to-head of the Huffman decoders on the corpus' 9,502 strings (a throwaway driver)
showed HTTPBytes' at 282 µs a pass against cursed-http's `hh_decode_f` at 454: the gap had to be elsewhere.

The encoder's automatic policy is HPACK's (nghttp2's lists) plus one rule: a field is inserted the second time it's seen
(a direct-mapped history of field hashes, ls-qpack's idea). In HPACK an insertion is free (the literal carries the value
once either way); in QPACK it's the value again on the encoder stream plus a reference, and one-off response values
evicted entries that would have been used: 383 responses 74,097 → 62,241 B (−16%), 401 requests 52,874 → 55,074 B (+4%:
repeated fields' first sighting is a literal). Inserting a first-seen field anyway while it fits without evicting was
worse on both (57,140 and 64,066 B). ls-qpack still compresses responses 15% better (Duplicate instructions and a
draining index, which this encoder doesn't do yet).

Design notes:

- **Shared with HPACK, moved to the core (`Sources/HTTPBytes/FieldTables/`):** the dynamic table (`DynamicFieldTable`,
  insertion-numbered: QPACK's absolute index is the insertion number; a Duplicate's name and value move together, since
  they may be an entry the insertion evicts), the static tables by address in coder-owned memory (`StaticFieldEntries`,
  with a next-entry-with-the-same-name chain: QPACK's table doesn't keep a name's entries together), the encoders' hash
  chains and output cursor (`DynamicFieldIndex`, `FieldEncoderOutput`), the indexing strategy, and the field-section
  validator (`HTTPFieldSectionValidator`, called `HTTP2FieldValidator` and `HTTP3FieldValidator`). Huffman string literals
  take any prefix (QPACK's 3- and 5-bit name lengths) through a second entry point; HPACK's keeps its constants. QPACK's
  integers go to 62 bits (`readPrefixInteger62Continuation`). HPACK after the move (`qpack-hpack-before` →
  `qpack-hpack-after`): within ±0.4% on every row but decode-and-validate of the requests, +2.0% (1,241 → 1,266 K), not
  yet explained.
- **Blocked streams are held by the caller, not copied.** `begin(_:stream:)` returns `false` for a section whose
  Required Insert Count is past the inserts received, recording the stream (at most SETTINGS_QPACK_BLOCKED_STREAMS, two
  words each, allocated with the decoder); `nextUnblockedStream()` names it after the encoder stream catches up. A blocked
  request stream can't be read past its HEADERS frame (RFC 9204 §2.2.1 says not to release its flow control), so those
  bytes are already in the stream's receive buffer: a pool would be a second copy.
- **The encoder stream** is applied as complete instructions; the caller keeps an incomplete one's bytes, bounded at
  about four times the table's capacity (an insertion whose string lengths can't fit is rejected from its length).
  **The decoder stream**: acknowledgments and cancellations queue in a buffer made with the decoder
  (`QPACKError.decoderStreamFull`, checked before anything changes, when it can't take one); Insert Count Increments
  are counted and written after them.
- **Strict decoding:** a Required Insert Count larger than the section needs is an error (RFC 9204's MAY), as is any
  reference at or past it, to an evicted entry, or below a negative Base.

Tests (`Tests/HTTP3Tests`): RFC 9204 Appendix B (every example, table state after each, the encoder stream split at
every byte), the qifs interop corpus (`encoded/qpack-05`, which `qpack-06` links to: 528 encodings by f5, ls-qpack,
nghttp3, proxygen, qthingey, and quinn at capacities 256, 512, 4,096, blocking or not; these drafts started the table
at its maximum capacity, so the harness sends that Set Dynamic Table Capacity first; 24 files in the fast set, all in
`.bulk`), the `errors` set (err9 and err10 are valid under RFC 9204's static table), round trips through both coders
(http-corpus and every QIF file, five table configurations, instructions delivered late so sections block, no
acknowledgments, every strategy, Huffman on and off), malformed sections and instructions, every byte of 20 sections
truncated, 40 sections mutated at every byte (bulk), and HTTP/3 field-section validation.

## 2026-11-23: review fixes, HTTP/1 heads in pieces and HTTP/2 hardening

Measured with the `http1opt` head harness (`proc_pid_rusage` cycles, best of 5, every head checked) and a small HPACK
harness over http-corpus (4,751 request fields, 5,599 response fields; best of 7 × 200), old and new builds interleaved
three times.

**Lines in pieces are scanned once.** A partial line is remembered (`HeadScanner.partialLine`, `checked`, `mark`) and the
next call resumes its scans. A test of the partial line per line cost 4–10% of cycles on f128 (heads of 128-byte
values); instead, remembering a field line sets the walk's block mask to one bit at the line's start, so the walk's own
test sends it to the exact path, which resumes. The status line's inlined part shrank to the common line (`HTTP/1.x`, a
code, a reason without tabs, CR LF, inside the limit); the rest went out of line (`exactStatusLine`): limit checks and
resumption written inline cost the response corpora 5% in cycles with fewer instructions. A 60 KB value fed a byte at a
time: 60,025 calls in 0.13 s before, 0.48 ms after.

| cycles/head (instructions) | before | after |
|---|---|---|
| req | 237 (1,112) | 240 (1,113) |
| resp | 426 (2,275) | 432 (2,101) |
| treq | 659 (2,323) | 666 (2,329) |
| tresp | 1,014 (3,391) | 1,037 (3,164) |
| tiny / tinyresp | 49 / 51 | 48 / 44 |
| f128 | 788 (3,741) | 785 (3,740) |
| reqx / respx | 237 / 424 | 238 / 435 |

The +1–2.6% rows have the same instruction counts or fewer; an unchanged f128 build moved 788 → 822 cycles with identical
instructions during this work (layout), so they're within what code placement alone does here.

**Limits.** Empty lines before the start line count against `maximumHeadByteCount` (offsets from the bytes' start), and
the exact paths don't look past the limit (`headPrefix`), so a head's error no longer depends on how it was split (400
whole, 431 in pieces, for a malformed byte past the limit).

**HPACK.** The decoder checks a call's block against the one in progress (address and length, kept per block) and stays
stopped after an error; `decode(_:into:)` checks characters and connection-specific fields; the encoder lowercases HTTP/1
names and drops connection-specific fields when encoding a store.

| instructions (cycles) | before | after |
|---|---|---|
| requests: `next(in:)` | 1,057,834 (396,974) | 1,102,468 (397,628) |
| requests: `decode(_:into:)` | 2,953,741 (710,331) | 3,023,678 (734,762–745,639) |
| requests: encode | 1,620,158 (271,177) | 1,701,198 (271,997) |
| responses: `next(in:)` | 1,823,342 (636,132) | 1,895,026 (648,049) |
| responses: `decode(_:into:)` | 4,067,851 (1,031,557) | 4,211,540 (1,076,216) |
| responses: encode | 2,436,230 (445,760) | 2,548,593 (446,153) |

About 9 instructions per field for the block check, 5 more for `decode(_:into:)`'s field check. The encoder's first
version cost 11–13% in cycles: lowercasing a known name on every field (`lowercaseBytes`) where only a literal written as
a string needs it (matching ignores a known name's bytes), and two inlined copies of the field encoder; both fixed.

## 2026-11-23: the whole suite (baseline `final-1`)

Every benchmark in one run after the review fixes (p50 µs and instructions per iteration). Full table:
`Tools/bench-table HTTPBytes/Benchmarks final-1`. In instructions, HTTP/1, HPACK, and QPACK rows moved −8% to +6% from
the baselines above: HPACK's misuse checks (about 9 instructions a field) +4–6%, HTTP/1 responses −8% (the status line's
common case inlined, the rest out of line), QPACK +1%. The rows new here:

| Row | HTTPBytes | Reference |
|---|---|---|
| Structured Fields: 1,000 dictionaries (7 members) | 196 µs, 3.66 M | swift-http-structured-headers 22,000 µs, 368 M |
| Structured Fields: 1,000 lists (5 members) | 137 µs, 2.20 M | 14,000 µs, 236 M |
| Structured Fields: 1,000 `Priority` fields | 23 µs, 435 K (`HTTPPriority`) | 3,011 µs, 51 M |
| Body: 1 MB text, gzip, whole | 526 µs, 4.74 M (`HTTPContentDecoder`) | system zlib 627 µs, 7.18 M |
| Body: the same, chunked in 4 KB, chunk slices straight into the content decoder | 530 µs, 4.89 M | |
| Body: 1 MB text, br, whole | 2,001 µs, 23 M | |

The chunked path adds 0.8% to decoding the body (the chunked decoder's slices are passed on uncopied; a codec's
unconsumed tail at a chunk's end goes to a carry buffer). The Structured Fields parser is the iterators' (values are
views; nothing is built), against a library that builds a Swift value tree.

**Allocations.** Every gate is 0: HTTP/1 heads, heads into a reused `HTTPFieldStore`, chunked bodies, HPACK and QPACK
both ways, Structured Fields. `Allocations:Body_chunked_gzip` first counted 6 mallocs per body: the benchmark made a new
`HTTPContentDecoder` per body, and the codec's state (DEFLATE window and tables) is made with it. The decoder now has
`reset(contentEncoding:)` and `reset(applied:then:)`, which keep each coding's codec (`Decompressor.reset(for:)` keeps a
format's state) and the buffers: a connection's decoder reset per body allocates nothing after the first body of each
coding (gate 0; `resetForEachBody` checks gzip, br, a stack, gzip again, and identity on one decoder, each after a body
cut short). A fresh decoder per body costs 5 allocations against 1 MB of output; the timed rows still make one each.

## 2026-11-23: QPACK encoder: draining, Duplicate, names alone (baselines `r2-qpack-before`, `r2-qpack-after`)

ls-qpack compressed http-corpus' responses 15% better (53,087 B against 62,241 with a 4,096-byte table). The encoder
now does what ls-qpack does (`lsqpack.c`: `qenc_entry_is_draining`, `qenc_duplicable_entry`, `EEA_INS_LIT_NAME`):

- **A draining index** (RFC 9204 §2.1.1.1). Each entry's start among all insertions' bytes is kept per ring slot
  (encoder memory, made with it); an entry drains once three quarters of the capacity has been inserted from its start
  on, so a quarter or less of insertions will evict it. A boundary number moves forward as entries are inserted (each
  entry passed once). Draining entries aren't name references.
- **Duplicate** (§4.3.4). A field whose newest copy is draining is copied to the front when room can be made without
  evicting an entry still referred to: a section that may block refers to the copy (the old one can go); one that can't
  refers to the old entry, acknowledged (referred to first, so making room can't evict it), and later sections use the
  copy. When no copy can be made the old entry is still referred to if it may be.
- **Names alone.** A name the static table lacks, seen recently in a literal with another value, is inserted with an
  empty value and referred to (post-base if the section may block). The responses' lines with literal names went from
  157 (9,960 B) to 14 (485 B).
- **A shorter memory.** The history of fields seen (insert on the second sighting) has one slot per 64 bytes of
  capacity instead of one per 8, sized by the peer's capacity rather than the encoder's.

Step by step (383 responses, 4,096 bytes, acknowledged at once): 62,241 B; draining and Duplicate 58,031; the shorter
memory 55,386; names alone, and no name references to draining entries, 53,137 (ls-qpack 53,087). Where the bytes went
(lines: HTTPBytes before, after, ls-qpack): dynamic indexes 2,817, 2,832, 2,784; literals with a literal name 157, 14,
13; literals with a dynamic name 456, 630, 670; encoder stream 16,071 B, 6,264 B, 2,831 B (154 Duplicates against
ls-qpack's 202).

Method. A scratch driver (not checked in) runs each corpus as a connection under each setting: after section i the
peer's decoder has taken everything through section i − k in order, and its decoder stream (Section Acknowledgments,
Insert Count Increments) reaches the encoder: HTTPBytes' decoder for HTTPBytes' encoder, ls-qpack's for ls-qpack's (its
default options, Duplicate on). Bytes are sections plus encoder stream. The same model is in the benchmarks as
`QPACKFlight` (the decoder stream recorded once in setup and replayed per iteration, so iterations time the encoder
alone); its setups check HTTPBytes' output decodes exactly by HTTPBytes' decoder and by ls-qpack's (an FNV digest of
every field, `lsqpack_decode_digest`), in order and with each section decoded after the encoder stream of the k sections
after it, and ls-qpack's by HTTPBytes'. Instructions and cycles below are the driver's (`proc_pid_rusage` around 100
passes, the least cycles of 3 runs alternating old and new builds; other agents were building).

| Corpus, capacity, sections in flight, blocked | before | after | ls-qpack | after / ls-qpack | instructions | cycles |
|---|---|---|---|---|---|---|
| 383 responses, 4,096, at once, 100 | 62,241 | **53,137** | 53,087 | 1.001 | −4.5% | −5.6% |
| 383 responses, 4,096, at once, 0 | 78,764 | **60,688** | 59,850 | 1.014 | −8.7% | −8.6% |
| 383 responses, 4,096, 4, 0 | 78,394 | 81,148 | 86,262 | 0.941 | +1.3% | +1.6% |
| 383 responses, 4,096, 4, 100 | 59,677 | **53,396** | 59,918 | 0.891 | −2.3% | −0.5% |
| 383 responses, 4,096, 16, 0 | 82,276 | 84,389 | 129,724 | 0.651 | +0.7% | +1.5% |
| 383 responses, 4,096, 16, 100 | 62,356 | **53,631** | 66,216 | 0.810 | −3.5% | −0.9% |
| 383 responses, 16,384, at once, 100 | 46,082 | 46,053 | 50,623 | 0.910 | +0.2% | −0.2% |
| 383 responses, 16,384, 4, 0 | 57,124 | 56,740 | 57,945 | 0.979 | +0.0% | −0.3% |
| 383 responses, 16,384, 16, 0 | 68,089 | 67,726 | 68,873 | 0.983 | +0.1% | −0.1% |
| 401 requests, 4,096, at once, 100 | 55,074 | **53,392** | 53,439 | 0.999 | −0.3% | −0.7% |
| 401 requests, 4,096, at once, 0 | 58,869 | **56,690** | 55,698 | 1.018 | −0.6% | −0.9% |
| 401 requests, 4,096, 4, 0 | 64,401 | **61,009** | 59,803 | 1.020 | −0.9% | −0.4% |
| 401 requests, 4,096, 4, 100 | 59,710 | **53,411** | 53,438 | 0.999 | −2.7% | −2.5% |
| 401 requests, 4,096, 16, 0 | 70,882 | 73,896 | 73,535 | 1.005 | +3.1% | +4.4% |
| 401 requests, 4,096, 16, 100 | 60,997 | **54,359** | 54,037 | 1.006 | −3.2% | −1.7% |
| 401 requests, 16,384, at once, 100 | 53,210 | 53,210 | 52,137 | 1.021 | +0.4% | −0.1% |
| 401 requests, 16,384, 16, 0 | 68,092 | 68,092 | 66,659 | 1.021 | +0.4% | +0.2% |

Bytes went up only with no blocking and acknowledgments 4–16 sections late (+2.6% to +4.3%): the shorter memory inserts
fewer fields there, and still beats or matches ls-qpack. With the table never full (requests, 16,384) nothing drains;
ls-qpack is 2% smaller there by inserting `:path` and the other fields HPACK's policy avoids (inserting them too: 47,452
B there, but +1% to +22% on the 4,096-byte request rows; not kept).

The benchmark rows (`Tools/bench-table HTTPBytes/Benchmarks r2-qpack-before r2-qpack-after`; instructions per corpus,
wall times under load, where ls-qpack's unchanged rows moved −3% to +3%):

| Row | before | after | ls-qpack |
|---|---|---|---|
| encode 383 responses, 4,096 table | 2,593 K, 149 µs | 2,478 K, 138 µs | 14,000 K, 1,192 µs |
| … 4 in flight, 0 blocked | 2,800 K, 156 µs | 2,836 K, 165 µs | 15,000 K, 1,359 µs |
| … 16 in flight, 0 blocked | 2,882 K, 151 µs | 2,902 K, 155 µs | 26,000 K, 2,343 µs |
| … 16 in flight, 100 blocked | 2,595 K, 143 µs | 2,503 K, 137 µs | 14,000 K, 1,177 µs |
| … 16,384 table, at once | 2,267 K, 125 µs | 2,271 K, 125 µs | 5,394 K, 409 µs |
| encode 401 requests, 4,096 table | 2,089 K, 112 µs | 2,083 K, 111 µs | 9,273 K, 780 µs |
| … 16 in flight, 0 blocked | 2,298 K, 120 µs | 2,374 K, 126 µs | 11,000 K, 924 µs |
| … 16 in flight, 100 blocked | 2,169 K, 114 µs | 2,095 K, 112 µs | 9,322 K, 794 µs |

Every `Allocations:QPACK_encode_*` gate is 0, two new ones included (16 sections in flight, blocking and not). The
encoder's per-field cost is a compare against the draining boundary; an insertion adds a store and the boundary's
advance. `insert` has two call sites now and stays a call, as it was with one (`Tools/calls`).

Tried and not kept (383 responses, 4,096 bytes, at once / 16 in flight with 100 blocked, B):

| Variant | at once | 16 in flight |
|---|---|---|
| Kept: zone ¼, Duplicate on use, names alone | 53,137 | 53,631 |
| A literal for a draining entry no copy can be made of (the strict reading of "not referenced") | 53,137 | 69,736 |
| Second chance: Duplicate, at each section's end, the entries that became draining and were referred to while in the table (ls-qpack's `qenc_dup_draining` keeps recently seen ones) | 54,994 | 69,332 |
| Draining zone 3⁄16 / 5⁄16 of the capacity | 52,350 / 53,412 | 53,419 / 54,391 |
| History with one slot per 32 bytes / per 8 (as before) | 55,110 / 56,300 | 55,783 / 57,659 |
| The draining index without Duplicate | 64,443 | 81,179 |

Second chance cost the 4,096-byte rows 0.5–29% (copies of fields used once crowded out fields used again). Zone 3⁄16
won the immediate row by 1.5% and lost 7.6% with no blocking (65,333 against 60,688). One slot per 8 bytes was better
with 4 sections in flight and no blocking (73,451) and worse everywhere else.

Tests (`QPACKDrainingTests`): the exact bytes of a Duplicate referred to post-base (section may block) and of one whose
old entry is referred to (it can't); draining entries aren't name references; a name seen twice is inserted alone, then
referred to; a link harness with encoder stream and sections each delivered late (0–16 sections), Stream Cancellations
(before a section is read and while it's blocked), Insert Count Increments, and the decoder stream fed back whole or a
byte at a time, checking every section decodes exactly and the decoder never holds more than the blocked-streams
setting (8 settings on both corpora; the bulk suite 5 capacities × 3 blocked settings × 7 lag pairs × cancellations on
5 corpora, 4 s in release); and 7,249 bytes of decoder stream for 767 outstanding sections fed a byte at a time
against the same stream whole (linear: under 500 ms). The harness fails on purpose-broken encoders: ignoring
unacknowledged sections' references when evicting (`invalidIndex`), and one blocked stream too many
(`tooManyBlockedStreams`).

## 2026-11-23: round 2, HTTP/1's remaining gaps (measured, not kept)

The cycle harness of round 1 (`proc_pid_rusage` around each parser, the previous `HTTP1` as a second module in the same
binary), best of 3, cycles per head. Before: req 240, resp 433, treq 662, tresp 1,038, tiny 48, tiny alone 59,
f1 365, f16 481, f128 785; cursed-http resp 367, tresp 897, tiny alone 47.

**Skip windows for long lines** (cursed-http's `fb_ctany_simd`: "maybe a control in 256, then 512 bytes?", an add and a
signed min per 16 bytes). The long lines are there: 44% of http-corpus responses' bytes are in 231 lines of 512–1,023
bytes, 38% of top-1k responses' in 531 lines of 1 KB or more, none with bytes ≥ 0x80. No setting gained:

| Variant | resp | tresp | treq | f128 |
|---|---|---|---|---|
| Windows inside `farStop` after 3 exact blocks | 449 | 1,109 | 690 | 908 |
| Windows in an out-of-line function `farStop` calls | 443 | 1,070 | 674 | 947 |
| `farStop`'s loop kept in shape (its bound capped at 3 blocks), windows after it | 444 | 1,057 | 664 | 792 |
| … windows after 1 or 0 exact blocks | 445 | 1,059–1,078 | 669–688 | |

Instructions rose 5–8%: our exact masks are cheap (29 instructions per 64 bytes, against cursed-http's exact path), and
lines of 256–1,023 bytes waste a window. Two codegen lessons on the way: adding a call to `farStop` left
`RawSpan.byteCount` an out-of-line call in it, and a loop with a second exit for "3 blocks done" became nested duplicated
loops (85 instructions with calls against 29). cursed-http's response parser itself doesn't use windows (an adversarial
review of this round's plan pointed out): it classifies 4 blocks ahead into a per-head array, which round 1 measured in
our design (a ring of 8 blocks) at +25% on requests and +67% on tiny heads; the response gap stays open.

**Tiny heads given only their bytes:** the gap is now 8–11 cycles (tiny alone 56–59 against 48 with the next head's bytes
readable), not round 1's 21. Building the last partial block from overlapping 16-byte loads clamped to the bytes' end, with
the mask put back in place, instead of copying it to the stack: tiny alone 58 against 56, and f128 895 against 787 (the
inlined block mask grew the parse loop again). The copy isn't the cost; a padded-input API (the caller promising
readable bytes past the message) could recover at most those 8 cycles, on heads under 64 bytes only. Not built.

## 2026-11-23: round 2, bodies as pipeline stages

`HTTP1Dechunker` and `HTTP1Chunker` (HTTP1) are chunked transfer coding as Bytes `ByteTransform` stages;
`HTTPContentDecoder` and `HTTPContentEncoder` (HTTPPayload) conform as they are (the decoder `Resettable`, keeping its
codecs); `HTTPBodyDecoder` (HTTPPayload) decodes a whole HTTP/1 body: its framing (`Content-Length`, chunked, until close)
and content codings in one stage.

`HTTPBodyDecoder` exists because of the adversarial review of the first version: composing the stages with Bytes'
`then(_:)` finishes the pipeline when its last stage finishes, so `dechunker.then(gzipDecoder)` ended a body at the gzip
stream's end. A body missing its last chunk read as finished, and bytes inside the chunked body after the stream (an
attacker's request) were left to be read as the next message: request smuggling. The body decoder finishes only at the
framing's end, requires the coded stream to end exactly there (`malformed` for bytes after it or a stream cut short), and
hands chunk slices straight to the content decoder (no buffer). The review's other findings, all fixed: trailers left for
the next reader by default (now skipped by default, `.leave` read through `nextTrailer`); a stacked coding's outer stream
cut short passing `.finish`; options mutable after `init` out of step with an internal flag; a decoder's raised limits
letting a peer trip `Pipeline`'s unit precondition (limits now clamped to the stage's unit); the chunker losing a byte at
digit boundaries (20 bytes of room: 14 of 15; now exact, tested for every room 5–300). Writing the tests found one more:
at the framing's end the content decoder can still hold output (all input taken, output full last time): drained before
the end is checked.

1 MB of text, gzip, chunked in 4 KB (p50): the hand-written loop (chunk slices to the content decoder) 4,887 K instructions,
536 µs; `HTTPBodyDecoder` 4,891 K, 535 µs; the first version's pipeline (dechunker, a 16 KiB buffer, decoder) 4,813 K,
527 µs. `Allocations:Body_decoder_chunked_gzip` (one decoder reset per body): 0.

## 2026-11-23: round 2, dates and field values (baselines `r2-fields-1`, `r2-fields-3`)

`HTTPDate` (RFC 9110 §5.6.7): IMF-fixdate read as four 8-byte words (fixed bytes by mask, 14 digits by one SWAR test,
the month by a perfect hash of its letters: `(letters × 26596) >> 28`, the day name checked against the date's),
Hinnant's day arithmetic both ways; RFC 850 (two-digit years at most 50 years past a reference date, the 50th year
decided by date and time) and asctime byte by byte; writing IMF-fixdate as three words and five bytes; `HTTPDateCache`
(29 bytes reformatted when the second changes). Tests: RFC and Rust httpdate vectors, 39 refusals, Foundation's
`Date.HTTPFormatStyle` agreeing on every day 1970–2200 both ways, every day from year 0 to 9999 round-tripping through
all three formats (bulk, 0.3 s in release). Deliberate differences: case-sensitive (Foundation and Python aren't), a
mismatched weekday refused, second 60 accepted as the next minute's first (Go refuses it).

Field values (HTTPBytes core, all views or plain values, no allocations): the shared grammar (`HTTPListElements`,
`HTTPParameters`, `HTTPQuotedString` with escapes removed only when written or compared, `HTTPWeight`), `HTTPMediaType`,
`HTTPAcceptList` (weights for tokens, media types by specificity, languages by RFC 4647 basic filtering),
`HTTPContentCoding.negotiated` (HTTPPayload), `HTTPRangeSet` (resolved into the caller's storage, sorted and merged, with
a count limit; invalid sets ignored, all-unsatisfiable 416), `HTTPContentRange`, `HTTPEntityTag`/`HTTPEntityTagList`,
`HTTPIfRange`, `HTTPPreconditions` (RFC 9110 §13.2.2's order), `HTTPCacheControl`, `Age`, `Expires`, `HTTPRetryAfter`,
`HTTPTokenList` (Vary, Connection, …), `HTTPUpgradeList`, `HTTPHost`, `HTTPForwardedElements`, `HTTPCredentials` and
`HTTPChallenges` (the comma ambiguity of challenge lists resolved by what follows each element), `HTTPContentDisposition`
with RFC 8187 `filename*` (UTF-8 and ISO-8859-1), `HTTPPercentEncoding`, `HTTPTargetComponents` (path segments, query
items), `HTTPCookies`, `HTTPSetCookie` (written, validated). Tests transcribe Go's `range_test.go` and
`mediatype_test.go`, jshttp's negotiator and fresh, and http-tests' cache-tests (`cc-parse`), with the differences stated.

Every value of a field in http-corpus and top-1k (p50 per iteration over all of them; per value in brackets). Under load
(the zstd agent building): judge by instructions.

| Row (values) | First version | Vector scans | Per value |
|---|---|---|---|
| Date, Last-Modified (3,375): parse | 771 K, 44 µs | 771 K, 44 µs | 228 instructions, 13 ns |
| … Foundation `Date.HTTPFormatStyle` | 27 M, 1,544 µs, 3,807 mallocs | | 8,000, 457 ns |
| 1,000 dates written | 379 K, 23 µs (the harness's array) | 319 K, 20 µs | 319, 20 ns |
| … Foundation | 4.4 M, 272 µs, 1,000 mallocs | | 4,400, 272 ns |
| 1,000 `Date` fields from `HTTPDateCache` | 13 K, 1.5 µs | | 13, 1.5 ns |
| ETag (591) | 372 K | 89 K, 5 µs | 150, 8 ns |
| Host (3,935) | 2.1 M | 1.49 M, 105 µs | 378, 27 ns |
| Content-Type (2,332) | 2.1 M | 1.42 M | 608 |
| Cache-Control (1,942) | 2.6 M | 2.13 M | 1,100 |
| Accept (2,600), weight of text/html | 7.5 M | 5.68 M | 2,180 |
| Accept-Encoding (2,599), br/gzip/identity | 24 M, 16,000 mallocs | 3.51 M, 0 | 1,350 |
| Accept-Language (344), weight of en-US | 333 K | 313 K | 910 |
| Cookie (818), every cookie | 1.33 M | | 1,630 |
| Request targets (3,934), path and query items | 3.4 M | | 866 |

"Vector scans": tokens by `HTTPCharacters.nonToken`'s nibble lookups, quoted strings and entity tags by a search for
the next quote, backslash, or byte that can't be there, a host's registered name by one test of 16 bytes at a time
(`HTTPRequestTarget.nonURIByte` and the six delimiters), all through Bytes' `firstByteOffset(where:)` (short values in
one overlapping block). Accept-Encoding negotiation was generic over `some Sequence` without `@inlinable`: unspecialized,
it boxed its iterator (6 mallocs a value), and parsed the list once per offered coding; now inlinable and one pass.
Allocation gates at 0: `FieldValues_dates`, `_cache_control`, `_accept`, `_cookies_targets`.

An adversarial review (2.6 M fuzzed inputs through every parser, `HTTPDate` against Foundation on 200 K dates, IPv6
against `inet_pton` on 300 K: no traps, no allocations) confirmed six defects, all fixed with regression tests:

1. `HTTPRangeSet.resolve` refused sets whose union fit the storage: it merged a new range only with the one before it,
   and inserting in arrival order can need more slots on the way than in the end (`3-5, 25-41, 4-`). It now sweeps the
   set (the lowest uncovered range, grown while anything overlaps or touches it), so the storage holds only the answer;
   checked against an unbounded sort-and-merge on 20,000 random sets at every storage size 0–4. Sets of more than 256
   ranges are ignored (RFC 9110 §14.2).
2. `Retry-After` with a huge delay wrapped to the past: the sum saturates.
3. One malformed `Cache-Control` element threw the whole field away, `no-store` with it: parsing no longer throws;
   bad elements are skipped, an unclosed quote ends the field there.
4. `HTTPTargetComponents` and `HTTPRequestTarget.validate` disagreed on forms (`http:foo`, `example.com:443` without
   CONNECT): components now take the method and split as `validate` decides.
5. `Content-Disposition` took the first of two `filename`s (RFC 6266 §4.1: invalid; recipients taking the last see
   another name): repeated parameter names are refused.
6. `filename*` decoded to control bytes and invalid UTF-8 (`%00%2F..%2Fx%0D%0A`): decoded names, and plain ones, must be
   well-formed UTF-8 without C0, DEL, or C1 controls.

Lesser ones fixed: a malformed `If-Match` or token list answered by element order (now the whole list is read);
`HTTPPreconditions.evaluate`'s `exists` now defaults to whether the representation has a validator; leap seconds only
at 23:59:60 (and not on 9999-12-31); `components` near the `Int64` extremes clamped as writing is; `HTTPEntityTag.write`
checks its characters (a quote or CR LF would inject); `Set-Cookie`'s `Path` and `Domain` refuse bytes past ASCII;
`Negotiate , Basic realm="x"` parses; a media range's parameter count can't overflow its specificity. Not changed:
`HTTPHost` accepts what RFC 3986's reg-name does (`a,b`, `%00`: a `Host` caller checks its own policy), `Forwarded` pairs
may repeat, `weight(ofToken:)` doesn't map `x-gzip`, `max-age="\5"` isn't unescaped.

## 2026-11-23: round 2, Zstandard bodies (baseline `r2-payload-1`)

`HTTPContentEncoder(.zstd)` encodes with BytesCompression's new `ZstdEncoder` (Bytes/Benchmarks/RESULTS-zstd-encoder.md:
libzstd's levels 1–4, frames byte for byte as libzstd 1.5.7's, cycles −14% to +5% of libzstd's), at level 3 with a
512 KiB window (`ZstdEncoder.Parameters.httpWindowLog`: RFC 9659 caps the window at 8 MB; against level 3's own 2 MB
window it costs 0–4% in size, and the encoder's memory falls from 3.7 to 2.1 MB streaming). `reset()` starts another
body keeping the encoder's memory. 1 MB of text with a reused encoder (p50, under load):

| Coding | Instructions | Time | Mallocs |
|---|---|---|---|
| gzip, level 6 | 138 M | 11.0 ms | 0 |
| br, quality 5 | 183 M | 12.0 ms | 0 |
| zstd, level 3, 512 KiB window | 26 M | 1.7 ms | 0 |

`Allocations:Body_encode_zstd`: 0. Tests: zstd bodies decoded whole and fed 7 and 1,000 bytes at a time, and through the
coding-then-chunking pipeline and `HTTPBodyDecoder`.

## 2026-12-05: the M3 Ultra benchmark pass (baselines `m3u-1205-predeps` → `m3u-1205-before` → `m3u-1205-after`)

`HTTPBytes/Benchmarks`, instructions (other sessions kept the load at 3–27; times aren't compared).

- **The references' updates** (`predeps` → `before`: llhttp v9.4.4 → v9.5.0, ls-hpack to `604c00f`, swift-nio 2.105.3,
  swift-nio-http2 1.46.1): llhttp's rows took 4–7% more instructions (request heads +4–7%, response heads +5.6–5.9%,
  chunked bodies +5–6%); nothing else moved more than 3%. HTTPBytes' lead over llhttp grew by as much.
- **This pass's Bytes and BytesCompression** (`before` → `after`): no HTTPBytes row moved more than 2% (only
  NIOHPACK's decode, −3.9%, not ours). Bytes' bounds fixes and `@export(implementation)` left HTTPBytes' code as it was.

## 2026-12-06: the parsing plan (baselines `pr-1206-before` → `parsing-1206-after`, M3 Ultra, Swift 6.4.4)

The 2026-12-06 parsing work, item B4: QUIC varints from Bytes (`QUICVariableLengthInteger` deleted),
HTTP/2 and HTTP/3 framing through `ifComplete` then `readSectionIfComplete(byteCount:)` (240,000 differential cases
against the old parsers, no mismatch), `firstByteOffset(where:from:)` at 14 scan sites, the token and URI classes as
`ASCIISet`s (the six-way `matching` chains: `authorityForm`'s loops 17 → 11 instructions, `isRegisteredName` 25 →
11), chunk sizes through `read(_:asciiHexDigitsUpTo:)` and `write(_:asciiHexDigits:)`, `HTTPToken.decimal` through
`Int(asciiDigits:)`. Instructions, our rows that moved more than 1% (no allocation row moved):

| Rows | Change |
|---|---|
| HTTP/1 request heads (1,000 × 20 fields, every size) | −2.7% to −3.3%; with known names −2.1% to −2.5% |
| HTTP/1 request heads, top-1k (3,533 requests) | −2.3%; with known names 12.0 M → 11.0 M (−8.3%) |
| HTTP/1 response heads (383 and 2,054 responses) | −1.5% to −2.2% |
| Field values: Host | 1,246 K → 1,146 K (−8.0%) |
| Field values: Accept, Content-Type, Accept-Language, Cache-Control, Accept-Encoding | −2.0% to −3.7% |
| Field values: ETag | +1.1% |
| Chunked bodies (1 MB in 4 KB / 64 KB chunks) | +1.6% / −1.5% |

Kept by hand after measuring (`../LESSONS.md`, the phase B section): HPACK/QPACK prefix integers (Bytes' LEB128:
41.8 → 49.8 instructions at 2 bytes, 49–70 → 94.8 at 3–5), the scalar token test (`isTokenCharacter`'s two-word map,
11 instructions a byte in `tokenEndNearEnd` against `ASCIISet.contains`'s 12 after its fix, 19 before), the
two-member `matching` chains, and HeadScanner's `firstMatch` (not timed on an idle machine yet). Chunk sizes per size
line: 85–201 → 117 instructions at 1–6 digits, 327 → 205 at 15, 197 → 334 at 8 (the second read throws; chunks of
256 MiB and up).

## 2026-12-06: Bytes API additions (baselines `parsing-1206-after` → `api-additions-1206`, `api-firstmatch-{a,b}`, M3 Ultra, Swift 6.4.4)

- **Chunk sizes**: one `read(_:asciiHexDigitsUpTo: 15)` (Bytes reads up to 16 digits with two loads now); a 16th
  digit is left unread and fails the line at the extensions' `;` check. Chunked bodies −3.2% instructions (4 KB
  chunks), −1.5% (64 KB); Bytes' own row of 20,000 sizes, 1,787 K → 1,185 K (`../Bytes/Benchmarks/RESULTS.md`).
- **`HTTPCharacters.outside`** is Bytes' `ByteLanes.notMatching(_:)` now (the same code): token, URI, structured-field
  token, and registered-name scans.
- **`firstMatch`** removed: `targetEnd` calls Bytes' `firstByteOffset(where:from:)`. On the 12 request-head rows, the
  same instructions (the tiny-request row +0.3%): heads take `targetScan`, which shares its loaded block with the line
  scan and stays; `targetEnd` is the resumed path's. Times between the two runs differed by a uniform ~10% (the first
  ran beside test builds): drift, not a result.
- **Content-Length** (`HTTPToken.decimal`) gets `Int(asciiDigits:)`'s inline word path: Bytes' 1–5-digit row is two
  thirds of a loop's time. The head rows don't parse Content-Length; field-value rows unchanged.
- Every other row within ±1.5% in instructions (183 compared).

## 2026-12-16: Bytes API review parts A and B (baselines `partab-b-old` → `partab-new` → `byteat-unchecked`, M3 Ultra, Swift 6.4.4, machine in use)

Instructions; the field-value rows (`Writeups/Bytes-API-Review-2026-12-15.md`, "Measurements"):

| Row | after A | after B | `byte(at:)` unchecked | Change |
|---|---|---|---|---|
| Accept, weight of text/html | 5,394 K | 5,771 K | 4,755 K | −11.8% |
| Accept-Language, weight of en-US | 302 K | 329 K | 269 K | −10.9% |
| Host | 1,161 K | 1,023 K | 1,023 K | −11.9% |
| Content-Type | 1,370 K | 1,260 K | 1,260 K | −8.0% |
| ETag | 88 K | 83 K | 83 K | −5.7% |
| Cookie, every cookie | 1,156 K | 1,117 K | 1,103 K | −4.6% |
| Accept-Encoding, negotiated | 3,391 K | 3,299 K | 3,299 K | −2.7% |
| Cache-Control | 2,045 K | 2,002 K | 2,002 K | −2.1% |
| Date, Last-Modified | 781 K | 800 K | 800 K | +2.4% |

- B moved `FieldGrammar.byte` (an unchecked load) to Bytes' `byte(at:)` (precondition, then a checked load), which
  cost the weight parsers 7–9%: the checked load's own test didn't fold. `byte(at:)` now loads unchecked after its
  precondition; `Tools/codegen-gates HTTPBytes` passes.
- Date's +2.4% is B's native date code (Foundation-free `HTTPDate`); left.
- HPACK, QPACK, HTTP/1 heads, structured fields: unchanged.

## 2026-12-21: dates (M3 Ultra, Swift 6.4.4; instructions)

`imfFixdate` turned a date into seconds, then divided them by 86,400 to find the day whose name it checks. It now checks
the day it already had: Date, Last-Modified 800 → **750 K** (781 K before the native date code of 2026-12-16, whose
+2.4% this repays).

## 2026-12-27: WebSocket beside sockudo-ws and fastwebsockets (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 10 to 14)

The module `WebSocket` (RFC 6455, without I/O or compression) beside sockudo-ws 3.2.0 and fastwebsockets 0.10.0 (Rust, `target-cpu=native`), the same bytes in one process
each: whole messages one after another in a buffer, and messages queued one after another. ns and (instructions) a message, the least of 5 interleaved rounds of 7. The
machine was in use: instructions are exact, times good to some 10%.

| Work | Size | HTTPBytes | sockudo-ws | fastwebsockets |
|---|--:|--:|--:|--:|
| Client receives, binary | 16 B | **5.1** (35) | 14.3 (145) | 18.5 (276) |
| | 125 B | **5.1** (35) | 14.5 (145) | 22.5 (316) |
| | 1 KB | **5.3** (44) | 17.3 (155) | 50.3 (682) |
| | 16 KB | **5.2** (56) | 60.0 (173) | 469 (4,956) |
| | 1 MB | **22** (527) | 29 (600) | 63.0 K (500 K) |
| Client receives, ASCII text | 16 B | **5.8** (89) | 19.2 (256) | 19.9 (383) |
| | 125 B | **5.6** (83) | 18.4 (247) | 25.7 (414) |
| | 1 KB | **13.9** (248) | 27.8 (363) | 56.6 (886) |
| | 16 KB | **198** (2,900) | 277 (3,021) | 583 (7,800) |
| | 1 MB | **12.7 K** (173 K) | 17.5 K (181 K) | 76.9 K (680 K) |
| Client receives, Cyrillic text | 16 B | **9.7** (200) | 22.2 (332) | 25.8 (459) |
| | 1 KB | **87** (1,553) | 108 (1,523) | 144 (2,046) |
| | 1 MB | **83.5 K** (1,410 K) | 96.5 K (1,361 K) | 159 K (1,860 K) |
| Server receives, binary | 16 B | **5.9** (64) | 16.2 (226) | 19.2 (360) |
| | 125 B | **7.0** (82) | 20.1 (289) | 24.5 (449) |
| | 1 KB | **24.4** (254) | 40.1 (448) | 68.7 (906) |
| | 16 KB | **328** (2,553) | 337 (3,177) | 736 (7,580) |
| | 1 MB | 21.0 K (156 K) | 21.3 K (181 K) | 37.9 K (363 K) |
| Server receives, ASCII text | 16 B | **5.6** (78) | 22.4 (336) | 25.1 (467) |
| | 125 B | **6.5** (117) | 24.7 (390) | 33.5 (547) |
| | 1 KB | **24.4** (317) | 52.7 (655) | 74.6 (1,110) |
| | 16 KB | **330** (3,516) | 481 (6,024) | 870 (10,424) |
| | 1 MB | **20.9 K** (218 K) | 33.9 K (361 K) | 50.8 K (543 K) |
| Client sends | 16 B | 4.0 (85) | **3.3** (81) | 32.8 (661) |
| | 125 B | 5.8 (108) | **5.1** (125) | 36.8 (729) |
| | 1 KB | 24.1 (294) | **22.6** (244) | 59.2 (1,011) |
| | 16 KB | **304** (2,567) | 343 (2,412) | 431 (6,291) |
| | 1 MB | **24.9 K** (156 K) | 29.6 K (148 K) | 36.3 K (361 K) |
| Client sends, keys that cost nothing | 16 B | 3.3 (71) | | |
| | 125 B | 5.0 (94) | | |
| | 1 KB | 23.3 (281) | | |
| Client sends, keys by AES-CTR (now) | 16 B | 3.5 (73) | | |
| | 125 B | 5.4 (96) | | |
| | 1 KB | 24.6 (282) | | |
| Server sends | 16 B | **2.6** (53) | 4.4 (58) | 6.1 (118) |
| | 125 B | **4.3** (68) | 4.9 (78) | 6.0 (133) |
| | 1 KB | 22.8 (286) | 23.3 (251) | **17.8** (315) |
| | 16 KB | 204 (3,178) | 224 (3,140) | **198** (3,203) |
| | 1 MB | 14.9–18.3 K (197 K) | 14.8 K (197 K) | 17.2 K (197 K) |

- **A client's short frames were 0.7 ns behind** (1.5 at 1 KB), and at 16 and 125 B that was the keys: `arc4random_buf` costs 1.2 ns a key by 1,024 at once, and no less by more.
  sockudo-ws draws them from `fastrand` by default, a generator that isn't cryptographic and is seeded from the clock, where RFC 6455 §5.3 and §10.3 want keys nobody can
  predict. Now a batch is AES-128-CTR's keystream (BytesCrypto) under a key drawn from the system for that batch alone: two instructions a key instead of fourteen, and
  just as unpredictable. Measured by itself later that day against 4.1 ns (85) for the old keys in the same run, so not beside sockudo-ws. (In BytesCrypto's portable builds AES is
  bitsliced: not measured there.)
- **1 MB sent by a server** is one `memmove` everywhere, with the same instructions. Which row is faster is the allocation's doing: the same code on a second connection took
  14.9 K where the first took 18.3, and `memmove` alone in C ranged over 17 to 22 K by the buffer. `sendInPlace` doesn't copy at all.
- fastwebsockets writes each frame over the last in one small buffer, which stays in the L1 cache; the other two fill a queue of 256 KB. That's its lead at 1 and 16 KB sent.
- Cyrillic text takes 2 to 5% more instructions than sockudo-ws' simdutf8 from 1 KB on, in less time.
- Other work, 125 B of text: in fragments 17.4 (350) each, with a ping before each 17.5 (374), received 1,460 B at a time 9.4 (148), 50 B at a time 77 (1,418).
- No allocations once warm (`Allocations:WebSocket_…`).
- Autobahn's 517 cases, and seven more libraries in memory and over sockets: `../WebSocketComparison/RESULTS.md`. Its case 2.10 wants a pong for each of ten pings that come at
  once, which RFC 6455 §5.5.3 doesn't: the first and the last were answered. Now each is, up to 2 KB of pongs that wait, and past those the latest.

What the others don't do, from their sources: sockudo-ws has no limit for frames that carry nothing. fastwebsockets doesn't check that a length is written as short as it can be,
nor that a client's frames are masked and a server's aren't, and checks text only in a message's last frame unless a `FragmentCollector` is put around it; its reads go through
its own buffer, a copy that's in its rows.

What made sending faster (16 B from a client 278 instructions at first, 110 after one check of room for header and payload, now 85): one path without a call for what's shorter
than 126 bytes, its header one word; keys taken from the end of a batch by one counter; payloads up to 128 bytes in vectors from both ends, without a loop. Longer ones have the
same path with another header.

## 2026-12-27: tunnels reviewed, and WebTransport's session (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 6)

The module `WebTransport` is a client's session without I/O over an `HTTP3ClientConnection`'s extended CONNECT: draft-ietf-webtrans-http3-17, 15 and 16, and the older settings.
Per datagram or stream of 1,000 bytes, on a session with limits both ways, so that its capsules are made, too (instructions exact, times good to some 10%):

| Work | ns | Instructions |
|---|--:|--:|
| A datagram received: whose it is, its payload where it lies | 2.4 | 36 |
| A datagram sent: its header, and a copy as QUIC's queue makes one | 21 | 239 |
| A stream opened: its beginning, a write and an end counted | 8.0 | 185 |
| A stream accepted: its beginning read by HTTP/3, a read and an end counted, the limits raised | 45 | 886 |

No allocations once warm (`Allocations:WebTransport_…`), and none of a stream's bytes pass through the session.

What the review of the tunnels changed costs an exchange nearly nothing (instructions, the code before and after in one program): HTTP/2 4,757 → 4,763, a stream opened and sent
2,210 → 2,220, a DATA frame in 159 → 159, out 338 → 339; HTTP/3 5,585 → 5,588, with the table 5,564 → 5,568, a frame in 114, out 568. Two things cost over 1% of an HTTP/3
exchange until they were put right: `advancePeerStream` inlined into `nextEvent` once it had grown (now `@inline(never)`), and a payload of 33 bytes in one case of the internal
`Step`, which every step then carried (now a property).
