# Bytes performance log

> **Compression's record continues in [`BytesCompression/RESULTS.md`](../../BytesCompression/RESULTS.md).** On
> 2026-11-23 the `BytesCompression` module moved to a package of its own, `../BytesCompression`, with its tests,
> `CompressionBenchmarks` (and its baselines and thresholds), the reference libraries, and its records
> (`RESULTS-zstd-encoder.md`, `RESULTS-bzip2.md`, `RESULTS-lz4-lzfse.md`, `RESULTS-lzbitmap.md`,
> `RESULTS-lzraven.md`, `LZRAVEN-FORMAT.md`, now in `../../BytesCompression/Benchmarks/`). The sections below stay
> as they were written: links to those files, and `CompressionBenchmarks` baselines, are now in that package.

Medians (p50) from `swift package --disable-sandbox benchmark`, M3 Ultra, macOS 27.2, Swift 6.4.2. The
2026-11-19 section compares these numbers with an Apple M1 Max (baselines `m1max*`); everything else below is M3 Ultra.
Baselines are in `.benchmarkBaselines/`. The table below is baseline `modern` (re-run on 2026-11-09 with no
other benchmarks running); the 2026-11-12 sections have newer full runs. Compare any two with
`../Tools/bench-table . --metric 'Time \(wall clock\)|Instructions|Malloc' <a> <b>`.

## Base64 (`BytesBase64`, `Base64Benchmarks`)

Base64 was its own package until 2026-11-19; it's now the `BytesBase64` module here, with the same API. Its log is
[RESULTS-base64.md](RESULTS-base64.md); its baselines (`.benchmarkBaselines/Base64Benchmarks/`) and allocation
thresholds (`Thresholds/Base64Benchmarks.*`) kept their names. BytesCrypto's PEM now decodes and encodes with it.

## 2027-01-01: a simulated connection that timed out (`BytesQUIC`)

**`SendingSimulationBulkTests`, seed 956, ended by its idle timeout: the simulation's rules, not the client's.** A network that loses a fifth of the datagrams each way. Near the end little was under way, and the client did what RFC 9002 asks: seven probe timeouts without an acknowledgement, each twice as long after the one before, two packets each; six times the
answer was lost, once both probes (the trace is below). One pair of probes in four gets no answer there, so seven in a row come once in some ten thousands of such pauses, and the bulk set has that many. No timer, window, or limit was missing. The simulation now has no idle timeout: a client that stops asking shows as a run that never ends, and
everything written has to arrive. Seed 956 is in the fast set; 20,000 seeds pass (70 s).

Real connections: one that loses a fifth of its packets both ways and has little under way can end like that after 30 s without a word, as any QUIC client's would. RFC 9002 has the pause between probes double, and no limit to it; ours follows it, so there are only four probes in the last 30 s. A limit would help such a connection, and go against the RFC's words: not done.

    65.7, 66.0, 66.5 s  two probes each    their one acknowledgement lost each time
    66.6 s              a small packet of the server's arrives, no acknowledgement
    67.5, 69.5 s        one probe lost     acknowledgement lost
    73.6 s              both probes lost
    81.7 s              two probes         acknowledgement lost
    97.5 s              30 s since the first packet after the last that came: over

## 2027-01-01: Base64 encoded and in lines, ahead of simdutf or level (`BytesBase64`; Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

`Tools/bench-rivals Bytes Base64Benchmarks`, three rounds in turn, others building beside it (load 10 to 35). Cycles of the row's iteration in thousands, before (two rounds, the same day) and now:

| | Before | Now | simdutf | Now, simdutf = 1 (before) |
|---|--:|--:|--:|--:|
| Encode 40 B | 3,837 | 1,805 | 2,939 | **0.61** (1.31) |
| Encode 47 B | 3,269 | 1,537 | 2,769 | **0.56** (1.18) |
| Encode 64 B | 2,886 | 1,443 | 1,902 | **0.76** (1.52) |
| Encode 95 B | 1,989 | 1,171 | 1,723 | **0.68** (1.15) |
| Encode 1000 B | 864 | 716 | 769 | **0.93** (1.12) |
| Encode 1 KB | 874 | 709 | 755 | **0.94** (1.16) |
| Encode 16 KB | 785 | 694 | 704 | **0.99** (1.12) |
| Encode 1 MB | 780 | 708 | 709 | level (1.11) |
| Encode 64 MB | 13,013 | 11,788 | 11,346 | level: 1.04, rounds 4% apart (1.10) |
| Decode 16 KB, 76-column lines | 2,044 | 1,452 | 1,788 | **0.81** (1.15) |

Decoding without whitespace is as it was, 0.47 to 0.87.


- **The encoder's block**: 30 vector instructions for 34. A core starts four a cycle, and a lookup counts by its registers: four are three instructions, three are two, **two are one**. So each group's bytes are paired by lookups in two registers as numbers of 16 bits, where one shift by 2 puts one value of each pair in its byte and the other 2 bits beside it, and a lookup in two registers puts the characters in order. 7.9 cycles for 48 bytes (8.9 before, simdutf 8.1; 7.5 would be the least).
- **Short input and the end** stay in registers: 12 bytes to 16 characters at a time, the last 12 overlapping those before. Before, the bytes went through a block of 48 on the stack, and 54 to 64 characters were copied out of one.
- **Lines** of the same length, 16 to 256 characters in whole groups, are decoded where they are, 16 characters at a time, the last 16 of each overlapping. Before, they were gathered into a buffer of 1,024 first, 10 cycles a line.
- The same output, errors, and places of errors as before, and nothing written outside: every length from 0 to 300 at 16 alignments in four alphabets, every byte value in every position of 13 lengths (1.3 million texts), and 356,000 texts in lines of 1 to 300, whole and damaged.
- No allocations, as before (the three rows' limits hold).

**JSON's numbers**, `Float`s, and the index: `JSONComparison/RESULTS.md`, the same day. New in Bytes for these: `ByteLanes.lookup(in:)` in 32 bytes, `shiftedHalfWords(by:)`, `doubledProductsHigh(_:_:)`, `InterleavedByteBlock.combinedBits`; each is one instruction but the last (three).

## 2026-12-31, evening: Base64 against simdutf and Foundation (`BytesBase64`; Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 6 falling to 4)

`Tools/bench-rivals Bytes Base64Benchmarks`, three rounds in turn. One pass, everyone in turn, nothing else running; raw output `~/Scratch/comparisons-1231.noindex/first`. By cycles of our best form against the best other, which is simdutf in every row that isn't won:

| | Rows | Ahead | Level | Behind | Our cycles, best other = 1 |
|---|--:|--:|--:|--:|---|
| Encode | 9 | 0 | 0 | 9 | 1.08 to 1.48 |
| Decode | 10 | 9 | 0 | 1 | 0.47 to 1.14 |
| **all** | **19** | **9** | **0** | **10** | |

| Behind | Cycles | Time | Against |
|---|--:|--:|---|
| Encode 64 B (`Bytes (BytesReader → BytesWriter)`) | 1.48 | 1.50 | simdutf |
| Encode 40 B (`Bytes (BytesReader → BytesWriter)`) | 1.31 | 1.35 | simdutf |
| Encode 47 B (`Bytes (BytesReader → BytesWriter)`) | 1.18 | 1.23 | simdutf |
| Encode 1 KB (`Bytes (BytesReader → BytesWriter)`) | 1.16 | 1.16 | simdutf |
| Decode 16 KB, 76-column lines (`Bytes ignoringWhitespace`) | 1.14 | 1.05 (level) | simdutf |
| Encode 95 B (`Bytes (BytesReader → BytesWriter)`) | 1.13 | 1.08 | simdutf |
| Encode 1000 B (`Bytes (BytesReader → BytesWriter)`) | 1.12 | 1.12 | simdutf |
| Encode 16 KB (`Bytes (BytesReader → BytesWriter)`) | 1.11 | 1.11 | simdutf |
| Encode 1 MB (`Bytes (BytesReader → BytesWriter)`) | 1.11 | 1.13 | simdutf |
| Encode 64 MB (`Bytes (BytesReader → BytesWriter)`) | 1.08 | 1.04 (level) | simdutf |

- **Decoding is ahead** but for text in lines. **Encoding is behind in every row**: 8 to 16% on 95 bytes and more, where the loop is what counts, 18 to 48% on 40 to 64 bytes, where the call and the last block are.
- `encodedString` and `decodedBytes` take 2.1 to 2.9 (decoding) and up to 8.4 times simdutf's cycles on short input: they allocate what they return, and simdutf is given its memory. The rows with the portable kernel are another build's business and left out.

## 2026-12-31: Base64 in lines, a line at a time (`BytesBase64`; Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

`Tools/bench-rivals Bytes Base64Benchmarks 'Decode 16 KB, 76.*'`, thousands of cycles and instructions of the row's iteration:

| | Cycles | Instructions | simdutf's cycles |
|---|---:|---:|---:|
| Before: each run found by a scan, copied by `memmove` | 4,940 | 22,430 | 1,786 |
| 64 bytes at a time, up to the next whitespace | 4,055 | 12,820 | |
| Lines like the first taken whole | 2,245 | 12,624 | |
| … with one bounds check a line | **2,042** | 9,830 | 1,783 |
| … and a buffer of 2,048 (not kept: 3%) | 1,977 | 9,150 | |

Where the next line starts depended on where this one's whitespace was found: a chain of about 25 cycles, twice a line. Now a line is taken to be as long as the first, with the same line break after it; whitespace inside it is an invalid character to
the decoder, and then the text is decoded again looking at every character, which gives the bytes or the error there really is. Lines of 16 to 256 characters. Still 1.15 times simdutf's cycles; text without whitespace is 0.85.

## 2026-12-30: how many cores read JSON (`BytesJSONAsync`; Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 8)

Records of about 300 bytes, `readConcurrently` and `[Value](concurrentlyReading:)`, medians in ms (CPU time in brackets), by the cores described to them:

| Cores | 4 MB of lines | 50 MB of lines | 50 MB, an array | 400 MB of lines |
|---:|---:|---:|---:|---:|
| 1 | 4.54 | 54.6 (56) | 35.2 (36) | 429 (429) |
| 8 | 0.77 | 8.18 (62) | 7.35 (55) | 65.2 (497) |
| 16 | 0.52 | 5.67 (80) | **5.46** (75) | 38.2 (559) |
| **24** | **0.45** | **5.42** (112) | 5.98 (122) | **32.7** (683) |
| 32 (before) | 0.46 | 7.06 (191) | 7.74 (199) | 38.3 (1,032) |

All 32 were slower than the 24 performance cores and took 1.5 to 1.7 times the CPU time, most likely for the memory of the values, whose pages the kernel gives out (not traced). So a machine with more than 16 cores uses its performance cores only, no fewer than 16
(`_ParallelParts.workers(_:)`); one with up to 16 uses all, as before. Parts for each worker, 1, 2, 4, or 8, are within 8% of each other: still 4.

## 2026-12-29: `@JSONRecord` enums whose cases have values (`BytesJSON`, `BytesJSONMacros`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 13.9, others building: instructions and allocations are the firm numbers)

A feed of 1,000 commits of seven members, 130 bytes each, as an array of an enum, against the struct that reads the same bytes; `json-enums-new`, instructions and cycles for each:

| Read | Enum | Struct | |
|---|---:|---:|---:|
| `{"type":"commit",…}`, the value a struct | 1,971; 396 | 1,802; 381 | +9.4%; +4.0% |
| the same, against a struct that has `type` as a member | | 1,839; 371 | +7.2%; +6.8% |
| the same, the enum's case with seven labeled values | 1,758; 343 | 1,802; 381 | −2.4%; −10.1% |
| `{"type":"commit","data":{…}}` | 2,542; 511 | 2,310; 451 | +10.0%; +13.4% |
| `{"commit":{"_0":{…}}}`, as `Codable` | 2,826; 589 | 2,599; 505 | +8.7%; +16.6% |
| the tag after the members | 4,071; 754 | 1,802; 369 | 2.26 times; 2.04 times |

| Write | Enum | Struct |
|---|---:|---:|
| the tag among the members | 669; 156 | 587; 136 |
| a tag and a content | 678; 164 | |
| as `Codable` | 689; 166 | |

- **The gate**, a tagged enum with its tag first within 10% of the struct's instructions on the same text, holds with 9.4%. A struct as the value reads the tag's member once more, as one it doesn't know: that's in both columns. Labeled values go on after it.
- `Parse a feed, mixed: enum` (four kinds in no order) takes 1,320 and 283 in three runs of its own; its 458 cycles in `json-enums-new` are an outlier, with the same instructions.
- With its tag last an object is gone past and then read again: twice the struct's cycles, not more, as no memory is taken in between.
- **Nothing is allocated** to find a case, in any shape and with the tag first or last, or to write one (`Allocations:JSON_read_enums`, `Allocations:JSON_write_enums`, both 0).
- The rows there were cost what they did: `Parse 300 B` and `Parse posts` by `@JSONRecord` are within 0.1% of `json-enums-old` when built without the new rows, and 0.3% above it with those in the same module (7 instructions a text for the first). Writing is within 0.1%. (The `pieces` rows of short texts, which use nothing that changed, move by up to 7%, between two runs of the same program too.) JSON's codegen gates and thresholds pass.
- A mark for the tag in the scanner's shared state is in the word that `isASCII` had, so a text has as few to set as before.

Against serde's three representations: `../../JSONComparison/RESULTS.md`.

## 2026-12-29: UTF-16 to UTF-8, and windows that follow the path (`Bytes`, `BytesQUIC`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, others building: instructions are the firm numbers)

`UTF16Text`, by `read(utf16TerminatedBy:)`'s instructions a unit, before and after: ASCII 48.5 → 32.3, accented 195 → 30.6, CJK 330 → 67.7, emoji 337 → 83.1; of 1,000 units, ASCII 23.3 → 5.1, CJK 128 → 8.6. Names of five units cost more (69.5 → 78.6; 12.4 → 13.7 cycles). The three-byte vectors (`tbl`) are
most of it for CJK: 5.1 instructions a unit to convert, 25.2 without them.

`QUICClientConnection` keeps its 3,648 bytes (3,641 used) with what follows the path (`ReceiveWindow`): 8 bytes in it, 104 more on the heap once a body is long. Three counts became 4 bytes each for that. What it does for a client: `../../swurl/RESULTS.md`.

## 2026-12-29: `Encodable` types written (`BytesJSON`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, others building: instructions and allocations are the firm numbers)

`JSONTextEncoder`, 10,000 posts of 303 bytes, per post, least of 15:

| | Instructions | Cycles | Allocations |
|---|---:|---:|---:|
| `JSONTextEncoder` | 18,231 | 3,985 | 2.0 |
| the same, names in snake case | 24,708 | 5,652 | 2.0 |
| `.foundation()` (dates, `Data`, `URL`, `Decimal` as `JSONEncoder`) | 21,281 | 4,848 | 4.0 |
| `JSONEncoder` | 67,492 | 17,754 | 18.4 |

A `@JSONRecord` is still the fast way (it has no containers). What's left of the 18,231 is mostly the standard library's: a keyed container is a box and a call through a witness for each member. Records of what's open cost 88 bytes per array or object
and 32 per member until its object ends; the stack, 1,088 bytes a level. 200,000 random programs of containers wrote what `JSONEncoder` writes.

## 2026-12-28: JSON's index in passes over 1 KB (`BytesJSON`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, other agents building: cycles and instructions, old and new in turn)

`JSONReader`'s index of a text (`find`), 256 bytes and more: a loop each for strings and what bytes are, numbers and words, nodes and brackets, and the grammar, over 16 blocks at a time, where it was one loop with everything. Cycles for 64 bytes:

| | One loop | Passes | |
|---|--:|--:|--:|
| twitter | 91 | 78 | −14% |
| citm_catalog | 93 | 74 | −20% |
| github_events | 76 | 56 | −26% |
| apache_builds | 94 | 64 | −32% |
| gsoc-2018 | 52 | 51 | −2% |
| instruments | 91 | 73 | −20% |
| update-center | 93 | 66 | −29% |
| semanticscholar-corpus | 83 | 68 | −18% |
| twitterescaped | 86 | 78 | −9% |
| random | 113 | 88 | −22% |
| canada, marine_ik, numbers | 109, 107, 92 | 103, 100, 78 | −6%, −7%, −15% |
| varied, shuffled | 118, 122 | 124, 127 | +5%, +4% |

Small texts, cycles each: 34 B 164 -> 166 to 169, 75 B 302 -> 299, 119 B 381 -> 372, 188 B 548 -> 534, 281 B 819 -> 791, 568 B 1,505 -> 1,418, 1 KB 2,603 -> 2,389, 4 KB 10,024 -> 8,953. What's skipped without nodes (`containerEnd`) is level.

What helped, and what didn't:

- **The time was latency.** A block took 450 instructions in one chain, a core looks some 630 ahead: hardly two blocks overlapped. Short loops let theirs overlap, and each needs few enough registers.
- **Bytes classified by two lookups** (`InterleavedByteBlock.classes(low:high:)`, new and public) instead of a comparison for every kind.
- **Leaving out blocks**: inside of a string, without a number or a word, and gaps in a chunk without blanks.
- Slower, and dropped: the first pass kept in vector registers; brackets and grammar in one pass; each step's state in a structure of its own, or steps in functions of their own (5 to 10%, or 250 cycles a text).

Checked against the byte-by-byte reader on every short sequence of tokens and random texts (`BULK_TESTS=1`, 18 tests), and in both portable builds, which keep the one loop: they have no lookups. Under Address Sanitizer too, but for three deeply nested tests, whose recursive readers and writers run out of stack there: its frames are larger. Comparison with other parsers: `JSONComparison/RESULTS.md`.

## 2026-12-27: memory of connections, packed records, and what a handshake needs (`Bytes`, `BytesTLS`, `BytesQUIC`, `BytesSockets`, `BytesJSON`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, others building)

(Others were building: instructions, allocations, and footprint count, times only say about how much.)

### M1: a large `ByteBuffer`'s memory goes back to the system

More than 256 KB comes from `mmap` and goes by `munmap` (`BufferMemory`); up to that it's malloc's, as before. Growing such a buffer first asks for the pages after it, and copies only when they're taken.

Growing from 64 KB to 1 MB, all of it written, then dropped; 2,000 times (a C program of the same calls, `time -l`):

| | Instructions | Cycles | Page reclaims | Peak footprint |
|---|--:|--:|--:|--:|
| malloc (before) | 797 M | 298 M | 513 | 5.3 MB |
| `mmap`, copied to grow | 2,311 M | 836 M | 192,321 | 3.2 MB |
| `mmap`, made longer in place | 1,617 M | 547 M | 128,320 | 3.2 MB |
| `mmap`, `mach_vm_remap` to grow | 1,662 M | 561 M | 128,321 | 2.7 MB |

To 8 MB, 250 times: 318, 991, 613, 491 M cycles. (In place worked in 750 of 1,000 growths. `mach_vm_remap` wins there, but leaves shared objects behind; not taken.)

| Row | malloc | Now |
|---|--:|--:|
| ByteBuffer: grown from 64 KB to 1 MB and dropped, instructions | 397 K | 812 K (1,158 K when copied) |
| the same, time | 38 µs | 83 µs (131 µs) |
| Allocations:ByteBuffer_grown_to_1_MB | 5 | 3 |
| ByteBuffer: 64 MB through 256 KB, instructions | 14 M | 14 M |

So a buffer of a megabyte made for one message costs 45 µs more, in page faults; what's gained is its megabyte afterwards. Nothing in Bytes makes one in a loop: `Pipeline`'s buffer is 64 KB unless its
maker says more, and is made once; the TLS sealer's are 16 and 33 KB.

### M2a: a TLS sealer without buffers

`TLSRecordSealer`'s 16 KB for plaintext and 33 KB for sealed records are made when something waits in them: a write that flushes into enough room never makes them. `releaseMemory()` (also `TLSClientConnection`'s, for
its driver) gives back those that are empty. Nothing was cleared in them before, and nothing is now: the stream's bytes, sealed and not, no keys.

| | Before | Now |
|---|--:|--:|
| A sealer's buffers, KB | 49 | 0 |
| Allocations:TLS_client_handshake (AES-128-GCM, X25519) | 23 | 21 |
| Allocations:TLS_client_handshake_hybrid | 24 | 22 |
| TLS client handshake (X25519, P-256), instructions | 972 K | 968 K |
| TLS seal 16 B (x10000), instructions | 6,566 K | 6,566 K |
| TLS seal 40 B (x10000), instructions | 7,995 K | 7,995 K |
| Allocations:TLS_client_records, TLS_seal_open | 0 | 0 |

### M3a: `SpareBuffers`, and a batch of datagrams that lends its memory

A pool with one owner, no lock: 4 buffers between one power of two and the next, 4 MB in all, the rest freed. `DatagramBatch` has its slots, headers, vectors, and times' room in one `ByteBuffer` (one malloc instead of three or
four) and gives it to a pool, or takes it, when told. What needs room without memory makes its own; the test for it is the one `append` had already.

| Row | |
|---|--:|
| SpareBuffers: 1000 turns of two connections (two buffers taken, written, given), instructions | 741 K |
| Allocations:SpareBuffers | 0 |

### M8: packed records

| Stride, bytes | Before | Now |
|---|--:|--:|
| QUICStream | 336 | 288 |
| SentPacket | 40 | 32 |
| PeerConnectionID | 80 | 64 |
| QUICClientConnection | 6,688 | 6,592 |
| TLSClientConnection | 7,888 | 7,840 |

(The last two stay in the same malloc block; the first by the hundred.) Instructions, before and after:

| Row | Before | Now |
|---|--:|--:|
| QUIC client receive 1 MB AES-128-GCM | 3,936 K | 3,932 K |
| QUIC client send 1 MB AES-128-GCM | 4,674 K | 4,661 K |
| QUIC client receive 1000 streams at once | 2,047 K | 2,037 K |
| QUIC client receive 1000 streams 10 at a time | 2,191 K | 2,179 K |
| QUIC client send 1000 streams at once | 2,163 K | 2,140 K |
| QUIC client send 1000 streams 10 at a time | 2,558 K | 2,537 K |
| QUIC client receive 10000 datagrams | 9,421 K | 9,411 K |
| QUIC client send 10000 datagrams | 7,877 K | 7,856 K |
| TLS 1.2 client handshake (three processes each: its keys are random) | 946, 948, 950 K | 949, 952, 958 K |

swerf's gates with the one-block `DatagramBatch`: its UDP rows need 4 fewer mallocs (18 to 14, twice) and 2 fewer (9 to 7, twice).
### M7: what only the handshake needs goes when it's over

Bytes' `HeapBlock` (`package`): a value on the heap until it's released, destroyed there first, so that what clears its own secrets has cleared them before the memory is freed.

- **TLS** (`TLSHandshakeWork`, `TLSHandshakeRecords`): the configuration, the ClientHello, key shares, transcript, secrets, tickets offered, and the handshake's record keys. Gone at the end of `advance()` and `advance12()`, and after a
  failure; with `keepsTrafficSecrets` the first stays. TLS 1.2's records are there only with a server that chose it. QUIC's `TLSClientHandshake` is the same type and shrinks with it.
- **QUIC**: a packet space's keys and what it has received of the CRYPTO stream are in a block that `discard()` releases; its records of packets and frames (4 KB for each space that sent something) go too. The deadlines, the counts, and whether
  there are keys stay in the space, since they're asked for every packet. The limits remembered for early data are gone once it's settled.

Held by one idle connection, the structure and its heap (debug build, `malloc_zone_statistics` around its end; no streams):

| | Before | Now |
|---|--:|--:|
| TLS 1.3 connection: structure, bytes | 7,840 | 1,872 |
| its heap, bytes | 528–624 | 304 |
| QUIC connection, confirmed: structure, bytes | 6,592 | 3,648 |
| its heap, bytes | 18,144–18,240 | 6,944 |
| QUIC connection just made: its heap, bytes | 25,632 | 29,200 |

| Row (instructions, but for the allocations) | Before | Now |
|---|--:|--:|
| QUIC client receive 1 MB AES-128-GCM | 3,942 K | 3,949 K |
| QUIC client send 1 MB AES-128-GCM | 4,661 K | 4,641 K |
| QUIC client receive 1000 streams 10 at a time / at once | 2,179 K / 2,039 K | 2,169 K / 2,033 K |
| QUIC client send 1000 streams 10 at a time / at once | 2,537 K / 2,142 K | 2,525 K / 2,134 K |
| QUIC client receive / send 10000 datagrams | 9,413 K / 7,856 K | 9,404 K / 7,811 K |
| TLS client handshake P-256 / RSA-2048 / hybrid | 963 K / 656 K / 1,099 K | 957 K / 657 K / 1,094 K |
| TLS 1.2 client handshake | 951 K | 949 K |
| HTTP/3 client: 1,000 exchanges / table | 5,640 K / 5,612 K | 5,640 K / 5,612 K |
| Allocations:TLS_client_handshake / hybrid / TLS12 | 21 / 22 / 24 | 20 / 21 / 24 |

(The blocks' allocations are made up for by the session ID and the list of extension types, which are no arrays any more.)

Two things cost too much at first. Accessors that forward to a block with `_read` and `_modify` allocate their coroutine's frame wherever they aren't inlined (`swift_coroFrameAlloc`; TLS 1.2's handshake went from 24 mallocs to 30): what's
changed often is reached through the block itself. And with the send stream and `hasSendKeys` in the block a sent megabyte took 0.54% more instructions.

`SecretClearingTests.packetSpace` failed in the portable builds though no key stayed: a bitsliced cipher's round key has 16 bits of the key in 8 bytes, each spread over a nibble, so some of one key's words are in another's by chance (at an
offset that isn't even a word's). It looks for 16 bytes now.

`SecretScan --strict` found two more copies on the dead stack with the first version: in QUIC, of the server's handshake keys, from the packets opened after the connection was established and before it was confirmed (the stack is erased until
it's confirmed now), and in TLS 1.2, of the client's key schedule, from sealing the alert of a refused Finished (erased too). What's left was there before: one word of the client's handshake protection in TLS 1.3 with AES-128
(and words of `quic-mask` and `mlkem`, which this didn't touch).

### BytesJSON's repeats

One maker of long strings (`JSONEscapes.string(in:from:to:)`) for the nodes' reader and the types', and one `isBlank`. p50 instructions of the 63 rows are the same (`@JSONRecord` lines −0.4%, `Parse posts` 38 to 37 M); `Write 300 B: BytesJSON`
and `: pieces` differ by 1–4% between runs of one binary, so what they show here (+2.3%, −4.1%) isn't this.

Not kept: one function for "read it, or else in brackets, or else find the error" (`JSONReadable.init(json:)` and `JSONVisitor.visit(_:)`). `Parse 300 B: @JSONRecord` took 1.9% more with it (2,417 K to 2,464 K), whether it threw or gave its
error back `inout`; the visitor's rows took 2.8–5.9% fewer.

| Row, K instructions | Before | One function |
|---|--:|--:|
| Parse 300 B: @JSONRecord | 2,417 | 2,464 |
| Parse 300 B: JSONVisitor | 3,305 | 3,213 |
| Parse 8 KB: JSONVisitor | 2,666 | 2,558 |
| Parse posts: JSONVisitor | 8,511 | 8,122 |

## 2026-12-27: QUIC's sending in bursts (`BytesQUIC`, `BytesSockets`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

What a transfer costs beside its packets: waking up, and system calls. Measured with WebTransport uploads to quinn's server (`WebTransportComparison`).

| | Before | Now |
|---|--:|--:|
| Times the sender woke for 40 MB | 38,192 | 561 |
| Upload, one stream, CPU a KB | 5.4 µs | 2.0 to 2.2 |
| Upload, 100 streams at once, CPU a KB | 10.9 µs | 2.4 to 3.6 |

- **The connection buffers what's sent**, 4 MB at first and doubled up to 64 MB while the network takes it faster than it comes (`connectionSendBuffer`, `maximumConnectionSendBuffer`), and tells its writers of room in large pieces.
- **A window that opened by a packet isn't used by a packet**: sending waits until a batch fits, and the pacer rests for a batch too. An acknowledgement for each packet had sent a packet for each: 39,561 system calls for 64 MB.
- **`SocketReadiness.wake()`** keeps its own flag, so that waking a waiting thread isn't taken for the socket being ready.
- What the rules cost the small rows (instructions, the fewest of a run, against the table below): 1 MB sent 4,638 K → 4,670 K, 1,000 streams 10 at a time 2,474 K → 2,562 K, all at once 2,062 K → 2,147 K, 10,000 datagrams 7,781 K → 7,874 K.
  Receiving is within 0.8% either way. Still no mallocs and no system calls in `Allocations:QUIC_client_*`.
- swurl's transfers over HTTP/3, its committed version and today's in turn (9 rounds, nginx): 20 MB up 122 and 121 ms, 181 M and 170 M instructions; 100 MB down 266 and 263 ms, 611 M and 598 M.

## 2026-12-27: a stream a message, datagrams, reliable resets (`BytesQUIC`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, other agents building)

For WebTransport. `CryptoBenchmarks`' QUIC rows, with AES-128-GCM unless they say otherwise: the fewest instructions of
a run's iterations; the old code ran the new stream rows in a copy of the package. No times: the machine was at work.

| Row | Before | Now |
|---|--:|--:|
| Receive 1 MB | 3,945 K instructions | 3,934 K |
| Receive 1 MB, ChaCha20-Poly1305 | 10,798 K | 10,787 K |
| Send 1 MB | 4,684 K | 4,638 K |
| Send 1 MB, ChaCha20-Poly1305 | 11,637 K | 11,591 K |
| Receive 1,000 streams of 90 B, 11 at a time | 2,308 K | 2,179 K |
| Receive 1,000 streams, all at once | 7,503 K | 2,039 K |
| Send 1,000 streams of 90 B, 10 at a time | 2,478 K | 2,474 K |
| Send 1,000 streams, all at once | 4,593 K | 2,062 K |
| Mallocs, 1,000 streams each way at once | 744 | 0 |
| Receive 10,000 datagrams of 100 B | – | 9,359 K |
| Send 10,000 datagrams of 100 B | – | 7,781 K |

- A stream costs the same however many others are open: found by a hash table of its ID, sent for in the order of a queue (each stream was visited for each packet), its memory a 1 KB
  ring from a pool (16 KB before).
- The queues, the pool, and the tables are `UniqueArray`s: as arrays, whose every append checks whether they're shared, the two 10-at-a-time rows were 2,679 K and 2,912 K, and sending a
  megabyte 4,723 K. With only the IDs and the free places still arrays, and a stream (323 bytes) changed before it was stored, which copied it twice, they were 2,341 K and 2,626 K.
- Datagrams go through one buffer each way, made with the first. Gates: `Allocations:QUIC_client_streams`, `Allocations:QUIC_client_datagrams` (0 mallocs, 0 system calls);
  `QUIC_client_packets` allocates nothing in any iteration now (one in the first with a limit raised, before). The time each datagram carries for its maximum age, and what's
  asked before one is taken, cost about 5 instructions to receive one and 17 to send it.
- A datagram that needs a packet of its own isn't kept waiting by acknowledgements: one that isn't due waits for another packet, and one that is has the datagram owed the next. (An
  acknowledgement in front each time, a driver that sends once for each packet that comes never sent a datagram of 1,170 bytes, nor a stream's data behind it.)
- A server can't choose stream IDs that meet in the table: 47 bits of its multiplier are the connection's. Inserting 200,000 chosen for a multiplier it knows wasn't
  done after 100 s (debug build); with the connection's it takes 0.3 s. The rows above have it.

## 2026-12-26: `mutableBytes`, the same machine code (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

`owner.mutableBytes` is the bytes of an `[UInt8]`, `ContiguousArray`, `ArraySlice`, or `InlineArray` as a `MutableRawSpan`, in place of `var span = owner.mutableSpan; var bytes = span.mutableBytes`; it's used at 282 places. Checked by comparing release builds
function by function, before and after, addresses aside: BytesCrypto 3,587 the same and 19 not, BytesTLS 1,063 and 8, BytesQUIC 1,257 and 2; the 29 are cold code, no cipher, hash, or curve.

## 2026-12-26: JSON types and visitors in one pass, writing, and all cores (`BytesJSON`, `BytesJSONMacros`, `BytesJSONAsync`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

The tables, against every other parser and writer, are in `JSONComparison/RESULTS.md`. Geometric means there, GB/s: types read 1.39 (`@JSONRecord`; swift-serialization's from the index 0.81, `Decodable` 0.37), written 4.09; `JSONValue` read
0.70 → 0.75, written 2.90; everything visited 1.29 → 1.99 (`JSONVisitor`); JSON Lines 2.49 on one core, 18.2 on all ten.

`JSONBenchmarks` has a row for each hot path (`TypeBenchmarks.swift`: records, visitors, and the writer, lines on one core and all). Allocations (`Thresholds/JSONBenchmarks.*`): `JSONValue` of 300 bytes 5 → 4; new, all 0:
visiting, checking lines, reading a record without strings or arrays, writing a value, records, and 300 bytes; an array of 100,000 numbers 9. Machine code: seven new rows in `codegen-gates.tsv`.

## 2026-12-25: JSON checked by masks, and read in place, from pieces, and into types (`BytesJSON`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

The tables, against simdjson, yyjson, glaze, sonic-rs, serde_json, JSONDecoder, swift-serialization, and direct-json, are in `JSONComparison/RESULTS.md`; the reader that the sections below measure is gone.
Geometric means over 17 texts, GB/s: validated 1.43 → 3.00, `JSONValue` 0.59 → 0.70, all values found without making them (`JSONReader`, new) 2.16, JSON Lines from pieces (`JSONStream`, new) 1.78, `Decodable`
types (`JSONTextDecoder`, new) 0.46, where JSONDecoder has 0.13.

Allocations (`Thresholds/JSONBenchmarks.*`), all lowered or new: `JSONValue` of 300 bytes 6 → 5, of 8 KB 80 → 78; a text read in place by a reader that has read one, 0; lines from a stream, 0.

## 2026-12-25: how fast JSON can be read and written (`BytesJSON`, `JSONBenchmarks`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

One thread, p50, GB of text a second: the stages a reader is made of, each measured alone (rows `Parse …: UTF-8`, `index`, `without values`, and `Write …: pieces`), so what a
reader into Swift's own types could reach is known before there is one.

| Read | UTF-8 checked | Index of the tokens | All of it checked, nothing kept | `JSONValue` | JSONSerialization |
|---|--:|--:|--:|--:|--:|
| Records (1.1 MB) | 55 | 3.5 | **1.5** | 0.36 | 0.12 |
| Numbers (1.2 MB) | 80 | 4.2 | **0.46** | 0.21 | 0.08 |
| Strings (1.4 MB) | 23 | 4.1 | **2.4** | 1.07 | 0.14 |
| 8 KB | 90 | 3.9 | **1.4** | 0.55 | 0.15 |
| 300 bytes | 42 | 3.0 | **1.0** | 0.36 | 0.07 |

| Write | Pieces of known structure | `JSONValue` | JSONSerialization |
|---|--:|--:|--:|
| Records | **1.4** | 0.5 | 0.07 |
| Numbers | **0.2** | 0.18 | 0.03 |
| Strings | **1.3** | 1.35 | 0.09 |

- "Nothing kept" is the ceiling for decoding into types: the index, the grammar, every string's escapes looked at, and every number converted, without an array, a dictionary, or a
  string made (`JSONValue.check`). Three quarters of the time `JSONValue` takes on records is making its values.
- "Pieces" is the ceiling for encoding: the structure's punctuation and names as literals, strings escaped and numbers formatted into one buffer.
- Numbers are the limit in both directions: shortest digits (`description`) for writing, 17-digit conversions for reading. This text is all numbers of 15 to 17 digits.

## 2026-12-25: JSON's numbers, names, and the dead stack (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4; other builds running: instructions only)

Instructions a call, from a probe (`proc_pid_rusage`, the least of 7 rounds of 5,000 calls), before and after:

| | Before | After |
|---|--:|--:|
| Read `0.0012345678901234567` (zeros after the point, then 17 digits) | 2,659 | 1,060 |
| Read `0.12345678901234567` | 985 | 991 |
| Read `12.034517` | 858 | 864 |
| Read `1.2345678901234567e-45` | 2,721 | 1,109 |
| Read `1234567890.123456789e100` (19 digits) | 2,757 | 1,154 |
| Read `1e300` | 1,975 | 1,012 |
| Read `2.2250738585072014e-308` | 5,910 | 1,132 |
| Read `3.141592653589793238462` (22 digits) | 2,960 | 1,677 |
| Read `12345678901234567890` | 3,105 | 1,310 |
| Read 54 digits, next to a tie | 5,153 | 3,744 |
| Read 301 digits | 7,679 | 5,786 |
| Read a tie of 767 digits and 200 zeros (every digit compared) | 106,094 | 15,959 |
| Write 0.1 | 1,709 | 821 |
| Write 12.034517 | 1,900 | 816 |
| Write 1/3 | 2,695 | 1,263 |
| Write 1e300 | 2,460 | 916 |
| An object's fourth member by name | 268 | 243 |
| A member whose name isn't ASCII | 951 | 308 |
| `eraseDeadStack()`, 16 KB | 2,677 | 1,376 |
| `eraseDeadStack(depth: 48 << 10)` | 8,013 | 4,115 |

- Zeros before the first digit that isn't one don't count among the 19 the fast path takes.
- The standard library doesn't read JSON's numbers any more. `Double(_:)` (Swift 6.4.4, Xcode 27.3) stops the process at some valid numbers
  (`9516908214257811074`, 404 zeros, `1e-138`: `FloatingPointFromString.swift:1210: Assertion failed`), halves those of 20 digits and more that round up to 2^-1021
  (`4.4501477170144025199e-308`), rounds a tie wrong that zeros follow past about 768 digits, and refuses texts from about 16,384 bytes; macOS' `strtod` stops as well,
  next to some ties at a binade's edge.
- What's outside ±27 or has more than 19 digits is taken from 19 digits × a power of ten in 128 bits (28 powers of five in 64 bits, 25 more in 128) with a known error. When both
  ends of what that leaves round to one double, that's it; else all digits, up to 770, are compared with what's halfway, as whole numbers of 2,624 bits on the stack. Nothing is
  allocated for any number.
- The tests' expected values are exact and need neither function: halves of all 2,098 binades with 0, 200, and 900 zeros after them, a digit above, and one below (bulk; 40 of them in the
  fast set), and for any other text a comparison, digit by digit, with what's halfway to the result's neighbours.
- A number is written from `description`'s bytes. Its `.0` needn't be looked for: whole numbers are written as `Int64`, and those too large for that have an exponent.
- Names are compared by their bytes: `é` in one scalar and in two are two names.
- `eraseDeadStack` made an array of zeros and then cleared it; now `secureZero` is what fills it (`InlineArray`'s `initializingWith:`): one `memset_s` of 16,384 bytes at the
  frame's end, in the disassembly too. `SecretScan --strict` finds what it found before in every operation once it's over.

## 2026-12-25: JSON read from an index (`BytesJSON`, `JSONBenchmarks`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

A reader after simdjson's: an index of the text's tokens, 64 bytes at a time, and the values built from it. Baseline `json-index`; "byte by byte" is the module's
first form, still there as the reader that says what's wrong with a text, and measured in the same run. Other builds were running: go by the instructions, though
JSONSerialization's parsing times moved by 7% at most from run to run. p50, per byte of the text read:

| Parse | Byte by byte, instructions | Index | JSONSerialization | Byte by byte, MB/s | Index | JSONSerialization |
|---|--:|--:|--:|--:|--:|--:|
| iperf3's result, 301 B | 271 | **50** | 218 | 58 | **341** | 65 |
| its intervals as cJSON writes them, 8 KB | 196 | **33** | 104 | 82 | **526** | 144 |
| posts, 1.10 MB | 219 | **44** | 124 | 69 | **351** | 110 |
| coordinates, 1.20 MB, half with 15 to 17 digits | 236 | **71** | 204 | 66 | **203** | 80 |
| paragraphs, 1.38 MB, with escapes | 38 | **10** | 94 | 388 | **1,003** | 138 |

The portable build (`./bench portable`: no lookups, no PMULL): 53, 36, 54, 74, and 20 instructions a byte, so it takes the index too.

| Write | Before, instructions | After | JSONSerialization | Before, MB/s | After | JSONSerialization |
|---|--:|--:|--:|--:|--:|--:|
| 301 B | 80 | 73 | 210 | 191 | 217 | 72 |
| 8 KB | not measured | 46 | 150 | not measured | 320 | 96 |
| posts | 36 | **25** | 209 | 369 | 511 | 65 |
| coordinates | 148 | 148 | 494 | 100 | 100 | 25 |
| paragraphs | 24 | **6.4** | 148 | 539 | 1,320 | 92 |

- The index (`JSONIndexer`): each 64 bytes (`ByteBlock`) become five masks (quotes, backslashes, control characters by comparisons; brackets with commas and
  colons, and blanks, by two `tbl` lookups of the bytes' halves); escaped quotes by a subtraction that carries through runs of backslashes; strings by
  the prefix XOR of the quotes (`UInt64.prefixXOR`, one `pmull`); then the tokens' offsets, eight stores at a time. Both quotes of a string are tokens, and the escapes in
  it, so a string without any is known to be one without a look at it. A chunk of 448 bytes at a time, 1 KB on the stack at any size.
- The reader (`JSONIndexReader`) makes each array at its size once, from a stack shared by all of a document's. `Array(unsafeUninitializedCapacity:)` allocated
  through generic code that wasn't specialized, a metadata lookup per array; `reserveCapacity` and `append` are specialized.
- UTF-8 is validated once for the whole text; strings are then copied without validation.
- Numbers: eight digits a step (`RawSpan.asciiDigitRun(at:)`), then one operation on two exact doubles (Clinger; digits up to 2^53, 10^±22), or for 19 digits and
  10^±27, an exact 128-bit product or quotient rounded once. (The standard library read the rest; since then it reads none: the section above.)
- A text that's wrong is read again byte by byte (`JSONScalarReader`, the first form) to say what stands first in it: an error costs both readings.
- Writing: the next byte to escape is found 16 at a time (`firstByteOffset(where:)`), what's before it copied together. Numbers are
  `Double.description`, a string each (its bytes since the section above).
- Allocations for a value: 6 for 301 bytes, 80 for 8 KB (`Thresholds/JSONBenchmarks.*`); escaping into an array with room, none.
- The tests found one wrong number in the first form of this: `0e27` (the integer path shifts out leading zeros, and 0 has nothing else).

## 2026-12-24: keys cleared (`BytesCrypto`, `BytesTLS`, `BytesQUIC`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

What `SecretScan` finds of an operation's secrets once it's over, in 8-byte words, searching all of the process's writable memory. The heap is clean everywhere now; "caller" is the frame that called the operation, which only the caller can
clear (before, the scanner didn't tell it from the rest of the stack):

| Operation | Before | After |
|---|--:|--:|
| QUIC connection | heap 176, stack 553 | 0 |
| QUIC connection closed by its timeout, still there | not scanned | 0 |
| TLS 1.3, AES-128 / AES-256 / ChaCha20 | 784 / 955 / 214 | 0 |
| TLS 1.3, certificate refused | 334 | 0 |
| TLS 1.2 | 775 | 0 |
| TLS 1.3 session ticket, taken, then offered and dropped (`tls-ticket`, 2026-12-28) | not scanned | 0 |
| TLS 1.2, handshake failed, connection still there | not scanned | 0 or 1 |
| AES-GCM / CTR / CBC | 235 / 90 / 105 | 0, caller 68 / 30 / 0 |
| ChaCha20-Poly1305 | 9 | 0, caller 1 |
| HKDF / PBKDF2 / scrypt | 8 / 8 / 8 | 0, caller 8 / 0 / 0 |
| ECDSA P-256 / P-384 / P-521 | 8 / 18 / 32 | 0, caller 8 / 12 / 32 |
| ECDH P-256 / P-384 / P-521 / X25519 | 4 / 6 / 32 / 7 | 0, caller 8 / 12 / 32 / 8 |
| Ed25519 | 4 | 0 |
| RSA-2048 signing, PKCS #12, triple DES | not scanned | 0 |
| RSA-2048 decryption (both paddings, right and wrong), encryption | new, 2026-12-24 | 0 |
| HPKE, a key from PEM | not scanned | 0, caller 8 / 4 |
| ML-KEM-768 | not scanned | stack 4, caller 4 |
| QUIC header masks, alone (in a connection: 0) | 157 | stack 97, caller 30 |

What it costs, before and after (p50):

| | Instructions | Time |
|---|--:|--:|
| TLS 1.3 client handshake (X25519, P-256) | 957 K → 988 K (+3.2%) | 86 → 92 µs |
| The same, RSA-2048 certificate | 652 K → 680 K (+4.3%) | 53 → 60 µs |
| The same, X25519MLKEM768 | 1,087 K → 1,117 K (+2.8%) | 98 → 103 µs |
| TLS 1.2 client handshake | 942 K → 975 K (+3.5%) | 83 → 90 µs |
| HPKE open, P-256, 32 bytes | 472 K → 478 K (+1.3%) | 44 → 44 µs |
| ECDSA sign, P-256 | 151 K → 154 K (+2.0%) | 14 → 14 µs |
| ECDH, X25519 | 250 K → 252 K (+0.8%) | 23 → 23 µs |
| QUIC client, 1 MB sent / received (AES-128-GCM) | 4,714 K → 4,686 K / 3,953 K → 3,946 K | the same |
| TLS client, 4 MB sent / received | the same | the same |

Before and after ran one after the other, with other builds going: go by the instructions. Making a cipher clears its locals: an AES key 1,979 → 2,130 instructions, a CBC decryptor 2,563 → 2,719, sealing with a new GCM key 6,169 → 6,496. Allocation
thresholds, `codegen-gates.tsv` (79), and `ct-gates.tsv`: all as before.

**What clearing doesn't promise:** copies that a caller makes (a `sharedSecret`, a `rawRepresentation`, a password as `String`); copies on another thread's stack, if a connection moves between threads (only the one it ends on is cleared; lanes that seal in parallel clear their own); registers,
and what the system spills of them; padding, which can carry up to seven bytes of a secret that was on the stack before; a process that's killed or leaves by `_exit`.

- **Not cleared on purpose**: passwords handed over as `String`; `HMAC`'s inner digest (it gives away neither key nor MAC, and costs 4% of a short one); HTTP/2 output not yet sent when a connection dies.
- **Checked only by reading**: swurl's `-Z`, proxies, SOCKS, and client certificates (its other paths were scanned: the password was found in ten of ten scenarios before, in none after); the archive packages, but for RAR's reader and ZIP's failed start, which have tests.
- **Decided against**: a heap box for each key (mallocs for each connection and entry), clearing after every record (0.4 µs each, and the key is in use anyway), and `mlock`.

## 2026-12-24: short TLS records (`BytesCrypto`; `short-before` → `short-after`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

Sealing from one buffer into another copies first and takes `seal`'s path for short messages up to 64 bytes, opening `open`'s under 128. ns a record, p50 (rows `TLS seal|open N B …`, one 10,000th):

| Bytes | Seal, AES-128 | Seal, AES-256 | Open, AES-128 | Open, AES-256 |
|--:|--:|--:|--:|--:|
| 16 | 42.4 → **33.7** | 48.5 → **35.8** | 57.3 → **49.5** | 57.5 → **50.0** |
| 40 | 52.6 → **42.4** | 56.1 → **45.7** | 59.0 → **50.1** | 59.5 → **51.6** |
| 100 | 51.6 → 52.5 | 57.2 → 57.8 | 72.8 → **63.9** | 74.9 → **68.3** |
| 200 | 70.5 → 70.9 | 81.5 → 80.6 | 84.3 → 81.5 | 90.4 → 87.2 |

The runs weren't interleaved: 200 bytes to open, which didn't change, came out 3% faster. Sealing 100 and 200 bytes the same way took 3 to 5% more, so those are as they were. Constant-time gates: the same.

## 2026-12-23: AES-GCM (`BytesCrypto`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

A 16 KB record sealed with AES-128-GCM takes 5,214 cycles, not 8,246, and 0.71 of BoringSSL's time: `../../CryptoComparison/RESULTS.md`, "2026-12-23: AES-GCM past the
assembly". Allocations and system calls are the same, and the thresholds as they were.

## 2026-12-23: packet numbers left out (`BytesQUIC`; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

A server that acknowledges what it can't have received is found out by a 1-RTT number that's left out now and then (RFC 9000, 21.4; `NumberSkips`). Old and new built side by side, run in turn, twice,
1 MB with AES-128-GCM (p50):

| | Before | Now |
|---|--:|--:|
| Send | 388–391 µs, 5,943 K instructions | 396–402 µs, 6,013 K (+1.2%) |
| Receive | 236–240 µs, 4,049 K | 246–248 µs, 4,049 K |

Receiving runs the same instructions; its few µs are the runs' own. Still no mallocs. CryptoBenchmarks' thresholds and every codegen gate, set on the M3 Ultra, pass on this Mac unchanged.

## 2026-12-23: a QUIC v1 client transport (`BytesQUIC`; Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, other agents building)

In memory, datagrams of 1,452 bytes (`CryptoBenchmarks`, `QUIC client …`):

| | Receive | Send |
|---|--:|--:|
| AES-128-GCM | 5.4 GB/s | 3.4 GB/s |
| ChaCha20-Poly1305 | 1.16 GB/s | 0.95 GB/s |

No mallocs and no system calls for packets (gated: `Allocations:QUIC_client_packets`). Received bytes are decrypted where they are and copied once, into
the stream's ring; written ones are copied once and stay until acknowledged.

Over loopback the kernel is nearly all of it: 1 GB over HTTP/3 takes swurl 0.9 s of user time and 3.4 s of system time, one `recv` for each of 800,000
datagrams (macOS has no public call that takes several). So what counts is how many datagrams there are. **Path MTU discovery** (RFC 8899) took a
20 MB upload from 18,401 sends to 15,080 (curl's ngtcp2: 15,070), system time from 0.11 s to 0.06 s; with the 9,216 bytes that macOS's loopback
interface takes, about 2,360 sends and 0.01 s. It begins only when 32 KB are left to send, so a small request never pays for a probe.

Not there: 0-RTT, migration, ECN marking, pacing, CUBIC (it's NewReno), the use of NEW_TOKEN, and looking for larger sizes again after a fallback.

## 2026-12-23: TLS 1.2 in the TLS client (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, other agents building)

| Row | Time | Instructions | Mallocs |
|---|---|---|---|
| TLS 1.2 handshake, X25519, P-256 certificate | 91 µs | 1,231 K | 22 |
| TLS 1.2 connection, receive 4 MB (AES-128-GCM, 64 KB at a time) | 536 µs | 11 M | 0 |
| TLS 1.2 connection, send 4 MB | 602 µs | 11 M | 0 |

TLS 1.3, before and after, built side by side: the P-256 handshake 1,248 → 1,252 K instructions, the RSA one 902 → 908 K (a ClientHello that
offers both versions is longer), 22 mallocs both times; receiving, sending, and the record layer's rows unchanged at 11 M (AES) and 33 M (ChaCha20).
Gates: `Allocations:TLS12_client_records` (0 mallocs, 0 system calls), `Allocations:TLS12_client_handshake` (22 mallocs).

Against OpenSSL 4.1.1's `s_server` on loopback, handshakes and data: every suite; X25519, P-256, and P-384 with P-256, P-384, and RSA-2048
certificates; PKCS #1 and either ECDSA hash on either curve; no extended master secret; a client certificate asked for; both versions (1.3
chosen). 20 MB each way with AES-128, AES-256, and ChaCha20, and 100 MB down from nginx, the same by SHA-256.

## 2026-12-23: a TLS 1.3 client (`BytesTLS`; baseline `tls-client`; Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, other agents building)

| Row | Time | Instructions | Mallocs |
|---|---|---|---|
| Client handshake, X25519, P-256 certificate | 93 µs | 1,252 K | 22 |
| Client handshake, X25519, RSA-2048 certificate | 65 µs | 901 K | |
| Connection, receive 4 MB (AES-128-GCM, 64 KB at a time) | 525 µs | 11.0 M | 0 |
| The record layer alone, open 4 MB | 524 µs | 11.0 M | |
| Connection, send 4 MB | 609 µs | 11.0 M | 0 |
| The record layer alone, seal 4 MB, 1 lane | 608 µs | 11.0 M | |

(As of that day: a client now sends X25519MLKEM768 and X25519 shares, so a handshake costs otherwise.) A handshake was both key shares (X25519 and P-256), the shared secret, the key schedule, the certificate parsed and
CertificateVerify checked (no chain: that is `CertificateVerifier`'s), both Finished, over records, against a recorded server.
Records through the connection cost what the record layer costs alone. Gates: `Allocations:TLS_client_records` (0 mallocs, 0
system calls), `Allocations:TLS_client_handshake` (22 mallocs).

## 2026-12-22: CRC-16/ARC folded, code pages 932 and 1252 (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, under load)

A byte at a time, CRC-16/ARC ran at about 400 MB/s, longer than LHA's decoder takes for the bytes it checks. It folds with `pmull` from 64 bytes now
(`CRCFold`, moved here from BytesCompression; the constants are x^(d+63) and x^(d-1) mod P in the top 16 bits of each lane), with slicing by 8
below that, and by 16 in portable builds.

| CRC-16/ARC | Instructions | Time | |
|---|---:|---:|---|
| 256 KB × 128 | 9.46 M | 0.79 ms | 42 GB/s |
| 1 KB × 32 K | 14 M | 0.61 ms | 55 GB/s |
| 64 B × 512 K | 72 M | 2.8 ms | 12 GB/s |
| 256 KB × 128, `Portable` | 160 M → 128 M | 12–13 → 8.4 ms | 2.8 → 4.0 GB/s: slicing by 16 (4 KB more of tables, only in the builds without the folded form) |

`CodePage932`'s table is 18.8 KB of constant data. Its `Evidence` was tried on 40 French, German, Spanish, and Nordic words in code pages 437 and 850, Latin-1,
and Mac Roman, each alone and all together: none is taken for Japanese; of ten Japanese names, eight are alone, and all ten together.

## 2026-12-21: `CryptoBenchmarks`, BytesCrypto's rows in one target (M3 Ultra 24P+8E, macOS 27.3, Swift 6.4.4, other agents building: counts only)

**Where the rows went.** BytesCrypto's benchmarks are the `CryptoBenchmarks` target here
(`Benchmarks/CryptoBenchmarks/`, `./bench --target CryptoBenchmarks`). They were:

- BytesCompression's `CompressionBenchmarks` (ciphers and AEADs, TLS records, SHA/HMAC/HKDF/PBKDF2, scrypt, X.509,
  ECC, RSA): their older numbers are in `../BytesCompression/.benchmarkBaselines/CompressionBenchmarks/`, the last
  `g3-before-move`, and in BytesCompression's RESULTS files. The two deflate + TLS pipeline gates and the pipeline
  rows stay there (Bytes can't depend on BytesCompression).
- This package's `BytesBenchmarks` (SHA-224, BLAKE2s/sp, MD5, ECDSA signing, RSA-PSS): older numbers in
  `.benchmarkBaselines/BytesBenchmarks/`, the last `g3-before-move` (its filter missed the BLAKE2 rows, which moved
  unchanged). `BytesBenchmarks` has no crypto rows now.

The first baseline is `.benchmarkBaselines/CryptoBenchmarks/g3-after-move` (147 rows). Row names are unchanged, so
`Tools/bench-table` lines them up across the two packages' baselines by name. Instruction counts and mallocs of
every Bytes row are the same before and after the move (within 0.1%: ChaCha20-Poly1305 seal 16 KB 8.004 → 8.008 M);
only two CryptoKit rows moved, +2–3% (ChaCha20-Poly1305 seal 64 B, HKDF-SHA256 32 B), the reference's noise.

| Row | Instructions, `g3-before-move` | `g3-after-move` |
|---|---:|---:|
| AES-128-GCM seal 16 KB (x64): Bytes | 2.499 M | 2.499 M |
| SHA-256 1 MB: Bytes | 1.641 M | 1.641 M |
| SHA-224 1 MB: Bytes | 1.640 M | 1.640 M |
| MD5 1 MB: Bytes | 10.0 M | 10.0 M |
| ECDH P-256: Bytes | 489 K | 489 K |
| ECDSA sign P-256: Bytes | 190 K | 190 K |
| RSA verify 2048 SHA-256: Bytes | 182 K | 182 K |
| scrypt N=2^14 r=8 p=1: Bytes, scratch | 194 M | 194 M |

**Gates.** 26 in `Thresholds/CryptoBenchmarks.Allocations:*`, every one counting mallocs and system calls: the 15 from
BytesCompression (renamed `CryptoBenchmarks.…`), the 3 from BytesBenchmarks (ECDSA signing, MD5, RSA-PSS), and 8 new
ones (AES-CTR, the CBC decryptor, BLAKE2s/sp, SHA-224, AES-256-GCM, HPKE seal, PEM P-256 parse, ParallelCiphers).
`./bench thresholds check --target CryptoBenchmarks --filter 'Allocations:.*'` passes. All zero but two:

- **PEM P-256 public key parse: 3 mallocs**, no system calls: `PEM.decode` returns the DER as an array, from
  `decodeAll`'s array of blocks. Its threshold is 3, so removing them shows as an improvement (the API pass's to take).
- **ParallelCiphers, 1 MB on 4 lanes** (AES-CTR twice, AES-256-GCM and ChaCha20-Poly1305 sealed and opened): 42–44
  mallocs and 35–42 system calls an iteration, about 7 and 6 per call, all `DispatchQueue.concurrentPerform`'s (the
  ciphers' lane results are an `InlineArray`). Its threshold holds them near that (±8 mallocs, ±16 calls at p90).

**Rule checks (G4).** Registration: `time .build/release/CryptoBenchmarks --filter NOTHING` 0.2 s wall, 0.01 s CPU.
The longest row, scrypt N=2^20 (scratch), runs 3.6 s end to end (setup's 1 GiB, a warmup, two iterations); the whole
target, 147 rows, 56 s. Fixtures are `Lazy` values made in `setup:`. Setups now check what they didn't: AES-CTR
(first and last blocks from `encrypt(_:)`), CBC decryption and PBKDF2 (CommonCrypto), HMAC-SHA1 (CryptoKit), TLS
seal (records opened back), scrypt N=2^14 (RFC 7914's answer) and p=4 (one lane's key); N=2^20 isn't checked (a
fourth 1.2 s run would pass 5 s; the same code as 2^14).

## 2026-12-21: SE-0525 safe loads (Bytes core) (`bc-se525-before` → `bc-se525-after`; M3 Ultra 24P+8E, macOS 27.3, Swift 6.4.4)

In Bytes' core. The rule: convert only where SE-0525's
checked form (`RawSpan.chunks(of: InlineArray<n, UInt8>.self)` read by `bitCast`, or `load`/`storeBytes`) compiles the
same or better. One run each, under other agents' load: judge by instructions. New rows: `Adler-32 checksum(_:)` at
16 B, 64 B (512 Ki checksums an iteration) and 1 MB (32 an iteration). `bc-se525-after` measured the views, since
reverted.

| Row | Instructions before | With `chunks(of:)` views | Change | Time |
|---|---|---|---|---|
| Adler-32 checksum(_:), 16 B | 67.0 M | 78.0 M | +16.4% | −3.7% |
| Adler-32 checksum(_:), 64 B | 44.0 M | 60.0 M | +36.4% | +30.1% |
| Adler-32 checksum(_:), 1 MB | 6.844 M | 6.849 M | +0.1% | −2.0% |

- **Adler-32: reverted, unchecked.** The views (a 32-byte one for the portable loop, a 128-byte and a 64-byte one for
  the UDOT loop) kept both inner loops' code (`Tools/loops`: 26 instructions with 16 `udot` and 4 `ldp`; 16 with one
  `ldp`), with the checks in the outer loops (per 64 KiB or 2 KiB), but setting the views up cost 21 instructions a call
  at 16 bytes and 30 at 64. The comment in `Adler32.swift` says so.
- **`CRC32.updateRegister(_:bytes:)`: converted** for its 16-byte blocks (a `chunks(of: InlineArray<16, UInt8>.self)`
  view read as `SIMD2<UInt64>`): the loop went from 8 instructions to 6 (`ldp`, two `crc32x`), and the function from 52
  instructions to 43, with no `brk`. Its tails stay unchecked: checked `load(fromByteOffset:as:)`s kept a compare and a
  trap each (2 `brk` even with guards written `end - offset >= size`). The CRC-32 rows don't call it (`checksum(_:)`
  folds through `_hardwareUpdate`) and didn't change; the gate is static.
- **`Shuffle.unpack`, `GroupShuffle.unpack`: left unchecked.** Their loads overlap (64 bytes every 40–56, 16 bytes every
  10–14), which a view's disjoint chunks can't express. Comments at both sites.
- **E3: nothing to convert in the core.** Its `withUnsafeBytes(of:)` sites hand a value's bytes to a closure
  (`ByteGroup.withBytes`, `Array.append(_:as:_:)`) or a pointer to `_utf8Errors` (`UTF8Validation`), and aren't value
  reads; the one value read, `Load.lowBytes` (a generic `R` of 9–15 bytes from a `UInt128`), can't be a `bitCast` (the
  sizes differ), and its comment already gives the checked form's measured +46%.
- **Not attempted in this pass:** the cursors (`Load.native/little/group`, excluded by the plan), `CRC32._foldShort`,
  `ByteScan`'s and `BytesReader`'s/`BytesWriter`'s vector scans and copies, and `BitRegister`/`BitBuffer` refills.
- Gate (`codegen-gates.tsv`): `CRC32.updateRegister(_:bytes:)` requires `crc32x`, `ldp`, and forbids `bl`, `brk`.
- Tests: Adler-32 at every length 0–640 from starts 1, 3 and 7, both ending where the array ends and followed by more
  bytes; CRC-32's `updateRegister(_:bytes:)` test (every length to 70, every start to 16) also ends at the array's end.

## 2026-12-20: small CRC-32, short-match copies without division, SE-0524 (`ci-w0-before` → `ci-w0-after`; M3 Ultra 24P+8E, macOS 27.3, Swift 6.4.4)

Three items of the codecs' round of 2026-12-20. One run each, the machine
otherwise lightly loaded (load ~3): instructions are exact, times ±5–10%. The CRC rows are 512 Ki checksums of the
same input per iteration (new rows, added before the baseline), so they measure back-to-back throughput, where
out-of-order execution overlaps one call's chain with the next.

**#3: CRC-32 of 64–255 bytes folds with four accumulators.** Below the 256-byte threshold `_hardwareUpdate` ran one
`crc32x` chain (3 cycles a word). Now 64–255 bytes take `_foldShort`: four 16-byte accumulators folded 64 bytes a
step (`fold512`), combined with `fold128`, the remaining 16-byte blocks folded in, two `crc32x` to reduce, then the last
0–15 bytes by `crc32x`/`crc32w`/`crc32h`/`crc32b` (no byte loop).

| Row | Instructions | Time | ns per checksum |
|---|---|---|---|
| 64 B | 39.0 M → 36.0 M (−7.7%) | 2,290 → 1,694 µs (−26%) | 4.37 → 3.23 |
| 96 B | (new) 45.0 M | 1,827 µs | 3.48 (single chain: 5.43) |
| 128 B | 56.0 M → 51.0 M (−8.9%) | 3,396 → 2,087 µs (−39%) | 6.48 → 3.98 |
| 200 B | 75.0 M → 62.0 M (−17%) | 5,370 → 2,357 µs (−56%) | 10.2 → 4.50 |
| 255 B | 106 M → 80.0 M (−25%) | 9,273 → 2,595 µs (−72%) | 17.7 → 4.95 |
| 256 KB | 8.41 M → 8.41 M | 403 → 422 µs (noise: same code) | |

Chosen by measurement over the plan's first form, three interleaved `crc32x` chains merged by `pmull` with
x^(8m − 33) (correct, every length 0–600 at 17 starts; probe baselines `ci-w0-probe-single`, `-chains`, `-fold`, one
binary each, rows at 64/72/80/96/128/200/255 B):

| Bytes | single chain | three chains | four-lane fold |
|---|---|---|---|
| 64 | 44 M, 2,316 µs | 47 M, 1,749 µs | 36 M, 1,710 µs |
| 96 | 52 M, 2,849 µs | 57 M, 2,204 µs | 45 M, 1,842 µs |
| 128 | 61 M, 3,527 µs | 65 M, 2,660 µs | 51 M, 2,109 µs |
| 255 | 112 M, 9,298 µs | 98 M, 5,276 µs | 80 M, 2,611 µs |

The chains do more instructions than one chain (three address streams, the merge) and stay bound by the one CRC unit
(a `crc32x` per cycle at best); the fold puts the work on the four vector pipes. The fold already wins at 64 bytes,
so the crossover is at or below 64: the threshold is 64 (`shortFoldThreshold`; under 64 there aren't four
accumulators' worth: a two-lane fold for 32–63 is an open lead). Gate: `CRC32\._hardwareUpdate\(` requires
`vector128,pmull,pmull2,eor3` (the inlined fold loop) besides `crc32x`; no `swift_once`, no calls but `_fold`'s.
End to end this is small: about 10 ns saved per 200–255-byte checksum (1 ns at 64), against a file's creation in tens
of microseconds; it shows only in in-memory work over many small records.

**C5: `copyShortMatch` without divisions.** Matches over 32 bytes at distances 1–15 computed `16 − 16 % d` and
`32 − 32 % d`; both now come from 30 bytes appended to `_shortMatchIndices` (step and start per distance, one `ldrh`).
Bytes' back-reference rows: 3–32 B −2.9% instructions (137 K → 133 K), 3–258 B flat (35–38 K) with times within
noise. Those rows pass a loop-invariant distance, so the compiler had hoisted the division out of their loop: the
gain is in decoders, where the distance changes per match. Gates in `BytesCompression/codegen-gates.tsv` forbid
`sdiv,udiv` in `InflateStream.decodeSymbols(64)?` and `BrotliStream.decodeCommands(Fast)?`; with a division put back
both failed (`sdiv` in inflate's loop, `udiv` in Brotli's), so they bite. A Bytes-side gate on the benchmark's
`copyBackReferences` was dropped: it passed with the division back (hoisted). BytesCompression's own before/after
is measured in its wave-1 baselines.

**SE-0524: the last two `withUnsafeTemporaryAllocation` sites** (`GroupShuffle.pack`, the staged `forEach` in
`BytesReader`) now use `withTemporaryAllocation(of:capacity:)`: the output span zeroed once (`append(repeating: 0,
count:)`), then rewritten per chunk through its `mutableSpan` (checked stores, a raw view for the vector loads and
stores). Same machine code where it counts: the 36 `vector128` loops of the `forEach`, `groupWorkload`, and
`groupWriteWorkload` specializations are unchanged instruction for instruction, and every row is +0.0%
instructions (`forEach(Byte3/Byte6…)` 4.11 M / 2.19 M, `Write: Byte3/Byte6` 1.49 M / 3.93 M, `Bandwidth: Byte3/Byte6`
4.07 M / 2.10 M), times within noise. Kept.

## 2026-12-11, mallocs round total (`sweep-after` → `round-after`, quiet machine; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

A1's rows held on the quiet machine: Async append 4x stage 3 → 0, copy stage in 64 KB calls 5 → 0, copy stage in one
call 1 → 0, limiter uncontended 1 → 0. Every `Allocations:` gate re-taken from `round-after` is unchanged (0, and the
`for-in` canary 1). The hand-off rows remain parks by design and ungated (index pool syscalls 4,065 → 2 and queue
20,000 → 29,000 in this pair: scheduling). Run through `./bench optimized`: a plain `benchmark` also runs
`CryptoTiming`, which isn't a benchmark and fails the run. Times drifted 12–20% between the two runs on rows nothing
touched: no time claims.

## 2026-12-11, mallocs round A1: lazy `WaiterQueue`, `forEachClaimed` by the work, one-allocation `RawStorage` (baselines `a1-before` → `a1-after`; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under other agents' load: counts only)

Lessons: `LESSONS.md`, "Mallocs and system calls toward zero".

- **`WaiterQueue`**: the oldest element waits in a slot of its own; the ring behind it is made the first time two
  wait at once, at the capacity `init` reserved (it doubled up from 1 before the plan's review caught it), and doubles
  only past it. `removeAll(where:)` puts one match in the result's own slot (no allocation; it was a new queue per
  match: RAR's 252 and 7z's 47 per run) and makes the result's ring once for more; `removeAll()` moves one element to
  the result's slot, or gives the ring away (0 mallocs; it allocated a same-size replacement). `popFirst` on an empty
  queue is still one compare.
- **`forEachClaimed`**: no worker task (4 mallocs) starts once every item is claimed, and a worker makes its state
  (and result) at its first claim. The claim stays in the worker, not the parent: an item held by a task that hasn't
  run would start after later ones, and an ordered ticket's waiter would wait on it (the review's finding).
- **`RawStorage`** is a struct over a `ManagedBuffer` whose tail is the bytes: one malloc per storage, not two.
  Page-aligned (by a page of padding) above `residentFloor`, 16 bytes below, any power of two when asked. Clients
  compile unchanged.
- Benchmarks: the append rows' output and the uncontended limiter are made when registering, not in the measured
  closure (which runs once per iteration). The `for-in` row stays at 1: compiler bug 22's canary.

| Row | Mallocs before | after | Instructions before | after |
|---|---:|---:|---:|---:|
| Async: limiter, uncontended (x10,000) | 1 | 0 | 683 K | 681 K |
| Async append: copy stage, 4 MB in one call | 1 | 0 | 792 K | 790 K |
| Async append: copy stage, 1 MB in 64 KB calls | 5 | 0 | 445 K | 235 K |
| Async append: 4x stage, 1 MB in one call | 3 | 0 | 1,325 K | 778 K |
| Allocations:Read: for-in Bytes (UInt8) | 1 | 1 | | |
| BytesCompression `Allocations:Stream_bzip2_parallel_8MiB` / `32MiB` | 132 / 137 | 114 / 118 | | |
| BytesCompression `Allocations:Stream_xz_parallel_8MiB` / `32MiB` | 143 / 145 | 124 / 126 | | |
| BytesCompression `Allocations:Stream_zstd_parallel_8MiB` / `32MiB` | 140 / 140 | 122 / 122 | | |
| BytesCompression `Stream source * : in order` (6 rows) | | | | ±0.2% |

The stream rows' −18/−19 come with no change to BytesCompression: one malloc fewer per `RawStorage` (slots, read
buffers, scratch, pools) and per waiter queue nobody waits in. `--allocation-stacks` on "copy stage, 1 MB in 64 KB
calls": 5 per iteration, one stack (`Array.reserveCapacity` from `append(receivingUpTo:)`, the array made in the
measured closure) → 0. Every `Allocations:` gate unchanged.

The contended rows (queue to 4 consumers, index pool, limiters with 8 and 32 tasks, handoff) are parks and wakes by
design: their instructions and system calls swing by whether tasks happened to run at once (the 32-task limiter read
1 M and 43 M instructions in two runs of the same code) and say nothing about these changes. They're documented, not
gated. Codegen: `Tools/loops` on BytesCompressionAsync's `ParallelStreamSource` (decode, `emitBZip2`, `produceFrames`,
`read`) found the same loops with the same verdicts; `emitBZip2`'s per-block outer loops grew 3–5% (a storage is three
words, not one), and the in-order rows' instructions didn't move. `RawStorage.init` is now called out of line (it was
`swift_allocObject` plus `swift_slowAlloc` inline).

## 2026-12-11 sweep: everything since 26c0059 (baselines `sweep-before` → `sweep-after`, and `-portable`; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

A before/after sweep of the change set after 26c0059 (the shared primitives, `BitRegister`, `CanonicalCode`,
BytesCrypto's AES-CBC, BLAKE2, PBKDF2, the UTF-8 prefix): both suites, optimized (`./bench`) and portable (`./bench
portable`, its subset), in a worktree at 26c0059 and in a frozen copy of the working tree, one after the other.
Judged by instructions and mallocs only (Spotlight and another agent's tests were running). Of 416 rows (optimized)
and 206 (portable), these moved more than 1% at the p50; no malloc count changed; the zero-malloc gates pass
(`thresholds check`).

| Row (p50s, `Tools/bench-table`) | Instructions before | after | change |
|---|---:|---:|---:|
| Async: index pool, 8 tasks x 1,250 over 2 indexes | 40 M | 45 M | +12.5% |
| Async: limiter, 32 tasks x 300 through 1 permit, 2 waiters reserved | 44 M | 47 M | +6.8% |
| Async: queue, 100,000 elements to 4 consumers | 88 M | 109 M | +23.9% |
| Portable: Span copies: 32 B, write(_: RawSpan) | 80 K | 81 K | +1.2% |

None is the change's. The contended async rows count every thread's spinning and parking: their minimums didn't move
(index pool 2.688 M both, limiter 965 K → 984 K) and their system calls range from 2 to 6,700 within one run;
`AsyncHandoff`, `AsyncQueue`, `AsyncIndexPool`, and `AsyncLimiter` are unchanged (sources, and `Tools/calls`
identical in both binaries). Two more rounds of the handoff and queue rows, alternated, overlap (handoff minimums 33.3–37.8 M
before, 39.0–40.5 M after, the same code; queue 54.5–73.7 M and 57.5–70.4 M). The span copy's minimum is unchanged.
One row moved at its minimum and not its p50: `Hex: String(hexadecimal:), 1 KB (×4 K)`, 21.17 → 21.45 M (+1.3%,
about 68 instructions a call, none at 32 B); the encoder (`_Hexadecimal.encode`) and its callers are the same machine
code in both (`Tools/loops`, `Tools/calls`), so the rest is the standard library's string allocation and validation
of the 2 KB result, which moved with the binary. For an idle-machine look.

## 2026-12-11, M3 Ultra (macOS 27.2.1, Swift 6.4.4): `BitRegister` and `HuffmanTable.CanonicalCode`

New public API for decoders that keep their bits in registers (`BitRegister<Order>`, `StaticBitOrder`,
`MostSignificantFirst`, `LeastSignificantFirst`) and build canonical codes from any lengths, over-subscribed or
incomplete (`HuffmanTable.CanonicalCode<Entry>`, `HuffmanTable.OutOfRangeCodes`). They have no benchmarks of their own:
their users are measured in `BytesCompression/RESULTS.md`, 2026-12-11 (RAR5 −2.7% to −11.8% in instructions, bzip2
0.0 to −0.04%), with `Tools/calls` showing nothing of either left as a call in the decode loops.

## 2026-12-05, M3 Ultra: a benchmark pass, `@export`, and bounds that wrapped

Baselines `m3u-1205-before` (the tree before any change, from a snapshot) → `m3u-1205-after`, each in the three builds
(`-portable`, `-portable-no-c`); Swift 6.4.4, Xcode 27.3. Other sessions kept the load at 3–28, so instruction counts
carry the claims; times only from interleaved runs. What was deferred: the list at this section's end (codec items in
`BytesCompression/RESULTS.md`, 2026-12-05); lessons: `LESSONS.md`, 2026-12-05.

What changed: bounds checks that wrapped near `Int.max` (`BytesWriter.copy(fromDistance:count:allowingOverrun:)`,
`RawSpan.commonPrefixLength`, bit-field offsets), compared without wrapping; BytesCrypto's partial blocks without byte
loops, GCM tail counters, TLS records without three copies of the AEAD, AES key schedule on `aese`, P-384's borrow
chain and squares, RFC 6979 specialized per hash, scrypt without a zeroing pass; CRC-32's wrappers `@inlinable`; 535
generic declarations and internal stored properties of public types `@export(implementation)`.

Instructions, every row of the three builds compared: only these moved more than 3%, all down (the rest within ±0.5%,
except contended Async rows, which swing 2–40× between runs):

| Benchmark | before | after | change |
|---|---:|---:|---:|
| ECDSA sign P-384 | 3.09 M | 2.58 M | −16.6% |
| ECDSA sign P-256, RFC 6979 from a SHA-256 digest | 233 K | 209 K | −10.3% |
| LEB128: 1-4 B, read | 2.19 M | 1.99 M | −8.7% |
| LEB128: 1-4 B, read(requiringMinimal: true) | 2.27 M | 2.08 M | −8.4% |

LEB128's gain is `@export`'s: Bytes no longer emits the generic `read(LEB128.self)`, so `_readLEB128` stopped being a
thunk to a signature-optimized copy. The crypto rows, with CryptoComparison's (AES-GCM small messages −4 to −10%,
every P-384 operation −15 to −17%), are in `CryptoComparison/RESULTS.md`.

- **The bounds fixes cost nothing measurable here**: back-reference and span-copy rows, three interleaved rounds of
  before and after, cross over within noise (separate runs had shown +4–10%, which was load). One extra instruction per
  copy does show in BytesCompression's Brotli decode (+0.8–2.1% instructions; `BytesCompression/RESULTS.md`).
- **`@export(implementation)`**: `__text` of BytesBenchmarks 2,854,096 → 2,471,144 B (−13.4%), Base64Benchmarks
  1,769,740 → 1,411,176 (−20.3%), CompressionBenchmarks 3,887,784 → 3,512,800 (−9.6%): unspecialized generic copies
  and unused accessors no longer linked (baselines `m3u-1205-preexport` → `m3u-1205-export`: every row equal but
  LEB128's). That was 613 declarations; 78 of them, members of internal or `package` types, went back to
  `@inlinable`/`@usableFromInline` (a 6.5-dev compiler crashes on them under `-enable-testing`: `LESSONS.md`), and with
  the pass's other changes the binaries end at 2,490,884 B (−12.7% from before), 1,425,296 (−19.5%), and 3,556,300
  (−8.5%). Tests pass on both toolchains.

**Deferred by the pass's review, with the reason** (labels are the review's):

- A3: CRC-32 under 256 B by three `crc32x` streams merged with `pmull` (~2× at 128–255 B): new hot code for a size
  the codecs rarely checksum alone; the `@inlinable` wrappers took the call overhead.
- A4: `HuffmanTable.build`'s scratch zeroing: under 1%.
- B1-5: PBKDF2's per-iteration overhead (677 against 214 instructions): a dedicated loop, medium effort. PBKDF2 is
  ZIP's AES key derivation, 1,000 iterations once per encrypted entry: worth doing for archives of many small
  encrypted files.
- B1-8: decrypting TLS records in parallel: a design, not a fix.
- B2-4: a dedicated P-256 order product (−3–8%): new constant-time code, needing its own review cycle.
- B2-5: P-384 inversion chains: ~1%.

## 2026-11-29, M3 Ultra: probes again

`Tools/probe all` on the idle M3 Ultra (load 1.98 at the start), Bytes at commit `331729b` (clean tree), saved as
`Tools/probes/results/M3-Ultra-2026-11-29/` (extra tables in `extra/`: `tbl`/`tbx` reruns and `Tools/cpu-probe`'s
`freq`, `insn`, and `bandwidth`). Compared with `M3-Ultra-2026-11-20/` (`Tools/probe compare … --min-change 5`).

| | |
|---|---|
| Machine | `Mac15,14`, 24 P + 8 E, 256 GB; macOS 27.2.1 (26B131), Xcode 27.3 (27C5035i), Swift 6.4.4, clang 21.0.0 |
| Caches | P: L1D 128 KB, L1I 192 KB, L2 16 MB per 6 cores; E: 64 / 128 KB, L2 4 MB per 4; SME and SME2 absent |
| Clock | 4.05 GHz (`insn-clock.tsv`: 4.04–4.05 in three runs; `cpu-probe freq` 3.99, its `insn` header 4.03) |

**What didn't change** (within noise): every instruction row but two, below; memory latency (L1 1.00 ns, L2 3.7–9.4 ns,
DRAM 121–130 ns); one-thread read 130 GB/s peak (32 KB), 78 GB/s at 256 MB; stores 124 GB/s; multi-thread read about
254 GB/s from 16–20 threads (250.6 at 32); segment counts (no one-segment rows at any lane count); encoding by lanes.
Rows that did move are in the 16–96 MB latency range (system-level cache with page walks, ±20–50%) and 2–6-thread read
bandwidth (0.86–0.92x, about 10% of run-to-run variation here).

| Instruction row | 2026-11-20 | 2026-11-29 |
|---|---|---|
| `tbl` 4 registers, per cycle (16 chains / 8 chains) | 1.08 / 0.91 | 1.29 / 1.01; reruns 1.29 / 1.30 and 1.08 / 1.33 |
| `tbl` 3 registers, per cycle at 8 chains | 1.59 | 1.99; reruns 1.70, 1.74 (2.0 at 16 chains in every run) |
| `tbx` 4 registers, per cycle at 8 / 16 chains | 0.79 / 0.97 | 1.00 / 0.79; rerun 1.00 / 1.00 |

Neither is a hardware change: `tbl` with 4 registers is **bimodal** (1.08–1.39 a cycle across runs, including 1.33–1.39
in two other idle runs on 2026-11-20), and 11-20's `tbl` 3 row was taken under load. Read the table in the
write-up as a range.

**What changed**, from Bytes (not the hardware):

| Row | 2026-11-20 | 2026-11-29 | Ratio |
|---|---|---|---|
| CRC-32, 256 KB | 73.1 GB/s | 85.0 | 1.16 |
| CRC-32, 1 MB | 73.4 | 85.6 | 1.17 |
| CRC-32, 4 / 8 / 32 MB | 75.1 / 75.2 / 77.0 | 84.4 / 85.2 / 84.3 | 1.12 / 1.13 / 1.09 |
| CRC-32, 64 B / 1 KB | 16.1 / 67.7 | 15.2 / 63.4 | 0.94 (noise-sized) |
| Adler-32, 1 MB | 101.2 | 106.3 | 1.05 (noise) |
| Decoder, dickens level 1, 1 / 8 / 32 lanes | 12.0 / 1.7 / 0.7 ms | 10.7 / 1.6 / 0.6 ms | 0.89 / 0.94 / 0.86 |
| Decoder, mozilla level 1, 8 / 32 lanes | 8.0 / 2.7 ms | 7.5 / 2.4 ms | 0.94 / 0.89 |

Across the `segments.tsv` rows that moved 5% or more, the decoder's time is 0.83–0.95 of 11-20's (5–17% faster, mostly
5–10%; a few 0.1 ms rows go the other way, 1.09–1.17, from the table's resolution). Commits since the 11-20 set that may
explain it: for CRC-32, `7966eda` (2026-11-27: the fold with 12 accumulators, the 2026-11-27 section's
`crc-old-1` → `crc-new-{1,2}`, 1,000,003 bytes 17.2 → 15.3–15.6 µs on the M1 Max; it also touched `CRC32Tables.swift`) and
earlier changes to `CRC32.swift` (`e76938e`, `425420e`, `10c3fda`); for the decoder, the compression commits `e76938e`,
`7966eda`, `331729b`. Not bisected, so only "may". Write-up with the M1 Max comparison: `Writeups/M1-Max-vs-M3-Ultra.md`.

New rows in `extra/cpu-probe-insn.tsv` (4.03 GHz; latency, per cycle): `umaxv.16b` 3, 4; `sri.16b` 2, 3.9; `shrn.8b` 3, 4;
`addp.16b` 2, 4; `cmhs.16b` 2, 4; `tbx` 3 registers 4, 1.22; `sha1c` 4, 0.25; `ld4` 64 B 0.50; `ld1` ×4 64 B 0.72.
`cpu-probe bandwidth` by threads: reads 168 GB/s at 1 thread and 3,558 at 24 from 32 KB each; 115 and 2,277 from 1 MB;
124 at 1 thread, 192 at 24, 241 at 32 from 256 MB; stores from 32 KB 107 and 647 at 24.

## 2026-11-28, last: phase 3's primitives against swift-crypto 5.2.0 and BoringSSL (M1 Max, idle)

swift-crypto on Darwin re-exports CryptoKit for everything in `Crypto` (no switch builds its BoringSSL backend there in
5.x), so its ECDSA is CryptoKit's; its `CryptoExtras` RSA runs on BoringSSL on every platform. BoringSSL (the
`CCryptoBoringSSL` that swift-crypto 5.2.0 ships, with its assembly) is also called directly: what swift-crypto runs on
Linux, without its wrappers. swift-crypto has no SHA-224. One interleaved run of a clone of this package
(`~/Scratch/swiftcrypto-compare.noindex/Bytes`, `Benchmarks/BytesBenchmarks/SwiftCryptoComparison.swift`, swift-crypto
cloned beside it with its BoringSSL target made a product); p50:

| Row (64-byte message) | Bytes | CryptoKit = swift-crypto on Darwin | BoringSSL (swift-crypto off Darwin) | Security / CommonCrypto |
|---|---:|---:|---:|---:|
| ECDSA sign P-256 | 168 µs, 2.04 M instr. | 127 µs, 1.93 M | **18 µs, 0.17 M** | — |
| ECDSA sign P-384 | 548 µs, 8.23 M | 338 µs, 4.49 M | 377 µs, 5.76 M | — |
| RSA-PSS verify 2048, SHA-256 | 17 µs, 0.30 M | — | swift-crypto: 15 µs, 0.20 M | 193 µs, 2.81 M |
| RSA-PSS verify 4096, SHA-256 | 58 µs, 1.03 M | — | swift-crypto: 51 µs, 0.70 M | 679 µs, 9.92 M |
| SHA-224, 1 MB | 501 µs, 1.64 M | — (none) | 447 µs, 1.91 M | CommonCrypto 436 µs, 1.96 M |

- **P-256 signing is 9× behind BoringSSL**: its `ecp_nistz256` multiplies the generator by comb tables precomputed
  for it (a fixed-base multiplication of additions alone), in Montgomery form, with assembly field arithmetic. Ours
  (and CryptoKit's) multiply by the generator as by any point. P-384, where BoringSSL has no such tables, is 1.45× behind
  it, the field arithmetic's gap measured before (RESULTS-ecc.md). Open-Items 41.
- **RSA-PSS verification** is 1.1–1.15× behind BoringSSL (its Montgomery multiplication in assembly) and 10–12× ahead
  of Security.
- **SHA-224** runs the fewest instructions but is 12–15% slower than both: SHA-256's block function, so SHA-256's gap
  (not investigated here: instructions aren't the limit, so `Tools/counters` would be the next step).

## 2026-11-28, latest: ECDSA signing, RSA-PSS, SHA-224, and constant time checked (M1 Max)

Signing, RSA-PSS, and SHA-224 are `package` (no client outside
Bytes), so their rows are in `BytesBenchmarks` here (baseline `cc-phase3`; SHA-224's numbers below were measured in
BytesCompression's `CompressionBenchmarks`, baseline `cc-sha224`, before it became `package` and its rows moved here).

| Row | Bytes | Reference | Instructions (Bytes / reference) |
|---|---:|---:|---:|
| ECDSA sign P-256 (hedged), 64 B | 165 µs | CryptoKit 126 µs | 2.04 M / 1.93 M |
| ECDSA sign P-256, RFC 6979 from a SHA-256 digest | 167 µs | — | 2.04 M |
| ECDSA sign P-384 (hedged), 64 B | 542 µs | CryptoKit 338 µs | 8.23 M / 4.49 M |
| RSA-PSS verify 2048 SHA-256, 64 B | 18 µs | Security 193 µs | 0.30 M / 2.81 M |
| SHA-224 1 MB | 476 µs | CommonCrypto 423 µs | 1.64 M / 1.96 M |

Signing and PSS verification allocate nothing (two new zero gates). P-384's gap is its field arithmetic's (ECDH and
verification have it too, RESULTS-ecc.md). SHA-224 is SHA-256's block function: the same instructions to the thousand.

The generic signing entry, `signature(digest:hashedWith:)`, first cost 14.9 M instructions a P-256 signature: called
from another module with `H` generic, its whole body, the curve arithmetic included, ran unspecialized (Swift doesn't
specialize partially). The nonce generator stays generic in `H`; the curve arithmetic is called from P256/P384, where the
curve is concrete: 2.04 M.

Constant time (`Tools/ct-check` with `CryptoTiming`, 5 repeats, 8 secrets: 1, 2, n−1, n−2, 2^(bits−1)−1, 2^(bits−1),
two random): instructions per operation the same across secrets for P-256 and P-384 ECDH, signing with a given nonce,
signing with RFC 6979's nonce per key, and key derivation (after the review's fixes: spreads 92–221 instructions against
noise of 55–315 per 1.9–8.3 M, the noise now the gap between each secret's two smallest runs; the positive control, ECDSA
verification over different digests, differs by 3,459 against noise 63).
Statically (`Tools/calls --branches`, each forward branch traced to its compare): P-256 and P-384 `multiply`, the
scalar inversion (`power` over n), and the signing step branch only on loop counters, the first window, bounds traps, the
stack guard, the public exponent's bits, and x(kG) ≥ n, r = 0, s = 0 (all public once the signature is). No C value
barrier needed. PSTATE.DIT (data-independent timing) costs +0.08% cycles on a P-256 signature and +0.2% on a P-384 ECDH,
both within noise: set around every private-key and nonce operation.

**HMAC clears its padded key** (the phase 3 review): `memset_s` once per HMAC made, about 60 instructions
(BytesCompression baselines `cc-hmac-nowipe` → `cc-hmac-wipe-block`): HMAC-SHA256 over 64-byte messages, a MAC made
per message, 21.0 → 22.0 M (+4.8%, still 15× fewer than CryptoKit's 341 M); HKDF-SHA256 32 B ×1000 2.43 → 2.55 M
(+5.2%); bulk HMAC and PBKDF2 (one MAC, copied per iteration) unchanged; allocation gates 0. Clearing only the block
(64 of the buffer's 128 bytes) saved 10 K of the 137 K: the call is the cost. Kept: the buffer is the key itself (TLS's
secrets go through it).

## 2026-11-28, later: one AEAD protocol for TLS and HPKE; fixed-size key forms; `SecretBytes` (M1 Max)

(Baselines `cc-before-aead` → `cc-after-aead` in
BytesCompression's `CompressionBenchmarks`.) TLS's and HPKE's ciphers dispatch through one `KeyedAEAD` enum and one
nonce helper; ChaCha20-Poly1305 compares tags with `constantTimeEquals`; X.509 and PEM compare names with
`bytesEqual`. Instructions are the same on all 28 AEAD, TLS, and HPKE rows (AES-128-GCM seal 16 KB 2.976 M, ChaCha
seal 16 KB 8.774 M, HPKE open 1.97 M, TLS seal 4 MB 13 M AES and 36 M ChaCha); the four allocation gates stay at 0.
One time moved (TLS AES at 8 lanes, +38%) with the same instructions: lane scheduling on a loaded machine.

`HPKE.Sender` keeps its encapsulated key inline (`encapsulatedKeyBytes`) rather than in an array; public keys,
signatures, and private keys' raw form have fixed-size or scoped forms (`x963Bytes`, `compressedBytes`, `rawBytes`,
`withRawRepresentation`). Not measured as rows: each removes one array per call.

## 2026-11-28: hexadecimal fields by word; record macros (M1 Max)

`read(_:asciiHexDigits:)` validates and combines 8 digits per 8-byte load (as the
octal reader does); `write(_:asciiOctalDigits:)` and `write(_:asciiHexDigits:uppercase:)` are new.

| Row | Instructions | Time |
|---|---:|---:|
| ASCII: 260,000 hex fields, read(_:asciiHexDigits:) | 9.11 M | 0.52 ms |
| ASCII: 260,000 hex fields, a digit at a time (a `switch` per digit) | 44 M | 11.6 ms |

The digit-at-a-time loop mispredicts on mixed-case digits (22× slower on 4.8× the instructions). The macros' generated
members and `BinaryRecords.swift`'s wrappers are `@inline(always)`; "Zip directory, macro records: Bytes" in
BinaryParsingComparison: 199 K → 199 K instructions.

## 2026-11-27, later: short back-references from registers, Base64's complemented window, CRC-32 with 12 lanes (M1 Max)

Open item 9, the M1 Max notes' "not tried" ideas. Times
are minimums from each baseline's histogram (the tables' two digits can't show these), old and new run alternately
on an idle machine.

**Short back-references.** `GenericBytesWriter.copyShortMatch(distance:count:in:at:)` (public: DEFLATE's fast loop
calls it directly): for distances 1–15 with room to overrun, one 16-byte load of the bytes before the copy, two
one-register `tbl`s from a 480-byte index table (pattern byte `i` is loaded byte `(16 − d) + i % d`, from phase 0 and
from byte 16), two stores, then stores of the first register at a stride of `16 − 16 % d`. It replaces the exact path
for 2–7 (an out-of-line fill after a variable-width load), `memset` for 1, and 8-byte load–store chains for 8–15; the
overrunning copy's exact fallback moved out of line (inlined, it grew Brotli's loop). Baselines `short-old-1` →
`short-new15`/`short-new15b` (Bytes, BytesCompression).

| Row | Before | After |
|---|---|---|
| Back-references, distance 1, 3–32 B / 3–258 B | 42.2 / 2.92 µs | 12.5 / 3.00 µs |
| Back-references, distances 2–7, 3–32 B / 3–258 B | 27.4–34.0 / 4.6–5.5 µs | 12.5–12.8 / 2.9–3.1 µs |
| Back-references, distance 8, 3–32 B / 3–258 B | 15.9 / 12.25 µs | 12.5 / 2.92 µs |
| Inflate x-ray / samba (8.1 / 20.6 MB) | 18.19 / 15.22 ms | 17.73 / 15.08 ms (−2.6% / −1.0%; instructions −3.3% / −1.0%) |
| Inflate dickens, Main.js | | flat |
| Brotli decode q5, four corpora | | −0.9 to +0.6% (instructions +0.3 to +1.0%) |

libdeflate's rows, the control, moved ±0.7% between the same runs. The decoders gain only where short distances are
common (binary data); text barely uses them.

**Base64's decoder** keeps its window of values complemented (0 for characters not in the alphabet), so the first
lookup is a 4-register `tbl` (3 vector slots on this core, its out-of-range lanes 0) and one `mvn` restores the values,
where a 4-register `tbx` (4 slots) needed a vector of 0xFF made for each (5 slots against 4 per 16 characters). The
standard alphabets' windows are written complemented (complementing in the initializer cost about 3 instructions a
call: +8.6% at 40 bytes). Baselines `b64-old-1` → `b64-new-2`, `Decode …: Bytes (BytesReader → BytesWriter)`:

| Text | Before | After |
|---|---|---|
| 40 / 64 / 95 B | 1.69 / 1.20 / 0.82 µs | 1.74 / 1.19 / 0.80 µs (instructions equal) |
| 1 KB / 16 KB | 493 / 404 µs | 436 / 381 µs (−11.6% / −5.6%) |
| 1 MB / 64 MB | 401 µs / 6.46 ms | 367 µs / 5.94 ms (−8.5% / −8.0%; about 10.7 GB/s of text) |

(Each row's iteration decodes several megabytes, so these aren't per-call times; the 2.35 GB/s in the plan was a
misreading: the kernel runs about 10 GB/s.)

**CRC-32's fold** has 12 accumulators, folding 192 bytes a step (constants x^(1536 ± 32) mod P, derived by the same
test as the others), as libdeflate's: 1 MB 18.17 → 16.04 and 16.33 µs (−11%, level with libdeflate's 16.0–16.3), the
1,000,003-byte row 17.2 → 15.3–15.6 µs; 64 B unchanged (below the fold). Baselines `crc-old-1`, `crc-new-{1,2}`.
**Not done:** scalar `crc32x` streams beside the fold (corsix's hybrid): it could add up to about 35% in cache only,
from memory the fold is at the load rate, and no client's CRC is its bottleneck.

## 2026-11-27: AES-CTR with 12 blocks in flight; GCM measured and left; the async append without zeros (M1 Max)

Open items 7 and 8.

**AES counter mode, 12 blocks in flight** (`counterModeBatches12`; BytesCompression baselines `ctr12-old-{1,2}` →
`ctr12-new-{1,2}`, old and new built alternately on an idle machine). One straight-line loop per key size and counter
layout (the body inlined with constants: the last keys are real registers, the counter stays in registers), the
8-block kernel kept for 128–191-byte remainders and the little-endian counter's carry. No stack traffic in any of
the nine loops; every `aesmc` right after its `aese` (1,188 pairs, checked in the disassembly).

| Row (1 MB) | 8 blocks | 12 blocks | CommonCrypto |
|---|---|---|---|
| AES-128-CTR, time (p25) | 85 / 84 µs | 70 / 69 µs (−18%, 15.1 GB/s) | 78 µs |
| AES-256-CTR, time (p25) | 120 / 120 µs | 90 / 90 µs (−25%, 11.6 GB/s) | 107 µs |
| Instructions | 1.782 M / 2.331 M | 1.698 M / 2.222 M (−4.7%) | |

Both now beat CommonCrypto. The new kernel's p50 swung between runs (AES-128 79 and 69 µs, AES-256 90 and 102) while
the old one's didn't; p25 agreed. The gain is the review's estimate, not the notes' 1.5x: about 12.5 vector µops a
block in all, the AES rounds included, bind once the chains don't (`Writeups/M1-Max-vs-M3-Ultra.md`'s "AES kernels"
counted the rounds alone). (Corrected 2026-11-29: this said "besides the AES rounds"; the plan's arithmetic, 37–38
cycles per 192 bytes at four vector µops a cycle, counts 12.5 in all.)

**AES-GCM's stitched loops: not changed.** They run about 65 cycles a group of 128 bytes against 32 for the AES
chains, so more chains can't help. The review's reading, a GHASH chain through `y` (stack round trip, the reduction in
general registers), was tested and is not the bound: with `y·H⁸` added last and the reduction kept in vector registers,
instructions fell 6–8% and time didn't move (seal 1 MB 168–172 µs either way, open 16 KB 188 → 186). The counters say
throughput: 67% of slots retiring useful work, 2.30 SIMD instructions a cycle (CTR's 12-block loop: 2.64). Worse, moving
lane picks from general registers into vectors (`ext` for `SIMD2(x[1], x[0])`, the reduction's lanes) slowed open by
18% (158 → 188 µs at 16 KB): the compiler's scalarized Karatsuba middle term (`x₀ ⊕ x₁` in general registers, as only
lane 0 is used) takes work off the busy vector pipes. All of it reverted (baselines `gcm-before`, `gcm-old-{1,2}`,
`gcm-new-{1,2}`).

**`AsyncByteTransform.transform(_:appending:)`** lends the array's uninitialized new capacity to the stage across the
await (`[UInt8].append(receivingUpTo:_:)`, BytesAsync) instead of appending `room` zeros and trimming; both appends grow
geometrically (an exact reserve per round reallocated every round); the async stages report `minimumOutputCapacity`
(the async loop ignored it and could spin on `needsOutput`). New rows (`Async.swift`), `append-before` → `append-after`:

| Row | Instructions | Time |
|---|---|---|
| copy stage, 4 MB in one call | 1.130 M → 0.801 M (−29%) | 205 → 75 µs |
| copy stage, 1 MB in 64 KB calls | 551 K → 454 K (−18%) | 70 → 60 µs |
| 4x stage, 1 MB in one call | 1.662 M → 1.334 M (−20%) | 205 → 143 µs |

(The before run overlapped a reviewer's probes: the counts are the evidence, the times indicative.)

## 2026-11-25: Growing `ByteBuffer`, checked `RawStorage`, text helpers, `CancellableError` (M1 Max; baselines `bytesapi-before` → `bytesapi-after`)

Open items 18–21 and 23:

- `ByteBuffer`: `reserveCapacity(_:)` (keeps the unread bytes; a default compaction threshold stays half),
  `append(copying:)` (compacts only if the bytes don't fit at the end), `availableCapacity`, `withFreeCapacity`.
  `[UInt8].append(writingUpTo:_:)` replaces the reserve/`append(addingCapacity:)`/`OutputRawSpan`/`finalize` idiom
  (`Pipeline`'s array transform, `Compressor.compressAll(_:)`, `Decompressor.decompressAll(_:maximumSize:)`).
- `RawStorage.pointer(_:)` checks its offset (one unsigned compare); `bytes(_:)` (a span borrowing the storage),
  `withMutableBytes(_:_:)` and `withOutputRawSpan(overwriting:_:)` (`@unsafe`: shared by reference), range-checked.
- `String(decoding: RawSpan, as: UTF8.self)`; `StaticString.bytes` (immortal); `UInt64`/`UInt32(littleEndianBytes:)`
  and `(bigEndianBytes:)` for `chunks(of:)` elements, in place of a `withWords(of:)` closure (`chunks(of:)` is that
  view already).
- `read(utf8ByteCount:)`; `skip(bitCount:)`/`peek(bitCount:)` check with one unsigned compare.
- `BytesError.cancelled` is gone: `CancellableError<Failure>` (`.cancelled`, `.failed(Failure)`) is what the parallel
  codecs' async forms throw. BytesAsync's lending is `withLentBytesAsync`/`withLentFreeCapacityAsync` (the same name
  as the sync forms was ambiguous; Disk's `withUnsafeBytesAsync` workaround is gone).

Clients: `ChunkedDecompressor`'s staging grows with `reserveCapacity`; HTTPPayload's carry and middle buffers are
`ByteBuffer`s (six `unsafe` copies gone); HTTPBytes' `immortalSpan` and BytesCompression's `WordReads.value` moved
here; Disk's `Planner`/`Decmpfs`, `ParallelBlockDecoder`'s header reads and `BlockBufferPool`'s accessors on
`RawStorage`'s; six `String`-from-bytes sites (and HTTPBytesHTTPTypes' per-byte field copy is `[UInt8](copying:)`);
HPKE, `AEAKeys`, MQTT's `MQTTError` equality on `StaticString.bytes`.

Instruction and malloc counts (other benchmarks ran alongside; no times are claimed):

| Package, rows | Before → after |
|---|---|
| Bytes: bit readers and writers, bandwidth, scans, pipelines | flat (±0.1%) |
| Bytes: rows under ~100 K whose code didn't change ("Runs: bytes, 1000 each", "Span copies: 64 B", `lastByteOffset`) | +1–2 K instructions per iteration, the same in a rerun |
| BytesCompression: ChaCha20-Poly1305 (every size), CRC-64, XXH64, zstd L1 bodies, pipelines, sequential inflate | flat (Poly1305's `bitCast` read: 8,643,000 both ways for 1 MB) |
| BytesCompression: parallel codecs, run alone (`bytesapi-parallel-quiet`) | flat (8 lanes); first run beside NativeAEA's benchmarks +1.5–5% |
| HTTPBytes: content decoding and encoding, fields, HPACK/QPACK | flat; chunked gzip body pipeline 5 → 4 mallocs (one `ByteBuffer` for the carry, not a class and its memory) |
| MQTT | flat |
| NativeAEA: segment decoders, listing, extraction | flat; making a segment decoder 6,811 → 6,743 (−1.0%); synthetic extraction's mallocs wander 363–373 across runs |
| SocketStream (PR toolchain; against `api-after`): in-memory protect/unprotect, encode, check | flat; every zero-malloc gate 0 |
| Disk: writers, decmpfs, workers, Xcode-like trees | −3.6 to +1.9%, inside the run's noise: the probes that run no code of ours (raw `pwrite`, DispatchIO) moved −7 to −14%; mallocs ±1–4 in threaded rows |
| Every zero-malloc gate | 0 |

The small Bytes rows: "Runs: bytes, 40 each" writes about 1,600 runs an iteration and moved +1 K, the same as the
65-run "1000 each" row's +1.3 K, so the extra instructions are a fixed amount per iteration outside the measured
loop (whose code is unchanged; `Tools/calls` finds only `memset` in it), not per run. The 10-lane parallel deflate
6 row on samba moved 1,839 → 1,904 → 1,991 M across three runs of the same code (two of its workers on the efficiency
cores); its 8-lane row was 1,828 → 1,829 M.

## 2026-11-25: BytesAsync on the standard library's `Continuation` (M1 Max; baselines `async-before` → `async-after`)

Open items 6 and 22: every wait on macOS 27's noncopyable `Continuation` through one helper,
`wait(in:_:)`; `WaiterQueue` a noncopyable ring wrapped by a compare (no `%`), with `removeAll(where:)`;
`AsyncLimiter.withPermit`; `AsyncIndexPool.acquire()` returning `nil` once `close()`d. New rows (`Async.swift`),
added before the change; the second `async-after` run (the first ran beside a reviewer's stress probes):

| Row | Instructions | Time (p50) |
|---|---|---|
| limiter, uncontended (x10,000; 1 malloc both) | 692 K → 690 K (−0.3%) | 168 → 166 µs |
| limiter, 8 tasks x 1,250 through 2 permits | 34 M → 34 M | 2.08 → 2.53 ms (+22%) |
| limiter, 32 tasks x 300 through 1 permit, 2 waiters reserved | 44 M → 41 M (−6.8%) | 2.62 → 2.52 ms (−4.1%) |
| index pool, 8 tasks x 1,250 over 2 indexes | 34 M → 36 M (+5.9%) | 2.06 → 3.38 ms (+64%) |
| handoff, 10,000 elements | 46 M → 49 M (+6.5%) | 2.64 → 2.83 ms (+7.2%) |
| queue, 100,000 elements to 4 consumers | 90 M → 88 M (−2.2%) | 8.56 → 7.92 ms (−7.5%) |

The contended rows' times are the scheduler's, not the code's: an A/B in one process
(`~/Scratch/async-leases-ab.noindex`: the old design, the new `AsyncIndexPool`, and the old logic on the new
continuation, alternated, 35 runs each) put the medians 9–19% apart with overlapping spreads (old 2.2–3.1 ms, new
2.5–3.7, old logic on the new continuation 2.5–3.3), and two baselines from different runs said 64%. No allocation in
any wait path (`Tools/calls`); the clients' rows are flat: Disk (`Disk/RESULTS.md`) and NativeAEA's extraction and
listing (`NativeAEA/RESULTS.md`).

## 2026-11-25: Block loads, `cmeq` matching, exact-match search, typed chunks (M1 Max; baselines `scan-before*` → `scan-after*`)

Open items 3–5 and 16–17. Baselines: `scan-before` → `scan-after` (optimized; the search rows'
final design is `scan-after-exact`), `scan-before-dense` (four rows added first, below), `scan-before-portable` →
`scan-after-portable` (search rows: `scan-after-portable-exact`), `scan-before-portable-no-c` →
`scan-after-portable-no-c`. Instructions are the measure; times are from separate runs (5–10% drift). **`scan-after`'s
and `scan-after-portable`'s `firstByteOffset(of:)`/`lastByteOffset(of:)` rows measured the dropped mask walk** (+7% and
+16% on the candidate-free rows, 11–12 M on the dense ones): compare those rows with `-exact`.

- **The 16-byte scans** load unchecked in their main loop (`0 <= offset < count - 16`), with `&+=`, and match with one
  `cmeq` (`ByteLanes.matching(_:)` was SWAR, three dependent instructions). The checked offset loads didn't fold, as the
  comments said they did: each kept a compare and a branch. Loops: `containsByte` (two bytes) 19 → 7 instructions per
  16 bytes, `firstByteOffset(where:)` 16 → 9, `bytesEqual` 12 → 7. LLVM merges tests one bit apart: `matching(0x2B) |
  matching(0x23)` is one `and` and one `cmeq`.
- **`byteBlock(at:)`** loads its four vectors unchecked under its one precondition: HTTPBytes' 64-byte `farStop` loop 48
  → 29 (its own record has the heads).
- **`firstByteOffset(of:)`/`lastByteOffset(of:)`**: a block with candidates (first and last byte match) now compares
  every pattern byte at all 16 offsets (`Load.matches`: n shifted loads and `cmeq`s, ANDed; LLVM reuses the candidate
  test's two) and takes the first or last set lane. Before, each candidate block tested its lanes one by one (about
  100 instructions). The plan's first design, walking the candidates as a mask (9 instructions a candidate), was
  measured and dropped: in a serial chain it ran 2–3x the old time when every offset was a candidate. For 9- and 11-byte
  groups the deeper AND tree loses track of the lanes being full, and LLVM spreads them again (`shl #7`, `cmlt #0`): 2
  instructions a candidate block (BytesCrypto's PEM search), left as it is.
- **`RawSpan.chunks(of: InlineArray<n, UInt8>.self)`**, a typed view of whole chunks, and **`ByteBlock(_:
  InlineArray<64, UInt8>)`**: loops over fixed-size blocks with one bound. SHA-1/256/512 use them (in
  BytesCompression's record); BytesCompression's `WordReads.words`/`stripes` became `chunks(of:)` (XXH64 and CRC-64:
  the same loops). Not for short scans: the view costs about 6 instructions to set up.
- **`ByteMatches(_: SIMDMask<SIMD16<Int8>>)`**: a comparison's lanes as they are, replacing HTTPBytes'
  `HTTPCharacters.matches` (16 sites) and `replacing(with:where:)` conversions; `matching(in:)` uses it.

| Row (x16 unless noted) | Instructions before | after | Time before (µs) | after |
|---|---|---|---|---|
| wildcards in 1,000 × 64 B, `containsByte` | 1,267 K | 647 K (−49%) | 59 | 30 |
| first NUL in 64 KB, `firstByteOffset(where:)` | 854 K | 592 K (−31%) | 41 | 24 |
| 1,000 × 64 B equal, `bytesEqual` | 978 K | 722 K (−26%) | 44 | 43 |
| 4-byte marker, every offset a candidate, first | 7,148 K | 1,576 K (−78%) | 348 | 63 |
| 4-byte marker, every offset a candidate, last | 7,016 K | 1,445 K (−79%) | 352 | 63 |
| 4-byte marker, a quarter candidates, first | 3,967 K | 1,556 K (−61%) | 1,595 | 82 |
| 4-byte marker, a quarter candidates, last | 3,834 K | 1,425 K (−63%) | 1,438 | 81 |
| 4-byte marker in 64 KB (no candidates), first | 921 K | 921 K | 37 | 36 |
| Search 64 KB backwards (no candidates), last | 51 K | 51 K | 2.63 | 2.59 |

The portable builds show the same instruction changes (the scans are Swift SIMD in every build); `ASCII` and `Hex` rows
are unchanged in all three. The quarter-candidates rows were branch-bound before (one mispredicted lane test after
another): 18–19x faster for 2.5x fewer instructions.

## 2026-11-24: The loops re-check

An adversarial review of the Tools found that `Tools/loops` took any backward branch to an earlier label as a loop's
end, with the address range between as its body: it invented loops (a one-line loop compiled to 3 was reported as 10,
nested 5 deep; 28 of 83 `DeflateDecoder` "loops" held a `ret`), split a loop with two back edges into two nested ones,
gave a loop with a cold path laid out after the return two overlapping "innermost" loops (so `--forbid bl` passed with
a call in the loop), missed loops whose header is the function's first instruction, and counted every tail call in an
object as a one-instruction loop (103 in `BytesCompression.o`). `Tools/mca` analysed whatever it picked. It now finds
natural loops from the control-flow graph, plus irreducible cycles (entered at more than one block: a vectorizer's
remainder, Zstandard's retry loop), and reads jump tables (`Tools/lib/loops.pl`; checks in `Tools/tests/loops.sh`);
over `BytesCompression.o` the count went from 4,142 loops (2,131 innermost) to 1,468 (1,193 innermost; 10 of them
irreducible), 962 innermost loops identical in both. A first version without irreducible cycles dropped those 10
(`--require strh` on `_RigidArray(repeating:count:)` failed); its review caught it.

Every `Tools/loops` command quoted in AGENTS.md and the RESULTS files was run again with the old and new tool on the
same objects. **No documented `--require`/`--forbid` check changed its result**, and the hot loops the optimization work
measured (Base64's `encodeBlocks` 32 and `decodeBlocks` 49, SHA-512's 489, ChaCha20's 264-instruction double round,
Adler-32's 16 and 26, the RSA product loops, LZVN's and LZBITMAP's group loops) are the same loops with the same counts.
What changed, each corrected where it was written:

| Claim | Old tool | Natural loops |
|---|---|---|
| BytesCompression/RESULTS.md, LZBITMAP `compressedChunk` "437 vs 438, 70 vs 69" | two overlapping innermost loops | one innermost loop of 477 instructions (both paths share its header) |
| BytesCompression/Benchmarks/RESULTS-lz4-lzfse.md, "the LZ4 shortcut is a 30-instruction innermost loop" | a 30-instruction "loop" | the decode loop's fast path (208 instructions in 5 pieces) |
| This file, `InflateStream.decodeSymbols` "the same 64 loops" | 64 (19 innermost) | 15 (12 innermost); before/after still equal |
| MQTT/Benchmarks/RESULTS.md, "the same 11 `vector128` loops" | 11 | 6 (5 innermost); `MQTTPacket.init(parsing:)` has none |
| Bytes/OPTIMIZATION.md, how a loop is found | backward branch | rewritten |

Two stale numbers aren't the tool's: OPTIMIZATION.md's `farStop` loop is 49 instructions with either tool (29 was a
probe's figure for a proposed fix), and BytesCompression's `LZMAWorkspace.reset` loop is 3 instructions with both, not
4. Brotli's "87 → 77 loops" can't be rechecked (that code was reverted). Details: the fixer's `recheck.txt` in
`~/Scratch/tools-fix.noindex/static.noindex/`.

## 2026-11-24, E2: `MaskedTable`

From the compression fixes (the safe-access follow-ups' §3 proposal). `MaskedTable<Element: BitwiseCopyable>` (MaskedTable.swift): a power-of-two count of entries, indexed by any
`Int`, `table[index]` being entry `index & (count − 1)`, so the mask is the bounds check and the one audited `unsafe`
is inside. Its memory is whole 64-byte lines at a 64-byte boundary, so `fill(_:groupedAs:)` (a `SIMD` group per
store, its stride a divisor of 64) can't start misaligned or end inside a group, whatever the element type promises:
the stride-typed tables' guarantee (`StrideTable` in BytesCompression) without making the group part of the type, which
a table of structs (HTTPBytes' ring) couldn't have. Noncopyable, `Sendable` when its entries are (every write is
`mutating`). `span` is `package` (only Bytes' tests use it); the rest is used by BytesCompression or HTTPBytes.

Where it measured equal or better (BytesCompression/RESULTS.md and HTTPBytes/RESULTS.md, "E2"): DEFLATE's match tables
(levels 2–9: −2 to −9% instructions, the span counts and their checks gone from the parsers), LZFSE's and LZVN's match
lines (−0.7 to −3.8%; LZFSE on random input +1.5%, a register-allocation move), HTTPBytes' dynamic-table ring (flat). Where it didn't: Zstandard's tables (a run-time hash log, so
a run-time mask: +1.2 to +5.4% even with base and mask in registers) and HTTPBytes' encoder index (each array's mask its
own load: +0.2 to +0.8%); both stay on pointers.

When the mask is constant it folds only if the optimizer still sees the index's range: a 15-bit hash doubled into a
2-entry bucket (`hash << 1`, `(hash << 1) | 1`) kept a mask on every insert (LLVM merged the hand mask on the hash into
the table's after the shift), so DEFLATE's level 1 keeps its bucket arithmetic on the table's `mutableSpan` with the
count stated; the same table, `inout` through a large function, had its base reloaded at every searched position, so
the LZ encoders take a local `mutableSpan` too. Tests: `MaskedTableTests` (wrapping indices, negative ones, group fills
of 16-, 32-, and 64-byte groups on tables smaller than a group, struct entries, the 64-byte alignment); with the mask
halved, 44 issues. Nothing measured in Bytes changed (no Bytes code uses it).

The review of it after E2 found that a stride dividing 64 isn't enough: `SIMD3<Int32>` is 16 bytes with three lanes,
and `SIMD3(repeating: 5)` is `[5, 5, 5, 0]` in memory (checked), so a fill grouped that way zeroed every fourth entry.
`fill(_:groupedAs:)` now also requires the group's stride to be its lanes' (a constant: DEFLATE's clear loops are still
two `stp` per iteration); `groupsWithAPaddingLaneTrap` (an exit test) fails without it.

## 2026-11-24, later: `BytesError.limitExceeded`

From the compression fixes (`Writeups/BytesCompression-Review-2026-11-23.md` §3.7): a case for a limit
the caller set (a decoder's `maximumSize`, Zstandard's `maximumWindowSize`, LZMA's and xz's `maximumDictionarySize`, in
BytesCompression), apart from `insufficientCapacity`, the output's room. Clients told the two apart by looking at the
output (HTTPBytes checked `freeCapacity` after a zstd decoder threw); now the error says which. Listed first, every
exhaustive `switch` over `BytesError` in the repository (packages, the app, BytesProbe): one, NativeZip's
`BytesError.zipError(_:)`, which takes it with the other cases its parser never throws. `ZipError` and `AEAError` keep
it as a decoding error (`.decoding(.limitExceeded, entry)`, `.decompressionFailed(segment:, .limitExceeded)`); only
`cancelled` is their own case. No row here moves (an enum case; nothing in Bytes throws it).

## 2026-11-24: X.509 extensions capped at 64

From the review of the unified compression package (`Writeups/BytesCompression-Review-2026-11-23.md` §1.11, plan B6):
`X509Certificate`'s duplicate-extension check kept the first 16 identifiers and, past 16, re-read every earlier
extension for each new one: 16,000 extensions (a 192 KB certificate) took 2.6 s, and a `.xip`'s leaf certificate is
parsed before its RSA signature is checked. A certificate may now have at most 64 extensions (real ones have fewer than
30; more is `invalidValue`), all kept in an `InlineArray<64, Range<Int>>`, and the re-reading is gone. Tests in
`X509Tests.rejectsMalformedFields`: 64 distinct accepted, 65 refused (accepted with the cap at 65), a duplicate of the
first at the 64th found.

## 2026-11-23, M1 Max, safe APIs where they're free (baselines `safe-bytes-before` → `safe-bytes-after`, `safe-bytes-final`)

The survey's "free" items for Bytes, BytesAsync, and BytesCrypto (`Writeups/Library-Survey-2026-11-23.md`, "Unsafe code"),
each kept only if no row that runs it gained instructions. Measured under load (three other agents building): instruction
counts and codegen (`Tools/loops`, per-function instruction and trap counts) are the evidence, times aren't. The portable
build's paths were compared against the committed code built the same way (`git archive` copy; baselines
`safe-bytes-portable-old`, `-old-adler` → `safe-bytes-portable-new`). Net: 32 code lines naming an unsafe construct fewer
(ByteBlock now has none, nor do HuffmanTable, `RelaxedCounters`, DER, and PEM), one `@unchecked Sendable` gone, and three
changes that are faster. `safe-bytes-final` is the kept set alone: every row equal to `safe-bytes-before` or lower, mallocs
unchanged.

**Kept:**

| Site | Safe form | Instructions |
|---|---|---|
| PEM's boundary search (`PEM.decodeAll`) | `Byte11`/`Byte9`/`Byte5` patterns found with `RawSpan.firstByteOffset(of:from:)` (Bytes' 16-at-a-time search) instead of a byte loop over `StaticString.withUTF8Buffer` | X.509 PEM decode and parse −45% (ACCVRAIZ1), −35% (G3); PEM P-256 key −20% |
| `RawSpan.byteOffsetLoad` (DER, X.509) | `precondition(UInt(offset) < UInt(byteCount))` then `load(fromByteOffset:as: UInt8.self)`: byte-identical to the unchecked load (LLVM merged the two in a probe) | X.509 parse −0.4%, parse and read −0.3% |
| `Poly1305.blocks` | `Span<InlineArray<16, UInt8>>(viewing:)` over the whole blocks, two loads at constant offsets per element | ChaCha20-Poly1305 seal 64 B −1.3%, 16 KB −0.1%; the block loop 43 → 42 |
| `Poly1305.absorb(_:at:)` | removed: nothing called it | — |
| `RelaxedCounters` | `UniqueArray<Atomic<Int>>` in a final class that is `Sendable` without `@unchecked` | `add(_:at:)` 24 → 10 instructions, `value(at:)` 21 → 7: the `ManagedBuffer` form called `swift_beginAccess` on every access. One more allocation per `RelaxedCounters` (made once per extraction or pool) |
| `RawSpan.byteBlock(at:)` | four checked `load`s after its precondition | identical (9 instructions) |
| `RawSpan.byteBlock(at:padding:)` | an `InlineArray<64, UInt8>` of padding and checked loads and stores, the tail's words loaded at offsets from `offset` and from `byteCount` (whose checks fold), written out rather than as a loop | path lengths equal or 2–3 instructions shorter for every tail length; 1–3-byte tails no longer call `memcpy` |
| `HuffmanTable` scratch over 720 symbols | `withTemporaryAllocation` and `append(repeating: 0, count:)` | equal (static), a path no benchmark reaches |

**Tried and reverted** (each costs; the sites keep their `unsafe` code and comments as they were):

| Site | Safe form | Cost |
|---|---|---|
| `ASCII` digit reads (`read(_:asciiDigits:)` and the octal and up-to forms) | checked `load` under the `remaining >= 8` guard | log lines +10.3%: the cursor's offset isn't known to be non-negative, so the load's `UInt(offset) <= UInt(count)` half stays (the "Making loops of single reads vectorize" trade) |
| `Adler32`, the `udot` loop's 128-byte steps | `Span<InlineArray<128, UInt8>>`, the element read through its `span` or as `InlineArray<2, SIMD64<UInt8>>` subscripts | 64 B ×16 K +26%: both take the address of a local, so every call gets a stack-protector check. Two 64-byte elements a step instead: inner loop 26 → 30 |
| `Adler32`, the 64-byte tail | checked `extracting(offset..<offset + 64)` | +6 instructions a call (two compares and a null-base select) |
| `Adler32`, the 32-byte loop | `Span<InlineArray<32, UInt8>>` read as `SIMD32<UInt8>` halves | portable build: 1 MB +0.7%, 64 B +5.6% (the view's setup each 2 KB chunk and call) |
| `Hexadecimal` encode and decode | typed views of 8-byte input and 16-byte output elements (and the reverse) | 32 B: encode +0.3%, decode +0.5% (view setup); decode 1 KB −5.4%. Reading elements with `bitCast` and storing a `SIMD2` instead left the encoder's loop scalar: 1 KB +52% |
| `GroupShuffle.pack` staging (portable builds) | `withTemporaryAllocation(of:capacity:)`, zeroed once, `mutableSpan` stores, loads from `span.bytes` (needed `ConvertibleToBytes` on `ByteGroup.Integer`) | Write Byte5–7 +4.3%, Byte3 +0.5% |
| `forEach` staging (portable builds, `BytesReader`) | `withTemporaryAllocation(byteCount:alignment:)`, zeroed once, `mutableBytes` stores, `bytes.load` per value | forEach Byte5–7 +1.5–1.8% |
| `_unalignedRawBytes` (bit-offset reads of `ByteRepresentable`) | `withTemporaryAllocation(byteCount:alignment:)` and `append` per byte | per-byte loop 19 → 25 instructions (the count kept in memory and checked) |
| ChaCha20's 512- and 256-byte batches | checked loads and stores at `offset + k` | `seal` 1,024 → 1,519 instructions static, 74 traps |
| ChaCha20's batches, second form | per-batch `_mutatingExtracting(offset..<offset + 512)` with constant offsets; the stitched MAC from a 512-byte span of the previous batch at `round * 48` | XOR batch 556 → 579 instructions (per 512 B); `open`'s round loop 379 → 391: LLVM rotated the loop and kept six compares a round |
| AES-GCM `openBatches` (the spill check) | the group as a 128-byte `_mutatingExtracting`, hashed and finished at constant offsets | 336 → 342 and 406 → 426 instructions a group, stack accesses 54 → 57 |

Not tried: AES-CTR's kernel serves in-place and separate output through one pair of pointers (two safe kernels, and the
AES-GCM result above); `Shuffle`'s steps load 64 bytes per 40–56-byte step, so they overlap and no typed view fits.

Two things to know before trying again:

- **A span of a typed view's element, or a subscript of a local `InlineArray`, takes a local's address**, and the function
  then gets a stack-protector check on every call (about 10 instructions: guard load, store, compare at the end), even
  when LLVM removes the copy itself. `bitCast(element, to: SIMD32<UInt8>.self)` (or `UInt64`, `SIMD2<UInt64>`) reads the
  element as a value without it. Check with `objdump -r` for `___stack_chk_guard` in the function.
- **Checks fold for offsets measured from `byteCount`** (`load(fromByteOffset: byteCount - 16)` under `byteCount - offset
  >= 16`) where offsets measured from a start (`offset + 16` under `byteCount - offset >= 32`) keep theirs: LLVM doesn't
  relate `byteCount - (offset + 16)` to `byteCount - offset` once `&+` has dropped the no-wrap flags.

## 2026-11-23, M1 Max, one-shot reuse and gzip members (baselines `r3-codec-before` → `r3-codec-after`)

Two behaviour fixes in BytesCompression, measured under load (other agents building): instruction counts are the
evidence, times are labelled as taken under load.

**One-shot calls start a new stream on a used value.** Every whole-buffer call (`compressAll`, `decompressAll`,
`compress` for LZBITMAP, `decompressLZMA`/`XZ`/`LZMAFile`, the parallel coders, `Decompressor.decompressAll`) now
behaves as after `reset()`, keeping its memory. Before, `DeflateEncoder`'s and `BrotliEncoder`'s `compressAll` trapped
(`precondition(!headerWritten)`) and `DeflateDecoder`'s and `BrotliDecoder`'s `decompressAll` returned 0 with nothing
appended; Zstd and bzip2 already reset. The decoders reset unconditionally (a few stores); the DEFLATE and Brotli
encoders only when used, since `DeflateEncoder.reset()` clears two hash tables. `OneShotReuseTests` runs every codec's
one-shot on a value after a different input, after a cut-short stream, and after an unfinished streaming call, and
compares with a fresh value.

**gzip files of several members** (RFC 1952 §2.2) decode whole, streamed, after history, in parallel (the first member;
the rest sequentially), and through `Decompressor` and pipelines. Each member's CRC-32 and ISIZE are checked; bytes after
a member must start another (`1F 8B 08`, checked as soon as a byte arrives) or the input must end, else `invalidValue`.
Each member starts with no history: the output span is cut at the member's start, so a match into the previous member
throws in every API (a lenient decoder would accept it, with a matching trailer). `decompress` returns `.finished` at a
member's end once all input is used (more input continues with the next member); `transform` reports `.needsInput`
there until `.finish`, so `.finished` means the whole stream (the rule Zstandard, xz, and bzip2 already followed, now
stated in `ByteTransform`'s docs). At `.finish`, any `.needsInput` from the DEFLATE and Brotli stages throws
`insufficientData` (it used to require all input consumed, so a partial header at the end went unreported).
`DeflateDecoder.gzipHeader` gives the latest member's fixed fields (MTIME, XFL, OS, FTEXT, which optional fields are
present); the name, comment, and extra bytes are skipped, since keeping them would need storage of no fixed size.

Fresh one-shot and single-member costs, p0 instructions (exact, from the histograms' minima; `bench-table` rounds to 3
digits). The benchmark helpers no longer reset decoders before `decompressAll` (it resets itself), so each row is the
call a client makes. Every change is within the run-to-run spread (zlib's own rows moved up to 223):

| row | before | after | change |
|---|---:|---:|---:|
| Inflate gzip JSON (1.6 KB) | 27,143 | 27,136 | −7 |
| Inflate gzip JSON (119 KB) | 372,914 | 372,787 | −127 |
| Inflate gzip Main.js (3.8 MB) | 16,951,694 | 16,952,077 | +383 (0.002%) |
| Inflate gzip dickens (9.7 MB) | 81,501,371 | 81,496,364 | −5,007 |
| Inflate JSON (1.6 KB), raw | 26,488 | 26,462 | −26 |
| Inflate Main.js, streaming 4 KB | 17,079,048 | 17,079,935 | +887 (0.005%) |
| Brotli decode q5 JSON (1.6 KB) | 54,944 | 54,972 | +28 |
| Deflate 6 gzip JSON (1.6 KB) | 222,240 | 222,180 | −60 |
| Brotli encode q5 JSON (1.6 KB) | 291,283 | 291,284 | +1 |

The DEFLATE decode loops are unchanged: `Tools/loops --target Bytes BytesCompression 'InflateStream\.decodeSymbols'`
reports the same 64 loops (size, depth, instruction mix) before and after. (Correction, 2026-11-24: 64 was the old
`Tools/loops`' count; the natural loops are 15, 12 innermost. The before/after equality stands.) The gzip header's fixed fields are read as
two words now (they went through a checked reader one at a time) and its CRC is computed only with FHCRC: that paid for
keeping `gzipHeader` (the first version cost +133 instructions a member). Zero mallocs, including the new gates
`Allocations:Inflate_gzip_members` and `…_streaming` (4 KB members).

Members: the same 1 MB of dickens, zlib level 6, as one member, 16 of 64 KB, and 256 of 4 KB. Smaller members compress
worse and decode slower whatever the decoder (each starts with no history and a new dynamic block), so the control is
one member with a zlib full flush where each member would start (same DEFLATE data, one header and trailer):

| 1 MB of dickens | Bytes instructions | Bytes time (µs, loaded) | zlib member by member, instructions | zlib time |
|---|---:|---:|---:|---:|
| 1 member | 8,198,417 | 1,151 | 11,893,421 | 1,234 |
| 1 member, full flush every 64 KB | 8,737,908 | 1,291 | 12,549,152 | 1,356 |
| 16 × 64 KB | 8,742,550 | 1,284 | 12,561,774 | 1,357 |
| 1 member, full flush every 4 KB | 16,269,677 | 2,488 | 19,615,951 | 2,593 |
| 256 × 4 KB | 16,348,907 | 2,505 | 19,826,775 | 2,621 |
| 256 × 4 KB, streamed in 64 KB pieces | 16,575,784 | 2,515 | | |

A member costs about 300 instructions beyond its DEFLATE data (header, trailer, reset: (8,742,550 − 8,737,908) / 16,
(16,348,907 − 16,269,677) / 256), 0.5% of a 4 KB member's decode; zlib's `inflateReset` loop costs about 820. Per byte
of the same DEFLATE data, members decode at one member's throughput.

## 2026-11-23, M1 Max, Zstandard encoding: `ZstdEncoder` against libzstd 1.5.7 (baseline `r2-zstd-encode`)

A Zstandard encoder at libzstd's levels 1–4 (its `fast` and `dfast` strategies, block pre-splitter, and entropy
decisions, ported decision for decision): with the same parameters its frames are libzstd 1.5.7's byte for byte, on the
whole corpus and on HTTP-sized bodies, so ratios are identical. Cycles −14% to +5.4% of libzstd's on every one-call row
(small bodies cheaper), −4 to −10% streamed in 64 KB pieces; instructions +7.5 to +11% on large inputs. Zero mallocs
with a reused encoder, one call or streamed. `Parameters.httpWindowLog` is 19 (RFC 9659's 8 MB cap; 2.1 MB streaming
memory at level 3). Method, tables, memory, the window's cost, and what moved the cycles: [RESULTS-zstd-encoder.md](RESULTS-zstd-encoder.md).

## 2026-11-21, the waiting primitives and `RawStorage`, from Disk, NativeAEA, and NativeZip (additive; measured in the clients)

Disk and NativeAEA each had the same `Continuation`/`suspend`, `WaiterQueue`, and `RawStorage` (160 lines, word for
word); Disk had a limiter, an index pool, and a latch built on them, NativeAEA a bounded queue, NativeZip a
producer-consumer handoff written against raw `UnsafeContinuation`s. One implementation of each is here now, and all
three packages use them. Nothing existing in Bytes changed, so no Bytes benchmark row can move; the measurements are the
clients' (their RESULTS.md, 2026-11-21: mallocs and file-system calls identical in every row, instructions within the
rows' spread, the parse and decode rows identical to the digit).

| New API | Module | Was |
|---|---|---|
| `Continuation<T>`, `withContinuation(_:)`: a continuation resumed exactly once, `CheckedContinuation` in debug builds, `UnsafeContinuation` (no allocation per wait) in release | BytesAsync (`Waiting.swift`) | Disk's and NativeAEA's `Continuation` and `suspend` |
| `WaiterQueue<Element>`: a FIFO ring for waiters, reserved up front | BytesAsync | Disk's and NativeAEA's |
| `AsyncLimiter` (permits), `AsyncIndexPool` (indexes), `AsyncLatch` (a countdown) | BytesAsync (`AsyncLimits.swift`) | Disk's |
| `AsyncQueue<Element>`: a bounded FIFO between tasks, elements handed straight to waiting consumers | BytesAsync (`AsyncQueue.swift`) | NativeAEA's `JobQueue` (its unused wait-time counter dropped) |
| `AsyncHandoff<Element>`: a rendezvous of one producer and one consumer | BytesAsync | NativeZip's `ChunkHandoff`, made generic |
| `RawStorage`: memory allocated once, shared by reference; `reuse`/`giveBack` keep 2 MiB of a large buffer resident between uses (`madvise`) | Bytes (`RawStorage.swift`) | Disk's and NativeAEA's |

- **How they stay free across modules:** every type is `@frozen` or keeps `@usableFromInline` state, and every method
  is `@inlinable`, so each client compiles its own specialized copies: `Tools/calls --target Disk Disk '.*' --callee
  'BytesAsync|swift_getGenericMetadata' --sum` finds `specialized WaiterQueue.append`, `AsyncLimiter.acquire()` and the
  like emitted in Disk, and no call into BytesAsync's unspecialized code. The only calls that are new are `RawStorage`'s
  metadata accessor (where a buffer is allocated: once per writer or decoder) and its out-of-line `advise` (the
  `madvise` itself; the "over the floor?" test is inlined).
- **Not moved:** Disk's write queue (jobs plus a ring of path bytes, producers woken at a low-water mark), NativeAEA's
  `SegmentBufferPool` (carry regions, reference counts, activation), NativeZip's `WorkQueue` (one user). Disk doesn't
  use `RawSpan.withLentBytes` from BytesAsync: called with a closure that names its error type it's ambiguous with
  Bytes' synchronous method of the same name (the known sync/async overload trap), so its writers keep a two-line
  `withUnsafeBytesAsync`.
- **A PR-toolchain-only warning:** SocketStream's compiler (pr-91981) warned that the queue's and the handoff's
  decision enums "cannot be returned" from `Mutex.withLock` (region isolation); Xcode's didn't. They're `Sendable` now.
- **Tests:** `BytesAsyncTests/WaitingTests` (9 tests: ordering through wrap, growth, and removal; a limiter never over
  its permits under 64 tasks; each pool index held once; the latch; the queue delivering 8,000 elements once and in
  producer order through capacities 1, 2, and 64; closing; the handoff's alternation and refusal; `RawStorage` keeping
  its floor across `giveBack`/`reuse`). `swift test`: every target passes (605 tests); MQTT, BinaryParsingComparison,
  SocketStream (PR toolchain), and BytesProbe build without warnings.

## 2026-11-20, after the day's changes (baseline `m3-final`; probes `Tools/probes/results/M3-Ultra-2026-11-20/`)

The whole suite again after the two changes below, on the idle machine (load 3–5 during the run): 5 min 4 s, 1,082
benchmarks (six new 32-lane parallel rows). Against `m3-1120` (exact medians), instructions on the 886 rows of 200 K or
more: geomean **0.9999**. Changed by more than 1%: Adler-32 1 MB −20.8% and 64 B −28.0%; the parallel DEFLATE rows +1 to
+9% (more chunks a lane, and the decoder's test inputs re-encoded into more chunks; the `… sequential` rows on those
inputs rose with them, +2.7 to +4.5%); Base64 `encodedString` 1 KB −2.3%; CryptoKit's SHA-256 and HMAC 64 B rows
(controls). Times of the parallel rows: inflate dickens 24 lanes 969 → 660 µs (−32%), samba 24 lanes async Dispatch 1,356 →
964 (−29%), Main.js 24 lanes 298 → 228 (−23%), the 8-lane inflate rows −9 to −13%, deflate 1 Main.js 24 lanes −14%,
deflate 6 dickens 24 lanes −7%; the rest within ±5% but the `Parallel inflate … sequential` rows (+5 to +13%, their
new inputs). The standalone `Inflate …: Bytes` rows (`DeflateDecoder`, which
gained `InflateStream.readHeader`) have identical instruction counts. `Tools/probe all` afterwards (62 s): no decoder
segment sweep row falls back (0 of 320: five Silesia files × levels 1 and 6 × lanes 1–32); Adler-32 101.2 GB/s at 1 MB
(CRC-32 73.4); instruction rows as in the probe section below, except `tbl` with 4 registers at 1.08 a cycle (1.34–1.39 in
two other idle runs today: bimodal).

## 2026-11-20, parallel DEFLATE: no fallback at any lane count; joins overlap decoding (baselines `parallel-cliff-before` → `parallel-cliff-after`)

The parallel decoder fell back to a sequential decode, 14x slower, at 11, 22, 25, and 28–32 lanes on mozilla compressed
at level 1 (section below). The cause: one `00 00 FF FF` inside **Huffman-coded** data (compressed offset 1,861,129,
22,493 output bytes into chunk 10, mid-block), the first marker after a target at those counts; one unproven split
discarded the whole speculation. Changes (`ParallelInflate.swift`, `DeflateDecoder.swift`):

- **A segment decodes on past a false split**: reaching its end split mid-block, it continues to the next split until
  it is between blocks (its outcome records which split, `.boundary(k)`), and the join skips the segments it covered.
- **A failed segment is decoded again in place**: the join decodes its region sequentially into the output after the
  joined bytes (so matches see the real history) until it is between blocks at a later split, and resumes joining there.
  Only a failed segment 0 falls back to a full sequential decode (for `DeflateDecoder`'s error). Streams whose matches
  cross every split (zlib sync flushes) keep segment 0's parallel work.
- **Candidates are checked against DEFLATE's header rules**: skipped when the next bytes can't start a block (the
  reserved type, a stored length that doesn't match its complement, more than 286/30 codes). Never rejects a real block;
  rejected mozilla's false marker. The container header is parsed up front (`InflateStream.readHeader`), so every segment
  is raw DEFLATE (segment 0's duplicate checksum is gone).
- **Copies overlap decoding** (`InflateDelivery`): a profile showed the calling thread copying all 51 MB at the end, about
  1 ms of a 3.8 ms decode; now whichever worker makes a segment ready copies it while others decode (mozilla 24/32 lanes
  4.0/3.8 → 3.1/2.85 ms). **Each worker finds its own split points** (`SplitPoints`: each depends only on its window), not
  a serial 0.23 ms scan first (32 lanes 2.85 → 2.6 ms).
- One behaviour change: a bad trailer throws `.mismatch`, as `DeflateDecoder` does (was `.invalidValue`). Allocations:
  none in Bytes per call (`Tools/runtime-count`: only Dispatch's closure box and `_Block_copy`).

The encoder (`ParallelDeflate.swift`) now cuts up to four chunks per lane, none under 64 KB (interleaved, 4 beat 1, 2, 3,
and 6): dickens level 6 on 28/32 lanes 7.3/6.5 → 6.2/5.5 ms, samba 7.1/6.6 → 6.6/6.25, for 0.03–0.1% more output. A
32 KB floor cost Main.js (3.8 MB, 96 chunks of 40 KB) 28% more instructions at level 1 and was slower: reverted. The
streaming path keeps one chunk per lane. Both types' `lanes` documentation now recommends every core (32 lanes took up
to 23% less time than 24, 8% at the median, over five Silesia files at levels 1 and 6).

Decoder sweep, mozilla level 1 (`BytesProbe segments`, median of 5, under load; segments / ms):

| Lanes | 8 | 11 | 16 | 22 | 24 | 25 | 28 | 29 | 30 | 31 | 32 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| before | 32/8.4 | **1/59.1** | 64/5.2 | **1/55.6** | 96/4.0 | **1/55.1** | **1/57.2** | **1/60.0** | **1/54.9** | **1/56.2** | **1/57.1** |
| after | 32/7.6 | 44/6.1 | 64/4.3 | 88/3.4 | 96/2.9 | 98/2.9 | 110/2.7 | 113/2.7 | 116/2.8 | 120/3.0 | 124/2.8 |

Level 6 decode at 24 / 32 lanes: mozilla 4.1 → 3.2 / 3.9 → 2.7 ms, dickens 1.0 → 0.7 / 0.8 → 0.7, samba 1.4 → 0.9 / 1.3 →
1.0, x-ray 1.0 → 0.9 / 1.0 → 0.8, ooffice 0.8 → 0.6 / 0.7 → 0.6.

Benchmarks (p50 µs; six new 32-lane rows, `allCores`, for deflate 6 and inflate on dickens, samba, Main.js, their
"before" from the new benchmark file on the old code; under load): inflate dickens 24 lanes 944 → 668 (−29%), 32 lanes
863 → 626 (−28%), 8 lanes 1,825 → 1,603 (−12%); samba 24 lanes 1,336 → 908 (−32%), 32 lanes 1,256 → 916 (−27%); Main.js
−24% at 24 and 32 lanes, −12% at 8. Deflate 1 dickens 24 lanes 2,396 → 1,926 (−20%), deflate 6 dickens 32 lanes 6,582 →
5,595 (−15%), deflate 6 Main.js 24 lanes 1,751 → 1,375 (−21%). Instructions rose 1–5% on inflate (mostly new test inputs:
dickens, x-ray, and ooffice encode into more chunks now, and the sequential rows rose with them; the rest is each worker
scanning its windows) and on deflate where chunks were added (dickens level 1 at 24 lanes 459 M → 483 M). Rows whose
chunking didn't change: instructions within ±0.7%. Tests: `falseSplitCostsOnlyItsSegment` (stored chunks with a marker
every 256 bytes, three formats), `failedSegmentsAreDecodedAgainInPlace` (zlib streams alternating full and sync flushes),
`splitsAfterTheStreamAreIgnored`, `everyLaneCount` (1–32, generated streams), and bulk `corpusAtEveryLaneCount` (five
Silesia files × levels 1 and 6 × lanes 1–32: output, parallelism, no repairs), backed by package-visible
`lastSplitCount` and `lastRepairCount`.

## 2026-11-20, Adler-32: past `udot`'s latency (baselines `adler-before` → `adler-after`)

The `udot` kernel took 64-byte blocks with four accumulators per sum: each accumulator one `udot` a block (3 cycles'
latency), and 8 `udot` + 4 `add.4s` (forming `prefix`, the byte sum before each block) = 12 vector operations on 4 pipes,
also 3 cycles: two bounds at 64 B / 3 cycles (86 GB/s at 4.02 GHz; measured 76 at 1 MB). More accumulators don't help:
two blocks a step with 16 (8 per sum) need 8 adds a step for `prefix`, 24 operations per 128 B, still 3 cycles per 64 B
(+3% measured). Instead each 128-byte step's byte sum is one chain of eight `udot`s from zero, which no later step waits
on; only `prefix += sum` and `sum += step` carry over, and the eight weighted accumulators (weights 128…1, a 128-entry
`bytes_adler_weights`) take one `udot` each. 19 vector operations a step (16 `udot`, 2 `add.4s`, a `movi` zeroing the
chain), 26 instructions per 128 B (13 per 64 B, from 16), no spills, no calls. A last odd 64-byte block is added alone.
The reduction runs every 512 steps (64 KiB; `prefix`'s lanes reach 32,640 · m(m − 1)/2, below 2^32 for m ≤ 513;
setting the limit to 514 made the all-`0xFF` tests fail from 131,071 bytes), against 86 blocks before.

A/B in one process (old and new kernels as separate `@inline(never)` functions, interleaved, best of 9, under load; GB/s):

| Size | 64 B | 1 KB | 16 KB | 256 KB | 1 MB | 8 MB | 128 MB |
|---|---|---|---|---|---|---|---|
| before | 10.1 | 70.4 | 76.5 | 76.1 | 76.0 | 73.5 | 72.3 |
| **after** | **13.4** | **82.9** | **105.7** | **98.6** | **100.9** | **97.5** | **84.1** |
| 16 accumulators | 11.9 | 65.9 | 83.0 | 79.1 | 78.2 | 78.1 | 75.0 |

Benchmarks (one run each, under load): `Adler-32 1 MB: Bytes` 272 K → 215 K instructions (−21.0%), 17 → 12 µs;
`Adler-32 64 B (×16 K): Bytes` 1,755 K → 1,264 K (−28.0%), 110 → 78 µs; libdeflate and zlib unchanged in instructions
(their times moved 11–12% between the runs: judge by instructions). Other variants: 192-byte steps (12 weight
registers: 16 `mov.16b` and 2 `ldr` in the loop) 93 GB/s at 1 MB, 256-byte steps (one 16-long chain) 99, two 4-long
chains 98, 43 steps per reduction 97. In L1 the loop runs 2.43 cycles per 64 B against the 2.375 its 19 operations
allow: the `movi` takes a pipe. Tests: `adlerAroundDotProductChunks` moved to the new 65,536-byte limit (18 sizes, 5
unaligned starts, random and all-`0xFF` continuing from `0xFFF0FFF0`), and new `adlerOddAndEvenBlockCounts` (1–9 blocks,
remainders 0–63, 5 starts). The `Portable` and `portable-no-c` builds still build (the kernel is `HardwareCRC` only).

CRC-32's `pmull` fold, looked at and not changed: 8 accumulators, each `pmull` + `pmull2` + `eor3` per 128-byte step,
24 vector operations: 6 cycles on 4 pipes, so pipe-bound (86 GB/s at 4.02 GHz; measured 77, 90%). More accumulators
can't help (3 operations per 16 bytes is a fold's minimum); the way past is the integer pipes, scalar `crc32x` streams
alongside the `pmull` lanes, combined at the end (corsix's fast-crc32), up to about 32 GB/s more in theory. Not tried.
(2026-11-27, M1 Max: 12 accumulators, as libdeflate, took the fold from 90% to about 98% of the bound, −11% at 1 MB;
the hybrid is still not done: in-cache only, and never a client's bottleneck.)

## 2026-11-20, M3 Ultra: the whole suite after the cleanup, and the M1 Max probes repeated (baseline `m3-1120`)

M3 Ultra (24 P + 8 E), macOS 27.2.1, Xcode 27.3 (Swift 6.4.4), working tree at `6f20e6c`. One run of all three targets,
`baseline update m3-1120`: **5 min 8 s** for 1,076 benchmarks (Bytes 245, Compression 744, Base64 87). Fewer rows than
`speed-after` (483 + 830 + 99) because the coverage work merged the per-row allocation benchmarks into "all workloads"
gates and trimmed repeated Bandwidth and Write rows; 877 rows pair by name. Medians below are computed from the saved
histograms (exact; `bench-table`'s markdown rounds large counts to 2–3 digits, so "12 M → 13 M" can be +0.5%).

### Regressions: one, in parallel inflate above 24 lanes; none in the suite's rows

- **Instructions** (781 rows of 200 K or more, the ones that don't vary by process): geomean **0.982** against
  `speed-after`. Eight rows rose more than 0.5%: six `Parallel inflate` rows (+0.7 to +1.3%, the up-to-four-segments-a-lane
  change's fixed costs, recorded in the cleanup table below as +1.4–1.6%), `ECDSA verify P-256 DER` +0.75% (the plain
  `ECDSA verify P-256` row moved −0.9%), and libzstd's 16 KB row.
- **Small rows** (under 200 K instructions): the 76 that counted mallocs in the same run in `speed-after` (the malloc
  interposer active) are higher by a median **+704** instructions, Bytes and the system libraries alike (LZ4 1.6 KB:
  Bytes +673, Compression +1,591); the 20 whose metrics didn't change moved by a median **0**. A measurement change,
  not code: compare instruction counts only between rows with the same metric set.
- **Times**: geomean 0.888 against `speed-after` (recorded while other agents were building; unchanged libzstd rows
  0.73–0.77 too), so no row is a regression by time alone. The Bytes rows that didn't get faster are memory-bound or
  all-core rows, and `Deflate 6 dickens` (+5.1% time, identical instructions 1,309.7 M, 7 samples; `Deflate 6 samba`
  −5.1%): run-to-run drift.
- **Allocations**: every gate at its threshold (`Read: for-in Bytes (UInt8)`'s threshold is 1).
- **Parallel inflate falls back to one lane at some lane counts above 24** (`BytesProbe segments`, below; the suite runs
  8 and 24 lanes, so it never showed). `ParallelDeflateDecoder` picks `4 × lanes` split points just after `00 00 FF FF`
  markers, evenly spaced, and if any one is false (the bytes inside a stored block), the whole stream decodes
  sequentially. Silesia's mozilla at level 1 (stored blocks of binary data) hits one at 25, 28, and 32 lanes (and, by the
  full 1–32 sweep of `Tools/probe bytes segments`, at 11, 22, 29, 30, and 31 too):

  | mozilla, level 1 (51.2 MB) | 8 | 16 | 24 | 25 | 26 | 27 | 28 | 32 |
  |---|---|---|---|---|---|---|---|---|
  | segments | 32 | 64 | 96 | **1** | 104 | 108 | **1** | **1** |
  | ms (median of 5) | 8.4 | 5.2 | 4.0 | **56.1** | 4.2 | 3.9 | **56.2** | **57.5** |

  Level 6 on the same file, and dickens, samba, x-ray, and ooffice at both levels, split at every count. The splits
  depend only on their number, so one segment per lane (before the cleanup) made at 25–32 lanes the splits four
  segments a lane makes at 6–8, which decode in parallel: the change made the miss likely at all-core lane counts
  (`activeProcessorCount` is 32 here). Fixed the same day (section above): parallel at every lane count.

### Improvements against `speed-after` (instructions)

Each matches the cleanup table below: DEFLATE level 1's inner loop (`Deflate 1` corpus rows −12.7 to −18.7%, streaming
and the TLS pipelines with it, parallel deflate 1 −12.4 to −17.0%), Adler-32 with `udot` (1 MB −51.1%, 64 B −25.1%),
per-value `Nibble` writes (−29.6%), the array builder (−5.2%), CRC-32's literal tables at 64 B (−3.2%). Not attributed:
`Bulk BE24`/`BE32: read(_:_:into:)` −16.1%/−15.9%. Base64's `Decode … : Scalar table` rows (−56%, 9x faster) are the
benchmark's reference decoder no longer reading its table from a lazy global per call (the rule in AGENTS.md), not Bytes.

### Probes: what the M3 Ultra's cores can do, measured the M1 Max way

The 2026-11-19 M1 Max probes (below) were throwaway; these were rebuilt from their description in the session's
scratchpad: a C program of inline-asm chains (`insn`), a C memory probe (`mem`), and a package depending on `Bytes`
(`BytesProbe`: checksums, parallel lanes, segments). P-core QoS, idle machine, after the suite.

**Instructions.** The dependent-`add` calibration read **4.02 GHz** (3.90–4.05 in three runs), the P core's clock, so
no rescaling (the M1 Max probe read 2.82 GHz and was scaled). Cycles from three runs (±4%):

| Instruction | M3 latency | M3 per cycle, 8 chains | M3 per cycle, 16 chains | M1 Max latency / per cycle (8 chains) |
|---|---|---|---|---|
| `add`, `eor`, `eor3`, `bcax`, `shl`, `zip1`, `uzp1`, `ext`, `rev32` | 2 | 4 | 4 | 2 / 4 |
| `tbl` 1 or 2 registers; `tbx` 1 register | 2 | 4 | 4 | 2 / 4 |
| `tbl` 3 / 4 registers | 4 / 4.8 | 2.0 / 1.35 | 2.0 / 1.35 | 4 / 1.9, 1.3 |
| `tbx` 2 registers | 4 | 1.9 | 1.9 | — |
| `tbx` 4 registers (chained through the index) | 5.9 | 0.85 | 0.95 | 8 / 1.0 |
| `usra`, `mul.4s`, `umull`, `udot`, `pmull`, `pmull2` | 3 | 2.7 | **4** | 3 / 2.7 |
| `aese` / `aesmc` | 2.7 / 2 | 2.7 / 4 | **4** / 4 | 3, 2 / 2.7, 4 |
| `aese`+`aesmc` pair | **2.6 per pair** | 2.7 | **4** | 6 per pair / 2.6 |
| `fmla.4s` | 3.6 | 2.1 | **4** | 4 / 2.0 |
| `sha256h`, `sha512h` | 4, 2 | 0.5 | 0.5 | 5, 3 / 0.5 |
| `crc32x`, scalar `mul` | 3, 3 | 1, 2 | — | not measured |

**Eight chains cap a 3-cycle instruction at 8/3 = 2.7 a cycle**: that is the M1 Max table's "2.7" for `udot`, `pmull`,
`aese`, and the multiplies, and the M3 reads the same with eight. With 16 chains the M3 issues all of them at **4 a
cycle** (and `fmla` at 4, not 2): the M1 Max's real rate for them is unmeasured. The M3 fuses `aese`+`aesmc` into a
2.6-cycle step (the M1 Max: 6 a pair), and `tbx` with 4 registers chained through its index is 6 cycles (8).

**Memory** (pointer chase, one pointer per 128-byte line, random order):

| Working set | M3 Ultra | M1 Max |
|---|---|---|
| 16–128 KB (L1D) | 1.0 ns (4 cycles) | 0.93–1.2 ns (3) |
| 256 KB–2 MB (L2) | 4.5–6.0 ns (18–24 cycles) | 5.3–5.6 ns (17–18) |
| 4 / 8 MB | 7.3 / 8.2 ns | 6.3 / 8.5 ns |
| 16 / 24 / 32 MB | 15 / 30 / 41 ns | 35 / — / 52 ns |
| 48 / 64 MB | 49 / 53 ns | — / 100 ns |
| 128 / 256 / 512 MB (DRAM) | 106 / 127 / 128 ns | 121–124 ns |

One-core bandwidth (128-bit loads into four `eor` accumulators; `stp q` stores): reads 133 GB/s in L1, 108–115 from
256 KB to 64 MB, 89 at 128 MB, **80 at 256 MB** (M1 Max: 61); stores **122–126 GB/s from 4 MB to 256 MB** (91–110 at
256 KB–1 MB; M1 Max 62). Read bandwidth by threads (256 MB each, GB/s total):

| Threads | 1 | 2 | 3 | 4 | 6 | 8 | 10 | 12 | 16 | 24 | 32 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| M3 Ultra | 80 | 122 | 156 | 191 | 188 | 224 | 241 | 243 | **254** | 254 | 253 |
| M1 Max | 61 | 115 | 114 | 113 | 102 | 115 | 126 | | | | |

The M3 Ultra levels off at 16 threads (254 GB/s, about 31% of the 819 GB/s the whole chip, GPU included, is rated
for); the M1 Max at two.

**Checksums** (one thread, best of 9; GB/s):

| Size | 64 B | 1 KB | 16 KB | 256 KB | 1 MB | 4 MB | 8 MB | 32 MB | 128 MB |
|---|---|---|---|---|---|---|---|---|---|
| CRC-32, M3 Ultra | 16.1 | 70.9 | 79.1 | 77.6 | 77.3 | 77.6 | 77.4 | 77.2 | 73.9 |
| CRC-32, M1 Max | | | | 61.6 | | 61.6 | | 58.4 | 58.8 |
| Adler-32 (`udot`), M3 Ultra | 19.8 | 72.6 | 76.7 | 76.0 | 76.4 | 75.3 | 74.9 | 74.3 | 72.6 |
| Adler-32 (`udot`), M1 Max | 8.2 | 56.0 | 57.2 | | 58.0 | | 55.7 | | |

The first M3 measurement of the `udot` Adler-32: 1.31x the M1 Max at 1 MB, about the clock ratio. Its loop (`Tools/loops`
on `Adler32.checksum`) is 16 instructions per 64 bytes, eight `udot`s into eight accumulators, each written once an
iteration: it is **bound by `udot`'s 3-cycle latency**, not its throughput (64 bytes per 3 cycles: 86 GB/s at 4.02 GHz,
measured 76; on the M1 Max 69 at 3.23 GHz, measured 58). (Fixed the same day, section above: 101 GB/s at 1 MB.)

**Parallel DEFLATE by lane count** (`ParallelDeflateEncoder`/`Decoder`, 256 KB chunks, raw, independent chunks for
decoding; medians of 7 encodes and 9 decodes, ms):

| File, level | Direction | 1 | 2 | 4 | 8 | 12 | 16 | 20 | 24 | 28 | 32 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| dickens 10.2 MB, 1 | encode | 37.2 | 19.7 | 10.6 | 5.3 | 3.6 | 2.8 | 2.8 | 2.4 | 2.3 | 2.1 |
| dickens, 6 | encode | 120.7 | 62.3 | 33.9 | 17.3 | 11.6 | 8.8 | 7.1 | 8.3 | 7.3 | 6.5 |
| mozilla 51.2 MB, 1 | encode | 181.7 | 96.2 | 49.3 | 25.6 | 17.1 | 13.1 | 10.6 | 9.0 | 8.2 | 8.5 |
| mozilla, 6 | encode | 406.9 | 208.9 | 114.3 | 57.5 | 39.7 | 29.7 | 24.1 | 20.5 | 18.9 | 17.7 |
| dickens, 1 | decode | 11.6 | 6.1 | 3.2 | 1.9 | 1.3 | 1.1 | 1.1 | 0.9 | 0.9 | 0.8 |
| dickens, 6 | decode | 10.0 | 5.3 | 3.1 | 1.8 | 1.2 | 1.0 | 1.0 | 1.0 | 0.8 | 0.8 |
| mozilla, 1 | decode | 52.7 | 29.3 | 16.1 | 8.6 | 6.4 | 5.2 | 4.6 | 4.0 | **54.9** | **55.0** |
| mozilla, 6 | decode | 53.2 | 29.5 | 15.9 | 8.3 | 6.2 | 5.2 | 4.6 | 4.2 | 3.8 | 3.7 |

(dickens is the M1 Max table's "9.7 MB": 10.2 million bytes.) Encoding on 24 P cores: 19.8x one lane (mozilla level 6);
all 32 cores another 14% (20.5 → 17.7 ms), as the M1 Max's two E cores gave 10–13%. Decoding with four segments a lane
now gains from the E cores too (mozilla level 6: 24 → 32 lanes, 4.2 → 3.7 ms; on the M1 Max, before the change, 9–10
lanes were slower than 8), except where it falls back (above). Against the M1 Max at 8 lanes: encoding 1.21–1.28x
faster (mozilla level 6 70.1 → 57.5 ms), decoding 1.30x, roughly the clock; at the full chips (32 lanes against 10),
encoding 3.1–3.6x.

## 2026-11-19, M1 Max against M3 Ultra (baselines `d2-final` → `m1max`, `trk-final-portable*` → `m1max-portable*`; Swift 6.4.4)

The repository moved to a new machine, and every package's suite was run again there. Same code, same compiler (Xcode
27.3's Swift 6.4.4), a different CPU: this is the cheapest measurement of what the hardware contributes.

| | M3 Ultra (earlier baselines) | M1 Max (`m1max`, `m1max-portable`, `m1max-portable-no-c`) |
|---|---|---|
| Cores | 24 P + 8 E (32 logical) | 8 P + 2 E (10 logical) |
| P-core max clock | ~4.05 GHz | ~3.23 GHz (1.25x lower) |
| Memory | 256 GB LPDDR5-6400, 1,024-bit, 819 GB/s | 64 GB LPDDR5-6400, 512-bit, 400 GB/s |
| P-cluster L2 | not measured here | 12 MB |
| OS | macOS 27.2 | macOS 27.2.1 |
| ISA | NEON, AES, PMULL, SHA1/2, SHA512, SHA3, CRC32, DotProd, FHM, LSE, FCMA, FP16 | the same set; no I8MM or BF16 |

Method: one full run per build (`./bench optimized baseline update m1max`; `./bench portable|portable-no-c … --filter`
the 200 benchmarks the M3 portable baselines had), one package at a time. Caveats: `corespotlightd` used about one
core during the Bytes runs (indexing new files; couldn't be stopped), so parallel and many-thread rows are less
trustworthy than single-thread ones. The M3 baselines were taken at slightly earlier commits, so the **Instructions**
metric is the check that both machines ran the same code (below). Times in `Tools/bench-table` are rounded to 2–4
significant digits: ratios of rows near 2 µs are good to about ±3% only. "Ratio" is M1 Max time over M3 Ultra time
(above 1 = M1 Max slower; the clock alone predicts 1.25). 773 Time rows pair; unpaired: 110 M3-only (50 `32 cores`
bandwidth rows, 60 `24 lanes` parallel rows: benchmark names that follow the machine's core count) and 106
M1-only (50 `10 cores`, 30 LZMA, 20 `Parallel Brotli … 8 lanes`, 6 ASCII rows: no `d2-final` counterpart).

### Headline

Geometric mean of the time ratio over the 773 pairs: **1.31** (min 0.96, max 2.14). If the clock were the only
difference it would be 1.25; the rest, 1.31 / 1.25 = 1.045, is about 4% more work per clock on M3 (interpretation:
a better core, or a faster cache; not separated). By group (groups with at least 4 pairs, by the name's first word;
Bandwidth is split by working set):

| Group | n | Geomean | Min | Max |
|---|---|---|---|---|
| Back-references | 14 | 1.47 | 1.09 | 1.85 |
| Write | 64 | 1.41 | 1.18 | 2.12 |
| Brotli | 96 | 1.35 | 1.08 | 1.87 |
| Pipeline | 12 | 1.34 | 1.15 | 1.65 |
| Inflate | 64 | 1.33 | 0.96 | 2.14 |
| Deflate | 98 | 1.33 | 1.04 | 1.87 |
| TLS | 6 | 1.31 | 1.24 | 1.40 |
| Parallel | 45 | 1.31 | 1.20 | 1.65 |
| Two | 6 | 1.31 | 1.17 | 1.41 |
| ChaCha20-Poly1305 | 8 | 1.31 | 1.24 | 1.38 |
| Bandwidth, 512 MB, 1 core | 71 | 1.31 | 1.08 | 1.92 |
| AES-128-GCM | 8 | 1.29 | 1.22 | 1.35 |
| forEach | 10 | 1.28 | 1.26 | 1.32 |
| Fields | 7 | 1.28 | 1.19 | 1.41 |
| Literals | 4 | 1.27 | 1.07 | 1.45 |
| Adler-32 | 5 | 1.27 | 1.20 | 1.32 |
| Bandwidth, in cache (4 MB) | 71 | 1.26 | 1.05 | 1.62 |
| Zstd | 128 | 1.24 | 0.97 | 1.53 |
| Span | 14 | 1.21 | 1.06 | 1.35 |
| Bulk | 4 | 1.20 | 1.10 | 1.29 |
| Runs | 12 | 1.20 | 1.00 | 1.39 |
| Other (11 groups of 2–3 rows, n = 26) | 26 | 1.25 | 1.08 | 1.46 |

The small groups: CRC-32 1.19, SHA-256 1.21, SHA-1 1.19, HMAC-SHA1 1.19, PBKDF2-HMAC-SHA1 1.14, AES-128-CTR 1.39,
LEB128 1.21, Prefixed 1.26, Search 1.23, Bits 1.34, Array 1.42. The hash rows (1.14–1.21) are below the clock ratio.

### Absolute numbers

Times are p50 per iteration. Rates are bytes over time in GB/s (10^9), from the file sizes (Silesia's exact sizes, `MB` as
MiB for the fixed-size rows), so they carry the time's rounding.

| Benchmark | M3 time | M3 GB/s | M1 Max time | M1 Max GB/s | Ratio |
|---|---|---|---|---|---|
| Inflate dickens (9.7 MB): Bytes | 8.765 ms | 1.2 | 11 ms | 0.93 | 1.25 |
| Inflate dickens (9.7 MB): libdeflate | 8.487 ms | 1.2 | 11 ms | 0.93 | 1.30 |
| Inflate x-ray (8.1 MB): Bytes | 15 ms | 0.56 | 19 ms | 0.45 | 1.27 |
| Deflate 1 dickens (9.7 MB): Bytes | 38 ms | 0.27 | 49 ms | 0.21 | 1.29 |
| Deflate 1 dickens (9.7 MB): libdeflate | 35 ms | 0.29 | 44 ms | 0.23 | 1.26 |
| Deflate 6 dickens (9.7 MB): Bytes | 127 ms | 0.08 | 155 ms | 0.066 | 1.22 |
| Brotli decode q11 dickens (9.7 MB): Bytes | 14 ms | 0.73 | 21 ms | 0.49 | 1.50 |
| Brotli decode q11 dickens (9.7 MB): Google | 14 ms | 0.73 | 18 ms | 0.57 | 1.29 |
| Brotli decode q5 x-ray (8.1 MB): Bytes | 27 ms | 0.31 | 40 ms | 0.21 | 1.48 |
| Brotli decode q5 x-ray (8.1 MB): Google | 25 ms | 0.34 | 35 ms | 0.24 | 1.40 |
| Zstd decode L3 dickens (9.7 MB): Bytes | 6.128 ms | 1.7 | 9.142 ms | 1.1 | 1.49 |
| Zstd decode L3 dickens (9.7 MB): libzstd | 7.877 ms | 1.3 | 10 ms | 1.0 | 1.27 |
| Zstd decode L3 mozilla (48.8 MB): Bytes | 31 ms | 1.7 | 43 ms | 1.2 | 1.39 |
| Zstd decode L3 mozilla (48.8 MB): libzstd | 39 ms | 1.3 | 46 ms | 1.1 | 1.18 |
| Zstd decode L3 x-ray (8.1 MB): Bytes | 6.82 ms | 1.2 | 9.511 ms | 0.89 | 1.39 |
| ChaCha20-Poly1305 seal 1 MB: Bytes | 420 µs | 2.5 | 551 µs | 1.9 | 1.31 |
| ChaCha20-Poly1305 seal 1 MB: CryptoKit | 1.24 ms | 0.85 | 1.605 ms | 0.65 | 1.29 |
| AES-128-GCM seal 1 MB: Bytes | 133 µs | 7.9 | 162 µs | 6.5 | 1.22 |
| AES-128-GCM seal 1 MB: CryptoKit | 111 µs | 9.4 | 147 µs | 7.1 | 1.32 |
| AES-128-CTR 1 MB: Bytes | 62 µs | 17 | 85 µs | 12 | 1.37 |
| SHA-256 1 MB: Bytes | 400 µs | 2.6 | 468 µs | 2.2 | 1.17 |
| CRC-32 hardware, 256 KB | 485 µs | 0.54 | 557 µs | 0.47 | 1.15 |
| Adler-32 1 MB: Bytes | 28 µs | 37 | 36 µs | 29 | 1.29 |
| Adler-32 1 MB: libdeflate | 15 µs | 70 | 18 µs | 58 | 1.20 |
| TLS seal 4 MB ChaCha20-Poly1305, 1 lane | 1.835 ms | 2.3 | 2.398 ms | 1.7 | 1.31 |
| TLS seal 4 MB ChaCha20-Poly1305, 8 lanes | 288 µs | 15 | 374 µs | 11 | 1.30 |
| TLS seal 4 MB AES-128-GCM, 8 lanes | 119 µs | 35 | 167 µs | 25 | 1.40 |
| Parallel inflate dickens: sequential | 10 ms | 1.0 | 13 ms | 0.78 | 1.30 |
| Parallel inflate dickens: 8 lanes, sync | 1.782 ms | 5.7 | 2.337 ms | 4.4 | 1.31 |
| Parallel deflate 6 dickens: 8 lanes, sync | 17 ms | 0.60 | 21 ms | 0.49 | 1.24 |
| Bandwidth: Byte4, in cache (4 MB) | 43 µs | 98 | 50 µs | 84 | 1.16 |
| Bandwidth: Byte4, 512 MB, 1 core | 7.102 ms | 76 | 8.897 ms | 60 | 1.25 |
| Bandwidth: raw SIMD read, 512 MB, 1 core | 6.865 ms | 78 | 8.815 ms | 61 | 1.28 |
| Write: raw SIMD store, 512 MB, 1 core | 4.755 ms | 113 | 8.618 ms | 62 | 1.81 |

Rows that don't pair, from the same TSVs. Many cores, 512 MB: the 16 `Byte`, `Byte2` … `Byte16` rows take 2.25–2.34 ms
on the M3 (`32 cores`) and 4.30–4.50 ms on the M1 Max (`10 cores`), a ratio of 1.9 (the memory bandwidth ratio is 2.05), nearly
the same time whatever the width: memory-bound on both. Lane counts: `Parallel … 24 lanes` on
M3 against the same `8 lanes` benchmark on M1 Max (60 pairs by name): geomean 2.37, from 1.22 to 3.77; 9.7 MB
Deflate 6 is 5.8 ms against 21–22 ms (3.4–3.8x; 3 times the lanes and 1.25 times the clock is 3.75). The `8 lanes`
Parallel inflate dickens is 5.6x faster than sequential on both machines (10 / 1.782 ms; 13 / 2.337 ms).

### Instructions

773 Instructions pairs: 726 print identical, 771 are within 2%, and 2 differ more, both comparator libraries and not
Bytes: `Brotli decode q11 JSON (1.6 KB): Apple Compression` 50,000 → 49,000 (−2.0%, a rounding step of the printed value)
and `Zstd decode L3 xml (5.1 MB): libzstd` 32,000,000 → 31,000,000 (−3.1%; libzstd is Homebrew's, system Compression
is a different macOS point release, 27.2 against 27.2.1: neither checked). The other 45 non-identical rows are under 2%,
which fits rounding of 2–3 digit values (not checked row by row). So for Bytes' own code the time ratios are hardware
ratios. Malloc counts: of 664 pairs 11 differ, all `Parallel … 8 lanes, async Dispatch` rows (deflate 13 → 7 on M1 Max,
inflate 8–12 → 6): not investigated (a guess: Dispatch creates fewer worker threads when the lanes equal the P cores).

### Outliers

Slowest ten (M1 Max / M3; times in µs):

| Ratio | Benchmark | M3 | M1 Max |
|---|---|---|---|
| 2.14 | Inflate Main.css (375.7 KB): zlib | 97 | 208 |
| 2.13 | Write: Byte10, memory (512 MB), 1 core | 16,000 | 34,000 |
| 2.02 | Write: Byte10, in cache (4 MB) | 129 | 261 |
| 1.97 | Inflate gzip Main.css (375.7 KB): zlib | 109 | 215 |
| 1.92 | Bandwidth: read(_:_:into:) Byte5, memory, 1 core | 12,000 | 23,000 |
| 1.91 | Bandwidth: read(_:_:into:) Byte3, memory, 1 core | 11,000 | 21,000 |
| 1.91 | Bandwidth: read(_:_:into:) Byte6, memory, 1 core | 11,000 | 21,000 |
| 1.87 | Brotli decode q5 Main.css (375.7 KB): Apple Compression | 220 | 412 |
| 1.87 | Deflate 1 JSON (119.0 KB): zlib | 167 | 312 |
| 1.85 | Back-references: distance 1, 3-32 B | 20 | 37 |

- **Mid-size inputs.** Four of the ten are 119–376 KB inputs. All 31 `Main.css` (375.7 KB) rows average 1.55 and all 37
  `JSON (119.0 KB)` rows 1.51, in every library (zlib, libdeflate, Bytes, Apple Compression, Google Brotli).
  Geomean ratio by input size over the Inflate, Deflate, Brotli, Zstd, Pipeline, and Parallel rows: 1.06 at 1 KB, 1.16 at
  1.6 KB, 1.21 at 4 KB, 1.25 at 16 KB, 1.30 at 64 KB (the 1–64 KB sizes are Zstd rows only), 1.45 at 256 KB, **1.52 at
  119 KB, 1.55 at 376 KB**, then 1.26–1.33 from 3.8 MB up. Measured; the cause is not investigated (a cache or prefetch
  difference between the chips is a guess, untested).
- **`Write: Byte10`** is slow on both the cached and the memory run (2.02 and 2.13; its neighbours `Byte9` and `Byte11`–`Byte16`
  are 1.18–1.66), so not bandwidth: something about that width on the M1 Max. The `Bandwidth: read(_:_:into:)`
  `Byte3`/`5`/`6` rows are 1.25–1.47 in cache and 1.9 from memory (`Byte7`: 1.21 and 1.73). Not investigated.
- **`Write: raw SIMD store, 512 MB`** is 1.81 (and 1.76 in cache), against reads at 1.2–1.3: stores are what the M1 Max does
  worst here, at 62 GB/s on one core, the same as its reads. Not investigated.
- The `3-32 B` back-reference rows (1.71–1.85 at distances 1–7; distance 8 is 1.21) are 14–20 µs on M3: short copies,
  rounded times; not investigated.

Fastest twelve (ratio about 1.05 or below; 8 of them at or below 1.03; times in µs):

| Ratio | Benchmark | M3 | M1 Max |
|---|---|---|---|
| 0.96 | Inflate JSON (1.6 KB): libdeflate | 3.293 | 3.167 |
| 0.97 | Zstd decode L19 mozilla 1 KB: libzstd | 2.501 | 2.417 |
| 1.00 | Inflate gzip JSON (1.6 KB): Bytes | 3.209 | 3.209 |
| 1.00 | Runs: bytes, 1000 each, write(repeating:count:) | 1.292 | 1.292 |
| 1.00 | Zstd decode L3 xml 1 KB: Bytes | 2.167 | 2.167 |
| 1.02 | Zstd decode L3 dickens 1 KB: libzstd | 2.667 | 2.709 |
| 1.02 | Zstd decode L3 mozilla 1 KB: Bytes | 2.042 | 2.085 |
| 1.03 | Runs: bytes, 1000 each, generating write (before) | 1.291 | 1.333 |
| 1.04 | Deflate 1 JSON (1.6 KB): libdeflate | 6.791 | 7.043 |
| 1.04 | Zstd decode L3 xml 1 KB: libzstd | 2.209 | 2.291 |
| 1.05 | Zstd decode L3 dickens 16 KB: libzstd | 22 | 23 |
| 1.05 | Bandwidth: for-in Byte2, in cache (4 MB) | 103 | 108 |

Ten of the twelve are 1–7 µs benchmarks (timer resolution, about ±3%), mostly 1–1.6 KB inputs, with the same instruction
counts. That they sit near 1.0 and not 1.25 is measured (the 1 KB Zstd rows average 1.06): a cost that doesn't scale with
the clock (short dependency chains, memory latency, or fixed harness costs) is a guess; not investigated.

### Zstd against libzstd

Over the 48 Zstd decode rows per implementation (streaming rows left out), Bytes' geomean ratio is 1.31 and libzstd's is
1.15. For the 16 large files libzstd/Bytes time goes from 1.29 on M3 to 1.09 on M1 Max (all 48 rows: 1.23 → 1.09). So Bytes'
Zstd decoder's lead over Homebrew's libzstd 1.5.7 shrinks on the M1 Max, from about 29% to about 9% on large inputs. Instruction
counts match (Bytes' code is the same), so why libzstd holds up better on M1 Max isn't investigated. The other comparators move
with Bytes (same selection): Deflate Bytes 1.33, libdeflate 1.33, zlib 1.31, Apple Compression 1.34; Inflate Bytes 1.33,
libdeflate 1.28, zlib 1.39, Apple 1.30; Brotli decode and encode Bytes 1.35, Google 1.30, Apple 1.37.

### The three builds on M1 Max

The 200 benchmarks of the portable baselines (`optimized` from `trk-final` on M3 and `m1max` on M1 Max, `portable`,
`portable-no-c`; Time, geomean of the second build's time over the first's):

| | M3 Ultra | M1 Max |
|---|---|---|
| portable / optimized, time | 0.997 | 1.007 |
| portable-no-c / optimized, time | 0.995 | 1.014 |
| portable / optimized, instructions | 1.032 | 1.032 |

The M1 Max / M3 Ultra ratio over the same 200 is 1.316 for the optimized build, 1.330 for portable, and 1.342 for
portable-no-c.

Measured: the three builds are within 1.4% of each other in time on both machines (+3.2% in instructions for the portable
builds, identically on both), so the C modules' NEON paths make no difference to this set of 200. It is mostly Bandwidth (71),
Write (32), Back-references, Span, Runs, with only 2 ChaCha20-Poly1305 and 2 Adler-32 rows and no CRC-32 or SHA, so the set says little about the C modules.
The differences are in a few groups: Write 1.05 / 1.04 on M3 and 1.09 / 1.11 on M1 Max (portable / no-c; `Write: Byte3, in
cache` is 2.16x and 2.03x slower in the portable build on M3 and M1 Max alike), Search 0.85 on M3 and 1.00 on M1 Max (2 rows),
Bits 1.00 against 0.91. The M1 Max penalty over the M3 barely depends on the build (1.316, 1.330, 1.342).

### Observations

- Measured: an M1 Max core takes 1.31x as long as an M3 Ultra core across 773 benchmarks with the same instruction counts,
  against a clock ratio of 1.25. The large-file rows in the table are 1.22–1.50.
- Measured: the ratio isn't uniform: about 1.06 for 1 KB inputs, 1.5 for 100–400 KB inputs, 1.3 for multi-MB inputs.
  A single "M3 is X times faster" figure hides this. Cause open.
- Measured: memory-bound many-core rows track the memory system: 1.9x for 10 against 32 cores (bandwidth ratio 2.05);
  one core reads at 78 against 61 GB/s (1.28) and stores at 113 against 62 (1.81, in cache too).
- Measured: Bytes' Zstd decoder gains less over libzstd on the M1 Max (1.29x → 1.09x on large inputs).
- Measured: this machine change doesn't change which build is fastest: the three builds stay within 1.4% on this set.
- Not tested: the code was tuned on the M3 (the `tbl` kernels, eight-block ChaCha20, `pmull` folding). These runs compare
  one version of the code on two chips, so they can't say whether other variants would rank differently on the M1 Max.
- Interpretation, untested: the 4% per-clock difference is more likely the memory system than the instruction set,
  since both chips execute the same instructions here (same counts) and have the same ISA features for these kernels.
- Measured, after the fact: the first runs overlapped `corespotlightd` and `mediaanalysisd` indexing the new files. The
  other packages were re-run on the idle machine (`m1max-2`, geomean of re-run over first run: Base64 0.998, MQTT 0.990,
  NativeZip 0.988, NativeAEA 0.996, BinaryParsingComparison 1.000), and so was a 200-benchmark subset of this suite (the
  portable list, optimized build, baseline `m1max-2`): geomean **0.999**, 189 rows within ±10%. The exceptions: Adler-32
  (changed code, next section), six `Write … in cache (4 MB)` rows that were 21–26% *slower* in the re-run (65–68 → 82 µs;
  M3 38–53 µs, so their ratios of 1.7–2.1 are real and wobble by 25% between runs), and one row each of Literals and
  Back-references (+11%). The one large disturbance in the first runs was NativeZip's CRC-32 over 32 MB (1,354 µs, then
  616 µs idle; see that file). The parallel rows of this suite were not re-run.

## 2026-11-19, M1 Max experiments: what the hardware offers beyond the M3-tuned code

Everything above ran one version of the code, tuned on the M3 Ultra. This section asks what the M1 Max could do better,
with throwaway C probes (scratch, not checked in) and a probe package depending on `Bytes`, all on the idle machine.

**Re-measured 2026-11-21** on the same machine (macOS 27.2.1, Xcode 27.3, Swift 6.4.4). The instruction, latency, and
bandwidth probes are now a Tool, `Tools/cpu-probe` (C and inline assembly in `Tools/lib/cpu-probe.c`); the checksum
and lane probes are a scratch package again, and the CRC variants a scratch C file. Two errors in the first probe changed
the instruction table: its clock calibration read 2.82 GHz (the scalar `add` chain now reads 3.21 GHz, and a vector `add`
then comes out at exactly 2.00 cycles, so cycles are no longer ±15%), and its throughput loops had 8 independent chains,
which capped every 3-cycle instruction at 8 ÷ 3 = 2.7 a cycle (with 16 chains, `udot`, `pmull`, `aese`, `mul`, `usra` run
4 a cycle). The parallel decoder has also changed since (up to 4 segments per lane, taken from a queue). Each subsection
below has the new numbers and says what changed. Spotlight indexed for a few minutes during the work: the single-core
probes ran before it started; the lane and multi-thread bandwidth tables are from runs after it stopped (an earlier lane
run during it agreed within 5% except at 9–12 lanes).
The M1 Max has the same ISA features as the M3 for these kernels (NEON, AES, PMULL, SHA-1/2/3/512, CRC32, DotProd, FHM; no
I8MM, BF16, SVE, SME), so "M1-specific" here means microarchitecture and core layout, not instructions the M3 lacks.

### Adler-32 with UDOT: 2x faster (changed code)

`Adler32.checksum` was Swift SIMD in 16-bit lanes (32 bytes a step, 30 GB/s on one M1 Max core; libdeflate's was
64 GB/s). `FEAT_DotProd`'s `udot` adds four bytes times four weights into each 32-bit lane in one instruction, which is
what Adler-32's two sums are: the byte sum (dot with ones) and the position-weighted sum (dot with 64, 63, …, 1). Swift's
SIMD has no widening dot product, so, as for `pmull`, the instruction is a `static inline` wrapper in `CBytesCRC.h`
(`bytes_crc_udot`, `bytes_adler_weights`) and the loop is Swift (`Adler32._updateDotProduct`): 64-byte blocks, four
independent accumulators per sum, 86 blocks (5,504 bytes) per reduction so no 32-bit lane overflows. It runs only under
`HardwareCRC` and not `Portable`, as the CRC-32 folding does; the other builds keep the old kernel (the
`Portable` and `portable-no-c` targets build; those builds' test target does not compile, in `AESGCMTests`
(`AESGCM.reduce`), unrelated to this change, so the new tests ran in the default build only). Whole 64-byte blocks go through UDOT, then the old 32-byte
loop and bytes loop finish.

Tests (`AdlerTests`, all passing, debug and release): the existing 82 sizes against zlib, all-`0xFF` worst case, and new
`adlerAroundDotProductChunks`: 12 sizes around one, two and three reduction chunks, from 5 starts that aren't aligned,
random bytes and 0xFF bytes with a continuing value near the modulus.

Baselines `m1max` → `m1max-adler` (M1 Max, one run each, back to back on an idle machine; the unchanged zlib and libdeflate
rows are the control):

| Benchmark | Time before → after | Instructions before → after | Mallocs |
|---|---|---|---|
| Adler-32 1 MB: Bytes | 36 → 19 µs (**−47%**, 29 → 55 GB/s) | 555 K → 271 K (−51%) | 0 → 0 |
| Adler-32 64 B (×16 K): Bytes | 147 → 130 µs (−12%) | 2,345 K → 1,754 K (−25%) | 0 → 0 |
| Adler-32 1 MB: libdeflate (control) | 18 → 18 µs | 305 K → 305 K | 0 |
| Adler-32 1 MB: zlib (control) | 64 → 63 µs | 527 K → 527 K | 0 |

A probe (`Adler32.checksum` in a loop, about 256 MB per timing, best of 9; before is the same probe built with Bytes'
`Portable` trait, which keeps the old kernel; re-run 2026-11-21): 64 B 9.8 → 14.7 GB/s, 1 KB 29.2 → 56.0, 16 KB 29.8 →
57.1, 1 MB 29.6 → 56.9, 8 MB 28.8 → 56.0. (The first run's probe read 7.2 → 8.2 at 64 B and 29.8 → 58.0 at 1 MB; its loop
isn't recorded.) In a C probe on the same day, libdeflate's `libdeflate_adler32` ran 62.2 GB/s at 1 MB and zlib's
`adler32` 16.9. `Tools/loops` on the release object: the inner loop is 16 instructions per 64 bytes (8 `udot.4s`, 4 `add.4s`, 2 `ldp`,
`subs`, `b.ne`), `vector128`. Its 12 vector instructions take 3 cycles on the four vector pipes, and each of the eight
accumulators takes one `udot` a block (3 cycles of latency, below), so both limits say 3 cycles per 64 bytes: 68 GB/s at
3.21 GHz, of which it reaches 83%. (The first write-up said "bound by `udot` throughput, about 2.7 a cycle": the same 3
cycles, from the probe's chain limit.) Getting past it needs fewer vector instructions per block (the 4 `add.4s` for the
running total) and more accumulators (two blocks an iteration), both; not tried. Not measured on the M3 Ultra
(no access): the instruction exists there, so a gain is likely, but its size depends on that core's `udot` rate.
**Corrected 2026-11-20:** the 2.7 a cycle was the probe's own limit (eight chains of a 3-cycle instruction), and the
loop is bound by `udot`'s 3-cycle *latency*: each of its eight accumulators takes one `udot` an iteration. More
accumulators, not fewer `udot`s, is the way past it. The M3 Ultra runs it at 76 GB/s (2026-11-20 section, above).

### Parallel lanes: the efficiency cores help both codecs now; one stream falls back to sequential

The parallel codecs' benchmarks use `hw.perflevel0.physicalcpu` (8 on the M1 Max) as the lane count, on the belief that
the efficiency cores finish last. Probe: `ParallelDeflateEncoder`/`ParallelDeflateDecoder`, 256 KB chunks, raw, medians
of 7 (encode) and 9 (decode) runs after one warmup, 1–16 lanes (ms; the machine has 8 P and 2 E cores). The decoder's
input is the same file encoded with independent chunks (as the benchmarks make it). Re-run 2026-11-21 on the idle
machine, with the current decoder (up to 4 segments per lane, lanes taking the next segment from a counter):

| Silesia file, level | Direction | 1 | 2 | 4 | 6 | 7 | **8** | 9 | **10** | 12 | 16 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| dickens 9.7 MB, 1 | encode | 46.9 | 24.3 | 12.5 | 8.5 | 7.3 | **6.4** | 6.7 | **6.2** | 6.3 | 6.3 |
| dickens, 6 | encode | 156.1 | 80.7 | 41.7 | 28.0 | 24.1 | **21.3** | 22.0 | **20.7** | 20.8 | 20.7 |
| mozilla 48.8 MB, 1 | encode | 221.4 | 114.4 | 58.7 | 39.6 | 34.4 | **30.4** | 28.8 | **28.4** | 28.3 | 27.6 |
| mozilla, 6 | encode | 515.3 | 266.2 | 136.7 | 92.1 | 79.9 | **70.7** | 66.6 | **64.0** | 64.1 | 63.8 |
| dickens, 1 | decode | 14.2 | 7.4 | 4.3 | 3.0 | 2.9 | **2.6** | 2.3 | **2.3** | 2.4 | 2.4 |
| dickens, 6 | decode | 13.3 | 6.9 | 4.0 | 2.8 | 2.6 | **2.4** | 2.1 | **2.2** | 2.2 | 2.2 |
| mozilla, 1 | decode | 67.1 | 35.9 | *83.9* | 13.6 | 12.2 | ***75.7*** | 10.9 | **10.3** | *74.6* | *74.6* |
| mozilla, 6 | decode | 67.1 | 35.4 | 19.4 | 13.7 | 11.9 | **10.9** | 10.8 | **10.1** | 9.9 | 10.5 |

Segments used (`lastSegmentCount`): 4 per lane up to the stream's chunk count (dickens: 40 at most); for mozilla level 1,
**1 at 4, 8, 12, and 16 lanes** (in italics): the speculation was rejected and the whole stream decoded sequentially,
in all four runs (two during the indexing, two after). 6, 7, 9, and 10 lanes (24–40 segments) decoded it in parallel.

Measured:
- Encoding scales almost linearly to 8 lanes (7.3x on mozilla level 6), and the two efficiency cores add another 3% on
  dickens and 7–9% on mozilla (70.7 → 64.0 ms, 30.4 → 28.4 ms): workers take the next chunk from a queue (`ChunkScheduler`),
  so a slow core costs nothing at the end. More than 10 lanes changes nothing. (The first run, on 2026-11-19, had 10–13% on
  mozilla and 1% on dickens.)
- The decoder now gains from the efficiency cores too: 10 lanes are 7–12% faster than 8 (dickens 2.6 → 2.3 ms, 2.4 → 2.2;
  mozilla level 6 10.9 → 10.1), and 9 lanes are no slower. The first run, with one segment per lane split evenly, had
  9–10 lanes 20–35% *slower* than 8 (a segment landed on an E core and the call waited for it). Taking segments from a queue
  fixed that, as the first run's interpretation predicted.
- **A regression, not seen by the benchmarks:** mozilla level 1 at 8 lanes (the benchmarks' lane count on this chip) takes
  75.7 ms, 7x the 10.3 ms of 10 lanes and the 11.2 ms the old decoder took at 8. The old decoder decoded this stream in
  parallel at every lane count. A sweep of segment counts over the whole corpus (every Silesia file, Main.js, and
  Main.css, levels 1 and 6, 1–16 lanes) found no other case: only mozilla level 1, at 4, 8, 12, 13, 15, and 16 lanes. The
  parallel benchmarks' inputs (dickens, samba, Main.js) decode in parallel at every count, so they can't show it. Which
  check rejects the segments (a false `00 00 FF FF` at a split, or a segment that doesn't end where the next starts) was
  not investigated. The 7x comes from rejecting the whole speculation for one bad split instead of decoding on
  sequentially from that segment.

The benchmark's rule ("lanes = P cores") now leaves 3–12% on the table for both codecs on this chip: `activeProcessorCount`
lanes would be faster. Not run on the M3 Ultra (8 E cores of 32; the rule may differ).

### What the cores can do: instruction and memory measurements (one P core)

`Tools/cpu-probe insn` (re-run 2026-11-21): latency from one dependent chain of 32 copies of the instruction, throughput
from 16 independent chains (7 for scalar instructions), best of 5, on a P core (`QOS_CLASS_USER_INTERACTIVE`). Cycles
come from the clock measured in the same run with a dependent chain of scalar `add`s (1 cycle each): 3.209–3.221 GHz in
every run, the chip's documented 3.23 GHz. Vector `add` then reads 2.00 cycles, the check that the clock held. Two runs
agreed within 4% in throughput and 0.01 cycles in latency.

| Instruction | Latency (cycles) | Throughput (per cycle) |
|---|---|---|
| `add`, `eor`, `eor3`, `bcax`, `shl`, `zip1`, `uzp1`, `ext`, `rev32` (16 B) | 2 | 4 |
| `umaxv.16b` | 3 | 4 |
| `tbl` with 1 or 2 table registers, `tbx` with 1 | 2 | 4 |
| `tbl` with 3 / 4 table registers | 4 | 2.0 / 1.33 |
| `tbx` with 2 / 3 / 4 table registers | 4 / 6 / 8 | 1.9–2.0 / 1.3 / 0.92–0.97 |
| `usra`, `mul.4s`, `umull`, `udot` | 3 | 3.9–4.0 |
| `pmull`, `pmull2` (64×64 → 128) | 3 | 4 |
| `aese` / `aesmc` | 3 / 2 | 4 / 4 |
| `aese`+`aesmc` pair (fused) | 3 per pair | 3.7–3.95 pairs |
| `fmla.4s` | 4 | 3.9–4.0 |
| `sha256h`, `sha512h`, `sha1c` | 4, 2, 4 | 0.5, 0.5, 0.25 |
| scalar `mul`, `crc32x` | 3, 3 | 2, 1 |

What changed from the first run (2026-11-19), which used 8 chains and a calibration that read 2.82 GHz: every
3-cycle instruction there read 2.7 a cycle (8 chains ÷ 3 cycles) and `fmla` 2.0 (8 ÷ 4); they all run 4 a cycle. The
fused AES pair has 3 cycles of latency, not 6. `sha256h` and `sha512h` are 4 and 2 cycles (5 and 3 before, the
calibration). The `tbl` and 4-register `tbx` rows were right.

So a multi-register `tbl` costs one vector slot per table register after the first (2 registers: 1; 3: 2; 4: 3), and a
`tbx` one per register (1: 1, up to 4: 4), with 2 cycles of latency per register after the first (4 registers: 8). A
lookup in a 64-byte table (`tbl` 4) is three slots on this core. `eor3` is as cheap as `eor` (the CRC and GHASH XOR
trees already use it). AES and carry-less multiply run 4 a cycle, the same as an `add`. So AES counter mode is limited by
its chains, not its units: Bytes' kernel keeps eight blocks in flight (`AES.swift`), each round of the eight waits 3
cycles for the last, and a group of 128 bytes takes about ten rounds of 3 cycles plus the final XOR (about 32 cycles),
4 bytes a cycle or 12.8 GB/s at 3.21 GHz. The measured AES-128-CTR (12 GB/s at 1 MB) is at that bound. The units would
take 12 blocks in about as many cycles (a round of 12 is 3 cycles of issue at 4 a cycle), about 1.5x; 11 round keys and
12 states fit in 32 registers. Not tried (the first write-up said "about 90% of the bound, little left to find", from
the 2.7-a-cycle reading). (Done 2026-11-27: `counterModeBatches12`, −18% AES-128-CTR, −25% AES-256-CTR at 1 MB; see that
day's section.)

Memory, `Tools/cpu-probe latency` (pointer chase, one pointer per 128-byte line in random order across 16 KB pages, so
working sets beyond the TLBs' reach include page walks; two runs agreed within 1 ns except 8 MB, 8.9–10.0):

| Working set | Load-to-use latency |
|---|---|
| 16–128 KB (L1D) | 0.93 ns (3.0 cycles) |
| 256 KB–2 MB (L2) | 5.5 ns (17.6 cycles) |
| 4 / 6 / 8 MB | 6.2–6.4 / 7.2 / 8.9–10.0 ns |
| 12 / 16 / 24 / 32 MB | 31 / 40 / 52 / 70 ns (system-level cache, and page walks) |
| 48 / 64 MB | 101 / 115 ns |
| 128–512 MB (DRAM) | 122–125 ns |

The first run had 16 / 32 / 64 MB at 35 / 52 / 100 ns (its access order isn't recorded); L1, L2, and DRAM agree.

Bandwidth, `Tools/cpu-probe bandwidth` (each thread reads or stores its own buffer, about 4 GB per thread, best of 3; reads
128 bytes a step into four `eor` accumulators, stores 128 bytes of one register a step):

| Threads (256 MB each) | 1 | 2 | 3 | 4 | 6 | 8 | 10 |
|---|---|---|---|---|---|---|---|
| Read, GB/s total | 60.0 | 111.5–112.2 | 112–114 | 117–118 | 118–119 | 120 | 125 |
| Store, GB/s total | 61.9 | 111.0 | | 104.2 | | 100.4 | 103.6 |

One P core, in cache: reads 134 GB/s from L1 (32 KB; 42 bytes a cycle) and 86–87 GB/s from L2 (1–4 MB); stores 100 GB/s
to L1 (31 bytes a cycle) and 72 GB/s to L2 (1 MB). One P core
already moves half of everything the CPU cluster can pull (the chip's 400 GB/s is for all agents, the GPU included); more
than two cores add little for a pure read, and all ten store less than two do. `Bytes` reads at 60 GB/s on one core (the
raw SIMD read is 61), at the probe's own ceiling. (The first run: reads 61, 115, 114, 113, 102, 115, and 126 GB/s at
1–10 threads; within 3% except 6 threads.)

### CRC-32: nothing to gain, and the 2.4x was noise

NativeZip's first M1 Max run showed CRC-32 over 32 MB at 2.38x the M3's time. Probes show the PMULL fold running at
57–62 GB/s on one core from 256 KB through 256 MB. Re-run 2026-11-21: Swift's `CRC32.checksum` 59.8, 60.5, 58.3, 58.3 GB/s
at 256 KB, 4 MB, 32 MB, 128 MB (the first run: 61.6, 61.6, 58.4, 58.8), and a C copy of the fold (8 accumulators of
`pmull` + `eor3`) 61.4, 60.7, 57.1, 58.5. A raw load-only loop tops out at 84–85 GB/s in cache (L2) and 61 from 32 MB
up, so the fold is within 5% of the memory rate at 32 MB and beyond. Software prefetch 256 B to 4 KB ahead changed at most
2%, and 8 KB ahead was slower (−10% at 32 MB, −48 to −49% at 128 and 256 MB). Two interleaved halves (four accumulators
each) changed nothing (58.7 against 58.4 at 128 MB), and the buffer's alignment (offsets 0–240 bytes in 16-byte steps,
32 MB) changed nothing (57.8–58.6). The idle re-run of NativeZip measured 616 µs, the M3's 569. New in the re-run:
libdeflate's `libdeflate_crc32` is 10% faster than the fold in cache (67.3 and 67.1 against 61.4 and 60.7 GB/s at 256 KB and 4 MB)
and level with it from memory (about 60). In cache the fold is compute-bound: 16 `pmull` and 8 `eor3` per 128 bytes are
6 cycles at 4 a cycle, 68 GB/s at 3.21 GHz, and it reaches 90% of that. zlib's `crc32` (macOS's) runs 31–32 GB/s.

### Not done

- Back-references at short distances (group ratio 1.47, `distance 1`–`7` rows 1.6–1.85, the largest in the suite for
  equal instructions) and `Write: Byte10`/stores generally (1.8–2.1): consistent with partial-width loads and stores that
  can't forward on the M1 Max, but no probe was run; a decoder that keeps the last 8 output bytes in a register would
  avoid the loads. Raw SIMD stores run 62 GB/s on the M1 Max against 113 on the M3. (Done 2026-11-27: distances 1–15
  repeat the pattern from registers, 2–5x faster on these rows; the cost was mostly the path, not forwarding.)
- Base64's decoder, tuned around `tbl`/`tbx` micro-op counts on the M3: on this core a 4-register `tbl` is three slots and
  a `tbx` four with 8-cycle latency, so a window of 2-register lookups may rank differently; not tried. (Done 2026-11-27:
  a complemented window, `tbl` and `mvn` for `movi` and `tbx`, 6–12% on 1 KB and up; 2-register lookups would cost more.)
- AES counter mode (and AES-GCM's stitched loop) with 12 blocks in flight instead of 8: the eight-block kernel is at the
  bound of its round chains, and the units allow about 1.5x (above); not tried, and the M3's rate for the fused pair isn't
  known. (Done 2026-11-27 for CTR: −18% AES-128, −25% AES-256; GCM's loop is bound by vector throughput and stays at 8.
  See that day's section.)
- The parallel decoder's rejected speculation on mozilla level 1 at 4, 8, 12, 13, 15, and 16 lanes (above): cause not
  investigated.
- ChaCha20's eight-block layout, AES-GCM aggregation, Brotli's tag filter: unchanged, ranking on the M1 Max not tested.

## 2026-11-19, bzip2 decoding (for NativeAEA's `.xip` expansion)

`BZip2Decoder`: `.bz2` streams (`BZh1`–`BZh9`, concatenated streams, randomized blocks), every block and stream CRC
checked (CRC-32/BZIP2 by slicing-by-8 and `pmull` folding): [RESULTS-bzip2.md](RESULTS-bzip2.md) (API, tests, every
version measured). Against libbzip2 1.0.8 (macOS's, `CBZip2`, tests and benchmarks only), baseline `bzip2-final`:
3.2–5.3x faster on Silesia files (dickens 275 against 58.6 MB/s, x-ray 160 against 49.3), 2.1x on 1.6 KB of JSON;
62.9 against 105.9 instructions per byte on dickens. No allocations after the decoder's 7.8 MB workspace. What made it:
a 10-bit Huffman table with the refill loaded one symbol ahead, the move-to-front list's front 16 bytes in a register,
and the inverse-BWT walk (a dependent load per byte) split into 24 interleaved walks for blocks of 32 KB or more.

## 2026-11-19, RSA signature verification (for NativeAEA's `.xip` expansion)

`RSA.PublicKey` (DER, PEM, certificates; 1024–4096 bits) and PKCS #1 v1.5 verification with SHA-1/256/384/512, and
`X509Certificate.isSigned(by:)` for RSA and ECDSA chains: [RESULTS-rsa.md](RESULTS-rsa.md) (API, tests, every version
measured). Montgomery multiplication by product scanning with a dedicated square, in Swift; nothing allocates. Verifies
Xcode `.xip` signatures and their chain to Apple Root CA. Against Security (`SecKeyVerifySignature`, key from DER):
2048-bit verification 13 µs against 19, 4096-bit 42 against 65; parse and verify 17 against 24 µs (baseline
`rsa-final`).

## 2026-11-18, Apple's compression formats, NIST curves, HPKE, scrypt, and X.509 (for NativeAEA)

Five parallel pieces of work, each with its own record (method, every version measured, what didn't work):
[RESULTS-lz4-lzfse.md](RESULTS-lz4-lzfse.md), [RESULTS-lzbitmap.md](RESULTS-lzbitmap.md),
[RESULTS-lzraven.md](RESULTS-lzraven.md) (and the format, reverse-engineered from libcompression:
[LZRAVEN-FORMAT.md](LZRAVEN-FORMAT.md)), [RESULTS-ecc.md](RESULTS-ecc.md),
[RESULTS-scrypt-x509.md](RESULTS-scrypt-x509.md). All are Swift on Bytes' readers. C appeared only as test and
benchmark references while they were written (`CLZFSE`, the lzfse sources at e634ca5; `CZBitmap`, libzbitmap at
2fcb080), removed on 2026-11-19 after a final comparison; `Tools/test-data fetch c-references` has their source, and
RESULTS-lz4-lzfse.md and RESULTS-lzbitmap.md say how to build them again. Every decoder and every verify, ECDH, and HPKE open allocates nothing after it's made (thresholds
at 0). The timings were taken under the shared lock while other agents built, ±5–10%; instruction counts are exact.

| Codec | Bytes vs Compression (speed) | Instructions | Notes |
|---|---|---|---|
| LZFSE (`LZFSEDecoder`, with LZVN blocks) | 0.90–1.16x | same or fewer | 1.2–1.4x the lzfse reference |
| LZ4 raw and `bv41` frames (`LZ4Decoder`) | 0.72–1.03x | −11 to +20% | x-ray 7.2 against 9.9 GB/s: long literal runs |
| LZVN (`LZVNDecoder`) | — | ±5% of the reference | 1.1–1.35x the reference; streams with an end opcode only |
| LZBITMAP (`LZBitmapDecoder`) | 0.94–1.08x on 16 MB streams, 0.65–1.07x on 64 KB (`lzbdec-final`) | 2.7–3.5 per byte | `vector128` group loop, one `tbl` a group; libzbitmap is ~13x slower |
| LZRAVEN (`LZRAVENDecoder`) | 0.99–1.05x | −7 to −11% | 8-way interleaved rANS, LZMA-like model, ARM64/x86 filters |
| LZBITMAP encode (`LZBitmapEncoder`, later the same day) | 1.10–1.17x | 0.64–0.74x | Compression's bytes and failures exactly (read out of libcompression) |
| LZFSE encode (`LZFSEEncoder`) | 1.24–1.52x (2.2x on 1.6 KB) | 0.82–0.88x | the lzfse reference's streams byte for byte; within 0.012% of Compression's size |
| LZVN encode (`LZVNEncoder`) | — (1.05–1.89x the reference) | 0.70–0.94x the reference | raw LZVN, the reference's streams byte for byte |

| Crypto | Bytes | CryptoKit / reference |
|---|---|---|
| ECDSA verify P-256 / P-384 | 54 / 206 µs | 91 / 227 µs |
| ECDH P-256 / P-384 (constant-time ladder) | 52 / 189 µs | 89 / 244 µs |
| HPKE open (DHKEM P-256, AES-256-GCM, 32 bytes) | 61 µs, 0 mallocs | 105 µs, 150 mallocs |
| scrypt N=2^14 / 2^20, r=8, p=1 | 17 ms / 1.17 s | OpenSSL 25.6 ms / 1.78 s |
| X.509 parse, Apple Root CA - G3 | 0.40 µs, 0 mallocs | Security 1.76 µs |

Checks: Wycheproof's ECDSA (1,530 vectors) and ECDH (2,014) files, RFC 9180's HPKE vectors for three AEADs,
RFC 7914's scrypt vectors and 40 random parameter sets against OpenSSL, 151 system roots and Xcode's chain field by
field against `openssl x509` and Security; round trips of Compression's (and the references') encodings at every
size class, truncation at every byte, and thousands of corruptions against the references (they never crash; where
Compression decodes a corrupt stream, the outputs agree, or the difference is documented).

`AES.Counter(bigEndian64BitCounterIn:)` (beside GCM's `bigEndian32BitCounterIn:`), a third counter layout: CommonCrypto's `kCCModeOptionCTR_BE` counts only the
block's last 8 bytes, wrapping with no carry (checked against CommonCrypto from IVs about to wrap at 32 and 64 bits);
Apple Encrypted Archives use it.

Review fixes, later the same day (no timing change expected; the crypto tests, 76, and NativeAEA's, 31, pass):
- **HPKE (RFC 9180, 5.2):** a failed `open` no longer advances the sequence, so one forged message doesn't make every
  later genuine one fail; `exportSecret` takes any context length (a manual HKDF-Expand, so the labeled info isn't
  limited to one buffer) and throws for more than 255 × 32 bytes; `Sender` and `Recipient` are `~Copyable`, so a
  context (and its sequence) can't be duplicated into nonce reuse.
- **One DER reader and one PEM:** the keys' `DERReader` and `DER` are gone. Keys and signatures read with
  `AlignedBytesReader.readASN1Contents(_:)` and X.509's header parser, `ASN1Tag`s, integer and bit-string checks,
  and `ASN1ObjectIdentifier` constants. `PEM.decode` and `decodeAll` use the strict Base64 that certificates used
  (zero padding bits, padding only at the end), and certificates go through it too.
- **Outputs:** P-256 and P-384 public keys, private keys, and signatures gain `derRepresentation` (and keys
  `pemRepresentation`), byte-identical to CryptoKit's (tested on random keys); public keys and signatures are
  `Equatable`.
- **Names:** `AES.Counter(bigEndian32BitCounterIn:)` (GCM) and `(bigEndian64BitCounterIn:)` (CommonCrypto), where
  `bigEndianCounterIn` and `bigEndianLowWordIn` didn't say which was which.
- **Constant time, checked in the machine code:** ECDH's ladder (`JacobianPoint.multiply`, `doubled`, `affineX`,
  and the inversion's `power`) branches only on loop counters, the first window, the public exponent, and the stack
  guard; the table reads are `csel`s (the comment in `ECKeys.swift` lists them).
- **Two instruction regressions found and fixed:** LZ4 decoding +10–17% from the encoder work's bounds fix (offsets
  recomputed per sequence; now clamped pointers with strict comparisons, back to the earlier counts:
  RESULTS-lz4-lzfse.md), and LZBITMAP decoding +12–15% from a generic SIMD conversion that stopped being inlined once
  the new encoders shared the module (RESULTS-lzbitmap.md).
- **scrypt** clears the scratch it allocates with `memset_s` (a plain store before `deallocate` may be dropped) and
  documents that ROMix's data-dependent reads aren't cache-timing safe, as in every scrypt.

## 2026-11-18, LZMA, LZMA2, and .xz decoding: `LZMA2Decoder` against Compression and liblzma 5.8.4 (baselines `lzma-1`, `lzma-2`; Swift 6.4.4)

A decoder in BytesCompression for `.xz` files (`decompressXZ`), raw LZMA2 chunk streams (`decompressLZMA2`), and raw
LZMA (`decompressLZMA`, and `decompressLZMAFile` for `.lzma`), with `LZMAProperties` and `CRC64` (CRC-64/XZ). Made
for Apple's `.aea` archives, whose payload (Xcode's) is 624 xz streams of 16 MB: one block each, LZMA2 with an 8 MB
dictionary, no check. Apple's `aea decrypt` decodes them at about 165 MB/s per core.

`.xz`: stream header and footer (CRC-32s, flags, backward size), block headers (CRC-32, sizes, the LZMA2 filter
alone: BCJ, delta, and chains throw `invalidValue`), block padding, the index checked against the blocks (count,
both sums, and a CRC-32 of the records, as liblzma's `index_hash`, so nothing is allocated), several blocks, and
concatenated streams with stream padding. Checks: none, CRC-32, and CRC-64 verified; SHA-256 read but not verified;
reserved check types throw. LZMA2: control bytes 0x00, 0x01, 0x02, and 0x80–0xFF with the four reset levels; the
range decoder starts again per chunk; each chunk must fill its unpacked size, consume its packed size exactly, and
end with the code at 0; a match past a chunk is rejected (as liblzma does). LZMA: lc up to 8, lp and pb up to 4,
an end marker, a known size, or both. Each call decodes a whole stream into the caller's buffer, which is the
dictionary. The probability model (28 KB) is allocated at creation, and nothing after:
`Allocations:LZMA_decode_xz_0` and `_6` (JSON, 120 KB, CRC-64) pass zero-malloc thresholds.

References: Apple's Compression (`compression_decode_buffer`, `COMPRESSION_LZMA`, scratch buffer allocated once)
and Homebrew's liblzma 5.8.4 (`CLZMA`, a `.systemLibrary` via pkg-config, tests and benchmarks only;
`lzma_stream_buffer_decode`): one call each, whole file into a whole buffer, one thread. Inputs: Silesia files
through liblzma's preset encoder as `xz -6` and `xz -9e` write them (CRC-64, which all three verify; cached as
`CORPUS/cache/NAME-SIZE.xz-5.8-PRESET`), and five of Xcode's `.aea` segments (local only: registered when
`CORPUS/aea/seg*.xz` exist; seg0 is headers and text, the rest mostly binaries).

### Results (`lzma-2`, p50)

One run under the shared benchmark lock, each row's three decoders seconds apart, with other agents' builds on
the machine: times are ±10%. MB/s is the decompressed size over p50 wall-clock time; "×" is the other decoder's time
over Bytes'. Instructions are exact (in millions, so to about 0.1/B here).

| Input | Bytes MB/s | liblzma MB/s | Compression MB/s | × liblzma | × Compression | Bytes ins/B | liblzma ins/B | Compression ins/B |
|---|---|---|---|---|---|---|---|---|
| -6 dickens (9.7 MB) | 192 | 136 | 167 | **1.42x** | **1.15x** | 60.5 | 61.9 | 50.5 |
| -6 mozilla (48.8 MB) | 153 | 105 | 126 | **1.46x** | **1.21x** | 72.4 | 70.9 | 58.3 |
| -6 samba (20.6 MB) | 254 | 171 | 210 | **1.48x** | **1.21x** | 45.1 | 45.4 | 36.7 |
| -6 x-ray (8.1 MB) | 76 | 56 | 60 | **1.35x** | **1.27x** | 173.0 | 151.4 | 139.2 |
| -6 xml (5.1 MB) | 486 | 297 | 445 | **1.64x** | **1.09x** | 22.8 | 25.3 | 18.5 |
| -9e dickens (9.7 MB) | 200 | 142 | 164 | **1.41x** | **1.22x** | 60.4 | 61.9 | 50.5 |
| -9e mozilla (48.8 MB) | 155 | 112 | 122 | **1.38x** | **1.27x** | 71.3 | 70.0 | 57.4 |
| -9e samba (20.6 MB) | 257 | 170 | 212 | **1.51x** | **1.21x** | 44.6 | 44.9 | 36.3 |
| -9e x-ray (8.1 MB) | 77 | 55 | 60 | **1.39x** | **1.28x** | 173.0 | 151.4 | 139.2 |
| -9e xml (5.1 MB) | 535 | 314 | 445 | **1.70x** | **1.20x** | 22.4 | 24.9 | 18.3 |
| Apple seg0 (16.0 MB) | 104 | 88 | 90 | **1.18x** | **1.15x** | 99.5 | 86.8 | 78.6 |
| Apple seg130 (16.0 MB) | 212 | 177 | 186 | **1.20x** | **1.14x** | 49.3 | 46.0 | 40.2 |
| Apple seg200 (16.0 MB) | 430 | 336 | 365 | **1.28x** | **1.18x** | 25.5 | 23.6 | 21.0 |
| Apple seg255 (16.0 MB) | 160 | 124 | 129 | **1.29x** | **1.24x** | 70.8 | 65.1 | 58.9 |
| Apple seg60 (16.0 MB) | 430 | 323 | 357 | **1.33x** | **1.21x** | 26.0 | 23.5 | 21.0 |

Faster than both on every input: 1.09–1.28x Compression and 1.18–1.70x liblzma. On the Apple segments, 1.14–1.24x
Compression in this run; the interleaved harness below, which alternates the decoders in one process, measures
1.21–1.24x on all five (seg0 112 against 90 MB/s, seg60 435 against 357, seg130 226 against 186, seg200 431 against
357, seg255 160 against 131). At Compression's 165 MB/s average per core for Xcode's 624 segments, that's about
200 MB/s: 63 CPU-seconds becomes about 52.

Bytes runs more instructions per byte than Compression (99.5 against 78.6 on seg0) and still finishes first: the
work is a chain of dependent steps per bit, and the instructions added take steps off that chain (below).

`lzma-1` → `lzma-2` is the CRC-64: slicing-by-8 tables (2.2 GB/s, already twice liblzma's) took 18% of xml's
decode time, behind Compression on xml `-6` (0.92x) and samba `-9e` (0.99x). Folded with `pmull` through
CBytesCRC's `bytes_crc_fold` (the CRC-32's helper), four 16-byte lanes 64 bytes per step, it runs 24–41 GB/s:
Silesia rows −2 to −13% instructions, the Apple segments (no check) unchanged.

### How it got there (scratch harness: the three decoders interleaved in one process; cycles and instructions per output byte from `proc_pid_rusage`, so clock changes don't move them)

| Step | cycles/B seg0 / seg60 / seg255 | ins/B seg0 / seg60 / seg255 |
|---|---|---|
| Compression (reference) | 44.9 / 11.3 / 30.9 | 78.6 / 21.0 / 58.9 |
| liblzma 5.8.4 (reference) | 46.0 / 11.9 / 32.4 | 86.8 / 23.5 / 65.1 |
| 1. First version (`LzmaDec.c`'s structure, careful/fast loops, lc3/lp0/pb2 copy) | 60.8 / 13.3 / 36.7 | 93.5 / 23.8 / 63.7 |
| 2. `@inline(always)` on the range decoder's methods (`length`, `distance` were calls) | 60.9 / 12.9 / 35.1 | 87.3 / 22.0 / 58.3 |
| 3. Tree bits computed arithmetically, literal loops of 8 | 48.9 / 12.2 / 33.1 | 104.9 / 26.2 / 69.6 |
| 4. Plain literal: both children loaded while the parent decodes | 41.9 / 11.2 / 31.9 | 115.6 / 27.4 / 71.4 |
| 5. Matched literal: both candidates loaded ahead | 40.4 / 10.7 / 28.8 | 119.5 / 28.9 / 80.7 |
| 6. Normalization threshold in a register (`cmp` instead of `lsr` + `cmp`) | 38.3 / 10.4 / 28.4 | 111.9 / 27.3 / 76.4 |
| 7. Normalization deferred into the next bit (shift chosen before the multiply) | 37.6 / 10.3 / 28.0 | 107.7 / 26.8 / 75.7 |
| 8. Children loaded ahead in every tree (lengths, slots, reverse trees) | 36.7 / 9.4 / 25.8 | 108.8 / 27.5 / 76.4 |
| 9. Literal and matched-literal trees written out | 36.1 / 9.3 / 25.3 | 99.7 / 26.0 / 71.1 |

Not kept:

| Variant | cycles/B seg0 / seg60 / seg255 |
|---|---|
| Tree bits with branches, as `LzmaDec.c`'s C (after step 2) | 60.7 / 13.1 / 34.3 (ins/B 73.3 / 19.0 / 51.9) |
| Branch for each tree bit's normalization (after step 3) | 51.4 / 12.7 / 34.4 |
| Deferred normalization with masks instead of selects (after step 7) | 41.7 / 10.8 / 28.4 |
| Normalization with selects in the direct bits (after step 8) | 36.8 / 9.6 / 26.2 |
| Normalization with selects after decisions (after step 9) | 36.2 / 9.35 / 25.4 (neutral) |
| Deferred normalization from constant selects only, no branch (after step 9) | 39.8 / 10.1 / 27.5 |

The first version had `LzmaDec.c`'s structure and was 0.73–0.88x Compression. `Tools/counters` showed why: 52% of
its cycles discarded (mispredictions) and 32% lost in the front end, against Compression's 34% and 8%, with 67%
more branches per byte (13.5 against 8.1). LLVM had made the tree bits' `one ? 1 : 0` a branch, so every literal
bit was a coin-flip branch. After step 7, seg0 was 27% discarded, 40% back-end latency, and 3% front end (seg60
after step 8: 34% discarded, as Compression's 34%: the literal-or-match and repeat decisions). What bounds it now
is the chain from one tree bit to the next: pick the probability, multiply, compare, select. The steps shortened it
from about 11 cycles (index, load, multiply, compare) to about 6: the load is off the chain (both children are
loaded while the parent decodes, one 32-bit load), the normalization compare is one `cmp` against a register, and
the normalization's shift is chosen alongside it instead of after it. Normalization stays a branch: it predicts
well, and every branchless form measured slower.

## 2026-11-18, ASCII without tricks (baseline `d2-ascii`)

`ASCII.swift`: tags and signatures as text (`Byte4(ascii: "IHDR")`, `Byte(ascii: "-")`), magic numbers in a byte order
(`expect(_:_:)`), numbers written as digits (`read(_:asciiDigits:)`, `write(_:asciiDigits:)`), character classes on
`UInt8` and `ByteLanes`. Each new API against what a careful user writes by hand (`ASCII.swift` benchmarks):

| Workload | API | By hand | Change |
|---|---|---|---|
| 20,000 PNG-style chunk types | `Byte4(ascii:)`: 524 K instructions, 36 µs | hex literals: 524 K, 36 µs | identical (merged) |
| 20,000 log lines, 8 fixed-width numbers each | `read(_:asciiDigits:)`: 5,063 K, 151 µs | a digit at a time: 5,722 K, 177 µs | −11.5% / −15% |
| Counting digits in 620 KB | `ByteLanes.asciiDigits`: 854 K, 29 µs | `isASCIIDigit` per byte (auto-vectorized): 1,319 K, 78 µs | 2.7x faster |

Up to 8 digits are one 8-byte load, validated in two word operations and combined in three multiplies (pairs,
fours, eight); 9–16 digits two loads. Two bugs caught by the tests before anything shipped: validating the two
words ORed together (two digit values ORed can exceed 9), and the two-word path taken for fewer than 9 digits, which
loaded past the end of the data (only a test reading digits that end exactly at the data's end found it). Codegen:
`pointwiseMin` was a call per vector (replaced by a vector comparison, one `cmhi`), and the slow path, a generic
method on the cursor, took type metadata at every call site (now a non-generic static function over the digits'
span). BinaryParsingComparison's PNG, QOI, and LZ4 ports use `init(ascii:)` and `expect(_:_:)` at no change in
instructions. Review and remaining proposals: `../Proposals/NonNumericValues.md`.

## 2026-11-18, crypto in Swift, TLS 1.3, parallel sealing, parsing API (baselines `d2-start` → `d2-final`; Swift 6.4.4)

**BytesCrypto without CryptoKit or CommonCrypto.** AES-128/256 (`aese`/`aesmc` through `CBytesCrypto`'s `static
inline` wrappers; a constant-time portable path that computes the S-box in GF(2⁸)), counter mode with WinZip's
little-endian and GCM's big-endian counters, AES-GCM (GHASH by `pmull` Karatsuba, eight blocks aggregated per
reduction, reduction by two `pmull`s; stitched seal; tag checked before decrypting), SHA-1 and SHA-256 on the SHA
instructions, SHA-384/512, and HMAC, PBKDF2, HKDF over a `HashFunction` protocol. Tests: Wycheproof (C2SP) for both
AEADs, HMAC, and HKDF; CryptoKit differentially at every length. `d2-final`, p50, one run:

| Benchmark | Bytes | Apple | Relative |
|---|---|---|---|
| AES-128-GCM seal 1 MB × 1 | 133 µs | 111 (CryptoKit) | 0.83x |
| AES-128-GCM seal 16 KB × 64 | 124 µs | 154 | 1.24x |
| AES-128-GCM seal 1 KB × 1,024 | 212 µs | 919 | 4.33x |
| AES-128-GCM seal 64 B × 16,384 | 3,686 µs | 13,000 | 3.53x |
| AES-128-CTR 1 MB | 62 µs | 56 (CommonCrypto) | 0.90x |
| PBKDF2-HMAC-SHA1 × 1,000 | 118 µs | 343 (CommonCrypto) | 2.91x |
| SHA-1 1 MB | 362 µs | 377 (CryptoKit) | 1.04x |
| HMAC-SHA1 1 MB | 362 µs | 379 (CryptoKit) | 1.05x |
| SHA-256 1 MB | 400 µs | 337 (CryptoKit) | 0.84x |
| ChaCha20-Poly1305 seal 1 MB | 420 µs | 1,240 (CryptoKit) | 2.95x |

Instructions: AES-GCM 1 MB 2,902 K against CryptoKit's 2,980 K; SHA-256 2,065 K against 1,955 K; AES-CTR 1,779 K
against 1,669 K. Along the way: AES-CTR 453 → 80 → 62 µs (unrolled eight-block batches), SHA-256 5.5 M → 2.07 M
instructions (round constants as vector literals), GHASH 191 → 168 µs per MB before stitching, 133 after.

**TLS 1.3 (RFC 8446).** `TLSKeySchedule`, `TLSSecret` (Expand-Label, Derive-Secret, KeyUpdate's next secret,
Finished keys), `TLSTrafficKeys`, `TLSTranscript`, `TLSAlert`; records with inner type and padding, record-size and
record-count limits, automatic KeyUpdate before the limit (opener follows, answers `update_requested`), alerts,
`change_cipher_spec` only during a handshake. Tested against RFC 8448's traces. ChaCha20-Poly1305 enforces its
2^38 − 64-byte limit and rejects malformed tags by throwing.

**Parallel sealing** (`TLSRecordSealer.sealingLanes`): full records sealed on `concurrentPerform` lanes, each into its
place in the output. Its own run (p50, 4 MB per call): AES-128-GCM 5.7 / 20.3 / 32.7 GB/s on 1 / 4 / 8 lanes,
ChaCha20-Poly1305 2.0 / 7.6 / 13.9; `d2-final` measured AES-128-GCM 6.4 / 21.4 / 35.2. Instructions equal for any
lane count. Loopback numbers: `../SocketStream/RESULTS.md`.

**Tried and reverted:** ChaCha20's rotate by 8 as a `tbl` (double round 264 → 323 instructions: the table's
register forced spills). **Resolved:** Brotli's `BitBuffer.rewind` now measures equal to making a new buffer (54 K
instructions for the 1.6 KB stream, every quality and size equal; a scratch copy built both ways).

**Parsing API** (items 9–14 from the swift-binary-parsing ports): `@BinaryRecord` in the cursor's byte order,
`Byte`/`Padding`/`Reserved` fields, run-time integer widths, `read(utf8TerminatedBy:)` (a 16-byte scan,
`RawSpan.firstByteOffset(where:)`), `forEachRecord(… paddedTo:)`, and counts that throw (one unsigned compare: two
compares had cost LZ4 2%). `ByteMatches.nibbleMask` fixed (odd lanes reported bit 3). Effects in
`../BinaryParsingComparison/RESULTS.md`.

Everything else, `d2-start` → `d2-final` in instructions: within ±0.5%, except costs the standards require and
reference rows. ChaCha20-Poly1305 seal 64 B × 16,384 74 → 76 M (+2.7%: the message-length precondition and checks,
per call); TLS open on 1.6 KB streams +1 K (41 → 42 K, 57 → 58 K: the opener's RFC 8446 checks); `Byte7`
`read(_:_:into:)` +1.0%; the `Literals … (before)` reference rows +1.4 to +3.0% and libdeflate's 1.6 KB inflate −5.6%,
code that didn't change (layout).

## 2026-11-18, Zstandard decoding: `ZstdDecoder` against libzstd 1.5.7 (baseline `zstd-1`; Swift 6.4.4)

A Zstandard (RFC 8878) decoder in BytesCompression (`ZstdDecoder`, `ZstdFrameHeader`, `XXHash64`), for
NativeZip's method 93. Every frame form, raw/RLE/compressed blocks, raw/RLE/Huffman (1 and 4 streams,
single- and double-symbol tables)/treeless literals, predefined/RLE/FSE/repeat sequence tables, repeat offsets,
skippable and concatenated frames, content checksums (verified). Dictionaries are rejected. `decompressAll`
decodes into the caller's buffer (no window); `decompress` streams through a window of its own that wraps
(libzstd's "external dictionary" segment), up to `maximumWindowSize` (default 128 MB), resumable at any input or
output boundary.

Reference: Homebrew's libzstd 1.5.7 (`CZstd`, a `.systemLibrary` via pkg-config, linked by the tests and
benchmarks only), one thread, a reused `ZSTD_DCtx` (`ZSTD_decompressDCtx`) or `ZSTD_DStream`. Inputs: Silesia
files through the `zstd` CLI 1.5.7 (`-1`, `-3`, `-19`, `--long=27 -19`; checksums on, as the CLI writes them,
and both decoders verify them), and the first 1–64 KB of dickens, xml, mozilla, and Web Inspector's Main.js at
`-3` and `-19`. Cached as `~/Library/Caches/Experiments/corpus/cache/{,small/}NAME-SIZE.zstd-1.5.7-LEVEL`.

One full run (`zstd-1`, p50) under the shared benchmark lock; another agent's builds were running, so times are
±10% (each row's two decoders ran minutes apart). Instructions are exact, except that the tool prints
instructions in thousands: the 1 KB rows' values are at that resolution (19.53/B is 20 K). MB/s is the input's
decompressed size over p50 wall-clock time; "×" is libzstd's time over ours.

### Silesia, one call and streamed (64 KB input pieces into a 64 KB output buffer, both decoders)

| Input | Bytes MB/s | libzstd MB/s | × | Bytes ins/B | libzstd ins/B | Bytes streamed MB/s | libzstd streamed MB/s | × | Bytes ins/B | libzstd ins/B |
|---|---|---|---|---|---|---|---|---|---|---|
| L1 dickens (9.7 MB) | 1781 | 1504 | **1.18x** | 9.91 | 11.09 | 1760 | 1391 | **1.27x** | 10.01 | 11.38 |
| L1 mozilla (48.8 MB) | 1707 | 1384 | **1.23x** | 8.47 | 9.39 | 1652 | 1249 | **1.32x** | 8.69 | 9.64 |
| L1 samba (20.6 MB) | 2460 | 1964 | **1.25x** | 6.57 | 7.13 | 2396 | 1964 | **1.22x** | 6.76 | 7.36 |
| L1 x-ray (8.1 MB) | 1497 | 1328 | **1.13x** | 7.79 | 10.03 | 1399 | 1258 | **1.11x** | 8.14 | 10.38 |
| L1 xml (5.1 MB) | 3197 | 2505 | **1.28x** | 5.05 | 5.61 | 3086 | 2345 | **1.32x** | 5.24 | 5.80 |
| L19 dickens (9.7 MB) | 1959 | 1352 | **1.45x** | 10.60 | 11.68 | 1973 | 1268 | **1.56x** | 10.79 | 11.97 |
| L19 mozilla (48.8 MB) | 1313 | 1113 | **1.18x** | 10.48 | 11.48 | 1423 | 1113 | **1.28x** | 10.70 | 11.71 |
| L19 samba (20.6 MB) | 2207 | 1964 | **1.12x** | 6.39 | 6.99 | 2161 | 1662 | **1.30x** | 6.62 | 7.22 |
| L19 x-ray (8.1 MB) | 889 | 706 | **1.26x** | 19.47 | 21.48 | 892 | 706 | **1.26x** | 19.71 | 21.83 |
| L19 xml (5.1 MB) | 3916 | 3101 | **1.26x** | 4.12 | 4.49 | 3494 | 3015 | **1.16x** | 4.30 | 4.68 |
| L3 dickens (9.7 MB) | 1536 | 1092 | **1.41x** | 13.44 | 14.91 | 1627 | 1033 | **1.57x** | 13.64 | 15.11 |
| L3 mozilla (48.8 MB) | 1652 | 1313 | **1.26x** | 9.31 | 10.25 | 1652 | 1220 | **1.35x** | 9.53 | 10.48 |
| L3 samba (20.6 MB) | 2488 | 1801 | **1.38x** | 7.13 | 7.87 | 2422 | 1801 | **1.35x** | 7.31 | 8.05 |
| L3 x-ray (8.1 MB) | 1196 | 917 | **1.30x** | 12.98 | 15.46 | 1196 | 921 | **1.30x** | 13.33 | 15.93 |
| L3 xml (5.1 MB) | 3165 | 2414 | **1.31x** | 5.43 | 5.99 | 3005 | 2291 | **1.31x** | 5.61 | 6.17 |
| long=27 L19 mozilla (48.8 MB) | 1220 | 1004 | **1.21x** | 10.41 | 11.99 | 1348 | 1090 | **1.24x** | 10.62 | 12.22 |

Faster on every Silesia input and level: one call 1.12–1.45x, streamed 1.11–1.57x, with 7–22% fewer
instructions per byte (x-ray L1 22%: libzstd picks double-symbol Huffman tables for its literals; see below).
The narrowest are x-ray L1 (Huffman-bound: 85% of the time in the four-stream loop) and samba L19.

### Small inputs, one call

| Input | Bytes MB/s | libzstd MB/s | × | Bytes ins/B | libzstd ins/B |
|---|---|---|---|---|---|
| L19 dickens 1 KB | 384 | 311 | **1.23x** | 29.30 | 30.27 |
| L19 dickens 4 KB | 812 | 692 | **1.17x** | 20.02 | 21.48 |
| L19 dickens 16 KB | 1024 | 655 | **1.56x** | 18.92 | 20.63 |
| L19 dickens 64 KB | 1311 | 923 | **1.42x** | 16.28 | 17.96 |
| L3 dickens 1 KB | 447 | 409 | **1.09x** | 23.44 | 24.41 |
| L3 dickens 4 KB | 826 | 697 | **1.18x** | 18.80 | 20.26 |
| L3 dickens 16 KB | 1092 | 780 | **1.40x** | 16.91 | 18.62 |
| L3 dickens 64 KB | 1394 | 1192 | **1.17x** | 14.02 | 15.20 |
| L19 Main.js 1 KB | 464 | 455 | **1.02x** | 20.51 | 20.51 |
| L19 Main.js 4 KB | 833 | 812 | **1.03x** | 16.60 | 17.58 |
| L19 Main.js 16 KB | 1365 | 1170 | **1.17x** | 11.60 | 12.70 |
| L19 Main.js 64 KB | 1680 | 1237 | **1.36x** | 11.12 | 12.22 |
| L3 Main.js 1 KB | 491 | 455 | **1.08x** | 19.53 | 19.53 |
| L3 Main.js 4 KB | 910 | 806 | **1.13x** | 14.89 | 15.87 |
| L3 Main.js 16 KB | 1489 | 1260 | **1.18x** | 10.99 | 12.15 |
| L3 Main.js 64 KB | 1928 | 1524 | **1.26x** | 10.10 | 11.11 |
| L19 mozilla 1 KB | 431 | 464 | **0.93x** | 14.65 | 15.62 |
| L19 mozilla 4 KB | 799 | 664 | **1.20x** | 17.09 | 17.82 |
| L19 mozilla 16 KB | 1260 | 1092 | **1.15x** | 13.37 | 14.47 |
| L19 mozilla 64 KB | 1986 | 1725 | **1.15x** | 9.32 | 10.13 |
| L3 mozilla 1 KB | 512 | 424 | **1.21x** | 13.67 | 13.67 |
| L3 mozilla 4 KB | 902 | 669 | **1.35x** | 17.09 | 18.07 |
| L3 mozilla 16 KB | 1365 | 1092 | **1.25x** | 13.43 | 14.53 |
| L3 mozilla 64 KB | 2341 | 1725 | **1.36x** | 7.83 | 8.53 |
| L19 xml 1 KB | 447 | 431 | **1.04x** | 19.53 | 19.53 |
| L19 xml 4 KB | 1311 | 1229 | **1.07x** | 9.28 | 10.01 |
| L19 xml 16 KB | 3094 | 2674 | **1.16x** | 5.00 | 5.37 |
| L19 xml 64 KB | 5041 | 4096 | **1.23x** | 3.45 | 3.83 |
| L3 xml 1 KB | 501 | 473 | **1.06x** | 19.53 | 19.53 |
| L3 xml 4 KB | 1199 | 1057 | **1.13x** | 11.23 | 11.72 |
| L3 xml 16 KB | 2829 | 2246 | **1.26x** | 5.92 | 6.41 |
| L3 xml 64 KB | 4369 | 3449 | **1.27x** | 4.33 | 4.81 |

31 of 32 faster by time (1.02–1.56x), and none takes more instructions. The exception is mozilla's first 1 KB at
L19: 0.93x in time (2.4 against 2.2 µs) with 6% fewer instructions; the scratch harness, interleaving the two
decoders, had it at 1.16x. At 1 KB a frame is one block and per-frame setup dominates (table builds, the
checksum's init and digest), so these rows are the most sensitive to the machine's state.

### Allocations

`Allocations:Zstd_decode_L1`, `_L19`, and their `_streaming` forms (JSON, 120 KB): zero, after a first frame,
one call or streamed in 1,000-byte pieces (`Thresholds/CompressionBenchmarks.Allocations:Zstd_*`, checked with
`benchmark thresholds check --filter 'Allocations:Zstd.*'`). The decoder allocates its tables and literal buffer
(160 KB) at creation; streaming adds the window (window size + 128 KB + 64) and an input stash (128 KB) on its
first frame, growing only for a larger window.

### How it got there (instructions per byte from a scratch harness that interleaves the two decoders)

| Step | Effect |
|---|---|
| First complete decoder (libzstd's loops: X1 four-stream fast loop with sentinel bits, sequences executed one at a time with 16/32-byte wild copies, careful path out of line) | Already 5–28% faster than libzstd on every Silesia input; 1–4 KB inputs 1–24% slower, with ~25 K extra instructions per frame |
| Table-building scratch in raw workspace memory instead of `InlineArray`s | 1–4 KB inputs: 18–35% fewer instructions, now 10–24% faster than libzstd. An `InlineArray<256, Int16>` passed `borrowing` was copied (512 bytes, `memmove`) at every subscript in the FSE spreading loop: 16,000 copies per 4 KB frame, 22% of its time |
| Near-start bit reload as a static function taking values, not a `mutating` method | −1 to −1.5%: the reader had been spilled for the whole sequence loop (its address escaped to the out-of-line call) |
| FSE states as absolute entry indices in the workspace (one table pointer for all three) and pointer positions for output and literals | −3 to −5% instructions, 10–20% faster: spills in the loop 21 → 10 stack accesses per sequence |
| Double-symbol (X2) Huffman tables, chosen by a measured rule | dickens L1 −8% instructions, 1.08x → 1.23x libzstd; nothing else moves by more than 0.1% |

Kept out, with the measurement:

| Change | Measured | Outcome |
|---|---|---|
| libzstd's `HUF_selectDecoder` cost model for X1/X2 | picks X2 for x-ray's literals (compressing to 12–13/16): x-ray L1 +6% instructions, 1.12x → 1.07x libzstd; mozilla, xml +0.3–4% | replaced by "X2 when literals compress to under 10/16 and there are 8 KB or more" |
| Prefetching each match's source when its offset is decoded (libzstd does on AArch64; `Builtin.int_prefetch` gives `prfm pldl1keep`) | +0.7% instructions; interleaved A/B, 3 rounds: mozilla L19 1,315 against 1,411 MB/s, long=27 1,391 against 1,423, x-ray and dickens unchanged | removed |
| libzstd's long-offset decoder (8 sequences decoded ahead, matches prefetched) | not built: the `--long=27` case is already 1.2–1.3x libzstd | — |

## 2026-11-17, the proposals pass: named fields, byte-ordered cursors, macros, BytesAsync, stitched ChaCha20-Poly1305 (baselines `trk-t0` … `trk-t5`, `trk-final`, each also `-portable` and `-portable-no-c` where run; Swift 6.4.4)

Every proposal from the 2026-11-16 review, implemented one step at a time, each step benchmarked across every
package that uses Bytes (this one, MQTT, BinaryParsingComparison, Base64, NativeZip, SocketStream) and, at
milestones, in all three builds. Instruction counts are the measure; times only where the change is large or was
A/B'd. Steps, in order:

| Step | What | Baselines |
|---|---|---|
| t1 | Named bit fields: `BitFlag`, `BitField<Value>`, `BitPattern`; `read(UInt8.self)`, `read(Int.self, as: Bits<n>.self)` | `trk-t1` |
| t2 | `read(_:asSigned:_:)` (replaces `readSigned`), any-integer writes and byte counts; `BigEndianBytes`/`LittleEndianBytes` cursor modes; MQTT parse-once | `trk-t2` (+ builds) |
| t3 | Adler-32 and `RunningChecksum` in the core; `nibbleMask`; declared transform units, one end-of-stream rule, a drive loop; `BytesAsync`; `LentBytes` | `trk-t3` (+ builds) |
| t4 | `BinaryParsable`/`BinaryWritable`/`FixedSizeBinary`; `BytesMacros` (`@BitFields`, `@BinaryRecord`); `BytesFoundation` | `trk-t4` |
| t5 | Stitched ChaCha20-Poly1305 | `trk-t5` |

### Results, t0 → final (instructions unless noted)

| Workload | t0 | final | Change |
|---|---|---|---|
| ChaCha20-Poly1305 seal 1 MB, time (interleaved A/B, 3 rounds) | 691–764 µs | 419–421 µs | **−40%** (1.52 → 2.50 GB/s) |
| ChaCha20-Poly1305 seal 16 KB × 64, time | 717 µs | 433 µs | **−40%** |
| ChaCha20-Poly1305 seal 16 KB × 64 | 8,905 K | 8,774 K | −1.5% |
| ChaCha20-Poly1305 seal 64 B × 16,384 | 77 M | 74 M | −3.9% |
| SocketStream protect, TLS records (time) | 1,162 µs | 715 µs | **−38%** |
| SocketStream unprotect, TLS records (time) | 1,230 µs | 758 µs | **−38%** |
| SocketStream protect/unprotect with brotli or deflate (time) | | | −11 to −14% |
| NativeZip inflate + CRC, 32 MB text / 2,000 files | 247 / 238 M | 240 / 232 M | −2.8 / −2.5% |
| MQTT PUBLISH parse, properties visited while parsing (new) vs frames + `forEach` | 8,831 K | 7,365 K | **−16.6%** |
| Zip directory with `@BinaryRecord` (new) vs field by field / ParserSpan | 285 / 461 K | 199 K | −30 / −57% |
| Everything else in all packages and all three builds | | | within ±0.5% |

Sync parallel DEFLATE allocates once more per call (11 → 12): the scheduler's `ChunkBatch` holds its worker as a
closure. Times of the other rows moved within this machine's drift (±5–10% between runs; `trk-t0` also ran while
tests built).

### Kept, measured neutral

- Named fields: every accessor compiles to the hand-written shift and mask (a probe package; LLVM merged each pair).
  A `BitPattern` literal folds to its two masks only with `@inline(__always)` on both initializers. Adopted in MQTT,
  LZ4, QOI, NativeZip (DOS date/time, attributes, the Huffman entry: decode loop 246 → 236 instructions, inflate
  −2.5 to −2.8%), and DEFLATE/zlib/gzip headers.
- Byte-ordered cursors: `read(UInt32.self)` on a `BigEndianBytesReader` compiles to `read(Byte4.self, .bigEndian)`
  exactly; writes too, once the order test is a `switch` (the standard library's `ByteOrder.==` is an out-of-line
  call: 71 against 53 instructions; `~/Downloads/swift-bugs/26`). Adopted: MQTT, SocketStream, NativeZip, BPC's zip.
- Macros: `@BinaryRecord` parses BPC's zip directory in 199 K instructions, the same as the hand-written
  fixed-record parser, once the generated `init(parsing:)` is forced inline (297 K before: a call, the record
  returned through memory). NativeZip's directory with macro records: +0.4% (unchanged code in the same file
  moved as much). Brotli output byte-identical through every change.
- `BytesAsync`: the async entry points moved without change; `withLentBytes`/`withLentFreeCapacity` replace the
  codecs' private pointer wrappers; `offloaded(to:)` runs any stage on a queue.

### Reverted or not done, with the measurement

| Change | Measured | Outcome |
|---|---|---|
| Enum field setter with `assert` + mask | MQTT PUBLISH encode +0.8% | `precondition`, unmasked store: back to t0 |
| Properties validation through an empty `visit` closure, forced inline | MQTT parse −1%, SocketStream check +10.4% (PR toolchain) | separate bodies: both at t1 |
| Brotli tag filter on `nibbleMask` (4 bits per slot) | q5 dickens +2.7% | reverted; the one-bit gather stays |
| `HuffmanCodeBuilder` in the Bytes core | Brotli 1.6 KB streams +1.3–1.7%, whatever the inlining attribute | moved back to BytesCompression |
| Public unchecked loads | the codecs use the standard library's `unsafeLoadUnaligned` | dropped |
| Generic `withBitBuffer` over the error type | no callers | dropped |
| NEON Poly1305 | would compete with eight-block ChaCha20 for the vector pipes in the stitched loop | not pursued |
| DEFLATE compressor staging on `ByteBuffer` | needs `BitWriter` slack and zero-copy buffer swaps | kept as is |

### ChaCha20-Poly1305, stitched

Poly1305's multiply chain (integer units) between ChaCha20's eight-block double rounds (vector units, all 32
registers): three Poly1305 blocks after each double round, two at the end, 32 per 512-byte batch. Sealing
authenticates the batch before the one being encrypted; opening authenticates the batch it decrypts and, on a
tag mismatch, XORs again to restore the ciphertext. Below 512 bytes, two passes, as before. The loop is the old
264-instruction double round plus 127 for the Poly1305 blocks (`Tools/loops`), with the same spills. Instructions
for 1 MB: 8.77 → 8.64 M; time −40%.

## 2026-11-16, byte-aligned cursors: `AlignedBytesReader` and `AlignedBytesWriter` (baselines `exp10-*`, `p4-generic`, `p4-aligned`)

**The cost.** `BytesReader` and `BytesWriter` can read and write at any bit position, and they carry that state
everywhere:
- a bit offset (and, in the writer, the partly written byte), tested on every byte-level operation;
- a partial-byte term in `remainingByteCount`.

The optimizer can't prove the bit offset stays 0 through a loop, because the unaligned path, never taken by
byte-only formats, can change it.

**The ceiling.** To measure the most a byte-only cursor could save, scratch copies of the tree were built
(`exp10-base`, and `exp10-byte` with the bit offset and partial byte made the constant 0):

| Client | Change (instructions) |
|---|---|
| MQTT encode | −6.1% (writer alone: −6.1%) |
| MQTT parse | −0.9% to −2.9% (reader) |
| Base64 encode, short inputs | −1.5% to −7.7% |
| QOI, runs written a pixel at a time (BinaryParsingComparison) | −22% (reader) |
| QOI, runs filled at once | +54% (antelope.qoi) and +9% (tricolor.qoi), also from the reader |

**The design.** One implementation, two modes:
- `GenericBytesReader<Mode>` and `GenericBytesWriter<Mode>`, with `Mode` either `BitAddressable` or
  `ByteAligned` (`Sources/Bytes/CursorMode.swift`).
- `BytesReader` and `BytesWriter` are the bit-addressable forms; `AlignedBytesReader` and
  `AlignedBytesWriter` the byte-aligned ones.
- The bit offset and partial byte are accessors over stored fields: `Mode.addressesBits ? stored : 0`. For a
  byte-aligned cursor, every test of them folds after specialization.
- The byte-level API is written once, in unconstrained extensions. Bit reads and writes, `seek(toBitPosition:)`,
  `skip(bitCount:)`, and `Bits` iteration are in extensions constrained to `BitAddressable`.
- `Byte` (`Bits<8>`) reads, writes, `expect`, and raw-value forms are in both. An aligned reader converts to and
  from a bit-addressable one at a byte boundary.
- Out-of-line helpers (`_copyLong`, `_copyRepeating`, `_writeUnalignedBytes`, `_unalignedBytes`,
  `_readLEB128`) moved to the `BitAddressable`-constrained extensions. There they're not generic, so
  specialized code of either mode calls them without passing type metadata (checked: `Tools/calls` finds no
  metadata accessors).
- **Builders are named apart:** `[UInt8](alignedByteCapacity:)`, `append(alignedByteCapacity:)`, and
  `withAlignedBytesWriter`. Overloads on the closure's writer type made every closure that works with either
  writer ambiguous; generic over the mode, they couldn't infer it.
- `String(utf8Capacity:)` now takes an `AlignedBytesWriter`, since UTF-8 is whole bytes.

**The refactor alone changes nothing** (`p4-generic` against `p3-after` and `exp10-base`, clients unchanged).
Every row of Bytes' two benchmark targets, MQTT, BinaryParsingComparison, and Base64 is within the reporting
resolution.

**Adopted:**
- MQTT, entirely;
- SocketStream's packet encoder and checker;
- Base64 (its API now takes the aligned cursors);
- BinaryParsingComparison's Bytes parsers;
- NativeZip's archive parsing and its inflater's output;
- BytesCompression's decoder outputs and gzip/zlib header and trailer readers;
- BytesCrypto's TLS records and ChaCha20 key and nonce readers.

The bit readers (DEFLATE and Brotli headers, `BitBuffer` users) stay bit-addressable.

Results (`p4-generic` → `p4-aligned`, instructions):

| Rows | Change |
|---|---|
| MQTT encode | −6.1% (5,464 K → 5,132 K) |
| MQTT parse | −0.9% to −2.9% |
| Base64 encode, 40–95 B | −4.5% to −7.7% |
| Base64 encode, 1 KB | −1.5% |
| Base64 encodedString | −0.9% to −1.4% |
| Base64 decode, 47 B | −3.7% |
| Base64 decodedBytes | −0.6% to −1.5% |
| DEFLATE decode (one-shot and streaming, every corpus file) | −1.7% to −4% |
| Brotli decode, 1.6 KB streams | −1.5% to −2.9% |
| Brotli decode, large streams | 0 to −0.4% |
| TLS + inflate receive pipelines | −1.5% to −2% |
| TLS + Brotli receive, 1.6 KB | −3.4% |
| SocketStream in-memory encode and check (vs `ss-new-2`, which also predates the section above) | −1.2% and −1.3% |
| SocketStream protect and unprotect | unchanged |
| NativeZip inflate and parse | unchanged (its "extract small files" row moves ±13% between runs: file-system calls) |
| QOI pixel-at-a-time (BinaryParsingComparison) | −22% |

Base64's "portable groups" decode rows, which don't use either cursor in their hot path, moved +1.6% and +2.2%.

**QOI's run-filling decoder keeps `BytesReader`.** With the aligned reader, LLVM nested the run fills' loops
(the vectorized `write(repeating:)`) inside the per-pixel loop, where before they sat beside it: an 88-instruction
innermost loop became a 287-instruction outer one, with spills. That cost 54% more instructions on
antelope.qoi (22.2 G → 34.3 G for 200 decodes, a scratch driver). Two attempts didn't change it:
- a `_slowPath` hint on runs: 33.5 G;
- the fill moved out of line: 35.4 G.

So that variant uses `BytesReader` and the aligned writer, and the pixel-at-a-time variant the aligned reader.
The decoder is generic over the reader's mode.

With that (BinaryParsingComparison `p4-aligned2`):
- the run-filling decoder is back to 111 M and 1,318 K;
- the pixel-at-a-time one stays at −22%;
- the zip-directory, LZ4, and integer workloads didn't change with the aligned reader: their loops were already
  as tight as the `exp10` ceiling allowed.

## 2026-11-16, matching, bit writing, and searching in core (baselines `p3-before`, `p3-after`, and probes)

`p3-before` was built from a copy of the tree before these changes, and `p3-after` after them, in Bytes'
CompressionBenchmarks (every Bytes row) and BytesBenchmarks (everything but allocations), Base64 (Bytes rows)
and NativeZipArchive (Bytes rows). Where a row moved by one reported unit, exact percentiles were exported from
both builds (`--format histogramPercentiles`). Timings weren't compared.

**What was added and moved:**
- **`RawSpan.commonPrefixLength(at:and:from:maxLength:)`**, checked once per call, and
  **`unsafeCommonPrefixLength`**. The compressors' match extension is now the unchecked form (it was a private
  copy).
- **`BitWriter`**, from BytesCompression's private `DeflateBitWriter`. It writes least significant bit first,
  flushes 8 bytes at a time, and has a checked `flush()` and an `@unsafe` `unsafeFlush()`.
- **`BitBuffer.position` and `rewind(to:)`.**
- **`bits(from:count:)`**, a shift then a mask, used by the DEFLATE and NativeZip subtable lookups.
- **`seek(toByteOffset:)` and `seek(toBitPosition:)`** are now always inlined. Base64's encoder seeks instead
  of making a new reader.
- **`RawSpan.hasSuffix(_:)`.** Base64's padding test uses it, and a checked load, where it had an unchecked
  one.
- **`ByteMatches.bitmask` and `firstIndex`.** Brotli's private lane mask is gone.
- **`RawSpan.firstByteOffset(of:from:)`.** It replaced the parallel inflater's hand-written search for
  `00 00 FF FF`.

**Results** (instructions, `p3-before` → `p3-after`):

| Rows | Change |
|---|---|
| Brotli quality 1 encode | −1.8% to −2.5% (Main.js 143 M → 140 M, xml 122 M → 119 M) |
| Brotli q5/q9, DEFLATE 1/6/9 encode | 0 to −0.6% |
| Parallel inflate | −1.7% to −3.1% |
| Parallel Brotli | −1.1% to −1.3% |
| Base64 decode, 40 and 64 bytes | about −3% to −4% (exact: 37 → 36 and 24 → 23 in the benchmark's scaled units) |
| Base64 encode, 1 KB and 1000 B | +0.2% |
| NativeZip inflate | identical |
| Everything else | within ±1% |

- **Parallel inflate** is probably faster because of the new search, which compares a vector's first and last
  bytes, where the old one compared four offset vectors. Parallel rows include the threads' variation.
- **NativeZip's "extract 2,000 small files"** moved +2% in one run and −4% in another: it's file-system calls.
- **Brotli's small-stream decode** is unchanged once `rewind` was reverted (see below).

**Probes that changed the design:**
- **A checked match extension costs too much in a match finder.** `commonPrefixLength`'s one bounds check (an
  OR of the bounds, one sign test) adds about eight instructions per call. The match finders call it per
  candidate: 3–18% more instructions (DEFLATE 6 dickens 1,311 M → 1,401 M, Brotli q9 dickens 4,664 M →
  5,515 M; `p3-prefix`). The unchecked form restored every row exactly (`p3-prefix2`). Both forms stay. The
  compressors' safety argument (`maxLength` never passes the data's end) is now a comment at their one call
  site.
- **`BitWriter.flush()`'s capacity check costs 0.2–1.7%** (`p3-bitwriter`). It's two instructions and a branch
  against about five for the flush. The encoders use `unsafeFlush()`, because their staging buffers are
  reserved per block or meta-block. With that, the core writer is slightly ahead of the private one
  (`p3-bitwriter2`): Brotli q1 −1.8% to −2.5%, the rest 0 to −0.6%.
- **A compile-time bit order isn't worth it** (`exp7-lsb`, built in a scratch copy). With `BitBuffer`'s
  `switch bitOrder` hard-coded to least significant first, DEFLATE decode ran 0.5–3.6% *more* instructions and
  Brotli ±0.3%. The run-time `let` already folds wherever the buffer is inlined. So `BitBuffer` stays
  non-generic, and `BitWriter` is least-significant-first only (DEFLATE, Brotli and zstd's order).
- **Brotli's decoder still builds a new `BitBuffer` to undo a unit.** Rewinding at its six "input ran out" sites
  ran 1–2 K more instructions on 1.6 KB streams (q5 56 K → 57–58 K, q11 68–69 K → 70 K, TLS + Brotli receive
  59 K → 60 K). Those streams decode entirely in that near-the-end path.
  - Bisected in scratch copies: reverting the rewinds restored the counts; un-inlining `seek` didn't change them.
    Keeping `rewind` out of line cost the same.
  - The cause wasn't found. The API stays, with this measurement in its documentation.

**Not done:**
- `withBitBuffer` generic over the error type. A body's error and the overrun error would need one type.
- A public `Load`/`Store` namespace.
- Byte-only cursors (suggestion 10): done separately, in the section above.

## 2026-11-16, buffer and copy API: no change in instructions (baselines `s1-before`, `s1-lib`, `s1-after`)

New in `Sources/Bytes/Buffers.swift`, for the copies every client wrote with `withUnsafeMutableBytes` and
`copyMemory`, since the standard library (Swift 6.4) has no safe copy into a `MutableRawSpan` or an
`OutputRawSpan`:

- `OutputRawSpan.append(copying:)`;
- `OutputRawSpan.withFreeCapacity(byteCount:_:)`, which hands the closure a `MutableRawSpan` over the free
  capacity and counts the bytes the closure reports writing;
- `copyBytes(from:toByteOffset:)` and `copyBytes(within:toByteOffset:)` (the ranges may overlap) on
  `MutableRawSpan` and `MutableSpan<UInt8>`;
- `withOutputRawSpan(overwritingFrom:_:)` on `[UInt8]`, `MutableSpan<UInt8>` and `MutableRawSpan`. It keeps the
  closure's error type, so it also avoids swiftlang/swift#90291.
- `ByteBuffer`, which fills at its end and drains from its front:
  - one allocation that never moves, so `receive(_:)` can suspend (a socket read) with its output span in place;
  - `fill(_:)` compacts first when less free space is left at the end than a threshold (half by default);
  - `consume(_:)` and `compact()`.
- `BytesWriter(&mutableSpan, atByteOffset:)`, a writer that continues after bytes already written.

The new copies share `write(_: RawSpan)`'s inline copy for spans up to 64 bytes (now `BytesWriter._copyBytes`).

Moved onto them:
- `Pipeline`'s buffer, now a `ByteBuffer` that compacts below a quarter free, as before;
- the DEFLATE and Brotli decoders' one-shot output, delivery and window slides;
- the encoders' window fills, slides and delivery;
- the parallel DEFLATE encoder's window and delivery, and the parallel decoder's buffer growth;
- the TLS sealer's and opener's copies and in-place sealing and opening;
- SocketStream's two receive buffers, which were three hand-written copies of `ByteBuffer`;
- the compression benchmarks' output buffers.

Counts of `withUnsafe*Bytes`, `copyMemory`, `OutputRawSpan(buffer:)` and `MutableRawSpan(mutating:)` before
and after:

| Where | Before | After |
|---|---|---|
| BytesCompression | 66 | 26 |
| BytesCrypto | 10 | 2 |
| `Pipeline` | 5 | 0 |
| SocketStream sources | 9 | 1 |
| SocketStream benchmarks | 4 | 0 |
| compression benchmarks | 34 | 10 |

What remains in BytesCompression is mostly the parallel codecs handing pointers to worker threads.

Instruction counts, on the inflate, Brotli decode and encode, streaming deflate, pipeline, two-pass and
parallel rows, and BytesBenchmarks' span copies, literals, fields and sections:
- **`s1-before`** was built from a copy of the old tree.
- **`s1-lib`** is the library change only, with the benchmarks unchanged.
- **`s1-after`** also has the converted benchmark harnesses.

Every row is unchanged within the reported resolution, three significant figures (1 K on 30 K). Allocations
are unchanged; pipelines still allocate nothing per stream.

The largest apparent change, Inflate JSON 1.6 KB at 29 K → 30 K (+3.4%), read 30 K → 30 K when the exact
percentiles were exported from both builds. The others are within 0.7%, and the reference rows (Google, Apple)
move as much. MQTT's encode and parse (5,464 K and 9,888 K) are identical with the old and new Bytes.
Timings weren't compared, since the instruction counts didn't move.

SocketStream (`SocketStream/.benchmarkBaselines`, `ss-old-1`, `ss-new-1`, `ss-old-2`, `ss-new-2`,
interleaved):
- **Unprotect, Brotli + TLS: 27 M → 26 M instructions (−3.7%), in both rounds.** This is the benchmark's
  receive buffer, now a `ByteBuffer`. It moves a partial packet to the front only when less than half is free,
  where the old code moved it after every piece.
- **The other in-memory rows are flat**, with no allocations either way.
- **Encode 64 B packets: +0.3% (4,735 K → 4,751 K), in both rounds.** The encode code is unchanged, but its
  specialization compiled to 291 instructions instead of 301, and its wrapper went from 1 to 16; not
  investigated further.
- **Socket transfers** are within their usual run-to-run variation.

A 4 KB receive buffer with TLS records (16 KB) traps, in the old code as in the new: a record must fit the
buffer.

Ergonomics, met while doing it:
- **`[1, 2, 3].span.bytes` is 24 bytes.** The literal is an `[Int]`. `copyBytes`' precondition caught it in
  the tests.
- **An async overload doesn't work here.** An `async` overload of `fill` taking a `throws(E)` closure made
  calls from async code ambiguous, even with a closure that doesn't suspend. Hence the separate name,
  `receive`.
- **A class's `ByteBuffer` property can't lend `unread` for long.** The access ends at once. The in-memory
  benchmark passes the buffer `inout` to a static function instead.

## 2026-11-15, second pass: Brotli decode and quality 1, a chunk scheduler for parallel compression (baselines `ab-old-1`, `ab-new-1`, `ab-old-2`, `ab-new-2`, `parallel-1`, `p2-optimized`, `p2-portable`, `p2-portable-no-c`)

All in `.benchmarkBaselines/CompressionBenchmarks/`, on an idle machine. `ab-*` is an interleaved A/B (old =
`git archive fd46f8f`, built in the scratchpad; old, new, old, new): the timing claims below come from it.
`p2-*` are the three builds after everything, Bytes rows only; their reference columns (Google, libdeflate)
come from `final-1`, an earlier run, so read those comparisons as ±10%. `parallel-1` is the parallel rows
with the old round-based scheduler.

### Brotli decode: −17 to −45% (A/B: −20 to −42%)

| Input | q5 `final-1` | q5 `p2` | q5 Google | q11 `final-1` | q11 `p2` | q11 Google |
|---|---|---|---|---|---|---|
| JSON 1.6 KB | 7.38 | **4.04** | 3.08 | 8.17 | **4.88** | 3.79 |
| JSON 119 KB | 112 | **79** | 72 | 125 | **89** | 75 |
| Main.css 376 KB | 425 | **280** | 261 | 387 | **296** | 268 |
| Main.js 3.8 MB | 4,727 | **3,439** | 3,742 | 4,841 | **3,826** | 3,666 |
| dickens 9.7 MB | 22,000 | **17,000** | 17,000 | 18,000 | **14,000** | 15,000 |
| x-ray 8.1 MB | 43,000 | **29,000** | 26,000 | 41,000 | **34,000** | 35,000 |
| xml 5.1 MB | 4,207 | **3,310** | 3,443 | 4,317 | **3,187** | 3,224 |

- In the A/B, every decode row is 20–42% faster (q5 Main.js 4,878 → 3,314 µs, q5 x-ray 42,000 → 28,000,
  the 1.6 KB streams the most). The decoder now runs with Google's on the large inputs (Main.js, dickens,
  x-ray, xml within 12%, either side) and is 7–33% behind on the short ones, where per-stream setup
  dominates; it was 17–67% behind.
- What did it (AGENTS.md, "hot decode loops keep their state in locals"): the bit buffer had been passed
  `inout` to a function that wasn't inlined, so it lived in memory for the whole loop, and its bit order was
  tested at run time; now it's copied into locals, passed by value, and stored back after. Masked indices
  (`types & 0xFF`, `context & 0x3F`) let span checks fold. Huffman tables are built from only the symbols
  in use, sorted, so setup costs scale with them (the 1.6 KB rows).
- The TLS + Brotli receive pipeline follows: −30 to −39% in the A/B (Main.js 6,840 → 4,981 µs from `final-1`
  to `p2`).

### Brotli quality 1: 6-byte hash, sparse insertion

| Input | `final-1` µs | `p2` µs | Google µs | Bytes size | Google size |
|---|---|---|---|---|---|
| JSON 1.6 KB | 11 | 11 | **5.92** | | |
| JSON 119 KB | 239 | 186 | **157** | | |
| Main.css 376 KB | 996 | 799 | **610** | **71.1 KB** | 74.0 KB |
| Main.js 3.8 MB | 13,000 | 11,000 | **9,101** | **842 KB** | 893 KB |
| dickens 9.7 MB | 54,000 | 52,000 | **43,000** | **3.82 MB** | 4.04 MB |
| x-ray 8.1 MB | 53,000 | **21,000** | 27,000 | **6.64 MB** | 6.69 MB |
| xml 5.1 MB | 14,000 | 9,437 | **7,447** | **730 KB** | 764 KB |

A/B: x-ray −62%, xml −32%, JSON 119 KB −24%, Main.css −21%, Main.js −15%, samba −14%, dickens −4.5%.
Quality 1 now beats Google's speed on x-ray and its size on the five files measured (1–6% smaller), and is 18–31%
slower on text (2x on 1.6 KB).

- **Insert only a copy's last positions.** Every position of every copy went into the table. Sweep (harness,
  best of 5×5, inserting the last N positions of each copy):

  | File | all: ms / size | N = 2 | N = 5 | N = 8 | N = 16 |
  |---|---|---|---|---|---|
  | dickens | 59.7 / 4,202,139 | 45.8 / 4,382,566 | 54.0 / 4,234,474 | 55.7 / 4,213,092 | 56.9 / 4,206,645 |
  | xml | 13.9 / 961,308 | 9.6 / 851,127 | 10.9 / 861,800 | 11.7 / 884,191 | 12.4 / 906,945 |
  | samba | 65.2 / 5,532,481 | 53.0 / 5,768,088 | 58.1 / 5,626,394 | 60.4 / 5,595,362 | 62.0 / 5,565,821 |
  | Main.js | 13.2 / 872,559 | 10.6 / 935,789 | 11.6 / 901,584 | 12.3 / 889,099 | 12.7 / 879,604 |

  N = 5 keeps sizes within 4% of inserting everything (xml gets smaller: fewer recent entries crowd out
  older, longer matches) for 10–22% less time. N = 2 is faster still but 4–7% bigger on dickens and Main.js.
- **A 6-byte hash and a 6-byte minimum match** (Google's `kHashMul64`, 2^17 one-entry buckets): a 4-byte
  hash with a 4-byte minimum: 55 → 21 ms on x-ray (an image) and smaller output on every file, presumably
  from fewer, longer matches (not measured per match). The longer
  load needs an 8-byte margin at the end of the data (4 for the bucket path).
- Tried and dropped: Snappy-style skipping (step grows with misses): x-ray 55.2 → 58.8 ms, others flat.
- The text gap is not analyzed yet. Google's quality 1 is a separate compressor
  (`compress_fragment_two_pass.c`), not its general parse at a lower setting, so the two loops differ in shape.

### Quality 5 and 9: `@inline(always)`, and a lazy-matching bug

- Splitting the match search into `findSingleMatch` and `findBucketMatch` (so each path's loop has only its
  own code) made q5 run 2–8% more instructions: the SIL inliner declined the bucket search
  (`Tools/remarks --passes sil-inliner`: "Not profitable to inline … cost = 785", at both call sites), and
  LLVM then found it too costly. `@inline(__always)` is a hint; `@inline(always)` (Swift 6.4) forced it,
  and q5 is back at the old code's numbers (harness, two runs each: x-ray 148.8 / 151.5 ms against 150.5 /
  150.9; xml slightly faster). Instructions against `final-1`: q5 −0.4% (dickens) to −2.0% (xml).
- **Its cost at quality 9: +3.8% (Main.js) and +5.0% (dickens) instructions** against `final-1`; the time
  in the harness, alternating, is within 0–2.5%. `@inline(always)` puts a second whole copy of the bucket
  search in the lazy step. Two fixes tried (harness, instructions, identical output):

  | Variant | q3 | q5 | q7 | q9 | q11 |
  |---|---|---|---|---|---|
  | lazy step's search out of line (`@inline(never)` wrapper) | +7.7% | +1.0 to +2.6% | −0.1% | −2.9 to −4.4% | −2.9% |
  | a third loop copy, out of line only for buckets of 64+ (q8 and up) | +3.7% | +5.4 to +5.6% | +6.0% | −1.3 to −2.7% | −1.3% |

  The third copy changed the existing bucket loop's code, not its source (outer loop 1,302 → 1,381
  instructions, 87 → 77 loops in `Tools/loops`). Neither is better at both qualities, and q5 is the one
  used: both reverted.
- **Bug: a lazy step's copy could run past the data.** The lazy loop computed `maxLength` once, at the first
  position, as `dataEnd - position`, and each delay searched with `maxLength - 1`. A second delay was then
  allowed one byte too many. Sequentially that compared a byte past the input with an unchecked load (an
  out-of-bounds read; no test faulted or matched on it); in a parallel chunk, the next chunk's bytes are there, they matched,
  and the stream decoded one byte long (found on samba at q5 and up). Each lazy search now takes
  `min(dataEnd - position - 1, maximumCopy)` for its own position. Random and text inputs never hit it
  (skipping stepped over the position); `copiesStopAtChunkEnds` builds an input that forces two delays
  ending at a chunk's last bytes, and fails without the fix.

### Parallel compression: a chunk scheduler instead of rounds

`ParallelDeflate` and `ParallelBrotli` cut the input into chunks (256 KB; DEFLATE chunks carry 32 KB of
history for matches, Brotli's none) and compress them on lanes, each lane a `~Copyable` encoder with its own
staging buffer. They had run in rounds: one chunk per lane, a barrier, the round's output copied in order,
repeat. Measured with a thread experiment (`cpexp` in the scratchpad), each round's last thread started
124–722 µs after the first: waking 24 threads and their cores ramping clock again, every round, plus the
serial copy between rounds.

`ChunkScheduler` (`ParallelScheduler.swift`) does one `concurrentPerform` (or one discarding task group)
per call. Workers take the next chunk index with an atomic fetch-add, compress it, and hand the output to a
slot by swapping their staging `UniqueArray` with the slot's (no copy). Whoever finishes the next chunk in
order copies it to the output (under a `Mutex`: delivered count, running checksum combined with
`Adler32/CRC32.combine`, failure); a worker more than a slot ring ahead waits, delivering what's ready.
Slots: lanes + max(2, lanes / 2). The output doesn't depend on which worker took which chunk.

Rounds against the scheduler, interleaved in one process (harness, gzip, 24 lanes, sync, same output bytes,
best of 5 × 20; the round-based schedule rebuilt as a temporary method for the comparison, since removed):

| Input (chunks on 24 lanes) | L1 rounds | L1 scheduler | L6 rounds | L6 scheduler |
|---|---|---|---|---|
| samba 20.6 MB (96, 4 rounds) | 5,198 | **3,090** (−41%) | 9,202 | **7,197** (−22%) |
| dickens 9.7 MB (48, 2 rounds) | 2,859 | **2,229** (−22%) | 6,458 | **5,929** (−8%) |
| xml 5.1 MB (24, 1 round) | 972 | 941 | 2,255 | 2,288 |
| Main.js 3.8 MB (24, 1 round) | 690–741 | 683–730 | 1,540–1,858 | 1,507–1,885 |

(Chunks are a whole number per lane, at most 256 KB: Main.js gets 24 of 164 KB.) The gain is the rounds
saved: none with one round (Main.js, three repeats each: ratios 0.94–1.02), 8–22% with two, 22–41% with
four. In the benchmarks (`parallel-1` → `p2-optimized`, then two re-runs `p2-par-1`, `p2-par-2`, µs):

| Row, 24 lanes | rounds | scheduler (three runs) | sequential |
|---|---|---|---|
| deflate 1 samba, sync | 5,124 | 3,090–3,203 | 55,000 |
| deflate 1 samba, task group | 4,780 | 3,074–3,111 | |
| deflate 6 samba, sync | 9,110 | 7,279–7,385 | 135,000 |
| deflate 6 dickens, sync | 7,479 | 6,300–6,324 | 124,000 |
| deflate 1 dickens, sync | 2,685 | 2,451–2,697 | 39,000 |
| deflate 1 Main.js, sync | 677 | 804–820 | 9,257 |
| deflate 1 Main.js, task group | 753 | 599–726 | |

- Samba and dickens agree with the harness. Main.js sync reads 19–21% slower in all three benchmark runs but
  not interleaved in the harness, so it is a difference between benchmark runs (`parallel-1` was a separate
  build and process), not the schedule: these rows swing 10–30% between runs (dickens L6 task group:
  5,861 and 8,069 µs in the two re-runs). At 8 lanes, where every input takes several rounds, samba and xml
  were 13–18% faster in `p2`.
- Speed-up over one core at 24 lanes: DEFLATE 14–19x (level 6 samba 135 → 7.2 ms), Brotli q1 15x (dickens
  52 → 3.6 ms), q5 15–17x (dickens 170 → 10 ms, 1.10% bigger than one stream). Parallel inflate (of a stream
  made of independent chunks) 5–10x.
- A task group was up to 10% faster than `concurrentPerform` in the harness (dickens L1 2.01 against 2.19
  ms), 0–7% in the benchmarks, with more spread. All three forms are offered: sync (the caller's thread
  plus Dispatch's pool), `async` on a Dispatch queue, and `async` on the cooperative pool.
- Chunks stay a whole number per lane: equal chunks, 39 on 24 lanes, take as long as 48.
- Allocation: the sequential paths allocate nothing. The parallel ones allocate the thread pool's
  bookkeeping, now once per call instead of once per round: `concurrentPerform` 11 (8 lanes) and 27 (24
  lanes) mallocs per call, one more through a Dispatch queue, a task group 34 and 98 (about 4 per task).
- Bug found on the way: slots keep their chunk index across calls, so a slot still naming chunk 0 from the
  previous call looked ready (corrupt output, or `insufficientCapacity`); `start()` resets them.
  `laneAndChunkEdges` caught it.

### The three builds (`p2-optimized`, `p2-portable`, `p2-portable-no-c`, µs)

| Row | optimized | portable | portable-no-c |
|---|---|---|---|
| Brotli decode q11 Main.js | 3,826 | 3,686 | 3,787 |
| Brotli decode q5 x-ray | 29,000 | 28,000 | 27,000 |
| Brotli encode q1 x-ray | 21,000 | 21,000 | 21,000 |
| Brotli encode q5 dickens | 170,000 | 168,000 | 174,000 |
| Deflate 6 dickens | 124,000 | 120,000 | 120,000 |
| Inflate Main.js | 1,911 | 1,927 | 1,879 |
| TLS + Brotli receive Main.js | 4,981 | 4,801 | 4,788 |

The Brotli changes are pure Swift and land the same in every build (decode −17 to −42%, q1 x-ray −65%
against `c3-*`). The builds stay within run-to-run noise of each other, apart from gzip inflate's CRC-32
(above, unchanged).

### DEFLATE: unchanged, and where its gap is

DEFLATE encode and inflate run instruction for instruction what they did (`ab-old-1` and
`ab-new-1`: Main.js L1 135 M, dickens L6 1,311 M both). Level 1 is 5.5–12% behind libdeflate with
identical output; level 6, 11–18%. Reading the level 1 loop: about 45 instructions per literal byte, with
separate checks for the data's end, the position rebase, and the sequence buffer's count, and the maximum
length's `min` computed twice. That's the next thing to fold, not done in this pass.

## 2026-11-15: BytesCompression, BytesCrypto, and pipelines (baselines `dec-1`, `enc-1`, `all-1`, `c3-optimized`, `c3-portable`, `c3-portable-no-c`, `pipe-1`, `pipe-2`, `final-1`)

All baselines are in `.benchmarkBaselines/CompressionBenchmarks/`. M3 Ultra, macOS 27, Swift 6.4. Corpus:
`Tools/corpus fetch` (Silesia's dickens, xml, x-ray, samba; WebKit Web Inspector's Main.js 3.8 MB and Main.css
376 KB) plus generated JSON (16 and 1,200 records: 1.6 KB, 119 KB). References: system zlib, Apple
Compression (zlib and Brotli), Homebrew libdeflate 1.26 and brotli 1.2.1. Times are medians in µs from
`Tools/bench-table` (values of 10 ms and up carry two significant digits in the baselines); comparisons are
within one run (`final-1`) unless a table says otherwise. What each baseline holds: `all-1` is the first
full optimized run (before the Brotli decoder's fast path and the encoder's tags); `c3-*` the three builds
after both; `pipe-1` the crypto, pipeline, and Brotli encode rows before the q1 parse split, `pipe-2` the
Brotli encode rows after it; `final-1` everything below.

Every Bytes row in `final-1` (compression, decompression, checksums, crypto, pipelines) allocates 0 times in
steady state. The comparators allocate: Google's Brotli 5–428 times per call, Apple Compression 8–20,
CryptoKit 2 per seal (below).

### DEFLATE encode (`final-1`, µs)

| Input | L1 Bytes | L1 libdeflate | L1 zlib | L1 Apple | L6 Bytes | L6 libdeflate | L6 zlib | L9 Bytes | L9 libdeflate | L9 zlib |
|---|---|---|---|---|---|---|---|---|---|---|
| JSON 1.6 KB | 8.96 | **6.71** | 6.58 | 9.30 | 11 | **9.63** | 10 | | | |
| JSON 119 KB | 150 | **119** | 153 | 575 | 514 | **470** | 700 | | | |
| Main.js 3.8 MB | 9,011 | **8,045** | 17,000 | 38,000 | 24,000 | **22,000** | 55,000 | **56,000** | 59,000 | 82,000 |
| dickens 9.7 MB | 38,000 | **35,000** | 70,000 | 218,000 | 119,000 | **105,000** | 315,000 | 228,000 | **221,000** | 412,000 |
| x-ray 8.1 MB | 50,000 | **47,000** | 90,000 | 189,000 | 76,000 | **64,000** | 202,000 | | | |
| xml 5.1 MB | 9,462 | **8,421** | 17,000 | 37,000 | 23,000 | **21,000** | 51,000 | | | |

(Apple Compression has one level; it is listed in the L1 column.)

- Level 1: Bytes is 6–14% slower than libdeflate on files of 376 KB and up (x-ray +6%, dickens +9%, Main.js
  +12%, xml +12%, Main.css +14%), 26–34% slower on the JSON inputs (fixed costs matter at 1.6 KB: 8.96
  against 6.71 µs). It is about 2x faster than zlib on the large files and 4–6x faster than Apple
  Compression. On JSON 1.6 KB zlib is as fast as libdeflate.
- Level 6: 9–19% slower than libdeflate (x-ray +19%, dickens +13%, Main.js +9%, xml +10%), 2.3–2.7x faster
  than zlib on Main.js, dickens and x-ray.
- Level 9: equal to libdeflate (Main.js 56 against 59 ms, dickens 228 against 221 ms), 1.5–1.8x faster than
  zlib.
- Instructions (L1, millions): Main.js 135 against libdeflate's 96, dickens 519 against 372. The gap in
  time is smaller than the gap in instructions.
- Streaming through a 64 KB window costs 0–2% (Main.js L1 9,093 against 9,011).
- Output sizes (FINDINGS' ratio report): L1's output is the same size as libdeflate's L1.
- `all-1` to `final-1` is flat for DEFLATE encode (Main.js L1 9,216 → 9,011, dickens L6 119,000 →
  119,000), apart from the rebase fix below, which changes output size, not speed.

### DEFLATE decode and the wrappers (`final-1`, µs)

| Input | Bytes | libdeflate | zlib | Apple | gzip: Bytes | gzip: libdeflate | gzip: zlib |
|---|---|---|---|---|---|---|---|
| JSON 1.6 KB | **2.54** | 2.63 | 2.46 | 3.58 | 2.54 | 2.71 | 2.42 |
| JSON 119 KB | 28 | 28 | 27 | 58 | 29 | 29 | 30 |
| Main.js 3.8 MB | 1,894 | **1,673** | 2,092 | 3,592 | 1,943 | 1,752 | 2,118 |
| dickens 9.7 MB | 8,806 | 8,479 | **8,430** | 17,000 | 9,191 | 8,618 | 8,610 |
| x-ray 8.1 MB | 15,000 | 14,000 | 14,000 | 23,000 | 15,000 | 14,000 | 14,000 |
| xml 5.1 MB | 1,696 | **1,518** | 1,724 | 3,013 | 1,760 | 1,616 | 1,860 |

- Bytes is 0–13% slower than libdeflate (Main.js +13%, xml +12%, dickens +4%), about equal to zlib, and
  1.4–2x faster than Apple Compression. Instructions on Main.js: Bytes 28 M, zlib 23 M, libdeflate 19 M.
- The gzip wrapper (header, CRC-32 trailer) adds 2–5% over raw inflate (Main.js 1,894 → 1,943,
  xml 1,696 → 1,760; libdeflate's gzip adds 5% on Main.js).
- Adler-32 (zlib's trailer): 1 MB in 28 µs (libdeflate 15, zlib 56); 64 B × 16 K in 114 µs (zlib 154). The
  baselines have no CRC-32 rows of their own; its cost shows in the gzip rows above.

### Brotli (`final-1`, µs; Google is brotli 1.2.1)

Decode, Bytes against Google and Apple Compression:

| Input | q5 Bytes | q5 Google | q5 Apple | q11 Bytes | q11 Google | q11 Apple |
|---|---|---|---|---|---|---|
| JSON 1.6 KB | 7.38 | 3.08 | **2.79** | 8.17 | 3.79 | **3.59** |
| JSON 119 KB | 112 | 72 | **57** | 125 | 75 | **70** |
| Main.css 376 KB | 425 | 261 | **222** | 387 | 268 | **258** |
| Main.js 3.8 MB | 4,727 | 3,742 | **3,316** | 4,841 | 3,666 | **3,545** |
| dickens 9.7 MB | 22,000 | 17,000 | **14,000** | 18,000 | 15,000 | **12,000** |
| x-ray 8.1 MB | 43,000 | 26,000 | **22,000** | 41,000 | 35,000 | **35,000** |
| xml 5.1 MB | 4,207 | 3,443 | **3,187** | 4,317 | 3,224 | **3,082** |

- Bytes' decoder is 17–67% slower than Google's on inputs of 119 KB and larger (q5 x-ray +65%, q5 Main.css
  +63%, q11 JSON 119 KB +67%, q11 x-ray +17%, q5 dickens +29%) and slower still than Apple's. Short inputs cost 2x (q5 1.6 KB: 7.4 against 3.1 µs).
- Against `all-1`, the decoder's fast path made `c3-optimized` and `final-1` 8–26% faster (Main.js q11
  6,525 → 4,542 µs in `c3-optimized`, 4,841 in `final-1`; dickens q11 22,000 → 18,000; xml q5 5,067 →
  4,012 and 4,207); x-ray q5 did not move (43,000 → 42,000 and 43,000). The 64 KB streaming rows track the
  one-shot rows within 1–10%.

Encode, Bytes against Google:

| Input | q1 Bytes | q1 Google | q5 Bytes | q5 Google | q9 Bytes | q9 Google |
|---|---|---|---|---|---|---|
| JSON 1.6 KB | 11 | **5.92** | **16** | 18 | | |
| JSON 119 KB | 239 | **157** | 738 | 736 | | |
| Main.css 376 KB | 996 | **610** | **2,669** | 2,716 | | |
| Main.js 3.8 MB | 13,000 | **9,101** | 34,000 | 33,000 | **59,000** | 94,000 |
| dickens 9.7 MB | 54,000 | **43,000** | 168,000 | 156,000 | **318,000** | 522,000 |
| x-ray 8.1 MB | 53,000 | **27,000** | 146,000 | 121,000 | | |
| xml 5.1 MB | 14,000 | **7,447** | 32,000 | 29,000 | | |

- q5 is within 0–20% of Google in time (x-ray +21%, dickens +8%, xml +10%, Main.js +3%); q9 is 1.6x faster
  than Google's (Main.js 59 against 94 ms, dickens 318 against 522 ms); q1 is 1.3–2x slower than Google's.
- Sizes (FINDINGS' ratio report): q5 output is within 3–6% of Google's q5; q1 is larger (xml +26%); q9 is
  larger by 7% (Bytes has no context modeling or block splitting).

### The Brotli encoder's adaptive tag filter

The hash-bucket search can store a 1-byte tag per entry (Google's SIMD hasher idea) and compare 16 tags
at once before touching candidates. Always on, it loses on text. Chosen per meta-block now. A/B in one
harness, alternating runs, identical output bytes (ms, q5, 2 iterations each; this table is from the
harness, not a baseline):

| File | scan only | tags always | adaptive |
|---|---|---|---|
| dickens | 166 | 191 | **167** |
| Main.js | **33.0** | 38.0 | 33.3 |
| x-ray | 222 | 147 | **146** |
| sao | 174 | 128 | **130** |
| mozilla | 662 | **608** | 620 |
| ooffice | 118 | **103** | 105 |
| osdb | 136 | 117 | **115** |
| samba | **180** | 196 | 185 |

At q9: dickens 344 / 436 / 316 ms, Main.js 61 / 71 / 60, x-ray 409 / 230 / 240, osdb 300 / 243 / 236
(scan only / tags always / adaptive).

- The signal: per search, the filled bucket entries (16 per bucket at q5) the tags rule out. Text 3–6
  (dickens 3.8, Main.js 4.0, xml 2.9, samba 6.1); binaries and tables 10–14 (mozilla 10.3, osdb 11.2,
  ooffice 11.7, sao 13.0, x-ray 14.2). Tags win when they rule out more than half the bucket. The encoder
  measures every search with tags and every 32nd without, and decides per meta-block. The copied fraction
  and the average match length did not separate the files (x-ray copies 60–78%; osdb's average match is 13
  bytes and tags still win).
- Why tags lose on text: most candidates pass, so the tag compare is an extra load (a separate cache line) and
  a data-dependent branchy loop in front of the loads the scan would have issued in parallel anyway.
  Storing tags costs about 5% alone.
- Instructions (millions, comparable across runs), `all-1` / `pipe-1` / `pipe-2` / `final-1`:

| Brotli encode | all-1 | pipe-1 | pipe-2 | final-1 |
|---|---|---|---|---|
| q1 dickens | 858 | 921 | 835 | 835 |
| q1 x-ray | 877 | 900 | 833 | 833 |
| q1 Main.js | 194 | 212 | 191 | 191 |
| q5 dickens | 2,487 | 2,448 | 2,414 | 2,485 |
| q5 x-ray | 3,575 | 2,430 | 2,419 | 2,495 |
| q5 Main.js | 528 | 548 | 533 | 549 |
| q5 xml | 466 | 505 | 484 | 501 |
| q9 dickens | 4,913 | 4,424 | 4,333 | 4,441 |
| q9 Main.js | 964 | 949 | 922 | 939 |

- q1 split (`parseSingle` / `parseBuckets`: `@inline(never)` wrappers over an `@inline(__always)` body with a
  constant): q1 is 7–10% below `pipe-1` and 1–5% below `all-1`.
- x-ray q5: −30% instructions against `all-1` (the tags). Text at q5 sits within ±2% of `all-1` (dickens
  −0.1%, samba +1.5%) and Main.js, Main.css, xml, JSON +4–12%, the price of measuring both ways.
- Stale buckets: a reused encoder keeps earlier streams' entries (out of every window, by `streamBase`),
  and a short stream checked all 16 per search. Checking the newest entry first (if it is out, all are):
  1.6 KB input 24 → 18 µs (−24%, harness), large inputs unchanged. Breaking out of the scan loop at the
  first stale entry cost large inputs 3–5% (a second loop exit).

### The three builds (`c3-optimized`, `c3-portable`, `c3-portable-no-c`, µs)

| Row | optimized | portable | portable-no-c |
|---|---|---|---|
| Deflate 6 dickens | 118,000 | 118,000 | 118,000 |
| Deflate 6 x-ray | 78,000 | 75,000 | 78,000 |
| Inflate Main.js | 1,874 | 1,901 | 1,910 |
| Inflate xml | 1,713 | 1,669 | 1,676 |
| Brotli decode q11 Main.js | 4,542 | 4,751 | 4,948 |
| Brotli encode q5 dickens | 191,000 | 190,000 | 192,000 |
| Adler-32 1 MB | 27 | 27 | 28 |
| **Inflate gzip JSON 119 KB** | **29** | 41 | 41 |
| **Inflate gzip Main.js** | **1,916** | 2,310 | 2,296 |
| **Inflate gzip xml** | **1,797** | 2,308 | 2,259 |
| **Inflate gzip dickens** | **9,044** | 10,000 | 10,000 |

Everything else is within a few percent across the three builds. The exception is gzip inflate, whose
CRC-32 uses the hardware CRC instructions in the optimized build (through `CBytes`): the portable builds are
7–41% slower there (x-ray +7%, dickens +11%, Main.js +20%, xml +26%, JSON 119 KB +41%). Raw inflate has no
checksum and shows no such gap.

### ChaCha20-Poly1305 against CryptoKit (µs per iteration; `pipe-1` → `final-1`)

| Seal | Bytes pipe-1 | Bytes final-1 | CryptoKit ChaChaPoly | CryptoKit AES-128-GCM |
|---|---|---|---|---|
| 1 MB × 1 | 1,047 | **690** (1.52 GB/s) | 1,239 | 103 |
| 16 KB × 64 | 1,051 | **714** | 1,315 | 151 |
| 1 KB × 1024 | 1,170 | **805** | 2,222 | 891 |
| 64 B × 16,384 | 4,575 | **4,461** | 16,000 | 12,000 |

- Two changes took 1 MB from 1.00 to 1.50 GB/s (harness): ChaCha20 eight blocks at a time (`SIMD8<UInt32>`,
  all 32 NEON registers: four blocks are four dependent quarter-round chains and leave half the vector pipes
  idle) 1.00 → 1.34, then Poly1305 in radix 2^64 (OpenSSL's scheme: 4 wide and 2 narrow products per block
  instead of 9 wide; the loop went from 56 to 43 instructions per 16 bytes) 1.34 → 1.50. Before them,
  ChaCha was about 65% of the time and Poly1305 about 33%. Instructions in `final-1`: 1 MB 8.77 M, 16 KB × 64
  8.91 M, 1 KB × 1024 11 M.
- Bytes beats CryptoKit's ChaChaPoly at every size: 1.8x at 1 MB and 16 KB, 2.8x at 1 KB, 3.6x at 64 B, where CryptoKit's
  per-call allocation and setup dominate. CryptoKit allocates twice per seal: 2 for 1 MB × 1, 128 for 16 KB ×
  64, 2,048 for 1 KB × 1024, 33,000 for 64 B × 16,384.
- AES-128-GCM with hardware AES is 6.7x faster than Bytes' ChaCha at 1 MB (10 GB/s): ChaCha cannot match
  it. At 1 KB and below AES-GCM is slower than Bytes' ChaCha (891 against 805 µs; 12,000 against 4,461).
- Not done: stitching, interleaving Poly1305's scalar multiplies with ChaCha's vector rounds.

### Pipelines against two passes (`final-1`, µs)

| Work | Pipeline | Two passes |
|---|---|---|
| deflate 1 + TLS send, JSON 1.6 KB | 9.58 | 9.34 |
| deflate 1 + TLS send, JSON 119 KB | 187 | 184 |
| deflate 1 + TLS send, Main.js | 11,000 | 11,000 |
| TLS + inflate receive, JSON 1.6 KB | 3.38 | 3.34 |
| TLS + inflate receive, JSON 119 KB | 60 | 61 |
| TLS + inflate receive, Main.js | 3,297 | 3,297 |

Other pipeline rows: brotli 5 + TLS send 16 µs (1.6 KB), 840 (119 KB), 37,000 (Main.js); TLS + brotli receive
6.96, 149, 6,840.

- A pipeline equals the same work as two passes through a buffer: it is not a speed-up, and costs nothing.
  It saves the intermediate buffer and, with `ResettableByteTransform`, lets pipelines built once serve
  stream after stream.
- The TLS sealer's `reset` does not restart the record sequence (the same keys and sequence would reuse a
  nonce); the opener's `reset(sequence:)` replays it.

### Bugs found, and compiler issues

- **DEFLATE encoder rebase (found by SocketStream):** 16-bit positions are relative to a base, and the
  encoder rebased when `position - base == 32768`. Positions that are not inserted (a flush's last 4 bytes,
  the end of a match too near the end) can step over 32768; then the check never matches again, entries wrap
  in `Int16`, and no match is found for the rest of the stream. The output stays correct (matches are
  verified) and only grows: the socket stream went from 14% to 62% of the input size after batch 100
  (26 MB). Fixed with `while current >= windowSize { rebase; base += 32K; current -= 32K }` at all four
  sites. Test `flushAcrossTheRebasePointKeepsMatching` (first flush at 32,770): before, 2.1–2.6x bigger than
  one-shot; after, within 10%. Speed rows did not change.
- **Benchmark evaluation order (not the library):** `Array(wire.prefix(send(into: &wire)))` reads `wire`
  before the argument mutates it, so `prefix` saw the old, empty array (the copy-on-write made by the
  `inout` access).
- **Swift 6.4 issues met:** (1) SILGen crash on a typed-throws closure returning a tuple passed to
  `Array.withUnsafeMutableBytes` ("unsupported collection upcast kind"; with other result types the same
  code compiles and throws the wrong error: report 25 in `~/Downloads/swift-bugs`); (2) a `~Copyable` struct `init`
  that reads a `let` before `UniqueArray` fields are initialized: `-O` emits deallocs of uninitialized fields
  (release-only crash; not reduced); (3) `SIMD16<UInt16>(truncatingIfNeeded:)` is not inlined; (4) indexing
  an `InlineArray` field of a struct value copies the whole array per access (take `.span` once: DEFLATE L1
  x-ray 153 → 55 ms); (5) loops of `Int16` stores and `MutableSpan.update(repeating:)` compile scalar
  (explicit `SIMD8` stores); (6) variadic `min(a, b, c, …)` allocates an array per call; (7) default
  cross-module optimization inlined `BrotliEncoder`'s deinit into clients and referenced an internal type's
  metadata (link error; `@usableFromInline` on the type).

## Current: Bytes against the alternatives (same harness, same run; baseline `modern`)

The times below were first taken on a loaded machine (see the 2026-11-09 section). Re-run alone, `modern`
against `safe-final`: instruction counts identical (268 rows, none beyond −0.8%), wall times a median
change of 0.0% (single rows ±18%, run-to-run noise), allocation thresholds pass.

| Workload | Bytes | Comparator | |
|---|---|---|---|
| Zip central directory, 2,000 entries (~170 KB) | **11 µs**, 301 K instr | original `ByteReader`: 17 µs, 259 K instr | 1.5x faster |
| | fixed-size-record style: **7.8 µs**, 199 K instr | hand-written `RawSpan.load` offsets: 16 µs, 317 K instr | 2x faster |
| Bit fields, 8 fields of 1–32 bits per record, 128 KB | **40 µs**, 706 K instr | 64-bit refill-buffer reader: 332 µs, 8,180 K instr | 8x faster |
| Find a 4-byte signature 64 KB back (zip EOCD worst case) | **2.0 µs**, 50 K instr | `RawSpan.load` per offset: 33 µs, 787 K instr | 16x faster |
| 256 K big-endian `UInt32`s | 21 µs, 200 K instr | `RawSpan.load` per value: 21 µs, 201 K instr | equal (all vectorize) |
| 349 K big-endian 24-bit values (`Byte3`), `read(_:_:into:)` | 22 µs, 267 K instr | — | NEON `tbl` unpacking |

Field-by-field parsing uses more instructions than at v3 (301 against 263 K) because one `assume` was
dropped so that loops of reads vectorize (see "Making loops of single reads vectorize"), and the checked
`extracting` added 3% (see "Safe constructs"); wall time is unchanged.

No benchmark allocates, apart from the output array in the bulk ones and one `for`-`in` shape (below).

## 2026-11-12: the optimized build adopts the portable iterator path; all four builds (baselines `cmp-old-*`, `cmp-optimized-*`, `cmp-portable-*`, `cmp-portable-no-c-*`)

Each of `GroupShuffle`'s paths was tried in the optimized build against the NEON `Shuffle`, in alternating
runs of a copy of the code with each (three rounds, against the working code just before the change; the
four-build table below compares with the last commit, so its percentages differ a little):

| Path | With `GroupShuffle` instead of NEON | Verdict |
|---|---|---|
| Iterators (`for`-`in` over `values(of:)`; `_forEach(…, staged: false)`), `Byte5`–`Byte7` | −22 to −32% time, both in cache and from memory (+21–25% instructions) | **Adopted** |
| … `Byte3` (NEON had used the plain `ld3` loop) | −43 to −44% time, −18% instructions | **Adopted** |
| `forEach` with a body (staged), `Byte5`–`Byte7` | +0 to +12% time, +60–100% instructions | NEON kept |
| Bulk reads `read(_:_:into:)` | level (previous section) | NEON kept |
| Generating writes | 1.25–2x slower (previous section) | NEON kept |

An iterator's body only stores each value into its buffer, so there's nothing for the vector to be
pulled apart for: a vector of two values (four for 3 bytes) per load, one single-register `tbl`, against a
64-byte step of four-register `tbl`s (4 micro-ops each). `GroupShuffle.isPreferredForIteration(staged:)`
makes the choice; `staged` is a constant at each call site, so it folds.

Then all four builds, two alternating rounds of the full suite (old code from the last commit, the
optimized build, `portable`, `portable-no-c`); times in µs, the mean of the rounds:

| Workload | Old | Optimized | Portable | Portable, no C |
|---|---|---|---|---|
| `for`-`in` `Byte3`, 4 MB (portable builds before: 284, 290) | 294 | **160** | 163 | 158 |
| `for`-`in` `Byte5` / `Byte6` / `Byte7` | 258 / 213 / 185 | **186 / 157 / 136** | 186 / 155 / 135 | 186 / 157 / 135 |
| Bulk read `Byte3` / `Byte5` / `Byte7` | 83 / 99 / 81 | 88 / 99 / 81 | 89 / 92 / 82 | 88 / 100 / 81 |
| `forEach` summing `Byte5` / `Byte6` / `Byte7` | 192 / 159 / 137 | 196 / 161 / 137 | 193 / 162 / 135 | 190 / 161 / 136 |
| Generating write `Byte3` / `Byte6` | 96 / 147 | 97 / 146 | 189 / 200 | 189 / 198 |
| CRC-32, 256 KB (`checksum`) | 471 | 470 | 3,874 | 3,900 |
| CRC-32 tables, 256 KB / 64 B | 14,000 / 9,564 | **3,864 / 8,272** | 3,879 / 8,333 | 3,856 / 8,393 |

Over all 337 rows (geometric mean of time): optimized against old **0.988**; portable against optimized
1.020, portable-no-c 1.023; within 10% of the optimized build: 321 and 319 rows. The rest are the
odd-width generating writes (1.25–2x), CRC-32 against `pmull` (8.2–8.3x), the MAC reference `forEach`
(1.12–1.14x), and 32-core memory rows within the machine's two timing levels.

The optimized build's instruction counts match the old code's except the CRC tables (−41% at 256 KB,
−31.5% at 64 B), `for`-`in` over `Byte3` (−18%), and `for`-`in` over `Byte5`–`Byte7` (+21–25%, and 26–28%
faster in the table above). Rows slower in both rounds were rerun three more times, alternating: most were
noise, but "Runs: 3-/4-byte elements, per-element writes" (+11–15%) and the 3–32-byte back-references at
distance 2 and 4 (+1–2 µs) stayed slower with identical instruction counts. The per-element writes'
function is the same 132 instructions of machine code in both benchmark binaries, but starts 196 bytes
earlier in the new one (the inlined code laid out before it changed size), so its loops sit at different
offsets within 64-byte blocks: a layout effect in the benchmark executable, not a change in the code Bytes
generates. Tests (129, 128 in the portable builds), warnings (none), and the zero-allocation thresholds
pass in all three builds.

## 2026-11-12: fast portable builds (baselines `final-old-*`, `final-optimized-*`, `final-portable-*`, `final-portable-no-c-*`)

The `portable` and `portable-no-c` builds (previous section) made as fast as possible without CPU-specific
code: no NEON, no `asm`, nothing that checks the architecture. Two changes cover nearly all of the gap.

**Odd-width groups (3, 5, 6, 7 bytes): `GroupShuffle`**, portable Swift, used wherever `tbl` isn't a
single instruction (the NEON `Shuffle` stays for the optimized build). A 16-byte vector holds whole
values in lanes (four 32-bit lanes for 3 bytes, two 64-bit lanes for 5–7); unpacking loads the 12, 10, 12,
or 14 bytes they take and builds the lanes with `SIMD16(v[k], …)` picks at constant `k`, which LLVM turns
into one shuffle: a single-register `tbl` on ARM64 (1 micro-op against the NEON path's 4-register `tbl`'s
4), `pshufb` on x86-64 macOS. Reads are 1 load, 1 shuffle, 1 store per 16 lane bytes. Two traps (LLVM
seeing too much) and a threshold:

- Writes that built each vector from the caller's computed values and then shuffled got merged into one
  byte insert per byte (40 per `Byte3` vector), slower than the plain loop. Values now go through a
  512-byte stack buffer (`withUnsafeTemporaryAllocation`, no allocation): a plain loop computes them (it
  vectorizes the caller's closure), then lanes are loaded back, shuffled, and stored 16 bytes at a time
  (each store overwrites the previous one's spare bytes, and the last stays within the run).
- `forEach` that handed the caller's body each value from the vector kept the body scalar: 2x slower than
  the plain loop when summing. It now unpacks a chunk into the same kind of buffer and runs the body over
  it, so the body vectorizes. Iterators (`for`-`in`), whose body only stores values into their own buffer,
  keep the direct form (`_forEach(…, staged: false)`).
- Staging only pays for a full buffer (128 values of 3 bytes, 64 of 5–7): runs of 1–62 `Byte3`s took 37%
  more instructions staged, and stay on the plain loops, which have code of their own (sharing it with a
  run-time start cost 20 instructions per call).

**CRC-32 tables: braided (zlib's method).** Slicing-by-8 is a latency chain: each word's 8 lookups wait for
the previous word's. Five CRCs now run over interleaved 8-byte words, each jumping 40 bytes per step with
tables that advance over the others' words, combined in the last block (126 instructions per 40 bytes,
45 of them loads). The lookups had a bounds check each; 256-entry spans lost them in one loop and not the
other, and stating the counts made the braided loop spill and check again (126 to 293 instructions), so
the tables are pointers into the borrowed array, with that reasoning in `CRC32._Tables`. This is also the
`CRC-32 tables` benchmark of the optimized build.

Times in µs, two interleaved rounds (old code, new optimized, portable, portable-no-c, twice):

| Workload | Optimized | Portable, before → now | No C, before → now |
|---|---|---|---|
| Bulk read `read(_:_:into:)`, `Byte3`, 4 MB | 87 | 8,485 → **88** | 222 → **88** |
| … `Byte5` / `Byte6` / `Byte7` | 98 / 84 / 82 | 10,500 / 8,371 / 7,291 → **99 / 88 / 81** | 202 / 165 / 139 → **99 / 88 / 81** |
| Bulk BE24 | 22.5 | 2,090 → **22** | 54.5 → **23** |
| `forEach(Byte6.self, .bigEndian)`, 4 MB | 154 | 7,570 → **160** | 169 → **162** |
| `forEach` summing `Byte5` / `Byte6` / `Byte7`, 4 MB | 193 / 161 / 137 | 9,535 / 7,742 / 6,931 → **200 / 165 / 139** | 202 / 171 / 146 → **194 / 162 / 139** |
| `for`-`in` `Byte5` / `Byte6` / `Byte7`, 4 MB | 255 / 205 / 185 | 9,536 / 7,809 / 6,718 → **188 / 155 / 137** | 282 / 235 / 203 → **186 / 157 / 135** |
| Generating write, `Byte3`, 4 MB | 97 | 6,699 → **189** | 204 → **189** |
| … `Byte5` / `Byte6` / `Byte7` | 177 / 148 / 136 | 7,072 / 5,982 / 7,209 → **247 / 208 / 174** | 272 / 227 / 197 → **252 / 208 / 170** |
| CRC-32, 256 KB | 466 (`pmull`) | 14,000 → **3,849** | 14,000 → **3,888** |
| CRC-32 tables, 64 B (×524 K) | 8,342 | 9,417 → **8,315** | 9,532 → **8,254** |

Over all 337 rows (geometric mean of the time against the new optimized build): portable 1.59 → **1.009**,
portable-no-c 1.055 → **1.016**; within 10% of optimized: 292 → **323** and 307 → **322** rows. The rest:
odd-width generating writes (1.25–2x: the stage through memory, and the vectorized loop building values
from 64-bit indices, against the NEON path's lanes), CRC-32 against `pmull` (8.3x, from 30x), and a few
32-core rows within the machine's bimodal memory timing (below). `for`-`in` over 5–7 bytes is now faster
than the optimized build's, and summing `forEach` matches it. (The section above then adopted the portable
path for the optimized build's iterators; staged `forEach` stayed on NEON.)

Not regressed: the optimized build's instruction counts match the old code's in every row but the CRC
tables (−41% at 256 KB, −31% at 64 B); its times average 1.005x the old code's. Five rows were slower in
both rounds; the large ones were 32-core and single-core memory writes that switch between two levels
(~2,250 and ~2,760 µs, also in unchanged code like `memset`), and three more alternating runs of each put
old and new within 1%. All three builds pass their tests (new ones: runs written between guard bytes,
`forEach` stopped mid-chunk), build without warnings, and pass the zero-allocation thresholds.

## 2026-11-12: the three builds (baselines `optimized-*`, `portable-*`, `portable-no-c-*`)

Bytes builds three ways, selected by package traits and run with `./bench BUILD [benchmark args]` (each
build has its own build directory):

- `optimized` (default traits `NEONShuffle`, `HardwareCRC`): CBytesNEON's `tbl` lookups and CBytesCRC's
  `pmull`/`crc32` instructions.
- `portable` (`--traits Portable`): both C modules, with `BYTES_PORTABLE` defined so their headers compile
  the fallbacks other CPUs get, and `CRC32` uses its table path. The Swift targets get `-Xcc
  -DBYTES_PORTABLE` too: a module inlining Bytes' code compiles the headers' `static inline` functions
  itself.
- `portable-no-c` (`--disable-default-traits`): no C modules, so the Swift fallbacks are used throughout.

Checked: the benchmark plugin honors the traits (`pmull` and `crc32` counts 32 and 4 in the optimized
benchmark binary, 0 in the others); tests pass in all three (126 in the portable builds: the folding
constants test is hardware-only); no warnings.

Two interleaved rounds (optimized, portable, no-C, twice), 179 benchmarks without the allocation-only
ones. Times are the mean of the two rounds' medians, in µs. 291 of 337 rows are within 10% of optimized for
`portable`, 301 for `portable-no-c`. The rest:

| Workload | Optimized | Portable | Portable, no C |
|---|---|---|---|
| Bulk read `read(_:_:into:)`, `Byte3`, 4 MB in cache | 77 | 8,485 (110x) | 222 (2.9x) |
| … `Byte5` | 93 | 10,500 (113x) | 202 (2.2x) |
| … `Byte5`, 512 MB from memory | 13,000 | 1,318,500 (101x) | 26,000 (2.0x) |
| Bulk BE24 (`read(_:_:into:)`) | 21 | 2,090 (100x) | 55 (2.6x) |
| Generating write, `Byte3`, 4 MB | 97 | 6,699 (69x) | 204 (2.1x) |
| … `Byte5` / `Byte7`, 4 MB | 178 / 136 | 7,072 / 7,209 (40x / 53x) | 272 / 197 (1.5x) |
| `forEach`/`for`-`in` over `Byte5`–`Byte7`, 4 MB | 155–248 | 6,700–9,500 (37–51x) | 168–282 (1.1x) |
| `Byte5`–`Byte7` reads, 512 MB, 32 cores | 2,323–2,333 | 35,000–49,000 (15–21x) | 2,309–2,322 (1.0x) |
| CRC-32, 256 KB | 466 | 14,000 (30x) | 14,000 (30x) |
| Runs: 3- and 4-byte elements, per-element writes | 5.9 / 8.1 | 6.9 / 9.2 (1.17x / 1.14x) | 7.1 / 9.5 (1.20x / 1.18x) |

Instruction counts agree (bulk BE24: 267 K, 42 M, 900 K), so these aren't timing noise.

What it shows:
- Without the C modules, the odd-width group paths lose 1.1–2.9x on one core and nothing when memory-bound
  on all cores: that is what the `NEONShuffle` trait buys.
- The C modules' portable fallback is a disaster: 37–113x slower than optimized on one core (15–21x on all
  cores, from memory), and 15–54x slower than not having the C module at all. Each lookup copies its 48- or
  64-byte table to the stack and gathers lane by lane (`bytes_table_portable`), and the pack/unpack steps do
  3–4 lookups per 64 bytes: the bulk `Byte3` read loop in the portable binary is 868 instructions per
  64-byte step (64 lane extracts, 81 byte loads, 60 lane inserts, 77 stores, 63 branches), about 200 per
  lookup, where NEON uses one `tbl`. On other CPUs with default traits, Bytes would take the shuffle paths with these
  fallbacks. They should be taken only where lookups are single instructions (as
  `ByteLanes.isLookupVectorized` already reports), and the plain Swift loops used elsewhere. Fixed in the
  next section, which also replaces the plain loops with portable shuffles.
- The table CRC is 30x slower than the folded hardware one at 256 KB, matching the `CRC-32 tables`
  benchmark (14 ms in all three builds).

## 2026-11-10: conveniences, lane shuffles for a decoder, cheaper array builders (baselines `conv-old-*` → `conv-new-*`, `builder-ab`)

New API (proposals 10–14 and parts of 16–17; `Tests/BytesTests/FieldHelperTests.swift`,
`LaneShuffleTests.swift`):

- **Flags and fields:** `read(Bool.self)`, `peek(Bool.self)`, `write(_: Bool)`, `BitBuffer.read(Bool.self)`;
  `readSigned(_:_:as:)`, `readSigned(bitCount:)` (and on `BitBuffer`), `signedBits(_:as:)`,
  `Bits.signedValue`; `bits(from:upTo:)` (unchecked), `keepingLowBits(_:)`, `lowBitMask(_:)`;
  `matches(_:mask:)` on integers, `Bits`, and groups, and `expect(_:mask:)`; `Bits(rawBitsOf:)`.
- **Records and errors:** `forEachRecord(tag:length:_:_:)` (all or nothing per record, no closure inside, so
  the cursor stays in registers); `located(_:)` and `LocatedBytesError`.
- **Small ones:** `readRemainingBytes()`, `CRC32.checksum(_:continuing:)`, `RawSpan.hasPrefix(_:)`,
  `Byte16.vector`/`Byte16(_: SIMD16)`, `[UInt8].append(copying:)`, `String(utf8Capacity:writing:)` (a
  non-throwing overload too: 10 instructions per call cheaper for bodies that can't fail).
- **Lanes, for Base64's decoder:** `ByteLanes.deinterleave` of four vectors (8 `uzp`s, as `ld4`),
  `interleave` of three (3 `tbl`s, as `st3`), `lookup(in:keepingOutOfRange:)` (`tbx`) for 16-, 48-, and
  64-byte tables, a 16-byte `lookup(in:)`, and a 128-byte one.
- **`BytesWriter.position` and `rewind(to:)`**, for all-or-nothing writes (the decoder's failures).
- **Docs:** "Fields that fill a byte: read the `Byte`, then take it apart" (`WritingParsers.md`), and the
  examples use the new forms.

Every new helper was checked against the code it replaces (`@inline(never)` pairs in a probe package,
instructions per function): the pairs merged into one function (`read(Bool.self)`, both signed reads,
`signedValue`, `readRemainingBytes`, `Byte16.vector`, `append(copying:)`) or the new form was shorter:
`keepingLowBits` 6 against 8, `bits(from:upTo:)` 5 against 8 (and 23 for the checked subscript),
`CRC32.checksum(_:continuing:)` 6 against 12, `matches` 8 against 10, `hasPrefix` 14 against 34,
`forEachRecord` 64 against 80. `located` in a `catch` adds 13 instructions to the function, all on the
error path.

Inside Bytes, the masks in `write(repeating:byteCount:count:)`, the run pattern, and `LEB128.maxValue` use
`keepingLowBits`/`lowBitMask` (runs of 3- and 4-byte elements −2.0 to −2.6% instructions; the rest
unchanged), and HuffmanTable's root lookup uses `bits(from:upTo:)` (same 138 instructions). Not
`write(_:bitCount:)`: with a run-time bit count, a loop of those writes grew from 146 to 169 instructions
(LLVM split the function's paths differently), so it keeps the explicit mask.

The comparators now use the new API where Bytes code would (`readSection`, `forEachRecord`,
`readSigned`, `[bit: 0]`):

| Benchmark | Instructions | Time (rounds 1 / 2) |
|---|---|---|
| Fields: Bytes | 300.6 → 284.6 K (−5.3%) | −5.2% / −6.0% |
| Fields: Bytes, position and rewind / in `atomically` | −5.2% / −5.3% | −3 to −8% |
| Fields: fixed-size records | unchanged (198.6 K) | within noise |
| Runs, back-references, other fields rows | within ±0.3% | within noise |

**Array builders.** The standard library's `[UInt8](capacity:initializingWith:)` (and
`init(unsafeUninitializedCapacity:)`) allocate through an unspecialized function: about 500 instructions
and 27 ns more per array than `reserveCapacity` then `append(addingCapacity:)`, at 40 bytes and at 1 KB
alike (a standalone driver). `[UInt8](byteCapacity:writing:)` now reserves and appends, and
`[UInt8](copying:)` uses `Array(UnsafeRawBufferPointer)`:

| Benchmark (`builder-ab`, `old5` against now) | Instructions |
|---|---|
| Array builder: 1,000 38-byte arrays, `[UInt8](byteCapacity:writing:)` | 1,696 → 1,228 K (−27.6%) |
| …closure not annotated | 1,748 → 1,228 K (−29.8%): annotating no longer matters |
| …`[UInt8](capacity:)` + `withBytesWriter` (the old form, unchanged) | 1,696 K |

`[UInt8](copying:)` had been copying through `init(unsafeUninitializedCapacity:)`: once MQTT's copying
benchmark used it, it ran 17.5% more instructions (about 590 per packet) until the change above.

**Harness.** The bandwidth and write benchmarks no longer time inside `scaledIterations`: they report the
framework's throughput (iterations per second); bandwidth is that times the bytes per iteration in the
name.

## 2026-11-09: runs, copies from a reader, short copies, minimal LEB128 (baseline `runs-copies-1`)

The four highest-value proposals from `Proposals/INDEX.md` (1, 2, 3, 5), implemented:

- `write(_: RawSpan)` copies 33–64 bytes inline (four overlapping 16-byte moves) instead of calling
  `memmove`.
- `write(repeating:count:)` for a `Byte` or any `ByteGroup`, and `write(repeating:byteCount:count:)` for a
  1–8-byte element whose size is known only at run time. Capacity is checked once; the element is repeated
  across 16 bytes in whole copies and stored 16 bytes at a time (`stp`); byte runs over 256 call `memset`.
- `write(from: &reader, byteCount:allowingOverrun:)`: LZ4's literal copy. With room in both cursors, 16-byte
  steps (one `ldr q`/`str q` for up to 16 bytes, a 5-instruction loop) that may overwrite up to 15 bytes
  after the copy; otherwise exact.
- `requiringMinimal:` on `read(LEB128.self…)`, `read(bytesPrefixedBy: LEB128.self…)`, and
  `read(sectionPrefixedBy: LEB128.self…)`: one compare in the out-of-line multi-byte loop (a last byte of
  zero after others is padding).

Measured by `Benchmarks/BytesBenchmarks/RunsAndCopies.swift`: each new form next to the code it replaces,
in the same run, filling or reading 64 KB (values below are per 64 KB; widths and sizes are run-time
values). All allocate nothing (thresholds recorded).

| Workload (64 KB) | New | Before (same run) | Change |
|---|---|---|---|
| Runs of 3-byte elements, 1–62 each (QOI RGB) | 129 K instr, 6.3 µs | one 8-byte overrun store per element: 174 K, 8.6 µs | −26% instr, −28% time |
| Runs of 4-byte elements, 1–62 each (QOI RGBA) | 89 K, 4.2 µs | 150 K, 7.5 µs | −41%, −44% |
| Runs of `Byte3`, 1–62 each (width known) | 93 K, 4.6 µs | generating `write(Byte3.self, count:)`: 100 K, 5.3 µs | −7%, −14% |
| Byte runs, 8 / 40 / 1,000 each | 304 K, 10 µs / 71 K, 2.7 µs / 8.6 K, 1.3 µs | generating write: 304 K, 17 µs / 81 K, 6.3 µs / 8.1 K, 1.3 µs | time −41% / −57% / equal (both `memset`) |
| Literals of 0–15 bytes (~8,700 copies) | 257 K, 10 µs (30 instr each) | `write(reader.read(byteCount:))`: 474 K, 18 µs (54 each) | −46%, −44% |
| Literals of 16–64 bytes (~1,600) | 67 K, 4.1 µs | 101 K, 5.2 µs | −34%, −21% |
| 40-byte span copies (1,638) | 110 K, 2.8 ns each | `memmove`: 127 K, 4.3 ns; two writes ≤ 32: 173 K, 4.1 ns | −13% instr, −34% time |
| 48-byte | 92 K, 2.9 ns | `memmove`: 111 K, 4.7 ns; split: 144 K, 4.2 ns | −17%, −38% |
| 63-byte | 70 K, 3.1 ns | `memmove`: 118 K, 7.3 ns; split: 111 K, 4.0 ns | −41%, −57% |
| 64-byte | 69 K, 3.1 ns | `memmove`: 76 K, 3.0 ns | equal (an aligned size `memmove` handles well) |
| LEB128, 1–4 bytes (~35 K values), `requiringMinimal: true` | 2,273 K, 103 µs | read, then compare with `byteCount(of:)` (MQTT's check): 2,396 K, 111 µs | −5%; +4% over an unchecked read (2,185 K) |

In the consumers (interleaved runs of the old and new trees, baselines `ab-old-*`/`ab-new-*` in each):
LZ4 −26% instructions and −42% time (`swift-help.lz4`), QOI `tricolor.qoi` −77% and −70%, Base64's 40–47-byte
inputs −18% and −18% (after its `writeShort` workaround, now removed), MQTT's PUBLISH encoding −10% and −13%
(its 64-byte payloads were `memmove`d), MQTT parsing −1.6 to −2.6% instructions. See each package's RESULTS.md.

### Follow-ups: short-distance back-references, a cheaper pattern (baselines `fu3-old-*` → `fu3-new-*`)

- **`copy(fromDistance:count:)` for distances 2–7** is now a run of the last `distance` bytes: one load,
  then the run fill's 16-byte stores (libdeflate does the same). It copied a byte at a time, each byte
  waiting on one just stored. The overrun form falls back to it for distances under 8, so DEFLATE and LZ4
  matches use it too.
- **The pattern** for a 1–8-byte element is two multiplies: the element times a constant with a 1 at
  each copy's first bit gives the low 8 bytes, and the element rotated by `8 % period` bytes gives the
  high 8 bytes. One `switch` gives the constant, rotation, and step. It compiles to a branch tree, not a
  table, which is still cheaper than doubling a 128-bit value (16 instructions per doubling).

Interleaved runs of the tree before these changes and after, two rounds; instructions are exact minimums,
times from round 2:

| Workload | Instructions | Time |
|---|---|---|
| Back-references 2–7 bytes back, 3–258 bytes each (~490 per 64 KB) | −69 to −77% | −80 to −94% |
| …3–32 bytes each (~3,600) | −2 to −21% | −36 to −59% |
| Back-references 1 back (`memset`, unchanged) and 8 back (control) | +1 to +21%: a constant ~1.3 K difference between the two benchmark binaries, plus noise on 34 K | ±3% |
| Runs of 3- / 4-byte elements, 1–62 each | −20% / −15% | within noise: the fill is store-bound |
| NativeZip: inflate 32 MB of pixel runs (new fixture) | −38% (227 → 141 M) | 18 → 9.2 ms (−49%), level with zlib (9.8 ms) |
| NativeZip: inflate 32 MB text, 2,000 small files | +0.0%, +0.1% | unchanged |
| QOI `tricolor.qoi` (run fills of 3-byte pixels) | 1.52 → 1.32 M (−13%) | within the run's drift |
| LZ4 | ±0.7% | noise |

Two things that went wrong first, both fixed:

- **Inlined, the short-distance fill slowed the common case.** It made NativeZip's `decodeSymbols` loop
  743 → 853 instructions and its text and small-file inflates +12–14% instructions, where almost every
  match is 8 or more bytes back. Now it's out of line (`_copyRepeating`, static, taking values, like the
  other slow paths), and the loop is 722 instructions (743 before any of this): the old byte loop moved
  out too.
- **Distance 1 through that function** (`memset` for more than 64 bytes, the fill below) cost 21% more
  on long runs through the extra call, and short runs gained nothing. It's back to the inline `memset` it
  was.

The run benchmarks first measured the new path and its reference in one function behind a run-time flag.
Changing the new path moved the reference's register allocation (the `Byte3` generating write 70 → 102 K
instructions, unchanged source), so each is now its own `@inline(never)` function. Allocation thresholds
for the back-reference workloads: 0.

## 2026-11-09: inline span writes, array builders, one-check prefixed sections (baselines `bcd2-old-*` → `bcd2-new-*`)

- **`write(_: RawSpan)` is `@inline(__always)`**, with copies over 64 bytes in an out-of-line `_copyLong`
  (`memmove`). It was `@inlinable` and stayed a call: MQTT's encoder made three per packet, Base64 two
  per input, and both LZ4 ports one per literal run.
- **`[UInt8](byteCapacity:writing:)` and `append(byteCapacity:writing:)`**: one closure instead of
  `[UInt8](capacity:)` plus `withBytesWriter`. Generic over the error type. **Annotate the closure in hot
  code** (`{ (writer) throws(BytesError) in … }`): unannotated, Swift 6.4 infers `throws(any Error)`, and
  that closure wasn't inlined. The writer went to it through memory with its unaligned slow paths, for
  +3% here. A `BytesError`-only overload doesn't help: the unannotated closure still infers `any Error`,
  which then doesn't convert.
- **`read(bytesPrefixedBy:)` checks the length once** and builds the span unchecked. Before, it checked
  in `peek`, in its own guard, and again in `read(byteCount:)`'s checked `extracting`. The LEB128 form
  likewise. New: **`readSectionIfComplete(prefixedBy:_:)`**, which returns `nil` without consuming when
  the section isn't all there, for tolerant parsers (zip extra fields) without `try?`.

Same-run comparisons in Bytes' benchmarks (`BuildersAndSections.swift`; exact instruction counts, times from
round 2):

| Workload | Instructions | Time |
|---|---|---|
| 1,000 38-byte arrays: builder, closure annotated | 1,695,567 (same as the nested form, 1,695,589) | 66 µs (nested: 64) |
| …closure not annotated | 1,747,460 (+3%) | 72 µs |
| 64 KB of prefixed sections: `read(sectionPrefixedBy:)` | 96,559 → 74,207 (−23%); now below the hand-written form (81,585) | within noise |
| …`readSectionIfComplete` | 70,362 (−14% against hand-written) | within noise |
| Span copies of 24–64 bytes (`write(_: RawSpan)`) | −33 to −36% | −20 to −34% |
| Literal copies of 0–15 bytes, overrun form | −3% | −12 to −14% |

In the packages (old and new trees interleaved, two rounds): MQTT encoding −3.0% instructions and −8 to
−11% time, parsing −2.2 to −3.2% instructions. Base64 40–47 B: −13% instructions, −14 to −18% time. LZ4
(Bytes): −4.4%, and its exact-copy variant −21%. The `ParserSpan` LZ4 port: −15.6% instructions, −7 to
−11% time, from its output side (Bytes' writer) alone. Zip directory (Bytes): −0.7%. NativeZip's central
directory with `readSectionIfComplete`: +0.2% instructions, +1.7% time, against −14% in the micro-benchmark,
so it's neutral there at best. Code size: `MQTTPublish.write(to:)` 364 → 427 instructions, `writeBody`
127 → 294, NativeZip's `decodeSymbols` unchanged (769).

## 2026-11-09: `position`/`rewind(to:)`, and cursors at an offset (baselines `pos-fields-*`)

Proposals 7 and 8:

- `reader.position` (a `BytesReader.Position`: byte and bit offset) and `rewind(to:)`, which can't fail
  and doesn't throw: two stores and a precondition that the position isn't ahead of the cursor (which keeps
  the invariant `_assumeInvariant` states). It replaces `let start = byteOffset … try! seek(toByteOffset:
  start)` rollbacks, and `atomically { }` where its closure isn't inlined or can't return the result.
- `BytesReader(span, atByteOffset:)` (any integer type: zip's `UInt64` offsets without `Int(clamping:)`),
  `BytesReader(span, atBitPosition:)`, `BitBuffer(span, atBitPosition:bitOrder:)`, and
  `BytesWriter(&bytes, atByteOffset:)` for a buffer passed `inout` with a prefix already written (no
  `_mutatingExtracting(...)` plus `skip` at the call site). All `@inline(__always)`: the writer's
  initializer, only `@inlinable` at first, was called out of line from NativeZip's `decodeSymbols` and grew
  it from 789 to 891 instructions; inlined, it's 769.

All-or-nothing entries in the 2,000-entry zip directory (field by field, same run; exact instruction counts):

| Each entry… | Instructions | Time |
|---|---|---|
| not all or nothing (`Fields: Bytes`) | 300,588 | 10–11 µs |
| in `atomically`, calling an `@inline(__always)` function with the body | 300,588 (free: the closure is inlined) | 10–11 µs |
| in `atomically`, the body written in the closure | 452,574 (+51%) | 16–17 µs |
| between `position` and `rewind(to:)` | 306,591 (+2%: 3 per entry) | 11 µs |

So `atomically` costs nothing or half again depending on how the closure is written, and `rewind` costs a
steady 3 instructions per entry. Its documentation now says so. In the packages (interleaved runs,
`pos-old-*` → `pos-new-*`): MQTT's 5 rollbacks lose their out-of-line `seek` calls and
`swift_unexpectedError` paths (parsing −0.4 to −1.1% instructions); NativeZip's 5 seek-after-create sites
and 3 inflater cursors (raster inflate −1.2% instructions and time, the rest within ±0.3%). Details in
their RESULTS.md files.

## Verification, 2026-11-09 (baseline `modern`)

A full run after the renames, the formatting pass, and the `ByteLanes` additions. Other agents were
building and benchmarking on the machine at the time (load average ~10), so times are not comparable.
Instruction counts are, and they're what this check uses. (The `modern` baseline was later re-run alone:
see the top.)

- **Instructions are unchanged from `safe-final` in every benchmark.** Of 280 rows, none differs by 1% or
  more, except two 32-core rows at +1.3% and +1.5%, which are scheduling noise. Wall times are 5–15%
  slower across the board, including the references (raw SIMD read and store, `RawSpan.load`), and with
  equal instruction counts. That's the load, not the code.
- **The `literals3` numbers don't reproduce at HEAD, but the parser didn't change.** That baseline
  recorded 292 K for "Fields: Bytes", 197 K for the fixed-size records, and 48 K for the search, against
  301, 199, and 50 K now. The comparators that don't use Bytes moved by the same 1–2 K (315 → 317,
  257 → 259).
  - Commit `fa86687`, the literal fix, built from a clean export and run back to back with HEAD, gives
    292 / 197 / 315 / 257 / 48 K again, so both measurements are deterministic.
  - Yet `parseWithBytes` is byte-for-byte the same machine code in both binaries (`objdump`, addresses
    normalized). The signature is still the folded `mov`/`movk` constant with no `swift_once`, so the
    literal fix holds.
  - The difference is outside the measured function: the benchmark binary around it, or the process-wide
    instruction counter. It isn't a library regression.
  - The "−3% against `safe-final`" in "Integer literals" is therefore a property of that build of the
    benchmark binary, not something the literal change does to the parser.
- **Allocations:** `thresholds check --filter 'Allocations:.*'` passes (EQUAL) with the `NEONShuffle`
  trait on, and with it off (`--disable-default-traits`, checked by the absence of `tbl` in the rebuilt
  bulk-read loops).
- **Vectorization**, checked with `Tools/loops` on the benchmark binary and on probes:
  - `forEach` over every byte group:
    - `Byte2`, `Byte4`, `Byte8`: `rev*.16b` + `add` with `ldp q`.
    - `Byte3`: `ld3.16b`.
    - `Byte5`–`Byte7`: NEON `tbl` unpacking.
    - `Byte9`–`Byte15`: `rev64.16b`/`usra.2d`.
  - `forEach` over every bit width: `Bits<3>` with `ld3.16b`, `Bits<5>`–`Bits<7>` from 64-bit blocks.
  - Bulk `read(_:_:into:)` of `Byte3` and `Byte5`–`Byte7`: an innermost loop of 4 `tbl.16b` with `ldp`/`stp`,
    with no lane moves.
  - `lastByteOffset(of:)`: 12 instructions with 2 `cmeq.16b`, `and.16b`, and `umaxv.16b`.
  - `ByteLanes.lookup(in:)` and `deinterleave`: `tbl.16b`. `interleave`: `zip1`/`zip2` plus an `st2.4h`
    store, with no lane moves.
  - `CRC32._fold`: 8 `pmull`, 8 `pmull2`, and 8 `eor3` per 128 bytes. The tail is `crc32x`.
  - Generating writes vectorize for `Byte2`, `Byte4`, `Byte`, `Nibble`, `Crumb`, and `Bit`.
    - `Byte3` and `Byte5`–`Byte7` use `tbl` packing, with a few lane inserts building the 32/64-bit lanes.
    - `Byte8`–`Byte16` writes are scalar, as recorded below.
- **`Byte16` `forEach` is reported `vector128` by `Tools/loops`, but its decode is scalar.**
  - The loop is `ldp x`, `rev` ×2, `fmov`/`mov.d` into vectors, then `add.2d`. Only the benchmark's sum
    is vectorized, fed one lane at a time.
  - `Tools/counters --mode simd_fp_unit_instructions` on a probe confirms it: 0 SIMD loads for `Byte16`,
    against 66 M `ldp q` for `Byte4` and 219 M (`ld3`) for `Byte3`, over the same 2 GB.
  - Its instruction count is the same as in `bandwidth2`, so this isn't new. The note under "Making loops
    of single reads vectorize" now says so.
- **A tooling note:** `Tools/loops --forbid` matches substrings, so `--forbid bl` also rejects `tbl`. Use
  `blr`, or check the `+calls` verdict.

## Allocation checks

Every workload that shouldn't allocate is registered a second time as `Allocations:<name>`. These count
only allocations (`mallocCountTotal`), for 10 iterations over 64 KB buffers. They cover:

- every read and write bandwidth workload: all widths, `for`-`in`, bulk/NEON, custom types, and zero-copy
  views;
- the field, bit-field, and search parsers;
- a section round trip: LEB128-prefixed sections, length-prefixed UTF-8, and LEB128 values.

`Thresholds/` holds a static p90 threshold for each (140 files):

```sh
# Fails (nonzero exit) if any workload allocates more than its threshold.
swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:.*'
# After adding a workload: record its threshold.
swift package --disable-sandbox --allow-writing-to-package-directory benchmark thresholds update --filter 'Allocations:.*'
```

The check passes with the `NEONShuffle` trait on and off (`--disable-default-traits`). A planted
`[UInt8]` allocation fails it ("WORSE than the defined thresholds", exit 1).

The names have no spaces or slashes: `thresholds update` writes them as `_` in the file name, but
`thresholds check` (benchmark 1.38.1) looks the file up by the unaltered name, so a name with a space
always fails, or, if other files are found, is silently not checked (ordo-one/benchmark#373).

**One allocation found:** `let reader = BytesReader(span); for byte in reader { … }` allocates once per loop, not
per byte. The cause is in the compiler (Swift 6.4.2, and `main` by inspection):

1. SILGen puts a `~Copyable` `let` in a box: `alloc_box ${ let Bytes }`, then a `begin_borrow [var_decl]`.
2. `Iterable` requires `@lifetime(borrow self)` on `makeBorrowingIterator()`. A `let` has no access scope,
   so `LifetimeDependenceInsertion` bases the iterator's `mark_dependence` on the box's borrow.
3. `AllocBoxToStack` has no case for a `mark_dependence` on the box, treats it as an escape, and leaves
   the box on the heap: 56 bytes, the 40-byte cursor and a header.

A `var` reader (its dependence is on a `begin_access`) or a `borrowing` parameter isn't boxed. A
`copy self` witness would avoid the dependence, but the protocol rejects it. The same `AllocBoxToStack` gap
is open as swiftlang/swift#93942 for `consuming` parameters; a report with a standalone reproducer and a
fix brief is ready to file.

The `let` form's threshold is 1, so a compiler fix shows up as an improvement.
`Allocations:Read:_for-in_Bytes_(UInt8),_var_reader` holds the workaround at 0.

## Against swift-binary-parsing (`../BinaryParsingComparison`, full write-up in its RESULTS.md)

Apple's `BinaryParsing` 0.0.4 on the same work, both directions: our zip and integer parsers ported to
`ParserSpan`, and its QOI and LZ4 example parsers ported to `Bytes`.

| Workload | Bytes | `ParserSpan` |
|---|---|---|
| Zip directory, field by field / fixed-size records | 11 / 7 µs | 23 / 13 µs |
| Big-endian `UInt32`s | equal (10 µs, vectorized) | equal |
| 24-bit values | 55 µs (`forEach` 48) | 158 µs |
| QOI, LZ4 (same algorithm) | within 5% either way | |

- **`ParserSpan`'s field reads cost more** for three reasons:
  - A trapping add for each advance, which its bounds check already makes redundant.
  - Per-site error locations, which give each failing read its own throw path: 2.6x the code, and the
    cursor spilled to the stack.
  - An out-of-line generic `sliceSpan(byteCount:)`.
- **Its odd widths** are a byte-by-byte loop; `Byte3` is two overlapping loads.
- **Its published examples** are 4–42x slower than either port: `Data` appends per pixel, and an `Array`
  per LZ4 match.

**Adopted:**
- `atomically { }` (all-or-nothing reads).
- `read(Int.self, as: Byte8.self, .littleEndian)` (throws instead of trapping when an untrusted value
  doesn't fit).
- `ByteGroup.signedInteger(_:as:)` (sign extension for odd widths).

**Learned:** cursors captured by closures that aren't inlined live in memory. That costs Bytes more than a
byte-only cursor, because each byte read then re-checks the bit offset and bit order. The README's caveat
covers it.

## Integer literals for byte groups

`let signature: Byte4 = 0x50_4B_03_04`: the literal's digits are the bytes in memory order, as a hex dump
shows them. In other words, the literal is the group's big-endian value. That's the one reading that
isn't ambiguous: the source shows the bytes in the order the file holds them, whatever byte order the
format uses for its numbers.

- **Width checks.** The literal type is the group's `Integer`, so a literal too wide is a compile error
  for `Byte2`, `Byte4`, `Byte8`, and `Byte16`. For odd widths it's a precondition, since their integers
  have spare bytes.
- **Leading zero bytes** are kept, because the width is fixed (`0x00_04_4D_51_54_54` as a `Byte6`).
- **Converted:** constants in NativeZip (signatures), MQTT (protocol name, `$share/`), the docs, and the
  benchmarks. Array literals still work.

The first version built the value with `init(bigEndian:)`, and `static let signature: Byte4 = 0x50_4B_01_02`
then cost **41% more instructions** parsing fixed-size zip records (281 vs 199 K).

- **Why:** with the array literal, the compiler evaluated the global's initializer at compile time, so
  each use was a `mov`/`movk` constant. With the integer literal, the global stayed lazily initialized: a
  `swift_once` check and a load on every use.
- **The cause:** `init(bigEndian:)` byte-swaps, and the compile-time evaluator can't fold a byte swap (an
  LLVM intrinsic). Swapping back to an interpolated precondition message didn't matter.
- **The fix:** the literal initializer reverses the bytes with shifts. Constant again, no `swift_once`.

Against `safe-final`: field parsing −3% instructions, fixed-size records −1%, signature search −4%
(baseline `literals3`). These didn't hold at HEAD, where the parser's machine code is unchanged: see
the 2026-11-09 section. NativeZip's parsing (computed-property signatures) was unaffected either way.

A `static let` built with a byte order still has the lazy-initialization cost. Checked:
`static let signature = Byte4(0x504B_0102, .bigEndian)` compiles to the `swift_once` check again. Write
constants as literals, or as computed properties.

## Group operations: `ByteGroup` operators, `forEach` with a byte order, and the table CRC

Superseded for the CRC (2026-11-12, "fast portable builds"): the table path is now braided, five
interleaved CRCs, 3.6x faster at 256 KB than the slicing-by-8 measured here. The group operators and
`forEach` with a byte order are unchanged.

The table-driven CRC (the portable path) was written with hand shifts and masks:
`tables[6][Int(word >> 8 & 0xFF)]`, eight times over. Rewritten with `Bytes` APIs:

```swift
reader.forEach(Byte8.self) { group in
    let bytes = group ^ Byte8(UInt64(state), .littleEndian)        // new: byte-wise `^` on groups
    state = 0
    for index in 0..<8 { state ^= tables[7 &- index][Int(bytes[index])] }   // byte subscript, no shifts
}
reader.forEach(Byte.self) { byte in state = state >> 8 ^ tables[0][Int(state[Byte.self, at: 0] ^ byte)] }
```

Benchmarks `CRC-32 tables, …`, 32 MB per iteration:

| Variant | 256 KB in cache | 64 B inputs |
|---|---|---|
| Original (shifts and masks, `[[UInt32]]`) | 336 M instructions, 14.0–15.0 ms | 364 M, 12.0–12.7 ms |
| **Bytes APIs, `[[UInt32]]`** (kept) | **180 M**, 14.1–14.4 ms | **219–223 M, 8.8–9.4 ms** |
| Bytes APIs, `InlineArray<8, InlineArray<256, UInt32>>` | 139 M, 15.3–15.7 ms | 167 M, 9.6–10.0 ms |
| Bytes APIs, split into halves (`lowHalf`/`highHalf`) | 235 M, 14.4 ms | 261 M, 11.1 ms |

- **The rewrite** halves the instructions (each byte becomes one `ubfx` and one indexed load). It's 27%
  faster on short inputs and equal on long ones. Long inputs are bound by the latency of the lookup
  chain, not by instructions.
- **`InlineArray` tables** remove the bounds checks (a byte index can't pass 255) and cut instructions
  further. They're still 7% slower: with one global table, each lookup is an `add` and then an
  `ldr [x, #offset]`, one more cycle on the latency chain.
  - With eight arrays, each table's base is a register, so a lookup is a single
    `ldr w, [table, index, lsl #2]`, and LLVM checks the arrays' bounds once, before the loop.
  - Padding the tables apart (1,056-byte stride) changed nothing, so cache conflicts aren't the cause.
- **Splitting into halves** puts the four state-independent lookups off the critical path. It cost
  instructions without gaining time.

**`forEach(T.self, byteOrder) { integer in … }`** is new, the loop counterpart of `read(T.self, byteOrder)`.
It's exactly as fast as converting in the body: identical instruction counts and times for `Byte2`,
`Byte3`, `Byte4`, `Byte6`, and `Byte8` (benchmarks `forEach(ByteN.self …), 4 MB`). It's sugar, and the
CRC's hardware tail uses it.

**`ByteGroup` gets `^ & | ~`** (and the compound forms), byte by byte in memory order. No byte order is
involved, so they can't be ambiguous the way integer literals or shifts on a group would be. That's why
there are no shifts on groups: "shift by a byte" depends on which end is first, and the byte subscript
and halves already say which byte is meant.

## `CRC32` (measured in NativeZip's benchmarks, against zlib's `crc32_z`)

| Input (32 MB per iteration) | `CRC32` | zlib | |
|---|---|---|---|
| 32 MB | 532 µs (63 GB/s), 10 M instructions | 888 µs (38 GB/s), 13 M | 1.7x |
| 256 KB, in cache | 460 µs | 833 µs | 1.8x |
| 1 KB | 665 µs | 1,279 µs | 1.9x |
| 64 B | 3,084 µs | 6,963 µs | 2.3x |

- **Large inputs:** eight 16-byte accumulators fold 128 bytes per step: per lane, a `pmull`, a `pmull2`,
  and an `eor3` with the next 16 bytes, independent chains so the multiplies' latency overlaps. At the
  end, the lanes fold into one, and the CPU's CRC32 instructions reduce its 16 bytes.
  - The constants are x^(n ± 32) mod P, bit-reflected. A test derives them; the 128- and 512-bit ones
    match Linux's.
- **Below 256 bytes:** `crc32x`, 8 bytes at a time.
- **Bytes tools do the reading:**
  - Each 128-byte step is a fixed-size sub-cursor, so its eight loads compile to four `ldp q` with no
    bounds checks.
  - The tails are `forEach(Byte8.self)` and `forEach(Byte.self)`.
  - The file has no `unsafe`: the C wrappers take and return values.
- **First version 3.5x slower than zlib:**
  - The nested helper that loaded each 16 bytes wasn't inlined. As a call per load, it spilled the eight
    accumulators every time.
  - `@inline(always)` on it gave the loop above (16 `pmull`, 8 `eor3`, 4 `ldp`, ~10 bookkeeping
    instructions per 128 bytes).
- **Other CPUs:** tables (slicing-by-8 then, braided since 2026-11-12). The tests check them against a
  bit-at-a-time reference too.

## Safe constructs instead of unsafe ones (baselines `pre-safety` → `safe-final`)

Every `unsafe` site was tried with its safe standard-library counterpart (`RawSpan.load`,
`MutableRawSpan.storeBytes(of:toByteOffset:as:)`, checked `extracting`, `MutableSpan` subscripts,
`UniqueArray`, `bitCast`) and measured. Instruction counts are the deciding metric (deterministic).

**Kept safe** (no cost, or faster):

| Change | Effect |
|---|---|
| `read(byteCount:)` and `read(_:count:)` use checked `extracting` | Fixed-size records **−21% instructions, −31% time** (199 vs 253 K, 7.3 vs 10.6 µs); field-by-field +3% instructions (301 vs 291 K), same time |
| `HuffmanTable`: `UniqueArray` storage, `Span`/`MutableSpan` indexing in decode and build, `InlineArray` scratch up to 320 symbols | Equal (NativeZip small files 239 vs 239 M) |
| `Shuffle` reinterpretations: `unsafeBitCast` → `bitCast` | Equal |
| Distance-1 match fill: `storeBytes(repeating:)` instead of `initializeMemory` | Equal |
| LEB128 slow paths, section move, unaligned `store`, `BitBuffer` slow refill | Cold paths |

Building `HuffmanTable` safely first cost 5% more instructions on small DEFLATE files. Not the checks:
a nested function that captured the entry closures stopped them being inlined. As a static function, equal.

**Kept unsafe** (each with a comment saying why), because the checked forms measured slower:

| Site | Checked cost |
|---|---|
| `Load` (all cursor reads) | Field-by-field +24% instructions; `Byte3`/`Byte5`–`Byte15` 2–8x; bulk loops stop vectorizing |
| `Store`, `_copy`, `_move` (all writer stores and match copies) | Odd widths +42–144% instructions, packed bit fields +28–47% |
| `BitBuffer.refill` fast path | DEFLATE +10% instructions |
| `lowBytes` (9–15-byte custom types) via `withUnsafeBytes(of:)` | Through an `InlineArray` span: +46% instructions |
| Bulk reads into `OutputSpan`, `Iteration`'s buffer stores | Per-value checks stop vectorization |

The pattern: the standard library's check is `UInt(offset) <= UInt(count) && size <= count - offset`,
and the first half needs `offset >= 0`, which the cursor deliberately doesn't state (see "Making loops of
single reads vectorize"). So it isn't folded into the cursor's own check, except where the offset is
visibly non-negative (constants, or loops counting up from 0). With no safe in-place copy, no safe view of
an `OutputSpan`'s uninitialized capacity, and no safe span-to-`Array` copy in the standard library,
`memmove` in `write(_:RawSpan)`, `withBytesWriter`, and `[UInt8](copying:)` stay unsafe too.

## Bit fields of values already read

From a survey of MQTT's and NativeZip's integer escapes: `value[bit: i]`, `value[Bits<w>.self, at: i]`
(as `Bits`), and `value[bits: range]` on integers, all settable; `Bits` fields (`flags[Crumb.self, at: 1]`);
and `init?(rawBits:)` for raw-value types. They replace NativeZip's DOS date/time shifts and masks, its
attribute and version tests, and MQTT's PUBLISH flags packing and `.rawValue` hops. Positions are
constants, so the range checks fold: NativeZip's central-directory parse is 1% fewer instructions than
before (4,907 vs 4,960 K, baseline `bytes` → `safe-parse`).

## Decoder support (driven by NativeZip's DEFLATE decoder)

Writing a DEFLATE decoder on `Bytes` (`../NativeZipArchive`, `Inflater.swift`; it beats zlib, 13 vs 14 ms
for 32 MB of text, 0 allocations; details in that package's RESULTS.md, step6) needed these additions:

- **`BitBuffer`**: 64 bits in a register, a branch-free refill (one unaligned load, `bits |= word << count`,
  `next += (63 - count) >> 3`, `count |= 56`), and no per-read end check: past the data it reads zeros,
  and `isOverrun`/`finish()` reports it once per block. Both bit orders. `BytesReader.withBitBuffer` and
  `finish()` convert back to a cursor.
- **`HuffmanTable`**: a canonical-code table for both bit orders (DEFLATE/Brotli least significant bit
  first, JPEG most), and the generic `HuffmanTable.build(…into:invalid:symbol:subtable:)` that fills a table
  of the caller's own entry type. It's libdeflate's builder: root entries written once, doubled with
  `memcpy`. Moving the inflater's private builder onto it cost nothing measurable (14 vs 14 ms small files).
- **`BytesWriter.copy(fromDistance:count:)`** (exact) and the `allowingOverrun:` variant that moves 16 or
  8 bytes at a time and may write `copyOverrun` (32) bytes past the copy; `write(_:byteCount:allowingOverrun:)`
  for word-sized stores; `skip(byteCount:)`.
- **`bitReversed`** on `UInt8`–`UInt64` and `Bits` (`Builtin.int_bitreverse`, one `rbit`).
- **`peekBitWindow()`** on `BytesReader`, **`bitPosition`** and **`seek(toBitPosition:)`** (a resumable decoder
  stores one integer: `seek(toByteOffset:)` + `skip(bitCount:)` before).
- **`[UInt8](copying: RawSpan)`**.

Inlining was the main lesson: `@inline(__always)` is a hint, and LLVM's inliner refused it for the match
copy in a large function, which then took the writer by address and kept it in memory: 2x slower. The hot
decoder APIs are `@inline(always)` (SE-0496, guaranteed), and the decoder keeps its `BitBuffer` and
`BytesWriter` as locals of small functions.

API review afterwards: `BitBuffer.peek(_:)`/`consume(_:)` renamed `peek(bitCount:)`/`consume(bitCount:)`,
matching `BytesReader.peek(bitCount:)`, `read(bitCount:)`, and `skip(bitCount:)`. Considered and not added: a
byte-sized write overload (`write(Byte(…))` is what the inflater's literal path uses), and a sliding-window helper
for the writer (NativeZip alternates two buffers, which a single-writer helper doesn't fit).

## Review fixes

A review of the whole library found two bugs, both fixed with regression tests:

- **Bulk reads of a `ByteGroup` defined outside the package** with a wider `Integer` than the lane (e.g. a
  5-byte group over `UInt128`) stored NEON lanes into the wrong slots and left values uninitialized. The
  NEON paths now also require the integer to be the lane size; the check folds to a constant.
- **An over-long LEB128 at the end of the data** (`80 80 80 80`, limit 4) threw `insufficientData`, so a
  streaming parser would wait for bytes that can't help. It now throws `invalidValue`. So does a length
  prefix too large for an `Int`.

Smaller fixes: `Bits >>` with a negative count is masked like `<<`; `<<=`/`>>=` added; `isSet(at:)` removed
(the `bit:` subscript does it); `seek(toByteOffset:)` throws for a negative offset; `read(section:)` renamed
`readSection(byteCount:)`; the LEB128 section writer's `maxByteCount` is now required (a default of 10
always moved the section); unused code removed; docs corrected where they overstated guarantees.

## Writing (`BytesWriter`)

`BytesWriter` mirrors `BytesReader`: `write` for `Bits`, byte groups with a byte order, `ByteRepresentable` types,
raw-value types, and spans, `store` for standard library types (native order), and bulk writes from spans
or from a closure (`write(Byte4.self, .bigEndian, count: n) { index in … }`, the counterpart of `forEach`).
It writes into a `MutableRawSpan`, or into uninitialized memory with `output.withBytesWriter { … }` on
`OutputSpan<UInt8>` / `OutputRawSpan`. Every store stays within the bytes being written (odd widths use
two overlapping stores of the next size down, mirroring the loads), so it never touches memory past its
cursor; a throwing write writes nothing.

### Should reading and writing share one type? No.

A combined reader/writer has to hold the memory exclusively (`MutableRawSpan`), so any span it hands out
can only borrow the cursor itself, not the memory. That breaks the fixed-size-record idiom: with a
prototype, `let header = cursor.read(byteCount: 4)` followed by another read from `cursor` is a compile
error ("overlapping accesses to 'cursor'"), while the same code with `BytesReader` compiles. Reading
through a `MutableRawSpan` would be no faster either: the loads are identical. So `BytesReader` reads
shared memory and hands out spans that outlive it; `BytesWriter` writes exclusive or uninitialized memory.
Patching data in place is a `BytesReader` pass and a `BytesWriter` pass over the same memory, one after the other.

### Write bandwidth (GB/s, p50; baseline `writes4`)

Values are generated from their index (a cheap hash), so no memory is read. The ceiling is `memset`.

| Width | In cache | Memory, 1 core | Memory, 32 cores |
|---|---|---|---|
| `memset` (reference) | 125 | 120 | 241 |
| Raw SIMD store (reference) | 116 | 116 | 239 |
| `IPv4Address` (custom, 4 bytes) | 108 | 104 | 239 |
| `Byte2`, `Byte4` | 89 | 85–88 | 239–241 |
| `Byte` / `Nibble` / `Crumb` / `Bit` | 74 / 45 / 18 / 10 | 75 / 44 / 18 / 11 | 231–241 |
| `Byte16` | 73 | 73 | 239 |
| `Byte8` | 36 | 37 | 239 |
| `Byte10`, `Byte12`, `Byte14` | 34–47 | 34–45 | 210–219 |
| `Byte3`, `Byte5`–`Byte7`, `Byte9`, odd `Byte11`–`Byte15` | 16–30 | 15–29 | 213–238 |
| `Bits<3>`, `Bits<5>`–`Bits<7>` | 2.7–3.8 | 2.8–3.9 | 65–87 |
| Per-value loops: `Byte4` / `IPv4Address` / `Byte16` / `Byte` | 87 / 104 / 75 / 55 | 87 / 107 / 69 / 54 | — |
| Per-value loop: `Nibble` (bits one at a time) | 0.4 | 0.4 | — |

- Power-of-two widths and 4-byte custom types write at or near one core's ceiling, and all byte groups
  plus `Bit`/`Crumb`/`Nibble`/`Byte` reach the all-core ceiling (210–241 GB/s).
- Plain loops of single writes vectorize when the writer is a local, like reads.
- Writing bits one at a time can't be fast: each write merges with the byte the previous one left partly
  written. The generating bulk write packs a byte (or 8-value block) at a time instead: 110x faster for
  nibbles.
- Odd widths are compute-bound on one core, like reads. Making them memory-bound needs byte shuffles
  (NEON `tbl`), which Swift can't express: the standard library's SIMD swizzle compiled to a scalar loop
  (0.3 GB/s in a test, against 16.7 for overlapping stores), and `Builtin` doesn't expose target-specific
  intrinsics. A C module with NEON intrinsics in `static inline` functions would.
- `Byte8` is scalar for the same cost-model reason as `Byte16` reads (two 64-bit lanes).

Fixes found while measuring (all in `BytesWriter`):
- The unaligned slow path was a `mutating` method; like the reader's early version, that kept the writer
  in memory in every caller and blocked vectorization. Now `static`, taking and returning the position.
- Bit writes reloaded the partly written byte from memory (store-to-load forwarding on every write); the
  writer now keeps it in a register.

Harness lessons: the first runs measured the benchmark, not the writer. Index-derived values folded into
repeating patterns (`Bit` writes became a constant fill), a 64-bit multiply in the value generator doesn't
vectorize, and passing the writer `inout` to an inner closure let the compiler merge the outer closures into
one thunk that called the inner one indirectly (0.6 GB/s for byte writes, against 54 with a local writer).

## Convenience APIs

`Bits` values have `value[bit: i]` (get and set, bit 0 the least significant), `toggleBit(at:)`,
`nonzeroBitCount`, shifts, compound bitwise operators, and conversions between widths. `Byte`, `Nibble`,
and `Crumb` have `highHalf`/`lowHalf` (get and set) and `init(highHalf:lowHalf:)`; even-width byte groups
have `lowHalf`/`highHalf` in memory order (like SIMD) and settable bytes. Enums and other `RawRepresentable`
types with integer raw values read from and write to bit fields or byte groups
(`reader.read(QualityOfService.self, as: Crumb.self)`), throwing `.invalidValue` for undefined values.
They compile to what you'd write by hand: setting a nibble half is `and` + `orr`, setting or toggling a bit
one `orr`/`eor`, a `Byte4` half one `lsr`.

## NEON byte shuffles (`NEONShuffle` trait, CBytesNEON C module)

Superseded in part (2026-11-12): `GroupShuffle`, portable constant shuffles, now handles these widths for
iterators (`for`-`in`) in every build, and for bulk reads, writes, and staged `forEach` wherever
`ByteLanes.isLookupVectorized` is false. This section describes the NEON `Shuffle`, still used otherwise.

3-, 5-, 6-, and 7-byte groups can't use contiguous vector loads and stores: each value straddles lanes.
NEON's table lookup (`tbl`, up to 64 bytes of table per instruction) packs and unpacks them, but Swift
can't reach it: the standard library's SIMD swizzle compiled to a scalar loop, and `Builtin` doesn't expose
CPU-specific intrinsics. So a small C target, CBytesNEON, wraps `vqtbl1q_u8`–`vqtbl4q_u8` in `static
inline` functions over a vector type Swift imports as `SIMD16<UInt8>`; Swift inlines each to a single
`tbl.16b` instruction. Other CPUs get a portable fallback with the same results. It's behind the
`NEONShuffle` package trait, on by default (`--disable-default-traits` turns it off; the 36 tests pass
both ways).

Values travel in 32-bit lanes (3-byte groups, 16 per step) or 64-bit lanes (5–7 bytes, 8 per step), so a
step is always 64 bytes of lanes: one 4-register table. Packing turns them into the step's 48, 40, 48, or
56 bytes with 3–4 lookups; unpacking does the reverse, and the index vectors apply the byte order, so
big-endian is free. Reads take the shuffle path only while 64 bytes remain (each step loads 64 bytes), and
the existing loops finish the tail.

Trait on against off, same session (GB/s, one core, from memory; baselines `neon-on`, `neon-off`):

| Workload | Off | On |
|---|---|---|
| Bulk read `read(_:_:into:)`, big-endian `Byte3` | 19 | **47** (2.5x) |
| … `Byte5` / `Byte6` / `Byte7` | 21 / 26 / 29 | **42 / 50 / 51** (1.8–2x) |
| Generating write, big-endian `Byte3` | 19 | **46** (2.4x) |
| … `Byte5` / `Byte6` / `Byte7` | 16 / 19 / 21 | **23 / 29 / 28** (1.3–1.5x) |
| `forEach` / `for`-`in` over `Byte5`–`Byte7` | — | −41 to −49% instructions, up to 12% faster |

With all cores, the 5–7-byte writes now reach the memory ceiling (2.25 ms per 512 MB, from 2.5).

Where it isn't used:
- `forEach` over `Byte3`. Its plain loop already vectorizes with `ld3` together with the caller's body;
  unpacking first and calling the body once per lane kept the body scalar: 5x slower, measured. For 5–7
  bytes, whose plain loop barely vectorizes, unpacking still wins, but the per-lane body calls cap it.
- 9–15 bytes: a step's lanes span more than 64 bytes, so each output would need two lookups and a merge.
- Writes of 5–7 bytes are limited by building 64-bit lanes from the generated values (two per vector),
  not by the lookups.

## Review (baseline `reviewed`)

An independent review brute-forced the bit paths (every `read(bitCount:)` count 0–64 at every bit offset on
1–40-byte spans, every `write(_:bitCount:)` round trip, `Byte16` search from every start, exact-capacity
writes) with no mismatches, and checked each `Builtin.assume` against every path that moves the offsets.
It found, and these are fixed with regression tests:

- Force-unwrapped base addresses of empty spans with no memory: writing `Data().span` and bulk reads into
  an empty `OutputSpan()` trapped. (Also `Span(viewing:)` checks alignment even for an empty span, so a
  zero-count typed view now returns `Span()`.)
- A zero-size `RawBytes` divided by zero (now a precondition that folds away).
- The 9–15-byte custom-type load assumed a little-endian host (now `#if _endian(little)`).
- Bit iteration starting mid-byte never returned to the block path; it now reads single values until a
  byte boundary. Doing that for whole bytes (which never realign) cost `for`-`in` over `Byte` 30% just by
  being in the code, so it's compiled out for width 8.
- Policy: values too large for the field they're written as now assert in debug builds and truncate in
  release (bulk writes truncate without the check, which would stop their loops vectorizing).
- A stale comment, missing invariant hints on a few entry points, the writer's 56- vs reader's 57-bit split.

Kept as is, deliberately: `forEach` consumes while `for`-`in` doesn't (now documented on both: the cursor
must be a `var` to call it, so the mutation is visible), and `read(_:count:) -> Span<T>` keeps the `read`
verb, matching `read(byteCount:) -> RawSpan`.

Instruction counts are identical before and after across every read, field-parsing, and bandwidth
benchmark; wall times are within run-to-run noise.

## Custom byte-backed types (`ByteRepresentable`)

Types like an IPv4 address backed by `InlineArray<4, UInt8>` conform by exposing `rawBytes` and
`init(rawBytes:)`. Swift 6.4 doesn't let user types conform to `ConvertibleFromBytes`, so they can't be
loaded from raw memory directly; their `RawBytes` (`InlineArray<N, UInt8>`) can. Reading one is a bounds
check, one load, and `init(rawBytes:)`, which compiles away when it only stores its argument.

The loads matter, measured case by case (baselines `ipv4`, `vectorized`, `final3`):

- Loading `InlineArray<4, UInt8>` as itself compiles to four `ldrb`s plus repacking. Sizes 1, 2, 4, 8,
  and 16 are now loaded as the same-size integer and reinterpreted with the standard library's `bitCast`
  (free: a size precondition that folds, then `Builtin.reinterpretCast`): one `ldr`, the same instructions
  as reading a raw `Byte4`.
- 9–15 bytes: two overlapping 64-bit loads into a `UInt128`, reinterpreted through memory. 62 GB/s, against
  24 for a direct load of a 12-byte type.
- 3 and 5–7 bytes: a direct load. The same trick through a narrower integer measured slower (14 against
  31 GB/s for 6 bytes): its stack slot stayed in the loop. Vector-instruction counts said otherwise;
  benchmarks decided.

| Custom type (1 core, GB/s: in cache / memory) | Custom | Same bytes as a raw `ByteGroup` |
|---|---|---|
| IPv4, 4 bytes, `forEach` | 114 / 78 | 99–113 / 78 |
| IPv4, a loop of `read(IPv4Address.self)` | 113 / 78 | 113 / 78 |
| IPv4, naive: four `read(Byte.self)` into an `InlineArray` | 3.7 / 3.7 | — |
| IPv6, 16 bytes, `forEach` | 111 / 74 | 112 / 74 |
| MAC, 6 bytes, `forEach` | 31 / 31 | 28 / 29 |
| 12 bytes, `forEach` | 61 / 58 | 59 / 58 |
| 3 bytes, `forEach` | 11 / 11 | 11 / 11 |

Every custom size parses at the speed of its raw bytes, and the 4-, 8-, and 16-byte ones at memory speed.

### Making loops of single reads vectorize

A plain loop of `read` calls (`while reader.remainingByteCount >= 4 { … try reader.read(…) … }`) was
scalar, 14 GB/s, for raw `Byte4` and `IPv4Address` alike. Cause: one of the four `Builtin.assume`
invariants, `_byteOffset >= 0`, stops LLVM from vectorizing such loops (tested one at a time; the other
three don't). Dropping it: those loops vectorize (14 → 113 GB/s in cache), at the cost of 11% more
instructions in the zip-header field parser (263 → 291 K; wall time within noise; the fixed-size-record
style unchanged at 253 K).

Also from the assembly review:
- `forEach` is now `@inline(__always)`. For `Byte16` (the largest body) the optimizer had outlined it into a
  closure-specialized function, which keeps the closure's captured variables in memory (a store every
  iteration) and blocks vectorization. Force-inlining keeps them in registers.
- `Byte16` keeps a single 128-bit load. Building it from 64-bit halves, as for 9–15, made big-endian
  `Byte16` loops fully scalar (32 against 56 GB/s). Its loads and byte swaps stay scalar either way
  (`ldp`, two `rev` on general registers), because LLVM's cost model declines two-lane 64-bit vectors for
  them, and Swift has no loop pragmas to override it. Only the benchmark's sum is vectorized, fed through
  `fmov`/`mov.d`, which is why `Tools/loops` calls the loop `vector128` (2026-11-09: no SIMD loads at run
  time). It reaches 56 GB/s on one core and the memory ceiling with all cores.

## The standard library's `ConvertibleFromBytes`

Only standard library types can conform (integers, `Float16`/`Float`/`Double`, `Duration`, `SIMD2`–`SIMD64`,
and `InlineArray`s of them), but `BytesReader` can read those (baseline `zerocopy`):

- `load(_:)`: one value in native byte order (little-endian on Apple), from any offset, e.g.
  `Float`, `SIMD4<UInt8>`, `InlineArray<4, UInt8>`. Same loads as `ByteRepresentable` (integer-sized values
  through `bitCast`). A loop of `load(Float.self)` vectorizes: 99 GB/s in cache, 77 from memory.
- `read(_:count:) -> Span<T>`: a typed view of the input, no copying, via `Span(viewing:)`. It throws
  `.misaligned` where the memory isn't aligned for `T` (a misaligned view traps in the standard library);
  alignment-1 types such as `InlineArray<N, UInt8>` work at any offset.

| 1 core, GB/s (in cache / memory) | Zero-copy span, `for`-`in` | `forEach` | Decoding view, `for`-`in` |
|---|---|---|---|
| `InlineArray<4, UInt8>` | 113 / 76 | 113 / 77 | 42 / 42 |
| … building `IPv4Address(rawBytes:)` per element | 111 / 76 | 113 / 77 | — |
| `UInt32`, aligned | 113 / 77 | 110 / 77 | 42 / 42 |
| `InlineArray<6, UInt8>` | 17 / 17 | 33 / 31 | — |
| `InlineArray<16, UInt8>` | 30 / 32 | 112 / 73 | 33 / 32 |

So a zero-copy span closes the `for`-`in` gap for 4-byte elements (2.7x the decoding view, equal to
`forEach`), but not for 6 or 16: the loop loads each element through `Span`'s subscript as a byte
aggregate, the same problem `Load.rawBytes` solves with `bitCast`, and LLVM only merges those byte loads
for 4 bytes. The library can't change how `Span` loads its elements; `forEach` stays the path that's at raw
speed for every size.

## `for`-`in` (`Iterable`)

`BytesReader` conforms to the standard library's `Iterable` (macOS 27): `for byte in reader` iterates the unread
bytes as one zero-copy `Span<UInt8>`, at 111–113 GB/s in cache and 77–78 from memory, the same as the raw
SIMD read. `reader.values(of: Byte4.self, .bigEndian)` and `reader.values(of: Nibble.self)` return typed
`Iterable` views. Their iterators decode 1,024 (groups) or 4,096 (bits) values at a time into a buffer
they own and hand out a span of it, with the same vectorized decode loop as `forEach`; the loop over
each span vectorizes too.

| 1 core, from memory (GB/s) | `forEach` | `for`-`in` |
|---|---|---|
| `Byte`, `Byte2`, `Byte4`, `Byte8` | 72–77 | 39–54 |
| `Byte3`, `Byte5`–`Byte7` | 19–30 | 15–21 |
| `Byte9`–`Byte16` | 34–56 | 17–31 |
| `Nibble` / `Crumb` / `Bit` | 50 / 27 / 12 | 26 / 12 / 2.7 |

Typed `for`-`in` costs up to 2.5x (4.4x for `Bit`) with a trivial loop body: `Iterable` hands out spans of
elements in memory, so decoded values are stored and reloaded (a 16-byte store per cycle limits it to
roughly 45–60 GB/s), where `forEach` fuses load, decode, and body. The heavier the body, the less it
matters. Raising the span size from 256 values helped the narrow widths (`Byte` 40 → 55, `Nibble` 17 → 25).

Swift 6.4 rejects `for x in reader.values(...)` with a temporary: "lifetime-dependent variable escapes its
scope". The standard library's own `for x in array.span` fails the same way. Bind the view to a `let` first.

The views are `Copyable`, so a `let` costs nothing. `for byte in reader` over a `let reader` (`~Copyable`)
heap-allocates the cursor once per loop: a compiler issue, see "Allocation checks". Use a `var` reader.

## `@frozen`

Removed from every type: it only matters with library evolution (binary frameworks), which SwiftPM
doesn't enable. Instruction counts were identical with and without it; leaving types unfrozen keeps their
layouts free to change until there's an ABI to keep.

## Read bandwidth: every width, 1 bit to 16 bytes

`forEach(_:_:)` iterates every value of a width; `Benchmarks/BytesBenchmarks/Bandwidth.swift` runs it over
4 MB (resident in L2: the code's own ceiling), 512 MB from one core, and 512 MB from all 32 cores (16 chunks
per core, each with its own cursor). Each value is added into a wrapping sum of its own width (two 64-bit
halves for 128-bit values), and byte groups are read as `.bigEndian`, so every value costs a byte swap
and an add. The `Bandwidth (MB/s)` column in the benchmark output is bytes read per second, per iteration.
Baselines: `bandwidth` (first run), `bandwidth2` (final).

### The ceiling

| | Read bandwidth |
|---|---|
| Advertised (M3 Ultra, LPDDR5-6400, 1,024-bit) | 819 GB/s, shared by CPU, GPU, and Neural Engine |
| CPU, measured: 128-byte SIMD loads, 4 GB, 1 thread | 72 GB/s |
| CPU, measured: same, 16–32 threads (saturates at 16) | **245–250 GB/s** |

The CPU clusters' links to the memory fabric cap them at about 30% of the spec-sheet figure (the rest is
there for the GPU), so ~249 GB/s is the "system maximum" a CPU reader can reach, and ~72–77 GB/s is one
core's. Scaling: 1 thread 72, 2 → 133, 4 → 195, 8 → 205, 16 → 245, 32 → 244 GB/s.

### Results (GB/s, p50)

| Width | In cache, 1 core | Memory, 1 core | % of 1-core raw (77) | Memory, 32 cores | % of CPU ceiling (249) |
|---|---|---|---|---|---|
| Raw SIMD read (reference) | 112 | 77 | 100% | 229 | 92% |
| `Bit` | 12 | 11 | 14% | 237 | 95% |
| `Crumb` | 28 | 28 | 36% | 236 | 95% |
| `Bits<3>` | 12 | 12 | 16% | 237 | 95% |
| `Nibble` | 49 | 50 | 65% | 236 | 95% |
| `Bits<5>` | 7.0 | 6.7 | 9% | 157 | 63% |
| `Bits<6>` | 8.4 | 8.3 | 11% | 184 | 74% |
| `Bits<7>` | 9.1 | 9.7 | 13% | 212 | 85% |
| `Byte` | 113 | **77** | **100%** | 235 | 94% |
| `Byte2` | 108 | **75** | **97%** | 235 | 94% |
| `Byte3` | 19 | 19 | 25% | 237 | 95% |
| `Byte4` | 106 | **75** | **97%** | 231 | 93% |
| `Byte5` | 21 | 21 | 27% | 235 | 94% |
| `Byte6` | 26 | 26 | 34% | 236 | 95% |
| `Byte7` | 30 | 30 | 39% | 237 | 95% |
| `Byte8` | 106 | **75** | **97%** | 228 | 92% |
| `Byte9` | 36 | 37 | 48% | 236 | 95% |
| `Byte10` | 34 | 35 | 45% | 238 | 96% |
| `Byte11` | 39 | 39 | 51% | 230 | 92% |
| `Byte12` | 38 | 42 | 55% | 235 | 94% |
| `Byte13` | 44 | 45 | 58% | 238 | 96% |
| `Byte14` | 48 | 48 | 62% | 237 | 95% |
| `Byte15` | 53 | 52 | 68% | 232 | 93% |
| `Byte16` | 54 | 56 | 73% | 235 | 94% |

- **With every core, every width but `Bits<5>`–`Bits<7>` reads at 92–96% of the CPU's memory ceiling**, the
  same as the raw SIMD reference: memory, not decoding, is the limit.
- **On one core, the power-of-two widths (`Byte`, `Byte2`, `Byte4`, `Byte8`) read as fast as raw loads.**
  Everything else is compute-bound on one core (its in-cache speed is no faster than its memory speed):
  odd strides can't use contiguous vector loads, and the bit widths do several operations per value. In
  values per second the bit widths are fast (`Bit` at 11 GB/s is 88 billion values/s, ~22 per cycle), but
  a byte holds 8 of them, so `Bit` needs ~7 cores to match one core's raw reads (77 GB/s); with all cores
  it reaches the ceiling (237 GB/s).
- `Bits<5>`–`Bits<7>` are the slowest: values straddle bytes irregularly, so they're extracted from 64-bit
  blocks with only two lanes per vector register.

### Vectorization, checked in the assembly

Every width's `forEach` loop vectorizes (probe functions compiled with `swiftc -O -S`, both bit orders).
Getting there took four changes, all in the library:

| Change | Effect (1 core, from memory) |
|---|---|
| `Byte9`–`Byte15` built from two independent 64-bit halves, and a `.bigEndian` for 128-bit groups computed on the halves (now a protocol requirement, so generic code uses it) | were scalar (LLVM doesn't vectorize 128-bit arithmetic); now vectorized with `rev64.16b`/`usra.2d` |
| Bit widths that divide 8 iterate per byte instead of per 8-value 64-bit block: 16 lanes instead of 2 | `Byte` 12 → 77, `Nibble` 6.0 → 50, `Crumb` 3.9 → 28, `Bit` 2.0 → 11 |
| `Bits<3>` blocks as 3 bytes in 32-bit lanes, loaded bytewise: NEON `ld3` de-interleaves 48 bytes at once | 2.6 → 12 |
| Stride-3 groups (`Byte3`) loaded bytewise in streaming loops (`forEach`, `read(_:_:into:)`), also `ld3` | `Byte3` 13 → 19; bulk `Byte3` decode −53% instructions |

Separately, the benchmark's consumer changed from a 64-bit sum to a sum in each type's own width: widening
every `UInt16` to 64 bits made the consumer, not the reader, the bottleneck (`Byte2` 37 → 75 GB/s).

Tried and rejected: loading 5-byte groups bytewise (9.2 GB/s, against 22.5 with overlapping loads: there's
no `ld5`), and 6-byte groups as three 16-bit loads (22 against 27).

## v1: first complete implementation

| Workload | Bytes | Comparator |
|---|---|---|
| Zip fields | 22 µs, 439 K instr | `ByteReader` 19 µs, 283 K |
| Bit fields | 127 µs, 2,378 K instr | buffer reader 317 µs, 8,245 K |
| Search | 2.0 µs | 33 µs |

Assembly review (see "Assembly findings" below) found the two problems behind the field-parsing gap.

## v2: inlining, value-taking slow paths, `Builtin.assume`

- Slow paths (`_unalignedBytes`, `_partialWindow`) take plain values instead of borrowing `self`. Borrowing
  forced every caller to spill the whole 40-byte cursor to the stack to pass its address, even on the
  aligned fast path.
- `read(byteCount:)`, `skip`, and the bit reads are `@inline(__always)`: `read(byteCount:)` wasn't inlined,
  which spilled the cursor around each call.
- `Builtin.assume(0 <= byteOffset <= span.byteCount && bitOffset < 8)` at each entry point. Bounds checks are
  `span.byteCount &- byteOffset >= n`, and with wrapping arithmetic LLVM couldn't simplify consecutive ones;
  with the invariant it compares each field's end offset against a hoisted constant (4 instructions per
  field down to 3, the remaining `add` doubling as the load address).
- `Range(uncheckedBounds:)` for `read(byteCount:)`, dropping `Range`'s own precondition.

| Workload | v1 | v2 |
|---|---|---|
| Zip fields | 439 K instr | 287 K (−35%), now equal to `ByteReader`'s 283 K |
| Bit fields | 2,378 K instr, 127 µs | 886 K (−63%), 111 µs |

## v3: harness fix

Every parser folded its fields into `checksum = checksum * 31 + value`: 13 dependent multiplies per record,
which took longer than the parsing and made all three field parsers 19 µs. A plain sum removes the chain;
the instruction counts barely move, but the time differences appear (table above). `Bytes` wins on time at
equal instruction count because every field load is `base + constant offset`, independent of the others,
while `ByteReader` advances a pointer field by field (`csel`, then post-increment `ldrh`), a serial dependency.

## Experiment: are the branch-weight hints worth it? (`no-expect`)

`likely`/`unlikely` (`Builtin.int_expect_Int1`) replaced with the bare condition: bit-field parsing used
14% more instructions (689 K → 787 K), with time within noise; field parsing within noise. Kept.

## Assembly findings (Apple clang/LLVM via `swiftc -O -S`)

- Byte-aligned `read(Byte4.self, .littleEndian)`: two `ldp`s of the cursor, a branch on the bit offset, the
  bounds compare, one `ldr`, and the offset store.
- `Nibble` read: fully inlined and branch-free; both bit orders computed and selected with `csel`.
- Fixed-size record (`BytesReader(try reader.read(byteCount: 46))`, then fields): no per-field checks at all,
  including paired loads (`ldp w7, w19, [x17, #16]`) for adjacent 4-byte fields.
- Bulk decode, `read(_:_:into:)`: autovectorized for every width tried. `Byte2` big-endian uses `rev16.16b`,
  `Byte4` `rev32.16b` (64 bytes per iteration with `ldp q0, q1`), and the odd-width `Byte3` still vectorizes
  its two overlapping loads with `ushll`/`orr`/`rev32`/`ushr`. The per-value `read(_:_:)` loop and a plain
  `RawSpan.load` loop vectorize identically, so the bulk API is for convenience and a guaranteed single
  bounds check, not speed.
- Search: the scalar early-exit loop doesn't vectorize (LLVM doesn't vectorize loops with data-dependent
  exits here). The SIMD version, written with `SIMD16<UInt8>`, lowers directly to `ldr q`/`ldur q`,
  two `cmeq.16b`, `and.16b`, `umaxv.16b`: 16 candidate offsets per ~9 instructions. No builtins needed.
- Constants such as `[0x50, 0x4B, 0x05, 0x06] as Byte4` fold to a single `mov`/`movk` pair at the use site.

## Benchmark coverage pass (2026-11-19): rows retired, rows added, gates combined

The suites were trimmed to the rows that tell something apart and filled where Bytes had no row. The retired rows'
numbers stay in the saved baselines (`.benchmarkBaselines/*/speed-after`, `m1max-2`, and earlier), which the tables
and lines below cite; they are no longer registered, so a new baseline won't have them.

Retired (CompressionBenchmarks 830 → 744 rows, BytesBenchmarks 483 → 237, Base64Benchmarks 99 → 87):

| Group | Rows | Cited by |
|---|---|---|
| `Bandwidth:`/`Write:` `memory (512 MB), 1 core`, except the references, `Byte4`, `Byte16` | 96 | §"Read bandwidth" and write bandwidth (~2221, ~2470), the portable table (~1637), M1 Max outliers (~139–144) |
| `Bandwidth:`/`Write:` all cores, except the references, `Byte`, `Bits<5>` (reads), `Bits<3>` (writes) | 43 | §"Read bandwidth", IMPROVEMENTS.md:102 |
| `Allocations:Read: …` / `Allocations:Write: …`, one gate per workload | 102 | (gates: replaced by `Allocations:Read_all_workloads` and `Allocations:Write_all_workloads`; `Read: for-in Bytes (UInt8)`, threshold 1, kept alone) |
| Base64's `Allocations:Encode_<size>` / `Decode_<size>` | 18 | (replaced by `Allocations:Encode_all_sizes`, `Decode_all_sizes`) |
| `Parallel …`: every xml row; async forms at 8 lanes; async deflate but level 1 samba and dickens 256 KB, async inflate but samba and 256 KB, async Brotli but q1 samba (all at the performance cores) | 62 | the parallel scheduler table (~1189), M1 Max lane comparison (~119; the sync rows it pairs remain) |
| `LZMA decode -9e …` and Apple seg130/seg200 | 21 | the LZMA table (484–491) |
| `Deflate N gzip …: Bytes` but `Deflate 6 gzip Main.js` and `… JSON (1.6 KB)` | 16 | |
| `Deflate 6`/`9 … streaming 64 KB` but `Deflate 6 Main.js` | 9 | DEFLATE encode notes (~1280) |
| `Zstd decode` streaming at L1, L19, `long=27` (L3 streaming kept) | 22 | |
| `Zstd decode L19` small inputs at 1, 16, 64 KB (L19 4 KB kept) | 24 | |
| `scrypt` 2^16, 2^18 (both forms), 2^20 allocating | 5 | RESULTS-scrypt-x509.md (~53–58) |
| `LZVN encode …: Bytes, reference parse` but JSON and dickens 64 KB × 16 | 9 | RESULTS-lz4-lzfse.md (the "reference parse" columns) |
| `Inflate gzip …: zlib`/`libdeflate` but Main.js and xml | 12 | |
| `(before)` rows: Runs, Literals, Span copies, LEB128, Array builder, Prefixed sections | 19 | §§ on runs, literal copies, span copies, LEB128, builders, sections (~134) |
| `forEach(Byte2/4/8 …)` order pairs; `ASCII: 20,000 chunk types, hex literals` (the same function as `Byte4(ascii:)`) | 7 | |

The replaced code of the `(before)` rows and the hex-literal parser stay as references: each new form's setup checks
it against them. Renamed: `CRC-32 hardware, 256 KB` is now `CRC-32 checksum(_:), 256 KB` (the public API, which is the
table path in portable builds).

Added (all run once, setups' checks passing; times under load, instructions exact):

- Checksums: CRC-32 1 MB, 1,000,003 B, 64 B × 16 K (zlib, libdeflate); CRC-64 1 MB and 64 B × 16 K (liblzma); XXH64
  1 MB and 64 B × 16 K (libzstd's `ZSTD_XXH64`, found with `dlsym`).
- Crypto: AES-256-CTR (CommonCrypto); SHA-512 1 MB; SHA-256 and HMAC-SHA256 64 B × 16,384; HMAC-SHA256 1 MB;
  HKDF-SHA256 × 1,000 (CryptoKit); AES-128-GCM and ChaCha20-Poly1305 open at 1 KB × 1,024 and 16 KB × 64
  (CryptoKit; Bytes copies each ciphertext in first, as it opens in place); AES-256-GCM seal 16 KB × 64; seal of
  1,500 B × 699 for both AEADs; TLS open 4 MB for both suites, one lane; PEM P-256 key parse (CryptoKit) and X.509
  PEM decode and parse.
- Incompressible input (1 MB of SplitMix64): Deflate 1 and 6 (zlib, libdeflate), Inflate (libdeflate), Brotli q5
  (Google), LZFSE/LZVN/LZBITMAP encode 64 KB × 16 (Compression), Zstd L3 decode (libzstd).
- Consumers' configurations: SocketStream's two senders (Brotli q1 window 18, and the parallel DEFLATE encoder in
  64 KB chunks, each `.then` a TLS sealer, 256 KB batches); Inflate and Brotli decode in 4 KB pieces; Brotli encode
  in 64 KB pieces; the zlib format both ways; `OffloadedTransform` (DEFLATE 1 on a queue, 64 KB pieces);
  `LZVN decode …: Compression` (raw LZVN, algorithm 0x900).
- BytesBenchmarks: `Fields: LittleEndianBytesReader`; per-value `BigEndianBytesWriter` and `AlignedBytesWriter`
  writes, `LittleEndianBytesReader` reads; `BitFlag`/`BitField` against shifts and masks; `Scan:` rows
  (`firstByteOffset(where:)`, `containsByte(where:)`, `bytesEqual`, `commonPrefixLength` and its unsafe form,
  `firstByteOffset(of:)`, each against the loop it replaces, 16 operations per iteration); `ByteBuffer` streaming.
- Base64: 16 KB in 76-column lines with `decode(ignoringWhitespaceIn:into:)` (Foundation's
  `.ignoreUnknownCharacters`), and URL-safe unpadded encoding.
- Zero-malloc gates (all at 0): DEFLATE encode L1 and L6 streaming, Inflate raw and gzip streaming, Brotli encode q5
  and q1 streaming, decode and decode streaming, the deflate + TLS pipeline both ways, TLS seal + open, AES-GCM and
  ChaCha20-Poly1305 seal + open, the hashes with HMAC and HKDF, PBKDF2, `Fields: LittleEndianBytesReader`,
  `ByteBuffer`, Base64 16 KB in lines.

Other changes: the timed configurations no longer count mallocs (the interposer biased comparisons with libraries
that allocate per call: Google's Brotli decode of 1.6 KB 7 → 3.6 µs p50 without it, CryptoKit's ChaCha20 64 B
19 → 18 ms; Bytes' array-builder rows −4.5% instructions, bulk reads into new arrays −16%); encoder setups now check
their output decodes (zlib, Google's brotli, Bytes' LZ decoders) or, streamed, that its size is the one-shot
encoding's; ECC keys are derived from labels and signatures and HPKE encapsulations cached (`ecc-*` in the corpus
cache), so instruction counts no longer vary with random keys; registration makes nothing (CRC's 256 K
`UInt8.random` calls, the scrypt scratch, the field fixtures). Estimated full runs: CompressionBenchmarks 6.7 → 5.5
minutes, BytesBenchmarks 2.6 → 1.2 (rows' times from `speed-after`, 0.19 s a process start).

`./bench portable` and `portable-no-c` run `Benchmarks/portable-subset.txt` (about 240 rows: the portable
baselines' rows, the scans, checksums, AES, ChaCha20, SHA) unless given a `--filter`.

## Crypto cleanup (2026-11-19): SHA-512 instructions, one-pass AES-GCM open, HKDF expander

Instruction counts (p50, `p2crypto-before` → `p2crypto-after`, one filtered run each; other agents were building,
so times are indicative only).

| Row | Before | After | Change |
|---|---|---|---|
| SHA-512 1 MB: Bytes | 38 M (1.60 ms) | 4.01 M (0.64 ms) | −89% (CryptoKit: 4.34 M, 0.64 ms) |
| AES-128-GCM open 1 KB (x1024): Bytes | 4.64 M | 4.10 M | −11.7% |
| AES-128-GCM open 16 KB (x64): Bytes | 3.46 M | 3.03 M | −12.5% (CryptoKit: 3.67 M) |
| TLS open 4 MB AES-128-GCM (1 lane): Bytes | 14 M (867 µs) | 12 M (566 µs) | −14% |
| ECDSA verify P-384: Bytes | 2.818 M | 2.814 M | −0.1% (its SHA-384 is a few blocks) |
| HKDF-SHA256 32 B (x1000): Bytes | 2.574 M | 2.576 M | (one expand per key: no change expected) |
| NativeAEA "Open and verify: synthetic" | 1.958 M | 1.919 M | −2.0% |

Unchanged within resolution: SHA-256 1 MB, HMAC-SHA256 64 B, AES-128-GCM seal 16 KB, TLS seal, ECDH P-384, HPKE open,
X.509 parse and read. Zero-malloc gates for the AEADs, TLS, the hashes with HMAC and HKDF, PBKDF2, ECDSA/ECDH P-384,
HPKE, and the TLS pipelines: all still 0.

- **SHA-512/384 on ARM's SHA-512 instructions** (`sha512h`/`sha512h2` for two rounds, `sha512su0`/`sha512su1` for two
  schedule words; ARMv8.2, every Apple silicon Mac). Swift's importer defines `__ARM_FEATURE_SHA512` on arm64 macOS;
  `CBytesCrypto.h` exposes it as the constant `BYTES_HAS_SHA512_INSTRUCTIONS`, which folds, under the existing
  `HardwareCrypto` trait. 489 instructions a block, no calls (`Tools/loops … 'SHA512Core.compressWithInstructions'
  --require sha512h,sha512su1`). The first version kept the state and schedule in variables that `@inline(__always)`
  nested functions mutated: they lived in memory behind 12 `swift_beginAccess` calls a block (519 instructions with
  them gone, 638 with). Structs with mutating methods (`SHA512Pairs`, `SHA512Window`) fixed it; SHA-1's and SHA-256's
  nested functions, capturing fewer variables, don't show it. A loop condition of whole blocks
  (`byteCount - offset >= 128`) took 30 more.
- **The portable SHA-512 block function** (Portable and no-C builds) was a rolled 80-round loop with the schedule in
  an `InlineArray` and a `round >= 16` test per round: now five groups of sixteen rounds written out, the schedule in
  sixteen locals (a struct), constants from the table: about 2,570 instructions a block statically (`Tools/loops` on
  the Portable build: 513 for the first group, 515 per later group) against about 4,600. The `static let` round
  constants are statically initialized (no `swift_once` in any SHA function).
- **AES-GCM open in one pass** (`openBatches`): each group of eight blocks hashed (from memory, before it's
  overwritten) while its keystream is made, as sealing was. On a tag mismatch the stitched part is encrypted back with
  the same counter, so the buffer holds the ciphertext it was given when `open` throws, as ChaCha20-Poly1305's open
  does; messages under 128 bytes are still checked before anything is decrypted. During the call a forged message's
  decryption may be in the buffer (the DocC says so). Tests: forgeries of every kind at 16 lengths and three key sizes,
  and every Wycheproof vector forged, leave the buffer byte for byte as it was.
- **`HKDF<H>.Expander`**: the HMAC keyed with the pseudorandom key once, `expand(info:into:)` any number of times
  (`init(pseudorandomKey:)`, `init(salt:inputKeyMaterial:)`); `HKDF.expand` uses it. TLS traffic keys expand the key
  and IV from one expander (two compressions saved per direction); NativeAEA's `KeyExpander` prototype is now a
  typealias of it.
- **`TLSSecret.expandLabel`** built its HkdfLabel in 320 bytes while allowing 514 (a 255-byte label and context):
  a 249-byte label with a 66-byte context trapped. The buffer is 514 bytes; a test expands the longest label and
  context for both hashes against the label built by hand.

## Cleanup and improvements (2026-11-19)

The Phase 2 units (core, compression, crypto, async, tests) worked in copies of the tree, were merged file by file, and
were checked together afterwards. Instruction counts are p50 from one filtered run per baseline; times are under load
(five agents building at once) and only indicative. Before: each unit's `p2*-before` (`p2core-*`, `p2core-comp-*`,
`p2comp-*`, `p2crypto-*`, copied into `.benchmarkBaselines/`); after: the merged tree, `p3-spot` (`p3-a`, `p3-x509`
for the rows changed in the merge).

| Row | Before | After | Change | What |
|---|---|---|---|---|
| Write: per-value write(_:) Nibble, in cache (4 MB) | 227 M | 159 M | −30.0% | sub-byte write fast path |
| Write: per-value write(_:) Nibble, least significant first | 227 M | 164 M | −27.8% | 〃 |
| Write: per-value write(_:) Bit, in cache (4 MB) | 860 M | 571 M | −33.6% | 〃 |
| Write: per-value write(_:) Crumb, in cache (4 MB) | 541 M | 344 M | −36.4% | 〃 |
| CRC-32 tables, 64 B | 150 M | 145 M | −3.3% | CRC-32 tables as literals (statically initialized) |
| Deflate 1 Main.js (3.8 MB): Bytes | 135 M | 111 M | −17.8% | DEFLATE level 1's inner loop |
| Deflate 1 (corpus: JSON 119 KB, Main.css, dickens, samba, x-ray, xml, random) | | | −12.7 to −18.8% | 〃 |
| Parallel deflate 1 (Main.js, dickens, samba; 8 and 24 lanes, sync) | | | −12.5 to −17.0% | 〃, per lane |
| XXH64 64 B (×16 K): Bytes | 3.79 M | 2.44 M | −35.5% | one-shot XXH64 (no streaming state) |
| Brotli encode q5 random (1.0 MB): Bytes | 37 M | 31 M | −16% | Google's `ShouldCompress`: near-literal meta-blocks stored without building codes |
| SHA-512 1 MB: Bytes | 38 M | 4.01 M | −89% | ARM's SHA-512 instructions |
| AES-128-GCM open 16 KB (x64): Bytes | 3.46 M | 3.03 M | −12.5% | one-pass open |
| AES-128-GCM open 1 KB (x1024): Bytes | 4.64 M | 4.10 M | −11.7% | 〃 |
| TLS open 4 MB AES-128-GCM (1 lane): Bytes | 14 M | 12 M | −14% | 〃 |
| Parallel inflate (dickens, samba 9.7/20.6 MB, 24 lanes, sync) | 145 M, 189 M | 147 M, 192 M | +1.4%, +1.6% | up to 4 segments a lane: more fixed costs, lanes finish together (time −50 to −80% under load, to be re-timed) |

Unchanged (within ±0.3%, against `speed-after` or the units' before): Bandwidth/Write Byte in cache, per-value Byte
writes, CRC-32 256 KB, CRC-64 1 MB and 64 B, Adler-32 (its −25 to −51% against `speed-after` is the M1 Max work before
Phase 2, `m1max-adler`), Inflate Main.js, Brotli q5 Main.js (540 M), Zstd L3 dickens, LZMA −6 dickens, SHA-256, AES-GCM
seal, ChaCha20-Poly1305 seal, X.509 parse and parse-and-read, Base64 encode/decode 1 KB. ECDSA verify P-256 moved
827 K → 819 K (−1.0%) against `speed-after`, not attributed to a unit. The async parallel encoders' new stop check
(below) left the sync rows where Phase 2 put them (`Parallel deflate 1 Main.js … 8 lanes, sync` 118 M, inflate 30 M,
Brotli q5 727 M).

New API: `[UInt8](hexadecimal:)`, `String(hexadecimal:)`, and `write(hexadecimal:)` (eight digits a word, no table;
`Hex:` rows); `read(_:asciiOctalDigits:)` (1–21 digits, one or two 8-byte loads) and `read(_:asciiDigitsUpTo:)`;
`UTCDateTime` (checked civil dates, Hinnant's day counts both ways, leap seconds where a format allows them, and
`UTCDateTime.secondsSince1970(year:month:day:hour:minute:second:)` for types that keep their own fields);
`HKDF<H>.Expander`; BytesAsync's `concurrently()` (the structured default: a `@concurrent` stage on the global
executor in the calling task) beside `offloaded(to:)`; `BytesError.cancelled`.

Merge-time changes:

- **Cancellation for the async parallel codecs.** `ChunkScheduler` has a stop flag (`Atomic<Bool>`, read relaxed when
  a worker claims its next chunk); BytesAsync's `compressAllConcurrently`, `compressAll(_:into:on:)` (DEFLATE and
  Brotli), and `ParallelDeflateDecoder.decompressAll(_:into:on:)` (a `StopFlag` checked as each segment is taken) set
  it from a task cancellation handler. Chunks under way finish; the call then throws `BytesError.cancelled`, keeping
  the typed throws (an encoder writes no trailer, the decoder writes nothing; a sequential decode, once started, runs
  to its end; a call that had delivered everything returns normally). Synchronous calls never throw it and their
  instruction counts didn't move. Tests: `ParallelCancellationTests`.
- **Adopted in consumers.** NativeAEA's XAR `creation-time` reads through `AlignedBytesReader` and `UTCDateTime`
  (February 31st was accepted before; a leap second still is), checksums through `[UInt8](hexadecimal:)`; cpio
  headers through `read(_:asciiOctalDigits:)`: `Cpio.parseHeader` 625 → 266 instructions statically, its 74
  per-digit branches gone (no benchmark covers cpio). BytesCrypto's `X509Time.secondsSince1970` is
  `UTCDateTime`'s computation and its day check `UTCDateTime.dayCount(inMonth:year:)`. Validating through a whole
  `UTCDateTime` (which also checks the year) cost the G3 certificate's parse 16 instructions in 8,131: the fields are
  checked in place instead (8,135, noise).

Tried and reverted:

- **CRC-64's table as a literal** (`CRC64TableData.swift`): LLVM folded the literal's address into every lookup, so it
  needed a `nonisolated(unsafe) var` to keep one base register, and still ran +1.0% instructions on CRC-64 64 B × 16 K
  (4.79 M against 4.74 M) next to the lazy `static let` (whose `swift_once` check is one load per call). The lazy table
  is back (4.74 M).
- **Brotli's last-distance check by four bytes at once** (q5): −24% instructions on random input, but +1.1 to +2.0% on
  the text and binary corpus at q5 and +6–8% at q9. `ShouldCompress` keeps most of the random-input gain (−16%) without
  the cost.

## Streaming decoders for NativeZip (2026-11-22, M1 Max; baselines `zipnative-old-{1,2}` → `zipnative-new-{1,2}`)

NativeZip now decodes every zip method with BytesCompression (NativeZipArchive's RESULTS.md, step17), which needed
output streaming with bounded memory from decoders that only decoded into a whole-output buffer:

- **`DeflateDecoder`**: `DeflateVariant` (`.deflate`, `.deflate64`: 64 KB window, length symbol 285 as base 3 + 16
  extra bits, distance codes 30–31) through `init(variant:)` (raw only). Deflate64 has its own `@inline(never)` copy of
  the symbol loop over one `@inline(__always)` body (no `merged` function). New
  `decompress(_:into:historyCount:)` decodes into the caller's buffer after `historyCount` bytes of history (at least
  `historySize`), which is how NativeZip decodes without a copy out of a window.
  The decode loop also got faster for every stream: the per-symbol input check became an output limit worked out in
  rounds (each iteration reads at most 16 bits per byte written, 20 for Deflate64, so the output limit guarantees 32
  bytes of input), and `HuffmanEntry`'s fields are read as named `BitField`s instead of range subscripts (3–5% alone).
- **`BZip2Decoder.decompress(_:into:)`** (`BZip2Streaming.swift`): a block decodes into the workspace, then its run
  expansion writes straight into the output and stops anywhere, mid-run included (a block can expand far past
  900 KB); symbol decoding pauses within 20 bits of the input's end, and a block's tables are read again when they run
  past it, so input splits anywhere (at most a block's tables, 32 KB, unconsumed).
- **`LZMADecoder`** (raw LZMA1) and **`XZDecoder`** (`LZMAStreaming.swift`, `XZDecoder.swift`): a flat window sliding
  the last dictionary's worth to its front, grown by doubling up to the dictionary (or the stated size) plus room.
  Raw LZMA's input splits anywhere: within 32 bytes of the input's end each symbol is first decoded without effect
  (`LzmaDec_TryDummy`'s approach), at most 20 bytes needed to progress; xz goes an LZMA2 chunk (65,542 bytes) at a time.

All three conform to `ResettableByteTransform`; errors latch until `reset`. Instructions (p50, exact; identical in both
rounds):

| Row | old | new | Change |
|---|---|---|---|
| Inflate dickens / samba / x-ray / xml: Bytes | 141 / 174 / 205 / 24 M | 129 / 159 / 187 / 22 M | −8.3 to −8.8% |
| Inflate Main.js / Main.css / JSON 119 KB: Bytes | 28 M / 2,154 K / 584 K | 25 M / 1,970 K / 537 K | −8.0 to −10.7% |
| Inflate gzip rows: Bytes | | | −6.9 to −9.0% |
| Inflate JSON 1.6 KB, random 1 MB | 30 K, 213 K | same | 0 |
| Inflate64 x-ray, Main.css (new) | — | 188 M, 1,971 K | within 0.2% of Inflate |
| Inflate … history 1 MB (new, dickens, x-ray, Main.css) | — | same as `decompressAll` | 0 |
| LZMA decode -6 (5 Silesia files): Bytes | | | −0.1 to −0.2% (shared helpers) |
| LZMA stream raw / xz, 1 MiB out (new) | — | within 0.1–0.8% of whole | |
| BZip2 decode -9 (7 inputs): Bytes | | | 0 to −0.2% |
| BZip2 … streaming 1 MiB (new) | — | +0.2–0.5% of whole (1.6 KB: +2.4%) | |

Against the references in the same run: DEFLATE now runs 1.37x libdeflate's instructions on dickens (was 1.50x) and
1.12x zlib's (was 1.23x); bzip2 0.53–0.59x libbz2's; LZMA 0.90–1.14x liblzma's. Allocation gates for every streaming decoder read 0.

## Cleanups after the unification (2026-11-22, M1 Max; baselines `unify-old-{1,2}` → `unify-new-{1,2}`)

The priority list's Bytes items, measured against HEAD (5f28068) in two interleaved rounds (old-1, new-1, old-2,
new-2; each tree with its own benchmark sources, rows compared by name), on an otherwise idle machine. `CompressionBenchmarks`
filtered to the decoders, CRC-64, Deflate 1/6/9 and Brotli q5 encoding. Instructions are exact and agreed in both
rounds unless a range is given; times are p50 wall clock, round by round.

- **DEFLATE's decode loop rewritten on locals** (`DeflateDecoder.swift`, `Deflate.swift`): a `FastBits` fast loop with
  unchecked refills and stores and its own match copy (`@inline(always)`), libdeflate-style table entries whose flags
  decide with one `tbnz`; each round's bounds are proven once, in comments.
- **LZMA and xz:** one window allocation, made once and not zeroed, its room capped at 4 MiB (`LZMAWindow.defaultRoomLimit`)
  and sized from the stated size when there is one.
- **bzip2's run expansion** tightened (`BZip2Decoder.expand`).
- **Consolidations:** `CodecWorkspace`/`GrowableWorkspace` (`Workspace.swift`), one `pmull` fold for CRC-32 and CRC-64
  (`CRCFold.swift`), bzip2's CRC tables as a literal, DEFLATE's zlib and gzip framing on `DeflateFormat`, one `LZHash`,
  `HuffmanCodeBuilder.canonicalCodewords`, `likely`/`unlikely` shared at `package` level. No row moved for these alone.
- **`Decompressor`/`DecompressionFormat`**, one decoder over every format, LZMA and xz state made on the first streaming
  call (a whole-buffer decode no longer builds two probability models). New rows: `Decompressor xz -6 dickens: 1 MiB out`
  (618 M, the same as `LZMA stream xz -6 dickens: 1 MiB out`) and `Allocations:Decompressor_every_format` (0).
- **Writers' preconditions** (`IntegerFields.swift`, `ConvertibleFromBytes`): the per-value rows in `BytesBenchmarks`
  didn't move (the agent's own A/B; that target wasn't in this run).

| Row (Bytes) | Instructions old → new | Change | Time, round 1 / round 2 |
|---|---|---|---|
| Inflate dickens / samba / x-ray / xml | 129 / 159 / 187 / 22 M → 78 / 102 / 120 / 14 M | −35.8 to −39.5% | dickens 11.0 → 11.0 ms; others −5 to −9% |
| Inflate Main.js / Main.css / JSON 119 KB | 25 M / 1,970 K / 537 K → 16 M / 1,230 K / 335 K | −36.0 to −37.8% | −6.5 to −7.3% / −1.2 to −5.6% / −7.3 to −9.5% |
| Inflate gzip and zlib rows | | −33.3 to −37.9% | −3.8 to −8.7% |
| Inflate … streaming 4 KB / 64 KB | | −34.6 to −38.6% | −2.8 to −10% |
| Inflate … history 1 MB | | same as `decompressAll` | |
| Inflate64 Main.css, x-ray | 1,970 K, 188 M → 1,230 K, 120 M | −36.2 to −37.7% | −11 to −14% |
| Inflate JSON 1.6 KB (and gzip) | 30 K (31 K) → 27 K | −10.0% (−12.9%) | −1.4% |
| BZip2 decode -9 mozilla / samba / JSON 119 KB / xml | | −9.7 / −3.5 / −2.8 / −1.7% | mozilla −2.2 / −3.1% |
| BZip2 decode -9 dickens, x-ray | 640 M, 638 M | 0 | |
| LZMA decode -6, LZMA/xz streaming | | 0 to +0.3% | within ±2% |
| Deflate 1/6/9, Brotli q5 encoding, CRC-64 | | 0 | within the rounds' spread (±5%) |

Against the references in the same run: DEFLATE now runs fewer instructions than libdeflate (dickens 78 M against 94 M,
0.83x; samba 0.90x, x-ray 0.95x, Main.js 0.84x, JSON 119 KB 0.87x) and 0.68–0.78x zlib's, and its time matches
libdeflate's on dickens and samba (11 and 15 ms), 4–6% behind on x-ray, xml, and Main.js. The instruction cut is
large and the time cut small because the loop is bound by load latency and mispredictions (`Tools/counters`), not by
instruction count. bzip2 is 0.48–0.59x libbz2's instructions; LZMA 0.98–1.14x liblzma's.

The LZMA window's memory shows in NativeZip's rows (Bytes' compression rows don't record it): peak resident memory
for a 32 MB xz entry 58–60 → 30–33 MB, LZMA 52–54 → 30–33 MB, six fewer mallocs per decode stream (8 → 2 per `Inflate +
CRC` row) at no instruction cost. Every allocation gate reads 0.

## The second cleanup pass (2026-11-22, late, M1 Max; baselines `lend-old` → `lend-new`, `pass2-old-{1,2}` → `pass2-new-{1,2}`)

HEAD (425420e) against the working tree. `lend-*` are one round over the rows the lending and dedup changes touch (TLS
sealing, scrypt, RSA, LZFSE, zstd); `pass2-*` are two interleaved rounds of `CompressionBenchmarks`' LZMA and
`Decompressor` rows, run beside Disk's, NativeAEA's, and NativeZip's suites on an otherwise idle machine.

- **`LentMutableSpan` and `MutableRawSpan.withLentBytes`** (`Lending.swift`): initialized memory lent to parallel
  workers to read and write in place, beside `LentMutableBytes` (free capacity, uninitialized). TLS sealing's
  `ParallelRecords` and scrypt's `ScryptMemory`, each a hand-written pointer wrapper for the same job, are gone.
- **One copy each:** RSA's limb parsing (`RSALimbs.read<let n: Int>`, which `RSAModulus.read` duplicated), and the
  backward bit reader that Zstandard and LZFSE both had (`BackwardBits.read(_:from:consumed:)` in `ZstdEntropy.swift`).
- **`RelaxedCounters`** (BytesAsync, `Counting.swift`): N relaxed atomic counters in one allocation (a `ManagedBuffer` of
  `Atomic<Int>`, wrapped in an `@unchecked Sendable` struct because `ManagedBuffer` isn't `Sendable`). Disk's writer
  timings and syscall counters and NativeAEA's buffer references used an array of `RelaxedCounter` objects: one
  allocation each, plus the array (Disk's and NativeAEA's RESULTS.md, same date).
- **LZMA's matched literal and tree steps** (`LZMACore.swift`, an agent's work): the matched literal forms the next
  step's four candidate probability indexes two bits ahead and picks between them by the decoded bit, so the next loads
  start one select after it; tree steps pick the child by the comparison (`one ? node1 : node0`) rather than from the
  borrow. The agent's driver, cycles per byte from `proc_pid_rusage` around each decode: −1.8 to −4.1% on every file
  (x-ray 56.74 → 55.10, −2.9%). Branchless normalization was tried again and cost +4 to +12% on x-ray; not kept.

Lending and dedups (`lend-old` → `lend-new`): instructions unchanged at the table's resolution on every touched row
(TLS seal 4 MB, both ciphers, 1/4/8 lanes: 13 M and 36–37 M; scrypt N=2^14: 194–196 M; RSA parse and verify; LZFSE
decode: the 1.6 KB JSON +0.7%, 9,471 → 9,535); times within ±6% both ways (one round).

LZMA (`pass2`, instructions exact in both rounds, times p50 round 1 / round 2):

| Row | Instructions old → new | Time old → new |
|---|---|---|
| LZMA decode -6 x-ray (8.1 MB) | 1.46 → 1.61 G (+9.8%) | 150 → 144 / 148 → 144 ms (−4.0 / −2.7%) |
| LZMA decode -6 mozilla (48.8 MB) | 3.71 → 3.94 G (+6.5%) | 451 → 431 / 446 → 431 ms (−4.4 / −3.4%) |
| LZMA decode -6 samba (20.6 MB) | 974 M → 1.03 G (+5.4%) | 118 → 111 / 116 → 113 ms (−5.9 / −2.6%) |
| LZMA decode -6 dickens (9.7 MB) | 616 → 647 M (+5.0%) | 68 → 67 / 75 → 67 ms |
| LZMA decode -6 xml (5.1 MB) | 122 → 129 M (+5.7%) | 14 ms, both |
| LZMA/xz streaming, 1 MiB out and whole | +4.9 to +9.9% | −1.5 to −6.5% (xml 0 to −6.7%) |
| LZMA/xz streaming x-ray, 64 KiB in | +9.8% | +1.4 / +2.0% (raw), 0 (xz) |
| `Decompressor xz -6 dickens: 1 MiB out` | 618 → 649 M (+5.0%) | −6.9 / −5.6% |

Against the references in the same run: x-ray now 1.26x liblzma's instructions at 0.74x its time (144 against 195 ms)
and 0.80x Compression's time (179 ms); mozilla 1.09x liblzma's instructions, 0.73x its time. The one row that got
slower, x-ray streamed with 64 KiB of input per call, spends more of its time in the careful path near each input's
end, which the change doesn't speed up.

## BytesCompression's `unsafe` on safe APIs (2026-11-23, M1 Max, loaded machine; baselines `safe-comp-before` → `safe-comp-after`)

From the library survey's unsafe-code audit (`Writeups/Library-Survey-2026-11-23.md`, "Unsafe code"): the sites it
called safe now at no cost, then the per-block builders it called likely free. 174 fewer lines with `unsafe` in
BytesCompression (2,155 → 1,981, comment lines left out), every one judged by instruction counts (174 rows of
`CompressionBenchmarks`: every codec's small and mid inputs, xz/LZMA, XXH64, CRC-64, the zero-malloc gates) and
codegen (`Tools/loops` against the old object, `Tools/calls --callee 'stack_chk|assertionFailure|memset|swift_allocObject'`).
Times weren't compared (three other agents were building).

Converted, by pattern (net `unsafe` lines):

| Pattern | Where | Lines | How |
|---|---|---:|---|
| `SIMDMask` and SIMD reinterpretations | `LZBitmapEncoder` 9, `LZBitmapDecoder` 1, `LZVNEncoder` 2 | −12 | `SIMDMask.lanes(as:)` (`bitCast(_storage, to:)`, in `LZCopy.swift`), `mask._storage`, `bitCast` for a vector's lanes. Same loops as before (`Tools/loops`: no line differs in the three files). Not `replacing(with:where:)`: the code's comments record it compiling a lane at a time there. |
| Fills | `BrotliEncoder.reset`, `DeflateCompressor.clear` | −2 | `MutableSpan.update(repeating:)`; `MutableRawSpan.storeBytes(repeating:count:as: SIMD8<Int16>)`, whose loop is 3 instructions per 16 bytes against 4–5: DEFLATE's 1.6 KB rows −11 to −17% (the tables are cleared per call). |
| Hash and CRC | `XXHash64` 11, `CRC64` 6 | −17 | Input as typed elements, `Span<InlineArray<32 or 8, UInt8>>(viewing:)` (byte arrays: any address is aligned), read with `bitCast`; CRC-64's table as a `Span` after `precondition(count == 2048)`, which folds every lookup's check. XXH64's stripe loop 18 → 16 instructions, its tail 12 → 11; CRC-64's word loop 28 → 27. |
| Cold headers and entry points | `XZFormat` 28, `XZDecoder` 25, `LZMA2Decoder` 7, `ZstdEncoder` 10, `ZstdDecoder` 5, `ZstdFormat` 3, `Deflate` 3, `DeflateDecoder` 2 | −83 | Checked `RawSpan.load(fromByteOffset:as:)` (unaligned for integers) and `extracting`; `XZCursor` is `~Escapable` over a `RawSpan`; the xz and LZMA2 chunk loops and `ZstdDecoder.decodeFrames` take the input as a span and hand the hot decoders each chunk's base address; Zstandard's frame header and trailer go through an 18- and a 7-byte `MutableRawSpan`, each made once. |
| Zstandard encoder's per-block builders | `ZstdEncoderEntropy` 49, `ZstdEncoderBlock` 13 | −62 | `normalize`, `normalizeSecondary`, histograms (`count`, `countBytes`), `estimateSize`, `isValid`, the Huffman description's weights, the FSE description's counts, the cost functions: spans made once per call from the workspace (`CodecWorkspace.pointer(_:as:)`, +2), with a precondition on `maximumSymbol` that folds the loops' checks. |

Tried and reverted (or replaced), with what each cost:

- **Shrinking spans** (`rest = rest.extracting(droppingFirst: 32)`, checked loads at constant offsets) for XXH64 and
  CRC-64: +2 instructions an iteration in the main loops (18 → 20, 28 → 32) and +3 to +4 in the tails (the
  null-base `csel` and the count update). The typed-element views replaced them.
- **Typed elements read through `element.span.bytes.load`**: the `InlineArray` copy put a stack protector in
  `XXHash64.hash`, `XXHash64.update`, `CRC64.update`, and `countBytes` (4–6 instructions a call): CRC-64's 64-byte
  row +1.4%. `bitCast(element, to: UInt64.self)` keeps the word in a register (no protector; the row is now −3.8%).
  `bitCast` to `SIMD2<UInt64>` for 16-byte blocks moved lanes out of a vector register (`umov`) in the histogram
  loop: 8-byte words instead.
- **The Huffman tree on spans** (`sort`, `quickSort`, `buildTree`, `limitHeight`, `buildCodes`; about 50 lines): node
  indexes come from the data (parents, sorted positions, the sentinel at −1), so the checks stay: `buildTree`'s merge
  loop 31 → 44 instructions, about 2–3 K a new table, Zstandard's 1–4 KB bodies +2 to +6%. Reverted (a comment at the
  call says why).
- **The FSE table build on spans** (`ZstdFSETable.build`, about 25 lines): `cumulative[symbol]` and `states[slot]`
  per cell keep their checks: about 4 K instructions a block with new sequence tables, 4 KB bodies +4%. Reverted.
- **The FSE description's stores to a `MutableRawSpan`**: about 20 instructions a symbol (the main loop 120 → 142),
  up to 1 K a block. The stores went back to the pointer; the counts' loads stay checked (their checks fold).
- **A `CodecWorkspace.span(_:of:count:)` accessor borrowing the workspace**: a span borrowed from `self.workspace` in a
  `mutating` method can't outlive the access ("lifetime-dependent variable escapes its scope"). Replaced by
  `pointer(_:as:)` and `MutableSpan(_unsafeStart:count:)` at each use.

Not done, and why: the survey's other fills (26) fill raw pointers into workspaces and outputs inside hot or pointer
functions, so a span would need an unsafe creation per fill (no fewer `unsafe`); `CodecWorkspace`/`GrowableWorkspace`
array-backed (and the windows' `RawSpan(_unsafeBytes:)`): the hot loops take `base` as a raw pointer, which an array
can lend only inside `withUnsafeMutableBytes`, and `GrowableWorkspace` memory past what's written is uninitialized
(`zeroed: false`), so a safe accessor over it could read uninitialized bytes; the streaming stash units (Zstandard's
`unit`/`finishUnit`, xz's window) return bytes from the input or the stash, a lifetime on both from a `mutating`
method; the decoders' table builders (`ZstdEntropy`, LZFSE, bzip2) index by decoded values like the FSE build and
Huffman tree above, not attempted after those measured.

Instructions, exact minimums of each row's samples (`minNonZeroValue` of the unslimmed histograms; `bench-table`'s 3
digits hide these):

| Row | Before | After | Change |
|---|---:|---:|---:|
| Deflate 1 JSON (1.6 KB) | 148,108 | 123,598 | −16.6% |
| XXH64 64 B (×16 K) | 2,458,842 | 2,131,162 | −13.3% |
| XXH64 1 MB | 591,197 | 525,675 | −11.1% |
| Deflate 6 JSON (1.6 KB) | 221,334 | 196,798 | −11.1% |
| CRC-64 64 B (×16 K) | 4,736,247 | 4,556,024 | −3.8% |
| Zstd decode L3 xml 64 KB (frames carry XXH64 checksums) | 284,566 | 280,506 | −1.4% |
| Zstd decode L3 xml (5.1 MB) | 28,699,140 | 28,366,430 | −1.2% |
| Zstd encode L1 body dickens 64 KB | 2,251,091 | 2,246,533 | −0.2% |
| CRC-64 1 MB | 296,361 | 296,317 | 0.0% |
| LZMA decode -6 xml (5.1 MB) | 129,094,346 | 129,081,849 | 0.0% |
| LZBITMAP encode xml (64 KB × 16) | 23,091,489 | 23,091,489 | 0 |
| LZVN encode xml (64 KB × 16) | 56,681,072 | 56,681,012 | 0.0% |
| Zstd encode L1 body Main.html | 120,071 | 120,365 | +0.24% |
| Zstd encode L3 body Main.js 1 KB | 56,360 | 56,558 | +0.35% |
| Inflate gzip JSON (1.6 KB) | 27,028 | 27,136 | +0.40% |

The worst rows: Zstandard's encoder on 1–4 KB bodies moves −0.1 to +0.35% (+40 to +300 instructions a frame; its
64 KB and larger rows −0.1 to −0.2%, from the histogram); `Inflate gzip JSON` +108 instructions, where the gzip
header's two checked loads account for a few. Rows whose code didn't change moved as much in the same run (BZip2 JSON
+89, Brotli decode JSON +30, LZFSE decode JSON +30), so these are at the noise floor. Every zero-malloc gate still
reads 0; the default tests and the touched codecs' bulk suites (Zstandard, xz/LZMA, LZ encoders, DEFLATE, gzip
members) pass.

**Adversarial review (five reviewers, given the diffs and not these notes).** Differential runs against the old code
(about 237,000 malformed and truncated streams, every hash and CRC length at every start offset, Zstd frames at levels
1–4 against libzstd) found no change in behavior. Two findings, fixed:

- `DeflateCompressor.clear`'s `storeBytes(repeating:count:as: SIMD8<Int16>.self)` requires the span's start aligned
  for `SIMD8<Int16>` (16 bytes; it rebinds memory), while a `UniqueArray<Int16>` promises 2. It held only because the
  allocator gives 16; a probe at offset 2 or 8 traps in debug ("self must be a properly aligned pointer"), and in
  release it's undefined. Now the start's alignment is checked once: aligned (always, in practice), the same
  3-instruction loop; otherwise unaligned `storeBytes(of:toByteOffset:as:)` (8 instructions per 16 bytes: its checks
  don't fold). Tried first: `InlineArray<8, Int16>` (aligned as `Int16`) compiled back to one 2-byte store per entry.
  **For later:** make the compressor's tables generic over their store stride (typed as groups of 8 entries), so a
  misaligned type can't be written in the first place.
- `ZstdHistogram.count` zeroed the whole counts span, not `maximumSymbol + 1` entries; `buildTable` passes 256 entries
  for at most 53 symbols, so every block cleared about 2.5 KB more. Bounded again.

## From the swift-binary-parsing comparison: sub-spans, bulk reads into arrays, review fixes (2026-12-06, M3 Ultra; baselines `m3u-1205-after` → `bpc-1206-after`, `bpc-1206-after2`)

What `BinaryParsingComparison/COMPARISON.md` found on Bytes' side, then an adversarial review of the primitives and
macros. The comparison's own rows are in `BinaryParsingComparison/RESULTS.md` (same date).

- **Sub-spans built from the base pointer** (`_bytes(from:byteCount:)`, used by `read(byteCount:)`, `remainingBytes`,
  `readRemainingBytes`, the sections, the typed-span read, and the terminated reads). `RawSpan.extracting(unchecked:)`
  computes its count as `upper − lower` with an overflow check behind the range's precondition, so a constant-length
  section's fields kept their checks.
- **`read(_:_:count:) -> [T.Integer]`**: a counted table of integers through `append(addingCapacity:)` and the
  existing `read(_:_:into:)`. 127 K instructions, 14 µs for 196,608 `UInt32`s against 2,365 K, 76 µs appending in
  `forEach`.
- **`readArray(count:minimumElementByteCount:_:)`**: checks the count against what the input can hold before
  reserving; appends below 256 elements, writes in place from 256; restores the cursor on any throw.
- **Review fixes:** a negative `maxCount` in `nextSpan(maxCount:)` moved the cursor before the span (clamped once per
  chunk); `@BinaryRecord`'s `write(to:)` checks capacity once and rewinds on a throw; `@BitFields`' `init(parsing:)`
  rewinds when its validation throws; an integer field wider than its type is a compile-time error; the `BitField<Int>`
  setter's range check is a `precondition`.

Instructions, `m3u-1205-after` → `bpc-1206-after` (every row that moved more than 2%):

| Row | Before | After | Change |
|---|---:|---:|---:|
| Fields: Bytes, fixed-size records | 200,000 | 144,000 | −28.0% |
| Prefixed sections: 64 KB, `readSectionIfComplete(prefixedBy:_:)` | 71,000 | 53,000 | −25.4% |
| Prefixed sections: 64 KB, `read(sectionPrefixedBy:)` | 75,000 | 57,000 | −24.0% |
| Fields: Bytes | 286,000 | 264,000 | −7.7% |
| Fields: Bytes, entries in `atomically` | 286,000 | 264,000 | −7.7% |
| Fields: Bytes, entries between `position` and `rewind(to:)` | 292,000 | 270,000 | −7.5% |
| ASCII: 20,000 log lines, `read(_:asciiDigits:)` | 5,063,000 | 4,702,000 | −7.1% |
| Fields: `LittleEndianBytesReader` | 290,000 | 270,000 | −6.9% |
| Fields: Bytes, entries in `atomically`, body in the closure | 454,000 | 432,000 | −4.8% |

**The clamp's cost, and where it went.** Clamping the limit inside `_forEach` (`max(0, min(limit, …))`) cost
`for`-`in` over `Byte3`, `Byte5`, `Byte6`, and `Byte7` 8.6–8.9% more instructions (`bpc-1206-after`: `Byte3`
4,002 K → 4,346 K), since `nextSpan`'s limit isn't a constant. Clamped once per chunk in the two `nextSpan(maxCount:)`
implementations instead (`bpc-1206-after2`), those rows are back within 0.1% of before. `for`-`in Bit` (+0.8%:
31.41 M → 31.67 M) and `Crumb` (+1.0%) moved in both runs and didn't move back without the clamp. Not traced.

Every other row is within ±2%. Tests: Bytes, BinaryParsingComparison, MQTT, NativeAEA, HTTPBytes, BytesCompression,
Native7z, NativeMacEncodings, Disk, and NativeArchives pass. NativeZipArchive passes except
`AppleDoubleTests/restoresALinksAttributes`, whose `com.apple.provenance` read-back on a symlink fails in this
session's shell (the same entry's other attribute is restored, so the AppleDouble parse is right).

## The parsing plan: new reads, their adopters, and fixes (2026-12-06, M3 Ultra, Swift 6.4.4; baselines `bpc-1206-after2` → `parsing-1206-after`)

The 2026-12-06 parsing work: fixes for the review's five bugs, new API with adopters in every client,
the macros' gaps, and cleanups; the clients' numbers are in their own RESULTS.md (`pr-1206-before` →
`parsing-1206-after`). (The `restoresALinksAttributes` failure above was the test's: Disk never restores
provenance, and only untracked processes took that branch. Fixed in the test.)

New rows, each against the hand-written form it replaces (`ParsingAdditions.swift`), in one run:

| Work | New API: instructions, time | By hand: instructions, time |
|---|---:|---:|
| Record table: 5,461 × 12 B | `readArray(of:count:)`: 132 K, 6.2 µs | reserve and append: 208 K, 12 µs |
| Signed samples: 21,845 × `Byte3` | `read(_:asSigned:_:count:)`: 78 K, 5.1 µs | one read each: 437 K, 40 µs |
| 15-byte needle in 64 KB, partial matches every 16 B | `firstByteOffset(of: RawSpan)`: 67 K, 2.7 µs | first byte, then compare: 362 K, 51 µs |
| Names of 3–40 B in 64 KB, ASCII | `read(utf8TerminatedBy:)`: 153 K, 24 µs | scan, then validate: 322 K, 18 µs |
| Names of 3–40 B in 64 KB, a quarter with é | `read(utf8TerminatedBy:)`: 348 K, 25 µs | scan, then validate: 443 K, 23 µs |
| QUIC varints of 1–8 B in 64 KB | `read(.quic)`: 592 K, 34 µs | HTTPBytes' switch: 382 K, 20 µs |
| LEB128 of 1–4 B | `read(.leb128())`: 1,417 K, 64 µs (2,010 K before the protocol change) | — |

- **QUIC varints stay 1.55× a hand loop's instructions.** The loop is fully inlined (no witness call since the
  protocol's `decode` stopped throwing, 831 K → 500 K), but `read(_:)` then gained a check of the conformer's byte
  count against what remains (`UInt(n &- 1) < UInt(remaining)`, so a wrong conformer traps instead of reading past
  the span): LLVM merges the decode's two failure returns into the success path's tail, so the check stays, 3
  instructions a value (about 10% of the row; 500 K → 592 K in all, LEB128 1,350 K → 1,417 K). Kept: the protocol is
  public. A decode switching on the tag (`first >> 6`) instead of the length
  compiled to 43 instructions against 40.
- **Terminated names: half the instructions, and slower in this binary.** The ASCII path set the reader's offset from
  the result's `count`, so the next read waited on the standard library's `UTF8Span(unchecked:isKnownASCII:)`, an
  out-of-line call: in a probe (`~/Scratch/bytes-bench-1206.noindex/probe`, the same fixture, min of 5 × 200 runs)
  22.8 µs against 17.5 by hand. Advancing by the scan's offset instead: 18.9–19.2 µs. The benchmark binary still reads
  24 against 18 after the fix (its loop has the new offset update, checked in the disassembly): code placement there,
  not work. Not chased further.
- **`ASCIISet.contains`**: 16 → 9 instructions, branch-free (the vector as two words, a select, a shift; indexing a
  `SIMD16` by a variable shifted 128 bits). HTTPBytes' token loop: 19 → 12 instructions a byte (its two-word map: 11).
- **The macros' generic members** (`init(parsing:)` and `write(to:)` over any cursor mode) are
  `@export(implementation)` in public types (`@inlinable` in `package` ones, swiftlang/swift#90225), so clients no
  longer link unspecialized copies.
- Every row in `bpc-1206-after2` (bandwidth, fields, prefixed sections) is within ±1% in instructions.

Tests: every package's full suite passes (Bytes 574, BytesCompression 513, Disk 183, NativeAEA 136, HTTPBytes 275,
NativeZipArchive 86, Native7z 51, NativeMacEncodings 36, NativeArchives 29, MQTT 21, BinaryParsingComparison 19,
CryptoComparison 12, SocketStream 7 through its toolchain); no warnings except SocketStream's known `-dyld_env`.

## API additions: hex and decimal digits, LEB128's 2-byte path, positioned reads (2026-12-06, M3 Ultra, Swift 6.4.4; baselines `api-leb128-off` → `api-leb128-pair`, `api-digits-1`)

`Writeups/Bytes-API-Additions-2026-12-06.md`: what the parsing plan's adopters asked for, after an adversarial review.

| Work | New: instructions, time | Before: instructions, time |
|---|---:|---:|
| 20,000 chunk sizes (1–4 digits ¾ of them, then 8, 12) | `asciiHexDigitsUpTo: 15`: 1,185 K, 102 µs | 8 digits, then 8 more: 1,787 K, 121 µs |
| 20,000 decimal fields of 1–5 digits | `Int(asciiDigits:)`: 1,040 K, 39 µs | inlined loop: 962 K, 58 µs; out of line: 1,143 K, 64 µs |
| 20,000 decimal fields of 6–8 digits | `Int(asciiDigits:)`: 1,002 K, 37 µs | inlined loop: 1,602 K, 85 µs; out of line: 1,782 K, 111 µs |
| 20,000 decimal fields of 9–18 digits | `Int(asciiDigits:)`: 2,888 K, 180 µs | inlined loop: 2,648 K, 158 µs; out of line: 2,826 K, 165 µs |
| LEB128 of 1–4 B, `read` | 2-byte path inline: 1,059 K | out of line: 1,417 K |
| LEB128 of 1–4 B, `requiringMinimal` | 1,181 K | 1,556 K |
| LEB128 of 2 B, `read` | 722 K, 33 µs | 2,198 K, 82 µs |
| LEB128 of 2 B, `requiringMinimal` | 820 K, 34 µs | 2,361 K, 67 µs |

- **Decimal: fewer instructions isn't faster.** At 1–5 digits the word path (two overlapping loads, the SWAR check
  and combination) runs 8% more instructions than an inlined loop and takes two thirds of its time: the loop's exit
  depends on a length that varies field to field, and mispredicts. The review's probe (one length per run, so no
  mispredictions) had the loop ahead at 1 digit; mixed lengths are what headers have. 9 digits and more first kept
  the loop, out of line: 2–9% more instructions and 9–14% more time than the old forms (the dispatch on the count).
  The two-word path below replaced it for 9–16.

### `Int(asciiDigits:)` for 9–16 digits in two words (baselines `api-digits-1` → `api-digits-2`)

The last 8 digits from one load, the 1–8 before them from a load at the start shifted to the word's top, both
checked in one test (the two add-and-OR checks ORed: one branch), each combined, then `high × 10⁸ + low`. Inline,
like the 1–8 path; 17–19 digits keep the loop. One run:

| Fields of | `Int(asciiDigits:)` | Inlined loop | Out-of-line loop |
|---|---:|---:|---:|
| 9–16 digits (new row) | 1,202 K, 48 µs | 2,443 K, 140 µs | 2,621 K, 156 µs |
| 9–18 digits (a quarter 18) | 1,840 K, 91 µs (2,888 K, 180 µs before) | 2,648 K, 154 µs | 2,826 K, 174 µs |
| 6–8 digits | 942 K, 37 µs (1,002 K, 37 µs) | 1,602 K, 88 µs | 1,782 K, 114 µs |
| 1–5 digits | 979 K, 40 µs (1,040 K, 39 µs) | 962 K, 50 µs | 1,143 K, 63 µs |

2.9× the inlined loop's speed at 9–16 digits, half its instructions. The 1–8 rows lost 6% of their instructions
with the same times: the dispatch's new shape, not new work.
- **Hex: one read of up to 15 digits.** The second word is loaded only after 8 digits and with 16 bytes left; 8
  digits and fewer than 16 bytes go a digit at a time from the start (the review: gating the whole path on 16 bytes
  sent short tails to the loop).
- **LEB128's 2-byte path: 46 → 22 instructions per 2-byte value, +2.5 per 1-byte value.** The third exit (beside
  the 1-byte return and the out-of-line call) costs the 1-byte path's callers a couple of moves: MQTT's parse rows,
  whose lengths are all 1 byte, +0.4–1.1% (`MQTT/Benchmarks/RESULTS.md`). Even at about 5% 2-byte values. One
  `UInt16` load or two byte loads: the same counts. The LEB128 rows' times are from two runs (the 2-byte row is new;
  "before" is the same code with the path disabled).
- **Positioned reads** (`RawSpan.read(_:_:at:)`, `read(_:at:)`): no row (the review: no adopter reads in a loop);
  `Tools/calls` shows the offset's conversion folded for `Int` (PCAPNG's magic) and `UInt64` (NativeZip's ZIP64
  record, one specialized out-of-line `read`).
- **`ByteLanes.notMatching(_:)`**: HTTPBytes' prototype moved here, the same code (its token, URI, and
  registered-name scans).

## ASCII validation (2026-12-07, M3 Ultra, Swift 6.4.4; baseline `ascii-validation-1`)

New rows in `Scan.swift`: `!containsByte(where: { $0.nonASCII })` (Bytes' ASCII check, and the first pass of
`UTF8Span(validating:excluding:)`) against the standard library's `UTF8Span(validating:)` on random ASCII. Each
iteration scans 16 times.

| Input | `containsByte(where: nonASCII)` | `UTF8Span(validating:)` |
|---|---:|---:|
| 64 KB (L1) | 329 K, 33 µs (32 GB/s) | 298 K, 9.5 µs (111 GB/s) |
| 1 MB (L2) | 5,247 K, 542 µs (31 GB/s) | 4,723 K, 164 µs (102 GB/s) |
| 64 KB, 0xFF at 1 KB | 329 K, 36 µs (whole input) | 132 K, 5.9 µs (stops early) |

- **The loop is latency-bound**: 5 instructions per 16 bytes, each `orr.16b` waiting on the last, so 16 bytes every 2
  cycles at any size. The instruction counts are about equal; the times are 3.5× apart.
- **A probe outside the repository, best of 7, GB/s**, each variant in its own `@inline(never)` function:

  | Bytes | `containsByte` | 8 blocks, 1 accumulator | 4 blocks, 4 accumulators | 8 blocks, 4 accumulators | stdlib |
  |---:|---:|---:|---:|---:|---:|
  | 64 | 26 | 21 | 35 | 20 | 17 |
  | 1 K | 54 | 120 | 135 | 143 | 85 |
  | 16 K | 34 | 71 | 133 | 132 | 105 |
  | 64 K | 32 | 65 | 127 | 125 | 113 |
  | 1 M | 32 | 63 | 106 | 107 | 104 |
  | 64 M | 31 | 63 | 78 | 78 | 78 |

  Four accumulators over 64 bytes (two `ldp q`, 11 instructions per iteration) are 4× the current loop in L1 and
  match memory bandwidth at 64 MB. 16 bytes and below are unchanged (one block either way). Adopted in another
  shape (passes checked each time rather than accumulators), in the next section.

## `RawSpan.isASCII` and `containsByte(where:)`'s 128-byte passes (2026-12-07, M3 Ultra, Swift 6.4.4; baselines `ascii-scan-before` → `ascii-scan-after`, also in HTTPBytes and MQTT)

- **`containsByte(where:)`**: while more than 128 bytes remain, 128 bytes a pass, the eight blocks' matches
  ORed as a tree and checked every pass (no chain between passes; stops within 128 bytes of a match). The last 16
  to 128 bytes, and all of a span that long, go through the 16-byte loop as before.
- **`RawSpan.isASCII`** (new): the same passes, but from 64 bytes, and its last 1 to 128 bytes are the 64 bytes
  ending at the end, plus the 64 at the pass's offset if more than 64 remain. Bytes tested twice cost a high-bit
  test almost nothing.
- **`UTF8Span(validating:)`** (new, `RawSpan`): `isASCII`, then the standard library's validation. The readers
  without an exclusion (`read(utf8ByteCount:)`, `read(utf8PrefixedBy:_:)`, `read(utf8PaddedTo:)`,
  `read(utf8PrefixedBy: encoding)`) use it in place of `excluding: { _ in .none }`. Disk's name fold uses
  `isASCII` in place of its own 8-byte loop.

| ASCII validation, 16 scans an iteration | `isASCII` | `containsByte(where: nonASCII)` | before (`containsByte`) | standard library |
|---|---:|---:|---:|---:|
| 64 KB (L1) | 166 K, 6.4 µs (165 GB/s) | 166 K, 6.5 µs | 329 K, 36 µs (29 GB/s) | 298 K, 9.6 µs (109 GB/s) |
| 1 MB (L2) | 2,623 K, 152 µs (110 GB/s) | 2,626 K, 147 µs | 5,247 K, 534 µs (31 GB/s) | 4,723 K, 151 µs |
| 4,096 strings of 16–256 B | 3,412 K, 230 µs (3.5 ns each) | 4,129 K, 504 µs | — (new row) | 7,868 K, 514 µs |
| 64 KB, 0xFF at 1 KB | 4.6 K, 0.79 µs | 4.6 K, 0.75 µs | 329 K, 33 µs | 132 K, 5.5 µs |

- **How the shape was chosen** (probes outside the repository, best of 7, one run each):
  - One accumulator per 64-byte tree, tested at the end: 45–49 GB/s (LLVM reassociates the tree into the chain).
    Checking each pass instead: 140 GB/s for 64 bytes a pass, 160–165 for 128 (in L1).
  - Folding the last pass into the loop by clamping the offset (`min(offset + 128, count - 128)`): 92–103 GB/s,
    a chain through the offset.
  - Four clamped blocks for 16–63 bytes: two cycles slower than the 16-byte loop at 16–48 bytes.
  - `SIMD16.max()` for the check compiled to a call.
- **The adversarial review found the first version slow for heavier tests**: ending every span of 64 bytes and
  more with two 64-byte strides tested some bytes twice. For one compare that's free, but for HTTP's token set
  (two `tbl`) it was +59% at 64 B and +75% at 129 B, and for MQTT's wildcards +21% and +53%. The topics row here
  was +28% in instructions. Hence `containsByte` keeps the 16-byte loop for its last 128 bytes and `isASCII` gets
  the strides. The review's harness, old and new back to back, ns per call (code placement moves these ±20% at
  ~2 ns):

  | Test | 32 B | 64 B | 96 B | 129 B | 192 B | 1 KB | 16 KB |
  |---|---:|---:|---:|---:|---:|---:|---:|
  | `nonASCII`, before | 1.27 | 2.01 | 2.50 | 3.24 | 3.97 | 17.8 | 481 |
  | `isASCII` | 1.43 | 1.52 | 1.51 | 1.84 | 1.84 | 6.0 | 101 |
  | `matching(0x0A)` before → after | 1.27 → 1.41 | 2.01 → 2.01 | 2.50 → 2.50 | 3.23 → 2.25 | 4.03 → 2.99 | 17.9 → 9.9 | 482 → 159 |
  | MQTT wildcard or NUL | 1.35 → 1.47 | 2.50 → 2.50 | 2.99 → 2.99 | 3.73 → 3.48 | 4.47 → 4.71 | 29.9 → 21.9 | 949 → 347 |
  | HTTP field value stops | 1.51 → 1.55 | 2.50 → 2.50 | 2.99 → 2.99 | 4.22 → 4.29 | 5.21 → 5.95 | 37.1 → 26.3 | 974 → 411 |
  | HTTP token set (`notMatching`) | 1.58 → 1.66 | 2.50 → 2.50 | 3.15 → 3.23 | 4.47 → 4.83 | 5.78 → 6.33 | 28.3 → 29.9 | 492 → 474 |

  The token set doesn't gain: two `tbl` per block keep it bound by the vector pipes, and the per-pass check adds
  to them (+6–10% from 129 B to 1 KB).
- **The pass loop is behind `unlikely(count > 128)`**: placed inline, spans of 16–128 bytes took a branch around
  it, 10–20% at 32–96 bytes. Moved aside, what's left is the compare, 2–3 instructions a call: the 64-byte topics
  row +7% in instructions (647 K → 692 K), MQTT's parse and encode rows +1–2% (a topic is checked twice: as UTF-8
  and for wildcards), HTTPBytes ±0.3% (NIOHPACK's +4% is in code that doesn't use Bytes). Their times moved
  −2% to +15% between the two runs, within the drift (the +15% row: +1.9% instructions).
- **Code size**: `containsByte` now inlines the test 11 times (3 before). The review measured HTTPBytes'
  `__text` +5.4% (+9.7 KB) for the first version, which inlined it 19 times.

### GB/s from 128 B to 64 MiB, against the article's steps (2026-12-07)

A sweep like the article's chart: one program outside the repository (`@inline(never)` functions over one array of
random printable ASCII). Each point is the best of 9 rounds with the methods taking turns, each round about 10 MB
(at least one pass), then the better of two runs. The article's steps are written in Swift: the early-exit byte loop,
the byte loop that ORs everything and tests once, and SWAR with 8-byte words. "Bytes before" is the 16-byte
one-accumulator loop this change replaced. GB/s:

| Input | `isASCII` | `containsByte` | `UTF8Span` | OR loop | SWAR | Bytes before | Early exit |
|---|---:|---:|---:|---:|---:|---:|---:|
| 128 B | 57.7 | 32.5 | 27.3 | 51.9 | 20.4 | 37.1 | 3.3 |
| 256 B | 103.9 | 57.7 | 45.1 | 74.2 | 25.3 | 47.2 | 3.5 |
| 512 B | 137.6 | 86.5 | 64.9 | 115.4 | 98.9 | 51.9 | 3.8 |
| 1 KiB | 160.7 | 129.9 | 86.5 | 135.2 | 135.7 | 55.1 | 3.9 |
| 2 KiB | 171.2 | 159.4 | 103.8 | 144.3 | 150.4 | 44.8 | 4.0 |
| 4 KiB | 178.4 | 172.5 | 93.1 | 141.1 | 146.4 | 41.8 | 4.0 |
| 8 KiB | 183.4 | 180.5 | 96.2 | 143.2 | 147.2 | 36.6 | 4.0 |
| 16 KiB | 177.7 | 174.4 | 109.2 | 136.3 | 138.0 | 34.4 | 4.0 |
| 32 KiB | 183.4 | 181.6 | 116.0 | 132.7 | 133.7 | 33.4 | 4.0 |
| 64 KiB | 185.8 | 185.0 | 121.7 | 131.0 | 131.5 | 32.9 | 4.1 |
| 128 KiB | 181.9 | 181.3 | 123.0 | 129.2 | 129.2 | 32.6 | 4.0 |
| 256 KiB | 113.7 | 113.9 | 110.9 | 113.2 | 114.1 | 32.5 | 4.0 |
| 512 KiB | 115.0 | 115.2 | 113.1 | 114.6 | 114.7 | 32.5 | 4.1 |
| 1 MiB | 115.4 | 115.6 | 114.2 | 115.1 | 115.3 | 32.5 | 4.0 |
| 2 MiB | 115.8 | 115.8 | 114.7 | 115.4 | 115.7 | 32.5 | 4.0 |
| 4 MiB | 113.7 | 113.7 | 112.9 | 113.7 | 113.7 | 32.5 | 4.0 |
| 8 MiB | 112.8 | 111.4 | 110.8 | 110.6 | 109.0 | 32.4 | 4.0 |
| 16 MiB | 110.1 | 110.0 | 109.5 | 110.3 | 110.7 | 32.4 | 4.0 |
| 32 MiB | 107.8 | 108.0 | 107.1 | 105.6 | 106.1 | 32.4 | 3.9 |
| 64 MiB | 89.3 | 97.5 | 86.7 | 95.6 | 90.2 | 32.4 | 3.9 |

- **In L1 (to 128 KiB), `isASCII` peaks at 185.8 GB/s**, about 46 bytes a cycle at the performance cores' 4.05 GHz.
  The article estimates 48 bytes a cycle (three 16-byte loads) as the M3's L1 limit. Past L1, every vectorized method runs at the same ~110–115 GB/s,
  the cache's pace, not the code's.
- **LLVM vectorizes the article's branchless byte loop on its own**: 130–144 GB/s in L1, faster than Bytes' old
  hand-written SIMD loop at every size. That loop's single accumulator was the only thing slower than plain Swift.
  `isASCII` beats the vectorized byte loop by 19–42% from 1 KiB to 128 KiB, and by 11% at 128 B.
- **The standard library** reaches 123 GB/s in L1 and matches the rest beyond it. Below 1 KiB it pays a call:
  27 GB/s at 128 B against `isASCII`'s 58.
- **The early-exit byte loop stays scalar** (a compare and a branch per byte): 3.3–4.1 GB/s, the article's 2.5 GB/s
  baseline on a faster core.

## `UTF8Span(validating:)` for text that isn't ASCII: Keiser and Lemire's lookups (2026-12-07, M3 Ultra, Swift 6.4.4; baselines `utf8-validation`, `utf8-validation-portable`)

`UTF8Span(validating: RawSpan)` and `(validating:excluding:)` checked ASCII inline and handed anything else to the
standard library, whose validator (`StringUTF8Validation.swift`) tests the whole input for ASCII 32 bytes at a time,
then, if any byte isn't, starts over at byte 0 a byte at a time: 2–4 GB/s for an input with one accent anywhere. Now
an inline scan (`_asciiPrefixBound`, `isASCII`'s 128-byte passes keeping where they stopped) finds the ASCII prefix,
and an out-of-line validator (`UTF8Validation.swift`) checks the rest with Keiser and Lemire's lookup algorithm
(simdjson's, simdutf's): per 16 bytes, three `tbl` lookups on nibbles of the byte and the one before, a check that
leads two and three bytes back are followed by continuations, about 13 vector instructions; 64-byte stretches of
ASCII skipped. Times for 16 validations (µs), Bytes and the standard library in one run, the machine idle:

| Input | Bytes | Standard library | Bytes GB/s | Standard library GB/s | Instructions |
|---|---:|---:|---:|---:|---|
| 64 KB ASCII | 6.42 | 9.50 | 163 | 110 | 174 K vs 298 K |
| 64 KB ASCII, é in the last 2 bytes | 6.92 | 269 | 152 | 3.9 | 178 K vs 7.64 M |
| 64 KB, é every 100 B | 50 | 360 | 21.0 | 2.9 | 1.13 M vs 7.43 M |
| 64 KB, all 漢 (3-byte) | 66 | 536 | 15.9 | 2.0 | 1.41 M vs 11.0 M |
| 4,096 strings of 16–256 B, each with an é | 1,078 | 3,521 | | | 21.0 M vs 70.0 M |

- **7–8× on text that isn't ASCII, 39× when only the end isn't**, 1.5× on ASCII (the standard library's 32-byte
  test), 3.3× on short strings, where a string costs about 16 ns against 54.
- **The loop is at its instruction count**: `Tools/loops` says `vector128` with no calls, 15 `tbl` per 64 bytes
  (12, and 3 in the ASCII branch's boundary check). 16 GB/s is 4 cycles per 16 bytes: ~13 vector instructions on 4
  pipes.
- **Four error accumulators**, one per block of a 64-byte stretch: one would be the latency chain of the ASCII scans
  (an `orr` per block). An ASCII stretch after one that wasn't checks its first block only, for a sequence the
  stretch before left unfinished; one at the end is checked on the last three bytes.
- **Portable builds use the standard library from the ASCII prefix on.** A lane at a time, the lookups cost what
  its byte loop does (`Portable`: 0.96–1.24× its time, a first run on a loaded machine), so where `ByteLanes.isLookupVectorized` is false
  the standard library validates the bytes after the prefix: 38× when only the end isn't ASCII, the same 1.5× on
  ASCII, within 3% on dense text, 7% slower on the short strings (the inline scan, then the standard library's own).
- **Clients' ASCII strings**: MQTT's parse rows take 0.1–1% fewer instructions (3% copying strings) than
  `ascii-scan-after` (MQTT's `utf8-validation` baseline); encode rows are unchanged.
- **Review**: an adversarial review compared the initializers with the standard library on every input of 0–3 bytes,
  boundary bytes in 4- and 5-byte inputs, 43 M fuzzed inputs in all three builds, and under AddressSanitizer: no
  difference. Seven mutants (dropped checks, table bytes, loop bounds) each fail `UTF8ValidationTests`. Its notes
  taken: portable builds use the standard library; `excluding:` scans for excluded bytes before validating.

### GB/s from 128 B to 64 MiB (2026-12-07)

The ASCII sweep's program (best of 9 interleaved rounds, the better of two runs; scratch program, data on the
results page) with Bytes' `UTF8Span(validating:)` added, and three valid UTF-8 inputs at every size:

| Input | é every 100 B: Bytes | Swift | All 漢: Bytes | Swift | é at the end: Bytes | Swift |
|---|---:|---:|---:|---:|---:|---:|
| 128 B | 13.7 | 3.3 | 10.8 | 1.8 | 13.7 | 3.0 |
| 1 KiB | 20.2 | 3.3 | 15.5 | 2.0 | 66.7 | 3.7 |
| 8 KiB | 20.7 | 3.3 | 16.2 | 2.0 | 150.4 | 3.8 |
| 64 KiB | 21.5 | 3.3 | 16.2 | 2.0 | 169.8 | 3.9 |
| 128 KiB | 21.3 | 3.3 | 16.2 | 2.0 | 172.2 | 3.9 |
| 1 MiB | 21.4 | 3.4 | 16.2 | 2.0 | 115.4 | 3.9 |
| 64 MiB | 21.3 | 3.3 | 16.1 | 2.0 | 89.8 | 3.8 |

- **On ASCII, Bytes' `UTF8Span(validating:)` peaks where `isASCII` does**: 185.2 GB/s against 185.9 at 64 KiB,
  134.0 against 160.2 at 1 KiB, 37.1 against 64.9 at 128 B (about 1.5 ns more a call), the standard library 27.3 to
  121.8. The 163 GB/s in the table above is package-benchmark's median of 16 calls with `blackHole` between them, the
  same harness that puts `isASCII` at 161 (`Scan: ASCII validation, 64 KB (x16), isASCII`, 6.50 µs): a harness's
  difference, not the code's.
- **Text that isn't ASCII runs at the lookups' pace at every size**, 16–21 GB/s from 4 KiB to 64 MiB, under every
  cache's bandwidth; the standard library's byte loop, 2–4 GB/s, likewise. With only the end not ASCII, Bytes follows
  the ASCII curve down to memory's pace.

### What else the ASCII and UTF-8 work changed (2026-12-07)

Instruction counts, the commit before the work (a worktree of `6f6aee6`) against the working tree, run back to back
(baselines `utf8-ab-head` → `utf8-ab-work`; MQTT's and HTTPBytes' `ascii-scan-before` → `utf8-validation`,
`ascii-scan-after`). The clients' strings are short ASCII (topics, names, keys), where validation was already cheap.

- **HTTPBytes**: 181 of 183 rows within 0.5%; Host values +1.3%, NIOHPACK's decoder (no Bytes code) +4.1%.
- **MQTT**: +1.0–1.6% instructions on the Bytes rows (the 128-byte passes cost +1–2%, the UTF-8 initializer took back
  up to 1%); times within the runs' drift.
- **BinaryParsingComparison**: "MQTT PUBLISH stream: Bytes" +6.3% instructions (2.49 M → 2.65 M) yet 130 → 115 µs in
  two of three alternating rounds (`utf8-ab-head2`…`work3`) and level in the third, whose control row was also slow:
  probably ~10% faster, not settled. BPList, PCAPNG, PNG, ELF: unchanged (BPList's −4.3% is rounding, 22–23 M both
  ways in the alternating rounds).
- **Bytes' terminated-name rows**: identical; `read(utf8TerminatedBy:)` doesn't go through the initializers.
- **NativeZipArchive**: nothing attributable; every row past ±1% is a file-system row, and the floor rows, which
  validate no names, moved 9–10% themselves.

## AES decryption, CBC, and `PBKDF2.Chain` (2026-12-10, M3 Ultra, macOS 27.2.1, Swift 6.4.4; BytesCompression baselines `cbc-before` → `cbc-after`, `cbc-portable`)

Minimums (instructions; time on a loaded machine):

| Row | Bytes | CommonCrypto |
|---|---:|---:|
| AES-128-CBC decrypt 1 MB | 1.45 M, 52 µs | 1.72 M, 55 µs |
| AES-256-CBC decrypt 1 MB | 1.97 M, 71 µs | 2.29 M, 73 µs |
| AES-256-CBC decrypt 64 B x16384 (reset per message) | 3.46 M, 119 µs | 9.04 M, 396 µs |
| Portable build: AES-128 / AES-256-CBC decrypt 1 MB | 70.3 M, 3.62 ms / 95.6 M, 4.99 ms | |

- **Batching** (`Tools/loops`, `Tools/counters`, AES-256 1 MB): no variant spills (keys in registers, 4 `ldp` and 4
  `stp` per 8 blocks); 8 and 12 blocks with the ciphertexts kept in registers and 12 re-loading them: 397 M cycles over
  the run; 8 re-loading, stored last to first (in place without saving them), 448 M, processing-bound. Kept: 8 in
  registers, then 4, then 1.
- **Portable**: 1.16× (AES-128) and 1.20× (AES-256) counter mode's time (CTR: 3.12 and 4.17 ms).
- **Regression guard**: the CTR, GCM, and TLS rows' instructions unchanged (largest move +510 of 3.0 M, GCM open
  16 KB); PBKDF2-HMAC-SHA1 x1000 1.355 M → 1.317 M (−2.8%: U and T in locals in `Chain.iterate`); scrypt N=2^14 and 2^20
  unchanged (193.6 M, 12.39 G).
- **Constant time**: `Tools/ct-check` (six secrets) same in the default, `Portable`, and no-C builds for
  `cbc-decrypt-key`, `cbc-decrypt-data` (16 KiB per operation), `cbc-decryptor-key`, `pbkdf2-chain`; the positive
  control `p256-verify-control` differs. `Tools/calls --loads --callee 'table indexed'` finds none in the new code (all
  three builds) and 24 in Native7z's former table decryptor.

## The archive formats' shared layer, phase A (2026-12-10, M3 Ultra, Swift 6.4.4; baselines `leb-before` → `leb-after`)

`NativeArchives/ARCHITECTURE.md`, "The shared extractor shape", phase A: BytesAsync's `AsyncSegmentBufferPool`,
`AsyncOrderedByteBudget`, `AsyncByteBudget`, `forEachClaimed`, and `withBackgroundWork` (moved from NativeRar and
Native7z, measured when they adopt them); Bytes' `LEB128.truncatingOverflow`,
`forEachRecord(… stoppingAtIncompleteRecord:)`, `rethrowing(as:_:)`, `RawSpan.utf8ValidPrefixByteCount`, and
`[UInt8].append(_:as:)`.

The only hot path changed is LEB128's out-of-line decode, which now takes the lenient flag (tested only on a tenth
byte). The strict reads, p50 instructions, same machine, one run each (times drift between runs):

| Row | Before | After | Change |
|---|---|---|---|
| LEB128: 1-4 B, read | 1,059 K | 1,041 K | −1.7% |
| LEB128: 1-4 B, read(requiringMinimal: true) | 1,181 K | 1,170 K | −0.9% |
| LEB128: 2 B, read | 722 K | 720 K | −0.3% |
| LEB128: 2 B, read(requiringMinimal: true) | 820 K | 819 K | −0.1% |

## Bytes API review parts A and B (2026-12-16, M3 Ultra, Swift 6.4.4; baselines `partab-a-old` → `partab-b-old` → `partab-new` → `rec6-fixes`)

Instructions (`Writeups/Bytes-API-Review-2026-12-15.md`, "Measurements"):

| Row | before A | after A | after B | after fixes | Change |
|---|---|---|---|---|---|
| Base64: Encode 64 B (BytesReader → BytesWriter) | 20 M | 23 M | 23 M | 20 M | 0 |
| Base64: Encode 1 KB (BytesReader → BytesWriter) | 3,889 K | 4,069 K | 4,069 K | 3,877 K | −0.3% |

- A wrote Base64's padding as `write("==")`; `write(_: StaticString)`'s `@inline(__always)` was declined in the
  encoder (a call, the literal unfolded): +15% at 64 bytes. It's `@inline(always)` now.
- BytesCrypto's rows (AEADs, hashes, KDFs, P-256/P-384, RSA, X.509, TLS) are within 0.3% across A and B, including
  `integer(at:byteCount:_:)` in the DER, X.509, and RSA readers.

## `RawSpan.countBytes`: counting matches without leaving the vector registers (2026-12-17, M3 Ultra, Swift 6.4.4; no baseline saved, one run)

Counts of `matching(_:)` tests in 1 MB of random 7-bit bytes (each delimiter about 1 in 128), sixteen times an
iteration; per MB:

| Row | Time per MB | GB/s | Instructions per MB |
|---|---|---|---|
| Newlines and commas, byte loop with wrapping adds (LLVM vectorizes it, one counter each) | 265 µs | 4.0 | 4,250 K |
| Newlines and commas, `countBytes(_:_:)` | 17.1 µs | 61 | 335 K |
| Newlines alone, `countBytes(where:)` | 9.8 µs | 107 | 201 K |

- Each 16-byte block's comparison (all ones where a lane matched) is subtracted from a counter of byte lanes, so a
  match adds 1 without leaving the vector unit; the counters are summed (widened to 16 bits) every 255 passes of 64
  bytes, before a lane could wrap. The inner loop is 8 `cmeq` and 8 `sub` per 64 bytes for two tests, 4 and 4 for one
  (the second test's counters, which a constant `.none` never changes, are removed); gated in `codegen-gates.tsv`.
- Four counters per test are the point. With one (FastSwiftExamples' step 3, a hand-written `SIMD16` loop: 30 µs per
  MB, 33 GB/s), each `sub` waits 2 cycles for the last: a 16-byte block every 2 cycles, 32 GB/s at 4.05 GHz. With four,
  the four vector pipes bound it: 4 operations per block for two tests is 16 bytes a cycle, 65 GB/s, measured 61; one
  test is 2 operations a block, 130 GB/s on paper, held to 107 by the L2's 114 GB/s (Tools/probe mem bandwidth, 1 MB).
- The last 1 to 15 bytes are tested in the block ending at the span's end, its lanes already counted cleared; spans
  under 16 bytes are gathered a byte at a time, their unused lanes cleared (a test for zero would count them).
  `ByteCountTests` checks every length through 300 at four alignments and the flushes; breaking the clear or the
  255-pass limit fails them.

## AES-GCM's tail: nine steps written out, not a loop (2026-12-21, M3 Ultra, macOS 27.3.1, Swift 6.4.4; `CryptoTiming`, interleaved minimums)

`AESGCM.aggregate` looped over a tail's one to nine blocks, relying on LLVM to unroll it. From six blocks on it no longer
did, and a loop indexes the nine-entry power tables by a variable, which copies them to the stack for every block. The
steps are now written out, each guarded by `index < count`, which folds where the count is a constant.

| AES-128, bytes | Open, cycles | Seal, cycles |
|---|---|---|
| 16 | 103 → 78 | 82 → 79 |
| 64 | 113 → 96 | 94 → 93 |
| 80 | 228 → 101 | 217 → 95 |
| 127 | 344 → 137 | 319 → 115 |
| 1,350 (a TLS record) | 806 → **682** | 802 → **665** |

AES-192 and 256 at 1,350 bytes with the key schedule: open 1,537 → 1,404 and 2,276 → 2,133 cycles, seal 1,545 → 1,417
and 2,272 → 2,163. The regression this repays was 727 → 806 at 1,350 bytes, open, from the same day's batch loops; tails
of 81–127 bytes had copied the tables since 2026-11-29. Constant-time gates 39 of 39; the suites pass in all three builds.

## WebSocket's masks: a repeating four-byte key (2026-12-27; Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 10 to 14)

`MutableRawSpan.xor(repeating:from:)`, `xorFindingASCII(repeating:from:)`, and `update(copying:xoringRepeating:from:)` over 256 KB in pieces that begin one byte further each,
as frames do. µs and (thousands of instructions), medians; no allocations (`Allocations:Masking:…`).

| Pieces | In place | In place, finding ASCII | Copied |
|---|--:|--:|--:|
| 16 B | 20 (428) | 30 (707) | 25 (575) |
| 125 B | 8.5 (98) | 9.1 (180) | 10 (127) |
| 1 KB | 7.7 (56) | 7.5 (72) | 8.5 (58) |
| 64 KB | 5.9 (41) | 5.9 (56) | 7.3 (41) |

- Up to 128 bytes: one, two, or four vectors from each end, which overlap, and no loop. Longer: 256 bytes a step, then 64, then the last 64, for which `codegen-gates.tsv` has
  four rows.
- Whether all of it is ASCII costs instructions, but from 1 KB on no time: UTF-8 needn't be checked in a second pass then.
- From 2,048 bytes on vectors are stored on their own alignment. The kernel alone, in place, from any other place in a line than its start: −28% time at 2 KB, −37% at 16 KB,
  −43% at 64 KB, −27% at 1 MB, by the same instructions and a few. At 1 KB it's −24% alone, but in whole frames 1 to 3% less received and 2% more sent: hence not from there.
