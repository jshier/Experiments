# Three gaps: WebTransport sessions, JSON's index, DEFLATE decoding (2026-12-28)

What the comparisons showed us behind in, why (measured on this Mac, an M1 Max with 8P+2E cores, macOS 27.3.1, Xcode 27.3), and what to do about it. Probes and prototypes are in
`~/Scratch/three-gaps.noindex`. The machine's times moved by 2× between days, so only runs that alternate the contestants count, and cycles and instructions before times.

| Gap | Cause, measured | Change |
|---|---|---|
| WebTransport sessions/s: 213 against quinn's 368, 285 against webtransport-go's 619 | `socket`, `connect`, and `close` of a UDP socket for each session: 3.3–3.8 ms of a session's 8.5, blocked in the kernel. The others have one socket for all | A connection's socket is kept for a few seconds for the next one to the same address |
| JSON's index: 2.2 GB/s on texts of strings, simdjson 3.8 | Not branches (1–7% of slots). Each block is ~470 instructions in one long chain of dependences, whatever is in it, and the CPU's window holds 1.3 of them, so blocks hardly overlap; and state is spilled | The loop split into passes over 1 KB, bytes classified by table lookups |
| DEFLATE: 1.62 cycles a byte for a 1 MB message, libdeflate 1.14; the general decoder is behind as much (dickens 3.23 against 2.45) | Mispredicted branches: 42% of slots against 27%, at the same instruction count. libdeflate 1.27's tables have entries for two literals, and for a literal and the length after it | Such entries, for both decoders |

## 1. DEFLATE: entries for two symbols

Baseline (`inflate`: zlib's level 6 output, cycles and instructions a byte, least of 9 alternating rounds):

| | message | general | libdeflate 1.27 |
|---|---|---|---|
| messages 1 MB | 1.62 3.64 | 1.66 3.50 | 1.14 3.83 |
| messages 16 KB | 1.71 5.49 | 1.90 5.71 | 1.55 6.20 |
| messages 1 KB | 6.27 20.2 | 8.28 26.5 | 5.58 18.9 |
| messages 250 B | 17.4 59.1 | 24.7 82.9 | 14.4 51.5 |
| twitter | 0.73 | 0.76 | 0.63 |
| canada | 2.22 | 2.34 | 1.59 |
| gsoc-2018 | 2.68 | 2.76 | 2.16 |
| dickens | 3.12 | 3.23 | 2.45 |
| mozilla | 4.31 | 4.33 | 4.21 |
| samba | 2.57 | 2.62 | 2.29 |
| xml | 1.36 | 1.39 | 1.02 |
| x-ray | 5.72 | 5.95 | 4.68 |

**Entry.** A literal entry has one or two literals, written by one 16-bit store, and advances by 1 + a bit of the entry: no branch on which it is. A length entry may have a literal
before it, always stored, and advances by a bit of the entry. Only lengths of symbols 257–280 (base at most 115, 4 extra bits), whose base fits beside the literal. `HuffmanEntry`'s layout
changes for this (flags where `tbnz` tests them, as now).

**Tables.** Both decoders use one builder and one header reader: `MessageTables` (from the used symbols, table doubling), which `InflateStream.readDynamicTables` and its use of
`HuffmanTable.build` give way to. Pairs whose codes have L bits together are written when the table has 2^L entries; doubling copies them. They're made only where they pay: root of up to
12 bits rather than 10 or 11, when at least 8 KB of output room and the input for it are left (libdeflate's limit; ours to be measured), and when a pair fits at all. The root's width becomes a
variable of the loop (a mask in a register). Deflate64 and StuffIt X's variant keep their differences as parameters of the reader.

**Memory.** The general decoder's literal table grows from 2,048 + subtables to 4,096 + subtables entries (+8 KB). A message decoder keeps its small table (9 KB in all) and has the large
one only from the first block that's worth it, given back by `releaseMemory()`: idle connections cost what they do now (`./footprint` says so).

**Bounds.** An iteration consumes at most two literal entries (12 bits each), a length (20), and a distance (28): with 56 bits after a refill, 2 × 12 + 20 + 8 ≤ 56 for the distance's
root lookup, as now. It writes at most 2 + 2 + 2 or 2 + 2 + 1 + 258 bytes and the copy's overrun: `fastRoom` grows by 4. "At most 16 bits a byte written" still holds, so the loop's one limit does.

**The careful loop** stops at a symbol's boundary: where a pair doesn't fit the room or the bits, it takes the first literal alone, whose code's length is in a 256-byte table beside the
others. So progress is byte for byte what it is today, with any room and any cut of the input.

Tests: all that exist (every cut, every room, trickled, differentials against zlib and libdeflate); new: pairs at each of the last 300 bytes of room and input, tables where pairs of
each length occur or none does, a stream whose blocks alternate between large and small tables, invalid codes behind a literal, a distance too far behind a fused length. A differential of old and new
over the corpus and over random valid and corrupted streams: same bytes, same error, same positions.

Done when: the 1 MB message is at most 1.25 cycles a byte, dickens at most 2.6, nothing slower than now by more than 1%, and thresholds go down.

## 2. JSON's index in passes

Prototype (`jsonprobe`), cycles and instructions for 64 bytes, the UTF-8 check included:

| | now | split, first version | simdjson |
|---|---|---|---|
| twitter | 90 469 | 91 470 | ~60 |
| citm_catalog | 93 497 | 90 505 | ~54 |
| github_events | 76 416 | 61 389 | ~52 |
| apache_builds | 94 476 | 68 400 | ~55 |
| gsoc-2018 | 52 243 | 54 245 | ~51 |
| instruments | 92 479 | 91 534 | ~74 |
| update-center | 94 467 | 82 408 | ~88 |
| canada | 109 579 | 116 651 | ~166 |

**Passes**, over at most 16 blocks, the masks of each in a buffer on the stack:

1. Classes, strings, structure. Two 16-byte lookups by a byte's halves give eight classes in the eight bits of a byte (quote, backslash, opening, closing, colon, comma, space, other blank),
   whose transposition is their masks: 20 + 22 operations where bit planes and logic took 70. The masks stay in vector registers, two an operation, until they're stored. Blocks that
   are wholly in a string aren't kept.
2. Numbers and words, only for blocks that have any (or are reached by one). Its own classes, in the same way. State in registers.
3. Brackets: the stack, and which places are in an object.
4. What follows what. Then, and only then, whether anything was wrong.
5. Nodes: written from blocks that are known to be right. (In the first prototype they were written before: in a wrong text starts and ends don't pair, a node was written over a link, and the
   link followed. With this order an index into the nodes comes only from checked grammar, and the room asked for stays what it is.)

`isValid` and `containerEnd` are the same function without pass 5. `containerEnd` goes past small values within larger texts, so its chunks start at 2 blocks and double. Escapes stay in a function of
their own.

Portable builds (no `tbl`) keep the classes from bit planes, behind the same interface: `InterleavedByteBlock.classified(low:high:)` in Bytes, with a gate that it's inlined (as a local function it
wasn't: four calls a block, +15 cycles).

Then what's left in each pass (instructions a block today: 140, 8 or ~150, 64, 68, 130) is brought down with `Tools/loops`; a text of numbers must not be slower than now.

Tests: the existing 150, with their differentials against the scalar reader; new: every one of the "dangerous ends" at every distance from a chunk's end (0–70 bytes on either side of 128 B, 1 KB, and the tail's
start), `containerEnd` with garbage right after the value at every offset in a chunk, unpaired quotes and brackets in every place of a chunk (the overwritten link), 1,000 levels over chunks,
random texts mutated and compared with the scalar reader, in a run with Address Sanitizer too.

Done when: the geometric mean over the 20 texts is 15% above now or more, citm_catalog, github_events, and apache_builds are within 10% of simdjson, and no text is slower by more than 2%.

## 3. A socket kept for the next QUIC connection

An exchange over loopback in C (`pool.c`), median: a new connected socket 1.8 ms, one that's kept 0.85, one that's connected again 1.4, a new one with `sendto` 2.7–3.2.

**What.** When an HTTP/3 or WebTransport connection has ended well, its socket isn't closed but goes to its `ConnectionContext`: at most 8, for at most 5 s, the oldest closed for a new one, all
closed by `removeAll()` and when the context ends. The next connection to the same address with the same options of the socket (local end, traffic class) takes it.

**When not.**
- The connection was cancelled (its socket may have been shut down), failed, timed out, or never completed its handshake.
- A local port was asked for, or an interface or address (kept simple: any `localEnd`).
- It had a client certificate or went by a proxy: those leave nothing in a context today either.

**What makes it right.** Our QUIC client's connection ID is empty, so the addresses are all that says which connection a datagram is for.
- Before it's used the socket is read until it's empty; that also takes an error left from ICMP. An error other than "nothing there" closes it, and a new one is made.
- What the old server sends later: a short header's packet that doesn't open is dropped (one that comes before the keys waits in a bounded list, and is dropped then); an old Initial or Handshake packet
  has other keys; an old stateless reset is only compared with the new connection's tokens. A version negotiation packet has to have the new connection's IDs.
- If a handshake on a kept socket gets no answer by the first probe timeout, or sending fails, the attempt starts again on a new socket (the network may have changed: a VPN).
- Two connections from one port can be linked by who sees the network. They could be before (same address, and a context's sessions link them for the server), but the documentation of `ConnectionContext` says so.

**Who gains.** Sessions one after another; HTTP/3 connections one after another to one server. Not concurrent ones: those need a socket each.

Tests: two sessions use one local port; not after a cancel, a failure, 5 s (by the context's clock), with a local end, with another traffic class, or another context; datagrams of the old connection sent into the new
one's handshake (`ScriptedQUICServer`); ICMP refusal left on a kept socket; a server gone silent on the old port pair (fallback); no descriptor left open after `removeAll()`; nothing in the way of
`Tools/check`'s leftover rules. `./footprint` and `swurl`'s allocations as they are.

Done when: sessions/s is within 10% of quinn's on the Rust server in alternating runs, and the CPU per session isn't more than now.

Not done: several sessions on one connection (a larger change to `WebTransportClient`; it helps concurrent sessions, and the comparison opens a connection for each on purpose).

## Order

The three touch different packages (BytesCompression; Bytes; swurl) and go side by side. JSON goes on from the prototype. After each: `Tools/check` of the package and its clients, codegen gates, thresholds
lowered, the comparison run again (`JSONComparison/compare`, the message rows, `WebTransportComparison/compare setup`), `RESULTS.md`, `LESSONS.md`, `swiftformat .`.

## After the review

A separate read-only review (`~/Scratch/three-gaps.noindex/review/REPORT.md`) found one memory error in the JSON prototype and 13 points to change. All are taken but where it says so. These replace what's above
where they differ.

**DEFLATE**
- Judged by cycles for blocks of 16 KB and up: libdeflate runs more instructions than we do. Of instruction gates, HTTPBytes' six deflate rows (`Counts:` and `Held:`) must hold. "Not slower" means by more than 2%, since
  cycles repeat within 1.5%.
- Which table a block gets depends on the size of the stream's last block too, not only on the room and input left: a stream that's flushed often, or a hostile one, has small blocks in large room. New rows: flushes every
  256 B, 1 KB, and 4 KB, and nothing but minimal dynamic blocks.
- The dynamic literal table has a size of its own; the fixed one stays as it is (its codes are too long for pairs). The large table counts in `allocatedByteCount`.
- The shared header reader covers Deflate64 (32 distances, symbol 285) and StuffIt X (a distance count of 6 bits), with a differential of headers alone for all three variants, errors included.
- The careful loop splits literal+length entries as well as two literals.

**JSON**
- *The memory error:* `[],[]]]…`: after the root's end nothing says that brackets pair, and the last pass went through the whole of the last block. The last block's starts, ends, and brackets are cut off at the root's end
  for whole texts as well as prefixes, before nodes are written. Tests: every short tail after a whole root, in its block and in the next, with a reader that's used again, under Address Sanitizer.
- *What was tried since:* masks kept in vector registers (more latency, no fewer instructions: dropped), brackets and grammar in one pass (+10 instructions: dropped), plain integers and words without the numbers' grammar, no
  carry-less product without brackets, a grammar pass without gaps for chunks without blanks, masks reversed once for the nodes (all kept).
- *Criteria, corrected:* being within 10% of simdjson on citm_catalog has no mechanism behind it. Instead: the geometric mean over the 20 texts at least 10% above now and above simdjson's and yyjson's; no text slower by more than 5%
  except where it stays 1.3× ahead of both. If the split fails that, only the changes that help in the single loop are kept.
- Small inputs get rows before the change: texts of 100 B, 300 B, and 1 KB, lines, and members gone past (`containerEnd`). None may be slower by more than 3%.

**Sockets**
- *First, one descriptor kept by a hack, and sessions/s measured in alternation.* The gap table suggests 3.5 ms saved, `pool.c` 1. Under 15% more sessions/s, nothing is built and this is recorded instead.
- `QUICSession` notes that it was aborted or failed; the socket is handed on only in `Connection.deinit`, after a whole handshake and a clean end. A receive of 0 means a dead socket.
- Emptying a socket reads two batches at most; if there's more, or the old server is still sending, it's closed. If there was anything, the old CONNECTION_CLOSE may have been lost: closed too.
- The key is the route as sessions have it, and the address, and the socket's options: names that aren't linked today aren't then.
- Fallback: any socket error before the first authenticated packet, or 150 ms without one, starts an attempt on a new socket beside the kept one, as an event of `ProtocolRace` of its own.
- "Not used after 5 s", said so in the documentation: they're closed when the context is next used, or ends. At most 4 rather than 8, and `EMFILE` closes them all and tries again.
