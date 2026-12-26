# HTTPBytes: HTTP framing in Swift at memory speed

HTTP/1.1, HTTP/2, and HTTP/3 framing, field compression, and content codings, written in Swift on the Bytes package,
with no allocations per message and vector code where bytes are scanned. On top of the framing are client connections for
HTTP/2 and HTTP/3 without I/O, and on those and the Bytes package's QUIC and TLS clients, `swurl`: curl in Swift. This is
the summary: what was built, the techniques that made it fast, how correctness was established, and the numbers.
`RESULTS.md` is the step-by-step record (every change and its measurement); swurl's is `../swurl/RESULTS.md`.

Two machines appear here, and their numbers are never comparable. The framing numbers are from an M1 Max (8 performance
and 2 efficiency cores), macOS 27.2, Swift 6.4 (Xcode 27.3), from the benchmark package (`HTTPBytes/Benchmarks`, baseline
`final-1`, p50 per iteration) unless a section says it used the cycle harness. The connection, QUIC, and swurl sections
name the machine at each table: an M3 Ultra (24 performance and 8 efficiency cores) or the M1 Max, on macOS 27.3.1 with
Swift 6.4.4.

## Results at a glance

Framing, on the M1 Max:

| Workload | HTTPBytes | Fastest other | Others |
|---|---|---|---|
| HTTP/1: 401 real request heads (232 KB) | **35 µs** | cursed-http 38 µs | picohttpparser 92, llhttp 89 |
| HTTP/1: top-1k, 3,533 request heads (4.1 MB) | **761 µs** (5.4 GB/s) | cursed-http 806 | picohttpparser 1,773, llhttp 1,744 |
| HTTP/1: 383 real response heads (365 KB) | 53 µs | **cursed-http 45** | picohttpparser 127, llhttp 131 |
| HTTP/1: 20 fields of 128 B, 1,000 heads | **254 µs** | cursed-http 322 | llhttp 485, picohttpparser 806 |
| HTTP/1 heads into owned fields (401) | **111 µs, 0 mallocs** | | swift-http-types `HTTPFields` 604 µs, 3,669 mallocs |
| 3,000 field lookups by name | **8.1 µs** | | `HTTPFields` 634 µs |
| HPACK decode, 401 requests | **132 µs** | cursed-http 162 | ls-hpack 228, NIOHPACK 552 |
| HPACK encode, 401 requests | **89 µs** | ls-hpack 239 | cursed-http 244, NIOHPACK 1,422 |
| QPACK decode, 401 requests, 4 KB table | **120 µs** | cursed-http 171 | ls-qpack 235 |
| QPACK encode, 401 requests, 4 KB table | **107 µs** | cursed-http 238 | ls-qpack 751 |
| Structured Fields, 1,000 dictionaries | **196 µs** | | swift-http-structured-headers 22,000 µs |
| 1 MB gzip body, chunked in 4 KB | **530 µs** (2.0 GB/s out) | | system zlib, whole: 627 µs |
| 1 MB body encoded, zstd level 3 (round 2) | **1.7 ms, 0 mallocs** | | gzip level 6: 11 ms |
| 3,375 `Date`/`Last-Modified` values parsed (round 2) | **44 µs** (13 ns each) | | Foundation `Date.HTTPFormatStyle` 1,544 µs |
| 1,000 IMF-fixdates written (round 2) | **20 µs** | | Foundation 272 µs |

- **HTTP/1:** 2.1–2.6x as fast as picohttpparser and llhttp on every real corpus. Ahead of cursed-http (a C parser built
  on the same idea, and the fastest found) on requests and on long fields. Behind it on responses: 13–16% more cycles, 16–18% more time.
- **HPACK:** fastest of the four both ways. Decoding takes 28–30% fewer instructions than cursed-http; encoding is
  2.5–2.7x as fast as cursed-http and 14–16x as fast as NIOHPACK.
- **QPACK:** fastest of the three on every row. Encoding with a table is 7–8x as fast as ls-qpack.
- **Structured Fields:** 100–130x as fast as the Swift package that builds a value tree. The iterators build nothing.
- **Allocations:** every per-message path allocates nothing after setup. Every `Allocations:` gate is 0: HTTP/1 heads,
  owned field stores, chunked bodies, content decoding with a reused decoder, HPACK and QPACK both ways, Structured
  Fields.

The instruction counts of head parsing have moved since these times were taken: up with changes in Bytes, back down with
its later block loads (12–18% on most head rows), then 1.5–3% lower from another round of parsing work. Just after the
block loads they were within 4% of the counts in the run behind these tables (501 K against 492 K for the 401 request
heads), so the times above stand as measured.
<!-- src: RESULTS.md, "2026-11-25: Bytes' block loads and cmeq matching" and "2026-12-06: the parsing plan"; saved baselines final-1 and bytesapi-after -->

The client, on an M1 Max, in one process against nginx on loopback, CPU then wall time in ms (details under "In a real
client: swurl"). Bold is the least CPU time.

| | swurl | libcurl (brew) | URLSession | AsyncHTTPClient |
|---|--:|--:|--:|--:|
| 1,000 × 13 bytes, HTTP/1.1 | **9.5, 49.6** | 22.0, 82.2 | 230, 264 | 63.8, 102 |
| the same, TLS | **9.9, 48.6** | 26.2, 85.4 | 244, 294 | 65.7, 107 |
| the same, HTTP/2 | **11.9, 52.0** | 34.5, 97.6 | 241, 282 | 85.8, 124 |
| the same, HTTP/3 | **26.3, 404** | 76.7, 634 | 445, 1,001 |  |
| 2,000 × 13 bytes, HTTP/2, 100 at a time | **24.6, 42.9** | 39.5, 39.8 | 343, 195 | 159, 68.3 |
| 100 MB down, TLS | **33.2, 66.3** | 46.4, 68.4 | 74.8, 67.8 | 63.5, 65.0 |
| 100 MB up, plain HTTP/1.1 | **16.9, 17.1** | 22.5, 23.2 | 18.5, 15.4 | **17.1, 17.2** |

swurl's CPU time is the least in every row of the full comparison, two of them ties. Its wall time is usually the least
or level, but not in every row. The two rows of 100 MB down over TLS and the small requests are from before the changes in
"TLS downloads in batches" and "Less work for a small request". A comparison of whole programs against brew's curl is under "Against curl, over many
cases".

## What's in the package

Six library products, about 20,800 lines of source, and 347 test functions in about 11,700 lines. Round 1 ended at
13,300 lines and 207 tests, round 2 at about 16,900 and 264; the client connections, URL parsing (`HTTPURL`, which reads
what people type and servers send, as curl does), and `Set-Cookie` parsing came after that:

| Product | Contents |
|---|---|
| `HTTPBytes` (core) | `HTTPMethod`, `HTTPStatus`, `HTTPVersion`, `HTTPFieldName` (a perfect hash over about 120 names), `HTTPFieldView`, `HTTPFieldStore`, `HTTPList`/`HTTPToken` field grammar, request-target validation (RFC 3986), Structured Fields (RFC 9651) and `HTTPPriority` (RFC 9218), the HPACK/QPACK Huffman code and prefix integers, the dynamic and static field tables both compressors share, field-section validation, `HTTPURL`, `Set-Cookie`, the request and response rules both client connections share |
| `HTTP1` | Streaming request and response head parsers, body framing (RFC 9112 §6.3), a chunked decoder that hands out slices, a chunked encoder, a head writer |
| `HTTP2` | Every frame type, settings, CONTINUATION joining with a flood limit, HPACK decoder and encoder, cookie crumbs, RFC 9113 §8.2–8.3 field rules, `HTTP2ClientConnection` |
| `HTTP3` | QUIC variable-length integers, frames with per-stream order and role rules, QPACK decoder and encoder (encoder and decoder streams, blocked streams, acknowledgments), `HTTP3ClientConnection` |
| `HTTPPayload` | Content codings gzip, deflate, br, and zstd on BytesCompression: decoding, stacked up to two, with a decoded-size limit, and encoding |
| `HTTPBytesHTTPTypes` | Conversions to and from swift-http-types |

No NIO and no Foundation in the library, and no C of its own (Bytes' NEON wrappers are a C module). It is Swift 6 language mode, with `NonisolatedNonsendingByDefault`,
`InferIsolatedConformances`, `ExistentialAny`, `MemberImportVisibility`, and `InternalImportsByDefault`. Lifetimes are
on, the library targets have strict memory safety, and every error is a typed throw. The benchmarks are a separate
package, so the library never builds the C references or NIO, and only `HTTPBytesHTTPTypes` uses swift-http-types.

### API shape

- **Views, not copies.** A parsed field is an `HTTPFieldView`: a name span, a value span, and (where one is known) the
  name's index in the well-known table. Views are `~Escapable`, so the compiler rejects one that would outlive its bytes.
  For HPACK and QPACK, it also rejects one kept past the decoder's next call.
- **Streaming events.** `HTTP1RequestParser.next(in:)` returns events in order:
  - `.requestLine`, then
  - `.field` for each field, then
  - `.end(headByteCount:)`, or `.needsMore` when the bytes so far don't reach the next event.

  A server can act on the method, the path, or one header as soon as it arrives, and stop reading. The whole-head parse is
  the same loop. The parser keeps offsets, not bytes, and resumes inside the line it stopped in.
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
- **Owned storage, reused.** `HTTPFieldStore` holds fields that must outlive the input in one byte array and one entry
  array, emptied with `removeAll(keepingCapacity:)`. Coders and decoders are made once per connection and reset:
  HPACK, QPACK, the chunked decoder, and now `HTTPContentDecoder.reset(contentEncoding:)`.
- **swift-http-types' vocabulary, distinct names.** Names such as method, status, field name, pseudo-header, and
  never-indexed come from swift-http-types, but the types are called `HTTPMethod`, `HTTPFieldStore`, `HTTPFieldView`.
  Code importing both needs no module qualification, and `HTTPBytesHTTPTypes` converts between them.
- **Errors carry no payloads.** `HTTP1Error` knows its status (400, 414, 431, 501, 505). `HPACKError` and `QPACKError`
  map to the RFC error codes. Nothing is boxed and no strings are built.

## HTTP/1: a structural index walked with bit scans

### The design, chosen by prototype

Three throwaway parsers ran on 401 real request heads before any API existed:

| Strategy | ns/head | instructions/B | cycles/B |
|---|---|---|---|
| Scan each line for its delimiters (16-byte `firstByteOffset` tests) | 168 | 2.62 | 0.93 |
| **Structural index:** classify 64-byte blocks into bitmasks once, walk them with `ctz` | **112** | 3.18 | **0.62** |
| picohttpparser (scalar on ARM: its fast path is SSE4.2) | 225 | 7.81 | 1.23 |
| llhttp (a generated state machine) | 220 | 6.55 | 1.20 |

Per-line scanning runs fewer instructions and more cycles. Header lines are 15–40 bytes, and every short scan's exit
branch mispredicts. The structural index (simdjson's idea) classifies each 64-byte block into two masks:

- "stops": controls other than tab, and DEL;
- non-token bytes.

A field line is then two bit scans. The name ends at the first non-token byte, which must be the colon, so no other
check of the name's characters is needed. The value ends at the first stop, which must be CR then LF. The walk only
moves forward, so the parser keeps one block's masks rather than an index of the head, and needs no memory per message.

Swift's SIMD can't express a 64-byte movemask, which on NEON is an `addp` reduction. So Bytes gained `ByteBlock`, 64
bytes tested into one 64-bit mask, with `bytes_movemask64` in its CBytesNEON C module (portable fallback: four 16-byte
bitmasks). With 16-byte masks in Swift alone the index ran 0.87 cycles a byte.

### The walk, line by line

What the parser does with one block, on a head of 58 bytes and the first 6 of the next request (`r` and `n` stand for CR and
LF):

```text
GET /a HTTP/1.1rnHost: example.comrnAccept: */*rnTE: xrnrnGET /b
...............11.................11...........11.....1111......  stops: controls and DEL
```

All 64 bytes were tested at once, with two comparisons and an OR for each 16, and the answer is one register. (The first design
left tabs out of the stops. Now every control is one, and a line with a tab takes the slow, exact way.) From
here on, finding the end of a line is a shift and a count of zeros:

```swift
mutating func nextStop(_ bytes: RawSpan, from start: Int) -> Int {
    let block = start & ~63
    if block != blockStart || count > blockLimit { stops = Self.stopMask(bytes, block: block); … }
    let bits = stops &>> UInt64(start & 63)
    if bits != 0 { return min(start &+ bits.trailingZeroBitCount, count) }
    …   // no stop left in this block: a long line, followed out of line
}
```

A field line then goes like this, with `Host`, which starts at byte 17:

1. **Its end.** The mask shifted right by 17 has its lowest bit at 17, so the stop is at byte 34. Two bytes loaded there and
   compared with `0x0A0D` say that it is CR LF. If the stop is the line's own first byte, that's the empty line, and the head
   is over (byte 56 here).
2. **Its name.** 16 bytes from byte 17 on are looked up in the table of token characters, 16 at once. The first that isn't one is
   byte 21, which has to be the colon. Nearly every name is shorter than 16, so this is one step without a loop.
3. **Its value.** One space after the colon is skipped, and spaces at either end are trimmed with one comparison a byte. Nothing else in
   the value is looked at: it has no control characters, because the line's end was the first one.
4. **The next line** starts at the stop plus two.

**Why this is fast isn't the number of instructions.** Step 4 needs only step 1's result, and step 1 only the mask. So the CPU goes on
to the next line's end, and the one after, while it is still checking this line's name: consecutive lines overlap. And the one
branch that depends on the data is taken where a line crosses into the next block, not at each line's end. Scanning each line
for its delimiters takes fewer instructions and waits for a mispredicted exit every 30 bytes.

**The first line** is made of known words. `GET `, `POST`, and the like are compared as one 32-bit word, ` HTTP/1.1` as a
64-bit one, and the target between them is scanned once for characters it can't have. That scan sees the block's bytes anyway, so it
builds the first mask of stops on the way.

**The last block** usually isn't whole. Reading past the end isn't allowed, and copying 64 bytes is slow, so when there are 64 bytes
before the end, the block that *ends* there is tested, and its mask is shifted into place. Bits past the end are set, so every
scan stops there by itself.

**Anything unusual leaves the walk.** A bare LF, a tab, a name with a space, a line cut off by the end of the input: the walk
doesn't decide any of these. It calls one function, out of line, that reads the line again by the letter of the RFC and gives the exact
result or the exact error. The fast path stays small enough to live in registers, and there is one place where the rules are written down in full.

JSON is read the same way, with more masks: [Vectorized JSON in Swift](../Bytes/JSON.md).
<!-- src: Sources/HTTP1/HeadScanner.swift: nextStop, fieldLine, walkedField, tokenEnd, blockMask, exactFieldLine; the mask computed by a script -->

### Getting a library to the prototype's speed, then past cursed-http

The first library version ran 1.12 cycles a byte, the prototype 0.62. The gap was inlining and memory, not the
algorithm:

- `next(in:)` and the per-field step `@inline(always)` into the caller's loop.
- The mask builder made a static function returning values. As an out-of-line `mutating` method it kept the whole
  scanner in memory for the loop.
- Unchecked byte loads where the offset is proven in range.
- The field-name hash on two 8-byte words.

Together: 1.12 → 0.84 cycles a byte.

cursed-http, a C parser on the same design whose README claims it beats picohttpparser everywhere, then became the
target. Seven steps took request heads from 491 to 258 cycles each, against cursed-http's 275 (cycle harness):

1. **The walk reorganized.** Each line's end is found first, in the block's stop mask. The name comes from one 16-byte
   nibble-class mask at the line's start. Common methods (`GET `, `PUT `, `POST`, `HEAD`) and `HTTP/1.x` CR LF are word
   compares. Anything unusual goes to exact, stateless paths out of line.
2. **The exact paths take and return values**, and the walk and the start lines are inlined. Each piece left out of
   line had kept the parser in memory.
3. **Known names are looked up only when asked** (`HTTPFieldView.knownName`, lazily). Looking up every field's name
   cost a fifth of the parse for callers that never ask; asking for all of them now costs 44 cycles a head.
4. **The target scan moved out of line.** The inlined loop had outgrown the SIL inliner's caller limit, after which
   `RawSpan.byteCount`, a two-instruction getter, stayed a call three times per field. Each call clobbered the vector
   registers holding the name tables. −16% on 1-byte fields.
5. **Line stops are just controls or DEL** (two compares and an OR), with a tab checked where the walk stops.
6. **The target scan builds its block's stop mask**, which starts the walk, and a partial block is copied inline.
7. **Masks from four plain loads, combined by weighted pairwise adds.** This replaced `ld4` and cursed-http's
   shift-right-insert packing, which takes 5% fewer instructions but 5–16% more cycles: the mask is on the walk's
   critical path, and `ld4` delivers 64 bytes in 2 cycles against 1.33 for four plain loads (`Tools/cpu-probe insn`).

Per head, cycles (cycle harness):

| Corpus | HTTPBytes | cursed-http | picohttpparser | llhttp |
|---|---|---|---|---|
| 401 requests (580 B) | **258** | 275 | 711 | 698 |
| 383 responses (953 B) | 426 | **366** | 1,055 | 1,058 |
| top-1k requests (1,162 B) | **665** | 724 | 1,579 | 1,566 |
| top-1k responses (2,004 B) | 1,028 | **912** | 2,447 | 2,128 |
| 20 fields of 128 B | **788** | 1,028 | 2,590 | 1,525 |
| tiny requests (38 B) | 52 | **47** | 62 | 158 |

The response gap is branch mispredictions. CPU Counters put 42% of HTTPBytes' cycles on top-1k responses in discarded
work, against cursed-http's 33%. 57% of those heads' bytes sit in lines of 256 bytes or more, and cursed-http's response
parser classifies four blocks ahead, so a line crossing blocks takes no branch. Two batched versions were built here.
Both cost more than they saved, because they classify past a short head's end and test long lines again.

### Measured and rejected

| Idea | Why not |
|---|---|
| Masks for 5 blocks at a time, a 64-bit window across two | requests 279 → 312 cycles, tiny heads 55 → 86 |
| A ring of 8 blocks' masks, 4 tested ahead | requests 279 → 350 |
| A name's first 32 bytes without a branch | 128-byte fields 788 → 913 |
| The mask builder inlined into the walk | 333 → 347: the loop's size again |
| Request-target validation on by default | +15% to +69% cycles, and it rejected 52 of 401 real browser requests (raw `[` `]` in queries): it's `validatesTargets`, off by default |

### Heads in pieces, framing, bodies

- **Partial lines are scanned once.** A partial line is remembered: where it starts, how far it was checked, and a mark.
  The next call resumes its scans. Rather than a test per line, remembering a line sets the walk's mask to one bit at
  its start, so the walk's own test sends it to the exact path. A 60 KB value fed a byte at a time: 0.13 s before, 0.48
  ms after.
- **Framing** (`HTTP1Framing`, fed each field) covers RFC 9112 §6.3:
  - Content-Length and Transfer-Encoding conflicts; `Content-Length: ,` and an empty Transfer-Encoding are invalid.
  - CONNECT with a body is rejected.
  - Responses take the request's method (HEAD, 1xx/204/304, 2xx to CONNECT).
  - `Expect: 100-continue` is honored only from HTTP/1.1.
  - A message with both Content-Length and Transfer-Encoding closes the connection.
- **Chunked bodies** come from a cursor that returns slices of the input. Chunk data is never copied, and the slices go
  straight into the content decoder. Chunk extensions are parsed to their grammar, and extensions and trailers have
  byte limits. A 1 MB body in 4 KB chunks takes 3.4 µs to frame.

## Field names: a perfect hash on two words

About 120 well-known names (IANA's registry, plus the HPACK and QPACK static tables' names) are looked up by a perfect
hash. The key is the length and two 8-byte words read from fixed offsets (four 4-byte loads, selected without a
branch), ORed with 0x20 to fold case. The bucket holds the name's words precomputed, so a lookup is one hash, one table
load, and two compares, with no byte loop and no case-folding pass.

- **Branch-free word loads.** A first version branched on the length class: `Host`, `Accept`, and `Connection`
  alternate between short and long. It mispredicted whenever consecutive names changed class, and cost 38 cycles a head.
  Selecting the loads instead removed that.
- **Generated tables.** The tables come from a Perl generator as literals, so they're statically initialized (no
  `swift_once`). Name bytes that spans must reference forever are `StaticString` literals. A `static let` `InlineArray`
  can't back an immortal span: reading it may make a temporary copy, and the span then points at dead stack. That bug
  was found by tests reading the last names as garbage.

`HTTPFieldStore` keeps each field's known-name index beside its offsets, so finding a field by name is a 16-lane scan of
one-byte indexes: 3,000 lookups in 8.1 µs, against 634 µs for swift-http-types' `HTTPFields`.

## HPACK

| Row (instructions, time) | HTTPBytes | cursed-http | ls-hpack | NIOHPACK |
|---|---|---|---|---|
| decode 401 requests | **1,113 K, 132 µs** | 1,558 K, 162 µs | 2,150 K, 228 µs | 5,796 K, 552 µs |
| decode 383 responses | **1,906 K, 216 µs** | 2,664 K, 280 µs | 3,961 K, 387 µs | 9,363 K, 884 µs |
| decode hpack-test-case story 30 (nghttp2's blocks) | **2,212 K, 206 µs** | 3,142 K, 299 µs | 4,817 K, 416 µs | 11 M, 936 µs |
| encode 401 requests | **1,708 K, 89 µs** | 2,978 K, 244 µs | 3,281 K, 239 µs | 19 M, 1,422 µs |
| encode 383 responses | **2,556 K, 143 µs** | 4,006 K, 359 µs | 4,801 K, 376 µs | 27 M, 1,940 µs |

ls-hpack allocates 139–2,933 times per row, NIOHPACK 1,102–2,416 per decoding row. HTTPBytes allocates nothing.

- **Huffman decoding** uses a prototype winner: a 14-bit table where each entry decodes one or two symbols. Input past
  the end reads as ones, which is EOS's prefix, so the last symbols need no separate path. NUL, CR, and LF are flagged in
  bit 24 of each entry and ORed per lookup (cursed-http's idea), so decoded values need no second scan for forbidden
  bytes. The Huffman loop is two thirds of decoding.
- **Huffman encoding** merges 8 codes per flush and stops at the raw length (Huffman isn't used when it wouldn't be
  shorter).
- **The dynamic table** keeps entries contiguous in a byte store twice the table's size. An entry that would straddle the
  end goes to the start, so every entry is one span. Entries are numbered by insertion, so nothing is renumbered when
  one is evicted. The encoder finds entries through two hash chains (name and value; name alone) linked by insertion
  number, so an eviction costs nothing: a chain ends at the first number older than the oldest entry.
- **Validation is cached.** Characters are checked once per literal and the verdict is stored with the dynamic entry, so
  validation adds 8% to decoding, down from 43%.
- **Static entries live in the coder's own memory, by address.** Reaching the generated tables and
  `HTTPFieldName.lowercaseBytes` from another module had been a call per field. This cut decoding 12% and encoding 18% in
  instructions.
- **The indexing policy is nghttp2's.** `:path`, `content-length`, and date-like fields stay out of the table; short
  cookies and credentials are never indexed. Requests come out 15% smaller than ls-hpack's and NIOHPACK's, which index
  everything.

## QPACK

| Row (instructions, time) | HTTPBytes | cursed-http | ls-qpack |
|---|---|---|---|
| decode 401 requests, static only | **2,341 K, 249 µs** | 3,402 K, 396 µs | 3,693 K, 372 µs |
| decode 401 requests, 4,096-byte table | **1,221 K, 120 µs** | 1,624 K, 171 µs | 2,163 K, 235 µs |
| decode nghttp3's encoding of qifs fb-resp-hq | **2,464 K, 269 µs** | 3,537 K, 408 µs | 4,600 K, 490 µs |
| encode 401 requests, 4,096-byte table | **2,089 K, 107 µs** | 2,939 K, 238 µs | 9,273 K, 751 µs |
| encode 383 responses, 4,096-byte table | **2,593 K, 142 µs** | 3,910 K, 346 µs | 14 M, 1,180 µs |

The encode rows are from before the encoder gained draining and Duplicate (below). In the run that measured that change,
also on the M1 Max, the 383 responses took 2,478 K instructions and 138 µs (ls-qpack 14 M, 1,192 µs), and the 401
requests 2,083 K and 111 µs (ls-qpack 9,273 K, 780 µs).
<!-- src: RESULTS.md, "2026-11-23: QPACK encoder: draining, Duplicate, names alone" -->

- **One table design for both compressors.** HPACK's dynamic table, static entries, hash chains, and validator moved to
  the core and serve QPACK too. QPACK's absolute index is the insertion number. HPACK measured within ±0.4% after the
  move on every row but one.
- **Blocked streams are held by the caller, not copied.** `begin(_:stream:)` returns `false` for a section whose
  Required Insert Count hasn't arrived and records the stream (two words each, up to the blocked-streams setting).
  `nextUnblockedStream()` names it once the encoder stream catches up. RFC 9204 forbids releasing that stream's flow
  control, so its bytes are already in the caller's receive buffer, and a pool would be a second copy.
- **Insert on the second sighting.** In HPACK an insertion is free; in QPACK the value goes on the encoder stream as
  well. Inserting one-off response values evicted entries that would have been used. Inserting a field the second time
  it's seen (ls-qpack's idea, a direct-mapped history of field hashes) cut responses 16%, at +4% on requests.
- **Drain, duplicate, and insert names alone.** Entries a quarter of the capacity from eviction aren't name references,
  and a field held by one is copied to the front (Duplicate) and the copy used; an unknown name seen twice with
  different values goes in alone for name references. Responses with a 4,096-byte table: 62,241 → 53,137 B, ls-qpack
  53,087; with 16 sections in flight and blocking allowed, 53,631 B against ls-qpack's 66,216. Encoding instructions
  −9% to +3%.
- **Strict and reliable.** A Required Insert Count larger than the section needs is an error. Acknowledgments go into a
  buffer made with the decoder and can't be dropped: a dropped one would freeze the peer's table. That was a review
  finding; the decoder now reports `decoderStreamFull` before changing anything.
- **The worst bug found by a gate.** A `var` pointer assigned in branches and borrowed by a span was heap-boxed: one
  allocation per literal field. QPACK's malloc gate failed, and as `let`s set once on each path the box went away.
  Static decoding went from 5.2 M to 2.5 M instructions. AGENTS.md has the lesson from NativeAEA; it was met again here.

## Structured Fields and Priority

RFC 9651's parser is a set of iterators over the field's bytes. Lists, dictionaries, inner lists, and parameters
are walked, never built. Items come out as views: strings and byte sequences as spans with an unescaping or Base64
decoding step on request, integers and decimals as values. Every case in the httpwg structured-field-tests passes: 1,607
parse cases and 553 serialization cases. Parsing 1,000 seven-member dictionaries takes 196 µs against 22 ms for
swift-http-structured-headers, which builds a Swift value tree. `HTTPPriority` (RFC 9218) reads `u=` and `i` in 23 ns a
field.

## Content codings

`HTTPContentDecoder` undoes `Content-Encoding` in reverse order: gzip, deflate (zlib or raw, decided from the first two
bytes as browsers do), br, and zstd. All use BytesCompression's decoders, with no zlib or Compression framework.

- **Input in any pieces, each passed once.** A chunked body's pieces aren't contiguous: size lines sit between them. When
  a codec stops short at a piece's end, the remainder goes to a carry buffer, and the next piece continues from it. The
  common case, a piece decoded to its end, copies nothing. A 1 MB gzip body arriving as 4 KB chunks decodes in 530 µs
  against 526 µs whole, so the framing added 0.8% in that run. System zlib decodes it whole in 627 µs. Later runs count
  about 10% more instructions for the chunked body than for the whole one (5.2 M against 4.7 M).
  <!-- src: RESULTS.md, "2026-11-23: the whole suite" and "2026-11-24, later: the content codings' decoding knowledge in BytesCompression" -->
- **Two codings stack** through a 64 KiB middle buffer made once. `finish()` checks every stage, because the outer
  stream can be cut short after the inner one happened to end.
- **Limits.**
  - `maximumDecodedByteCount` guards against decompression bombs.
  - RFC 9659's 8 MB zstd window limit is reported as `tooLarge`, not as "out of room". A caller draining its output
    would otherwise loop forever.
- **Reset per body.** A connection keeps one decoder and calls `reset(contentEncoding:)` for each body, which keeps each
  coding's codec state and the buffers. After the first body of each coding, decoding allocates nothing.

## Correctness

### Other implementations' test suites, run as differential tests

Each suite's cases are generated into `TestData` by a checked-in script. They run through HTTPBytes' parsers and
framing, and the outcome is compared with the suite's verdict:

| Source | What it brought |
|---|---|
| llhttp's markdown suite (258 cases) | Smuggling and framing edge cases. Found: raw UTF-8 targets, empty Transfer-Encoding, CR LF before a status line |
| Go's net/http, h11, httparse (305), http-parser (101), picohttpparser (94) | Each parser's own request and response tables |
| cursed-http's extractor (300) | Its conformance cases |
| HTTP Garden, PortSwigger's DesyncBox permutations | Request smuggling: framing ambiguities across front ends and back ends |
| h2o's fuzz corpus (1,972 inputs, bulk) | Verdicts compared with llhttp's |

A `differences` table per suite lists each deliberate disagreement with its reason:

- extension methods are tokens (llhttp knows a fixed list);
- RTSP and HTTP/0.9 aren't HTTP/1.1;
- a transfer coding other than `chunked` gets 501;
- obsolete line folding is rejected (RFC 9112 §5.2).

In most suites an entry that stops differing, or a known issue that stops happening, fails the test. The two llhttp
suites are looser. The comparison of heads doesn't flag a listed difference that now agrees. The comparison of whole
messages consults its list of known issues only when a case disagrees, so it still lists eight chunk extension gaps that
have since been closed.
<!-- src: Tests/HTTP1Tests: Conformance.swift, LLHTTPDifferentialTests.swift, LLHTTPMessageTests.swift; Sources/HTTP1/ChunkedDecoder.swift -->
The suites found 11 real gaps, all fixed:

- raw UTF-8 targets;
- an empty Transfer-Encoding;
- the chunk-extension grammar and its limits;
- CONNECT with a body;
- persistence with both Content-Length and Transfer-Encoding;
- `100-continue` in HTTP/1.0;
- HTTP/1.2 as 1.1;
- and others.

Five known issues remain, all invalid request targets that only the off-by-default validator rejects.

Beside them are the RFC examples:

- RFC 7541 Appendix C (HPACK);
- RFC 9204 Appendix B, with the encoder stream split at every byte;
- RFC 9651's suite;
- qifs' 528 QPACK interop encodings by six implementations (f5, ls-qpack, nghttp3, proxygen, qthingey, quinn);
- hpack-test-case's stories.

There are also truncation at every byte, mutation at every byte (bulk), and round trips through both coders of every
corpus.

### Adversarial reviews

The plan said to review after each phase with a separate agent given the code, not the conclusions. Two reviews found
15 confirmed defects. Each became a probe package that reproduced it, then a regression test:

- **CR LF injection:** an HTTP/2 field converted to HTTP/1 through an unchecked store append.
- **Smuggling:** `Content-Length: ,` slipped past the CL+TE check; CONNECT with Content-Length was accepted.
- **Unbounded input:** trailers and leading empty lines had no limits; CONTINUATION frames had no count limit.
- **QPACK:** a dropped Section Acknowledgment would have frozen the peer's table; a DATA frame header was misread.
- **Quadratic re-scans** when input arrives a byte at a time, in four places:
  - HTTP/1 partial lines;
  - chunk trailers;
  - QPACK encoder-stream literals;
  - the stacked content decoder's stalled middle buffer, which looped forever.

Every incremental parser now has a test fed a byte at a time with a time limit.

### The client connections, QUIC, and swurl

- **Protocols have no I/O**, so their tests cut input at every byte without a server, and misbehaving servers are scripted
  frame by frame (`HTTP2ScriptTests`, `HTTP3ScriptTests`).
- **A table of command lines through curl and swurl** (about 1,000, against one scripted server) compares requests, output,
  messages, files, connections, and exit codes. Its first run found 90 differences in code written with curl's source open.
  Deliberate differences carry a reason and fail when they no longer differ.
- **Reviews found what the table couldn't**: 20 more defects in the same code, four of them wrong data with exit code 0.
  Reviews of the HTTP/1.1, TLS 1.3, HTTP/2, HTTP/3, and QUIC work each found defects the authors' tests had missed, with
  a hostile peer built for the purpose. A review of the protocol race found two more, a busy `poll` loop and patience that
  a repeated packet renewed, with every test passing.
- **Fuzzing runs once under AddressSanitizer.** Millions of mutated QUIC packets had passed over an 8 MB over-read, since
  the bytes read were mapped.
- **Against real peers.** The TLS 1.2 client was run against OpenSSL's `s_server`, every suite. On the internet, 45
  requests to eleven sites and badssl.com over HTTP/1.1, 2, and 3 had the exit code, version, and status of curl 8.24.0,
  and 28 MB came as the same bytes by each. Uploads over HTTP/2 came back whole from three echo servers; over HTTP/3 only
  one server took an upload, and it answered 502, as it did to curl. One site, example.com, was refused in that run where
  macOS's curl accepts it: its chain ends at a root that isn't in `/etc/ssl/cert.pem`. swurl now asks macOS about such a
  chain, and that site answers, as do intel.com, europa.eu, and visa.com, which the internet check now asks.
  <!-- src: swurl/RESULTS.md, "2026-12-23: the internet, uploads, and QUIC against TCP"; swurl/internet -->

## How it was measured

- **Instructions and cycles, not just time.** Parsers are branch-bound, and other agents were often building, so changes
  were judged by `proc_pid_rusage`'s instruction and cycle counters in small harnesses (best of several runs, every
  head checked first), then confirmed in the benchmark package.
- **Every benchmark checks every item.** The first HTTP/1 baseline read 3.4x picohttpparser because a head limit
  wrongly failed most heads at once, and the row summed results. Every setup now checks that every item succeeded.
- **References built the same way.** picohttpparser, llhttp, cursed-http, ls-hpack, and ls-qpack come from pinned
  sources in `TestData`, compiled with -O3 and NDEBUG through unity-build wrappers. NIOHPACK, swift-http-types, and
  swift-http-structured-headers are the Swift references.
- **Old against new.** For the HTTP/1 optimization, the previous parser was compiled as a second module and both were
  compared on 1.6 million inputs: corpus heads and their mutations, whole and in pieces, under four option sets. It
  caught a scan that skipped a block on its first run.
- **Codegen checked.** `Tools/calls` shows no allocation, retain/release, `swift_once`, metadata, or error boxing in the
  request parser's functions; `Tools/loops` shows its name scan as a `vector128` loop.
- **The client, against other clients.** The same server process for all of them, the certificate checked, and the
  protocol and the size of what came checked before each benchmark. Connections opened per request are measured apart: the
  kernel keeps closed ones for 30 seconds, and a loopback `connect` went from 44 µs to 185 µs after two thousand, which
  made whichever client ran last look slow.

## What Bytes gained

- **`ByteBlock`:** 64 bytes tested into one 64-bit mask, byte i in bit i, built from four `ByteMatches`. On NEON
  (`bytes_movemask64`) it's 8 vector instructions and a move, taking full comparison lanes; elsewhere four bitmasks.
  `RawSpan.byteBlock(at:)` and `byteBlock(at:padding:)` load a block, copying a partial last block inline. Any
  simdjson-style structural index can use it.
- **`Tools/test-data`** learned `*.unpack.tar.gz` sets and gained 21 HTTP sets:
  - 13 downloaded at pinned revisions: the C references, the suites' sources, the RFC and interop vectors;
  - 8 generated by checked-in scripts: the case tables, http-corpus from qifs, cursed-http's top-1k as heads, h2o's
    corpus with llhttp's verdicts.
- **`Tools/cpu-probe insn`** gained `ld4` and four-register `ld1` rows, which settled the mask-packing choice.
- **`BytesTLS` and `BytesQUIC`** came later: a TLS 1.3 and 1.2 client and a QUIC v1 client, both without I/O, which the
  client connections are driven over. TLS 1.2 and 1.3 sessions can be resumed, TLS 1.3's with early data over TCP and QUIC.
- **`StaysInPlace`:** a member that keeps a large `~Copyable` structure from being copied to answer a question.

## Lessons worth keeping

1. **Prototype the scanning strategy before the API.** An hour of throwaway parsers on the real corpus decided the
   design, and the measure that decided it was cycles, not instructions.
2. **A loop of forced-inline code can outgrow the inliner's caller limit,** and then trivial getters become calls inside
   it. After forcing inlining, grep the hot function's disassembly for `bl`.
3. **Fewer instructions on the critical path can be slower.** `ld4` packing, batched masks, and per-line scans each ran
   fewer instructions and lost.
4. **A benchmark that sums results measures failures.** Check every item in setup.
5. **A heap box hides in a `var` pointer assigned in branches** whenever a span borrows it. The zero-malloc gates find
   it, and `let`s set once per path fix it.
6. **Import other implementations' test suites with an exact table of differences.** They found what our own tests
   didn't, and the table keeps the differences deliberate.
7. **An adversarial reviewer given the code, not the conclusions,** finds the security bugs: injection, smuggling,
   unbounded input, quadratic re-scans.
8. **Strictness has a price in real traffic.** RFC 3986 target validation rejected 13% of real browser requests, so it's
   an option.
9. **"Written" isn't "sent" when the transport lives in the process.** QUIC's send buffer empties only while the program
   runs its loop, so an upload is over when the server has acknowledged it.
10. **The first answer isn't a connection.** Keep the loser of a protocol race until the winner is really through.
11. **Tune sizes again after the hot loop changes.** 1 MB batches were worth 9% of an upload with the old AES-GCM; with the
    new one 512 KB was worth 4% and 1 MB no more.
12. **Give the other libraries their best interface**: a delegate that counts, not one that gathers the body, and
    AsyncHTTPClient on both of its transports.
13. **A nonmutating method can copy the whole structure.** Profile for `memcpy` where a large `~Copyable` value sits in a
    class, and make it address-only.
14. **Early data can be acted on more than once,** by a replay or a resend: send only what's safe to do twice.
15. **Copying a structure retains everything in it.** One that's copied often and rarely changed can keep its large parts in
    copy-on-write objects.
16. **A QUIC receive window needs two round trips' worth.** After a loss nothing is read for a round trip, and the
    server stands still once the window is full. Test against a second server: one that never fills the path won't show
    it.
17. **"Readable" isn't "an answer".** A TLS ticket or a proxy's frame makes a socket readable, and a blocking receive
    then waits past every time limit. Wait for the layer above to have something, and check the clock before going round
    again.

## Round 2: the open items, dates, and field values

The second round took this document's open items (all but the connection layer, which came later) and the field parsers the plan had
left out. Its record is in `RESULTS.md` ("round 2" sections), reviewed adversarially as round 1
was: the plan before any code, then each part's code.

**What didn't work, measured.** cursed-http's skip windows ("maybe a control in the next 256 bytes?") cost HTTP/1
responses 1–3% at every setting: our exact masks are cheap enough that windows wasted on lines of 256–1,023 bytes cost
more than they skip, and cursed-http's own response parser uses a per-head array of masks instead, a design round 1 had
measured as too costly for requests here. Tiny heads given only their bytes turned out to be 8–11 cycles behind, not
21, and not because of the copied partial block: building it from clamped overlapping loads changed nothing and grew
the parse loop. Both gaps stay open, now with their causes narrowed.

**Bodies as pipeline stages, and why a body is one stage.** The chunked coding and the content codings became Bytes
`ByteTransform` stages. The review found the trap in composing them: a pipeline finishes when its last stage does, so
dechunking then gunzipping ended a body where the gzip stream ended, and anything after it inside the chunked body was
left to be read as the next request. `HTTPBodyDecoder` decodes framing and codings in one stage that ends only where the
framing ends, requires the coded stream to end exactly there, and passes chunk slices straight to the decoder: the same
instructions per 1 MB body as the hand-written loop (4.9 M then, about 5.2 M for both in later runs), no
allocations once reused.

**QPACK compression at ls-qpack's level** (an agent's work): a draining index (entries in the oldest quarter of the
table aren't referenced, so they can be evicted), Duplicate instructions for fields still wanted from there, and names
inserted alone when a name recurs with new values. 383 responses: 62,241 → 53,137 bytes, against ls-qpack's 53,087;
encoding instructions −9% to +3%.

**Dates.** `HTTPDate` parses the three HTTP-date formats and writes IMF-fixdate. The common format is 29 fixed bytes,
read as four 8-byte words: masks check the fixed characters, one SWAR test the 14 digits, a perfect hash of the three
letters finds the month (`(letters × 26596) >> 28` into 16 slots), and Hinnant's arithmetic turns the date into days
without branches; the day name must be the date's. 13 ns a date against Foundation's `Date.HTTPFormatStyle` at 457 ns
(35x), 20 ns to write one against 272 ns, 1.5 ns for a server's `Date` from the per-second cache. Every day from year 0
to 9999 round-trips through all three formats, and Foundation agrees on every day from 1970 to 2200.

**Field values.** Views over the value's bytes, as the Structured Fields iterators are: lists, parameters, quoted
strings (escapes removed only when the text is written or compared), media types and `Accept` negotiation, ranges
(resolved into the caller's storage, merged, with a limit: RFC 9110 §14.2's abuse cases), entity tags and RFC 9110
§13.2.2's precondition evaluation, `Cache-Control`, hosts (IPv6 and IPvFuture literals), `Forwarded`, credentials and
challenge lists, `Content-Disposition` with RFC 8187 file names, cookies, and request-target components with
percent-decoding. The first version scanned bytes one at a time; moving tokens, quoted strings, entity tags, and hosts to
the 16-byte tests HTTP/1 already had (Bytes' `firstByteOffset(where:)`, which also covers values shorter than a vector)
cut instructions 18–76%. Per value from the corpora: an entity tag 150 instructions, a host 378, a content type 608, a
`Cache-Control` 1,100, negotiating `Accept-Encoding` 1,350 (a generic function left unspecialized had allocated 6 times
a value). Their tests transcribe Go's, jshttp's, and http-tests' suites, with each deliberate difference stated. Later
parsing work cut several of these counts, some rows by about 30%, and the date parser's a little; the times and per-value
figures here are round 2's own.
<!-- src: RESULTS.md, "2026-12-06: the parsing plan", "2026-12-16: Bytes API review parts A and B", "2026-12-21: dates"; saved baselines r2-fields-3 and byteat-unchecked -->

The review of the parsers fuzzed 2.6 million inputs through them without a trap or an allocation, and confirmed six
defects, each now a regression test. Two are worth knowing beyond this code. Merging byte ranges into bounded storage
in arrival order can need more slots on the way than the answer has, so the resolver sweeps the set instead (the lowest
uncovered range, grown while anything touches it), checked against an unbounded reference at every storage size. And
parsers that throw on one bad list element lose the good ones: a `Cache-Control` with a malformed `max-age` lost its
`no-store`, which a cache must not; that parser now skips what it can't read.

**Zstandard bodies.** An agent wrote BytesCompression's Zstandard encoder by porting libzstd's levels 1–4 decision for
decision, so its frames are byte for byte libzstd 1.5.7's, which made libzstd's output the test oracle: every slip
showed at its first differing byte. Cycles are within −14% and +5% of libzstd's. `HTTPContentEncoder(.zstd)` uses level
3 with a 512 KiB window (RFC 9659 caps it at 8 MB; the smaller one costs 0–4% in size and saves 1.6 MB a streaming
encoder): a 1 MB body in 1.7 ms against gzip's 11 ms, with nothing allocated once the encoder is reused.

## Client connections without I/O

`HTTP2ClientConnection` and `HTTP3ClientConnection` are a client's side of each protocol as state machines. Bytes received
go in and events come out; requests go in and bytes to send come out. Whoever drives one has the socket (or the QUIC
connection), the clock, and the bodies. They keep stream states, both directions' flow control (HTTP/2) or per-stream
order (HTTP/3), the field compression tables, GOAWAY, and the RFC's rules for a client. The two share the request rules
and the tracking of a response's fields, both in the core. An error in one response resets its stream and the connection
goes on; an error in the connection is thrown, and every later call throws it again.

**Receiving** takes the unread bytes, however few and wherever they're cut, and says how many are done with. DATA payload
is handed out where it is. A field section is copied once, into the connection's buffer, so nothing depends on the
caller's bytes staying put between calls: a transport's ring can wrap and a packet can end anywhere. A response whose
fields wait for QPACK's table leaves its bytes unconsumed, so the transport's flow control holds the server back. No
request waits for the server to receive QPACK's table.

**Bodies on the way out.** Neither connection copies a request body. `sendData(byteCount:…)` frames a count of bytes that
stay in the caller's memory, as many as the windows allow, and what's queued is a list of segments: the connection's own
bytes, then so many of the caller's.

- **HTTP/2** over TLS seals each segment's two parts from where they are into the outgoing record buffer, so a body in
  memory goes into sealed records with no copy on the way. (The 9-byte frame header is a record of its own, as it is with
  NIO.) Without TLS the two parts go to one `sendmsg`.
- **HTTP/3** needs one copy: QUIC keeps what it has sent until it's acknowledged, so the body is copied into the stream's
  ring, and encrypted from there into datagrams.

**Flow control** defaults to a 32 MiB window per stream and 64 MiB per connection for HTTP/2. On an M3 Ultra, downloads
with windows from 1 MiB to 2 GiB all took 0.38–0.49 s for 1 GiB: nothing is buffered, so the windows hold no memory, and
large ones cost almost no updates while still bounding what a server may send unasked.

**Sending a request again.** A request goes out again by itself only if the server can't have acted on it (HTTP/2's
REFUSED_STREAM, HTTP/3's H3_REQUEST_REJECTED, or a GOAWAY that leaves it out), or if doing it twice is the same as doing
it once. A body that can't be read a second time is never sent again: a second try would upload nothing and succeed.

In memory, on an M3 Ultra (under load; p50s, one connection kept over all iterations, both protocols from one run):

| Row | HTTP/2 instructions, time | HTTP/3 instructions, time |
|---|---|---|
| 1,000 exchanges (GET, five fields and 13 bytes back) | 6.37 M, 279 µs | 7.20 M, 318 µs |
| 16 MB received in 1,008 DATA frames | 424 K, 18 µs | 412 K, 16 µs |
| 16 MB framed in 1,008 DATA frames | 608 K, 28 µs (16 at a time) | 1.14 M, 52 µs (one at a time) |

Every row has zero mallocs, and the zeros are gated. The last HTTP/3 row's cost is per piece queued, and a driver frames a
body in larger pieces, since HTTP/3 sets no limit on a DATA frame.

On a socket, a synchronous driver of the HTTP/2 connection (body discarded, no TLS) against nghttpd on loopback, with curl
8.24.0 in the same minute. M3 Ultra, busy, so read the instructions, which are the whole process's, kernel included:

| | Driver | curl |
|---|---|---|
| 1 GiB down | 889 M instructions, 0.38 s | 1,870 M, 0.42 s |
| 100 MiB up (curl reads it from a file first) | 285 M, 0.08 s | 879 M, 0.14 s |
| 20,000 small GETs on one connection | 1,172 M, 0.48 s | 9,734 M, 1.95 s |

## QUIC, as far as HTTP/3 needs it

`BytesQUIC` is a QUIC v1 client with no I/O and no clock but the one it's given: packets, streams, loss, and congestion,
with the handshake from `BytesTLS`, the same one that serves TCP. Received bytes are decrypted where they are and copied
once, into the stream's ring. Written ones are copied once and stay until acknowledged.

**In memory**, datagrams of 1,452 bytes, on an M3 Ultra (other builds running; measured before the faster AES-GCM below):

| | Receive | Send |
|---|---|---|
| AES-128-GCM | 5.4 GB/s | 3.4 GB/s |
| ChaCha20-Poly1305 | 1.16 GB/s | 0.95 GB/s |

No mallocs and no system calls for packets, gated.

**On a socket the number of datagrams is what counts.** macOS has no public call that sends or receives several, but it has
private ones, `recvmsg_x` and `sendmsg_x`, which swurl now looks up when it runs and uses both ways ("HTTP/3, one at a
time and many", below). Where they're missing or refused, it sends and receives one datagram a call. The figures that
follow were measured before that, with one call a datagram.
On the M3 Ultra, path MTU discovery (RFC 8899) took a 20 MB upload from 18,401 sends to 15,080 (curl's ngtcp2 makes
15,070) and its system time from 0.11 s to 0.06 s. With the 9,216 bytes that the loopback interface takes it's about 2,360
sends and 0.01 s. Probing begins only when 32 KB are left to send, so a small request never pays for it.

**Skipped packet numbers.** A server that acknowledges packets it can't have received makes a client send faster than the
network allows (RFC 9000, 21.4). So a 1-RTT packet number is left out now and then, and an ACK frame that covers it is a
protocol violation, checked before anything in the frame is believed, since its first range can end an upload. One skipped
number is remembered, and the next isn't skipped until something above the last has been acknowledged. The distance grows
from a period of 64 packets to one of 32,768, and each skip comes between one and five periods after the one before.

Cost on an M1 Max, old and new built side by side and run in turn, 1 MB with AES-128-GCM (p50):

| | Before | After |
|---|---|---|
| Send | 388–391 µs, 5,943 K instructions | 396–402 µs, 6,013 K (+1.2%) |
| Receive | 236–240 µs, 4,049 K | 246–248 µs, 4,049 K |

Receiving runs the same instructions; its extra microseconds are the runs' own. Still no mallocs.

Congestion control is now CUBIC (RFC 9438) with HyStart++ (RFC 9406) in place of NewReno.
Packets are paced unless the round trip is under 2 ms, where timers are coarser than the gaps. A stream's send buffer grows
from 1 to 16 MiB as the path needs it, a server's NEW_TOKEN is kept for the next connection, and TLS sessions are resumed, with 0-RTT early data.

Not there: migration and preferred addresses, ECN marks, and acting as a server. After a fallback to 1,200-byte
datagrams, larger sizes are probed again, but only below the size that failed.

## How a transfer runs on the networking

The parsers and connections above have no I/O. swurl's client puts them on sockets, with BytesSockets, BytesTLS, and BytesQUIC below, and this
is the way a request and its response take through all of them. [Fast networking in Swift](../Bytes/NETWORKING.md)
describes those layers for themselves.

### A small request

`socket`, `connect`, `send`, `recv`, `write`: five calls, and with TLS a `send` and a `recv` or two more for the handshake, whose last
message leaves together with the request. The head is written into one buffer that the client keeps. The response's head is parsed in
the receive buffer, and the body's bytes, which usually came with it, are written from there.

### A large response, buffer by buffer

| | Received into | Decrypted | Framing | Written from | Copies |
|---|---|---|---|---|---|
| HTTP/1.1 | the receive buffer | | `Content-Length` or chunks: slices of the buffer | the receive buffer | none |
| HTTP/1.1, TLS | a ciphertext buffer, 64 to 256 KB | into the receive buffer | the same | the receive buffer | none |
| HTTP/2, TLS | the same | the same | DATA payloads, slices of the buffer; a field section is copied once | the receive buffer | none for the body |
| HTTP/3 | datagram slots, up to a batch a call | in the slot | DATA payloads, slices of the stream's ring | the ring | one, slot to ring |

**One reader for three protocols.** `ResponseReader` takes HTTP/1.1's bytes itself. For HTTP/2 and HTTP/3 it's given events: a status, fields, data, an
end. Everything after that (redirects, limits, decompression, what's shown) is the same code.

**One rule makes it safe not to copy.** The output may keep the addresses of the slices it was given, and gather them for one `writev`. So it's
flushed before the buffer they are in is received into, grown, or left, on every path, errors too. Over HTTP/3 the
ring's bytes are given back to QUIC only after the flush, since then the server may fill them again.

**The wait before a receive is part of the design.** Parsing takes microseconds; what costs is waking up. Over TLS the client waits until about a
millisecond's worth of bytes is there, but only for bytes that must come: the rest of a `Content-Length`, or more of a body that has
already passed 1 MB. That is something only the HTTP layer knows, so the reader tells the connection how much is still
expected. Over HTTP/3 the wait is for as many datagrams as one acknowledgement covers.

### A large request

| | The body comes from | On its way | Calls |
|---|---|---|---|
| HTTP/1.1, a file | the file | not through the program | `sendfile` |
| HTTP/1.1, memory | where it is | sent with the head | one `sendmsg` for both |
| TLS, HTTP/1.1 or HTTP/2 | a file is read into the window it's sent from | sealed from there into records, with HTTP/2's frame header a record of its own | `send`, 128 to 512 KB each |
| HTTP/3 | the same window | copied into the stream's ring, encrypted from there into datagrams | `sendmsg_x`, a batch each |

The client never waits on the socket alone while it sends. A server may answer before it has read everything, or send back what it gets, and
two programs that both only write wait for each other for ever.

With HTTP/2, an upload can also be stopped by a shut flow-control window. Then the thing to wait for is something to *receive*, a WINDOW_UPDATE, and
not room in the socket.

### Credentials on the way

A request's head may hold a password or a token. It's cleared once it has gone, along with what the
connection's buffers had of it. In HTTP/2 and HTTP/3 `Authorization` and `Proxy-Authorization` are marked never-indexed, as curl does, since a
compression table would keep them for as long as the connection lives.
<!-- src: swurl/ARCHITECTURE.md "The engine"; SwurlCore: Upload.swift, Client.swift (receiveBytes, prepareToReceiveMore), ReceiveBatching.swift (stillExpected), HTTP3Exchange.swift (read), QUICSession.swift, SecureConnection.swift -->

## In a real client: swurl

`swurl` is curl in Swift, built on these libraries: HTTP/1.1, HTTP/2, HTTP/3, and TLS 1.3 and 1.2, with curl's command
line, output, messages, and exit codes. A transfer on its own is made with blocking calls and no tasks, and waits for one
thing at a time; many at once (`-Z`) share one thread, as described below. A small GET is `socket`, `connect`, `send`,
`recv`, `write`. Its record is `../swurl/RESULTS.md`, its design
`../swurl/ARCHITECTURE.md`.

BytesTLS checks a server's certificates against the roots that are named, or else those in `/etc/ssl/cert.pem`. Only
when that finds no way to a root, and either no roots were named or `--ca-native` was given, does swurl then ask macOS's
own trust, which also has newer roots and those an administrator added to the keychain (with `--crlfile` it doesn't, since
macOS can't be given revocation lists). The Security framework is loaded with `dlopen` only when first asked, so a launch
doesn't pay for it, and macOS is told to fetch nothing: the server has to send its whole chain.
<!-- src: swurl/Sources/SwurlCore/SecureConnection.swift (consultsSystem, TrustedRoots.verify), SystemTrust.swift; swurl/ARCHITECTURE.md -->

### Against curl, over many cases

M1 Max, macOS 27.3.1, Swift 6.4.4, other work running (load 7 to 20). swurl and brew's curl 8.24.0 in turn against a
local nginx with four workers, medians of 5 runs (TLS uploads: 9). Wall and CPU time in ms; wall time includes launching
the program, and CPU is user and system time, to 10 ms. These runs are from before TLS downloads came in batches (below),
which halved the cycles of the large ones.

| | wall: swurl | wall: curl | CPU: swurl | CPU: curl |
|---|--:|--:|--:|--:|
| **HTTP/1.1**, 100 MB | 30 | 30 | 10 | 20 |
| 4 × 100 MB, `-Z` | 80 | 90 | 40 | 60 |
| 2,000 × 13 bytes | 120 | 270 | 20 | 120 |
| the same, `-Z` | 40 | 110 | 40 | 80 |
| 200 × 500 KB, `-Z` | 30 | 40 | 20 | 30 |
| 100 MB up | 40 | 60 | 10 | 30 |
| **HTTP/1.1, TLS**, 100 MB | 90 | 100 | 50 | 80 |
| 4 × 100 MB, `-Z` (least) | 295 (114) | 259 (178) | 170 (100) | 210 (160) |
| 2,000 × 13 bytes | 120 | 290 | 20 | 130 |
| the same, `-Z` | 40 | 160 | 50 | 110 |
| 200 × 500 KB, `-Z` | 50 | 100 | 50 | 80 |
| 100 MB up | 78 | 114 | 30 | 100 |
| 20 × 10 MB up, `-Z` | 138 | 210 | 70 | 190 |
| **HTTP/2**, 100 MB | 90 | 100 | 50 | 70 |
| 4 × 100 MB, `-Z` | 340 | 340 | 190 | 260 |
| 2,000 × 13 bytes | 130 | 310 | 30 | 150 |
| the same, `-Z` | 60 | 80 | 30 | 70 |
| 200 × 500 KB, `-Z` | 110 | 110 | 60 | 100 |
| 100 MB up | 161 | 180 | 50 | 110 |
| 20 × 10 MB up, `-Z` | 156 | 244 | 90 | 230 |
| **HTTP/3**, 100 MB | 270 | 290 | 80 | 170 |
| 4 × 100 MB, `-Z` | 540 | 620 | 180 | 350 |
| 2,000 × 13 bytes | 990 | 1,990 | 70 | 330 |
| the same, `-Z` | 60 | 230 | 10 | 90 |
| 200 × 500 KB, `-Z` | 350 | 350 | 80 | 210 |
| 100 MB up | 980 | 6,110 | 70 | 880 |
| 20 × 10 MB up, `-Z` | 1,950 | 13,420 | 350 | 1,610 |
| **`--compressed`**, 100 MB of text over HTTP/1.1, gzip | 140 | 207 | 130 | 190 |
| the same, Brotli | 27 | 82 | 10 | 70 |
| the same, Zstandard | 40 | 53 | 30 | 40 |

One wall time is behind: 4 × 100 MB with `-Z` over HTTP/1.1 with TLS, 295 ms against 259 (the least: 114 against 178).
The record's explanation is that nginx's workers share new connections by chance, and swurl's, opened within 0.2 ms, end
up with one worker more often. Where the times are the same, nginx is what's waited for.

### In one process, against libcurl, URLSession, and AsyncHTTPClient

M1 Max (8 performance, 2 efficiency cores), macOS 27.3.1, Swift 6.4.4, load 4 to 9, against nginx on the same Mac. Each
cell is a median, CPU time (user and system, all threads) then wall time, in ms for the whole of a row's requests. In an
"at a time" row each client's figure is the better by CPU of its two ways (swurl: threads or one loop; libcurl: threads
or `curl_multi`), and AsyncHTTPClient's is the better of its two transports, its POSIX one in nearly every row. libcurl
is brew's. A blank is a row that client wasn't run for. This run too is from before TLS downloads came in batches.

Bold marks the least CPU time in a row, and only that; wall time isn't bolded.

| | swurl | libcurl (brew) | URLSession | AsyncHTTPClient |
|---|--:|--:|--:|--:|
| HTTP/1.1 GET 13 B ×1,000 | **9.5, 49.6** | 22.0, 82.2 | 230, 264 | 63.8, 102 |
| HTTP/1.1 GET 2 KB of JSON ×1,000 | **9.6, 50.3** | 24.7, 84.0 | 238, 283 | 66.4, 105 |
| HTTP/1.1 POST 1 KB ×1,000 | **10.4, 27.1** | 21.4, 56.1 | 309, 307 | 73.0, 87.5 |
| HTTP/1.1 GET 13 B, new connections ×100 | **5.4, 15.0** | 7.8, 21.8 | 58.4, 70.7 | 15.3, 23.8 |
| HTTP/1.1 GET 13 B, 16 at a time ×1,600 | **20.9, 26.1** | 25.9, 53.1 | 364, 174 | 144, 32.0 |
| HTTP/1.1 GET 100 MB | **6.8, 13.6** | 7.4, 13.1 | 22.8, 20.9 | 14.8, 18.0 |
| HTTP/1.1 GET 100 MB, chunked | **21.7, 83.2** | 23.7, 73.0 | 110, 101 | 36.5, 80.7 |
| HTTP/1.1 GET 100 MB, gzip | **130, 130** | 183, 184 | 138, 139 | 312, 312 |
| HTTP/1.1 POST 100 MB | **16.9, 17.1** | 22.5, 23.2 | 18.5, 15.4 | **17.1, 17.2** |
| HTTP/1.1, TLS, GET 13 B ×1,000 | **9.9, 48.6** | 26.2, 85.4 | 244, 294 | 65.7, 107 |
| HTTP/1.1, TLS, GET 13 B, new connections ×100 | **25.4, 62.1** | 69.8, 128 | 214, 351 | 66.8, 133 |
| HTTP/1.1, TLS, GET 100 MB | **33.2, 66.3** | 46.4, 68.4 | 74.8, 67.8 | 63.5, 65.0 |
| HTTP/1.1, TLS, POST 100 MB | **20.3, 50.2** | 83.1, 84.2 | 47.7, 64.5 | 30.3, 66.4 |
| HTTP/2 GET 13 B ×1,000 | **11.9, 52.0** | 34.5, 97.6 | 241, 282 | 85.8, 124 |
| HTTP/2 GET 13 B, new connections ×100 | **32.6, 75.0** | 76.3, 141 |  |  |
| HTTP/2 GET 2 KB of JSON ×1,000 | **13.8, 62.1** | 38.0, 111 | 259, 341 | 99.7, 148 |
| HTTP/2 GET 10 KB ×1,000 | **15.3, 61.3** | 37.1, 104 | 253, 303 | 114, 152 |
| HTTP/2 GET 100 KB ×200 | **8.5, 25.9** | 14.3, 36.0 | 59.1, 80.2 | 40.8, 57.3 |
| HTTP/2 GET 500 KB ×100 | **18.5, 39.6** | 26.8, 45.6 | 62.2, 70.1 | 56.0, 60.0 |
| HTTP/2 POST 1 KB ×200 | **5.2, 17.0** | 9.9, 25.1 | 71.8, 78.0 | 24.9, 34.1 |
| HTTP/2 GET 13 B, 16 at a time ×1,600 | **19.8, 36.6** | 32.8, 33.3 | 291, 156 | 137, 56.5 |
| HTTP/2 GET 13 B, 100 at a time ×2,000 | **24.6, 42.9** | 39.5, 39.8 | 343, 195 | 159, 68.3 |
| HTTP/2 GET 2 KB of JSON, 16 at a time ×1,600 | **22.9, 36.9** | 36.1, 36.2 | 312, 159 | 141, 64.4 |
| HTTP/2 GET 2 KB of JSON, 100 at a time ×2,000 | **27.4, 46.0** | 44.3, 44.6 | 392, 207 | 168, 76.5 |
| HTTP/2 GET 10 KB, 16 at a time ×1,600 | **23.4, 38.9** | 38.2, 39.5 | 308, 166 | 147, 69.9 |
| HTTP/2 GET 100 KB, 16 at a time ×320 | **15.7, 31.0** | 25.8, 30.5 | 87.3, 46.1 | 58.9, 38.1 |
| HTTP/2 GET 500 KB, 16 at a time ×160 | **32.2, 60.9** | 43.8, 52.6 | 103, 72.5 | 80.6, 63.5 |
| HTTP/2 GET 13 B under 30 fields ×1,000 | **17.9, 63.0** | 52.4, 119 | 332, 420 | 106, 144 |
| HTTP/2 GET 13 B under 30 fields, 16 at a time ×1,600 | **29.6, 39.5** | 51.2, 52.1 | 429, 249 | 162, 93.1 |
| HTTP/2 POST 1 KB, 16 at a time ×1,600 | **19.6, 35.1** | 47.0, 47.6 | 430, 209 | 177, 102 |
| HTTP/2 POST 100 KB, 16 at a time ×320 | **12.1, 20.1** | 32.1, 33.6 | 110, 61.0 | 46.3, 32.2 |
| HTTP/2 GET 13 B, new connections by the server's doing ×100 | **34.7, 104** | 85.3, 187 | 255, 406 | 84.1, 194 |
| HTTP/2 GET 100 MB | **37.8, 73.4** | 51.5, 71.8 | 96.3, 86.0 | 78.2, 76.3 |
| HTTP/2 POST 20 MB | **4.7, 9.0** | 17.7, 21.3 | 13.4, 15.2 | 5.9, 12.9 |
| HTTP/3 GET 13 B ×1,000 | **26.3, 404** | 76.7, 634 | 445, 1,001 |  |
| HTTP/3 GET 13 B, new connections ×100 | **110, 912** | 190, 1,079 |  |  |
| HTTP/3 GET 2 KB of JSON ×1,000 | **29.9, 429** | 80.2, 650 | 461, 977 |  |
| HTTP/3 GET 10 KB ×1,000 | **47.7, 737** | 85.2, 715 | 560, 1,157 |  |
| HTTP/3 GET 100 KB ×200 | **22.0, 250** | **22.5, 192** | 110, 275 |  |
| HTTP/3 GET 500 KB ×100 | **20.4, 85.8** | 34.1, 173 | 99.9, 219 |  |
| HTTP/3 POST 1 KB ×200 | **8.3, 57.5** | 14.0, 62.1 | 123, 271 |  |
| HTTP/3 GET 13 B, 16 at a time ×1,600 | **7.7, 66.7** | 53.5, 225 | 454, 255 |  |
| HTTP/3 GET 13 B, 100 at a time ×2,000 | **9.7, 48.1** | 160, 505 | 545, 526 |  |
| HTTP/3 GET 2 KB of JSON, 16 at a time ×1,600 | **12.0, 105** | 37.9, 370 | 485, 393 |  |
| HTTP/3 GET 2 KB of JSON, 100 at a time ×2,000 | **13.9, 51.6** | 53.2, 122 | 555, 458 |  |
| HTTP/3 GET 10 KB, 16 at a time ×1,600 | **19.9, 108** | 38.7, 604 | 512, 551 |  |
| HTTP/3 GET 10 KB, 100 at a time ×2,000 | **19.1, 66.1** | 110, 442 | 571, 649 |  |
| HTTP/3 GET 100 KB, 16 at a time ×320 | **14.1, 66.0** | 21.7, 95.1 | 127, 157 |  |
| HTTP/3 GET 500 KB, 16 at a time ×160 | **27.3, 83.5** | 46.1, 71.1 | 143, 270 |  |
| HTTP/3 POST 1 KB, 16 at a time ×1,600 | **30.9, 660** | 72.2, 747 | 638, 360 |  |
| HTTP/3 POST 100 KB, 16 at a time ×320 | **34.6, 774** | 128, 4,106 | 170, 855 |  |
| HTTP/3 GET 100 MB | **33.3, 169** | 58.7, 354 | 95.9, 192 |  |
| HTTP/3 POST 20 MB | **10.9, 507** | 80.2, 3,968 | 21.8, 502 |  |

swurl's CPU time is the least in every row, with two ties: 100 MB up over HTTP/1.1, where nothing is encrypted, and 100
KB × 200 over HTTP/3, where swurl took 0.98 of libcurl's here and 0.26 to 0.78 in three other runs.

Its wall time isn't the least in every row. Another client's is lower in 16 of them. The largest gaps in proportion: a 1 KB POST over
HTTP/3, 16 at a time, 660 ms against URLSession's 360; 100 KB × 200 over HTTP/3, 250 against libcurl's 192; 500 KB over
HTTP/2 and over HTTP/3, 16 at a time, 60.9 against libcurl's 52.6 and 83.5 against 71.1; and a chunked 100 MB over
HTTP/1.1, 83.2 against libcurl's 73.0. The rest are smaller: 100 MB over HTTP/1.1 down (13.6 against 13.1) and up (17.1
against 15.4), over TLS down (66.3 against 65.0) and over HTTP/2 down (73.4 against 71.8); most of the small and 100 KB
GETs over HTTP/2 with many at a time (the widest, 36.6 against 33.3); 10 KB × 1,000 over HTTP/3 (737 against 715); and
20 MB up over HTTP/3 (507 against 502).

The explanations recorded with the run are these. Wall time is least or level where swurl isn't waiting for nginx. Short
requests over HTTP/3 vary by a factor of two from run to run in every client: what such a row measures on loopback is
how soon macOS wakes the other process, five or six times for 100 KB (a trace of every packet showed no window ever
full, and waiting for bursts or not changed nothing). Small HTTP/3 uploads take 0.44 ms each at any width, for curl too,
which is one connection's worth of nginx's proxying; URLSession opens two. Not every row listed above has a cause of its
own measured.

As whole programs, taking turns with curl in a separate run, swurl is ahead in two of the rows where it's behind here
(medians, wall time): a chunked 100 MB takes 88 ms to curl's 95, and 160 × 500 KB over HTTP/3, 16 at a time, 338 to 415.
With 600 of them it's 592 to 1,278.

### Making uploads and downloads cheaper

These were done on an M1 Max, and their figures are before and after each change. They're earlier runs; the current comparison is above.

- **The caller's bytes are sealed where they are** (HTTP/2), as above.
- **Batches of records grow, and only while the socket keeps up.** An upload starts at 128 KB a `send` and grows to 512 KB
  once the socket has taken a full batch whole, then goes back to 64 KB, since the connection may be kept for long. A slow
  server gets no larger batches: they'd be sealed long before they're sent, and counted as uploaded. What the socket took
  part of goes out before more is sealed, so nothing is moved to make room. To a server that reads 30 MB slowly, peak
  memory is 2.9 MB.
- **64 KB of ciphertext a read** instead of 32 takes 4–8% less CPU time for large downloads; 128 to 512 KB take no less on
  their own. Larger buffers pay once swurl waits for them to fill (below).
- **A file is read into the buffer it's sent from**, 128 KB at a time, instead of into an array and then copied. A 100 MB
  file over TLS takes 120 M cycles, not 166 M, and 398 M instructions, not 455 M (the faster AES-GCM is part of the cycles).
- **AES-GCM is most of the last step.** A 16 KB record sealed with AES-128-GCM takes 1.68 µs to BoringSSL's 2.38 µs
  (0.71), and a 128-byte group went from 63.9 cycles to 41 (BoringSSL's assembly: 49.1). Two things did it, neither in the
  assembly: `pmull` fused with the `eor` that overwrites its result, which makes four products a block cheaper than
  Karatsuba's three, and keeping the AES rounds interleaved with GHASH, which LLVM's scheduler had undone.

swurl before and after these changes, old and new in turn, two rounds, medians of CPU time and wall time in ms, M1 Max:

| | Before | After |
|---|---|---|
| HTTP/2, 20 MB up | 7.3, 11.3 | **4.7**, 10.3 |
| TLS, 100 MB up | 38.5, 72.1 | **25.9**, 69.8 |
| TLS, 100 MB down | 52.5, 88.7 | **46.9**, 90.6 |
| HTTP/2, 100 MB down | 50.2, 83.7 | **44.1**, 82.8 |
| HTTP/1.1, 100 MB up | 18.6, 20.1 | 19.3, 20.8 |
| HTTP/1.1, 100 MB down | 8.6, 19.6 | 8.9, 19.9 |
| HTTP/3, 20 MB up | 16.3, 37.7 | 15.0, 37.4 |
| HTTP/3, 100 MB down | 62.6, 120 | 59.0, 118 |
| 1,000 × 13 bytes, HTTP/2 | 14.4, 55.8 | 13.9, 55.2 |

Wall time over TLS hardly moves: swurl works for less than half of it, and the rest is probably nginx, whose time wasn't
measured.

Before these changes swurl took more CPU time than AsyncHTTPClient on NIO's sockets for both encrypted uploads (the
least of the rounds: 6.8 ms to 5.6 over HTTP/2 and 32.6 to 29.9 over TLS), and after them less (3.7 to 5.6 and 20.9 to
29.9, in the same run of five rounds, M1 Max, load 4 and up).

**What's left is the kernel's.** `sendto` is 40% of an HTTP/2 upload, and `recvfrom` was 53% of a download over TCP before
downloads came in batches. (QUIC receives with `recvmsg_x`.) `SO_SNDBUF` is left
alone, since setting it turns the kernel's own tuning off. For HTTP/1.1 without TLS, a C loop over 90 combinations of send
size, buffer options, and blocking or not had medians of 17–24 ms for 100 MB up: there was nothing to save.

### TLS downloads in batches

A fast server's bytes used to wake swurl for every 20 KB or so, and each time cost a receive and a wait. Over TLS it now
waits until more have come, as it already did for QUIC's datagrams.

- **The wait is given a time, not a size.** It's for what comes in a millisecond at the rate bytes have been coming,
  rounded down to a power of two between 8 and 192 KB. Below about 8 MB/s that isn't worth a wait, and every receive is as
  it was.
- **A wrong guess can't hang it.** `kevent` with `NOTE_LOWAT` takes a time limit, 2 ms here, so a mistake about what's
  still to come costs that much. `SO_RCVLOWAT` has no time limit and stays on the socket for every wait after.
- **The limit is learned.** `SO_RCVBUF` doesn't say what a socket will hold: one that reported 408,300 bytes stopped its
  sender at 131,072. So the most asked for starts at 64 KB, halves after a wait that ran out, and doubles after eight that
  didn't.
- **It waits only for bytes that are sure to come:** the rest of a body whose length is known, or any body once 1 MB of it
  has arrived. It doesn't while the request's own body is going out, with `--limit-rate`, or through a tunnel or an
  `https` proxy. Without TLS the receive is nearly all the work, and larger ones took about 10% more.
- **The buffers grow with it,** from 64 to 256 KB for downloads over 1 MB, and go back when the connection is idle. The
  larger buffer alone gains almost nothing.

M1 Max, macOS 27.3.1, Swift 6.4.4, the whole program before and after in turn, against a local nginx: the least
instructions and cycles of 5 runs (`-Z`: 15), the median wall time (which varies by 20% and more), and the largest peak
memory. The figures include the other changes of this section and the next.

| Large downloads, before → after | M instructions | M cycles | Wall, ms | Peak memory, MiB |
|---|--:|--:|--:|--:|
| 1 GB, HTTP/1.1 with TLS | 4,058 → **3,031** | 1,510 → **671** | 970 → 860 | 2.7 → 3.2 |
| 1 GB, HTTP/2 | 4,317 → **3,157** | 1,605 → **704** | 1,070 → 970 | 2.8 → 3.3 |
| 100 MB, HTTP/2 | 481 → **362** | 184 → **92** | 120 → 100 | 2.8 → 3.3 |
| 100 MB in chunks, HTTP/1.1 with TLS | 469 → **354** | 163 → **85** | 130 → 120 | 2.6 → 3.2 |
| 8 × 100 MB, `-Z`, HTTP/2 | 3,467 → **2,533** | 1,078 → **543** | 760 → 670 | 2.9 → 3.3 |
| 8 × 100 MB, `-Z`, HTTP/1.1 with TLS | 2,641 → **2,367** | 677 → **530** | 470 → 410 | 4.3 → 8.1 |
| 100 × 500 KB, HTTP/2 | 263 → **232** | 84 → **65** | 50 → 50 | 2.8 → 2.8 |
<!-- src: swurl/RESULTS.md "2026-12-24: TLS downloads in batches, and less work a request", first table; swurl/Sources/SwurlCore/ReceiveBatching.swift -->

With `-Z` over HTTP/1.1 each of the 8 connections has its own buffers, which is the memory in that row.

**Slower links gain more.** On loopback the client is seldom idle. At 40 to 400 MB/s it woke for nearly every segment, and
now it uses a quarter to two fifths of the cycles. A second's worth of bytes over HTTP/2 (1 GB in the last row), through a
relay that paces them, on the same machine. The last two rows were measured with waits half as long as they are now.

| HTTP/2 at a paced speed, before → after | M cycles | Context switches | Wall, s |
|---|--:|--:|--:|
| 3 MB/s | 86 → 84 | 2,080 → 2,080 | 1.01 → 1.01 |
| 12 MB/s (100 Mbit/s) | 159 → **108** | 8,304 → 3,867 | 1.01 → 1.01 |
| 40 MB/s | 236 → **78** | 11,248 → 8 | 1.01 → 1.01 |
| 110 MB/s (1 Gbit/s) | 315 → **129** | 10,908 → 5 | 1.01 → 1.01 |
| 400 MB/s | 1,326 → **331** | 28,769 → 7 | 1.13 → 1.01 |
| 1,200 MB/s | 2,880 → **810** | 57,415 → 6 | 2.26 → 1.71 |
<!-- src: swurl/RESULTS.md "2026-12-24: TLS downloads in batches, and less work a request", "On links slower than loopback" -->

### Less work for a small request

- **A head is written out as text only for whoever shows it.** HTTP/2 and HTTP/3 heads arrive as fields, and swurl used to
  write each out as HTTP/1.1 text even when nothing would print it. Its size is still counted, for the limit.
- **An ordinary reference in place of a weak one,** between an upload's body and its transfer, with the cycle broken where
  the body is dropped. The weak one cost a small upload 2% of its instructions.
- **Files are written when they'd change.** curl writes the files of `-c`, `--hsts`, and `--alt-svc` after every
  transfer, so that a command cut short has kept what it learned, and swurl did the same. Writing one and giving it its
  name took 30 times the instructions of a small request. swurl still looks after each transfer, but writes only the first
  time, when the contents would differ, or when someone else has changed or removed the file. What isn't a regular file is
  written every time, since someone may be reading it.

The same run as the downloads above:

| Small requests, before → after | M instructions | M cycles |
|---|--:|--:|
| 1,000 × 13 bytes, HTTP/1.1 without TLS | 133 → 131 | 59 → 57 |
| 1,000 × 13 bytes, HTTP/2 | 160 → 155 | 69 → 69 |
| 1,000 × 13 bytes under 30 fields, HTTP/2 | 226 → **205** | 87 → 83 |
| 1,000 × 13 bytes, HTTP/3 | 165 → 159 | 93 → 97 |
| 1,000 × 13 bytes, `-Z`, HTTP/3 | 140 → **130** | 49 → 44 |
| 1,000 × 1 KB up, `-Z`, HTTP/2 | 148 → **140** | 55 → 53 |
| 300 requests with `-c`, no cookies | 774 → **90** | 226 → **37** |
| 300 requests with `-c`, another cookie each time | 809 → 812 | 236 → 239 |
| 300 requests with `--hsts` | 798 → **108** | 233 → **48** |
<!-- src: swurl/RESULTS.md "2026-12-24: TLS downloads in batches, and less work a request", first table and "Heads as text only for who shows them"; swurl/Sources/SwurlCore/KeptFile.swift, ParallelTransfer.swift -->

A cookie that changes with every request still costs a write each time. One small row got no better: 1,000 requests over
HTTP/3, one at a time, took 4% fewer instructions and 4% more cycles.

**Short records.** A small request's TLS records are short, and AES-GCM has a quicker path for short messages that works in
place. Sealing from one buffer into another now copies up to 64 bytes first and takes that path, and opening does under 128.
Nanoseconds a record, p50, M1 Max:

| Record, bytes | Seal, AES-128 | Seal, AES-256 | Open, AES-128 | Open, AES-256 |
|---|--:|--:|--:|--:|
| 16 | 42.4 → **33.7** | 48.5 → **35.8** | 57.3 → **49.5** | 57.5 → **50.0** |
| 40 | 52.6 → **42.4** | 56.1 → **45.7** | 59.0 → **50.1** | 59.5 → **51.6** |
| 100 | 51.6 → 52.5 | 57.2 → 57.8 | 72.8 → **63.9** | 74.9 → **68.3** |
| 200 | 70.5 → 70.9 | 81.5 → 80.6 | 84.3 → 81.5 | 90.4 → 87.2 |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-24: short TLS records" -->

The runs weren't interleaved: opening 200 bytes, which didn't change, came out 3% faster. Sealing 100 and 200 bytes by way
of a copy took 3 to 5% more, so those are sealed as before.

### Many transfers at once

`-Z` used to be a thread for each transfer. It's one thread and one kqueue now. Each transfer is a state machine over the
same response reader and HTTP/2 state as the blocking client's, and the same code decides about redirects. Only making a
connection blocks (names, handshakes, certificates), so helper threads do that and wake the loop with an `EVFILT_USER`
event. That event is registered when the queue is made: when it was added later, a wake-up that came before it was lost.

Transfers to one HTTP/2 server share a connection, up to its limit of streams (and at most 100, curl's limit). Over TLS, a
transfer waits for a connection that's being made to the same server, in the hope of sharing it. Without TLS, curl waits
for the first transfer to learn whether a server has HTTP/2; swurl doesn't, and it remembers which servers have only
HTTP/1.1.

Over HTTP/3 a QUIC connection takes up to 100 streams. A turn of the loop reads datagrams, hands out events, settles what
ended, starts new requests, and then sends once, so acknowledgements leave with the requests. Requests past the server's
MAX_STREAMS wait for the connection, or go to another if it's lost.

**Certificates are checked side by side.** The helper threads used to check them one at a time, under the lock that covers
the roots. The lock now covers only reading the roots, and each check has its own copy of the verifier, whose arrays are
shared. With `-Z`, 600 new connections took a median of 0.25 s, not 0.44, on one local server, and 0.54, not 0.67, on
another, with a wide spread (0.10 to 0.89 s). To 16 hosts on the internet a handshake took 41 ms before and after: there the
network decides.
<!-- src: swurl/RESULTS.md "2026-12-24: TLS downloads in batches, and less work a request", "Certificates checked side by side" -->

This is an earlier run; the current comparison is in "In one process, against libcurl, URLSession, and AsyncHTTPClient".
It's kept for what one thread costs against a thread a transfer.

M1 Max, `LibraryBenchmarks` against a local nginx, each library in turn, while other work ran: judge by the instructions,
and the CPU times are the least of the rounds. HTTP/2 over TLS; CPU time in ms, then millions of instructions. The loop
and libcurl's multi interface put the requests on one connection. In the "threads" column each of swurl's blocking clients
has a connection of its own, and Dispatch's `concurrentPerform` runs no more of them at once than there are cores, so the
rows with 100 at once aren't 100 threads there.

| | swurl's loop | swurl's threads | libcurl (brew, multi) | AsyncHTTPClient (POSIX) |
|---|---|---|---|---|
| 1,600 × 13 bytes, 16 at once | **13.7, 92** | 25.2, 148 | 40.8, 275 | 102, 709 |
| 2,000 × 13 bytes, 100 at once | **14.0, 112** | 36.8, 185 | 51.9, 360 | 133, 834 |
| 1,600 × 2 KB, 16 at once | **22.3, 132** | 25.9, 172 | 40.1, 336 | 134, 812 |
| 2,000 × 2 KB, 100 at once | **24.2, 152** | 33.4, 213 | 47.9, 374 | 137, 984 |
| 1,600 × 10 KB, 16 at once | **23.3, 149** | 26.2, 187 | 40.0, 345 | 114, 860 |
| 320 × 100 KB, 16 at once | **18.2, 137** | 18.3, 154 | 24.4, 223 | 54.8, 415 |
| 160 × 500 KB, 16 at once | **37.8, 310** | 40.6, 311 | 51.9, 468 | 77.0, 705 |
| 1,600 × 13 bytes under 30 fields, 16 at once | **33.6, 222** | 33.8, 251 | 51.0, 506 | 280, 1,212 |
| 1,600 × 1 KB up, 16 at once | **17.3, 115** | 49.7, 265 | 33.5, 246 | 219, 1,032 |
| 320 × 100 KB up, 16 at once | **10.3, 130** | 17.5, 172 | 26.8, 256 | 39.6, 326 |

**Where it loses is wall time for large bodies.** 160 × 500 KB took the loop 58 ms and the threads 39 ms, because one
thread now opens every record. In CPU time and instructions the two are level there.

Whole programs against brew's curl with `-Z`, in millions of instructions, on the same M1 Max:

| | swurl | brew's curl |
|---|---|---|
| 1,000 × 2 KB | 206 | 511 |
| 1,000 × 13 bytes, 100 at once | 206 | 471 |
| 200 × 500 KB | 523 | 793 |
| HTTP/1.1 over ten connections | 220 | 544 |

**What it cost everything else** is 0.55 M instructions at launch and 8 K for each request on a kept connection.

**Rejected:** `@exclusivity(unchecked)` on the transfers' state. The checks were about 8% of samples, but under strict
memory safety every access would become `unsafe`.

### HTTP/3, one at a time and many

M1 Max (8 performance, 2 efficiency cores), macOS 27.3.1, Swift 6.4.4, `LibraryBenchmarks` against a local nginx while
other work ran: judge by the instructions. CPU time in ms, then millions of instructions. This is an earlier run, kept for before and after; the current comparison is in "In one process, against libcurl,
URLSession, and AsyncHTTPClient".

| One at a time | swurl before | swurl | libcurl (brew) | URLSession |
|---|--:|--:|--:|--:|
| 1,000 × 13 bytes | 20.2, 146 | **12.8, 93** | 33.3, 218 | 327, 1,919 |
| 1,000 × 2 KB | 22.5, 172 | **21.3, 152** | 43.6, 269 | 434, 2,089 |
| 1,000 × 10 KB | 32.1, 215 | **26.7, 190** | 53.6, 304 | 610, 2,094 |
| 200 × 100 KB | 15.6, 126 | **11.5, 106** | 22.7, 156 | 115, 554 |
| 100 × 500 KB | 33.3, 250 | **20.5, 200** | 38.4, 296 | 114, 578 |
| 100 MB down | 57.0, 478 | **39.3, 380** | 65.6, 559 | 117, 899 |
| 20 MB up | 15.5, 122 | **12.9, 110** | 68.9, 482 | 25.3, 181 |
| 100 new connections | 58.9, 328 | **62.4, 331** | 149, 1,039 |  |

The least wall time for 100 MB down was 106 ms (before 110; curl 112, URLSession 113), and for 20 MB up 60 ms (before 66;
curl 387, URLSession 145). The 13-byte row was measured with `StaysInPlace` (below) and the other rows before it. One row
got no better: 100 new connections went from 58.9 to 62.4 ms of CPU time.

**What did it:**

- **Datagrams in batches.** A system call for each datagram is most of QUIC's cost. `recvmsg_x` and `sendmsg_x` move several
  a call; 100 MB took 45,773 `recvfrom` calls and now takes 2,260 `recvmsg_x` calls. Batches start small and grow when one
  comes back full.
- **Fewer acknowledgements.** The client acknowledges a share of what arrives in a round trip (between every 2nd and every
  64th packet) instead of every second packet. Out-of-order packets are still acknowledged at once.
- **Waking for a batch.** While a body streams, the socket wakes the program only once about as many bytes are waiting as
  one acknowledgement covers (`NOTE_LOWAT`), or after as long as QUIC may hold the acknowledgement. For 160 × 500 KB,
  `kevent` went from 14,089 calls to 1,207.
- **No copy to ask a question.** Swift 6.4 calls a nonmutating method on a structure it could load whole with a copy of all
  of it on the stack, where the structure is a class's property, a `borrowing` parameter, or `self` in a mutating method. A
  QUIC connection is 7 KB, so each question to it, such as whether it had anything to send, was a 7 KB `memcpy`: 30% of a
  profile of `-Z`. A stored existential makes the type address-only, so it's passed by address. `StaysInPlace` in Bytes is
  that member; it took 1,000 small requests from 148 to 93 M instructions. It costs 40 bytes, a loss for a small structure.

**Rejected:** opening packets straight into the stream's ring, ending slow start early, and large batches from the start.

### HTTP/3 over a network with delay and loss

Three runs with different paths, so their figures don't compare with each other.

**Before and after the changes above**, on an M1 Max, through a relay that adds delay and a queue, 20 MB up, in seconds:

| Path | Before | Now | curl |
|---|--:|--:|--:|
| 100 ms | 3.2 | **1.5** | 9.8 |
| 40 ms | 1.7 | **0.8** | 5.0 |
| 40 ms at 100 Mbit/s | 3.9 | **2.1** | 6.7 |
| 100 ms at 200 Mbit/s | 3.4 | **1.9** | 10.6 |

In that run, with 0.1–1% of packets lost, results varied too much to rank.

**A second run, over delay and loss.** M1 Max,
macOS 27.3.1, Swift 6.4.4, other work running: a local nginx behind a relay of datagrams that adds delay (each way), a
bottleneck with a queue, and random loss, with the same loss seeds for both programs, against brew's curl 8.24.0
(ngtcp2).
Medians of 3 to 11 whole transfers, in ms, with the range in brackets where there is one.

| Path: delay each way, rate, queue, loss | Transfer | curl | swurl |
|---|---|--:|--:|
| 20 ms, 100 Mbit/s, 50 ms queue, no loss | 13 bytes | 95 | 93 |
|  | 500 KB down | 356 | 337 |
|  | 40 MB down | 3,695 | 3,676 |
|  | 100 × 10 KB, `-Z` | 441 | 423 |
|  | 5 MB up | 2,256 | **876** |
| the same, 3 ms of jitter | 5 MB up | 2,355 | **830** |
| 20 ms, 20 Mbit/s, 100 ms queue, no loss | 5 MB up | 2,743 | **2,333** |
| 10 ms, 500 Mbit/s, 20 ms queue, no loss | 20 MB up | 3,124 | **2,176** |
| 50 ms, 500 Mbit/s, 50 ms queue, no loss | 40 MB down | 5,193 | 4,933 |
|  | 20 MB up | 12,402 | **3,669** |
| 50 ms, 50 Mbit/s, 100 ms queue, 0.1% loss | 5 MB up | 6,969 | **1,852** |
| 20 ms, 100 Mbit/s, 50 ms queue, 0.5% loss | 5 MB up | 8,187 (7,012–10,126) | 9,272 (6,282–12,088) |
| 5 ms, unlimited, 1% loss | 5 MB up | 4,733 | 4,408 |
| 20 ms, 100 Mbit/s, 50 ms queue, 1% loss | 500 KB down | 2,394 (394–2,647) | 2,123 (397–2,704) |
|  | 100 × 10 KB, `-Z` | 3,402 | 2,626 |

From nginx, downloads and small requests are ties: its congestion control decides downloads. Uploads go by the client's,
and that's where swurl is ahead: HyStart++ leaves slow start late enough, and pacing keeps the queue from overflowing.

Loss changes that. At 0.1% the 5 MB upload is still a clear difference (1,852 ms against 6,969). At 0.5% and 1% this run
doesn't settle it: the two rows with ranges shown overlap, and at 0.5% swurl's median is the slower one (9,272 against
8,187). With much random loss both use CUBIC and are as slow as CUBIC is; only another algorithm, such as BBR, would
change that.

**The receive window.** nginx's congestion control doesn't fill a long path, so from it the server decides a download.
Caddy's (quic-go) does, and then the size of the client's receive window counts too. While a lost packet is sent again,
nothing after it can be read, so what arrives in that round trip and in the next waits in the window. With 8 MB for a
stream the server stood still for a whole round trip after its first loss. It's 24 MB now, 48 MB for the connection, and
taken only as it's needed.

40 MB down from Caddy through the same kind of relay, medians of 3 to 8, in ms (M1 Max).

| Path: delay each way, rate, queue, loss | curl | swurl, 8 MB | swurl, 24 MB |
|---|--:|--:|--:|
| 50 ms, 500 Mbit/s, 50 ms queue, no loss | 1,689 | 1,772 | **1,613** |
| 100 ms, 200 Mbit/s, 50 ms queue, no loss | 3,598 | 4,150 | **3,424** |
| 20 ms, 1,000 Mbit/s, 20 ms queue, no loss | 764 | 731 |  |
| 20 ms, 100 Mbit/s, 50 ms queue, no loss | 3,600 | 3,550 |  |
| 20 ms, 100 Mbit/s, 50 ms queue, 0.02% loss | 6,564 (4,047–14,539) |  | 4,663 (3,872–7,155) |

The 0.02% row's ranges overlap, so it doesn't settle anything. Two other ideas changed nothing that could be measured
and were taken out again: 256 acknowledged ranges instead of 32, and acknowledging a quiet moment's packets after a
sixteenth of a round trip instead of a quarter.

### Racing QUIC and TCP

With `--http3`, QUIC starts first. TCP starts when that fails, or after half of the happy-eyeballs delay. TCP that connects
wins if no server has answered over QUIC. An answer holds TCP back but doesn't win: anyone on the way can write a first
packet, and the rest of the handshake can be lost. So TCP's connection is kept, without TLS, until QUIC's handshake is
over, and used if that fails or isn't over a second after the first answer (less before a deadline). The patience counts
from the first answer: counted from the last, a peer repeating one datagram would hold TCP off for good. A certificate that
isn't trusted ends the race, since TCP leads to the same server. The decision is a value that's given the time, so its
cases are tests of microseconds.

Time to connect with `--http3`, M1 Max, over the internet, three runs each:

| | Before | After | brew's curl |
|---|---|---|---|
| github.com (UDP unanswered) | 0.34–0.37 s | 0.14 s | 0.14 s |
| nginx.org (UDP unanswered) | 0.32–0.55 s | 0.22–0.23 s | 0.22–0.23 s |
| www.cloudflare.com (answers) | 0.02–0.07 s | 0.02 s | 0.02 s |

The price: a host that refuses TCP and drops UDP now takes 3 s to fail, not 0.3, because QUIC gets the time for its first
packet to be repeated.

### Resumed TLS sessions and early data

A session ticket is filed under everything that makes a connection usable for another request, so one from a connection
made with `-k` is no use to one without. It's offered once. The store is in memory, for as long as the client. TLS 1.3
sessions are resumed, and so are TLS 1.2 ones, by ticket or session ID, if they used the extended master secret.
`--tls-earlydata` sends the request along with a resumed TLS 1.3 handshake, over TCP or in QUIC's 0-RTT packets.

**What may be sent early, and again.** Whoever records early data can send it to the server again, so only a `GET` or
`HEAD` request without a body goes that way (a custom method only if it's `GET`, `HEAD`, `OPTIONS`, or `TRACE`). If the
server rejects the early data, the request is sent after the handshake on the same connection, and a 425 (Too Early)
means it's made again without it.

Over TCP, the request moves to a new connection only when the server shows it couldn't read it (an older TLS version or an alert)
or chose another protocol than last time. A server that only hangs up may have acted on it, so the request isn't
repeated. Over HTTP/3 the early request goes only to the address the ticket came from, and it's made again without early
data if nothing is heard from there (an error says nobody is there, or, where there's another way to try, no answer
comes in time), or the server closes the connection during the handshake or asks for another QUIC version. A server may
have had it even then, which is why only requests safe to make twice go early. With `-Z`, a helper thread finishes the
handshake with the request along. Over TCP there's no early data behind an `https` proxy.

M1 Max, millions of instructions for each new connection with a 13-byte request, the whole program, against nginx: a full
handshake (`--no-sessionid`), a resumed one, and a resumed one with early data.

| | swurl | brew's curl | URLSession |
|---|--:|--:|--:|
| HTTP/1.1 | 2.2, **1.2**, 1.5 | 7.0, 5.8, 6.2 | 14.2, never resumed |
| HTTP/2 | 2.3, **1.3**, 1.6 | 7.2, 5.9, 6.5 | 15.0, never resumed |
| HTTP/3 | 3.2, **2.7** | 9.6, 8.0 | |

Early data costs instructions and saves a round trip. nginx resumed only every other HTTP/3 connection in this run, for
both programs, so that row's resumed figures are half full handshakes. It was measured before early data went over
HTTP/3.

A later run, with another build and method, so its figures don't compare with the table above. It adds resumed TLS 1.2
sessions, early data over HTTP/3, and early data with `-Z`. M1 Max, the least of 7 alternated rounds, load 4 to 6, a
release build: millions of instructions, then ms of CPU where given, for each new connection. "Before" is swurl without
these.

| New connection | swurl before | swurl | brew's curl |
|---|--:|--:|--:|
| TLS 1.2, full | 1.34, 0.15 | 1.35, 0.15 | 5.76, 0.70 |
| TLS 1.2, a ticket | 1.35, 0.15 | **0.53, 0.10** | 5.75, 0.65 |
| TLS 1.2, a session ID | 1.35, 0.15 | **0.53, 0.10** | 4.20, 0.55 |
| HTTP/3, full | 1.70, 0.45 | 1.71, 0.45 | 6.55, 1.21 |
| HTTP/3, resumed | 1.22, 0.40 | 1.23, 0.40 | 5.85, 1.11 |
| HTTP/3, early | not early | 1.41, 0.40 | 6.29, 1.16 |
| HTTP/1.1, early, `-Z` | not early | 1.28 | 5.28 |
| HTTP/3, early, `-Z` | not early | 1.66 | 5.98 |

What early data and resumption are for, through a relay that adds 20 ms to a round trip: the median time of a request,
in ms.

| Request, 20 ms added to a round trip | swurl before | swurl | brew's curl |
|---|--:|--:|--:|
| HTTP/3, early | 58 | 32 | **27** |
| HTTP/1.1, early, `-Z` | 60 | 31 | **27** |
| HTTP/3, early, `-Z` | 62 | 31 | 31 |
| TLS 1.2, resumed | 88 | **60** | 89 |

**curl is still faster in two of the early-data rows**, 27 ms against swurl's 32 over HTTP/3 and against 31 over
HTTP/1.1 with `-Z`. Early data also costs instructions: over HTTP/3, 1.41 M against 1.23 M resumed without it.

About one request in three isn't early, for curl too: nginx gives two tickets for a full handshake, and each is used
once. curl resumed nothing with that TLS 1.2 server's tickets.

### Through a proxy that speaks HTTP/2

With `--proxy-http2`, swurl offers an `https` proxy HTTP/2. Unless the proxy chooses another protocol, the way to the
server is a `CONNECT` stream (RFC 9113 §8.5), one tunnel to a connection, as curl has it. The server's bytes, its TLS included, are
that stream's DATA, inside the TLS with the proxy. The tunnel stands in for `recv` and `send`, `errno` included, so the
code above it doesn't know it's there. One difference shows: a shut flow-control window looks like a full socket, but
only something received opens it.

M1 Max, macOS 27.3.1, Swift 6.4.4, other work running, one run each, through a proxy written in Node (nghttp2):

| Through `--proxy-http2` | brew's curl | swurl |
|---|--:|--:|
| 1 GB down, HTTP/2 within, CPU time | 1.02 s | 0.75 s |
| Peak memory of that | 15.5 MB | 3.6 MB |
| 100 MB up, HTTP/1.1 within, CPU time | 0.20 s | 0.12 s |
| 1,000 small requests, instructions | 745 M | 245 M |

Transfers without such a proxy cost what they did, within 0.6% in instructions (small requests over HTTP/1.1 and HTTP/2,
100 MB over TLS, and `-Z`).

### Revocation lists

`--crlfile` takes a file of revocation lists, and every certificate but the root's must have one. `--cert-status` checks
the OCSP response the server sends with its certificate. Lists are read with the roots and kept as they are, decoded
from PEM. Nothing is indexed: each question passes over a list's entries where they are, once, after the list's
signature has been checked, since checking the signature costs more than one pass over a million entries.

M1 Max, macOS 27.3.1, Swift 6.4.4, load up to 48, so judge by the instructions and memory. One request with `--crlfile`,
the large lists holding a million revoked certificates:

| | brew's curl | swurl |
|---|--:|--:|
| 47 MB list | 0.54 s, 7,335 M instructions, 417 MB | 0.06 s, 562 M, 90 MB |
| 66 MB list, with reasons | 2.25 s, 15,083 M, 670 MB | 0.08 s, 737 M, 123 MB |
| A small list | 120.6 M instructions | 60.4 M |
| `--cert-status` | 119.9 M instructions | 60.5 M |

Of the 47 MB list's time, decoding PEM is 16.8 ms, the signature 15.0 ms, and a look-up 9.7 ms. The signature is checked
again for each new connection that's shown a certificate (a resumed session shows none). With `--cert-status`, sessions
aren't resumed, so every connection asks anew. Without either option nothing changed (an HTTPS request, 59.1 to 59.0 M
instructions).

### Files of thousands of URLs

`-K` reads options from a file, here a `url` line, or `url` and `output` lines, for each request of 13 bytes over HTTP/1.1.
M1 Max, millions of instructions for the whole program, the least of three:

| | Before | Now | brew's curl |
|---|--:|--:|--:|
| 1,000 URLs | 917 | **185** | 417 |
| 2,000 URLs | 3,192 | **313** | 722 |
| 1,000 URLs, each with `output` | 2,226 | **199** | 562 |
| 2,000 URLs, each with `output` | 8,368 | **338** | 1,011 |
| 2,000 URLs, `-Z` | 3,197 | **332** | 481 |

It was quadratic: for every value of a repeated option, swift-argument-parser copies the set of the places of the values
before it. swurl now takes the URLs, `-o`s, and `-T`s out of the arguments before the parser sees them. Other options that
repeat, `-H` and `-d` among them, still go through it. About 55 M of each figure is the launch.
That is more than with the swift-argument-parser branch swurl is written for, which wasn't on this Mac: the stand-in used in
its place defines every option on each launch.

### What the options cost each transfer

M1 Max, millions of instructions for the whole program, 5,000 requests of 13 bytes against a local nginx, the least of
three. About 55 M of each figure is the launch. These runs came after the changes above, so their first column doesn't
continue those tables.

| | Before | Options shared | And read once | Per request, launch left out |
|---|--:|--:|--:|--:|
| HTTP/1.1 | 633 | 583 | **459** | 116 K → 81 K |
| HTTP/2 | 748 | 691 | **575** | 139 K → 104 K |
| HTTP/3 | 771 | 712 | **600** | 143 K → 109 K |
| HTTP/1.1, `-Z` | 689 | 600 | **486** | 127 K → 86 K |
| HTTP/2, `-Z` | 904 | 857 | **535** | 170 K → 96 K |
| HTTP/3, `-Z` | 654 | 569 | **448** | 120 K → 79 K |

- **`TransferOptions` was copied five times a transfer:** some 40 arrays and references in over 1 KB, retained and released
  each time. swurl's `@Shared` property wrapper now holds the large parts in objects that copies share until one is changed,
  and comparing two connections' TLS options is mostly comparing two addresses.
- **An `@Option` is slow to read:** a call through swift-argument-parser's generic code, and here and there a copy of all
  3.5 KB of the command line. `Session.Manners` reads what each transfer needs once.
- **`-Z` listed and sorted every stream after each read** of an HTTP/2 connection, to pace those held to a speed. It does so
  only when some are.

What takes most of the time now is `send` and `recv`.

### Whole programs, on an M3 Ultra

This section and the next are from an M3 Ultra. They were measured before the changes to uploads, AES-GCM, and HTTP/3
described above, and haven't been run again there.

M3 Ultra, loopback against nginx, programs taking turns, the least of 5 rounds (25 for 13 bytes). Wall and CPU time in
seconds; a dash is what a tool can't do.

| | swurl | macOS's curl | brew's curl | wget | xh | nscurl |
|---|---|---|---|---|---|---|
| HTTP/1.1, 1 GB to `/dev/null` | **0.15**, 0.07 | 0.17, 0.12 | 0.17, 0.12 | 0.16, 0.09 | 0.17, 0.17 | 0.18, 0.26 |
| HTTP/1.1, 1 GB into a pipe | 0.19, 0.12 | 0.21, 0.16 | 0.22, 0.16 | **0.16**, 0.13 | 0.19, 0.20 | 0.22, 0.15 |
| HTTP/1.1, 1 GB uploaded | 0.16, 0.15 | 0.52, 0.33 | 0.28, 0.28 | 0.56, 0.55 | 1.22, 1.66 | **0.15**, 0.19 |
| TLS, 1 GB to `/dev/null` | **0.61**, 0.43 | 2.34, 2.33 | 0.64, 0.53 | 0.64, 0.57 | 0.66, 0.71 | 0.68, 0.86 |
| TLS, 1 GB uploaded | **0.48**, 0.39 | 3.52, 3.32 | 0.68, 0.66 | 0.87, 0.86 | 1.25, 1.75 | 0.51, 0.38 |
| HTTP/2, 1 GB to `/dev/null` | **0.65**, 0.46 | 2.42, 2.41 | 0.69, 0.58 | – | 0.70, 1.01 | 0.70, 0.84 |
| HTTP/2, 20 MB uploaded | **0.02**, 0.00 | 0.08, 0.06 | 0.03, 0.02 | – | 0.05, 0.05 | 0.03, 0.02 |
| HTTP/3, 1 GB to `/dev/null` | **1.15**, 0.77 | – | 1.21, 0.85 | – | – | 1.23, 1.56 |
| HTTP/3, 20 MB uploaded | **0.04**, 0.01 | – | 0.08, 0.05 | – | – | 0.05, 0.02 |

Where swurl isn't first: wget is faster into a pipe, though with 15% more instructions, and level to a file with TLS and
with gzip; nscurl uploads without TLS as fast, with 8% fewer instructions (and can't be given a root certificate, so with
TLS it runs unchecked); xh is level to a file. A gigabyte to nowhere takes as long as nginx does. The HTTP/3 uploads gain
from 9,216-byte datagrams on loopback; with 1,452, as on a real network, swurl and curl send the same number, and swurl
takes 0.06–0.07 s of system time to curl's 0.04 s, its `send` calls spread out where ngtcp2's come in bursts.

A small request is mostly launching. On the same machine `swurl -s` for 13 bytes takes 42.3 M instructions to
`/usr/bin/curl`'s 44.0 M, down from 45.5 M.

### In one process, on an M3 Ultra

M3 Ultra, the same servers, so the server's work isn't in the CPU figures. libcurl is macOS's (LibreSSL) and brew's 8.24.0
(OpenSSL); AsyncHTTPClient is 1.37.1, as it comes on macOS (Network.framework) and on NIO's own sockets. Everyone checks
the certificate, and large bodies are counted as they arrive. Milliseconds of wall time, medians of two runs; ×1000 makes a
row's milliseconds microseconds a request.

| | swurl | libcurl (macOS) | libcurl (brew) | URLSession | AsyncHTTPClient | … on NIO's sockets |
|---|---|---|---|---|---|---|
| HTTP/1.1, GET 13 B ×1000 | **38** | 81 | 68–69 | 199–208 | 89–90 | 74 |
| HTTP/1.1, GET 100 MB | 14–15 | **13–14** | **13–18** | 14–17 | 172–173 | 14–17 |
| HTTP/1.1, GET 100 MB, gzip | 100–103 | 139–145 | 139 | **98–99** | 391–392 | 255–267 |
| HTTP/1.1, POST 100 MB | 16 | 44–45 | 22–24 | **13** | 18 | 15 |
| TLS, GET 13 B ×1000 | **40–41** | 87 | 68 | 207–215 | 102–103 | 75–76 |
| TLS, GET 100 MB | **60–61** | 228–230 | 62 | 64–67 | 177–178 | **60** |
| TLS, POST 100 MB | **46–49** | 334–338 | 60 | 47–48 | 49–52 | 59–60 |
| TLS, GET 13 B, new connections ×100 | **45–47** | 78–79 | 83–89 | 250–268 | 199–228 | 88–91 |
| HTTP/2, GET 13 B ×1000 | **43** | 102–105 | 82–84 | 215–228 | 117 | 91 |
| HTTP/2, GET 100 MB | 64 | 226–234 | 65–66 | 68–70 | 262–265 | **63–64** |
| HTTP/2, POST 20 MB | 12 | 71–72 | 18 | 14 | **11–12** | **11–12** |
| HTTP/3, GET 13 B ×1000 | **49** | – | 84–85 | 239–257 | – | – |
| HTTP/3, GET 100 MB | **94** | – | 98–99 | 97–100 | – | – |
| HTTP/3, POST 20 MB | 33 | – | 64–65 | **30** | – | – |

CPU time in milliseconds (all the process's threads) and mallocs, from the same runs:

| | swurl | libcurl (brew) | URLSession | AsyncHTTPClient on NIO's sockets |
|---|---|---|---|---|
| HTTP/1.1, GET 13 B ×1000 | 8.4 · 0 | 20 · 32,000 | 203 · 409,000 | 53 · 59,000 |
| TLS, GET 100 MB | 44 · 0 | 51 · 6,437 | 83 · 87,000 | 70 · 15,000 |
| TLS, POST 100 MB | 31 · 1 | 59 · 19,000 | 32 · 6,467 | 27 · 6,479 |
| HTTP/2, GET 13 B ×1000 | 12 · 1,000 | 30 · 68,000 | 216 · 398,000 | 69 · 100,000 |
| HTTP/2, POST 20 MB | 7.7 · 1 | 14 · 4,864 | 11 · 9,487 | 5.0 · 1,418 |
| HTTP/3, GET 13 B ×1000 | 19 · 4,001 | 35 · 59,000 | 239 · 481,000 | – |

- **Small requests are where swurl is furthest ahead**: 38–49 µs on a kept connection by every protocol, against 68–85 for
  the better libcurl, 74–91 for AsyncHTTPClient's better half, and 199–257 for URLSession.
- **Large downloads are ties** in time between swurl, brew's libcurl, URLSession, and NIO's sockets: the server sets the
  pace. swurl uses the least CPU time for all of them but gzip, where URLSession is level.
- **Behind in uploads from memory** in this run: plain POST (16 ms to URLSession's 13 and NIO's 15), 20 MB over HTTP/3 (33
  to 30), and over HTTP/2, level in time, 7.7 ms of CPU to NIO's 5.0. With TLS, NIO used less CPU time (27 to 31). A later
  run on an M1 Max is above, under "In one process, against libcurl, URLSession, and AsyncHTTPClient".
- **These runs had only swurl's blocking client**, which makes one request at a time on a connection, so with 16 at a
  time it used 16 connections, as libcurl's blocking calls do. The loop that puts several on one HTTP/2 or HTTP/3 connection came
  later ("Many transfers at once", above, on an M1 Max), and these figures weren't measured again.
- **It allocates once a request over HTTP/2 and four times over HTTP/3**, never over HTTP/1.1.

## Open items

- **HTTP/1 responses:** 13–16% more cycles than cursed-http, from mispredicts where long lines cross blocks. Skip windows
  didn't help (round 2); cursed-http's batched per-head mask array is the remaining idea, at a cost to requests.
- **Tiny heads given only their own bytes:** 8–11 cycles (about 20%) behind cursed-http, whose contract lets it read 64
  bytes past the input; not the copied partial block. A padded-input API could recover it, for heads under 64 bytes.
- **QPACK compression:** at most 2.1% larger than ls-qpack in every setting recorded (responses 1.001 with a 4,096-byte
  table, blocking allowed, and acknowledgments at once; requests up to 1.021 with a 16,384-byte table, where ls-qpack
  inserts `:path`), and up to 35% smaller with acknowledgments late.
  <!-- src: RESULTS.md, "2026-11-23: QPACK encoder: draining, Duplicate, names alone" -->
- **zstd:** encoding covers libzstd's levels 1–4 (fast and double-fast); the lazy levels would need its row match finder.
- **Field values:** RFC 2231 parameter continuations, a policy layer for `Host` beyond
  RFC 3986's reg-name (commas, `%00`).
- **Connections:** only a client's side exists, for HTTP/2 and HTTP/3. swurl's blocking client makes one request at a time
  on each; its loop for many transfers is what shares an HTTP/2 or HTTP/3 connection.
- **QUIC:** no migration or preferred addresses, ECN marks, or server side; only CUBIC for congestion control, which random loss slows as much as any CUBIC; after a fallback, datagram sizes at or
  above the one that failed aren't tried again.
- **Measurements still to make:** the upload, download, AES-GCM, and HTTP/3 changes on an M3 Ultra, and the comparisons with
  other clients again, now that TLS downloads come in batches. Prefetching in the record loop and
  putting a frame's header in the body's record weren't tried.
- **Also deferred:** HTTP Datagrams and capsules (RFC 9297), h2c upgrade, ORIGIN and ALTSVC frames.
