# Extremely fast Swift: what passed the fastest C, C++, and Rust, and how

Swift has a reputation for being safe and pleasant, and for losing to C when every cycle counts. We rewrote the jobs in
which every cycle does count: reading PNG and JSON, encrypting, decompressing, parsing HTTP, moving data through
sockets. In most of them the Swift code now beats the fastest libraries we could find in any language. This page lists
the largest wins, explains the handful of techniques that produced them, and says where others are still ahead.

**What Bytes is.** Bytes is our Swift package for binary data: cursors that read and write it, checksums, cryptography,
JSON, TLS, and QUIC. Packages for compression, images, HTTP, and file systems are built on it, and programs on those: an
archive app and its command-line tool (Unwrap), and Swift versions of `curl`, `iperf3`, and `ping`. No algorithm in them
is written in C. C headers appear only to name single processor instructions and system calls that Swift can't reach by
itself.
<!-- src: AGENTS.md "Repository" and "Swift-native primitives" -->

**How to read it.** Section 1 has all the wins on one page. Section 2 takes the most instructive ones in turn: what
makes the job slow, and the idea that made it fast. Section 3 goes through the techniques by themselves, each with code
and a measurement, so that you can use them in programs of your own. Section 4 is how we know, and section 5 where we
lose. Each win links to the document that explains it in full.

**The machine.** Numbers come from an Apple M3 Ultra (24 performance and 8 efficiency cores, 256 GB) with macOS 27.3.1
and Swift 6.4.4, in release builds. All contenders do the same work in turn on the same input. Where only an Apple M1
Max (8 performance and 2 efficiency cores) was measured, the text says so.
<!-- src: Tools/machine --line; the 2026-12-31 sections cited below -->

## Contents

- [1. The wins on one page](#1-the-wins-on-one-page)
- [2. The wins, one by one](#2-the-wins-one-by-one)
- [3. The techniques](#3-the-techniques)
- [4. How we know](#4-how-we-know)
- [5. Where others are ahead](#5-where-others-are-ahead)
- [Glossary](#glossary)
- [Further reading](#further-reading)

## 1. The wins on one page

Each row compares our code with the fastest other that does the same work. "1.36x" means that the other needs 1.36 times
as long, or as many processor cycles. A value below 1 means that the other one is faster. Everything in the first four
groups runs on one core.

<!-- viz: ext-scoreboard -->
| Group | Job | Fastest other | Ours is |
|---|---|---|--:|
| Images and text | PNG decoded, 104 images | zune-png (Rust) | 1.36x |
| | PNG encoded, fastest setting, and smaller files | `png` (Rust) | 1.3x |
| | JSON checked | glaze (C++) | 2.12x |
| | JSON read into a tree | glaze (C++) | 1.32x |
| | JSON written from a tree | yyjson (C) | 1.29x |
| | JSON read into enums | sonic-rs (Rust) | 1.64x |
| | Base64 decoded, 9 of 10 sizes | simdutf (C++) | up to 2.1x |
| | Base64 encoded | simdutf (C++) | 0.68–0.93x |
| The web | HTTP/1 request heads | verilith-http (Rust) | 1.38x |
| | The same, against a parser in wide use | picohttpparser (C) | 3.21x |
| | HPACK, a request's fields decoded | cursed-http (C) | 1.34x |
| | HTTP/3, a request and its response | nghttp3 (C) | 2.27x |
| | Chunked body, for each chunk of 1 KB | httparse (Rust) | 2.85x |
| | URLs taken apart | ada (C++) | 1.36x |
| | Requests of 38 bytes | hparse (Zig) | 0.50x |
| Cryptography | AES-128-GCM, 1 MB | AWS-LC (C and assembly) | 1.16x |
| | ChaCha20-Poly1305, 16 KB | BoringSSL (C and assembly) | 1.41x |
| | P-256 signature | BoringSSL | 1.45x |
| | P-521 signature | CryptoKit | 15.1x |
| | ML-KEM-768, opening a shared key | BoringSSL | 2.47x |
| | A certificate read | Security (macOS) | 4.05x |
| | X25519 shared secret | AWS-LC | 0.91x |
| Compression | Zstandard decoded, all 37 cases | libzstd (C) | 1.06–1.27x |
| | LZMA decoded | liblzma (C) | 1.30–1.43x |
| | bzip2 decoded | libbz2 (C) | 2.3–5.9x |
| | LZFSE encoded | Apple's Compression | 1.27–3.3x |
| | DEFLATE decoded, large text | libdeflate (C) | 0.91–0.99x |
| | DEFLATE encoded at level 6, most inputs | libdeflate (C) | 0.83–0.93x |
| Whole programs, all cores | RAR, 7 volumes | unrar | 17.7x |
| | Xcode's `.xip` expanded | `xip` (macOS) | 4.49x |
| | 64 kinds of 7z archive, on average | 7-Zip | 2.30x |
| | A ZIP of an SDK, 6,649 items | ripunzip (Rust) | 2.50x |
| | 1 GB over TLS 1.3, processor time | curl | 2.88x |
| | Datagrams over loopback, bytes a second | iperf3 | 2.34x |
| | WebTransport sessions opened | web-transport-quinn (Rust) | 1.45x |
<!-- /viz -->
<!-- src: ImageComparison/RESULTS.md "Everything on the M3 Ultra (2026-12-31)" (544 and 400 Mpx/s; `.fastest` 1.3 times png's fastest); JSONComparison/RESULTS.md 2026-12-31 (4.13/1.95, 0.939/0.709, 3.86/3.00, 0.976/0.596); Bytes/Benchmarks/RESULTS.md 2026-12-31, evening (Base64: decode 0.47 to 1.14, encode 1.08 to 1.48); HTTPComparison/RESULTS.md 2026-12-31 (cycles: 210/290/674; 940/1,260; 794/1,802; 7.06/20.1; 148/201; 44.8/22.5); CryptoComparison/RESULTS.md 2026-12-31, evening, and its rows (AES-128-GCM seal 1 MB 307,967/356,863; ChaCha20-Poly1305 seal 16 KB 22.94 M/32.29 M; P-256 sign digest 30.90 M/44.92 M; P-521 sign digest 157,695/2,387,967; ML-KEM-768 decapsulate 11.52 M/28.39 M; X.509 parse G3 1,488,895/6,033,407; X25519 1.10); BytesCompression/RESULTS.md 2026-12-31, night (Zstd decode 0.79 to 0.94; LZMA 0.70 to 0.77; BZip2 0.17 to 0.43; LZFSE encode 0.30 to 0.79; Inflate; Deflate 6 1.08 to 1.24 on most); Unwrap/COMPARISONS.md 2026-12-31 (sg2 0.424/7.505; xip 11.140/50.049; SDK zip 0.186/0.466); Native7z/RESULTS.md 2026-12-31, evening (2.30); swurl/RESULTS.md 2026-12-31 (1 GB to /dev/null, TLS 1.3: CPU 0.17/0.49); swerf/RESULTS.md 2026-12-31 (UDP -b 0: 13.80 and 32.27 Gbit/s); WebTransportComparison/RESULTS.md 2026-12-31 (1,321 and 909 sessions/s) -->

Three complete counts put the rows in proportion. Of 154 things that our cryptography was compared in, it is ahead in
136, level in 9, and behind in 9. Of 39 jobs of an HTTP library, it is first in 35. Of 287 comparisons of compression
codecs it is ahead in 189, level in 26, and behind in 72, most of those against libdeflate.
<!-- src: CryptoComparison/RESULTS.md 2026-12-31, evening; HTTPComparison/RESULTS.md 2026-12-31; BytesCompression/RESULTS.md 2026-12-31, night -->

## 2. The wins, one by one

### 2.1 PNG: sixteen rows at once

A PNG file doesn't store pixels. It stores how far each byte is from a guess, and the guess is made from the pixel to
the left, the one above, and the one between them. To undo that, a decoder needs the pixel on the left before it can
make the next one. That is a **dependency chain**: a sequence of steps of which each waits for the one before. A modern
core can start eight or more instructions in every cycle, but along a chain it can't use them. Making one pixel with the
best known sequence of instructions takes 13 cycles from start to end on an M1 Max, so a decoder that goes along a row
gets one pixel every 13 cycles, however wide the processor is.
<!-- src: LESSONS.md "PNG in groups of rows (2026-12-29)" (Paeth 13 cycles, M1 Max); Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv (instructions started 9.4 a cycle) -->

The way out is to look across the chain instead of along it. The pixel on the left belongs to the same row, but the rows
are independent of each other, apart from the one above. If every row runs one pixel behind the row above it, all pixels
that a step makes have what they need already.

<!-- viz: ext-stagger -->
Four rows of eight pixels. Each cell has the number of the step that makes it.

| One row after another | px 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| row 0 | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 |
| row 1 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 |
| row 2 | 16 | 17 | 18 | 19 | 20 | 21 | 22 | 23 |
| row 3 | 24 | 25 | 26 | 27 | 28 | 29 | 30 | 31 |

| Each row a pixel behind | px 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| row 0 | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 |
| row 1 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 |
| row 2 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 |
| row 3 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 |

The first way takes 32 steps, the second 11, and a step takes as long in both.
<!-- /viz -->

BytesImage does this with sixteen rows: four registers of four rows each. The chain is as long as before, but sixteen of
them are in flight, and on the M1 Max a pixel costs 1.3 cycles instead of 13. Over a suite of 104 images the whole
decoder, decompression included, makes 544 million pixels a second on one core. The next fastest makes 400 million, and
the one in macOS 128 million.
<!-- src: LESSONS.md "PNG in groups of rows (2026-12-29)"; ImageComparison/RESULTS.md "Everything on the M3 Ultra (2026-12-31)", native, "all of the suite" -->

*In full: [Fast Images in Swift](../BytesImage/WRITEUP.md#5-undoing-the-filters).*

### 2.2 A compressed stream cut where it has no marks

Nearly every PNG, ZIP, and `.gz` holds one DEFLATE stream. Its symbols have different lengths in bits, and most of them
say "copy what stood 5,000 bytes ago". You can't start reading in the middle, because you don't know where a symbol
begins, and you don't have the text it copies from. So one stream is usually one core's work.

Ours is several cores' work, with a guess and a repair. A thread looks for a place in the middle where a block could
begin, and decodes from there as if the unknown text before it were zeros. Single characters come out right. Copies from
the unknown part come out wrong, and the thread notes them. When the piece before is done, the true text is known, and
the noted copies are made again, in order. That is a small part of the work, since copying is the cheap half. And a
wrong guess can't do harm: a piece counts only if the piece before it ends exactly where this one began.
<!-- src: LESSONS.md "One DEFLATE stream on several cores (2026-12-29)" -->

One `.gz` file that the command-line tool took 0.191 s for now takes 0.067 s. macOS's `gzip` takes 0.229 s, and
`rapidgzip`, which was written for this one purpose, 0.091 s with twice as many cores busy. Large PNGs gain in the same
way: with 8 threads the suite above decodes at 1,452 million pixels a second.
<!-- src: Unwrap/COMPARISONS.md 2026-12-31 ("one file, gz": 1.5.0 0.191, 1.6.0 0.067 (4.1 CPU/wall), rapidgzip 0.091 (8.3), gzip (macOS) 0.229); ImageComparison/RESULTS.md 2026-12-31 -->

*In full: [Fast Images in Swift](../BytesImage/WRITEUP.md#7-several-cores-for-one-image).*

### 2.3 JSON: a grammar checked without asking what a byte is

A usual JSON parser looks at a byte, decides what it is, and jumps to the code for it. The processor has to guess each
jump before it knows the byte, and each wrong guess costs about 18 cycles, in which it could have done more than a
hundred other things.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv (branch mispredict 17.7 cycles; 9.4 instructions started a cycle) -->

BytesJSON reads 64 bytes at a time and asks each question of all of them at once. "Which are quotation marks?" gives a
64-bit number with a 1 at each. From then on the text isn't looked at any more: whether a comma stands in a string,
whether a value follows a colon, and whether brackets are where they may be are ANDs, ORs, and shifts of such **masks**.

<!-- viz: ext-masks -->
The sixteen bytes `{"a":"x,y","b":7` and the masks made from them, a bit for each byte:

| | `{` | `"` | `a` | `"` | `:` | `"` | `x` | `,` | `y` | `"` | `,` | `"` | `b` | `"` | `:` | `7` |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| is it a quote? | · | 1 | · | 1 | · | 1 | · | · | · | 1 | · | 1 | · | 1 | · | · |
| in a string | · | 1 | 1 | · | · | 1 | 1 | 1 | 1 | · | · | 1 | 1 | · | · | · |
| is it a comma? | · | · | · | · | · | · | · | 1 | · | · | 1 | · | · | · | · | · |
| a comma that counts | · | · | · | · | · | · | · | · | · | · | 1 | · | · | · | · | · |

"In a string" has a 1 wherever the number of quotes up to there is odd: one instruction, a multiplication without
carries, gives that for all bytes. The comma in `x,y` is in a string, so the last mask, "a comma, and not in a string",
leaves it out.
<!-- /viz -->

On average over twenty texts a check of the whole grammar runs at 4.13 GB/s on one core, and 1.95 GB/s is the best of
the others. With a line of JSON for each record, all cores together read 52.8 GB/s.
<!-- src: JSONComparison/RESULTS.md 2026-12-31 (validate; lines, 50 MB, on all cores) -->

When a program wants all the values in types of its own, masks aren't the fastest way, and BytesJSON has another: a
macro, `@JSONRecord`, writes a reader for each type when the program is compiled. Section 3.8 has more on that.

*In full: [Vectorized JSON in Swift](../Bytes/JSON.md#3-second-step-the-grammar-on-masks).*

### 2.4 HTTP: a request in 210 cycles

What a browser sends ahead of a request is a few hundred bytes of text, the head. HTTPBytes finds and checks every line,
name, and value of a head in 210 cycles, averaged over 401 real ones of 579 bytes: two or three bytes a cycle, 19
million heads a second on one core. It uses masks, as for JSON, but of two kinds only: one marks the bytes that can end
a line, the other those that can't be in a name. A name ends at the first 1 of the second mask, its value at the next 1
of the first, and "the next 1" is one instruction.
<!-- src: HTTPComparison/RESULTS.md 2026-12-31 (401 requests, 232 KB: 52.0 ns, 1,160 instructions, 210 cycles); HTTPBytes/WRITEUP.md, the walk -->

Then the names have to be known: is this `content-length`? About 120 names matter, and comparing with each is out of the
question. A **perfect hash** computes from a name's length and five of its bytes the one place in a table where it could
be. One comparison settles it.
<!-- src: HTTPBytes/Sources/HTTPBytes/FieldName.swift, HTTPFieldName -->

No request allocates memory, over HTTP/1, HTTP/2, or HTTP/3. An HTTP/3 request with its response costs 794 cycles of
framing. nghttp3, the library in curl, takes 1,802 and eight allocations.
<!-- src: HTTPComparison/RESULTS.md 2026-12-31, HTTP/3 client, 1,000 exchanges -->

*In full: [Fast HTTP Networking in Swift](../HTTPBytes/WRITEUP.md).*

### 2.5 Encryption: past hand-written assembly

AES-GCM protects most of what is sent over the internet. It is two jobs for each block of 16 bytes: encrypt it, and add
it to a running checksum that nobody without the key can forge. Processors have instructions for both. The fastest
libraries contain assembly that was written by hand, by specialists, over many years.

On 1 MB our Swift needs 0.73 of BoringSSL's cycles and 0.86 of AWS-LC's. What's remarkable is the count of instructions:
ours executes 4% more than BoringSSL's. They are in a better order. A core can start four vector instructions in a
cycle, but the ten rounds of AES are a chain: each waits about three cycles for the one before. With eight blocks under
way at once, a third of the places still stay empty. The checksum's multiplications run on the same units, and they fit
exactly into these gaps. So the two jobs are interleaved, instruction by instruction.
<!-- src: CryptoComparison rows of 2026-12-31, evening: AES-128-GCM seal 1 MB, cycles 307,967 / 420,351 (BoringSSL) / 356,863 (AWS-LC), instructions 2,455,551 / 2,363,391 / 2,248,703 -->

<!-- viz: ext-stitch -->
A sketch of four vector units over the cycles, with four of AES' ten rounds for eight blocks, and sixteen products for
the checksum.

| | Cycles 0–1 | 2 | 3–4 | 5 | 6–7 | 8 | 9–10 | 11 | 12–15 |
|---|---|---|---|---|---|---|---|---|---|
| One after the other | round 0 | empty | round 1 | empty | round 2 | empty | round 3 | empty | products |
| Interleaved | round 0 | products | round 1 | products | round 2 | products | round 3 | products | (done) |

One after the other takes 16 cycles, and a third of the places stay empty until the rounds are over. Interleaved it
takes 12.
<!-- /viz -->
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/insn.tsv (aese latency 2.68, 2.69 a cycle with 8 chains and 4.00 with 16; pmull 4.00 a cycle): the sketch rounds the latency to 3 -->

Small messages gain most, because there the work around the cipher counts. A packet of 1,350 bytes takes a fourteenth of
the cycles that CryptoKit needs, which allocates an object for each, and 0.80 of AWS-LC's.
<!-- src: the same rows: AES-128-GCM seal 1,350 B, cycles 534,015 / 7,299,071 (CryptoKit) / 667,135 (AWS-LC) -->

The largest margin is P-521, a curve for signatures at the highest security level. A signature takes 40 µs, and 633 µs
with CryptoKit. No special instruction is behind that. All arithmetic on the curve is done modulo its prime, 2⁵²¹ − 1,
and that prime has the friendliest shape there is: what overflows past bit 521 is added at the bottom, and the remainder
is done. Our field is written for this one shape, and a signature adds up points from a table that was made once instead
of computing each from the one before.
<!-- src: the same rows: P-521 sign digest 157,695 cycles, 39,583 ns; CryptoKit 2,387,967 cycles, 633,343 ns; LESSONS.md "A comb for every NIST curve (2026-12-28)" -->

All of this takes the same number of instructions for every key, which a test checks, so that the time a signature takes
reveals nothing.
<!-- src: Bytes/ct-gates.tsv through Tools/ct-check -->

*In full: [Fast, Safe Cryptography in Swift](../Bytes/CRYPTO-OPTIMIZATION.md); the mathematics is in [From Bits to
Ciphertext](../Bytes/CRYPTO-FOUNDATIONS.md).*

### 2.6 Archives: writing what is ready, wherever it belongs

A 7z archive of one 2 GB file took our tool 6.6 s, and 7-Zip 1.2 s, although all cores were supposed to decode. The
blocks of the file were decoded by many tasks and written by one, in the order of the file. Each decoder had room for a
few pieces of its block, and then had to wait until the writer came to them. So the blocks were in fact decoded one
after another.

More memory would have hidden that. What solved it was to give up the order: the writer takes whichever piece is ready,
and writes it where it belongs in the file. The checksum of the file is put together at the end from those of the
pieces, which mathematics allows.

<!-- viz: ext-any-order -->
A sketch, time from left to right, with four decoders and one writer. Written in order: decoder 1 decodes its block and
the writer writes it. Decoders 2 to 4 fill the room they have and wait. Only when block 1 has been written does decoder
2 go on, then 3, then 4. In any order: all four decode to the end without waiting, and the writer alternates between the
blocks.
<!-- /viz -->

It takes 1.06 s now, with a quarter of 7-Zip's memory. Over 64 archives of every kind that 7-Zip writes, ours is faster
on each one, 2.3 times on average.
<!-- src: Native7z/RESULTS.md "2026-12-31: one large file, written in any order" (6.59 s → 1.06 s, 638 MiB; 7-Zip 1.16 s, 2,638 MiB) and "2026-12-31, evening: every archive against 7-Zip" (64 of 64, geometric mean 2.30) -->

With many small files the limit is elsewhere: making a file takes the file system longer than filling it, and it makes
files no faster with 32 threads than with 5 or 6. So a limited number of tasks may touch the file system, and everything
that is only computing happens outside that limit. That is how Xcode's 27.3 `.xip` is expanded in 11.1 s, where macOS's
`xip` takes 50.0 s.
<!-- src: Unwrap/COMPARISONS.md 2026-12-31 (xip); Disk/RESULTS.md "2026-12-30: five lanes and six passes, again" -->

*In full: [From archive to disk](../Disk/APFS.md) and [Inside Unwrap](../Unwrap/UNWRAP.md).*

### 2.7 Sockets: asking the kernel less

On a fast connection most of a program's time is spent in the kernel, and much of that on being called at all. The best
way to speed up network code is to call less often and to take more each time.

Our version of `iperf3`, the usual tool for measuring networks, sends up to 64 datagrams with one system call, and
receives as many. Over loopback it moves 32.3 Gbit/s in datagrams of 16 KB and loses none. `iperf3` moves 13.8 Gbit/s
and loses half. For a stream it tells the kernel how many bytes are worth waking up for, and reads them all at once.
That takes 77 ms of processor time for each GB, both ends together, and `iperf3` takes 140 ms.
<!-- src: swerf/RESULTS.md 2026-12-31 (UDP -b 0; TCP, first pass and both ms/GB) and 2026-12-30 (256 KB, 64 datagrams of 16,332 bytes) -->

The `curl` in Swift adds TLS to the same approach: many records are received, decrypted in place, and written to the
file in a few calls. 1 GB over TLS 1.3 costs it 0.17 s of processor time. Homebrew's `curl` takes 0.49 s.
<!-- src: swurl/RESULTS.md 2026-12-31, TLS 1.3, 1 GB to /dev/null -->

*In full: [Fast Networking in Swift](../Bytes/NETWORKING.md).*

### 2.8 Codecs: faster than the reference they were written from

Zstandard, LZMA, bzip2, Brotli, and Apple's own formats each have a reference library that the format's authors made
fast. Ours decode Zstandard faster than libzstd in all 37 cases, by 6 to 27%, LZMA 1.30 to 1.43 times as fast as
liblzma, and bzip2 2.3 to 5.9 times as fast as libbz2.
<!-- src: BytesCompression/RESULTS.md 2026-12-31, night -->

bzip2 shows how. Its last step follows a path through a table of 3.6 MB: each byte's entry says where the next byte's
entry is, in no order that a cache could foresee. A step takes as long as the second-level cache needs to answer, about
30 cycles, and nothing can overlap, since only the answer says what to ask next. But a path can be walked in pieces. We
mark places at even distances in the table, start a walk at 24 of them at once, and put the pieces in order when they're
done. Then 24 answers are on their way at the same time, and a step that took 7.6 ns takes 0.8 ns (on an M1 Max).
<!-- src: BytesCompression/Benchmarks/RESULTS-bzip2.md, "What worked" (7.6 ns a step for one chain, 0.8 for 24; 2026-11-19, M1 Max); Bytes/OPTIMIZATION.md, "Overlap dependent loads" -->

*In full: [Fast Swift for Binary Data](../Bytes/OPTIMIZATION.md).*

### 2.9 Every core, without a traffic jam

Starting 32 tasks is easy. Keeping 32 cores busy is another matter: tasks wait for each other, results have to come out
in order, memory has to stay within bounds, and the file system mustn't be crowded. Our packages share one set of tools
for it. Workers take the next piece of work from a counter, so that nobody has a share that turns out to be longer.
Memory is granted in the order in which it will be needed. A task that has to wait gives its thread back and costs no
allocation.

The effect is largest where the tools we compare with use one core. A RAR archive in 7 volumes expands in 0.42 s with
10.9 cores busy on average, where `unrar` takes 7.5 s. But even limited to one core, ours takes 3.8 s.
<!-- src: Unwrap/COMPARISONS.md 2026-12-31, "sg2 RAR5, 7 volumes" (0.424 s, 10.9; one decoder 3.799; unrar 7.505) -->

*In full: [Every core, no waiting](../Bytes/CONCURRENCY.md).*

### 2.10 Starting: what isn't loaded costs nothing

A command-line tool is often started for a few milliseconds of work. Then what counts is what happens before `main`. A
Swift program that imports Foundation, Apple's library for files, dates, and much else, makes the system load 734
libraries. Without it there are 99.

`unwrap list` on a small archive takes 4.9 ms from start to end, where it took 6.2 ms with Foundation. Of each launch's
instructions a fifth is gone. The tools do without Foundation altogether: bytes, files, numbers, and times come from
Bytes and from the system's own calls.
<!-- src: Unwrap/RESULTS.md "2026-12-30: the tools without Foundation, and one argument parser" (6.21 → 4.89 ms; 99 libraries, not 734; 70.2 → 57.0 M instructions) -->

## 3. The techniques

None of these needs unsafe code in the program that uses it, and most don't need it in the library either. Each has the
idea, what Swift offers for it, and what it was worth in one case.

### 3.1 Borrow bytes, don't own them

The obvious type for bytes is an array. Each time a piece of it is passed on as an array of its own, memory is
allocated, bytes are copied, and a counter of references is kept. A parser that does this for each field spends its time
on bookkeeping.

A **span** is a reference to bytes that somebody else owns. The compiler proves that it doesn't outlive them, so no
counter is needed, and a part of a span is two numbers. All our readers take spans, and give spans back:

```swift
var reader = BytesReader(packet.bytes)          // borrows the packet: no copy
let length = Int(try reader.read(UInt16.self))  // two bytes, in network order
let name = try reader.read(byteCount: length)   // a RawSpan into the packet, not a new array
```
<!-- src: Bytes/Sources/Bytes/BytesReader.swift -->

Where the result has to go somewhere, the caller says where. A PNG is decoded into the caller's memory, a message is
sealed in place. That's most of the distance between our AES-GCM and CryptoKit's on small packets.

### 3.2 Keep what the loop changes in registers

A register answers at once, memory after four cycles at best. A loop that keeps its position in memory pays that in
every round, and since each position depends on the last one, nothing else can hide it.

Swift keeps a local variable in a register as long as no other function can see it. A method that changes `self` and
isn't **inlined**, meaning that its code isn't put in place of the call, gets the address of `self`, and then everything
in it has to be in memory. So hot state lives in local variables, small functions in a hot loop are marked
`@inline(__always)`, and what happens rarely goes into a function of its own, which is given values and not the state.

The last point is easily forgotten. A receive buffer had gained four instructions, for a statistic that's rarely needed.
They made the function around them too large for the compiler to inline, and every small write became two calls. Out of
line, the four instructions cost nothing:

```swift
public mutating func compact() -> Bool {
    guard _start > 0 else { return false }   // the usual case: one comparison, inlined
    _moveToFront()                           // the rare one: a call
    return true
}

@inline(never)
mutating func _moveToFront() { … }
```
<!-- src: Bytes/Sources/Bytes/Buffers.swift, abbreviated; HTTPBytes/RESULTS.md "2026-12-31: a buffer's rare part out of line" -->

An HTTP/2 frame went from 426 instructions and 55 cycles to 336 and 44.
<!-- src: HTTPBytes/RESULTS.md, the same section, "HTTP/2, 16 MB sent" -->

### 3.3 Work on sixteen bytes at once

The vector registers of a Mac hold 16 bytes, and an instruction works on all of them in the time of one. A core can
start four of those in a cycle. Swift has the types for it (`SIMD16<UInt8>`), and for the instructions that it has no
name for we use one-line C functions that the compiler replaces by the instruction itself.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv (vector ops 4.0 a cycle) -->

The most useful of them is `tbl`, which looks up 16 bytes in a table at once. A table can be a list of places, and then
`tbl` is any rearrangement: RGB to RGBA is one instruction for four pixels. It can be a list of properties, and then
`tbl` classifies 16 characters. This is the whole prediction of a PNG's hardest filter, for 16 bytes at a time, as it
stands in the source:

```swift
static func paeth(_ left: ByteLanes, _ above: ByteLanes, _ corner: ByteLanes) -> ByteLanes {
    let toLeft = above.distance(to: corner)
    let toAbove = left.distance(to: corner)
    let toCorner = toLeft.distance(to: toAbove)
    let closer = toLeft.isAtMost(toAbove).select(left, above)
    return left.distance(to: above).least(toLeft).least(toAbove).isAtMost(toCorner).select(closer, corner)
}
```
<!-- src: BytesImage/Sources/BytesImage/RowGroups.swift, paeth -->

Ten instructions, no branch, and it reads like the definition. `ByteLanes` is a type of ours around `SIMD16<UInt8>` with
names for such operations.

Processors have instructions for larger jobs, too, and a list of them is worth reading: a round of AES, four products
and their sum, a multiplication without carries, a CRC. A new AES-256 key cost 930 cycles when it was expanded a word at
a time. With `tbl`, the AES instruction, and two shifts for each round key it costs 98.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31: AES key schedules in vector registers" -->

### 3.4 Compute both, and choose with a mask

A branch costs nothing when the processor guesses it right, and about 18 cycles when it doesn't. In data that looks
random, like compressed bits or a photo's pixels, it guesses wrong often.

Instead of choosing what to do, do both and choose the result. A comparison gives a mask, all ones or all zeros, and two
ANDs and an OR take one value or the other. PNG's filters go further: each of the sixteen rows can have another filter,
but three of the five are Paeth's with some neighbors counted as zero. So the neighbors are masked before the
computation, and one sequence of instructions serves all.

Constant-time cryptography has to work like this, since a branch on a secret can be observed. There the fast way and the
safe way are the same.

### 3.5 Break the chain

When a loop takes many cycles for few instructions, something waits. Look for the value that each round needs from the
one before, and then for a way not to need it. There are three that keep coming back:

- **Run several chains side by side.** Sixteen rows of a PNG, twelve sums of a CRC that are joined at the end, several
  walks through a bzip2 block.
- **Do the same work from both ends of the dependency.** A sum over four differences takes two steps, not four: add each
  to its neighbor, then each pair to the next pair.
- **Guess, go on, and check.** A processor does this by itself with branches, and a program can with data.

Base64 in an e-mail shows the third. It comes in lines of 76 characters. Looking for the end of a line from where the
last one ended is a chain of 25 cycles for each. Now we take the next line to be as long as the first and decode it
whole. If that was wrong, a line break ends up where a character should be, the decoder's own check finds it, and the
text is decoded again the careful way. In the usual case nothing waits:

| | Cycles for 16 KB, repeated |
|---|--:|
| Each line's end searched for | 4,940 K |
| The length of a line guessed | 2,042 K |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-31: Base64 in lines, a line at a time" (thousands of cycles of the row's iteration); LESSONS.md "Where ours lost on the M3 Ultra, and why" -->

### 3.6 Fill the units that are idle

A core has several units for each kind of work: additions, multiplications, loads, and vectors. Most loops leave some of
them idle, because they only use one kind, or because they wait. A second job that fits into the gaps costs nearly
nothing. The checksum of AES-GCM runs in the gaps between AES' rounds (section 2.5). The cipher ChaCha20 uses the vector
units, and its checksum Poly1305 the integer multiplier, so these two run side by side in one loop.

The compiler doesn't always leave such an order alone. It puts instructions where it believes that they're best, and it
had put each block's ten rounds of AES next to each other again. The values then go through an empty piece of assembly:
no instruction, but a statement that the compiler can't see through, and so can't move others across.
<!-- src: LESSONS.md "AES-GCM past the assembly, and uploads past AsyncHTTPClient (2026-12-23, M1 Max)" -->

### 3.7 Allocate once, or never

Asking for memory costs 20 to 100 ns with everything that belongs to it, which is the time for parsing a whole HTTP
head. All paths that run for each message, packet, entry, or block allocate nothing once they've started. Buffers are
kept from one message to the next, and what has a small fixed size is an `InlineArray`, which lives in the function's
own frame or in its owner.
<!-- src: HTTPComparison/RESULTS.md 2026-12-31 (52.0 ns a head); AGENTS.md, "Allocations per item" -->

Swift allocates in places where no one asked for it, and these have to be known: a closure that's stored, a value of a
protocol type that's larger than three words, an error thrown without its type, an array that's changed while somebody
else holds it. Typed throws (`throws(BytesError)`) and generics avoid the second and the third. Types that can't be
copied (`~Copyable`) avoid the last, since there is never somebody else: our decoders, connections, and buffers are such
types, and a copy of one by mistake is an error when compiling.

### 3.8 Write code with code

A macro runs when the program is compiled and can look at a type's declaration. `@JSONRecord` reads the names of a
type's properties, looks for a perfect hash for exactly these names, and writes a function that reads and writes this
one type:

```swift
@JSONRecord(names: .snakeCase)
struct Post {
    var id: Int
    var createdAt: String              // "created_at" in the text
    var user: User                     // another record
    var likes: Int?                    // may be missing or null
}

let post = try Post(json: body.span.bytes)
```
<!-- src: Bytes/JSON.md, section 1.1, shortened -->

Nothing is looked up while the program runs, and no keys are made into strings. Enums with associated values, which
languages with reflection find hard, are read at 0.976 GB/s, and serialized Rust types by the fastest library at 0.596.
Written from types, JSON comes out at 5.44 GB/s.
<!-- src: JSONComparison/RESULTS.md 2026-12-31, enums and write from types -->

The same works for binary formats: `@BinaryRecord` checks once that all fields of a header are there, and then reads
each with one load.

### 3.9 Hand out work, bound it, and let it arrive in any order

Three rules cover most of our parallel code. Workers claim the next item from a shared counter instead of getting a
share in advance, so that one slow item delays only itself:

```swift
let failures = await forEachClaimed(folders.count, workers: decoders, state: { Verifier() }) { index, verifier in
    await verifier.check(folders[index])
} finish: { verifier in verifier.failures }
```
<!-- src: Bytes/Sources/BytesAsync/WorkerLoops.swift, forEachClaimed's documentation -->

Memory for what waits is a budget that is granted in order, so that the piece that's needed next can always be made. And
where the consumer can take results in any order, it does (section 2.6). When a parallel program gets dramatically
slower below some amount of memory, and not gradually, something in it is waiting for its own successor.

### 3.10 Ask the system for more at a time

Each call into the kernel costs at least 72 ns on this Mac, and opening and closing a file 9.2 µs. Batches of datagrams,
a low-water mark for sockets, attributes of a whole directory in one call, and one `write` for a megabyte are the same
idea.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv (enter the kernel 72 ns; open + close 9.2 µs) -->

Protocols are separate from all this. Our TLS, QUIC, and HTTP code never touches a socket: it's given bytes and a time,
and says what to send. So one place in a program decides how often the kernel is asked, and the protocols can be tested
without a network.

### 3.11 Show the compiler what you know, and check what it did

The same source can be three times as fast after a change that seems to mean nothing. A few examples:

- If you check once that 64 bytes are there, and then take a block of a fixed size, 64 later checks go away.
- A table that's a literal is placed in the program. A table that's computed when it's first used is checked for having
  been computed, at every access.
- The compiler knows what a constant mask contains, and can "improve" a shuffle into single moves. In the AES key
  schedule that took 366 cycles instead of 98. Hiding the result stops it.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31: AES key schedules in vector registers" (366 cycles) -->

So reading the machine code is part of the work. "It's vectorized" means that the loop was looked at, and a check that
runs with the tests says that it still is.

*In full: [Swift to Silicon](../Bytes/FOUNDATIONS.md) explains processors and compilers from the beginning, and [Inside
Swift's Inliners](INLINERS.md) the decision that matters most.*

## 4. How we know

A claim to be the fastest is worth as much as the comparison behind it. Ours follow a few rules:

- **The same work.** Results are compared before anything is timed, and a difference is an error. Where a library checks
  less or converts less, its row says so, or it isn't ranked.
- **The strongest others.** They're built for this processor, with the switches their authors recommend, in their newest
  versions.
- **In turns.** Everybody runs in each round, in another order each time. A difference within the spread is called
  level.
- **Cycles rather than seconds**, on one core: they repeat within about 1%, even when the machine is busy.
- **Gates.** What was reached once is checked from then on: a limit of zero allocations, a number of instructions, a
  loop that has to be vectorized, an equal count of instructions for every key. A change that breaks one isn't finished.
<!-- src: Writeups/Comparisons-Plan-2026-12-30.md "Rules for every comparison"; AGENTS.md, "Ground rules" and "Instructions aren't cycles" -->

Correctness comes the same way. Decoders are compared with the reference on real files and on millions of damaged ones,
parsers run the test suites of other projects, and each fast path is compared with a slow one that's obviously right.

## 5. Where others are ahead

- **DEFLATE.** Ours needs 4–17% more cycles than libdeflate to encode at level 1, and up to 20% more at level 6. It also
  needs up to 10% more to decode large texts.
- **Base64 encoding.** Ours needs 8–16% more cycles than simdutf from 95 bytes on, and 48% more for 64 bytes.
- **X25519's shared secret.** Ours needs 10% more cycles than AWS-LC.
- **Brotli at level 5.** Google's encoder is ahead on most files, by 2–19%, and by more on random data.
- **Tiny HTTP requests.** hparse, in Zig, reads a request of 38 bytes in half the cycles, and checks less.
- **Apple Archive of Xcode.** xaea expands it in 7.3 s, ours in 8.8 s. It needs four times the memory, and leaves out
  the files' dates.
- **Many tasks with a stream each.** Over WebTransport, Rust's clients echo 1 KB on a hundred streams at once faster
  than our client for tasks, which wakes a task for each.
- **Starting.** macOS's `ping` starts in 6 ms, ours in 8. The Swift runtime and the parser for arguments take the
  difference.
<!-- src: BytesCompression/RESULTS.md 2026-12-31, night; Bytes/Benchmarks/RESULTS.md 2026-12-31, evening; CryptoComparison/RESULTS.md 2026-12-31, evening; HTTPComparison/RESULTS.md 2026-12-31; Unwrap/COMPARISONS.md 2026-12-31 (.aea: xaea 7.262 s, 4,932 MiB; ours 8.814, 1,237); WebTransportComparison/RESULTS.md 2026-12-31; swing/RESULTS.md 2026-12-31 -->

None of these is a limit of the language. Each is an algorithm, a data structure, or an order of instructions that
somebody else has worked on for longer.

## Glossary

- **Allocation**: asking the system for a piece of memory while the program runs, and giving it back later.
- **Branch misprediction**: the processor guessed wrong which way a program would go, and throws away what it had begun.
  About 18 cycles on an M3 Ultra.
- **Cycle**: one tick of a core's clock, a quarter of a nanosecond at 4 GHz.
- **Dependency chain**: steps of which each needs the result of the one before, so that they can't overlap.
- **Inlining**: putting a function's code in the place of a call to it.
- **Lane**: one of the equal parts of a vector register, such as one of 16 bytes.
- **Level**: a difference too small to be told from chance in the number of rounds that were run.
- **Mask**: a number with a 1 for every byte (or lane) that has some property, and a 0 for the others.
- **Perfect hash**: a hash function that gives every name of a known list a place of its own.
- **Reference counting**: how Swift knows when an object is no longer used. Each new reference adds 1 to a counter, and
  each that ends takes 1 away.
- **SIMD**: single instruction, multiple data: one instruction that does the same to every lane of a register.
- **Span**: a reference to memory that somebody else owns, with its length. Swift's compiler makes sure that it isn't
  used after the memory is gone.
- **`tbl`**: an instruction that looks up each byte of one register in a table held in another.

## Further reading

The series, in the order in which one leads to the next:

- [Swift to Silicon](../Bytes/FOUNDATIONS.md): how a processor runs code, and how Swift becomes machine code.
- [Fast Swift for Binary Data](../Bytes/OPTIMIZATION.md): Bytes' APIs, every technique with its measurements, and the
  codecs.
- [Inside Swift's Inliners](INLINERS.md): how the compiler decides what to inline.
- [Every core, no waiting](../Bytes/CONCURRENCY.md): threads, tasks, and bounded memory.
- [From Bits to Ciphertext](../Bytes/CRYPTO-FOUNDATIONS.md) and [Fast, Safe Cryptography in
  Swift](../Bytes/CRYPTO-OPTIMIZATION.md).
- [Fast Networking in Swift](../Bytes/NETWORKING.md) and [Fast HTTP Networking in Swift](../HTTPBytes/WRITEUP.md).
- [Vectorized JSON in Swift](../Bytes/JSON.md) and [Fast Images in Swift](../BytesImage/WRITEUP.md).
- [From archive to disk](../Disk/APFS.md) and [Inside Unwrap](../Unwrap/UNWRAP.md).
