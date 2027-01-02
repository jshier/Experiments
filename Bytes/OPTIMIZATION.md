# Fast Swift for binary data: the library, and the techniques behind it

Binary formats (network packets, archives, compressed streams, encrypted records) put a language's performance to the
test: the data is dense, the work per byte is small, and the time goes into a few loops. This page explains how we make
those loops fast in Swift: the library that keeps them cheap, what each part of it replaces, the techniques that came
out of measurement, what concurrency costs, and which Swift features would help further.
<!-- src: general framing; Bytes/OPTIMIZATION.md intro -->

**What Bytes is.** Bytes is our Swift package for parsing and writing binary data. Its core is the **cursor**, a
position in borrowed memory that reads or writes fields and moves on (`BytesReader`, `BytesWriter`): fields from 1 bit
to 16 bytes, named bit fields, and macros that generate a format's parsers. Around that core are checksums, searches
that test 16 bytes at a time, buffers, Base64, async pipelines, cryptography (`BytesCrypto`), JSON, and network
protocols. The **codecs** (code that compresses or decompresses one format) are a package of their own,
**BytesCompression**: DEFLATE, Brotli, Zstandard, LZMA and xz, lzip, bzip2, Apple's LZ formats, and the codecs of RAR,
LHA, StuffIt, and Microsoft cabinets.
<!-- src: AGENTS.md "Repository" table, rows Bytes and BytesCompression; PACKAGES.md -->

**How to read it.** Part I walks through the library from the bottom up, Part II goes by problem and technique, and
Parts III to V cover concurrency, Swift features, and further reading. Each part can be read alone. Terms are explained
where they first appear and again in the [Glossary](#glossary). How a processor runs the code and how the compiler
produces it are the subject of [Swift to Silicon](FOUNDATIONS.md): where a section leans on it, a sentence says what you
need.

**The machines.** Unless a section says otherwise, numbers come from an Apple M3 Ultra (24 performance and 8 efficiency
cores, about 4 GHz, 256 GB of memory) with macOS 27.3.1 and Swift 6.4.4, in release builds on one core. Rows labeled
"M1 Max" (8 performance and 2 efficiency cores, about 3.2 GHz) were measured only there: compare them with each other,
not with the rest. Timings are medians from [package-benchmark](https://github.com/ordo-one/package-benchmark), or means
from [hyperfine](https://github.com/sharkdp/hyperfine) for whole programs. Against other libraries, every row ran in a
process of its own, in three rounds in turn. "x% faster" means x% less time unless it says "throughput", and a gigabyte
in a rate is 10⁹ bytes.
<!-- src: Tools/machine; Writeups/M1-Max-vs-M3-Ultra.md "The machines" (clocks 4.05 and 3.23 GHz; 3.92 in Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv); BytesCompression/RESULTS.md "2026-12-31, night" ("rows in processes of their own, three rounds in turn, medians"); Unwrap/COMPARISONS.md -->

## Contents

- [The projects built on Bytes](#the-projects-built-on-bytes)
- [Headline results](#headline-results)
- [Part I. The Bytes toolkit, bottom-up](#part-i-the-bytes-toolkit-bottom-up)
  - [1. Borrowed memory: spans and `InlineArray`](#1-borrowed-memory-spans-and-inlinearray)
  - [2. Byte-sized value types: `Bits`, `Byte2`…`Byte16`, byte order, ASCII
    tags](#2-byte-sized-value-types-bits-byte2byte16-byte-order-ascii-tags)
  - [3. Cursors: `BytesReader`, `BytesWriter`, and their modes](#3-cursors-bytesreader-byteswriter-and-their-modes)
  - [4. Bit-level fields: `BitFlag`, `BitField`, `BitPattern`](#4-bit-level-fields-bitflag-bitfield-bitpattern)
  - [5. Structure: sections, length prefixes, LEB128, records, text,
    dates](#5-structure-sections-length-prefixes-leb128-records-text-dates)
  - [6. Entropy coding building blocks: `BitBuffer`, `BitWriter`,
    `HuffmanTable`](#6-entropy-coding-building-blocks-bitbuffer-bitwriter-huffmantable)
  - [7. Scanning and shuffles: `ByteLanes`, `ByteMatches`, `GroupShuffle`,
    `CBytesNEON`](#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon)
  - [8. Checksums: `CRC32`, `Adler32`, `CRC64`, `XXHash64`,
    `RunningChecksum`](#8-checksums-crc32-adler32-crc64-xxhash64-runningchecksum)
  - [9. Buffers and moving bytes](#9-buffers-and-moving-bytes)
  - [10. Pipelines: `ByteTransform`, `Pipeline`, and why composition costs
    nothing](#10-pipelines-bytetransform-pipeline-and-why-composition-costs-nothing)
  - [11. Async: `BytesAsync`](#11-async-bytesasync)
  - [12. Codec and crypto entry points](#12-codec-and-crypto-entry-points)
  - [13. `BytesBase64` and `BytesFoundation`](#13-bytesbase64-and-bytesfoundation)
  - [14. Macros: `@BitFields` and `@BinaryRecord`](#14-macros-bitfields-and-binaryrecord)
  - [15. Builds and traits: optimized, `Portable`, and no-C](#15-builds-and-traits-optimized-portable-and-no-c)
  - [16. The rest of the package, and where it is explained](#16-the-rest-of-the-package-and-where-it-is-explained)
- [Part II. Techniques, by problem](#part-ii-techniques-by-problem)
  - [1. Keep hot state in registers](#1-keep-hot-state-in-registers)
  - [2. Remove the checks the compiler cannot prove away](#2-remove-the-checks-the-compiler-cannot-prove-away)
  - [3. Let LLVM vectorize your loops](#3-let-llvm-vectorize-your-loops)
  - [4. Write SIMD by hand, and reach instructions Swift cannot
    name](#4-write-simd-by-hand-and-reach-instructions-swift-cannot-name)
  - [5. Inlining and specialization](#5-inlining-and-specialization)
  - [6. Allocation-free code](#6-allocation-free-code)
  - [7. Branches and data-dependent work](#7-branches-and-data-dependent-work)
  - [8. Algorithms and data structures, codec by codec](#8-algorithms-and-data-structures-codec-by-codec)
  - [9. Crypto](#9-crypto)
  - [10. Parallelism](#10-parallelism)
  - [11. Techniques in the projects built on Bytes](#11-techniques-in-the-projects-built-on-bytes)
  - [12. Case study: HTTPBytes](#12-case-study-httpbytes)
  - [13. Measuring honestly](#13-measuring-honestly)
- [Part III. Concurrency](#part-iii-concurrency)
  - [1. Swift concurrency for performance, from first
    principles](#1-swift-concurrency-for-performance-from-first-principles)
  - [2. SocketStream: what the PR toolchain's I/O interfaces made
    possible](#2-socketstream-what-the-pr-toolchains-io-interfaces-made-possible)
  - [3. NativeAEA: from threads to structured concurrency](#3-nativeaea-from-threads-to-structured-concurrency)
  - [4. NativeZipArchive's worker pools and BytesAsync's
    offload](#4-nativeziparchives-worker-pools-and-bytesasyncs-offload)
  - [5. Limitations and compiler bugs met in concurrency and
    nearby](#5-limitations-and-compiler-bugs-met-in-concurrency-and-nearby)
- [Part IV. Swift features for performance and safety](#part-iv-swift-features-for-performance-and-safety)
  - [1. Where each feature stands](#1-where-each-feature-stands)
  - [2. Features adopted that paid](#2-features-adopted-that-paid)
  - [3. What the code needs that Swift lacks](#3-what-the-code-needs-that-swift-lacks)
  - [4. The `unsafe` audit](#4-the-unsafe-audit)
  - [5. Available now and not yet adopted](#5-available-now-and-not-yet-adopted)
- [Part V. Further reading](#part-v-further-reading)
  - [1. Swift Evolution: memory and lifetimes](#1-swift-evolution-memory-and-lifetimes)
  - [2. Swift Evolution: errors, inlining, and packages](#2-swift-evolution-errors-inlining-and-packages)
  - [3. Swift Evolution: concurrency](#3-swift-evolution-concurrency)
  - [4. Swift performance and compiler docs](#4-swift-performance-and-compiler-docs)
  - [5. Arm and CPU documentation](#5-arm-and-cpu-documentation)
  - [6. SIMD parsing and text](#6-simd-parsing-and-text)
  - [7. Compilers and the vectorizer](#7-compilers-and-the-vectorizer)
  - [8. Formats and algorithms](#8-formats-and-algorithms)
  - [9. Swift forums](#9-swift-forums)
- [Glossary](#glossary)

## The projects built on Bytes

Bytes grew out of the programs that use it. Each is its own Swift package, and each exercises a different kind of
workload, which is why the techniques in Part II come from so many places. The table says what each does and which part
of a fast program it tests hardest; the subjects it names are explained where the sections reach them.

| Project | What it does | What it stresses |
|---|---|---|
| MQTT | MQTT 5 packets: zero-copy frames, per-type parse and write | Small records, many fields, enum dispatch |
| SocketStream | MQTT over sockets, optionally compressed and encrypted | Concurrency, executors, buffers |
| HTTPBytes | HTTP/1.1, HTTP/2, and HTTP/3 framing, HPACK and QPACK, Structured Field Values, content codings | Scanning short lines, tables and hash chains, allocation limits |
| NativeZipArchive | ZIP extraction, every method and encryption, split sets | File-system limits, parallel extraction, DEFLATE |
| NativeAEA | Apple Encrypted Archives, Apple Archives, `.xip`, `.xar`; tar, cpio, `ar`, Debian and RPM packages | Decode pipelines, crypto, APFS behavior |
| Native7z | 7z extraction, every coder 7-Zip writes, AES, volumes | Many coders and filters, parallel folders |
| NativeRar | RAR 1.4 to 5, including multi-volume, solid, and encrypted sets | Stateful decoders, parallel streams |
| NativeStuffIt | StuffIt's three containers and their methods | Many small decoders, Mac metadata |
| NativeCab | Microsoft cabinets: MSZIP, LZX, Quantum | Solid folders decoded once, written in parallel |
| NativeLha | LHA and LArc archives | Small entries decoded independently |
| NativeMacEncodings | MacBinary, BinHex, uuencode, AppleSingle and AppleDouble | Small formats, resource forks |
| Disk | Writing extracted trees for all of the above | The file system's limits, matching Apple's tools item by item |
| NativeArchives | One archive type over every format, and the `unwrap` command-line tool | One interface over many formats |
| Unwrap | A macOS app that replaces Archive Utility | The app's own traps: quality of service, coverage counters |
| BinaryParsingComparison | Bytes against swift-binary-parsing on the same formats | A fair comparison of two designs |
| CryptoComparison | BytesCrypto against CryptoKit, CommonCrypto, BoringSSL, and AWS-LC | Constant-time code against hardware instructions |

<!-- src: AGENTS.md "Repository" table -->

## Headline results

What the techniques add up to, on one core of the M3 Ultra unless the line says otherwise. The names on the right-hand
side of each comparison are the libraries that people usually choose for speed, most of them C with assembly. Where one
of them is ahead, the line says so.

- **Codecs.** Of 287 comparisons of our codecs with the fastest of nine libraries, 189 are ahead by the processor's
  cycles, 26 level, and 72 behind, 42 of them by more than 5%. Zstandard decoding, LZMA, and bzip2 are ahead in every
  row; DEFLATE is the format where another library, libdeflate, leads in most.
  <!-- src: BytesCompression/RESULTS.md "2026-12-31, night: every codec against its rivals, on the final code", table row "all" and "Behind by more than 5% (42)"; the nine: libdeflate, zlib, zlib-ng, libzstd, Google's brotli, liblz4, liblzma, libbz2, Apple's Compression -->
- **Zstandard.** Decoding takes 0.79 to 0.94 of libzstd 1.6.0's cycles in all 37 rows. Encoding at levels 1 to 4 writes
  libzstd's frames byte for byte in 0.92 to 1.07 of its cycles (0.68 on random data), with no allocations once its
  tables exist.
  <!-- src: BytesCompression/RESULTS.md "2026-12-31, night", rows "Zstd decode", "Zstd encode L1" to "L4" (L3's 0.68 is the random row) -->
- **Cryptography.** Of 154 comparisons with the fastest of six libraries, 136 are ahead, 9 level, and 9 behind, one of
  those by more than 3%. AES-128-GCM seals 1 MB at 13.6 GB/s (AWS-LC 11.8, CryptoKit 8.8), ChaCha20-Poly1305 at 2.9 GB/s
  (AWS-LC 2.1, CryptoKit 0.8).
  <!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code"; the run's rows "AES-128-GCM seal 1 MB" 77.055 / 88.703 / 119.17 µs, "ChaCha20-Poly1305 seal 1 MB" 356.1 / 499.71 / 1,271.8 µs for 1,048,576 bytes (~/Scratch/comparisons-1231.noindex/first/crypto.out) -->
- **Checksums and Base64.** CRC-32 reads 1 MB in 13.1 µs (80 GB/s), level with libdeflate and twice as fast as zlib.
  Base64 decodes 1 MB at 14.1 GB/s (simdutf 12.0) and encodes it at 21.2 GB/s, behind simdutf's 23.9.
  <!-- src: the same run: codecs.out "CRC-32 1 MB" 13.127 / 13.087 / 25.919 µs; base64.out "Encode 1 MB" 197.89 and 175.23 µs, "Decode 1 MB" 297.21 and 348.16 µs for 4 MiB; Bytes/Benchmarks/RESULTS.md "2026-12-31, evening: Base64 against simdutf and Foundation" -->
- **Small records.** Parsing MQTT PUBLISH packets as views of the input is 8.6x faster on one core than parsing into
  `[UInt8]` and `String`, and 18.6x on all cores.
  <!-- src: MQTT/Benchmarks/RESULTS.md "The views against the conventional code" (M3 Ultra columns); no newer timed run -->
- **HTTP.** HTTPBytes parses 401 real request heads in 52 ns each (cursed-http 74, picohttpparser 167, llhttp 173), is
  first in 35 of 39 comparisons with the fastest C, C++, Rust, and Zig code, and allocates nothing on any per-message
  path.
  <!-- src: HTTPComparison/RESULTS.md "2026-12-31: everything on the M3 Ultra", first paragraph and the table "HTTP/1 heads", row "401 requests, 232 KB" -->
- **Whole programs, every core.** The `unwrap` tool expands a macOS SDK `.zip` in 0.21 s (`ditto`: 1.57), a seven-volume
  RAR5 set in 0.42 s (`unrar`: 7.5), and Xcode's `.xip` in 11.1 s (`xip`: 50). It is behind on archives that take any
  tool a few milliseconds, on a 2 GB file made by `xz -9` (2.3 s against 7-Zip's 1.6), and on a single `.lz4` file (48
  ms against 45).
  <!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0, against 1.5.0 and every other tool": rows "SDK zip (zip -ry)", "sg2 RAR5, 7 volumes", "Xcode_27.3_Release_Candidate.xip", "one 2 GB file, xz -9", "one file, lz4", and "Where it's behind" -->

## Part I. The Bytes toolkit, bottom-up

A parser spends its time on work that the format never asked for: checking that each field is inside the input, copying
bytes into arrays, turning bytes around. None of it is much for one field, and all of it is repeated for every one. This
part walks through the library that removes that work, from the lowest layer (borrowed memory) up to the codecs, the
crypto entry points, and the macros.

Each section begins with a problem, and shows the plain Swift you would write for it and what that costs. Then comes the
library's version, why it is fast (what the compiler can prove, and what code comes out), and the measurement behind it.
Techniques named in passing get their full treatment in [Part
II](#part-ii-techniques-by-problem).
<!-- src: Bytes/OPTIMIZATION.md Part II introduction -->

### 1. Borrowed memory: spans and `InlineArray`

A parser looks at bytes that it doesn't own: they belong to a file mapping, a socket's buffer, or the caller's array.
The usual Swift answer is to copy them into a `Data` or an `[UInt8]` first. For a 20-byte field that is an allocation, a
copy, a reference count, and a free, around work that takes a few instructions.

So everything in Bytes reads from, or writes into, memory that somebody else owns. The types that express that are
recent standard-library types (the library is written for Swift 6.4), and its design is mostly a consequence of how they
work.

#### The family

A **span** is a view of contiguous memory: conceptually a pointer and a count, plus a promise from the compiler that the
memory stays valid for as long as the view is used. <!-- src: Bytes/OPTIMIZATION.md (old version) §3 "A small struct of plain values: a RawSpan (pointer and count)"; Bytes/Sources/Bytes/Lending.swift RawSpan(_unsafeBytes:) -->
There are several, since views differ in what you may do through them. The last row isn't a view, but memory of a fixed
size that spans are often made of:

| Type | What it is | Bytes uses it for |
|---|---|---|
| `Span<T>` | read-only view of `T`s | typed views of input (`read(_:count:)`), tables |
| `RawSpan` | read-only view of bytes, no element type | the input of every reader, checksum, and codec |
| `MutableSpan<T>` | writable view, exclusive | typed output (`write(_:count:filling:)`) |
| `MutableRawSpan` | writable view of bytes, exclusive | the output of every writer; in-place ciphers |
| `OutputSpan<T>`, `OutputRawSpan` | a buffer's capacity plus a count of how much is initialized | appending output into new memory |
| `InlineArray<N, T>` | `N` elements stored in place, no heap block | fixed records, blocks, tables |

<!-- src: Bytes/Sources/Bytes/Buffers.swift, BytesReader.swift, BytesWriter.swift (the types appear in these signatures); Bytes/Sources/Bytes/Bytes.docc/Bytes.md overview -->

An **output span** is the interesting one. A `MutableRawSpan` covers memory that already holds bytes. An `OutputRawSpan`
covers memory that may hold garbage, together with a count of the bytes that have been written so far. Appending moves
the count. This is why Bytes can build a new array without first filling it with zeros: the writer stores into the
array's spare capacity, and only the bytes it reports writing are committed. <!-- src: Bytes/OPTIMIZATION.md (old version) §4 "BytesWriter: writes into … an OutputSpan's uninitialized capacity so new buffers aren't zero-filled first"; Bytes/Sources/Bytes/BytesWriter.swift withBytesWriter -->

```swift
// An array of exactly the bytes written, with no zero-fill and one allocation.
let bytes = try [UInt8](byteCapacity: 64) { (writer) throws(BytesError) in
    try writer.write(0x504B_0304 as Byte4)     // 4 bytes
    try writer.write(Byte(7))                  // 1 byte
}
// bytes.count == 5, whatever the capacity was
```

<!-- src: Bytes/Sources/Bytes/BytesWriter.swift `[UInt8].init(byteCapacity:bitOrder:writing:)` doc comment; example compiled and run in probe opt-toolkit-a/p1.swift (headerWriter) -->

**The same array without the builder.** The plain way to get five bytes out of a 64-byte scratch is to create the
array full of zeros, store into it, and cut it back:

```swift
func header() -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: 64)     // 64 stores of zero first
    bytes[0] = 0x50; bytes[1] = 0x4B; bytes[2] = 0x03; bytes[3] = 0x04
    bytes[4] = 7
    bytes.removeSubrange(5...)                       // then discard 59 of them
    return bytes
}
```

<!-- src: probe opt-toolkit-a/p1.swift headerPlain (same bytes as headerWriter: checked equal) -->
It is correct and safe, and every store is bounds-checked. It writes the capacity twice (zeros, then the data) where
the output span writes only the five bytes. The standard library's `[UInt8](capacity:initializingWith:)` also skips the
zero fill; the builder measured about 500 instructions cheaper per array than it (section 3, "Writers").

#### `~Escapable`: the compiler checks the lifetime

A view of somebody else's memory is safe only while that memory exists. In C, that is the programmer's problem. A Swift
array solves it with a **reference count**: a number kept beside the elements, raised whenever somebody starts to share
them and lowered when they stop, and the memory is freed when it reaches zero. That is safe, and each change of the
count is an atomic operation that every thread sharing the array has to take turns at.

A span needs neither. Its type is **non-escapable** (`~Escapable`): a value of it can't be stored in a class or a
global, captured by a closure that outlives the call, or returned from a function, unless the function declares whose
lifetime it borrows. The declaration is `@_lifetime(...)`. That is how the compiler can promise that a span never
outlives its memory, with no count and no check at run time. <!-- src: Bytes/Sources/Bytes/Buffers.swift ByteBuffer.unread `@_lifetime(borrow self)`; Bytes/Sources/Bytes/BytesReader.swift init `@_lifetime(copy span)`; Bytes/Package.swift comment "`@_lifetime`: `Bytes` is `~Escapable` and hands out spans that borrow the memory it reads" -->

Bytes leans on it everywhere. A cursor (`BytesReader`, [section 3](#3-cursors-bytesreader-byteswriter-and-their-modes))
is itself non-escapable and non-copyable (`~Copyable`: a value with one owner, which can be moved but not copied), and
everything it hands out is a view of the same memory:

```swift
// The result views the same memory as `data` and may live as long as that memory does.
// (Needs the `Lifetimes` experimental feature.)
@_lifetime(copy data)
func payload(of data: RawSpan) throws(BytesError) -> RawSpan {
    var reader = BigEndianBytesReader(data)
    try reader.skip(byteCount: 4)           // a 4-byte header
    return reader.readRemainingBytes()      // a RawSpan of the same memory: no copy
}
```

The `copy` in `@_lifetime(copy data)` copies a *lifetime*, not bytes. `data` is a view, and is valid for as long as the
memory behind it. The result gets that same lifetime, so a caller can keep it for as long as the memory lives, even
after the variable `data` has gone.

The other form, `@_lifetime(borrow x)`, ties the result to the value `x` itself. It is for a source that owns its
memory: the `span` of an array is valid only while the array is. For `data`, it would be a narrower promise than the
function can
make. Neither form generates any code. Both are checked while compiling. <!-- src: Bytes/Sources/Bytes/BytesReader.swift init `@_lifetime(copy span)`, readRemainingBytes `@_lifetime(copy self)`; Bytes/Sources/Bytes/Buffers.swift ByteBuffer.unread `@_lifetime(borrow self)`; Swift's Lifetimes feature (SE-0446 non-escapable types; the lifetime dependency annotations) -->

<!-- src: Bytes/Sources/Bytes/BytesReader.swift readRemainingBytes (`@_lifetime(copy self)`), skip(byteCount:); Bytes/Sources/Bytes/Bytes.docc/WritingParsers.md "Parse" (the `@_lifetime` and `Lifetimes` note) -->

#### What you would write without spans

The conventional parser returns the payload as an `ArraySlice<UInt8>` (or `Data`, or a copy):

```swift
func payload(of data: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
    data.dropFirst(4)                        // a 4-byte header
}
```

It is correct, and the slice shares the array's storage. The cost is in what the slice has to do to stay valid. It holds
a reference to the array's memory, so returning one raises the reference count (a **retain**), and somebody lowers it
later (a **release**); both are calls into Swift's runtime. And the arithmetic behind `dropFirst` is checked: where an
index is out of range or a sum overflows, the program stops (it **traps**, with the instruction `brk`).

The table shows what Swift 6.4.4 makes of both versions. The slice's body is two calls, and the first has six places to
trap. The span's is six instructions as long as the data is long enough: a subtraction and a branch on the length, an
addition for the new start, and a select that keeps an empty span's null address null.

<!-- viz: opt-toolkit-a-spans-code -->
| Version | Instructions that matter (`-O`, arm64) |
|---|---|
| `ArraySlice<UInt8>`, `dropFirst(4)` | a call to `dropFirst` (six `brk` trap sites inside), then `bl _swift_unknownObjectRetain` on the array's buffer |
| `RawSpan`, `BigEndianBytesReader.skip` and `readRemainingBytes` | `subs x1, x1, #4`; `b.lo` to the error path; `add x8, x0, #4`; `cmp x0, #0`; `csel x0, xzr, x8, eq`; `ret` |
<!-- /viz -->

<!-- src: probe opt-toolkit-a/p1.swift (payloadSlice, payloadSpan), listing p1.s: payloadSlice lines 23-44, payloadSpan lines 103-109; Xcode 27.3, Swift 6.4.4 -->

There are two other plain options. Copying the payload out (`Array(data.dropFirst(4))`) allocates memory and fills it
for every packet. An `UnsafeRawBufferPointer` is as cheap as the span, and nothing stops it from outliving the array or
reading past the end.

Views add up when a whole packet is made of them. **MQTT** is a small publish-and-subscribe protocol for devices, and
its PUBLISH packet carries a topic (text), a few properties, and a payload. Our parser keeps the topic as a `UTF8Span`
(a
span of validated UTF-8) and the payload as a `RawSpan`, and allocates nothing. <!-- src: Bytes/OPTIMIZATION.md (old version) §3 "Parsed values are views of the input" -->
The conventional parser makes an `[UInt8]` or a `String` of each, 3–4 allocations a packet. Reading every field and
property through views is 8.6x faster on one core, and 18.6x on all cores, where the conventional code's threads also
wait for each other in the allocator. <!-- src: MQTT/Benchmarks/RESULTS.md "The views against the conventional code" (Conventional parse / views parse: 8.6x one core, 18.6x all cores, M3 Ultra) and "Against the conventional code" (3–4 allocations per packet) -->

#### Why spans, and not `Data`, `[UInt8]` slices, or pointers

- **Against owning containers.** A parser that returns `[UInt8]` and `String` has to allocate and copy for every field
  it keeps. <!-- src: MQTT/Benchmarks/RESULTS.md "Against the conventional code" -->
  A span is never an owner, so handing one out costs nothing and holds nothing alive.
- **Against raw pointers.** An `UnsafeRawPointer` has no length, so nothing checks an access. A span has a length, and
  the standard library's loads check it. Bytes goes one step further: it checks once for several loads, which then run
  unchecked. Such loads are confined to a handful of functions, each with a comment that says why it is safe ([section
  3](#3-cursors-bytesreader-byteswriter-and-their-modes) explains the check). <!-- src: Bytes/Benchmarks/RESULTS.md "Safe constructs instead of unsafe ones" ("Kept unsafe (each with a comment saying why it is safe)"); Bytes/Sources/Bytes/BytesReader.swift `enum Load` doc comment -->
- **Against `Data`.** Foundation's `Data` can show its bytes as a span, but has no way to append a span or start from
  one. The module `BytesFoundation` adds those two ([section 13](#13-bytesbase64-and-bytesfoundation)). <!-- src: Bytes/Sources/BytesFoundation/Data.swift header comment -->

The one thing a span cannot do is cross threads (it is non-escapable, so no task or closure that outlives the call can
capture it). Parallel code gets the same memory through *lending*, covered in [section 9](#9-buffers-and-moving-bytes).

#### `InlineArray`: fixed-size storage in place

Spans are for memory that others own. Some values have to be kept, and many of those are small and always the same size:
an IPv4 address is four bytes. As an `[UInt8]`, the plain way to hold them, they are an object on the heap with a header
and a reference count. `InlineArray<N, T>` stores exactly `N` elements in the value that holds it. The same four bytes
as an `InlineArray<4, UInt8>` are four bytes of the struct that contains them, with no allocation and no count.
Bytes uses it for blocks (`InlineArray<48, UInt8>` is one Base64 input block), for the raw bytes of custom types
(`ByteRepresentable`, [section 2](#2-byte-sized-value-types-bits-byte2byte16-byte-order-ascii-tags)), and for small tables. <!-- src: Bytes/Sources/BytesBase64/Base64.swift encodeBlocks signature; Bytes/Sources/Bytes/ByteRepresentable.swift doc comment -->

It has one trap. Reading one element of an `InlineArray` that is a stored property, or a parameter declared `borrowing`
(lent to the function, not copied), can copy the whole array first. Take a function that is lent an
`InlineArray<256, Int16>` and reads it in a loop: each read copies 512 bytes. In our decoder for Zstandard, a
compression format, that would be 16,000 copies for 4 KB of compressed data, and 22% of the time. <!-- src: AGENTS.md Lessons "InlineArray passed borrowing can be copied at every subscript"; Bytes/Benchmarks/RESULTS.md "Zstandard decoding … How it got there" -->
In an encoder for DEFLATE, the format inside ZIP files, a 1.4 KB array that is read once for each byte that couldn't be
compressed makes it 2.8x slower.
<!-- src: Bytes/OPTIMIZATION.md (old version) §12 "Indexing an InlineArray field of a struct value" --> The fix is to
take a span once and index that:

```swift
// Slow: each `table[i]` may copy all 256 entries first.
func total(_ table: borrowing InlineArray<256, Int16>) -> Int {
    var sum = 0
    for i in 0..<256 { sum += Int(table[i]) }
    return sum
}

// Fast: one view, then ordinary indexing.
func total(_ table: borrowing InlineArray<256, Int16>) -> Int {
    let view = table.span
    var sum = 0
    for i in view.indices { sum += Int(view[i]) }
    return sum
}
```

<!-- viz: opt-toolkit-a-inlinearray-code -->
Both functions, compiled with `-O` (Swift 6.4.4), give the same answer. The slow one's loop calls `memcpy` with
512 bytes on every iteration (`bl _memcpy`, then `ldrsh x8, [x22, x21]`); in the fast one the `memcpy` runs once, before
the loop, and the loop is `ldrsh`, `adds`, `add`, `cmp`, `b.ne`. With this compiler the span version still copies the
array once at entry, because a `borrowing` parameter is passed by address; the cost falls from 256 copies to one.
<!-- /viz -->

<!-- src: probe opt-toolkit-a/p1.swift (totalSlow, totalFast), listing p1.s lines 506-596; Xcode 27.3, Swift 6.4.4 -->

For the tables it reads most, the Zstandard decoder goes further: they live in raw memory that the decoder owns, and are
read through a pointer, with a comment that says why that is safe.
<!-- src: AGENTS.md Lessons "Hot tables go in raw memory the decoder owns (a workspace)" -->

#### Typed spans of blocks: one bounds check for the whole loop

A bounds check is a comparison and a branch for every access. In a loop it costs more than those two instructions. A
loop that may stop in the middle is one that the compiler won't **vectorize**, that is, turn into instructions that work
on 16 bytes at once. So the checks should happen before the loop, and the compiler has to be able to see that they
suffice.

Base64, which writes three bytes as four characters, is a good example. This is the plain loop. Each of its accesses is
checked on its own:

```swift
// Plain Swift: three input bytes to four output bytes, each of the seven accesses bounds-checked.
for block in 0..<input.count / 3 {
    let a = Int(input[3 * block]), b = Int(input[3 * block + 1]), c = Int(input[3 * block + 2])
    output[4 * block]     = alphabet[a >> 2]
    output[4 * block + 1] = alphabet[(a & 3) << 4 | b >> 4]
    output[4 * block + 2] = alphabet[(b & 15) << 2 | c >> 6]
    output[4 * block + 3] = alphabet[c & 63]
}
```

<!-- src: probe opt-toolkit-a/p1.swift encodeBlocksPlain (output checked: the first 48 bytes encode to "AAECAwQF…Ly4v") -->

Bytes' version sees the input as a span whose elements are *blocks* of 48 bytes. The loop's index comes from
`blocks.indices`, so it can't be out of range, and comparing the two spans' counts once covers every store:

```swift
// Input: Span<InlineArray<48, UInt8>>.  Output: MutableSpan<InlineArray<64, UInt8>>.
precondition(output.count == blocks.count)       // the only check
for block in blocks.indices {
    output[block] = encodeBlock(blocks[block], table: table)
}
```

<!-- src: Bytes/Sources/BytesBase64/Base64.swift encodeBlocks -->

What does that save? The same loop over a `RawSpan`, with its loads and stores at byte offsets, spends 14 of its 45
instructions on checks. <!-- src: Bytes/Benchmarks/RESULTS-base64.md "How it got here" --> With blocks, 4 MB of input
take 2.2 M instructions instead of 5.0 M. The time stays the same (18.9 and 19.1 GB/s), because this loop waits for its
table lookups, and the checks ran beside them. <!-- src: Bytes/Benchmarks/RESULTS-base64.md "How it got here" table (rows `tbl` and `tbl-spans`) --> That happens often, and is why this page gives times
next to instruction counts. [Section 13](#13-bytesbase64-and-bytesfoundation) shows the machine code, where the single
check is the first three instructions of the function.

#### When not to use it

It is tempting to read every array of small things this way, a table of 6-byte network addresses for instance. But the
type `InlineArray<6, UInt8>` says "six bytes", and the compiler reads it as six bytes, one after the other. **LLVM**,
the half of the compiler that produces the machine code, merges them into one load only for elements of four bytes.
Those run at the speed of memory (104 GB/s in cache, 75 GB/s from memory). Elements of 6 bytes reach 17 GB/s where the
cursor's
`forEach` reaches 35, and elements of 16 bytes 32 GB/s where it reaches 103. <!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final), 4 MiB in cache: BytesBenchmarks rows "Zero-copy: for-in Span<InlineArray<4, UInt8>>" 40,479 ns (104 GB/s), "Zero-copy: for-in Span<InlineArray<6, UInt8>> (MAC bytes)" 251,647 ns (16.7), "MAC: forEach(Byte6.self), raw bytes (reference)" 119,551 (35.1), "Zero-copy: for-in Span<InlineArray<16, UInt8>> (IPv6 bytes)" 130,175 (32.2), "IPv6: forEach(Byte16.self), raw bytes (reference)" 40,799 (103); from memory: "Bandwidth: Byte4, memory (512 MB), 1 core" 7,139,327 ns for 512 MiB (75.2 GB/s); the 6- and 16-byte memory columns are not in the new run --> The cursor loads an integer of the same size instead and reinterprets its bits, so for
reading many small values use `forEach` ([section 3](#3-cursors-bytesreader-byteswriter-and-their-modes)).

### 2. Byte-sized value types: `Bits`, `Byte2`…`Byte16`, byte order, ASCII tags

Binary formats are made of widths the standard library has no types for: a length of 24 bits, an address of 6 bytes, a
code of 3 bits. Kept in the next larger integer, such a value needs a mask here and a range check there, and nothing
says where one was forgotten. Bytes gives each width a type. The type carries its width as a constant, and a constant is
what lets the compiler remove the masks and checks again.

#### `Bits<width>`: 1 to 8 bits

`Bits<let width: Int>` is a value of 1 through 8 bits held in one `UInt8`. Its width is an *integer generic parameter*
(a number where a generic type usually has a type), so the compiler knows it. Masks and shifts become constants inside
the instructions, and a range check on a constant is decided while compiling. The aliases are `Bit` (1), `Crumb` (2), `Nibble` (4), and `Byte` (8; the type of a flags byte). <!-- src: Bytes/Sources/Bytes/Bits.swift (struct Bits<let width: Int>, typealiases); Bytes/OPTIMIZATION.md (old version) §4 "Bits<let width: Int>" -->

```swift
var flags: Byte = 0b1010_0000
flags[bit: 0] = true                 // 0b1010_0001
flags.toggleBit(at: 7)               // 0b0010_0001
let type = flags.highHalf            // a Nibble: 0b0010
flags.lowHalf = 0b1111               // 0b0010_1111
let version: Nibble = 0b0100         // a binary integer literal
let separator: Byte = "/"            // a Byte as its ASCII character
```

<!-- src: Bytes/Sources/Bytes/Bits.swift doc comment example -->
They compile to what you would write by hand: setting half of a byte is two instructions (`and`, then `orr`, ARM's name
for OR), setting a bit is one `orr`, and toggling one is one `eor` (XOR). <!-- src: Bytes/Benchmarks/RESULTS.md "Convenience APIs" -->

**Without the type.** In plain Swift the same byte is a `UInt8` and the width lives in your head, in the masks:

```swift
var flags: UInt8 = 0b1010_0000
flags |= 1 << 0                      // set bit 0
flags ^= 1 << 7                      // toggle bit 7
let type = flags >> 4                // the high half: nothing says this is 4 bits wide
flags = flags & 0xF0 | 0b1111        // the low half: a mask at every use, and 0b1_1111 would corrupt bit 4
```

This compiles to the same instructions. What the type adds is that the width is checked where the value is made
(`Nibble(exactly: 16)` is `nil`; `Nibble(16)` and the literal `0b1_1111` trap), so a field cannot spill into its
neighbor, and the mask is derived from the width rather than typed.
<!-- src: Bytes/Sources/Bytes/Bits.swift init(_:), init?(exactly:), init(integerLiteral:) (a value that doesn't fit is `preconditionFailure`) -->

#### `Byte2`…`Byte16`: N bytes, as they appear in memory

The same problem exists for whole bytes: lengths of 3, network addresses of 6, and signatures of 4 that are no number at
all. A **byte group** (`Byte2` through `Byte16`, protocol `ByteGroup`) is N consecutive bytes, with *no byte order
applied*: nothing has decided yet which of them counts most. It is stored in the narrowest unsigned integer that holds N
bytes: `Byte3` in a `UInt32`, `Byte5`–`Byte7` in a `UInt64`,
`Byte9`–`Byte16` in a `UInt128`. <!-- src: Bytes/Sources/Bytes/ByteGroup.swift `public let littleEndian: UInt32` etc. for Byte3, Byte5, Byte16 -->
The integer holds the bytes as a little-endian number, so the first byte in memory is the least significant:

```swift
let length = try reader.read(Byte3.self, .bigEndian)       // a UInt32 holding a 24-bit big-endian length
let signature: Byte4 = 0x50_4B_03_04                        // the bytes 50 4B 03 04, as a hex dump shows them
let masked = payload ^ maskingKey                           // Byte4 ^ Byte4: byte-wise, no byte order involved
```

<!-- src: Bytes/Sources/Bytes/ByteGroup.swift doc comments (literal digits are the bytes in memory order; `^ & | ~` are byte-wise) -->

**Without the type.** A 24-bit big-endian length is three byte reads combined by hand, each checked:

```swift
func length24(_ bytes: [UInt8], at offset: Int) -> UInt32? {
    guard offset >= 0, bytes.count - offset >= 3 else { return nil }
    return UInt32(bytes[offset]) << 16 | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2])
}
```

<!-- src: probe opt-toolkit-a/p1.swift readLength24Plain (returns 3 for the same bytes as the Byte3 read) -->
That is correct. It takes three loads and two shifts where the group takes one or two loads. And its result doesn't say
what it is: a `UInt32` that came from three bytes looks like any other `UInt32`. A `Byte3` keeps its width wherever it
goes, when it is compared, XORed, or matched against a literal.

Three things make the group cheap.

**A read is one load.** On a little-endian processor the integer *is* the loaded bytes. There is no instruction that
loads 3, 5, 6, or 7 bytes, so those widths use two loads that overlap (bytes 0–1 and 1–2 for a `Byte3`), combined with a
shift. They never read past the value. <!-- src: Bytes/OPTIMIZATION.md (old version) §4 "Byte2 … Byte16" and §7 "Odd widths with overlapping loads" -->

**A change of byte order is a byte swap**, which is one instruction (`rev`). For 9 to 16 bytes it is done on two halves
of 64 bits, because LLVM doesn't vectorize 128-bit arithmetic. <!-- src: Bytes/Sources/Bytes/ByteGroup.swift `extension ByteGroup where Integer == UInt128 { var bigEndian }` doc comment -->

**A constant really is one.** Formats compare bytes with fixed signatures, and the natural place for such a value is a
`static let`. Swift computes a `static let` the first time it is used, unless the compiler can work out the value
itself. When it can't, *every* use first asks the runtime whether the value has been computed (`swift_once`). Swift's
compiler can't work out a byte swap in an initializer, so of these two lines only the first is free:

```swift
static let signature: Byte4 = 0x50_4B_01_02              // folded into the code
static let signature = Byte4(0x504B_0102, .bigEndian)    // a byte swap: swift_once on every use
```

<!-- src: Bytes/Benchmarks/RESULTS.md "Integer literals for byte groups" ("`static let signature = Byte4(0x504B_0102, .bigEndian)` compiles to the `swift_once` check again") -->

Parsing the records of a ZIP file takes 281 K instructions with the second and 199 K with the first. So write such
constants as literals, with the digits in the order of the bytes in the file. <!-- src: Bytes/Benchmarks/RESULTS.md "Integer literals for byte groups" -->

Two properties matter when you use them. The operators `^`, `&`, `|`, and `~` work byte by byte and need no order. There
are no shifts, on purpose: "shift by a byte" means something different for each order, and the subscript (`group[0]`) or
`lowHalf` and `highHalf` say which bytes are meant. <!-- src: Bytes/Benchmarks/RESULTS.md "Group operations: ByteGroup operators …" -->
And `Byte16.vector` shows a group as a `SIMD16<UInt8>`, a vector of 16 bytes, without an instruction, which [section
7](#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon) uses for constants. <!-- src: Bytes/Sources/Bytes/ByteGroup.swift Byte16.vector doc comment -->

#### ASCII tags

File formats label things with ASCII text. The header of a PNG image is marked `IHDR`, and its end `IEND`. In code such
a label often becomes the number `0x49_48_44_52`, which nobody can read. `Byte4(ascii: "IHDR")` says the same, and the
compiler turns it into that number. We tested 20,000 labels written both ways: the machine code is the same, and so are
instructions (524 K) and time (36 µs). <!-- src: Bytes/Benchmarks/RESULTS.md "ASCII without tricks" table row 1 -->

```swift
switch try reader.read(Byte4.self) {
case Byte4(ascii: "IHDR"): …
case Byte4(ascii: "IEND"): …
default: …
}
```

<!-- src: Bytes/Sources/Bytes/ASCII.swift ByteGroup.init(ascii:) doc comment -->
Use it where the value is needed, or in a computed property. In a `static let` it would be computed at the first use,
for
the same reason as above. <!-- src: Bytes/Sources/Bytes/ASCII.swift init(ascii:) doc comment -->

Where the type is known, a plain literal will do: `let crlf: Byte2 = "\r\n"`, `let separator: Byte = "/"`, or
`case "IHDR":` in a `switch` over a `Byte4`. The cursors take text as well: `writer.write("HTTP/1.1")` stores constants,
and `reader.expect("qoif")` compares with one. The machine code is the same as with `ByteN(ascii:)`.

All of this depends on **inlining**: the compiler puts the body of a small function in place of the call, and only then
does it see that the text is a constant. It may decline when the function around the call has grown large. That happened
to `write` inside Base64's encoder. The text was then read and stored at run time, and encoding 64 bytes took 15% more
instructions. An attribute, `@inline(always)`, now forces it. After using a convenience like this in a hot loop, look at
the machine code once. <!-- src: Bytes/Sources/Bytes/ASCII.swift (`init(stringLiteral:)`, `init(unicodeScalarLiteral:)`, `write(_:)`, `expect(_:)`); LESSONS.md "Moving clients onto Bytes' own API (2026-12-15)" ASCII literals bullet and "Lifetimes through closures, literal overloads, and stopping a job's whole tree (2026-12-16)" first two literal bullets; Bytes/Benchmarks/RESULTS.md "Bytes API review parts A and B (2026-12-16, M3 Ultra, Swift 6.4.4…)" -->

**Without the tag type.** The tests you would write are a hand-typed byte list or a string comparison:

```swift
bytes.count >= 4 && bytes[0] == 0x49 && bytes[1] == 0x48 && bytes[2] == 0x44 && bytes[3] == 0x52   // magic numbers
bytes.count >= 4 && bytes[0..<4].elementsEqual("IHDR".utf8)                                       // readable
```

The first is four comparisons of bytes, and nothing but the hex digits says what they spell. The second is readable, and
compiles to a call of the generic `elementsEqual` with a string's UTF-8 view. The tag reads like the second and is
cheaper than the first. It loads all four bytes at once (`ldr`), builds the constant in two instructions (`mov` and
`movk`, each of which sets 16 bits), and compares once (`cmp`). The constant is `0x52444849`: the bytes `49 48 44 52`
read as one little-endian number.

<!-- src: probe opt-toolkit-a/p2.swift (isHeaderPlain, isHeaderElements, isHeaderTag), listing p2.s lines 132-246; the constant is built as `mov w9, #18505; movk w9, #21060, lsl #16`, which is 0x52444849, the bytes 49 48 44 52 read as a little-endian word -->

#### `ByteRepresentable`: your own fixed-size types

An IPv4 address is 4 bytes with a name, and a program wants to read one in one step, as it reads an integer. Conform
such a type to `ByteRepresentable` by exposing its bytes as an `InlineArray<N, UInt8>`:

```swift
struct IPv4Address: ByteRepresentable {
    var rawBytes: InlineArray<4, UInt8>
    init(rawBytes: InlineArray<4, UInt8>) { self.rawBytes = rawBytes }
}
let address = try reader.read(IPv4Address.self)
```

<!-- src: Bytes/Sources/Bytes/ByteRepresentable.swift doc comment -->

The standard library has a protocol with the same purpose, `ConvertibleFromBytes`, for types in which any bits are a
valid value. In Swift 6.4 only the standard library's own types may conform to it. An `InlineArray` of bytes does, so
the
cursor loads that, and your `init(rawBytes:)` compiles to nothing when it only stores its argument. <!-- src: Bytes/Sources/Bytes/ByteRepresentable.swift doc comment; Bytes/Benchmarks/RESULTS.md "Custom byte-backed types" -->

**Without the protocol.** The plain ways to build the address from input are four byte reads into the array, one
`read(Byte.self)` each (the "naive" row below), or an unsafe load of the struct from raw memory (`loadUnaligned(as:
IPv4Address.self)`), which is fast but gives up the bounds check and the guarantee that the layout is four bytes.

How the library loads the four bytes matters. Loaded as what they are, an array of bytes, they compile to four loads
(`ldrb`) and the work of packing them together. Loaded as a `UInt32` whose bits are then reinterpreted, they are one
load (`ldr`). So sizes 1, 2, 4, 8, and 16 go through the integer of the same size, and 9 through 15 through two 64-bit
loads that overlap. <!-- src: Bytes/Benchmarks/RESULTS.md "Custom byte-backed types"; Bytes/Sources/Bytes/ByteRepresentable.swift Load.rawBytes (the switch on size) --> The table shows one core's rate with the data in cache and, after the slash, from memory. The last
row is the one without the protocol:

| Reading IPv4 addresses | GB/s |
|---|---|
| `forEach(IPv4Address.self)` | 111 / 78 |
| a loop of `read(IPv4Address.self)` | 110 / 78 |
| naive: four `read(Byte.self)` into an `InlineArray` | 3.4 / 3.7 |

<!-- src: Bytes/Benchmarks/RESULTS.md "Custom byte-backed types" table (from-memory column not in the new run); in-cache column "2026-11-20, M3 Ultra" (baseline m3-final): BytesBenchmarks rows "IPv4: forEach(IPv4Address.self)" 37,855 ns, "IPv4: read(IPv4Address.self) per value" 38,047, "IPv4: naive, 4 × read(Byte.self) per value" 1,234,943, each 4 MiB -->
A type of your own is read as fast as its raw bytes, and one of 4, 8, or 16 bytes as fast as memory delivers them. <!-- src: Bytes/Benchmarks/RESULTS.md "Custom byte-backed types" last line -->

#### Byte order

**Byte order** (endianness) is whether a multi-byte integer is stored least-significant byte first (little-endian, as on
Apple's processors) or most-significant first (big-endian, as in most network protocols). Converting is one instruction.
The question is where the program says which order it means, because a decision that is made at every field is paid for
at every field. Bytes has three places for it:

1. an argument at each call: `read(Byte4.self, .bigEndian)`;
2. a type: `BigEndianBytesReader` reads integers by type with no argument ([section
   3](#3-cursors-bytesreader-byteswriter-and-their-modes));
3. a generic parameter: a parser written once, generic over `Mode: ByteOrderedCursorMode`, for formats whose first bytes
   say which order the rest has ([section 5](#5-structure-sections-length-prefixes-leb128-records-text-dates)). ELF
   (Linux's format for programs) and PCAPNG (captured network traffic) are such formats.

The third needs a word on generics. Swift compiles a generic function either once for all types, asking at run time what
each operation is, or separately for each type it is used with (**specialization**). After specialization the order is a
constant, and the code is the same as if it had been written out.

What is at stake shows in a file whose order is known only at run time. The examples of Apple's `swift-binary-parsing`
pass the order to every read, and each read becomes a call that looks at it. Our version looks once and then calls the
parser for that order. For an ELF file with 65 headers that is 9,013 instructions against 29 K. <!-- src: Bytes/OPTIMIZATION.md (old version) §10 "swift-binary-parsing's examples … The main gap is the byte order, chosen at run time"; BinaryParsingComparison/RESULTS.md -->

Without a library you can do the same: one `switch` before the parse instead of a choice between `UInt32(bigEndian:
raw)` and `UInt32(littleEndian: raw)` at every field. The cost is a second copy of the parser to maintain, which the
generic parameter writes for you.

### 3. Cursors: `BytesReader`, `BytesWriter`, and their modes

A packet is read front to back: a type byte, a length, a name, and so on, each starting where the one before it ended.
Somebody has to keep that position, and check at every step that enough bytes are left. A **cursor** is a small value
that does both: it remembers a position in a span and reads or writes fields in order. A program reads millions of
fields through it, so an instruction more in every read is an instruction more in everything. That is why most of the
library's attention to the compiler went here.

#### One implementation, four kinds

Formats differ in what a cursor has to be able to do. A compressed stream has fields of 3 bits that start in the middle
of a byte; a network packet has only whole bytes, all big-endian. A cursor for everything would make the packet pay for
the 3 bits. So there is one implementation, `GenericBytesReader<Mode>` and `GenericBytesWriter<Mode>`, and the *mode*, a
type given as its parameter, says what this cursor needs. The compiler makes a separate copy for each mode and leaves
out the rest. The names you normally write are aliases:

| Name | Mode | What it adds or removes |
|---|---|---|
| `BytesReader`, `BytesWriter` | `BitAddressable` | fields of any bit width at any bit position |
| `AlignedBytesReader`, `AlignedBytesWriter` | `ByteAligned` | whole bytes only; the bit offset is the constant 0; an explicit byte order at each integer |
| `BigEndianBytesReader`/`Writer` | `BigEndianBytes` | whole bytes, integers read and written by type, big-endian |
| `LittleEndianBytesReader`/`Writer` | `LittleEndianBytes` | the same, little-endian |

<!-- src: Bytes/Sources/Bytes/CursorMode.swift; Bytes/Sources/Bytes/BytesReader.swift typealiases -->

```mermaid
flowchart LR
    G["GenericBytesReader, one implementation"] --> BA["BitAddressable: BytesReader"]
    G --> BY["ByteAligned: AlignedBytesReader"]
    G --> BE["BigEndianBytes: BigEndianBytesReader"]
    G --> LE["LittleEndianBytes: LittleEndianBytesReader"]
    BY -.->|"ByteAlignedCursorMode"| BE
    BY -.->|"ByteAlignedCursorMode"| LE
```

Usage looks the same in each:

```swift
var reader = BigEndianBytesReader(packet.span)
try reader.expect(0x504B_0304 as UInt32)                     // a magic number in the cursor's byte order
let version = try reader.read(UInt16.self)                   // 2 bytes, big-endian
let length = try reader.read(Int.self, as: Byte3.self)       // an Int from 3 bytes
let flags = try reader.read(Byte.self)                       // one byte, to be taken apart by name (section 4)
let body = try reader.read(byteCount: Int(length))           // a RawSpan of the same memory
```

<!-- src: Bytes/Sources/Bytes/Bytes.docc/Bytes.md overview example; Bytes/Sources/Bytes/ByteOrderedCursors.swift (read(_:), read(_:as:), expect); Bytes/Sources/Bytes/BytesReader.swift read(byteCount:); the same reads compiled and run in probe opt-toolkit-a/p1.swift (Packet.init(parsing:)) -->

Each call checks that enough bytes remain, reads them, and moves the position. A call that throws changes nothing. <!-- web -->Step
through the reads above on a 13-byte packet:<!-- /web --><!-- book: The reads above on a 13-byte packet: -->

<!-- viz: opt-toolkit-a-cursor -->
| Call | Position before | Bytes | Value | Position after |
|---|---|---|---|---|
| `expect(0x504B_0304 as UInt32)` | 0 | `50 4B 03 04` | matches | 4 |
| `read(UInt16.self)` | 4 | `00 02` | `2` | 6 |
| `read(Int.self, as: Byte3.self)` | 6 | `00 00 03` | `3` | 9 |
| `read(Byte.self)` | 9 | `80` | `0b1000_0000` | 10 |
| `read(byteCount: 3)` | 10 | `AA BB CC` | a 3-byte `RawSpan` | 13 |
| `read(UInt16.self)` | 13 | none left | throws `.insufficientData` | 13 (unchanged) |
<!-- /viz -->

<!-- src: probe opt-toolkit-a/p1.swift (the packet bytes and the values printed by Packet.init(parsing:): version 2, length 3, flags 128, body of 3 bytes) -->

#### What you would write without a cursor

The plain Swift parse of the same packet keeps an `offset`, checks before each field, and assembles each integer from
bytes:

```swift
enum ParseError: Error { case truncated, badMagic }

struct PlainPacket { var version: UInt16; var length: Int; var flags: UInt8; var body: ArraySlice<UInt8> }

func parse(_ bytes: [UInt8]) throws(ParseError) -> PlainPacket {
    var offset = 0
    func need(_ count: Int) throws(ParseError) { guard bytes.count - offset >= count else { throw .truncated } }
    try need(4)
    let magic = UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    guard magic == 0x504B_0304 else { throw .badMagic }
    offset += 4
    try need(2)
    let version = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    offset += 2
    try need(3)
    let length = Int(bytes[offset]) << 16 | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2])
    offset += 3
    try need(1)
    let flags = bytes[offset]
    offset += 1
    try need(length)
    return PlainPacket(version: version, length: length, flags: flags, body: bytes[offset..<offset + length])
}
```

<!-- src: probe opt-toolkit-a/p1.swift parsePlain (run on the same packet: version 2, length 3, flags 128, body [170, 187, 204]) -->

This is correct code, and for a layout whose offsets are constants Swift compiles it well. For two fields, a `UInt16`
and then a `UInt32`, the code by hand and through a cursor comes out the same: the length is compared, and each field is
a load and a byte swap. So a cursor isn't faster for a fixed layout. What it gives you is these four things:

- **It stays fast when offsets stop being constants.** Once a field's position depends on an earlier one (a length, a
  count), each `bytes[offset + k]` keeps its own bounds check, and a check that the addition doesn't overflow. A ZIP
  file ends with a directory of its entries, whose names vary in length. For a directory of 2,000 entries, offsets by
  hand take 318 K instructions, and the cursor takes 144 K when it is used as [section
  5](#5-structure-sections-length-prefixes-leb128-records-text-dates) shows.
- **Its position stays in a register.** Above, the nested function `need` uses the variable `offset` of the function
  around it. Here the compiler inlines `need`, and all is well. When it doesn't, such a variable has to live in memory,
  where both functions can reach it. "The cursor lives in registers", below, says what that costs.
- **It holds nothing.** `body` is an `ArraySlice`, which keeps the whole array alive. The cursor's `RawSpan` doesn't.
- **It says what went wrong.** A read that throws consumes nothing. The error says whether data is missing
  (`insufficientData`: try again when more has arrived) or wrong (`invalidValue`, `trailingData`), and the cursor's
  `byteOffset` says where.

<!-- src: probe opt-toolkit-a/p2.swift (fieldsPlain, fieldsCursor), listing p2.s lines 1-94; Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" rows "Fields: Bytes, fixed-size records" 199,807 instructions and "Fields: hand-written offsets" 317,695; AGENTS.md "Hidden allocations" (nested functions capturing state are boxed) -->

#### Why byte-aligned cursors are faster

A cursor that can stand in the middle of a byte has to remember where: a bit offset from 0 to 7 and, in the writer, the
byte that is partly written. A format of whole bytes never uses either. But every operation has to look:

```swift
// BytesWriter.write(_: Byte2), in essence:
if bitOffset == 0 {                        // the fast path: one store
    guard capacity - byteOffset >= 2 else { throw .insufficientCapacity }
    store(value, at: byteOffset)
    byteOffset += 2
} else {                                   // mid-byte: merge 16 bits into the partial byte
    (byteOffset, bitOffset, partial) = _writeUnalignedBytes(value, …)
}
```

<!-- src: Bytes/Sources/Bytes/Bytes.docc/UnderstandingTheTypes.md "Why the byte-aligned cursors are faster" -->

You can see that `bitOffset` stays 0 in such a format. The compiler usually can't. In a loop, the value at the start of
one round is the one that the round before left, and the slow path writes it. So the test and the slow path stay. <!-- src: Bytes/Sources/Bytes/Bytes.docc/UnderstandingTheTypes.md (same section) -->

The modes for whole bytes settle the question in the type. The bit offset is a computed property, and a constant of the
mode decides whether it reads the stored field or is 0:

```swift
var _bitOffset: Int {
    @inline(__always) get { Mode.addressesBits ? _bitOffsetStorage : 0 }
    @inline(__always) set { if Mode.addressesBits { _bitOffsetStorage = newValue } }
}
```

<!-- src: Bytes/Sources/Bytes/BytesReader.swift GenericBytesReader._bitOffset -->

Every operation is `@inlinable`: its source is available to the modules that use it, so the compiler can specialize it
there. For an `AlignedBytesWriter` the property is the number `0`, `if bitOffset == 0 { … } else { … }` becomes the fast
path alone, and a loop contains one bounds check and one store. For a `BytesWriter` the code is what it would be without
modes. <!-- src: Bytes/Sources/Bytes/Bytes.docc/UnderstandingTheTypes.md; Bytes/Benchmarks/RESULTS.md "byte-aligned cursors" ("The refactor alone changes nothing") -->

The byte order is a constant of the mode in the same way. There is a detail in it that applies elsewhere: compare such a
constant with a `switch`, not with `==`. The standard library's `==` for `ByteOrder` can't be inlined, so comparing two
constants became a call at every store. A small writer went from 71 instructions to 53 with a `switch`. <!-- src: Bytes/Sources/Bytes/ByteOrderedCursors.swift peek comment "A switch, not ==: the synthesized == stayed an out-of-line call"; AGENTS.md Lessons "The standard library's ByteOrder.== is a call … 71 → 53 instructions" -->

What a cursor for whole bytes saves depends on how much else a program does for each field. The table has the
instructions of five programs after switching from the bit-addressable cursor to the aligned one. QOI is a simple image
format, and its decoder in the last row writes single pixels, so the cursor is most of its work:

| Client | Change |
|---|---|
| MQTT packet encode | −6.1% (5,464 K → 5,132 K) |
| MQTT packet parse | −0.9% to −2.9% |
| Base64 encode, 40–95 bytes | −4.5% to −7.7% |
| DEFLATE decode (every corpus file) | −1.7% to −4% |
| a QOI decoder writing runs one pixel at a time | −22% |

<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-16, byte-aligned cursors" results table -->

**When not to switch.** Another version of the QOI decoder fills runs of equal pixels in one call, and it got *slower*:
54% more instructions with the aligned reader (34.3 G against 22.2 G for 200 images). Each operation does less, but the
compiler saw a different loop, and arranged it badly. It put the loops that fill runs inside the loop over pixels, which
then needed more values than there are registers and kept moving them to the stack and back (**spills**). No hint
changed
its mind, so that decoder keeps `BytesReader`. <!-- src: Bytes/Benchmarks/RESULTS.md "QOI's run-filling decoder keeps BytesReader" --> Measure a hot loop when you switch.

**Which one to take.** A format with flags *inside* a byte is still a format of whole bytes: read the `Byte`, and take
it apart by name ([section 4](#4-bit-level-fields-bitflag-bitfield-bitpattern)). Only fields that cross from one byte
into the next, as in a compressed stream, need the bit-addressable cursors. Where a format has both, you can change over
at a
byte boundary: `AlignedBytesReader(reader)`, which throws in the middle of a byte, and `BytesReader(aligned)`. <!-- src: Bytes/Sources/Bytes/Bytes.docc/UnderstandingTheTypes.md "Which cursor"; BytesReader.swift init(_ reader: consuming BytesReader) -->

#### The cursor lives in registers

A processor computes in **registers**, a few dozen slots inside the core that cost nothing to read. Everything else is
memory. Even in the nearest cache, a value that one instruction stores and the next one needs takes four or five cycles
to come back. A cursor's position changes with every read, so if it lives in memory, every read waits for the one
before. ([Swift to Silicon, section 1.6](FOUNDATIONS.md#16-stores-forwarding-and-why-memory-resident-values-are-slow),
explains why.)
<!-- src: LESSONS.md "HTTP past the fastest libraries" (inout: 4 to 5 cycles), as in HTTPBytes/WRITEUP.md 13.2 -->

A `BytesReader` is small enough for registers: a pointer, a count, a byte offset, a bit offset, and a bit order, 40
bytes
in all. <!-- src: Bytes/OPTIMIZATION.md (old version) §3 "A small struct of plain values: … 40 bytes that fit in registers"; Bytes/Benchmarks/RESULTS.md "Allocation checks" ("the 40-byte cursor and a header") --> The compiler keeps it there as long as nothing needs its *address*. A register has none. A `mutating`
method that isn't inlined is given the address of the value it changes, and so is a function that takes it `inout`. One
such call is enough: the whole struct then lives in memory for the entire function, even on paths that never make the
call.

Three habits avoid that. The library follows them, and [Part II, section 1](#1-keep-hot-state-in-registers), measures
each:

1. **Rare paths take values.** The rarely needed read in the middle of a byte is a `static` function, not a `mutating`
   method. It is given the position and returns the result, and never sees the cursor.
   <!-- src: Bytes/OPTIMIZATION.md (old version) §5 "A slow path that borrows self"; Bytes/Sources/Bytes/BytesReader.swift _unalignedBytes -->
2. **Frequent paths are always inlined**, with the attribute `@inline(__always)`, so there is no call. <!-- src: Bytes/Sources/Bytes/Bytes.docc/UnderstandingTheTypes.md "No run-time generics" -->
3. **No closure captures the cursor**, unless it is inlined. A closure that isn't keeps the variables it uses in memory.
   A writer captured that way runs at 0.6 GB/s, and as a local variable at 54. <!-- src: Bytes/OPTIMIZATION.md (old version) §5 "A cursor captured by a closure"; Bytes/Benchmarks/RESULTS.md "Writing" harness lessons (0.6 GB/s against 54 with a local writer) -->

#### What a read compiles to

A safe read has to check that its bytes are there. The question is what is left of that check once two, or ten, reads
follow each other. In the library's source, reading a byte group looks like this (`read` then moves the position):

```swift
_assumeInvariant()
if likely(_bitOffset == 0) {
    guard likely(span.byteCount &- _byteOffset >= T.byteCount) else { throw .insufficientData }
    return unsafe Load.group(T.self, from: span, at: _byteOffset)   // unchecked load; the guard just checked it
}
```

<!-- src: Bytes/Sources/Bytes/BytesReader.swift peek<T: ByteGroup> -->

Three things do the work. `likely` tells the compiler which way a branch usually goes, so that the rare code is moved
out of the way. The check subtracts with `&-`, which doesn't trap on overflow: the cursor knows that it can't happen,
and a trap would be one more exit to generate. And `_assumeInvariant()` tells the compiler three facts that always hold,
and that it couldn't find out by itself:

```swift
unsafe assume(_byteOffset <= span.byteCount)
unsafe assume(_bitOffset >= 0)
unsafe assume(_bitOffset < 8)
```

<!-- src: Bytes/Sources/Bytes/BytesReader.swift _assumeInvariant -->

With them, LLVM knows that the number of bytes left is never negative, and that reading two bytes makes it two smaller.
So the checks of two fields in a row become two comparisons of the same number with constants.

The assembly listings in this document are ARM64 in Apple's disassembly syntax, the text `objdump` prints, with a
comment after `;` on each line saying what it does in that code. You do not need to know assembly to follow them: the
first lines of a listing say what the code is and what its important registers hold. For a primer, see [Reading ARM64
assembly](FOUNDATIONS.md#3-reading-arm64-assembly) in "Swift to Silicon".

Here are two reads (a `Byte2` then a `Byte4`, big-endian), as compiled; the cold throw paths are left out.
In this listing `x0` holds the address of the first byte to read and `x1` the number of bytes available:

```asm
    ; x0 = pointer to the data, x1 = byte count. A `wN` register is the low 32 bits of `xN`.
    ; `cmp` sets the flags (it subtracts and keeps only the result's flags); `b.ls` reads them.
    cmp   x1, #1          ; compare the count with 1
    b.ls  throw1          ; unsigned count <= 1: fewer than 2 bytes left, so the first read throws (label throw1)
    cmp   x1, #5          ; compare the count with 5
    b.ls  throw2          ; count <= 5: fewer than 6 bytes left, so the second read throws
    ldrh  w8, [x0]        ; load the 2 bytes at x0 into w8 (zero-extended): the Byte2 as one load ...
    ldur  w9, [x0, #2]    ; load 4 bytes from the address x0 + 2: the Byte4 at offset 2
    rev   w8, w8          ; ... byte-swapped to big-endian; the value lands in the upper 16 bits of w8
    rev   w9, w9          ; byte-swap it to big-endian
    add   w0, w9, w8, lsr #16   ; result = Byte4 + (w8 shifted right 16 to bring the Byte2 down); w0 is returned
```

<!-- src: probe opt-toolkit-a/p2.swift fieldsCursor, p2.s lines 34-48 (the throw paths, lines 49-87, omitted); Xcode 27.3, Swift 6.4.4 -->

Two comparisons with constants cover both reads, and each read is one load and one byte swap.

A fourth fact, `_byteOffset >= 0`, is just as true, and is left out on purpose. With it, LLVM no longer vectorized loops
of single reads, which went from 113 GB/s to 14 for values of 4 bytes. Without it, reading a ZIP directory field by
field
takes 11% more instructions (291 K against 263 K) in the same time. <!-- src: Bytes/Sources/Bytes/BytesReader.swift _assumeInvariant doc comment; Bytes/Benchmarks/RESULTS.md "Making loops of single reads vectorize" --> A hint that is true can still hurt, so test each one alone.

#### Reading in bulk: one check, then a loop

Some data is one long row of the same thing: a table of offsets, the samples of a sound. One check for each value is
then one check too many, and it keeps the compiler from working on several values at once. By hand, summing every
big-endian `UInt32` of a buffer is this loop:

```swift
func sum(_ bytes: [UInt8]) -> UInt64 {
    bytes.withUnsafeBytes { raw in
        var sum: UInt64 = 0
        var offset = 0
        while offset + 4 <= raw.count {
            // Unsafe: an unaligned load. Safe: `offset + 4 <= raw.count` was just checked.
            sum &+= unsafe UInt64(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            offset += 4
        }
        return sum
    }
}
```

<!-- src: probe opt-toolkit-a/p1.swift sumPlain (equal to sumForEach on 64 bytes: 30712203120) -->
It needs an unsafe pointer, because the safe `RawSpan.load(fromByteOffset:as:)` would check the offset a second time.
And its own condition has to be recognized by the compiler as something it can decide once. The cursor checks once by
construction:

```swift
var sum: UInt64 = 0
reader.forEach(Byte4.self, .bigEndian) { sum &+= UInt64($0) }      // one bounds check, then a counted loop

let offsets = try [UInt32](capacity: count) { (output) throws(BytesError) in   // bulk read into an OutputSpan
    try reader.read(Byte4.self, .bigEndian, into: &output)
}
```

<!-- src: Bytes/Sources/Bytes/BytesReader.swift forEach and read(_:_:into:) doc comments -->

`forEach` checks the bounds up front and then counts through the values with unchecked loads. Your closure is inlined
into the loop, so LLVM sees the loads, the change of byte order, and your code together, and can vectorize all of it.
That needs the whole `forEach` to be inlined too. Otherwise the variables that the closure changes (`sum` here) live in
memory
and are stored in every round. <!-- src: Bytes/Sources/Bytes/BytesReader.swift forEach (comment "Always inlined: if the optimizer outlines a loop that calls a closure …") --> The same holds for cursors: a decoder for QOI images takes
21% less time (7.8 ms against 9.9) with its cursors in local variables than with a closure that captures them. <!-- src: BinaryParsingComparison/RESULTS.md "A Bytes caveat this exposed" (Bytes 9.9 → 7.8 ms); Bytes/OPTIMIZATION.md (old version) §5 -->

The loop vectorizes for every width, down to single bits. Compare the rows of the table with the first one, which only
loads the data and does nothing with it. The first column is one core; in the second, all cores share a memory that
delivers about 254 GB/s at most:

| Width | One core, from memory | All 32 cores |
|---|---|---|
| raw SIMD loads (reference) | 77 GB/s | 237 GB/s |
| `Byte`, `Byte2`, `Byte4`, `Byte8` | 75–77 GB/s | 228–236 GB/s |
| `Byte3` | 19 GB/s | 237 GB/s |
| `Byte16` | 56 GB/s | 235 GB/s |
| `Nibble` | 50 GB/s | 236 GB/s |
| `Bit` | 11 GB/s (88 billion values/s) | 237 GB/s |

<!-- src: Bytes/Benchmarks/RESULTS.md "Read bandwidth: every width, 1 bit to 16 bytes" Results table and bullets; cells updated from "2026-11-20, M3 Ultra" (baseline m3-final), 512 MiB: BytesBenchmarks rows "Raw SIMD read (reference), memory (512 MB), 1 core" 6,942,719 ns (77.3 GB/s) and "32 cores" 2,263,039 (237), "Byte4, memory, 1 core" 7,139,327 (75.2), "Byte, memory, 32 cores" 2,273,279 (236), "Byte16, memory, 1 core" 9,560,063 (56.2), memory ceiling from Tools/probes/results/M3-Ultra-2026-11-29/mem-threads.tsv (254 GB/s, reached from 16–20 threads); the other cells and the 228 and 75 ends are from the earlier run -->

Widths of 1, 2, 4, and 8 bytes are as fast as loading alone. The others need a shuffle, or several steps, for each
register, and catch up once the cores share the memory.

What you do with the values can cost more than reading them. A vector register holds eight values of 16 bits. Adding
them to a 64-bit total widens each to 64 bits, so that one register becomes four, and `Byte2` drops to 37 GB/s. Summed
in
its own width it runs at 75. <!-- src: Bytes/Benchmarks/RESULTS.md same section ("Byte2 37 → 75 GB/s") --> The same happened inside the library for small widths: unpacking `Nibble`s into
64-bit numbers ran at 6.0 GB/s, and a byte at a time, 16 to a register, it runs at 50. <!-- src: Bytes/Benchmarks/RESULTS.md "Vectorization, checked in the assembly" change table -->

A closure isn't always convenient. Two other forms give you something to loop over:

- `read(_:count:)` returns a typed span of the input itself. Nothing is copied or converted, so it's for data that is
  already in the processor's byte order, and it throws `.misaligned` where the memory isn't aligned for the type. As
  [section 1](#1-borrowed-memory-spans-and-inlinearray) noted, it is fast for elements of 4 bytes and slower for others. <!-- src: Bytes/Sources/Bytes/ConvertibleFromBytes.swift read(_:count:) doc comment -->
- `values(of: Byte3.self, .bigEndian)` returns a view for a `for` loop. It converts 1,024 values at a time into a buffer
  and hands you those. Storing and loading them again costs up to 2.5x a `forEach` whose body does nearly nothing (4.4x
  for `Bit`). The more your loop does, the less that matters. <!-- src: Bytes/Sources/Bytes/Iteration.swift ByteGroupValues.Iterator doc comments; Bytes/Benchmarks/RESULTS.md "`for`-`in` (Iterable)" -->

```swift
let lengths = reader.values(of: Byte3.self, .bigEndian)      // bind the view to a let first
for length in lengths { total &+= length }
```

<!-- src: Bytes/Sources/Bytes/Iteration.swift values(of:_:) doc comment -->
The view needs a name of its own. Swift 6.4 rejects `for x in reader.values(…)`, as it does `for x in array.span`. And
declare a reader that you loop over as `var`: with a `let`, this compiler allocates memory for the cursor at every loop. <!-- src: Bytes/Benchmarks/RESULTS.md "Allocation checks" (the AllocBoxToStack explanation; swiftlang/swift#93942 for the related consuming-parameter gap) -->

#### Undoing a read: all or nothing

Data from a network arrives in pieces, and a piece may end in the middle of a record. The parser then has to go back to
the record's start and try again when more is there. A single read that throws consumes nothing, so it can be repeated.
For several reads in a row there are two ways. `reader.position` remembers where the cursor is, and
`reader.rewind(to:)` takes it back there, which is two stores. Or `atomically { … }` runs a closure, and rewinds when it
throws.

The closure is nicer to read, and it is where the third habit from above matters. The first table below has the same
reads in four forms. Written out inside `atomically`, they take 64% more instructions, because the closure is too long
to be inlined and its cursor then lives in memory. In a function that is always inlined, and is called from the closure,
they cost nothing extra. <!-- src: Bytes/Benchmarks/RESULTS.md "From the swift-binary-parsing comparison" table; Bytes/Sources/Bytes/BytesReader.swift atomically doc comment --> For long sequences prefer `position` and `rewind(to:)`. The other two tables sum up this
section and the search in [section 7](#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon).

<!-- viz: opt-toolkit-a-bars -->
| Reads of a 2,000-entry zip directory | Instructions |
|---|---|
| plain reads | 264,000 |
| inside `atomically`, calling an `@inline(__always)` function | 264,000 |
| inside `atomically`, body written in the closure | 432,000 |
| between `position` and `rewind(to:)` | 270,000 |

| Fields of a 2,000-entry zip directory | Instructions |
|---|---|
| `Bytes`, fixed-size records | 144,000 |
| `Bytes`, field by field | 264,000 |
| hand-written offsets over `RawSpan.load` | 317,695 |

| Finding a 4-byte signature 64 KB back | Instructions |
|---|---|
| `lastByteOffset(of:)` | 50,655 |
| `RawSpan.load` at every offset | 788,479 |
<!-- /viz -->

<!-- src: Bytes/Benchmarks/RESULTS.md "From the swift-binary-parsing comparison" (144,000; 264,000; 264,000; 432,000; 270,000); baseline m3-final rows "Fields: hand-written offsets" 317,695 (unchanged within 2% there), "Search 64 KB backwards: lastByteOffset(of:)" 50,655 and ": RawSpan.load per offset" 788,479 -->

#### Writers

Writing a packet is the same walk in the other direction: a field, then the next one behind it, in memory that has to be
large enough. `BytesWriter` is the cursor for that. It writes into memory you already have (a `MutableRawSpan`), or into
a new array that is built around it:

```swift
let wire = try [UInt8](alignedByteCapacity: 64) { (writer) throws(BytesError) in      // an AlignedBytesWriter
    try writer.write(0x504B_0304 as Byte4)
    try writer.write(Byte2.self, .bigEndian, count: 3) { UInt16(truncatingIfNeeded: $0 &* 2) }   // a generating write
}
```

<!-- src: Bytes/Sources/Bytes/BytesWriter.swift `[UInt8].init(alignedByteCapacity:writing:)`, write(_:_:count:_:) -->

**Without the writer** you append to an array, and each `append` is a capacity check and a possible reallocation:

```swift
var wire: [UInt8] = []
wire.reserveCapacity(64)
wire += [0x50, 0x4B, 0x03, 0x04]                       // a temporary array per literal, unless optimized away
for index in 0..<3 {
    let value = UInt16(truncatingIfNeeded: index &* 2)
    wire.append(UInt8(value >> 8)); wire.append(UInt8(truncatingIfNeeded: value))   // big-endian by hand
}
```

It is correct, and after the `reserveCapacity` it allocates little. But every `append` checks the capacity, and every
number is taken apart by hand. The writer checks once for each write, or once for a whole row of values, and takes the
byte order as an argument. When there is no room it throws `insufficientCapacity` and doesn't grow, which is what you
want for a buffer of a fixed size.

**Making the array.** Swift's own initializers that hand you uninitialized memory, such as
`[UInt8](capacity:initializingWith:)`, allocate it through a generic function that isn't specialized for bytes. That
costs about 500 instructions and 27 ns more for each array, at any size. The builders go around it: they reserve an
empty array and
append to it (`append(addingCapacity:)`). Making 1,000 arrays of 38 bytes takes 1,228 K instructions instead of 1,696 K. <!-- src: Bytes/Sources/Bytes/BytesWriter.swift `[UInt8].init(byteCapacity:…)` doc comment; AGENTS.md Lessons "The standard library's [UInt8](capacity:initializingWith:)"; Bytes/Benchmarks/RESULTS.md "Array builders" table -->

**Say what the closure throws**, as in `{ (writer) throws(BytesError) in … }`. Without it Swift assumes that the closure
may throw anything, and some functions that take one then aren't inlined (3% more instructions). <!-- src: AGENTS.md Lessons "Closures passed to a generic throws(E) parameter"; Bytes/Sources/Bytes/BytesWriter.swift `[UInt8].init(byteCapacity:bitOrder:writing:)` doc comment ("no longer matters here: both forms measured the same"); Bytes/Sources/Bytes/Sections.swift forEachRecord doc comment -->

**Many values at once.** The last line of the example is the counterpart of `forEach`: `write(_:_:count:_:)` takes a
closure from an index to a value, and the loop of stores vectorizes together with it. `Byte4` is written to memory at 89
GB/s by one core, where storing vectors without computing anything reaches 118. <!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final), 512 MiB: BytesBenchmarks rows "Write: Byte4, memory (512 MB), 1 core" 6,062,079 ns (88.6 GB/s) and "Write: Raw SIMD store (reference), memory (512 MB), 1 core" 4,567,039 ns (117.6) --> For fields smaller than a byte
this form matters most. Written one at a time, each goes into the byte that the one before left half done, so each write
waits for the last. Packing whole bytes at a time is 110x faster for nibbles. <!-- src: Bytes/Benchmarks/RESULTS.md "Write bandwidth" bullets ("110x faster for nibbles") -->

**Writing more than is needed.** A decompressor writes a few bytes at a time, and how many differs at every step. A
loop, or a branch on the number, is a guess that the processor often gets wrong, at some 17 cycles each. So the writer
can store a whole word of 8 bytes and move on by only as many as are meant (`write(_:byteCount:allowingOverrun:)`). The
bytes after those are garbage, and the next write replaces them. The same trick works for the copies that a decompressor
makes,
which are worth a closer look: the plain version has a trap in it, and the fast one has two cases. <!-- src: Bytes/Sources/Bytes/BytesWriter.swift write(_:byteCount:allowingOverrun:), copy(fromDistance:count:allowingOverrun:), copyOverrun; FOUNDATIONS 1.5 (about 17 cycles a wrong guess) -->

#### A back-reference copy, by hand and by `copy(fromDistance:count:allowingOverrun:)`

Most compression formats (DEFLATE, LZ4, Zstandard) are built on **LZ77**: text that has occurred before is replaced by a
**back-reference**, "copy `count` bytes starting `distance` bytes back in the output". When `count` is larger than
`distance`, the copy reads bytes that it has just written. That is allowed, and useful: the result is the last
`distance` bytes repeated, and a `distance` of 1 is a run of one byte. The plain Swift that is correct for every case
copies one byte at a time:

```swift
func copyBack(_ output: inout [UInt8], distance: Int, count: Int) {
    precondition(distance >= 1 && distance <= output.count)
    for _ in 0..<count {
        output.append(output[output.count - distance])     // reads a byte that may have been written an iteration ago
    }
}
```

<!-- src: probe opt-toolkit-a/p1.swift copyBackPlain (checked equal to the API for distances 1, 2, 3, 7, 8, 15, 16, 20, 40 and counts 0, 1, 5, 16, 33, 50) -->
`memcpy`, or a copy of 16 bytes at a time, would be wrong when `count` is larger than `distance`: the bytes to copy
don't exist yet. So a careful first version is this loop, and it is slow in three ways. Every append checks the
capacity, every read checks its bounds, and with a small distance each read waits for the byte that the round before has
just stored.

`copy(fromDistance:count:allowingOverrun:)` may write up to 32 bytes too many (`copyOverrun`), if there is room for
them. Then a copy of up to 32 bytes is always the same few instructions, whatever its length, with no loop and no branch
on the length. There are two cases:

- **A distance of 16 or more.** The 16 bytes at `distance` already exist, so the copy is two loads and two stores of 16
  bytes, and a loop of such pairs for longer ones.
- **A distance of 1 to 15.** The result is a short pattern, repeated. The writer loads the 16 bytes before the cursor
  once. The instruction `tbl` ("table lookup") then builds a register of output from them: it takes 16 indexes, and
  picks the byte at each. Output byte `i` is loaded byte `(16 − distance) + i % distance`, and the indexes come from a
  constant table, so nothing is divided. Two lookups make 32 bytes. For longer copies the first register is stored
  again and again, each time a multiple of `distance` further on, so nothing has to be loaded a second time.

<!-- viz: opt-toolkit-a-copy -->
The 16 bytes before the cursor are `a` to `p`. One load takes them all, and one `tbl` picks the next 16 bytes of output
by the indexes `(16 − distance) + i % distance`:

| Distance | The pattern | Indexes of output bytes 0, 1, 2, … | Output |
|---|---|---|---|
| 1 | `p` | 15, 15, 15, 15, … | `pppppppppppppppp` |
| 2 | `op` | 14, 15, 14, 15, … | `opopopopopopopop` |
| 3 | `nop` | 13, 14, 15, 13, 14, 15, … | `nopnopnopnopnopn` |
| 5 | `lmnop` | 11, 12, 13, 14, 15, 11, … | `lmnoplmnoplmnopl` |
| 8 | `ijklmnop` | 8, 9, 10, … 15, 8, 9, … | `ijklmnopijklmnop` |
<!-- /viz -->

<!-- src: Bytes/Sources/Bytes/BytesWriter.swift copyShortMatch doc comment and `_shortMatchIndices` ("pattern byte i is loaded byte (16 − d) + i % d"), copy(fromDistance:count:allowingOverrun:) body -->

Near the end of the output there is no room to write too much, and near its start there aren't 16 bytes to load. In both
places the same call copies exactly, and slowly. Checking for room has a trap of its own: a hostile `count` close to
`Int.max` makes `count + 32` wrap around to a small number. [Part II, section 2](#a-guard-that-can-wrap), shows how to
write such a check.

#### Why reading and writing are separate types

One cursor that does both would be less to learn. But whoever may write to memory must be the only one who can reach it;
Swift checks that. A span that such a cursor hands out could borrow only the cursor, not the memory behind it, and as
long as you held it, the cursor couldn't read the next field: the compiler would report overlapping accesses. Reading
through it would not be faster either. <!-- src: Bytes/Benchmarks/RESULTS.md "Should reading and writing share one type? No." -->

#### Unchecked forms, and when they are justified

The standard library's loads are checked, so a cursor built on them would be safe without a word of `unsafe`. Why
doesn't ours do that? Because then every read is checked twice. The library's check begins with "is the offset
negative?", which is the one fact that the cursor can't tell the compiler (above), so the two checks don't merge. We
measured it: parsing field by field takes 24% more instructions, reading odd widths costs 2 to 8 times as much, and the
loops over many values
no longer vectorize. So the cursor checks once, and loads unchecked behind that. <!-- src: Bytes/Benchmarks/RESULTS.md "Safe constructs instead of unsafe ones" tables and pattern paragraph -->

Where the checked form compiles as well, we use it. Cutting a cursor for a section out of a larger one is checked by the
standard library, and that is even faster: fixed-size records take 7.3 µs instead of 10.6. <!-- src: Bytes/Benchmarks/RESULTS.md "Safe constructs instead of unsafe ones", first table -->
For a checksum that reads 16 bytes at a time, Swift's checked view of a span as chunks (`RawSpan.chunks(of:)`) took the
loop from 8 instructions to 6.
<!-- src: Bytes/Benchmarks/RESULTS.md "SE-0525 safe loads (Bytes core)"; Bytes/Sources/Bytes/CRC32.swift updateRegister -->

A few unchecked functions are public, and their names begin with `unsafe`. Each is for a loop that proves its bounds
once for a whole block, and a comment at the call says how (sections
[6](#6-entropy-coding-building-blocks-bitbuffer-bitwriter-huffmantable) and
[7](#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon)).

### 4. Bit-level fields: `BitFlag`, `BitField`, `BitPattern`

Formats pack small values into one byte to save room: in MQTT's CONNECT packet, one byte holds five flags and a two-bit
number. A byte of flags is read as a `Byte` and taken apart. The obvious way is shifts, masks, and bit numbers at every
use, where `3` and `4` mean something only beside the specification. The named form declares each field once, as a
**descriptor** (a value that names the field's bit positions), and uses it by name:

```swift
enum ConnectFlags {
    static var userName: BitFlag { BitFlag(bit: 7) }
    static var willQoS: BitField<QualityOfService> { BitField(bits: 3...4) }   // an enum with UInt8 raw values
    static var reserved: BitFlag { BitFlag(bit: 0) }
}
let flags = try reader.read(Byte.self)
try flags.requireClear(ConnectFlags.reserved)                  // throws .invalidValue if set
let qos = try flags.value(of: ConnectFlags.willQoS)            // throws for a raw value with no case
let hasUserName = flags[ConnectFlags.userName]                 // a Bool
guard flags.matches("01??_??0?") else { throw BytesError.invalidValue }   // a BitPattern literal
```

<!-- src: Bytes/Sources/Bytes/Bytes.docc/UnderstandingTheTypes.md "Named fields"; Bytes/Sources/Bytes/BitFields.swift header comment; descriptors, the three reads, and the pattern compiled and checked against the hand-written form for all 256 byte values in probe opt-toolkit-a/p3.swift -->

**Without the descriptors** the same checks are masks and shifts with the positions written at every use:

```swift
enum QualityOfService: UInt8 { case atMostOnce = 0, atLeastOnce = 1, exactlyOnce = 2 }

func connectFlags(_ flags: UInt8) throws(BytesError) -> (userName: Bool, willQoS: QualityOfService) {
    guard flags & 0b0000_0001 == 0 else { throw .invalidValue }                       // reserved bit 0
    guard let qos = QualityOfService(rawValue: flags >> 3 & 0b11) else { throw .invalidValue }   // bits 3 and 4
    return (flags & 0b1000_0000 != 0, qos)                                            // bit 7
}
func settingQoS(_ flags: UInt8, _ qos: QualityOfService) -> UInt8 {
    flags & ~(0b11 << 3) | qos.rawValue << 3                                          // clear bits 3-4, then set them
}
let isVersion1 = flags & 0b1100_0010 == 0b0100_0000                                   // "01??_??0?"
```

<!-- src: probe opt-toolkit-a/p3.swift connectFlagsPlain, setQoSPlain, matchesPlain -->
This is correct and costs the same at run time. What it costs is care. The position of the field in bits 3 and 4 is
written as a shift, as a mask, and as the mask that clears it, and the three must agree, here and wherever else the
field is used. With descriptors it is written once. The table takes one byte apart, field by field:

<!-- viz: opt-toolkit-a-bitfield -->
For the byte `0b1000_1010` (`0x8A`) and `ConnectFlags` above:

| Descriptor | Bits | `value >> offset & mask` | Result |
|---|---|---|---|
| `userName` | 7 | `0x8A >> 7 & 1` | `true` |
| `willQoS` | 3...4 | `0x8A >> 3 & 0b11` | `1`, `QualityOfService.atLeastOnce` |
| `reserved` | 0 | `0x8A >> 0 & 1` | `0`, clear |
| pattern `"01??_??0?"` | all 8 | `0x8A & 0b1100_0010 == 0b0100_0000` | no (the top bits are `10`) |
<!-- /viz -->

There are three descriptors:

- `BitFlag(bit:)` is one bit, read and written as a `Bool`.
- `BitField<Value>(bits:)` is adjacent bits, read and written as an `Int`, a `Bits` value, or an enum with an integer
  raw value. Positions count from the least significant bit. Some specifications draw bit 0 on the left, and for those
  there
  are initializers that count from the other end. <!-- src: Bytes/Sources/Bytes/BitFields.swift BitFlag/BitField initializers -->
- `BitPattern` checks several bits at once, written as a specification draws them: `0` and `1` must match, `?` may be
  either, and `_` separates groups. <!-- src: Bytes/Sources/Bytes/BitFields.swift BitPattern doc comment -->

They work on any integer. A date in the format of DOS packs year, month, and day into 16 bits, and its month is
`date[DOSDate.month]`. Setting a field leaves the other bits alone. <!-- src: Bytes/Sources/Bytes/BitFieldAccess.swift -->

#### Why they cost nothing

A value that describes a field sounds like something that has to be looked at while the program runs. It doesn't: its
positions are constants, and after inlining, the compiler computes with them. Reading a field becomes
`value >> offset & mask`, and writing one `value & ~(mask << offset) | (new << offset)`, as if you had typed the
numbers. <!-- src: Bytes/Sources/Bytes/BitFieldAccess.swift `_bits(of:)`, `_setBits` -->

How can one be sure? By asking the compiler, and there is an elegant way. Write the same function twice, with the
descriptors and by hand, and forbid inlining of both. LLVM merges functions whose machine code is identical. So if only
one is left, they were the same. Do that in a *different* module from the library's, because other modules see only what
the library marks as inlinable. Flags and fields pass, and so does `flags.matches("01??_??0?")`: it is one jump to the
function written by hand. <!-- src: Bytes/OPTIMIZATION.md (old version) §2 "Check a new API's code from another module" and §4 "BitFlag, BitField, BitPattern"; AGENTS.md Lessons "Check a new API's codegen from another module" -->

One difference is intended. Setting a field to a value that isn't known while compiling also checks that it
fits, which is a comparison and a branch.

<!-- src: probe opt-toolkit-a/p3.swift (matchesPlain, matchesPattern, setQoSPlain, setQoSNamed), listing p3.s lines 259-293 and 11448-11453: `matchesPattern` is `b _$s2p312matchesPlainySbs5UInt8VF`; setQoSNamed adds `and w8, w1, #0xff; cmp w8, #3; b.hi` and a `brk`; Xcode 27.3, Swift 6.4.4 -->

MQTT's flags, ZIP's dates and attributes, and the headers of the compressed formats are all declared this way, at the
same cost as shifts and masks by hand.
<!-- src: Bytes/Benchmarks/RESULTS.md "the proposals pass", "Kept, measured neutral" -->

If you write something similar, three details decide whether it is free:

- **Declare the descriptors as computed properties** (`static var … { … }`), not as `static let`. A `static let` may be
  computed at its first use, and then every use asks whether that has happened. <!-- src: Bytes/Sources/Bytes/BitFields.swift header comment -->
- **Force the inlining of what reads a literal.** `BitPattern` goes through the text `"01??_??0?"` once, and makes two
  numbers of it: which bits matter, and what they have to be. Inlined, all of that happens while compiling. Not inlined,
  the text is parsed at every call. <!-- src: AGENTS.md Lessons "a BitPattern literal folded to its two masks only with @inline(__always) on both initializers"; Bytes/Sources/Bytes/BitFields.swift BitPattern.init(_:), Bytes/Sources/Bytes/BitFieldAccess.swift matches(_:) -->
- **Check or mask, not both.** A setter can make sure that a value fits by checking it, or by cutting off what is too
  much. Ours checks with a `precondition`, which the compiler can use: after it, nothing is left to cut off. Checking in
  debug builds only and masking always took 0.8% more instructions for writing an MQTT packet. <!-- src: Bytes/Sources/Bytes/BitFieldAccess.swift subscript(field: BitField<R>) setter comment; Bytes/OPTIMIZATION.md (old version) §10 "What tracking caught" -->

#### Bit fields in a stream

Everything so far took apart a byte that had been read whole. Some formats have fields that start in one byte and end in
the next. For those, the bit-addressable cursor reads any number of bits from where it stands: `read(Nibble.self)`,
`read(Bits<3>.self)`, `read(Bool.self)`, or `read(bitCount:)` for a width known only at run time (0 to 64 bits).

Writing them in general means loading the bytes around the cursor, merging, and storing several. Widths that divide 8
are easier: after other values of the same width, one of them always fits in the current byte. So they have a path of
their
own, which takes 30% (`Nibble`) to 36% (`Crumb`) fewer instructions. <!-- src: Bytes/Sources/Bytes/BytesWriter.swift write<Bits> comment; Bytes/Benchmarks/RESULTS.md "Cleanup and improvements (2026-11-19)" table -->
For many at once, use the form from [section 3](#writers) that packs whole bytes. <!-- src: Bytes/Benchmarks/RESULTS.md "Write bandwidth" bullets -->

A value that is *already in a register* needs no cursor. `value[bits: 3..<8]` checks the range and gives those bits.
With constants the check disappears. With positions known only at run time it stays, and the subscript is 23
instructions. For
code that knows its positions are valid, `bits(from:upTo:)` is the same without the check, in 5. <!-- src: Bytes/Sources/Bytes/Bits.swift bits(from:upTo:) doc comment; Bytes/Benchmarks/RESULTS.md "2026-11-10: conveniences …" ("bits(from:upTo:) 5 against 8 (and 23 for the checked subscript)") --> `bits(from:count:)` takes a width in place of an end, for callers who have that. <!-- src: Bytes/Sources/Bytes/Bits.swift bits(from:count:) doc comment -->

### 5. Structure: sections, length prefixes, LEB128, records, text, dates

Real formats are more than a row of fields. They nest: a length, then that many bytes of something with fields of its
own. They have integers whose size depends on their value, names that end at a zero byte, and numbers written as text.
Each of these is easy to read wrongly, and the wrong reading shows only with a damaged file, or a hostile one. This
section goes through them. In all of them, the aim is that the compiler, too, can see where each part ends.

#### Sections and length prefixes

An entry in a ZIP file's directory begins with 17 fields, 46 bytes in all. Read one after another, that is 17 checks.
But one would do: are there 46 bytes? `readSection(byteCount:)` asks that, and returns a *cursor of its own* over them.
No read through it can leave the section. And when the size is a constant, the compiler can see that bytes 4 and 5 of 46
exist, so the reads inside need no checks at all:

```swift
// Field by field: a check per field.
let signature = try reader.read(Byte4.self)
let version = try reader.read(Byte2.self, .littleEndian)
// … 15 more fields

// One check for the record, none per field.
var record = try reader.readSection(byteCount: 46)
let signature = try record.read(Byte4.self)
let version = try record.read(Byte2.self, .littleEndian)    // bytes 4..<6 of 46: known in bounds
```

<!-- src: Bytes/OPTIMIZATION.md (old version) §6 "Give the record a known size"; Bytes/Sources/Bytes/Sections.swift readSection doc comment; the `readSection(byteCount:)` form compiled and run in probe opt-toolkit-a/p3.swift (headerFields) -->

**Without sections** you slice the array and index from an offset that you add up yourself:

```swift
guard bytes.count - offset >= 46 else { throw ParseError.truncated }
let record = bytes[offset..<offset + 46]                  // an ArraySlice: retains the array
let version = UInt16(record[record.startIndex + 4]) | UInt16(record[record.startIndex + 5]) << 8
//            ^ a slice is indexed from its own startIndex, not from 0: the classic off-by-one
offset += 46
```

A slice keeps the indices of the array it was cut from, and that is how such code usually goes wrong. A section's cursor
starts at 0. Its implementation is one line, a new cursor over the bytes that were cut out:

```swift
try Self(read(byteCount: byteCount), byteOffset: 0, bitOffset: 0, bitOrder: bitOrder)   // readSection(byteCount:)
```

<!-- src: Bytes/Sources/Bytes/Sections.swift readSection(byteCount:) body -->

For a directory of 2,000 entries, sections take 144 K instructions. The same reads field by field take 264 K, and
offsets
by hand with the standard library's checked loads 318 K. <!-- src: Bytes/Benchmarks/RESULTS.md "From the swift-binary-parsing comparison"; baseline m3-final "Fields: hand-written offsets" 317,695 --> With
the checks gone, the compiler can even load two neighboring fields with one instruction (`ldp`, "load pair"). <!-- src: Bytes/Benchmarks/RESULTS.md "Assembly findings" ("paired loads (ldp w7, w19, [x17, #16])") -->

Most sections aren't of a fixed size, and say how long they are. There is a form for each way in which formats do that:

- `read(sectionPrefixedBy: Byte2.self, .bigEndian)` reads a length, then a section. When it fails it has consumed
  nothing, not even the length.
- `readSectionIfComplete(prefixedBy:_:)` is for streams, and returns `nil` until the whole section has arrived.
- `read(bytesPrefixedBy:_:)` and `read(utf8PrefixedBy:_:)` return the bytes as a span, or as text.
- `forEachRecord(tag:length:_:paddedTo:_:)` walks a row of records that each have a type, a length, and contents, with
  padding between them if the format wants it. <!-- src: Bytes/Sources/Bytes/Sections.swift; Bytes/Benchmarks/RESULTS.md "2026-11-10: conveniences …" ("forEachRecord … no closure inside, so the cursor stays in registers") -->

When you are done with a section, `expectEnd()` throws if something is left in it.

**Lengths can lie.** A length from a file may be larger than the file, or negative once it's an `Int`. Swift's own
functions trap on a negative count, which ends the program. The cursor's functions throw `.invalidValue`. Written
plainly, the check is two comparisons, `n >= 0 && n <= remaining`. One is enough: `UInt(bitPattern: n) <=
UInt(bitPattern: remaining)`. Seen as an unsigned number, a negative `n` is huge, and fails the same test as one that is
too large. In our decoder for LZ4, which
reads a length at every step, the single comparison saves 2% of all instructions. <!-- src: Bytes/Sources/Bytes/BytesReader.swift read(byteCount:) comment; AGENTS.md Lessons "A count check is one unsigned compare" -->

#### LEB128

Most lengths are small, and some are not. A format that gives each of them eight bytes wastes seven nearly every time.
So many formats write an integer in as many bytes as it needs. The usual way is **LEB128** ("little-endian base 128"),
which is in Protocol Buffers, WebAssembly, and, under another name, MQTT: 7 bits of the number in each byte, the least
significant first, and the high bit says whether another byte follows. <!-- src: Bytes/Sources/Bytes/IntegerEncodings.swift LEB128 doc comment -->

Encoding 300 (`0b1_0010_1100`) takes two groups. The low seven bits, `010_1100` (0x2C), go first with the continuation
bit set: `0xAC`. What is left, `0b10` (2), is the last group, high bit clear: `0x02`. So 300 is `AC 02`.

<!-- viz: opt-toolkit-a-leb128 -->
| Value | Seven-bit groups, least significant first | Bytes |
|---|---|---|
| 300 | `010_1100`, `000_0010` | `AC 02` |
| 624485 | `110_0101`, `000_1110`, `010_0110` | `E5 8E 26` |
| 16384 | `000_0000`, `000_0000`, `000_0001` | `80 80 01` |
<!-- /viz -->

<!-- src: arithmetic on the definition; 624485 → E5 8E 26 is the standard example (https://en.wikipedia.org/wiki/LEB128) -->

**Without the API** both directions are short loops, and writing them correctly means remembering the tenth byte of a
64-bit value, which may hold only bit 63:

```swift
func decodeLEB128(_ bytes: [UInt8], at offset: Int, maxByteCount: Int = 10) throws(BytesError) -> (value: UInt64, byteCount: Int) {
    var value: UInt64 = 0
    var index = 0
    while true {
        guard index < maxByteCount else { throw .invalidValue }
        guard offset + index < bytes.count else { throw .insufficientData }
        let byte = bytes[offset + index]
        guard index < 9 || byte <= 1 else { throw .invalidValue }       // the tenth byte holds only bit 63
        value |= UInt64(byte & 0x7F) << UInt64(7 * index)
        index += 1
        if byte & 0x80 == 0 { return (value, index) }
    }
}

func encodeLEB128(_ value: UInt64, into output: inout [UInt8]) {
    var rest = value
    while rest >= 0x80 {
        output.append(UInt8(truncatingIfNeeded: rest) | 0x80)
        rest >>= 7
    }
    output.append(UInt8(rest))
}
```

<!-- src: probe opt-toolkit-a/p3.swift decodeLEB128Plain, encodeLEB128Plain (checked against the API on 2,009 values including 0, 127, 128, 300, 16,383, 16,384, 2^32, and UInt64.max: no mismatch) -->

How often the decoder's loop runs depends on the number. The processor guesses where it ends before it knows (**branch
prediction**), and among many small numbers the occasional longer one is a wrong guess.

LEB128 is one of several such encodings. In QUIC, the transport under HTTP/3, the first two bits say whether an integer
has 1, 2, 4, or 8 bytes. In Bytes an encoding is a value that you pass to a read, like a byte order. So the same calls
read the integer itself, or use it as the length of a section or of text:

```swift
let remaining = try reader.read(.leb128(maxByteCount: 4, requiringMinimal: true))   // MQTT
var frame = try reader.read(sectionPrefixedBy: .quic)                                // an HTTP/3 frame's payload
try writer.write(UInt64(payload.byteCount), as: .quic)
```

`requiringMinimal` rejects a number written in more bytes than it needs, such as `80 00` for 0. WebAssembly allows that,
and MQTT forbids it.

Inside, the short numbers are handled first, since they are nearly all there are. One byte is one comparison. Two bytes
are loaded together, and there is no loop. Only longer ones call a function. If 8 bytes are left, it loads all of them,
finds the first whose high bit is clear, and pushes the groups of 7 bits together in three steps of masks and shifts.

```swift
// LEB128.decode: a positive byte count is success, 0 is "incomplete", -1 is "invalid".
let first = unsafe Load.native(UInt8.self, from: bytes, at: offset)   // unchecked: a guard just checked it
if likely(first < 0x80) { return (UInt64(first), 1) }
if maxByteCount >= 2 && bytes.byteCount &- offset >= 2 {
    let pair = unsafe Load.little(UInt16.self, from: bytes, at: offset)
    if pair < 0x8000 && (!requiringMinimal || pair >= 0x100) {
        return (UInt64(pair & 0x7F) | UInt64(pair &>> 8) &<< 7, 2)
    }
}
return Self._decodeLonger(bytes, at: offset, …)
```

Why does it return −1 and not throw? Encodings are types that conform to a protocol. A call through a protocol is an
indirect one (the address is looked up, then called), unless the compiler knows the type and replaces it by a direct
call, which it can then inline. Swift 6.4 doesn't do that for a requirement that throws, so a `decode` that throws would
be an indirect call for each integer. The caller makes the error from the number.

The writer has to know how many bytes a number needs before it checks for room. That takes no loop:
`(64 - (value | 1).leadingZeroBitCount + 6) / 7`. For 300 there are 55 leading zeros, so `64 − 55 = 9` bits matter, and
`(9 + 6) / 7 = 2` bytes hold them.
<!-- src: Bytes/Sources/Bytes/IntegerEncodings.swift IntegerEncoding, LEB128.decode, _decodeLonger, byteCount(of:), QUICVarint -->

#### Records

A **record** is a group of fields that belong together: a version, a header, an entry. The program has a struct for it,
and wants to read and write that as easily as an integer. Without help, that is a function that reads it and another
that writes it, and nothing ties the two together. A field that is added to one and forgotten in the other is a bug that
the compiler can't see.

Three protocols put both into the type. `BinaryParsable` asks for an `init(parsing:)` and `BinaryWritable` for a
`write(to:)`. `FixedSizeBinary` adds a constant size, so that a record made of such fields is read with one check:

```swift
struct Version: BinaryParsable, BinaryWritable {
    var major: UInt8, minor: UInt8
    init(major: UInt8, minor: UInt8) { (self.major, self.minor) = (major, minor) }
    init<Mode: BytesCursorMode>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
        major = try reader.read(UInt8.self)
        minor = try reader.read(UInt8.self)
    }
    func write<Mode: BytesCursorMode>(to writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
        try writer.write(major); try writer.write(minor)
    }
}
let version = try reader.read(Version.self)
```

<!-- src: Bytes/Sources/Bytes/BinaryRecords.swift BinaryParsable doc comment; Bytes/Sources/Bytes/Bytes.docc/WritingParsers.md "The same format by hand" -->

The two functions still repeat each other. The macro `@BinaryRecord` writes both from the struct's properties ([section
14](#14-macros-bitfields-and-binaryrecord)), and then there is only one list of fields. For the parts of a record that
aren't values there are types as well. `Magic` is a signature, checked on reading. `Padding<4>` is skipped, and written
as zeros. `Reserved<2>` has to be zero. None of them stores anything. <!-- src: Bytes/Sources/Bytes/BinaryRecords.swift readArray(of:count:), struct Magic, Padding, Reserved -->
For a table of records of a fixed size there is `readArray(of:count:)`.

**Formats that come in both byte orders**, such as ELF, use `ByteOrderedParsable` and `ByteOrderedWritable`. There is
still one declaration, compiled once for each order, and reading it with a cursor that has no order doesn't compile. <!-- src: Bytes/Sources/Bytes/BinaryRecords.swift -->

**Some formats choose the width of an integer in the file.** Apple's binary property lists refer to objects by numbers
of as many bytes as the file needs. Those are read with `read(Int64.self, signedByteCount: width)`, which throws for a
width
outside 1 through 8. It is one load of 8 bytes and a shift, in place of a loop over the bytes. <!-- src: Bytes/Sources/Bytes/IntegerFields.swift read(_:byteCount:_:); BinaryParsingComparison/RESULTS.md "What made the difference" (BPList) -->

#### Terminated strings

C stores a string without its length, and puts a zero byte behind it. Many formats took that over. Reading one means
searching for the zero, and then making sure that what is before it is text. The plain way is `firstIndex(of: 0)`, and a
`String` made of the bytes before it:

```swift
func cString(_ bytes: [UInt8], at offset: Int) -> (text: String, next: Int)? {
    guard let end = bytes[offset...].firstIndex(of: 0) else { return nil }
    return (String(decoding: bytes[offset..<end], as: UTF8.self), end + 1)
}
```

<!-- src: probe opt-toolkit-a/p3.swift cString and cStringBytes (same result for "hello\0world\0": "hello", next 6) -->
This has two problems. `firstIndex(of:)` looks at one byte after the other, five instructions for each. And
`String(decoding:as:)` *repairs* what isn't valid UTF-8. For the bytes `68 FF 69 00` it returns an `h`, a replacement
character, and an `i`, so two different names in a file can become the same one in the program. <!-- src: probe opt-toolkit-a/p3.swift (invalid UTF-8 case: plain returns "h\u{FFFD}i", API returns nil) and p4.s lines 398-423 (firstNULPlain: ldrb/cbz/add/cmp/b.ne loop) -->

`read(utf8TerminatedBy: 0)` searches 16 bytes at a time ([section
7](#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon) shows how), returns a view of the text, and
throws when it isn't valid. `read(bytesTerminatedBy: 0)` is the same for bytes that may be anything. Reading the 56
names in an ELF file takes 19 K instructions with it, and 25 K without. Names in fields of a fixed width, padded with
zeros or
spaces, have forms of their own (`read(utf8PaddedTo:padding:)`), and so has UTF-16. <!-- src: Bytes/Sources/Bytes/Sections.swift read(bytesTerminatedBy:); BinaryParsingComparison/RESULTS.md 2026-11-18 table (section names 25 K → 19 K, −24%) -->

#### Numbers written as ASCII digits

Numbers in binary formats are often text: sizes in the headers of a tar archive, dates, the length of an HTTP message.
Everybody has written the loop that reads them, `value = value * 10 + digit`. In full, with the checks that a parser
needs:

```swift
func digits(_ bytes: [UInt8], at offset: Int, count: Int) -> Int? {
    guard offset >= 0, count >= 1, bytes.count - offset >= count else { return nil }
    var value = 0
    for byte in bytes[offset..<offset + count] {
        let digit = byte &- 0x30
        guard digit < 10 else { return nil }          // not '0'...'9'
        value = value * 10 + Int(digit)               // a multiply-add per byte, in a dependency chain
    }
    return value
}
```

<!-- src: probe opt-toolkit-a/p3.swift digitsPlain (reads the first four digits, same as read(Int.self, asciiDigits: 4)) -->
Each round needs the result of the one before, so the rounds can't overlap, however many units the processor has.

An ordinary 64-bit register can hold eight digits, and arithmetic on it treats all of them at once as long as no byte
spills over into the next. That is called **SWAR**, "SIMD within a register". `read(Int.self, asciiDigits: 4)` works
like that. For up to 8 digits it is one load, a check, and three multiplications. Take the text `2026`:

1. Load 8 bytes. Little-endian, byte 0 is the first character: `32 30 32 36 …` (the ASCII codes of `2`, `0`, `2`, `6`).
2. XOR with `0x3030_3030_3030_3030`: each byte is now its digit's value, `02 00 02 06 …`.
3. Shift left by `64 − 8 × 4` bits. The four digits move to the top four bytes, and the bytes shifted in are zeros,
   which are *leading zeros*: the word is the 8-digit number `00002026`, most significant digit in the lowest byte.
4. **Validate** all eight bytes at once: `((v &+ 0x7676…) | v) & 0x8080… == 0`. Adding `0x76` keeps 0–9 below `0x80` and
   pushes 10 and up to or past it; ORing the original catches bytes already at `0x80` or above.
5. **Combine** in three steps, each one multiply. Multiply by `10 << 8 + 1`, shift right 8, and mask: each even byte
   becomes `10·b₀ + b₁` (pairs). Multiply by `100 << 16 + 1`: 16-bit lanes of `100·pair₀ + pair₁` (fours). Multiply by
   `10000 << 32 + 1`: the result, `2026`.

<!-- src: Bytes/Sources/Bytes/ASCII.swift _readASCIIDigits, _areASCIIDigitValues, _combineASCIIDigits -->

<!-- viz: opt-toolkit-a-digits -->
| Step | The 8 bytes, byte 0 first (hex) |
|---|---|
| load | `32 30 32 36 3A 34 34 33` (`2026:443`) |
| `^ 0x30` per byte | `02 00 02 06 0A 04 04 03` |
| `<< 32` (4 digits) | `00 00 00 00 02 00 02 06` |
| validate | every byte below 10: passes |
| pairs: `(v * 0x0A01) >> 8 & 0x00FF00FF…` | `00 00 00 00 14 00 1A 00` (0, 0, 20, 26 in the even bytes) |
| fours: `(p * 0x640001) >> 16 & 0x0000FFFF0000FFFF` | 16-bit lanes `0000 0000 07EA 0000`, that is 0 and 2026 |
| eights: `(f * 0x2710_0000_0001) >> 32` | `2026` |
<!-- /viz -->

<!-- src: arithmetic on the constants in Bytes/Sources/Bytes/ASCII.swift (_combineASCIIDigits: `10 &<< 8 &+ 1`, `100 &<< 16 &+ 1`, `10_000 &<< 32 &+ 1`); the figure computes each stage from the input bytes -->

We measured it on 20,000 lines of a log, each with 8 numbers of a fixed width: 4,702 K instructions against 5,722 K for
a digit at a time, 18% fewer. <!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): BytesBenchmarks row ", a digit at a time" 5,722,111; "From the swift-binary-parsing comparison": read(_:asciiDigits:) 4,702,000 -->

There are relatives for other cases. `read(_:asciiDigitsUpTo:)` stops before the first byte that isn't a digit, for
numbers whose length isn't known, as in HTTP's `Content-Length: 1024`. `read(_:asciiOctalDigits:)` is for old Unix
formats such as tar and cpio, which write sizes in base 8. That is easier than base 10: a digit is 3 bits, so the digits
are pushed together with shifts, and nothing is multiplied. The header of a cpio archive is read in 266 instructions
that
way, and in 625 with a branch for each digit. <!-- src: Bytes/Benchmarks/RESULTS.md "Cleanup and improvements (2026-11-19)" "Adopted in consumers"; Bytes/Sources/Bytes/ASCII.swift combineOctal and the octal read --> `write(_:asciiDigits:)` is the other direction.

Sometimes the question is only *where* the digits are. That is a search, and searches are [section
7](#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon)'s subject: counting the digits in 620 KB of
text
takes 31 µs with its `ByteLanes`, and 80 µs with a loop over bytes that the compiler vectorized. <!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): BytesBenchmarks rows "ASCII: digits in 620 KB, ByteLanes.asciiDigits" 30,639 ns and ", isASCIIDigit per byte" 80,255 ns -->

#### Hexadecimal and dates

A checksum is shown to people as hexadecimal digits, two for each byte. The plain Swift for it is a table of the 16
digits and two appends per byte:

```swift
func hex(_ bytes: [UInt8]) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var output: [UInt8] = []
    output.reserveCapacity(bytes.count * 2)
    for byte in bytes {
        output.append(digits[Int(byte >> 4)])           // a table load and an append, twice a byte
        output.append(digits[Int(byte & 15)])
    }
    return String(decoding: output, as: UTF8.self)
}
```

<!-- src: probe opt-toolkit-a/p3.swift hexPlain and unhexPlain (same text and bytes as String(hexadecimal:) and [UInt8](hexadecimal:) for 000fa5ff7e8001deadbeef) -->
It allocates an array for the table, another for the output, and then the string, and it loads from the table twice for
each byte. The same trick as for decimal digits does without the table: `String(hexadecimal:uppercase:)` and
`write(hexadecimal:)` turn four bytes into eight digits with arithmetic on one 64-bit word. <!-- src: Bytes/Sources/Bytes/Hexadecimal.swift header comment; Bytes/Benchmarks/RESULTS.md "Cleanup and improvements" ("eight digits a word, no table") -->
In the steps, a **nibble** is half a byte, and so one digit:

1. Put each of the four bytes in its own 16-bit lane: `lanes = (lanes | lanes << 16) & 0x0000_FFFF_0000_FFFF`, then
   `lanes = (lanes | lanes << 8) & 0x00FF_00FF_00FF_00FF`.
2. In each lane make the high nibble the low byte and the low nibble the high byte: `(lanes >> 4) & 0x000F… | (lanes &
   0x000F…) << 8`. The eight bytes are now the eight nibbles in digit order.
3. Find the nibbles that are 10 or more: add `0x76` to every byte (nibbles of 10 and up carry into bit 7), and shift
   that bit down to bit 0.
4. Add `0x30` to every byte, plus `0x27` (lowercase) or `0x07` (uppercase) to the ones that were 10 or more, so `10`
   becomes `0x30 + 10 + 0x27 = 0x61`, `a`.

<!-- src: Bytes/Sources/Bytes/Hexadecimal.swift _Hexadecimal.digits (the constants and the three steps) -->
The decoder, `[UInt8](hexadecimal:)`, goes the other way, eight digits at a time. It also has to check them, and does so
by addition, as above: a number is added to every byte that makes bit 7 appear in exactly those that are large enough. <!-- src: Bytes/Sources/Bytes/Hexadecimal.swift _Hexadecimal.value(_:) -->

**Dates** look harmless, and the obvious way to turn one into seconds since 1970 is Foundation's calendar:

```swift
import Foundation

func seconds(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Int64? {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    guard let date = calendar.date(from: components) else { return nil }
    return Int64(date.timeIntervalSince1970)
}
```

<!-- src: probe opt-toolkit-a/p3.swift secondsPlain (agrees with UTCDateTime.secondsSince1970 on 2,000 random dates from 1900 to 9999) -->
For a valid date that is correct, at the price of a calendar object and of linking Foundation. An invalid one doesn't
fail. Month 13 is the January after, and the 30th of February is a day in March. In a calendar app that is a feature. In
a certificate's expiry date, it hides that the certificate is damaged or forged.

`UTCDateTime` is a date and time in UTC that throws for both, and needs no Foundation. <!-- src: Bytes/Sources/Bytes/UTCDateTime.swift header comment and init; probe opt-toolkit-a/p3.swift (month 13 → 1798761600; Feb 30 2026 → 1772409600, both from Calendar; UTCDateTime throws for both) -->
Counting the days since 1970 is the interesting part, since months differ in length and February differs by year. Howard
Hinnant's algorithm for it has no table and no special case. Its trick is to start the year in March. The leap day is
then the last day of the year, where it shifts nothing:

1. Shift the year: for January and February use `year − 1`. Split it into 400-year **eras** (`era = y / 400`) and the
   year within the era (`yoe = y − era × 400`).
2. Day of the (March-based) year from the month: `(153 × (month > 2 ? month − 3 : month + 9) + 2) / 5 + day − 1`. The
   153 and the division by 5 reproduce the 31, 30, 31, 30, 31 … month lengths from March on.
3. Day of the era: `yoe × 365 + yoe / 4 − yoe / 100 + dayOfYear`, which counts the leap days.
4. Days since 1970: `era × 146_097 + dayOfEra − 719_468` (146,097 is the days in 400 Gregorian years; 719,468 is the
   days from 0000-03-01 to 1970-01-01).
5. Seconds: `days × 86_400 + hour × 3_600 + minute × 60 + second`.

<!-- src: Bytes/Sources/Bytes/UTCDateTime.swift secondsSince1970(year:month:day:hour:minute:second:) (steps 1-5 are its lines) -->
`init(secondsSince1970:)` runs the same steps backward. <!-- src: Bytes/Sources/Bytes/UTCDateTime.swift init(secondsSince1970:) (`civil_from_days`) -->

#### Instants and time zones

Files carry times, and formats disagree on what a time is. Foundation's `Date` is a floating-point number of seconds,
which can't hold the nanoseconds that a file system stores. `Timestamp` can: it is whole seconds since 1970, and
nanoseconds. It also converts Windows' count of 100-nanosecond steps, which RAR and 7z record
(`init(windowsFileTime:)`).

Other formats, ZIP among them, store what a clock on the wall showed, without saying where. To make an instant of that
you need a time zone and its history. `TimeZoneRules` reads the system's files with those rules, says how far a zone was
from UTC at any instant, and goes back from wall time to an instant. In the night when clocks change, one hour exists
twice or not at all; it resolves those as Foundation's `Calendar` does.
<!-- src: Bytes/Sources/Bytes/Timestamp.swift, TimeZoneRules.swift doc comments -->

#### Text in older code pages

Before Unicode, each region had its own meaning for the bytes from 128 up, a **code page**. Older archives store names
in one, and don't say in which. `CodePage437` (MS-DOS), `CodePage1252` (Western Windows), and `CodePage932` (Japanese)
turn such names into UTF-8, with `appendUTF8(of:to:)`. Which one is right has to be guessed, and one name isn't enough
for that: the French `référence` in page 437 is valid Japanese in page 932. So `CodePage932.Evidence` looks at all names
of an archive that aren't UTF-8, and answers once for all of them (`isLikely`).
<!-- src: Bytes/Sources/Bytes/CodePage437.swift, CodePage1252.swift, CodePage932.swift (Evidence doc comment) -->

#### Mapping errors

A parser for a format usually has errors of its own, which say more than "a value was invalid". The cursor throws
`BytesError`. Translating one into the other at every read would hide the parsing. `rethrowing(as:_:)` does it once
around a whole stretch, and both types of error stay known to the compiler: `try rethrowing(as: { ZipError.malformed($0)
}) { () throws(BytesError) in … }`. Write the translation as a closure, as here. If you name a method instead, it works
on a copy of `self` from before the body ran.
<!-- src: Bytes/Sources/Bytes/ErrorMapping.swift rethrowing(as:_:) and doc comment -->

### 6. Entropy coding building blocks: `BitBuffer`, `BitWriter`, `HuffmanTable`

Compressed data has no fields and no byte boundaries. In English text, `e` is common and `q` is rare, so an **entropy
code** may write `e` in 3 bits and `q` in 11, one after the other without gaps. (**Huffman codes** are the best known;
arithmetic coding and asymmetric numeral systems, ANS, are others.) Where a symbol ends is known only once it is
decoded. A cursor's bit field, with its bounds check and position update, is right for headers and far too slow for
codes read by the million. So a decoder works differently. It looks at the next few bits without consuming them, finds
in a table which symbol they begin with and how long its code is, and consumes that many. This section is about the
three pieces of that loop: a buffer for bits, its counterpart for writing, and the table.

```mermaid
flowchart LR
    R["refill: at least 56 bits"] --> P["peek the next bits"]
    P --> L["look up the entry"]
    L --> C["consume the code's length"]
    C --> S["symbol out"]
    S --> R
```

#### `BitBuffer`: 64 bits in a register

**Without it,** a bit reader is a position in bits and a loop. The plain Swift for "read `n` bits, least significant
first" is:

```swift
struct PlainBitReader {
    let bytes: [UInt8]
    var position = 0                                         // in bits
    mutating func read(_ count: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<count {
            let bit = position < bytes.count * 8 ? UInt32(bytes[position >> 3] >> UInt8(position & 7) & 1) : 0
            value |= bit << UInt32(index)
            position += 1
        }
        return value
    }
}
```

<!-- src: probe opt-toolkit-a/p3.swift PlainBitReader (agrees with BitBuffer.read(bitCount:) on a 6-value stream of 3, 9, 5, 20, 1, and 31 bits) -->
It is correct. And for *every bit* it loads, shifts, masks, checks a bound, and updates the position, in a loop that
runs as often as the code is long. Since codes differ in length, the processor keeps guessing wrong where the loop ends.

A register holds 64 bits, which is several codes. `BitBuffer` keeps the next bits of the input in one integer, fills it
up 8 bytes at a time, and then reads a code with one mask:

```swift
var buffer = BitBuffer(reader)                   // takes over the cursor's position
while decoding {
    buffer.refill()                              // at least 56 bits buffered
    let entry = table[Int(buffer.bits & 0x7FF)]  // an 11-bit lookup
    buffer.consume(bitCount: entry.codeLength)
    …
}
reader = try buffer.finish()                     // throws if it read past the end
```

<!-- src: Bytes/Sources/Bytes/BitBuffer.swift doc comment -->

The refill is the clever part. How many whole bytes fit depends on how many bits are left, so the obvious refill is a
loop, or a branch that is hard to guess. This one has neither, as long as 8 bytes of input remain:

```swift
_bits |= UInt64(littleEndian: raw) &<< shift      // raw: the next 8 bytes; shift: bits already held
_nextByte &+= (63 &- _count) &>> 3                // advance by the whole bytes that fit
_count |= 56                                      // now 56–63 valid bits
```

<!-- src: Bytes/Sources/Bytes/BitBuffer.swift refill() -->

Suppose 5 bits are left. The next 8 bytes are loaded and shifted left by 5, so that 59 of their bits land above those 5.
Only whole bytes are *counted*: `(63 − 5) >> 3` is 7 bytes, and 5 + 56 bits make 61. The top 3 bits already hold the
start of an eighth byte. That does no harm: the next refill loads the same byte again and ORs the same bits into the
same places, which changes nothing.

With 13 bits left, 6 bytes fit, and the count is 61 again. That is why the last line can be an OR. The count after a
refill is always 56 plus what was left over from whole bytes, `56 + count % 8`, and `56` is `0b111000`: ORing it sets
the
upper three bits of the count and keeps the lower three. <!-- src: Bytes/Sources/Bytes/BitBuffer.swift `_count` doc comment ("Bits beyond them may hold the next bytes' bits, which the next refill ORs in again at the same positions") -->

<!-- viz: opt-toolkit-a-bitbuffer -->
With `_count == 5` and the next 8 bytes `A5 3C F0 0F 81 7E C3 5A`, a refill ORs the load, shifted left by 5, above the 5
bits held. Bits 0 to 60 are valid afterwards (`_count` is 61); bits 61 to 63 are the low 3 bits of the eighth byte, not
yet accounted for. `_nextByte` advances by 7.
<!-- /viz -->

This is what the compiler makes of it. Compiled on its own, as here, the function finds the buffer's fields in memory.
In a decoder's loop they are in registers, and the loads and stores of `[x0, …]` disappear. Look for what isn't there: a
loop, or a branch other than the one for the last bytes of the input.

```asm
    ; x0 = address of the BitBuffer struct, whose fields are read at fixed offsets: [x0] span base pointer,
    ; [x0, #8] span.byteCount, [x0, #16] bitOrder, [x0, #24] _nextByte, [x0, #32] _bits, [x0, #40] _count.
    ; `[x0, #40]` means "the memory at x0 + 40"; `ldr` reads it, `str` writes it.
    ; A `wN` register is the low half of `xN`.
    ldr   x1, [x0, #40]       ; x1 = _count, the number of valid bits held
    ldr   x4, [x0, #8]        ; x4 = span.byteCount
    ldr   x2, [x0, #24]       ; x2 = _nextByte
    sub   x8, x4, x2          ; x8 = bytes left = byteCount - _nextByte
    cmp   x8, #8              ; compare bytes left with 8; sets the flags b.lt reads
    b.lt  slow                ; fewer than 8 bytes left (signed <): jump to label slow, the out-of-line _refillSlowly
    ldr   x8, [x0]            ; x8 = span base address
    ldr   x8, [x8, x2]        ; x8 = the 8 bytes at base + _nextByte: one unaligned load, unchecked
    ldrb  w9, [x0, #16]       ; w9 = bitOrder (one byte, zero-extended)
    rev   x10, x8             ; x10 = x8 with its 8 bytes reversed: the most-significant-first form ...
    lsr   x10, x10, x1        ; ... shifted right by the bits already held
    lsl   x8, x8, x1          ; x8 = the least-significant-first form: shifted left by the bits held
    cmp   w9, #0              ; is bitOrder the first case (most-significant-first)?
    csel  x8, x10, x8, eq     ; x8 = (equal ? x10 : x8): the order picks one (a constant once inlined)
    ldr   x9, [x0, #32]       ; x9 = _bits
    orr   x8, x9, x8          ; OR the new bits in above the held ones
    mov   w9, #63             ; w9 = 63
    sub   x9, x9, x1          ; x9 = 63 - _count
    add   x9, x2, x9, asr #3  ; x9 = _nextByte + ((63 - _count) >> 3): `asr #3` shifts that operand first
    stp   x9, x8, [x0, #24]   ; store two registers at once: _nextByte at +24, the new _bits at +32
    orr   x8, x1, #0x38       ; x8 = _count | 56 (0x38 is 56)
    str   x8, [x0, #40]       ; store the new _count
    ret                       ; return to the caller
```

<!-- src: probe opt-toolkit-a/p5.swift refillOnly, listing p5.s lines 9-32 (comments added); Xcode 27.3, Swift 6.4.4 -->

**What happens at the end of the input?** Checking for it at every code would put one more comparison and branch into
the loop that runs most often. So the buffer never throws while decoding. Past the end it supplies zeros, and remembers
that it did. A decoder asks once for each block (`finish()`, or `isOverrun`). That has a trap. Zeros can look like data,
and some data is invalid. Our decoder for DEFLATE once reported "damaged" for a file that had merely not arrived
completely: the zeros had decoded to "repeat the previous length" at a place where there was none. So before a decoder
rejects a value, it asks whether the input had
ended, and then asks for more. <!-- src: Bytes/Sources/Bytes/BitBuffer.swift doc comment; AGENTS.md Lessons "Truncated input looks like data" -->

**Two habits from the cursors** apply here too. The refill loads unchecked behind its own check, since the standard
library's second check took 10% more instructions in DEFLATE. And the slow refill, for the last 8 bytes, is given values
and returns values, so that the fields can stay in registers. <!-- src: Bytes/Sources/Bytes/BitBuffer.swift refill() comments (the checked load; "Values in and out, not inout") -->

#### `BitRegister`: the buffer as a plain value

A `BitBuffer` borrows its input, so it can live only as long as that input is at hand. A large decoder is made of many
functions, is called again for each piece of input, and keeps its state in between. It needs the bits without the
memory. `BitRegister<Order>` is that: the bits, their number, and the position of the next byte to load. The memory is
given to each refill. Formats differ in which end of a byte they start at, and here that is part of the type:
`LeastSignificantFirst` for DEFLATE and Brotli, `MostSignificantFirst` for bzip2 and RAR.

```swift
var bits = BitRegister<MostSignificantFirst>()
while decoding {
    unsafe bits.refill(from: input)                  // 8 readable bytes at input + bits.nextByte
    let entry = table[Int(bits.peek(bitCount: 11))]  // an 11-bit lookup
    bits.consume(bitCount: Int(entry & 31))
    let extra = bits.read(bitCount: Int(entry >> 5 & 31))
}
```

This refill is unchecked, and always loads 8 bytes. So the buffer with the input has to be 8 bytes longer than the
input. `refill(from:byteCount:)` is for memory that isn't.
<!-- src: Bytes/Sources/Bytes/BitRegister.swift doc comments; BytesCompression BZip2Decoder, BrotliStream, RAR5Decoder -->

**Even less work for each code.** A decoder that proves once a round that there is enough input can leave out all
checks. Our decoder for DEFLATE does, with a trick from the C library libdeflate. An entry of its table holds the length
of a code in the lowest 6 bits, and the symbol and other things above them. Consuming the code means subtracting the
length from the count of bits, and you would expect a mask first, to cut out the length. It isn't needed. What is above
the lowest 6 bits can't change the lowest 6 bits of a difference. So the whole entry is subtracted, the upper bits of
the count become garbage, and nobody reads them:

```swift
// The DEFLATE fast loop's own buffer: refill and consume, unchecked.
let word = unsafe input.unsafeLoadUnaligned(fromUncheckedByteOffset: next, as: UInt64.self)
buffer |= UInt64(littleEndian: word) &<< UInt64(truncatingIfNeeded: left)
next &+= 7 &- ((left &>> 3) & 7)
left |= 56
// …
buffer &>>= UInt64(entry.raw)          // shift by the entry's low 6 bits
left &-= Int(entry.raw)                // subtract the whole entry; only the low 6 bits of `left` are read back
```
<!-- src: Bytes/Sources/BytesCompression/DeflateDecoder.swift `FastBits.refill` and `FastBits.consume` (doc comment: "`left`'s low 6 bits count the valid bits in `buffer`, and its higher bits are garbage, because consuming an entry subtracts the whole raw entry rather than masking its count first") -->

**Streams that are read backward.** Zstandard, and Apple's LZFSE, use an entropy code whose encoder produces the symbols
in reverse. So the decoder starts at the last byte and goes toward the first, taking bits from the top of a 64-bit word.
One line in it shows a trap of shifts:

```swift
// The next `count` bits (0 through 56) of `container`, whose top `consumed` bits are used.
let value = ((container &<< UInt64(truncatingIfNeeded: consumed)) &>> 1) &>> UInt64(truncatingIfNeeded: 63 &- count)
consumed &+= count
```

To bring the top `count` bits down, you would shift right by `64 − count`. A field may have 0 bits, and then that is a
shift by 64. The processor looks only at the lowest 6 bits of a shift's amount, so it shifts by 0 and returns
everything. (Swift's `>>` would check for that, and `&>>` is the one that doesn't.) Shifting by 1 first, and then by `63
− count`, gives 0 for a field of 0 bits without a branch.
<!-- src: Bytes/Sources/BytesCompression/ZstdEntropy.swift `BackwardBits.read` and doc comment ("0 reads nothing and gives 0: the value is shifted right by 1, then by `63 − count`, so no shift is by 64"); Bytes/Sources/BytesCompression/LZFSEDecoder.swift line 449 (the LZFSE caller) -->

#### `BitWriter`: the encoder's counterpart

An encoder has the opposite task: put codes of 3, 9, or 5 bits one behind the other. The plain bit writer collects bits
in a byte and appends it when it's full:

```swift
struct PlainBitWriter {
    var bytes: [UInt8] = []
    var current: UInt8 = 0
    var used = 0
    mutating func add(_ value: UInt64, bitCount: Int) {
        for index in 0..<bitCount {                                   // a bit at a time
            current |= UInt8(truncatingIfNeeded: value >> UInt64(index) & 1) << UInt8(used)
            used += 1
            if used == 8 { bytes.append(current); current = 0; used = 0 }   // a branch every 8 bits, and an append
        }
    }
    mutating func finish() -> [UInt8] {
        if used > 0 { bytes.append(current) }
        return bytes
    }
}
```

<!-- src: probe opt-toolkit-a/p3.swift PlainBitWriter (its output equals BitWriter's for six (value, bitCount) pairs of 3, 9, 5, 20, 1, and 31 bits: fd 0f bc 79 f5 ff ff ff 1f) -->
It is correct, and again does everything once for each bit. The library's writer collects whole codes in a 64-bit
register:

```swift
var bits = BitWriter(output)                       // a MutableRawSpan with 8 bytes of slack
for symbol in symbols {
    bits.add(UInt64(code[symbol]), bitCount: length[symbol])   // OR and shift
    bits.flush()                                   // up to 56 bits between flushes
}
bits.alignToByte()
let written = bits.byteOffset
```

<!-- src: Bytes/Sources/Bytes/BitWriter.swift doc comment -->

`add` is a shift and an OR. `flush` has the refill's problem in reverse: how many whole bytes are ready differs each
time. And it has the same solution. It always stores all 8 bytes of the register, and moves on by as many as were whole:

```swift
unsafe _span.storeBytes(of: _bits.littleEndian, toUncheckedByteOffset: _byteOffset, as: UInt64.self)
let whole = _count &>> 3
_byteOffset &+= whole
_bits &>>= UInt64(truncatingIfNeeded: whole &<< 3)
_count &= 7
```

<!-- src: Bytes/Sources/Bytes/BitWriter.swift unsafeFlush() -->

Suppose 21 bits are waiting. Two whole bytes are ready, so the position moves by 2, the register is shifted right by 16,
and 5 bits remain. All 8 bytes were stored, though, and the last 6 of them are provisional: the 5 bits, then zeros. The
next flush writes over them. That is why a flush needs 8 bytes of room behind the last whole byte (`BitWriter.slack`).
In a loop, where the fields are in registers, all this is one store and four arithmetic instructions. <!-- src: Bytes/Sources/Bytes/BitWriter.swift doc comment ("needs slack bytes of room"), unsafeFlush; probe opt-toolkit-a/p5.swift flushOnly, listing p5.s lines 221-233 -->

`flush()` checks for that room every time. An encoder usually knows how large a block can get in the worst case, and can
check once, before it writes the block. For those there is `unsafeFlush()`. Leaving the check out saved 0.2–1.7% of the
instructions in our encoders for DEFLATE and Brotli, the most at the fastest levels, which flush after every few codes. <!-- src: Bytes/Sources/Bytes/BitWriter.swift unsafeFlush() doc comment; Bytes/Benchmarks/RESULTS.md "2026-11-16, matching, bit writing, and searching in core" (BitWriter.flush()'s capacity check costs 0.2–1.7%) --> That is how
the library treats such cases in general: the checked form is the default, and a loop that proves its bounds can ask for
the other.

For a few bits in a header, none of this is needed. The cursor's own `write(_:bitCount:)` checks and merges at every
call, and works at any position. <!-- src: Bytes/Sources/Bytes/BitWriter.swift doc comment -->

#### `HuffmanTable`: one lookup per code

With the bits at hand, the decoder has to find out which symbol they begin with. No code in a Huffman code is the
beginning of another, so there is exactly one answer, and the question is how fast one gets to it.

The idea is to prepare all answers. Take the next 10 bits, whatever they are, as the index into a table of 1,024
entries. If a code has 3 bits, every index that begins with those 3 bits holds the same entry: the symbol, and the
number 3. Decoding is then one load. Codes longer than 10 bits are rare, since length goes with rarity. Their entries
point to a
second, small table, which is indexed by the bits that follow. `HuffmanTable` is such a table. <!-- src: Bytes/Sources/Bytes/HuffmanTable.swift doc comment and `entries` layout comment (root bits: 10 by default, or the longest code if shorter; entry: length in bits 0–4, kind in 5–6, symbol or offset in 8–31) -->

It is built from nothing but the *length* of each symbol's code. That is all a compressed file contains, because both
sides agree on how to assign the codes once the lengths are known (a **canonical** Huffman code):

```swift
var table = HuffmanTable(symbolCount: 19, maximumCodeLength: 7)
try table.build(codeLengths: lengths.span, bitOrder: .leastSignificantFirst)
buffer.refill()                              // at least `maximumCodeLength` bits
let symbol = try table.decode(&buffer)       // one lookup (two for a long code), then consume
```

<!-- src: Bytes/Sources/Bytes/HuffmanTable.swift doc comment -->

**The plain decoder is a tree,** as in the textbook. First the codes are assigned. Count how many there are of each
length. The first code of a length is `(previous first + previous count) << 1`, and the symbols with that length get
consecutive codes in order. Then the decoder walks a binary tree, one bit of the stream per step:

```swift
struct TreeNode { var children: (Int, Int) = (-1, -1); var symbol = -1 }

func canonicalCodes(lengths: [UInt8]) -> [(code: UInt32, length: Int)] {
    var count = [Int](repeating: 0, count: 16)
    for length in lengths where length > 0 { count[Int(length)] += 1 }
    var next = [UInt32](repeating: 0, count: 17)
    var code: UInt32 = 0
    for length in 1...15 {
        code = (code + UInt32(count[length - 1])) << 1
        next[length] = code                                  // the first code of this length
    }
    return lengths.map { length in
        guard length > 0 else { return (0, 0) }
        defer { next[Int(length)] += 1 }
        return (next[Int(length)], Int(length))              // codes of a length are consecutive, in symbol order
    }
}

func decodeByTree(_ nodes: [TreeNode], _ reader: inout PlainBitReader) -> Int {
    var node = 0
    while nodes[node].symbol < 0 {
        node = reader.read(1) == 0 ? nodes[node].children.0 : nodes[node].children.1   // one bit, one dependent load
    }
    return nodes[node].symbol
}
```

<!-- src: probe opt-toolkit-a/p3.swift canonicalCodes, buildTree, decodeByTree (for lengths [2, 1, 3, 3] the codes are 10, 0, 110, 111, and tree and table decode "B A C D B A A D" identically); the assignment is RFC 1951 section 3.2.2 (https://www.rfc-editor.org/rfc/rfc1951#section-3.2.2) -->
(The listing omits `buildTree`, which inserts each code into the nodes.) It is correct. A code of 9 bits is nine loads,
and each has to wait for the one before, which says where to look next. And at each step the processor guesses whether
the code ends there.

**The table, by example.** Four symbols A, B, C, and D have codes of 2, 1, 3, and 3 bits. By the rule above, the codes
are `A = 10`, `B = 0`, `C = 110`, `D = 111`. DEFLATE puts the first bit of the stream in the lowest bit of a byte. So
the first bit is the lowest bit of the index, and you read an index from its low end: 6 is `110`, which starts with a
`0`, and is a B.

<!-- viz: opt-toolkit-a-huffman -->
| Index (3 bits, first stream bit lowest) | Stream bits in order | Entry |
|---|---|---|
| 0, 2, 4, 6 | `0 …` | B, length 1 |
| 1, 5 | `1 0 …` | A, length 2 |
| 3 | `1 1 0` | C, length 3 |
| 7 | `1 1 1` | D, length 3 |
<!-- /viz -->

**Building it fast.** A file brings new codes for every block, so the table is built again and again, in the same
memory. Filling in each symbol at all its places would jump back and forth. There is a better order, which libdeflate
uses too: by length, short codes first, with a table that starts small and doubles. In the example B, with 1 bit, goes
to entry 0. For length 2 the table doubles: entry 2 becomes a copy of entry 0, and A goes to entry 1. For length 3 it
doubles again, entries 4 to 7 copy entries 0 to 3, and C and D go to entries 3 and 7. The result is `[B, A, B, C, B, A,
B, D]`, and
most of it was written by copying. <!-- src: Bytes/Sources/Bytes/HuffmanTable.swift build doc comment, _buildReversed (the doubling and `next(after:length:)`) and its doc comment ("codes bit-reversed, so a code's root entries are every 2^length-th"); the table traced by hand and confirmed by decoding all eight 3-bit patterns in probe opt-toolkit-a/p6.swift -->

**Decoding** is then a mask, a load of a 32-bit entry, a test of whether it is a symbol or points to the second table,
and
two shifts: one drops the code's bits from the buffer, the other takes the symbol out of the entry. <!-- src: probe opt-toolkit-a/p5.swift decodeOne, listing p5.s lines 55-180 (the symbol path is lines 156-167) -->

An entry has room for more than a symbol. In DEFLATE, a code can stand for the length of a back-reference, and a few
more bits follow that have to be added to it. A decoder can give `build` a function of its own for making entries. Ours
puts the base length and the number of those extra bits into the entry, and the one load brings everything that the next
step
needs. <!-- src: Bytes/Sources/Bytes/HuffmanTable.swift doc comment ("pack more into each entry"); Bytes/Sources/BytesCompression/Deflate.swift HuffmanEntry doc comment -->

**When the lengths don't make a proper code.** In a damaged file, or one made by a careless program, they may assign too
many codes, or leave some bits without a symbol. DEFLATE forbids nearly all of that. The reference tools for RAR and
bzip2 accept it, and decode something. To extract what they extract, `HuffmanTable.CanonicalCode` makes the same
choices.
<!-- src: Bytes/Sources/Bytes/HuffmanCanonical.swift CanonicalCode -->

### 7. Scanning and shuffles: `ByteLanes`, `ByteMatches`, `GroupShuffle`, `CBytesNEON`

Much of parsing is searching. Where is the zero that ends this string? Is there a forbidden byte in it? Where does the
signature start? The plain answer is a loop that looks at one byte after another and stops when it finds something.

Processors have had something better for decades: **vector registers**, which hold 16 bytes, and instructions that do
the same thing to all 16 (**SIMD**, "single instruction, multiple data"; each byte's place is a **lane**). Often the
compiler uses them by itself. For a search it can't. To look at 16 bytes at once, a loop has to read bytes that the
original, which stops early, might never have read, and LLVM doesn't take it upon itself to decide that this is fine. So
we write those loops with vectors. <!-- src: Bytes/Benchmarks/RESULTS.md "Assembly findings" ("the scalar early-exit loop doesn't vectorize (LLVM doesn't vectorize loops with data-dependent exits here)") -->

#### `ByteLanes` and `ByteMatches`

In MQTT, a topic that somebody subscribes to may contain the wildcards `+` and `#`, and a topic that somebody publishes
to may not. `ByteLanes` is 16 bytes of text that are tested together, and `matching(_:)` compares all of them with one
byte. The result is a `ByteMatches`, which says for each lane whether it matched:

```swift
let hasWildcard = topic.containsByte { $0.matching(UInt8(ascii: "+")) | $0.matching(UInt8(ascii: "#")) }
```

<!-- src: Bytes/Sources/Bytes/ByteScan.swift ByteLanes doc comment -->

**Without it** the same question is a loop with an early exit:

```swift
func containsWildcard(_ bytes: [UInt8]) -> Bool {
    for byte in bytes where byte == UInt8(ascii: "+") || byte == UInt8(ascii: "#") { return true }
    return false
}
```

<!-- src: probe opt-toolkit-a/p4.swift containsWildcardPlain (agrees with containsByte on 720 random inputs of 0 to 1,000 bytes) -->
It is correct, and LLVM does what it can. `+` is `0x2B` and `#` is `0x23`, which differ in one bit, so it sets that bit
and compares once. But the loop stays one over single bytes, with six instructions for each:

```asm
; containsWildcardPlain, the loop (arm64, -O): one byte per iteration.
; x9 = address of the next byte to test, x8 = bytes left. `loop:` and `found` are labels (names for addresses).
; `[x9], #1` is post-increment: use the address in x9, then add 1 to x9. `w10` is the low half of `x10`.
loop:
    ldrb  w10, [x9], #1          ; load the byte at x9 into w10 (zero-extended), then x9 += 1
    orr   w10, w10, #0x8         ; set bit 3: '#' (0x23) and '+' (0x2B) differ only there, so both become 0x2B
    cmp   w10, #43               ; compare with 43 ('+'); sets the flags b.eq reads
    b.eq  found                  ; equal: a wildcard, jump to the exit (the data-dependent branch)
    subs  x8, x8, #1             ; bytes left -= 1; the `s` means it also sets the flags (zero when it reaches 0)
    b.ne  loop                   ; not zero (flags from subs): go around again
```

<!-- src: probe opt-toolkit-a/p4.swift containsWildcardPlain, listing p4.s lines 241-264; Xcode 27.3, Swift 6.4.4 -->

Swift has vector types of its own, and you could write `vector .== byte`. In Swift 6.4 that is a trap. Comparing two
vectors is one instruction (`cmeq`), but comparing a vector with a single number compiles to one lane after the other.
(Development versions of Swift 6.5 have fixed it.) So `ByteLanes` first copies the byte into all lanes of a second
vector, a **splat**, and compares the two:

```swift
func matching(_ byte: UInt8) -> ByteMatches {
    ByteMatches(vector .== SIMD16(repeating: byte))        // one cmeq against the splat; the lanes are all ones or all zeros
}
```

<!-- src: Bytes/Sources/Bytes/ByteScan.swift matching(_:); AGENTS.md Lessons "SIMD16<UInt8> on 6.4: comparisons of two vectors are one instruction, but the overloads taking a scalar compile lane by lane"; Bytes/Benchmarks/RESULTS.md "2026-11-25: Block loads, `cmeq` matching, exact-match search, typed chunks" ("`ByteLanes.matching(_:)` was SWAR, three dependent instructions") -->

That is two instructions for 16 bytes: the splat and the comparison. Here, too, LLVM merges the tests for `+` and `#`
into
one comparison. <!-- src: probe opt-toolkit-a/p4.swift matchingByte, listing p4.s lines 37-45; Bytes/Benchmarks/RESULTS.md "2026-11-25" (the merge); LESSONS.md "Comparing with a splat is one `cmeq`" -->

A range of bytes needs only one comparison as well. `matching(in: 0x30...0x39)` finds digits by subtracting `0x30` from
every lane. Digits become 0 to 9. Larger bytes stay above 9, and smaller ones wrap around to large numbers, so "at most
9" is the whole test. <!-- src: Bytes/Sources/Bytes/ASCII.swift matching(in:) comment; AGENTS.md Lessons "pointwiseMin/pointwiseMax on SIMD16<UInt8> are calls"; probe opt-toolkit-a/p4.swift matchingDigits, listing p4.s lines 46-56 -->

**From lanes to a position.** A comparison leaves `0xFF` in the lanes that match, and `0x00` in the others. What a
parser wants is a number: the first match is at byte 6. There are three questions it can ask, and each costs a little
more than the one before:

- `any`: is there a match at all? The two halves of the register are ORed.
- `firstIndex`: which lane is the first?
- `bitmask`: which lanes match, as an integer with one bit for each?

Arm's vector instructions have none that turns 16 lanes into 16 bits, as Intel's have. The way around it is pretty, and
worth reading as assembly. It takes 4 bits for each lane, not one. Sixteen lanes of 4 bits are 64 bits, which fit into
an ordinary register:

```asm
; The getter's input arrives in v0, the 16 byte lanes of the ByteMatches. A suffix such as `.16b` says how an
; instruction splits a vector register: `.16b` is sixteen byte lanes, `.8b` the low eight.
; `d0` is the low 64 bits of v0.
nibbleMask:
    cmlt.16b  v0, v0, #0              ; per lane: all ones if the lane's high bit is set (signed < 0), else 0.
                                      ; This spreads the match bit through the whole lane.
    shrn.8b   v0, v0, #4              ; view as 8 16-bit lanes; shift each right 4, keep the low byte: 16 lanes
                                      ; become 8 bytes, 4 bits per original lane (lane i in bits 4i..4i+3)
    fmov      x8, d0                  ; move those 64 bits from the vector register to general register x8
    and       x0, x8, #0x8888888888888888   ; keep only bit 3 of each nibble: lane i's match is at bit 4i+3
    ret                               ; return the mask in x0
```

<!-- src: disassembly of ByteMatches.nibbleMask.getter in Bytes/.build/agent-tools/Bytes.o (objdump -d --no-show-raw-insn --symbolize-operands); Bytes/Sources/Bytes/ByteScan.swift nibbleMask doc comment; the same four instructions reproduced in probe opt-toolkit-a/p4.swift nibbleOf, listing p4.s lines 3-13 (Xcode 27.3, Swift 6.4.4) -->

That is four instructions. Counting the zero bits below the lowest 1, and dividing by 4, gives the first lane that
matched. Compare `bitmask`, which packs one bit per lane. It does in ordinary registers what there is no vector
instruction for:

```asm
; v0 = the 16 lanes of the ByteMatches. `v0[1]` is the second 64-bit half of v0; `d0` is the first.
; `w8` is the low 32 bits of `x8`; writing a `w` register zeroes the top half. `lsl #16` shifts that operand left first.
bitmask:
    mov.d  x8, v0[1]                  ; second half of the vector (lanes 8–15) to a general register
    fmov   x9, d0                     ; first half (lanes 0–7)
    lsr    x9, x9, #7                 ; move each lane's high bit to bit 0 of its byte
    and    x9, x9, #0x0101010101010101    ; keep just those bits: one per byte
    mov    x10, #0x4080               ; build the constant 0x0102_0408_1020_4080, 16 bits at a time: bits 0–15
    movk   x10, #0x1020, lsl #16      ; bits 16–31, keeping the rest (`movk` = move keep: only that 16-bit slot changes)
    movk   x10, #0x408,  lsl #32      ; bits 32–47
    movk   x10, #0x102,  lsl #48      ; bits 48–63
    mul    x9, x9, x10                ; multiply: gathers the 8 bits into the top byte (byte i's bit lands at bit 56+i)
    lsr    x9, x9, #56                ; bring that byte down: bits 0–7 = lanes 0–7
    lsr    x8, x8, #7                 ; the same for lanes 8–15: high bits to bit 0 of each byte
    and    x8, x8, #0x0101010101010101    ; keep one bit per byte
    mul    x8, x8, x10                ; gather them into the top byte
    lsr    x8, x8, #48                ; shift down only 48, landing in bits 8–15 this time
    and    w8, w8, #0xff00            ; clear everything but bits 8–15
    orr    w0, w8, w9                 ; combine: lane i in bit i
    ret                               ; return the mask in w0
```

<!-- src: disassembly of ByteMatches.bitmask.getter in Bytes/.build/agent-tools/Bytes.o; Bytes/Sources/Bytes/ByteScan.swift bitmask doc comment; reproduced instruction for instruction in probe opt-toolkit-a/p4.swift bitmaskOf, listing p4.s lines 14-36 -->

That is sixteen instructions, two of them multiplications, against four. So use the mask with 4 bits a lane to find a
position. When a loop goes through all matches of a mask, though, measure both: what is saved in making the mask can be
lost in walking it. Our encoder for Brotli took 2.7% more instructions with the cheaper mask. <!-- src: Bytes/OPTIMIZATION.md (old version) §10 Compression item 4 and "What tracking caught" (2,529 M against 2,463 M for quality 5 on dickens); AGENTS.md Lessons "A cheaper mask isn't a cheaper loop" -->

<!-- web -->Step through finding every `:` in 16 bytes of text. In the first mask the position of a bit is four times the
lane; in the last one it is the lane:<!-- /web --><!-- book: This is how every `:` in 16 bytes of text is found. In the first mask the position of a bit is four times the lane; in the last one it is the lane: -->

<!-- viz: opt-toolkit-a-scan -->
| Step | Value (text `Accept: a/b, c:d`, needle `:`) |
|---|---|
| bytes | `A c c e p t : ␠ a / b , ␠ c : d` (lanes 0 to 15) |
| `matching(UInt8(ascii: ":"))` | lanes 6 and 14 are `0xFF`, the rest `0x00` |
| `nibbleMask` | `0x0800_0000_0800_0000` (bits 27 and 59: lane × 4 + 3) |
| `firstIndex` | `trailingZeroBitCount / 4` = 27 / 4 = 6 |
| clear the lowest set bit, `mask &= mask - 1` | `0x0800_0000_0000_0000`; its `trailingZeroBitCount / 4` = 59 / 4 = 14 |
| `bitmask` | `0b0100_0000_0100_0000` (bits 6 and 14) |
<!-- /viz -->

<!-- src: probe opt-toolkit-a/p6.swift (the text "Accept: a/b, c:d": nibbleMask 800000008000000 hex, bitmask 100000001000000 binary, firstIndex 6; for "/" the first index is 9 and for "," 11) -->

**A trap, and how to test for it.** The first instruction of `nibbleMask` looks superfluous, since a comparison leaves
lanes that are all ones or all zeros. But `ByteMatches` promises only the *highest* bit of each lane. Some tests are
cheaper that way: a byte that isn't ASCII has its highest bit set already, and needs no comparison. Without that
instruction, the other bits of such a lane would end up in the mask as false matches. A test that fills its input with
one and the same byte can miss that kind of mistake, so ours put many different bytes around each match. <!-- src: AGENTS.md Lessons "Lane-mask tricks need varied test data"; Bytes/Sources/Bytes/ByteScan.swift nibbleMask comment; LESSONS.md "Comparing with a splat is one `cmeq`" ("build its input with `init(highBits:)`") -->

#### Scanning a span

Text isn't made of multiples of 16 bytes. The textbook answer is a second loop for the rest, a byte at a time, and for a
text of 31 bytes that one does most of the work.

There is a better way, and every scan in the library uses it. The last block is the last 16 bytes of the span, wherever
they begin. It *overlaps* the block before it. The bytes that are looked at twice did not match the first time, so the
first match is still the first. A span shorter than 16 bytes has no last 16. It is loaded as two halves that overlap
(its
first and last 8 bytes, or 4), and takes one test as well. <!-- src: Bytes/Sources/Bytes/ByteScan.swift containsByte, firstByteOffset doc comments (below 4 bytes: bytes 0, count / 2, and count − 1) -->

`RawSpan` has three such scans: `containsByte(where:)`, `firstByteOffset(where:)`, and `bytesEqual(_:)`. This is the
first, for 16 bytes and more:

```swift
var found = ByteMatches.none
var offset = 0
let last = count &- 16
while offset < last {
    // Unsafe: an unchecked load. Safe: `0 <= offset < count - 16`, so the 16 bytes from `offset` are inside the span.
    found = found | test(ByteLanes(unsafe unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)))
    offset &+= 16
}
found = found | test(ByteLanes(load(fromByteOffset: last, as: SIMD16<UInt8>.self)))   // the overlapping last block
return found.any
```

<!-- src: Bytes/Sources/Bytes/ByteScan.swift containsByte(where:) (the count >= 16 path) -->
It doesn't stop at the first match. It ORs the results of all tests and looks once, at the end, so there is no branch to
guess. That suits texts that usually contain no match, and most names don't. The loop takes 7 instructions for 16 bytes
with a test for two different bytes. `firstByteOffset(where:)`, which has to stop, takes 9, and `bytesEqual`, which
compares two spans, takes 7. That is about half an instruction for a byte, where the plain loop took six. (The counts
are
from the M1 Max.) <!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-25: Block loads, `cmeq` matching, exact-match search, typed chunks" ("`containsByte` (two bytes) 19 → 7 instructions per 16 bytes, `firstByteOffset(where:)` 16 → 9, `bytesEqual` 12 → 7") -->

**Checking text.** The same scan makes UTF-8 cheap to validate. A byte below `0x80` is a complete character, so text
with only such bytes is valid, and one pass can look for forbidden bytes at the same time.
`UTF8Span(validating:excluding:)` does that, and calls the standard library's validation only for text that has other
bytes. The topic of an MQTT packet, 32
bytes say, takes two rounds of 9 vector instructions. <!-- src: Bytes/Sources/Bytes/ByteScan.swift UTF8Span(validating:excluding:); MQTT/Benchmarks/RESULTS.md "What vectorizes" (Byte scans) -->

**Finding a signature.** A ZIP file is read from its end. Somewhere in its last 64 KB are the bytes `50 4B 05 06`, and
behind them is the position of the directory. Searching for one byte, `50`, would stop at every `P` in the data. A
better filter, from Wojciech Muła's work on searching text, looks at two bytes: the signature's first and its last, 3
bytes further on. Both are compared for *16 starting positions at once*. Only where both match somewhere are all bytes
of the signature compared, again at all 16 positions together. `firstByteOffset(of:)` and `lastByteOffset(of:)` do that,
and this is the idea:

```swift
// Sketch of firstByteOffset(of:) for a 4-byte pattern (the real loads are unchecked).
func firstOffset(of pattern: Byte4, in span: RawSpan) -> Int? {
    let count = span.byteCount
    let head = SIMD16<UInt8>(repeating: pattern[0])               // the first byte, in every lane
    let tail = SIMD16<UInt8>(repeating: pattern[3])               // and the last
    var offset = 0
    while offset + 19 <= count {                                  // 16 starts, each needing 4 bytes
        let starts = span.load(fromByteOffset: offset, as: SIMD16<UInt8>.self)        // offset ..< offset+16
        let ends = span.load(fromByteOffset: offset + 3, as: SIMD16<UInt8>.self)      // 3 bytes later
        let candidates = ByteMatches((starts .== head) .& (ends .== tail))             // cmeq, cmeq, and
        if candidates.any {
            // Compare every pattern byte at all 16 offsets: the first set lane is the first match.
            var all = SIMDMask<SIMD16<Int8>>(repeating: true)
            for index in 0..<4 {
                all .&= span.load(fromByteOffset: offset + index, as: SIMD16<UInt8>.self) .== SIMD16(repeating: pattern[index])
            }
            if let lane = ByteMatches(all).firstIndex { return offset + lane }
        }
        offset += 16
    }
    // … the last few offsets one at a time
    return nil
}
```

<!-- src: probe opt-toolkit-a/p7.swift firstOffset (with its scalar tail; checked against a plain scan on 2,600 inputs of 0 to 1,000 bytes over a 5-byte alphabet, so candidates are common: no mismatch); simplified from Bytes/Sources/Bytes/BytesReader.swift firstByteOffset(of:), Load.candidates, Load.matches -->

**Without it** the search is a loop that compares the signature at every offset, beginning at the end:

```swift
func lastSignature(_ bytes: [UInt8]) -> Int? {
    guard bytes.count >= 4 else { return nil }
    var offset = bytes.count - 4
    while offset >= 0 {
        if bytes[offset] == 0x50, bytes[offset + 1] == 0x4B, bytes[offset + 2] == 0x05, bytes[offset + 3] == 0x06 { return offset }
        offset -= 1
    }
    return nil
}
```

<!-- src: probe opt-toolkit-a/p4.swift lastSignaturePlain (agrees with lastByteOffset(of:) on 720 random inputs, half with a planted signature) -->

In the worst case the signature is 64 KB from the end. Then the vector search takes 2.3 µs and 51 K instructions, and a
checked load at every offset takes 34 µs and 788 K, 15x as long. <!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): BytesBenchmarks rows "Search 64 KB backwards: lastByteOffset(of:)" 2,293 ns / 50,655 instructions and ": RawSpan.load per offset" 33,983 ns / 788,479; "Assembly findings" ("16 candidate offsets per ~9 instructions") --> That is with data in which the filter never matches. Data can also be built so that it matches everywhere. Then it
matters that all 16 positions are compared together: one at a time, the same search takes 7,148 K instructions instead of
1,576 K. <!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-25: Block loads, `cmeq` matching, exact-match search, typed chunks" table rows "4-byte marker, every offset a candidate, first" and "Search 64 KB backwards (no candidates), last" 51 K → 51 K -->

For a single byte there is a backward search too, `RawSpan.lastByteOffset(of:in:)`, as for the last `/` in a path. <!-- src: Bytes/Sources/Bytes/ByteScan.swift `lastByteOffset(of:in:)`, `ByteMatches.lastIndex` doc comments -->

#### Counting matches: `countBytes`

How many lines does this text have? With what we have so far, you would make a mask of each block and count its bits.
That runs at 10.8 GB/s, and it makes masks, which say where the matches are. A count doesn't need to know.

A count can stay in the vector registers. A lane that matched is `0xFF`, which as a signed number is −1. Subtract that
from a register of 16 counters, and each counter goes up by 1 where its lane matched. That is one instruction for 16
bytes. `RawSpan.countBytes(where:)` works like that, and `countBytes(_:_:)` counts two things in one pass:

```swift
let lines = text.countBytes { $0.matching(0x0A) }
let (newlines, commas) = csv.countBytes({ $0.matching(0x0A) }, { $0.matching(0x2C) })
```

There is one more thing to get right. A vector subtraction takes 2 cycles until its result can be used. With one
register of counters, each block has to wait for the one before. So the loop does 16 bytes every 2 cycles, 32 GB/s,
while most of the processor's vector units stand idle. This is a **dependency chain**, and the remedy is to have
several. The loop takes 64 bytes a round and has four registers of counters, one for each block of 16, which don't wait
for each other.
<!-- src: LESSONS.md "ASCII validation: one accumulator is a latency chain (2026-12-07)" -->
A counter of 8 bits overflows at 256, so after 255 rounds they are added up and start again at 0. <!-- src: Bytes/Benchmarks/RESULTS.md "`RawSpan.countBytes`: counting matches without leaving the vector registers (2026-12-17, M3 Ultra, Swift 6.4.4…)" bullets 1–3; LESSONS.md "Counting in vector lanes, and probing a core that prefetches pointers (2026-12-17)" first four bullets -->

| 1 MB of random 7-bit bytes, a delimiter about 1 in 128 | Time per MB | GB/s | Instructions per MB |
|---|---|---|---|
| Newlines and commas, a byte loop with wrapping adds (LLVM vectorizes it, one counter each) | 265 µs | 4.0 | 4,250 K |
| Newlines and commas, `countBytes(_:_:)` | 17.1 µs | 61 | 335 K |
| Newlines alone, `countBytes(where:)` | 9.8 µs | 107 | 201 K |

<!-- src: Bytes/Benchmarks/RESULTS.md "`RawSpan.countBytes`…" table (M3 Ultra, one run, no baseline saved) -->

The first row is a loop that the compiler vectorized, with one counter for each question.

Is 61 GB/s good? One can work that out. Two tests are 4 vector instructions for a block (two comparisons, two
subtractions), and the processor does 4 a cycle. So 16 bytes a cycle is the limit, which is 65 GB/s. One test could
reach 130 by the same sum, and stops at 107, because the second-level cache, where the megabyte lies, delivers 114. When
a loop is this close to what the machine can do, it is finished.
<!-- src: Bytes/Benchmarks/RESULTS.md "`RawSpan.countBytes`…" bullet 2; LESSONS.md "Counting in vector lanes…" bullet 5 (A closure-taking `@inline(__always)` API has no loop of its own to gate) -->

#### `ByteBlock`: 64 bytes tested into one mask

The head of an HTTP message is lines of 15 to 40 bytes, each with a colon in it. A parser wants all of their positions.
Searching for the next one, and from there for the next, is a short loop each time, of one or two or three rounds. The
processor has to guess how many, and a wrong guess costs more than the search. In our HTTP library, a parser of that
kind took 50% more cycles than one built on the idea below, with 18% *fewer* instructions ([Part II, section
12](#12-case-study-httpbytes)).

The other way is to ask about many bytes at once and keep the answers. Test a whole block of bytes, whatever is in it,
and make an integer with one bit for each byte. Then find the delimiters by counting zero bits. That is a **structural
index**, and `ByteBlock` makes it for 64 bytes, which is four vector registers, and one bit for each bit of a `UInt64`.<!-- src: Bytes/Sources/Bytes/ByteBlock.swift doc comment; HTTPBytes/RESULTS.md "The design, from three prototypes" (A 0.93 cycles/B at 2.62 instructions/B, B 0.62 at 3.18) -->

```swift
// An HTTP head: line ends and colons, a block at a time (the example in ByteBlock's doc comment).
let block = head.byteBlock(at: offset)
let lineEnds = block.mask { $0.matching(0x0A) }                 // bit i set where byte offset + i is LF
let colons   = block.mask { $0.matching(UInt8(ascii: ":")) }
var ends = lineEnds
while ends != 0 { let end = ends.trailingZeroBitCount; … ends &= ends &- 1 }   // each delimiter, no per-byte branch
```
<!-- src: Bytes/Sources/Bytes/ByteBlock.swift doc comment (the first three lines); the loop is the standard trailingZeroBitCount walk, shown for the idea -->

```mermaid
flowchart LR
    B["64 bytes: four 16-byte loads"] --> T["test each: four ByteMatches"]
    T --> G["gather: one 64-bit mask"]
    G --> W["walk: trailingZeroBitCount, then clear the lowest set bit"]
    W --> D["each delimiter's offset, no per-byte branch"]
```

**Without it,** the plain index is one loop over the bytes with a branch per delimiter:

```swift
func delimiters(_ bytes: [UInt8]) -> (lineEnds: [Int], colons: [Int]) {
    var lineEnds: [Int] = []
    var colons: [Int] = []
    for (offset, byte) in bytes.enumerated() {
        if byte == 0x0A { lineEnds.append(offset) } else if byte == 0x3A { colons.append(offset) }
    }
    return (lineEnds, colons)
}
```

<!-- src: probe opt-toolkit-a/p4.swift delimitersPlain (equal to the ByteBlock version below on 720 random inputs of 0 to 1,000 bytes) -->

With blocks, it looks like this. The last block is usually not full. It is filled up with zeros, and the bits that
belong to them are masked off:

```swift
func delimiters(_ bytes: [UInt8]) -> (lineEnds: [Int], colons: [Int]) {
    var lineEnds: [Int] = [], colons: [Int] = []
    let span = bytes.span.bytes
    var offset = 0
    while offset < span.byteCount {
        let block = span.byteBlock(at: offset, padding: 0)
        var ends = block.mask { $0.matching(0x0A) }
        var colonMask = block.mask { $0.matching(UInt8(ascii: ":")) }
        let valid = min(64, span.byteCount - offset)
        if valid < 64 {
            ends &= (1 << UInt64(valid)) - 1
            colonMask &= (1 << UInt64(valid)) - 1
        }
        while ends != 0 { lineEnds.append(offset + ends.trailingZeroBitCount); ends &= ends &- 1 }
        while colonMask != 0 { colons.append(offset + colonMask.trailingZeroBitCount); colonMask &= colonMask &- 1 }
        offset += 64
    }
    return (lineEnds, colons)
}
```

<!-- src: probe opt-toolkit-a/p4.swift delimiters (byteBlock(at:padding:) with padding 0, which matches neither LF nor ':' here; the mask clears any match in the padding anyway) -->
This is a demonstration. Collecting the positions in arrays costs more than finding them, and a real parser uses the
masks where they are made. What matters is the shape: two tests for 64 bytes, and then one round of a loop for each
*delimiter*, however many bytes are between them.

**How 64 lanes become 64 bits.** For 16 lanes the cheap way was 4 bits each, and 64 lanes would need 256. But with four
registers to combine, one bit for each is cheap after all. Each lane is `0xFF` where it matched. ANDing it with a weight
leaves one bit: 1 in the first lane, 2 in the second, 4 in the third, up to 128 in the eighth, and then from the start
again. Now every eight neighbors have to be added up to one byte. The instruction `addp` ("add pairwise") adds
neighbors,
16 pairs from two registers, so three rounds of it do that:<!-- src: Bytes/Sources/Bytes/ByteBlock.swift `gather` (`&` with weights, the `bytes_addp` tree, lane 0 of the result) -->

```swift
let a = first.fullLanes & weights, b = second.fullLanes & weights      // weights: 1, 2, 4 … 128, repeated
let c = third.fullLanes & weights, d = fourth.fullLanes & weights
var sum = bytes_addp(bytes_addp(a, b), bytes_addp(c, d))
sum = bytes_addp(sum, sum)                 // the low 64 bits are the mask
return bitCast(sum, to: SIMD2<UInt64>.self)[0]
```
<!-- src: Bytes/Sources/Bytes/ByteBlock.swift `gather`, NEON branch (variable names as there; the `bytes_opaque` on the weights omitted) -->

That is eight vector instructions and a move to an ordinary register, for 64 lanes. Four times `bitmask` from above
would
be 64 instructions.<!-- src: disassembly of the farStop loop (Tools/loops HTTPBytes/.build/agent-tools/HTTP1.o 'farStop' --body: 4 and.16b, 4 addp.16b, 1 fmov); the bitmask listing above in this section (16 instructions) -->
The whole `mask { $0.matching(0x0A) }` is four comparisons before that:

```asm
    ; v0–v3 = the 64 input bytes, 16 per vector register. `.16b` means sixteen byte lanes: the instruction does
    ; the same operation on each lane. In `cmeq.16b v0, v0, v4` the first register is the destination.
    movi.16b  v4, #10               ; v4 = the byte 0x0A in every lane (the splat)
    cmeq.16b  v0, v0, v4            ; per lane: 0xFF if v0's byte equals 0x0A, else 0 (the four 16-byte tests)
    cmeq.16b  v1, v1, v4            ; same for v1
    cmeq.16b  v2, v2, v4            ; same for v2
    cmeq.16b  v3, v3, v4            ; same for v3
    ; The next load reads a constant stored with the code: x8 holds its page address (the `adrp`, left out), and
    ; `lCPI4_0@PAGEOFF` is the constant's offset within the page.
    ldr       q4, [x8, lCPI4_0@PAGEOFF]   ; v4 = the 16-byte weights 1, 2, 4 … 128, 1, 2, 4 … 128 (q4 is all of v4)
    and.16b   v0, v0, v4            ; each lane ANDed with its weight: 0xFF becomes the weight (four of these)
    and.16b   v1, v1, v4            ; same for v1
    and.16b   v2, v2, v4            ; same for v2
    and.16b   v3, v3, v4            ; same for v3
    addp.16b  v0, v0, v1            ; pairwise add: adjacent lane pairs of v0 then v1, 16 sums in v0 ...
    addp.16b  v1, v2, v3            ; ... the same for v2 and v3, into v1 ...
    addp.16b  v0, v0, v1            ; ... and again: three rounds of pairwise adds sum the weights
    addp.16b  v0, v0, v0            ; the last round: the 64 bits of the mask sit in the low half of v0
    fmov      x0, d0                ; move the low 64 bits of v0 to x0: the 64-bit mask
```

<!-- src: probe opt-toolkit-a/p4.swift lineEnds, listing p4.s lines 80-100 (the weights' adrp elided); Xcode 27.3, Swift 6.4.4 -->
This works only for lanes that are all ones or all zeros, and `ByteMatches` promises only the highest bit. So the
library spreads that bit through the lane first. After a comparison that is superfluous, and because it is written in
Swift, the
compiler sees that and removes it. Written in C, out of its sight, it stayed, and the mask took 12 vector instructions.<!-- src: Bytes/Sources/Bytes/ByteBlock.swift `fullLanes` doc comment; HTTPBytes/RESULTS.md "ByteBlock stays in byte order (Bytes): bytes_movemask64 now takes full lanes … 8 vector instructions and a move, instead of 12" -->

**The last block.** `byteBlock(at:)` checks once that 64 bytes are there. At the end of the data they aren't, and
`byteBlock(at:padding:)` copies what is left into 64 bytes on the stack, filled up with a byte that you choose. Choose
one that your tests treat as an end, and a walk over the mask stops at the end of the data without checking for it. If
the data has 64 bytes or more, you can avoid the copy. Test the last 64 bytes, and shift the mask, since its first bits
were seen before. The bits past the end are set, as if an end followed:<!-- src: Bytes/Sources/Bytes/ByteBlock.swift byteBlock(at:) and byteBlock(at:padding:) doc comments and bodies; HTTPBytes/RESULTS.md "A partial last block is copied inline in 16-, 8-, or 4-byte words (memcpy and a byte loop before)" -->

```swift
// For a span of 64 bytes or more, the block at `block` that runs past the end: the last 64 bytes, shifted into place.
let mask = bytes.byteBlock(at: count - 64).mask(test) >> UInt64(block - (count - 64)) | ~0 << UInt64(count - block)
```
<!-- src: Bytes/Sources/Bytes/ByteBlock.swift byteBlock(at:padding:) doc comment, and HTTPBytes/Sources/HTTP1/HeadScanner.swift blockMask(_:at:_:) (the same expression with `last` and the shifts) -->

**Measured.** These are prototypes of a parser, each on 401 real HTTP heads, on the M1 Max. The one that searches from
each delimiter to the next takes 0.93 cycles a byte, and the one with masks of 64 bytes 0.62. With masks of 16 bytes the
same idea takes 0.87. picohttpparser, a C library known for its speed, takes 1.23.<!-- src: HTTPBytes/RESULTS.md "The design, from three prototypes" table and "With 16-byte nibble masks in Swift alone, B fell to 0.87 cycles/B" -->

**When to use it.** It pays for formats with many short items, where one mask answers for several of them. It doesn't
for one long search, where `firstByteOffset(where:)` stops at the first match and has made no masks. And don't make
masks before they are needed. Preparing five blocks at a time sounds like less work for each, but a head of 38 bytes
ends in the first, and went from 55 cycles to 86. [Part II, section 12](#12-case-study-httpbytes), tells how a parser
grew out of
this.<!-- src: HTTPBytes/RESULTS.md "Tried and not kept (cycles per head)" table rows 1 and 2 (tiny 55 → 86, 55 → 92) -->

#### `commonPrefixLength`: match extension

A compressor looks for text that has occurred before. A hash table tells it where to look, and then it has to find out
how many bytes really agree, for every place it tries. The plain Swift is a loop that stops at the first difference:

```swift
func commonPrefix(_ bytes: [UInt8], _ first: Int, _ second: Int, from start: Int, maxLength: Int) -> Int {
    var length = start
    while length < maxLength, bytes[first + length] == bytes[second + length] { length += 1 }
    return length
}
```

<!-- src: probe opt-toolkit-a/p4.swift commonPrefixPlain (agrees with commonPrefixLength(at:and:from:maxLength:) on 720 random inputs with planted matches) -->
It is correct, and checks two bounds for every byte. `commonPrefixLength(at:and:from:maxLength:)` compares 8 bytes at a
time. It loads a word from each place and XORs them. Equal bytes give zeros, so the lowest 1 in the result is in the
first byte that differs. For `61 62 63 64` and `61 62 63 65` the XOR is `00 00 00 01`. In a little-endian number that is
bit 24, and `24 / 8 = 3` bytes agree:

```swift
while length &+ 8 <= maxLength {
    let difference = unsafe Load.little(UInt64.self, from: self, at: first &+ length)
        ^ Load.little(UInt64.self, from: self, at: second &+ length)
    if difference != 0 { return length &+ difference.trailingZeroBitCount &>> 3 }   // the first differing byte
    length &+= 8
}
// … then byte by byte for the last few
```

<!-- src: Bytes/Sources/Bytes/BytesReader.swift unsafeCommonPrefixLength body -->

This is a case for an unchecked form. The function checks its bounds once for each call, about 8 instructions. Where
only a few bytes agree, that is as much as the comparison itself. With the check, our compressors took 3–18% more
instructions. So they call `unsafeCommonPrefixLength`, from a single place, where a comment
says why the bounds hold: the length they ask for never goes past the end of the data. <!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-16, matching, bit writing, and searching in core" Probes -->

#### Table lookups: `tbl`, and why there is a C target

Some instructions do in one step what otherwise takes dozens, and Swift has no way to write them. The one you meet most
often on this page is **`tbl`**, the table lookup of **NEON** (the name of Arm's vector instructions). It takes a table
of 16 to 64 bytes in registers, and a register of 16 indexes, and returns the 16 bytes at those indexes. That is 16
lookups at once. With a constant list of indexes it also rearranges the bytes of a register in any way you like ([Swift
to Silicon, section 2.4](FOUNDATIONS.md#24-table-lookup-tbl-and-tbx)).

C has **intrinsics** for such instructions, functions that compile to one instruction each. Swift has none. What looks
like the same in Swift is a loop over lanes, and it compiles to that: rearranging bytes runs at 0.3 GB/s. <!-- src: Bytes/Benchmarks/RESULTS.md "Write bandwidth" bullets; Bytes/OPTIMIZATION.md (old version) §9 -->

**Without it** the lookup is this loop:

```swift
func lookup(_ index: SIMD16<UInt8>, in table: SIMD16<UInt8>) -> SIMD16<UInt8> {
    var result = SIMD16<UInt8>()
    for lane in 0..<16 {
        let i = Int(index[lane])
        result[lane] = i < 16 ? table[i] : 0          // `tbl` gives 0 for an index past the table
    }
    return result
}
```

<!-- src: probe opt-toolkit-a/p4.swift lookup16Plain (equal to ByteLanes.lookup(in:) on 1,000 random vectors) -->
It is correct. But a register can't be read at a position that is known only at run time. So for each lane the compiler
stores the vector to the stack and reads one byte back, for the indexes, the table, and the result. That is about 19
instructions a lane, 16 times. `ByteLanes.lookup(in:)` is one:

```asm
    ; v0 = the 16 index bytes, v1 = the 16-byte table; the result replaces v0. `{ v1 }` is a list of table registers.
    tbl.16b  v0, { v1 }, v0         ; 16 lookups: v0[i] = v1[v0[i]], or 0 if v0[i] >= 16
    ret                             ; return; the result is in v0
```

<!-- src: probe opt-toolkit-a/p4.swift lookup16 and lookup16Plain, listing p4.s lines 103-153; Xcode 27.3, Swift 6.4.4 -->

**How Swift gets at it.** Swift can call C, and it can inline a small C function from a header into Swift code. So the
library has a C target, `CBytesNEON`, whose functions contain one intrinsic each. A call to one becomes that one
instruction. [Part II](#reaching-instructions-swift-cannot-name) shows how it's written. There are no algorithms in
C: those are in Swift. <!-- src: Bytes/Sources/CBytesNEON/include/CBytesNEON.h (NEON branch of bytes_table4); AGENTS.md "Swift-native primitives" -->

**Larger tables.** `lookup(in:)` takes tables of 16, 48, 64, and 128 bytes. A lookup gives 0 for an index past the end
of the table. There is a second form that keeps another value there (`tbx`), and with it you can chain lookups: one in a
table of 64 bytes, then one of 16 with 64 subtracted from the indexes, are a table of 80. <!-- src: Bytes/Sources/Bytes/ByteLookup.swift lookup(in:) doc comments -->

**Data in threes.** Base64, and pixels, come in groups of three or four bytes, and vectors want all
first bytes in one register and all second ones in another. `ByteLanes.deinterleave(_:_:_:)` sorts 48 bytes like that,
and
`interleave(_:_:_:)` goes back. Both have forms for four registers. <!-- src: Bytes/Sources/Bytes/ByteLookup.swift -->

**What a lookup costs.** One instruction isn't always one unit of work. The processor splits a lookup into a step
(**micro-op**) for each register of the table. One in 64 bytes takes four times the work of one in 16, and a loop made
of lookups is as fast as its micro-ops allow, not its instructions. Base64's encoder is built around that ([section
13](#13-bytesbase64-and-bytesfoundation)). <!-- src: Bytes/Benchmarks/RESULTS-base64.md "The kernel" ("Counting a tbl/tbx as one micro-op per table register"); Bytes/Benchmarks/RESULTS.md "2026-11-12: the optimized build adopts the portable iterator path" (4-register tbl 4 micro-ops) -->

#### Keeping LLVM from merging your shuffles

A compiler that is good at combining operations sometimes undoes your work. Interleaving four registers takes two rounds
of an instruction that interleaves two (`zip`). LLVM sees both rounds, concludes that each result takes bytes from all
four registers, and replaces them by one large rearrangement. Arm has no instruction for that, so it is then built one
lane at a time.

What helps is to hide the value between the two rounds from the compiler. An empty piece of assembly in the C header
does that. It produces no instruction, but the compiler has to assume that it might have changed the value. [Part
II](#the-catch-llvm-merges-shuffles-into-ones-it-cannot-build) shows the code and what it saves. <!-- src: Bytes/Sources/Bytes/ByteLookup.swift ByteLanes.interleave and deinterleave (four vectors) comments; Bytes/Sources/CBytesNEON/include/CBytesNEON.h bytes_opaque and bytes_opaque4 doc comments (the C functions bytes_interleave4 and bytes_deinterleave4 had these comments before) -->

#### Constant shuffles need no C: `GroupShuffle`

A file holds a row of 3-byte numbers, and the program wants each in 4 bytes, so that vectors can compute with them. That
is a rearrangement too: bytes 0, 1, 2, then a zero, bytes 3, 4, 5, a zero, and so on. But its indexes are known while
compiling, and that changes what Swift can do. Make a new vector out of lanes of another at constant positions, and LLVM
recognizes that all of it is one rearrangement and picks the instruction: a `tbl` with one table register on Arm, and
its counterpart on Intel. [Part II](#constant-shuffles-do-not-need-c) shows the code. The library reads and writes
groups of
3, 5, 6, and 7 bytes this way, with a type of its own, `GroupShuffle`, that works out the positions. <!-- src: Bytes/OPTIMIZATION.md (old version) §9 "Constant shuffles don't need C"; Bytes/Sources/Bytes/GroupShuffle.swift (the shuffle is computed from `unpacked(_:byteCount:bigEndian:_:)` with constant arguments); Bytes/Benchmarks/RESULTS.md "2026-11-12: the optimized build adopts the portable iterator path" (`pshufb` on x86-64) -->

We wrote it for processors without NEON, and then it was faster with NEON as well, in `for` loops over such groups: by
43–44% for 3 bytes and 22–32% for 5 to 7. For those of 5 to 7 bytes, the version in C looked up 64 bytes at a time, and
each of its lookups is four micro-ops. The new one has over 20% *more* instructions, and they are smaller. For `forEach`
and for writing many values, the larger lookups remain ahead. <!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-12: the optimized build adopts the portable iterator path" table --> [Section 15](#15-builds-and-traits-optimized-portable-and-no-c) says more
about builds without C.

### 8. Checksums: `CRC32`, `Adler32`, `CRC64`, `XXHash64`, `RunningChecksum`

A **checksum** summarizes many bytes in a few, so that a reader can tell whether the data it got is the data that was
written. Archives and network formats compute one for each file or message. It has to touch *every byte* of a stream
that is also being decoded, so it must run close to the speed of memory, or it dominates the time. The loop from the
textbook looks up one byte after another in a table and takes 9 instructions for each. The one this section arrives at
takes 0.28.

Data comes in pieces, and a large file is worked on by several cores, so a checksum has to handle both. A **running**
checksum is updated with one piece after another: `CRC32` (zip, gzip, PNG), `Adler32` (zlib), and `CRC16ARC` (ARC, LHA,
StuffIt) do that, and share the protocol `RunningChecksum`. A **combinable** one can also join the checksums of two
pieces that were computed apart into the checksum of both. `CRC32` and `Adler32` can (`CombinableChecksum`), which is
what lets several cores each take a part of a file. Checking data that arrives in pieces looks the same for any of them:

```swift
func verify<C: RunningChecksum>(_ chunks: [[UInt8]], as _: C.Type, expecting expected: C.Value) -> Bool {
    var checksum = C()
    for chunk in chunks { checksum.update(chunk.span.bytes) }
    return checksum.value == expected
}
// concrete: CRC32.checksum(data.span.bytes), CRC32.checksum(next, continuing: crc),
//           CRC32.combine(first, second, secondLength: count)
```

<!-- src: Bytes/Sources/Bytes/RunningChecksum.swift doc comment and requirements; Bytes/Sources/Bytes/CRC32.swift -->

A new kind of checksum has to provide no more than this. `init()` and `checksum(_:)` follow from `initialValue`:

```swift
public protocol RunningChecksum: Hashable, Sendable {
    associatedtype Value: FixedWidthInteger & Sendable
    static var initialValue: Value { get }                  // 0 for CRC-32 and CRC-16, 1 for Adler-32
    var value: Value { get }
    init(continuing value: Value)
    mutating func update(_ bytes: RawSpan)
    static func checksum(_ bytes: RawSpan, continuing value: Value) -> Value
}

public protocol CombinableChecksum: RunningChecksum {
    static func combine(_ first: Value, _ second: Value, secondLength length: Int) -> Value
}
```

<!-- src: Bytes/Sources/Bytes/RunningChecksum.swift (the requirements, doc comments dropped) -->

Joining two checksums needs the second piece's length, because the first piece's value depends on how many bytes come
after it. For a CRC, putting `length` bytes after a piece is one multiplication, in the CRC's own arithmetic (below), by
a constant that depends only on `length`. `CRC32.combine` computes that constant from a table of powers, in about
`log2(length)` multiplications. `Adler32.combine` uses zlib's formula, `adler32_combine`.
<!-- src: Bytes/Sources/Bytes/CRC32.swift combine doc comment (x^(8·length) modulo the polynomial, from a table of x^(2^k)); Adler32.swift combine -->

Most of the library's public API is `@inlinable`, which lets the compiler copy a function's body into the program that
calls it. The checksums' loops are not. A call costs nothing next to the work of a long input, and a copy would bring
the tables and the C module into every program's build. Only the thin functions around `CRC32`'s loop are inlinable. On
64-byte inputs, where a call does show, that saves 11 instructions each time, 13% of the total (Part II,
[section 5](#exportimplementation-for-generic-code-and-what-cross-module-optimization-already-carries)).
<!-- src: Bytes/Sources/Bytes/CRC32.swift comment above the struct (wrappers `@inlinable`, "−11 instructions a call"); Adler32.swift comment above the struct ("Not `@inlinable`"); BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" row "CRC-32 64 B (×16 K)" -13.0% -->

#### Checksums without the API: a table, a byte at a time

Without Bytes, you write the checksum from its definition. CRC-32 is eight shift-and-XOR steps per byte; the usual
speed-up precomputes those eight steps for each of the 256 possible bytes. Adler-32 is two running sums:

```swift
/// CRC-32 (zip, gzip, PNG), the definition: eight steps a byte.
func crc32Bitwise(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in bytes {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
            crc = crc & 1 != 0 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1
        }
    }
    return ~crc
}

/// The same with those eight steps looked up: one table access a byte.
let crcTable: [UInt32] = (0..<256).map { index in
    var crc = UInt32(index)
    for _ in 0..<8 {
        crc = crc & 1 != 0 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1
    }
    return crc
}

func crc32Table(_ bytes: [UInt8], continuing crc: UInt32 = 0) -> UInt32 {
    var register = ~crc
    for byte in bytes {
        register = crcTable[Int((register ^ UInt32(byte)) & 0xFF)] ^ register >> 8
    }
    return ~register
}

/// Adler-32 (zlib), the definition: two sums modulo 65,521.
func adler32Plain(_ bytes: [UInt8]) -> UInt32 {
    var a: UInt32 = 1
    var b: UInt32 = 0
    for byte in bytes {
        a = (a + UInt32(byte)) % 65_521
        b = (b + a) % 65_521
    }
    return b << 16 | a
}
```

These are correct (they agree with `CRC32.checksum` and `Adler32.checksum` on 1,000,003 random bytes and give the
standard check values, `0xCBF43926` for `"123456789"` and `0x11E60398` for `"Wikipedia"`) and memory safe.
They are slow for reasons the machine code shows, compiled alone with Xcode 27.3's Swift 6.4.4 at `-O`:

| Plain loop | Instructions per byte | What the loop does |
|---|---|---|
| `crc32Bitwise` | 36 | `ldrb`, `eor`, then four instructions (`lsr`, `eor`, `tst`, `csel`) for each of the eight steps, `subs`, `b.ne` |
| `crc32Table` | 9 | `ldrb`, `eor`, `and`, a bounds check on the array (`cmp`, `b.ls`), `ldr`, `eor`, `subs`, `b.ne` |
| `adler32Plain` | 11 | the `%` becomes a multiply-and-shift (`umull`, `lsr`, `msub`), twice per byte |

<!-- src: probe ~/Scratch/docs-split.noindex/probes/opt-toolkit-b/plain/plain.swift, plain.s (loop bodies counted from the disassembly; Xcode 27.3 Swift 6.4.4, -O) -->

Three things are wrong with them, and none is a mistake in the code:

- **One byte per step.** Each step needs the previous step's result: XOR, mask, load, XOR, once for every byte. A
  processor that can start many instructions in the same cycle has none to start, because each waits for the one before.
  Such a sequence is a **dependency chain**, and it returns throughout this section.
- **Work for every byte that could wait.** Adler-32 needs the remainder modulo 65,521 only before a sum could overflow.
  zlib's version adds up to 5,552 bytes before it takes one. Doing the same in Swift brings the inner loop to 5
  instructions a byte, which is still a byte at a time.
- **The processor has better instructions.** A carry-less multiply (explained below) works on 8 bytes of a CRC at once,
  and a dot-product instruction computes Adler-32's sums for 16 bytes. The compiler does not turn these loops into
  either.

The table loop pays twice more. The compiler cannot see that an index masked to 8 bits is always inside the table, so a
bounds check stays. And `crcTable` is a lazy global, created at its first use, so every call first asks whether that has
happened ([FOUNDATIONS.md, section 4.5](FOUNDATIONS.md#45-lazy-globals-swift_once)).

The loops below take 0.28 instructions a byte for CRC-32 (54 for 192 bytes) and 0.2 for Adler-32 (13 for 64 bytes): 32
times fewer than the table loop, and 54 times fewer than the one with `%`. That is where their speed comes from, and the
rest of this section is how they are built.

#### CRC-32: three implementations

A **CRC** is the remainder of dividing the data, viewed as a polynomial over bits, by a fixed polynomial. Each bit is a
coefficient, and addition is XOR, so there are no carries. The CRC-32 of zip, gzip, and PNG divides by `x³² + x²⁶ + … +
1` (`0x04C11DB7`, or `0xEDB88320` with the bits reversed, which is the constant in the loops above). Two facts about
this arithmetic drive every fast implementation:

1. **Linearity.** The CRC of two equal-length messages XORed together is the XOR of their CRCs (apart from the initial
   and final complement). A message can be cut into pieces whose CRCs are computed independently and XORed.
2. **A shift is a multiplication.** A piece that sits `n` bits before the end of the message contributes its remainder
   multiplied by `x^n`, modulo the polynomial. The factor depends only on `n`, so it is a constant you can compute once.

The implementations differ in how they use these. The bitwise loop is the definition. The table loop precomputes eight
steps. **Slicing-by-8** keeps eight tables, the second the CRC of a byte followed by one zero byte, the third followed
by two, and so on, so the contributions of 8 bytes are looked up independently and XORed. A CPU with a **carry-less
multiply** (a multiplication that XORs where the usual one adds; `pmull` on Arm, [FOUNDATIONS.md, section
2.9](FOUNDATIONS.md#29-carry-less-multiply-crc-aes-and-sha-instructions)) can do better by *folding*.
<!-- src: Bytes/OPTIMIZATION.md (old version) §10 "CRC-32: 1.7–2.3x zlib" -->

**Hardware (Apple silicon): folding.** The idea is to cut the stream into twelve interleaved streams that do not wait
for each other. Twelve accumulators of 16 bytes each stand for every twelfth 16-byte block seen so far, and each step
takes 192 bytes, 16 for each accumulator. A **fold** moves an accumulator forward over the 192 bytes between its last
block and the next one it takes, which by the second fact above is a multiplication by a constant, and adds that block:

```
fold(x, data) = x.low × K₁  ⊕  x.high × K₂  ⊕  data        (carry-less products, 64 × 64 → 128 bits)
```

`x.low` and `x.high` are the accumulator's two 64-bit halves. `K₁` and `K₂` are the constants `x^(n+32)` and `x^(n−32)`
modulo the polynomial, bit-reflected, for a distance of `n` bits (the two halves sit 64 bits apart, and the CRC register
is 32 bits wide, which is where the ±32 comes from). Each product is one instruction (`pmull` for the low half, `pmull2`
for the high half), and the three-way XOR is one more (`eor3`). The twelve folds are independent chains, so while one
multiply's result is on its way, the others start. When the data runs out, the twelve accumulators fold into one, now
with a distance of 16 bytes, and the CPU's `crc32x` instruction reduces the last 16 bytes to the 32-bit CRC.
<!-- src: Bytes/Sources/Bytes/CRC32.swift _fold doc comment; Bytes/Sources/Bytes/CarrylessFold.swift `fold` doc comment (the C function `bytes_crc_fold`'s successor); Bytes/Tests/BytesTests/CRC32Tests.swift foldingConstants (the constants are x^(n ± 32) mod P, bit-reflected and shifted left one) -->

<!-- viz: opt-toolkit-b-crc-fold -->
Folding 38 blocks of 16 bytes (608 bytes), step by step:

| Step | What happens | Accumulators hold |
|---|---|---|
| load | `x0 … x11` take blocks 0–11; the CRC register is XORed into the first 4 bytes of `x0` | one block each |
| step 1 | `xi = fold(xi) ⊕ block(12 + i)` for every `i` (24 `pmull`, 12 `eor3`) | blocks `i`, `12 + i` |
| step 2 | the same with blocks 24–35 | blocks `i`, `12 + i`, `24 + i` |
| combine | `x = fold(x0) ⊕ x1`, then `fold(x) ⊕ x2`, … (a 16-byte distance each) | one accumulator |
| tail | each remaining whole block: `x = fold(x) ⊕ block` (blocks 36 and 37) | one accumulator |
| reduce | two `crc32x` instructions turn the 16 bytes into the CRC; the last 0 to 15 input bytes go through `crc32x` and `crc32b` | the register |

One fold from the inside, over the text `Thirty-two bytes, sixteen a row.` (32 bytes, a distance of 16; hexadecimal, the
first byte in the lowest digits):

| Row | Value |
|---|---|
| the accumulator, low and high half (the CRC register is XORed into the first four bytes) | `742D79748D9697AB`, `7365747962206F77` |
| low × K₁ (`1751997D0`), by `pmull` | `0000000061416CA502CD4CD3F38D24F0` |
| high × K₂ (`CCAA009E`), by `pmull2` | `000000002709FA990B3CCE22BBC5547A` |
| the next 16 bytes | `2E776F722061206E656574786973202C` |
| all three XORed, by `eor3`: the new accumulator | `2E776F726629B6526C94F689213B50A6` |
<!-- /viz -->

The real loop is short. It takes 192 bytes from the cursor with one bounds check, then folds 16 of them into each
accumulator:

```swift
// Always inlined: as a call, each load spilled the accumulators (3.5x slower).
@inline(always) func next(_ block: inout BytesReader) -> SIMD16<UInt8> { try! block.load(SIMD16<UInt8>.self) }
…
let fold1536 = Self.fold1536
while reader.remainingByteCount >= 192 {
    block = BytesReader(try! reader.read(byteCount: 192))     // one bounds check; the twelve loads inside need none
    x0 = CarrylessFold.fold(x0, next(&block), fold1536)       // pmull, pmull2, eor3
    x1 = CarrylessFold.fold(x1, next(&block), fold1536)
    …                                                          // x2 … x11
}
```

<!-- src: Bytes/Sources/Bytes/CRC32.swift _fold (the loop, abridged) -->

Swift has no carry-less multiply, so `CarrylessFold.fold` calls three C functions of one instruction each. They are
`static inline`, which puts the instruction itself into the loop, without a call. Everything around them is Swift.
Compiled with Xcode 27.3's Swift 6.4.4, one round of the loop is **54 instructions for 192 bytes**: 12 `pmull`, 12
`pmull2`, 12 `eor3`, 6 `ldp` (each loads two blocks), and 12 that move the pointer, count, and check that 192 bytes are
left.
<!-- src: probe ~/Scratch/docs-split.noindex/probes/opt-toolkit-b/crc32-fold.s (CRC32._fold, release build of the Bytes sources, Xcode 27.3 Swift 6.4.4, main loop 0x4a1e8–0x4a2bc); the wrappers: bytes_crc_pmull_low, bytes_crc_pmull_high, bytes_crc_eor3 in CBytesCRC -->

**How much faster could it be?** Hardly. Every 16 bytes need at least three vector operations, so a round needs 36. The
core has four vector pipes (the units that execute vector instructions), which makes at least 9 cycles for 192 bytes, or
21.3 bytes a cycle. The loop reaches 98% of that: 1 MB takes 50,400 cycles, 20.8 bytes in each, level with libdeflate
(50,300), a C library known for its speed, which has twelve accumulators too. Their number matters. With eight, and 128
bytes a round, the limit on paper is the same, but the loop reaches only 90% of it. On an M1 Max, where we ran both,
1 MB took 18.17 µs with eight and 16.04 with twelve.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27, later: … CRC-32 with 12 lanes (M1 Max)" (18.17 → 16.04 and 16.33 µs, −11%; baselines crc-old-1, crc-new-{1,2}); "CRC-32's `pmull` fold, looked at and not changed" (the 24-operation, 6-cycle bound, 86 GB/s at 4.02 GHz; 90%; 2026-11-27 note: 12 accumulators, 90% to about 98%); Bytes/Sources/Bytes/CRC32.swift _fold comment (8 accumulators: 90% of the bound, 61 GB/s; libdeflate's 12: 98%) --> <!-- src: the M3 Ultra's cycles: BytesCompression/RESULTS.md "2026-12-31, night", raw rows "CRC-32 1 MB" Bytes 50,431 and libdeflate 50,303 cycles for 1,048,576 bytes -->

A wrong digit in a folding constant looks like any other 64-bit number, so a test computes the constants from their
definition, `x^(n ± 32)` modulo the polynomial.

**Short inputs** need a smaller shape, because joining twelve accumulators at the end costs more than it saves. From 64
to 255 bytes, four accumulators fold 64 bytes a round, and the processor's own CRC instructions take what is left.
Below 64 bytes they do everything: `crc32x` takes 8 bytes at a time, and each has to wait 3 cycles for the one before.

The usual advice for lengths in between is to run three such `crc32x` chains side by side and to merge them with
`pmull`. On an M3 Ultra that loses to the fold at every length from 64 bytes, because the CRC instructions share one
unit, while the folds spread over four vector pipes. Against a single chain, folding takes 26% less time at 64 bytes and
72% less at 255, with 7.7% and 25% fewer instructions.
<!-- src: Bytes/Sources/Bytes/CRC32.swift foldThreshold, shortFoldThreshold, _foldShort; Bytes/Benchmarks/RESULTS.md "2026-12-20: small CRC-32…" #3 (512 Ki checksums per row: 64 B 4.37 → 3.23 ns, 255 B 17.7 → 4.95 ns) -->

For long inputs, one thread reads 78–81 GB/s from 256 KB to 32 MB, and 75 at 16 KB. Against zlib's `crc32_z` it takes
half the time at 1 MB (13.1 µs against 25.9) and 0.62 of it at 64 bytes (150 µs against 243 for 16 K inputs).
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/checksums.tsv (16 KB 74.9, 256 KB 79.3, 1 MB 80.5, 4 MB 81.0, 32 MB 78.1 GB/s); BytesCompression/RESULTS.md "2026-12-31, night", raw rows "CRC-32 1 MB" (13.127, zlib 25.919 µs) and "CRC-32 64 B (×16 K)" (150.27, zlib 243.20 µs) -->

One line of the listing decides all of this: `@inline(always)` on the helper that loads 16 bytes. Without it the helper
is a call, and around every call the compiler has to save the accumulators to the stack and load them back (a
**spill**). The loop is then **3.5x slower than zlib**. Twelve live 128-bit values and the constants take a large share
of the 32 vector registers, so there is no room for anything else between them ([FOUNDATIONS.md, section
1.3](FOUNDATIONS.md#13-registers-and-the-register-file)).
<!-- src: Bytes/Benchmarks/RESULTS.md same section ("First version 3.5x slower than zlib") -->

**Tables (other CPUs, and the `Portable` builds).** A processor without a carry-less multiply still has slicing-by-8,
and that is one dependency chain again: each word's eight lookups wait for the previous word's. Making each step
cheaper does not help. We halved the loop's instructions (336 M to 180 M), and it ran no faster on long inputs, because
the time went into waiting. More *chains* help. zlib's **braided** CRC runs five independent CRCs over interleaved
8-byte words. Each jumps 40 bytes a step, through tables that treat the other four words as zeros, and the five are
joined at the end, which works because a CRC is linear. At 256 KB that is 3.6 times as fast (3.8 ms for 32 MB instead of
14, or 8.7 GB/s). What limits it now is how many of its table loads the core can start: 45 of the loop's 126
instructions for 40 bytes. It is still nine times slower than folding.
<!-- src: Bytes/Benchmarks/RESULTS.md "Group operations …" table and "2026-11-12: fast portable builds" (braided CRC; the 14 ms is that dated before); "2026-11-20, M3 Ultra" (baseline m3-final): BytesBenchmarks row "CRC-32 tables, 256 KB" 3,846,143 ns for 32 MiB (8.72 GB/s) against "CRC-32 checksum(_:), 256 KB" 465,407 ns (8.27x); Bytes/Sources/Bytes/CRC32.swift _tableUpdate doc comment -->

The core of the braided loop is five independent lookups per 40 bytes; each `braid(…)` is eight table reads XORed in a
tree, and `crc0 … crc4` do not depend on one another:

```swift
for block in 0..<(blocks &- 1) {
    let first = block &* 5
    crc0 = UInt64(unsafe braid(crc0 ^ word(first)))          // five chains, 8 bytes each
    crc1 = UInt64(unsafe braid(crc1 ^ word(first &+ 1)))
    crc2 = UInt64(unsafe braid(crc2 ^ word(first &+ 2)))
    crc3 = UInt64(unsafe braid(crc3 ^ word(first &+ 3)))
    crc4 = UInt64(unsafe braid(crc4 ^ word(first &+ 4)))
}
// The last block: each braid's register joins the combined one where its next word starts.
```

<!-- src: Bytes/Sources/Bytes/CRC32.swift _tableUpdate (the braided loop, abridged) -->

Two things about such table loops are worth knowing, whatever they compute.

**The bounds checks may not go away.** Every index here is a byte and every table has 256 entries, so no lookup can
miss. As spans of 256 entries, the checks vanished in one of our loops and stayed in the other. Stating the counts in a
`precondition` fixed that one, and made the main loop spill and check again: from 126 to 293 instructions for 40 bytes.
So this loop reads its tables through pointers, and a comment beside them says why that is safe.
<!-- src: Bytes/Sources/Bytes/CRC32.swift `_Tables` doc comment; Bytes/Benchmarks/RESULTS.md "2026-11-12: fast portable builds" -->

**A constant can cost more than a variable.** Tables written as literals need no check for their first use. But their
addresses are then constants, and the compiler computed each of the eight again inside the loop instead of keeping it in
a register, which cost 64-byte checksums 10.7% more instructions. Passing the address as a parameter to a function that
is not inlined hides that it is a constant. With that, the literal tables save 3.3%.
<!-- src: AGENTS.md Lessons "A table that becomes a compile-time constant can make LLVM rematerialize its address in the loop"; Bytes/Sources/Bytes/CRC32.swift `_tableUpdate` comment; Bytes/Benchmarks/RESULTS.md "Cleanup and improvements (2026-11-19)" table (CRC-32 tables, 64 B: 150 M → 145 M) -->

#### Adler-32: `udot`

Adler-32 is two sums modulo 65,521. The first, `a`, is one plus the sum of the bytes. The second, `b`, adds up the
values that `a` takes along the way. A loop that follows this definition is a dependency chain: each byte needs the `a`
of the byte before.

Written out, the chain disappears. For `n` bytes `d₁ … dₙ`, `a = 1 + Σ dᵢ`, and `b = n + Σ (n − i + 1)·dᵢ`: the first
byte counts `n` times in `b`, the last one once. Each sum is a **dot product**, a sum of products of two lists: `a` of
the bytes and a list of ones, `b` of the bytes and a list of weights that count down. A dot product can be added up in
any order, so it can be split among vector lanes.
<!-- src: Bytes/Sources/Bytes/Adler32.swift doc comment -->

Arm has an instruction for that. `udot` multiplies 16 bytes by 16 others and adds the products, four to each 32-bit lane
of its result. Against a vector of ones it gives the sum of the bytes, and eight of them against `128, 127, …, 1` give
the weighted sum of 128 bytes. Swift's SIMD types have no operation for it, so, like `pmull`, it is reached
through a C function of one instruction, and the loop is Swift.
<!-- src: Bytes/Sources/CBytesCRC/include/CBytesCRC.h bytes_crc_udot; Bytes/Sources/Bytes/Adler32.swift _updateDotProduct; Bytes/Benchmarks/RESULTS.md "2026-11-20, Adler-32: past `udot`'s latency" -->

<!-- viz: opt-toolkit-b-adler-udot -->
One `udot` over 16 bytes, lane by lane (`udot v.4s, data.16b, weights.16b`): lane *i* of the result is the sum of
`data[4i + j] × weights[4i + j]` for `j = 0…3`.

| Lane | Bytes | Against ones (the byte sum) | Against `128 … 113` (the weighted sum) |
|---|---|---|---|
| 0 | `d0 … d3` | `d0 + d1 + d2 + d3` | `128·d0 + 127·d1 + 126·d2 + 125·d3` |
| 1 | `d4 … d7` | `d4 + … + d7` | `124·d4 + … + 121·d7` |
| 2 | `d8 … d11` | `d8 + … + d11` | `120·d8 + … + 117·d11` |
| 3 | `d12 … d15` | `d12 + … + d15` | `116·d12 + … + 113·d15` |

With the bytes 72, 101, 108, 108, 111, 44, 32, 87, 111, 114, 108, 100, 33, 10, 0, 255, the four byte sums are 389, 274,
433, and 298, and the four weighted sums 49,151, 33,607, 51,330, and 33,793.
<!-- /viz -->

**The first loop that comes to mind** takes 64 bytes a round, with four accumulators for each of the two sums. The
weights count down only within a round, so for each round `b` also needs the sum of all bytes before it, and the loop
adds those up in `prefix`. That makes 16 instructions for 64 bytes: 8 `udot.4s`, 4 `add.4s`, 2 `ldp`, and the two that
count and branch. Two things hold it at 3 cycles a round. A `udot` takes 3 cycles, and each accumulator needs its last
result before its next one. And the 12 vector operations fill the four vector pipes for 3 cycles. At 4.02 GHz that makes
86 GB/s at best, of which the loop reaches 76 at 1 MB.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-19, M1 Max experiments: Adler-32 with UDOT" (and its 2026-11-20 correction); "2026-11-20, Adler-32: past `udot`'s latency" (the two bounds; 76 GB/s before); Tools/probes/results/M3-Ultra-2026-11-29/insn.tsv (udot latency 3.04 cycles, 4 a cycle with 16 chains; 3.01 and 4.00 on 11-20) -->

More accumulators are the usual remedy for a chain, and here they gain only 3% (78.2 GB/s): with twice as many, the adds
for `prefix` double too, and the pipes stay full. **The loop we use** has fewer operations instead. It takes 128 bytes a
round. The round's byte sum is a chain of eight `udot`s that starts from zero, so it needs nothing from the round
before, and the core can begin the next round while it is still running. Two adds are all that carries over. The
weighted sum has eight accumulators with one `udot` each. A round is 19 vector operations and 26 instructions, or 13 for
64 bytes where the first loop has 16.

The sums are 32 bits wide, so they must be reduced modulo 65,521 before they overflow. In the worst case, every byte
255, they can take 513 rounds. The loop reduces every 512, which is 64 KiB, and a test with such bytes fails as soon as
the limit is set one past what fits.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, Adler-32: past `udot`'s latency" (16 accumulators 24 operations, 78.2 vs 76.0 GB/s; 19 vector operations, 26 instructions per 128 B; 512 steps per reduction; `prefix`'s lanes reach 32,640 · m(m − 1)/2, below 2^32 for m ≤ 513; 514 failed); Tools/loops --body on Adler32.checksum (26-instruction loop) -->

In the listing, look at where each chain starts: `step` at `zero` in every round, `weighted0` at its value from the
round before.

```swift
for _ in 0..<steps {
    let data0 = unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
    …                                                          // data1 … data7: offsets 16 … 112
    prefix &+= sum                                             // the byte sum of the steps before this one
    var step = bytes_crc_udot(zero, data0, ones)               // this step's byte sum, from zero: a chain of 8 udots
    step = bytes_crc_udot(step, data1, ones)
    …                                                          // data2 … data7
    sum &+= step
    weighted0 = bytes_crc_udot(weighted0, data0, weights0)     // eight independent chains, weights 128 … 1
    …                                                          // weighted1 … weighted7
    offset &+= 128
}
// per chunk:  b += n·a + (prefix.sum << 7) + weighted.sum;  a += sum   (modulo 65,521)
```

<!-- src: Bytes/Sources/Bytes/Adler32.swift _updateDotProduct (the loop and its epilogue, abridged) -->

`Adler32.checksum(_:continuing:)` runs this loop over the whole 64-byte blocks, then one over 32 bytes in Swift's own
SIMD types, then the last bytes one at a time. On other processors the 32-byte loop does it all.
<!-- src: Bytes/Sources/Bytes/Adler32.swift checksum(_:continuing:) and the `#if HardwareCRC` around `_updateDotProduct`; Bytes/Benchmarks/RESULTS.md "2026-11-20, Adler-32: past `udot`'s latency" ("The `Portable` and `portable-no-c` builds still build (the kernel is `HardwareCRC` only)") -->

Measured in turn in one process on an M3 Ultra, the 128-byte round reaches 100.9 GB/s at 1 MB where the 64-byte one
reaches 76.0, and 13.4 against 10.1 on inputs of 64 bytes. Against the C libraries, 1 MB takes 11.1 µs (libdeflate:
15.0, zlib: 50.0), and 16 K inputs of 64 bytes take 78 µs (zlib: 154). One thread reads 99 GB/s at 1 MB, and still 94–97
from 4 MB to 32 MB.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, Adler-32: past `udot`'s latency" (A/B table); "2026-11-20, M3 Ultra" (baseline m3-final): CompressionBenchmarks rows "Adler-32 1 MB: Bytes" 11,047 ns / 215,167 instructions, ": libdeflate" 15,047 / 305,663, ": zlib" 49,887 / 527,359, "Adler-32 64 B (×16 K): Bytes" 78,463 ns / 1,263,615; Tools/probes/results/M3-Ultra-2026-11-29/checksums.tsv (Adler32 1 MB 106.3, 4 MB 102.1, 8 MB 103.3, 32 MB 102.5 GB/s; 11-20: 101.2, 99.4, 98.7, 99.5) --> <!-- src: BytesCompression/RESULTS.md "2026-12-31, night", raw rows "Adler-32 1 MB" and "Adler-32 64 B (×16 K)"; Tools/probes/results/M3-Ultra-2026-12-30/checksums.tsv, column Adler32_GBs -->

In instructions, 1 MB takes 555 K without `udot`, 271 K with the 64-byte round, and 215 K with the 128-byte one.
<!-- src: Bytes/Benchmarks/RESULTS.md "Cleanup and improvements (2026-11-19)" ("Adler-32 (its −25 to −51% against speed-after is the M1 Max work …)"); "2026-11-20, Adler-32" benchmarks paragraph (272 K → 215 K, −21.0%; 1,755 K → 1,264 K, −28.0%) -->

<!-- viz: opt-toolkit-b-checksum-bars -->
The numbers of this section, as bars (each chart has its own scale; one core of an M3 Ultra):

| Chart | Row | Value |
|---|---|---|
| CRC-32, 1 MB, µs | Bytes / libdeflate / zlib | 13.1 / 13.1 / 25.9 |
| CRC-32, 64 B × 16 K inputs, µs | Bytes / zlib | 150 / 243 |
| CRC-32, 256 KB × 128, µs | folded (`pmull`) / braided tables | 423 / 3,850 |
| Adler-32, 1 MB, µs | Bytes / libdeflate / zlib | 11.1 / 15.0 / 50.0 |
| Adler-32, 1 MB, K instructions | Bytes / libdeflate / zlib | 216 / 306 / 528 |
| Adler-32, 64 B × 16 K inputs, µs | Bytes / zlib | 78.3 / 154 |
| Adler-32 kernel, GB/s, 64-byte → 128-byte steps | 64 B, 1 KB, 16 KB, 1 MB | 10.1 → 13.4, 70.4 → 82.9, 76.5 → 105.7, 76.0 → 100.9 |
<!-- /viz -->
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night", raw rows (CRC-32 and Adler-32); Bytes baseline bc-se525-after (M3 Ultra, 2026-12-21), "CRC-32 checksum(_:), 256 KB" 422.9 and "CRC-32 tables, 256 KB" 3,850 µs; the kernel rows from "2026-11-20, Adler-32: past `udot`'s latency" -->

Folding and `udot` put both checksums level with the fastest C library or past it, and the tables show what a processor
without those instructions pays: nine times the time.

#### CRC-64 and XXH64 (in `BytesCompression`)

Once folding works for one CRC, the others need only different constants. `CRC64`, the checksum of `.xz` files, lives in
`BytesCompression` beside the format that needs it. From 128 bytes up it folds 64 bytes a round with four accumulators:
24–41 GB/s, against 2.2 for a table. Bytes offers that loop as `CRCFold`, and bzip2's CRC and the CRC-16 of old archives
run on it too.
<!-- src: AGENTS.md Lessons "CRC-64 by pmull folding: 24–41 GB/s against a table's 2.2"; BytesCompression/Sources/BytesCompression/CRC64.swift doc comment; CRCFold.swift; BytesCompression/RESULTS.md -->

That last one, `CRC16ARC`, checks files in ARC, LHA, and StuffIt archives. Those archives are small, but a byte at a
time the checksum runs at about 400 MB/s, which is slower than LHA's decoder produces the bytes it checks. Folded from
64 bytes up, and with tables below that, it no longer matters:

| CRC-16/ARC, M3 Ultra | Instructions | Time | GB/s |
|---|---|---|---|
| 256 KB × 128 | 9.46 M | 0.79 ms | 42 |
| 1 KB × 32 K | 14 M | 0.61 ms | 55 |
| 64 B × 512 K | 72 M | 2.8 ms | 12 |

Builds without the folded form read 16 bytes per step from tables, 4.0 GB/s at 256 KB against 2.8 for 8 bytes per step.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-22: CRC-16/ARC folded, code pages 932 and 1252" (under load) --> <!-- src: Bytes/Sources/Bytes/CarrylessFold.swift, CRCFold.swift, CRC16ARC.swift doc comments -->

**XXH64** (`XXHash64` in `BytesCompression`), which Zstandard uses to check its content, needs no special instruction.
Four 64-bit accumulators take 32 bytes a round, and each does a multiply, an add, a rotation, and another multiply. They
don't wait for each other, so the independent chains are part of the hash's design. Its main loop in plain Swift:

```swift
let (prime1, prime2): (UInt64, UInt64) = (0x9E37_79B1_85EB_CA87, 0xC2B2_AE3D_27D4_EB4F)

func round(_ accumulator: UInt64, _ input: UInt64) -> UInt64 {
    let sum = accumulator &+ input &* prime2
    return (sum << 31 | sum >> 33) &* prime1                  // rotate left by 31
}

func stripes(_ bytes: UnsafeRawBufferPointer, lanes: inout (UInt64, UInt64, UInt64, UInt64)) {
    var offset = 0
    while offset + 32 <= bytes.count {                        // one stripe: four little-endian words
        lanes.0 = round(lanes.0, UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)))
        lanes.1 = round(lanes.1, UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self)))
        lanes.2 = round(lanes.2, UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 16, as: UInt64.self)))
        lanes.3 = round(lanes.3, UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 24, as: UInt64.self)))
        offset += 32
    }
}
```

<!-- src: BytesCompression/Sources/BytesCompression/XXHash64.swift prime1, prime2, round(_:_:), rounds(_:_:) (the plain form is the same arithmetic with unaligned loads) -->

What the library changes is the safety. In a release build those loads are unchecked, and only the loop's condition
keeps them inside the buffer. The library reads each 32 bytes as one element of a span of blocks (`bytes.chunks(of:
InlineArray<32, UInt8>.self)`), so the length is checked once a call, the loop has no check, and there is no offset to
get wrong. Hashing a whole input in one call also skips the state that a hash in pieces has to keep, which saves 35.5%
of the instructions at 64 bytes.
<!-- src: BytesCompression/Sources/BytesCompression/XXHash64.swift doc comment; Bytes/Benchmarks/RESULTS.md "Cleanup and improvements (2026-11-19)" (XXH64 64 B −35.5%) -->
### 9. Buffers and moving bytes

A program that receives data in pieces needs a place where they come together: a unit may begin in one piece and end in
the next. Moving bytes around in such a buffer is pure overhead, so the fewer moves, the better, and the ones that
remain should be a plain memory copy.

Swift 6.4 makes even that copy awkward. The safe views of memory ([section 1](#1-borrowed-memory-spans-and-inlinearray))
are `RawSpan` to read from, `MutableRawSpan` to change, and `OutputRawSpan` to append to. The standard library has no
copy from the first into either of the others, and no way to reach the free room of the last. So every codec and every
socket buffer ends up with its own `withUnsafeMutableBytes` and `copyMemory`. Bytes' helpers do it once, and check.
<!-- src: Bytes/Sources/Bytes/Buffers.swift header comment -->

#### Copying without the API

The plain way to copy a span's bytes into the end of an array, or to move bytes inside a buffer, is a closure with a raw
pointer in it:

```swift
func plainAppend(_ source: RawSpan, to destination: inout [UInt8]) {
    source.withUnsafeBytes { buffer in
        destination.append(contentsOf: buffer)
    }
}

// Into a fixed buffer, by offset: every caller writes its own precondition, or none.
func plainCopy(_ source: UnsafeRawBufferPointer, into destination: UnsafeMutableRawBufferPointer, at offset: Int) {
    destination.baseAddress!.advanced(by: offset).copyMemory(from: source.baseAddress!, byteCount: source.count)
}
```

The first is fine. The second is the shape that codecs, encrypted records, pipelines, and sockets all need: a raw
pointer, an offset, and a count, where only the caller knows that the copy fits. The helpers below state that once, as a
`precondition`, keep the `unsafe` in one place, and cost the same instructions as the hand-written form.

| API | What it does |
|---|---|
| `MutableRawSpan.copyBytes(from:toByteOffset:)` | copy a `RawSpan` in at an offset; up to 64 bytes inline, longer `memmove` |
| `copyBytes(within:toByteOffset:)` | copy within the span; ranges may overlap (moving unread bytes to a buffer's front) |
| `OutputRawSpan.append(copying:)` | append a span's bytes to an output span |
| `OutputRawSpan.withFreeCapacity(byteCount:_:)` | a `MutableRawSpan` over the free capacity; the closure reports how many bytes it wrote at its start |
| `withOutputRawSpan(overwritingFrom:_:)` on `[UInt8]`, `MutableSpan<UInt8>`, `MutableRawSpan` | an empty output span over existing bytes; what it appends overwrites them |
| `[UInt8].append(writingUpTo:_:)` | appends what the closure writes to an output span over new capacity, which grows geometrically; nothing zeroed or copied |
| `[UInt8](copying:)`, `append(copying:)` | a copy of a span into an array |
| `[UInt8](alignedByteCapacity:writing:)`, `String(utf8Capacity:writing:)` | build an array or string with a writer ([section 3](#3-cursors-bytesreader-byteswriter-and-their-modes)) |

<!-- src: Bytes/Sources/Bytes/Buffers.swift; Bytes/Sources/Bytes/BytesReader.swift [UInt8].init(copying:); Bytes/Sources/Bytes/BytesWriter.swift builders; Bytes/Benchmarks/RESULTS.md "2026-11-25: Growing `ByteBuffer`, checked `RawStorage`, text helpers" (`[UInt8].append(writingUpTo:_:)`) -->

A copy checks that the source fits, then moves up to 64 bytes with loads and stores in place, which is cheapest for the
small copies that codecs make, and more with `memmove`. A copy within one span always uses `memmove`, which allows the
two ranges to overlap.

`withFreeCapacity` is for code that doesn't append in order, such as a decoder that writes at offsets of its own. The
closure gets a span over the output's free bytes. They are uninitialized, so it has to write them before it reads them.
At its end it reports how many bytes it wrote from the start, and exactly those count as part of the output:
<!-- src: Bytes/Sources/Bytes/Buffers.swift copyBytes, withFreeCapacity doc comments and bodies -->

```swift
// Sketch: a decoder writing at its own offsets into an output span's free capacity
// (`stream.run` stands for the decoder's internal loop, as in DeflateDecoder.decompressAll).
let consumed = try output.withFreeCapacity { span, written throws(BytesError) in
    let result = try stream.run(input, into: &span, at: 0)
    written = result.end                    // the bytes initialized, counted afterwards
    return result.consumed
}
```

<!-- src: Bytes/Sources/Bytes/Buffers.swift withFreeCapacity doc comment; BytesCompression/Sources/BytesCompression/DeflateDecoder.swift decompressAll -->

We moved the codecs, the encrypted records, and the pipelines from hand-written copies to these helpers, and no
instruction count changed. In the codecs, 26 places still touch raw memory where 66 did, most of them in parallel code
that hands pointers to worker threads.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-16, buffer and copy API: no change in instructions" (every row unchanged; counts table: BytesCompression 66 to 26, BytesCrypto 10 to 2, Pipeline 5 to 0) -->

They also keep a closure's error type. A Swift function can say which type it throws (`throws(BytesError)`), and then an
error is returned like a value, without an allocation. `Array.withUnsafeMutableBytes` forgets that type, and when it is
given such a closure, Swift 6.4.2 compiles the call wrongly: the error that arrives is not the one that was thrown
([swiftlang/swift#90291](https://github.com/swiftlang/swift/issues/90291)). `withOutputRawSpan` has neither problem.
<!-- src: Bytes/Sources/Bytes/Buffers.swift [UInt8].withOutputRawSpan doc comment; AGENTS.md Lessons "Never pass a throws(E) closure to an untyped generic rethrows API" -->

**Two mistakes that compile.** `[1, 2, 3].span.bytes` is 24 bytes long, not 3, because the literal is an array of `Int`:
give it the type `[UInt8]`. And `Array(wire.prefix(send(into: &wire)))` reads `wire` *before* `send` has filled it, so
`prefix` sees the old, empty array: put the result of `send` into a variable first.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-16, buffer and copy API" Ergonomics; AGENTS.md Lessons "a.f(g(&a)) reads a before g mutates it"; probe ~/Scratch/docs-split.noindex/probes/opt-toolkit-b/pkg/Sources/Probe/Buffers.swift (the first run failed its precondition on the `[Int]` literal) -->

#### `ByteBuffer`: fill at the end, drain from the front

A **`ByteBuffer`** holds bytes waiting between a producer and a consumer, such as a socket's received bytes waiting to
be parsed, or a pipeline stage's output waiting for the next stage. It fills at its end through an output span and
drains from its front:

```swift
var received = ByteBuffer(capacity: 256 << 10)
while try await received.receive({ output throws(IOError) in try await connection.read(into: &output) }) > 0 {
    received.consume(try parser.parse(received.unread))     // a partial unit at the end stays unread
}
```

<!-- src: Bytes/Sources/Bytes/Buffers.swift ByteBuffer doc comment -->

**Without it**, a receive buffer is an array, a pair of offsets, and a move after each parse. This is correct code:

```swift
struct PlainReceiveBuffer {
    var storage = [UInt8](repeating: 0, count: 256 << 10)
    var start = 0                                              // the unread bytes are start ..< end
    var end = 0

    mutating func receive(_ read: (UnsafeMutableRawBufferPointer) -> Int) -> Int {
        let count = storage.withUnsafeMutableBytes { read(UnsafeMutableRawBufferPointer(rebasing: $0[end...])) }
        end += count
        return count
    }

    mutating func consume(_ count: Int) {
        start += count
        storage.withUnsafeMutableBytes { buffer in             // move the partial unit to the front, every time
            buffer.baseAddress!.copyMemory(from: buffer.baseAddress! + start, byteCount: end - start)
        }
        end -= start
        start = 0
    }
}
```

It has three problems. It moves the unread bytes after *every* piece, whether or not anyone needs the room. The read
cannot wait: the pointer is good only until the closure of `withUnsafeMutableBytes` returns, so a task that wants to
give up its thread until data arrives (`await`) can't do it here. And nothing stops a caller from passing `consume` more
than is unread, or from reading `storage` past `end`. A `ByteBuffer` moves bytes only when it must, lets the read wait
in the middle, and checks.

**The algorithm.** The unread bytes are `start ..< end` in one allocation. A fill appends at `end`. A consume advances
`start`, and when it reaches `end` both reset to 0, so a buffer that empties never moves anything. Before a fill, if
fewer than `compactionThreshold` bytes are free after `end`, the unread bytes are moved to the front (**compacted**) and
the free room becomes everything after them.

<!-- viz: opt-toolkit-b-bytebuffer -->
A 16-byte buffer (compaction threshold 8, so a fill compacts when fewer than 8 bytes are free at the end), receiving
pieces and parsing units of 5 bytes:

| Step | `start` | `end` | Unread | What happened |
|---|---|---|---|---|
| empty | 0 | 0 | 0 | |
| fill 12 | 0 | 12 | 12 | 16 free at the end: no move |
| consume 10 | 10 | 12 | 2 | two whole units parsed; 2 bytes of a third stay unread |
| fill 9 | 0 | 11 | 11 | 4 free < 8: compact (2 bytes to the front), then 9 arrive |
| consume 10 | 10 | 11 | 1 | |
| fill 4 | 0 | 5 | 5 | 5 free < 8: compact (1 byte), then 4 arrive |
| consume 5 | 0 | 0 | 0 | `start` reached `end`: both reset, nothing to move |
<!-- /viz -->

**When to move.** The threshold is half the capacity unless you set another (`ByteBuffer(capacity:compactingBelow:)`).
Waiting that long saves a little: a receive loop that decrypts and decompresses what it gets takes 27 M instructions if
it moves the partial unit after every piece, and 26 M if it moves it only when less than half the buffer is free.
<!-- src: Bytes/Sources/Bytes/Buffers.swift consume, fill, append(copying:); Bytes/Benchmarks/RESULTS.md "2026-11-16, buffer and copy API" (Unprotect, Brotli + TLS: 27 M → 26 M, −3.7%) -->

**Why a read can wait inside it.** The buffer is one allocation that stays where it is. Only `reserveCapacity(_:)`
replaces it, and that can't be called during a fill, because the fill has the buffer `inout` for the whole call. So a
pointer into it stays good while a task waits for its socket, which no pointer into an `Array` does. The form of `fill`
for such reads is `receive` ([section 11](#11-async-bytesasync)).
<!-- src: Bytes/Sources/Bytes/Buffers.swift ByteBuffer doc comment, init, reserveCapacity; Bytes/Sources/BytesAsync/Buffers.swift receive -->

**What it can't do** is hold a unit larger than itself. TLS, for instance, which encrypts connections, sends records of
up to 16 KB, and a 4 KB buffer stops the program rather than wait forever for the rest of one. That is why pipeline
stages declare how large their units are ([section
10](#10-pipelines-bytetransform-pipeline-and-why-composition-costs-nothing)).
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-16, buffer and copy API" ("A 4 KB receive buffer with TLS records (16 KB) traps") -->

**Who owns it.** A `ByteBuffer` is not copyable (`~Copyable`), so its memory has one owner at a time, and that owner may
hand it to another thread ([Part III, "`Sendable` and `sending`"](#14-sendable-and-sending)). Inside a class this has a
catch: reading `unread` from a property borrows the property only for a moment. Pass the buffer `inout` to a static
function, and the function can work on its bytes for as long as it runs.
<!-- src: Bytes/Sources/Bytes/Buffers.swift; Bytes/Benchmarks/RESULTS.md same section Ergonomics -->

#### `LentBytes`: spans for other threads

To checksum a large buffer on eight cores, eight threads have to read the same memory. A span can't take them there. The
compiler guarantees that a span never outlives the memory it looks at, and it can't know how long another thread runs,
so a closure for another thread may not capture one.

The usual way out is a struct around an `UnsafeRawBufferPointer`, marked `@unchecked Sendable`: "I promise this may
cross threads". That compiles, and nothing ties the pointer's life to anything: a task that outlives the call reads
freed memory. `LentBytes` is the same struct, but only functions with a closure make one, and they state the one rule
that makes it safe: *the work that uses the pointer must finish before the closure returns.* Here are the eight
checksums, joined with `CRC32.combine` ([section 8](#8-checksums-crc32-adler32-crc64-xxhash64-runningchecksum)). The
result equals the checksum of the whole:

```swift
func parallelCRC(_ input: RawSpan) -> UInt32 {
    input.withLentBytes { bytes in                                         // bytes: LentBytes (@unchecked Sendable)
        let pieces = Mutex([UInt32](repeating: 0, count: 8))
        let size = (bytes.buffer.count + 7) / 8
        DispatchQueue.concurrentPerform(iterations: 8) { lane in
            let start = min(lane * size, bytes.buffer.count)
            let end = min(start + size, bytes.buffer.count)
            let piece = unsafe bytes.span.extracting(start..<end)           // this lane's part
            let sum = CRC32.checksum(piece)
            pieces.withLock { $0[lane] = sum }
        }
        return pieces.withLock { sums in                                    // concurrentPerform has returned: every lane is done
            var total: UInt32 = 0
            for lane in 0..<8 {
                let start = min(lane * size, bytes.buffer.count)
                let end = min(start + size, bytes.buffer.count)
                total = CRC32.combine(total, sums[lane], secondLength: end - start)
            }
            return total
        }
    }
}
```

<!-- src: Bytes/Sources/Bytes/Lending.swift header comment (adapted: the lanes' bodies and the join written out; compiled by the probe ~/Scratch/docs-split.noindex/probes/opt-toolkit-b/pkg/Sources/Probe/main.swift parallelCRC) -->

There are three ways to lend. `RawSpan.withLentBytes(_:)` lends input to read. `OutputRawSpan.withLentFreeCapacity(_:)`
lends room to write into, and counts as written only as much as the closure reports. `MutableRawSpan.withLentBytes(_:)`
lends memory that several threads read and change in place, each byte by one thread at a time. What they lend is marked
`@unsafe`, because the compiler can't check the rule. For work that tasks do, `BytesAsync` has
`withLentBytesAsync(_:)` and `withLentFreeCapacityAsync(_:)`, where the `await` is what makes sure the work has
finished.
<!-- src: Bytes/Sources/Bytes/Lending.swift; Bytes/Sources/BytesAsync/Lending.swift (header comment on the names); Bytes/Benchmarks/RESULTS.md "2026-11-25: Growing ByteBuffer, checked RawStorage, text helpers, CancellableError" (withLentBytesAsync/withLentFreeCapacityAsync) -->

The third form fits jobs in which threads work side by side in one piece of memory. Encrypting a stream as TLS records
is one: each thread seals its records straight into their places in the output. Lending costs nothing over the
hand-written struct: sealing 4 MB on 1, 4, and 8 threads runs the same number of instructions either way.
<!-- src: Bytes/Sources/BytesCrypto/TLSRecord.swift lines 593–594 (`input.withLentBytes`, `output.withLentBytes`; the old `ParallelRecords`, `git show 10c3fda:Bytes/Sources/BytesCrypto/TLSRecord.swift` line 617); Bytes/Sources/BytesCrypto/Scrypt.swift (uses `scratch.withLentBytes`; the old `ScryptMemory` struct, `git show 10c3fda:Bytes/Sources/BytesCrypto/Scrypt.swift`); Bytes/Benchmarks/RESULTS.md "The second cleanup pass (2026-11-22, late, M1 Max; …)" bullet "LentMutableSpan and MutableRawSpan.withLentBytes" and the paragraph "Lending and dedups (lend-old → lend-new)": "TLS seal 4 MB, both ciphers, 1/4/8 lanes: 13 M and 36–37 M; scrypt N=2^14: 194–196 M" -->

#### `RawStorage`: memory made once, pages given back

Some buffers live longer than a call: a decoder's read buffer, or the memory of a pool that several tasks share, each
using a range of its own. A span can't be stored that way, so such a buffer needs an owner.

The plain owner is a final class that allocates memory in `init` and frees it in `deinit`. That is short and correct.
Two things are missing. Every access is a raw pointer without a range check. And the memory only grows: a buffer that
once held the largest item keeps every page it has touched, though most items are small. A decoder's 16 MiB read buffer
then counts as 16 MiB of the program's memory for its whole life.

**`RawStorage`** is that class with both added. Its accessors check their ranges, at the cost of one comparison, and two
calls around each use give back the pages that this use doesn't need. It is aligned to a page (16 KiB on Apple silicon),
or to 16 bytes for small tables. It doesn't synchronize the tasks that share it: who writes which bytes is for its
owner to decide.

```swift
let scratch = RawStorage(byteCount: 16 << 20)
scratch.reuse(count)                                   // take back the pages `giveBack` released
// Unsafe: `count` bytes of the storage, which `scratch` keeps alive.
let read = unsafe pread(descriptor, scratch.base, count, offset)
scratch.giveBack(count)                                // release the pages past the floor
```
<!-- src: Bytes/Sources/Bytes/RawStorage.swift doc comment (the example) -->

Giving pages back is a system call, `madvise`, with which a program tells the kernel what it expects to do with its
memory. `giveBack(_:)` marks the pages as free to take. They stop counting as the program's at once, and the kernel
takes them only when it needs memory. `reuse(_:)` claims them again before the next use, and what was in them may be
gone by then. A system call for every small item would cost more than it saves, so the first 2 MiB, the **resident
floor**, are always kept, and below it neither function calls anything:

| Use of `count` bytes | `reuse(count)` | `giveBack(count)` |
|---|---|---|
| `count ≤ 2 MiB` (the floor) | nothing, no call | nothing, no call |
| `count > 2 MiB` | `madvise(MADV_FREE_REUSE)` on the pages from the floor to `count`, rounded up to a page | `madvise(MADV_FREE_REUSABLE)` on the same pages |

<!-- src: Bytes/Sources/Bytes/RawStorage.swift reuse, giveBack, advise, residentFloor -->

Expanding Xcode's `.xip` archive takes 1,228 MB at its peak with the pages given back and 1,398 MB without, for the same
time in the kernel. The floor of 2 MiB is measured too: without one, or with 1 MiB, the peak falls by another 15–35 MB
and the kernel takes 0.1 s more, and with 4 or 8 MiB less is saved.
<!-- src: Bytes/Sources/Bytes/RawStorage.swift `residentFloor` doc comment ("Measured on Xcode's archives: 2 MiB took extraction's peak footprint from 1,398 to 1,228 MB (xip) and 1,597 to 1,363 MB (.aea) with system time unchanged; 0 and 1 MiB saved 15–35 MB more and cost 0.1 s of system time; 4 and 8 MiB saved less"); Bytes/Benchmarks/RESULTS.md "2026-11-21, the waiting primitives and RawStorage" table row `RawStorage` -->

### 10. Pipelines: `ByteTransform`, `Pipeline`, and why composition costs nothing

A web server compresses a response and then encrypts it. Written as one function, the two are tangled; written as two
passes with a buffer between them, they are clear, and the question is what the clarity costs. Here it costs nothing.

A **pipeline stage** transforms input spans into an output span, reporting what it consumed and produced, the way zlib's
`deflate` and `inflate` do. That is `ByteTransform`:

```swift
public protocol ByteTransform: ~Copyable {
    associatedtype Failure: Error                           // Never if the stage can't fail
    static var maximumUnitByteCount: Int { get }            // most input a call may need before it can consume any
    static var minimumOutputCapacity: Int { get }           // least free output it needs to make progress
    mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(Failure) -> TransformProgress
}
```

<!-- src: Bytes/Sources/Bytes/Pipeline.swift ByteTransform -->

A call says how much of a hurry its caller is in. `.none` lets the stage hold output back, as a compressor does while it
looks for longer matches. `.flush` asks for everything so far, in a form that the next stage can use, such as at a
message's end. `.finish` says that no more input will come. The stage answers with how many bytes it `consumed` and
`produced`, and with what it is waiting for: `.needsInput`, `.needsOutput`, or nothing more (`.finished`). The codecs
are such stages, and so are the two that encrypt and decrypt **TLS records**, the pieces in which a secure connection
sends its data.
<!-- src: Bytes/Sources/Bytes/Pipeline.swift; BytesCompression/Sources/BytesCompression/Transforms.swift -->

#### Two passes, written by hand

**Without the API**, composing a compressor and an encryptor means running the whole message through one and then the
other, with an array in between. With the stages' own `ByteTransform` entry points that is two calls, and its output is
byte for byte the pipeline's below:

```swift
var deflate = DeflateEncoder(format: .raw)
var compressed: [UInt8] = []                                    // the whole intermediate message
_ = try deflate.transform(message.span.bytes, appending: &compressed, flush: .flush)
var sealer = TLSRecordSealer(keys: keys)
var sealed: [UInt8] = []
_ = try sealer.transform(compressed.span.bytes, appending: &sealed, flush: .flush)
```

This is correct and, as the table below shows, as fast as the pipeline. What it cannot do is stream. The array in the
middle grows to the whole compressed message before encryption starts, so a large message waits in memory, and nothing
can be sent until all of it is compressed.

The alternative is a loop that feeds the encryptor whatever the compressor has produced. That loop has to handle units
that are still incomplete (a TLS record is encrypted whole), output that is full, and the end of the data, which each
stage reaches at a different time. `Pipeline.transform` is that loop, written once.

#### Composing

`then` builds a pipeline out of two stages, or out of a pipeline and one more:

```swift
var pipeline = DeflateEncoder(format: .raw).then(TLSRecordSealer(keys: keys))   // compress, then encrypt
let progress = try pipeline.transform(message, into: &output, flush: .flush)

var compressed: [UInt8] = []                                                     // or: drive a whole message
let all = try encoder.transform(message, appending: &compressed, flush: .finish)
precondition(all.status == .finished)
```

<!-- src: Bytes/Sources/Bytes/Pipeline.swift then(_:bufferCapacity:) and transform(_:appending:flush:growth:) doc comments -->

Both stages have to fail with the same error type. `promoted(to:)` and `mapError(_:)` adapt one whose type differs, and
a pipeline of stages that can't fail can't fail either.

A pipeline holds its two stages and a `ByteBuffer` between them, allocated once when the pipeline is made. Transforming
allocates nothing. Some stages don't even need the buffer: a cipher that replaces each byte by another can work on the
previous stage's output where it lies. Such a stage (`InPlaceByteTransform`) is added with the same `then`.
<!-- src: Bytes/Sources/Bytes/Pipeline.swift Pipeline, FusedPipeline (InPlaceByteTransform: a stream cipher), PromotedTransform, MappedErrorTransform -->

**The algorithm** is one loop. The first stage fills the buffer. The second reads what is unread there and writes the
caller's output, and what it used is consumed. That repeats until the input is used up and the buffer is empty
(`.needsInput`), the output is full (`.needsOutput`), or the second stage is finished. A flush has to travel in order:
the second stage hears of it only when the first is done with this call's input. And when the second stage leaves half a
unit behind, the buffer keeps it, and moves it to the front once less than a quarter of the room is free.
<!-- src: Bytes/Sources/Bytes/Pipeline.swift Pipeline.init and transform (the loop, `runFirst`, `compactingBelow: capacity >> 2`) -->

<!-- viz: opt-toolkit-b-pipeline -->
One `Pipeline.transform` call, with an 8-byte buffer between a first stage that works 6 bytes at a time and a second
that consumes whole units of 4 bytes (to show the partial-unit case; the buffer compacts when fewer than 2 bytes, a
quarter of it, are free at the end):

| Step | Input used | Buffer (unread) | Output | What happened |
|---|---|---|---|---|
| 1 | 0 of 12 | 0 | 0 | the buffer has room, so the first stage runs |
| 2 | 6 of 12 | 6 | 0 | `first.transform` filled 6 bytes of the buffer |
| 3 | 6 of 12 | 2 | 4 | `second.transform` took one whole unit; 2 bytes of the next stay unread |
| 4 | 8 of 12 | 4 | 4 | the first stage ran again: 2 bytes free at the end (not below 2, so no compaction), it took 2 |
| 5 | 8 of 12 | 0 | 8 | the second stage took one unit; the buffer emptied and both ends reset to 0 |
| 6 | 12 of 12 | 4 | 8 | the first stage took the last 4 bytes |
| 7 | 12 of 12 | 0 | 12 | the second stage took them: input used, buffer drained, the call returns `.needsInput` |
<!-- /viz -->

```mermaid
flowchart LR
    I["input span"] --> F["first.transform"]
    F -->|"buffer.fill"| B["ByteBuffer<br/>(allocated once)"]
    B -->|"buffer.unread"| S["second.transform"]
    S --> O["caller's output span"]
    S -.->|"consume(consumed)"| B
```

#### Why it costs nothing

In many languages, stages that know nothing of each other call each other through a table of function pointers, and the
compiler can't see through such a call. A `Pipeline` is generic over its stages, and its code is inlinable. So for each
pair of stages that a program uses, the compiler writes *one function* (it **specializes** the generic one): the code of
both stages with the buffer handling in between, and no call that is decided while the program runs.
<!-- src: Bytes/Sources/Bytes/Pipeline.swift Pipeline doc comment ("One function, after specialization"); Bytes/OPTIMIZATION.md (old version) §10 "Pipelines: composing stages for free" -->

The measurement compresses and encrypts three files (send), and decrypts and decompresses them (receive). Compare the
two columns of each row: they are within 3% of each other, except for the smallest send, where the pipeline is 8%
faster.

<!-- viz: opt-toolkit-b-pipeline-bars -->
| Work (µs) | Pipeline | The same stages, two passes |
|---|---|---|
| deflate 1 + TLS send, JSON 1.6 KB | 8.30 | 9.05 |
| deflate 1 + TLS send, JSON 119 KB | 178 | 179 |
| deflate 1 + TLS send, Main.js | 10,820 | 10,520 |
| TLS + inflate receive, JSON 1.6 KB | 3.21 | 3.29 |
| TLS + inflate receive, JSON 119 KB | 54.4 | 55.7 |
| TLS + inflate receive, Main.js | 3,031 | 3,084 |
<!-- /viz -->

<!-- src: BytesCompression baseline `round-after` (M3 Ultra, quiet machine, RESULTS.md "2026-12-11 malloc round"), rows "Pipeline …" and "Two passes …", Time (wall clock) p50; the newest run with both forms. DEFLATE and AES-GCM got faster after it -->

A pipeline is not a speed-up. It costs the same as two passes, and saves the large buffer between them.

It can also serve one stream after another: `reset()` prepares every stage for the next, and keeps what they have
allocated. One stage is careful there. The encryptor numbers its records, and the number goes into the encryption as the
**nonce**, a value that must never repeat under one key. Its `reset()` therefore does *not* begin again at zero, since
that would give two records the same nonce and the cipher's protection would be gone.
<!-- src: Bytes/Benchmarks/RESULTS.md same section bullets; AGENTS.md Lessons "Nonce reuse hides in reset()" -->

#### Declared units

Some stages work in whole units: half a TLS record can't be decrypted. Behind a buffer that is smaller than a unit, such
a stage would ask for more input forever while the stage before it asks for more room. So a stage declares both of its
needs. `maximumUnitByteCount` is the most input it may need before it can go on, and `minimumOutputCapacity` the least
room. Both are 1 unless a stage says otherwise. The stage that decrypts TLS records says 16,645 bytes (the largest
record with its header) and 16,624 (what may come out of it). A `Pipeline` makes its buffer at least as large as what
the first stage needs for output and the second for input together, so the two can never wait for each other.
<!-- src: Bytes/Sources/BytesCrypto/TLSRecord.swift TLSRecordOpener maximumUnitByteCount, minimumOutputCapacity; Bytes/Sources/Bytes/Pipeline.swift Pipeline.init and transform; Bytes/Sources/Bytes/Bytes.docc/UnderstandingTheTypes.md "Buffers, copies, and pipelines"; Bytes/OPTIMIZATION.md (old version) §10 "Declared units" -->

#### One end-of-stream rule

Codecs disagree about their end. Some formats mark it, some don't, and some go on after it with another stream. A loop
that drives a stage shouldn't have to know which it has, so there is one rule. After `.finish`, a stage returns
`.finished` once all its output is delivered, and until then `.needsOutput`. If its input ended too early, it throws.
`.needsInput` only ever means "more input, please". `transform(_:appending:flush:growth:)`, which appends a stage's
whole output to an array, is the loop that this makes possible.
<!-- src: Bytes/Sources/Bytes/Pipeline.swift ByteTransform doc comment "The end of a stream" -->

The formats that go on are gzip, Zstandard, xz, and bzip2, where a file may be several streams one after another. At the
end of one, a decoder can't tell whether another will come. It reports `.needsInput` there, and `.finished` keeps
meaning that the whole input has ended.
<!-- src: Bytes/Sources/Bytes/Pipeline.swift ByteTransform doc comment ("Some formats are a series of streams"); BytesCompression/Sources/BytesCompression/Transforms.swift header comment -->

One thing follows for pipelines: **a pipeline ends when its last stage ends.** That is right when the last stage knows
where the data stops, and dangerous when one before it does. An HTTP body can be sent in chunks, whose lengths say where
it ends, with gzip data inside. As a pipeline of the two, the body ends where the gzip stream does. An attacker can put
more bytes after that stream, still inside the chunks, and a server would read them as the next request (**request
smuggling**). So a stage that knows the length must not be followed by one that can end first. Make them one stage,
which ends where the chunks do and demands that the gzip stream ends there too ([Part II, section
12](#bodies-as-pipeline-stages-and-why-a-body-is-one-stage)).
<!-- src: AGENTS.md "A pipeline ends when its last stage ends: a framing stage must not be followed by one that can end first"; HTTPBytes/RESULTS.md "round 2, bodies as pipeline stages" -->

#### Reading an entry's contents: `ContentFlow`, `ContentCheck`, `ContentWindow`

A program that shows one file out of an archive doesn't want it in memory whole. It wants the contents a piece at a
time, perhaps only a part of them, and it wants to be able to stop. All our archive formats share three types for that.

After each piece, the consumer answers with a `ContentFlow`: `.continue`, `.skipEntry`, or `.stop`. At the end, the
reader says with a `ContentCheck` what it knows about the bytes it gave. `.checked` means that their checksum matched
and `.failed` that it did not. The other cases each name a reason why nothing was compared, such as `.noChecksum` or
`.partialRange`, so that unverified bytes never look verified. A `ContentWindow` cuts the range that was asked for out
of the decoded pieces, and says when decoding can stop:

```swift
var window = ContentWindow(range: request.range, size: entry.size)
// in the decoding loop:
switch window.give(chunk, to: piece) {          // piece(part) returns a ContentFlow
case .continue: break
case .rangeEnd: return .partialRange            // stop decoding: nothing more is wanted
case .skipEntry: …
case .stop: …
}
```

<!-- src: Bytes/Sources/Bytes/ContentFlow.swift doc comments (ContentFlow, ContentCheck, ContentWindow) -->


### 11. Async: `BytesAsync`

Once several tasks share the work, they have to wait for each other: for a buffer, for room in a queue, for the block
that comes next. Each way to wait has its own traps (a wake-up that is missed, a task that is cancelled while it waits),
so each should be written once.

`BytesAsync` is the place for that: pipeline stages that may wait, and the waiting, counting, and sharing of work that
all our archive extractors have in common. The parallel codecs' `async` functions are in `BytesCompressionAsync`, which
builds on it.

#### `AsyncByteTransform`

Compressing a megabyte doesn't wait for anything, it computes. Called directly from an `async` function, it does so on
whatever runs the caller. If that is an **actor** (an object whose code runs for one task at a time, such as the one
that draws an app's windows), everything else the actor has to do waits until the compressor is finished. So a heavy
stage should run somewhere else, while the caller's task is suspended. The stage reads and writes the caller's memory,
though, and a span can't be handed to other threads.

`AsyncByteTransform` is `ByteTransform` with an `async` function, and any stage becomes one in one of three ways. They
differ in where the stage's calls run, that is, on which **executor** (what gives tasks their threads; [Part III,
section 1.3](#13-isolation-actors-and-where-a-function-runs)). Swift's own executor is the **cooperative pool**, about
one thread for each core, shared by all tasks.
<!-- src: Bytes/Sources/BytesAsync/AsyncByteTransform.swift doc comment -->

| Adapter | Where the stage's calls run | When |
|---|---|---|
| `synchronously()` | in place, on the caller's executor, without suspending | a light stage between others that may wait |
| `concurrently()` | on the cooperative pool, in the calling task | a heavy stage: the usual choice |
| `offloaded(to: queue)` | on a Dispatch queue | work that must stay off the pool's threads, or needs a queue of its own |

<!-- src: Bytes/Sources/BytesAsync/AsyncByteTransform.swift adapters -->

```mermaid
flowchart LR
    S["a ByteTransform stage"] --> A["synchronously()"]
    S --> C["concurrently()"]
    S --> Q["offloaded(to: queue)"]
    A -->|"caller's executor, no hop"| R["AsyncByteTransform"]
    C -->|"@concurrent: global executor, in the task"| R
    Q -->|"queue.async plus a continuation"| R
```

**Without the adapters**, you write an async function around the stage, and it has to own its data, because a closure
that runs later on another queue can't capture a span:

```swift
func compress(_ input: [UInt8], on queue: DispatchQueue) async -> [UInt8] {
    await withCheckedContinuation { continuation in
        queue.async {
            var encoder = DeflateEncoder(format: .raw)       // made per call, or shared and locked
            var output: [UInt8] = []
            _ = try! encoder.transform(input.span.bytes, appending: &output, flush: .finish)
            continuation.resume(returning: output)
        }
    }
}
```

This is correct. It also needs the input as an array, returns a new one, and allocates on every call: a **continuation**
is what resumes the suspended task when the work is done, and the checked kind allocates the object that does the
checking. And it compresses a whole message only, never a piece of a stream. The adapters *lend* the caller's memory for
the call instead ([section 9](#9-buffers-and-moving-bytes)). The stage works on it from the other executor, and the call
returns only when the work has.

`concurrently()` starts no new task. The caller's task itself moves to the pool and back, and keeps its priority. If it
is on the pool already, nothing moves at all. The whole mechanism is one function:

```swift
@concurrent
func perform<T: Sendable>(_ work: @Sendable () -> T) async -> T {
    work()
}
```

<!-- src: Bytes/Sources/BytesAsync/Offloading.swift perform(_:) -->

`@concurrent` is what makes it run on the pool. The closure doesn't outlive the call, so it allocates nothing. The form
for Dispatch uses a continuation without the checker, which is safe because the block resumes it exactly once.
Compressing with DEFLATE level 1 in calls of 64 KiB, `concurrently()` took the same time as running in place, and a
Dispatch queue 7% more. [Part III, section 1.1](#11-tasks-executors-and-the-cooperative-pool) explains what such a hop
costs and why.
<!-- src: Bytes/Sources/BytesAsync/Offloading.swift perform(on:_:) comment; AGENTS.md Lessons "Offload synchronous work with a @concurrent function taking a non-escaping @Sendable closure" -->

What neither can do is stop a stage in the middle. If the task is cancelled, the caller's loop sees that between two
calls, so a stage that should react to cancellation gets its input in pieces.
<!-- src: Bytes/Sources/BytesAsync/AsyncByteTransform.swift transformLending; Bytes/Sources/BytesAsync/Offloading.swift header comment -->

The loop that appends a stage's whole output to an array, `transform(_:appending:flush:growth:)`, has an `async` form
too. It lends the stage the array's own new room across the `await`. The obvious version appends zeros, lets the stage
overwrite them, and trims the rest: for a stage that only copies, 1.130 M instructions for 4 MB instead of 0.801 M.
<!-- src: Bytes/Sources/BytesAsync/Buffers.swift append(receivingUpTo:_:); Bytes/Sources/BytesAsync/AsyncByteTransform.swift transform(_:appending:flush:growth:); Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight; GCM measured and left; the async append without zeros (M1 Max)" (copy stage, 4 MB in one call: 1.130 M → 0.801 M, −29%) -->

#### Receiving into a buffer

`ByteBuffer.receive` is `fill` for a source that waits, such as a socket: the read gets the buffer's free room, and the
task may be suspended until data arrives in it. [Section 9](#9-buffers-and-moving-bytes) says why the room stays where
it is meanwhile.

It has a name of its own for a reason that will meet you too if you offer the same function with and without `async`.
Given a closure that names its error type, Swift 6.4 can't decide which of the two a call in async code means, and
reports it as ambiguous.
<!-- src: Bytes/Sources/BytesAsync/Buffers.swift doc comment -->

#### The parallel codecs, asynchronously

A codec that works on several cores needs threads, and the program that calls it has an opinion on which. A command-line
tool can give up the thread it calls from. A server can't, because other requests are waiting for it. So a parallel
encoder can be called in up to three ways (the parallel DEFLATE decoder in the first two, as `decompressAll`):

| Call | How the workers run |
|---|---|
| `compressAll(_:into:)`, in `BytesCompression` | on Dispatch's threads (`concurrentPerform`), the calling thread among them |
| `compressAll(_:into:on: queue)`, in `BytesCompressionAsync` | the same, but the whole call moves to a queue, and the calling task is suspended and leaves its thread free |
| `compressAllConcurrently(_:into:)`, inside our packages only | as child tasks on the cooperative pool |

<!-- src: BytesCompression/Sources/BytesCompression/ParallelDeflate.swift, ParallelInflate.swift, ParallelBrotli.swift (access levels); BytesCompression/Sources/BytesCompressionAsync/ParallelCodecs.swift -->

The third was 0–7% faster than the first in benchmarks. Its price is that it holds the pool's threads for the whole
call, and every other task in the program has to wait for them.
<!-- src: BytesCompression/Sources/BytesCompression/ParallelDeflate.swift doc comment; BytesCompression/Sources/BytesCompressionAsync/ParallelCodecs.swift; Bytes/Benchmarks/RESULTS.md "Parallel compression: a chunk scheduler instead of rounds" -->

**Cancellation.** When the calling task is cancelled, the workers finish the chunks they have and take no more. The call
throws `CancellableError<BytesError>.cancelled`, a type that keeps "you asked for it" apart from the codec's own
failures (`.failed`). The output is then incomplete, and the codec can be used again. All of that is one atomic flag,
which a worker reads before it takes its next chunk, so the calls that can't be cancelled pay nothing for it.
<!-- src: BytesCompression/Sources/BytesCompressionAsync/ParallelCodecs.swift header comment; Bytes/Sources/Bytes/BytesReader.swift CancellableError; Bytes/Benchmarks/RESULTS.md "Cleanup and improvements (2026-11-19)" Merge-time changes; "2026-11-25: Growing ByteBuffer, checked RawStorage, text helpers, CancellableError" (BytesError.cancelled replaced by CancellableError) -->

The same library has the decoders that our archive tools use, which decode the independent blocks of a file on several
tasks. [Part II, section 11](#nativeaea-a-decode-pipeline-against-a-file-system) shows them at work.
<!-- src: BytesCompression/Sources/BytesCompressionAsync/ParallelBlockDecoder.swift, ParallelStreamSource.swift, StreamBlockSource.swift header comments; PACKAGES.md BytesCompression row -->

#### Waiting primitives: one implementation each

An archive extractor reads with some tasks, decodes with others, and writes with more, and all of them have to wait now
and then: for a free buffer, for a job, for room in a queue. Threads would wait on a semaphore, which puts the thread to
sleep. A task must not do that, because the pool has only about one thread for each core, and once all of them sleep,
nothing runs that could wake them. A task *suspends* instead. It leaves a continuation where somebody will find it,
gives up its thread, and is resumed through the continuation later. `BytesAsync` has one tested implementation of each
kind of wait:

| Primitive | What it does |
|---|---|
| `AsyncLimiter` | lets at most *n* tasks into a section at once (`acquire()` and `release()`, or `withPermit(_:)`); whoever has waited longest is next |
| `AsyncIndexPool` | hands out a fixed set of numbers, such as the slots of a table; the last one returned goes out first, since its memory is most likely still in the cache |
| `AsyncBufferPool` | the same for buffers, all in one allocation |
| `AsyncLatch` | a countdown that a task can wait for (`arrive()`, `wait()`) |
| `AsyncQueue<Element>` | a queue of limited length between tasks (`push`, `pop`, `close`); an element goes straight to a consumer that is already waiting |
| `AsyncHandoff<Element>` | passes elements from one producer to one consumer, who meet for each (`send`, `receive`, `close`, `fail`) |
| `wait(in:_:)` and `WaiterQueue<Element>` | what the others are made of, for a wait that none of them fits: suspend unless a check under a lock says there is no need to, and a first-in, first-out queue of those who wait |
<!-- src: Bytes/Sources/BytesAsync/Waiting.swift (wait(in:_:), WaiterQueue doc comments); AsyncLimits.swift (AsyncLimiter, AsyncIndexPool, AsyncLatch doc comments); AsyncBufferPool.swift doc comment; AsyncQueue.swift (AsyncQueue, AsyncHandoff doc comments); Bytes/Benchmarks/RESULTS.md "2026-11-21, the waiting primitives and RawStorage" table; PACKAGES.md Bytes row (the primitives on the standard library's noncopyable `Continuation`) -->

**Without them**, a limiter is a lock, a count, and an array of checked continuations:

```swift
final class PlainLimiter: Sendable {
    private struct State {
        var available: Int
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state: Mutex<State>

    init(_ permits: Int) { state = Mutex(State(available: permits)) }

    func acquire() async {
        await withCheckedContinuation { continuation in
            let resume = state.withLock { state -> Bool in
                if state.available > 0 { state.available -= 1; return true }
                state.waiters.append(continuation)
                return false
            }
            if resume { continuation.resume() }
        }
    }

    func release() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if state.waiters.isEmpty { state.available += 1; return nil }
            return state.waiters.removeFirst()                  // O(n): shifts every other waiter
        }
        waiter?.resume()
    }
}
```

It is correct, and it does more work than it needs to. Every `acquire` makes a continuation and allocates its checker,
even when a permit is free. The array of waiters is reallocated as it grows, and `removeFirst()` moves all the others.
And it has to be written again for the next thing to wait for, with a new chance to get it wrong. The classic mistake is
the **lost wake-up**: a task sees that no permit is free, a permit is released before the task is in the queue, and
nobody will ever wake it.

Three rules keep every primitive here correct and cheap ([Part III](#16-continuations-checked-and-unsafe) has the
reasons at length):

1. **Look first.** Under the lock, take what is there and return, without a continuation.
2. **Check and queue in one step.** A task that found nothing checks again and stores its continuation under the same
   lock, and whoever releases something looks for a waiter under that lock too. So no release can fall in between.
3. **Resume outside the lock, exactly once.** The waiter leaves the queue under the lock, and is resumed after it.
   Closing a primitive resumes everybody who waits in it.

The compiler helps with "exactly once". The primitives use the standard library's noncopyable `Continuation`, which
`resume` consumes. Resuming twice doesn't compile, one that is dropped without a resume stops the program instead of
leaving its task asleep forever, and no wait allocates anything.
<!-- src: Bytes/Sources/BytesAsync/Waiting.swift header comment ("Until 2026-11-25 BytesAsync had its own `Continuation` …") -->

```mermaid
sequenceDiagram
    participant A as task A, acquire
    participant L as lock and state
    participant B as task B, release
    A->>L: lock: is a permit free?
    alt a permit is free
        L-->>A: take it, return without suspending
    else none is free
        A->>L: lock again: check once more, store the continuation
        Note over A: suspended
        B->>L: lock: pop the longest waiter
        L-->>B: the continuation, as a value
        B->>A: resume, outside the lock, exactly once
    end
```

In use, the limiter and the queue look like this:

```swift
let fileSystem = AsyncLimiter(6)          // at most 6 tasks in the kernel's file creation at once
await fileSystem.acquire()
defer { fileSystem.release() }

let jobs = AsyncQueue<Job>(capacity: 64, waiters: workers)
for job in work { await jobs.push(job) }              // producer; each worker: while let job = await jobs.pop() { run(job) }
jobs.close()
```
<!-- src: Bytes/Sources/BytesAsync/AsyncLimits.swift AsyncLimiter doc comment; AsyncQueue.swift AsyncQueue doc comment (adapted); Waiting.swift header comment -->

Sharing them between packages costs nothing, but only because their methods are `@inlinable`: each program that uses an
`AsyncQueue<Job>` compiles its own copy, made for `Job`. Without that, the calls would go to one general version in the
library, which handles elements of any type through run-time descriptions of it. You can see which you have with `xcrun
objdump -d` on the program: the good calls have `specialized` in their names.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-21, the waiting primitives and RawStorage" bullets "How they stay free across modules" and "Not moved"; Disk/RESULTS.md "2026-11-21: the last cleanup" section 1 (the `Tools/calls` check; "Not moved") -->

#### Counting, time, and priority

Tasks that share work have to count together: bytes written so far, or which item is next. An **atomic** is a number
that several threads can change without a lock. Swift's `Atomic` can't be copied, so an array can't hold one, nor can a
closure take one along.

**`RelaxedCounter`** is a class around an `Atomic<Int>`, so it can go anywhere. It serves for statistics, and for
dividing work: `claim(below:)` gives each number from 0 to *n* − 1 to exactly one caller, which is a complete work
queue if the items are in an array. "Relaxed" means that the count is exact and says nothing about other memory. A count
that decides when a buffer may be freed needs a stronger ordering, and the `atomic` property is there for that.

```swift
let next = RelaxedCounter()
// In each worker:
while let index = next.claim(below: items.count) { process(items[index]) }
```
<!-- src: Bytes/Sources/BytesAsync/Counting.swift RelaxedCounter doc comment -->

**`RelaxedCounters`** is *N* of them in two allocations, where an array of `RelaxedCounter` objects makes one for each
counter and one for the array. One allocation would be possible too, with the standard library's `ManagedBuffer`. But
there the runtime checks on every access that nobody else is changing the buffer, and adding to a counter takes 24
instructions instead of 10.
<!-- src: Bytes/Sources/BytesAsync/Counting.swift RelaxedCounters doc comment and `Storage`; Disk/RESULTS.md "2026-11-22, late: access by usage, typed timing keys, one allocation for counters" table row "Mallocs, every extraction row" (single writer 83 → 72, 20,000 files 145 → 134); NativeAEA/RESULTS.md "2026-11-22, late: …" table row "Extract: synthetic" (mallocs 377–486 → 341–454, −30 to −36: the pool's counters and Disk's 11); Bytes/Benchmarks/RESULTS.md "2026-11-23, M1 Max, safe APIs where they're free" table row `RelaxedCounters` (`UniqueArray<Atomic<Int>>` in a final class; add(_:at:) 24 → 10, value(at:) 21 → 7; one more allocation) -->

**`MonotonicClock`** is for timing. It reads a clock in nanoseconds that never jumps when the time of day is set, and
stands still while the machine sleeps.

**`withPriority(_:operation:)`** runs work at least at a given priority. Apple silicon has fast cores and efficient
ones, and the system chooses by priority. A program's own work can end up with too low a one: the main task of a
command-line tool doesn't have the priority of work that a user is waiting for, and an app without a window in front may
be put on the efficient cores. The function raises the calling task for as long as the work runs, and never lowers it.
It starts no child task, because a child can't be raised above its parent. What that did for an app is in [Part II,
section 11](#unwrap-the-app-and-its-two-traps).
<!-- src: Bytes/Sources/BytesAsync/Counting.swift MonotonicClock; Bytes/Sources/BytesAsync/Offloading.swift `withPriority` doc comment ("a command-line tool's main task (which runs at the default priority, not user-initiated) or a GUI app that may be in the background (where its work would run at background QoS, on the efficiency cores)"); NativeAEA/ARCHITECTURE.md §1 and NativeAEA/RESULTS.md "What mattered" ("the async main task is at 21") -->

#### Worker loops, budgets, and buffers

Extracting an archive is a loop over items (files, folders, streams), run by a fixed number of workers that share some
memory. The obvious form is a task for each item. An archive of 20,000 files then starts 20,000 tasks, each with a
decoder of its own. So the number of workers is fixed, each takes the next item when it has finished one, and each keeps
its decoder. `BytesAsync` has that loop, and a format adds only how to decode one item:

```swift
await forEachClaimed(streams.count, workers: decoders, state: { Decoder() }, onCancel: { pool.close() }) { index, decoder in
    await decode(streams[index], with: &decoder, pool: pool)    // fails its stream's waiters if the pool closed
}
```

**Cancellation** is the surprising part: it does *not* stop the workers from taking items. Somewhere a writer may be
waiting for an item that nobody has decoded yet. If the workers left, it would wait forever. Instead, `onCancel` closes
the pools that the workers wait in, each item that is left fails at once, and everybody who waits for one hears of it.

**How many workers?** `SystemResources` describes the machine: its fast and efficient cores, its memory, and, where
known, how fast its disk writes. From that it says how many decoders can be kept busy. It describes what the machine is,
not how busy it is at the moment, so the answer is the same every time.

**How much memory?** Every decoder that runs ahead of the writers holds decoded data. `AsyncByteBudget` limits the sum:
a task asks for bytes before it decodes, and waits if they aren't there. First come, first served can lock up when the
results are used in order. If later items have taken the whole budget, the item that everybody waits for can't start.
`AsyncOrderedByteBudget` grants bytes strictly in the items' order, which rules that out. `AsyncSegmentBufferPool` does
the same with whole buffers.

**One decoder, many files.** In a **solid** archive, many files are compressed as a single stream, which only one
decoder can read, from the front. Writing them is still work for several tasks. `SolidStreamTable` connects the two: the
decoder fills buffers in order, and each file's writer waits for the ones that its bytes are in.

**Checking without writing.** `checkEach` checks items on several workers, the largest first, so that no large one is
left for the end. If it is cancelled before every item was checked, it returns no result at all, so that an item nobody
looked at never counts as intact.

**Two allocations that hide.** A closure written at `addTask` is allocated again for every task. Workers that do the
same thing can share one made before the loop (`ChildTaskBody`). And a task keeps the local variables of its `async`
functions in blocks of 1 KiB, each from `malloc`, so a task that goes several calls deep allocates several times.
`reserveTaskStack()` takes 8 KiB at once. Use it only where the calls do go deep, since elsewhere it is an allocation
more.

<!-- src: Bytes/Sources/BytesAsync/WorkerLoops.swift forEachClaimed (the doc comment's example), checkEach, ItemChecker, ChildTaskBody, withBackgroundWork; AsyncByteBudgets.swift; AsyncSegmentBufferPool.swift; SolidStreamTable.swift; SystemResources.swift; DecodingResources.swift; Events.swift; TaskStack.swift -->


### 12. Codec and crypto entry points

A program that reads `.zip`, `.xz`, and `.rar` files meets a dozen compression formats, and libraries for them differ in
everything: who owns the buffers, what happens when one is full, how the end is announced, what is allocated when. Here
they all look the same. This section describes that shape: what you call, what you provide, and what is promised about
memory. How the codecs get their speed is the subject of [Part II](#8-algorithms-and-data-structures-codec-by-codec).

The codecs are a package of their own, `BytesCompression`, built on Bytes. Cryptography is part of Bytes, as the module
`BytesCrypto`.
<!-- src: PACKAGES.md Repository table, `BytesCompression` row; BytesCompression/Package.swift products -->

#### The formats

Some encoders and decoders are types that you use directly. The others are reached through one type, `Decompressor`
(below), by naming the format: `DecompressionFormat.bzip2`, for example. In the table, a name that begins with a dot is
such a format.

| Format | What you use | Direction |
|---|---|---|
| DEFLATE, zlib, gzip | `DeflateEncoder(format:level:)`, `DeflateDecoder(format:)`, `GzipHeader`; on several cores `ParallelDeflateEncoder`, `ParallelDeflateDecoder`, `ParallelInflater` | both |
| Deflate64 | `.deflate64` | decode |
| Brotli | `BrotliEncoder(quality:windowBits:)` (qualities 1–9), `BrotliDecoder` | both |
| Zstandard | `ZstdEncoder(level:windowLog:checksum:)` (levels 1–4), `ZstdDecoder` | both |
| LZ4 | `.lz4(framed:)` (as Apple's Compression framework writes it), `.lz4Frame` (as the `lz4` tool does) | decode |
| LZMA, LZMA2, `.xz`, lzip (`.lz`) | `.lzma`, `.lzma2`, `.xz`, `.lzip` | decode |
| bzip2 | `.bzip2` | decode |
| PPMd, as in `.7z` and `.zip` | `PPMd7zDecoder`, `.ppmd7z`, `.ppmdZip` | decode |
| PKZIP 1's (Shrink, Reduce, Implode) | `.pkzip` | decode |
| LHA, LArc | `LHADecoder`, `LZHUFDecoder`, `LArcDecoder`, `.lha` | decode |
| StuffIt | a decoder for each method (`StuffIt13Decoder`, `StuffItArsenicDecoder`, …), `.stuffIt` | decode |
| RAR 1.5–5 | `RAR4Decoder`, `RAR5Decoder` | decode |
| Microsoft cabinets (MSZIP, LZX, Quantum) | `CabinetDecoder` | decode |
| LZW (`.Z`) | `.lzw` | decode |
| Apple's LZFSE, LZVN, LZBITMAP | `.lzfse`, `.lzvn`, `.lzbitmap` | both |
| Apple's LZRAVEN | `.lzraven` | decode |

<!-- src: BytesCompression/Sources/BytesCompression/*.swift, Cabinet/, LHA/, StuffIt/, PPMd/ (grep of `^public`, `^package`: access levels); Decompressor.swift `DecompressionFormat` cases; Compressor.swift `CompressionFormat` cases; ContainerFormats.swift `AppleArchiveCompression`; PACKAGES.md BytesCompression row (LZW, LZ4 frame 2026-11-27); AGENTS.md Repository table (BytesCompression row) -->

#### One shot, streaming, and parallel

Most of these formats compress in the same basic way: where bytes have occurred before, they store "copy so many bytes
from so far back" (a **match**) instead of the bytes. So a decoder has to look back at what it has written, and how far
back it may look is the format's **window**. Who keeps that window is the main difference between the ways to call a
codec.

**In one call.** `compressAll(_:into:)` and `decompressAll(_:into:)` take the whole input and room for the whole output.
The decoder then needs no window of its own, because everything it may look back at is in the caller's output. Nothing
is copied twice, which makes this the fastest way to decode. To make the room for compressing, ask
`maximumCompressedSize(forByteCount:)`. For DEFLATE that is the input's size plus 1/800 of it plus 64 bytes.
<!-- src: BytesCompression/Sources/BytesCompression/DeflateDecoder.swift doc comment; DeflateEncoder.swift maximumCompressedSize; ZstdDecoder.swift doc comment ("the output is the history, so there's no window and no copy") -->

**In pieces.** `compress(_:into:flush:)` and `decompress(_:into:)` take input that is cut anywhere, and report what they
used and what they wrote. They keep the window themselves (32 KB for DEFLATE), so the caller can do with its output
what it likes. These are the calls that make a codec a pipeline stage ([section
10](#10-pipelines-bytetransform-pipeline-and-why-composition-costs-nothing)).
<!-- src: BytesCompression/Sources/BytesCompression/DeflateEncoder.swift, DeflateDecoder.swift, Transforms.swift (`extension ZstdEncoder: ByteTransform` and `: ResettableByteTransform`); ZstdDecoder.swift -->

There is a middle way for a caller that decodes into large buffers of its own. With
`decompress(_:into:historyCount:)` the caller keeps the last 32 KB at the front of its buffer, and the decoder looks
back there. With buffers of 1 MB that costs within 0.5% of the instructions of one call for the whole stream.
<!-- src: BytesCompression/Sources/BytesCompression/DeflateDecoder.swift `decompress(_:into:historyCount:)` doc comment ("In 1 MB chunks … within 0.5% of the instructions of one call for the whole stream"; 64 KB for Deflate64); Bytes/Benchmarks/RESULTS.md "Streaming decoders for NativeZip (2026-11-22, M1 Max; …)" table row "Inflate … history 1 MB (new, dickens, x-ray, Main.css)": "same as `decompressAll`", 0 -->

**On several cores.** Compressing in parallel is straightforward: `ParallelDeflateEncoder` cuts the input into chunks,
of at most 256 KB unless you say otherwise, and each **lane** (a worker) compresses the next one that nobody has taken.

Decompressing is harder, because a DEFLATE stream doesn't say where its blocks begin, and a block may copy from the one
before. `ParallelDeflateDecoder` guesses. Some compressors leave a marker between blocks (`00 00 FF FF`), and the same
four bytes can also occur by chance. Each lane starts at such a place and decodes on the assumption that it is real. A
part counts only if the one before it ended exactly where it starts, and one that was wrong is decoded again. This works
for streams whose parts are independent: what our encoder writes with `independentChunks`, what the tool `pigz` writes
with `-i`, and zlib's with full flushes. In others, parts copy from each other, and everything after the first is
decoded in order (`lastSegmentCount` says which it was). For a stream without any markers, which most files are, there
is `ParallelInflater`, and [Part II, section
10](#any-deflate-stream-on-several-cores-decode-first-mend-later) explains how it finds its way in.
<!-- src: BytesCompression/Sources/BytesCompression/ParallelDeflate.swift init and doc comment (chunksPerLane, lanes: every core); ParallelInflate.swift doc comment (rules 1–4), lastSegmentCount; Bytes/Benchmarks/RESULTS.md "2026-11-20, parallel DEFLATE: no fallback at any lane count; joins overlap decoding" -->

**What holds for all of them.** You set limits when you make a decoder, such as the largest window. A stream that needs
more fails with `.limitExceeded` before anything is allocated, so a hostile file can't use up the memory. What belongs
to one stream goes to `reset(…)`, and a plain `reset()` repeats the last one and allocates nothing. If a file states how
long its contents are, a stream that goes on past that fails with `.mismatch`.
<!-- src: BytesCompression/ARCHITECTURE.md "Decoder shape"; AGENTS.md "Decoders share one shape" -->

A complete encode in one call, with a `ByteBuffer` for the output:

```swift
var encoder = DeflateEncoder(format: .gzip, level: 6)          // allocates tables and buffers (about 1.5 MB) once
var buffer = ByteBuffer(capacity: DeflateEncoder.maximumCompressedSize(forByteCount: body.byteCount, format: .gzip))
try buffer.fill { (output: inout OutputRawSpan) throws(BytesError) in
    try encoder.compressAll(body, into: &output)               // body: RawSpan
}
// buffer.unread is the gzip stream
encoder.reset()                                                // the next stream reuses the allocations
```

<!-- src: BytesCompression/Sources/BytesCompression/DeflateEncoder.swift doc comment and init; Bytes/Sources/Bytes/Buffers.swift ByteBuffer.fill; probe ~/Scratch/docs-split.noindex/probes/opt-toolkit-b/pkg/Sources/Probe/Codecs.swift codecExamples -->

Two encoders have a setting that is worth knowing. `BrotliEncoder` looks for matches harder the higher its quality is
set. At quality 1, in one call, it uses the quick method of Google's own library instead, and writes the same bytes as
that does. This takes about half the instructions, and the output is 1–6% larger on text and up to 19% on inputs of a
few kilobytes.
<!-- src: BytesCompression/Sources/BytesCompression/BrotliEncoder.swift doc comment -->

`ZstdEncoder` writes what libzstd, the format's own C library, writes at the same level, byte for byte, for levels 1 to 4.
Its setting is the window, which can be smaller than the level's own. That matters to whoever decodes, because a decoder
needs that much memory for each stream. `windowLog` is its size as a power of two. For web pages and other HTTP
responses `httpWindowLog` makes it 512 KB, where the standard allows at most 8 MB ([RFC
9659](https://www.rfc-editor.org/rfc/rfc9659)). Every other parameter that libzstd has for these levels can be set one
at a time too (`ZstdEncoder.Parameters`).

```swift
var encoder = ZstdEncoder(level: 3, windowLog: ZstdEncoder.Parameters.httpWindowLog)   // allocates its tables once
try encoder.compressAll(body, into: &output)                  // a whole frame: libzstd's, byte for byte, at the same parameters
encoder.reset()                                               // the next frame; the tables are not cleared
var progress = try encoder.compress(chunk, into: &output)     // or in pieces
progress = try encoder.compress(lastChunk, into: &output, flush: .finish)
```
<!-- src: BytesCompression/Sources/BytesCompression/ZstdEncoder.swift doc comment (the example), `Parameters` (strategy, windowLog 10–27, hashLog, chainLog, minimumMatchLength, targetLength; `maximumLevel` 4; `httpWindowLog` 19), `init(level:windowLog:checksum:)`, `init(parameters:checksum:)`, `maximumCompressedSize(forByteCount:)`, `reset(contentSize:)`, `compressAll`, `compress(_:into:flush:)`; BytesCompression/Benchmarks/RESULTS-zstd-encoder.md "What it is" (single-segment frames; "RFC 9659 caps `zstd` content coding's window at 8 MB") -->
How it was made, and what it measured against libzstd, is in [Part II, section 8](#zstandard-encoding).

#### Reusable state, workspaces, and what allocates

A codec needs memory of its own: tables, a window, room for what it has read ahead. For a DEFLATE encoder that is about
1.5 MB. A server that compresses a small message at a time would allocate all of it again for each. So it is allocated
once, when the encoder or decoder is made, and `reset()` keeps it for the next stream. After that, encoding and
decoding allocate nothing.
<!-- src: Bytes/OPTIMIZATION.md (old version) §10 "Compression: DEFLATE and Brotli, both directions"; BytesCompression/Sources/BytesCompression/DeflateEncoder.swift ("Encoding allocates nothing after initialization") -->

Three codecs are less simple:

- **`ZstdDecoder`** makes its window when the first stream that needs one arrives, since a stream says how large it is.
  One that wants more than `maximumWindowSize` (128 MB unless you set it) is refused before anything is allocated.
- **`ZstdEncoder`** makes its window when it is first used in pieces. At level 3 its tables take 1,455,552 bytes, and
  with the window it comes to 2,110,912 for HTTP or 3,683,776 with the level's own.
  <!-- src: BytesCompression/Benchmarks/RESULTS-zstd-encoder.md "Memory (bytes)" table (level 3: tables 1,455,552; streaming 2,110,912 with w19, 3,683,776 with w21) and "What it is" "Allocations" bullet -->
- **The parallel codecs** allocate a little for each call, because starting work on other threads does: 11 times on 8
  lanes with Dispatch, 34 times as child tasks. Compressing itself doesn't.
  <!-- src: Bytes/Benchmarks/RESULTS.md "Zstandard decoding … Allocations"; "Parallel compression: a chunk scheduler instead of rounds" Allocation bullet; "2026-11-17, the proposals pass" ("Sync parallel DEFLATE allocates once more per call (11 → 12)") -->

Some algorithms need so much memory for so short a time that the caller should decide where it comes from. Such a
function takes it as a parameter, called a **workspace**. Scrypt, which turns a password into a key and is slow and
hungry on purpose, works in a table of 16 MiB at common settings. `Scrypt.deriveKey(…, scratch:into:)` uses the
memory you give it and allocates nothing, and `Scrypt.scratchByteCount(…)` says how much it needs.
<!-- src: Bytes/Sources/BytesCrypto/Scrypt.swift doc comment (N = 2¹⁴, r = 8) -->

None of this is taken on trust. Each workload that should not allocate is also a benchmark that counts the calls of
`malloc` and fails if there are more than its limit, so a change that adds one can't go unnoticed.
<!-- src: Bytes/Benchmarks/RESULTS.md "Allocation checks"; "Benchmark coverage pass (2026-11-19)" (gates combined into `Allocations:Read_all_workloads` and others; `Read: for-in Bytes (UInt8)` kept alone at threshold 1); AGENTS.md Lessons "Allocations: package-benchmark's malloc counter with a Thresholds/ file at 0 is the gate" -->

#### One decoder over every format: `Decompressor`

A `.zip` file says for each of its files how it was compressed, so a program that reads one learns the format while it
runs, and the next file may have another. It needs a decoder for each, kept for the next file that uses it, and a
`switch` to choose. Here that is for three formats:

```swift
struct PlainDecompressor: ~Copyable {
    enum Format { case deflate, brotli, zstd }
    private(set) var format = Format.deflate
    private var deflate: DeflateDecoder?                      // each made on first use, then kept
    private var brotli: BrotliDecoder?
    private var zstd: ZstdDecoder?

    mutating func reset(for format: Format) {
        self.format = format
        switch format {
        case .deflate: if deflate == nil { deflate = DeflateDecoder() } else { deflate!.reset() }
        case .brotli: if brotli == nil { brotli = BrotliDecoder() } else { brotli!.reset() }
        case .zstd: if zstd == nil { zstd = ZstdDecoder() } else { zstd!.reset() }
        }
    }

    mutating func decompressAll(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        switch format {
        case .deflate: try deflate!.decompressAll(input, into: &output)
        case .brotli: try brotli!.decompressAll(input, into: &output)
        case .zstd: try zstd!.decompressAll(input, into: &output)
        }
    }
}
```

It is correct, and it has only begun. Decoding in pieces needs a `switch` of its own, and so does giving memory back,
or asking whether the stream has ended. **`Decompressor`** is all of them, written once, for every format in the table
above except RAR's and the cabinets'. The format's name carries what the container knows about the stream, such as its
size, and `reset(for:)` starts one:

```swift
var decompressor = Decompressor()                                      // no state yet
try decompressor.reset(for: .xz(sizeHint: entry.uncompressedSize))     // zip's method 95: this format's state is made now
let progress = try decompressor.decompress(payload, into: &output)     // a ByteTransform-style streaming call

try decompressor.reset(for: .lzfse)                                    // whole buffers only: no streaming form
let consumed = try decompressor.decompressAll(segment, into: &output, decodedSize: rawSize)

let bytes = try decompressor.decompressAll(compressed, maximumSize: 64 << 20)   // or into a new array, bounded by the caller
```
<!-- src: BytesCompression/Sources/BytesCompression/Decompressor.swift `DecompressionFormat` and `Decompressor` doc comments (examples adapted; `decompressAll(_:maximumSize:decodedSize:)` compiled by the probe) -->

This costs one `switch` for each call and nothing else. Each call goes to the format's own decoder, whose loops are the
same as when you call it yourself: an `.xz` file takes 618 M instructions either way. A decoder is made when its format
first occurs, then kept, so a program that reads thousands of files allocates only for the first of each kind.
`releaseMemory()` frees them all when there will be nothing to decode for a while.

Four formats are decoded only whole: raw LZ4 blocks, LZVN, LZBITMAP, and LZRAVEN. `isStreamable` tells you before you
try. All others decode in pieces, and for them a `Decompressor` is a pipeline stage like any codec.
<!-- src: BytesCompression/Sources/BytesCompression/Decompressor.swift (`isStreamable`, `historySize`, `releaseMemory()`, `ResettableByteTransform`, "Each call goes to the format's own decoder … after one `switch`: their loops are unchanged"); Bytes/Benchmarks/RESULTS.md "Cleanups after the unification (2026-11-22, M1 Max; …)" bullet "Decompressor/DecompressionFormat" ("`Decompressor xz -6 dickens: 1 MiB out` (618 M, the same as `LZMA stream xz -6 dickens: 1 MiB out`) and `Allocations:Decompressor_every_format` (0)") -->

`Compressor` and `CompressionFormat` are the same for encoders: DEFLATE, Brotli, Zstandard, and Apple's LZFSE, LZVN, and
LZBITMAP. A web server that compresses each response in the format its client asked for needs exactly that. The figure
shows what is built on the two.
<!-- src: BytesCompression/Sources/BytesCompression/Compressor.swift `CompressionFormat`, `Compressor` doc comments; PACKAGES.md BytesCompression row -->

```mermaid
flowchart TD
    D["DeflateDecoder, BrotliDecoder, ZstdDecoder, BZip2Decoder, XZDecoder, LZ4, LZFSE, and the rest"] --> X["Decompressor: one switch over DecompressionFormat"]
    X --> C["ChunkedDecompressor: chunks of at most 1 MiB into two alternating buffers"]
    X --> P["BytesCompressionAsync: ParallelBlockDecoder, ParallelStreamSource, StreamBlockSource"]
    E["DeflateEncoder, BrotliEncoder, ZstdEncoder, LZFSE, LZVN, and LZBITMAP encoders"] --> Y["Compressor: one switch over CompressionFormat"]
```

`ChunkedDecompressor` decodes one stream into two buffers of its own in turn, at most 1 MiB at a time. While a consumer
writes one of them to disk, the next piece is decoded into the other. Its input can be the whole stream in memory, or
arrive in pieces, which is how an encrypted archive is decoded while it is decrypted. Our tools for `.zip` files and for
Apple's encrypted archives decode through it ([Part II, section 11](#nativeziparchive-the-kernel-is-the-limit) and
[NativeAEA](#nativeaea-a-decode-pipeline-against-a-file-system)).
<!-- src: BytesCompression/Sources/BytesCompression/ChunkedDecompressor.swift doc comment; GzipHeader.swift; PBZ.swift; ContainerFormats.swift; PACKAGES.md BytesCompression row -->

#### Crypto

An encrypted record is a piece of a buffer that a program has just received, and the decrypted bytes could go to the
same place. Apple's CryptoKit returns them as a new `Data` for each record. `BytesCrypto` works on spans, in place, and
allocates nothing. It is written in Swift, and uses the processor's instructions for AES, SHA, and carry-less
multiplication through C functions of one instruction each.

Its ciphers for messages are **authenticated** (the abbreviation is AEAD): `seal` encrypts and returns a **tag**, a
checksum that only the key's owner can make, and `open` checks the tag before it gives out a single byte. The table
lists what else there is. [CRYPTO-OPTIMIZATION.md, section
2](CRYPTO-OPTIMIZATION.md#2-the-apis-one-primitive-at-a-time) takes each in turn, against the code it replaces. Several
names are also CryptoKit's, so a program that imports both writes `CryptoKit.AES.GCM` for the other one.

| What for | Types |
|---|---|
| Encrypting data | `AESGCM`, `ChaCha20Poly1305`; `AES` by itself, for formats that use it in other ways; `ParallelCiphers` |
| Hashes, and hashes with a key | `SHA256`, `SHA384`, `SHA512`, `SHA3_256` and its relatives, `BLAKE2s`, `BLAKE2sp`, `SHA1` and `MD5` for old formats; `HMAC` |
| Keys from passwords or other keys | `HKDF`, `PBKDF2`, `Scrypt` |
| Signatures and key exchange | `P256`, `P384`, `P521`, `X25519`, `Ed25519`, `RSA`, `HPKE`, and `MLKEM768` against future quantum computers |
| Certificates | `X509Certificate`, `PEM`, `PKCS12` |
| TLS 1.3's keys and records | `TLSKeySchedule`, `TLSTrafficKeys`, `TLSRecordSealer`, `TLSRecordOpener` |
| Keeping secrets | `SecretBytes`, `secureZero`, `constantTimeEquals` |

<!-- src: Bytes/Sources/BytesCrypto/*.swift (public declarations) -->

### 13. `BytesBase64` and `BytesFoundation`

#### Base64

**Base64** writes binary data with 64 harmless characters, so that it survives in places made for text: mail, JSON, a
certificate file. Every three bytes become four characters. `BytesBase64` encodes and decodes it (RFC 4648) from an
`AlignedBytesReader` into an `AlignedBytesWriter`, with no allocation:

```swift
var reader = AlignedBytesReader(bytes.span)
var output = [UInt8](repeating: 0, count: Base64.encodedByteCount(of: bytes.count))
var span = output.mutableSpan
var writer = AlignedBytesWriter(&span)
try Base64.encode(&reader, into: &writer)

let text = Base64.encodedString(bytes.span.bytes, alphabet: .urlSafe, padding: false)   // one allocation: the String
let back = try Base64.decodedBytes(text)                                                // throws LocatedBytesError
```

<!-- src: Bytes/Sources/BytesBase64/Base64.swift doc comment, encodedString; Decoding.swift decodedBytes -->

Decoding is strict, and all or nothing. Every character must be one of the 64, the padding at the end must be exact, and
the bits that the last character doesn't need must be zero. So no two texts decode to the same bytes, which matters
wherever a text is compared or signed. An error says what is wrong and where, and the reader and the writer are then
back where they started. `decode(ignoringWhitespaceIn:into:…)` allows line breaks, as certificate files have them.
<!-- src: Bytes/Sources/BytesBase64/Decoding.swift doc comment; Bytes/Sources/Bytes/BytesReader.swift LocatedBytesError -->

#### Base64 without the API: a table and a loop over 3-byte groups

**The algorithm.** Three input bytes `aaaaaabb bbbbcccc ccdddddd` are 24 bits, which regroup as four 6-bit values,
`aaaaaa`, `bbbbbb`, `cccccc`, `dddddd`, each mapped to one of 64 characters. Plain Swift does exactly that, a group at a
time:

```swift
func plainBase64(_ bytes: [UInt8]) -> String {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    var output: [UInt8] = []
    output.reserveCapacity((bytes.count + 2) / 3 * 4)
    var index = 0
    while index + 3 <= bytes.count {
        let (a, b, c) = (bytes[index], bytes[index + 1], bytes[index + 2])
        output.append(alphabet[Int(a >> 2)])
        output.append(alphabet[Int((a & 0b11) << 4 | b >> 4)])
        output.append(alphabet[Int((b & 0b1111) << 2 | c >> 6)])
        output.append(alphabet[Int(c & 0b11_1111)])
        index += 3
    }
    switch bytes.count - index {                          // the last 1 or 2 bytes: 2 or 3 characters, then "="
    case 1:
        let a = bytes[index]
        output.append(alphabet[Int(a >> 2)])
        output.append(alphabet[Int((a & 0b11) << 4)])
        output.append(contentsOf: [UInt8(ascii: "="), UInt8(ascii: "=")])
    case 2:
        let (a, b) = (bytes[index], bytes[index + 1])
        output.append(alphabet[Int(a >> 2)])
        output.append(alphabet[Int((a & 0b11) << 4 | b >> 4)])
        output.append(alphabet[Int((b & 0b1111) << 2)])
        output.append(UInt8(ascii: "="))
    default:
        break
    }
    return String(decoding: output, as: UTF8.self)
}
```

This is correct (it agrees with `Base64.encodedString` for every length from 0 to 199 and with RFC 4648's example), and
it is the "scalar table loop" in the comparison below. Decoding is the same loop the other way: a 256-entry table
from character to value (0xFF for a character not in the alphabet), four lookups, a branch per lookup for the invalid
and padding cases, three bytes out.

The machine code says why it is slow (Xcode 27.3's Swift 6.4.4 at `-O`). The loop takes **70 instructions for each group
of 3 bytes**, and one call, because `append` has to make sure that nobody else uses the array. If the output array has
its full size from the beginning, and the loop writes into it (`output[written] = …`), that falls to **55**. 22 of those
belong to bounds checks. It is still 18 instructions for each byte. The vector loop below takes **32 for 48 bytes**, or
0.67.
<!-- src: probe ~/Scratch/docs-split.noindex/probes/opt-toolkit-b/plain/plainbase64.s (encodeGroups loop 0x188–0x29c, 70 instructions with one call to isUniquelyReferenced; encodeGroupsSized loop 0x414–0x4ec, 55 instructions, 11 bounds checks, 22 with the compares; Xcode 27.3 Swift 6.4.4, -O); Bytes/Benchmarks/RESULTS-base64.md "Current" (32 per 48-byte block) -->

The compiler can often make vector code out of a plain loop, and here it can't. Every character comes from a table, each
from another place, and the processor has no instruction that loads from many places at once. The vector loop below uses
a table lookup that works inside registers. A version for other processors does without a table.

#### The vectorized encoder

The whole job of the plain loop is moving 6 bits at a time to the right place and looking them up. Both can be done for
16 bytes at once, if the bytes are first sorted: all first bytes of the 3-byte groups in one vector, all second bytes in
another, all third bytes in a third. Then each of the four 6-bit values is a shift or two of a whole vector. In Swift,
for one block of 48 bytes:

```swift
let source = bitCast(block, to: InlineArray<3, SIMD16<UInt8>>.self)
let (first, second, third) = ByteLanes.deinterleave(source[0], source[1], source[2])   // what ld3 does, in registers
let (c0, c1, c2, c3) = ByteLanes.interleave(                                            // zips
    ByteLanes(first &>> 2).lookup(in: table),                                           // tbl: 6-bit value → character
    ByteLanes((first &<< 4 | second &>> 4) & 0b11_1111).lookup(in: table),
    ByteLanes((second &<< 2 | third &>> 6) & 0b11_1111).lookup(in: table),
    ByteLanes(third & 0b11_1111).lookup(in: table))
```

<!-- src: Bytes/Sources/BytesBase64/Base64.swift encodeBlock -->

`deinterleave` does the sorting: lane *i* of `first` is byte 3*i* of the block. `lookup` turns 16 values into 16
characters with one instruction, `tbl`, which holds the 64 characters in four registers. `interleave` puts the four
vectors of characters back into the order of the text.

<!-- viz: opt-toolkit-b-base64-lanes -->
The kernel on the first 12 bytes of `"Many hands make light work."` (a real block is 48 bytes and three vectors; the
lanes work the same):

| Stage | Instruction family | Result |
|---|---|---|
| input | load | `M a n y ␠ h a n d s ␠ m` (4 groups of 3 bytes) |
| `deinterleave` | `ld3`'s job | `first` = `M y a s`, `second` = `a ␠ n ␠`, `third` = `n h d m` |
| sextets | shifts and masks on whole vectors | four vectors of 4 values, one per output position |
| `lookup(in: table)` | `tbl` | the four vectors of characters |
| `interleave` | `zip`s, folded by LLVM into `st2` stores | `T W F u e S B o Y W 5 k c y B t` |
<!-- /viz -->

Compiled, that is 32 instructions for each block, and about 9.5 cycles. The input is a span whose elements are whole
blocks ([section 1](#1-borrowed-memory-spans-and-inlinearray)), so one bounds check before the loop covers all of it.
[FOUNDATIONS.md, section 3.8](FOUNDATIONS.md#38-a-worked-example-the-base64-encoding-kernel) goes through the loop an
instruction at a time.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): Base64Benchmarks row "Encode 1 MB: Bytes (BytesReader → BytesWriter)", 20.39 GB/s at 4.02 GHz and 32.0 instructions per block; Bytes/Benchmarks/RESULTS-base64.md "Current" bullets ("Per block … 32 per 48-byte block, at about 9 cycles per block"); disassembly of Base64.encodeBlocks in Bytes/.build/agent-tools/BytesBase64.o -->

Encoding throughput on one core, in GB/s of input. **simdutf** is a C++ library of vectorized text conversions, and the
fastest Base64 we know. The distance to look at is between the first two columns, and how it changes with the size:

<!-- viz: opt-toolkit-b-base64-bars -->
| Input | simdutf | `BytesBase64` | Foundation `base64EncodedData()` | scalar table loop |
|---|---|---|---|---|
| 64 B | 8.93 | 5.96 | 0.68 | 0.87 |
| 1 KB | 22.5 | 19.4 | 2.50 | 0.88 |
| 1 MB | 23.9 | 21.2 | 3.21 | 0.88 |
<!-- /viz -->

<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-31, evening: Base64 against simdutf and Foundation", the run's rows "Encode 64 B / 1 KB / 1 MB" (4 MiB an iteration): Bytes (BytesReader → BytesWriter) 704.0 / 216.19 / 197.89 µs, simdutf 469.76 / 186.75 / 175.23, Foundation 6,189.1 / 1,677.3 / 1,307.6, scalar table 4,829.2 / 4,788.2 / 4,784.1 -->

simdutf is ahead in every row. On 95 bytes and more, where the loop is what counts, ours takes 8 to 16% more cycles. On
40 to 64 bytes it takes 18 to 48% more, and there the call and the last partial block count. The other loop has an
advantage that Swift can't copy: `ld3` and `st4`, single instructions that sort three vectors apart while loading and
weave four together while storing. Code written with Swift's vector types has no way to ask for them. We wrote a C loop
with them to see what they are worth, and it reached 23.1 GB/s where ours read 21.5 in the same run. What limits both is
how many table lookups the core can start; [Part II](#case-study-the-base64-encoders-kernel) takes our loop apart step
by step.
<!-- src: Bytes/Benchmarks/RESULTS-base64.md "The ceiling: a C kernel with ld3 and st4" (23.1; kernel table 21.8) -->

**Processors without `tbl`** get a different algorithm. It computes each character instead of looking it up. The 64
characters are five ranges (`A` to `Z`, `a` to `z`, the digits, and two single ones), so a character is its value plus
an offset that depends on the range. An `if` for each range would become a branch, and the compiler can't make vector
code of that. So each test is arithmetic: a subtraction and a shift give a mask of all ones or all zeros, and the mask
switches an offset on or off. The compiler turns this loop into vector code by itself, and on Apple silicon it runs at
9.0 GB/s:
<!-- src: Bytes/Benchmarks/RESULTS-base64.md "How it got here" row 1; Bytes/Sources/BytesBase64/Base64.swift doc comment -->

```swift
static func character(_ value: UInt8, _ deltas: (UInt8, UInt8)) -> UInt8 {
    let from26 = mask(value, atLeast: 26)
    let from52 = mask(value, atLeast: 52)
    let from62 = mask(value, atLeast: 62)
    let from63 = mask(value, atLeast: 63)
    return value &+ 65 &+ (from26 & 6) &+ (from52 & 181) &+ (from62 & deltas.0) &+ (from63 & deltas.1)
}

static func mask(_ value: UInt8, atLeast bound: UInt8) -> UInt8 {
    0 &- ((value &+ (128 &- bound)) &>> 7)                // 0xFF if value >= bound, else 0
}
```

<!-- src: Bytes/Sources/BytesBase64/Base64.swift character(_:_:) and mask(_:atLeast:) (the doc comments' explanation, attributes dropped) -->

**Decoding** runs at 14.1 GB/s of decoded bytes at 1 MB (18.8 GB/s of text), 13.8 at 16 KB, and 12.7 at 1 KB. There it
is ahead of simdutf, in 0.47 to 0.87 of its cycles, for every input but text broken into lines, where it takes 1.14 of
them.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-31, evening: Base64 against simdutf and Foundation" (Decode 9 of 10 ahead, 0.47 to 1.14); the run's rows "Decode 1 KB / 16 KB / 1 MB" 331.26 / 304.13 / 297.21 µs for 4 MiB decoded -->

Decoding takes the same steps backwards, 64 characters at a time, with one more problem: a character may be invalid, and
testing each would cost a branch. So the loop

- sorts the characters into four vectors, by their place in a group of four;
- looks up each character's 6-bit value, and gets 0xFF for one that isn't in the alphabet;
- ORs all the values into an accumulator, which is tested once, after the loop: only a 0xFF can have set its top bits;
- shifts and ORs the four vectors of values into three vectors of bytes;
- puts the bytes in order with three lookups.

**The lookup** is the interesting part, because a table for every possible byte would have 256 entries, and one `tbl`
reaches 64 at most. The alphabet, though, lies between `+` (43) and `z` (122) in the ASCII table, so 80 entries are
enough: one lookup of 64 and one of 16. What counts here is not how many instructions that is but how many
**micro-ops**, the smaller steps into which the core splits an instruction: a lookup takes more of them the more
registers its table fills. The whole loop has 61 for 64 characters. On four vector pipes that makes 15.25 cycles, and it
measures 15.2. With a table of 128 entries it is 69, and the smaller table gained 11%.
<!-- src: Bytes/Benchmarks/RESULTS-base64.md "Decoding" "The kernel" and tables -->

A last trick saves one more. `tbl` gives 0 for an index outside its table, while the loop needs 0xFF for an invalid
character. Setting that up costs an instruction and a slower kind of lookup. So the table is stored with every bit
inverted: an invalid character is 0 both inside the table and outside it, and one inversion at the end (`mvn`) makes the
values right and turns 0 into 0xFF. On the M1 Max, where we measured it, that saves 8.5% of the time at 1 MB.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27, later: … Base64's complemented window (M1 Max)" table (baselines b64-old-1 → b64-new-2); Bytes/Benchmarks/RESULTS-base64.md "2026-11-27: a complemented decoding window (M1 Max)"; Bytes/Sources/BytesBase64/Decoding.swift values(of:_:) and DecodingWindow comments -->

**Text in lines** (email's and PEM's, 64 or 76 characters and a line break) is a chain in disguise. Where the next line
starts depends on where this line's break was found, about 25 cycles during which nothing else can go on. So the decoder
takes each line to be as long as the first, with the same break after it. If the guess is wrong, a line break lands
inside a line and shows up as an invalid character, and the text is decoded again with a look at every character. The
next line no longer waits for this one, and text in lines decodes 2.4 times as fast.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-31: Base64 in lines, a line at a time" (4,940 → 2,042 thousand cycles); LESSONS.md "Where ours lost on the M3 Ultra, and why", third bullet -->

Against Foundation's `Data(base64Encoded:)`, decoding is 4.4–5.5x as fast from 1,000 bytes up, and 6.3–6.9x as fast as a
plain loop with a table. If you write that loop yourself, copy the table into a local variable first. Read from a lazy
global, which asks at every access whether it has been set up, the loop runs 8–9x slower.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): Base64Benchmarks rows "Decode {1000 B, 1 KB, 16 KB, 1 MB, 64 MB}: Bytes (BytesReader → BytesWriter)" against ": Foundation Data(base64Encoded:)" and ": Scalar table" (3.8–5.2x; 5.5–6.2x); Bytes/Benchmarks/RESULTS.md "Improvements against speed-after" (Scalar table rows −56%, 9x: the benchmark's reference decoder, not Bytes) -->

#### `BytesFoundation`

Foundation's `Data` lets you read its bytes as a span, but there is no way to append a span to one, or to make one from
a span. You write `bytes.withUnsafeBytes { Data($0) }`, which is correct, and puts an unsafe closure wherever it is
needed. `BytesFoundation` has it once, as `Data(copying:)` and `append(copying:)`. It is a module of its own, of about
30 lines, so that Bytes doesn't depend on Foundation, which a small program would pay for at every start.
<!-- src: Bytes/Sources/BytesFoundation/Data.swift -->

### 14. Macros: `@BitFields` and `@BinaryRecord`

A header of ten fields is ten reads, ten writes, and a size, and all of them have to agree. That is work for a machine.
What a person knows about the header is a list: field, position, width, byte order. An **attached macro** is a plugin of
the compiler that reads such a declaration and adds source code to it while the program is compiled. The macros in
`BytesMacros` turn the list into the parser and the writer that a person would write. They are a module of their own,
because a program with macros has to build swift-syntax, the large library that such plugins are made with.
<!-- src: Bytes/Sources/BytesMacros/Macros.swift header comment; Bytes/Sources/Bytes/Bytes.docc/WritingParsers.md "Records and the macros" -->

```swift
@BitFields(Byte.self, reserved: 0...0)                  // bit 0 must be 0
struct ConnectFlags {
    @Flag(bit: 7) var userName: Bool
    @Field(bits: 3...4) var willQoS: QualityOfService   // an enum with UInt8 raw values
    @Flag(bit: 1) var cleanStart: Bool
}

@BinaryRecord(.littleEndian)
struct LocalFileHeader {
    @Field(Byte4.self, expecting: 0x0403_4B50) var signature: UInt32
    @Field(Byte2.self) var versionNeeded: Int
    var flags: GeneralPurposeFlags                      // a @BitFields type, or another record
    @Field(Byte2.self) var method: CompressionMethod    // an enum with integer raw values
}

let header = try reader.read(LocalFileHeader.self)      // throws for a bad signature or an enum with no case
try writer.write(header)
```

<!-- src: Bytes/Sources/BytesMacros/Macros.swift doc comments -->

`@BitFields` is for several values packed into one number, and `@BinaryRecord` for fields one after another. Either
makes an initializer that takes the fields' values, one that parses them, and a function that writes them. A record also
gets its size, `byteCount`, as a constant. Parsing checks what the declaration says: reserved bits, expected values, and
that an enum has a case for what it finds.

Old formats have habits of their own, and records know some of them. Many begin with a fixed signature: `@Magic(ascii:
"xar!")` checks it when parsing and writes it when writing. Some store numbers as digits, as cpio's headers do: that is
`@Field(octal: 6)` or `@Field(hex: 8)`. And some come in both byte orders: a record declared without one is read in the
order of the reader that reads it ([section 5](#5-structure-sections-length-prefixes-leb128-records-text-dates)).
<!-- src: Bytes/Sources/BytesMacros/Macros.swift doc comments (Magic, Field(octal:), Field(hex:), BitFields, BinaryRecord) -->

#### A record without the macro

By hand, a parser is a function of offsets and shifts, and a second function writes the same fields in the same order.
Here is one for a record of 13 bytes with a byte of flags. It checks once that 13 bytes are there, and then loads
without further checks:

```swift
struct PlainHeader {
    var signature: UInt32
    var version: UInt16
    var userName: Bool
    var qos: UInt8
    var method: UInt16
    var size: UInt32

    enum ParseError: Error { case truncated, badSignature, reservedBit, badQoS }

    init(parsing bytes: RawSpan, at offset: Int) throws(ParseError) {
        guard bytes.byteCount - offset >= 13 else { throw .truncated }                  // one check for the record
        signature = UInt32(littleEndian: bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt32.self))
        guard signature == 0x0403_4B50 else { throw .badSignature }
        version = UInt16(littleEndian: bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset + 4, as: UInt16.self))
        let flags = bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset + 6, as: UInt8.self)
        guard flags & 0b1 == 0 else { throw .reservedBit }                              // reserved bit 0
        userName = flags & 0b1000_0000 != 0
        qos = flags >> 3 & 0b11
        guard qos != 3 else { throw .badQoS }                                           // an enum with no case 3
        method = UInt16(littleEndian: bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset + 7, as: UInt16.self))
        size = UInt32(littleEndian: bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset + 9, as: UInt32.self))
    }
}
```

It is as fast as it can be, and everything in it is yours to keep right. The offsets `4`, `6`, `7`, `9` and the size
`13` are sums: add a field, and every later offset and the check change. If the check is wrong, the loads read past the
end, since nothing else looks. The writer needs the same offsets and shifts in a second function, and nothing makes the
two agree. A declaration states each fact once, and the macro writes both functions from it.

#### What it generates

You can see what a macro has written: Xcode shows it with "Expand Macro". For a record it is this, abridged. Note
where `record` is made: the only bounds check is there.

```swift
// @BinaryRecord(.littleEndian) struct Header { @Field(Byte4.self, expecting: …) var signature … }
@inline(always) init<Mode: BytesCursorMode>(parsing reader: inout GenericBytesReader<Mode>) throws(BytesError) {
    let start = reader.position
    var record = AlignedBytesReader(try reader.read(byteCount: Self.byteCount))   // ONE bounds check for the record
    do throws(BytesError) {
        let signature = try record.read(UInt32.self, as: Byte4.self, .littleEndian)
        guard signature == 0x0403_4B50 else { throw .mismatch }
        self.signature = signature
        self.version = try record.read(Int.self, as: Byte2.self, .littleEndian)
        …                                                                         // one read per field
        try self.validate()                                                       // your own checks, if you declare any
    } catch {
        reader.rewind(to: start)                                                  // a failed read consumes nothing
        throw error
    }
}
```

<!-- src: Bytes/Tests/BytesMacrosTests/ExpansionTests.swift `record()` expansion (abridged) -->

So the generated parser does what the hand-written one does, one check and then the loads, and does it with calls that
are checked. Each field's read has a bounds check of its own in the source. But the cursor was made with a constant
length, so the optimizer can see that none of them can fail, and removes them ([section
5](#5-structure-sections-length-prefixes-leb128-records-text-dates)).

<!-- viz: opt-toolkit-b-macro -->
Each declaration and what it expands to (abridged). <!-- web -->The figure pairs each field with the generated lines that read, write,
and size it:<!-- /web --><!-- book: Each field, with the generated lines that read, write, and size it: -->

| Declaration | Generated |
|---|---|
| `@BitFields(Byte.self, reserved: 0...0)` | `init(rawValue:)` begins with `rawValue.requireZero(BitField<Int>(bits: 0 ... 0))` |
| `@Flag(bit: 7) var userName: Bool` | `self.userName = rawValue[BitFlag(bit: 7)]` and `raw[BitFlag(bit: 7)] = userName` |
| `@Field(bits: 3...4) var willQoS: QualityOfService` | `try rawValue.value(of: BitField<QualityOfService>(bits: 3 ... 4))` and the matching store |
| `@BinaryRecord(.littleEndian)` | `byteCount` is the fields' sizes summed; `init(parsing:)` takes `Self.byteCount` bytes with one check |
| `@Field(Byte4.self, expecting: 0x0403_4B50) var signature: UInt32` | a read, then `guard signature == 0x0403_4B50 else { throw .mismatch }` |
| `@Field(Byte2.self) var version: Int` | `record.read(Int.self, as: Byte2.self, .littleEndian)` and `writer.write(version, as: Byte2.self, .littleEndian)` |
| `var flags: ConnectFlags` | `try ConnectFlags(parsing: &record)` and `flags.write(to: &writer)` |
<!-- /viz -->

#### Generated code must be forced inline

There is one catch, and every macro that generates fast code will meet it. A generated initializer is a function like
any other, and the compiler decides whether to copy it into its caller. For a record of 17 fields it decides against it.
Then all 17 values travel through memory on their way back, and parsing the list of files in a `.zip` archive takes
about 1.5x the instructions of a parser written by hand. Neither the declaration nor the generated code shows that. So
the macro puts `@inline(__always)` on what it generates, and the two counts are equal.
<!-- src: Bytes/Sources/BytesMacrosPlugin/BinaryRecordMacro.swift (`inlinable` string); AGENTS.md Lessons "Generated code needs @inline(__always)"; Bytes/OPTIMIZATION.md (old version) §10 "Macros" -->

The table compares it with Apple's package for the same purpose, `swift-binary-parsing`, on 2,000 entries of such a
list. In both libraries, look at what reading a record as a whole saves over reading its fields one at a time:

| Parser | Instructions |
|---|---|
| `@BinaryRecord` (and the hand-written fixed-record parser) | 143 K |
| Bytes, field by field | 263 K |
| `swift-binary-parsing`'s `ParserSpan`, fixed records | 317 K |
| `ParserSpan`, field by field | 419 K |

<!-- src: BinaryParsingComparison/COMPARISON.md "Same work, only the library differs" (bpc-1206-final, M3 Ultra) -->

None of them allocates.

If you write a macro yourself: a package manifest with a `.macro` target needs `import CompilerPluginSupport`. Without
it the error is "unable to type-check this expression in reasonable time", which says nothing of the cause.
<!-- src: Bytes/Package.swift comment; AGENTS.md Lessons ".macro targets need import CompilerPluginSupport" -->

### 15. Builds and traits: optimized, `Portable`, and no-C

The fastest version of a loop often uses an instruction that only some processors have. What runs on the others must be
correct, and should not be an embarrassment. But on the machine that the library is written on, nobody ever sees it. So
the fallbacks can be built on Apple silicon too, where they are tested and measured like everything else.

The switch for that is a **package trait**, an optional feature that a package's users turn on or off. There is one for
each group of special instructions, and all three are on by default:

| Trait | What it is for |
|---|---|
| `NEONShuffle` | vector lookups and shuffles: `tbl`, `tbx`, `uzp`, `zip` ([section 7](#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon)) |
| `HardwareCRC` | checksums: `pmull`, `eor3`, `crc32x`, `udot` ([section 8](#8-checksums-crc32-adler32-crc64-xxhash64-runningchecksum)) |
| `HardwareCrypto` | the instructions for AES and SHA, and the carry-less multiply as AES-GCM uses it |
| `Portable` | pretends that the processor has none of these, so that the fallbacks are compiled instead |

<!-- src: Bytes/Package.swift traits; BytesCompression/Package.swift traits (mirrors Bytes' and passes them on) -->

That makes three builds: **optimized**, which Apple silicon gets; **portable** (`--traits Portable`), which other
processors get; and **portable-no-c** (`--disable-default-traits`), which has no C in it at all. Give each a
`--scratch-path` of its own, and changing between them doesn't build everything again.
<!-- src: Bytes/Package.swift comment; Bytes/bench (usage and the portable-subset filters); BytesCompression/Package.swift traits comment -->

In the code, a condition decides while compiling, so a program contains one of the versions and never asks which:

```swift
static func _update(_ state: UInt32, _ bytes: RawSpan) -> UInt32 {
    #if HardwareCRC && arch(arm64) && !Portable
    _hardwareUpdate(state, bytes)          // pmull folding
    #else
    _tableUpdate(state, bytes)             // braided tables
    #endif
}

static var isLookupVectorized: Bool {      // ByteLanes: is lookup(in:) a single tbl?
    #if NEONShuffle && arch(arm64) && !Portable
    true
    #else
    false
    #endif
}
```

<!-- src: Bytes/Sources/Bytes/CRC32.swift _update; Bytes/Sources/Bytes/ByteLookup.swift isLookupVectorized -->

If your own package has such a switch over C code, one detail is easy to miss. A `static inline` function in a C header
is compiled by every Swift module that uses it, not by the C target that it belongs to. A define that is set on the C
target therefore changes nothing for them. Each Swift target needs it too (`-Xcc -DNAME`), and so does a program that
inlines code from the package.
<!-- src: Bytes/Package.swift comments on `portableCSettings` and `portableSwiftSettings` (BYTES_PORTABLE, through `unsafeFlags`); AGENTS.md Benchmarks section -->

#### Why emulating `tbl` is no fallback

The natural fallback for an instruction is a function that does the same with others. For `tbl`, which looks up 16 bytes
in a table at once, that is a loop over the 16: compare, branch, load, and insert, about 200 instructions in place of
one.

```c
for (int lane = 0; lane < 16; lane++) {
    result[lane] = index[lane] < count ? table[index[lane]] : 0;     // bytes_table_portable
}
```

<!-- src: Bytes/Sources/Bytes/ByteLookup.swift `ByteLanes._lookup` (the lane-at-a-time fallback, in Swift now; the header's `bytes_table_portable` it replaced had the same loop); Bytes/OPTIMIZATION.md (old version) §9 "An emulated instruction is no fallback" (about 200 instructions) -->

That is correct, and it ruins whatever is built on it. An algorithm that uses `tbl` was designed for a lookup that is
nearly free. Our code that unpacks integers of 3, 5, 6, or 7 bytes is one. On the emulation it runs **37–113x slower**
than with the instruction, and 15–54x slower than a plain Swift loop that doesn't shuffle at all. So an algorithm made
for one processor's instruction belongs behind a check that the instruction is there, and elsewhere the answer is a
*different algorithm*, not an emulation.
<!-- src: AGENTS.md Lessons "Emulating a lookup that's one instruction on one CPU is no portable fallback" -->

The portable builds have two of those, and they close most of the gap. Integers of odd widths are unpacked with shuffles
whose pattern is a constant, which the compiler can translate for any processor ([section
7](#7-scanning-and-shuffles-bytelanes-bytematches-groupshuffle-cbytesneon)). And CRCs run as several chains through
tables ([section 8](#8-checksums-crc32-adler32-crc64-xxhash64-runningchecksum)), 9x slower than `pmull` where a plain
table loop is 30x.

Writing a second algorithm can even teach you something about the first. Where a loop takes the integers one vector at a
time (`for`-`in`), the portable version turned out to be the faster one on Apple silicon too, so all builds use it
there.

<!-- src: Bytes/OPTIMIZATION.md (old version) §10 "Three builds: NEON, portable C, Swift only"; Bytes/Benchmarks/RESULTS.md "2026-11-12: fast portable builds" -->

The result, in µs for the same work in the three builds. Reading is as fast without a single special instruction; look
for the two rows where it is not:

<!-- viz: opt-toolkit-b-builds-bars -->
| Workload | Optimized | Portable | No C | Portable, with the lookup emulated |
|---|---|---|---|---|
| bulk read `Byte3`, 4 MB | 91 | 94 | 93 | 8,485 |
| bulk read `Byte5`, 4 MB | 102 | 106 | 106 | 10,500 |
| generating write `Byte3`, 4 MB | 105 | 202 | 200 | 6,699 |
| CRC-32, 256 KB × 128 | 453 (`pmull`) | 4,198 | 4,090 | 14,000 |
<!-- /viz -->
<!-- src: Bytes baselines m3u-1205-after, m3u-1205-after-portable, and m3u-1205-after-portable-no-c (M3 Ultra; the newest run of all three builds), rows "Bandwidth: read(_:_:into:) Byte3 / Byte5, in cache (4 MB)", "Write: Byte3, in cache (4 MB)", "CRC-32 checksum(_:), 256 KB", Time p50; the emulated column: Bytes/Benchmarks/RESULTS.md "2026-11-12: fast portable builds" table -->

Over 337 benchmarks, the portable build takes 1.02 times as long as the optimized one (the geometric mean), and with the
lookups emulated it took 1.59 times. Two gaps remain: writing integers of odd widths, which goes through memory there
and takes up to twice as long, and CRC-32 without `pmull`.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-12: fast portable builds" table (rows: Bulk read Byte3, Byte5, forEach summing Byte5, Generating write Byte3, CRC-32 256 KB) -->

The M1 Max says the same: over 200 benchmarks, most of them of reading and writing, the three builds are within 1.4% of
each other.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-19, M1 Max against M3 Ultra" "The three builds on M1 Max" (instructions +3.2% for the portable builds on both chips; no CRC-32 or SHA rows) -->

**Cryptography is the exception**, because there the instruction is also a *security* feature. AES replaces bytes
through a table, and which entries a program reads depends on the key. Those entries are then in the cache, where
another program can find out which they are by timing its own reads. The processor's AES instructions have no such
table. So the portable version can't use one either. It computes the table's entries out of ANDs and XORs, for four
blocks at once (**bitslicing**), and that takes the same time whatever the key is. It is slower, and safe on any
processor. [CRYPTO-OPTIMIZATION.md, section
3.12](CRYPTO-OPTIMIZATION.md#312-the-portable-builds-bitsliced-aes-ghash-by-integer-products-renamed-rounds) explains
it, and what replaces `pmull`.
<!-- src: Bytes/Sources/BytesCrypto/AESBitsliced.swift; AESGCM.swift header and FieldElement.multiplyByIntegerProducts; CryptoComparison/RESULTS.md "2026-11-28: phase 9, the portable builds" -->

### 16. The rest of the package, and where it is explained

The layers above are what the other libraries are made of. Each of those has a page of its own; here is what each is
for, and which of the techniques in this document it leans on most.

- **JSON: `BytesJSON`.** It looks at 64 bytes of text at a time and makes an index of every quote, comma, and bracket,
  and then reads values by following the index. The result is a tree (`JSONValue`), values read in place, or your own
  types: through `Decodable`, or with the `@JSONRecord` macro, which writes a type's reader and writer and needs no
  `Codable`. `BytesJSONAsync` reads lines and arrays on several cores. Visiting every value of 20 common test files runs
  at 2.5 GB/s on one core, against 2.3 for simdjson's fastest mode, which checks only what it passes. [Vectorized JSON
  in Swift](JSON.md) explains it. It is [section 7](#byteblock-64-bytes-tested-into-one-mask)'s 64-byte mask taken as
  far as it goes.
  <!-- src: JSONComparison/RESULTS.md "2026-12-31: everything on the M3 Ultra", first table, row "walk" (2.52 against 2.30); Bytes/Package.swift products BytesJSON, BytesJSONMacros, BytesJSONAsync -->
- **Images: `BytesImage`**, a package beside Bytes. It decodes and encodes PNG into memory that the caller provides. A
  PNG is a DEFLATE stream of rows, each stored as differences from its neighbors, and undoing those differences 16 rows
  at a time is what makes it fast: 544 million pixels a second on one core over a suite of 104 images, 1.4 times the
  next decoder. [Fast Images in Swift](../BytesImage/WRITEUP.md) explains it.
  <!-- src: ImageComparison/RESULTS.md "Everything on the M3 Ultra (2026-12-31)", first bullet (544, 1.36 times zune-png); AGENTS.md row BytesImage ("16 rows unfiltered at once", 104 images) -->
- **Networking: `BytesTLS`, `BytesQUIC`, and `BytesSockets`.** A TLS client and a QUIC client that take received bytes
  in and hand bytes to send out, and never touch a socket themselves, so that tests can drive them without a network and
  a program can put any loop under them. `BytesSockets` is that loop's part: readiness from the kernel, datagrams in
  batches, addresses, and lookups. [Fast Networking in Swift](NETWORKING.md) explains all three.
  <!-- src: Bytes/Package.swift products; AGENTS.md row Bytes ("a TLS client without I/O", "a QUIC v1 client without I/O", BytesSockets) -->
- **HTTP: `HTTPBytes`**, another package, is [the case study of Part II](#12-case-study-httpbytes), and
  [Fast HTTP Networking in Swift](../HTTPBytes/WRITEUP.md) is its page.
- **Command-line tools: `BytesCommandLine` and `BytesTerminal`.** Options read as C's `getopt_long` reads them, numbers
  and times as C reads and writes them, and a password prompt. They exist because a tool that loads Foundation for these
  pays for it at every start.
  <!-- src: AGENTS.md row Bytes (BytesCommandLine, BytesTerminal) and "Shared designs" ("either costs every launch 12 M instructions") -->

And in Bytes itself, a few types that the sections above don't need but a program may:

| Type | What it is |
|---|---|
| `IPAddress` | an IPv4 or IPv6 address, parsed from its text |
| `InternetChecksum` | the sum in the headers of IP, TCP, UDP, and ICMP |
| `UTF16Text` | UTF-16 in either byte order, its end found, converted to UTF-8 |
| `SpareBuffers` | buffers that many seldom busy connections share, lent by one owner |
| `HeapBlock` | a value kept on the heap only while a phase needs it, such as a connection's handshake |
| `ReceiveWindow` | how much a sender may send ahead, following what the path between the two holds |
<!-- src: Bytes/Sources/Bytes/IPAddress.swift, InternetChecksum.swift, UTF16Text.swift, SpareBuffers.swift, HeapBlock.swift, ReceiveWindow.swift (doc comments) -->

## Part II. Techniques, by problem

[Part I](#part-i-the-bytes-toolkit-bottom-up) describes what each Bytes API does. This part is organized the other way
round: by the problem a fast program has to solve, and the technique that solves it. The examples come from code we had
to make fast: the codecs, the cryptography, and the projects built on Bytes. Every section follows the same shape: what
goes wrong, why the processor or the compiler behaves that way, the fix, what it measured, and when not to use it.
Numbers are from an Apple M3 Ultra unless a paragraph or a table says otherwise.
<!-- src: Bytes/OPTIMIZATION.md (2026-11-27) Part III introduction; Bytes/Benchmarks/RESULTS.md header "M3 Ultra" -->

Two habits run through every section. First, we read the machine code, and don't trust a timing alone. A disassembly
(`xcrun objdump -d` prints one for any compiled file) shows whether a loop handles one value at a time or sixteen, and
whether a small function was compiled into its caller or is still a call ([FOUNDATIONS.md,
"Measuring"](FOUNDATIONS.md#5-measuring)).
<!-- src: AGENTS.md "Ground rules" "Check the machine code" -->
Second, we count instructions and measure time, because the two can disagree. A processor works on several instructions
at once, and a loop takes as long as its longest chain of steps that wait for each other (its **critical path**). Remove
an instruction that nothing waited for, and the time stays the same. Add one that shortens the wait, and the loop gets
faster. Both happen below. Instruction counts are still worth having: they are the same in every run, while times drift
by 5–10% between runs minutes apart.
<!-- src: AGENTS.md "Compare times only within one interleaved run" -->

### 1. Keep hot state in registers

#### The problem

A loop that adds up a million numbers can be several times as slow as it has to be, from the same source line, depending
on where the compiler keeps the sum: in a register, or in memory. Nothing in the Swift source says which.

A processor computes only on values in **registers**, a few dozen slots inside the core ([FOUNDATIONS.md, "Registers and
the register file"](FOUNDATIONS.md#13-registers-and-the-register-file)). A variable that lives in memory instead has to
be loaded before each use and stored after each change. Worse, each round of the loop then waits for the store of the
round before, which takes a few cycles to come back ([FOUNDATIONS.md, "Stores, forwarding, and why memory-resident
values are slow"](FOUNDATIONS.md#16-stores-forwarding-and-why-memory-resident-values-are-slow)).

So why would a compiler ever keep a loop's variable in memory? Because somebody may need its *address*. Swift passes
`self` to a `mutating` method, and any `inout` argument, by address. If the function is compiled into its caller
(**inlined**), the address disappears again. If it stays a separate function, the compiler can't see what happens behind
the address, and the variable needs a real place in memory. In practice it then stays there for the whole loop, even on
the paths that never call the function.<!-- src: OPTIMIZATION-old.md "5. Keep the cursor in registers" first paragraph and item 1 -->

```mermaid
flowchart LR
    A["variable's address is passed to code the compiler cannot see through"] --> B["the variable needs a home in memory (a stack slot)"]
    B --> C["every use, on every path, loads from or stores to that slot"]
    D["no address is taken: every use is visible"] --> E["scalar replacement splits the struct into fields"]
    E --> F["each field lives in a register for the whole loop"]
```

Our example is the **cursor**, the type that reads fields one after another from a buffer (Part I, ["Cursors:
`BytesReader`, `BytesWriter`, and their modes"](#3-cursors-bytesreader-byteswriter-and-their-modes)). It is a struct of
40 bytes: a view of the data, an offset in bytes, and an offset in bits. No register holds 40 bytes, but the optimizer
can take a struct apart and keep each field in a register of its own (**scalar replacement**), as long as nothing takes
the struct's address. Everything in Bytes that is fast depends on that happening.<!-- src: OPTIMIZATION-old.md "5. Keep the cursor in registers" ("whole 40-byte cursor") -->

#### Three ways the cursor ends up in memory

**A slow path that borrows `self`.** Most reads start at a whole byte. A few start in the middle of one, and need more
work. It is natural to put the rare case into a `mutating` method of its own and keep that method out of the loop. But
calling it passes the cursor's address, so every caller keeps the whole cursor in memory, on the fast path too. The fix
is a static function that takes values and returns a value:<!-- src: OPTIMIZATION-old.md "5." item 1 -->

```swift
// Before (illustrative): the cursor lives in memory in every caller.
mutating func readUnaligned(_ count: Int) -> UInt128 { … }

// After: values in, value out. The fast path keeps the cursor in registers.
static func _unalignedBytes(_ count: Int, in span: RawSpan, atByte byteOffset: Int, bit: Int,
                            bitOrder: BitOrder) -> UInt128 { … }
```
<!-- src: Bytes/Sources/Bytes/BytesReader.swift _unalignedBytes (line 735; its doc comment: "Out of line and static, taking plain values: if it borrowed `self`, every caller would spill the whole cursor to the stack to pass its address, even on the aligned fast path") -->

**The same loop, both ways, in machine code.** A small program shows it: a cursor of four fields (base, count, byte
offset, bit offset) and a loop that sums bytes, where the rare unaligned read is a function of its own. In the first
listing that function is a `mutating` method, in the second a static function that takes values. Look for `sp`, the
**stack pointer**: an address that begins with it is a variable in memory. In the first loop the cursor is stored to the
stack before the loop begins, the fast path stores the offset again in every round, and the slow path hands over the
address and reloads the offset afterwards. The second loop never touches the stack. (The code is from `swiftc -O -S`,
Swift 6.4.4, with our comments; the blocks are in the order in which the loop runs them.)<!-- src: probe ~/Scratch/docs-split.noindex/probes/opt-tech-a/cursor.swift, `xcrun swiftc -O -emit-assembly -parse-as-library` (Swift 6.4.4): sumBorrowing loop (cursor.s lines 183–215) and sumValues loop (lines 247–272) -->

<!-- viz: opt-tech-a-cursor-memory -->
The slow path borrows the cursor (`sumBorrowing`):

```asm
; The cursor's four fields live in memory on the stack (`sp` is the stack pointer): base at [sp], count at [sp, #8],
; offset at [sp, #16], bit at [sp, #24]. In the loop, x22 = base, x21 = count, x19 = bit, x8 = offset, w23 = total.
; `L2:`, `L3:`, `L4:` are labels; a line may start with one. `w0`, `w23` are the low halves of `x0`, `x23`.
; Before the loop:
stp   x0, x1, [sp]        ; store base (x0) and count (x1) into memory at sp and sp + 8
stp   xzr, x2, [sp, #16]  ; store offset = 0 (`xzr` always reads as zero) and bit (x2) at sp + 16 and sp + 24
; The loop:
L4: cbz   x19, L2         ; compare-and-branch if x19 (bit) is zero: go to L2, the fast path
    mov   x20, sp         ; slow path: x20 (where Swift passes `self`) = the cursor's address
    bl    readUnaligned   ; call the out-of-line function; its result comes back in w0
    ldr   x8, [sp, #16]   ; reload the offset it changed
    b     L3              ; jump over the fast path
L2: ldrb  w0, [x22, x8]   ; fast path: load the byte at base + offset into w0
    add   x8, x8, #1      ; offset += 1
    str   x8, [sp, #16]   ; store the offset back to memory, every iteration
L3: add   w23, w0, w23    ; total += value
    add   x9, x8, #4      ; x9 = offset + 4, the room the next read needs
    cmp   x21, x9         ; compare count with offset + 4
    b.lt  exit            ; count < offset + 4 (signed): leave the loop (label exit); else go around again
```

The slow path takes values (`sumValues`):

```asm
; Everything stays in registers: x21 = base, x20 = count, x19 = bit, x1 = the current offset, x23 = the offset
; after this read (set on both paths), w22 = total. A call passes arguments in x0, x1, x2, ... and returns its
; result in w0.
; Before the loop: no stores. base stays in x21, the offset (x1) starts at 0.
; The loop:
L4: cbnz  x19, L2         ; compare-and-branch if x19 (bit) is not zero: go to L2, the slow path
    ldrb  w0, [x21, x1]   ; fast path: load the byte at base + offset into w0
    add   x23, x1, #1     ; offset += 1, in a register
    b     L3              ; jump over the slow path
L2: mov   x0, x21         ; first argument: base
    mov   x2, x19         ; third argument: bit (the second, the offset, is already in x1)
    bl    unaligned       ; call the out-of-line static function; value out in w0
L3: add   w22, w0, w22    ; total += value
    mov   x1, x23         ; the new offset becomes the current one
    add   x23, x23, #4    ; x23 = new offset + 4, the room the next read needs
    cmp   x20, x23        ; compare count with offset + 4
    b.lt  exit            ; count < offset + 4 (signed): leave the loop (label exit)
```
<!-- /viz -->

This loop is small, so the mistake costs one store a round. In a parser the cursor has more fields and is used by every
read, and the whole struct goes back and forth.

**A function that is not inlined.** The same happens when the fast path itself stays a call. If `read(byteCount:)` isn't
inlined, the cursor is written to memory before every read and loaded after it (moving registers to memory and back is
called a **spill**). We inlined it, moved the slow path out as above, and told the compiler a fact about the offsets
that [section 2](#2-remove-the-checks-the-compiler-cannot-prove-away) explains. Together these took a benchmark that
parses byte fields from 439 K to 287 K instructions (−35%), and one that parses bit fields from 2,378 K to 886 K
(−63%).<!-- src: OPTIMIZATION-old.md "5." item 2 -->

**A cursor captured by a closure.** A closure that isn't inlined keeps the variables it captures in memory, too. We once
measured a writer at 0.6 GB/s because the benchmark handed it to a closure that had come in as a parameter: the compiler
couldn't see into that closure, so the writer stayed in memory. With the loop inside the closure, the writer is a local
variable that the optimizer sees from beginning to end, and it runs at 54 GB/s:<!-- src: OPTIMIZATION-old.md "5." item 3 -->

```swift
// 0.6 GB/s. `fill` is a closure parameter, (inout BytesWriter) -> Void. The compiler merged the closures
// into one wrapper (a thunk) that called `fill` indirectly, with the writer in memory.
output.withBytesWriter { writer in fill(&writer) }

// 54 GB/s: the loop is in the closure itself, so the writer is a local the optimizer sees.
try output.withBytesWriter { writer in
    for index in 0..<count { try writer.write(value(at: index)) }
}
```
<!-- src: OPTIMIZATION-old.md "5." item 3 -->

A `forEach` of your own has the same problem when its body is large: the loop becomes a separate function, which stores
the captured variables in every round. Mark such a method `@inline(__always)` and they stay in registers. How much this
is worth shows in a decoder for QOI, a simple image format. Its cursors were variables that a closure captured; as
variables inside the closure they made it 21% faster (9.9 to 7.8 ms), with no other change. A version of the same
decoder on `ParserSpan`, the cursor of Apple's swift-binary-parsing, gained too (10.6 to 7.9 ms).<!-- src: OPTIMIZATION-old.md "5." (QOI 9.9 → 7.8 ms); BinaryParsingComparison/RESULTS.md "A Bytes caveat this exposed" -->

#### The same disease in other code

A hot loop keeps its state in memory for a handful of reasons, and the sign is always the same: `ldr` and `str`
instructions with an address that begins with `sp`, where you expect registers. Each of the following came from a
decoder, an encoder, or a hash function, and each would look the same in your own code.

**A rare step written as a method.** The step doesn't have to be in the loop. An encoder for LZVN, one of Apple's
formats, writes its last few bytes once, after its search loop. As a `mutating` call, or compiled into the loop's
function, that one step cost the search 1–3%. As a static function that takes the state and returns the new position it
costs nothing.
<!-- src: Bytes/Benchmarks/RESULTS-lz4-lzfse.md "Lessons for AGENTS.md" "A helper used once after a hot loop"; the same in the Zstandard bit reader's reload, 1–1.5% (Bytes/Benchmarks/RESULTS.md "Zstandard decoding" "How it got there") -->

**A local function that captures the loop's variables.** A function inside a function may use the variables around it,
which makes for short code. Swift then has to share those variables between the two, and may put them on the heap and
check every access at run time. A bzip2 decoder written this way made seven heap allocations for each block of data and
took 270 instructions a byte on a 1.6 KB input. SHA-512 written this way took 638 instructions for a block of 128 bytes,
with 12 calls to the runtime's access check, and 519 once the same variables were the fields of a struct with
`@inline(__always)` methods. That is the form to use: a struct whose methods are inlined compiles to registers.
<!-- src: Bytes/Benchmarks/RESULTS-bzip2.md "What didn't" last item; Bytes/Benchmarks/RESULTS.md "Crypto cleanup" SHA-512 bullet; AGENTS.md "Values mutated by @inline(__always) nested functions" -->

**A buffer passed `inout`.** A span is a pointer and a count. A function that takes its output as `inout
MutableRawSpan` gets the address of that pair, and after every store of a byte the compiler has to assume that the store
may have changed the pointer. So it loads the pointer again before the next store. Bind the span to a local variable
before the loop, and the pointer stays in a register. In the DEFLATE decoder that line is `var buffer =
output._mutatingExtracting(0..<output.byteCount)`. A table that is passed `inout` through a large function behaves
the same way; take its `mutableSpan` once, at the top.<!-- src: Bytes/Sources/BytesCompression/DeflateDecoder.swift `decodeSymbols` ("The output as a local: through the `inout` parameter, its base address was loaded from memory before every store (the stores might change it, as far as LLVM can tell)", line 989) and `FastBits` doc comment ("A struct with mutating methods rather than nested functions over captured variables, which can stay in memory behind access checks") -->

**Too many values at once.** ARM64 has 31 general registers, and a loop that needs more of them spills the rest. The
remedy is to need fewer. A Zstandard decoder follows three tables at a time, and with a pointer for each table and an
offset for each position it made 21 stack accesses for every sequence it decoded. Put the three tables into one
allocation, and one pointer serves all of them. Together with plain pointers for the positions this left 10 stack
accesses, 3–5% fewer instructions, and 10–20% less time.
<!-- src: Bytes/Benchmarks/RESULTS.md "Zstandard decoding" "How it got there" table; one allocation off one base also: LESSONS.md "Small inputs and making coders (2026-11-24, fix plan C)" bullet 3 (LZBITMAP, 1.8%) -->

**A call, even a rare one.** A function may overwrite about half of the registers, so around a call, the values that
don't fit in the other half are saved on the stack. Our Zstandard encoder copied a few last bytes with `memmove` in its
search loop. The copy ran once in a while, and the values it displaced were saved and loaded at every position. Copied
in chunks of 16 bytes by code in the loop, they stay in registers.<!-- src: BytesCompression/Benchmarks/RESULTS-zstd-encoder.md step 3 of "How it got there (each step measured in the harness, frames unchanged)"; LESSONS.md "Matching libzstd 1.6.0's encoder…" bullet 3 -->

**A value loaded twice.** After a store, a compiler has to assume that whatever it read before may have changed, unless
it can prove that the two places differ. Between a loop's input and its table of `UInt32`, Swift's compiler can't prove
it. So after every store into the table, the input bytes that the loop had read are read again. Keep what you have
loaded in a local variable and use that.<!-- src: BytesCompression/Benchmarks/RESULTS-zstd-encoder.md step 4 of the same table; LESSONS.md "Matching libzstd 1.6.0's encoder…" bullet 4 -->

**A large constant, made again and again.** An ARM64 `mov` holds 16 bits of a constant, so a 64-bit one takes up to four
instructions (`mov` and three `movk`). LLVM, the part of the compiler that writes the machine code, prefers to repeat
them at each use and save a register. The Zstandard encoder's hash function has several such multipliers. Stored as
properties that `init` sets, and not written as literals, they stay in registers, and the search went from 59 to 51
instructions for each position (M1 Max). Look for runs of `movk` in a loop.<!-- src: BytesCompression/Benchmarks/RESULTS-zstd-encoder.md "How it got there (each step measured in the harness, frames unchanged)" step 1; LESSONS.md "Matching libzstd 1.6.0's encoder cycle for cycle (2026-11-25)" bullet 2 -->

The rule has a converse: only what is hot belongs in registers. The same encoder writes each match it finds into a list.
The list's six fields are touched once a match, while the search runs at every position. As local variables they took
registers that the search needed. Left behind their `inout` parameter, in memory, they made the search loop shorter: 49
instructions, not 61 (M1 Max).<!-- src: BytesCompression/Benchmarks/RESULTS-zstd-encoder.md "How it got there (harness; cycles per byte, load 10–13)" step 6 -->

#### Cursor design: a constant bit offset

State that doesn't exist needs no register. A `BytesReader` can stand in the middle of a byte, so it carries a bit
offset from 0 to 7 and tests it at every read. Many formats consist of whole bytes only, and for them the test always
has the same answer. `AlignedBytesReader` and `AlignedBytesWriter` are the same cursor in a mode where the bit offset is
the *constant* 0. The compiler removes the tests, and the loop has one variable less to keep (Part I, ["Why byte-aligned
cursors are faster"](#why-byte-aligned-cursors-are-faster)). Encoding MQTT packets runs 6% fewer instructions this way,
and decoding DEFLATE 1.7% to 4%.<!-- src: AGENTS.md "Byte-only formats use AlignedBytesReader and AlignedBytesWriter" -->

#### When not to

A cursor that does less is not always a faster loop. The decoder for QOI images ran 54% more instructions with the
aligned reader, so it keeps the other one. Measure when you change a hot loop's cursor.<!-- src: AGENTS.md "One exception measured: QOI's run-filling decoder" -->

And a static function that takes and returns values is for steps that run rarely. A helper that runs for every element
has to be inlined, or the call costs more than the work ([section 5](#5-inlining-and-specialization)).

### 2. Remove the checks the compiler cannot prove away

#### The cost of a check

Swift checks that an index is inside its array, and a parser checks that a field is inside its input. Both are right to:
the input may come from anybody. The aim is not to drop a check but to make one do the work of ten.

A check is a comparison and a branch ([FOUNDATIONS.md, "Bounds checks and overflow
checks"](FOUNDATIONS.md#46-bounds-checks-and-overflow-checks)). The processor guesses the branch right almost every
time, so one check costs next to nothing. In a loop that does little else, they add up, and there is a second cost: a
loop that can stop in the middle can't be turned into vector code ([section 3](#3-let-llvm-vectorize-your-loops)).

The compiler removes a check when it can prove that an earlier one covers it. We say that the check **folds** into the
earlier one. Most of this section is about helping it: telling it a fact it can't see, giving a record a length it
knows, or arranging a loop so that one comparison speaks for all of its reads.<!-- src: OPTIMIZATION-old.md "6. Make bounds checks disappear" first paragraph -->

#### Tell the optimizer the invariant

Before it reads `n` bytes, a cursor asks whether that many are left: `span.byteCount &- offset >= n`. (`&-` is a
subtraction without an overflow check.) A parser reads many fields in a row, so it asks this many times, at `offset`, at
`offset + 2`, at `offset + 4`. To fold these into fewer comparisons, LLVM has to know that `byteCount - offset` is never
negative. We know it, because the cursor never moves past the end. Nothing in the code says so. Bytes says it with
`assume`, a wrapper over a compiler builtin that means "treat this as true, and don't check it":<!-- src: OPTIMIZATION-old.md "6." "Tell the optimizer the invariant" -->

```swift
@inlinable @inline(__always)
internal func _assumeInvariant() {
    unsafe assume(_byteOffset <= span.byteCount)
    unsafe assume(_bitOffset >= 0)
    unsafe assume(_bitOffset < 8)
}
```
<!-- src: OPTIMIZATION-old.md "6." ; Bytes/Sources/Bytes/BytesReader.swift _assumeInvariant (line 469; the source's example omitted `@inlinable` and `internal`, which the declaration has) -->

With it, a field's check is one comparison with a limit that is computed once before the loop: 3 instructions a field
instead of 4. An assumption that is wrong makes the program's behavior undefined, so this belongs in one audited place,
behind code that keeps the promise.<!-- src: OPTIMIZATION-old.md "6." -->

A hint can also hurt. `_byteOffset >= 0` is just as true as the other three, and it isn't in the list: with it, LLVM no
longer turned loops of single reads into vector code, and reading 4-byte values fell from 113 to 14 GB/s. Without it,
parsing field by field takes 11% more instructions and the same time. So we measured each hint alone.<!-- src: OPTIMIZATION-old.md "6." ; old section 12 table "Builtin.assume(offset >= 0)"; Bytes/Sources/Bytes/BytesReader.swift _assumeInvariant doc comment ("14 against 113 GB/s for `Byte4`", "11% more instructions") -->

The same goes for `likely` and `unlikely`, which tell LLVM which way a branch usually goes, so that it lays out the code
for that case. Without them, parsing bit fields took 14% more instructions (787 K, not 689 K) in the same time. They
stayed.<!-- src: OPTIMIZATION-old.md "11. Smaller lessons" "Measure hints" -->

#### Give the record a known size

This one needs no compiler builtin, and you can use it in any parser. A ZIP archive lists its files in headers of 46
bytes, with 17 fields each. Read one field after another, and each asks whether enough bytes are left. But once 46
bytes are known to be left at its beginning, all the answers are known. So ask once, for the whole record, and read the
fields from a small cursor over just those bytes. Its length is a constant, the compiler sees every offset in it, and
the checks fold. For 2,000 headers:<!-- src: OPTIMIZATION-old.md "6." "Give the record a known size"; BinaryParsingComparison/RESULTS.md "Results" -->

```swift
// Field by field: a check per field. 263 K instructions, 8.6 µs.
let signature = try reader.read(Byte4.self)
let version = try reader.read(Byte2.self, .littleEndian)
// … 15 more fields

// One check for the record, none per field: 143 K instructions (-46%), 6.4 µs.
var record = BytesReader(try reader.read(byteCount: 46))
let signature = try record.read(Byte4.self)
let version = try record.read(Byte2.self, .littleEndian)   // bytes 4..<6 of 46: known in bounds
```
<!-- src: BinaryParsingComparison/COMPARISON.md "Same work, only the library differs" (bpc-1206-final, M3 Ultra) -->

<!-- viz: opt-tech-a-check-folds -->
The 46 bytes of a zip central-directory header and its 17 fields. Read field by field, each field carries its own
check (a compare and a branch); read as a record, one check before the first field covers all of them.

| Fields | Bytes each | Checks, field by field | Checks, as a record |
|---|---|---|---|
| signature | 4 | 1 | 1 for the whole record |
| version made by, version needed, flags, method, time, date | 2 each (12 in all) | 6 | 0 |
| CRC-32, compressed size, uncompressed size | 4 each (12 in all) | 3 | 0 |
| name, extra, comment lengths; disk number; internal attributes | 2 each (10 in all) | 5 | 0 |
| external attributes, local header offset | 4 each (8 in all) | 2 | 0 |
| Total | 46 | 17 | 1 |

Instructions for 2,000 headers: 263 K field by field, 143 K as a record.
<!-- /viz -->

With the checks out of the way, the compiler also loads two neighboring 4-byte fields with one instruction (`ldp w6, w7,
[x16, #16]` loads two fields from address x16 + 16).<!-- src: OPTIMIZATION-old.md "6." -->

The macro `@BinaryRecord` writes this form for you (Part I, ["Macros: `@BitFields` and
`@BinaryRecord`"](#14-macros-bitfields-and-binaryrecord)). On the same headers `ParserSpan`, the cursor in Apple's
swift-binary-parsing, takes 317 K instructions with fixed records and 419 K field by field.<!-- src: BinaryParsingComparison/COMPARISON.md "Same work, only the library differs" (bpc-1206-final, M3 Ultra) -->

#### Loop over typed spans

The same idea works for a loop over blocks. A Base64 encoder turns 48 bytes into 64 characters, again and again. Written
with byte offsets, each block loads three vectors of 16 bytes and stores four, and each of those accesses is checked: 14
of the loop's 45 instructions are checks.

Now tell the type system about the blocks. View the input as a span whose elements are arrays of 48 bytes, and the
output as a span of 64-byte arrays. An index that comes from `blocks.indices` is valid by construction, and one
comparison of the two counts, before the loop, covers every store:<!-- src: OPTIMIZATION-old.md "6." "Loop over typed spans" -->

```swift
// A check per load and store: 5.0 M instructions per 4 MB.
while offset + 48 <= input.byteCount {
    let a = input.load(fromByteOffset: offset, as: SIMD16<UInt8>.self)        // checked
    let b = input.load(fromByteOffset: offset + 16, as: SIMD16<UInt8>.self)   // checked
    // … one more load, the encoding, four checked stores
}

// blocks: the same input viewed as Span<InlineArray<48, UInt8>>; output: MutableSpan<InlineArray<64, UInt8>>.
// One check per span, before the loop: 2.2 M instructions.
precondition(output.count == blocks.count)
for block in blocks.indices {
    output[block] = encodeBlock(blocks[block], table: table)   // 48 bytes in, 64 characters out
}
```
<!-- src: OPTIMIZATION-old.md "6." "Loop over typed spans"; Bytes/Sources/BytesBase64/Base64.swift encodeBlocks (line 222) -->

The instructions fell 2.3x, and the throughput didn't move at all. The loop's limit is how many table lookups the
processor can start in a cycle, and the checks had run beside them on units that were idle. Removing work that nothing
waits for doesn't make a loop faster.<!-- src: OPTIMIZATION-old.md "6." ; Bytes/Benchmarks/RESULTS-base64.md "The ceiling" bullet "The bottleneck is table lookups" -->

In Bytes the view is a method: `RawSpan.chunks(of: InlineArray<64, UInt8>.self)` gives the whole chunks of 64 bytes and
leaves out the rest (Part I, ["Typed spans of blocks: one bounds check for the whole
loop"](#typed-spans-of-blocks-one-bounds-check-for-the-whole-loop)). SHA-256 reads its blocks with it, and a loop that
loads four vectors a block compiled to 9 instructions, against 31 with checked loads at offsets. One thing to know when
you write such a loop: convert the element as a whole to the vector or integer of its size. Reading it through its own
`span` copied it to the stack first.<!-- src: Bytes/Sources/Bytes/ByteBlock.swift `chunks(of:)` (line 192) and its doc comment ("A 64-byte loop of four vector loads compiled to 9 instructions this way, against 31 with checked offset loads; setting the view up costs about 6"); Bytes/Benchmarks/RESULTS.md "2026-11-25: Block loads, `cmeq` matching, exact-match search, typed chunks" bullet on `chunks(of:)`; LESSONS.md "Block loads, `cmeq`, and dense candidates (2026-11-25)" bullet 2 -->

The view is built on the safe loads of
[SE-0525](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0525-rawspan-safe-loading-api.md), and it
costs a few instructions to set up. That decides where it pays. A CRC-32 loop over blocks of 16 bytes went from 8
instructions to 6, with nothing left in it that can trap. In Adler-32, another checksum, the loop stayed the same and
the setup showed: 30% more time for an input of 64 bytes, and no difference at 1 MB. So use it for loops over many whole
blocks, and not for a scan whose input is often a few dozen bytes. Loads that overlap can't be written this way at all,
since a view's chunks lie side by side.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-21: SE-0525 safe loads (Bytes core)" (M3 Ultra, Swift 6.4.4) -->

#### Checked offset loads do not fold into an enclosing check

It is tempting to believe that one `precondition` for 64 bytes removes the checks of the four 16-byte loads behind it.
In a loop it doesn't: each `load(fromByteOffset:)` keeps its comparison and its branch. Look at the machine code before
you count on a check to fold.

What helps is one of two shapes. For a loop over whole blocks, take the typed view above. For a scan that may be short,
or whose loads overlap, use unchecked loads under the loop's own condition, each with a comment that says why it stays
in bounds. In that second shape step the offset with `&+=`, which doesn't check for overflow: the loop's condition has
already bounded it, and the check would be two of nine instructions. The table shows what this, together with simpler
comparisons ([section 4](#pitfalls-of-simd16-in-swift-64)), does to searches. They gain most, because they do nothing
but load and compare:<!-- src: LESSONS.md "Block loads, `cmeq`, and dense candidates (2026-11-25)" bullets 1–3; Bytes/Benchmarks/RESULTS.md "2026-11-25: Block loads, …" first two bullets -->

| Loop (M1 Max) | Instructions before | after |
|---|---|---|
| Does either of two bytes occur? Per 16 bytes | 19 | 7 |
| Where is the first byte of a kind? Per 16 bytes | 16 | 9 |
| Are two buffers equal? Per 16 bytes | 12 | 7 |
| Where does a long HTTP header line end? Per 64 bytes | 48 | 29 |
| Two wildcards in 1,000 strings of 64 bytes | 1,267 K | 647 K (−49%) |
| The first NUL in 64 KB | 854 K | 592 K (−31%) |

<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-25: Block loads, …" first two bullets and its table rows "wildcards in 1,000 × 64 B", "first NUL in 64 KB"; HTTPBytes/RESULTS.md "2026-11-25: Bytes' block loads and `cmeq` matching" ("`farStop` loop: 48 → 29 instructions a block") -->

Where a loop does more, the checks may not matter. SHA-256 with the typed view runs 100 instructions a block instead of
126 and takes the same time (M1 Max), because it waits for the hash instructions. And once, removing checks made a loop
worse: in the hash of AES-GCM, LLVM then arranged the rest of the arithmetic differently and needed more instructions
than before. That loop keeps its checked loads, with a comment that says why. Count after every such change, and keep
what
is better.<!-- src: LESSONS.md "Block loads, `cmeq`, and dense candidates (2026-11-25)" bullets 1 and 6; BytesCompression/RESULTS.md "2026-11-25, later: SHA's blocks as a typed view" -->

Stores behave the same. `storeBytes(of:toByteOffset:as:)` is always safe and takes 8 instructions for 16 bytes, against
3 without its checks.<!-- src: LESSONS.md "The survey's bugs (2026-11-23)" last-but-one bullet ("Unaligned `storeBytes(of:toByteOffset:as:)` is always safe but its bounds checks didn't fold (8 instructions per 16 bytes against 3)") -->

#### Masked indices, one unsigned compare, unmasked stores

Three small habits make a check cheaper where it has to stay.

- **Mask an index, so that its range is visible.** In a table of 64 entries, `table[context & 0x3F]` can't be out of
  range, whatever `context` is, and the compiler sees it. One `and` replaces a comparison and a branch. Brotli's decoder
  does this for each of its tables.<!-- src: AGENTS.md "Hot decode loops keep their state in locals" -->
- **Test a count with one unsigned comparison.** `n >= 0 && n <= remaining` is two tests. `UInt(bitPattern: n) <=
  UInt(bitPattern: remaining)` is one, and rejects the same values, because a negative `n` read as an unsigned number is
  huge. The two-test form took 2% more instructions in an LZ4 decoder.<!-- src: AGENTS.md "A count check is one unsigned compare" -->
- **Don't protect a value twice.** A setter that asserts `raw <= mask` and then stores `raw & mask` pays for the mask in
  a release build, where the assertion is gone. With a `precondition` and no mask, the compiler can often prove the
  condition and both disappear.<!-- src: OPTIMIZATION-old.md "11." "Store a checked value unmasked"; "What tracking caught" table row 1 -->

**A table whose mask is the check.** Hash tables and ring buffers are indexed by numbers that are meant to wrap around.
`MaskedTable<Element>` in Bytes is made for them. Its count is a power of two, and `table[index]` is the entry `index &
(count − 1)`, so there is no index that could trap. Here the index is the top 15 bits of a product, the usual way to
hash a word, and the table has 2¹⁵ entries: the compiler sees that the mask changes nothing and drops even that.

```swift
var heads = MaskedTable<Int16>(count: 1 << 15, repeating: .min)
let bucket = Int(truncatingIfNeeded: (word &* 0x1E35_A7BD) &>> 17)   // 15 bits
let previous = heads[bucket]
heads[bucket] = Int16(truncatingIfNeeded: position)
```
<!-- src: Bytes/Sources/Bytes/MaskedTable.swift doc comment (the example) -->

In DEFLATE's encoder, which looks up earlier positions in such a table, this took 2 to 9% off the instructions at levels
2 to 9. It works when the table's size is known to the compiler. If yours is fixed, say so once, with
`precondition(table.count == 1 << 16)` before the loop. In the Zstandard encoder the size depends on the input, every
access carried a mask that had to be computed, and it cost 1.2 to 5.4% more instructions than pointers. That encoder
stays on pointers.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-24, E2: `MaskedTable`" paragraphs 2–3; LESSONS.md "Masked tables, word loads, and narrowing (2026-11-24, E2)" bullet 1 -->

#### A limit per round instead of a check per symbol

A decompressor is harder. Its loop decodes one symbol at a time, and a symbol is either a byte to write (a **literal**)
or the instruction to copy some earlier output (a **match**). It reads from the input and writes to the output in every
round, by amounts that only the data knows. So no check can fold, and with 2 to 3 instructions for each, a match pays 12
to 20 instructions for checks.

What a round consumes isn't known, but how much it can be *at most* is. In DEFLATE, the format of ZIP and gzip, a
literal takes at most 15 bits of input and writes 1 byte. A match takes at most 48 bits and writes at least 3 bytes.
Either way, a round uses no more than 16 bits for each byte it writes. Now suppose 4,000 bits of input are left. Until
the decoder has written 250 more bytes, it can't have run out of input, whatever the symbols are. So one comparison of
the output position with a limit protects the input as well, and when the limit is reached the loop works out a new one.
(Deflate64, a variant with longer matches, needs up to 20 bits a byte, which is the other case in the listing.)

```swift
// DeflateDecoder.decodeSymbols (shortened): only `out` is compared in the inner loop.
rounds: while true {
    let inputLeft = inputBits &- bits.position &- fastInputBits
    guard inputLeft >= 0 else { break rounds }
    let limit = min(roomLimit, out &+ (deflate64 ? (inputLeft &* 3) &>> 6 : inputLeft &>> 4))
    guard out <= limit else { break rounds }
    fast: while out <= limit {
        // At least 32 bytes of input and `fastRoom` bytes of output remain at the top of each iteration,
        // so every refill load and every store below is unchecked.
        …
    }
}
```
<!-- src: Bytes/Sources/BytesCompression/DeflateDecoder.swift `decodeSymbols` lines 976–1001 (comment and code; "Deflate64: `* 3 / 64`, shifts rather than a division by 20, whose constant took a register"; "checked accesses … cost 2–3 instructions each, 12–20 a match") -->

```mermaid
flowchart TD
    A["round start: inputLeft = input bits left, less one iteration's reach"] --> B["limit = min(room limit, out + inputLeft / 16)"]
    B --> C{"out at or below the limit?"}
    C -- no --> E["leave the fast loop: the careful loop finishes"]
    C -- yes --> D["fast loop: each iteration checks only the output position against the limit; every load and store inside is unchecked"]
    D --> F{"out past the limit?"}
    F -- no --> D
    F -- yes --> A
```

<!-- viz: opt-tech-a-round-limit -->
One round of the loop, with illustrative numbers (the bound itself is the real one: at most 16 input bits per output
byte). The round computes a limit on the output position from the input left. While `out` is at or below the limit,
every iteration can read and write unchecked, because even the worst case, 16 bits for each byte written, cannot pass
the end of the input.

| Quantity | Illustrative value |
|---|---|
| Input left at the round's start, less the margin | 4,000 bits |
| Output limit | `out + 4,000 >> 4` = `out + 250` |
| Worst case for 250 output bytes | 250 × 16 = 4,000 bits |
| Input left at the limit | 0 bits or more, so the next round starts with the same arithmetic |

Instructions inflating dickens (M1 Max): 141 M with a check per symbol, 129 M with the per-round limit, 78 M with the
loop also on locals; libdeflate 94 M.
<!-- /viz -->

A few instructions a round replace a few in every iteration, and a decoder needs only some dozens of rounds for a
buffer. The price is a proof. Somebody has to work out how far an iteration can reach at most, in input and in output,
and write it down beside every unchecked access. And a proof needs a way out where it ends: the fast loop stops when
less than one iteration's reach is left, and a second loop, which checks everything, decodes the last bytes.

The limit took 8 to 9% off the instructions for four files of the Silesia corpus, the collection that compression is
usually measured on. Keeping the loop's state in local variables ([section 1](#1-keep-hot-state-in-registers)) then took
off another 36 to 40%. For one of them, `dickens`, an English text, that is 141, then 129, then 78 million instructions,
where libdeflate, a fast C library for this format, takes 94. The time moved much less: −5 to −9% on three files,
and nothing on `dickens` (all on the M1 Max). This loop waits for loads and for wrongly guessed branches, not for its
instructions. [Section 7](#7-branches-and-data-dependent-work) is about such loops.
<!-- src: Bytes/Benchmarks/RESULTS.md "Streaming decoders for NativeZip (2026-11-22, M1 Max; …)" table (rows "Inflate dickens / samba / x-ray / xml: Bytes" 141 / 174 / 205 / 24 M → 129 / 159 / 187 / 22 M, −8.3 to −8.8%) and bullet "The decode loop also got faster for every stream: the per-symbol input check became an output limit worked out in rounds"; "Cleanups after the unification (2026-11-22, M1 Max; …)" table row "Inflate dickens / samba / x-ray / xml" (129 / 159 / 187 / 22 M → 78 / 102 / 120 / 14 M, −35.8 to −39.5%, "dickens 11.0 → 11.0 ms; others −5 to −9%") and the paragraph "Against the references in the same run: DEFLATE now runs fewer instructions than libdeflate (dickens 78 M against 94 M, 0.83x …) and 0.68–0.78x zlib's, and its time matches libdeflate's on dickens and samba (11 and 15 ms), 4–6% behind on x-ray, xml, and Main.js"; Bytes/Sources/BytesCompression/Deflate.swift `HuffmanEntry` comment ("Read with the range subscripts instead, the decode loop ran 3–5% more instructions (2026-11-22)") and flags; "decide with one `tbnz`" from the same RESULTS bullet -->

#### Overflow checks

Swift's `+` stops the program when the result doesn't fit. In machine code that is an addition that sets a flag, and a
branch on the flag. After a bounds check has shown that the sum fits, the branch is never taken and never needed.
There, `&+` is right: the same addition without the test. Use it only where an earlier check proves the result, and
never to hide an overflow that the input could cause.

The listing compares two parsers on the same record. Bytes advances its cursor with `&+`. `ParserSpan`, the cursor of
Apple's swift-binary-parsing, does so when it reads a field, and uses `+=` when it skips one: that is the pair `adds`
and `b.vs` at the top of the second excerpt. Look also at where a failed check goes. In the first excerpt every field
branches to the same place, in the second each to its own, since the error says at which offset it happened:<!-- src: swift-binary-parsing b98530d, ParserSpan.swift consumeUnchecked (&+=), Seeking.swift seek(toRelativeOffset:) (+=); BinaryParsingComparison/RESULTS.md "Why" item 2 -->

<!-- viz: opt-tech-a-check-asm -->
```asm
; Two excerpts of compiled Swift. `<L4>` and the like are labels: addresses of other code in the function.
; `b.le` and `b.vs` branch on the flags set by the `cmp` or `adds` just before them. `#0x8` is a constant.
;
; Bytes (CentralDirectory.parseWithBytes): two 2-byte fields' checks. x11 = the record's start, x1 = the byte count.
add   x16, x11, #0x8    ; x16 = the field's offset: start + 8 (a wrapping add, `&+`)
sub   x14, x1, x16      ; x14 = bytes remaining from there
cmp   x14, #0x1         ; compare with 1: sets the flags
b.le  <L4>              ; remaining <= 1 (signed): fewer than 2 bytes, throw; every field uses the same throw path
add   x17, x11, #0xa    ; x17 = the next field: start + 10, independent of the previous add
sub   x14, x1, x17      ; the same check for this field: bytes remaining,
cmp   x14, #0x1         ;   at most 1 left?
b.le  <L4>              ;   then the same shared throw path

; ParserSpan (CentralDirectory.parseWithParserSpan): a 2-byte skip, then two fields' checks. x20 = the offset,
; x22 = the byte count.
adds  x20, x20, #0x2    ; seek(toRelativeOffset: 2): `+=` sets the overflow flag
b.vs  <L75>             ; overflow flag set? branch to the trap
sub   x8, x22, x20      ; x8 = bytes remaining
cmp   x8, #0x1          ; compare with 1: sets the flags
b.le  <L15>             ; at most 1 left: throw; each field has its own throw path (its error records the offset)
add   x10, x20, #0x2    ; the next field's offset: a wrapping add
sub   x8, x22, x10      ; the same check for this field: bytes remaining,
cmp   x8, #0x1          ;   at most 1 left?
b.le  <L22>             ;   then this field's own throw path
```
<!-- /viz -->
<!-- src: objdump of the release object of BinaryParsingComparison's Workloads (swift-binary-parsing b98530d), CentralDirectory.parseWithBytes(_:) and parseWithParserSpan(_:), excerpts -->

(Both excerpts are from a release build. The loads themselves come later in the loop.)

#### When the safe accessor is right

Unchecked accesses are a cost of their own: each needs a comment that proves it, and a reviewer who believes the
comment. So for every `unsafe` access in Bytes we also measured its checked counterpart from the standard library, and
kept the checked one wherever its check folds into the cursor's. Cutting a fixed-size record out of a cursor is such a
case, and the checked form is even faster there.

Single reads are not. The standard library's check also needs to know that the offset isn't negative, the one fact that
we left out above because it stops the vectorizer. Checked cursor reads took 24% more instructions for parsing fields,
up to 8 times as many for values of 3, 5, 6, or 7 bytes, and bulk loops no longer became vector code. So the unchecked
reads stay, in a few small functions, each behind the cursor's own check.<!-- src: OPTIMIZATION-old.md "6." "When the standard library's safe accessors cost too much"; Bytes/Sources/Bytes/BytesReader.swift `Load` doc comment (line 1489 on) -->

Where a safe function is called in the innermost loop, offer both forms. `commonPrefixLength` says how many bytes at two
places agree, and checks its bounds once for each call, in about eight instructions. A compressor calls it for every
candidate it considers, and those eight cost 3 to 18% of the whole. So there is an `unsafeCommonPrefixLength` for loops
that have proved their bounds for a whole block. Everybody else uses the safe one.<!-- src: AGENTS.md "A safe helper's one check per call can cost more than the work in a hot loop"; Bytes/Sources/Bytes/BitWriter.swift unsafeFlush; BytesReader.swift unsafeCommonPrefixLength -->

#### A check folds only while the optimizer knows both sides

A byte is less than 256. So a lookup by a byte in a table of 256 entries can't be out of range, and the compiler should
see that. Our CRC-32 without hardware support looks up bytes in several such tables. In its main loop the checks
vanished. In the loop for short inputs they stayed: there, the compiler no longer knew that each table's count was 256,
kept the counts in registers, and compared before every lookup.

A `precondition` that stated the counts fixed the short loop and broke the long one. That loop now ran out of registers,
moved values to the stack, and had its checks back: 293 instructions for 40 bytes, where it had been 126. In the end the
tables became pointers, with the argument (every index is a byte) in a comment. So whether a safe access is free can
depend on how crowded the code around it is. Look at the loop, and not only at the function you
changed.<!-- src: OPTIMIZATION-old.md "6." last paragraph; AGENTS.md "Table lookups in a Span lose their bounds checks" -->

#### Checks that stay: sizes that come from the input

Some checks nobody should remove. A size that stands in a file is a claim by whoever made the file, and the parser that
reads it is the only place that can doubt it. Four rules come from code of ours that crashed on crafted values:

- **Bound every size where it is read, and its sums too.** A size below 2⁶² fits into an `Int`, and so does the sum of
  two. Four such sizes overflow the total, and `+` stops the program. This happened in three of our packages, each time
  with values that had been checked one by one. Check the running total as each value arrives (`count < (1 << 62) -
  total`), or add with `addingReportingOverflow`.
- **Believe a stated size only as far as the input could reach it.** A header of a few bytes may announce 2⁶² bytes of
  content, and a decoder that allocates first and reads later is done for. No Zstandard block expands by more than
  32,768x, so a file of 1 KB can't hold more than 32 MB. Give any buffer that is reserved from a claim an upper limit.
- **A limit is not an estimate.** A caller who passes `maximumSize: .max` means "I don't mind", and not "allocate that
  much". Start from a stated size or a guess, and grow.
- **Break each bound once.** Take the check out, and its test should crash. If it passes, it tests something else.

<!-- src: LESSONS.md "Input conversions (2026-11-23, stage 3)" bullets 1–3; "Errors that say what failed, `Compressor`'s gaps, … (2026-11-25)" bullet "A limit isn't an allocation size"; "7z extraction (2026-11-27)" bullet "Believe declared sizes only as far as the packed bytes can expand" (26 GB); AGENTS.md "Hostile sizes" -->

#### A guard that can wrap

A check can itself be wrong. A fast copy moves whole vector registers and may write up to 32 bytes more than it was
asked to, so it needs room for `count + 32`. Written with `&+`, that guard is `count &+ 32 <= room`. For a `count` near
`Int.max` the sum wraps around to a large negative number, which is less than any room. The guard passes, and the
unchecked moves behind it write past the buffer.

There are two safe ways to write it. Subtract instead of adding: `count <= room - 32` can't wrap, since `room` is never
negative. Or compare as unsigned numbers, where the sum of two values below 2⁶³ always fits. The copy in Bytes does the
second:

```swift
likely(UInt(bitPattern: count) &+ UInt(Self.copyOverrun) <= UInt(bitPattern: _bytes.byteCount &- _byteOffset))
```

A negative `count` turns into a huge unsigned number and fails the guard, or, within 32 of zero, is caught by the
precondition that follows. The correct form is one instruction longer, which Brotli's decoder feels: it runs 0.8–2.1%
more instructions. That is the price of a public function that can't write out of bounds.

Test such a guard with a value that wraps, and name the crash you expect: `#expect(processExitsWith: .signal(SIGTRAP))`
is a failed precondition. If the test accepts any failure, it also accepts the crash of a write out of bounds, and
passes with the guard taken out.
<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra …" "Bounds that wrapped" bullets 1, 2, 4; Bytes/Sources/Bytes/BytesWriter.swift `copy(fromDistance:count:allowingOverrun:)` (the guard and its comment; likely(…) line); Bytes/Sources/Bytes/BytesReader.swift `commonPrefixLength` (the `room` and OR-of-bounds precondition); Bytes/Benchmarks/RESULTS.md "2026-12-05, M3 Ultra" bullet "The bounds fixes cost nothing measurable here"; BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" bullet "The one rise" (+0.8–2.1%, every guard form about the same; inflate's fast loop doesn't use that function); Bytes/Benchmarks/RESULTS.md and BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" "What changed" (the review's fixes) -->

#### The inverse: a wide load that ends past the data

Reading more than you need is often faster than reading exactly. A number of 9 to 16 digits takes two loads of 8 bytes,
where a loop would take up to 16. The same two loads for a number of 5 digits would read past it. In the middle of a
buffer nobody notices, since there are always more bytes behind the field, and every test passes. At the end of the
buffer it is a read out of bounds. The path needs its condition (`count > 8`), and every path with a wide load gets a
test whose input ends exactly where the field does.<!-- src: AGENTS.md "Test reads that end exactly at the data's end" -->

### 3. Let LLVM vectorize your loops

A **vector register** holds 16 bytes, and one **SIMD** instruction (single instruction, multiple data) works on all of
them: 16 additions of bytes, or 4 of 32-bit integers, for the price of one. Each element's place in the register is a
**lane**, and ARM64's set of these instructions is called **NEON** ([FOUNDATIONS.md, "SIMD and
NEON"](FOUNDATIONS.md#2-simd-and-neon)).

You rarely have to write them. LLVM, the compiler's back end, has a pass that turns a plain loop over single elements
into one over whole registers (the **vectorizer**). It is the largest source of speed in Bytes: most of its bulk loops
are ordinary Swift, written so that this pass accepts them. This section is about what it accepts, what it refuses, and
how to find out.<!-- src: OPTIMIZATION-old.md "7. Let LLVM vectorize your loops" first line; FOUNDATIONS.md section 2 for the definition -->

#### Independent loads, not a moving pointer

The usual way to read a record is a pointer that moves: load a field, advance, load the next. Each load then needs the
address that the advance before it computes, and a record of 17 fields is a chain of 17 steps, one after another, on a
processor that could do several at once. If each field is loaded from the record's beginning plus a constant, all the
addresses are known from the start and the loads can overlap. This is also the form that the vectorizer needs.

For 2,000 ZIP headers, Bytes took 11 µs and a conventional reader with a moving pointer 17, although Bytes ran 10% more
instructions (286 K against 260 K).<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): BytesBenchmarks rows "Fields: Bytes" 10,751 ns / 285,695 instructions and "Fields: original ByteReader" 16,847 ns / 259,711; OPTIMIZATION-old.md "7." "Independent loads, not a moving pointer" -->

#### Odd widths from overlapping loads

Processors load 1, 2, 4, 8, or 16 bytes. Many formats have fields of 3 or 6, and a loop over their single bytes is slow.
Two loads that overlap do it: bytes 0–1 and bytes 1–2 for a value of 3 bytes, put together with a shift, or two loads of
4 bytes for values of 5 to 7. This never reads past the value, and LLVM vectorizes it.

Long runs of 3-byte values are the exception. NEON has an instruction for them, `ld3`, which loads 48 bytes and sorts
them into three registers: bytes 0, 3, 6, … into the first, 1, 4, 7, … into the second, and the rest into the third.
LLVM uses it when the source loads each byte on its own, and the loop then runs at 19 GB/s, not 13. For 5 bytes there is
no such instruction, and the same source ran at 9.2 GB/s, against 22.5 with overlapping loads.<!-- src: OPTIMIZATION-old.md "7." "Odd widths with overlapping loads"; Bytes/Sources/Bytes/BytesReader.swift `Load.streamingGroup` doc comment (46%, 13 → 19 GB/s) -->

#### Use as many lanes as the register has

A vector loop is only as wide as its elements allow. A register of 128 bits holds 16 bytes, but only two 64-bit
integers. So a loop that unpacks small fields from 64-bit blocks, which looks clever, gives the vectorizer two lanes.
The same loop over single bytes gives it 16. This is how fast values of 1, 2, 4, and 8 bits come out of a buffer either
way:<!-- src: OPTIMIZATION-old.md "7." "Use as many lanes as you can" -->

| Width | 64-bit blocks | A byte at a time | Speedup |
|---|---|---|---|
| `Byte` (8 bits) | 12 GB/s | 77 GB/s | 6.4x |
| `Nibble` (4 bits) | 6.0 | 50 | 8.3x |
| `Crumb` (2 bits) | 3.9 | 28 | 7.2x |
| `Bit` | 2.0 | 11 | 5.5x |
<!-- src: OPTIMIZATION-old.md "7." table -->

`Bit` at 11 GB/s is 88 billion values per second, about 22 per cycle.<!-- src: OPTIMIZATION-old.md "7." -->

What you do with the values counts as well. Our benchmark added every `UInt16` to a 64-bit total. That turns one
register of 8 values into four registers of 2, and the widening took longer than the reading. Added up in 16 bits, the
same reads ran at 75 GB/s, not 37. In your own loops, keep a value in its own width as long as the result
fits.<!-- src: OPTIMIZATION-old.md "7." -->

#### What stops the vectorizer

When the vectorizer declines, it says nothing: the program is correct and several times slower than it could be. These
are the patterns it declines most often, each with the way out:<!-- src: OPTIMIZATION-old.md "7." "What stops the vectorizer" -->

| Pattern | Why it cannot be vectorized | Fix |
|---|---|---|
| A lookup at a computed index (`table[Int(x)]`) | Each lane needs a different address, and NEON can't load from 16 addresses at once (a **gather**) | Compute the value instead (below) |
| `if`s or ternaries in the body | LLVM vectorizes an `if` by computing both sides and picking one in each lane. It can't once an earlier pass has turned the `if` into jumps | Arithmetic masks (below) |
| An early exit (`return` or `throw` in the loop) | The vector loop would already have run the lanes after the exit | Explicit SIMD ([section 4](#4-write-simd-by-hand-and-reach-instructions-swift-cannot-name)), or one check before the loop ([section 2](#2-remove-the-checks-the-compiler-cannot-prove-away)) |
| 128-bit arithmetic | LLVM does not vectorize it | Split into 64-bit halves, as Bytes does for values of 9 to 15 bytes |
| Two 64-bit lanes | LLVM estimates that it isn't worth it, and Swift has no way to overrule it for one loop | Accept it: reads of 16-byte values stay scalar (one at a time), and still run at 56 GB/s on one core |
| A variable kept in memory | Each iteration's store must reach the next iteration's load | [Section 1](#1-keep-hot-state-in-registers) |
<!-- src: OPTIMIZATION-old.md "7." table -->

**Filling a table.** One loop you would expect to be vector code isn't. Setting a large table to a value is a `memset`
when the value is one repeated byte, such as 0 or −1. For any other pattern, Swift's `update(repeating:)` stores one
element at a time. An encoder that resets tables of `Int16` before every input spent 59% of a small input's time there.
Write such a fill as a loop that stores a `SIMD8<Int16>`, 16 bytes at a time.
<!-- src: OPTIMIZATION-old.md "Compression: DEFLATE and Brotli, both directions" item 3; Bytes/Benchmarks/RESULTS-lzbitmap.md "Lessons" `initializeMemory`; LESSONS.md "Input conversions (2026-11-23, stage 3)" bullet "Byte-splat fills are `memset` already" -->

**Code that becomes vector code and shouldn't.** LLVM has a second vectorizer, which looks for neighboring scalar
operations and packs them into one register ([FOUNDATIONS.md, "The two vectorizers and their
remarks"](FOUNDATIONS.md#410-the-two-vectorizers-and-their-remarks)). Sometimes that is a loss. The password hash
`scrypt` loads 16 neighboring words and then works on each of them alone. LLVM loaded them as vectors and moved each
word into a general register afterwards, and those moves were on the path that everything waited for. Loading the words
in pairs, as `UInt64`, kept them where they were needed, and took 6% off the time. Instructions such as `fmov`, `umov`,
and `mov.s` in a loop of scalar arithmetic give this away: they move values between the two kinds of
register.<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here" last paragraph and Lessons -->

#### Branches become arithmetic masks

This is the most useful trick of the section. Base64 turns a value from 0 to 63 into a character: 0 to 25 are `A` to
`Z`, 26 to 51 are `a` to `z`, then come the digits and two more. The natural code is a chain of `if`s. In our package
it stayed scalar.

The way out is arithmetic that needs no choice. A **mask** is a byte that is all ones where a condition holds and zero
where it doesn't, so `mask & 6` is either 6 or 0. Each range then adds its own correction to the value, or
adds nothing, and there is no `if` left to turn into a jump:<!-- src: OPTIMIZATION-old.md "7." example -->

```swift
// Stayed scalar in the package build. The range tests are correlated (a value of at least 62 is at
// least 52), so LLVM merged them into jumps ("jump threading") and then could not vectorize.
func character(_ v: UInt8) -> UInt8 {
    if v < 26 { return v &+ 65 }        // A–Z: 'A' is 65
    if v < 52 { return v &+ 71 }        // a–z: 'a' (97) − 26
    if v < 62 { return v &- 4 }         // 0–9: '0' (48) − 52
    return v == 62 ? 43 : 47            // '+', '/'
}

// Vectorized: masks are arithmetic, so there is nothing to turn into a jump.
// 0xFF if v >= bound, else 0: adding 128 - bound sets the high bit exactly when v >= bound;
// shift it down to 1 or 0, and 0 - 1 wraps to 0xFF.
func mask(_ v: UInt8, atLeast bound: UInt8) -> UInt8 { 0 &- ((v &+ (128 &- bound)) &>> 7) }

// The same mapping as sums of masked offsets: 65 for A–Z; + 6 = 71 for a–z; + 181 wraps to −4 for 0–9.
// `deltas` hold the last two characters' offsets, which differ between the standard and URL-safe alphabets.
func character(_ v: UInt8, _ deltas: (UInt8, UInt8)) -> UInt8 {
    v &+ 65 &+ (mask(v, atLeast: 26) & 6) &+ (mask(v, atLeast: 52) & 181)
        &+ (mask(v, atLeast: 62) & deltas.0) &+ (mask(v, atLeast: 63) & deltas.1)
}
```
<!-- src: OPTIMIZATION-old.md "7." -->

<!-- viz: opt-tech-a-mask-chars -->
Sixteen lanes, each with a 6-bit value on its way to a Base64 character of the standard alphabet (`deltas` = 241 and 3,
so that 62 gives `+` and 63 gives `/`). A mask is `FF` where the value is at least the bound and `00` elsewhere, and
keeps or clears an offset: 6 from 26 on, 181 from 52, 241 from 62, 3 at 63. The offset of a lane is 65 plus what its
masks kept, modulo 256, and the character is the value plus the offset.

| Value | at least 26 | at least 52 | at least 62 | at least 63 | Offset | Character |
|---|---|---|---|---|---|---|
| 0, 7, 12, 19, 25 | 00 | 00 | 00 | 00 | 65 | `A`, `H`, `M`, `T`, `Z` |
| 26, 30, 37, 44, 51 | FF | 00 | 00 | 00 | 65 + 6 = 71 | `a`, `e`, `l`, `s`, `z` |
| 52, 53, 57, 61 | FF | FF | 00 | 00 | 71 + 181 = 252, that is −4 | `0`, `1`, `5`, `9` |
| 62 | FF | FF | FF | 00 | 252 + 241 → 237 | `+` |
| 63 | FF | FF | FF | FF | 237 + 3 = 240 | `/` |
<!-- /viz -->

For the whole encoder, this is the step from 0.86 GB/s, with a table of 64 characters and one lookup for each, to 9.0
GB/s. ([Section 4](#case-study-the-base64-encoders-kernel) takes it further.) The branching version did vectorize when
we tried it alone in a file, and not in the package. The optimizer's decisions depend on the code around a loop, so
check the build you ship.<!-- src: OPTIMIZATION-old.md "7." last paragraph --><!-- src: OPTIMIZATION-old.md "Base64: 0.86 → 21.4 GB/s" table -->

**Both forms in machine code.** Here are the two functions as loops over a buffer, compiled by Swift 6.4.4. This time
LLVM didn't turn the `if`s into jumps but into selects (`csel` picks one of two registers), and the vectorizer declined
all the same: "the cost-model indicates that vectorization is not beneficial". So the first listing handles one byte a
round, and the second sixteen. Count the instructions between the labels: 15 for 1 byte against 20 for
16:<!-- src: probe ~/Scratch/docs-split.noindex/probes/opt-tech-a/characters.swift; `xcrun swiftc -O -emit-assembly -parse-as-library` (Swift 6.4.4), characters.s lines 14–29 (mapBranching loop) and 88–108 (mapMasks vector loop); `Tools/remarks characters.swift --all -- -parse-as-library`: mapBranching "VectorizationNotBeneficial", mapMasks "Vectorized … vectorization width: 16, interleaved count: 1" -->

<!-- viz: opt-tech-a-mask-asm -->
The branching form, one byte per iteration (15 instructions per byte):

```asm
; x0 = the input pointer, x1 = the output pointer, x2 = bytes left, w9 = '+', w8 = '/' (set before the loop).
; `LBB0_3:` is a label. `[x0], #1` is post-increment: use the address, then add 1 to x0. `csel` is a select: it
; picks one of two registers by the flags the `cmp` just before it set (`eq` equal, `hi` unsigned higher).
LBB0_3:
    ldrb  w10, [x0], #1          ; load a byte into w10, then x0 += 1
    cmp   w10, #62               ; compare the value with 62
    csel  w11, w9, w8, eq        ; w11 = (value == 62) ? '+' : '/'
    sub   w12, w10, #4           ; w12 = value - 4, the 0–9 character
    cmp   w10, #61               ; compare with 61
    csel  w11, w11, w12, hi      ; w11 = (value > 61) ? w11 : w12
    add   w12, w10, #71          ; w12 = value + 71, the a–z character
    cmp   w10, #51               ; compare with 51
    csel  w11, w11, w12, hi      ; w11 = (value > 51) ? w11 : w12
    add   w12, w10, #65          ; w12 = value + 65, the A–Z character
    cmp   w10, #25               ; compare with 25
    csel  w10, w11, w12, hi      ; w10 = (value > 25) ? w11 : w12: the character
    strb  w10, [x1], #1          ; store one character byte at x1, then x1 += 1
    subs  x2, x2, #1             ; bytes left -= 1, setting the flags
    b.ne  LBB0_3                 ; not zero: go around again
```

The mask form, sixteen bytes per iteration (20 instructions per 16 bytes). `cmlt #0` is the mask: all ones in a lane
whose high bit is set after the add:

```asm
; x9 = input pointer, x10 = output pointer, x11 = bytes left. v2 = 65, v3 = 102, v4 = 6, v5 = 76, v6 = 181, v7 = 66 in
; every lane; v0 = delta0, v1 = delta1 (the two characters' offsets, passed in). Every `.16b` instruction works on all
; sixteen byte lanes at once, so "v" below means each lane's value. All adds wrap within a lane (no carry between
; lanes).
; `q16` is the whole 128-bit register v16. `[x9], #16` is post-increment: use x9, then add 16 to it.
LBB2_7:
    ldr     q16, [x9], #16        ; load 16 values into v16, then x9 += 16
    add.16b v17, v16, v2          ; v17 = v + 65
    add.16b v18, v16, v3          ; v18 = v + 102 (128 − 26)
    cmlt.16b v18, v18, #0         ; mask: v >= 26
    and.16b v18, v18, v4          ; & 6: the extra offset, kept only where the mask is set
    add.16b v18, v18, v17         ; v + 65, plus 6 where v >= 26
    add.16b v19, v16, v5          ; v19 = v + 76 (128 − 52)
    cmlt.16b v19, v19, #0         ; mask: v >= 52
    and.16b v19, v19, v6          ; & 181
    add.16b v16, v16, v7          ; v16 = v + 66 (128 − 62)
    cmlt.16b v16, v16, #0         ; mask: v >= 62
    and.16b v16, v16, v0          ; & delta0
    add.16b v16, v19, v16         ; v16 = v19 + v16
    add.16b v16, v18, v16         ; v16 = v18 + v16: the offsets so far
    cmlt.16b v17, v17, #0         ; mask: v + 65 wraps past 127 exactly when v >= 63
    and.16b v17, v17, v1          ; & delta1
    add.16b v16, v16, v17         ; v16 = the 16 characters
    str     q16, [x10], #16       ; store 16 characters at x10, then x10 += 16
    subs    x11, x11, #16         ; bytes left -= 16, setting the flags
    b.ne    LBB2_7                ; not zero: go around again
```
<!-- /viz -->

The compiler recognized the mask arithmetic, `0 &- ((v &+ (128 &- bound)) &>> 7)`, and made one instruction of it
(`cmlt`, a comparison with zero). It even noticed that `v &+ 65`, computed for the first range, can serve as the
comparison for the last. The branching form depends on what the optimizer makes of it in each place; the mask form
vectorized in both.

#### Keep the compiler's choices out of the way

Constants can ruin a vector loop. Written as an array literal (`[0, 16, 32, …]`), a `SIMD16<UInt8>` is usually a
constant in the program's data, loaded once. Inside inlinable library code it sometimes became a call to
`SIMD.init(_:)` in the loop that used it: in a Base64 decoder that was three calls a block, and about 1,200 instructions
to set up the tables. An integer literal is always a constant. So we write the 16 bytes as one `Byte16` literal
(`0x00_10_20_…`, in the order of memory) and take its `.vector`. In new vector code, look for a `bl` (a call) to
`SIMD.init` in the disassembly.<!-- src: AGENTS.md "Constant vectors" -->

Changing single lanes of a vector has the same risk. What looks like one shuffle can become sixteen instructions that
each insert a byte, and shows as `ins` or `mov.b` in the loop.<!-- src: OPTIMIZATION-old.md "9." "The catch" last paragraph -->

#### Asking the compiler why not

The compiler keeps a record of each loop that it did or didn't vectorize, and why. Ask `swiftc` for it:

```sh
swiftc -O -c File.swift -save-optimization-record=yaml \
    -save-optimization-record-path remarks.yaml -save-optimization-record-passes loop-vectorize
```

Two messages are the most common. "Cannot vectorize early exit loop" usually means that a bounds check is still in the
body. "Loop control flow is not understood" means that an `if` or a ternary survived.

The disassembly then shows the result. A vectorized loop works on registers named `v` and `q` (`ldp q`, `add.16b`), a
scalar one on `w` and `x`. Once a loop is right, we keep it right with a test: a script disassembles the function, looks
at the instructions of its loops, and fails when an expected one is missing or a forbidden one appears. A change in
another file, or a new compiler, can undo a vectorized loop without any other sign.

**Check the loop that your users run.** A benchmark can hide what a loop costs. Copying a repeated pattern needs a
remainder, `16 % distance`. In a benchmark the distance was the same in every round, so the compiler moved the division
in front of the loop, and a check that forbids divisions passed. In a decoder the distance changes with every match, and
the division ran each time. The remainders are in a small table now. Put a defect back once and see that your check
fails.
<!-- src: LESSONS.md "Small CRC-32 by folding, divisions a loop hoists, and output spans rewritten per chunk (2026-12-20)" bullet 2; Bytes/Benchmarks/RESULTS.md "2026-12-20: small CRC-32, short-match copies without division, SE-0524" C5 -->

#### When not to

Vector code is for independent work. Where each step needs the result of the one before, it doesn't help
([section 7](#and-the-opposite-a-chain-that-should-not-be-vectorized)).

It also doesn't help to vectorize one half of a loop. We once unpacked 3-byte values with a clever vector lookup and
then called the loop's body for each value. That was 5x slower than the plain loop, which LLVM had vectorized as a
whole, the body included.<!-- src: OPTIMIZATION-old.md "9." "When not to shuffle" -->

### 4. Write SIMD by hand, and reach instructions Swift cannot name

Some loops the compiler will never turn into vector code, because the vector version is not the same loop but another
algorithm: a search that looks at 16 places at once has to decide what to do with 16 answers. Searches, table lookups,
and **shuffles** (moving bytes to other lanes) are of this kind.

For these, you write the vector code yourself. Three tools do it, and it is best to try them in this order: Swift's own
type `SIMD16<UInt8>`; a small C header whose functions are one NEON instruction each; and, rarely, an empty
inline-assembly statement, which keeps the compiler from rearranging what you wrote.

#### Searching 16 positions at once

A ZIP archive's table of contents is at its end, and a reader finds it by searching backward for a signature of 4 bytes.
The plain loop compares at one offset after another and stops at a match. Because it can stop in any round, LLVM doesn't
vectorize it.

The SIMD version asks a cheaper question about 16 offsets at once: could the signature begin here? It compares 16 bytes
with the signature's first byte, and the 16 bytes that begin 3 further on with its last. Only where both agree is it
worth comparing all four, and in most data that is almost nowhere. (The idea is Wojciech Muła's, from his SIMD substring
search.)<!-- src: OPTIMIZATION-old.md "8. Write SIMD yourself with SIMD16" -->

```swift
// 33 µs to search 64 KB: one load and compare per offset.
for offset in stride(from: last, through: 0, by: -1)
where span.load(fromByteOffset: offset, as: UInt32.self) == signature { return offset }

// 2.0 µs (16x): 16 offsets per 12 instructions. Simplified from BytesReader.lastByteOffset(of:).
let head = SIMD16<UInt8>(repeating: pattern[0])         // the signature's first byte, in every lane
let tail = SIMD16<UInt8>(repeating: pattern[3])         // and its last byte
while offset >= 0 {
    let starts = span.load(fromByteOffset: offset, as: SIMD16<UInt8>.self)       // bytes offset ..< offset+16
    let ends = span.load(fromByteOffset: offset + 3, as: SIMD16<UInt8>.self)     // 3 bytes later
    let candidates = (starts .== head) .& (ends .== tail)                         // cmeq, cmeq, and
    if any(candidates) { /* compare the full signature at each candidate */ }     // umaxv
    offset -= 16
}
```
<!-- src: OPTIMIZATION-old.md "8." -->

<!-- viz: opt-tech-a-first-last -->
A 16-offset step of the first-and-last-byte filter, searching for the 4-byte signature `PK 05 06` in 19 bytes of
data. Lane `i` of `starts` is the byte at `offset + i`; lane `i` of `ends` is the byte at `offset + i + 3`; a lane
of `candidates` is set where both match. Only set lanes need the full comparison.

| Lane (offset + i) | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| `starts` (bytes at offset + i) | 'a' | 'b' | 'P' | 'K' | 'c' | 'P' | 'K' | 05 | 06 | 'x' | 'y' | 'P' | 'z' | 'w' | 'v' | 'u' |
| `starts .== 'P'` | 0 | 0 | 1 | 0 | 0 | 1 | 0 | 0 | 0 | 0 | 0 | 1 | 0 | 0 | 0 | 0 |
| `ends` (bytes at offset + i + 3) | 'K' | 'c' | 'P' | 'K' | 05 | 06 | 'x' | 'y' | 'P' | 'z' | 'w' | 'v' | 'u' | 't' | 's' | 'r' |
| `ends .== 06` | 0 | 0 | 0 | 0 | 0 | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| `candidates` | 0 | 0 | 0 | 0 | 0 | 1 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

The step finds one candidate (lane 5, offset + 5), which a full compare accepts; the other two `P` lanes fail the end
test.
<!-- /viz -->

**When there are candidates.** The filter is fast while it finds nothing. In data where the signature's bytes are
common, many blocks have candidates, and then it matters what happens next. The obvious way is to look at one lane after
another, and compare the four bytes there. Each of those tests is a branch that the processor guesses, and with random
candidates it is often wrong.

It is better to stay with 16 lanes. Compare each of the signature's four bytes at all 16 offsets, which is one load and
one comparison for each byte, and combine the four results with `&`. A lane that is still set is a match. This is the
loop in Bytes; `nibbleMask` packs the lanes into an integer of 64 bits, 4 for each lane, so that counting its leading
zeros finds the last match:<!-- src: Bytes/Sources/Bytes/BytesReader.swift `lastByteOffset(of:)` (line 1463), `Load.candidates` (line 1522) and `Load.matches` (line 1540); Bytes/Benchmarks/RESULTS.md "2026-11-25: Block loads, `cmeq` matching, exact-match search, typed chunks" third bullet -->

```swift
// BytesReader.lastByteOffset(of:), the main loop (simplified).
let head = SIMD16<UInt8>(repeating: pattern[0])
let tail = SIMD16<UInt8>(repeating: pattern[T.byteCount &- 1])
while end &- 16 >= first {
    let offset = end &- 16
    let candidates = unsafe Load.candidates(in: span, at: offset, byteCount: T.byteCount, head: head, tail: tail)
    if unlikely(any(candidates)) {
        // Every byte of the pattern against all 16 offsets: the last set lane is the last match.
        let lanes = ByteMatches(unsafe Load.matches(of: pattern, in: span, at: offset)).nibbleMask
        if lanes != 0 { return offset &+ (63 &- lanes.leadingZeroBitCount) &>> 2 }
    }
    end = offset
}
```

The table compares the two: one lane at a time ("before") and all pattern bytes at once ("after"). Its last two rows are
the usual case without candidates, and they don't change. If we had measured only those, we wouldn't have seen the
difference:<!-- src: LESSONS.md "Block loads, `cmeq`, and dense candidates (2026-11-25)" bullet 5 -->

| Row (x16, M1 Max) | Instructions before | after | Time before (µs) | after |
|---|---|---|---|---|
| 4-byte marker, every offset a candidate, first | 7,148 K | 1,576 K (−78%) | 348 | 63 |
| 4-byte marker, every offset a candidate, last | 7,016 K | 1,445 K (−79%) | 352 | 63 |
| 4-byte marker, a quarter candidates, first | 3,967 K | 1,556 K (−61%) | 1,595 | 82 |
| 4-byte marker, a quarter candidates, last | 3,834 K | 1,425 K (−63%) | 1,438 | 81 |
| 4-byte marker in 64 KB (no candidates), first | 921 K | 921 K | 37 | 36 |
| Search 64 KB backwards (no candidates), last | 51 K | 51 K | 2.63 | 2.59 |

<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-25: Block loads, …" table (rows 4–9; "The quarter-candidates rows were branch-bound before (one mispredicted lane test after another): 18–19x faster for 2.5x fewer instructions") -->

Where a quarter of the offsets are candidates, the lane tests were one wrong guess after another. Comparing everything
at once is 18 to 19x faster there, with 2.5x fewer instructions.

#### Pitfalls of `SIMD16` in Swift 6.4

Code written with `SIMD16<UInt8>` looks as if every operation were one instruction. Many are. Some compile to sixteen,
one for each lane, or to a call, and the source gives no hint. These are the ones we ran into with Swift 6.4, and what
to write instead:<!-- src: AGENTS.md "SIMD16<UInt8> on 6.4" -->

| You write | What it may become | Write instead |
|---|---|---|
| A comparison with a number: `v .== 0`, `v .>= 0x80` | One lane after another (fixed in Swift 6.5's development builds) | A comparison of two vectors, `v .== SIMD16(repeating: 0)`: one instruction |
| `any(…)`, `all(…)` | Inlined in some loops, a call in others (fixed in the same builds) | The vector as two integers, combined with a bitwise or (below) |
| `v[i]` with an index that is computed | One lane after another | A table lookup through C (below), or another design |
| `pointwiseMin`, `pointwiseMax` | A call | `.<=`, then `replacing(with:where:)` |
| `replacing(with:where:)` | Usually one instruction; in one loop of ours about 200 | A mask made by arithmetic, as in [section 3](#branches-become-arithmetic-masks) |
| `max()`, `min()` of a vector's lanes | One instruction, or 17, or a call | Look at the disassembly |
| `SIMD3<Int32>` in memory | 16 bytes, and not 12: the fourth lane is stored too | `SIMD4`, or single elements |

<!-- src: AGENTS.md "SIMD16<UInt8> on 6.4" and "pointwiseMin/pointwiseMax on SIMD16<UInt8> are calls"; Bytes/Benchmarks/RESULTS-lzbitmap.md "Lessons" `replacing(with:where:)` bullet, "SIMD reductions are unreliable"; LESSONS.md "Masked tables, word loads, and narrowing (2026-11-24, E2)" bullet 2 -->

In Bytes, the type `ByteLanes` holds 16 bytes and offers only tests that compile well, so that a parser doesn't have to
know this table. Two of its members show how:<!-- src: Bytes/Sources/Bytes/ByteScan.swift `ByteLanes` doc comment ("Each test is one to three vector instructions on all 16 lanes (NEON, or SSE on x86), with no branches") -->

```swift
struct ByteLanes { var vector: SIMD16<UInt8> … }

// The lanes equal to `byte`: a comparison of two vectors, one `cmeq`. Its lanes are all ones or all zeros.
func matching(_ byte: UInt8) -> ByteMatches {
    ByteMatches(vector .== SIMD16(repeating: byte))
}

// Did any lane match? OR the two 64-bit halves together: no reduction across 16 lanes needed.
var any: Bool {
    let words = bitCast(highBits & 0x80, to: SIMD2<UInt64>.self)
    return words[0] | words[1] != 0
}
```
<!-- src: Bytes/Sources/Bytes/ByteScan.swift `ByteLanes.matching(_:)` (line 32) and `ByteMatches.any` (line 100); OPTIMIZATION-old.md "8." for `any` -->

A byte can also be found with arithmetic, the way it is done in a plain integer, but that is three instructions, each
waiting for the one before. The comparison is one, and LLVM knows what it means: `+` (0x2B) and `#` (0x23) differ in a
single bit, so it finds both with one `and` and one `cmeq`. With this and the unchecked loads of [section
2](#checked-offset-loads-do-not-fold-into-an-enclosing-check), looking for either of two bytes takes 7 instructions for
16 bytes, not 19.<!-- src: Bytes/Sources/Bytes/ByteScan.swift `matching(_:)` comment (line 33: "It was SWAR, `(d - 1) & ~d` … three dependent vector instructions … LLVM also merges tests that differ in one bit") and `ByteMatches` doc comment; LESSONS.md "Block loads, `cmeq`, and dense candidates (2026-11-25)" bullet 4; Bytes/Benchmarks/RESULTS.md "2026-11-25: Block loads, …" first bullet (19 → 7) -->

**An example: checking a name.** MQTT is a protocol for small messages, and each message names its topic in UTF-8. A
receiver has to check that the name is valid and has none of the bytes that MQTT forbids there (zero, `+`, and `#`).
Most names are ASCII, where every byte is below 128, and ASCII is always valid UTF-8. So one pass over the name, 16
bytes a step, answers both questions, and only other names go to the standard library's full check.

What about a name of 37 bytes, which isn't a multiple of 16? The last step reads the final 16 bytes again from byte 21
on, and so overlaps the step before. Testing a byte twice does no harm, and there is no loop for the rest. For a message
with three such strings this took about 13 ns off the parsing, and a receiver that parses everything handles 26% more
messages a second.<!-- src: OPTIMIZATION-old.md "8." last paragraph; MQTT/Benchmarks/RESULTS.md "What vectorizes" and "16-byte scans" -->

**From 16 lanes to one integer.** After a comparison you usually want to know *which* lane matched first, and that
needs a number in a general register. x86 has an instruction that takes one bit from each lane. NEON doesn't. What it
has is `shrn`, which halves the width of each lane while it shifts. Applied to 16 lanes of all ones or all zeros it
leaves 4 bits for each, in 64 bits altogether, and a count of zeros divided by 4 is the lane. Four instructions do it,
where collecting single bits takes a dozen. If you write such code, test it with varied bytes around each match: a
trick that mixes neighboring lanes can work for every test whose filler is all zeros.<!-- src: Bytes/Sources/Bytes/ByteScan.swift `nibbleMask` (line 143) and its comments; OPTIMIZATION-old.md "Compression: DEFLATE and Brotli" item 4 and "11." "Lane tricks need varied test data"; LESSONS.md "Block loads, `cmeq`, and dense candidates (2026-11-25)" bullet 4 (last sentence) -->

**A short back-reference is a pattern, not a copy.** Decompressors copy text that occurred before: "go back 3 bytes,
copy 40". With a distance of 3 and a length of 40 the source overlaps what is being written, and the output is a pattern
of 3 bytes that repeats. Copied in a loop, each load needs bytes that the store before it has just written, and waits
for them.

So don't read what you wrote. Load the 16 bytes before the destination once, and build the pattern in registers: a `tbl`
instruction picks each byte of its result from any place in another register, so a fixed list of places for each
distance makes 16 bytes of pattern. Then only stores are left. There is one catch: 16 isn't a multiple of 3, so the same
register can't be stored again at byte 16, where the pattern stands at its second byte. The code makes a second register
for bytes 16–31. After that the first one fits again at byte 30, which is
a multiple of 3, and then every 15 bytes:<!-- src: Bytes/Sources/Bytes/BytesWriter.swift `copyShortMatch` (line 959) and its doc comment; Bytes/Benchmarks/RESULTS.md "2026-11-27, later: short back-references from registers, …" "Short back-references" paragraph and table; LESSONS.md "Patterns from registers, complemented tables, and one more fold lane (2026-11-27, later)" bullet 1 -->

<!-- viz: opt-tech-a-short-match -->
The stores of a 40-byte match at distance 3 (the pattern is `n o p`). Each store is 16 bytes:

| Store | Goes to output bytes | Holds | Why it fits |
|---|---|---|---|
| the first register | 0 to 15 | the pattern from its beginning | |
| the second register | 16 to 31 | the pattern from its second byte on (16 % 3 = 1) | 16 is not a multiple of 3 |
| the first register again | 30 to 45 | the pattern from its beginning | 30 is a multiple of 3, and so is the stride of 15 |

Bytes 30 and 31 are written twice, with the same values. Bytes 40 to 45 lie past the match and are overwritten by what
comes next. At distance 5 the third store is at 30 too (stride 15), and at distance 7 at 28 (stride 14). A longer match
repeats the last store at its stride: nothing more is loaded or looked up. How a register gets the pattern is shown in
[Part I](#a-back-reference-copy-by-hand-and-by-copyfromdistancecountallowingoverrun).
<!-- /viz -->

In the table, "before" copies 8 bytes at a time from what it has just written, and "after" stores the pattern from
registers (M1 Max). Look at the short matches: the time no longer depends on the distance. Then look at the last two
rows, which are whole files:

| Work | Before | After |
|---|---|---|
| Distance 1, matches of 3–32 / 3–258 bytes | 42.2 / 2.92 µs | 12.5 / 3.00 µs |
| Distances 2–7, matches of 3–32 / 3–258 bytes | 27.4–34.0 / 4.6–5.5 µs | 12.5–12.8 / 2.9–3.1 µs |
| Distance 8, matches of 3–32 / 3–258 bytes | 15.9 / 12.25 µs | 12.5 / 2.92 µs |
| Decompress `x-ray`, a medical image | 18.19 ms | 17.73 ms (−2.6%) |
| Decompress `samba`, program sources | 15.22 ms | 15.08 ms (−1.0%) |

<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27, later: …" table (rows 1–4; "libdeflate's rows, the control, moved ±0.7% between the same runs") -->

A copy that is two to three times as fast makes a whole decompressor 1 to 3% faster, and only on binary data: in text,
few matches are so close. That is the usual proportion between a kernel and a program.

**Choose a table's values for the instruction.** When an index is outside its table, `tbl` gives 0. Base64's decoder
wants 0xFF there, to mark a character that isn't in the alphabet. A related instruction, `tbx`, keeps what the lane held
before, but it costs more, and the lanes have to be filled with 0xFF each time. It is cheaper to store the table with
every bit inverted. Then 0 *is* the mark, and one `mvn` inverts the whole result. Decoding 1 MB took 367 µs this way
instead of 401 (M1 Max).<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27, later: …" "Base64's decoder" paragraph and table; LESSONS.md "Patterns from registers, …" bullet 3 -->

#### Reaching instructions Swift cannot name

Some NEON instructions do in one step what otherwise takes a dozen, and Swift has no way to ask for them
([FOUNDATIONS.md, "Reaching these from Swift"](FOUNDATIONS.md#210-reaching-these-from-swift)). C has: its compilers
offer a function for each instruction, called an **intrinsic**. Swift can import C, and it can inline a C function that
is marked `static inline`. So a header with one small function for each instruction is enough. C's vector type arrives
in Swift as `SIMD16<UInt8>`, and each call becomes the single instruction:<!-- src: OPTIMIZATION-old.md "9. Reach instructions Swift can't express" -->

```c
// CBytesNEON.h (ARM64 only; other CPUs and the Portable trait take Swift's lane-at-a-time paths)
typedef uint8_t bytes_u8x16 __attribute__((ext_vector_type(16)));   // imported as SIMD16<UInt8>
#define BYTES_INLINE static inline __attribute__((always_inline))

// Looks up each lane of `index` in a 64-byte table held in four vectors.
BYTES_INLINE bytes_u8x16 bytes_table4(bytes_u8x16 a, bytes_u8x16 b, bytes_u8x16 c, bytes_u8x16 d,
                                      bytes_u8x16 index) {
    uint8x16x4_t table = { { (uint8x16_t)a, (uint8x16_t)b, (uint8x16_t)c, (uint8x16_t)d } };
    return (bytes_u8x16)vqtbl4q_u8(table, (uint8x16_t)index);       // the intrinsic for one `tbl`
}
```
<!-- src: OPTIMIZATION-old.md "9."; Bytes/Sources/Bytes/ByteLookup.swift bytes_table4 use (line 58) -->

Keep the C that small. The loop, the lengths, and the decisions stay in Swift, where they are checked. These
instructions are worth it:

- **`tbl`, a table lookup.** Each lane of one register picks a byte from a table of up to 64 bytes, which sits in up to
  four other registers: 16 lookups at once, without touching memory. It moves bytes to other places (values of 3 bytes
  into lanes of 4), and it maps small values (0 to 63 to Base64's characters). It isn't free: a larger table costs more
  of the processor's vector units.<!-- src: OPTIMIZATION-old.md "9." ; AGENTS.md "On M3, NEON ld4/st3" -->
- **`zip1` and `zip2`** interleave two registers, lane by lane: `a0 b0 a1 b1 …`.<!-- src: OPTIMIZATION-old.md "9." -->
- **`udot`**, a dot product, multiplies bytes and adds them up in groups of four.
- **Instructions for one algorithm**: `crc32x` and `pmull` for CRCs ([section
  8](#8-algorithms-and-data-structures-codec-by-codec)), `aese`, `aesmc`, `sha256h` for cryptography
  ([section 9](#9-crypto)).<!-- src: OPTIMIZATION-old.md "9."; Bytes/Benchmarks/RESULTS.md "Adler-32 with UDOT"; Bytes/Sources/BytesCrypto/AES.swift bytes_aese -->

**An example: Adler-32 with `udot`.** Adler-32, the checksum of zlib files, keeps two sums: of all bytes, and of all
bytes multiplied by their distance from the end. Both are dot products (Part I, ["Adler-32: `udot`"](#adler-32-udot)).
With `udot` from a C header and the loop in Swift, it takes half the instructions that it takes without.

That alone isn't the end of it. `udot` needs 3 cycles for a result and adds to a running total, so the next one that
adds to the same total waits 3 cycles. A first loop kept a few totals, added to each once for every 64 bytes, and could
therefore never do better than 64 bytes in 3 cycles. The loop below adds up the bytes of each step from zero. Nothing
in the next step waits for that chain, however long it is; two plain additions carry the sums on:<!-- src: Bytes/Benchmarks/RESULTS.md "Adler-32 with UDOT: 2x faster" (and its 2026-11-20 correction); "2026-11-20, Adler-32: past `udot`'s latency" (13 instructions per 64 B, from 16); Bytes/Sources/Bytes/Adler32.swift _updateDotProduct -->

```asm
; The inner loop of Adler32._updateDotProduct: 26 instructions per 128-byte step (13 per 64 bytes).
; v0 = ones; v1–v7 and v16 = the weights 128…113, 112…97, …, 16…1; x5 points 64 bytes into the step.
; v17 = sum; v26 = prefix; v11 = the step's own byte sum; v25, v24, …, v18 = weighted0…weighted7.
; x6 = the steps left. Notation: `.4s` means four 32-bit lanes (so `add.4s` adds four pairs of sums at once); `q27` is a
; whole 16-byte register, so `ldp` loads two of them (32 bytes) in one instruction. `[x5, #-0x40]` is the address
; x5 - 64: a negative offset, which is why x5 points 64 bytes into the step. `L1:` is a label for the loop's top.
L1:
ldp     q27, q28, [x5, #-0x40]  ; load bytes 0–31 of the step into v27, v28
ldp     q29, q30, [x5, #-0x20]  ; bytes 32–63 into v29, v30
ldp     q31, q8, [x5]           ; bytes 64–95 into v31, v8
ldp     q9, q10, [x5, #0x20]    ; bytes 96–127 into v9, v10
add.4s  v26, v17, v26           ; prefix += sum: the byte sum of the steps before this one (carried)
movi.2d v11, #0                 ; set v11 to zero: the step's byte sum starts from zero, nothing carries it
udot.4s v11, v27, v0            ; step += bytes 0–15 · ones: 4 bytes multiplied and summed into each 32-bit lane
udot.4s v11, v28, v0            ; …one chain of eight udots, 24 cycles of latency, that no later step waits on
udot.4s v11, v29, v0            ; same for v29 (bytes 32–47)
udot.4s v11, v30, v0            ; same for v30
udot.4s v11, v31, v0            ; same for v31
udot.4s v11, v8, v0             ; same for v8
udot.4s v11, v9, v0             ; same for v9
udot.4s v11, v10, v0            ; same for v10 (bytes 112–127)
add.4s  v17, v11, v17           ; sum += step (carried)
udot.4s v25, v27, v1            ; weighted0 += bytes 0–15 · (128…113): each accumulator takes one udot a step
udot.4s v24, v28, v2            ; weighted1 += bytes 16–31 · their weights (v2)
udot.4s v23, v29, v3            ; weighted2: bytes 32–47 with v3
udot.4s v22, v30, v4            ; weighted3: bytes 48–63 with v4
udot.4s v21, v31, v5            ; weighted4: bytes 64–79 with v5
udot.4s v20, v8, v6             ; weighted5: bytes 80–95 with v6
udot.4s v19, v9, v7             ; weighted6: bytes 96–111 with v7
udot.4s v18, v10, v16           ; weighted7: bytes 112–127 with v16
add     x5, x5, #0x80           ; x5 += 128 (0x80): the pointer moves to the next step
subs    x6, x6, #0x1            ; one step fewer; `subs` also sets the flags b.ne reads
b.ne    L1                      ; flags say the count is not zero: jump back to L1 (loop while steps remain)
```
<!-- src: Bytes/Sources/Bytes/Adler32.swift _updateDotProduct, the package's release build (Tools/loops --target Bytes Bytes 'Adler32.*(checksum|update)' --body: loop 2, 0x2c4–0x328, 26 instructions: 16 udot.4s, 4 ldp, 2 add.4s, add, movi.2d, subs, b.ne); Bytes/Benchmarks/RESULTS.md "2026-11-20, Adler-32: past `udot`'s latency" ("19 vector operations a step (16 udot, 2 add.4s, a movi zeroing the chain), 26 instructions per 128 B") -->

Count what one step of 128 bytes has to do. It has 19 vector operations, and the core starts 4 in a cycle, so a step
can't take less than 4.75 cycles, or 2.375 for 64 bytes. Measured, it takes 2.43. The loop is as fast as its
instructions allow, and waits for nothing.

<!-- viz: opt-tech-a-udot-chain -->
Cutting the dependency, not adding chains. The simpler loop carries each accumulator from one iteration to the next, so
`udot`'s 3-cycle latency sets a floor of 3 cycles an iteration, whatever the core can issue. Ours starts the
step's byte sum from zero, so its chain of eight `udot`s (24 cycles) overlaps the following steps; only the two carried
adds sit between one step and the next. The step spacing of 5 cycles in the second view is the 4.75-cycle issue bound,
rounded to whole cycles for the picture.

| Loop | Chain that crosses iterations | Floor per iteration |
|---|---|---|
| Simpler (16 instructions per 64 bytes) | Each accumulator's `udot`, 3 cycles, once per 64 bytes | 3 cycles per 64 bytes |
| Ours (26 per 128 bytes) | Two `add.4s` per 128 bytes; the byte-sum `udot` chain restarts from zero each step | 19 vector operations on four pipes: 4.75 cycles per 128 bytes (2.375 per 64) |
<!-- /viz -->

The simpler loop has a ceiling of 64 bytes in 3 cycles, which is 86 GB/s at this clock, and reached 76. Ours reaches 101
GB/s for 1 MB, in 215 K instructions instead of 271 K. Without `udot` at all the same megabyte takes 555 K.

The usual advice for a loop that waits is to keep more totals, so that each is used less often. We tried that too, and
it was 3% slower than the simpler loop: twice as many totals have to be added up in every step, and those additions
fill the units that had been free. Here it was better to remove the wait than to hide it behind more
work.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, Adler-32: past `udot`'s latency" (24 operations, +3%; 272 K → 215 K −21.0%; 1,755 K → 1,264 K −28.0%); Tools/probes/results/M3-Ultra-2026-11-29/checksums.tsv (106.3 GB/s at 1 MB; 101.2 on 11-20); "Cleanup and improvements (2026-11-19)"; baselines CompressionBenchmarks speed-after → p3-spot (M3 Ultra), rows "Adler-32 1 MB: Bytes" and "Adler-32 64 B (×16 K): Bytes" -->

#### The catch: LLVM merges shuffles into ones it cannot build

LLVM doesn't translate vector code word for word. It looks at two shuffles in a row, sees that they amount to one, and
replaces them. Usually that helps. But not every shuffle is an instruction.

To interleave four registers you interleave them in pairs, and then the pairs: two rounds of `zip`. LLVM merged both
rounds into one shuffle with four inputs. ARM64 has no instruction for that one, so it was built a byte at a time, with
14 inserts for each register of output instead of 3 `zip`s. What helps is to keep the two rounds apart. An inline
assembly statement with no instructions in it does that: it produces no code, but the compiler has to assume that it
changes the registers it names, and doesn't look through it:<!-- src: OPTIMIZATION-old.md "9." "The catch" -->

```c
uint8x16_t ab0 = vzip1q_u8(a, b), ab1 = vzip2q_u8(a, b);
uint8x16_t cd0 = vzip1q_u8(c, d), cd1 = vzip2q_u8(c, d);
// "+w": the asm may change these vector registers, so the compiler can't merge across it.
__asm__("" : "+w"(ab0), "+w"(ab1), "+w"(cd0), "+w"(cd1));
result.v0 = vzip1q_u16(ab0, cd0);   // second round, on 16-bit lanes (casts omitted)
// …
```
<!-- src: OPTIMIZATION-old.md "9." -->

The same statement helps against a second habit. If a shuffle needs only every other byte of a register, LLVM may load
only those, in many small pieces. A loop of ours that sorts 64 bytes into four registers took 91 instructions a block
because of that, and 45 with an empty `asm` between the loads and the shuffle.<!-- src: AGENTS.md "LLVM narrows loads to the lanes a shuffle uses"; Bytes/Sources/CBytesNEON/include/CBytesNEON.h -->

#### Constant shuffles do not need C

You need C for a lookup whose indexes are computed while the program runs. If they are constants, Swift is enough. Write
a vector whose lanes come from fixed lanes of another, and LLVM recognizes the whole initializer as one shuffle. Here
two big-endian numbers of 5 bytes each become two integers of 64 bits:<!-- src: OPTIMIZATION-old.md "9." "Constant shuffles don't need C" -->

```swift
// 10 bytes in (two 5-byte values, big-endian), two zero-extended 64-bit lanes out.
let v = span.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
let lanes = SIMD16<UInt8>(v[4], v[3], v[2], v[1], v[0], 0, 0, 0,
                          v[9], v[8], v[7], v[6], v[5], 0, 0, 0)
```
<!-- src: OPTIMIZATION-old.md "9." -->

The loop around it is a load, one `tbl`, and a store, and on an x86-64 processor the same Swift compiles to that
processor's shuffle. It is also the faster form. The C header's general lookup reads a table of 64 bytes, this one a
table of 16, and 4 MB of 3-byte values take 160 µs with it against 294.<!-- src: OPTIMIZATION-old.md "9." and "Three builds: NEON, portable C, Swift only" -->

**Going through memory.** Sometimes vector code has to meet code that isn't yours. A `forEach` that unpacks 16 bytes and
hands each value to the caller's closure leaves the closure scalar: adding up numbers that way was 2x slower than a
plain loop. In the other direction, LLVM merges the caller's computation with the shuffle behind it, and inserts byte
after byte.

A small buffer on the stack separates the two. To read, unpack 64 or 128 values into it, then run the closure over the
buffer in a plain loop, which LLVM vectorizes together with the closure. To write, compute a buffer of values in a plain
loop, then load, shuffle, and store them. Swift's `withTemporaryAllocation(of:capacity:)`
([SE-0524](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0524-span-temporary-allocation.md)) gives
such a buffer without a heap allocation. It pays only when the buffer is full: shorter runs took 37% more instructions,
so they keep the plain loop.<!-- src: OPTIMIZATION-old.md "9." "The same merging, without asm"; Bytes/Sources/Bytes/GroupShuffle.swift withUnsafeTemporaryAllocation (line 286) -->

#### Generic conversions are inlined only while they have few callers

This one surprised us, because nobody had touched the code that got slower. A decoder converted vectors to 16-bit lanes
with the standard library's `SIMD8<UInt16>(truncatingIfNeeded:)`, which is cheap when it is inlined. Then we
added two encoders, in other files of the same module, that used such conversions as well. The compiler weighs the size
of a function against the number of its callers. With more callers it kept the conversion as a function of its own, and
the decoder now called it in its innermost loop: 12 to 15% more instructions.

So after you add code to the module of a hot loop, look at the loop again, for a `bl` to a function whose name begins
with `specialized SIMD`. Where it matters, avoid the generic conversion. Interleaving a vector with zeros (`zip1`,
`zip2`) widens its bytes to 16 bits.<!-- src: AGENTS.md "Generic standard-library SIMD conversions are inlined only while they have few callers"; Bytes/Benchmarks/RESULTS-lzbitmap.md "a 12–15% regression from code added elsewhere in the module"; Bytes/Sources/Bytes/Builtins.swift _lowBytes (line 44) -->

#### An emulated instruction is no fallback

Code that should run on other processors needs something for where the instruction is missing. The obvious answer is a
function of the same name that does the same thing one lane after another. It works, and our build without NEON was 37
to 113x slower for it (Part I, ["Why emulating `tbl` is no fallback"](#why-emulating-tbl-is-no-fallback)). The algorithm
had been designed around an instruction that costs next to nothing, and here it cost 16 lookups.

So branch on whether the instruction exists, which is a constant at compile time, and use another *algorithm* where it
doesn't: the plain table loop, or one group at a time instead of sixteen.<!-- src: OPTIMIZATION-old.md "9." "An emulated instruction is no fallback"; AGENTS.md "Emulating a lookup"; Bytes/Sources/BytesCompression/LZBitmapDecoder.swift lines 319 and 781; Bytes/Benchmarks/RESULTS-lzbitmap.md "The decoder" -->

#### A kernel designed for one ISA is not a kernel for another

The same goes for algorithms from the literature, which are often designed for Intel's vector instructions. A Base64
encoder has to cut groups of 3 bytes into 4 values of 6 bits. On Intel's processors, the usual way moves each group into
a lane of 32 bits and cuts the values out there, with shifts and masks. We wrote that one for NEON, in
three variants. Our own sorts the bytes into three registers first, one for each place in the group
(**deinterleaving**), so that every shift works on 16 groups at once. In the table, the first row is ours. The last
column counts **micro-ops**, the steps that the vector units really start: a `tbl` with a large table is several of
them. At best, the borrowed design takes more than twice the instructions:<!-- src: Bytes/Benchmarks/RESULTS-base64.md "a reshuffling encoder kernel, not kept" -->

| Kernel (per 48-byte block) | Instructions | Vector work |
|---|---|---|
| Deinterleave, compute, interleave (kept) | 32 | 7 `tbl` (25 micro-ops), 10 for the fields, interleave folded into 2 `st2` |
| Reshuffle, 32-bit shifts and masks | 75 | 8 `tbl` (20 micro-ops), 44 for the fields |
| Reshuffle, per-lane shifts on 16-bit lanes | 143 | split into 64-bit halves with `rev32`/`trn2` |
| Reshuffle by lane picks | 243 | byte loads and lane inserts |
<!-- src: Bytes/Benchmarks/RESULTS-base64.md "a reshuffling encoder kernel, not kept" table -->

#### Case study: the Base64 encoder's kernel

The encoder in Bytes puts the section together. It works on 48 bytes at a time: sort them into three registers (three
`tbl`), cut out the 6-bit values with shifts and masks, map them to characters (`tbl` again), and interleave the four
registers of characters (`zip`). Its Swift source is in Part I (["Base64"](#base64)), its machine code in
[FOUNDATIONS.md, "A worked example: the Base64 encoding
kernel"](FOUNDATIONS.md#38-a-worked-example-the-base64-encoding-kernel).<!-- src: OPTIMIZATION-old.md "10." "Base64" kernel -->

These were the steps, all measured with 1 MB in one run. Look at the fourth: it removed more than half of the
instructions, and the speed stayed where it was.

| Step | GB/s |
|---|--:|
| One table lookup for each character | 0.86 |
| Characters computed with masks, vectorized by LLVM ([section 3](#branches-become-arithmetic-masks)) | 9.0 |
| Blocks of 48 bytes, by hand, with `tbl` | 19.1 |
| Blocks as elements of a typed span, so that the checks fold ([section 2](#loop-over-typed-spans)) | 18.9 |
| The last interleave with 8 `zip`s instead of 4 large lookups | 21.7 |
| Short inputs as one padded block (64 bytes: from 3.2 to 4.4 GB/s) | 21.0 |

In the newest comparison the encoder runs at 21.2 GB/s for 1 MB and 6.0 for 64 bytes, and allocates nothing.
Foundation's `base64EncodedData()` reaches 3.2 and 0.68. simdutf, the C++ library, is faster than ours, with 23.9 and
8.9. Part of the difference is two instructions that Swift can't reach through a vector type, `ld3` and `st4`, which
load and store with the sorting built in. A C version of our loop that uses them reached 23.1 in a run where the Swift
one measured
21.5.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-31, evening: Base64 against simdutf and Foundation", the run's rows "Encode 1 MB" (783.4 thousand cycles for 4 MiB: 8.97 a 48-byte block) and "Encode 64 B" --><!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): Base64Benchmarks rows "Encode 1 MB: Bytes (BytesReader → BytesWriter)" 205,695 ns / 2,799,615 instructions, ": Foundation base64EncodedData" 1,300,479 ns (3.23 GB/s), 0 mallocs; Bytes/Benchmarks/RESULTS-base64.md "How it got here" table, "Encoding (GB/s of input: M3 Ultra → M1 Max)" 1 MB row (21.5, Foundation 3.17), "Current (baseline final)" and "The ceiling" -->

What limits this loop are the lookups. A `tbl` with a table in four registers keeps the vector units busy three times
as long as one with a small table, and the encoder is full of them. That is why a step that removed half of the
instructions changed nothing, and a step that replaced four large lookups with eight `zip`s, which are *more*
instructions, gained 15%. Know what your loop is short of before you save on something
else.<!-- src: Bytes/Benchmarks/RESULTS-base64.md "How it got here" table (tbl-spans 18.9 → zip 21.7) and "The ceiling" table (19.5 → 21.8; its "gained 12%"); the "+12%" bullet under "How it got here" does not match its own table -->

The decoder learned the same lesson. Smaller lookups, and the table with inverted bits from above, brought it to 14.1
GB/s for 1 MB, ahead of simdutf's 12.0.<!-- src: OPTIMIZATION-old.md "10." "Base64 decoding: 12.8 GB/s, at the C ceiling"; Bytes/Sources/BytesBase64/Decoding.swift values(of:_:) (two keepingOutOfRange lookups = bytes_table4x/vqtbx4q and a 16-byte tbx); AGENTS.md "On M3, NEON ld4/st3 didn't beat uzp and tbl shuffles"; Bytes/Benchmarks/RESULTS.md "2026-11-27, later: …" Base64 paragraph -->

#### When not to

Look at the disassembly first: where the vectorizer succeeded, there is nothing to write by hand.

Then count registers as well as instructions. The ChaCha20 cipher rotates words by 8 bits, which takes two instructions,
a shift and an insert. A `tbl` does it in one. But the `tbl` needs its list of places in a register, and the loop
already used all 32, so other values went to the stack. The clever version had 323 instructions instead of
264.<!-- src: AGENTS.md "Register pressure beats instruction choice" -->

And scalar instructions beside a vector loop can be free. In AES-GCM, LLVM moved one small step out of the vector
registers and computed it with integers. We forced it back, and decryption became 18% slower: the vector units were the
ones with too much to do, and the integer units had been idle.<!-- src: LESSONS.md "Twelve AES chains, a GCM loop that's busy not waiting, and arrays lent across an await (2026-11-27)" bullet 4; Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight; GCM measured and left; …" (158 → 188 µs at 16 KB) -->

### 5. Inlining and specialization

#### What the compiler does, and where it declines

A call costs a few cycles, which is nothing for a function that decodes a file and everything for one that reads a byte.
Worse, a call is a wall: the optimizer cannot see through it, so everything that could have been merged across it stays
apart. **Inlining**, putting the callee's body where the call was, removes the wall. **Specialization** does the same
for generics, by compiling a copy of the function for one concrete type. Without it, a generic function asks at run time
how large its values are and how to copy them, and passes them through memory ([FOUNDATIONS.md, "Generics,
specialization, and metadata"](FOUNDATIONS.md#43-generics-specialization-and-metadata)).

The compiler does both on its own, if it can see the function's body and thinks it worthwhile. Three attributes change
what it sees and thinks:

- **`@inlinable`** makes the body visible to other modules. It lets them inline and specialize the function. It doesn't
  make them do it.
- **`@inline(__always)`** asks for inlining, strongly. It is still a request: in a large function the compiler can
  decline, silently. It did for the match search of a Brotli encoder, once the loop around it had grown, and the encoder
  ran 2–8% more instructions.<!-- src: AGENTS.md "@inline(__always) is a hint; @inline(always) is a guarantee" -->
- **`@inline(always)`**, without the underscores, is the guarantee. It came with Swift 6.3
  ([SE-0496](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0496-inline-always.md)), and it inlined
  that same function.<!-- src: AGENTS.md same; OPTIMIZATION-old.md "5."; FOUNDATIONS.md section 4 definitions; AGENTS.md "@inlinable doesn't mean inlined" -->

To find out what happened, look for a `bl`, ARM64's call instruction, in the hot loop's disassembly. The chart shows how
we go on from there:

```mermaid
flowchart TD
    A["a call in a hot loop"] --> B{"is it a trivial getter or a once-per-entry helper?"}
    B -- yes --> C["@inline(__always); then check the disassembly for bl"]
    C --> D{"still a call in the disassembly?"}
    D -- no --> H["done"]
    D -- "yes, in a large loop" --> E["@inline(always): the guarantee"]
    E --> F{"loop grew past the inliner's caller limit?"}
    F -- yes --> G["move the rare or once-per-call part out of line, taking values"]
    F -- no --> H
    B -- "no: runs rarely" --> I["@inline(never) static function taking values"]
```

#### Where forcing paid

**A helper in the innermost loop.** The call itself is the smaller part of the cost. The larger part is what it does to
the registers around it ([section 1](#1-keep-hot-state-in-registers)). Our CRC-32 with vector instructions keeps eight
running values in registers. In its first form a tiny function that loaded 16 bytes wasn't inlined, every call moved
those eight values to the stack and back, and the version with vectors was 3.5x *slower* than zlib. With
`@inline(always)` on the helper, it was faster.<!-- src: OPTIMIZATION-old.md "CRC-32: 1.7–2.3x zlib" -->

LZ4 shows the same in a decoder. It reads long lengths with a small function that runs rarely. As a call it kept the
input pointer in memory for the whole loop. Inlining it, and adding a shortcut for short copies that the C library has
too, took 29–39% off the instructions and 31–45% off the time.<!-- src: Bytes/Benchmarks/RESULTS-lz4-lzfse.md "What worked and what didn't" -->

**A helper that throws and takes an `inout` span.** In a large loop, the compiler tends to decline this combination. In
the DEFLATE decoder all the small helpers are marked `@inline(__always)`, and all were inlined but one: the
function that copies a match, which can fail and writes to the output. It has the guarantee now. Together with splitting
the decoder into small functions that keep their cursors in local variables, this was the largest part of the way from
2x slower than zlib to faster.<!-- src: OPTIMIZATION-old.md "DEFLATE: from 2x slower than zlib"; Bytes/Sources/BytesCompression/DeflateDecoder.swift `copyMatch` (`@inline(always)`, line 1169) beside `store`, `FastBits` methods (`@inline(__always)`); AGENTS.md "Codegen traps met there: an `@inline(__always)` throwing helper taking an `inout MutableRawSpan` stayed a call in a large loop (`@inline(always)` inlined it …)" (AGENTS.md gives a −10% → −35% figure; no RESULTS file records it, so it is not repeated here) -->

**Initializers, and code that a macro writes.** These are easy to forget. A record's generated initializer stayed a
call, and returned its 17 fields through memory: 1.5x the instructions of the same parser written by hand. Forced
inline, the two are equal. So mark an initializer `@inline(__always)` when a hot function calls it, and look for `init`
among the calls that remain.<!-- src: AGENTS.md "`@inlinable` doesn't mean inlined" and "Generated code needs @inline(__always)" -->

**A closure whose error type is inferred.** Swift can name the type of error that a closure throws. If you leave it out
and pass the closure to a generic function, the compiler assumes `any Error`, and then can't inline it as well (3% more
instructions in a function that builds arrays). Write the type: `{ (writer) throws(BytesError) in … }`
([FOUNDATIONS.md, "Typed throws and error boxing"](FOUNDATIONS.md#48-typed-throws-and-error-boxing)).<!-- src: AGENTS.md "Closures passed to a generic throws(E) parameter" -->

#### Rare paths stay out of line

Inlining has an opposite mistake. Code that is inlined takes space in the loop and registers from it, whether it runs or
not. We once gave DEFLATE's decoder a faster way to copy matches with very short distances. Inlined, it made the loop
15% larger and cost 12–14% on text, where such matches never occur. As a static function that takes values (the pattern
of [section 1](#1-keep-hot-state-in-registers)) it cost nothing there, and still took 38% off images with long runs of
one pixel.<!-- src: AGENTS.md "Rare paths stay out of line" -->

The larger the rare part, the more there is to gain. Our decoders have two loops each: a fast one for the middle of the
input and a careful one for its end, where every read is checked. With both in one function the compiler gave up on
inlining into either. In separate functions, the fast loop of DEFLATE shrank from 1,390 to 667 instructions, and
Brotli's decoder became 10–30% faster. So count a hot loop's instructions before and after you add anything to
it.<!-- src: OPTIMIZATION-old.md "Compression: DEFLATE and Brotli" item 2; AGENTS.md "Rare paths stay out of line" last sentence -->

#### Forcing has a ceiling: the inliner's caller limit

If forcing helps, why not force everything? Because the compiler also limits how large a *caller* may grow, and what
you force counts. Past the limit it stops inlining what it would have inlined on its own.

In an HTTP parser, we had forced every function that handles a header field into the loop over the fields. Then
`RawSpan.byteCount`, a getter of two instructions, turned into a call, three times for each field. Each call overwrote
the vector registers that held the lookup tables for names, and they had to be loaded again. The remedy was the opposite
of forcing. The same function also read the request's first line, once for each request, with a loop of its own. Moved
out of line, that left room again: a typical request went from 335 to 306 cycles, and one with very short fields from
520 to 429 (M1 Max).<!-- src: HTTPBytes/RESULTS.md "2026-11-23: HTTP/1 heads against cursed-http" step table rows 3 and 4 (req 335 → 306 (1,584 → 1,308 instructions), f1 520 → 429), and the closing paragraph "The inliner's limit is worth knowing beyond this parser" (whose own prose says −5% and −16%) -->

So after forcing something into a large function, look for calls to trivial things. [Section
12](#12-case-study-httpbytes) has the whole case.

Experiments run into the same limit. To try an idea, it is tempting to add a call or a second exit to a hot loop, and to
measure. What you measure is then a different loop: one of ours went from 29 to 85 instructions, before the idea had
done anything. Let the loop run to an earlier end instead, which doesn't change its shape, and call the new code behind
it ([section 12](#two-http1-gaps-and-what-closed-the-larger-one)).<!-- src: HTTPBytes/RESULTS.md "round 2, HTTP/1's remaining gaps" (nested duplicated loops, 85 instructions with calls against 29; the capped variant); AGENTS.md "Don't give a hot loop a second exit or a new call to test an idea" (`min(count - 64, block + 128)`) -->

#### Specialize on a constant, as a copy

A loop often has two variants that differ in a detail. Brotli's encoder looks up earlier occurrences in a hash table.
At its fastest setting each table entry holds one position, at the others several. One loop for both tests in every
round which it is, and the simple case pays for the general one.

You don't have to write the loop twice. Write it once, with the difference as a `Bool` parameter, and force it into two
small functions that each pass a constant. In each copy, the compiler knows the answer and removes the tests. The fast
setting ran 7–10% fewer instructions with a loop of its own:<!-- src: AGENTS.md "Specialize hot loops on a constant, as a copy" -->

```swift
// BrotliEncoder (simplified: the real functions also take the input, tables, and commands).
@inline(never) private mutating func parseSingle(…) -> (end: Int, commandCount: Int) {
    parse(…, single: true)     // qualities 1 and 2: the one-entry table's own copy of the loop
}
@inline(never) private mutating func parseBuckets(…) -> (end: Int, commandCount: Int) {
    parse(…, single: false)    // quality 3 and up
}
@inline(__always) private mutating func parse(…, single: Bool) -> (end: Int, commandCount: Int) { /* the loop */ }
```
<!-- src: AGENTS.md same; Bytes/Sources/BytesCompression/BrotliEncoder.swift parseSingle/parseBuckets/parse (lines 761–787) -->

The two `@inline(never)` keep the copies apart, so that each has all the registers to itself.

AES encryption uses the same shape with nine copies. The cipher has three key sizes, with 10, 12, or 14 rounds, and its
counter comes in three layouts. One function switches on both and calls one body with constants. In each of the nine
loops, the number of rounds is fixed, every key is in a register of its own, and nothing touches the stack, which
matters when a loop keeps 12 blocks and up to 15 keys in 32 registers.<!-- src: Bytes/Sources/BytesCrypto/AES.swift `counterModeBatches12` (line 328) and `batches12` (line 350); Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight; …" (the 8-block against 12-block table: AES-128 85 / 84 → 70 / 69 µs, AES-256 120 / 120 → 90 / 90 µs, p25; "No stack traffic in any of the nine loops; every `aesmc` right after its `aese` (1,188 pairs, checked in the disassembly)"); LESSONS.md "Twelve AES chains, …" bullet 2 -->

#### Function merging can undo a specialization

LLVM saves space by merging functions whose code is alike ([FOUNDATIONS.md, "Function merging, and benchmarks that
lie"](FOUNDATIONS.md#49-function-merging-and-benchmarks-that-lie)). Two copies of a loop that differ in one constant
are alike. They can become one function again that takes the constant as a parameter, and tests it in every round.

This is most dangerous in a benchmark that compares an old version with a new one. Both then run the same merged loop,
and the difference you wanted to measure is gone. Look for functions named `merged` in the compiled file (`nm
--defined-only X.o | xcrun swift-demangle | grep merged`).

Don't choose between the two with a variable in one function either. They would share the registers, and a change to one
then changes the other: in one of our comparisons, the version that we hadn't touched went from 70 K to 102 K
instructions. Give each an `@inline(never)` function of its own, as above.<!-- src: AGENTS.md "Old and new code in one benchmark run" -->

Merging can also prove a point. Write a function that uses a new, convenient API, and another that does the same by
hand. If the compiler merges them, the convenience costs nothing. Named bit fields in Bytes passed this test against
shifts and masks.<!-- src: AGENTS.md "Check a new API's codegen from another module" -->

#### Module boundaries and neighbors

Whether a call is inlined depends on more than the two functions involved. Four cases, each of which looked harmless:

- **A check added to a small helper.** One more test made an `@inline(__always)` function too large, and it became a
  call: 12% more instructions in an encoder's search. Count again after you touch a hot loop's helpers.<!-- src: Bytes/Benchmarks/RESULTS-lz4-lzfse.md Lessons last bullet -->
- **Comparing two values of another module's enum.** `==` on the standard library's `ByteOrder` is a call, even in a
  release build. A `switch` over the same two cases is a test. A writer that asked for the byte order at every field
  went from 71 to 53 instructions.<!-- src: AGENTS.md "The standard library's ByteOrder.== is a call" -->
- **An optional callback that does nothing.** A parameter with the default `{ _ in }` is convenient, and its call stayed
  in the loop: 2% in a validation that never used it. Give the plain case a function of its own.<!-- src: AGENTS.md "An empty default closure isn't free" -->
- **Helpers that are inlined, and still cost something.** We moved a part of bzip2's decoder into two helpers to use it
  twice. Both were inlined, the number of instructions stayed the same, and the decoder needed 17.4 cycles a byte
  instead of 14.3, because the instructions were now arranged differently. Compare the time after such a cleanup, and
  not only the instructions.
  <!-- src: LESSONS.md "bzip2's move-to-front in one fixed shape, and helpers that cost cycles (2026-12-20)" bullet 2; BytesCompression/Sources/BytesCompression/MoveToFront.swift `moveInFixedShape` comment -->

A profiler can mislead here as well. It names inlined code after the function it came from. So Instruments may list
`IndexingIterator.next`, or the `==` of `Int`, in a loop that calls neither: what it saw is the one instruction that is
left of them. Whether there is a call, only the disassembly can say.<!-- src: LESSONS.md "Matching libzstd 1.6.0's encoder cycle for cycle (2026-11-25)" bullet "Profilers name inlined code after its origin"; "Decoding multi-unit streams in parallel (2026-11-27)" bullet 6 -->

#### A public generic that is not inlinable runs unspecialized

If you remember one attribute from this section, take this one. A generic function can be specialized only by a compiler
that sees its body. Inside your module that is the case. From another module, a `public` generic function is a closed
box unless it is marked `@inlinable` (or `@export(implementation)`, below). It works, and it runs in its general form.

An HTTP server picks a compression by reading the client's `Accept-Encoding` header and comparing it with what it
offers. Our function for that took the offers as `some Sequence`, and was public without `@inlinable`. To walk a
sequence of unknown type, the general form keeps its iterator on the heap: 6 allocations for each call. Reading 2,599
such headers took 24 M instructions and 16,000 allocations. With `@inlinable`, a single pass over the header, and vector
searches ([section 12](#field-values-as-views-scanned-with-vectors)) it takes 3.51 M and none.

In the caller's disassembly, a specialized function has the word `specialized` in its name. If it isn't there, this is
the reason. A test that allows a benchmark no allocations finds it, too.<!-- src: HTTPBytes/RESULTS.md "round 2, dates and field values" ("Accept-Encoding negotiation was generic over `some Sequence` without `@inlinable`: unspecialized, it boxed its iterator (6 mallocs a value), and parsed the list once per offered coding; now inlinable and one pass") and the table row "Accept-Encoding (2,599), br/gzip/identity | 24 M, 16,000 mallocs | 3.51 M, 0"; AGENTS.md "A public generic function over `some Sequence` that isn't `@inlinable` runs unspecialized and boxes its iterator … `Tools/calls` on the caller shows `specialized` when it isn't" -->

The same mechanism also works for you. We had two parallel decoders that differed in one step, and made one generic type
of them, with that step as its parameter. Since it is inlinable, each user gets a copy made for its own step, and the
instructions stayed the same.<!-- src: LESSONS.md "One codec layer (2026-11-23, latest)" bullet 1 -->

#### `@export(implementation)` for generic code, and what cross-module optimization already carries

`@inlinable` has a price that you pay in every program. The library still compiles the function for itself, in case
somebody calls it from outside, and for generic code that is the slow general form. Nobody uses it, and the linker keeps
it in the executable all the same.

`@export(implementation)`
([SE-0497](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0497-definition-visibility.md)) hands the
body to the other modules *instead* of compiling it. The users' code is the same as with `@inlinable`, and the unused
copy is gone. For Bytes, where 535 declarations are marked, this made three test programs 8.5 to 19.5% smaller (the
largest from 3,887,784 to 3,556,300 bytes of code), at the same speed. So this is our rule:

- Generic code, members of generic types, and the internal stored properties that inlinable code reads are
  `@export(implementation)`.
- Everything else that should be inlined elsewhere stays `@inlinable`. There, one compiled copy in the library is right:
  where a call remains, all users share it.

Most small functions need neither. In a release build, Swift looks across modules on its own and carries over small
bodies, getters, and the `==` of enums (**cross-module optimization**). Turned off, a loop over bit fields took 267%
more instructions. What it doesn't carry are generic functions and large ones, and those need a mark from you. A wrapper
around a larger function is a good candidate: with its thin outer functions inlinable, CRC-32 of 64 bytes took 7.5% less
time.

We also tried the settings that promise this for a whole program, and use none of them. With link-time optimization
(**LTO**, where the linker runs the optimizer again over everything), the benchmarks of Bytes took 50 to 200% more
instructions and the programs became larger.

Where a function must stay out of line, say so with `@inline(never)`. That it is in another file, or in another module,
is no protection.
<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra: `@export`, CMO, bounds that wrapped, parking workers (2026-12-05)" "`@export` and cross-module optimization" bullets 1–5; AGENTS.md "Swift style"; Bytes/Benchmarks/RESULTS.md "2026-12-05, M3 Ultra" (`__text` sizes; LEB128 rows); BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" row "CRC-32 64 B (×16 K)" (−13.0% instructions, −7.5% interleaved time); Bytes/Sources/Bytes/CRC32.swift (the wrappers `@inlinable`, `_update` `@usableFromInline`) -->

#### When not to

Don't force what the compiler inlines anyway. Each force changes what it decides about the neighbors: one of ours made
its own benchmark 1% faster, and a program that used the library, built with another compiler version, 10% slower. Force
the one call you found in the disassembly, and measure the programs that use it.<!-- src: OPTIMIZATION-old.md "What tracking caught" table row 2; AGENTS.md "Cross-toolchain checks" -->

### 6. Allocation-free code

#### Why allocation matters

A piece of memory from `malloc` costs tens of nanoseconds to get and to give back. For a function that decodes a file
that is nothing. For one that handles a network packet, it can be most of the work. Encrypting 1,350 bytes with AES-GCM
takes 0.14 µs with Bytes, which allocates nothing, and 1.95 µs with Apple's CryptoKit, which allocates in every
call.<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening", the run's row "AES-128-GCM seal 1,350 B" (CryptoKit 1,946.6, Bytes 135.81 µs for 1,000) -->

With many threads it gets worse, because they all ask the same allocator. A parser for MQTT, a protocol for small
messages, that copies each packet's strings into `String` and `[UInt8]` allocates 3 or 4 times a packet. It is 8.6x
slower than one that returns views of the input on one core, and 18.6x on all
cores.<!-- src: Bytes/Benchmarks/RESULTS.md "crypto in Swift" table (d2-final); MQTT/Benchmarks/RESULTS.md "The views against the conventional code" (M3, d2-final code) -->

In Swift, allocations are easy to cause and hard to see: many of the ones in this section have no `malloc`, no class,
and no array in the source. So we count them. A benchmark that claims to allocate nothing has a limit of 0, and fails
when it does ([FOUNDATIONS.md, "Allocation gates"](FOUNDATIONS.md#53-allocation-gates)). The chart shows how to find out
where a surprise comes from; `swift_allocObject` is the runtime's function that makes an object on the
heap:<!-- src: AGENTS.md "Allocations:" lesson -->

```mermaid
flowchart TD
    A["zero-malloc gate fails"] --> B["static: look for bl swift_allocObject in the hot function"]
    B --> C{"a call site listed?"}
    C -- yes --> F["fix the pattern: box, array builder, closure, typed-throws catch, lazy member"]
    C -- no --> D["dynamic: an lldb breakpoint on swift_allocObject, hits grouped by first frame in your code"]
    D --> E{"freed again before it shows?"}
    E -- yes --> G["Instruments Allocations with malloc stack logging"]
    E -- no --> F
    G --> F
    F --> H["rerun the gate; record the count"]
```

<!-- viz: opt-tech-a-allocs -->
Allocation and instruction counts, before and after, from the fixes in this section. Each pair has its own scale.

| Case | Measure | Before | After |
|---|---|---|---|
| NativeAEA extraction (synthetic archive, M1 Max): a box per segment, two arrays per piece | mallocs | 822 | 476 |
| HTTPBytes `Accept-Encoding` negotiation, 2,599 values: unspecialized generic | mallocs | 16,000 | 0 |
| NativeZip, 2,000 small files: a local `func` passed as a closure | mallocs | 4,001 | 1 |
| NativeAEA verify without `-l`: strings per entry | mallocs | 176,000 | 3,000 |
| NativeAEA walker: a `[UInt8]` path per directory | mallocs | 34,781 | 4,712 |
| HTTPBytes QPACK, static-table decoding of 401 requests: a box per literal field | instructions | 5,190 K | 2,505 K |
| `BrotliEncoder` quality 1, a new coder per 64-byte stream: zeroed 4 MB window | instructions | 816,128 | 75,072 |
<!-- /viz -->

#### Technique 1: workspaces, allocated once

Work that needs memory is often repeated: one decoder decodes many streams, one key encrypts many packets. So give the
memory to an object that lives longer than one piece of work. Our decoders and encoders are structs that can't be copied
(`~Copyable`, so that the memory has one owner). They allocate their tables in `init`, 160 KB for Zstandard and 7.8 MB
for bzip2, and nothing after that. A `reset()` makes them ready for the next stream. The output goes into memory of the
caller's. Since that also holds everything decoded so far, a back-reference can copy from it, and the decoder needs no
buffer of its own for earlier output.<!-- src: Bytes/Benchmarks/RESULTS.md "Allocations" (Zstd 160 KB); RESULTS-bzip2.md API; RESULTS.md LZMA section; RESULTS-lz4-lzfse.md "Allocations"; RESULTS-lzbitmap.md "The decoder"; RESULTS-lzraven.md API -->

A function can't keep memory between calls, but it can let the caller bring it. The password hash `scrypt` needs
megabytes of scratch space. Ours says how much (`Scrypt.scratchByteCount`) and takes the buffer as an
argument.<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "scrypt" -->

**Tables that get copied.** An `InlineArray` keeps its elements inside the struct, without an allocation, which makes it
look ideal for a decoder's tables. In Swift 6.4, if you pass a large one to a function and index it there, the compiler
may copy the whole array for each element you read. A Zstandard decoder copied 512 bytes that way, 16,000 times for a
frame of 4 KB, which was 22% of its time. In an encoder the same mistake took 153 ms where 55 would do. Take the
array's `.span` once and index the span, or keep the table in memory that the decoder
allocates.<!-- src: AGENTS.md "InlineArray passed borrowing can be copied at every subscript"; OPTIMIZATION-old.md "Compression: DEFLATE and Brotli" item 1; Bytes/Benchmarks/RESULTS.md "Bugs found, and compiler issues" item (4); Bytes/Benchmarks/RESULTS.md "Zstandard decoding ... How it got there" -->

**Arrays that ask who owns them.** An `Array` in a struct has a different cost. Before every write it checks whether
somebody else shares its storage, since it would then have to copy it. In a loop that clears 256 entries one by one,
those are 256 checks. Take the array's `mutableSpan` before the loop, and there is one.<!-- src: LESSONS.md "7z extraction (2026-11-27)" bullet "Arrays stored in a decoder struct check their uniqueness on every write" -->

#### Technique 2: build arrays the cheap way

When you do need an array, how you make it matters for small ones. The initializers that give you uninitialized room,
`[UInt8](capacity:initializingWith:)` and its older, unsafe relative, allocate through a general function that isn't
specialized for bytes. That takes 27 ns and about 500 instructions more than an empty array, `reserveCapacity`, and
`append(addingCapacity:)`. For a megabyte it doesn't matter. For 1,000 arrays of 38 bytes, the second way took 27.6%
fewer instructions.<!-- src: AGENTS.md "The standard library's [UInt8](capacity:initializingWith:)"; OPTIMIZATION-old.md "11." "Building arrays" -->

Two conveniences make arrays where you wouldn't expect one:

- `min(a, b, c)` with three or more arguments collects them into an array first. In a hot loop, write `min(a, min(b,
  c))`.<!-- src: OPTIMIZATION-old.md section 12 table "min(a, b, c, …)"; RESULTS-lzbitmap.md Lessons -->
- `firstRange(of:)` on a `[UInt8]` allocates while it searches. A reader of tar archives that used it, and
  `removeLast()` on a slice, which can copy the array, allocated 23 times for each file. Loops over the bytes brought
  that to none, and removed a third of the instructions.<!-- src: LESSONS.md "tar and cpio (2026-11-27)" bullet "`firstRange(of:)` on `[UInt8]` allocated as it searched"; NativeAEA/Sources/NativeAEA/TarWalker.swift -->

#### Technique 3: closures that capture do not box if they are literals

A function that extracts a file often takes a closure that receives each piece of output, and the closure updates a
checksum and a count outside of it. Where do those two variables live? If you write the closure in place, as a
**literal**, the compiler sees that it is gone when the call returns, and leaves the variables on the stack. If you
declare a local `func` and pass its name, they move to the heap, each in a small object of its own (a **box**).
Decompressing 2,000 small files made 4,001 allocations with a local `func` and 1 with a literal.<!-- src: NativeZipArchive/Benchmarks/RESULTS.md "step4" -->

A task is the exception. `group.addTask { … }` keeps its closure until the task runs, so the literal is allocated, once
for every task. If all tasks do the same kind of work, make one closure before the loop and hand it to each. What
differs between them, here which item to take, comes from a shared counter. `ChildTaskBody` is BytesAsync's name for the
type of such a closure:

```swift
let worker: ChildTaskBody = {
    guard var index = claims.next.claim(below: count) else { return }
    …   // decode items, claiming the next one until none are left
}
for _ in 0..<width {
    guard claims.next.load(ordering: .relaxed) < count else { break }
    group.addTask(operation: worker)   // no box per task
}
```

This saved between 5 and 111 allocations in each of 32 benchmarks that start tasks. One more is hidden in the group:
`withDiscardingTaskGroup` wraps every closure once again, and `withThrowingDiscardingTaskGroup` doesn't. So we use the
throwing one even when nothing throws.
<!-- src: Bytes/Sources/BytesAsync/WorkerLoops.swift `ChildTaskBody` doc comment and `forEachClaimed`; LESSONS.md "A closure literal in `addTask` is a malloc for every task" and "Start tasks from `withThrowingDiscardingTaskGroup`" (2026-12-21) -->

#### Technique 4: typed throws without boxing

A function that says `throws` can throw anything, so the error travels in a box on the heap. A function that says
`throws(BytesError)` returns its error like any other value, without a box ([FOUNDATIONS.md, "Typed throws and error
boxing"](FOUNDATIONS.md#48-typed-throws-and-error-boxing)). A plain `do { } catch` around it undoes that: the error is
converted to `any Error`, and allocated after all. In a decoder that catches "not enough input" at the end of every
piece, that counts. Name the type in the `do` as well:<!-- src: AGENTS.md "Typed throws: do { } catch around a typed-throws call boxes the error" -->

```swift
// Illustrative: `decode(into:)` stands for any call that throws(BytesError).
do throws(BytesError) {          // the error stays an unboxed enum
    try block.decode(into: &output)
} catch {                        // `error` is a BytesError here
    …
}
```
<!-- src: AGENTS.md same (example schematic); the same form is in BytesCompression/Sources/BytesCompressionAsync/ParallelBlockDecoder.swift `BlockReadingStage.decode` (line 344, `do throws(BlockDecodingError)`) -->

Three things to know when you use typed throws widely:

- **Translating errors.** A format's parser usually turns the errors of the layer below into its own. That is this same
  block, with `throw MyError(error)` in the `catch`. Write it once, as a generic function that takes the body and the
  translation. In Bytes it is `rethrowing(as:_:)`, and it replaced about 180 such blocks.<!-- src: Bytes/Sources/Bytes/ErrorMapping.swift `rethrowing(as:_:)` doc comments; LESSONS.md "Moving clients onto Bytes' own API (2026-12-15)" first three bullets -->
- **The operator `??`** isn't typed. With a right side that throws, the error becomes `any Error` again. Use `if
  let`.<!-- src: LESSONS.md "tar and cpio (2026-11-27)" bullet "`??` with a throwing right side rethrows untyped" -->
- **Older functions that say `rethrows`** aren't either, and here the result is wrong, not only slow. Pass a closure
  with a typed error to `Array.withUnsafeMutableBytes`, and Swift 6.4.2 throws a different error, without a warning
  (Part III, ["Limitations and compiler bugs met in concurrency and
  nearby"](#5-limitations-and-compiler-bugs-met-in-concurrency-and-nearby)).<!-- src: AGENTS.md "Never pass a throws(E) closure to an untyped generic rethrows API" --><!-- src: LESSONS.md "tar and cpio (2026-11-27)" bullet "`??` with a throwing right side rethrows untyped"; "One archive layer, two tools, and the app (2026-11-27)" bullet "Swift 6.4.4 crashed in LLVM's verifier" (not reduced or reported) -->

#### Technique 5: make rarely used members on first use

A workspace grows with every feature. Our ZIP decoder got a second decoder and a buffer of 256 KB for encrypted files.
Few archives have those, but every decoder carried them, and a program that verifies an archive makes one decoder for
each core: it allocated 46% more, for something that it didn't use. Store such a part as an `Optional` and make it
when it is first needed. In our decoder for Apple's archives the same change saved about 35 MB.

With a type that can't be copied, this takes one piece of syntax. `x!.mutate()` works. Reading `x!.property` would take
the value out of the optional. Borrow it instead, with `switch x { case let .some(y): … }`.<!-- src: OPTIMIZATION-old.md "11." "Make rarely used ~Copyable members on first use"; NativeAEA/RESULTS.md "Encoders and decoders made on first use"; AGENTS.md "~Copyable members made on first use" -->

`Decompressor`, which reads any format ([Part I](#one-decoder-over-every-format-decompressor)), does this for each of
them: a format's decoder is made for its first stream, and kept.<!-- src: Bytes/Sources/BytesCompression/Decompressor.swift (each format's state "made on its first stream, then kept"); Bytes/Benchmarks/RESULTS.md "Cleanups after the unification (2026-11-22, M1 Max; …)" bullet "Decompressor/DecompressionFormat" ("LZMA and xz state made on the first streaming call (a whole-buffer decode no longer builds two probability models)") -->

Don't do it for memory that is merely large. A big buffer costs little to allocate, since the system supplies its pages
only when they are touched. Made lazily, it needs a placeholder first, and that is one allocation more. And "on first
use" has to mean once: a fallback that makes its decoder each time it is needed turns a rare case into an allocation for
every item. A test that counts how many were made will show it.<!-- src: LESSONS.md "Making decoders, one-shot spellings, limits (2026-11-24, fix plan E1)" last bullet ("A lazily made buffer is one more malloc"); "Decoding multi-unit streams in parallel (2026-11-27)" bullet "A per-unit fallback is easy to make a per-unit allocation" -->

#### Technique 6: no lazy globals on the hot path

A table of constants belongs in a `static let`. If its initializer is a literal, the compiler writes the values into
the program's data, and reading one is a load. If the initializer has to *run*, as in `(0..<256).map { … }`, Swift runs
it at the first use, and every later use first asks whether that has happened (`swift_once`; [FOUNDATIONS.md, "Lazy
globals: `swift_once`"](FOUNDATIONS.md#45-lazy-globals-swift_once)). In a hot loop that question is asked in every
round.

The border between the two is not where you might expect it. Here are two ways to write the four bytes that begin a ZIP
header. The first is a literal, and costs two instructions. The second swaps the bytes of a number, which the compiler
can't do in advance, so it is computed at the first use. With a constant of that second kind, parsing ZIP records took
41% more instructions (281 K, not 199 K):<!-- src: OPTIMIZATION-old.md "11." "Write constants as literals"; AGENTS.md "Literal static let arrays and InlineArrays are statically initialized" -->

```swift
// The literal's digits are the bytes in memory order: 50 4B 01 02.
static let signature: Byte4 = 0x50_4B_01_02              // folded into the code: two instructions
static let signature = Byte4(0x504B_0102, .bigEndian)    // byte swap: swift_once on every use
```
<!-- src: OPTIMIZATION-old.md "11." -->

The machine code shows what a use of each kind costs. The first table is a computed array, the second a literal
`InlineArray`, whose count is part of its type. Both are read at an index that is masked, so it can't be out of range.
The computed one asks whether it has been initialized, loads the array's address, loads its count, and compares. The
literal one is an address and a load:<!-- src: probe ~/Scratch/docs-split.noindex/probes/opt-tech-a/globals.swift, `xcrun swiftc -O -emit-assembly -parse-as-library` (Swift 6.4.4): globals.s lines 172–230 -->

<!-- viz: opt-tech-a-lazy-global -->
A computed `static let` (`(0..<16).map { … }`), read as `Tables.computed[i & 15]`:

```asm
; x0 = i, the argument. A global's address takes two instructions: `adrp` loads the address of the 4 KB page that
; holds it (`@PAGE`), and the load or add that follows adds the offset within the page (`@PAGEOFF`).
adrp  x8, Tables.computed.once@PAGE
ldr   x8, [x8, Tables.computed.once@PAGEOFF]   ; x8 = the once token (a word the runtime sets when initialized)
cmn   x8, #1                                    ; compare with -1 (cmn adds 1): sets the flags; -1 means initialized
b.ne  slow                                      ; not -1 (not yet): jump to `slow`, which calls swift_once, then back
adrp  x8, Tables.computed@PAGE
ldr   x8, [x8, Tables.computed@PAGEOFF]         ; load the array's storage pointer
and   x9, x0, #0xf                              ; x9 = i & 15
ldr   x10, [x8, #16]                            ; load the array's count (stored 16 bytes into the storage)
cmp   x9, x10                                   ; bounds check: compare the index with the count
b.hs  trap                                      ; index >= count (unsigned): jump to the trap
add   x8, x8, x9, lsl #2                        ; x8 = storage + index * 4 (`lsl #2` shifts the operand left 2 first)
ldr   w0, [x8, #32]                             ; w0 = the element, 32 bytes past that (the elements start there)
```

A literal `static let` of `InlineArray<4, UInt32>`, read as `Tables.literal[i & 3]`:

```asm
; x0 = i, the argument.
and   x8, x0, #0x3                              ; x8 = i & 3
adrp  x9, Tables.literal@PAGE                   ; x9 = the address of the page holding the table
add   x9, x9, Tables.literal@PAGEOFF            ; x9 += the offset in the page: the table's address, a constant
ldr   w0, [x9, x8, lsl #2]                      ; w0 = the 4-byte element at x9 + (x8 << 2): the index scaled by 4
ret                                             ; return; the element is in w0
```
<!-- /viz -->

A table that is too large to write out can be computed once and copied into the decoder when the decoder is made. Then
the question is asked once for each decoder, and the loop reads its own memory. This helps even for a literal table:
Brotli's decoder ran 1.1 to 1.7% more instructions when it read its table from the program's data, and not from its own
copy.<!-- src: LESSONS.md "Making decoders, one-shot spellings, limits (2026-11-24, fix plan E1)" bullets 1 and 2; Bytes/Sources/Bytes/BytesWriter.swift `_shortMatchIndices` (line 988, doc comment) -->

So measure after you remove a lazy global. When the tables of our CRC-32 became literals, short inputs took 10.7% *more*
instructions, because LLVM computed the tables' addresses again in the loop. Only with the loop in a function of its own
was it an improvement, of 3.3%. And don't read a lazy global inside a loop that you measure: for some time after the
first use the question is much more expensive, and the benchmark gives two different results ([section
13](#13-measuring-honestly)).<!-- src: AGENTS.md "A table that becomes a compile-time constant can make LLVM rematerialize"; Bytes/Benchmarks/RESULTS.md "Cleanup and improvements" "CRC-64's table as a literal" and table row "CRC-32 tables, 64 B"; AGENTS.md "No lazy globals inside a measured loop" --><!-- src: LESSONS.md "Making decoders, one-shot spellings, limits (2026-11-24, fix plan E1)" bullets 1 and 2; Bytes/Sources/Bytes/BytesWriter.swift `_shortMatchIndices` (line 988, doc comment) -->

#### Technique 7: waits that do not allocate

A task that waits for another hands out a **continuation**, a value that resumes it later. The familiar one,
`CheckedContinuation`, allocates for every wait, to be able to warn when it is lost. Since macOS 27 there is a better
one: `Continuation<Success, Failure>` can't be copied. Resuming it uses it up, so resuming twice doesn't compile, and
losing one stops the program with a message. Because the compiler does the checking, there is nothing to allocate.

The same thought applies to everything around a wait:

- **Don't wait when you needn't.** Look at the shared state under a lock first, and answer at once if the value is
  there. Then a call with nothing to wait for never makes a continuation. (Part III, ["NativeAEA: from threads to
  structured concurrency"](#3-nativeaea-from-threads-to-structured-concurrency), and [section
  11](#11-techniques-in-the-projects-built-on-bytes) show it in use.)<!-- src: AGENTS.md "Waits are Mutex state plus a continuation"; Bytes/Sources/BytesAsync/Waiting.swift header comment ("Nothing is allocated per wait", "Until 2026-11-25 BytesAsync had its own `Continuation`: a `CheckedContinuation` in debug builds, an unchecked one in release"); LESSONS.md "Noncopyable continuations and buffer leases (2026-11-25)" bullet 1; NativeAEA/RESULTS.md "2026-11-25: buffer leases and the standard library's `Continuation`" table (mallocs 368 → 365, 434 → 435, 442 → 443; instructions equal) -->
- **A queue of one needs no array.** Usually a single task waits. Keep the first waiter in a property, and make an array
  only for the second.
- **A job needs no closure.** Handing a closure to another thread allocates it: 2,004 allocations for 1,000 jobs. If all
  jobs run the same code, pass the values in a small object that is used again for the next job. That took about
  5.<!-- src: Bytes/Sources/BytesAsync/Waiting.swift `WaiterQueue` doc comment; LESSONS.md "Mallocs and system calls toward zero (2026-12-11)" bullets "A job queued as an escaping closure…" and "A waiter queue needs storage only when two wait" -->

#### Technique 8: stack buffers, and allocations per entry

**A buffer for a moment.** For a few hundred bytes that only one function needs, the stack is the place. Swift has two
ways, and each has a limit that its name doesn't tell. `withUnsafeTemporaryAllocation`, and its safe successor
`withTemporaryAllocation(of:capacity:)`, use the stack up to 1,024 bytes. At 1,025 they call `malloc`. A local
`InlineArray` stays on the stack at any size we tried (up to 64 KiB), but only in a synchronous function. An `async`
function keeps its variables in memory of the task's, which comes from `malloc` when it is large. So give the part that
needs the buffer a synchronous function of its own.<!-- src: OPTIMIZATION-old.md "9."; LESSONS.md "Mallocs and system calls toward zero (2026-12-11)" (Growth and the stack) -->

**An array that grows.** `reserveCapacity` is meant to save allocations, and in a loop it does the opposite. An array
that runs full doubles its storage, so that few copies are needed. `reserveCapacity(count + n)` asks for exactly that
much, and gets it, so the next round has to copy everything again. Filling 64 MiB in rounds of 4 KiB took 4,103
allocations and 10 *seconds* this way, and 16 allocations and 12 ms with doubling. Reserve once, if you know the size
at the start, or don't reserve.

**A little for each item.** A string or two for each file in an archive is nothing, until the archive is large. A
program that verified one built the names of all its files, in case it had to print them: 176,000 allocations. Made only
when something is printed, 3,000 were left. Keep a name as what it is in the input, a range of bytes, until somebody
wants to read it. Reading a ZIP archive's list of files went from 2,290 allocations to 3 that
way.<!-- src: NativeAEA/RESULTS.md "Per-entry allocations" --><!-- src: LESSONS.md "Mallocs and system calls toward zero (2026-12-11)" (Growth and the stack; Per-item allocations in formats), Apple M3 Ultra, Swift 6.4.4 -->

#### Technique 9: a `var` pointer borrowed by spans is heap-boxed

This one looks like the most harmless code in the section. A decoder gets its input either from a mapped file or from a
buffer that it has just read into. So it declares `var stored: UnsafeRawBufferPointer`, sets it in the `if` or in the
`else`, and then makes a span of it. A span borrows what it is made from, for as long as it lives. With a variable that
could still change, the compiler gave that variable a place on the heap: 32 bytes, for every block of an archive.

A constant can't change, so it needs no such place. Declare it with `let` and set it once on every path:

```swift
// BytesCompressionAsync's BlockReadingStage.decode (the decode that NativeAEA and the other block formats share),
// the fixed form: constants, each set once on every path.
let stored: UnsafeRawBufferPointer
if let mapped = unsafe storedBytes(of: job) {
    unsafe stored = mapped
} else {
    …
    unsafe stored = UnsafeRawBufferPointer(target)
}
let destination = unsafe job.isStored ? output : scratch
let input: UnsafeRawBufferPointer
if try unsafe prepare(job, stored: stored, into: destination) {
    unsafe input = UnsafeRawBufferPointer(destination)
} else {
    unsafe input = stored
}
```
<!-- src: BytesCompression/Sources/BytesCompressionAsync/ParallelBlockDecoder.swift `BlockReadingStage.decode` lines 318–339 (the code and its comment: "`stored` and `input` are constants, each set once on every path: a `var` assigned in branches and borrowed later can be boxed on the heap (AGENTS.md)"); the earlier form lived in NativeAEA/Sources/NativeAEA/SegmentStream.swift (the source's old listing, lines 304–341, no longer exists there after the unification of the codec layers); NativeAEA/RESULTS.md "2026-11-22, evening: allocations in an extraction, traced" "What it found" bullet 1 ("A heap box per segment (185 of 189) in `SegmentStream.decode`: a 32-byte `swift_allocObject`") -->

Together with two small arrays for each large file, which the same search found, this took the allocations of an
extraction from 822 to 476. The instructions stayed the same, since each block is large. In HTTP/3's header decoder the
same box was made for every header field, and removing it halved the work: 401 requests took 2.5 M instructions, not 5.2
M (both on the M1 Max; [section 12](#qpack-share-the-core-let-the-caller-hold-the-blocked-streams) has that code).

Such a box is hard to see in Instruments, which doesn't name the caller of an allocation that is freed right away
([FOUNDATIONS.md, "Allocation gates"](FOUNDATIONS.md#53-allocation-gates)). Look in the hot function's disassembly for
`bl swift_allocObject`, or let a breakpoint on that function count.<!-- src: HTTPBytes/RESULTS.md QPACK "What moved the numbers" table (static: first version 5,190 K; "The literal step's name as lets set once per path" 2,505 K) and AGENTS.md "HTTPBytes as a whole" ("A var pointer assigned in branches and borrowed by a span is heap-boxed again (QPACK's literal decode: one allocation per field, 5.2 M → 2.5 M instructions as lets)"); HTTPBytes/Sources/HTTP3/QPACKDecoder.swift literal(...) (line 640, comment at line 643) -->
<!-- src: NativeAEA/RESULTS.md "2026-11-22, evening: allocations in an extraction, traced" "What it found" bullet 2 and the table (row "Extract: archived": "822, 815 → 476 (−42%)", "401 G, unchanged", "1,454 → 1,458 MB"; "7,364 heap allocations in the whole process"; "Every allocation over 1 MB is a buffer, made once"); Disk/RESULTS.md "2026-11-22, evening: bridges without allocations"; AGENTS.md "A local `var` pointer assigned in branches and borrowed by spans was heap-boxed" (the `Tools/calls` check) -->

#### Technique 10: making a coder costs what it touches

The advice to keep an encoder and use it again doesn't help a caller who has one small message. What does it cost to
make an encoder for 64 bytes? A Swift collection made with `repeating: 0` writes every one of its elements, and an
encoder's buffers are made for large inputs. So a Brotli encoder first wrote zeros into a buffer of 4 MB, which a
message that comes in one piece never uses.

Most of that memory is written before it is read, so nobody needs the zeros. Allocate it uninitialized, clear only what
really is read first, and clear that 16 bytes at a time ([section 3](#what-stops-the-vectorizer)). The table shows what
making a coder and handling one stream of 64 bytes cost before and after:<!-- src: LESSONS.md "Small inputs and making coders (2026-11-24, fix plan C)" bullet 2; BytesCompression/RESULTS.md "Making coders (C4)" intro -->

| New coder per 64-byte stream (instructions) | Before | After | Change |
|---|---:|---:|---:|
| `BrotliEncoder` quality 1 | 816,128 | 75,072 | −90.8% |
| `BrotliEncoder` quality 5 | 873,472 | 167,168 | −80.9% |
| `DeflateEncoder` level 1 | 197,248 | 81,472 | −58.7% |
| An `.xz` decoder, whole input at once | 74,880 | 12,848 | −82.8% |
| An `.xz` decoder, input in pieces | 76,608 | 11,088 | −85.5% |

<!-- src: BytesCompression/RESULTS.md "Making coders (C4)" table "`New coder per 64 B stream` (instructions)" (rows BrotliEncoder quality 1 and 5, DeflateEncoder level 1, LZMA2Decoder (.xz whole), XZDecoder (streamed)) -->

Don't guess what the time goes into. Run a small program that makes the object in a loop under Instruments' Time
Profiler. For bzip2 it was clearing memory. For Brotli's decoder it was computing a table of 704 entries, always the
same one (79% of the time), and for DEFLATE's it was building two fixed tables (over 90%).

Uninitialized memory asks for care, because a mistake may not show. Memory fresh from the system is zero, so
a test that reads something unwritten passes. Two habits help. Run the tests with the environment variables
`MallocPreScribble=1` and `MallocScribble=1`, which fill new memory with 0xAA. And test an encoder with a short input
*after* a long one: what the long one left behind is what the short one would find. One missing clear in our DEFLATE
encoder passed every other test.<!-- src: LESSONS.md "Making decoders, one-shot spellings, limits (2026-11-24, fix plan E1)" bullets 1, 3, 4; "Small inputs and making coders (2026-11-24, fix plan C)" bullets 2 and 6 -->

#### Technique 11: memory given back is memory unmapped

Sometimes the question isn't speed but how much memory a program holds while it does nothing. Releasing a decoder should
lower that number, and often it doesn't. `malloc` keeps large blocks that were freed, in case somebody asks for one of
that size again. We allocated, filled, and freed four blocks of 96 MiB, and the system still counted 385 MB for the
process more than a second later.

Memory that you get from `mmap` goes back at once with `munmap`. So Bytes' codecs map what is 9 MiB or larger, and leave
smaller buffers to `malloc`, whose habit is an advantage for a buffer that is soon needed again. To measure, use a
process of its own: Swift Testing's exit tests (`#expect(processExitsWith: .success) { … }`) start one, where other
tests can't change the number.<!-- src: LESSONS.md "Giving memory back, and positions past 2^32 (2026-11-25)" bullets 1, 3, 4 -->

#### Technique 12: one slab for a task's async frames

An `async` function can stop in the middle and go on later on another thread, so what it needs afterwards can't be on a
thread's stack. Each task has a small stack of its own for them (the variables of one call are its **frame**). It begins
with a few hundred bytes, and grows by slabs of 1 KiB, or of the frame's size if that is larger. Each slab is a
`malloc`. A task that calls a few functions deep, with large frames, takes five to ten of them. Nothing in the source
shows it. Even an optional that is `nil` takes its full size in the frame, if it is needed after an `await`.

A slab that becomes empty is kept, and later frames use it as long as they fit. So one large slab at the beginning can
serve the whole task. `reserveTaskStack()` in BytesAsync takes one of 8 KiB:

```swift
group.addTask {
    await reserveTaskStack()   // first thing in the child task
    await decodeAll()          // everything with a large frame is called after it
}
```

The call has to come first, and what needs room has to be in functions that are called after it, because the closure's
own frame exists before its first line runs. Use it only where a task really takes several slabs, which Instruments'
Allocations shows as `swift::StackAllocator`. Our block decoders begin with a frame of 100 KB, which is a slab of its
own in any case, and there the call only added one more.
<!-- src: Bytes/Sources/BytesAsync/TaskStack.swift; LESSONS.md "One slab for a task's async frames (2026-12-21)" -->

#### When not to

A limit of zero is there to notice changes. It isn't a goal in itself. Work on several threads allocates to start them:
`concurrentPerform` 27 times on 24 cores, a task group 98 times. Nobody notices that next to the compression of a file.
What counts is that the number doesn't grow with the input.<!-- src: OPTIMIZATION-old.md "Compression: DEFLATE and Brotli" (thread pools allocate a few dozen small blocks per call); RESULTS.md "Parallel compression: a chunk scheduler" Allocation bullet -->

And counting allocations slows a program down, so benchmarks that count are kept apart from benchmarks that measure
time ([section 13](#13-measuring-honestly)).<!-- src: AGENTS.md "The malloc interposer costs ~10%" and "package-benchmark's malloc interposer traps on thread exit" -->

### 7. Branches and data-dependent work

#### What goes wrong

Two programs that run equally many instructions can take very different times. The slow one is waiting: for a guess
that was wrong, or for a result that the next step needs. Neither shows in the source, and neither shows in a count of
instructions.

**Wrong guesses.** A processor doesn't wait to find out which way a branch goes. It guesses, and begins to work on that
side (**branch prediction**). If the guess was wrong, a **mispredict**, all that work is thrown away, about 18 cycles of
it on an M3
Ultra<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/core-mispredict.tsv (17.7) --> ([FOUNDATIONS.md, "Branches, prediction, and mispredicts"](FOUNDATIONS.md#15-branches-prediction-and-mispredicts)).
For a loop's end or a check that never fails, the guesses are nearly always right. For a branch that depends on a bit of
compressed data, they are right half the time.

**Waiting for a result.** When each step needs the result of the one before (a **dependency chain**), the steps run one
after another, however many the processor could do at once ([FOUNDATIONS.md, "Latency, throughput, and dependency
chains"](FOUNDATIONS.md#12-latency-throughput-and-dependency-chains)).

Decompression has both. Each symbol decides where the next one begins, which is a chain, and what kind of symbol it is,
which is a guess. Ciphers and hashes are long chains by design. For such loops, judge by cycles and not by
instructions. Instruments has a template for it, CPU Counters, which says what share of the cycles was *discarded*
(wrong guesses), and what share the processor spent waiting: for instructions (the **front end**) or for results (the
**back end**). The chart shows what to do with the answer:<!-- src: AGENTS.md "Tools/counters"; FOUNDATIONS.md section 1 for definitions --><!-- src: Bytes/Benchmarks/RESULTS-bzip2.md "What worked" first bullet ("judge this pass by cycles"); RESULTS-lz4-lzfse.md Lessons -->

```mermaid
flowchart TD
    A["a loop is slow"] --> B["CPU Counters: bottleneck analysis"]
    B --> C{"discarded share high?"}
    C -- yes --> D["unpredictable branch: make the choice a mask or a select; or add unlikely to the other condition"]
    C -- no --> E{"back end stalled?"}
    E -- yes --> F["a load or a chain: find the stalled instruction with Time Profiler; shorten the chain"]
    E -- no --> G{"retiring useful work, SIMD instructions near the pipes' limit?"}
    G -- yes --> H["throughput bound: count every micro-op; fewer instructions, not shorter chains"]
    G -- no --> I["front end: a call in the loop, or a loop too large"]
```

<!-- viz: opt-tech-a-instr-vs-time -->
Instructions against time for changes in this section. Each change is two bars: the change in instructions (exact
counts) and the change in time (or cycles, where marked). A bar to the left is a decrease. The sections' lesson is the
gap: a loop bound by a chain or a branch does not follow its instruction count.

| Change | Instructions | Time |
|---|---|---|
| LZMA matched-literal and tree steps, x-ray (M1 Max) | +9.8% | −4.0% |
| NativeZip xz: Compression's stream to Bytes' decoder, 32 MB text (M1 Max) | +7.6% | −29% |
| ChaCha20-Poly1305 stitched, 1 MB | −1.5% (8.77 M to 8.64 M) | −40% |
| HTTP request heads: per-line scans to block masks, per byte (cycles) | +21% (2.62 to 3.18) | −33% (0.93 to 0.62) |
| Base64 encoder: checked loads to typed spans, 4 MB | −56% (5.0 M to 2.2 M) | about 0% |
| DEFLATE inflate, dickens: state in locals (M1 Max) | −39.5% (129 M to 78 M) | 0% (11.0 ms) |
| SHA's typed view, 1 MB (M1 Max) | −19% to −21% | about 0% |
| GCM: shorter GHASH recurrence, seal 1 MB (M1 Max) | −7% | about 0% |
<!-- /viz -->
<!-- src: Bytes/Benchmarks/RESULTS.md "The second cleanup pass (2026-11-22, late, M1 Max; …)" `pass2` table (LZMA x-ray 1.46 → 1.61 G, +9.8%; 150 → 144 ms, −4.0%); NativeZipArchive/Benchmarks/RESULTS.md step17 (xz 1,257 M → 1,352 M, +7.6%; 207 → 148 ms, −29%); Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305, stitched" (8.77 M → 8.64 M; 691–764 → 419–421 µs, −40%); HTTPBytes/RESULTS.md "The design, from three prototypes" table (2.62 → 3.18 instr/B, 0.93 → 0.62 cycles/B; computed ratios +21.4%, −33.3%); OPTIMIZATION-old.md "6." and Bytes/Benchmarks/RESULTS-base64.md (5.0 M → 2.2 M, computed −56%; throughput unchanged); Bytes/Benchmarks/RESULTS.md "Cleanups after the unification" (129 → 78 M, −39.5%; dickens 11.0 → 11.0 ms); LESSONS.md "Block loads, `cmeq`, and dense candidates (2026-11-25)" bullet 7 (SHA's 19–21% fewer instructions, flat 1 MB time; drawn at −20%; BytesCompression/RESULTS.md "2026-11-25, later: SHA's blocks as a typed view" rows SHA-1 1 MB 2,167 K → 1,756 K, 453 → 453 µs and SHA-256 1 MB 2,067 K → 1,641 K, 468 → 473 µs) and "Twelve AES chains, …" bullet 3 (7% of instructions, no time) -->

#### The LZMA range coder: a bit from the borrow

LZMA, the method of 7-Zip and `.xz`, compresses well and decompresses slowly, because it works on single bits. For each
bit it has a **probability** that this bit is 0. The decoder multiplies to split a range of numbers in that proportion,
and looks on which side of the split the input lies. That side is the bit. It also says which probability to use for
the next bit. So this is a chain of a load, a multiplication, a comparison, and a choice, for every single bit.

Our first version followed the C code's structure and was slower than Apple's Compression framework. The counters said
why: 52% of its cycles were thrown away after wrong guesses. The source had `one ? 1 : 0`, which reads like a value.
LLVM had made a branch of it. Compressed data looks random, so the processor guessed wrong about every other time.

The remedy is to get the bit from arithmetic. Subtract the two numbers in 64 bits, and when the first is smaller, the
result is negative: its top bit is the answer.<!-- src: Bytes/Benchmarks/RESULTS.md "LZMA ... How it got there" last paragraph block -->

```swift
// LZMACore.swift (simplified). `code` and `bound` are 32-bit values; subtracted as 64-bit values, the
// difference borrows into its top bit exactly when code < bound, which is a decoded 0.
let difference = UInt64(code) &- UInt64(bound)
symbol = symbol &<< 1 | (Int(truncatingIfNeeded: difference &>> 63) ^ 1)   // append the bit: 1 when code >= bound
```
<!-- src: AGENTS.md "LZMA decoding (the decoder agent)"; Bytes/Sources/BytesCompression/LZMACore.swift step (line 190), the `difference` at line 193 and the bit at line 417 -->

That was one step of several. The table has them all, in cycles for each byte of output, for three pieces of data from
an Apple archive. Compression took 44.9, 11.3, and 30.9. The steps that helped most are the third, which removed the
guesses, and the fourth, which shortened the chain:<!-- src: Bytes/Benchmarks/RESULTS.md LZMA table -->

<!-- viz: opt-tech-a-lzma-steps -->
| Step | seg0 / seg60 / seg255 cycles per byte |
|---|---|
| The reference's structure | 60.8 / 13.3 / 36.7 |
| `@inline(always)` on the range decoder's methods | 60.9 / 12.9 / 35.1 |
| Tree bits computed arithmetically, literal loops of 8 | 48.9 / 12.2 / 33.1 |
| Plain literal: both children loaded while the parent decodes | 41.9 / 11.2 / 31.9 |
| Matched literal: both candidates loaded ahead | 40.4 / 10.7 / 28.8 |
| Normalization threshold in a register (`cmp` instead of `lsr` + `cmp`) | 38.3 / 10.4 / 28.4 |
| Normalization deferred into the next bit | 37.6 / 10.3 / 28.0 |
| Children loaded ahead in every tree | 36.7 / 9.4 / 25.8 |
| Literal and matched-literal trees written out | 36.1 / 9.3 / 25.3 |
<!-- /viz -->
<!-- src: Bytes/Benchmarks/RESULTS.md LZMA "How it got there" table -->

How do you shorten a chain that has to go through every bit? By doing both possibilities ahead of time. The next
probability is one of two, which are neighbors in memory. Load both while the current bit is still being decoded, and
when the bit is known, pick one. The load is no longer something that anybody waits for. One bit then takes about 6
cycles instead of 11.

This is more work: half of what is loaded is never used, and choosing takes instructions of its own. The instructions
for a byte *rose*, from 93.5 to 99.7 on the first piece of data, while the cycles fell from 60.8 to 36.1.

One branch stayed. Every few bits, the decoder has to fetch another byte of input (**normalization**). Whether it does
is easy to guess, and each version without the branch was 2–10% slower.<!-- src: Bytes/Benchmarks/RESULTS.md LZMA "How it got there" last paragraph; AGENTS.md "The normalization branch predicts well" -->

<!-- viz: opt-tech-a-range-chain -->
One tree bit, as a chain. Before, the next bit's probability load waits behind the current bit's multiply, compare, and
select (about 11 cycles from one bit to the next). After, both candidate children are loaded while the parent bit
decodes, so the next bit's load is already done when the select picks its result (about 6 cycles). The totals are the
measured ones; the split into stages in the picture is schematic.

| Stage | Before | After |
|---|---|---|
| Pick the probability | on the chain (a load after the select) | off the chain (both children loaded ahead) |
| Multiply: `bound = (range >> 11) * p` | on the chain | on the chain |
| Compare: `code` against `bound` | on the chain | on the chain |
| Select: next range, code, node | on the chain | on the chain, feeding the next bit directly |
| Chain per bit | about 11 cycles | about 6 cycles |
<!-- /viz -->

The decoder in Bytes takes 0.70 to 0.77 of the cycles of Apple's Compression on every file we measure, and Compression
is ahead of liblzma 5.8.5, the library of the `xz` command, on each. `dickens`, an English text of 10 MB, takes 45 ms
against 60 and 73.
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night", row "LZMA decode", and the run's rows "LZMA decode -6 …" (ratios to Compression 0.756, 0.744, 0.760, 0.694, 0.736; dickens 45,122 / 59,703 / 72,614 µs) -->

**Two bits ahead.** The same trick works once more. In a byte that follows a match, each bit takes its probability from
an address that is itself computed from the bit before. So even the address has to wait. But the bit has two values, and
each leads to two candidates for the next. Compute all four addresses before the bit is known, and choose among them
when it is. The next loads then begin one step after the bit, and not several:

```swift
// LZMACore.swift matchedStep (shortened): candidates for the bit after the next, formed before this bit is decoded.
let index00 = matched0 & offsetAfter0 &+ node
let index01 = matched0 & offsetAfter1 &+ node &+ 1
let index10 = matched1 & offsetAfter0 &+ node &+ 2
let index11 = matched1 & offsetAfter1 &+ node &+ 3
let (one, difference) = step(p)             // decode this bit
p = one ? p1 : p0                           // p0, p1: loaded last step, both candidates
index0 = one ? index10 : index00            // the next step's two candidates, selected by the bit
index1 = one ? index11 : index01
```
<!-- src: Bytes/Sources/BytesCompression/LZMACore.swift `matchedStep` lines 279–309 and its doc comment ("The candidates for the bit after the next are formed for both outcomes of this bit, before it's decoded, and selected by it: their loads, in the next step, then start one select after this bit, off the chain from one bit to the next") -->

Together with a small change to how the other bits choose, this took 1.8–4.1% of the cycles off every file, and added
5.0–9.8% to the instructions. In the table, the two columns go in opposite directions. Each time was measured twice:

| File (M1 Max) | Instructions, before → after | Time, before → after |
|---|---|---|
| `x-ray`, an image (8.1 MB) | 1.46 → 1.61 G (+9.8%) | 150 → 144 ms (−4.0%), 148 → 144 ms (−2.7%) |
| `mozilla`, a program (48.8 MB) | 3.71 → 3.94 G (+6.5%) | 451 → 431 ms, 446 → 431 ms |
| `samba`, sources (20.6 MB) | 974 M → 1.03 G (+5.4%) | 118 → 111 ms, 116 → 113 ms |
| `dickens`, a text, 1 MiB at a time | 618 → 649 M (+5.0%) | −6.9% / −5.6% |
<!-- src: Bytes/Benchmarks/RESULTS.md "The second cleanup pass (2026-11-22, late, M1 Max; baselines lend-old → lend-new, pass2-old-{1,2} → pass2-new-{1,2})" bullet "LZMA's matched literal and tree steps" ("−1.8 to −4.1% on every file (x-ray 56.74 → 55.10, −2.9%)") and its `pass2` table (rows "LZMA decode -6 x-ray (8.1 MB)", "mozilla (48.8 MB)", "samba (20.6 MB)", "Decompressor xz -6 dickens: 1 MiB out"; times p50 round 1 / round 2); Bytes/Sources/BytesCompression/LZMACore.swift `treeStep` comment ("2–4% fewer cycles on Silesia's dickens, mozilla, samba, and xml, no change on x-ray, though more instructions (2026-11-22)") -->

**Begin before the end.** A last wait was between two bytes. Which probabilities a byte is decoded with depends on the
byte before it, but only on its three highest bits, and those are the first three of eight to be decoded. So there is no
need to wait for the whole byte. Choosing after the third bit lets the next byte begin five steps early. Text takes 14%
fewer cycles that way, and random bytes 12% fewer (M1 Max).<!-- src: BytesCompression/RESULTS.md "2026-12-25: LZMA's literals start before the byte before them ends", table and first bullet -->

All of this adds up to a decoder that looks worse by one measure and is better by the other. On `x-ray` it runs 1.26x as
many instructions as liblzma and takes 0.74x its time. When our ZIP extractor changed from Compression to this decoder,
a file of 32 MB took 7.6% more instructions and 29% less time (both M1 Max).
<!-- src: Bytes/Benchmarks/RESULTS.md same "second cleanup pass" section: bullet ("Branchless normalization was tried again and cost +4 to +12% on x-ray; not kept"), paragraphs "Against the references in the same run: x-ray now 1.26x liblzma's instructions at 0.74x its time (144 against 195 ms) …; mozilla 1.09x liblzma's instructions, 0.73x its time" and "The one row that got slower, x-ray streamed with 64 KiB of input per call" (table row +1.4 / +2.0%); NativeZipArchive/Benchmarks/RESULTS.md step17 table row "Inflate + CRC 32 MB text: xz" (instructions 1,257 M → 1,352 M, +7.6%; time 207 → 148 ms, −29%; old was Compression's `COMPRESSION_LZMA` stream, new is `XZDecoder`) and the sentence "xz runs more instructions than Compression's liblzma and is still 29% faster" -->

#### Find what the load is waiting on

When the counters say that a loop waits for results, the next question is for which. Instruments' Time Profiler can
tell: in the disassembly, its samples pile up just behind the instruction that waits.

LZRAVEN, a format of Apple's that isn't documented, gave us such a case. Our decoder ran fewer instructions than Apple's
and took twice as long, on data with few repetitions. The profile pointed at a load from a table. Which table depends on
the two highest bits of the byte before, and we took them from the finished byte. But a byte is decoded in two halves.
The high half comes first and already has those two bits. So the next byte could have begun while the low half of this
one was still being decoded, and it waited for both.

The change was one line, `previous = high >> 2`. On such data the decoder went from 31.6 to 17.6 cycles a byte. If a
later step needs only part of a value, compute it from the part that is ready first.<!-- src: Bytes/Benchmarks/RESULTS-lzraven.md "What changed between lzraven-v1 and lzraven-v2" and Lessons --><!-- src: Bytes/Benchmarks/RESULTS-lzraven.md Lessons "rANS refill branches stay branches" -->

#### Do not branch on what the data decides: more cases

The pattern behind LZMA's wrong guesses is everywhere: a choice in the code that the data decides at random. Here are
four forms of it, each easy to overlook.

**A `switch` over characters.** To decode Base64, each character becomes a number: `A` to `Z`, `a` to `z`, and the
digits are ranges, so a `switch` with a few cases looks natural and short. It compiles to branches, and in Base64 text
the next character's range is a surprise every time. Against a lookup table it ran 2.4 to 6.3x slower, with no more
instructions, and up to half of its cycles were thrown away. A table lookup has nothing to guess.<!-- src: LESSONS.md "Counting in vector lanes, and probing a core that prefetches pointers (2026-12-17)" bullet "A lookup written as control flow mispredicts on random data"; FastSwiftExamples/RESULTS.md "Side experiment" -->

**A shortcut that saves work sometimes.** A compressor compares two places to see how far they agree. Suppose three or
four bytes are already known to match. If it is four, the comparison can begin one byte later. Asking costs more than it
saves: beginning after the third byte in every case gives the same result, runs more instructions, and took 13% fewer
cycles.<!-- src: Bytes/Benchmarks/RESULTS-lz4-lzfse.md Lessons "Don't branch on how many bytes a hash candidate already matched" -->

**A ternary with a load in it.** `c ? p[0] : k` looks like a choice between two values. But the compiler mustn't load
`p[0]` when nobody asked for it, so it makes a branch. The same happens with `table[c ? i : j]`, where it may load in
both arms and branch between them. Load first, into a variable of its own, and choose between two values that are
there.<!-- src: Bytes/Benchmarks/RESULTS-lzbitmap.md Lessons; "Lessons for AGENTS.md" (encoder) -->

**A loop over a few elements.** bzip2's decoder writes many short runs of a byte, and a loop over 1 to 4 elements ends
at a different place each time. Writing 4 elements always, into room that is there for them, and then moving on by the
real count, has no end to guess. With this and similar changes, the share of discarded cycles on `dickens` fell from 40%
to 12%.<!-- src: Bytes/Benchmarks/RESULTS-bzip2.md "What worked" "Branch-free bookkeeping" -->

And sometimes the clever form loses. We tried twice to decode two of bzip2's symbols for each load of input. It took 20%
more instructions *and* cycles, because the loop ran out of registers. Measure each.<!-- src: Bytes/Benchmarks/RESULTS-bzip2.md "What didn't" -->

#### A fixed shape instead of a data-dependent loop

bzip2 has a step called **move to front**. The decoder keeps a list of all byte values. The input names a place in it,
say 37; the byte there is the output, and it moves to the front of the list, so the 37 before it each move back by one.

Moving 37 bytes takes three steps of 16, moving 90 takes six. So the obvious loop runs a number of rounds that the input
decides, and its end is a guess. On `x-ray`, an image, the indexes vary widely, and 34% of the work was thrown away.

The alternative does all the work every time. It walks the whole list in blocks of 16, moves each by one place, and
uses a mask to keep the moved bytes up to the index and the old ones behind it. That is about 90 instructions with no
branch on the index. The only choice is between a list of 128 bytes and one of 256, and it stays the same for a whole
block of input, so the guess is right:

| x-ray, per output byte | Loop down to the index | Every block, under a mask |
|---|---|---|
| Instructions | 75.1 | 94.8 (+26%) |
| Cycles | 24.0 | 18.6 (−23%) |
| Share of cycles discarded | 34.2% | 18.4% |

A quarter more instructions, and almost a quarter fewer cycles. On text, where the indexes are small, the two take the
same. Let the shape of a loop depend on something that is fixed for many items, and not on each of them.
<!-- src: BytesCompression/Benchmarks/RESULTS-bzip2.md "2026-12-20: move-to-front past the front in one fixed shape"; BytesCompression/Sources/BytesCompression/MoveToFront.swift `moveInFixedShape` -->

#### Overlap dependent loads: bzip2's inverse BWT

The last step of bzip2 is a walk through a table. Before bzip2 compresses a block it rearranges the bytes, so that equal
ones come together (the **Burrows-Wheeler transform**). The decoder finds the original order by following a list: an
entry might say "byte `e`, then go to entry 71,304", and so on. The table has up to 900,000 entries in 3.6 MB, which
doesn't fit into the fastest cache, and every step is a load at a random place. Nobody knows the next place before the
load is done. So each byte of output costs the time of one such load, about 30 cycles, and nearly all of it is waiting.

A processor can wait for many loads at once, if it knows their addresses. So walk from many places at once. With one
walk through such a table, a step takes 7.6 ns. With 24 it takes 0.8.

Any entry of the table can be a start: the walk from there is a piece of the output. We mark evenly spaced entries,
follow 24 walks at once, and when one arrives at a marked entry, its piece is complete and it takes the next start. At
the end the pieces are put in order. The bookkeeping costs instructions, and the cycles fell from 46 a byte with one
walk to 22 with 16. With the changes described below and a few more, the whole decoder takes 14 cycles a byte for
`dickens` today. It reaches 215–537 MB/s on the Silesia files, where libbz2, the library of the `bzip2` command,
reaches 50–94.
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night", the run's rows "BZip2 decode -9 …" (dickens 146.1 M cycles and 37.5 ms for 10,192,446 bytes, mozilla 202.8 ms, xml 9.95, x-ray 39.4, samba 60.7; libbz2 172.4, 814.2, 57.0, 168.4, 259.8) -->

<!-- viz: opt-tech-a-bwt-chains -->
Following a table is a chain of dependent loads (each address is the previous load's result), so one walk pays the
table's latency for every byte, about 30 cycles. Several independent walks overlap those waits. Random walks on a
900,000-entry table:

| Independent chains | ns per step |
|---|---|
| 1 | 7.6 |
| 8 | 2.0 |
| 16 | 1.1 |
| 24 | 0.8 |
| 32 | 0.8 |

On dickens, cycles per output byte: 46 with one walk, 37 with two, 22 with 16 segment lanes.
<!-- /viz -->

The step before that one, reading the symbols, had a chain as well. The length of each code decides where the next one
begins, and the decoder loaded 8 bytes from there for every symbol. Loading them one symbol ahead took the load out of
the chain, and 15% off the cycles. Counting the bytes in the same loop, and not in a pass of its own afterwards, took
off another 6%: the counting now runs while the loop waits.<!-- src: Bytes/Benchmarks/RESULTS-bzip2.md "What worked" -->

#### Independent chains: ChaCha20 and Poly1305

One way to encrypt a network connection is a pair of algorithms. ChaCha20 scrambles the data in blocks of 64 bytes.
Poly1305 computes a **tag** from the result, a checksum that only somebody with the key can make. Both are chains. In
ChaCha20, each step on a block needs the one before. In Poly1305, each 16 bytes are multiplied into the total so far.
The steps of a cipher are fixed, so its chain can't be made shorter. But a processor can work on several chains.

**More blocks at once.** ChaCha20's blocks don't depend on each other. Four of them fit into vector registers as
`SIMD4<UInt32>`, one block a lane. That gives four chains, and they kept the vector units half busy: while one step's
result was on its way, nothing else was ready to start. Eight blocks as `SIMD8<UInt32>`, which takes all 32 registers,
closed the gap. Encrypting 1 MB went from 1.00 to 1.34 GB/s.

**Fewer links.** Poly1305 has only one chain, so each link has to be cheap. With numbers in pieces of 44 bits it took
nine multiplications for 16 bytes. In pieces of 64 bits it takes six. Together with the above, 1.52
GB/s.<!-- src: OPTIMIZATION-old.md "ChaCha20-Poly1305: 1.0 → 2.50 GB/s" items 1 and 2; Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305 against CryptoKit" (eight blocks 1.00 → 1.34); AGENTS.md "Vector code needs independent chains, not just lanes" -->

**Stitching: use the units that are idle.** ChaCha20 runs in the vector units. Poly1305 runs in the integer multiplier.
One after the other, each half of the core waits for the other to finish. They could run at the same time, since
encrypting doesn't need the tag. The processor looks a few hundred instructions ahead for work that is ready, so the two
have to be mixed that finely: after each tenth of a ChaCha20 batch comes the Poly1305 work for 48 bytes of the batch
before it, and at the end the rest.<!-- src: OPTIMIZATION-old.md "ChaCha20-Poly1305" item 3; Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305, stitched" -->

```swift
// Before: two passes. ChaCha20 over the whole message, then Poly1305 over the ciphertext.
ChaCha20.xor(&message, key: key, counter: 1, nonce: nonce)
mac.blocks(message.bytes)

// After, from one batch (512 bytes) up: one pass. Sealing authenticates the batch before the one
// being encrypted, since a batch's ciphertext exists only when its rounds are done.
ChaCha20.seal(&message, key: key, counter: 1, nonce: nonce, mac: &mac)
```
<!-- src: OPTIMIZATION-old.md "ChaCha20-Poly1305" -->

<!-- viz: opt-tech-a-chacha-stitch -->
Two passes against one, for the execution units. In two passes the vector pipes are busy during ChaCha20 and the
integer multiplier is idle; then the multiplier runs Poly1305's chain alone while the vector pipes are idle. Stitched,
each batch's Poly1305 blocks run on the multiplier while the next batch's ChaCha20 rounds run on the vector pipes. The
picture is schematic (not to scale); the measured totals are 691–764 µs for two passes and 419–421 µs stitched, on 1 MB,
with 8.77 M and 8.64 M instructions.

| | Vector pipes | Integer multiplier |
|---|---|---|
| ChaCha20 pass, then Poly1305 pass | busy, then idle | idle, then busy |
| Stitched | busy until the last batch | works on each batch's ciphertext while the next batch is encrypted |
<!-- /viz -->

The number of instructions hardly changed, 8.77 M before and 8.64 M after, and the time fell by 40%, from 1.52 to 2.50
GB/s. Somebody who counts only instructions would have thrown this away.<!-- src: Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305, stitched" and "Results, t0 → final" -->

It also answers why our Poly1305 isn't vector code: it would compete with ChaCha20 for the same units. In the multiplier
it runs next to it for free.<!-- src: OPTIMIZATION-old.md "Why Poly1305 isn't in NEON" -->

Today 1 MB takes 356 µs. AWS-LC, Amazon's C library, whose loop is assembly, takes 500, and CryptoKit 1,272.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening", the run's row "ChaCha20-Poly1305 seal 1 MB" (356.1, 499.71, 1,271.8 µs) -->

**How many chains are enough?** Multiply how long an instruction takes by how many of them can start in a cycle. A round
of AES takes 3 cycles and 4 can start in each, so it takes 12 blocks at once to keep the units busy. Our AES loop had
eight. With twelve, encrypting 1 MB went from 85 to 70 µs with the small key size and from 120 to 90 with the large one
(M1 Max).

That is good, and less than the 1.5x that twelve instead of eight promises. Once the chains no longer hold the loop up,
something else does: here everything besides the rounds, such as counting and combining the result with the data. An
estimate tells you when to stop waiting for one thing. It doesn't say what comes next.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27: AES-CTR with 12 blocks in flight; …" table and paragraph ("The gain is the review's estimate, not the notes' 1.5x: about 12.5 vector µops a block besides the AES rounds bind once the chains don't"); Bytes/Sources/BytesCrypto/AES.swift `counterModeBatches12` comment; LESSONS.md "Twelve AES chains, …" bullet 1 -->

**When the units are full, chains don't matter.** AES-GCM adds a checksum to this loop, and its multiplications need the
same vector units. They are busy in every cycle. We made one of its chains shorter all the same, and saved 6 to 8% of
the instructions and no time at all. What did help was less work for the units ([section 9](#aes-gcm)). So ask the
counters first whether a loop waits or is busy. The two need opposite cures.<!-- src: LESSONS.md "Patterns from registers, complemented tables, and one more fold lane (2026-11-27, later)" bullet 5; Bytes/Benchmarks/RESULTS.md "2026-11-27, later: …" "CRC-32's fold" paragraph -->

#### And the opposite: a chain that should not be vectorized

`scrypt` turns a password into a key, and is meant to be slow for anybody who tries many passwords. By design, each of
its blocks begins with the result of the one before, so in its usual setting there is never a second block to work on.

Within a block there are four columns that could be computed side by side, and `SIMD4<UInt32>` is made for that. We
wrote it, and it compiled to perfect vector code: no calls, no moves between registers. It was 3x *slower* than plain
integers, 49.2 ms against 16.5 for a typical setting. In a chain, only the time for one step counts. The vector version
of a step is four instructions of 2 to 3 cycles, one after another. The scalar version is two short ones, and the
processor runs the four columns side by side on its own, because it can start many integer instructions at
once.<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Salsa20/8: scalar beats vector here" and "Against OpenSSL" -->

The checksum XXH32 is the same case, with four running totals. As the lanes of one `SIMD4` they took 2.34 ms for 10 MB.
As four integer variables they took 1.48.<!-- src: LESSONS.md "Streaming block formats, `.Z`, and XXH32 (2026-11-27)" bullet 5 -->

#### Short scans mispredict: fewer instructions, more cycles

A vector search for the next delimiter is a fine tool for a long text. For many short pieces it has a weakness. The head
of an HTTP request is lines of 15 to 40 bytes, and a search for each line's end is a loop of one, two, or three rounds.
How many is a guess, and every line is different.

The alternative looks at all of the text once, 64 bytes at a time. For each block it makes an integer with one bit for
each byte, set where the byte ends a line (Part I, ["`ByteBlock`: 64 bytes tested into one
mask"](#byteblock-64-bytes-tested-into-one-mask)). The position of the next end is then the number of zeros before the
next 1, which takes an instruction or two (`trailingZeroBitCount` in Swift) and not a loop.

On 401 real request heads, the searches ran 2.62 instructions for each byte and took 0.93 cycles. The masks ran 3.18
instructions and took 0.62 (M1 Max). The work is more, and there is nothing to
guess.<!-- src: HTTPBytes/RESULTS.md "The design, from three prototypes" table (A 2.62 instr/B, 0.93 cycles/B; B 3.18, 0.62) and "A runs fewer instructions and more cycles: its many short scans (header lines are 15–40 bytes) mispredict" -->

A detail of the same parser shows the other half of the rule. There are two ways to pack 64 comparisons into 64 bits.
One takes 5% fewer instructions, and made the parser 5 to 16% slower, because its first instruction (`ld4`, a load that
sorts) takes longer than plain loads, and everything after it waits for the mask. [Section 12](#12-case-study-httpbytes)
has the full account.<!-- src: HTTPBytes/RESULTS.md "ByteBlock stays in byte order (Bytes)" bullet ("5% fewer instructions and 5–16% more cycles"; "ld4 loads 64 bytes in 2 cycles against 1.33 for four plain loads"), and "Tried and not kept" row 1 (tiny 55 → 86) -->

#### A validity test LLVM turns into a branch

Compressors look for repetitions with a hash table: for the next four bytes, it says where they may have occurred
before. Two things have to be true of a candidate. The four bytes there are the same, which is rare. And the place isn't
further back than a match may reach (it is **valid**), which for large inputs is sometimes true and sometimes not.

In which order should the program ask? The first question has a predictable answer, almost always no, so it should come
first and decide alone in most cases. That is how the C library libzstd does it. We wrote the same in Swift, `a == b &&
valid`. But `a == b` needs two loads, and `valid` needs none. LLVM saw that it could save the loads, and asked for
`valid` first, with a branch. It had put the one unpredictable question in front.

Combining both into one expression didn't help: LLVM took it apart again. What did help was to tell it what we know,
`unlikely(a == b) && valid`. With that hint it computes `valid` without a branch, and branches once, on both together.
Here are our cycles compared with libzstd's, before and after, for the same output:<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "How it got there" step 5 and "Tried and not kept" first bullet; AGENTS.md "LLVM turns `a == b && valid` into a branch on `valid` ahead of the loads (also from `(a ^ b) | invalid == 0`)"; Bytes/Sources/BytesCompression/ZstdMatchFinder.swift `found` (the comment on `unlikely` and "libzstd keeps them apart with an empty asm") -->

| Input, level | before | after |
|---|---|---|
| dickens 64 KB, level 1 | +30.8% | −0.9% |
| Main.js 64 KB, level 1 | +24.0% | −1.5% |
| dickens 64 KB, level 2 | +18.6% | +1.2% |
| mozilla, level 3, HTTP window | +17.8% | +1.6% |
<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "How it got there" step 5 effect column (dickens 64 KB L1 +30.8% → −0.9%, Main.js 64 KB L1 +24.0% → −1.5%, dickens 64 KB L2 +18.6% → +1.2%, mozilla L3 w19 +17.8% → +1.6%) -->

The compiler can't know which of your conditions is the unpredictable one. It assumes that a skipped load is a gain, and
here the load was the cheap part. Say what you know, then read the assembly to see whether it was heard.

In code that handles secrets, the same rewriting isn't slow but dangerous. There, a branch that depends on a key can be
seen from outside by its timing, and LLVM may put one where the source has none. [The section on elliptic
curves](#elliptic-curves-p-256-and-p-384) has such a case.

#### Measure branchy code on varied input

Processors remember. If a benchmark compresses the same 16 KB again and again, the branch predictor learns this
particular text, and guesses right where it couldn't for new data. How well it learns depends on details of the loop
that have nothing to do with its work.

With one input repeated, our Zstandard encoder looked 7–16% slower than libzstd at the same number of instructions. With
a different piece of the same file each time, both took about 30% more cycles, and the difference was between −2.3% and
+0.7% (M1 Max). The first benchmark had measured how well the processor remembers. Give code with many branches new
input in every round, the same sequence for everybody you compare.<!-- src: BytesCompression/Benchmarks/RESULTS-zstd-encoder.md "Repeated bodies mislead" paragraph (dickens 16 KB level 3 +10% repeated, +0.1% varied; "about 30% more cycles"); LESSONS.md "Matching libzstd 1.6.0's encoder cycle for cycle (2026-11-25)" bullet "Compressing one input over and over lets the branch predictor learn it" -->

#### CRC braids and folds

A **CRC** is a checksum whose definition is a chain: take the sum so far, mix in the next byte, and go on. The usual
fast method, with tables, takes 8 bytes a step, and each step still waits for the lookups of the one before. Saving
instructions doesn't help. But CRCs have a useful property: two sums over different parts of the data can be combined
into the sum of the whole.

zlib uses this to run five chains over every fifth word each (a **braid**) and combines them at the end. In Swift this
made the table version 3.6x faster for 256 KB. Processors with a carry-less multiplication (`pmull`) have something
better still, and there the same thought applies: that instruction takes 3 cycles, so our loop keeps twelve sums going
for long inputs, and four for those of 64 to 255 bytes. The four made checksums of 200 bytes more than twice as fast,
2,357 µs instead of 5,370 for half a million of them. Part I (["CRC-32: three
implementations"](#crc-32-three-implementations)) describes how they work.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-20: small CRC-32, …" #3 table (200 B: 75.0 → 62.0 M, 5,370 → 2,357 µs); Bytes/Sources/Bytes/CRC32.swift foldThreshold 256, shortFoldThreshold 64 --><!-- src: OPTIMIZATION-old.md "CRC-32: 1.7–2.3x zlib" second and third bullets; Bytes/Benchmarks/RESULTS.md "2026-11-27, later: …" "CRC-32's fold" paragraph -->

#### When not to

Leave a branch alone when the processor guesses it right. Most branches in most programs are of that kind, and the code
without them is longer, harder to read, and slower. Don't make vector code of a single chain. And don't shorten a chain
before you know that it is the one the loop waits for: CPU Counters say whether the loop waits at all, and Time
Profiler, in its view of the disassembly, says where.<!-- src: Bytes/Benchmarks/RESULTS-lzraven.md Lessons "Finding the stalled instruction" -->

### 8. Algorithms and data structures, codec by codec

Nearly every compressed format is built from the same two ideas. **LZ77** replaces text that occurred before with a
**back-reference**, a pair of numbers that says how far back it is and how long ("go back 120 bytes, copy 14").
**Entropy coding** then gives frequent symbols few bits and rare ones many: a **Huffman code** gives each symbol a whole
number of bits, and **FSE** (finite state entropy) gets closer to the ideal with fractions of a bit. A decoder therefore
does two things over and over, looking up a code and copying bytes, and the formats differ in what sits between them.
Two figures apply to several codecs: how a back-reference is copied (under DEFLATE), and how one Huffman or FSE step
works (under Zstandard).

The earlier sections are general; this one covers what each codec needs that is specific to its format. Most parts start
with the decode pipeline as a diagram, the stages that the bytes pass through. Unless a paragraph names another machine,
times are medians on one core of an M3 Ultra, and "libdeflate" (1.27), "zlib", "libzstd" (1.6.0), "Google" (brotli
1.2.1), and so on are the reference libraries, measured in turn with ours. The files are from the Silesia corpus, which
compression is usually tested on (`dickens` is English text, `mozilla` and `samba` tar files of programs, `xml` markup,
`x-ray` a 12-bit image), and a web application's `Main.js`.
<!-- src: brew list --versions (libdeflate 1.27, zstd 1.6.0, brotli 1.2.1), the versions of the 2026-12-31 run; BytesCompression/RESULTS.md "2026-12-31, night" -->

#### DEFLATE (RFC 1951) and gzip/zlib

**DEFLATE** is the format of ZIP, gzip, PNG, and most compressed web pages. A stream is a series of blocks. Each has its
own Huffman codes, one for literals and lengths together and one for distances, and back-references reach at most 32 KB
back. gzip and zlib put a header and a checksum around it. This is the way of a byte through the decoder:

```mermaid
flowchart LR
    A["input bytes"] --> B["BitBuffer refill: one 8-byte load"]
    B --> C{"block type"}
    C -->|stored| D["copy bytes"]
    C -->|"fixed or dynamic"| E["build HuffmanTable"]
    E --> F["decode symbol"]
    F -->|literal| G["write byte"]
    F -->|"length and distance"| H["decode distance"]
    H --> I["copy match from the output"]
    G --> B
    I --> B
    D --> B
    G --> J["AlignedBytesWriter"]
    I --> J
```

**Decoder.** The obvious decoder reads a code bit by bit, writes a literal or copies a match one byte at a time, and
checks at every step that neither buffer has ended. Ours looks up a whole code at once, copies 16 bytes at a time, and
checks once for many steps. It is built on three types from [Part
I](#6-entropy-coding-building-blocks-bitbuffer-bitwriter-huffmantable), `BitBuffer`, `HuffmanTable`, and
`AlignedBytesWriter`, and allocates nothing. Inflating Main.js (3.8 MB of JavaScript) takes 1,532 µs against
libdeflate's 1,422, zlib's 2,093, and Apple's Compression's 3,561. On large files it needs 1.01 to 1.09 times
libdeflate's cycles, the smallest gap on English text and the largest on `xml`; on streams that are flushed every
kilobyte and on tiny blocks it is ahead, in 0.5 to 0.7 of them.
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night", the run's rows "Inflate Main.js (3.8 MB)" 1,531.9 / 1,422.3 / 2,093.1 / 3,561.5 µs, "Inflate dickens" 1.013, "Inflate xml" 1.089, "Inflate flushed every 1 KB" 0.676, "Inflate minimal dynamic blocks x1000" 0.510 -->

What makes the difference, roughly in the order of how much it gives:

**State in registers.** The position in the input, the position in the output, and the bits that are loaded but not used
yet are local variables of one loop, and every small function it needs is compiled into it. Sections
[1](#1-keep-hot-state-in-registers) and [5](#5-inlining-and-specialization) are about this, and nothing below works
without it.

**A refill without a branch.** Codes are 1 to 15 bits long, so the decoder holds the next bits of the input in a 64-bit
register and tops it up as they are used (a **refill**). The obvious refill is a loop that adds a byte as long as one
fits, with a branch for each. But nothing forbids loading more than fits. While 8 bytes remain, the fast path loads all
8, shifts them into place behind the bits already held, and then moves its position only past the whole bytes that had
room:<!-- src: OPTIMIZATION-old.md DEFLATE item 2 -->

```swift
_bits |= UInt64(littleEndian: raw) &<< shift      // raw: the next 8 bytes; shift: bits already held
_nextByte &+= (63 &- _count) &>> 3                // advance by the whole bytes that fit
_count |= 56                                      // now 56–63 valid bits
```
<!-- src: OPTIMIZATION-old.md DEFLATE item 2 -->

Near the end of the input a slower function takes over. Past the end it delivers zeros, and the decoder asks once a
block whether it has read any of those, not at every read.<!-- src: OPTIMIZATION-old.md same -->

**A table that is built by doubling.** A decoder looks up the next bits in a table, and a short code must be found
whatever bits follow it, so its entry fills many slots. Each block brings new codes and needs a new table. Filling it
slot by slot takes 11% of the time on small files. Writing each entry once, and then copying the finished part of the
table behind itself with `memcpy`, doubling it each time, costs little (the idea is libdeflate's).<!-- src: OPTIMIZATION-old.md DEFLATE item 3 -->

**The next lookup before the current symbol's work.** A lookup is a load, which takes a few cycles to answer. If the
loop starts it before it writes the current literal, the two overlap.<!-- src: OPTIMIZATION-old.md DEFLATE item 4 -->

**Copies that may run over.** A match of 14 bytes is copied as 16, and a longer one in steps of 16, without asking where
exactly it ends: what is written past the end is overwritten by the next symbol. This needs room, so the fast loop runs
only while 32 spare bytes remain in the output. Matches that go back less than 16 bytes overlap their own output, and
have a method of their own, which the figure below shows.<!-- src: OPTIMIZATION-old.md DEFLATE item 5; Bytes/Benchmarks/RESULTS.md "Follow-ups: short-distance back-references"; AGENTS.md "Rare paths stay out of line"; Bytes/Benchmarks/RESULTS.md "2026-11-27, later: short back-references from registers" -->

**One check for many symbols.** Every load and store could run past a buffer, and checking each costs more instructions
than the work. The fast loop proves once a round that enough input and room remain for the longest thing a round can do,
and then checks nothing ([section 2](#a-limit-per-round-instead-of-a-check-per-symbol) has the technique). It runs
36–40% fewer instructions than a checked loop on the Silesia files (dickens 78 M against 129 M on an M1 Max), which is
fewer than libdeflate's, and takes only 5–9% less time. The checks were predictable, so they had cost little.<!-- src: Bytes/Benchmarks/RESULTS.md "Cleanups after the unification (2026-11-22, M1 Max; …)" table row "Inflate dickens / samba / x-ray / xml" (−35.8 to −39.5%; time "dickens 11.0 → 11.0 ms; others −5 to −9%") -->

**Table entries that stand for two symbols** (libdeflate 1.27's design). With all of this in place, most of the branches
that the processor still guessed wrong were on one question: is the next symbol a literal or a match? A lookup of 12
bits often covers two short codes. So an entry can be two literals, or a literal and the length of the match that
follows it, and the loop asks half as often. Text decodes in 23% fewer cycles with 5% *more* instructions (dickens, M1
Max: 3.29 to 2.54 cycles a byte). Such a table takes about a microsecond longer to build, so a block gets one only if it
is likely to be large: when there is room for 8 KB of output and the block before it had as much.
<!-- src: BytesCompression/RESULTS.md "2026-12-28: DEFLATE tables whose entries stand for two symbols, for both decoders" (M1 Max), table row "dickens (37%)", "When a block gets such a table", and the last paragraph (layout) -->

**A short back-reference is a pattern, not a copy.** "Go back 3, copy 12" is how LZ77 writes a repetition: the last
three bytes, four times over. The source and the destination overlap, so a copy of 16 bytes at a time would read bytes
that aren't written yet. The obvious copy goes byte by byte, and each byte waits for the store three steps before it.

But the result is known in advance: it is the last *d* bytes, repeated. So make the pattern in a register and store it.
`tbl` is an instruction that picks 16 bytes out of a register by a list of 16 positions. One load fetches the 16 bytes
before the destination, two `tbl` with lists from a small table repeat the last *d* of them over 32 bytes, and two
stores write these. Most matches end there, without a branch on their length. A longer one stores the first register
again and again, each time a multiple of *d* further on, so nothing more is loaded, and no store waits for another.

<!-- viz: opt-tech-b-lz77-copy -->
The output so far ends in `a` to `p`, and a match says: go back 3, copy 12. The byte loop writes `n o p n o p …` one
byte at a time. Its first three bytes come from the history; from the fourth on, each comes from a byte written three
steps earlier, and its load has to wait for that store. The register form loads `a` to `p` once, lists the byte that
each lane wants (13, 14, 15, 13, 14, 15, …), fetches all of them with one `tbl`, and writes them with one store: nothing
is read back. At distance 1 the byte loop waits at every step but the first, and at distance 8 at the last four.
<!-- /viz -->

Compare the first rows, which are streams of nothing but matches, with the last ones, which are real files:

| Row (M1 Max) | Copy from the output | Pattern in registers |
|---|---|---|
| Back-references, distance 1, 3–32 B / 3–258 B | 42.2 / 2.92 µs | 12.5 / 3.00 µs |
| Back-references, distances 2–7, 3–32 B / 3–258 B | 27.4–34.0 / 4.6–5.5 µs | 12.5–12.8 / 2.9–3.1 µs |
| Back-references, distance 8, 3–32 B / 3–258 B | 15.9 / 12.25 µs | 12.5 / 2.92 µs |
| Inflate x-ray / samba (8.1 / 20.6 MB) | 18.19 / 15.22 ms | 17.73 / 15.08 ms (−2.6% / −1.0%; instructions −3.3% / −1.0%) |
| Inflate dickens, Main.js | | flat |
| Brotli decode quality 5, four corpora | | −0.9 to +0.6% (instructions +0.3 to +1.0%) |
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27, later: short back-references from registers, Base64's complemented window, CRC-32 with 12 lanes (M1 Max)" "Short back-references" table (minimums from each baseline's histogram, old and new run alternately on an idle machine); LESSONS.md "Patterns from registers, complemented tables, and one more fold lane (2026-11-27, later)" first bullet; Bytes/Sources/Bytes/BytesWriter.swift `copyShortMatch(distance:count:in:at:)` and `_shortMatchIndices` doc comments -->

Matches by themselves are 1.3 to 4 times as fast, except for long runs of one byte, which were fast before. Whole files
gain only where short distances are common, which is in binary data; text barely uses them. In Bytes this is
`copyShortMatch(distance:count:in:at:)`, and the decoders
for DEFLATE, Brotli, and LZ4 use it.<!-- src: Bytes/Benchmarks/RESULTS.md same section ("libdeflate's rows, the control, moved ±0.7%"; "The decoders gain only where short distances are common"; "the overrunning copy's exact fallback moved out of line (inlined, it grew Brotli's loop)"); LESSONS.md same section bullets 1 and 2 ("The note blamed store forwarding; the instruction counts (3x a distance-8 copy) said the path"; "Brotli +1.4% instructions → +1.0%"; "DEFLATE's fast loop had its own copy and never reached the overrunning API the plan targeted") -->

**Two formats, one source, two loops.** ZIP files may also use **Deflate64**, a variant with a window of 64 KB and
matches of up to 65,538 bytes instead of 258. It needs one more refill and one more check for room in the loop. A flag
tested at run time would make DEFLATE pay for both. So the loop is written once, as a function that is always inlined
and takes the variant as an argument, and called from two functions that are never inlined, each with a constant. The
compiler makes two loops and removes from each what it doesn't need ([section 5](#5-inlining-and-specialization)).
Deflate64 then runs within 0.2% of DEFLATE's instructions on the same inputs (120 M on x-ray).
<!-- src: Bytes/Benchmarks/RESULTS.md "Streaming decoders for NativeZip (2026-11-22, M1 Max; …)" first bullet (DeflateVariant, "its own `@inline(never)` copy of the symbol loop over one `@inline(__always)` body (no `merged` function)") and table row "Inflate64 x-ray, Main.css (new)" ("188 M, 1,971 K … within 0.2% of Inflate"; Inflate x-ray 187 M, Main.css 1,970 K); "Cleanups after the unification" table row "Inflate64 Main.css, x-ray" (1,970 K, 188 M → 1,230 K, 120 M); Bytes/Sources/BytesCompression/Deflate.swift `DeflateVariant` doc comment -->

**Decoding in pieces without a window.** A decoder that gives out its output in pieces usually keeps the last 32 KB in a
window of its own, since later matches may copy from it, and copies everything from there to the caller.
`decompress(_:into:historyCount:)` needs no window. The caller leaves the last 32 KB at the front of its next buffer and
says how many bytes of history are there (Part I, ["One shot, streaming, and
parallel"](#one-shot-streaming-and-parallel)). Our ZIP reader alternates between two buffers of 1 MB this way: one is
written to disk while the other is decoded into.
<!-- src: NativeZipArchive/Benchmarks/RESULTS.md step17 first bullet ("`DeflateDecoder(variant:)` and its new `decompress(_:into:historyCount:)`, which decodes straight into ZipDecoder's two buffers after the history copied to their front") -->

**Input that ends early looks like bad input.** A reader that delivers zeros past the end has a trap: the zeros decode
as something, and that may be a symbol that isn't allowed in this place. The decoder would report a damaged file, though
it only has to wait for the rest. So before it rejects a value it asks whether it has read past the end (`isOverrun`),
and if so, asks for more input. Such bugs show up when a test cuts a stream at every byte.<!-- src: AGENTS.md "Truncated input looks like data" -->

**Encoder.** An encoder's work is the search for back-references. It keeps a table from the hash of the next few bytes
to the places where they occurred; a **level** says how many of those places it tries. Ours follows libdeflate's levels:
a table with two places a hash at level 1, hash chains above (each place links to the one before it with the same hash),
**lazy parsing** from level 5 (before it takes a match, it looks whether the next position has a longer one), and blocks
split by their statistics. At each level the output is libdeflate's size within 0.3%, so the times compare the same
work. On Main.js level 1 takes 8.7 ms against libdeflate's 8.1 and zlib's 16.8, level 6 takes 21.8 against 20.1 and
55.3, and level 9 takes 44.2 against 44.0 and 81.2. Over all files it needs 1.04 to 1.17 times libdeflate's cycles at
level 1, up to 1.24 at level 6, and 1.06 at most at level 9.
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night" (rows Deflate 1, 6, 9 of the first table; "DEFLATE against libdeflate is what's left") and the run's rows "Deflate 1 / 6 / 9 Main.js" (8,675 / 8,069 / 16,826; 21,774 / 20,136 / 55,280; 44,204 / 44,040 / 81,199 µs); sizes: "2026-12-31: the DEFLATE encoder against libdeflate 1.27", "Encoders by size, not by level number" -->

**A chain of loads, broken by carrying the next steps along.** Following a hash chain is one load after another, each
waiting for the address that the last one returns, from tables larger than the first cache. At level 9 a quarter of our
cycles were spent waiting for it. Now each link holds the next *four* places of its chain, copied from the next link
when it is made, so three steps out of four are already in a register and only every fourth waits, for a load that began
four steps earlier. That took level 9 from 94 to 77 cycles a byte on dickens and from 66 to 51 on samba (libdeflate: 73
and 51).

It has a price: putting a place in front of the others takes one more load, of what the position before it has just
stored. On data with long searches that is nothing, and on flat images it made level 6 up to 53% slower. So every stream
starts with single links and counts how many places its searches go on to. From 1.5 a byte on, it switches to four, and
below 1 back again. The output is the same either way, which is what makes such a choice safe: it can be slow, but not
wrong. **An optimization measured on text is an optimization of text**: try records, photos, screenshots, and noise too.
<!-- src: BytesCompression/RESULTS.md "2026-12-31: the DEFLATE encoder against libdeflate 1.27" (table: dickens 9 94.0 → 76.8, 72.7; samba 9 66.3 → 50.7, 51.2; "26% of the cycles waited") and "2026-12-31, later: the DEFLATE encoder chooses its chains by the data"; LESSONS.md "Where ours lost on the M3 Ultra, and why" -->

**The same steps with fewer checks.** At level 1 the encoder asks at each position whether a match of full length would
still fit before the data's end. Except near the end it always does. An inner loop that runs only where the answer is
known takes the same steps and writes the same output with 17.8% fewer instructions (135 to 111 M on Main.js).<!-- src: Bytes/Benchmarks/RESULTS.md "Cleanup and improvements" table; Bytes/Sources/BytesCompression/DeflateCompressor.swift parseFastest -->

**Bugs that show only as size.** An encoder checks every match before it uses it, so a broken search doesn't make wrong
output. It makes larger output, and no test that decompresses the result will notice. Our tables hold positions in 16
bits, relative to a base that has to move on when a position is 32 KB past it. The code asked whether a position was
*equal* to that limit. After a flush, positions can step over it, and from then on none was equal: the table was stale,
no match was found, and a stream over a socket went from 14% to 62% of its size after 26 MB. Such a check must be `>=`,
and a test has to compare sizes: a long stream with flushes against the same data compressed in one call.<!-- src: OPTIMIZATION-old.md "Compression" final paragraphs; AGENTS.md "Compression bugs often show only as size" -->

**A cheap reset, and what it leaves.** Clearing a large hash table for each new stream costs more than compressing a
small one. So the table stays, and the base of its positions moves on, which puts all old entries out of range. They are
still looked at, though. In the Brotli encoder it is enough to test the newest entry of a list first, since all others
are older, and that takes a stream of 1.6 KB from 24 to 18 µs.<!-- src: OPTIMIZATION-old.md "Compression" item 6; AGENTS.md "Reused state carries stale entries"; Bytes/Benchmarks/RESULTS.md "The Brotli encoder's adaptive tag filter" "Stale buckets" -->

#### Brotli (RFC 7932)

**Brotli** is the web's second format: smaller than DEFLATE for text, and with more to look up for every symbol. The
decoder's loop goes from command to command:

```mermaid
flowchart LR
    A["meta-block header"] --> B["Huffman codes and context map"]
    B --> C["insert-and-copy command"]
    C --> D["literals, context-selected code"]
    C --> E["distance: last distances, ring, or new"]
    E --> F{"inside the window?"}
    F -->|yes| G["copy match from the output"]
    F -->|no| H["static dictionary word"]
    D --> I["output"]
    G --> I
    H --> I
    I --> C
```

Brotli adds three things to LZ77 and Huffman codes: a built-in dictionary of common words, **context modeling** (which
code a literal is read with depends on the two bytes before it), and **commands** that state a run of literals and the
copy after it in one symbol. The chart below shows our decoder and encoder beside the references, with DEFLATE's rows
first. Look at which format and level each lead belongs to: no library is first in all of them.

<!-- viz: opt-tech-b-deflate-bars -->
| Row (one core of an M3 Ultra, medians, ms) | Bytes | Reference | Others |
|---|---|---|---|
| Inflate Main.js | 1.53 | libdeflate 1.42 | zlib 2.09, Apple 3.56 |
| Deflate level 1, Main.js | 8.68 | libdeflate 8.07 | zlib 16.8 |
| Deflate level 6, Main.js | 21.8 | libdeflate 20.1 | zlib 55.3 |
| Deflate level 9, Main.js | 44.2 | libdeflate 44.0 | zlib 81.2 |
| Brotli decode quality 5, dickens | 11.4 | Google 16.9 | Apple 13.9 |
| Brotli decode quality 5, x-ray | 22.7 | Google 26.3 | Apple 22.3 |
| Brotli decode quality 11, Main.js | 2.51 | Google 3.82 | Apple 3.76 |
| Brotli encode quality 1, x-ray | 16.4 | Google 26.7 | |
| Brotli encode quality 5, Main.js | 32.5 | Google 31.7 | |
| Brotli encode quality 5, x-ray | 148 | Google 122 | |
| Brotli encode quality 9, dickens | 344 | Google 525 | |
<!-- /viz -->
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night", the run's rows of these names (~/Scratch/comparisons-1231.noindex/first/codecs.out, column "time, ns") -->

Brotli decoding is ahead of both libraries on everything but small responses (1.6 KB: 1.17 times Apple's cycles) and
`x-ray` at quality 5. Encoding is ahead at qualities 1 and 9. At quality 5 it is behind in most rows, and its output is
2 to 6% larger than Google's too: Google's encoder models literals by context and splits blocks by their statistics, and
ours does neither.
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night" (rows "Brotli …" and "Behind by more than 5%"); "Encoders by size, not by level number" in "2026-12-31: the DEFLATE encoder against libdeflate 1.27" -->

**State in locals, as in DEFLATE.** If the bits that are loaded but not used yet are handed to a function with `inout`,
and that function isn't compiled into the loop, they live in memory for the whole loop, and each step waits for the last
one's store. Copied into local variables, passed by value, and stored back once at the end, they make decoding 20–42%
faster, small streams the most.<!-- src: AGENTS.md "Hot decode loops keep their state in locals" -->

**A fast loop that can't read past the end.** Here too one loop for the middle of the stream checks nothing, and a
careful one takes over near the end. Such a loop is right only if somebody has worked out how far it can read. A Brotli
command has a worst case: every code of full length, with all its extra bits. So the fast loop starts a command only if
the input has room for that, and it stops reading literals 128 bytes before the end. It has 741 instructions, against
1,118 with a check at each refill, and decoding takes 9–14% fewer instructions from 100 KB on, and 0–3% fewer cycles.
The tests put the input's last byte directly before a page of memory that can't be read, so that a load past it
crashes.<!-- src: BytesCompression/RESULTS.md 2026-12-22 (later) "Brotli's fast loop on BitRegister"; BrotliStream.swift literalMargin proof (128 bytes of margin, 117 bits of lengths) -->

**Table entries that say how far to go.** The processor's counters showed what was left: on JSON, 2% of the cycles were
lost to wrong guesses, and 51% went into waiting. A command waited for its symbol's entry in the first table, then for
an entry of the second, to learn how many extra bits follow, and then for the copy's length, to learn which code the
distance is read with. Three loads, each needing the one before, and only then could the next symbol begin. Now the
first entry holds the length of the code *and* of the extra bits together, and which code comes next, so the next symbol
waits for one load. That is most of a gain of 17–35% on files of 100 KB and more at quality 5 (dickens 62.9 to 46.5
million cycles, a 119 KB JSON file 284 to 193 thousand). **Put into a table entry what the next step is waiting for.**
<!-- src: BytesCompression/RESULTS.md "2026-12-31: linked `.lz4` files on three tasks, raw LZ4 and Brotli decoding past their rivals", "Brotli decoding" table and bullets; BytesCompression/Sources/BytesCompression/BrotliStream.swift `Followers` -->

**A window that slides seldom enough.** A streaming decoder keeps the part of its output that matches may still copy
from (the **window**, 4 MiB by default), and when its buffer is full, it moves that part to the front. If each move
makes room for only 256 KiB, then 4 MiB are copied for every 256 KiB of output: 17% more instructions than decoding in
one call. So the buffer has as much free room as it has history, within limits, and a move never copies more than the
output it makes room for. Streaming a file of 20.6 MB then takes 11.8% fewer instructions and 14% less time. The price
is memory, up to twice the window, and only as much of it as the stream really fills.<!-- src: BytesCompression/Sources/BytesCompression/BrotliDecoder.swift (the slide's `room`, its doc comment: 17%, up to twice the window, 16 MiB; `area` read as 256 KiB from the same comment's "fixed 256 KiB"); BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" rows "Brotli decode q5 samba / q5 dickens / q11 xml, dickens, streaming 64 KB" -->

**An optimization that is right for half of the files.** The encoder looks for matches in a hash table with 16 places
for each hash, and every place it tries is a load that may miss the cache. Google's newer encoders keep 8 more bits of
each entry's hash beside the table (a **tag**), compare the 16 tags at once with one vector instruction, and load only
the entries whose tag fits. On `x-ray` that is 35% faster. On text it is 17–30% slower: most entries fit there, so the
tags are extra work in front of the same loads.

Which one should the encoder use? Neither the share of bytes in matches nor the average length of a match predicts it.
What does is what the tags *save*, the places they rule out: 3 to 6 of 16 for text, 10 to 14 for binaries. So the
encoder counts exactly that, and chooses anew for each block. It stays within 2% of the faster way on every file we
tried. **To choose between two paths, measure what the faster one saves.**<!-- src: OPTIMIZATION-old.md "Compression" item 4; AGENTS.md "Pick an adaptive path by what the optimization saves" -->

**At the fastest level, do less.** A search is only as good as the table it looks in, and filling the table costs as
much as searching it. At quality 1 only the last 5 positions of each match go into it. That makes the output at most 4%
larger and saves 10–22% of the time. And the encoder ignores matches shorter than 6 bytes, which takes `x-ray` from 55
to 21 ms and makes every file *smaller* as well.<!-- src: OPTIMIZATION-old.md "Compression" item 8 -->

**Another algorithm where the input is known.** When the whole input is there in one call, quality 1 uses Google's own
method for that case: collect matches and literals first with a table of one place for each hash, count them, and then
build the codes. It needs about half the instructions of our general encoder and 0.59 to 0.88 of Google's cycles, and
writes Google's output byte for byte, which is also how it is tested. Text comes out 4–6% larger than from the general
encoder, which streams keep using.<!-- src: BytesCompression/RESULTS.md 2026-12-20 "Brotli quality 1" (identity, instructions table, sizes, "Adopted (2026-12-21)") and 2026-12-21 quiet table -->

**Notice what can't be compressed.** Photos and encrypted data don't get smaller, and finding that out at the end of a
block wastes the work of counting symbols and building codes. So when a block is almost only literals, the encoder
samples them first, and if they look random (more than 7.92 bits of information in 8), it stores the block as it is.
That saves 16% of the instructions on random data.<!-- src: Bytes/Benchmarks/RESULTS.md "Cleanup and improvements" Brotli rows and "Tried and reverted"; Bytes/Sources/BytesCompression/BrotliEncoder.swift shouldCompress -->

#### Zstandard (RFC 8878)

**Zstandard** is much younger than DEFLATE, and it shows in what a decoder can do side by side. A compressed block has
two parts. All literals come first, Huffman coded, in four separate streams unless there are few, so that four decoders
can run in turn without waiting for each other. Then come the **sequences**, each a number of literals to copy, a
distance, and a length, coded with FSE. So decoding symbols and moving bytes are two loops, and neither disturbs the
other. When a file
is decoded in one call (`decompressAll`), matches copy directly from the output, and no window is needed.<!-- src: OPTIMIZATION-old.md "Zstandard: faster than libzstd" first paragraph; RFC 8878 section 3.1.1.3 (https://www.rfc-editor.org/rfc/rfc8878: literals section with 1 or 4 Huffman streams, then sequences) -->

```mermaid
flowchart LR
    A["frame header: window, content size"] --> B["block header: raw, RLE, or compressed"]
    B -->|compressed| C["literals section: Huffman, 1 or 4 streams"]
    B -->|compressed| D["sequences section: FSE tables"]
    C --> E["literal bytes"]
    D --> F["decode a sequence: 3 FSE states"]
    F --> G["copy literals, then the match"]
    E --> G
    G --> H["output (it is the history)"]
    H --> I["XXH64 content checksum"]
```

<!-- viz: opt-tech-b-entropy-step -->
The two table decoders in the pipeline, with a worked step each. **Huffman:** the code `a` = 0, `b` = 10, `c` = 110, `d` =
1110, `e` = 1111 is decoded through a 16-entry table indexed by the next 4 bits; `a` fills 8 slots, `b` 4, `c` 2, `d`
and `e` one each, so peeking `1001` lands in a `b` slot and consumes 2 bits. **FSE:** a table of 32 states with symbol
counts A 14, B 9, C 5, D 4 is spread with step 23; each state holds a symbol, a bit count, and a base. From state *s*
the decoder emits the symbol, reads that many bits, and moves to base + bits. Zstandard's literal lengths, offsets, and
match lengths each keep one such state; LZFSE does the same for its literals and its three value streams.
<!-- /viz -->
<!-- src: RFC 8878 section 4.1.1 (the FSE decoding table: spread step (size >> 1) + (size >> 3) + 3, a bit count of log − highbit(state), a baseline of (state << bits) − size); the Huffman table is the DEFLATE item 3 idea of a short code filling many slots; the example codes and counts are this document's, computed by the figure -->

Against libzstd 1.6.0, both with a context that is used again, on one core. The last column says why: the lead is
mostly in the instructions.

<!-- viz: opt-tech-b-zstd-bars -->
| File, level | Bytes MB/s | libzstd MB/s | Speed-up | Bytes / libzstd instructions per byte |
|---|---|---|---|---|
| dickens, 3 | 1,670 | 1,388 | 1.20x | 13.4 / 14.7 |
| mozilla, 1 | 1,715 | 1,586 | 1.08x | 8.40 / 9.01 |
| x-ray, 1 | 1,492 | 1,406 | 1.06x | 7.80 / 8.19 |
| xml, 19 | 3,867 | 3,541 | 1.09x | 4.03 / 4.39 |
<!-- /viz -->
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night", the run's rows "Zstd decode L3 dickens" (6,103 / 7,344.1 µs, 136.3 / 149.9 M instructions), "L1 mozilla" (29,868 / 32,293; 430.2 / 461.5), "L1 x-ray" (5,681.2 / 6,029.3; 66.06 / 69.43), "L19 xml" (1,382.4 / 1,509.4; 21.56 / 23.44), divided into the files' sizes: 10,192,446, 51,220,480, 8,474,240, and 5,345,280 bytes -->

All 37 rows are ahead: whole files at levels 1, 3, and 19 in 0.79 to 0.94 of libzstd's cycles, and inputs of 1 to 64 KB
in 0.83 to 0.93.
<!-- src: the same run, computed over its "Zstd decode" rows (17 of whole files and other large inputs 0.790–0.945, 20 of 1–64 KB 0.833–0.929) -->
The loops have the shape of libzstd's. The rest is techniques of earlier sections, and they matter most for small
inputs: tables that are made once and used again ([section 6](#6-allocation-free-code)), and rare paths as functions of
their own that take and return values ([section 1](#1-keep-hot-state-in-registers)).

Two places where we differ from libzstd came out of measurements. As in DEFLATE, a table entry can hold two symbols, and
such a table takes longer to build. libzstd estimates whether that pays, and for `x-ray` its estimate is wrong: the
double entries cost 6% there. Our rule is simpler (at least 8 KB of literals that compress to less than 10/16), gains 8%
on dickens, and costs nothing elsewhere. And libzstd asks the cache for each match's source ahead of time
(**prefetching**). In our decoder that adds instructions and no speed, so we leave it out. The encoder, below, does gain
from it.<!-- src: Bytes/Benchmarks/RESULTS.md "Zstandard decoding ... How it got there" and "Kept out" tables -->

A decoder also has to survive input that is made to harm it. A few bytes can claim a long match, and without a limit a
frame of 37 bytes could write 4 MiB. So each block's output is bounded by the format's maximum of 128 KiB, and a frame
that claims more content than its input could ever expand to is refused ([section 2](#a-guard-that-can-wrap)).<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra …" "Bounds that wrapped" bullet 4; BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" "What changed here" (`HostileSizeTests`) -->

#### Zstandard encoding

A decoder has one right answer. An encoder has many: any choice of matches gives a valid file, and a poor choice only a
larger one. So how do you know that an encoder is good? Ours answers by making *libzstd's* choices. `ZstdEncoder` has
libzstd's levels 1 to 4. Levels 1 and 2 look for matches in one hash table (the strategy that libzstd calls `fast`),
levels 3 and 4 in two, one for short matches and one for long ones (`dfast`). Both, and the decisions about where a
block ends and which codes it uses, are **ported decision for decision**, and with the same parameters `compressAll`
writes libzstd's frame byte for byte.<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md header ("2026-11-23, M1 Max … load average 8–13: cycles and instructions are the numbers to trust, wall times are under load") and "What it is" (levels 1–4, fast and dfast, block pre-splitter, entropy decisions, ported decision for decision; "libzstd's frame, byte for byte: every Silesia file, the web assets, 1–64 KB bodies, block boundaries, and the decoder tests' samples, at every level, with and without checksums"); Bytes/Benchmarks/RESULTS.md "2026-11-23, Zstandard encoding" (the whole corpus); Bytes/Sources/BytesCompression/ZstdMatchFinder.swift (dfast's `longMatch` and `shortCandidate` lookups) -->

```mermaid
flowchart LR
    A["input block"] --> B["pre-splitter: where to cut blocks"]
    B --> C["match finder: fast (levels 1-2) or dfast (3-4)"]
    C --> D["sequences and literals"]
    D --> E["histograms: four interleaved count tables"]
    E --> F["table selection: predefined, RLE, FSE, or repeat"]
    F --> G["Huffman writer for literals, FSE writer for sequences"]
    G --> H{"smaller than the input?"}
    H -->|yes| I["compressed block"]
    H -->|no| J["raw or RLE block"]
```

```swift
var encoder = ZstdEncoder(level: 3, windowLog: ZstdEncoder.Parameters.httpWindowLog, checksum: false)
try encoder.compressAll(body, into: &output)            // one frame, content size stated
encoder.reset()                                         // or reset(contentSize:) to state it when streaming
let progress = try encoder.compress(chunk, into: &output, flush: .none)   // .flush ends a block, .finish the frame
```
<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "What it is" code block; Bytes/Sources/BytesCompression/ZstdEncoder.swift `init(level:windowLog:checksum:)`, `compressAll`, `reset(contentSize:)`, `compress(_:into:flush:)`; Transforms.swift `ZstdEncoder: ByteTransform, ResettableByteTransform` -->

**Why port and not design.** The usual test of an encoder compresses, decompresses, and compares. It passes for every
valid file, so it can't tell a good encoder from a poor one, and a search that misses half of the matches passes too.
With libzstd's decisions, libzstd's output becomes the test. Whole frames are compared, and each slip shows at the first
byte that differs. It also finds what no description of the format would tell you: libzstd makes its window and tables
smaller when it knows that the content is small, even if the caller has set every parameter, and until ours did the same
all small frames differed.<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "Method" first bullet (the parameters passed one by one; "libzstd still shrinks the window and tables to a known content size; so does ZstdEncoder"); AGENTS.md "Port a reference encoder decision for decision, and its frames become the test oracle … found each porting slip at its first differing byte (a repeat-offset limit, libzstd's RLE check on blocks it stores raw). libzstd shrinks the window and tables to a known content size even with every parameter set (ZSTD_adjustCParams_internal): a port must too"; Bytes/Sources/BytesCompression/ZstdEncoder.swift `Parameters.adjusted(forContentSize:)` -->

Frames that are written in pieces are the exception. There libzstd keeps its input in a ring, which needs a second kind
of search for the part that has wrapped around, and ours slides a flat window as the decoders do. Its frames are 0 to
0.9% smaller than libzstd's.<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "Streamed in 64 KB pieces" table (dickens 3,699,098 against 3,708,272) and the paragraph after it ("Streamed frames aren't libzstd's … within 0.1% of the one-shot frame and 0–0.9% smaller than libzstd's streamed ones … Bodies sent at once with `.finish` (or after `reset(contentSize:)`) are the one-shot frame") -->

**Results against libzstd 1.6.0** (one core of an M3 Ultra, both contexts used again). The frames are identical, so both
do the same work, and the cycles can be compared directly:

| Input | Level | Cycles per byte, Bytes | libzstd | Δ | Instructions per byte, Bytes | libzstd | Δ |
|---|---|---|---|---|---|---|---|
| dickens | 1 | 7.14 | 7.24 | −1.4% | 29.85 | 29.00 | +2.9% |
| dickens | 3 | 14.21 | 14.52 | −2.1% | 34.04 | 33.40 | +1.9% |
| mozilla | 1 | 5.16 | 5.17 | −0.3% | 21.88 | 21.14 | +3.5% |
| mozilla | 3 | 7.87 | 8.02 | −1.9% | 27.60 | 27.07 | +1.9% |
| x-ray | 1 | 4.22 | 4.28 | −1.4% | 14.34 | 14.64 | −2.1% |
| x-ray | 3 | 14.17 | 14.44 | −1.9% | 52.34 | 51.72 | +1.2% |
| Main.js | 3 | 7.44 | 7.58 | −1.8% | 19.97 | 19.50 | +2.4% |

| Group of rows | Cycles, Bytes ÷ libzstd | Instructions |
|---|---|---|
| Whole files, levels 1 and 2 (8 rows) | 0.96 to 1.00 | 0.98 to 1.05 |
| Whole files, levels 3 and 4 (14 rows) | 0.97 to 0.99 | 1.01 to 1.02 |
| Bodies of 1 KB (8 rows) | 0.92 to 0.96 | 0.90 to 0.95 |
| Bodies of 1.6 to 64 KB, and the web's small files (34 rows) | 0.95 to 1.07, median 1.00 | 1.01 to 1.05 |
| 1 MB of random bytes | 0.68 | 0.77 |
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night", computed from the run's "Zstd encode" rows (~/Scratch/comparisons-1231.noindex/first/codecs.out: cycles and instructions, "Bytes" and "libzstd"), divided into the files' sizes for the first table -->

On whole files the two are within 4% of each other, with a few more instructions on our side. For bodies of 1 KB the
work around the data counts, and libzstd does more of it: it checks and resets its parameters for each frame. The
largest loss, 7%, is a style sheet of 376 KB.

**From a correct port to a fast one.** A straight port of libzstd's loops gives identical frames, and it was slow. On an
M1 Max, where we did this work, it took 8 to 30% more cycles than libzstd 1.5.7 at level 1, and 4 to 21% more at level
3. The algorithm was the same, so the whole difference was in how the code meets the processor. Four changes account for
most of it. The percentages are cycles compared with libzstd's, before and after each:

| Change | Effect |
|---|---|
| Symbols counted in four tables in turn, not in one | dickens level 3: +10.4% → +3.6% |
| The cache asked ahead of the search (prefetching) | mozilla level 1: +19.9% → +12.1%; dickens level 1: +15.3% → +12.8% |
| Huffman codes stored so that adding one is a shift and an OR, in two registers in turn | x-ray level 1: +31% → −2%; dickens level 1: +12.8% → +5.1% |
| A candidate's validity checked after the comparison, not before ([section 7](#a-validity-test-llvm-turns-into-a-branch)) | dickens in pieces of 64 KB, level 1: +30.8% → −0.9% |
<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "How it got there" table (steps 1 to 6, condensed) -->

**Counting in four tables.** To build a code, an encoder counts how often each symbol occurs: load a counter, add one,
store it. If the same symbol comes again, its load has to wait for the store just before, so a run of equal symbols is a
chain of waits ([section 7](#7-branches-and-data-dependent-work)). Counting the first symbol in table one, the second in
table two, and so on, with four tables that are added up at the end, lets four of them overlap. Clearing and adding the
tables has a price, so this is for 1,500 symbols and more. Counting fell from 8.4% of the time to under 3% (dickens,
level 3).<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md step 2 ("a run of one code made each increment wait for the last"; "Histograms 8.4% → under 3% of dickens' level 3 profile"); Bytes/Sources/BytesCompression/ZstdEncoderEntropy.swift `ZstdHistogram.countBytes` (`guard count >= 1500`, four 256-entry tables in `scratch`) -->

**Prefetching.** A processor watches the addresses that a program loads, and fetches the next ones by itself if they
follow a pattern. This search breaks the pattern. Where it finds nothing it takes larger and larger steps, and outruns
what the processor fetches. So libzstd asks for the memory 64 to 256 bytes ahead, with an instruction that loads into
the cache and nowhere else (`prfm`), and ours does too. Swift has no function for it, but the compiler's own operation
can be reached in a module that enables the Builtin feature:

```swift
// BytesCompression's ZstdMatchFinder: an address computed, not accessed (a prefetch never faults, even past the buffer).
@inline(__always)
func prefetch(_ position: Int) {
    let address = unsafe source + position
    Builtin.int_prefetch_RawPointer(address._rawValue, Int32(0)._value, Int32(3)._value, Int32(1)._value)   // read, locality 3, data cache
}
```
<!-- src: Bytes/Sources/BytesCompression/ZstdMatchFinder.swift `prefetch(_:)` (lines 54–61; the trailing comment is this document's) and the call sites (`ip1 &+ 64`, `ip1 &+ 128`, `ip &+ 256`); Bytes/Benchmarks/RESULTS-zstd-encoder.md step 3 (libzstd's prefetches, aarch64 build; "`Builtin.int_prefetch_RawPointer` emits `prfm`"); AGENTS.md "`Builtin.int_prefetch_RawPointer(p._rawValue, rw, locality, cache)` emits `prfm` … libzstd's prefetches took 2.5–8% off level 1's cycles (dickens, mozilla); level 3 didn't move" -->
It took 2.5 to 8% off level 1's cycles on dickens and mozilla, and changed nothing at level 3.

**A table entry that is its own shift.** Writing a Huffman code means looking up its bits and its length, shifting the
bits to where the last code ended, and ORing them in. With both in one number that takes a mask to separate them, a
shift, an OR, and an addition for the position. The layout can save the mask. Put the code's bits at the top of a 64-bit
number and its length at the bottom. The writer shifts what it has to the right by the length and ORs the new code in at
the top. And since a shift instruction looks only at the low 6 bits of its amount, the whole entry can be the
amount:

```swift
// BytesCompression's ZstdHuffmanWriter (libzstd's HUF_CStream_t): codes are added at the top of a 64-bit container that shifts right.
mutating func add0(_ entry: UInt64, fast: Bool) {
    container0 = (container0 &>> entry) | (fast ? entry : entry & ~0xFF)   // one shift, one OR (fast: no mask)
    position0 &+= entry                                                    // the bit count lives in the low 8 bits
}
```
<!-- src: Bytes/Sources/BytesCompression/ZstdEncoderEntropy.swift `ZstdHuffmanWriter` doc comment and `add0` (lines 74–101); Bytes/Benchmarks/RESULTS-zstd-encoder.md step 4 ("stored top-aligned (`value << (64 − length) | length`), added with one shift and one OR (the shift is the entry itself)") -->
Each code still waits for the one before, because it is shifted into the same register. So the writer has two such
registers and fills them in turn, 5 to 9 codes at a time: two chains that run side by side instead of one, as in
[independent chains](#independent-chains-chacha20-and-poly1305). Both together took x-ray at level 1 from 5.95 to 4.43
cycles a byte.<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md step 4 ("was a 32-bit entry, mask, shift, and OR per code, 4 per flush", "groups of 5–9 codes per flush by table log, alternate groups in a second container (HUF_CStream_t)", x-ray L1 5.95 → 4.43 c/B (+31% → −2%); dickens L1 +12.8% → +5.1%); ZstdEncoderEntropy.swift `encodeStream` (unroll 4 to 9 by `tableLog`) and the `ZstdHuffmanWriter` doc comment ("Two containers, so a group can be built while the previous one shifts in") -->

**Registers are for what every step needs.** [Section 1](#1-keep-hot-state-in-registers) says to keep a loop's state in
local variables, and there is a limit to it: a processor has about 30 registers for everything. The search loop touches
the list of found matches only when it finds one. As local variables, the list's six fields took registers away from
what each position needs, and a constant had to be computed anew at every step. Left in memory, they cost nothing where
it counts.<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md step 6 ("dfast's sequence store left in its `inout` parameter (it's touched per match; as a local its 6 fields took registers)") and "Treating rematerialized constants as register pressure" under "Tried and not kept" ("the other stays (LLVM's cost model rematerializes rather than keep it), 3 instructions a position that run in parallel with the loads") -->

**The last few percent.** After these steps the port was 2 to 9% behind libzstd 1.6.0 on large files. What was left
shows only in the machine code: the compiler does something again at every position that needs doing once. The table has
the
changes that other loops can use, each with the reason (effects on an M1 Max):<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "The gap that's left" (as first written, 2026-11-23) -->

| Change | Why | Effect |
|---|---|---|
| Hash multipliers as stored values, not as literals | A 64-bit literal takes four instructions to make, and the compiler made it at each use | search loop 59 → 51 instructions a position |
| A short copy written out in the loop, not a call to `memmove` | A call may change most registers, so the loop's values went to the stack around it | the loop's state stays in registers |
| Bytes that were loaded kept in a local variable | After any store into a table, the compiler can't be sure that the input didn't change, and loads it again | one load of 8 bytes less at each position |
| The candidate for a long match looked up one position ahead | Its table is large and its loads miss the cache; now the wait overlaps other work | dickens level 3: +3% → −1% |
| Blocks written directly into the caller's memory if it has room | No copy from a buffer of our own | 1 MB of random bytes −32%; bodies of 1 KB −7 to −11% |
| Copying and checksumming in one pass | The bytes are read once, not twice | decoding random data: 0% → −23% |
<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "Against libzstd 1.6.0 (2026-11-25 …)" "How it got there" table (steps 1 to 10, condensed); LESSONS.md "Matching libzstd 1.6.0's encoder cycle for cycle" bullets on rematerialized constants, no TBAA, the call in the loop, mispredictions, index-space positions -->

The search loops are level now, at 44 instructions a position (levels 3 and 4) against libzstd's 43.<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "Against libzstd 1.6.0 (2026-11-25, open items 10, 11, 13a; M1 Max, idle)" table (5 interleaved rounds) -->

Three lessons reach beyond this encoder:

- **Measure codecs on varied input.** A benchmark that compresses the same 64 KB over and over lets the processor's
  branch predictor learn them by heart. Measured like that, the port was 7 to 16% behind libzstd at level 3, with the
  same number of instructions. With a different piece of a file in each call both encoders needed about 30% more cycles,
  and the port was at −2.3 to +0.7%. Real input comes once.
- **Look ahead for what misses the cache, not for what hits it.** Starting the lookup for long matches early paid, since
  that table is larger than the first cache. Doing the same for short matches cost 1.5 to 2% more instructions and
  gained nothing.
- **A comment in a reference's source can be wrong.** One constant in libzstd is 165, and the comment beside it says 166.
  A port that followed the comment swapped two codes of equal rank in 2 of 6.15 million frames. Compile such a constant
  and print it.<!-- src: LESSONS.md "Matching libzstd 1.6.0's encoder cycle for cycle (2026-11-25)" bullets "Compressing one input over and over lets the branch predictor learn it" ("7–16% behind … −2.3 to +0.7%"; "30% more cycles"), "Pipeline what misses, not what hits", and "Comments in reference sources can be wrong about constants"; Bytes/Benchmarks/RESULTS-zstd-encoder.md "Repeated bodies mislead" and "Fixed on the way" -->

And one bug, because reused state invites it. The tables aren't cleared between frames; instead, each frame's positions
begin where the last frame's ended. If `compressAll` throws because the output is too small, that step must happen too,
or the next frame finds matches in the failed one and is corrupt. **State that has to advance however a function ends
belongs in a `defer`.**<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "Fixed on the way" first bullet; LESSONS.md same section bullet "`defer` for state that must advance however a function exits" -->

**How much history is enough?** A larger window finds more matches, and both sides have to keep it in memory. A web
server compresses for many connections at once, so there the memory counts. For that case the encoder offers a window of
512 KB (`ZstdEncoder.Parameters.httpWindowLog`), where level 3 by itself uses 2 MB. Bodies of up to 512 KB lose nothing,
as they fit in it whole. The table shows what larger ones lose, in bytes:

| Compressed at level 3, bytes | 512 KB window | 1 MB | 2 MB (level 3's own) |
|---|---:|---:|---:|
| dickens (9.7 MB) | 3,699,102 | 3,673,138 | 3,663,504 |
| mozilla (48.8 MB) | 18,399,681 | 18,290,358 | 18,227,296 |
| xml (5.1 MB) | 646,234 | 635,444 | 635,299 |
| samba (20.6 MB) | 5,150,920 | 5,035,802 | 4,955,117 |
| Main.js (3.8 MB) | 800,142 | 792,875 | 787,883 |
<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "The HTTP window" and its table (columns w19, w20, w21; rows dickens, mozilla, xml, samba, Main.js; the doc's own sentence: "level 3 loses 0–1.7% except samba's tar (+4.0%)"); "What it is" bullet on single-segment frames ("a 9 MiB body with the HTTP window states a 512 KB window (tested with decoders limited to 512 KB)") -->

The smaller window costs 0 to 1.7%, and 4.0% for samba, a tar file whose repetitions are far apart. The encoder's memory
for a stream falls from 3.7 to 2.1 MB, about what libzstd needs with the same settings.
<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "Memory (bytes)" table (rows 1 w19, 3 w19, 3 w21) and the paragraphs before and after ("Window log 20 is the alternative … +0.0–0.6%, samba +1.6%; 2.6 MB streaming"; "The one-shot difference is the staging buffer (a block, 128.5 KB): libzstd writes blocks straight into the caller's buffer") -->

All of it is made once. An encoder that is used for one body after another allocates nothing, in one call or in
pieces.<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "Memory" paragraph after the table ("The one-shot difference is the staging buffer (a block, 128.5 KB) … Of level 3's 1.46 MB, 768 KB are the two hash tables and 352 KB a block's sequences and their codes") and "What it is" bullets on reuse ("the tables aren't cleared, their indices keep growing … moved down near 3.5 GB as libzstd's (ZSTD_reduceIndex; tested by starting a frame just below the limit)") and on allocations (gates Allocations:Zstd_encode_L1, _L3, _L1_streaming, _L3_streaming) -->

**When to use something else.** Levels 1 to 4 are for data that is compressed while somebody waits. libzstd's higher
levels, up to 22, search far longer for smaller files and suit what is compressed once and read often. Those, and
dictionaries, this encoder doesn't have.<!-- src: Bytes/Benchmarks/RESULTS-zstd-encoder.md "Not done" -->

#### LZMA, LZMA2, and `.xz`

**LZMA** is the format of 7z, and of `.xz` and `.lzma` files. It trades time for size: every single bit is predicted
from the ones before it and written with a **range coder**, which spends a fraction of a bit on a bit that was expected.
LZMA2 cuts the stream into chunks with sizes, and `.xz` puts blocks, checksums, and an index around those:

```mermaid
flowchart LR
    A["stream header"] --> B["block header, CRC-32"]
    B --> C["LZMA2 chunk header: sizes, resets"]
    C --> D["range decoder: probability by lp, pb, state"]
    D --> E{"decoded bit"}
    E -->|literal| F["literal, or matched literal"]
    E -->|match| G["length, then distance"]
    F --> H["window: the dictionary and the output"]
    G --> H
    H --> I["block check: none, CRC-32, CRC-64"]
    I --> J["index checked against the blocks"]
```

Decoding one bit at a time, each depending on the last, is what makes LZMA slow, and how its range coder is made faster
is in [section 7](#the-lzma-range-coder-a-bit-from-the-borrow). Two other things are worth telling here.

**The checksum was 18% of the work.** An `.xz` file carries a CRC-64 of its content. Computed with tables, eight bytes
at a time, it ran at 2.2 GB/s, twice as fast as liblzma's, and still took 18% of the time on `xml`, which decodes fast.
So it got the treatment of CRC-32 in [Part I](#8-checksums-crc32-adler32-crc64-xxhash64-runningchecksum): `pmull`
instructions that take in 64 bytes a step. It runs at 24–41 GB/s now, and decoding needs 2–13% fewer instructions. **A
side job that was cheap beside slow code isn't beside fast code.**<!-- src: Bytes/Benchmarks/RESULTS.md LZMA "lzma-1 → lzma-2 is the CRC-64" paragraph -->

**Streaming: a window, not a new loop.** LZMA's matches may go back many megabytes (its window is called the
**dictionary**). If the whole output is in memory, the output is the dictionary. But a program that decodes a large file
in pieces wants bounded memory. The textbook answer is a ring: write around and around in a buffer as large as the
dictionary. Then every match may wrap around the ring's end, and the fast loop has one more check for each.

So the decoder keeps a *flat* buffer, larger than the dictionary, and runs the same loops as before into it. When it is
full, the last dictionary's worth of bytes moves to the front. How much larger it is decides how often that happens. For
the 8 MiB dictionary of `xz -6`, 4 MiB of extra room cost 0.3–0.4% more instructions than decoding in one call, 2 MiB
0.9–1.0%, and 1 MiB 1.8% (M1 Max), so it is 4. The memory isn't cleared when it is made, so a small file with a large
dictionary only uses the pages that it writes.
<!-- src: Bytes/Sources/BytesCompression/LZMAStreaming.swift header comment and `LZMAWindow.defaultRoomLimit` doc comment ("4 MiB: for `xz -6`'s 8 MiB dictionary a 12 MiB window instead of 16, for 0.3–0.4% more instructions on streams past the window (samba, 20.6 MB; none below it). 2 MiB cost 0.9–1.0%, 1 MiB 1.8% (2026-11-22, M1 Max)") -->

The input comes in pieces too, and may end in the middle of a symbol, when half of its bits have already changed the
decoder's state. Undoing that would need a copy of the state for each symbol. Instead, the decoder first *tries* a
symbol when fewer than 20 bytes are left, which is the most that one can take: it decodes without changing anything, and
if the input runs out, it stops before the symbol and asks for more. (The idea is from LZMA's own reference decoder.)
<!-- src: Bytes/Sources/BytesCompression/LZMAStreaming.swift header comment ("Input split anywhere works for raw LZMA …" and `LZMADecoder.maximumUnitByteCount` 20); XZDecoder.swift `maximumUnitByteCount` (6 + 65,536); Bytes/Benchmarks/RESULTS.md "Streaming decoders for NativeZip (2026-11-22, M1 Max; …)" bullets "LZMADecoder … and XZDecoder" and "All three conform to `ResettableByteTransform`; errors latch until `reset`" -->

Streaming then takes 0.1–0.8% more instructions than decoding in one call. What it costs is memory, and there the
details count: a first version doubled its buffer as needed, up to twice the dictionary, and a program that read one 32
MB entry of a ZIP file peaked at 58 MB. With the extra room limited, and the buffer made once at its final size, it
peaks at 30 to 33.
<!-- src: Bytes/Benchmarks/RESULTS.md "Streaming decoders for NativeZip" table rows "LZMA decode -6 (5 Silesia files): Bytes" (−0.1 to −0.2%) and "LZMA stream raw / xz, 1 MiB out (new)" (within 0.1–0.8% of whole); "Cleanups after the unification" bullet "LZMA and xz: one window allocation, made once and not zeroed, its room capped at 4 MiB" and paragraph "The LZMA window's memory shows in NativeZip's rows … 58–60 → 30–33 MB, LZMA 52–54 → 30–33 MB, six fewer mallocs per decode stream (8 → 2 …)"; NativeZipArchive/Benchmarks/RESULTS.md step17 final paragraph ("peak resident memory for the one-entry rows went 26 → 58 MB (xz) and 35 → 52 MB (LZMA)") -->

**bzip2 streams the same way.** It works on blocks of up to 900 KB, so a block is decoded into the decoder's own memory
as before, and only the last step, which writes the result out, can stop anywhere and go on later. That costs 0.2–0.5%
more instructions. In place of libbz2, it takes a 32 MB text file in a ZIP archive from 465 to 111 ms (M1 Max).
<!-- src: Bytes/Benchmarks/RESULTS.md "Streaming decoders for NativeZip (2026-11-22, M1 Max; …)" bullet "BZip2Decoder.decompress(_:into:)" and table row "BZip2 … streaming 1 MiB (new)" ("+0.2–0.5% of whole (1.6 KB: +2.4%)"); NativeZipArchive/Benchmarks/RESULTS.md step17 table row "Inflate + CRC 32 MB text: bzip2" (2,540 M → 1,534 M, −39.6%; 465 → 111 ms); Bytes/Benchmarks/RESULTS.md "Cleanups after the unification" table row "BZip2 decode -9 mozilla / samba / JSON 119 KB / xml" (−9.7 / −3.5 / −2.8 / −1.7%) -->

The rule is the same for all of them: **to make a decoder stream, change what surrounds its loop, not the loop.**

#### LZ4

**LZ4** is at the other end: it gives up size for speed, and has only back-references and literals, in whole bytes. The
loop is short enough to show whole:

```mermaid
flowchart LR
    A["token: literal length, match length"] --> B{"63 bytes of room in both buffers?"}
    B -->|yes| C["literals in moves of 16 or 64 bytes, always made"]
    C --> D["offset check, the match as 8 + 8 + 2 bytes, then longer moves"]
    B -->|no| E["every length checked, exact copies"]
    D --> A
    E --> A
```

LZ4 has no entropy coding: a stream is a series of **sequences**, each a token byte with two lengths, then that many
literal bytes, then a distance and a copy. Decoding is therefore mostly moving bytes, several gigabytes of them a
second, and what costs time is a wrong guess: about 18 cycles each, in which the core could have stored 35 vectors.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv "branch mispredict" 17.7 cycles, "L1 stores" 2.0 per cycle (17.7 × 2 = 35) -->

So the fast loop has one path for every length. It moves a literal run 16 bytes at a time and up to 64 at once, a short
match as 8 + 8 + 2 bytes whether it needs them or not, and adds the literals' count to the next token's address last, so
that the following token's load can start early. All of that runs while 63 bytes of room remain in both buffers; a
careful loop that checks each step takes over near the ends.
<!-- src: BytesCompression/RESULTS.md "2026-12-31: linked `.lz4` files on three tasks, raw LZ4 and Brotli decoding past their rivals", "What each step gave"; BytesCompression/Sources/BytesCompression/LZ4Decoder.swift (the room and the moves) -->

The obvious design is lz4's own "shortcut": sequences that are short in both lengths take a quick path, and everything
else a careful one. It runs fewer instructions, and on `mozilla` 36% of its cycles went to work that a wrong guess threw
away. The table compares the two, in thousands of cycles a file. The instructions rise in most rows, and the cycles
fall:

| File | Shortcut and careful path | One path | | Instructions | Against the fastest other |
|---|--:|--:|--:|--:|--:|
| x-ray | 4,556 | 3,434 | −25% | −1.6% | 1.01 |
| mozilla | 46,808 | 37,850 | −19% | +7.3% | 0.94 |
| samba | 18,498 | 15,290 | −17% | +4.6% | 0.95 |
| xml | 4,699 | 3,645 | −22% | +1.6% | 0.94 |
| dickens | 12,106 | 11,541 | −5% | +13% | 0.99 |
| JSON, 1.6 KB | 0.83 | 0.74 | −10% | +4.0% | 0.96 |
<!-- src: BytesCompression/RESULTS.md, same section, table "Raw LZ4" and "Why"; "LZ4 decode" row of "2026-12-31, night" (12 rows, 10 ahead, 2 level, 0.92 to 1.00) -->

That makes it level with the faster of liblz4 and Apple's Compression on every file, or ahead. A move that is always
made costs a fraction of a cycle; a branch that asks whether it is needed costs 18 whenever the answer surprises.

#### LZFSE and LZVN

**LZFSE** and **LZVN** are Apple's own formats, the first with entropy coding and the second, for small inputs, without.
macOS stores many of its own files compressed with them:

```mermaid
flowchart LR
    A["block header: counts, states, frequencies"] --> B["build 8-byte FSE value tables"]
    B --> C["decode the literals with FSE"]
    C --> D["decode literal-length, match-length, distance triples with FSE"]
    D --> E["copy literals, then the match"]
    E --> F["output"]
    A -->|"LZVN block"| G["opcode classified by bit tests"]
    G --> H["4-byte literal move, then the match overwrites"]
    H --> F
```

LZFSE is built like Zstandard, and smaller: blocks of literals and of sequences, both coded with FSE. Apple has
published the source of a reference version, and the version inside macOS (in its library **Compression**) is faster. So
the question was whether Swift keeps up with what ships. Decoding takes 0.97 to 1.11 times Compression's cycles on the
Silesia files, and is 1.2–1.4x as fast as the open reference. One table entry of 8 bytes holds everything that a value
needs: how many bits to read, how many of them belong to the value, and what to add to it and to the next state.

In LZVN there is no entropy coding. Each instruction says how many literals to copy, how far back to go, and how much to
copy from there, and some bit patterns aren't allowed. A few tests of bits tell them apart. A match can bring up to 3
literals with it. For those the decoder always moves 4 bytes, and lets the match write over what was too much. It takes
0.79 to 0.85 of Compression's cycles.

Encoding has the larger distance: our encoders write Compression's streams in 0.30 to 0.79 of its cycles for LZFSE, and
0.57 to 0.93 for LZVN.<!-- src: Bytes/Benchmarks/RESULTS-lz4-lzfse.md "Design" and "Results" (the reference ratios, not in the new run); Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): CompressionBenchmarks rows "LZFSE decode {dickens, xml, mozilla, samba, x-ray}: Bytes / Compression" (instructions 12.48 and 4.04 per byte for 10,192,446 and 5,345,280 bytes; speed 0.900 xml to 1.026 x-ray); Bytes/Sources/BytesCompression/LZFSEDecoder.swift doc comment --> <!-- src: BytesCompression/RESULTS.md "2026-12-31, night", rows "LZFSE decode", "LZVN decode", "LZFSE encode", "LZVN encode", and the run's rows for the files (LZFSE decode dickens 127.4 M and xml 21.64 M instructions; LZVN encode files 0.574 to 0.931, one small row 1.05) -->

#### LZBITMAP

**LZBITMAP** is another of Apple's formats, one that Apple doesn't document. macOS uses it for compressed files on its
file system. It was made for vector instructions. The output is a row of groups of 8 bytes, and each group has a
**bitmap** of 8 bits: a 1 says "the next literal goes here", a 0 "copy the byte that is one period back". So a group
needs no branches and no lengths. The bitmap selects a shuffle, and one `tbl` puts all eight bytes in their places:

```mermaid
flowchart LR
    A["chunk"] --> B["vector pass: bitmaps and periods for 16 groups"]
    B --> C["group loop: load a shuffle, one tbl.16b, an 8-byte store"]
    C --> D["nibble expansion: st2.16b"]
    D --> E["repetitions copied up to the first mark"]
    E --> F["output"]
```

What is left to do around that `tbl` is finding each group's bitmap and period (the distance for its copies), which are
packed elsewhere in the chunk. The obvious decoder does that group by group. The chart has the steps from there, in
instructions for each byte of output. The largest is the first one: choose the bitmap without a branch, and keep
everything in registers. After it, 16 groups are resolved at once in vector registers, and a loop that only shuffles
comes behind.<!-- src: Bytes/Benchmarks/RESULTS-lzbitmap.md "Benchmarks" "How it got there" table -->

<!-- viz: opt-tech-b-lzbitmap-bars -->
| Version | dickens | mozilla |
|---|---|---|
| v1: a group at a time, a loop over each nibble's repetitions | 8.14 | 7.27 |
| v2: branchless bitmap pick, no spills, runs whose cursors cannot leave the chunk | 4.22 | 4.95 |
| v3: a vector pass: bitmaps and periods for 16 groups at a time; a 15-instruction group loop | 4.12 | 4.11 |
| v4: the period check in real 16-bit comparisons; all-copy blocks | 3.24 | 3.93 |
| v5: nibble expansion copies up to the first repetition mark | 3.14 | 3.16 |
<!-- /viz -->
<!-- src: Bytes/Benchmarks/RESULTS-lzbitmap.md same table (columns selected) -->

The last loop has 15 instructions for a group of 8 bytes. Decoding reaches 4.7–6.6 GB/s on whole files, in 0.88 to 1.04
of the cycles of Apple's own decoder (`mozilla` in chunks of 64 KB is the exception, with 1.37). It takes 3.1–3.4
instructions a byte, and the open decoder `libzbitmap`, which goes group by group, 31–35. Encoding needs 0.78 to 0.92 of
Apple's cycles.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): CompressionBenchmarks rows "LZBITMAP decode {dickens, mozilla, samba, x-ray, xml} (… MB): Bytes" (5.03 mozilla to 6.59 dickens GB/s; 3.11 to 3.39 instructions per byte; Bytes/Compression speed 0.95 to 1.08); Bytes/Benchmarks/RESULTS-lzbitmap.md "The decoder" and Benchmarks final table (the libzbitmap reference) --> <!-- src: BytesCompression/RESULTS.md "2026-12-31, night", rows "LZBITMAP decode" and "encode", and the run's rows (dickens 1,543.2 µs for 10,192,446 bytes, x-ray 1,785.9 for 8,474,240) -->

#### bzip2

**bzip2** has no back-references. It takes a block of up to 900 KB and sorts it by a reversible trick, the
**Burrows-Wheeler transform**, which brings together the bytes that occur in similar surroundings. The result has long
stretches with few different bytes. A **move-to-front list** turns these into small numbers: each byte is written as its
place in a list of recently seen bytes, and then moved to the list's front. Small numbers are what Huffman codes are
good at. A decoder undoes all of it in reverse:

```mermaid
flowchart LR
    A["block header"] --> B["1. tables: 10-bit primary Huffman lookup"]
    B --> C["2. symbols: 50-symbol groups, move-to-front in a register"]
    C --> D["3. links"]
    D --> E["4. the walk: undo the Burrows-Wheeler transform"]
    E --> F["5. run expansion, 16 bytes at a time"]
    F --> G["block CRC"]
```

The five passes share one piece of memory, made once. In the second, a lookup of 10 bits answers for nearly every code,
and one test sends everything else (long codes, invalid ones, the block's end) to a slower function. The third and
fourth undo the sorting. They follow a chain of links through the whole block, each link a load that misses the cache,
and [section 7](#overlap-dependent-loads-bzip2s-inverse-bwt) shows how several such chains are made to overlap. The
fifth writes out runs of equal bytes, 16 bytes at a time.

**The move to the front** is where the surprise was. The list has up to 256 bytes. Its first 16 are in a vector
register, where taking one out and moving the others up is three instructions. If the byte sits deeper, a loop shifts 16
bytes after another until it reaches the place. That is the least work possible, and its length is different each time:
on `x-ray`, whose bytes vary, 34% of the processor's work was thrown away after wrong guesses.

The remedy does more. It always goes through the *whole* list, about 90 instructions, and a mask decides for each byte
whether it moves. No branch depends on the place any more, so nothing has to be guessed. `x-ray` takes 26% more
instructions that way and 23% fewer cycles (24.0 to 18.6 a byte; mozilla takes 17% less time, samba 12%). **More work of
a predictable kind can beat less of an unpredictable one.**<!-- src: LESSONS.md 2026-12-20 "bzip2's move-to-front in one fixed shape"; BytesCompression/RESULTS.md 2026-12-20; MoveToFront.moveInFixedShape -->

On the Silesia files as `bzip2 -9` writes them, it is 4.1 to 5.7 times as fast as libbz2, with 54 to 66% of its
instructions (dickens 62.5 against 106 a byte), and 2.2 times on a 1.6 KB file.
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night", row "BZip2 decode" (0.17 to 0.43 of the cycles), the run's rows (cycles: dickens 146.1 and 695.2 M, mozilla 805.8 and 3,269, xml 39.94 and 229.2, x-ray 156.5 and 677.9, samba 244.8 and 1,045; time of JSON 1.6 KB 5.711 and 12.42 µs; instructions of dickens 637 and 1,080 M for 10,192,446 bytes) -->

The five block formats side by side, as cycles against the fastest other decoder (below 1 is ahead). Read it by the work
each format leaves to the processor: the more of it is arithmetic rather than moving bytes, the more there was to gain.

| Decoder | Against | Our cycles, theirs = 1 | Where the time goes |
|---|---|---|---|
| LZ4 (raw and framed) | liblz4, Apple Compression | 0.92–1.00 | moving bytes |
| LZFSE | Apple Compression | 0.66–1.11 | FSE states, then moves |
| LZVN | Apple Compression | 0.79–1.03 | opcodes and short moves |
| LZBITMAP | Apple Compression | 0.88–1.37 | shuffles of 16 bytes |
| bzip2 (`-9`) | libbz2 | 0.17–0.43 | Huffman codes and a transform undone in memory |
<!-- src: BytesCompression/RESULTS.md "2026-12-31, night", rows "LZ4 decode", "LZFSE decode", "LZVN decode", "LZBITMAP decode", "BZip2 decode" -->

#### RAR: a register loop and table entries that carry their work

RAR is another LZ77 format with Huffman codes, and its windows are much larger than DEFLATE's, so matches are common and
their distances long. `RAR5Decoder` decodes RAR 5 and 7, `RAR4Decoder` everything back to RAR 1.5. Both have DEFLATE's
fast loop, with its state in local variables, and a careful path for borders. A table entry for a distance holds all
that is needed to compute it, so a match costs no second lookup. Two other things were new.<!-- src: BytesCompression/RESULTS.md 2026-12-10 RAR5 and 2026-12-12 RAR 1.5-4.x; LESSONS.md 2026-12-10 and 2026-12-12 -->

**What is the next symbol waiting for?** The natural order in such a loop is: refill, look the next bits up, use them,
and begin again. But then each lookup waits for the refill, and each refill for the symbol before, so the refill's few
cycles are added to every symbol. In the order *look up, then refill*, the two can overlap, since the lookup only needs
the bits that are already there. That takes 4–12% fewer cycles on every archive, with up to 8% more instructions.

**An optimization has to earn its preparation.** Entries that hold two literals, as in DEFLATE, need a pass over the
whole table each time a new one is read, and small files never earn that back. The decoder makes them when the last
block was at least 64 KiB long.

On one thread, decoding and checking a solid RAR 7 stream of 1.78 GB takes 0.88 s, against 1.27 for 7-Zip and 1.78 for
unrar, and a set of seven volumes with 2.66 GB takes 3.37 s against 4.57 and 6.92.<!-- src: BytesCompression/RESULTS.md 2026-12-10 "Against the references" table -->

#### One table for RAR, LZX, and LHA: `PairedCodeTable`

RAR, LZX (the codec of Microsoft's cabinets), and LHA write their literals and match lengths in nearly the same way.
Nearly: the longest code differs, and so does what a decoder has to do with bits that stand for no code. Three copies of
a fast table would drift apart. One table that asks at run time which format it is for would slow all three.

Swift has a third way. `PairedCodeTable<Rules>` is generic, and `Rules` is a *type* with the differences as constants.
The compiler makes a version of the code for each type and puts the constants in, also where it doesn't inline. So when
RAR's table became everybody's, RAR's machine code stayed the same. LHA's decoder takes about 10.5 instructions a byte
with it, where bsdtar takes 26 and 7-Zip 31 for the same data.<!-- src: BytesCompression/RESULTS.md 2026-12-22 "LHA, and one table"; PairedCodeTable.swift header. 926 M instructions for 88.4 MB = 10.5/byte; bsdtar 2.26 G and 7zz 2.75 G whole processes -->

RAR's order of lookup and refill took 8–10% of the cycles off LZX too.<!-- src: BytesCompression/RESULTS.md 2026-12-22 (later) "LZX" -->

#### Cabinets: MSZIP, LZX, and Quantum

Microsoft's cabinets (`.cab`, in installers and updates) hold their data in blocks of at most 32 KiB of output, in one
of three formats. MSZIP is DEFLATE in such blocks, so it uses our DEFLATE decoder. LZX is the one above. **Quantum** is
the interesting one: an **arithmetic coder**, which treats the input as one long fraction and narrows it down symbol by
symbol. Each step divides by the current range, searches a table for the symbol that the result falls into, and adjusts
the range, and the next step needs all of that.

Such a chain can't be overlapped, only shortened. The search adds up the table's entries, and as four sums instead of
one chain of eight it takes 13% of the cycles off. Division is among the slowest instructions, and each symbol needs two
with the same divisor. So the decoder computes one reciprocal, early, and multiplies twice: another 6%.<!-- src: CabinetDecoder.swift docs; BytesCompression/RESULTS.md 2026-12-22 "cabinets' codecs" -->

These formats also teach that **a specification can be wrong where it is most precise**. Microsoft's own document on LZX
has the sign of one difference reversed. So we didn't trust our reading of it. We wrote small encoders, had 7-Zip and
cabextract decode what they made, and compared all 154 cabinets of DirectX with 7-Zip's output.<!-- src: LESSONS.md 2026-12-22 "A specification can be wrong where it's most precise"; BytesCompression/RESULTS.md 2026-12-22 -->

#### StuffIt

StuffIt was the archive format of the classic Mac, and over its versions it collected more than a dozen methods.
`BytesCompression` has all but one of them, and most needed little that was new: one is LZW, another LHA's, and three
use bzip2's transform.

One of them shows a choice that every LZ77 decoder has to make: where does the history live? A **ring** of 64 KiB never
moves anything, and every position is masked to stay inside it. But a match in a ring may cross its end, so it is copied
byte by byte. A flat buffer has to move its history to the front from time to time, and copies matches 16 bytes at a
time. The flat one takes 29% fewer instructions and 20% less time (908 MB/s against 726).<!-- src: BytesCompression/RESULTS.md 2026-12-12 StuffIt methods 13, 2/3/5/8/15; LESSONS.md 2026-12-12 -->

#### Hashes and checksums as codec parts

A container checks what it decoded, so a checksum runs over every byte, and its speed is a tax on the codec's. CRC-32
runs at 80 GB/s here and Adler-32 at 99 (1 MB, [section
4](#4-write-simd-by-hand-and-reach-instructions-swift-cannot-name)). That is many times the speed of any decoder in this
section, so the tax is small. Without the processor's instructions for it, CRC-32 runs at 8.7 GB/s.

CRC-32 takes in 192 bytes a step, in twelve registers that don't depend on each other. We had estimated that eight would
do: by the rate of the vector units they reach 90% of what is possible. Measured, twelve took 11% less time than eight
(M1 Max, 1 MB in 16.0–16.3 µs against 18.2). **An estimate says where to look, and isn't a reason to skip the
measurement.**

For small inputs the setup counts more than the speed. Zstandard's checksum, XXH64, has a form for data that comes in
pieces and one for data that is there as a whole. For 64 bytes the second takes 35.5% fewer instructions.<!-- src: Bytes/Benchmarks/RESULTS.md "Cleanup and improvements" XXH64 row --><!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27, later: …CRC-32 with 12 lanes (M1 Max)" ("CRC-32's fold has 12 accumulators, folding 192 bytes a step … 1 MB 18.17 → 16.04 and 16.33 µs (−11%, level with libdeflate's 16.0–16.3)"); LESSONS.md "Patterns from registers…" bullet ""More accumulators can't help" was wrong for CRC-32's fold: eight ran at 90% of the vector bound and twelve at about 98% (−11%, libdeflate's count)" --> <!-- src: Tools/probes/results/M3-Ultra-2026-12-30/checksums.tsv (1 MB: 80.5 and 99.2 GB/s) -->

#### Matching Apple's bytes exactly

Apple's tools write many files compressed, and the file system decompresses them as they are read. A program that
replaces such a tool should leave the same files on disk, down to the last compressed byte. Then the two can be compared
file by file, and every difference is a bug. So our encoders for Apple's formats write what Apple's library writes. That
is
reverse engineering more than optimization, and five things made it work:<!-- src: AGENTS.md "Apple's formats" lessons; NativeAEA/Sources/NativeAEA/DiskCompression.swift -->

- **Settle what it does before you make it fast.** The library's machine code can be read with a disassembler, which
  gives the structure and the constants. We write that down as plain C first and compare its output with the library's
  on
  everything we have. Only then comes the Swift version, whose meaning is settled by then.<!-- src: AGENTS.md "Undocumented Apple codecs can be read from libcompression"; RESULTS-lzraven.md Lessons -->
- **Look for the open source in it.** Apple's encoders for LZVN and LZFSE turned out to be the published reference with
  a changed constant each: another multiplier in LZVN's hash, and a shorter backlog of literals in LZFSE, 945 instead of
  2,520.<!-- src: AGENTS.md "Compression's LZVN (0x900) is the open lzvn reference with another hash"; RESULTS-lz4-lzfse.md Lessons -->
- **The room that an encoder is given is part of its input.** An encoder that fears to run out of space gives up early,
  and then a piece is stored uncompressed. `aa extract` gives every piece 64 KiB, and `xip --expand` only as much as the
  piece itself has. With the wrong one, 1,604 of the files in Xcode's archive differed. So try every size of the output
  buffer, and compare the failures too.<!-- src: AGENTS.md "An encoder's output can depend on the room it's given" and "Find an Apple tool's storage rule from every file"; NativeAEA/RESULTS.md "Matching Apple's output" -->
- **Find a tool's rules from all files, in the tool's own units.** Which files does `xip --expand` compress? Measured in
  bytes there seemed to be no rule: files that shrank to 79% and to 86% went either way. In blocks of 4 KiB, which is
  how a disk counts, it is exact: at least a fifth of the blocks has to be saved.<!-- src: AGENTS.md "Find an Apple tool's storage rule from every file, in its units" -->
- **Expect a fast path and a careful one to disagree.** Apple's decoder for LZBITMAP has two loops, and they treat
  damaged
  input differently. Streams made by hand, with one thing wrong in each, show it.<!-- src: AGENTS.md "Probe a decoder with crafted streams, and expect two rule sets" -->

### 9. Crypto

Cryptographic code adds a rule that no codec has: how long it takes must not depend on the key or the data, or whoever
measures it learns something about them. So it has no branches on secrets and no table lookups by secrets. That suits a
vector unit well: there is nothing to guess, and all lanes do the same.

Processors have instructions for the usual ciphers and hashes: one for a round of AES, others for SHA, and one that
multiplies polynomials (**carry-less multiplication**, `pmull`). Swift can't name them, so BytesCrypto wraps each in a C
function of one line ([section 4](#4-write-simd-by-hand-and-reach-instructions-swift-cannot-name) has the pattern), and
everything else is Swift. On a processor without them AES must not fall back to its textbook table, because which entry
was read can be seen in the cache. It is computed with logical operations on many bits at once instead
(**bitslicing**).<!-- src: Bytes/Sources/BytesCrypto/AES.swift header, AESBitsliced.swift, AESGCM.swift header; CBytesCrypto.h "P-256's field" -->

This section keeps to what teaches something about fast code. What the algorithms are and why they are safe is in [From
Bits to Ciphertext](CRYPTO-FOUNDATIONS.md), and every technique, with more numbers, in [Fast, Safe Cryptography in
Swift](CRYPTO-OPTIMIZATION.md).

#### AES-GCM

```mermaid
flowchart LR
    A["counter blocks: 8 or 12 in flight"] --> B["aese + aesmc rounds, one chain per block"]
    B --> C["XOR the keystream into the data"]
    C --> D["ciphertext"]
    D --> E["GHASH: pmull products against the key's powers"]
    E --> F["reduce once per batch"]
    F --> G["tag"]
    E -.->|"stitched: runs among the next batch's AES rounds"| B
```

**AES-GCM** does two things to a message: it encrypts each block of 16 bytes by XORing it with an encrypted counter
(**counter mode**), and it computes a tag over the result with **GHASH**, a polynomial evaluated at a secret point,
whose multiplication is carry-less. Written down directly, that is a loop over blocks: encrypt a counter in ten rounds
or more, XOR, multiply. Each round waits for the one before, and the processor is idle for most of the time. But both
halves can be cut into independent pieces, and everything below follows from that.

**Several blocks at once.** Every counter is encrypted on its own. One round of AES is a pair of instructions, `aese`
and `aesmc`, which the core treats as one. Its result takes 3 cycles, and the core can start almost four pairs in every
cycle. So while one block waits for its round, eleven others can have theirs: about twelve blocks keep the units
busy.<!-- src: OPTIMIZATION-old.md same; Bytes/Benchmarks/RESULTS.md "crypto in Swift" (453 → 80, the dated steps); "2026-11-20, M3 Ultra" (baseline m3-final): CompressionBenchmarks row "AES-128-CTR 1 MB: Bytes" 53,727 ns (was 62 µs in the earlier run); RESULTS.md M1 section "What the cores can do" (re-measured 2026-11-21) -->

**Eight multiplications, one reduction.** GHASH multiplies its sum by a secret number *H* after every block, and each
multiplication waits for the last. Written out for eight blocks, the same sum is block 1 times *H*⁸, plus block 2 times
*H*⁷, and so on. With the eight powers computed once, the products are independent. And bringing the result back to 128
bits (the **reduction**) is needed once for the eight and not each time.<!-- src: OPTIMIZATION-old.md same -->

**Two jobs, stitched into one loop.** Encrypting everything first and hashing it afterwards reads the data twice. It
also leaves gaps: even with eight blocks the rounds of AES don't fill the four vector units all the time, since each
round waits for the last. GHASH runs on the same units. So its multiplications for an earlier group are written in
between the rounds of the next, and fill these gaps ([section 7](#independent-chains-chacha20-and-poly1305) has the
idea). It
hashes two groups behind and not one, because the last group's stores are still on their way to the cache.<!-- src: OPTIMIZATION-old.md same -->

**Opening has to be able to go back.** Decrypting works the same way, with one problem. Whether a message is genuine is
known only at its end, and by then the loop has overwritten the ciphertext with text that nobody should use. If the tag
is wrong, `open` encrypts it again with the same counters, so the caller's buffer holds what it held before, and throws.
(While the call runs, the false text may be there, and the documentation says so.) Tests forge messages in every way at
16 lengths and compare the buffer afterwards. One pass saves 11.7–14% of the
instructions against checking first and decrypting second.<!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup" "AES-GCM open in one pass"; AGENTS.md "A stitched decrypt-and-authenticate must restore the buffer on a bad tag" -->

**More multiplications, fewer steps.** `pmull` multiplies 64 bits by 64, so a product of two 128-bit numbers takes four.
**Karatsuba's trick** makes it three, for a few extra XORs, and every textbook takes it. But the core fuses a `pmull`
with an `eor` that follows it and overwrites its result: the two are one step in a vector unit. Four plain products
whose sums are fused need 32 steps for a group of eight blocks, where Karatsuba's three need about 51. **Count the steps
that the core makes, not the multiplications.**

**The order has to be held.** The rounds of AES and the products of GHASH are meant to alternate. The compiler doesn't
know why they do, and its scheduler put each block's ten rounds in a row again. An empty `asm` statement that names the
values as its operands produces no instruction, and the compiler can't move their computation across it. A few of them
keep the order that was written.
<!-- src: CryptoComparison/RESULTS.md "2026-12-23: AES-GCM past the assembly" (products fused with their sums, 32 against about 51 µops; the interleaving kept; powers of H stored times x; two groups behind) -->

The stitched loop takes 37.6 cycles for a group of 128 bytes. Against the two libraries whose loops are assembly, and
CryptoKit, in µs for one message:

<!-- viz: opt-tech-b-crypto-bars -->
| AES-GCM | Bytes | AWS-LC | BoringSSL | CryptoKit |
|---|---|---|---|---|
| AES-128 seal, 16 KB | 1.25 | 1.42 | 1.75 | 3.44 |
| AES-128 seal, 1 MB | 77.1 | 88.7 | 105 | 119 |
| AES-128 open, 16 KB | 1.39 | 1.60 | 1.71 | 3.79 |
| AES-128 open, 1 MB | 89.7 | 99.7 | 109 | 144 |

And the public-key operations of the sections below (same machine, µs):

| Operation | Bytes | AWS-LC | BoringSSL | Apple |
|---|---|---|---|---|
| ECDH P-256 | 23.6 | 23.9 | 26.6 | CryptoKit 81.2 |
| ECDSA sign P-256 (digest) | 7.77 | 13.3 | 11.1 | CryptoKit 87.4 |
| ECDSA sign P-384 (digest) | 17.8 | 51.1 | 19.8 | CryptoKit 234 |
| X25519 shared secret | 15.9 | 14.2 | 22.2 | CryptoKit 24.8 |
| RSA-2048 verify, PKCS #1 v1.5 | 8.60 | 9.36 | 9.40 | Security 15.9 |
| RSA-4096 verify, PKCS #1 v1.5 | 31.9 | 34.0 | 34.6 | Security 57.0 |
<!-- /viz -->
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code", the run's rows (~/Scratch/comparisons-1231.noindex/first/crypto.out, column "time, ns"; the rows of less than 1 MB and the public-key ones run 1,000 operations an iteration); 37.6 cycles: "AES-128-GCM seal 1 MB" 307,967 cycles for 8,192 groups -->

Of everything in that run, the X25519 shared secret is the one operation where another library is ahead by more than 3%.

**Twelve blocks in flight.** In plain counter mode, without GHASH, nothing fills the gaps, so there the loop takes
twelve blocks at a time and not eight. Twelve blocks and the 11 to 15 keys of the rounds have to fit into the 32 vector
registers, or the loop begins to store and reload them. They fit, because there is a loop for each key size, made from
one source with the size as a constant ([section 5](#specialize-on-a-constant-as-a-copy)), and a check of the machine
code says that none of these loops touches the stack. On an M1 Max, where we ran both, twelve take 18% less time than
eight with a 128-bit key (84 to 69 µs for 1 MB) and 25% less with a 256-bit key (120 to 90).<!-- src: CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" ("BytesCrypto's changes" paragraph and the instruction table rows); BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" table row "AES-128-GCM seal 64 B (×16 K) / 1,500 B" -14.3% / -6.2%; Bytes/Sources/BytesCrypto/AESGCM.swift, AES.swift --> On the M3 Ultra, for 1 MB:

| Row | Bytes | CommonCrypto | AWS-LC | BoringSSL |
|---|---|---|---|---|
| AES-128-CTR | 51.7 µs (20.3 GB/s) | 56.4 µs | 62.3 µs | 63.0 µs |
| AES-256-CTR | 71.0 µs (14.8 GB/s) | 71.9 µs | 79.6 µs | 80.1 µs |
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening", the run's rows "AES-128-CTR 1 MB" and "AES-256-CTR 1 MB" -->

Going from eight blocks to twelve promised 1.5 times the speed, and gave less. The rounds aren't the only work for the
vector units: making the counters, the last round, and the final XOR take about 12.5 steps a block. Once the waiting
was gone, these were the limit. **When you remove one limit, know where the next one is**, and count all the work for a
unit, not only the part you are changing.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): CompressionBenchmarks rows "AES-128-GCM seal 1 MB (x1) / 16 KB (x64) / 1 KB (x1024) / 64 B (x16384): Bytes / CryptoKit" 116,095 / 108,991, 126,463 / 150,655, 236,799 / 956,415, 3,837,951 / 12,517,375 ns; earlier: OPTIMIZATION-old.md "AES-GCM and TLS 1.3 in Swift" table (d2-final); the second table: rows "ECDSA verify P-256" 48,671 / 81,279, "ECDH P-256" 50,399 / 81,727, "HPKE open P-256 AES-256-GCM 32 B" 53,183 / 96,895, "RSA verify 2048 SHA-256" 12,335 / 17,759, "PBKDF2-HMAC-SHA1 x1000, 34 bytes" 116,927 / 346,111 ns (sections below) -->

**A key's schedule in vector registers.** Before the first block, AES expands its key into 11 to 15 round keys. Computed
a word at a time in memory, that took 930 cycles for a 256-bit key, three times as long as encrypting a kilobyte with
it. A round key at a time in vector registers (`tbl`, `aese`, two `ext`, and XORs) takes 98. It needed one more empty
`asm`: LLVM takes a shuffle apart when its result is XORed with something, into 40 moves of single bytes, unless the
result is hidden from it first.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31: AES key schedules in vector registers" (930 → 98; taken apart 366); LESSONS.md "Where ours lost on the M3 Ultra, and why", second bullet; "AES-256-CTR 1 KB" 312.6 thousand cycles for 1,000 messages -->


#### SHA-2, HMAC, PBKDF2, HKDF

A **hash** turns any amount of data into 32 or 64 bytes, and it is a chain on purpose: each block is mixed into the
result of the one before, 64 rounds or 80, each needing the last. So there is nothing to run side by side, and the
questions are what one round costs, and what surrounds it.

**When the instruction is the limit.** Processors have instructions that do two or four rounds of SHA at once. SHA-256
of 1 MB takes 336 µs with them, in our library and in every other, because all wait for the same chain of hash
instructions. Ours has fewer instructions around the chain (1.66 M against 1.90 M for the C libraries), and that changes
nothing. SHA-512 is the same story: 0.57 ms, level with CryptoKit. Such a loop is done when nothing but the chain is
left, and that is the moment to stop.<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening", the run's rows "SHA-256 1 MB" and "SHA-512 1 MB" (SHA-512's 3.75 M and 0.569 ms) --><!-- src: Bytes/Benchmarks/RESULTS.md "Crypto cleanup" SHA-512 bullet (the 1.60 ms before); "2026-11-20, M3 Ultra" (baseline m3-final): CompressionBenchmarks rows "SHA-512 1 MB: Bytes" 567,807 ns / 4,009,983 instructions and ": CryptoKit" 574,463 / 4,341,759 -->

**Without the instructions, write the rounds out.** The portable version of SHA-512 is short as a loop over 80 rounds
that asks in each whether the message's own words are used up. Written as five groups of sixteen rounds, with the
sixteen words in local variables, it takes about 2,570 instructions a block and not 4,600. Constants matter as much. The
round constants of SHA-256 as vector literals, and not as an array, are the difference between 2.07 and 5.5 M
instructions for
1 MB.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): CompressionBenchmarks rows "SHA-256 1 MB: Bytes" 396,799 ns / 2,067,455 instructions and ": CryptoKit" 336,639 / 1,955,839 (+5.7%); OPTIMIZATION-old.md "AES-GCM and TLS 1.3" primitives table and text (5.5 → 2.07 M) --> <!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening", the run's rows "SHA-256 1 MB" and "SHA-512 1 MB" (SHA-512's 3.75 M and 0.569 ms) -->

**When the surroundings are the limit.** **PBKDF2** turns a password into a key, and is slow by design: it hashes its
own result again, many thousands of times. Each time it hashes 32 bytes. Called in the usual way, a hash function copies
them into its buffer, appends padding, turns the bytes of each word around, and does all of that in reverse at the end.
But here the next input *is* the last output, and the padding never changes. So the loop keeps everything in the form in
which the instructions use it, as words in registers. That leaves 188 instructions an iteration for SHA-256, and about
170 cycles, which are the chain's own. It is 0.71 of BoringSSL's cycles and a third of CommonCrypto's.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): CryptoComparison/RESULTS.md 2026-12-21 "PBKDF2 word loop and MD5" table (187.7, 199.6 instructions; 197.7 cycles) --> <!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening", the run's row "PBKDF2-HMAC-SHA-256 x1000 32 B": 169,855, BoringSSL 238,591, CommonCrypto 508,700 cycles -->

#### Elliptic curves: P-256 and P-384

An operation on an **elliptic curve** multiplies a point by a number of 256 or 384 bits. That is done like raising to a
power: double the point, add, double, add, a few hundred times, and each of these steps is about a dozen multiplications
of numbers too large for a register. So there are two ways to be fast: cheaper multiplications, and fewer of them.

All of ours are Swift, the multiplications included, and the compiler can be made to use the processor's carry flag as
assembly does. The table has times in µs against AWS-LC and BoringSSL, whose arithmetic is assembly, and CryptoKit. Look
at signing, where the distance is largest:

| Row | Bytes | AWS-LC | BoringSSL | CryptoKit |
|---|---|---|---|---|
| P-256 ECDH | 23.6 | 23.9 | 26.6 | 81.2 |
| P-256 sign | 7.77 | 13.3 | 11.1 | 87.4 |
| P-256 verify | 27.3 | 28.4 | 28.0 | 82.6 |
| P-384 ECDH | 65.4 | 82.3 | 82.2 | 224 |
| P-384 sign | 17.8 | 51.1 | 19.8 | 234 |
| P-384 verify | 74.5 | 117 | 94.6 | 231 |
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening", the run's rows "P-256 …" and "P-384 …" (digests; 1,000 operations an iteration) -->

What makes the difference is not the multiplication, which all of them have at about the machine's speed, but how few of
them an operation needs. Signing multiplies a point that never changes (the curve's **generator**), so a table of its
multiples, made once, replaces most of the doublings (a **comb**). An operation also divides once, which is done by
raising to a power, 450 multiplications for P-384, or in many small steps of Euclid's algorithm, which is what ours
does, in a form that takes the same time for every number. And each curve's prime has a pattern that makes the reduction
after a multiplication cheap.
<!-- src: CryptoComparison/RESULTS.md "2026-12-31: the curves against AWS-LC"; Bytes/Benchmarks/RESULTS-ecc.md "2026-12-31: every curve's inversion, P-256's reduction, and a comb for Ed25519"; "P-384's own field, and a signed comb for every NIST curve (2026-12-28)" -->

Four lessons are about fast code in general:<!-- src: Bytes/Benchmarks/RESULTS-ecc.md "Optimization log" -->

- **Spend the secret's price only on secrets.** Code that must take the same time for every key can't skip a step. To
  read an entry of a table it has to read all of them and keep one. Checking a signature involves nothing secret, so
  there the usual shortcuts are allowed: together they took a P-256 verification from 1,422 K to 825 K
  instructions.<!-- src: Bytes/Benchmarks/RESULTS-ecc.md "Constant time"; CRYPTO-OPTIMIZATION §4; Bytes/Sources/BytesCrypto/ECCurve.swift header -->
- **Write out short loops over large numbers.** A 384-bit number is six words. The compiler left the loop over six words
  a loop, and so the sum lived in memory. Calling the loop's body six times by hand keeps it in registers: 3–4% fewer
  instructions, and 13–15% less time.<!-- src: Bytes/Benchmarks/RESULTS-ecc.md same -->
- **Measure the whole operation.** One way to write the multiplication took it from 284 to 185 instructions on its own,
  and made the operations on points 10–16% *slower*. There it is compiled into a larger function and competes for
  registers.<!-- src: Bytes/Benchmarks/RESULTS-ecc.md same -->
- **Constant time has to be checked in the machine code.** A faster way to subtract, with 15–17% fewer instructions for
  every P-384 operation, looked as free of branches as the old one. In one place only the final borrow was used. There
  the compiler recognized a comparison, and compiled it as one that stops at the first word that differs, which depends
  on a secret. No test fails for that. A check that reads the compiled function and allows no conditional branch in it
  does.<!-- src: LESSONS.md "A benchmark pass on the M3 Ultra" "Constant time"; codegen gate nobranch row; GuardPageTests --><!-- src: Bytes/Benchmarks/RESULTS.md 2026-12-05 table row "ECDSA sign P-256, RFC 6979 from a SHA-256 digest" -->

#### RSA verification, X.509, scrypt

Three pieces of a TLS connection or a password check, each with a different limit:

**RSA verification is bound by the multipliers.** It multiplies numbers of 2,048 or 4,096 bits with each other, 32 or 64
words each, so every word of one meets every word of the other. The core has two units that multiply. What can be saved
is everything around them: ours works on blocks of four words, so that the additions of a row run as one chain with the
carry in the processor's flag. That reaches about one cycle a product, and takes 0.95 of the cycles of BoringSSL's
assembly.<!-- src: CryptoComparison/RESULTS.md 2026-12-21 RSA section, per-verify table and quiet table -->

**Parsing a certificate is bound by how often you look at it.** A certificate (**X.509**) is a tree of nested fields. It
is natural to check the whole tree first and then take the fields out, and to compare each extension with all earlier
ones by parsing them again. Ours checks the tree as it reads it, so only the parts that nobody reads get a pass of their
own, and it remembers where the earlier extensions are. That takes 42% off. It allocates nothing, where Apple's
Security framework allocates 11 times.<!-- src: Bytes/Benchmarks/RESULTS.md 2026-11-20 X.509 rows; RESULTS-scrypt-x509.md "Parsing, per certificate" -->

**scrypt is bound by memory, as it was meant to be.** It makes a key from a password, like PBKDF2, and fills a large
table on the way so that special hardware can't do it cheaply. Then it reads the table at places that each depend on the
step before. No processor can fetch those ahead. Our time for one step grows from 29 ns to 35 or 36 when the table no
longer fits in the caches, and no better code would change that.<!-- src: Bytes/Benchmarks/RESULTS-scrypt-x509.md "Against OpenSSL"; CryptoComparison/RESULTS.md 2026-12-05 -->

| Row | Bytes | Reference |
|---|---|---|
| RSA verify, 2048-bit | 8.60 µs | AWS-LC 9.36 µs, BoringSSL 9.40 |
| RSA verify, 4096-bit | 31.9 µs | AWS-LC 34.0 µs, BoringSSL 34.6 |
| X.509 parse, 583-byte certificate | 0.37 µs, 8.7 K instructions, 0 mallocs | Security 1.49 µs, 35 K, 11 mallocs |
| scrypt, N = 2¹⁴, r = 8 | 14.4 ms | swift-crypto 14.7 ms, BoringSSL 15.0 |
<!-- src: CryptoComparison/RESULTS.md "2026-12-31, evening", the run's rows "RSA-2048 / 4096 verify PKCS #1 v1.5 SHA-256", "X.509 parse G3 (P-384)" (8,675 and 34,669 thousand instructions for 1,000), "scrypt N=2^14 r=8 p=1" (14,442 / 14,713 / 14,950 µs); Security's 11 mallocs from Bytes/Benchmarks/RESULTS-scrypt-x509.md -->

#### TLS 1.3

TLS cuts a connection's data into **records** of at most 16 KB and seals each with the cipher that both sides agreed on.
BytesCrypto has the keys and the records of TLS 1.3. Each record gets a number, and the cipher needs a different one for
each: the same number twice under one key can give the plaintext away. That makes `reset()`, which everywhere else in
this library means "begin again", dangerous here, and a sealer's `reset()` keeps counting. Once their numbers are fixed,
records have nothing to do with each other, which the [next section](#tls-records-sealed-in-parallel) uses.<!-- src: OPTIMIZATION-old.md "AES-GCM and TLS 1.3 in Swift" and "Pipelines"; AGENTS.md "Nonce reuse hides in reset()" -->

**A large enum is copied to ask it something.** Which cipher a connection uses is known only at run time, and an enum
with a payload for each is the natural way to store it. With its tables it has 560 bytes. Calling a method on the
payload copied the enum, then the payload, and then passed a third copy: three times 560 bytes for each record, and
nothing in
the source shows it. Two optionals, of which one is set, are reached where they are. One copy is left.<!-- src: Bytes/Sources/BytesCrypto/AEAD.swift `KeyedAEAD` doc comment; CryptoComparison/RESULTS.md "2026-12-05: the M3 Ultra benchmark pass" ("TLS record protection's AEAD reached in place (it was copied, 560 bytes, three times a record)") -->

### 10. Parallelism

#### Chunks pulled from a queue, not rounds

Twenty-four cores are an invitation to cut the work into 24 pieces. The pieces never take equally long, some cores are
slower than others, and the results usually have to come out in order, so a fast core ends up waiting for a slow one.
How the work is handed out decides how much of the machine is used.

Compressing a large file is a good example. `ParallelDeflateEncoder` and `ParallelBrotliEncoder` cut it into chunks of
256 KB and compress them on several **lanes** (a lane is a thread with an encoder and a buffer of its own). The obvious
design runs in **rounds**: every lane takes one chunk, all wait for the slowest, one thread copies the results out in
order, and the next round begins. The waiting is easy to see. Starting is the other half of the cost: to begin a round,
24 sleeping threads have to be woken, on cores that have lowered their clocks, and the last one starts 124–722 µs after
the first. A queue from which each lane takes its next chunk has neither problem.<!-- src: Bytes/Benchmarks/RESULTS.md "Parallel compression: a chunk scheduler instead of rounds" -->

```mermaid
flowchart LR
    A["input cut into chunks"] --> B["worker: atomic fetch-add takes the next chunk index"]
    B --> C["compress into the worker's staging buffer"]
    C --> D["swap the staging buffer with the chunk's slot"]
    D --> E{"is this the next chunk in order?"}
    E -->|yes| F["copy to the output under a Mutex, combine the checksum"]
    E -->|no| G["leave it in the slot"]
    F --> B
    G --> B
```

The threads start once for the whole file. Each adds one to a shared counter, which gives it the number of its next
chunk, compresses that chunk into its own buffer, and leaves the buffer in the chunk's **slot**, taking the slot's empty
one in exchange, so nothing is copied. The results still have to go out in order. Whoever finishes the chunk that is
next in line copies it to the output, and any finished ones after it. There are about half as many slots again as lanes,
so a
slow chunk holds nobody up until the others are that far ahead. The output is the same whoever took which chunk.<!-- src: Bytes/Benchmarks/RESULTS.md same; Bytes/Sources/BytesCompression/ParallelScheduler.swift -->

**Waiting: go to sleep at once.** A lane that is ahead of all slots has to wait for the slow one. Should it try again a
few times before it sleeps, since waking up is slow? We tried that. Sixteen attempts before sleeping made 1.6 to 4 times
as many system calls, for the same processor time and no gain in speed. Such waits are rare, and when they come they are
long. Sleeping right needs care, though. Three mistakes are easy to make, and each costs a hang or a slowdown:

- **Two waiters on one semaphore.** The lanes that wait for the same slot in different turns can take each other's
  signal. Then the one that could go on sleeps, and the other is awake for nothing. Each lane has a semaphore of its
  own.
- **Waking everybody.** With every result all sleepers were woken to look whether it was theirs, and the system calls of
  a run with 24 lanes tripled (52 to 160). Wake the one that waits for this chunk.
- **Taking work and then dropping it.** A lane that takes a number and then notices that it should stop leaves a hole,
  and whoever waits for that chunk waits for ever. Ask first, then take.

The first of these showed only when a test delayed threads on purpose between two steps. Since then about 17,000 runs
with such delays have been clean.<!-- src: BytesCompression/Sources/BytesCompression/ParallelScheduler.swift (park at once; slot wait comment); LESSONS.md "Parking workers" (52 → 160; lost wake-up; stop check); BytesCompression/RESULTS.md 2026-12-05 "System calls" (~17,000 stress runs, TSan) -->

What the queue gains depends on how many rounds it replaces. Compare the three files (gzip with 24 lanes, times in
µs):<!-- src: Bytes/Benchmarks/RESULTS.md same table -->

| Input (chunks for 24 lanes) | Level 1, rounds | Level 1, queue | Level 6, rounds | Level 6, queue |
|---|---|---|---|---|
| samba 20.6 MB (96, 4 rounds) | 5,198 | 3,090 (−41%) | 9,202 | 7,197 (−22%) |
| dickens 9.7 MB (48, 2 rounds) | 2,859 | 2,229 (−22%) | 6,458 | 5,929 (−8%) |
| xml 5.1 MB (24, 1 round) | 972 | 941 | 2,255 | 2,288 |
<!-- src: Bytes/Benchmarks/RESULTS.md same table (µs) -->

<!-- viz: opt-tech-b-chunk-queue -->
A schematic of why (the chunk costs are made up, in arbitrary units: 3, 5, 2, 4, 3, 6, 2, 4). In rounds, three lanes
take chunks 0 to 2, wait for the slowest (5 units), one thread copies the round's output (1 unit), and the next round
starts: 18 units for eight chunks. From a queue, a lane that finishes takes the next index and nothing waits for a
round: 11 units (the queue case is drawn without an output copy). The figure moves each chunk through a lane for its
cost.
<!-- /viz -->

With one round there is nothing to gain, with two 8–22%, with four 22–41%. Against one core, 24 lanes are 14 to 19 times
as
fast for DEFLATE and 15 to 17 times for Brotli.<!-- src: Bytes/Benchmarks/RESULTS.md same --> What else decides the speed:

**How large is a piece?** Large chunks compress better, and small ones finish together. With one chunk a lane, the last
lane decides. With four, a lane that is behind takes one chunk less: dickens at level 6 takes 5.5 ms on 32 lanes, and
6.5 with one chunk for each, and the output grows by at most 0.1%. There is a floor. Chunks of 40 KB cost 28% more
instructions than larger ones, so none is under 64 KB.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, parallel DEFLATE"; Tools/probes/results/M3-Ultra-2026-11-29/lanes.tsv --> <!-- src: Tools/probes/results/M3-Ultra-2026-12-30/lanes.tsv -->

**What does a piece need from the others?** A chunk in the middle of a file can use matches into the text before it, if
its lane first puts that text into its search table. That costs about as much per byte as compressing does at the lowest
level. With 256 KB of history in front of a chunk of 32 KB, a lane spent twice as long on the history as on its chunk.
Now the history is at most as long as the chunk. For medium inputs that is 22–26% fewer instructions, for 1–2% more
output.<!-- src: BytesCompression/Sources/BytesCompression/ParallelBrotli.swift (`historySize` and the Job's doc comment: twice the chunk's own work; 22–26% fewer instructions for 1–2% more output); BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" table rows "Parallel Brotli q1/q5 dickens, q1 Main.js, q1/q5 samba, 24 lanes" -->

**How does it stop?** A cancelled task sets a flag, and lanes look at it before they take a chunk. What is under way is
finished, and then the call throws `CancellableError.cancelled`.<!-- src: Bytes/Benchmarks/RESULTS.md "Cleanup and improvements" "Cancellation for the async parallel codecs"; Bytes/Benchmarks/RESULTS.md "2026-11-25: Growing `ByteBuffer`, checked `RawStorage`, text helpers, `CancellableError`" ("`BytesError.cancelled` is gone: `CancellableError<Failure>` (`.cancelled`, `.failed(Failure)`) is what the parallel codecs' async forms throw"); Bytes/Sources/Bytes/BytesReader.swift `CancellableError` -->

#### Parallel inflate: speculate, then prove

A DEFLATE stream has no index, and a block can copy from anywhere in the 32 KB before it, so a decoder that starts in
the middle neither knows where a block begins nor has the bytes that its matches copy. Some streams make it easy. A
**sync flush** (an empty stored block: bytes `00 00 FF FF`, which ends every chunk of `ParallelDeflateEncoder`) leaves
the stream between blocks on a byte boundary, and if no later match reaches back across it, what follows decodes on its
own. This part is about those; [the next](#any-deflate-stream-on-several-cores-decode-first-mend-later) about all the
others.

There is a catch: the bytes `00 00 FF FF` may also occur by chance inside compressed data. `ParallelDeflateDecoder`
therefore **speculates**. It takes every such place for a split, decodes from there, and believes the result only when
it is proven right. Four steps:

1. **Cut.** The input is cut into windows, about four for each lane. Whoever takes a window looks for the first `00 00
   FF FF` in it after which a block could begin. Most false ones fail DEFLATE's own rules for a block's header.
2. **Decode.** The lane decodes from that place to the next lane's. If it arrives there in the middle of a block, then
   that split was false, and it goes on to the one after.
3. **Join, in order.** A piece is accepted only if the piece before it ended exactly where this one starts, between two
   blocks, and if none of its matches reached back before its start.
4. **Repair.** A piece that fails is decoded again, at its place in the output, where the real history now stands before
   it. So a wrong guess costs its own piece and not the whole file.

Only the decision is made in order. Once a piece is accepted, its place in the output is known, and its lane copies it
there while the others do the same with theirs. With a single thread for the copying, the last pieces waited for it: 90
µs of a call of 1.05 ms. The checksum is computed for each piece and then combined, which CRC-32 and Adler-32
allow.<!-- src: BytesCompression/Sources/BytesCompression/ParallelInflate.swift `InflateDelivery` doc comment (the 90 µs of 1.05 ms at 24 lanes) and `uninitialized(count:)`; BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" rows "Parallel inflate samba (20.6 MB), 32 lanes" (0% instructions, −9% time interleaved) and "Parallel inflate, other rows" (within ±3%) -->

<!-- viz: opt-tech-b-inflate-speculation -->
```mermaid
flowchart LR
    A["cut into windows"] --> B["each lane finds its split point"]
    B --> C["decode the segment from nothing"]
    C --> D{"ended between blocks?"}
    D -->|no| E["decode on past the split"]
    E --> F["join in order"]
    D -->|yes| F
    F --> G{"previous segment ended exactly at the start, and nothing threw?"}
    G -->|yes| H["accept, copy to the output"]
    G -->|no| I["decode again in place, with the real history"]
    I --> H
```

<!-- web -->The figure follows six windows on three lanes,<!-- /web --><!-- book: Take six windows on three lanes, --> with the false split at window 3: segments 0, 1, and 2 are accepted as
they finish, segment 3 is rejected and decoded again in place, and segments 4 and 5, which finish meanwhile, wait at the
join until the redo is accepted, because the join accepts segments only in order.
<!-- /viz -->

This works for files from our own parallel encoder, from `pigz -i`, and from zlib with full flushes.<!-- src: Bytes/Sources/BytesCompression/ParallelInflate.swift doc comment; Bytes/Benchmarks/RESULTS.md "2026-11-20, parallel DEFLATE: no fallback at any lane count; joins overlap decoding" (decodes on past a false split; decoded again in place; header rules; workers copy; each worker finds its split points) -->

**Why the repair matters.** The simpler design gives up when one piece fails, and decodes the whole stream on one core.
With that, one file took 4 ms with most numbers of lanes, and 56 ms with 11, 22, 25, and 28 to 32. It contains one false
`00 00 FF FF`, and with those numbers the cuts happen to fall just before it. A program that is fast nearly always and
fourteen times slower now and then is hard to live with, and a benchmark that tries one setting doesn't notice. With the
repair, every number of lanes from 1 to 32 decodes in parallel. The chart has that file (47.8 ms on one core, 2.5 on 32
lanes, 19 times as fast), the encoder, and the sealing of TLS records from the section after next:<!-- src: Tools/probes/results/M3-Ultra-2026-11-29/segments.tsv and lanes.tsv; Bytes/Benchmarks/RESULTS.md "2026-11-20, parallel DEFLATE" (the cliff) and "2026-11-20, M3 Ultra" rows "Parallel inflate"; RESULTS.md "Cleanup and improvements (2026-11-19)" (1.4–1.6%) --> <!-- src: Tools/probes/results/M3-Ultra-2026-12-30/segments.tsv (mozilla level 1, 4 segments a lane) and lanes.tsv (decode rows) -->

<!-- viz: opt-tech-b-parallel-bars -->
| Lanes | 1 | 8 | 11 | 16 | 22 | 24 | 25 | 28 | 32 |
|---|---|---|---|---|---|---|---|---|---|
| Parallel inflate, mozilla level 1 (ms) | 47.8 | 6.9 | 5.5 | 3.8 | 3.0 | 2.6 | 2.7 | 2.5 | 2.5 |
| Parallel DEFLATE level 6, dickens (ms) | 123.3 | 17.5 | | 9.3 | | 6.4 | 6.9 | 6.3 | 5.7 |
| Parallel DEFLATE level 1, mozilla (ms) | 185.7 | 25.2 | | 13.0 | | 8.9 | 8.9 | 8.4 | 8.0 |

| TLS sealing, 4 MB per call | 1 lane | 4 lanes | 8 lanes |
|---|---|---|---|
| AES-128-GCM | 6.6 GB/s | 21.8 GB/s | 36.8 GB/s |
| ChaCha20-Poly1305 | 2.3 GB/s | 7.8 GB/s | 14.5 GB/s |
<!-- /viz -->
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/segments.tsv (mozilla level 1, decode) and lanes.tsv (encode); TLS: BytesCompression baseline `round-after` (M3 Ultra, quiet machine, 2026-12-11), rows "TLS seal 4 MB …" 634.9 / 192.1 / 114.0 and 1,841 / 535.6 / 288.8 µs for 4,194,304 bytes: before AES-GCM's loop of 2026-12-23; no newer run with lanes on a quiet machine -->

Up to the 24 performance cores both directions scale almost with the number of lanes. The 8 efficiency cores add about
a tenth more.

#### Any DEFLATE stream on several cores: decode first, mend later

Most `.gz` and `.zip` files have no flushes in them. They are one stream from a single thread, and until something says
where its blocks begin, only its first byte is a place to start. `ParallelInflater` decodes them on several cores all
the same, with two ideas.

**Find a beginning by trying.** The input is cut into windows of 128 KB. In each, a thread looks for a bit position
where a block could begin: a header that DEFLATE's rules allow, whose code lengths form a complete code. Random bits
rarely pass. From there it decodes. Whether that place was really the start of a block is not for the guesser to say.
The piece *before* it knows, by ending exactly there. So only the chain of pieces that starts with the stream's first
block is believed, and a wrong guess costs time and never a wrong byte.

**Decode without the history, then mend.** A piece that starts in the middle lacks the 32 KB before it, and its first
matches copy from there. Put zeros in that place and decode anyway: every literal comes out right, and every copy of
unknown bytes comes out wrong. The decoder writes down each match as it goes. Once the piece before is finished, the
true 32 KB are known, and the noted matches are made again in order, which puts every byte right. Copying is the cheap
part of decoding, a tenth to a half of it, so doing it twice still leaves most of the work to other cores.

Mending runs in order, one piece after another, and that sets the limit: a stream is as fast as the one task that joins
its parts. On 212 MB in one `.gz` file, `unwrap test` takes 0.078 s with four tasks, 0.071 with five, and 0.070 with six
to ten, so it uses five, on 32 cores too. Extracting that file takes 0.067 s, against 0.19 on one core with libdeflate
and 0.091 for rapidgzip, a program for this one job that uses every core.
<!-- src: BytesCompression/Sources/BytesCompression/ParallelInflater.swift doc comment ("How it works"); LESSONS.md "One DEFLATE stream on several cores (2026-12-29)", first and second bullets; BytesCompression/RESULTS.md "2026-12-30: how many tasks one stream is worth on 32 cores"; Unwrap/COMPARISONS.md "2026-12-31", row "one file, gz" (0.067, rapidgzip 0.091, libdeflate 0.188) -->

#### Static splits and efficiency cores

Apple silicon mixes performance cores and efficiency cores, and the slower ones take several times as long for the same
chunk. Do they help at all? That depends on how the work is handed out, and a machine with few cores shows it best, here
an M1 Max with 8 performance and 2 efficiency cores.<!-- src: Bytes/Benchmarks/RESULTS.md "Parallel lanes: the efficiency cores help both codecs now" -->

Give each lane an equal share, and a share lands on an efficiency core, and everybody waits for it at the end. Decoding
with 9 lanes was 20% *slower* than with 8 on dickens, and 35% slower on mozilla. Cut the same work into four pieces for
each lane, taken from a queue, and a slow core holds up one small piece: with 10 lanes it was 7–12% faster than with 8.
The encoder, which has always used a queue, gains 3–9%.

So "as many lanes as performance cores" is right for work that is divided once, and a queue can use every core. On the
M3 Ultra, 32 lanes take 10–18% less time than 24 in seven of eight cases (encoding mozilla at level 6: 20.7 ms and
17.8),
so that is what the parallel encoder and decoder recommend.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, parallel DEFLATE" (lanes = every core); segments.tsv and lanes.tsv --> <!-- src: Tools/probes/results/M3-Ultra-2026-12-30/lanes.tsv -->

It is not a rule for everything. Reading lines of JSON into Swift values on all 32 cores is 30% *slower* than on the 24
performance cores, for 1.7 times the processor time, most likely because of the memory of the values, whose pages the
kernel hands out. **Efficiency cores help where the work is arithmetic and hurt where it allocates**, so measure
both widths.
<!-- src: LESSONS.md "Sizes chosen on 10 cores, measured on 32 (2026-12-30; Apple M3 Ultra)", bullets 1 and 4; Bytes/Benchmarks/RESULTS.md "2026-12-30: how many cores read JSON" -->

#### TLS records sealed in parallel

TLS seals its records (pieces of up to 16 KB) one after another, each with the next number. That looks like a chain, and
isn't one: a record needs its *number*, not the record before. So once the numbers are fixed, records can be sealed in
any order. And since full records all have the same size, each one's place in the output is known before any is sealed.
Every lane writes directly into the places of its own records. Nothing is copied or reordered, and the bytes are the
same as with one lane:<!-- src: OPTIMIZATION-old.md "Sealing records in parallel" -->

```swift
// Lanes share raw pointers to the input and output in an `@unchecked Sendable` wrapper. Safe: each lane touches
// only its own records' ranges, disjoint and inside bounds checked before, and `concurrentPerform` returns only
// when every lane is done, inside the closures that lend the pointers.
DispatchQueue.concurrentPerform(iterations: min(lanes, count)) { lane in
    var record = lane
    while record < count {
        var protection = template
        protection.sequence &+= UInt64(record)
        // … seal record `record` from `source + record * content` into `target + record * size`
        record &+= lanes
    }
}
```
<!-- src: OPTIMIZATION-old.md "Sealing records in parallel" -->

How far that carries depends on how much of the work is sealing. Here it is all of it, 4 MB for each call. Read the
table for how the rate grows with the lanes: it was measured with a slower AES-GCM loop than [section 9](#aes-gcm)'s, so
one lane does more today.

| Sealing 4 MB per call (medians) | 1 lane | 4 lanes | 8 lanes |
|---|---|---|---|
| AES-128-GCM | 6.6 GB/s | 21.8 GB/s (3.3x) | 36.8 GB/s (5.6x) |
| ChaCha20-Poly1305 | 2.3 GB/s | 7.8 GB/s (3.4x) | 14.5 GB/s (6.4x) |
<!-- src: BytesCompression baseline `round-after` (M3 Ultra, quiet machine, 2026-12-11), rows "TLS seal 4 MB …"; before AES-GCM's loop of 2026-12-23 -->

In a whole program it carries less far. Over a local connection, with a receiver that opens the records, four lanes took
ChaCha20-Poly1305 from 1.35–1.54 to 1.77–1.87 GB/s, and eight added nothing. The receiver had become the limit. It opens
one record after another, and for it the trick is harder: how much text a record holds, and so where the next one's
begins,
is known only after decrypting it. **Parallelism helps the slowest stage, and then the next one is the slowest.**<!-- src: OPTIMIZATION-old.md same; AGENTS.md "Records are independent once their sequence numbers are fixed" (1.35–1.54 to 1.77–1.87 GB/s) -->

#### Multi-unit streams: decode whole units into slots, hand them out in order

Parallel inflate has to guess where a stream can be split. Many compressed files say so themselves. An `.xz` file that
was written by several threads is a row of blocks with an index at its end, `pzstd` writes a row of Zstandard **frames**
(complete small files, one after another), and `bzip2` always writes blocks that can be decoded alone. Call such a piece
a **unit**. Decoding several units at once is easy. Handing their bytes on in the right order, with bounded memory and
without anybody waiting for no reason, is the work.

`ParallelStreamSource`, in our module for compression with tasks, does it in three parts, as the figure shows. One task
finds the units. Several decode them, each into a **slot**, a buffer for one whole unit. And one hands the slots'
contents out in order. Whoever reads from it can't tell the difference from a decoder on one core, errors
included.<!-- src: BytesCompression/RESULTS.md "2026-11-27: multi-unit streams decoded in parallel (`ParallelStreamSource`…)" first paragraph; BytesCompression/Sources/BytesCompressionAsync/ParallelStreamSource.swift header comment and doc comment -->

<!-- viz: opt-tech-b-stream-source -->
```mermaid
flowchart LR
    A["producer: finds the units, queues them in order"] --> B["jobs queue"]
    B --> C["decoder: takes a free slot, then the next unit"]
    C --> D["decode the whole unit into the slot"]
    D --> E["publish in a ring: unit i at i % slots"]
    E --> F["emitter: takes units in order, checks them"]
    F --> G["copy into pool buffers (xz, Zstandard: the decoders), queue full ones"]
    G --> H["consumer: a writer, a walker"]
```

<!-- web -->The figure runs this on made-up unit costs, three decoders and four slots:<!-- /web --><!-- book: With three decoders and four slots: --> a unit that finishes early waits in its ring
place until the units before it are out, and a decoder that finds every slot held waits for one to be released.
<!-- /viz -->
<!-- src: BytesCompression/Sources/BytesCompressionAsync/ParallelStreamSource.swift header comment ("The tasks (one discarding task group in `run()`)": a producer, decoders, the emitter) -->

The units have to be found without decoding them, or one core would do the work before the others begin. Each format
offers something else for that, and the less it offers, the more has to be checked:

| Format | Unit | How units are found | When one is believed |
|---|---|---|---|
| xz | block | the index at the file's end | its sizes agree with the index, and its checksum is right |
| Zstandard | frame | from header to header, without decoding what is between | it decodes whole |
| bzip2 | block | a search for the 48 bits that begin a block, at every bit of the file | the block before it ended exactly there, and its checksum is right |
<!-- src: BytesCompression/Sources/BytesCompressionAsync/ParallelStreamSource.swift doc comment "The units, and how each is found"; BytesCompression/RESULTS.md 2026-11-27 first paragraph; BytesCompression/Sources/BytesCompression/BZip2Blocks.swift `BZip2BlockScan` (16 bytes at a time tested for the 8 shifts' pairs) -->

Anything irregular is decoded in order, on one task. Five things that we learned apply to any such pipeline:

- **Take the buffer first, then the work.** The reader waits for one particular unit. If a decoder claims that unit and
  then finds no free slot, because later units hold them all, nothing moves again. In the order *slot, then the next
  unit*, whoever holds a number also has room for it, and the unit that everybody waits for always gets done.
- **The stage in order should do as little as possible.** At first one task copied every unit out, and with 32 decoders
  that was the limit: 0.65 of 1.1 ms for 32 MiB. Now the decoders copy. A unit's place in the output is known as soon as
  all units before it are decoded, and from then on anybody can copy it there.
- **Measure what removing a stage would save, before you remove it.** We had hoped for 40% from that and got 21%. A
  version that copied nothing at all, and was of no use to anybody, would have told us: it was only 30% faster.<!-- src: BytesCompression/Sources/BytesCompressionAsync/ParallelStreamSource.swift header comment ("Copying in the decoders" — 0.65 of 1.1 ms; offsets, frontier, `assigned`, block order, `remaining`, the token and its re-check); LESSONS.md "Copying out in parallel" (−20%, not −40%; copying nothing −30%; the stranded block); BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" row "Stream source zstd 32 MiB, parallel" (−21% time interleaved) -->
- **Limit what a guess may cost.** A file can be made so that the 48 bits of bzip2 occur everywhere. Every false place
  is decoded for nothing, so such work is limited to a quarter of the file's size, and the rest is decoded in order.
- **A fallback hides bugs.** Once we broke the search on purpose, so that it missed blocks at certain places. All tests
  passed, as the missed blocks were decoded in order, slowly and correctly. The tests now count how often the fallback
  ran, and expect zero.<!-- src: LESSONS.md "Decoding multi-unit streams in parallel (2026-11-27)" bullets 1 to 5, 9, 10, 11; BytesCompression/RESULTS.md "Review fixes (baselines `step6-zstd-window-old` → `step6-zstd-window-new`)" -->

What it gains shows best beside what it costs. In each row, compare the instructions (the work) and the time:

| Stream, 8 and 32 MiB | Instructions, in order → parallel | Time, in order → parallel |
|---|---|---|
| `.xz` | 637 → 637 M / 2,594 → 2,592 M | 52 → 4.2 ms / 207 → 10.4 ms |
| Zstandard | 34.7 → 35.2 M / 142 → 143 M | 2.4 → 0.36 ms / 9.0 → 1.1 ms |
| bzip2 | 489 → 502 M / 1,988 → 2,038 M | 22 → 4.8 ms / 89 → 7.7 ms |
<!-- src: BytesCompression baselines `r3a-after` (xz, bzip2) and `r3a-after-quiet` (Zstandard), M3 Ultra, 2026-12-21, rows "Stream source … in order / parallel"; RESULTS.md "2026-12-21: #4 second pass, decoders started as units arrive" -->

The instructions are about the same: parallelism moves work and doesn't remove it. bzip2's row pays a little for the
search through the file.
<!-- src: BytesCompression/RESULTS.md 2026-12-05 row "Stream source zstd 32 MiB, parallel" -->

End to end, for one file of 212 MB (the Silesia corpus) in each format, output written to disk, in seconds:

| Input | `unwrap` | One decoder | The fastest others |
|---|---|---|---|
| `.gz`, one stream | 0.067 | 0.165 | rapidgzip 0.091, libdeflate 0.188, gzip 0.229 |
| `.bz2`, one stream | 0.062 | 0.736 | lbzip2 0.143, 7-Zip 1.67, bzip2 3.38 |
| `.xz`, in blocks | 0.217 | 1.079 | 7-Zip 0.230, xz 0.393 |
| `.zst`, in frames | 0.046 | 0.131 | pzstd 0.051, zstd 0.151 |
| `.lz`, in members | 0.168 | 1.075 | plzip 0.360 |
| `.lz4`, linked blocks | 0.048 | 0.073 | lz4 0.045 |
<!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0, against 1.5.0 and every other tool", second table, rows "one file, gz / bz2 / xz / zst in frames (pzstd) / lz / lz4" -->

A file that `bzip2` writes is one stream with no index, and `bzip2` itself decodes it on one core. A scan for the 48-bit
magic finds the blocks without one, so they decode at once. The `.lz4` row is the opposite case: its blocks are
**linked**, each may copy from the one before, and nothing but splitting the *kinds* of work helps. One task reads, one
decodes straight into the buffers that the writer takes, and one computes the checksum, as `lz4` does too.

A limit on memory can undo all of this. Blocks of 192 MB, which `xz -9` makes, need a slot each: ten of them in a 2 GB
file are more than the 2 GB that the decoders may hold, so eight run and then two, and 7-Zip, which allows itself more,
is ahead there (1.6 s against 2.3).
<!-- src: BytesCompression/RESULTS.md "2026-12-31: linked `.lz4` files on three tasks…" and "2026-12-31, evening: `.xz` files in blocks of 192 MiB"; Unwrap/COMPARISONS.md row "one 2 GB file, xz -9" -->

#### How many decoders: ask what takes the output

How many decoders should run on a machine with 32 cores? "32" is wrong as soon as somebody takes the output in order.
One file is written by one thread at a time, at about 8.5 GB/s. If a decoder makes 2 GB/s, then five of them keep the
writer busy, and the other 27 fill memory and wait. **Decoders help until together they outrun whatever takes their
output.**

So the number is a calculation: the writer's rate divided by a decoder's, and some more for safety. Code that needs it
asks `SystemResources`, which knows the machine's cores and memory, and how fast the disk was so far. Each format says
how fast its decoder is and where the bytes go. To memory, which is how an archive is tested, every core is used. For
one file it is a fifth more than the calculation says, and for a tree of small files twice as many, since their work
comes in bursts. In practice throughput stops rising at 4 to 8 decoders for one file. Limiting them made a `.zst` of
1,060 MB
no slower (149 ms, and 156 with more), and its peak memory fell from 290 to 111 MB.<!-- src: Bytes/Sources/BytesAsync/DecodingResources.swift and SystemResources.swift; NativeArchives/RESULTS.md decoder widths table (M3 Ultra, idle) -->

```swift
// A format asks with its own decoding rate and output: the caller only describes the machine.
let decoders = SystemResources.current.decoders(decodingAt: 2.0e9, into: .oneFile)
```

#### Claims, one closure, and the pieces shared by the formats

Every archive format needs the same few loops over tasks, and each of these loops has its own way to hang or to waste
memory. So they are written once, in modules that all formats share. What each has to get right is worth knowing if you
write one yourself:

- **A loop over items on several tasks** (`forEachClaimed`). Each task takes the next number from a shared counter. The
  trap is cancellation. It is tempting to stop taking numbers, but somebody may already be waiting for an item that
  hasn't been started, and would wait for ever. So the loop goes on through all items, and each fails at once and says
  so.
- **The closure that the tasks run.** Written inside `addTask { … }`, it is allocated anew for each task. Made once
  before the loop, it is shared, and each task takes its number from a counter.
- **One compressed stream with many files in it** (a **solid** archive, `SolidStreamTable`). One task has to decode it
  from front to back, while others write the files that are already there. The table says which bytes belong to which
  file, holds a limited number of buffers, and gives one back when the last file in it is written.
- **One compressed file by itself** (`PayloadPump`). It is decoded in pieces of at most 8 MiB, whatever size the archive
  claims, and from 4 MiB on a second task decodes while the first writes.<!-- src: Bytes/Sources/BytesAsync/WorkerLoops.swift, SolidStreamTable.swift; Disk PayloadPump.swift; BytesAsync docs on ChildTaskBody; LESSONS.md task allocations -->

#### Other parallelism

Some algorithms are made for several cores. scrypt has a parameter for how many independent parts a password is mixed
in,
and with four of them, four lanes take 17 ms and one takes 58.<!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): CompressionBenchmarks rows "scrypt N=2^14 r=8 p=4: Bytes, 1 lanes / 4 lanes" 58,359,807 / 17,055,743 ns, 774,574,128 / 774,606,459 instructions; Bytes/Benchmarks/RESULTS-scrypt-x509.md "scrypt" and "Against OpenSSL" -->

Writing one file is the opposite. The Mac's file system lets only one thread write to a file at a time, and threads that
race for it cost 40%. So a large file's pieces are written in order ([section
11](#disk-the-file-systems-limits-in-one-place)).

#### When not to

Starting threads and sharing work out has a fixed price for each call, so small inputs are faster on one core. Work that
waits for the kernel, such as creating files, stops getting faster at a handful of threads, whatever the number of
cores, and then gets slower ([section 11](#11-techniques-in-the-projects-built-on-bytes)). And a program rarely has the
machine to itself: more cores for a few percent of time are often not worth what they take from others.<!-- src: Bytes/Benchmarks/RESULTS.md "Parallel compression"; NativeZipArchive/Benchmarks/RESULTS.md step15 -->

### 11. Techniques in the projects built on Bytes

Most programs are not codecs. They read packets, or turn one large file into thousands of small ones, and in them the
fastest decoder in the world changes nothing if the time goes somewhere else. The projects built on Bytes are such
programs, and each found its own limit. MQTT, a protocol of small messages, comes first. Then come the readers of
archives, where the limit is mostly the file system, the layer under all of them that writes files (Disk), and the app
on top (Unwrap). HTTP has [a section of its own](#12-case-study-httpbytes), and the experiment with sockets is in [Part
III](#2-socketstream-what-the-pr-toolchains-io-interfaces-made-possible).

The archive projects fit together like this. Whatever the format, somebody finds the entries, somebody decodes them, and
one layer writes them:

```mermaid
flowchart TD
    A["Archive: format detection by magic, then extension"] --> B["walkers and decoders"]
    B --> C["ZIP: ZipDecoder"]
    B --> D["AEA, AAR, XIP: ArchiveWalker, CpioWalker"]
    B --> E["tar, cpio: TarWalker, CpioWalker, StreamArchive"]
    B --> F["7z, RAR, StuffIt, cabinet, LHA"]
    B --> G["single files, Mac encodings: CompressedFile, NativeMacEncodings"]
    E --> H["compressed in any streaming format"]
    G --> H
    H --> I["ParallelStreamSource or StreamBlockSource"]
    C --> J["Disk: planner, writers, limiter, deferred passes"]
    D --> J
    F --> J
    I --> J
    J --> K["files on APFS"]
```
<!-- src: NativeArchives/ARCHITECTURE.md "The layer"; BytesCompression/RESULTS.md 2026-11-27 -->

#### MQTT: views, per-type dispatch, and not decoding twice

**MQTT** is a protocol for small messages between many devices. A busy server reads a great many **packets**, often of a
few dozen bytes each: a type, a topic (a string such as `home/kitchen/temperature`), a payload, and some optional
properties. The natural Swift code gives each packet a struct with a `String` and an array for the payload. For each
packet three or four pieces of memory have to be allocated, and its bytes copied into them, and that costs far more than
reading them.

Our version checks every rule that the standard has for a receiver, and hands out *views* of the input. The chart
compares the two on 10,000 PUBLISH packets, which carry the messages. Look at the last column first, and then at how the
distance grows with 32 threads:<!-- src: MQTT/Benchmarks/RESULTS.md "2026-11-19: the same suite on an M1 Max", M3 Ultra columns -->

<!-- viz: opt-tech-b-mqtt-bars -->
| Workload | 1 core | 32 threads | Mallocs per 10,000 packets |
|---|---|---|---|
| Parse PUBLISH, views, every field and property | 25.5 M packets/s (392 µs) | 567 M packets/s | 0 |
| Parse PUBLISH, conventional (`[UInt8]` indexes, owned values) | 3.0 M packets/s (3,389 µs) | 30 M packets/s | 40,000 |
| Encode PUBLISH, `BytesWriter` | 45.5 M packets/s (220 µs) | 692 M packets/s | 0 |
| Encode PUBLISH, conventional (`[UInt8]` appends) | 3.5 M packets/s (2,826 µs) | 34 M packets/s | 30,000 |
<!-- /viz -->
<!-- src: MQTT/Benchmarks/RESULTS.md "2026-11-19: the same suite on an M1 Max", M3 Ultra columns (rows selected) -->

On one core the views parse 8.6 times as fast, and writing is 12.8 times as fast. On all cores the distances grow to
18.6
and 20.5 times, most plausibly because all threads ask the same allocator for memory (we haven't measured that part).<!-- src: MQTT/Benchmarks/RESULTS.md "The views against the conventional code" and its Observations; "Current" "Against the conventional code" -->
What makes the difference, by effect:

**Don't copy.** A view is a struct that holds spans of the input, and Swift checks that it isn't used after the input is
gone (Part I, ["`~Escapable`: the compiler checks the lifetime"](#escapable-the-compiler-checks-the-lifetime)). How much
of the speed is this? Copying the strings and the payload out of the views again, two allocations a packet, takes one
core from 25.5 M to 7.2 M packets a second.<!-- src: MQTT/Benchmarks/RESULTS.md "What vectorizes" Copies; "2026-11-19" "One core" table (M3 Ultra) -->

**Don't pay for bits that the format doesn't have.** Bytes' general cursor can stand between two bits. Every field of
MQTT is whole bytes, so it uses a cursor whose type says so, and the compiler drops the shifting: 6.1% fewer
instructions for writing a packet, 0.9–2.9% for parsing ([section 1](#1-keep-hot-state-in-registers)).<!-- src: MQTT/Benchmarks/RESULTS.md "2026-11-16: byte-aligned cursors" and "2026-11-17" BigEndianBytesReader bullet; MQTT/Sources/MQTT/Framing.swift MQTTFrame.read(from:); Bytes/Sources/Bytes/CursorMode.swift -->

**Don't build one value for everything.** "A packet is one of fifteen types" is an enum in Swift, and `MQTTPacket` is
one. Its largest case decides its size, 153 bytes, so even the smallest packet is built in memory and returned through
memory. Each question which case it is becomes a call, and writing a packet asked five times. For code where it counts,
each type can be parsed and written by itself. The program reads only the fixed header first, sees the type, and builds
what it needs:<!-- src: MQTT/Benchmarks/RESULTS.md "MQTTPacket out of the hot paths"; OPTIMIZATION-old.md "11." "Big enums are expensive to pass around" -->

```swift
// Before: build the enum, then test its case.
if case .publish(let publish) = try MQTTPacket.read(from: &reader) { … }

// After: read the fixed header, dispatch, build only what's needed.
guard let frame = try MQTTFrame.read(from: &reader, maximumPacketSize: limit) else { return }
if frame.type == .publish { let publish = try MQTTPublish(parsing: frame) … }
```
<!-- src: OPTIMIZATION-old.md "11." same -->

Parsing runs at 30.0 M packets a second this way, and at 23.7 M through the enum: 9 ns a packet only for passing it
around. Writing went from 20.9 M to 35.2 M. There the enum itself isn't the problem: if it is asked once and not five
times, it costs nothing extra.<!-- src: MQTT/Benchmarks/RESULTS.md "MQTTPacket out of the hot paths" table and bullets -->

**Check strings 16 bytes at a time.** A topic has to be valid UTF-8 and must not contain certain characters. Those were
two passes, one of them in the standard library. One pass over 16 bytes at a time does both ([section
4](#4-write-simd-by-hand-and-reach-instructions-swift-cannot-name)), and made parsing 26% faster.<!-- src: MQTT/Benchmarks/RESULTS.md "16-byte scans" table -->

**Don't read anything twice.** A packet's properties are checked when it is parsed, and a program that wants them reads
them again. An initializer that takes a closure, and hands it each property as it is checked, saves the second pass:
16.6% fewer instructions.<!-- src: MQTT/Benchmarks/RESULTS.md "2026-11-17: named flags... properties parsed once"; OPTIMIZATION-old.md "Parsing values once" -->

**Know what safety costs.** Refusing everything that the standard forbids takes about 19 ns for writing a packet and 7
for parsing one. That is worth paying, and worth knowing.<!-- src: MQTT/Benchmarks/RESULTS.md "What validation costs" -->

There is one thing that vectors can't do here. Where a field begins depends on the length of the one before, so a packet
is read field by field. What can run side by side is packets: 32 threads do 22 to 24 times the work of one. One core
takes about 39 ns to parse a packet with all its properties, and 22 to write one.<!-- src: MQTT/Benchmarks/RESULTS.md "2026-11-19" "All cores" speed-up column and Observations (22.0 ns per packet); "One core" table (392 µs per 10,000); "Current" "All 32 cores reach about 20x" -->

#### NativeZipArchive: the kernel is the limit

A ZIP archive keeps each file compressed by itself and has a list of all files at its end. So extracting one is easy to
spread over 32 cores: everybody takes a file, decompresses it, writes it. `NativeZipArchive`, our ZIP reader, did that
with 2,000 small files, and it was slower than with one core. It took 333 ms, and the cores worked for 1.75 s in all.

**Creating files is the work, and it doesn't spread.** Making a file changes the file system's own tables, and the
kernel lets few threads do so at a time. The others wait, and their waiting costs processor time too. Compare the two
rows as
the number of workers grows:<!-- src: NativeZipArchive/Benchmarks/RESULTS.md "step1" and "Width experiment" -->

| Workers | 1 | 2 | 4 | 8 | 32 |
|---|---|---|---|---|---|
| Wall | 215 ms | 152 ms | 113 ms | 106 ms | 311 ms |
| CPU | 215 ms | 263 ms | 327 ms | 490 ms | 1,637 ms |
<!-- src: NativeZipArchive/Benchmarks/RESULTS.md "Width experiment (2,000 small files, step1 code)" -->

With eight workers it is twice as fast as with one, and uses twice the processor time. With 32 it is slower than with
one. So at most eight create files, and more only join in for files of 1 MB and up. That takes 102 ms, a third of what
it took before. A single thread that only creates and writes the same files, without any decoding, takes 167 ms, so most
of this work can't be avoided.

Two remedies that suggest themselves don't help. Giving each thread directories of its own changes nothing, as the whole
file system shares the limit. Opening files relative to their folder, so that the kernel needn't look up long paths
again and again, saves 6%.<!-- src: NativeZipArchive/Benchmarks/RESULTS.md "step2", "step1" floor text, "step3"-"Experiments that didn't pay off", step15 "Parallelism" -->

**Where a small file's time goes**, by a profile: `open` 45%, `write` 19%, `close` 13%, setting times and permissions
18%, and decoding about 2%. For such an archive a faster decoder is worth nothing.<!-- src: NativeZipArchive/Benchmarks/RESULTS.md step15 "Where small-file time goes" -->

**Begin to write before everything is planned.** Somebody has to go through the list first: choose the entries, find
names that collide, make folders. Done before the first write, this took 60–73 ms for 20,000 entries, in which the
workers did
nothing. Now they start at once, and each file is handed to them as soon as it is planned.<!-- src: NativeZipArchive/Benchmarks/RESULTS.md step15 "Parallelism" -->

**Work in pieces that fit the cache.** A file of 1 GB that is stored uncompressed needs its checksum computed and its
bytes written. One after the other, the gigabyte comes from memory twice: 253 ms. In pieces of 8 MB, each checked and
then written while it is still in the cache, it takes 180. Four writers, or 24, are no faster than one here, since one
file
is written by one thread at a time.<!-- src: NativeZipArchive/Benchmarks/RESULTS.md step15 "One large stored file" -->

**Share the workers among archives.** Eight archives with one large file each take 339 ms one after another, and 73 ms
with one pool of workers for all of them. An archive with a single large entry has only that entry's own stream to
divide, which [section 10](#any-deflate-stream-on-several-cores-decode-first-mend-later) does. Against `unzip`, 20,000
files take 542 ms and 2,170, and 1 GB stored 209 ms and 3,990.<!-- src: NativeZipArchive/Benchmarks/RESULTS.md step15 table and "What stays serial" -->

**Keep what a list needs small.** An entry in the list has a date and permissions, and turning each into a `Date` is
work that few programs need. The entry keeps the number that it read, and computes the date when somebody asks: 29%
fewer
instructions for reading the list.<!-- src: NativeZipArchive/Benchmarks/RESULTS.md step16 "Parsing" -->

**What our own decoders changed.** ZIP files may use any of seven methods, and for each there was a library before: the
system's, or a separate one. The table compares them with ours on one text file of 32 MB. Look at xz, where more
instructions take less time (M1 Max):

| Method | Instructions, library → Swift | Time, library → Swift |
|---|---|---|
| bzip2 (libbz2 → `BZip2Decoder`) | 2,540 M → 1,534 M (−39.6%) | 465 → 111 ms (−76%) |
| LZMA (a separate decoder → `LZMADecoder`) | 1,481 M → 1,334 M (−9.9%) | 178 → 146 ms (−18%) |
| xz (Compression → `XZDecoder`) | 1,257 M → 1,352 M (+7.6%) | 207 → 148 ms (−29%) |
| Deflate64 (separate inflate → `DeflateDecoder`) | 240 M → 237 M (−1.2%) | 19 → 19 ms |
<!-- src: NativeZipArchive/Benchmarks/RESULTS.md step17 table -->

**An old cipher on a new instruction.** ZIP's original encryption, ZipCrypto, updates its key with every byte by one
step of CRC-32, usually through a table. The processor has an instruction for just that step (`crc32b`), and with it an
encrypted entry takes 40.6% fewer instructions. Ciphers and codecs work in pieces of 256 KB here, one feeding the other,
which is possible because every decoder accepts input that is cut anywhere. (ZipCrypto isn't secure. It is here because
old archives use it.)
<!-- src: NativeZipArchive/Benchmarks/RESULTS.md step17 bullet "Encrypted entries of every method now stream through the 256 KB staging buffer (Deflate64 and LZMA used to be decrypted whole first): every decoder takes input split anywhere"; step18 paragraph "Against a run of the old cipher during the work (instructions, one round), `CRC32.updateRegister` cut ZipCrypto stored 40.6% and deflated 16.9%" and "ZipCrypto's cipher updates through `CRC32.updateRegister`"; Bytes/Sources/Bytes/CRC32.swift `updateRegister` (`Builtin.int_aarch64_crc32b` under `HardwareCRC`); NativeZipArchive/Benchmarks/RESULTS.md step16 "Streamed decryption" (the MAC rule) -->

#### NativeAEA: a decode pipeline against a file system

Xcode comes as one archive of about 2 GB that becomes 10 GB in 167,000 items. Apple's own tool takes 50 s for it. In
such an archive (`.xip`, and its relatives `.aea` and `.aar`) the whole stream of files is cut into **segments** of 16
MB, each compressed by itself. The segments can be decoded side by side. But file contents run across their borders, and
which bytes belong to which file is known only by walking through them in order. `NativeAEA` does it as a **pipeline**
of
five stages that work at the same time:<!-- src: NativeAEA/RESULTS.md "The pipeline"; NativeAEA/ARCHITECTURE.md "The shape of the pipeline" -->

1. **Open**: check the signature and the header, and read the list of segments.
2. **Decode**, a task for each core: take a free buffer, then the next segment (in this order, for the reason in
   [section 10](#multi-unit-streams-decode-whole-units-into-slots-hand-them-out-in-order)). Decrypt it, decompress it,
   and check it.
3. **Walk**, one task: go through the decoded segments in order, and find the files in them.
4. **Write**, several tasks: compress each file as Apple's tool does, and write it.
5. **Finish**: make the links, and set the folders' dates last, since writing into a folder changes them.

**Nothing is copied between the stages.** The walker reads headers where they were decoded, and hands a writer the place
of a file's bytes, not the bytes. So a segment's buffer can be used again only when the walker has passed it *and*
every file in it is written. Each buffer counts its users for that. The fixed number of buffers (65 for Xcode, about 1.1
GB) is also what limits the memory: if the writers fall behind, no buffer comes back, and the decoders wait. Only a
header that is cut in two by a segment's end is copied, into 64 KB that every buffer keeps free at its front.<!-- src: NativeAEA/ARCHITECTURE.md "The buffer pool and its references"; "SegmentStream" "The order of those two steps prevents a deadlock"; "Walkers: parsing in place" -->

**Keep computing out of the narrow place.** Creating files gets no faster beyond a few threads here either. This table
is
from a small program that only creates 60,000 files, compressed ones among them:<!-- src: NativeAEA/RESULTS.md "The file system is the limit" -->

| Threads | 1 | 4 | 8 | 16 |
|---|---|---|---|---|
| Files a second, one directory | 14,282 | 45,998 | 36,690 | 32,571 |
| One directory per thread | 20,381 | 49,818 | 36,466 | 15,407 |
<!-- src: NativeAEA/RESULTS.md same table -->

So the two halves of a writer's work are kept apart. Compressing a file is computation and gets faster with every core:
24 writers do it. Creating the file is the kernel's work, and only a few of them do that at a time
([below](#disk-the-file-systems-limits-in-one-place) is how many). Apple's `aa extract` allows 32 threads in the kernel,
and spends 340 s of the kernel's time on Xcode, where ours spends 41. On Xcode's `.aea`,
twelve writers that did both at once took 11.36 s, and with the halves apart 9.0–9.4.<!-- src: NativeAEA/ARCHITECTURE.md "Why compression is outside the file-system limit"; NativeAEA/RESULTS.md "How it got here", xip "Where the time goes" and "The AEA defaults", and "The timing pass" table -->

**A large file must not hold up the small ones.** A file that runs through many segments is written in pieces, one after
another, since each has to know where the last one ended. At first a piece was also compressed in its turn. Until then
it kept its buffer of 16 MB, and behind 16,000 small files that could take long: the walker had no buffers left for 6.0
of 9.0 s. Now a piece is compressed as soon as it arrives, and its output is written over the input that it has just
used
up, in the same buffer. Only the writing waits for its turn, and the walker no longer waits at all.<!-- src: NativeAEA/RESULTS.md "Large files waited on each other"; AGENTS.md "A pool of slots that jobs hold until they finish" and "Overwrite consumed input in place" -->

**Compressed files have their own traps.** macOS can store a file compressed and decompress it as it is read. Making one
takes three calls: write the compressed bytes into an attribute of the file, a short header into another, and set a
flag. Two things about it are easy to get wrong. Setting attributes needs a file that its *owner* may write to,
even if it is already open for writing, so a read-only file gets its permissions last. And setting the flag changes the
file's date, so the date comes after it.<!-- src: AGENTS.md "APFS compression (decmpfs) is three calls after open" and "Setting an extended attribute checks the file's mode"; "fchflags(UF_COMPRESSED) sets the file's modification time to now" -->

**Links are expensive.** A hard link is a second name for a file, and seems like the cheapest thing to make. The file
system spends about 280 µs on each. Xcode has 26,062, which take 2.6 s on 6 threads. Made while files are being written,
they slowed the writing by 11%, so they come afterwards.<!-- src: AGENTS.md "APFS spends ~280 µs of kernel CPU on every linkat"; NativeAEA/RESULTS.md xip "Hard links during the writes" -->

**Give memory back that you keep.** Each decoder has a buffer for reading, as large as the largest segment. Once a large
one has been read, its pages stay in memory, also when no later segment needs them. Telling the kernel after each use
that the rest can be taken (`madvise`) took the program's peak from 1,398 to 1,228 MB and cost no time.<!-- src: NativeAEA/RESULTS.md "Read buffers give their pages back" (1,398 to 1,228 MB) and "Encoders and decoders made on first use"; AGENTS.md "A buffer sized for the largest item stays resident" -->

**Results.** Xcode's `.xip` expands in 11.1 s against 50.0 for Apple's `xip --expand`, with identical output. `unxip`, a
faster tool for this one format, takes 22.7 s and 2.8 GB of memory against our 1.3, or 20.6 s when it leaves out the
compression that Apple's tool applies. Xcode's `.aea` takes 8.8 s against 42.9 for `aa extract`. `xaea` takes 7.3 s
there, with four times the memory and without setting the files' dates. How the stages became tasks is in Part III,
["NativeAEA: from threads to structured concurrency"](#3-nativeaea-from-threads-to-structured-concurrency).<!-- src: NativeAEA/RESULTS.md xip section and APFS compression section "Timing" tables; "structured Swift concurrency" table --> <!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0…", second table, rows "Xcode_27.3_Release_Candidate.xip" (11.140, 1,257 MiB; unxip 22.725, 2,854 MiB and 20.572 with -c; xip 50.049) and ".aea" (8.814, 1,237 MiB; xaea 7.262, 4,932 MiB; aa 42.923) -->

**Read the archive, or map it?** Mapping a file into memory looks simpler and saves a copy. But if the file gets shorter
while it is being read, a read returns an error, and a mapping ends the whole program, which here may be expanding other
archives too. And the copy doesn't show: 5.71 s reading and 5.74 mapped, in turn on the same archive. So it is read.
<!-- src: NativeAEA/RESULTS.md "2026-11-22, late: Disk's settings inside the options, `ArchiveKind`, input by reads (…)" paragraph "`--input read` against `mapped`" (five alternating rounds, `/usr/bin/time -l`; "read 5.59–5.82 s, mapped 5.67–5.88 s (means 5.71 and 5.74); peak memory footprint read 541–544 MB, mapped 488–489 MB (−53 MB). The default stays `read`: no time to gain, and a mapping turns a file truncated while it's read into SIGBUS for the whole process") -->

#### Single compressed files, tar, and cpio on the same pipeline

A `.tar.gz` is two things on top of each other: **tar** writes files and their headers one after another into a single
stream, and gzip compresses that stream. `.cpgz` and `.tar.xz` are built alike, and a plain `.gz` or `.xz` is the same
without the tar. All of these fit the pipeline above. The stream is the one segment, decoded into buffers of 1 MB, by
several tasks where the format allows it ([section
10](#multi-unit-streams-decode-whole-units-into-slots-hand-them-out-in-order)), and the walker reads tar's headers
instead of Apple's. One thing is different: how long a single compressed file will become is known only when it
ends, so its size on the disk is set last.<!-- src: NativeAEA/RESULTS.md "2026-11-27: single compressed files (`CompressedFile`; baseline `single-files`, M1 Max)" first paragraph ("written by Disk's writers as one file in pieces (`Planner.beginStreamedFile`: the size is known only when the stream ends, so each piece is queued when the next arrives)"); LESSONS.md "One archive layer, two tools, and the app (2026-11-27)" last bullet ("Disk's large files needed their size first (APFS compression's chunk table is sized by it) … `Planner.beginStreamedFile` writes such a file plain, its pieces in order, the last one marked (`piece(…, isLast: true)`), its size set then"); NativeAEA/Sources/NativeAEA/CompressedFile.swift -->

Headers are read where they were decoded here too, and nothing is allocated for an entry: 308 allocations for a tar of
1,000 files, and 316 for one of 4,000. Getting there meant finding out which conveniences of the standard library
allocate. Searching for a sequence in an array of bytes did, 200 times for one header, and so did removing the last
element of a slice that shares its array. Loops over bytes in their place took a third of the instructions off.<!-- src: NativeArchives/RESULTS.md "Step 6's timings" bullets "Mallocs per extraction" and "What step 6 added" ("ustar, pax (SCHILY and LIBARCHIVE xattrs, creation times), GNU long names; odc, newc, crc … Matched `bsdtar`, `bsdcpio`, and `ditto` with `diff -r` on corpus A. No mallocs per entry (tar 308/316, cpio 302/308 per extraction from 1,000 to 4,000 files)"); NativeAEA/Sources/NativeAEA/TarWalker.swift, StreamArchive.swift -->

The same folder (a macOS SDK's 6,649 items) in several wrappings shows what the compression costs and what it doesn't.
Read down the first column: the decoder hardly matters, because making the files takes most of the time. Seconds:

| A macOS SDK as | `unwrap` | One decoder, one writer | `gtar` | `bsdtar` (macOS) | Another |
|---|---|---|---|---|---|
| `.tar` | 0.203 | 0.464 | 0.503 | 0.647 | 7-Zip 0.582 |
| `.tar.gz` | 0.202 | 0.462 | 0.543 | 0.644 | rapidgzip and `gtar` 0.577 |
| `.tar.zst` | 0.214 | 0.467 | 0.541 | 0.680 | |
| `.tar.bz2` | 0.216 | 0.511 | 1.247 | 1.620 | lbzip2 and `gtar` 0.575 |
| `.tar.xz` | 0.253 | 0.479 | 0.570 | 0.953 | |
| `.cpgz` | 0.185 | 0.450 | | | `ditto` 1.035 |
<!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0…", second table, rows "SDK tar", "SDK tar.gz", "SDK tar.zst", "SDK tar.bz2", "SDK tar.xz", "SDK cpgz"; 6,649 items: Disk/RESULTS.md "2026-12-26, evening" ("the SDK's 6,649 items (`TestData/sdk-shaped`)") -->

**Archives that no tool would make.** All archives made by real programs were read correctly, and a reviewer who built
some byte by byte found several defects. A header can claim a size of 19 digits, and adding it to a position overflows,
which ends the program. It can claim a petabyte, and a reader that reserves memory for what is claimed asks for it. So
a claim is limited where it is read, and no more than 1 MB is reserved before the bytes have come. **Test a parser with
input that is wrong on purpose**, not only with what your tools happen to write.<!-- src: LESSONS.md "tar and cpio (2026-11-27)" bullets 1 to 5 and "The step-6 review found what every tool-made archive passed" sub-bullets (Numbers; quarantine; attributes by path; hard links by path; detection) -->

#### Native7z: folders and blocks in parallel

A 7z archive puts many files into one compressed stream, called a **folder**, because similar files next to each other
compress better. That makes the archive small, and hard to extract on several cores: LZMA decodes one bit after another,
and the millionth byte may copy from the first.<!-- src: Native7z/RESULTS.md "What's there" table (Container, Coders, Extraction rows) -->

What helps is that the encoder had the same problem. To use several cores, 7-Zip forgets its history every 128 MB, and
begins anew. Each such block can be decoded by itself. So one folder is decoded in parallel, by blocks, while the files
in the finished parts are written. Against `7zz x`, in seconds and with the memory that each needs for itself:

| Archive | `unwrap` | `7zz x` |
|---|---|---|
| A macOS SDK, 6,649 items, solid | 0.245 (78 MiB) | 0.785 (101 MiB) |
| 4.8 GB in runs of 16 MB | 0.766 (672 MiB) | 1.192 (45 MiB) |
| One 2 GB file, 7-Zip's own settings | 1.060 (642 MiB) | 1.267 (2,638 MiB) |
| One 2 GB file of ARM and x86 code, with a BCJ2 filter | 1.725 (1,190 MiB) | 1.971 (2,623 MiB) |
<!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0…", second table, rows "SDK 7z", "big.7z", "one 2 GB file.7z", "one 2 GB file, one-bcj2.7z" -->

Over 64 archives, one for each coder and filter on code, text, and many small files, extracting is 2.3 times as fast as
7-Zip on every core (from 1.06 to 24 times), and 1.39 times on one thread. Part of it is overlap: files are created on
Disk's writers while the blocks decode, where `7zz` creates them one at a time.
<!-- src: Native7z/RESULTS.md "2026-12-31, evening: every archive against 7-Zip, all three ways" (geometric means 2.30 and 1.39, 64 and 61 of 64) -->

**A decoder that runs ahead needs room for a whole unit, or the units run one after another.** Each block of the 2 GB
file decodes to 128 MB, and a decoder may hold 24 MB before its chunks are written. If one writer takes the chunks in
the file's order, every decoder but the first fills its share and stands still until the writer arrives, so 32 cores do
the work of one: 6.6 s. Two remedies: let the writer take whichever chunk is there and write it where it belongs,
joining the checksums at the end with `CRC32.combine`, or, behind a filter that needs the bytes in order, start fewer
blocks with room for each. Time against memory is then a cliff and not a slope, and **a cliff in a sweep is a bug to
look for.**
<!-- src: Native7z/RESULTS.md "2026-12-31: one large file, written in any order" (6.59 → 1.06 s; 6 chunks of 4 MiB; whole runs behind BCJ2 and Delta); LESSONS.md "Where ours lost on the M3 Ultra, and why" -->

Three more lessons from this format:

- **Believe a size only as far as the input can expand.** An archive of 176 bytes could ask for 2 GB, by claiming that
  much for the target of a link. Each method has a limit to how much a byte can become, so a claim beyond it is refused
  where it is read.
- **An array in a struct asks at every write whether it is shared.** One of 7z's methods, PPMd, resets a table of 256
  bytes again and again. As a Swift array in the decoder's struct that was 256 calls each time. Memory that the decoder
  owns alone, written through a pointer, needs none.
- **A password that seems right isn't proven.** Decrypting with a wrong password gives random bytes, and for stored data
  random bytes look as good as any. So before the program says "the archive is damaged", it decodes one small file that
  has a checksum. If that is right, so is the password.<!-- src: LESSONS.md "7z extraction (2026-11-27)" bullets "Believe declared sizes only as far as the packed bytes can expand", "Arrays stored in a decoder struct check their uniqueness on every write", "Decoders that run ahead and FIFO writers deadlock unless buffers are reserved in segment order", "A password check that's only plausible isn't proof", and the review-fixes bullet (a link's claimed size: 176 bytes of archive took 2 GB); Native7z/RESULTS.md "Hot loops" first bullet -->

#### NativeMacEncodings: six-bit alphabets and a copy

Before e-mail could carry files, programs turned bytes into text: every 6 bits became one printable character. macOS
still has the tools for these formats, and they work a character at a time, some 145 to 320 instructions for each byte
of
output. That is the kind of loop where vectors gain most, since every character is treated the same.<!-- src: NativeMacEncodings/RESULTS.md "What Archive Utility does (measured)" (first paragraph and the table's rows on non-ASCII names, MacBinary dates, AppleSingle's Mac file info); LESSONS.md "The classic Mac encodings (2026-11-27)" first two bullets -->

How a character becomes its 6 bits decides the loop. In **uuencode** the characters are in the order of their codes, so
the value is arithmetic, `(c − 32) & 63`, and 64 characters take 45 instructions. The alphabet of **BinHex** has gaps.
There the value comes from a table of 96 bytes, which the vector lookups `tbl` and `tbx` can hold in registers, and 64
characters take 59. **MacBinary** has no encoding at all, only a header, so reading it is copying. The table compares
them with the system's tools on a text file of 99.8 MB:

| Input | `NativeMacEncodings` | System tool | Another |
|---|---|---|---|
| uuencode, 137 MB | 483 M instructions, 46 ms | `uudecode` 32.2 G, 2.40 s | |
| `uuencode -m` (Base64), 135 MB | 533 M, 41 ms | `uudecode` 16.3 G, 1.66 s | `base64 -d` 14.5 G, 1.48 s |
| BinHex, 135 MB | 1.07 G, 111 ms | Apple's `binhex` 4.10 G, 0.38 s | `unar` 43.8 G, 3.41 s |
| MacBinary III | 88 M, 17 ms | Apple's `macbinary` 137 M, 0.03 s | `unar` 169 M, 0.04 s |
<!-- src: NativeMacEncodings/RESULTS.md "Kernels (`Tools/loops`)" table (45 and 59 instructions per 64 characters), "Where BinHex's instructions go" (8.9 a byte: kernel 1.2, CRC-16 3.75), and "Against the system's tools" table, rows "text, 99.8 MB, `.uu` (137 MB)", "text, `begin-base64` (135 MB)", "text, `.hqx` (135 MB)", "text, `.bin` (MacBinary III)" (instructions, wall (provisional)); LESSONS.md "The classic Mac encodings" bullet "6-bit alphabets with gaps" -->

The first two take about 5 instructions a byte of output, 27 to 67 times fewer than the tools. BinHex gains less, 3.8
times, because its checksum and its runs of repeated bytes still go byte by byte or nearly so. (The machine was busy for
these times, so trust the instructions.)

Apple's tools were also the reference for what the output should be, and a reference can have bugs. `binhex` fails on
names beyond ASCII, and `macbinary` enters the day on which a file was made as the day of its last change. Those we
didn't copy.<!-- src: NativeMacEncodings/RESULTS.md "Against the system's tools" paragraph after the table ("uuencode and Base64 run 27–67x fewer instructions than `uudecode` and `base64 -d` (322 and 145 a byte against 4.8 and 5.4) and finish 36–87x sooner; BinHex 3.8x fewer than Apple's `binhex` and 41x fewer than unar's") and header ("Other agents were building throughout: wall times here are provisional") -->

#### RAR, StuffIt, cabinets, and LHA

Four more families of archives, and hardly any new code that matters for speed. What can run side by side depends on one
question: are files compressed one by one, or together?

- **One by one**, as in LHA and in most RAR archives. Each writer takes a file, decodes it, and writes it. 2,000 files
  in
  an LHA archive take 22.5 ms on one core and 2.7 ms on all, for hardly more processor time (23.3 ms).<!-- src: NativeCab/RESULTS.md and ARCHITECTURE.md; NativeLha/RESULTS.md 2,000 file row -->
- **Together**, as in solid RAR archives, StuffIt X, and cabinets. One task decodes a stream from front to back, and the
  writers write the files that are ready. Several streams run side by side, and a single one is as fast as one core.<!-- src: NativeRar/RESULTS.md extraction design and Open row -->

**Names are bytes until somebody reads them.** An archive's names are in whatever encoding its author's computer had. To
check an archive, or to write its files, nobody has to read them, and turning each into a `String` costs an allocation
or several. Kept as bytes, they took the check of a StuffIt archive from 908 allocations to 2, and from 25.0 M to 9.54 M
instructions.<!-- src: NativeStuffIt/RESULTS.md path bytes -->

**Archives in parts.** Large downloads come in pieces, such as `name.ext.001` and the following. Joining them first
would write everything twice. Instead, the layer that reads files shows the parts as one file, and no format needs to
know about it.

The chart compares whole extractions, output written, with other tools on every core of an M3 Ultra (means, lower is
better). Most of these tools use one core for most of the work. So that the comparison is fair, our own tool with one
decoder and one writer stands beside them:

<!-- viz: opt-tech-b-archive-bars -->
| Input | `unwrap` | With one decoder | Other tools |
|---|---|---|---|
| SDK `.zip` (`zip -ry`) | 0.206 s | 0.489 s | `ripunzip` 0.482 s, `bsdtar` 0.749 s, `unzip` 1.052 s, `ditto` 1.569 s |
| SDK `.7z` | 0.245 s | 0.461 s | `7zz` 0.785 s |
| SDK `.aar` | 0.186 s | 0.446 s | `aa` 1.053 s |
| SDK `.tar.zst` | 0.214 s | 0.467 s | `gtar` 0.541 s, `bsdtar` 0.680 s |
| 1.78 GB RAR 7, solid | 0.936 s | 0.931 s | `unrar` 1.244 s, `unar` 3.767 s |
| LZX cabinet | 0.122 s | 0.122 s | `7zz` 0.209 s, `cabextract` 0.315 s |
| `.lha` (`-lh5-`, Silesia) | 0.075 s | 0.110 s | `bsdtar` 0.393 s, `lha` 1.135 s |
| Debian package (Go) | 0.349 s | 0.869 s | `dpkg-deb` 1.125 s |
| One 2 GB file, `xz -9` | 2.303 s | 8.373 s | `7zz` 1.575 s, `xz` 2.685 s |
| One file of 212 MB, `.lz4` | 0.048 s | 0.073 s | `lz4` 0.045 s |
| Xcode `.xip` | 11.140 s | 79.313 s | `unxip` 22.725 s, `xip` 50.049 s |
<!-- /viz -->
<!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0, against 1.5.0 and every other tool", second table (rows of these names) -->

Where `unwrap` is behind, the reasons differ. The `xz -9` file is bound by how much memory the decoders may hold
([section 10](#multi-unit-streams-decode-whole-units-into-slots-hand-them-out-in-order)). A tar with holes in its files
takes longer because the holes are made on the disk too. The rest are archives that every tool expands in a few
milliseconds: there the program's own start counts, about 5 ms for ours and 2 to 3 for `unzip`, `gtar`, and `unrar`.
<!-- src: Unwrap/COMPARISONS.md, same section, "Where it's behind" and its bullets -->

#### Disk: the file system's limits, in one place

Every one of these programs writes folders full of files, and they all meet the same two facts about APFS, the Mac's
file system: making a file costs more than filling it, and only so many threads can make files at once. **Disk** is the
package that deals with both, once for all formats. A format says which files there are and supplies their bytes. Disk
does everything from `open` to the last date. [From archive to disk](../Disk/APFS.md) tells the whole story; this
section has what carries over to other programs that write many files. (Unless it says otherwise, the machine was an M3
Ultra that had other work too, so the counts of calls are firm, and the times a good indication.)
<!-- src: AGENTS.md "Repository" table, Disk row; Disk/RESULTS.md header ("Every time below was taken under load … instruction, call, and allocation counts are the firm numbers") -->

**Count the calls for each file.** A file needs `openat`, `pwrite`, and `close`. Then it gets its permissions, its
flags, and its dates, and the obvious code makes a call for each of these. macOS has one call for all three,
`fsetattrlist`. For 2,000 files that is 8,005 system calls and not 12,000, 14% fewer instructions, and 8% less time. It
also avoids a trap: setting the flag for a compressed file by itself changes the file's date. Four calls a file is now a
number that a test checks, since a fifth one would be easy to add and hard to notice.
<!-- src: Disk/RESULTS.md "2026-11-20: the package" "Calls per entry" table, the paragraph "The raw-call probe (single thread, 2,000 files, mode + flags + times)" and "package-benchmark's `.syscalls` …"; the "Kernel semantics checked first" table row on one `fsetattrlist` with `UF_COMPRESSED`; "2026-11-20 (follow-ups)" §3 "`fchflags` for flags alone" (the `.aea` row: 125,890 `fsetattrlist` calls became 112,922 `fchflags` and 12,968 `fsetattrlist`, −12 G instructions, −1.3%) -->

**Safety that costs nothing.** An archive can contain a file named `../../.zshrc`, or a link that points out of the
folder, and then a file that goes through the link. Checking paths before each call is slow, and another program may
change them between the check and the call. The kernel can do it: two flags at `open` forbid following links and leaving
the folder. On 20,000 files we couldn't measure a difference. What does cost is macOS' mark for downloaded files, one
more call for each: 13–17%.
<!-- src: Disk/RESULTS.md "2026-11-20: the package" "Kernel semantics checked first" (the flags) and "Options, interleaved (`ab-1`, `ab-2` …)" table and bullets ("`O_RESOLVE_BENEATH` is free within noise", "Directory descriptors cost nothing measurable here (200 directories); NativeAEA measured +3% on Xcode's 30,000", "The quarantine costs 13–17%") -->

**How many threads may create files?** This number (the **width**) has to be measured, and it isn't the number of cores.
With 20,000 files of 1–8 KB, one thread takes 1,491 ms, six take 499, and twelve 618, while the processor time goes up
all the way, from 1.55 to 5.47 s. So there are as many writers as performance cores, for everything that is computation,
and at most 5 of them are in the file system at a time (fewer on a machine with few cores: half of its performance
cores, and at least 2).<!-- src: Disk/Sources/Disk/Progress.swift `DiskDefaults.fileSystemWidth(on:)` (half the performance cores, at most one cluster's, from 2 to 5) --><!-- src: Disk/RESULTS.md "Writers and the file-system width" tables (20,000 files, 24 writers: wall 1,491 / 848 / 526 / 499 / 522 / 618 / 612 ms at widths 1 / 2 / 4 / 6 / 8 / 12 / 16, CPU 1.55 to 5.47 s) and "**Chosen:** writers = performance cores (24 here), width = performance cores / 4, from 2 to 6" -->
Whole programs agree: expanding an SDK's `.aar` takes 167 ms at width 4, 160 at 5, 172 at 6, and 173 at 8, and a 7z archive
of 296,195 items 10.88, 10.34, 10.49, and 10.49 s.
<!-- src: Disk/RESULTS.md "2026-12-30: five lanes and six passes, again", first table -->

<!-- viz: opt-tech-b-fs-width -->
The same knee in four measurements, from NativeZip, NativeAEA, and Disk above:

| Threads or width | 1 | 2 | 4 | 6 | 8 | 12 | 16 |
|---|---|---|---|---|---|---|---|
| Disk, 20,000 files, 24 writers: wall (ms) | 1,491 | 848 | 526 | 499 | 522 | 618 | 612 |
| NativeAEA, 60,000 files, one directory: files a second | 14,282 | | 45,998 | | 36,690 | | 32,571 |
| NativeAEA, one directory per thread: files a second | 20,381 | | 49,818 | | 36,466 | | 15,407 |

NativeZip's width experiment (workers 1, 2, 4, 8, 32: wall 215, 152, 113, 106, 311 ms; CPU 215, 263, 327, 490, 1,637 ms)<!-- web --> is in
the figure too.<!-- /web --><!-- book:  shows the same shape. -->
<!-- /viz -->

**Make nothing that isn't used.** Each writer needs buffers and an encoder for compressed files. Made at the start for
all 24 writers, they turned the extraction of a single file into 963 allocations and 510 µs. Making a writer's things
when it gets its first file is the obvious remedy, and it made an archive of 2,000 files *slower*, about 55 ms against
48: all 24 writers get a file at once, and each made 2.3 MB of buffers. What helped was to make each buffer when that
buffer is first needed. A writer of plain files needs none. One file takes 193 allocations and about 190 µs that way.
<!-- src: Disk/RESULTS.md "2026-11-20 (follow-ups)" §4 "Nothing made that isn't used" (table: "One file: 32 KB | 11 M → 2.7 M | 963 → 193"; "The one-file extraction's wall time went from 510 to about 190 µs"; the paragraph "First, only the core was lazy … 57/56/53 ms against 49/48/48 ms … 24 writers each allocating 2.3 MB"; "initializing 16,384 slots was the 8 M instructions") -->

**Don't wake somebody for one item.** The task that goes through the archive puts files into a queue, and when the queue
is full, it sleeps. If it wakes as soon as one place is free, it adds one file and sleeps again: a wake-up for every
file. So it sleeps until the queue is half empty, and then fills it in one go. With 20,000 files it waits once and not
1,990 times. With a single writer the program switches between threads 96 times instead of 4,103.
<!-- src: Disk/RESULTS.md "2026-11-20 (follow-ups)" §5 "The planner woken at a low-water mark" tables ("24 writers (default queue, 16,384 jobs) | 1,990 → 1"; "1 writer … | 4,103 → 96 | 87 K → 80 K") and "so a small queue now costs the same as the default one" -->

**For large files, the plain call is the fastest.** macOS has many ways to write a gigabyte: one `pwrite`, or many,
reserving the space first, going around the cache, `DispatchIO`. All of them take the same time, about 156 ms. Only
copying into a mapped file is slower, 280 ms with six times the instructions, since every page of it has to be made on
first touch.
<!-- src: Disk/RESULTS.md "macOS APIs for large files (probes: one 1 GB file from memory, p0 / p50 of 3)" table and the paragraphs after it ("All bound by the same rate (about 6.9 GB/s at p50, into the page cache)"; "`F_NOCACHE` saves 38% of the CPU at no gain in time but leaves the file out of the cache"; "1 GB of LZBITMAP 2.6 s (16,384 chunks at about 400 MB/s)") -->

**One file's pieces go one at a time, in order.** When several decoders work on one large file, its pieces are finished
in any order, and it seems right to write each one at once. But APFS lets one thread at a time write to a file, and a
write beyond the file's end has to extend it first. So the threads queue up, and the file grows in jumps. The table has
1 GiB written in pieces of 1 MiB (M1 Max). Compare the first column with the last, in which the threads take turns:

| Threads writing one file | Any order | Truncated to its size first | `F_PREALLOCATE` | Turns (piece order) |
|---|---|---|---|---|
| 1 | 236 ms | 234 | 234 | 235 |
| 4 | 323 | 270 | 377 ± 95 | 246 |
| 8 | 331 | 264 | 321 | 253 |
<!-- src: Disk/RESULTS.md "2026-11-27, later: a large file's plain pieces in order (M1 Max, idle)" probe table (1 GiB in 1 MiB `pwrite`s to one file, hyperfine mean of 6) -->

More threads don't help at all, but with turns they don't hurt either. In the whole program it is the difference between
losing to `pzstd`, a program for this one job, and winning:

| Through `unwrap` (8 writers) | Any order | In order | Reference |
|---|---|---|---|
| `big.bin.pzstd.zst` (716 MB, 1.06 GB out) | 275 ± 40 ms | **197 ± 7.5 ms** | `pzstd -dc > file` 242 ± 5 ms |
| A 1 GB file in a plain tar | 266 ± 69 ms | **162 ± 5 ms** | one writer: 160 ± 4 ms |
<!-- src: Disk/RESULTS.md same section, second table ("Through `unwrap` (default 8 writers; before → after)") -->

The symptom points at the wrong side. Our decoder was 27% faster than theirs, and the program was slower. **When the decoder wins and the whole loses, time the writing by itself**, for example with one writer.<!-- src: LESSONS.md "Decoding multi-unit streams in parallel (2026-11-27)" bullet "One file's writes go one at a time, in order" ("unwrap lost to `pzstd -dc > file` (275 ± 40 ms against 242) though it decoded 27% faster (`-t`: 131 against 167) … When a decoder wins and the extraction doesn't, time the writer counts (`--writer-threads 1`) before the decoder"); Disk/RESULTS.md same section ("APFS serializes one file's writes; writers queued at its lock, extending it out of order, cost 40% (and the variance). Different files still write in parallel") --> The one exception is a source whose decoders would stand still if its
pieces were taken in order (a large file in a 7z archive, [above](#native7z-folders-and-blocks-in-parallel)): there
writing each piece where it belongs is worth far more than it costs.

**Measure a file that isn't in memory, too.** A benchmark reads the same archive again and again, so after the first
time it comes from the system's cache. A user opens an archive once. Read through a mapping, it then arrives one page
after another, each on demand, at about 500 MB/s from a disk that can do 6 GB/s. The disk has to be told what will be
needed. For 145.7 MB, reading on demand takes 257 ms. The documented way, `madvise` with `MADV_WILLNEED`, takes 69, most
of it waiting inside the call. `fcntl` with `F_RDADVISE` takes 30. Since every reader of a mapped file uses it, a RAR
archive in seven parts takes 0.763 s from the disk and not 1.234. (To measure this, clone the file with `cp -c`. The
clone isn't
in the cache.)<!-- src: Disk/RESULTS.md first section "Cold archives"; LESSONS.md "Cold archives"; Unwrap/COMPARISONS.md --cold -->

**Progress that costs nothing.** A progress bar needs a number that 24 threads change. If all add to one counter, they
fight over its cache line, and if each change is reported to the user interface, the reports cost more than the work.
So each thread has a counter of its own, on a cache line of its own, and the app adds them up when its timer asks. We
couldn't measure a difference with and without it.

What to count is the harder question. Counted in bytes, the bar for Xcode is full while a third of the work remains,
since links and folders have none. Counted in files, it stands still at a large one. We count bytes and add 64 KB for
each item, roughly what making one costs.
<!-- src: Disk/RESULTS.md "Progress (`ExtractionProgress`)" (2,000 files, single writer: "without 1.912 G / 1.966 G instructions … with 1.939 G / 1.907 G"); Disk/Sources/Disk/Progress.swift doc comments (slots padded to 128 bytes; `defaultEntryWeight` 65_536 "Roughly what making one costs (Xcode's archives on an M3 Ultra: about 30,000 entries a second where contents are written at 1.5 to 2.5 GB a second)"; "Bytes alone leave out the work that writes none: a `.xip`'s hard links (a third of Xcode's expansion, during which a bar by bytes sat full)"; "never going back"; AGENTS.md "Throughput in a polled UI is the counter's gain over the last n ticks of the poll timer" for the readout) -->

**Compare with the real tool, item by item.** The app is meant to replace macOS' own Archive Utility, so it should leave
the same files. Documentation doesn't say what that tool does in every case. So both expand the same archive, a small
program writes down everything about every file (kind, size, permissions, dates to the nanosecond, attributes, a hash of
the contents), and `diff` compares the two lists. That finds rules that nobody would think of. Names in ZIP archives are
written with their accents as separate characters, for example.

It also finds accidents. Archive Utility restores the dates of a `.xip`'s folders and *then* writes the files into them,
which changes the dates again. So of Xcode's 30,068 folders only 1,877 have the right date, those that contain nothing
but folders. A difference of this kind needs a decision: we restore them all. Everything else is equal.
<!-- src: Disk/RESULTS.md "2026-11-21 (later): publishing as Archive Utility does, measured against it" "The comparison" (the method paragraph; "What Archive Utility does, as measured" bullets; "A `.xip`'s directory times are set before the files are written, so only directories holding nothing but directories keep them: 1,877 of Xcode's 30,068 … Nunarchiver restores all 30,068 … the 28,191 where Archive Utility has the extraction's time are the one deliberate difference"; the table "What Archive Utility couldn't expand (each a dialog on the user's screen; none rerun)"); NativeZipArchive/Benchmarks/RESULTS.md "2026-11-21 (later)" last paragraph before the table ("A resource fork for a directory is left out (`setxattr` refuses it with `EPERM` …) Archive Utility refuses an archive with such entries outright"; AGENTS.md "A GUI tool's failures are dialogs on the user's screen" for the log predicate) -->

**No second walk.** Some work belongs to every file: macOS' mark for downloads, or attributes that a ZIP archive keeps
in a small file of its own beside the real one. The easy way is to extract everything and then go through the new folder
once more. For the mark, that added 0.7 s to an extraction of 0.65. Done while the file is open anyway, it is one more
call. The small files are found by their names before the writing begins, and their contents are handed to the writer of
the real file. 2,000 files with one such attribute each take 84 ms, where `ditto` takes 1,100.
<!-- src: NativeZipArchive/Benchmarks/RESULTS.md "2026-11-21 (later): AppleDouble merged, links' times, decomposed names" "How AppleDouble entries are merged" and the table after "Merging itself, outside the suite (`nunzip`, hyperfine, 5 runs, loaded machine)" (57 ms, 84 ms, 1,100 ms); "2026-11-21: a quarantine option …" paragraph ("walked the tree afterwards on one thread (+0.7 s on an 8,060-entry archive that expanded in 0.65 s)") -->

#### Unwrap: the app and its two traps

Unwrap is the app over all of these readers, and it runs the same code as the `unwrap` command-line tool ([Inside
Unwrap](../Unwrap/UNWRAP.md) describes it). Twice that same code took minutes in the app where the tool took seconds. If
your app is slower than a test program with the same library, look for these two first:<!-- src: Unwrap app sources; NativeArchives/ARCHITECTURE.md -->

- **The system thinks that the work isn't urgent.** An app without a window in front runs at background priority, and
  then macOS uses only the efficiency cores. Xcode's `.xip` took minutes. Two things are needed: start the work with the
  priority `.userInitiated` ([Part I](#counting-time-and-priority)), and hold a `ProcessInfo.beginActivity` with that
  option as long as it runs. `ps -M -p PID` shows the priorities of a program's threads.
- **The release build is measured for test coverage.** A scheme that Xcode made by itself can have coverage switched on
  for release builds as well, packages included. Every block of code then increments a counter, 24 threads share the
  counters, and a codec's loop has three times as many instructions. `otool -l APP | grep __llvm_prf_cnts` finds it, and
  our build fails if it does.
<!-- src: Unwrap/Unwrap/LiveArchiveExpander.swift; Unwrap build script and scheme; AGENTS.md "The Disk package and the Nunarchiver app" -->

A third setting is worth a look in every new project: Xcode's templates put all code on the main actor unless it says
otherwise (`SWIFT_DEFAULT_ACTOR_ISOLATION`). For code that computes, set it to `nonisolated`.<!-- src: AGENTS.md "New Xcode projects turn off the MainActor default" -->

#### BinaryParsingComparison: what porting swift-binary-parsing taught

Apple's library `swift-binary-parsing` has the same aim as Bytes: reading binary data safely, field by field, from a
span (its cursor is called `ParserSpan`). Two libraries with one aim are a chance to see which decisions cost speed. So
we
wrote its published examples again with Bytes, building the same results, and compared the two on every test file.<!-- src: OPTIMIZATION-old.md "swift-binary-parsing's examples, ported to Bytes"; BinaryParsingComparison/RESULTS.md -->

Reading integers of the usual sizes is the same in both: one check, one load. The list of files in a ZIP archive, read
field by field, takes Bytes 8.6 µs and `ParserSpan` 17. The machine code shows two reasons:<!-- src: BinaryParsingComparison/RESULTS.md "Why" -->

1. **A slice that is made in a function of its own.** "Give me the next 46 bytes as a span" is a call there. After it,
   the compiler no longer knows that the span has 46 bytes, and checks every field in it again.
2. **Errors that say where they happened.** Each error carries the position of the read that failed, so every read has
   error code of its own. The function is 2.2 times as large, and values that should be in registers go to the stack. In
   Bytes all failing reads jump to one place. The position isn't lost: a read that fails doesn't move the cursor, so it
   still stands where the trouble is.

Neither is a flaw of the design. With a patch of 161 lines that lets the compiler see through the slices, `ParserSpan`
comes to 1.08 times Bytes' time.
<!-- src: BinaryParsingComparison/COMPARISON.md "Same work, only the library differs" (bpc-1206-final, M3 Ultra) -->

**The largest distance is a question that is asked too often.** Formats such as ELF (programs on Linux) exist in both
byte orders, and say in their first bytes which one they use. The obvious parser keeps that as a value and gives it to
every read, so every read asks: this order, or that? Bytes makes the byte order a part of the cursor's *type*. The
parser looks once, and calls one of two versions of the same generic function, in which the order is a constant. Since
the question costs something for each field, the distance grows with the number of fields. Compare the first two rows,
in
instructions:<!-- src: OPTIMIZATION-old.md "swift-binary-parsing's examples" "The main gap is the byte order" and table (M1 Max) -->

| Workload | Example (`ParserSpan`) | Bytes | Ratio |
|---|---|---|---|
| ELF, helloworld (352 B, 5 headers), instructions | 8,600 | 4,877 | 1.76 |
| ELF, swift-help (65 headers) | 29 K | 9,013 | 3.17 |
| PNG, antelope.png (4.6 MB, 281 image chunks) | 1,411 K | 1,382 K | 1.02 |
| PCAPNG, 1,000 packets | 4,870 K | 4,090 K | 1.19 |
| Property list, 1,000 records | 30 M | 22 M | 1.36 |
| MQTT PUBLISH, 10,000 packets | 4,076 K | 2,900 K | 1.41 |
<!-- src: BinaryParsingComparison/COMPARISON.md "Results", both tables (bpc-1206-final and -final-elf, M3 Ultra) -->

Where the work is copying, as in a PNG file with its 281 pieces of 16 KB, the library makes no difference.<!-- src: OPTIMIZATION-old.md same -->

The comparison went both ways. Writing the examples showed what Bytes lacked, such as strings that end with a zero byte,
and records in whichever byte order the cursor has. It also showed a weakness of ours. If a closure captures the cursor,
the cursor lives in memory ([section 1](#1-keep-hot-state-in-registers)). That slows both libraries, and Bytes more,
since its cursor has more state to check.<!-- src: OPTIMIZATION-old.md "What the ports taught about Bytes"; BinaryParsingComparison/RESULTS.md "Adopted into Bytes", "A Bytes caveat this exposed" --><!-- src: BinaryParsingComparison/COMPARISON.md "Recommendations, in order" -->

### 12. Case study: HTTPBytes

The sections so far take a technique and show where it paid. This one runs the other way: it follows one program from
the first experiment to the end, and looks at what each step taught. The program is `HTTPBytes`, which reads and writes
HTTP. An HTTP message is a **head** (a request or status line, and a list of named **fields** such as `Host:
example.com`) and a body. HTTP/1.1 sends the head as lines of text. HTTP/2 and HTTP/3 send it in binary form, with the
fields compressed.

[Fast HTTP networking in Swift](../HTTPBytes/WRITEUP.md) explains the protocols and the whole design. This section is
about the method: how we chose between designs, what made the chosen one faster, and what didn't. Where a step is
explained there, a link leads to it.
<!-- src: HTTPBytes/WRITEUP.md -->

**Two machines.** The results ([below](#the-whole-result)) are the M3 Ultra's. The steps that led there were measured on
an Apple M1 Max, and each table of steps says so: read those for the change from one row to the next.<!-- src: HTTPBytes/RESULTS.md round 2 sections (baselines r2-qpack-before, r2-qpack-after, r2-fields-1, r2-fields-3, r2-payload-1); Bytes/Benchmarks/RESULTS-zstd-encoder.md header (M3 Ultra); HTTPBytes/RESULTS.md header (M1 Max, 8 performance and 2 efficiency cores, macOS 27.2, Swift 6.4 / Xcode 27.3; "Benchmarks are in their own package"); HTTPBytes/WRITEUP.md header (baseline final-1); Bytes/OPTIMIZATION.md "The second machine" (M1 Max core 1.31x as long as an M3 Ultra core) -->

The libraries we compare with are the fastest we could find. Three matter for what follows: **picohttpparser** and
**llhttp**, in C, which many servers use, and **cursed-http**, also in C, which has the same design as ours. The inputs
are real: 401 request heads (580 bytes on average), 383 response heads (953 bytes), and the heads of a browser that
loads the 1,000 most visited sites (the "top-1k" rows).<!-- src: HTTPBytes/RESULTS.md header (corpus: 401 requests, 580 B average; 383 responses, 953 B average) and "2026-11-23: HTTP/1 heads against cursed-http" (top-1k: 3,533 requests, 2,054 response heads); HTTPBytes/WRITEUP.md "How it was measured" (references built the same way) -->

#### Prototype the scanning strategy before the API

A parser of text spends its time looking for the characters that end things, here colons and line ends. How it looks is
the one decision that is hard to change later, when an API and a hundred tests stand on it. So we wrote parsers that do
nothing else, threw them away afterwards, and ran them on the 401 real heads first. Design A searches each line for its
next delimiter, 16 bytes at a time. Design B tests 64 bytes at once, keeps the answers as bits, and then walks over the
bits. Compare the last two columns, which disagree (M1 Max):<!-- src: HTTPBytes/RESULTS.md "The design, from three prototypes (phase 0.5)" -->

<!-- viz: opt-tech-b-http-proto -->
| Strategy | ns per head | instructions per byte | cycles per byte |
|---|---|---|---|
| A. Scan each line for its delimiters (16-byte `firstByteOffset` tests) | 168 | **2.62** | 0.93 |
| B. **Structural index**: classify 64-byte blocks into bitmasks once, walk them with `ctz` | **112** | 3.18 | **0.62** |
| picohttpparser (scalar on ARM: its fast path is SSE4.2) | 225 | 7.81 | 1.23 |
| llhttp (a generated state machine) | 220 | 6.55 | 1.20 |
<!-- /viz -->
<!-- src: HTTPBytes/RESULTS.md "The design, from three prototypes" table (rows A, B, picohttpparser, llhttp) -->

A runs 18% fewer instructions than B and takes 50% more cycles. Lines in a head are 15 to 40 bytes long, all different,
so a search ends after one, two, or three rounds, and the processor guesses wrong again and again ([branch
misprediction](FOUNDATIONS.md#15-branches-prediction-and-mispredicts)). B has nothing to guess. Testing 64 bytes takes
the same instructions whatever they are, and finding the next 1 in the result is a single instruction. Whoever counts
instructions chooses the wrong design, and would have built a library on it. **Prototype the one decision that you can't
take back, on real input, and judge by cycles.**<!-- src: HTTPBytes/RESULTS.md "The design, from three prototypes" ("A runs fewer instructions and more cycles: its many short scans (header lines are 15–40 bytes) mispredict"); the 18% and 50% are 2.62/3.18 and 0.93/0.62 from the table above -->

The experiment also answered a question about the API. B only moves forward and needs only the current 64 bits, so such
a parser can stop anywhere and go on later, without memory for each message. That is why it can report each field as it
comes.<!-- src: HTTPBytes/RESULTS.md "A field line is then…" ("The walk only moves forward, so the parser keeps the current block's masks, not an index: no memory per head"); HTTPBytes/WRITEUP.md "API shape" (streaming events) -->

#### The structural index, walked with `ctz`

Design B is called a **structural index**, and the idea comes from simdjson, a JSON parser. One 64-bit number has a bit
for each of 64 input bytes, and a 1 marks a byte that matters. Every question about those bytes is then arithmetic on
one register. Counting the zeros before the first 1 (**`ctz`**) gives the next delimiter. For an HTTP head two such
masks are enough. One marks **stops**, the control characters, among them the CR LF at a line's end. The other marks
bytes that a field's name may not contain. The first of those has to be the colon, and that is the whole check of a
name.

```mermaid
flowchart LR
    A["input bytes"] --> B["64-byte block, four 16-byte loads"]
    B --> C["ByteBlock masks: stops and non-token bytes"]
    C --> D["walk: shift the mask, count trailing zeros"]
    D --> E["events: request line, each field, head end"]
    E --> F["a caller acts on each event, or HTTPFieldStore keeps them"]
    D -->|"a line crosses the block"| B
```

<!-- viz: opt-tech-b-http-block -->
One 64-byte block of a request, walked in four steps (`GET /index.html HTTP/1.1`, `Host: example.com`, `Accept: */*`,
and an empty line, then the first bytes of the next request):

| Step | Scan | Result |
|---|---|---|
| Request line | first set stop bit from bit 0 | bit 24 (CR); LF at 25 |
| `Host` field | first non-token bit from 26; first stop from 32 | bit 30 (the colon); bit 43 (CR) |
| `Accept` field | first non-token bit from 45; first stop from 53 | bit 51 (the colon); bit 56 (CR) |
| End | a stop at the line's first byte, 58 | CR LF ends the head: 60 bytes |
<!-- /viz -->
<!-- src: computed from the example head by the figure (the same classification as HTTPBytes' `isStop` and token tests: HTTPBytes/Sources/HTTP1/HeadScanner.swift, HTTPBytes/Sources/HTTPBytes/Method.swift `controlOrDelete`); the layout follows the published HTTPBytes page's block diagram -->

The Swift code of this walk is in [section 4.2 of the HTTP page](../HTTPBytes/WRITEUP.md#42-the-walk-line-by-line). In
Bytes the tool for it is [`ByteBlock`](#byteblock-64-bytes-tested-into-one-mask): 64 bytes in, one mask out.

What does it cost? Here is the machine code of the loop that looks for the end of a very long line, block by block. The
first half compares 64 bytes, the second gathers the 64 answers into one number:

```asm
; x0 = the head's base address, x2 = the current block's byte offset, x9 = the last offset to try. v0 = 0x20 in every
; lane, v1 = 0x7F in every lane, v2 = the bit weights. `<L8>`, `<L3>`, `<L0>` are labels (addresses elsewhere in the
; function; `<L0>` is the loop's top). `.16b` means sixteen byte lanes: the instruction works on every lane at once.
; `cbnz` and `tbnz` test a register directly; `b.ge` reads the flags the `cmp` before it set.
farStop_loop:                         ; one 64-byte block per iteration; 30 instructions
    tbnz   x2, #0x3f, <L8>            ; test bit 63 of x2 (the sign) and branch if set: the `byteBlock` precondition
                                      ;   (offset >= 0), never taken here
    add    x8, x0, x2                 ; x8 = the block's address
    ldp    q3, q4, [x8]               ; bytes 0-31 into v3, v4 (two 16-byte loads in one instruction)
    ldp    q5, q6, [x8, #0x20]        ; bytes 32-63 into v5, v6
    cmhi.16b v7, v0, v3               ; per lane, v7 = 0xFF where 0x20 > byte (unsigned): byte < 0x20 ...
    cmeq.16b v3, v3, v1               ; ... v3 = 0xFF where byte == 0x7F (v1 holds 0x7F) ...
    orr.16b  v3, v7, v3               ; ... the two ORed: three instructions per 16 bytes, twelve in all
    ...                               ; the same three for q4, q5, q6
    mov.16b  v7, v2                   ; copy the bit weights (1, 2, 4 ... 128, twice per vector) into v7
    and.16b  v3, v3, v7               ; AND each lane with its bit weight
    ...                               ; four of these, one per vector
    addp.16b v3, v3, v4               ; pairwise adds sum the weighted lanes: three rounds
    addp.16b v4, v5, v6               ;   (a lane's bit lands in its byte position)
    addp.16b v3, v3, v4               ; second round
    addp.16b v3, v3, v3               ; last round: the 64 mask bits are in the low half of v3
    fmov   x8, d3                     ; move the low 64 bits of v3 to x8: the 64-bit mask, in a general register
    cbnz   x8, <L3>                   ; x8 != 0: any stop in the block? then leave the loop
    add    x2, x2, #0x40              ; next block: offset += 64 (0x40)
    cmp    x9, x2                     ; compare the last offset with the new one
    b.ge   <L0>                       ; last >= offset (signed): go around again
```
<!-- src: disassembly of HTTP1's farStop(_:from:), release build (30 instructions; 48 with checked block loads: HTTPBytes/RESULTS.md "Bytes' block loads and cmeq matching"); 12 vector operations per 64 bytes: HTTPBytes/Sources/HTTPBytes/Method.swift controlOrDelete doc -->

That is a third of an instruction for each byte, and no branch until the answer is known.

The loop has 30 instructions, and it once had 48. Each of the four loads checked that it stayed inside the buffer,
though one check in front covers all four. The compiler didn't see that. `ByteBlock` now checks once and then loads
unchecked, which took 3 to 18% of the instructions off every kind of head, and nothing in the parser had changed.
**Checks that can't fail still cost**, and removing them belongs into the tool, where its one precondition can be seen
and tested
([section 2](#checked-offset-loads-do-not-fold-into-an-enclosing-check)).<!-- src: HTTPBytes/RESULTS.md "2026-11-25: Bytes' block loads and `cmeq` matching" ("`farStop` loop: 48 → 29 instructions a block"; table rows request heads 586 K → 501 K (−15%), response heads −12%, 1,000 × 20 fields of 128 B −18%); LESSONS.md "Block loads, `cmeq`, and dense candidates (2026-11-25)" first bullet ("Checked offset loads don't fold into an enclosing check … HTTPBytes' `farStop` 48 instructions a block, 29 unchecked") --><!-- src: the farStop listing above: 4 cmhi + 4 cmeq + 4 orr = 12, 4 and + 4 addp = 8, 1 fmov; 21 divided by 64 bytes = 0.33 -->

#### From the prototype to a library: inlining, memory, unchecked loads

The prototype took 0.62 cycles a byte. The first version of the real library, with an API around the same algorithm,
took 1.12. Nothing in the source looked slow. The whole difference was in what the compiler made of it, which is the
subject of sections [1](#1-keep-hot-state-in-registers) and [5](#5-inlining-and-specialization). Each row adds one
change to the ones above it. The largest step is the one in bold (M1 Max):

| Change | ns per head | instructions per byte | cycles per byte |
|---|---|---|---|
| Straightforward library version (events, name lookup per field) | 202 | 6.69 | 1.12 |
| Scanner `next` and `fieldLine` `@inline(always)` (they were calls) | 202 | 5.78 | 1.09 |
| *(lookup switched off, to measure it)* | 187 | 4.73 | 1.00 |
| `next(in:)` `@inline(always)` into the caller's loop | 180 | 3.88 | 0.96 |
| Mask building a **static function returning values** | 153 | 3.71 | 0.84 |
| Unchecked byte loads where the offset is proven in range | 150 | 3.43 | 0.80 |
| *(lookup back on)* | 165 | 4.51 | 0.88 |
| Field-name hash on two 8-byte words | 157 | 4.17 | 0.84 |
<!-- src: HTTPBytes/RESULTS.md "Getting the library to the prototype's speed" table (all eight rows, in order; rows 3 to 6 were measured with the name lookup off, so the 1.12 and 0.84 endpoints are the two with it on) -->

The function that makes the mask was a `mutating` method, and too large to be compiled into the loop. A call that may
change a struct needs the struct in memory. So the parser's position, its mask, and its limits were stored before each
call and loaded after it, and because of this one call they lived in memory for the whole loop. As a `static` function
that takes the bytes and *returns* the mask it does the same work, and the parser stays in registers: 0.96 to 0.84
cycles a byte. Forcing the method into the loop instead made it worse (0.98), since then something else no longer
fit.<!-- src: HTTPBytes/RESULTS.md same table rows 4 and 5, and "Forcing the mask builder itself inline made it worse (0.98): the mutating wrapper around it was then left out of line" -->

#### Seven steps past cursed-http

At this point the library was ahead of picohttpparser, and far behind cursed-http, a parser in C with the same design:
491 cycles for a request's head against 275. When two programs have the same idea and one needs almost twice the time,
the other's details are worth studying. Seven steps followed. The table has cycles for one head (M1 Max), for the 401
requests (`req`), the 383 responses (`resp`), requests of 38 bytes (`tiny`), and heads with 20 fields of 1 or 128 bytes
(`f1`, `f128`). Look down the first column:<!-- src: HTTPBytes/RESULTS.md "2026-11-23: HTTP/1 heads against cursed-http (baseline http1-opt)" step table: Start row (req 491), cursed-http row (req 275); cursed-http's README claim: same section, first paragraph -->

<!-- viz: opt-tech-b-http-steps -->
| Step | req | resp | tiny | f1 | f128 |
|---|---|---|---|---|---|
| Start | 491 (2,407 instr.) | 807 | 107 | 774 | 1,714 |
| 1. Walk reorganized: find a line's end first; the name from one 16-byte nibble mask; methods and `HTTP/1.x` as word compares | 367 | 643 | 68 | 563 | 1,355 |
| 2. Exact (slow) paths take and return values; the walk inlined | 333 | 590 | 61 | 495 | 1,221 |
| 3. Known names looked up only when asked | 335 | 529 | 62 | 520 | 1,363 |
| 4. The target scan moved out of line | 306 | – | 55 | 429 | – |
| 5. Line stops are just controls or DEL | 279 | 447 | 55 | 406 | 913 |
| 6. The target scan also builds the first block's stop mask | 274 | 448 | 50 | 366 | 912 |
| 7. Masks from four plain loads, not `ld4` | **258** | **426** | **52** | **365** | **788** |
| cursed-http | 275 | 366 | 47 | 353 | 1,028 |
| picohttpparser | 711 | 1,055 | 62 | 651 | 2,590 |
<!-- /viz -->
<!-- src: HTTPBytes/RESULTS.md "2026-11-23: HTTP/1 heads against cursed-http" step table, rows Start, 1 to 7, cursed-http, picohttpparser (columns req, resp, tiny, f1, f128; the instruction count in the Start row is the table's (2,407)); step descriptions condensed from the same rows -->

Four of these steps teach something for other parsers:

- **Step 1: let the lines overlap.** The first version read a line from left to right: name, colon, value, end. Only
  then did it know where the next line begins. Now it finds the line's end first, from the mask. So the processor can go
  on to the next line while it is still checking this one's name ([section 7](#7-branches-and-data-dependent-work) has
  the principle). Of all steps this gave the most.
- **Step 2: rare paths take values and return values.** A rare case in a function of its own is good. As a `mutating`
  method it keeps the parser in memory even when it is never called, as above.
- **Step 5: ask a simpler question, and sort out the rest later.** A tab is a control character that a value may
  contain. Leaving it out of the mask takes 20 vector operations for 64 bytes, and a mask of *all* control characters 12.
  Tabs are rare, so the walk stops at one now and then, sees that it is harmless, and goes on.
- **Step 7: fewer instructions can be slower.** There is an instruction that loads 64 bytes already sorted for making a
  mask (`ld4`), which cursed-http uses. It saves 5% of the instructions and costs 5 to 16% more cycles here. Everything
  waits for the mask, and `ld4` delivers it later than four plain loads.<!-- src: HTTPBytes/RESULTS.md "What was kept and why" bullet "ByteBlock stays in byte order (Bytes)" ("5% fewer instructions and 5–16% more cycles"; "ld4 loads 64 bytes in 2 cycles against 1.33 for four plain loads (Tools/cpu-probe insn ld4, new rows)") and step 5's description in the step table -->

After these steps ours was ahead on requests and long fields, and 16% behind on responses. Responses have very long
lines, which cross from one block into the next, and whether a line does is a branch that nobody can predict.
cursed-http avoids it by testing several blocks ahead. So we did the same, and it was worse, twice:<!-- src: HTTPBytes/RESULTS.md "2026-11-23: HTTP/1 heads against cursed-http" "Final, per head (ns, cycles)" table, cycle halves of rows 401 requests, 383 responses, top-1k requests, top-1k responses, 20 fields of 128 B, tiny requests (38 B) -->

| Idea (cycles for a head, M1 Max) | Requests | 38 bytes | Fields of 128 bytes |
|---|---|---|---|
| Masks for 5 blocks at a time | 279 → 312 | 55 → 86 | 913 → 1,382 |
| A ring of 8 blocks' masks, 4 tested ahead | 279 → 350 | 55 → 92 | 913 → 1,414 |
<!-- src: HTTPBytes/RESULTS.md "Tried and not kept (cycles per head)" table, rows 1 and 2 -->

Every head pays for blocks that lie past its end, and only long lines gain. **A technique from a library that wins on
its own input is a guess about yours.** What did close the gap is
[below](#two-http1-gaps-and-what-closed-the-larger-one).

#### The inliner's caller limit

Step 4 made requests faster by taking something *out* of the loop. Every small function had been forced into it, and so
it had grown until the compiler refused to add anything more. What it left out then was a getter of two instructions,
called three times for each field, and each call threw away the tables that the vector registers held. The remedy was to
move a part that runs once for each head, the scan of the request's path, into a function of its own. Requests went from
335 to 306 cycles, and very short fields from 520 to 429. [Section 5](#forcing-has-a-ceiling-the-inliners-caller-limit)
has the rule behind it, and how to notice.<!-- src: HTTPBytes/RESULTS.md step table rows 3 and 4 (req 335 → 306, f1 520 → 429; instruction counts 1,584 → 1,308 for req), and "The inliner's limit is worth knowing beyond this parser" paragraph; note the prose there says −5% and −16%, the table's own rows give −9% and −18% -->

#### Field names: look up lazily, hash two words

A program compares field names all the time: is this `content-length`? About 120 names are well known, and if the parser
says "this is number 17", a comparison of strings becomes one of numbers. Looking every name up while parsing cost a
fifth of the parse, though, and was wasted on programs that ask for two fields of twenty. So the lookup happens when
somebody asks. A program that asks for all pays 44 cycles a head (258 to 302), and one that doesn't pays nothing. **Make
expensive answers lazy when most callers don't ask.**<!-- src: HTTPBytes/RESULTS.md "What was kept and why" first bullet ("Looking every name up while parsing cost 300–400 instructions a request head, a fifth of the parse"; "reading knownName for every field now costs 44 cycles a head (http-corpus requests; 162 on top-1k requests)") and "Final, per head" table (401 requests: 258 and known names 302); HTTPBytes/Benchmarks final-1 rows "HTTP/1 request heads (401 requests, 232 KB)": HTTPBytes 492 K instr., known names 650 K -->

The lookup itself is a **perfect hash**: since the names never change, a program could search for a function that gives
each of them a place of its own. Its key is the name's length and two words of 8 bytes, one from each end ([section 5.1
of the HTTP page](../HTTPBytes/WRITEUP.md#51-names-a-perfect-hash-on-two-words) shows how).<!-- src: HTTPBytes/Sources/HTTPBytes/FieldName.swift init?(caseInsensitive:) doc comment and `words(_:)`, `lookUp(_:)` -->

One detail of it is about branches. How to load the two words depends on the length, and the first version chose with an
`if`. `Host`, `Accept`, and `Connection` fall on different sides, so the guess was wrong each time the side changed, and
that cost 38 cycles a head. Now the *places* to load from are computed, and the loads are always the same four.<!-- src: HTTPBytes/RESULTS.md "The lookup's words without branches" bullet (38 cycles a head: 367 against 329 without); HTTPBytes/Sources/HTTPBytes/FieldName.swift `words(_:)` doc comment -->

#### HPACK: a multi-symbol Huffman table, contiguous tables, cached validation

**HPACK** is how HTTP/2 makes heads smaller: fields that were sent before are sent as a number, and the other strings in
a Huffman code. How it works is in [chapter 6 of the HTTP page](../HTTPBytes/WRITEUP.md#61-saying-it-once). Three things
about its speed hold for other formats too:<!-- src: HTTPBytes/RESULTS.md "2026-11-23: HPACK" "Profile of the decoder (requests): the Huffman loop 66% of samples" -->

- **Let one pass answer two questions.** Two thirds of decoding is the Huffman loop, and a field must not contain NUL,
  CR, or LF, which needs a second look at every character. But the table that turns bits into characters knows them
  already. Each entry has one more bit, which says "one of these is forbidden", and the loop ORs them all together
  ([section
  6.2](../HTTPBytes/WRITEUP.md#62-huffman-decoding-two-characters-a-step)).<!-- src: HTTPBytes/Sources/HTTPBytes/Huffman/HPACKHuffman.swift header comment (14-bit multi-symbol table, 16,384 UInt32 entries, up to 2 symbols an entry, input read as ones, codes longer than 14 bits decoded canonically out of line) and forbiddenFlag; HTTPBytes/RESULTS.md "2026-11-23: HPACK" ("prototype winner: 14-bit two-symbol table"); HTTPBytes/RESULTS.md HPACK section ("NUL, LF, CR flagged by the Huffman table (bit 24 of an entry, ORed per lookup: cursed-http's idea)") -->
- **Keep the verdict with the data.** A field that is used a thousand times was checked a thousand times. Stored in the
  table together with the field, the result of the check took its cost from 43% of decoding to 8%.<!-- src: HTTPBytes/RESULTS.md HPACK "What it took" table row 3 ("decoding and validating the responses: 1,974 K, against 2,408 K before, when validation added 43% to decoding; now 8%") -->
- **Give the usual case a path of its own.** Most fields of a request are the same few, and no special rule is about
  them. Recognized first and written at once, they took writing a request from 2,018 to 765 cycles (M1 Max; [section
  6.5](../HTTPBytes/WRITEUP.md#65-writing-fields-straight-from-text)).<!-- src: HTTPBytes/RESULTS.md "2026-12-27: every hot path against the fastest libraries", table row "HPACK, 401 requests written from text" and "What did it" (plain fields, fields a request always has) --><!-- src: HTTPBytes/WRITEUP.md "HPACK" and "Results at a glance" bullets (28–30% fewer instructions; 2.5–2.7x cursed-http, 14–16x NIOHPACK), checked against HTTPBytes/Benchmarks baseline final-1 rows "HPACK decode (401 requests)", "HPACK decode (383 responses)", "HPACK encode (401 requests)", "HPACK encode (383 responses)" for HTTPBytes, cursed-http, ls-hpack, NIOHPACK (Instructions and Time (wall clock); e.g. encode 401: 244/89 = 2.7, 1,422/89 = 16); HTTPBytes/RESULTS.md HPACK table (ls-hpack 937–2,933 and 139–1,565 mallocs per row, NIOHPACK 1,102–2,416) and "The encoders' indexing policies differ" paragraph (51,813 B against 61,097 B for the requests) -->

#### QPACK: share the core, let the caller hold the blocked streams

**QPACK** is HPACK for HTTP/3, where data can arrive out of order. So a head may refer to a table entry that isn't there
yet, and has to wait ([section 6.6 of the HTTP page](../HTTPBytes/WRITEUP.md#66-qpack-a-table-that-arrives-separately)).
Everything else, the tables, the Huffman code, and the checks, is one piece of code for both.

**Let the owner keep the bytes.** The obvious decoder copies a head that has to wait into a list of its own. But its
bytes are in the connection's receive buffer, and by the rules of HTTP/3 they have to stay there until they are used. So
the decoder only notes which stream waits, and tells the caller when its time has come. Design an API around who has the
bytes already.<!-- src: HTTPBytes/RESULTS.md QPACK "Blocked streams are held by the caller, not copied" bullet; HTTPBytes/Sources/HTTP3/QPACKDecoder.swift doc comment (begin(_:stream:), nextUnblockedStream()) -->

**A limit finds what nobody looks for.** Our benchmark for decoding allows no allocations, and it failed: there was one
for every field that was sent in full. Nothing in the code says so. A pointer is set in one of two branches, and a span
then borrows it:

```swift
// The shape that was boxed (illustrative): a `var` assigned in branches, then borrowed by a span.
var name: UnsafeRawPointer
if nameReference == 3 { name = decodedString.address } else { name = entry.name }
let span = RawSpan(_unsafeStart: name, byteCount: nameCount)     // the borrow makes `name` a heap box
```

The compiler puts such a variable on the heap. Written as constants that each path sets once, it stays in a register:

```swift
// QPACKDecoder.literal: constants set once on every path, so nothing is boxed.
let name: UnsafeRawPointer
let nameCount: Int
if nameReference == 3 { unsafe name = address; nameCount = string.count /* … */ } else { /* … */ unsafe name = entry.name }
```

Decoding the 401 requests went from 5,190 K to 2,505 K instructions. We had met this box before ([Technique
9](#technique-9-a-var-pointer-borrowed-by-spans-is-heap-boxed) in section 6), and wrote it again all the same. Knowing a
trap isn't what keeps you out of it. A test that fails is.<!-- src: HTTPBytes/RESULTS.md QPACK "What moved the numbers" table (static: first version 5,190 K; literal step as lets 2,505 K; @inline(always) 2,333 K) and the paragraph "Before the box was found, a head-to-head of the Huffman decoders on the corpus' 9,502 strings (a throwaway driver) showed HTTPBytes' at 282 µs a pass against cursed-http's hh_decode_f at 454"; HTTPBytes/Sources/HTTP3/QPACKDecoder.swift literal(...) lines 660–668 (the real constants); AGENTS.md "HTTPBytes as a whole" bullet "A var pointer assigned in branches and borrowed by a span is heap-boxed again"; NativeAEA/RESULTS.md SegmentStream box -->

#### Structured Fields as iterators

Newer fields, such as `Priority: u=2, i`, share a grammar with dictionaries, lists, and numbers in it ([section 5.4 of
the HTTP page](../HTTPBytes/WRITEUP.md#54-structured-fields)). The natural result of parsing one is a tree of Swift
values: a dictionary, with an array in it, with strings in that. Each of these is an allocation, and most programs want
one member, once. So ours is an iterator. Each step reads and checks one member and gives it out as a view of the
field's bytes:<!-- src: HTTPBytes/Sources/HTTPBytes/StructuredFields.swift HTTPStructuredDictionary (next(), lastValue(forKey:), ~Escapable) and HTTPStructuredList; HTTPBytes/WRITEUP.md "5.4 Structured fields" -->

```swift
var dictionary = HTTPStructuredDictionary(fieldValue)
while let member = try dictionary.next() { … member.key, member.value … }   // views of fieldValue's bytes
```

On an M1 Max 1,000 dictionaries of seven members take 196 µs, and 22,000 in the library that builds the tree, with
208,000 allocations. That isn't quite fair, as a tree can be kept and asked twice. But it is MQTT's result again
([section 11](#mqtt-views-per-type-dispatch-and-not-decoding-twice)): most of the time of a parser that returns values
goes into making the values.<!-- src: HTTPBytes/Benchmarks baseline final-1 rows "Structured Fields: 1,000 dictionaries (7 members)" (HTTPBytes 196 µs, 3,664,000 instr.; swift-http-structured-headers 22,000 µs, 368,000,000, 208,000 mallocs), "1,000 lists (5 members)" (137 vs 14,000 µs), "1,000 Priority fields" (23 vs 3,011 µs); ratios 22,000/196 = 112, 3,011/23 = 131; HTTPBytes/WRITEUP.md "Structured Fields and Priority" (1,607 parse cases and 553 serialization cases) -->

#### Content codings: chunk slices straight in, a carry buffer, reset per body

A server often sends a body compressed, and in chunks with a size line before each. The compressed data is therefore cut
into pieces at places that mean nothing to it, in the middle of a Huffman code for example. Collecting the pieces first
would copy the whole body. Instead each chunk goes directly into the decoder, where it lies. Only when the decoder stops
short of a chunk's end, because the next symbol is cut in two, are the few bytes left put into a small buffer, in front
of the next chunk. 1 MB of gzip in chunks of 4 KB takes 530 µs that way, and 526 in one piece (M1 Max).<!-- src: HTTPBytes/Sources/HTTPPayload/ContentCoding.swift HTTPContentDecoder doc comment and `carryCapacity` (132 << 10); HTTPBytes/Benchmarks baseline final-1 rows "Body 1 MB text, gzip, chunked in 4 KB" (530 µs), ", whole: HTTPBytes content decoder" (526 µs); HTTPBytes/RESULTS.md final-1 section ("The chunked path adds 0.8% to decoding the body") -->

A connection makes its decoder once and resets it for each body, so after the first nothing is allocated. This is the
workspace of [section 6](#technique-1-workspaces-allocated-once): make things when the connection begins, and clear them
when a message does. [Chapter 12 of the HTTP page](../HTTPBytes/WRITEUP.md#12-content-codings) has the rest.<!-- src: HTTPBytes/Benchmarks baseline final-1 row "Allocations:Body_chunked_gzip" (Malloc 6); HTTPBytes/RESULTS.md final-1 section "Allocations" paragraph ("A fresh decoder per body costs 5 allocations against 1 MB of output"; "a connection's decoder reset per body allocates nothing after the first body of each coding (gate 0 …)"); the post-reset gate of 0 is in HTTPBytes/RESULTS.md and WRITEUP.md, not in the final-1 baseline -->

#### Correctness: other implementations' suites, exactly accounted for

Every step above changed code that had passed its tests, and a fast path that is wrong for one input in a million passes
them too. Three things found what our own tests didn't. The test suites of other libraries found 11 gaps. A comparison
of each version with the one before, on 1.6 million inputs, found a search that skipped a block. [Section
13](#13-measuring-honestly) describes both.<!-- src: HTTPBytes/WRITEUP.md "14. How correctness is established" ("The suites found 11 real gaps"); HTTPBytes/RESULTS.md "2026-11-23: HTTP/1 heads against cursed-http" intro (old-versus-new differential, 1.6 million inputs); AGENTS.md "HTTP/1 heads against cursed-http" bullet ("found a scan that skipped a block on its first run") -->

The third was somebody who wanted to break it: a reviewer who got the code and not our reasons. Two rounds found 15
defects, each of which became a test. One kind matters for speed. Given one byte at a time, four of the parsers read
their input again from the start each time, which is quadratic, and one never ended. **Feed every parser that accepts
pieces one byte at a time, with a time limit.** ([Chapter 14 of the HTTP
page](../HTTPBytes/WRITEUP.md#14-how-correctness-is-established) has the others.)<!-- src: HTTPBytes/WRITEUP.md "14. How correctness is established"; HTTPBytes/RESULTS.md reviews (15 confirmed defects; the four quadratic re-scans, one of which looped forever); AGENTS.md "HTTPBytes as a whole" bullets "An adversarial review agent given the code, not the conclusions" and "Every incremental parser needs a 'fed a byte at a time' test with a time limit" -->

And a check can be too strict. Testing each request's path against the letter of the standard refused 52 of the 401 real
requests, since browsers do send brackets, and cost 15 to 69% in cycles. It is an option now, and off. Try a rule on
real traffic before you make it the default.<!-- src: HTTPBytes/RESULTS.md "Request-target validation is an option, off by default" bullet (http-corpus requests 236 → 272 cycles (+15%), top-1k requests 657 → 1,113 (+69%); "it rejects real traffic: 52 of http-corpus's 401 requests") -->

#### The whole result

This is where the steps led: nanoseconds for one unit of work on one core of an M3 Ultra, the least of 15 rounds in
turn. HTTPBytes is first in 35 of the 39 rows of the comparison. The table has the ones that matter most, and three in
which another library is first:

<!-- viz: opt-tech-b-http-bars -->
| Workload | HTTPBytes | Fastest other | Others |
|---|---|---|---|
| HTTP/1: 401 real request heads, a head | **52.0** | verilith-http 71.9 | cursed-http 73.6, httparse 111, picohttpparser 167, llhttp 173 |
| HTTP/1: 383 real response heads, a head | **87.6** | cursed-http 101 | verilith-http 133, httparse 184, picohttpparser 254, llhttp 271 |
| HTTP/1: top-1k, 3,533 request heads, a head | **108** | cursed-http 159 | httparse 251, picohttpparser 359, llhttp 364 |
| HTTP/1: top-1k, 2,054 response heads, a head | **152** | cursed-http 167 | verilith-http 230, httparse 334, llhttp 475, picohttpparser 519 |
| HTTP/1: tiny requests of 38 B, a head | 11.9 | **hparse 5.86** | cursed-http 10.6, httparse 14.1, picohttpparser 14.6, llhttp 36.8 |
| HPACK decode, 401 requests, a section | **233** | cursed-http 312 | ls-hpack 416, nghttp2 562 |
| HPACK encode, 401 requests, a section | **193** | nghttp2 297 | ls-hpack 385, cursed-http 423 |
| QPACK decode, 401 requests, 4 KB table, a section | **219** | cursed-http 319 | ls-qpack 405, nghttp3 612 |
| QPACK encode, 401 requests, 4 KB table, a section | **220** | nghttp3 380 | cursed-http 410, ls-qpack 1,402 |
| HTTP/2 client: one request and its response | 178 | **cursed-http 172** | nghttp2 366, Rust's h2 1,050 |
| HTTP/3 client: one request and its response | **203** | nghttp3 454 | |
| Body in chunks of 64 B, a chunk | **1.59** | httparse's sizes 3.47 | cursed-http 4.79 and picohttpparser 5.82 (both copy), llhttp 6.95 |
| Body in chunks of 16 B to 4 KB, varied, a chunk | 7.03 | **httparse's sizes 5.15** | cursed-http 13.0 and picohttpparser 19.4 (both copy), llhttp 20.1 |
<!-- /viz -->
<!-- src: HTTPComparison/RESULTS.md "2026-12-31: everything on the M3 Ultra" (each cell's first number), tables "HTTP/1 heads", "HPACK decoded", "HPACK encoded", "QPACK decoded", "QPACK encoded", "HTTP/2 client", "HTTP/3 client", "Chunked body, 1 MB" -->

Where it is behind: on requests of 38 bytes, where hparse checks less and takes half the time; on HTTP/2's exchanges by
3% in time (the cycles are level); and on chunks whose sizes vary, where httparse reads the sizes and decodes no body.
[Section 15.1 of the HTTP page](../HTTPBytes/WRITEUP.md#151-the-protocol-code-against-c-c-rust-and-zig) has the whole
comparison, in cycles.

#### Two HTTP/1 gaps, and what closed the larger one

After the seven steps cursed-http was still ahead on responses, and on tiny heads. What closed the first gap wasn't the
idea that we had copied from it.

**An idea that lost.** Much of a response is in very long lines: 44% of the bytes are in lines of 512 to 1,023. Nothing
in them ends before the end, so why look so closely? cursed-http has a function that asks a cheaper question about a
large piece, "is there *any* control character in the next 256 bytes?", and skips it whole. We tried that in four ways.
The best of them took 443 cycles for a response, and without it we had 433 (M1 Max). Our exact loop takes only 30
instructions for 64 bytes, so the questions cost more than they save.<!-- src: HTTPBytes/RESULTS.md "Skip windows for long lines" (44% of http-corpus responses' bytes in 231 lines of 512–1,023 bytes; table: resp 433 before; 449, 443, 444, 445) -->

**How to try an idea without breaking the loop.** Two of the four ways measured something else. The new question was put
*into* the loop, as a second exit, and the compiler turned one loop of 29 instructions into two nested ones with 85.
The result was slow, and said nothing about the idea. Let the loop end early instead, here after three blocks, and call
the new code behind it. The loop keeps its shape, and the difference is the idea's own.<!-- src: HTTPBytes/RESULTS.md "Two codegen lessons on the way: adding a call to `farStop` left `RawSpan.byteCount` an out-of-line call in it, and a loop with a second exit for '3 blocks done' became nested duplicated loops (85 instructions with calls against 29)"; AGENTS.md "Don't give a hot loop a second exit or a new call to test an idea" (the cap `min(count - 64, block + 128)`) -->

**The idea that won** was more of step 1. A line's end and its name's end can both be read off the masks. So the parser
takes them from there, and looks at the characters themselves afterwards, while the next block is being loaded. Lines
overlap with lines, and blocks with blocks. That took responses from 434 to 371 cycles, and requests from 267 to 234 (M1
Max). In the table above, from the M3 Ultra, ours is ahead of cursed-http on all four collections of real heads. How a
line that crosses a block is handled now is in [section 4.3 of the HTTP
page](../HTTPBytes/WRITEUP.md#43-where-a-line-crosses-a-block).
<!-- src: HTTPBytes/RESULTS.md "2026-12-27: every hot path against the fastest libraries", table rows "Response heads, 383", "Request heads, 401", "Request heads, top 1,000 sites", and "What did it", bullet "Heads" (`walkedField`) -->

#### Bodies as pipeline stages, and why a body is one stage

In Bytes, a decoder is a **stage**: bytes in, bytes out, and two stages can be joined into one ([Part
I](#10-pipelines-bytetransform-pipeline-and-why-composition-costs-nothing)). A body that is sent in chunks and
compressed needs two, one that removes the chunks' size lines and one that decompresses. Joining them is one line:

```swift
// The trap (illustrative): the pipeline is finished when its last stage is.
var body = dechunker.then(gzipDecoder)
```

It is also a security hole. Such a pipeline is finished when its *last* stage is ([one end-of-stream
rule](#one-end-of-stream-rule)), and that is the wrong one to ask. The gzip stream can end before the body does. What
follows it inside the body, perhaps a request that an attacker has hidden there, stays in the connection and is read as
the next message. This is **request smuggling**.<!-- src: HTTPBytes/RESULTS.md "round 2, bodies as pipeline stages" ("composing the stages with Bytes' then(_:) finishes the pipeline when its last stage finishes, so dechunker.then(gzipDecoder) ended a body at the gzip stream's end. A body missing its last chunk read as finished, and bytes inside the chunked body after the stream (an attacker's request) were left to be read as the next message: request smuggling"); AGENTS.md "A pipeline ends when its last stage ends: a framing stage must not be followed by one that can end first" -->

So a body is a single stage, `HTTPBodyDecoder`. Only the framing (the chunks, or a stated length) decides where it ends,
and the compressed stream has to end exactly there:

```swift
// From HTTPBodyDecoder's documentation.
var body = try HTTPBodyDecoder(framing: try framing.requestBody(version: line.version, method: method), contentEncoding: encoding)
let progress = try body.transform(unread, into: &output, flush: .none)
```
<!-- src: HTTPBytes/Sources/HTTPPayload/BodyDecoder.swift doc comment (the example is its own) and HTTPBytes/RESULTS.md "HTTPBodyDecoder … finishes only at the framing's end, requires the coded stream to end exactly there (`malformed` for bytes after it or a stream cut short), and hands chunk slices straight to the content decoder (no buffer)" -->

It costs nothing: 535 µs for 1 MB, and 536 with a loop written by hand. The pipeline with the hole takes 527. **When you
join stages, ask which of them knows where the data ends, and let that one decide.**<!-- src: HTTPBytes/RESULTS.md "round 2, bodies as pipeline stages" last paragraph (4,887 K, 536 µs; 4,891 K, 535 µs; 4,813 K, 527 µs; Allocations:Body_decoder_chunked_gzip 0) -->

#### QPACK at ls-qpack's size

Speed is one measure of an encoder, and size the other. The first version of ours was fast, and for 383 responses it
wrote 62,241 bytes where **ls-qpack**, a C library, wrote 53,087. Both keep a table of recent fields, so the difference
is in the choices: which field goes into the table, and what happens to the ones that are about to fall out. ls-qpack's
answers are in [section 6.6 of the HTTP page](../HTTPBytes/WRITEUP.md#66-qpack-a-table-that-arrives-separately). With
them ours writes 53,137 bytes, and takes no longer than before.<!-- src: HTTPBytes/RESULTS.md "2026-11-23: QPACK encoder: draining, Duplicate, names alone" first paragraph and "Step by step" (62,241 → 58,031 → 55,386 → 53,137; ls-qpack 53,087); benchmark rows: 149 → 138 µs -->

What carries over is how such a choice has to be measured. Each rule that we tried looked good in one setting. So we
varied two things: how late the other side's acknowledgments arrive, and whether a head may wait for a table entry. The
table has a few of the settings, in bytes:

| Responses, table of 4,096 bytes | First version | HTTPBytes | ls-qpack |
|---|---|---|---|
| Acknowledged at once, may wait | 62,241 | **53,137** | 53,087 |
| Acknowledged at once, may not wait | 78,764 | **60,688** | 59,850 |
| 16 heads late, may wait | 62,356 | **53,631** | 66,216 |
| 16 heads late, may not wait | 82,276 | 84,389 | 129,724 |
<!-- src: HTTPBytes/RESULTS.md "QPACK encoder: draining, Duplicate, names alone" table (four of its 17 rows: the columns before, after, ls-qpack) -->

One variant saved 1.5% in the first row, and cost 7.6% in the second. Another was equal in the first row, and 30% larger
in the third. Whoever measures only the first row picks the wrong one. **A rule that adapts to its surroundings has to
be measured in several of them.**<!-- src: HTTPBytes/RESULTS.md same section, "Tried and not kept" table and the paragraph after it (zone 3/16: 52,350 and 65,333 against 53,137 and 60,688; a literal for a draining entry: 53,137 and 69,736 against 53,631) -->

#### Dates in four words

Nearly every response has a date, `Sun, 06 Nov 1994 08:49:37 GMT`. A general date parser goes through it character by
character, and Foundation's takes 457 ns. But this format is always 29 bytes long, with everything in its place. Such a
text can be read as a few integers of 8 bytes, and eight characters can be tested by one operation on an ordinary
register. That is called **SWAR** (SIMD within a register; [Part I](#numbers-written-as-ascii-digits) uses it for
numbers). Four loads cover the date. Here is the test for "all of these are digits", for eight bytes at once:<!-- src: HTTPBytes/Sources/HTTPBytes/HTTPDate.swift doc comment ("IMF-fixdate, 29 bytes, is read as four 8-byte words: the fixed bytes checked with masks, the 14 digits with one SWAR test, the month by a perfect hash of its three letters, and the date turned into days without branches (Howard Hinnant's days_from_civil); the day name is checked against the one the date has") and `imfFixdate` (loads at 0, 8, 16, 21) -->

```swift
// HTTPBytes' HTTPDate.nonDigits: the lanes of `word` in `lanes` that aren't ASCII digits (nonzero if any).
// A digit XOR 0x30 is 0-9: its high nibble 0, and adding 6 leaves it 0 too. A carry out of a lane that
// isn't a digit can only make its neighbour fail.
static func nonDigits(_ word: UInt64, _ lanes: UInt64) -> UInt64 {
    let x = word ^ 0x3030_3030_3030_3030
    return (x | (x &+ 0x0606_0606_0606_0606)) & 0xF0F0_F0F0_F0F0_F0F0 & lanes
}
// imfFixdate ORs the fixed-byte differences with nonDigits of each word and tests the whole at once:
guard fixed | digits == 0 else { return nil }
```
<!-- src: HTTPBytes/Sources/HTTPBytes/HTTPDate.swift `nonDigits` (verbatim, comments shortened) and `imfFixdate` (`let digits = nonDigits(first, …) | nonDigits(second, …) | nonDigits(third, …) | nonDigits(fourth, …)`; `guard fixed | digits == 0`) -->

The month is a perfect hash again: its three letters, multiplied by a constant, give a place in a table of 16. No branch
depends on the date. It takes 13 ns on an M1 Max, where Foundation's 457 is from, too ([section 5.2 of the HTTP
page](../HTTPBytes/WRITEUP.md#52-dates) has the M3 Ultra's numbers). The same approach fits every format with fixed
places: times in logs, hexadecimal identifiers, the headers of old file formats.<!-- src: HTTPBytes/Sources/HTTPBytes/HTTPDate.swift `monthSlots` doc comment ("slot `(letters × 26596) >> 28` … holds `letters << 8 | month`"), `month(_:)`; --><!-- src: HTTPBytes/RESULTS.md "round 2, dates and field values" table rows "Date, Last-Modified (3,375): parse" (771 K, 44 µs; 228 instructions, 13 ns per value), "… Foundation Date.HTTPFormatStyle" (27 M, 1,544 µs, 3,807 mallocs; 8,000, 457 ns), "1,000 dates written" (319 K, 20 µs; Foundation 4.4 M, 272 µs, 1,000 mallocs), "1,000 Date fields from HTTPDateCache" (13 K, 1.5 µs); the paragraph on tests and "Deliberate differences: case-sensitive …, a mismatched weekday refused, second 60 accepted as the next minute's first (Go refuses it)" -->

#### Field values as views, scanned with vectors

Each field has a small language of its own: lists with parameters in `Accept`, directives in `Cache-Control`, quoted
strings with escapes ([section 5.3 of the HTTP page](../HTTPBytes/WRITEUP.md#53-lists-cookies-and-the-other-grammars)).
Is it worth using vectors for texts of 20 or 50 bytes? Looking for the end of a word or of a quoted string is a search
for the first byte that doesn't belong, and Bytes has one function for that, which tests 16 bytes at a time:

```swift
// FieldGrammar.tokenEnd: the first byte that isn't a token character, 16 bytes at a time.
return bytes.firstByteOffset(where: HTTPCharacters.nonToken, from: start) ?? bytes.byteCount
// ... and quotedStringEnd: the next quote, backslash, or byte that can't be in a quoted string.
guard let found = bytes.firstByteOffset(where: quotedTextStop, from: position) else { break }
```
<!-- src: HTTPBytes/Sources/HTTPBytes/FieldGrammar.swift `tokenEnd(_:from:)` and `quotedStringEnd(_:from:)` (lines 43–48 and 66–70, condensed); HTTPBytes/RESULTS.md "Vector scans" paragraph ("tokens by HTTPCharacters.nonToken's nibble lookups, quoted strings and entity tags by a search for the next quote, backslash, or byte that can't be there, a host's registered name by one test of 16 bytes at a time … all through Bytes' firstByteOffset(where:) (short values in one overlapping block)") -->

The answer depends on what the field looks like. The table has the instructions for all values of some fields in our
requests and responses, first a byte at a time, then with vectors:

| Field | A byte at a time | 16 at a time | |
|---|---|---|---|
| `ETag` | 372 K | 89 K | −76% |
| `Host` | 2.1 M | 1.49 M | −29% |
| `Content-Type` | 2.1 M | 1.42 M | −32% |
| `Accept-Language` | 333 K | 313 K | −6% |
| `Accept-Encoding` | 24 M, 16,000 allocations | 3.51 M, none | |
<!-- src: HTTPBytes/RESULTS.md "round 2, dates and field values" table (the rows ETag, Host, Content-Type, Accept-Language, Accept-Encoding; columns First version, Vector scans; p50 per iteration over all values, under load: "judge by instructions"); ETag 372 K → 89 K = −76%; 2.1 → 1.49 M = −29%; 2.1 → 1.42 M = −32%; 333 K → 313 K = −6% -->

An `ETag` is one long run of text, and gains most. `Accept-Language` is short words with commas between, and there the
work is the grammar. **Vectors are for runs of text, not for what separates them.**

The last row is something else. Its function was generic over the codings that a server offers, and public, but not
`@inlinable`. So programs called a version of it that works for every type and allocates to do so, and each offered
coding had the list parsed again. [Section 5](#a-public-generic-that-is-not-inlinable-runs-unspecialized) has the
rule.<!-- src: HTTPBytes/RESULTS.md "Accept-Encoding negotiation was generic over `some Sequence` without `@inlinable`: unspecialized, it boxed its iterator (6 mallocs a value), and parsed the list once per offered coding; now inlinable and one pass"; AGENTS.md "A public generic function over `some Sequence` that isn't `@inlinable` runs unspecialized and boxes its iterator" -->

#### What reviewing the field values found

2.6 million made-up inputs had gone through these parsers without a crash. A reviewer still found six defects, because a
crash isn't the only way to be wrong. Two of them are about limits, which fast code has everywhere:<!-- src: HTTPBytes/RESULTS.md "round 2, dates and field values" paragraph "An adversarial review (2.6 M fuzzed inputs through every parser, `HTTPDate` against Foundation on 200 K dates, IPv6 against `inet_pton` on 300 K: no traps, no allocations) confirmed six defects, all fixed with regression tests" -->

- **Room for the answer isn't room for the way there.** A client may ask for several ranges of bytes, and the server
  merges those that overlap, into storage of a fixed size. Of `3-5, 25-41, 4-`, the first two are apart until the third
  joins them. Merged in the order in which they come, this needs room for two ranges, and its answer is one. So with
  little room the request was refused. Order them first, and the storage only ever holds the answer. Test such an
  algorithm against the plain one without a limit, at every size.<!-- src: HTTPBytes/RESULTS.md defect 1 ("It now sweeps the set … so the storage holds only the answer; checked against an unbounded sort-and-merge on 20,000 random sets at every storage size 0–4"); HTTPBytes/Sources/HTTPBytes/Ranges.swift resolve(_:length:into:); AGENTS.md "Merging into bounded storage: sweep, don't insert in arrival order" -->
- **One bad element must not take the good ones with it.** A `Cache-Control` field with one malformed directive was
  refused as a whole, and its `no-store` was lost. A cache would have kept what it must not. That parser now skips what
  it can't read.<!-- src: HTTPBytes/RESULTS.md defect 3 ("One malformed Cache-Control element threw the whole field away, no-store with it: parsing no longer throws; bad elements are skipped, an unclosed quote ends the field there") -->

#### Zstandard bodies

What should a server compress with, if it makes each response anew? Smaller is better for the network, and the time for
it is added to every response. The table has 1 MB of text, compressed with an encoder that is used again (M1 Max).
Zstandard runs with the smaller window of [section 8](#zstandard-encoding):<!-- src: HTTPBytes/RESULTS.md "round 2, Zstandard bodies" first paragraph ("level 3 with a 512 KiB window …") -->

| Coding | Instructions | Time | Mallocs |
|---|---|---|---|
| gzip, level 6 | 138 M | 11.0 ms | 0 |
| br, quality 5 | 183 M | 12.0 ms | 0 |
| zstd, level 3, 512 KiB window | 26 M | 1.7 ms | 0 |
<!-- src: HTTPBytes/RESULTS.md "round 2, Zstandard bodies" table (under load) -->

For a body made while somebody waits, Zstandard is the better choice wherever the client understands it: it takes about
a seventh of the time.<!-- src: HTTPBytes/RESULTS.md same section ("`Allocations:Body_encode_zstd`: 0. Tests: zstd bodies decoded whole and fed 7 and 1,000 bytes at a time, and through the coding-then-chunking pipeline and `HTTPBodyDecoder`") -->

#### Bodies, dates, and compression at a glance

The same in one place, from an M1 Max, the only machine on which these were compared:

| Workload | HTTPBytes | Others |
|---|---|---|
| 1 MB body encoded, zstd level 3 | **1.7 ms, 0 mallocs** | gzip level 6: 11 ms |
| 3,375 `Date`/`Last-Modified` values parsed | **44 µs** (13 ns each) | Foundation `Date.HTTPFormatStyle` 1,544 µs |
| 1,000 IMF-fixdates written | **20 µs** | Foundation 272 µs |
| QPACK encode, 383 responses, 4,096 table | 2,478 K instructions, **138 µs**; 53,137 B | ls-qpack 1,192 µs; 53,087 B |
<!-- src: HTTPBytes/WRITEUP.md "Results at a glance" (rows "1 MB body encoded, zstd level 3 (round 2)", "3,375 Date/Last-Modified values parsed (round 2)", "1,000 IMF-fixdates written (round 2)") and HTTPBytes/RESULTS.md "QPACK encoder: draining, Duplicate, names alone" (benchmark rows and byte counts) -->

#### What generalizes

If you write a parser of your own, this is the order that we would follow again:

1. **Try the designs before the API**, on real input, and judge them by cycles. The winner may run more instructions.
2. **Turn bytes into bits early.** One mask for each 64 bytes fits most text formats, and replaces searching by
   arithmetic.
3. **Return views of the input**, and answer expensive questions only when they are asked.
4. **Read the machine code of the hot loop** once the library works. The distance between a prototype and a library is
   what the compiler does with the code around it: calls that shouldn't be there, and state that lives in memory.
5. **Take the rare things out of the loop**, as functions that take and return values.
6. **Set a limit of zero for allocations**, and let a test check it.
7. **Borrow tests**: other libraries' suites, your own previous version, and a reader who wants to find a mistake.

What works for another library is a guess about your input. Of what we copied, some made ours slower at every setting.

**When not to follow it.** A mask for 64 bytes is made before anybody knows how many of them are needed. For messages
shorter than a block much of that is wasted, and it is on requests of 38 bytes that ours is slowest compared with
others.<!-- src: HTTPBytes/RESULTS.md "Tried and not kept" table (tiny 55 → 86 and 55 → 92); "round 2, HTTP/1's remaining gaps" (the copy isn't the cost); HTTPBytes/WRITEUP.md "Open items" (tiny heads) -->

### 13. Measuring honestly

A new version of a loop reads 4% faster. Is it? The machine may have been busy, the compiler may have moved a function,
the branch predictor may have learned the input by heart. Every number in this document comes from a benchmark, and
every benchmark can lie. These are the ways measurements like ours go wrong, and the rule each one gives. The benchmarks
use [package-benchmark](https://github.com/ordo-one/package-benchmark), and the other tools are Apple's (`xctrace`,
`/usr/bin/time -l`, `xcrun objdump`).

#### Count instructions, then ask the CPU

Run the same program twice, and its time differs by some percent. The number of instructions that it executes hardly
differs at all ([Swift to Silicon, section 5.1](FOUNDATIONS.md#51-instructions-cycles-and-time)). So for a small change
the count is the better judge, together with the allocations and the machine code itself. Times are comparable only if
old and new ran in turn, in one session ([section 5.4](FOUNDATIONS.md#54-interleaved-ab-runs) there).<!-- src: AGENTS.md "Compare times only within one interleaved run" -->

But instructions aren't time. A processor can wait for a load, or throw away what it did after a wrong guess, and
neither shows in the count. Where count and time disagree, the processor's own counters say why. Instruments has a
template for them (`xctrace record --template 'CPU Counters'`), which divides the cycles into useful ones, discarded
ones, and two kinds of waiting. `/usr/bin/time -l` gives instructions, cycles, and the peak memory of a whole
program.<!-- src: Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305, stitched"; RESULTS.md LZMA; OPTIMIZATION-old.md "6." -->

These are the cases in this document in which the count alone would have misled us:

<!-- viz: opt-tech-b-prototype-lesson -->
| Case | Instructions | Cycles or time | Section |
|---|---|---|---|
| HTTP/1 prototype: scan each line (A) against structural index (B) | A has 18% fewer (2.62 against 3.18 per byte) | A takes 50% more cycles (0.93 against 0.62 per byte) | [12](#prototype-the-scanning-strategy-before-the-api) |
| HTTP/1 masks: `ld4` packing against four plain loads | 5% fewer with `ld4` | 5 to 16% more cycles | [12](#seven-steps-past-cursed-http) |
| Stitched ChaCha20-Poly1305 | barely moved | time fell 40% | [7](#7-branches-and-data-dependent-work) |
| LZMA decoder | rose | cycles fell | [7](#7-branches-and-data-dependent-work) |
| Base64 encoder | fell 2.3x | no change in speed | [2](#2-remove-the-checks-the-compiler-cannot-prove-away) |
<!-- /viz -->
<!-- src: this section's paragraph above and section 12's tables (HTTPBytes/RESULTS.md "The design, from three prototypes" and "What was kept and why" bullet "ByteBlock stays in byte order"); Bytes/Benchmarks/RESULTS.md "ChaCha20-Poly1305, stitched"; RESULTS.md LZMA; OPTIMIZATION-old.md "6." -->

Counts have some noise as well, for very short pieces of work and for anything that touches files.<!-- src: AGENTS.md "What one run can't tell" --> And they can
drift without any change to the program, because the kernel adds some of its own work to the process. We check that
signing takes the same number of instructions for every secret. Once, six secrets took 2,113,828, and the seventh, which
ran last, 2,113,861. It looked like a leak. Minutes later all seven took the larger number. So run what you compare in
the same minutes, in turn.<!-- src: LESSONS.md "Kernel billing drifts in time, not per process" -->

#### One process per benchmark, so fixtures are lazy

A **fixture** is what a benchmark needs before it can begin: a file to compress, a key. The natural place to make it is
at the top, before the benchmarks are defined. But package-benchmark starts the program anew for each benchmark, so that
none disturbs the next, and each start runs everything at the top. Our compression suite spent 20 s there, and with 830
starts it took 5.6 hours. With each fixture made in the `setup:` of the benchmark that needs it, the suite takes 6.6
minutes. Nobody waits hours for an answer, so a slow suite is one that isn't run.<!-- src: AGENTS.md "A benchmark costs a few seconds at most, and one run is enough" -->

#### Only the work goes inside the measured loop

What is measured is the loop over `benchmark.scaledIterations`, and everything in it counts: reading a clock, looking
something up, checking the result. All of that belongs before or after. Work before `startMeasurement()` isn't measured,
and it still uses up the benchmark's time. One of ours filled 32 MB with random bytes there, and had time for two
measurements.<!-- src: AGENTS.md "Code in the benchmark closure before startMeasurement()" and "Only the work goes inside" -->

How often is enough? For work of up to a millisecond about 100 rounds, for 5 to 50 ms 20, and for whole archives one to
three. The median of the instructions is then within 0.3% of what 1,000 rounds give. So no benchmark of ours may take
more than 5 seconds.<!-- src: AGENTS.md same --><!-- src: AGENTS.md "Benchmarks" (at most 5 seconds, one run) -->

#### No lazy globals inside a measured loop

A global constant that isn't a literal is computed when it is first read, and so each read asks whether that has
happened ([section 6](#technique-6-no-lazy-globals-on-the-hot-path)). Once it has, the question is cheap. But for some
tens of milliseconds after the first read it isn't: each one is a call of about 36 instructions. A short benchmark that
reads such a constant in its loop therefore has two results. Ours had 78 K and 104 K instructions, and which one was the
median depended on what else the machine did. It looked like a regression. Put fixtures into local variables before the
loop.<!-- src: AGENTS.md "No lazy globals inside a measured loop" -->

#### Malloc counting biases comparisons with libraries

To count allocations, a benchmark tool puts a function of its own in front of `malloc`. That makes every allocation
slower. If your code allocates nothing and the library that you compare it with allocates ten times, the tool slows down
only the other one. Google's Brotli decoder took 7 µs for 1.6 KB with counting, and 3.6 without, so a comparison made
with counting would be off by a factor of two. So time and allocations are measured in different runs.

The limit "this path allocates nothing" is then a benchmark of its own, whose result is compared with a stored number. A
benchmark that only declares such a limit, without a stored number, checks nothing and says nothing about it.<!-- src: Bytes/Benchmarks/RESULTS.md "Benchmark coverage pass" "Other changes"; AGENTS.md "package-benchmark's malloc interposer traps on thread exit" and "Allocations:" --><!-- src: HTTPBytes/RESULTS.md "the zero-allocation gates have thresholds" -->

#### Thresholds must not depend on the machine, and system calls get their own count

A limit that was stored on one computer may fail on the next. Code that starts a decoder for each core allocates 136
times on a machine with 10 cores and about 300 times on one with 32, and nothing is wrong with it. So such a benchmark
always runs with ten decoders, whatever the machine has.

For code with several threads, count system calls too. Waiting doesn't show in the instructions, and not always in the
time. Our encoders once asked the kernel 1,600 to 1,900 times whether they could go on, in every call, and were as fast
as ever. Instruments' System Trace (`xctrace record --template 'System Trace'`) names each system call and who made
it.<!-- src: BytesCompression/RESULTS.md "2026-12-05, M3 Ultra" bullets "Allocation thresholds" and "System calls"; Bytes/bench (`--skip-target CryptoTiming`); LESSONS.md "A benchmark pass on the M3 Ultra …" "Tools"; Tools/README.md `syscalls` -->

#### Old and new in one run, and the references as controls

If a change makes your code 10% faster, did the code improve, or did the machine become quieter? A library that you
didn't touch answers that. When our Adler-32 went from 36 to 19 µs, zlib and libdeflate, measured beside it, stayed
where they were (M1 Max). So they run in turn with the old version and the new one, in one session.

Old and new as two functions in one program have a trap of their own. If they are nearly alike, the compiler may merge
them into one with a flag, and both are then something else than what you wrote ([section
5](#function-merging-can-undo-a-specialization)).<!-- src: Bytes/Benchmarks/RESULTS.md "Adler-32 with UDOT" table; AGENTS.md "Old and new code in one benchmark run" -->

**Choose sizes that aren't round.** Code that works on 16 bytes at a time has a second part for the rest. With sizes of
1,024 and 65,536 that part never runs, and nobody sees that it is slow. For short inputs to Base64 it was worth 42%.<!-- src: AGENTS.md "Benchmark sizes that are all multiples of a kernel's block size" -->

#### The machine's state is part of the measurement

A benchmark that writes files measures the disk, the cache, and whatever else uses them, and a change there looks
exactly like a mistake in your code.

Once every extraction took 7 to 8 million more instructions than before, and some were 3 to 5 times slower. The change
that we were testing was the suspect, but without it the numbers were the same. The disk was 98% full, so the kernel had
more work to find room for each file. With 20 GB freed, everything was as before. So look at the free space first, and
have a control: the same program without the change, in the same minutes.

Writing large files is the extreme case. Between two sessions, a program that writes a gigabyte with a single system
call, and that nobody had changed, took between a third and 2.4 times as long. Such results can be compared only within
one run.<!-- src: NativeAEA/RESULTS.md "2026-11-22, evening: allocations in an extraction, traced" paragraph "A full disk looks like a regression" ("NativeZip's rows run right after read +7–8 M instructions per 32 MB extraction (every codec, so the writing side) and the 8-archive row 3–5x slower. The volume was 98% full, with `mediaanalysisd` and `corespotlightd` each using a core. With 20 GB of this session's scratch trees removed (39 GiB free), an interleaved control … read 174–177 M against 174–175 M"); Disk/RESULTS.md "2026-11-22, later: the cleanups" bullet "1 GB single files" ("instructions −8 to +27% and times 0.3x–2.4x in either direction, in the probes too, which are raw `pwrite`/DispatchIO calls in the benchmark itself, unchanged between the trees … Judge them only within one process"); AGENTS.md "Baseline names are shared with the repository" and "`bench-table` prints 3 significant digits" (lessons; no RESULTS file) -->

#### A benchmark that sums results measures failures

Our first measurement of the HTTP parser had it 3.4 times as fast as picohttpparser. That was too good. The parser had a
limit for the size of a head, and compared it with all of the remaining input, which was larger. So nearly every parse
failed at once, which is very fast. The benchmark added up the results, so that the compiler couldn't remove the work,
and never looked at them. Now each benchmark checks before it starts that every single item comes out right. **A gain
that is too large is a suspect**: look at what was computed.<!-- src: HTTPBytes/RESULTS.md "A bad first baseline" (http1-1: "the request line checked the whole remaining buffer against the 64 KiB head limit … the benchmark summed results without checking them"; "every benchmark's setup now checks that every head parses"); HTTPBytes/WRITEUP.md "How it was measured" ("The first HTTP/1 baseline read 3.4x picohttpparser") -->

#### Compare against your previous code, as a differential

A faster version should do the same as the slow one, and the slow one still exists. Compile both into one test program,
give them the same input, and compare everything that they report. When we made the HTTP parser faster, each step ran
against the version before on 1.6 million inputs: real heads, heads with a few bytes changed, each of them whole and in
pieces. That takes 9 seconds. Its first run found a search that skipped 64 bytes, which no test had noticed.<!-- src: HTTPBytes/RESULTS.md "2026-11-23: HTTP/1 heads against cursed-http" intro (the old-versus-new differential; events and errors equal on 1.6 million inputs); AGENTS.md "HTTP/1 heads against cursed-http" last bullet ("1.6 M inputs in 9 s … found a scan that skipped a block on its first run") -->

#### Import other implementations' test suites, with an exact table of differences

Your own tests contain what you thought of. Other libraries for the same format have tests with what *they* ran into,
and most of them can be used. For HTTP we run those of seven other parsers, two collections of attacks, and the 1,972
inputs of a fuzzer, and compare our answer with the one that each suite expects. They found 11 gaps, among them an empty
`Transfer-Encoding` and a `CONNECT` request with a body.

Sometimes we differ on purpose. Each such case is an entry in a table, with its reason, for example "a transfer coding
other than `chunked` gets status 501". The important part is the other direction: when an entry *stops* differing, the
test fails too. So the table always says exactly where the two disagree, and no bug can hide as a known
difference.<!-- src: HTTPBytes/WRITEUP.md "Correctness" "Other implementations' test suites" table (258, 305, 101, 94, 300, 1,972) and "The suites found 11 real gaps"; AGENTS.md "HTTPBytes as a whole" bullet "Import other implementations' test suites as differential tests, with a table of deliberate differences" --><!-- src: HTTPBytes/WRITEUP.md "Correctness" "Other implementations' test suites" table and prose (258, 305, 101, 94, 300, 1,972; "The suites found 11 real gaps"); AGENTS.md "HTTPBytes as a whole" bullet "Import other implementations' test suites as differential tests, with a table of deliberate differences" -->

#### A simulated peer must be consistent with itself, and the check must be shown to fail

To test one end of a protocol, a test plays the other. It can get that wrong. HTTP/3's encoder may drop an entry from
its table once the other side has acknowledged every head that used it. Our simulated receiver acknowledged heads after
four more had been sent, and decoded them after sixteen. So it said "done" before it was, the encoder rightly dropped an
entry, and the test failed. The encoder was fine. **A simulated peer may be slow, but it must not lie.**

The opposite mistake is harder to see: a check that never fails. So break the code on purpose, once, and watch. With an
encoder that drops entries too early, ours reports an invalid index, as it should. A check that has never failed hasn't
been shown to check anything.<!-- src: AGENTS.md "A simulated peer must be consistent with itself (QPACK, 2026-11-23; HTTPBytes/RESULTS.md)"; HTTPBytes/RESULTS.md "QPACK encoder: draining, Duplicate, names alone" Tests paragraph --><!-- src: AGENTS.md "A simulated peer must be consistent with itself" bullet ("a check that decoded each section after 16 sections' encoder stream failed an encoder whose acknowledgments arrived 4 sections late, and rightly … Deliver late only as far as the feedback says. And break the code on purpose once …"); HTTPBytes/RESULTS.md same section "Tests (`QPACKDrainingTests`)" (the harness's coverage; `invalidIndex`, `tooManyBlockedStreams`) -->

#### Several agents at once

When several people or coding agents build and measure on one machine, unchanged code gets 5 to 15% slower. A lock that
lets only one of them measure at a time seems to be the answer. It makes everybody wait, and the builds of the others
still run beside each measurement. During the work, judge by instructions, allocations, and machine code, which don't
mind. Measure times at the end, one package after another, when nothing else runs.<!-- src: AGENTS.md "Parallel agents"; "Five agents benchmarking under one lock" -->

#### Fresh machines and indexers

A new computer isn't idle when it looks idle. macOS reads all files that were copied to it, for Spotlight and for
recognizing what is in pictures, and that goes on for a while. In that time our CRC-32 over 32 MB was 2.2 times slower
than it should be. So first run something that you have numbers for. And keep the system away from test data: it doesn't
index a folder whose name ends in `.noindex`.<!-- src: AGENTS.md "After moving to new hardware" and "Extracting files: the kernel is the limit" last sentence -->

#### The second machine: M1 Max against M3 Ultra

Is a loop fast because it is well made, or because it happens to suit one processor? Running the same code, from the
same compiler, on a second one tells. Ours are two generations apart, and the newer one has three times the cores. (P
and E
are performance and efficiency cores.)<!-- src: Writeups/M1-Max-vs-M3-Ultra.md intro; OPTIMIZATION-old.md "15." -->

| | M3 Ultra | M1 Max |
|---|---|---|
| Cores | 24 P + 8 E | 8 P + 2 E |
| P-core clock | about 4.05 GHz (3.92 in the newest probe) | about 3.22 GHz |
| Memory bandwidth, stated | 819 GB/s | 400 GB/s |
| One core reads from memory | 78 GB/s | 60 GB/s |
| All cores read from memory | 253 GB/s | 124 GB/s |
| Instructions started in a cycle, integer adds | 9.4, 8 | 8.1, 6 |
| A mispredicted branch | 17.7 cycles | 17.1 cycles |
| Instruction-set features used | NEON, AES, PMULL, SHA, CRC32, DotProd | the same (no I8MM/BF16) |
<!-- src: Writeups/M1-Max-vs-M3-Ultra.md "The machines" --> <!-- src: Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv and M1-Max-2026-12-28/summary.tsv -->

**On one core, the difference is the clock.** Over 773 benchmarks of Bytes, a core of the M1 Max takes 1.31 times as
long as one of the M3 Ultra, and in 771 of them both execute the same number of instructions. The clock alone explains
1.25 of that, so the newer core gets about 4% more done in each cycle. A loop that is well made for one is well made for
the other.

That is an average, and its parts are more interesting. Small inputs differ by 1.06, those of 100 to 400 KB by 1.5, and
large ones by 1.3.<!-- src: OPTIMIZATION-old.md "15." -->
Writing to memory is the largest difference, 114 GB/s from one core against 62. Code that waits for its own results, a
chain of hash instructions for example, differs by less than the clock, 1.14 to 1.21.<!-- src: Writeups/M1-Max-vs-M3-Ultra.md "Where the two chips differ beyond the clock"; the M3 store rate from Bytes/Benchmarks/RESULTS.md "2026-11-20, M3 Ultra" (baseline m3-final): BytesBenchmarks row "Write: Raw SIMD store (reference), in cache (4 MB)" 36,639 ns, and the 78 GB/s read from Tools/probes/results/M3-Ultra-2026-11-29/mem-threads.tsv (1 thread 77.9; 78.5 on 11-20) -->

**On many cores, a good number on one machine is a bad one on the other.** With a lane for each performance core, the
parallel codecs are 2.4 times as fast on the M3 Ultra, not 3 times and more. And extracting 2,000 files is fastest with
4 workers there (64 ms) and with 8 on the M1 Max (81 ms, and 106 with 4). So a program should compute such a number from
the machine that it runs on ([section 10](#how-many-decoders-ask-what-takes-the-output)).<!-- src: OPTIMIZATION-old.md "15." paragraph "Many cores"; Writeups/M1-Max-vs-M3-Ultra.md "File-system work" -->

**What one core does with the instructions that this document uses.** The **latency** says after how many cycles a
result can be used, and "per cycle" how many of them the core can start in one. [Swift to
Silicon](FOUNDATIONS.md#12-latency-throughput-and-dependency-chains) explains why these two numbers decide how a loop
should look. Look for the rows in which the machines differ:

| Instruction | M1 Max latency (cycles) | M1 Max per cycle | M3 Ultra latency | M3 Ultra per cycle |
|---|---|---|---|---|
| `add`, `eor`, `eor3`, `zip`, `uzp`, `ext`, `tbl` with 1 or 2 registers | 2 | 4 | 2 | 4 |
| `udot`, `pmull`, `aese`, `mul`, `usra` | 3 | 4 | 3 | 4 |
| `tbl` with 3 registers | 4 | 2 | 4 | 2 |
| `tbl` with 4 registers | 4 | 1.35 | 4.9 | 1.3 |
| `tbx` with 4 registers (chained through the index) | 8 | 1.0 | 6 | 0.85 |
| `sha256h`, `sha512h` | 4, 2 | 0.5 | 4, 2 | 0.5 |
| `crc32x` | 3 | 1 | 3 | 1 |
<!-- src: Tools/probes/results/M1-Max-2026-12-28/insn.tsv and M3-Ultra-2026-12-30/insn.tsv (latency_cycles, per_cycle) -->

They differ only where a lookup has a table of four registers. `tbl` and `tbx` (which leaves a byte alone if the table
has no entry for it) cost much more then on both, and a loop should avoid them where one or two registers do.

**Memory** is closer than the number of cores suggests. A load from the first cache takes 3 cycles on the M1 Max and 4
on the M3 Ultra, and from main memory 122 to 129 ns on both. One core reads 60 and 78 GB/s from main memory. All ten
cores of the M1 Max together read 124 GB/s, and the M3 Ultra levels off at about 250 from 16 threads on, so its other 16
cores add nothing to code that only reads memory.
<!-- src: Tools/probes/results/M1-Max-2026-12-28/summary.tsv; M3-Ultra-2026-12-30/summary.tsv, mem-bandwidth.tsv, mem-threads.tsv -->

**What the second machine changed in the code.** It made us look at things again that had seemed finished. Adler-32 went
from 29.6 to 56.9 GB/s on the M1 Max with an instruction that both machines have (`udot`, [section
4](#4-write-simd-by-hand-and-reach-instructions-swift-cannot-name)), and to 86 since. Counter mode with twelve blocks at
once, short matches made in registers, and CRC-32 with twelve registers came from there too. Other ideas didn't help:
fetching ahead for CRC-32 made it 10 to 49% slower, since it already runs as fast as memory can deliver.<!-- src: Writeups/M1-Max-vs-M3-Ultra.md "M1 Max-specific optimizations explored"; OPTIMIZATION-old.md "15." "What did not help" --><!-- src: Bytes/Benchmarks/RESULTS.md "2026-11-27, later: short back-references from registers, Base64's complemented window, CRC-32 with 12 lanes (M1 Max)" and "2026-11-27: AES-CTR with 12 blocks in flight" -->

**If you compare two machines yourself**, write the instructions beside the times, since they show whether the same code
ran. And when a small test program and a benchmark disagree about the same loop, believe neither until you know
why.<!-- src: Writeups/M1-Max-vs-M3-Ultra.md "How the comparison was made"; AGENTS.md "A second machine" lessons -->

#### The traps at a glance

What you would see first, what was behind it, and what to do:

| You see | The cause may be | So |
|---|---|---|
| A gain that is too large | Every item failed at once, and nobody looked | Check each result before measuring |
| Two results that alternate | A global constant that is computed on first use, read in the loop | Put it into a local variable before the loop |
| A suite that takes hours | Fixtures made at every start of the program | Make each where it is needed |
| A comparison that flatters you | Counting allocations slows down whoever makes them | Measure time and allocations in different runs |
| Files written 3 to 5 times slower | A nearly full disk, or the system indexing files | Look at the free space, and run a control without your change |
| Unchanged code 5 to 15% slower | Something else runs on the machine | Judge by counts, and measure times later |
| A count that moves without a change | The kernel's own work is in it | Run what you compare in turn, in the same minutes |
<!-- src: the subsections of this section (each row is one of its paragraphs: "A benchmark that sums results measures failures", "No lazy globals inside a measured loop", "One process per benchmark, so fixtures are lazy", "Malloc counting biases comparisons with libraries", "The machine's state is part of the measurement", "Old and new in one run, and the references as controls", "Several agents at once") -->

## Part III. Concurrency

[FOUNDATIONS.md](FOUNDATIONS.md) and Parts I and II make one thread fast. A Mac has many cores, and the next large gain
comes from using all of them. In Swift that is the work of `async` functions and tasks, and their machinery has a cost
that the source doesn't show: a call that looks like any other may first ask which thread it is on, or move to another
one and leave its warm caches behind. This part is about that cost. It says what each piece of the machinery does to
running code, how to measure it, and when it matters.

[CONCURRENCY.md](CONCURRENCY.md) explains the machinery itself, from the kernel's scheduler up to task priorities, and
how our libraries wait, hand out work, and bound their memory. Section 1 here is the short version: the words and the
costs you need to read a profile, with links to the long one. Sections 2 to 4 then follow three programs that stress
different parts of it. SocketStream sends MQTT messages (a compact format for publishing small messages) through local
sockets, so it suspends all the time. NativeAEA extracts Apple's archive formats, with dozens of tasks that compute for
long stretches. NativeZipArchive extracts ZIP archives, where the file system is the limit. Section 5 lists the
limitations and compiler bugs we met. [Part IV](#part-iv-swift-features-for-performance-and-safety) then asks which
Swift features would make this code faster and safer, and [Part V](#part-v-further-reading) is the reading list.

### 1. Swift concurrency for performance, from first principles

#### 1.1 Tasks, executors, and the cooperative pool

A program that waits for a thousand sockets with a thread for each has a thousand threads, and nearly all of them sleep.
An `async` function is the other way: at a point marked `await` it can stop, give its thread to other work, and go on
later, perhaps on another thread. Four words describe how that works, and everything below uses them.

- A **task** is one asynchronous computation: a heap object with a priority, a cancellation flag, and the memory for the
  local variables of its `async` functions. A task isn't a thread. It is something that threads run for a while and put
  down again.
- A **suspension point** is an `await` where the task may give up its thread. It does so only when what it waits for
  isn't ready. An `await` of something that is ready costs about as much as a call.
- A **job** is the piece of a task between two suspension points.
- An **executor** runs jobs, one after another (a serial executor) or several at a time (a concurrent one). Tasks that
  name no other executor share the **cooperative pool**: a fixed set of threads, one for each core.
<!-- src: language semantics, SE-0304 structured-concurrency; NativeAEA/ARCHITECTURE.md §9 "everything runs on Swift concurrency's cooperative pool ... as child tasks"; "Executors and priorities": "The cooperative pool has one thread per core"; SocketStream/RESULTS.md "Measured with Instruments": "Suspensions follow socket waits, not packets" -->

"Cooperative" is a promise that the code has to keep: a task returns its thread soon, by finishing or by suspending. The
pool doesn't grow when a task breaks the promise. A decoder in NativeAEA works on a block of 16 MiB for about 100 ms
without suspending once, so 32 of them can hold every thread of a 32-core machine while a task whose wait is over waits
for a thread. [Section 3.3](#33-did-32-cpu-bound-decoders-starve-the-pool) shows how we checked whether that matters
there. What a task is made of, and what happens to it at an `await`, is in [CONCURRENCY.md, section
3](CONCURRENCY.md#3-tasks-jobs-and-suspension), and the pool in [section
4.1](CONCURRENCY.md#41-the-global-concurrent-executor-the-cooperative-pool) there.
<!-- src: NativeAEA/ARCHITECTURE.md §9 "Executors and priorities" -->

#### 1.2 Executor checks and real hops: `swift_task_switch`

Code that belongs to an actor must run on that actor's executor, and the compiler has to guarantee it. So it puts a
runtime call, `swift_task_switch`, at the start of an `async` function and after each call that may have left the right
executor. The call has two outcomes, and they differ by orders of magnitude:

- **The check.** The task is already where it must be. The call compares, returns, and the function goes on, on the same
  thread. This costs a few instructions.
- **The hop.** The task is on the wrong executor. The runtime puts a job in the right executor's queue and gives the
  thread back; the task goes on later, usually on another thread, with cold caches. Handing work to a sleeping thread
  takes about 1.7 µs on an M3 Ultra, some two thousand calls of a small function ([CONCURRENCY.md, section
  1.5](CONCURRENCY.md#15-what-a-context-switch-costs)). One case is cheaper: between the pool and an idle actor the
  runtime can take the actor along on the current thread.
<!-- src: Bytes/CONCURRENCY.md Part I §1.5 (1.7 µs per hand-off, 0.83 ns a call; ~/Scratch/docs-conc-disk.noindex/conc-a/probes/out-pingpong.txt) -->

Both show up in a profile under the same name, which makes it easy to fear the wrong one. SocketStream makes 55 to 113
such calls in a transfer, and all of them are checks. Counting calls, with a breakpoint or a profiler, tells you how
many checks ran. Only a trace of the tasks' states tells you whether any of them moved a task: Instruments' Swift
Concurrency template, or `xctrace record --template 'Swift Concurrency'` in a shell.
<!-- src: SocketStream/RESULTS.md "Measured with Instruments (2026-11-09)": "the 55–113 swift_task_switch calls per transfer are fast-path checks that leave the task where it is"; "The breakpoint counts above can't tell a check from a move"; AGENTS.md "Tools" section on tasks and runtime-count -->

#### 1.3 Isolation, actors, and where a function runs

Which executor is the right one follows from **isolation**: the compiler's record of which actor, if any, may touch a
piece of state. An **actor** is a type whose mutable state only code on its own serial executor touches, so it needs no
lock. `@MainActor` is a **global actor**, whose executor is the main thread. Code outside any actor is
**`nonisolated`**.
<!-- src: language semantics, SE-0306 actors -->

For speed, the question is where a `nonisolated` `async` function runs, since most library code is that. By default it
runs on the **generic executor**, which is the cooperative pool, whoever calls it. A caller on an actor therefore leaves
the actor for every such call and comes back after it: two hops. Two spellings say explicitly what you want instead:
<!-- src: SE-0338 "Proposed solution" (status: Implemented (Swift 5.7)) -->

```swift
// Runs on the caller's executor. No switch on entry, none after calls to other nonsending code.
nonisolated(nonsending) func parse(_ buffer: inout ByteBuffer) async throws -> Int { … }

// Always runs off any actor: on the global concurrent executor (or the task's preferred executor, section 1.7).
@concurrent func compressAll(_ input: [UInt8]) async -> [UInt8] { … }
```
<!-- src: SE-0461 async-function-isolation (incl. "A task executor preference can still be used to configure where a nonisolated async function runs"); usage in SocketStream/Sources/SocketStream/Transfer.swift (`nonisolated(nonsending)`) and Bytes/Sources/BytesAsync/Offloading.swift (`@concurrent func perform`) -->

- **`nonisolated(nonsending)`** means "stay on whatever executor my caller is on". It suits code that only calls other
  code of that kind: there is nothing to switch to, and so nothing to check. Nothing crosses from one isolation to
  another either, so such a function can take what is not safe to share between threads, an `inout` buffer or a
  borrowed span. The price: heavy computation in it runs on the caller's actor, if the caller is on one.
  <!-- src: Bytes/Sources/BytesAsync/AsyncByteTransform.swift doc "The requirement is nonisolated(nonsending): it borrows the caller's spans (inout OutputRawSpan)"; AGENTS.md "async APIs that take inout storage are nonisolated(nonsending) (otherwise @concurrent, and callers must send self)" -->
- **`@concurrent`** means "never on the caller's actor". It suits heavy computation. Its parameters and result cross
  from one isolation to another, so they have to be safe to hand over (section 1.4).

The figure follows one call, `await work()` from a caller on an actor, through the three spellings. Look at the number
of moves: two with the default, none with `nonisolated(nonsending)`, and two with `@concurrent`, which makes them on
purpose.

<!-- viz: opt-concurrency-hops -->
```mermaid
sequenceDiagram
    participant A as Caller's actor
    participant P as Cooperative pool
    Note over A: await work(), plain nonisolated async (SE-0338)
    A->>P: swift_task_switch on entry: wrong executor, enqueue job
    Note over P: work() runs on a pool thread
    P->>A: swift_task_switch after the call: enqueue job on the actor
    Note over A: caller continues
    Note over A: await work(), nonisolated(nonsending)
    Note over A: work() runs inline on the actor, no switch
    Note over A: await work(), @concurrent
    A->>P: enqueue job on the pool
    Note over P: work() runs on a pool thread, never on the actor
    P->>A: resume the caller on the actor
```
<!-- /viz -->

A library uses both. Its public entry point is `@concurrent`, so an operation leaves the caller's actor once, at the
front door, and everything inside is `nonisolated(nonsending)`, so the work makes no hops of its own. NativeAEA is built
like that, and section 3.2 has the count. A package can also make `nonisolated(nonsending)` the meaning of a plain
`nonisolated async` function, with the upcoming feature `NonisolatedNonsendingByDefault`; Bytes does. [CONCURRENCY.md,
section 4.4](CONCURRENCY.md#44-swift_task_switch-the-check-the-hop-and-the-three-spellings) has a small program that
prints the thread for each spelling, and [section 4.6](CONCURRENCY.md#46-which-executor-runs-what) there has a table of
what runs where.
<!-- src: Bytes/Package.swift `.enableUpcomingFeature("NonisolatedNonsendingByDefault")`; NativeAEA/ARCHITECTURE.md §9 "The public functions are @concurrent; everything inside is nonisolated(nonsending)"; LESSONS.md "Threads to structured concurrency" -->

#### 1.4 `Sendable` and `sending`

Two threads that write the same variable race. The compiler prevents that by checking every value that goes from one
isolation to another, and it accepts two kinds of proof.

A type is **`Sendable`** when its values are safe to use from several threads at once, because they never change or
because a lock protects them. An array of bytes is; a class with a plain `var` isn't. **`sending`** (SE-0430) is a
promise about one value instead of a type: the caller hands it over and doesn't use it again. Such a value may move to
another thread although its type is not `Sendable`, since only one side has it at any time.
<!-- src: SE-0430 -->

The functions that start tasks take their closures as `sending`, so a child task can capture a buffer that isn't
`Sendable`, if the parent is done with it. We ask for `sending` rather than `@Sendable` where either would do, because
it accepts more code. There is one trap. A `sending` closure can't append to a local array that the caller reads
afterwards, since the caller still uses it; a plain closure parameter, one that can't outlive the call, can.
<!-- src: AGENTS.md "Ground rules": "`sending` over `@Sendable` where it fits"; SE-0430 "The `Task` creation APIs" adopt sending; MacOSX.sdk _Concurrency.swiftinterface `addTask(name:executorPreference:priority:operation: sending @escaping @isolated(any) …)` -->

#### 1.5 Structured and unstructured tasks, priorities, cancellation

Work that is started has to be waited for, stopped when nobody wants it, and told apart from more urgent work. Swift
ties all three to the way a task is made.

**Structured** tasks are children of the scope that makes them and can't outlive it: a task group
(`withTaskGroup`, or `withDiscardingTaskGroup` for children without a result), or `async let`. The runtime knows the
tree of parents and children, so cancelling a parent reaches every child. **Unstructured** tasks (`Task { }`,
`Task.detached`) stand alone: nothing waits for them, and cancelling the code that made them doesn't cancel them.
NativeAEA makes one tree for each operation and nothing outside it.
<!-- src: SE-0304, SE-0381; NativeAEA/RESULTS.md "2026-11-19 (concurrency)": "threads, NSConditions, ... concurrentPerform loops, and Task.detached are gone: each operation is one task tree" -->

A child inherits its parent's **priority**. The `async` `main` of a command-line tool runs at 21 (`.medium`), not at 25
(`.userInitiated`), and so does everything it starts, unless it says otherwise.
<!-- src: LESSONS.md "An async main task runs at priority 21, not user-initiated: start the work in a child task with a priority"; NativeAEA/ARCHITECTURE.md §1 "Its async main task runs at the default priority"; TaskPriority raw values (medium 21, userInitiated 25) -->

**Cancellation** only sets a flag. Code has to look at it (`Task.isCancelled`), or be woken by a handler that
`withTaskCancellationHandler` runs in whoever cancels. A handler around every `await` would work and would cost at every
`await`. One handler around a whole operation is enough, if it closes everything that the operation's tasks can wait on.
<!-- src: NativeAEA/ARCHITECTURE.md §11 "Cancellation has one handler per operation"; LESSONS.md "One withTaskCancellationHandler per operation ... beats a handler per await" -->

[CONCURRENCY.md](CONCURRENCY.md#5-structured-concurrency) has each of these at length: [what a child
inherits](CONCURRENCY.md#52-task-locals-and-what-a-child-inherits), [how a priority reaches a
core](CONCURRENCY.md#6-priority-from-a-task-to-a-thread), and
[cancellation](CONCURRENCY.md#54-cancellation-and-handlers).

#### 1.6 Continuations: checked and unsafe

Sometimes a task has to wait for something that isn't `async`: a callback, or another task that gives back a buffer. A
**continuation** is the bridge. The task suspends and leaves behind a value with a `resume` function, and whoever calls
it makes the task run again. It has to be called exactly once: never, and the task hangs; twice, and the behavior is
undefined. Swift has three kinds, which differ in who checks that and at what price.

- **`CheckedContinuation`** checks at run time, with an object allocated for each wait.
- **`UnsafeContinuation`** checks nothing and allocates nothing.
- **`Continuation`** (SE-0528, Swift 6.4, in the macOS 27 SDK) can't be copied, and `resume` uses it up. A second
  `resume` doesn't compile, one that is dropped stops the program with a message, and nothing is allocated.
<!-- src: LESSONS.md "Noncopyable continuations and buffer leases (2026-11-25)" first bullet; SE-0528 header ("Implemented (Swift 6.4)"); NativeAEA/ARCHITECTURE.md §9 and LESSONS.md "A CheckedContinuation allocates per wait" -->

An allocation for each wait matters in code that waits once for each of 100,000 files, so BytesAsync's waits use the
third kind. They all follow one recipe, which is worth knowing whatever you build on:

1. Take the lock and look whether what you need is there. If so, take it and return **without suspending**.
2. If not, suspend. Then look **again, under the lock**, and only then store the continuation there. Without the second
   look, a wake-up that arrives between the look and the store is lost, and the task sleeps forever.
3. Whoever wakes the task takes its continuation out under the lock and resumes it **after releasing the lock**, so that
   the woken task doesn't run into it.
<!-- src: LESSONS.md "Waits are Mutex state plus a continuation, taken synchronously under the lock when nothing has to wait; check again under the lock inside the continuation's body, remove a waiter under the lock, resume it outside"; NativeAEA/ARCHITECTURE.md §9 "The primitives"; Bytes/Sources/BytesAsync/Waiting.swift header comment -->

[CONCURRENCY.md, "Waiting without allocating"](CONCURRENCY.md#2-waiting-without-allocating) builds this up in code from
the simplest wrong version. The unsafe kind keeps one use there: a block on a Dispatch queue resumes it. Such a block is
an escaping closure, and a closure like that can't use up a value it has captured.
<!-- src: Bytes/Sources/BytesAsync/Offloading.swift `perform(on:_:)` comment -->

#### 1.7 Task executors and executor preference

A **task executor** (SE-0417) is an executor that a task prefers to the cooperative pool. Code of that task that belongs
to no actor runs there, and its child tasks prefer it too:

```swift
group.addTask(executorPreference: someExecutor) { … }   // a child that prefers someExecutor
```
<!-- src: SocketStream/Sources/SocketStream/Transfer.swift run(), runPair() `group.addTask(executorPreference:)`; SE-0417 task-executor-preference -->

You make one by conforming a type to the protocol `TaskExecutor` and running the jobs it gets on threads of your own.
There are three reasons to want that:
<!-- src: SocketStream/.build/checkouts/swift-platform-executors/Sources/PlatformExecutors/PThread/PThreadTaskExecutor.swift line 43 `public final class PThreadTaskExecutor: TaskExecutor` -->

- **Placement.** A socket, the task that reads it, and its buffers can stay on one thread, and so in one core's caches.
- **Isolation from the pool.** A task that blocks or computes for long doesn't hold a cooperative thread.
- **Fewer wake-ups.** The thread that learns that data has arrived can run the waiting task itself, so a read needs no
  hop at all. [Section 2](#2-socketstream-what-the-pr-toolchains-io-interfaces-made-possible) shows that.

[CONCURRENCY.md, section 4.5](CONCURRENCY.md#45-task-executors-and-executor-preference) has the limits: which tasks
don't inherit the preference, and what wakes up on the pool anyway.

### 2. SocketStream: what the PR toolchain's I/O interfaces made possible

#### 2.1 What it is

How fast can structured messages travel between two tasks through a socket, if both ends are written in Swift? The
answer depends on three things at once: what a message costs to encode and parse, what the kernel's socket costs, and
what Swift's concurrency adds between them. SocketStream is the program with which we tell them apart.

The messages are those of MQTT 5, a small protocol in which clients publish to named topics. One end of a local TCP
connection encodes them with Bytes' writer, and the other reads, parses, and checks every one: its number is the next in
sequence, its topic matches byte for byte, and its payload has the size that was sent. The stream can also be
compressed (DEFLATE or Brotli) and encrypted (TLS 1.3 records with ChaCha20-Poly1305) on the way.
<!-- src: SocketStream/README.md first paragraph -->

It is also where we try interfaces that Swift doesn't ship yet.

#### 2.2 Which interfaces, from which toolchain

A socket that has no data makes the task wait, and something has to wake it. Swift's standard library has no sockets, so
SocketStream takes them from [swift-platform-executors](https://github.com/swiftlang/swift-platform-executors), a
package from the Swift project. Three parts of that are unreleased, and it helps to keep them apart:

1. **A language feature.** The package's sockets need split continuations
   ([SE-0564](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0564-split-continuations.md)): the task
   that waits gets both halves of the continuation, so it can install its cancellation handler for the time of the wait
   only, and whoever wakes it can run it at once, on its own thread. The feature is implemented in Swift 6.5, which no
   Xcode release has, so SocketStream is built with a compiler from a pull request, swiftlang/swift#91981.
   <!-- src: SocketStream/README.md "Requirements"; SocketStream/.swift-toolchain "pr-91981"; SE-0564 header "Implemented (Swift 6.5)" -->
2. **The package's sockets** are behind a switch of their own, a package trait named `ExperimentalIO`. We pin the
   package to one revision, since both it and the compiler it needs change quickly.
   <!-- src: SocketStream/Package.swift dependencies and comment; swift-platform-executors PThreadTaskExecutor.swift -->
3. **The runtime.** A Swift program normally loads the concurrency runtime of the operating system, and that one lacks
   the new functions. The first socket operation then crashes, or the program ends without a word. So each executable
   names the toolchain's runtime, with the linker's option `-dyld_env`. An environment variable isn't enough, because
   `swift test` replaces it for the processes it starts.
   <!-- src: SocketStream/RESULTS.md "Notes on swift-platform-executors" ("The runtime"); SocketStream/Package.swift `useToolchainRuntime` -->

These are the calls that SocketStream makes. kqueue, in the third row, is the macOS kernel's interface for waiting on
many sockets at once.

| Interface | Use in SocketStream |
|---|---|
| `TCPListener.bind(to:)`, `.localAddress`, `.accept()`, `.close()` | Each sender/receiver pair binds a listener to loopback port 0 and accepts one connection |
| `TCPConnection.connect(to:)`, `.write(from:)`, `.read(into:)`, `.close()` | The sender writes a batch from a span; the receiver reads into an output span |
| `PThreadTaskExecutor.withExecutor(name:poolSize:ioBackend:)` (as SocketStream calls it) with `ioBackend: .kqueue` | Starts a named executor of `poolSize` threads for the duration of a closure |
| `group.addTask(executorPreference:)` | Starts each task on the executor it should run on |
| `IOError` (typed throws from `read`) | `ByteBuffer.read(from:)` is `throws(IOError)` |
<!-- src: SocketStream/Sources/SocketStream/Transfer.swift (runPair, withExecutors, sendPackets, receivePackets) and ReceiveBuffer.swift -->

One rule of the package shapes the program: **a connection keeps the executor it was made on.** If one task accepted all
connections, all their reading would happen on that task's thread, whatever executor the readers prefer. So each pair of
sender and receiver has a listener of its own, made on the receiver's executor.
<!-- src: SocketStream/RESULTS.md "Notes on swift-platform-executors"; Transfer.swift doc comment on `run` -->

#### 2.3 The structure of a transfer

A transfer of several connections is a task group with a child for each pair. The child prefers the receiver's executor:

```swift
let (sent, received, packets, wire) = try await withThrowingTaskGroup(of: PairResult.self) { group in
    for pair in 0..<workload.connections {
        let sender = senderExecutor(pair)
        group.addTask(executorPreference: receiverExecutor(pair)) {
            try await runPair(workload, mode: mode, protection: protection, senderExecutor: sender)
        }
    }
    …
}
```
<!-- src: SocketStream/Sources/SocketStream/Transfer.swift `run` (abridged) -->

`runPair` is the receiver. It makes the listener, starts the sender as its own child on the sender's executor, accepts
the connection, and reads until the stream ends. The clock runs from the first listener to the last end of stream, so
the time to start threads isn't counted.
<!-- src: Transfer.swift `runPair`; SocketStream/RESULTS.md "frames" section "The socket transfers still record the transfer's own timing, from the first listener to the last end of stream, so starting executor threads isn't counted" -->

Which executor each task prefers is a choice (`--placement` on the command line), and there are two:

- **A thread for each task**, the default. A task, the kqueue that watches its socket, and its buffers stay on one
  thread. For *n* connections that is 2*n* threads.
- **A shared pool**, with one thread for each core. The pool gives each job to its next thread in turn, so one would
  expect a task to wake up on a different thread after most reads. The next section shows that it doesn't.
<!-- src: Transfer.swift `Placement` doc comments and `run` (`executorCount = placement == .sharedPool ? 1 : 2 * workload.connections`); README.md "Placement" -->

#### 2.4 `nonisolated(nonsending)` all the way: 55 to 113 switches that were zero hops

In the time of one hop a sender encodes some seventy small messages, so the first question for such a program is whether
its loops hop between threads. It takes two measurements, because the easy one can't answer it.
<!-- src: 1.7 µs a hand-off (Bytes/CONCURRENCY.md Part I §1.5) ÷ 23 ns a packet encoded (SocketStream/RESULTS.md, 43.4 M packets/s in memory) = 74 -->

**The easy one: counting calls.** A breakpoint that counts calls of `swift_task_switch`, over one transfer of 64-byte
messages. Compare the two middle rows:

<!-- viz: opt-concurrency-switches-socket -->
| Per transfer | 20,000 packets | 80,000 packets | Per socket read or write |
|---|---|---|---|
| Socket reads + writes | 22 | 88 | |
| `swift_task_switch`, plain `nonisolated` async functions | 85 | 201 | 2.5 |
| `swift_task_switch`, `nonisolated(nonsending)` | 55 | 113 | 0.9 |
| Jobs run by the executors (`swift_job_run`) | 14–16 | 14–24 | 0 |
<!-- /viz -->
<!-- src: SocketStream/RESULTS.md "Concurrency: no hops, and no executor checks on the I/O path" table -->

With plain `nonisolated` functions there are 2.5 calls for each read or write, and with `nonisolated(nonsending)` 0.9.
Those that remain are in the standard library, one each time a task waits for its socket. This says how often the
question "am I where I should be?" was asked. It doesn't say how often the answer was no.
<!-- src: SocketStream/RESULTS.md "But there were executor checks" and "The 0.9 that remain" -->

**The one that answers it: tasks' states.** Instruments' Swift Concurrency template records each time a task starts,
waits, and goes on, with its thread. Over the same transfer of 20,000 messages it shows 6 changes of thread, and 50
waits. Over 80,000 messages it shows the same 6 changes, and 167 waits. So:

- **The sender and the receiver never hop.** Each runs on one thread from start to end, even when 8 tasks share a pool
  of 2 threads. The thread that learns from the kernel that a socket is ready is the one on which the task went to
  sleep, and it runs the task right there.
  <!-- src: SocketStream/RESULTS.md "The sender and receiver tasks never hop" -->
- **All 6 changes are the program's start**: `main` moves between the main thread and the pool while it makes executors
  and starts tasks. That happens once, however much is sent.
  <!-- src: SocketStream/RESULTS.md "Every switch is main setting up"; "Measured with Instruments" table rows 1 and 2 -->
- **Waits follow the socket, not the messages.** Four times the messages made 3.3 times the waits, each of them for a
  socket that wasn't ready. A task that became ready ran after 4 to 8 µs (median).
  <!-- src: SocketStream/RESULTS.md "Suspensions follow socket waits, not packets" (50 and 167 waits) -->

Removing the checks is worth little here, since there are only a few for each 256 KB. The transfer went from 13.6 to
14.6 million messages a second in the same change, and most of that came from a faster search in the topic. What the
exercise gives is certainty: the 113 calls are checks, so there are no hops to remove, and the simple design can stay.
<!-- src: SocketStream/README.md "How it works" Concurrency bullet; SocketStream/RESULTS.md "Effect: 64 B on one connection went from 13.6 to 14.6 M packets/s" -->

If you use such a package, mark your own functions that call it `nonisolated(nonsending)` too. Its functions stay on
their caller's executor, but a plain `nonisolated` caller checks around each of them again.
<!-- src: SocketStream/RESULTS.md "Call it from nonisolated(nonsending) code" -->

#### 2.5 Placement: thread per task against a shared pool

Giving each task a thread of its own is the intuitive way to keep its caches warm. Here it makes no difference that we
can measure. With 4 connections and messages of 1 KB, repeated runs give 4.3 to 4.7 GB/s with a thread for each task,
and 4.2 to 4.8 GB/s with a shared pool. (An M1 Max gives 5,543 and 5,295 MB/s.)
<!-- src: SocketStream/RESULTS.md "Placement" section; "Transfers, several connections" table (1 KB, 4: 5,543 / 5,295 on M1 Max) -->

The measurement above explains why: on the pool, too, a task wakes up where it went to sleep, so it stays on one thread
by itself. Fixing that in place costs two threads for each connection, where a pool has a fixed number. It may be worth
it in a program whose other work competes for the pool's threads, which we haven't measured.
<!-- src: SocketStream/RESULTS.md "Placement"; thread counts from Transfer.swift `run` -->

#### 2.6 `ByteBuffer.receive`: suspending with a span in place

A read should put its bytes where the parser will look at them, with no copy between. That means handing the socket a
span, a view of the free end of the receiver's buffer, and then suspending with that view still in use. It is only safe
if the buffer's memory can't move meanwhile, and an array's can: it moves whenever it grows.

Bytes' `ByteBuffer` has one allocation that never moves. Reads append at its end, the parser consumes from its front,
and a message that is cut in two at the end moves to the front once less than half of the buffer is free. `receive`
lends the free end to an `async` closure:
<!-- src: SocketStream/Sources/SocketStream/ReceiveBuffer.swift doc comment; Bytes/Sources/BytesAsync/Buffers.swift `receive` -->

```swift
public extension ByteBuffer {
    @inlinable
    nonisolated(nonsending) mutating func receive<R, E: Error>(
        _ body: nonisolated(nonsending) (inout OutputRawSpan) async throws(E) -> R
    ) async throws(E) -> R
}

// SocketStream's use:
return try await receive { output throws(IOError) in try await connection.read(into: &output) }
```
<!-- src: Bytes/Sources/BytesAsync/Buffers.swift lines 84-86 (`receive`; the earlier text cited lines 22-24); SocketStream/Sources/SocketStream/ReceiveBuffer.swift `read(from:)` -->

Both are `nonisolated(nonsending)`, and have to be: the span is borrowed from the caller, so the code that uses it must
stay in the caller's isolation. With it, the unsafe expressions in SocketStream's sources went from 9 to 1.
<!-- src: SocketStream/RESULTS.md "2026-11-16: receive buffers are Bytes' ByteBuffer" -->

#### 2.7 Per packet: no allocations, no reference counts

A task that never hops only pays off if the work between its waits is cheap. At 20 million messages a second each has 50
ns, and one `malloc` would take a good part of that. So neither end allocates or touches a reference count for a
message. A transfer allocates for its start (executors, sockets, buffers, tasks), the same number of times for 100,000
messages as for 1,000,000, and a benchmark with a limit of zero allocations for each message keeps it so.
<!-- src: SocketStream/README.md "Per packet, neither end allocates or touches a reference count"; SocketStream/RESULTS.md "Allocations: none per packet"; 50 ns is 1 s ÷ 20 M -->

Two things stood in the way of that, and both are easy to overlook. Asking a `String` for its UTF-8 bytes retains and
releases the string, even a borrowed one, because that getter isn't compiled into its caller; all topics' bytes are now
in one table, and a topic is a view into it. And reading an array inside a global array retains the inner one; the same
table replaces that too.
<!-- src: SocketStream/RESULTS.md "Allocations: none per packet" bullets "Receiving" and "Sending"; Transfer.swift `encode` doc comment -->

The largest gain came from a type. A general `MQTTPacket` is an `enum` of every kind of message, 153 bytes large, and
each message was built as one and taken apart again. Reading the kind first and then parsing exactly that kind took
checking in memory from 21.2 to 36.4 million messages a second, and transfers of 64-byte messages from 16.1 to 22.4
million (Part II, ["MQTT: views, per-type dispatch, and not decoding
twice"](#mqtt-views-per-type-dispatch-and-not-decoding-twice)).
<!-- src: SocketStream/RESULTS.md "Skipping the MQTTPacket enum (nonsending-scan16 → frames)" -->

#### 2.8 Compression and TLS over sockets: pipelines on the I/O task

With compression and encryption, each batch of messages goes through two stages before it reaches the socket, and
through their opposites after it. Bytes joins stages into one **pipeline** with `then`:

```swift
// Sender: DEFLATE (raw, level 1) then TLS record sealing
DeflateEncoder(format: .raw, level: 1).then(protection.sealer(keys))
// Receiver: the reverse
TLSRecordOpener(keys: keys).then(DeflateDecoder(format: .raw))
```
<!-- src: SocketStream/Sources/SocketStream/Protection.swift lines 132 and 154 (sendProtected / receiveProtected pipelines); README.md "Compression and encryption" -->

The pipeline is a plain value, and it runs on the connection's own task, one stage after the other. There is no task for
a stage and no queue between them, and so nothing to wait for and nothing to allocate. The price is that one connection
uses one core at each end, however many are idle. The table shows what each stage can do alone on a core, in GB/s of
messages:
<!-- src: SocketStream/README.md "Compression and encryption"; SocketStream/RESULTS.md "One connection is one core per end, and the stages run one after another on it" -->

| Stage | 64 B | 1 KB | 16 KB |
|---|---|---|---|
| MQTT encode | 7.07 | 33.0 | 87.6 |
| DEFLATE level 1, Bytes (flushed per batch) | 0.55 | 0.69 | 1.19 |
| Brotli quality 1, Bytes | 0.41 | 0.53 | 1.72 |
| TLS seal / open (ChaCha20-Poly1305) | 1.41 / 1.39 | 1.39 / 1.39 | 1.39 / 1.37 |
| memcpy | 61.5 | 59.2 | 60.2 |
<!-- src: SocketStream/RESULTS.md "2026-11-15: where protected transfers spend their time" first table (rows selected) -->

A task that runs stages in turn needs the sum of their times, and that sum predicts the transfer. For TLS with 64-byte
messages, the receiver needs 0.72 ns a byte to decrypt and about 0.37 for everything else, 1.09 together, and the sender
a little less. That is about 0.9 GB/s, and the transfer runs at 0.84 to 0.89. No setting of an executor changes the sum.
To go faster, a connection has to use more than one core.
<!-- src: SocketStream/RESULTS.md "The stages, not the pipeline, set the rate" -->

**Several connections** do that by themselves. Look at the last column: the total grows with the number of connections,
13.6 times at 16, because its limit is the compressor, and each core has one. Without compression the total stops at 3
to 4.5 GB/s, where the kernel's local TCP is the limit. (GB/s, 64-byte messages, one run each from the command line, so
the plain column differs a little from the benchmarks in [section
2.9](#29-measured-throughput-against-the-kernels-ceiling).)

| Connections | plain | TLS | deflate + TLS |
|---|---|---|---|
| 1 | 2.81 | 0.89 | 0.46 |
| 4 | 3.61 | 3.18 | 1.69 |
| 8 | 3.20 | 4.57 | 3.17 |
| 16 | 3.18 | 2.82 | 6.27 |
<!-- src: SocketStream/RESULTS.md "2026-11-15: where protected transfers spend their time" second table; "DEFLATE + TLS scales almost linearly (13.6x at 16)" -->

**One connection on several cores** is possible for encryption, because TLS cuts the stream into records of up to 16 KB,
and each can be encrypted without the others once its number is known. `TLSRecordSealer` has a count of `sealingLanes`
for that: several cores encrypt a batch's records at once, each straight into its place in the output, and the bytes are
the same as with one. In memory ChaCha20-Poly1305 goes from 2.0 GB/s on one core to 7.6 on four and 13.9 on eight. Over
a real socket the gain is much smaller: from 1.35–1.54 to 1.77–1.87 GB/s on four, and nothing more on eight.
<!-- src: SocketStream/RESULTS.md "2026-11-18: TLS records sealed in parallel" table; "Loopback, one connection, 16 KB payloads, interleaved runs" table; Protection.swift `sealingLanes` -->

The limit is then the other end, which decrypts one record after another at about 2 GB/s. Decrypting in parallel is
harder than encrypting. A record may end in padding, which is encrypted with the rest, so where the next record's text
belongs in the output is known only when this one is decrypted.
<!-- src: SocketStream/RESULTS.md "The receiver is now the limit ... Opening in parallel is harder than sealing" -->

#### 2.9 Measured throughput against the kernel's ceiling

A figure such as "7 GB/s" says little until you know what the kernel can do. So we measured that alone: a C program with
blocking sockets on plain threads, and no Swift at all.

| Blocking C sockets, 1 MB writes | 1 pair | 2 | 4 | 8 | 16 |
|---|---|---|---|---|---|
| Loopback TCP, default buffers | 7.0 GB/s | 5.3 | 3.7 | 3.4 | 3.1 |
| Unix-domain socketpair | 29.5 GB/s | 33.8 | 39.9 | 47.0 | 40.8 |
<!-- src: SocketStream/RESULTS.md "The ceiling: loopback TCP, not the executors or the parsing" table (4 MB buffers row omitted) -->

Local TCP moves about 7.5 GB/s for the whole machine, and the total *falls* as connections are added, in C as in Swift,
because the kernel handles them one at a time there. Larger socket buffers don't help. Unix-domain sockets, which skip
TCP, carry four to six times more, but the package has no such sockets. Against that ceiling, these are SocketStream's
plain transfers on the M3 Ultra:
<!-- src: SocketStream/RESULTS.md "The ceiling" bullets -->

| Workload | Bandwidth | Packets/s |
|---|---|---|
| 64 B payloads, 1 connection | 2.81 GB/s | 22.4 M |
| 1 KB payloads, 1 connection | 6.35 GB/s | 5.8 M |
| 16 KB payloads, 1 connection | 7.3 GB/s | 444 K |
| Raw (no MQTT), 1 connection | 7.4–7.5 GB/s | |
| 64 B payloads, 2 / 4 / 8 connections | 4.3 / 4.4–4.9 / 3.7 GB/s | 34.3 / 34–39 / 29.7 M |
<!-- src: SocketStream/RESULTS.md "Results" table, `frames` column -->

From 16 KB up, messages travel as fast as raw bytes: the payload is copied once, into the sender's batch, and the
receiver parses it where it lies. Small messages are limited by the work for each. One takes 45 ns with each end on its
own core, of which encoding or checking is 23 to 27 ns, and the rest is the kernel's copying and its system calls. And
the executors cost nothing that we can see: raw bytes run at 7.5 GB/s, faster than the C program does with writes of the
same 256 KB (5.6 GB/s).
<!-- src: SocketStream/RESULTS.md "Large packets saturate the socket" and "Small packets are bound by per-packet work"; "The ceiling" bullets (5.6 GB/s with 256 KB writes) -->

#### 2.10 What each prototype contributed

Each interface here promises speed. The table says what each does, and what it was worth when measured:

| Prototype or interface | What it did | Measured contribution |
|---|---|---|
| Split continuations and `resumeSynchronously` | A waiting read or write goes on directly on the thread that watches the socket | Tasks never hop after they start: 6 changes of thread in a transfer, whatever its length |
| `PThreadTaskExecutor` with kqueue, `executorPreference:` | A thread for each sender and receiver, or a pool for all | Equal within noise at the ceiling (4.3–4.7 against 4.2–4.8 GB/s) |
| `nonisolated(nonsending)` on every async function | No checks around socket calls | 0.9 `swift_task_switch` for each socket operation instead of 2.5; a small part of 13.6 to 14.6 M messages/s |
| `ByteBuffer.receive` | A read suspends with its output span in place | 1 unsafe expression instead of 9 |
| Pipelines on the I/O task | Compress and encrypt in place, no task for a stage | The transfer's time is the sum of its stages' times; no allocation for a message |
| `sealingLanes` | A connection encrypts on several cores | +25% (ChaCha20) and +22% (AES-GCM) at 16 KB through a socket; nothing past 4 cores |
<!-- src: rows from SocketStream/RESULTS.md sections cited in 2.4 through 2.8; "2.5 to 0.9" is the per-operation column of the table in "Concurrency: no hops" -->

The speed comes from elsewhere: from messages that cost little and allocate nothing, from fast stages, and from more
cores where a stage is the limit. What the new interfaces give is a program whose loops stay on their threads without
any effort of ours, and a runtime in which that can be shown.

### 3. NativeAEA: from threads to structured concurrency

SocketStream waits all the time and computes little. An archive extractor is the opposite. NativeAEA unpacks the
formats in which Apple ships Xcode: a **walker** reads the archive's table of contents in order, **decoders** decrypt
and decompress its blocks in parallel, and **writers** create the files. With threads, such a pipeline is built from
semaphores and condition variables. Ours is one tree of tasks for each operation: the walker is the calling task, and
everything else is its child. Extracting a `.xip` on the M3 Ultra runs 59 tasks: the walker, 32 decoders, 1 task that
reads ahead, 24 writers, and 1 that checks the contents.
<!-- src: NativeAEA/RESULTS.md "(concurrency)"; NativeAEA/ARCHITECTURE.md §9 first paragraph -->

[CONCURRENCY.md, section 7.1](CONCURRENCY.md#71-xcodes-xip-and-aea-end-to-end) follows an extraction from end to end,
and [section 7.2](CONCURRENCY.md#72-nativeaea-from-threads-to-structured-concurrency) there compares the tasks with the
threads they replace: the same time, the same instructions, and 190 to 270 MB less memory. This section keeps to what
the tasks themselves cost.

#### 3.1 Primitives: `Mutex` plus a continuation

The tasks wait for each other at every step: a decoder for a free buffer, a writer for a file to write, the walker for
the next decoded block. Where a thread would block, a task suspends. Each of these waits is a lock (`Mutex`, from the
module `Synchronization`) around a little state, with a list of continuations in it, and follows the recipe of [section
1.6](#16-continuations-checked-and-unsafe).
<!-- src: NativeAEA/ARCHITECTURE.md §9 "The primitives" -->

Two decisions keep them cheap. A buffer that is given back goes straight to the task that has waited longest, and wakes
only that one; waking everybody, so that all but one go back to sleep, happens only when an operation ends or fails. And
the room for waiting tasks is made once, at the start, so a wait allocates nothing. They are written once, in BytesAsync
(Part I, ["Waiting primitives: one implementation each"](#waiting-primitives-one-implementation-each)), and
[CONCURRENCY.md, section 2.4](CONCURRENCY.md#24-what-is-built-on-it) lists them.
<!-- src: NativeAEA/ARCHITECTURE.md §9 "One waiter per event, resumed outside the lock", primitive table -->

#### 3.2 `@concurrent` entry points and `nonsending` internals

An archive with many small files makes the walker call `async` functions all the time, a few for each entry. As plain
`nonisolated` functions, each of them asks on entry and after every call whether it is on the right executor. The four
public functions (`extract`, `forEachEntry`, `decrypt`, and `verify`) are `@concurrent`, so they leave the caller's
actor once, and everything inside is `nonisolated(nonsending)`. For an archive of 1,001 files, that changes the number
of calls to `swift_task_switch` like this:

<!-- viz: opt-concurrency-switches-aea -->
| Operation | `swift_task_switch` before | after |
|---|---|---|
| Extraction | 21,374 | 1,467–1,481 |
| Listing | 6,222 | 312 |
<!-- /viz -->
<!-- src: NativeAEA/RESULTS.md "What mattered" (21,374 → 1,481); NativeAEA/ARCHITECTURE.md §9 "Executors and priorities" (listing 312, 6,222 before; extracting 1,467 (21,374)). The two records of the same measurement differ; shown as the range. -->

Before, there were about four checks for each entry. After, there is about one for each time a task really waits, which
is mostly a writer waiting for its turn in the file system. As in SocketStream, they were checks and not hops: the
Swift Concurrency instrument shows no change of thread inside the pipeline.
<!-- src: NativeAEA/RESULTS.md "nonisolated(nonsending) on every internal async function"; ARCHITECTURE.md §9 -->

Tasks are not faster than threads here, and that is the result to remember: on an idle machine the two forms differ by
less than 3% in time, in both directions. What tasks give is structure. Cancelling one task ends the whole operation and
gives every buffer back, and the library has no threads of its own to manage.
<!-- src: NativeAEA/RESULTS.md "Old (threads) against new, interleaved on an idle machine" table (2.11 → 2.11, 10.30 → 10.01, 2.67 → 2.74, 9.39 → 9.64 s: 0, −2.8, +2.6, +2.7%) -->

#### 3.3 Did 32 CPU-bound decoders starve the pool?

[Section 1.1](#11-tasks-executors-and-the-cooperative-pool) ended with a worry: 32 decoders that compute for 100 ms
without suspending can hold all 32 threads of the pool, and the walker, on which everything depends, waits behind them.
In a trace the worry looks real. The first writers to be woken waited up to 250 ms for a thread, although the median was
25 µs.

We tried three cures, each timed against the same pipeline on threads: decoders that offer their thread to others after
every block (`Task.yield()`), decoders that do so only after they have woken the walker, and decoders with a lower
priority than the rest. None made a difference beyond the noise: 10.1 to 11.1 s for a `.xip` in every variant. The long
waits happen only at the start. After that the decoders are faster than the writers, run out of free buffers, and sleep,
and so the pool has threads to spare.
<!-- src: NativeAEA/ARCHITECTURE.md §9 "Executors and priorities"; NativeAEA/RESULTS.md "32 CPU-bound decoder tasks didn't starve the walker" -->

So the decoders run at the caller's priority, on the ordinary pool, and never yield. Measure before you add an executor.
Work that *blocks* a thread in the kernel is another matter, and [CONCURRENCY.md, section
1.6](CONCURRENCY.md#16-blocking-calls-stay-off-the-cooperative-pool) has that case.

One thing does have to be set: the priority at the entry. A command-line tool's main task runs at 21, below
user-initiated work, and a child can't rise above its parent. So a tool starts its work in a new task with the right
priority, and code that is called by others raises the calling task, with BytesAsync's `withPriority(_:operation:)`
([CONCURRENCY.md, section 6](CONCURRENCY.md#6-priority-in-practice)).
<!-- src: NativeAEA/ARCHITECTURE.md §1; Bytes/Sources/BytesAsync/Offloading.swift `withPriority` comment; LESSONS.md "A child task can't be raised above its parent" -->

#### 3.4 One cancellation handler, and cancellation that releases everything

When you press Cancel, dozens of tasks are asleep, each waiting for another. A flag wakes none of them. The pipeline has
one cancellation handler, around the whole task group, and it does two things at once. It marks the operation as failed,
so that writers skip what is left. And it closes the pools and queues, which wakes every task that waits on one with the
answer "closed".

The queue of files to write is the exception. It stays open, and the writers empty it without writing, because every
entry in it holds a buffer that has to be given back. A failure takes the same path: the first error is kept, and
everything closes. The tests check that no buffer is in use after an operation, whether it succeeded, failed, or was
cancelled.
<!-- src: NativeAEA/ARCHITECTURE.md §11 "Failure and cancellation", "The first error wins" -->

#### 3.5 Two smaller lessons from the same pipeline

**Slots that are held for too long.** A pool of four slots for large files looks sufficient when writing one is quick.
But the walker took a slot when it *queued* a file, and the slot came back when the file was *written*, so each was held
for as long as the queue was long. The walker waited 6.0 s of 9.0 s. Size such a pool by how long a slot is held, not by
how long the work takes (Part II, [section 11](#11-techniques-in-the-projects-built-on-bytes), has the cure).
<!-- src: LESSONS.md "A pool of slots that jobs hold until they finish waits on the queue's latency" -->

**Buffers that stay as large as their largest use.** Each of 32 decoders has a read buffer of 16 MiB, and once a page of
it has been touched it counts as used memory until the buffer is freed. Telling the kernel after each use that the pages
can go (`madvise`) saves 170 to 230 MB and costs no time that we can measure.
<!-- src: LESSONS.md "A buffer sized for the largest item stays resident at that size" -->

### 4. NativeZipArchive's worker pools and BytesAsync's offload

#### 4.1 NativeZipArchive: pools, queues, and the kernel's limit

The entries of a ZIP archive don't depend on each other, so they can be extracted in any order on any number of tasks.
The obvious code starts a task for each entry. For 300,000 entries that is 300,000 tasks and as many decoders. Dividing
the entries into equal shares, one for each core, is no better: one share contains the largest file, and the other
cores wait for it.

What works is a **worker pool**: a fixed number of child tasks, each of which takes the next entry as soon as it has
finished one, and keeps its decoder and its buffers from entry to entry. "The next entry" is one atomic counter, so
there is no lock and no queue. BytesAsync has this loop as `forEachClaimed`, and all our format libraries use it.
[CONCURRENCY.md, section 3](CONCURRENCY.md#3-handing-out-work) takes it apart, with the reason for its least obvious
rule: after cancellation the workers go on taking entries, since somebody may be waiting for each of them.
<!-- src: Bytes/Sources/BytesAsync/WorkerLoops.swift `forEachClaimed`, `checkEach`, `ChildTaskBody` -->

Three things decide how fast such a pool is here.

**The kernel sets its width, not the cores.** Tasks that create files meet in the file system, which makes them wait for
each other. Beyond a handful, more tasks only make the kernel busier. So few tasks at a time are in system calls, while
any number decompress (Part II, ["NativeZipArchive: the kernel is the
limit"](#nativeziparchive-the-kernel-is-the-limit), has the measurements).
<!-- src: NativeZipArchive/Sources/NativeZip/ZipArchive+Extraction.swift `ZipExtractor` doc comment "Parallelism (Disk's)"; NativeZipArchive/Benchmarks/RESULTS.md "cap file-creation width at 8" -->

**Writing starts before planning ends.** Each file is handed to the writers as soon as its name and place are known.
Folders are made at once, links after all files, and the folders' dates last, the deepest first, because creating a file
in a folder changes its date.
<!-- src: ZipArchive+Extraction.swift `ZipExtractor` doc comment -->

**One large entry needs two tasks.** Its data has to be decompressed in order and written in order, but one can overlap
the other: a child task fills one buffer while the writer writes the other, and they swap. The two meet in an
`AsyncHandoff`, whose `send` returns when the writer has taken the buffer, and nothing is allocated for a swap. Several
tasks writing one file would gain nothing, since the kernel lets one in at a time.
<!-- src: NativeZipArchive/Sources/NativeZip/ZipContentSource.swift `writeOverlapped`; ZipDecoder.swift `typealias ChunkHandoff = AsyncHandoff<ZipDecoder.Chunk>`; Disk/Sources/Disk/PayloadPump.swift `defaultOverlapThreshold` (4 MiB); NativeZipArchive/Benchmarks/RESULTS.md "One large stored file (1 GB)" -->

#### 4.2 BytesAsync: offloading synchronous work

A compressor is an ordinary function that computes. Called from an actor, it holds that actor until it is done, and if
that is the main actor the window freezes. How do you get it off? BytesAsync has two answers for a pipeline stage:

- **`concurrently()`** runs each call in a `@concurrent` function, on the cooperative pool and still in the calling
  task. A caller that is on the pool already doesn't change threads at all.
- **`offloaded(to:)`** suspends the task and runs the work on a Dispatch queue. That is two changes of thread for each
  call, whoever calls.
<!-- src: Bytes/Sources/BytesAsync/Offloading.swift header comment -->

The first is the default. Compressing in pieces of 64 KiB at DEFLATE's level 1 takes the same time with it as in place,
and 7% longer with the queue. The queue is for work that runs for seconds and would hold one of the pool's few threads
for as long, or that should have a priority of its own. [CONCURRENCY.md, section
5](CONCURRENCY.md#5-off-the-cooperative-pool) has both functions, and the same choice for codecs that run on several
cores at once.
<!-- src: LESSONS.md "Offload synchronous work with a @concurrent function … DEFLATE level 1 in 64 KiB calls: same time as in place, a Dispatch queue hop +7%"; Offloading.swift header comment -->

Borrowed memory sets a limit to this. A span can't go to a `@concurrent` function, nor to a child task, since the
compiler can't see that the other side is done with it in time. So a codec that fills the caller's buffer stays on the
caller's executor, as `nonisolated(nonsending)`, and only its workers run elsewhere. They get the memory as a **lent**
value: `withLentBytesAsync` and `withLentFreeCapacityAsync` turn a span into a pointer that may be sent to other tasks,
for the length of one call that waits for all of them. Part IV, [section
3.2](#32-read-only-spans-shared-with-child-tasks), shows the code and what the compiler says without it.
<!-- src: LESSONS.md "async APIs that take inout storage are nonisolated(nonsending)"; BytesCompression/Sources/BytesCompressionAsync/ParallelCodecs.swift header; Bytes/Sources/BytesAsync/Lending.swift header comment and doc comments -->

### 5. Limitations and compiler bugs met in concurrency and nearby

Code like this lives at the edge of what the language can do, and runs into errors that look like its own. The tables
list those that cost us the most time, on Swift 6.4 and on the pull request's compiler, each with what it looks like
from outside and the way around it.

**Types and errors.** These appear in any code that uses typed throws, noncopyable types, or spans. The first is the one
to remember, because nothing warns you: the program compiles, and throws the wrong error.

| Issue | What you see | Way around it |
|---|---|---|
| A closure that is `throws(E)`, passed to an older generic `rethrows` function such as `Array.withUnsafeMutableBytes` (swiftlang/swift#90291) | The wrong error, silently; with a `Void` or tuple result the compiler crashes | `array.withOutputRawSpan { }` or `array.mutableSpan.withUnsafeMutableBytes` |
| `do { } catch` around a call with typed throws | The error is put in a box: one allocation for each that is thrown | `do throws(E) { }` |
| One name for a synchronous and an `async` method that both take a `throws(E)` closure | "Ambiguous use" in `async` code | Two names: `fill` and `receive`, `withLentBytes` and `withLentBytesAsync` |
| A call that uses up a noncopyable value, through `?.` on a `let` (`holder?.token.use()`; related: swiftlang/swift#93788) | "Consumed more than once", or "copy of noncopyable typed value. This is a compiler bug" | Unwrap first: `if let holder = consume holder { … }` |
| An optional of an optional `Continuation` in generic code | The compiler overflows its stack in debug builds; release builds compile | A small noncopyable `enum` instead |
| A span of a global `let` in another file | "Lifetime-dependent value escapes its scope", in debug builds only | Bind the global to a local first |
| A span captured through two closures, or borrowed from a property while a closure changes another property | Doesn't compile | Pass both as parameters to a `static` function |
| An `enum` that isn't `Sendable`, returned from `Mutex.withLock` | A warning from the pull request's compiler, none from Xcode's | Make the type `Sendable`; build new API with both compilers |
| `#expect` in Swift Testing, on a property of a noncopyable value or on a span | Doesn't compile | Bind the property, or what you read from the span, to a `let` first |
<!-- src: LESSONS.md (rethrows bug #90291; "do throws(E)"; sync/async overload ambiguity; span-of-global; two-closure spans; "`#expect` can't read a `~Copyable` value's property"; "Noncopyable continuations and buffer leases" compiler bugs) -->

**The unreleased sockets.** These matter only if you try the package that SocketStream uses. All of them end a program
without naming the cause.

| Issue | What you see | Way around it |
|---|---|---|
| The program loads the system's concurrency runtime instead of the toolchain's | The first socket operation crashes, or the program ends silently | Name the runtime in the executable (`-dyld_env`); `swift test` replaces the environment variable |
| A connection or listener is destroyed without being closed | The executor stops the program, which hides the error that led there | Close both on every path that fails |
| One task accepts all connections | All reading happens on that task's executor | A listener for each pair, made on the receiver's executor |
| `PThreadTaskExecutor` can't lend its buffers yet | `read { }` and `write { }` with a closure stop the program | Encode into a buffer of your own, and write that |
| Builds of a pull request's compiler are deleted after a while, and the package follows the compiler closely | The package no longer compiles | Pin the package's revision and the compiler together |
<!-- src: SocketStream/RESULTS.md "Notes on swift-platform-executors", "Receiver fix", and "Leased buffers" -->

**Measuring.** package-benchmark counts allocations by standing between the program and `malloc`. That costs about 10%
in large transfers, and it stops the program when a thread ends. So count allocations in benchmarks with one thread, and
measure time in others.
<!-- src: SocketStream/RESULTS.md (interposer about 10%); LESSONS.md malloc interposer trap -->

Two traps are not in the compiler at all. The first `URLSession` request to a new domain, and the first `open` of a file
in `Downloads`, `Desktop`, or `Documents`, can wait for a privacy prompt of macOS that you may not see, and the program
hangs without using any CPU time. Look for the prompt before you look for a deadlock.
<!-- src: LESSONS.md "The first URLSession request to a new domain waits on a security prompt" and "A program blocked in open … waits on a privacy prompt" -->

## Part IV. Swift features for performance and safety

FOUNDATIONS.md and Parts I to III show what this code does with the Swift that exists. This part asks the reverse
question: which features would make the code faster or safer, which of them Swift already has, and which it does not.
Each missing feature below has the same four parts. **Need** says what the code has to do. **Today** shows what Bytes
does instead, with the real code. **Cost** says what the workaround costs, in unsafe sites, instructions, or
allocations. **Proposal** names the Evolution proposal, pull request, or forum thread that tracks it, and its state.

The counts are instruction and site counts, not cycles: fewer instructions can be slower, so a performance claim here is
a reason to measure. The compiler is Xcode 27.3's Swift 6.4.4, and where we say a thing "does not compile", that is the
compiler we mean. SocketStream uses a Swift 6.5-dev toolchain.

### 1. Where each feature stands

The table is the whole part in one place. The first group is what Bytes and the projects on it use (section 2 says what
each makes possible), the second is what ships but we have not adopted, the third is accepted or implemented but absent
from Xcode 27.3, the fourth is still a proposal or an experiment, and the last is what we found no proposal for
(section 3 has the detail).

<!-- viz: opt-concurrency-features -->
| Feature | Status | What Bytes does today or with it | Section |
|---|---|---|---|
| Span, RawSpan, MutableSpan, OutputSpan ([SE-0447](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0447-span-access-shared-contiguous-storage.md), [0467](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0467-MutableSpan.md), [0485](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0485-outputspan.md)) | Shipped (Swift 6.2), in use | Every parser hands out views; no copies | [2.1](#21-spans-and-escapable-types) |
| Nonescapable types ([SE-0446](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0446-non-escapable.md)) | Shipped (Swift 6.2), in use; the lifetime annotations are the experimental `Lifetimes` feature | Cursors and views checked at compile time | [2.1](#21-spans-and-escapable-types) |
| Noncopyable types ([SE-0390](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0390-noncopyable-structs-and-enums.md), [0427](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0427-noncopyable-generics.md)) | Shipped (Swift 5.9, 6.0), in use | Cursors, `ByteBuffer`, buffer leases | [2.2](#22-noncopyable-types-and-leases) |
| Typed throws ([SE-0413](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0413-typed-throws.md)) | Shipped (Swift 6.0), in use | Errors that stay values | [2.3](#23-typed-throws) |
| `@inline(always)` ([SE-0496](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0496-inline-always.md)) | Shipped (Swift 6.3), in use | A guarantee in the largest hot loops | [2.4](#24-inlinealways) |
| `@export(implementation)` ([SE-0497](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0497-definition-visibility.md)) | Shipped (Swift 6.3), in use | Generic code and internal stored properties: smaller `__text` | [Part II, 5](#exportimplementation-for-generic-code-and-what-cross-module-optimization-already-carries) |
| `InlineArray` ([SE-0453](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0453-vector.md), [0452](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0452-integer-generic-parameters.md)) | Shipped (Swift 6.2), in use | Block views that vectorize | [2.5](#25-inlinearray) |
| Strict memory safety ([SE-0458](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0458-strict-memory-safety.md)) | Shipped (Swift 6.2), in use | Every `unsafe` marked and explained | [2.6](#26-strict-memory-safety) |
| `sending`, `nonisolated(nonsending)`, `@concurrent` ([SE-0430](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0430-transferring-parameters-and-results.md), [0461](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md)) | Shipped (Swift 6.0, 6.2), in use | Loops that stay on their thread | [2.7](#27-sending-nonisolatednonsending-and-concurrent) |
| `Mutex`, `Atomic`, `Continuation` ([SE-0433](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0433-mutex.md), [0410](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0410-atomics.md), [0528](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0528-noncopyable-continuation.md)) | Shipped (Swift 6.0, 6.0, 6.4), in use | Waits that allocate nothing and cannot resume twice | [2.8](#28-mutex-atomic-and-continuation) |
| Package traits ([SE-0450](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0450-swiftpm-package-traits.md)) | Shipped (Swift 6.1), in use | The optimized, portable, and no-C builds | [2.9](#29-package-traits-and-macros) |
| Safe `RawSpan` loads ([SE-0525](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0525-rawspan-safe-loading-api.md)), `withTemporaryAllocation` over `OutputSpan` ([SE-0524](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0524-span-temporary-allocation.md)) | Shipped (Swift 6.4), in use | Checked loads and stores; C strings and chunk buffers | [2.10](#210-safe-loads-output-spans-and-c-declarations) |
| Borrow accessors ([SE-0507](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0507-borrow-accessors.md)) | Shipped (Swift 6.4), not adopted | Would end the `InlineArray` copy trap | [5](#5-available-now-and-not-yet-adopted) |
| `Iterable` ([SE-0516](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0516-borrowing-sequence.md)), `Ref` and `MutableRef` ([SE-0519](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0519-ref-mutableref-types.md)) | Shipped (Swift 6.4), not adopted | Walkers with `Escapable` elements; cursors without boxes | [5](#5-available-now-and-not-yet-adopted) |
| `@specialized(where:)` ([SE-0460](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0460-specialized.md)), cancellation shields ([SE-0504](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0504-task-cancellation-shields.md)) | Shipped (Swift 6.3, 6.4), not adopted | No sweep needed | [5](#5-available-now-and-not-yet-adopted) |
| Split continuations ([SE-0564](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0564-split-continuations.md)) | Implemented (Swift 6.5) | SocketStream's pull request toolchain | [3.9](#39-cancellation-safe-waits) |
| `Span(ofOne:)` ([SE-0551](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0551-span-of-one.md)), `InlineArray: Hashable` ([SE-0543](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0543-inline-array-hashable.md)) | Implemented (Swift 6.5) | Not in Xcode 27.3 | [3.13](#313-smaller-gaps) |
| Bulk update for `MutableSpan` ([SE-0558](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0558-mutablespan-bulk-updates.md)) | Accepted; `updateAll(copying:)` does not exist in Swift 6.4.4 | The `copyBytes` family | [3.7](#37-bulk-updates-and-searching-spans) |
| Mutation in a noncopyable `deinit` ([SE-0544](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0544-mutate-or-consume-in-deinit.md)), `Disconnected` ([SE-0538](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0538-disconnected.md)) | Accepted; `self` is immutable in a `deinit` in Swift 6.4.4 | A heap holder to wipe secrets | [3.13](#313-smaller-gaps) |
| Task cancellation scopes ([SE-0568](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0568-task-cancellation-scopes.md)) | Accepted | One cancellation handler per operation | [3.9](#39-cancellation-safe-waits) |
| `Cell` and `MutableCell` ([SE-0556](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0556-cell.md)) | In review | `nonisolated(unsafe) let base` | [3.8](#38-memory-that-others-write) |
| `@once` and `@callable(once)` ([SE-0571](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0571-called-once-functions.md)) | In review; experimental `OnceFunctions` flag | Ordinary closures | [3.13](#313-smaller-gaps) |
| Lifetime annotations spelled `@lifetime` ([swift-evolution PR 3145](https://github.com/swiftlang/swift-evolution/pull/3145)) | Open pull request; does not parse in Swift 6.4.4 | `@_lifetime` and `_overrideLifetime` | [3.4](#34-spans-in-classes-and-the-lifetime-annotations) |
| `InputSpan` ([forum 90942](https://forums.swift.org/t/90942), swiftlang/swift#94535) | Pitch | `withFreeCapacity` and `ByteBuffer` | [3.5](#35-views-of-free-capacity-and-input) |
| Span-based `FileDescriptor` I/O ([forum 84323](https://forums.swift.org/t/pitch-span-adoption-in-filedescriptor-i-o/84323)) | Pitch | Disk's wrappers | [3.10](#310-file-descriptors-prefetch-and-neon) |
| Async access to span pointers ([forum 91016](https://forums.swift.org/t/91016)) | Pitch | `LentBytes` | [3.2](#32-read-only-spans-shared-with-child-tasks) |
| Splitting a `MutableSpan` into disjoint live parts | No proposal; SE-0467 lists it as a future direction | `LentMutableBytes`, `UnsafeLanes` | [3.1](#31-splitting-a-mutable-span-for-parallel-workers) |
| Read-only spans shared with child tasks | No proposal found | `LentBytes`, `withLentBytesAsync` | [3.2](#32-read-only-spans-shared-with-child-tasks) |
| A bounds proof the compiler can use, or range-carrying indices | No proposal found | Unchecked loads behind one check | [3.3](#33-a-bounds-proof-the-compiler-can-use) |
| Immortal spans from static data | Discussed, not formalized ([forum 88323](https://forums.swift.org/t/what-is-an-immortal-static-string/88323)) | `StaticString.bytes` with `_overrideLifetime` | [3.6](#36-immortal-spans-from-static-data) |
| A safe prefetch | No proposal ([forum 66569](https://forums.swift.org/t/66569)) | `Builtin.int_prefetch_RawPointer` | [3.10](#310-file-descriptors-prefetch-and-neon) |
| NEON `tbl` and other intrinsics from Swift | No proposal found | `CBytesNEON`, `CBytesCrypto`, `CBytesCRC` | [3.10](#310-file-descriptors-prefetch-and-neon) |
| Span searching and comparison | Absent from Swift 6.4.4 | `commonPrefixLength`, `firstByteOffset`, own sorts | [3.7](#37-bulk-updates-and-searching-spans) |
| `Iterable` over `~Escapable` elements | Discussion ([forum 90530](https://forums.swift.org/t/90530)); `Iterable.Element` must be `Escapable` | Closure-based `forEach` over records | [3.13](#313-smaller-gaps) |
| Typed-throws inference for unannotated closures | `FullTypedThrows` is experimental and rejected by Xcode's compiler | Annotate every hot closure | [3.12](#312-typed-throws-for-closures) |
<!-- /viz -->
<!-- src: proposal headers from raw.githubusercontent.com/swiftlang/swift-evolution/main/proposals/ (0544, 0556 "Cell and MutableCell", 0558, 0564 "Implemented (Swift 6.5)", 0568 "Accepted", 0538, 0551, 0543, 0529, 0571 "Active Review"); probes for "does not exist"/"does not compile" on Swift 6.4.4 -->

### 2. Features adopted that paid

#### 2.1 Spans and `~Escapable` types

A parser that hands out its fields has two bad choices. It copies each field into an array or a `String`, which costs an
allocation for each, or it hands out a pointer, and nothing stops you from using that after the buffer is gone. A
**span** is the third choice: a view of memory, a pointer with a count, that knows its bounds. And a **nonescapable**
type (`~Escapable`) is one that the compiler doesn't let outlive what it was borrowed from. Together they make "this
field is a view of the input" a rule that is checked at compile time and costs nothing when the program runs ([Part I,
section 1](#1-borrowed-memory-spans-and-inlinearray)).

MQTT shows what it is worth. A parser that hands out every field as a view takes 1/8.6 of the time of one that copies
them into `[UInt8]` and `String`, on one core. On all cores it takes 1/18.6, because the copying parser's three or four
allocations for each message compete for the allocator.
<!-- src: MQTT/Benchmarks/RESULTS.md "The views against the conventional code" (8.6x one core, 18.6x all cores) and (3–4 allocations per packet) -->

The price is that the language for it is unfinished. A function that returns a span has to say what the span borrows
from, and the annotation for that, `@_lifetime`, is an experimental feature that each package turns on. In a few dozen
places we have to override what the compiler concludes (section 3.4).
<!-- src: Bytes/Package.swift `.enableExperimentalFeature("Lifetimes")`; git grep _overrideLifetime at b066da7: 33 lines, 19 files -->

#### 2.2 Noncopyable types and leases

Some values must exist once. A cursor that is copied by accident reads the same field twice, and a buffer that two tasks
give back corrupts a pool. A **noncopyable** type (`~Copyable`) has one owner at a time, and the compiler checks it.
Bytes' cursors are such types. So is the buffer that a pool lends out: it is a **lease**, which goes back to the pool
when its owner drops it, and giving it back twice doesn't compile.
<!-- src: LESSONS.md "Noncopyable continuations and buffer leases"; Bytes/Benchmarks/RESULTS.md "BytesAsync on the standard library's `Continuation`" -->

There are costs, which you meet in this order. Such a value can't go into a tuple or an `Array`. A closure can't use up
one that it has captured. A lease goes back at the end of its scope, not after its last use, so you may have to end the
scope early. And optionals of such values meet two compiler bugs ([Part III, section
5](#5-limitations-and-compiler-bugs-met-in-concurrency-and-nearby)).
<!-- src: LESSONS.md "Noncopyable continuations and buffer leases" bullets "Noncopyable shapes that work", "lifetimes are lexical", "Compiler bugs"; ~/Scratch/swift-bugs/22 -->

#### 2.3 Typed throws

An error thrown by a function that `throws` may be of any type, so Swift puts it into a box on the heap: an allocation
for each throw. That is fine for a file that can't be opened, and not for a parser that throws "need more input" in its
normal course. `throws(BytesError)` names the one type that can come, and the error is then returned like any other
value ([FOUNDATIONS.md, section 4.8](FOUNDATIONS.md#48-typed-throws-and-error-boxing)). Our decoders allocate nothing
for an error, and reading the headers of an archive with 170 entries takes 63 K instructions, against 66 K where the
error is caught in a way that boxes it ([Part II, technique 4](#technique-4-typed-throws-without-boxing)).
<!-- src: Bytes/Benchmarks/RESULTS-lz4-lzfse.md "Code generation"; NativeAEA/RESULTS.md "Opening" bullet; SE-0413 -->

What remains is a few instructions of rarely used code at each `throw`, in which the program asks for the system's
version. Section 3.12 has the gap that you will notice, closures, and the table in Part III, section 5, the bug.
<!-- src: Writeups/Library-Survey-2026-11-23.md "Protocols" callouts; OPTIMIZATION.md (old) §4.8 probe -->

#### 2.4 `@inline(always)`

A small function is free only if the compiler copies its body into the caller (**inlining**), and the compiler stops
doing so once the caller has grown large. That is a sensible rule for most code, and the wrong one for the inner loop of
a compressor, where each of those small functions runs for every byte. The old attribute `@inline(__always)` is a hint,
which the compiler declines in exactly such loops. `@inline(always)`
([SE-0496](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0496-inline-always.md), Swift 6.3) is a
guarantee. Brotli's encoder at quality 5 runs 2 to 8% fewer instructions with it, because its search for matches stays
in the loop that uses it. In small functions the hint is enough, but it is needed there too: a parser for a record of 17
fields that a macro generates runs about 1.5 times the instructions without it.
<!-- src: LESSONS.md "`@inline(__always)` is a hint; `@inline(always)` is a guarantee"; "Generated code needs `@inline(__always)`" (297 K / 199 K); Bytes/Sources/BytesMacrosPlugin/BinaryRecordMacro.swift -->

#### 2.5 `InlineArray`

Much binary data comes in blocks: 64 bytes for a hash, 48 for a step of Base64. Loading four vectors from such a block
with an offset for each means four bounds checks, or one check by hand and four unsafe loads. `InlineArray<N, T>`
([SE-0453](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0453-vector.md)) is an array whose length is
part of its type and whose elements lie in the value itself. So a span of `InlineArray<64, UInt8>` is a span of blocks,
and one check of the block's number covers all 64 bytes. The four loads take 33 instructions with checked offsets, 9
with unsafe ones, and 8 this way (and about 20 once, before the loop).
<!-- src: Writeups/Library-Survey-2026-11-23.md "Block loops" row; OPTIMIZATION.md Part II section 1 "Typed spans of blocks" -->

There is a trap. An `InlineArray` that is a stored property, or a `borrowing` parameter, may be *copied* each time you
index it, all of it. In a function that builds a table for Zstandard, those copies were 22% of the time for a frame of 4
KB, and nothing in the source shows them. Take the array's `span` once, and index that.
<!-- src: LESSONS.md "`InlineArray` passed `borrowing` can be copied at every subscript"; Library-Survey "Patterns" row "`InlineArray` as a class property" -->

#### 2.6 Strict memory safety

Fast code for binary data can't do without unsafe operations entirely, and the danger is losing track of them. With
`.strictMemorySafety()`
([SE-0458](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0458-strict-memory-safety.md)) the compiler
warns about every unsafe expression that isn't marked `unsafe`, and our own rule is that each mark has a comment that
says why it is safe there. "Where does this code go unchecked?" becomes a search with a complete answer. Section 4 says
what that search finds.
<!-- src: AGENTS.md "Swift style"; SE-0458 -->

#### 2.7 `sending`, `nonisolated(nonsending)`, and `@concurrent`

An `async` function used to go to the cooperative pool whoever called it. That costs a check at every call, and it rules
out parameters that can't be shared between threads, which a borrowed span is. The three spellings let a function say
where it runs and what it may be given ([Part III, section 1.3](#13-isolation-actors-and-where-a-function-runs)). They
took the checks in NativeAEA's extraction of 1,001 files from 21,374 to 1,481, and they are why an `async` function can
fill a caller's span at all.
<!-- src: NativeAEA/RESULTS.md "What mattered"; Bytes/Sources/BytesAsync/AsyncByteTransform.swift doc -->

#### 2.8 `Mutex`, `Atomic`, and `Continuation`

A task that waits needs a lock, a little state, and a continuation ([Part III, section
1.6](#16-continuations-checked-and-unsafe)). All three are now in the system's libraries, as types whose misuse doesn't
compile: `Mutex` ([SE-0433](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0433-mutex.md)) gives out
its state only inside `withLock`, `Atomic`
([SE-0410](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0410-atomics.md)) asks for the memory
ordering at each use, and `Continuation`
([SE-0528](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0528-noncopyable-continuation.md)) can be
resumed only once. What used to be a program that hangs is now an error from the compiler, or a stop with a message, and
a wait allocates nothing.
<!-- src: LESSONS.md "Noncopyable continuations and buffer leases"; Waiting.swift header -->

#### 2.9 Package traits and macros

**Traits** ([SE-0450](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0450-swiftpm-package-traits.md))
are switches that a package's user can set. Bytes has three builds that way: one with the processor's special
instructions, one portable, and one without any C ([Part I, section
15](#15-builds-and-traits-optimized-portable-and-no-c)). Having the portable build taught us to measure it. Byte
shuffles that are one instruction on ARM, imitated byte by byte for other processors, ran 37 to 113 times slower than
with the instruction. The remedy is not a better imitation but a different algorithm where the instruction is missing.
<!-- src: LESSONS.md "Emulating a lookup that's one instruction on one CPU is no portable fallback" (37–113x) -->

**Macros** write the code that is dull to write. You declare a record's fields, and `@BinaryRecord` generates its reader
and its writer. The result costs what code by hand costs: 143 K instructions for 2,000 entries of a ZIP directory, in
both forms.
<!-- src: BinaryParsingComparison/RESULTS.md "every example, MQTT both ways, macro records" -->

#### 2.10 Safe loads, output spans, and C declarations

Three smaller additions each made a group of unsafe expressions unnecessary.

- **Checked loads**
  ([SE-0525](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0525-rawspan-safe-loading-api.md)):
  `RawSpan.load` reads an integer at any offset, with a check. Code that reads headers needs nothing more.
- **Scratch memory on the stack**
  ([SE-0524](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0524-span-temporary-allocation.md)):
  `withTemporaryAllocation` now lends an `OutputSpan`, which counts what has been written. It compiles to the same
  vector loops as the unsafe form. Up to 1,024 bytes come from the stack, and more from the heap.
  <!-- src: LESSONS.md "SE-0524 output spans fit chunk buffers" (2026-12-20); "SE-0524's `withTemporaryAllocation` with an output span" (2026-12-13) -->
- **C functions without a header**: some system functions are hidden from Swift. `@_extern(c, "name")`, experimental,
  declares one, and the linker finds it, where `dlsym` would look it up by name while the program runs.
  <!-- src: LESSONS.md "`@_extern(c, \"name\")` over `dlsym`" -->

### 3. What the code needs that Swift lacks

#### 3.1 Splitting a mutable span for parallel workers

**Need.** Several cores fill one output buffer, each its own part. A parallel compressor does that with its pieces, and
TLS with its records. The parts don't overlap, so nothing can go wrong, and all of them have to be writable at the same
time.

**Today.** Swift can't express that two parts of one `MutableSpan` don't overlap. Taking a part counts as changing the
whole, so the first part may not be alive any more when the second is taken:

```swift
func twoParts(_ whole: inout MutableSpan<UInt8>) {
    var low = whole.extracting(first: 8)
    var high = whole.extracting(droppingFirst: 8)   // error: overlapping accesses to 'whole'
    low[0] = 1
    high[0] = 2
}
```

So Bytes lends the memory as a pointer that may be sent to other threads, for the length of one call. Each worker
touches only its own part, and that is a rule in a comment, which nothing checks:

```swift
/// Output memory lent to other threads: an output span's free capacity as a `Sendable` pointer, from
/// `OutputRawSpan.withLentFreeCapacity(_:)`.
@unsafe @frozen
public struct LentMutableBytes: @unchecked Sendable {
    public let buffer: UnsafeMutableRawBufferPointer
    …
}

/// The lanes' storage, for the threads or tasks of a round. Unsafe: a pointer shared between threads, each
/// using only its own lane.
@unsafe
struct UnsafeLanes<Lane: ~Copyable>: @unchecked Sendable {
    let buffer: UnsafeMutableBufferPointer<Lane>
}
```
<!-- src: probes/opt-concurrency/split.swift `twoParts` (xcrun swiftc -O -emit-sil on Swift 6.4.4: "error: overlapping accesses to 'whole', but modification requires exclusive access", and a deprecation warning "'extracting(first:)' is deprecated: renamed to '_mutatingExtracting(first:)'"); Bytes/Sources/Bytes/Lending.swift lines 45–62; BytesCompression/Sources/BytesCompression/ParallelDeflate.swift lines 543–548 -->

**Cost.** Nothing at run time, and safety everywhere it is used: every parallel codec, the encryption of TLS records,
and the archive readers that decode in parallel rest on that comment.
<!-- src: Writeups/Library-Survey-2026-11-23.md "Swift features this code needs" row 1 -->

**Proposal.** None. The proposal for `MutableSpan` (SE-0467) names splitting as a "top priority" for later. It waits
for tuples that can hold noncopyable values. Two discussions come near it: aliased spans ([forum
88529](https://forums.swift.org/t/pitch-aliased-span-and-ref-types/88529)), and a modifier for exclusive parameters
([forum 83503](https://forums.swift.org/t/exclusive-parameter-ownership-modifier/83503)).
<!-- src: Writeups/Library-Survey-2026-11-23.md "Swift features this code needs" row 1 (proposal column) -->

#### 3.2 Read-only spans shared with child tasks

**Need.** Several child tasks read one input. The parent waits for all of them before it returns, so the input is alive
for as long as any of them looks at it.

**Today.** The compiler doesn't know that a task group waits. To it, a child's closure escapes, and a span may not be in
a closure that escapes:

```swift
func children(_ bytes: RawSpan) async {
    await withTaskGroup(of: Int.self) { group in
        group.addTask { bytes.byteCount }   // error: lifetime-dependent variable 'bytes' escapes its scope
        for await _ in group {}
    }
}
```

`async let` refuses it in the same way. Dispatch's `concurrentPerform` accepts it, since its closure doesn't escape. For
tasks, Bytes lends the memory again, and its `async` form waits for the work before it returns:

```swift
public extension RawSpan {
    @inlinable
    nonisolated(nonsending) func withLentBytesAsync<R, E: Error>(
        _ body: nonisolated(nonsending) (LentBytes) async throws(E) -> R
    ) async throws(E) -> R {
        // Unsafe: the pointer outlives `withUnsafeBytes`' closure. Safe: the span is borrowed for this whole
        // call, so its memory stays put while `body` (and the work it awaits) uses it.
        let buffer = withUnsafeBytes { unsafe $0 }
        return try await unsafe body(LentBytes(buffer: buffer))
    }
}
```
<!-- src: probes/opt-concurrency/split.swift `children` (error text from xcrun swiftc -O -emit-sil, Swift 6.4.4); Bytes/Sources/BytesAsync/Lending.swift lines 19–29 (the doc comment dropped); Writeups/Library-Survey-2026-11-23.md "Concurrency and lifetime checks (UO P8)" row (concurrentPerform accepts a captured RawSpan; withTaskGroup and async let reject it) -->

**Cost.** Most of the unsafe code in our concurrency library is this. How long a lent pointer is valid is a rule in its
documentation, not one that is checked.
<!-- src: Writeups/Library-Survey-2026-11-23.md "Swift features this code needs" row 2 -->

**Proposal.** None for this. The discussion that led to nonescapable types mentions the gap ([forum
69865](https://forums.swift.org/t/pitch-non-escapable-types-and-lifetime-dependency/69865)), and a pitch for `async`
access to a span's pointer ([forum 91016](https://forums.swift.org/t/91016)) is related, but doesn't hand a span to
another task.

#### 3.3 A bounds proof the compiler can use

**Need.** Read two fields at an offset that is known only at run time, after *one* check that covers both, and have the
compiler agree that no second check is needed. Of everything in this section, this would change the most code: every
decoder's inner loop is of this kind.
<!-- src: Writeups/Library-Survey-2026-11-23.md "Swift features this code needs" row 3 -->

**Today.** The checked `RawSpan.load` asks two questions: is the offset at least 0, and do the bytes fit? If you have
asked both before, the compiler drops them. But a cursor's position is an `Int`, and nothing tells the compiler that it
is never negative. The table shows a function that loads two 8-byte integers, behind two different checks of its own:

| Guard before two safe `load`s | Instructions | Checks left |
|---|---:|---|
| `offset <= count &- 16` (sign unknown, as in a cursor) | 14 | one `subs`/`b.lo`, one `cmp`/`b.lt`, one `brk` |
| `offset >= 0, offset <= count &- 16` | 10 | none: the same code as the unchecked loads (LLVM merged the two functions) |

<!-- src: probes/opt-concurrency/bounds.swift (functions `unsigned`, `signed`, `unchecked`), xcrun swiftc -O -S -parse-as-library with `-enable-experimental-feature Lifetimes -strict-memory-safety`, Xcode 27.3's Swift 6.4.4: `unsigned` 14 instructions with a `subs; b.lo; cmp; b.lt` check and one `brk`, `signed` 10 instructions (`tbnz`, `sub`, `cmp`, `b.ge`, `mov`, `ret`, `add`, `ldp`, `add`, `ret`), `unchecked` assembled as a branch to `signed`; "14 against 113 GB/s": the `assume` paragraph of FOUNDATIONS.md section 4 (from Bytes/OPTIMIZATION.md (old) §6: a `_byteOffset >= 0` assumption stopped LLVM vectorizing loops of single reads) -->

With the sign stated, the checked code is as good as the unchecked. The obvious remedy is then to state it in the
cursor, once and for all. We tried, and the statement itself got in the way of the vectorizer: loops of single reads
fell from 113 to 14 GB/s. So the cursor checks once and then reads through one small, unsafe function, to which every
unchecked load in it is confined:

```swift
/// Unchecked loads from a span. Callers check bounds first.
@usableFromInline @unsafe
enum Load {
    @unsafe @inlinable @inline(__always)
    static func native<I: FixedWidthInteger & ConvertibleFromBytes>(_: I.Type, from span: RawSpan, at offset: Int) -> I {
        unsafe span.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: I.self)
    }
    …
}
```
<!-- src: Bytes/Sources/Bytes/BytesReader.swift lines 1487–1509 (`enum Load`, `native`; its doc comment, which records baseline `pre-safety` against `safe1`: field-by-field parsing 24% more instructions, two-load widths 2–8x, bulk loops stopped vectorizing) -->

**Cost.** What checked code would cost depends on the loop. The table counts instructions, which are not time, but a
loop that is no longer vectorized is slower by any measure:

| Code | Unchecked | Checked |
|---|---|---|
| A cursor that reads 8 fields | 62 | 73 to 86, and loops over single reads are no longer vectorized |
| A cursor that writes | 44 | 52 (+18%) |
| The inner loop of LZ4, which copies from a computed distance back in the output | 29 a round | 60–63 (about +100%) |
| One row of a product of large numbers (RSA) | 52 | 84 (+62%) |
<!-- src: Writeups/Library-Survey-2026-11-23.md "Patterns and what each probe showed" rows (cursor: 86 with the same guard, 76 with a stdlib predicate, 73 with a `UInt` offset; a slicing cursor 64, scalar, no vectorization) -->

Checks do disappear in three shapes, and it pays to write code in them: an offset that is a constant or the count minus
a constant; a table that always has its maximum size; and a table of constant size with one `precondition` on its count
before the loop.
<!-- src: Writeups/Library-Survey-2026-11-23.md "Patterns and what each probe showed" rows -->

**Proposal.** None that we found. What would help is an index type that can't be negative, or that carries its range, so
that a check made once stays made.
[SE-0447](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0447-span-access-shared-contiguous-storage.md)
added `subscript(unchecked:)`, which is unsafe, and left the question open.
<!-- src: Writeups/Library-Survey-2026-11-23.md "Swift features this code needs" row 3 (proposal column) -->

#### 3.4 Spans in classes and the lifetime annotations

**Need.** An object owns a piece of memory and wants to give out views of it. The view may live as long as you hold the
object, and the compiler should know that.

**Today.** The memory was allocated by hand, so the span is made from a pointer, and the compiler has no idea what it
depends on. The code tells it, with `_overrideLifetime`, and a comment says why that is true:

```swift
@inlinable @inline(__always) @_lifetime(borrow self)
public func bytes(_ range: Range<Int>) -> RawSpan {
    checkRange(range)
    // Unsafe (the next two): a span over the allocation, its lifetime set by hand to a borrow of the object. Safe:
    // within it (checked above), in memory the object frees only in `deinit`, which the borrow outlasts.
    let span = unsafe RawSpan(_unsafeStart: base + range.lowerBound, byteCount: range.count)
    return unsafe _overrideLifetime(span, borrowing: self)
}
```
<!-- src: Bytes/Sources/Bytes/RawStorage.swift lines 71–85 (`RawStorage.bytes(_:)`); Writeups/Library-Survey-2026-11-23.md "Swift features this code needs" row 4 and "Concurrency and lifetime checks (UO P8)" row (class cannot hold a RawSpan; async function can take a span; `var table = w.t.mutableSpan` on a class is an error) -->

The other direction isn't possible at all: a class can't *hold* a span. An object that works on borrowed input keeps a
pointer to it, or gets the span again at each call.

**Cost.** A few dozen such overrides. And since both annotations are experimental, a new version of Swift may rename
them and break every package that uses them.
<!-- src: git grep _overrideLifetime at b066da7 (33 lines, 19 files); Writeups/Library-Survey-2026-11-23.md row 4 -->

**Proposal.** An open pull request would make the annotations official, as `@lifetime` without the underscore
([swift-evolution PR 3145](https://github.com/swiftlang/swift-evolution/pull/3145)). Swift 6.4.4 doesn't accept that
spelling.

#### 3.5 Views of free capacity and input

**Need.** A decoder doesn't only append. It copies from what it wrote before, sometimes writes a few bytes too many and
takes them back, and says at the end how far it got. It needs the free part of the output as memory it can write
anywhere in.

**Today.** The standard `OutputRawSpan` only appends. Its free part is reachable through one function that is marked
unsafe. Bytes' `withFreeCapacity` wraps that once. It lends the free part to a closure as a `MutableRawSpan`, checks
that the count which the closure reports isn't larger than the room, and adds it to what is written:

```swift
let consumed = try output.withFreeCapacity { span, written throws(BytesError) in
    let result = try stream.run(input, into: &span, at: 0)
    written = result.end
    return result.consumed
}
```
<!-- src: Bytes/Sources/Bytes/Buffers.swift lines 128–176 (`OutputRawSpan.withFreeCapacity`, with its doc-comment example) -->

**Cost.** One unsafe core, which the cursors, the buffers, and the pipelines share.
<!-- src: Writeups/Library-Survey-2026-11-23.md "Swift features this code needs" row 5 -->

**Proposal.** None for the free part. For the other end, a buffer that is consumed from its front, there is a pitch for
an `InputSpan` ([forum 90942](https://forums.swift.org/t/90942), implementation
[swiftlang/swift#94535](https://github.com/swiftlang/swift/pull/94535)).

#### 3.6 Immortal spans from static data

**Need.** Compare a field with the text `"Content-Length"`. The bytes of that literal lie in the program itself and
never move or go away, so a view of them is valid forever, and the comparison needs no `String`.

**Today.** A literal gives out a pointer and a count. Bytes turns them into a span once, and overrides its lifetime to
**immortal**:

```swift
public extension StaticString {
    @inlinable @inline(__always)
    var bytes: RawSpan {
        @_lifetime(immortal)
        get {
            // Unsafe (the next two): a span over a raw pointer, its lifetime overridden to immortal. Safe: a literal's
            // bytes are constant data in the binary, `utf8CodeUnitCount` of them at an address that never changes and
            // is never freed (`utf8Start` checks the literal is stored as UTF-8).
            let buffer = unsafe UnsafeRawBufferPointer(start: utf8Start, count: utf8CodeUnitCount)
            return unsafe _overrideLifetime(RawSpan(_unsafeBytes: buffer), borrowing: ())
        }
    }
}
```
<!-- src: Bytes/Sources/Bytes/BytesReader.swift lines 2301–2319 (`StaticString.bytes`) -->

**Cost.** One helper for every package. It works for text only: a table in a `static let` can't give out such a span.
<!-- src: Writeups/Bytes-Survey-2026-11-24.md "API: ergonomics" item 4; Library-Survey row 6 -->

**Proposal.** Nothing formal. The question has been asked in "What is an immortal static String?" ([forum
88323](https://forums.swift.org/t/what-is-an-immortal-static-string/88323)) and in the discussion of spans from standard
types ([forum
76138](https://forums.swift.org/t/pitch-add-span-providing-properties-to-standard-library-types/76138)).

#### 3.7 Bulk updates and searching spans

**Need.** Copy one span into another, fill one, find a byte in one, compare two, or sort one. An array can do all of
that.

**Today.** In Swift 6.4.4 a span can't. There is no `firstIndex(of:)`, no comparison, no `sort()`, and no bulk copy
without unsafe code. Bytes has its own. The copy checks once and then stores without checks:

```swift
@inlinable @inline(__always)
mutating func copyBytes(from source: RawSpan, toByteOffset offset: Int) {
    precondition(offset >= 0 && source.byteCount <= byteCount &- offset, "Copying past the end of a span")
    // Unsafe: unchecked stores. Safe: the precondition covers `offset ..< offset + source.byteCount`.
    unsafe BytesWriter._copyBytes(source, to: &self, at: offset)
}
```
<!-- src: Bytes/Sources/Bytes/Buffers.swift lines 20–47 (`copyBytes`); Library-Survey-2026-11-23.md "Library and language callouts" for BytesCrypto and BytesCompression ("Span family: … Absent on both toolchains") -->

**Cost.** A handful of helpers that every library for binary data writes again.

**Proposal.**
[SE-0558](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0558-mutablespan-bulk-updates.md), accepted
and not yet in Xcode 27.3, adds the copies and fills (`updateAll(copying:)` and others). A pitch asks for arrays made
from a span ([forum 87952](https://forums.swift.org/t/87952)). Searching and sorting have no proposal that we know of.
<!-- src: SE-0558 header "Accepted"; probes/opt-concurrency/bulk.swift ("has no member 'updateAll'" on 6.4.4) -->

#### 3.8 Memory that others write

**Need.** A **mapped** file looks like memory, and the kernel reads its pages when they are touched. It isn't entirely
ours: another process can write the file while we read it. A type should be able to say "this may change under you".

**Today.** Swift has no such type, so ours says that it is unchecked, with a comment:

```swift
@safe
public final class MappedFile: Sendable {
    // Unsafe (the attribute): a raw pointer in a `Sendable` class. Safe: immutable, read-only memory that lives
    // exactly as long as `self`.
    @usableFromInline nonisolated(unsafe) let base: UnsafeRawPointer?
    …
}
```

The comment holds as long as nobody else touches the file. If another process makes it shorter, reading past the new end
stops the program with a bus error, as it does with any mapping in any language. On disks in the FAT and exFAT formats,
where we have seen that happen, Disk maps a private copy.
<!-- src: Disk/Sources/Disk/Files.swift lines 15–27; Library-Survey-2026-11-23.md "Summary" status line (SIGBUS reproduced on FAT and exFAT, not on APFS or HFS+; `MappedFile` maps a private copy there) -->

**Cost.** Memory that is shared on purpose stays unsafe: this, and the lent pointers of sections 3.1 and 3.2.

**Proposal.** `Cell` and `MutableCell`
([SE-0556](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0556-cell.md)), for memory that others may
change, are in review.
<!-- src: SE-0556 header "Active review", title "Cell and MutableCell", implementation #92786 -->

#### 3.9 Cancellation-safe waits

**Need.** A task waits for another and can be cancelled while it does. The cancellation may come just before the wait,
just after, or from another thread in the same instant, and in each case the task has to wake exactly once.

**Today.** A cancellation handler is installed around the whole wait, so it can run before the continuation exists, and
the code that stores the continuation has to check for that. Our answer is to have few handlers: the waits themselves
can't be cancelled, and one handler for an operation closes whatever its tasks wait on ([Part III, sections 1.6 and
3.4](#16-continuations-checked-and-unsafe)). That works for a library that owns all of its waits. It doesn't for a
socket, where each read has to be cancellable.

**Cost.** One careful implementation, and for SocketStream a compiler from a pull request with a runtime of its own
([Part III, section 2.2](#22-which-interfaces-from-which-toolchain)).
<!-- src: Waiting.swift; Offloading.swift `perform(on:_:)` -->

**Proposal.** Split continuations
([SE-0564](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0564-split-continuations.md), implemented in
Swift 6.5) solve it: the wait gets a body of its own, in which handlers are active only while the task sleeps.
Cancellation scopes
([SE-0568](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0568-task-cancellation-scopes.md)), which
make a part of a task cancellable by itself, are accepted.
<!-- src: SE-0564 header "Implemented (Swift 6.5)" and Summary of changes; SE-0568 header "Accepted" -->

#### 3.10 File descriptors, prefetch, and NEON

Three needs have one shape: something that the system or the processor offers, and that Swift reaches only through
pointers or C.

- **Reading a file into a span.** The system's `FileDescriptor` reads and writes through pointers, so Disk wraps each
  call once. A pitch would add spans ([forum
  84323](https://forums.swift.org/t/pitch-span-adoption-in-filedescriptor-i-o/84323)). Many calls of a program that
  extracts files (`openat`, extended attributes, access control lists) have no Swift form at all.
  <!-- src: Library-Survey-2026-11-23.md "Swift features this code needs" row "Span-based FileDescriptor I/O" -->
- **Prefetching.** A compressor knows which entry of a large table it will need a few steps from now, and can ask the
  processor to load it ahead. There is no function for it, so the code uses one of the compiler's own (`Builtin`). The
  address is computed and never read, and a prefetch of a bad address does nothing:

  ```swift
  func prefetch(_ position: Int) {
      // Unsafe: an address computed, not accessed (a prefetch never faults, even past the buffer).
      let address = unsafe base + position
      Builtin.int_prefetch_RawPointer(address._rawValue, Int32(0)._value, Int32(3)._value, Int32(1)._value)
  }
  ```

  There is no proposal, only a discussion ([forum 66569](https://forums.swift.org/t/66569)).
  <!-- src: BytesCompression/Sources/BytesCompression/ZstdMatchFinder.swift lines 91–98; Library-Survey-2026-11-23.md row "A safe prefetch" -->
- **Single instructions.** A table lookup for 16 bytes at once is one instruction, `tbl`. Swift's own way to write it
  compiles to a loop over the bytes. So Bytes has small C functions that contain one instruction each, and the compiler
  puts that instruction straight into the Swift code that calls them. The same instructions can be reached through
  `Builtin`, if you accept an experimental feature. That would save us the C module and no time. We found no proposal
  for such functions, or for a lookup that works on every processor.
  <!-- src: Bytes/Sources/CBytesNEON/include/CBytesNEON.h header comment; Library-Survey "Codecs" callouts (`Builtin.int_aarch64_*`, verified) -->

#### 3.11 SIMD gaps in the standard library

A `SIMD16<UInt8>` holds 16 bytes, and comparing it with another one is a single instruction. Comparing it with *one
number* looks the same in the source (`v .== 0`) and compiles to 16 separate comparisons on Swift 6.4. `pointwiseMin`
and `pointwiseMax` become calls, and a vector written as an array literal is filled one byte at a time. None of this is
visible without reading the machine code.

The way around each is short: turn the number into a vector first, build tests with Bytes' `ByteLanes`, and write
constants as one 16-byte literal. The comparison is fixed in the development version of Swift 6.5, where a loop of 33
instructions with a call in it becomes 5.
<!-- src: LESSONS.md "Vectorization on ARM64" bullets; Library-Survey "Watch list" (33 instructions plus a call to 5) -->

#### 3.12 Typed throws for closures

**Need.** A function takes a closure that `throws(E)`, and you pass a closure that throws one kind of error. The
compiler should see which.

**Today.** It doesn't look. A closure without an annotation throws `any Error`, which doesn't fit:

```swift
func run<R, E: Error>(_ body: () throws(E) -> R) throws(E) -> R { try body() }

func annotated() throws(BytesError) -> Int {
    try run { () throws(BytesError) -> Int in throw .outOfRoom }
}

func unannotated() throws(BytesError) -> Int {
    try run { throw BytesError.outOfRoom }   // error: thrown expression type 'any Error' cannot be converted to error type 'BytesError'
}
```

**Cost.** Every such closure repeats the type. That is a nuisance where the compiler complains. It is worse where the
closure happens to compile without it, because then it isn't inlined: one in Bytes' array builder cost 3% more
instructions.
<!-- src: probes/opt-concurrency/typedthrows.swift (Swift 6.4.4: "thrown expression type 'any Error' cannot be converted to error type 'BytesError'"); LESSONS.md "Vectorization on ARM64" last-but-one bullet "Closures passed to a generic `throws(E)` parameter" (+3%) -->

**Proposal.** An experimental flag, `FullTypedThrows`, exists, and Xcode's compiler refuses it. Nothing is scheduled.
<!-- src: Library-Survey row "Typed-throws inference for unannotated closures" -->

#### 3.13 Smaller gaps

None of these decides a design, and each costs a workaround somewhere:

| Gap | Where it is felt | State |
|---|---|---|
| Changing a noncopyable struct in its `deinit` | Overwriting a secret key when its owner goes away. Today the key has to live in an object on the heap | [SE-0544](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0544-mutate-or-consume-in-deinit.md) accepted; Swift 6.4.4 says "'self' is immutable" |
| `for x in` over values that are views | Walking the fields of an HTTP message, each a view of its bytes. Today it takes a closure | The elements of `Iterable` ([SE-0516](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0516-borrowing-sequence.md)) must be `Escapable`; discussion [forum 90530](https://forums.swift.org/t/90530) |
| An `InlineArray` whose length comes from a protocol | A hash function that states the size of its result | "Cannot pass type 'T.n' as a value"; each type names its own array instead |
| `==` and `Hashable` for `InlineArray` | Small keys and tags | [SE-0543](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0543-inline-array-hashable.md) implemented in Swift 6.5 |
| A span over one value; a `Hasher` that takes a span | Small helpers | [SE-0551](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0551-span-of-one.md) implemented in Swift 6.5; [SE-0557](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0557-hasher-rawspan-primitive.md) |
| `Array(copying:)` and `Data(copying:)` from a span | Every boundary with code that wants an array | Pitch [forum 87952](https://forums.swift.org/t/87952) |
| A closure that is known to run once | One that uses up a noncopyable value it captured | [SE-0571](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0571-called-once-functions.md) in review, behind the experimental flag `OnceFunctions` |
| Comparing and hashing spans; slices of views | Comparisons by hand | Pitches [forum 90475](https://forums.swift.org/t/90475), [89800](https://forums.swift.org/t/89800), [90324](https://forums.swift.org/t/90324) |
| A type for paths in the standard library | `FilePath` comes from the `System` module | [SE-0529](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0529-filepath-in-stdlib.md) accepted with modifications |
<!-- src: Library-Survey rows "Associated types sized…", "for x in over ~Escapable elements", "Mutating self in a ~Copyable struct's deinit", "Watch list"; LESSONS.md "Called-once closures (SE-0571…)"; proposal headers for 0544, 0543, 0551, 0529, 0571 -->

#### 3.14 Optimizer gaps and compiler bugs awaiting upstream

These are not missing features but code that compiles to something worse than it should on Swift 6.4, or not at all.
[Part III, section 5](#5-limitations-and-compiler-bugs-met-in-concurrency-and-nearby), has those that appear around
concurrency and typed throws. The first two below cost time without any sign of it in the source.

| What | What it costs | Way around it |
|---|---|---|
| `for`-`in` over a noncopyable `let` (related: swiftlang/swift#93942) | The value is moved to the heap: an allocation for each loop | A `var`, or a `borrowing` parameter |
| A view type with more than 6 stored fields, even if all are integers | It is "destroyed" through a table at run time, although there is nothing to destroy: 2.5 to 3% of the time MQTT needs for a message | At most 6 fields |
| `==` on `ByteOrder` in another module | A call where a comparison would do: 71 instructions instead of 53 | `switch` over it |
| The `.span` of a temporary from a call that throws (swiftlang/swift#94359) | The compiler stops with an internal error in debug builds | Bind the result to a local first |
| A macro target in a package manifest without `import CompilerPluginSupport` (swiftlang/swift#89486) | "Unable to type-check this expression in reasonable time" | Add the import |
<!-- src: ~/Scratch/swift-bugs/README.md and reports 22, 24–30 -->

### 4. The `unsafe` audit

With strict memory safety on, the compiler lists every place where a program steps outside the checks. For all our
libraries together that is a few thousand lines. A list that long is useful only if you know what to do about each line,
and two questions decide that: does a safe form exist today, and does it cost anything?

```mermaid
flowchart LR
    A["an unsafe site"] --> B{"safe form exists today?"}
    B -- "no" --> C{"needs a language feature?"}
    C -- "yes" --> D["Feature: wait, keep confined"]
    C -- "no" --> E["Inherent: keep, comment why"]
    B -- "yes" --> F{"measured cost?"}
    F -- "none" --> G["Free: convert now"]
    F -- "yes" --> H["Cost: keep, behind one check"]
```

Each kind of library has its own mixture. In the codecs most unsafe lines are in loops that run for every byte or
symbol, and they wait for a feature or would cost something. In the concurrency library almost all of it is lent memory,
which waits for a feature. In the library that writes files about half are system calls with C strings, and will stay.
<!-- src: Writeups/Library-Survey-2026-11-23.md "Unsafe code" counts by package and pattern -->

**What converts first** is code that runs rarely, such as the parsing of headers, and code in the shapes that section
3.3 lists, where the check disappears: blocks seen through a typed span, tables of constant size, and scratch memory as
an output span. A conversion is done when three counts agree with the version before: instructions, allocations, and
calls to `memcpy` in the machine code. The last finds copies that nobody wrote.
<!-- src: Writeups/Library-Survey-2026-11-23.md "Changes that are safe now at no cost" -->

**What stays unsafe**, and why:

- **The cursors' loads and stores.** Parsing fields takes 18 to 23% more instructions in every checked form that we
  tried, or loses its vector loops. They stay behind the one check that the cursor makes.
- **The inner loops of decoders and encoders.** LZ4's would run twice the instructions (section 3.3).
- **Arithmetic on large numbers** for RSA, 13 to 62% more instructions.
- **The system's C interfaces**: paths as C strings, access control lists, mappings.
- **Facts that only we know.** `assume` tells the optimizer that something is true, and `UTF8Span(unchecked:)` that text
  has been checked already. Don't use `assume` to get rid of a bounds check: it is the same danger, and harder to find.
- **Wiping secrets.** A key that is no longer needed is overwritten, and the compiler must not remove that as useless.
- **Memory that tasks share on purpose**: sections 3.1 and 3.8.
<!-- src: Writeups/Library-Survey-2026-11-23.md "What must stay unsafe, and why" -->

### 5. Available now and not yet adopted

Swift 6.4.4 has more that fits this code than the code uses. Some of it would remove a workaround from section 3 or 4.
We haven't adopted these yet, mostly because each has to be measured first: a safer form that stops a loop from being
vectorized is no gain.

| Feature | What it would do for code like this |
|---|---|
| `borrow` accessors, [SE-0507](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0507-borrow-accessors.md) | A property can lend its value instead of copying it, which ends the trap with a stored `InlineArray` (section 2.5) |
| `Iterable`, [SE-0516](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0516-borrowing-sequence.md) | `for x in span`, without indices. Not for elements that are views themselves (section 3.13) |
| `UniqueArray<Atomic<Int>>` in a `final class` | An array of atomic counters that is `Sendable` with the compiler's approval. One of our types has changed to it |
| `RawSpan`'s `subscript(unchecked:)` and `byteOffsets(of:)` | One standard name for an unchecked read, and the way back from a slice to its place in the input |
| `@specialized(where:)`, [SE-0460](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0460-specialized.md) | A copy of a generic function for a given type, made in the module that defines it |
| `Ref` and `MutableRef`, [SE-0519](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0519-ref-mutableref-types.md) | A reference to a value that the compiler checks, where a pointer would be used now |
| `Task.immediate`; cancellation shields, [SE-0504](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0504-task-cancellation-shields.md) | A task that starts on the calling thread at once; clean-up that runs to its end in a cancelled task |
| `Stat`, `FileMode`, and others in the `System` module (macOS 27) | The file system's types without C structures |
<!-- src: Writeups/Library-Survey-2026-11-23.md "Available now" table -->

**What to watch.** Each of these, once it is in Xcode, makes something of ours unnecessary:

- **Swift 6.5**: split continuations, which SocketStream needs a special compiler for today; `Hashable` inline arrays;
  and comparisons of a vector with one number that compile well.
- **Bulk updates** (SE-0558): our functions to copy and fill spans.
- **`Cell`** (SE-0556): the unchecked pointers to memory that others write.
- **`InputSpan`**: our buffer that is drained from its front.
- **Changing a value in `deinit`** (SE-0544): the heap objects that hold secrets.
- **`@lifetime` without the underscore**: the risk that a new compiler breaks every package with spans in it.
- **Splitting a mutable span**, and **spans in child tasks**: the lent pointers, the largest unsafe idea in this code.

A workaround goes when its replacement needs no more instructions and no more allocations, and not before.
<!-- src: Writeups/Library-Survey-2026-11-23.md "Watch list" and "Suggested order of work" -->

## Part V. Further reading

The pages below are the ones the other Parts rely on, grouped by subject. Each line says what the page is about and
where this document uses it. The state of each Swift proposal is in Part IV, [section 1](#1-where-each-feature-stands).

### 1. Swift Evolution: memory and lifetimes

- [SE-0390 Noncopyable structs and
  enums](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0390-noncopyable-structs-and-enums.md):
  `~Copyable`, the basis of `ByteBuffer` and the cursors.
- [SE-0427 Noncopyable
  generics](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0427-noncopyable-generics.md): how generic
  code accepts `~Copyable` types.
- [SE-0446 Nonescapable types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0446-non-escapable.md):
  `~Escapable`, the rule that makes spans safe without a lock or a copy.
- [SE-0447
  `Span`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0447-span-access-shared-contiguous-storage.md):
  `Span` and `RawSpan`, the borrowed views [Part I](#part-i-the-bytes-toolkit-bottom-up) is built on.
- [SE-0467 `MutableSpan`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0467-MutableSpan.md):
  the writable counterpart.
- [SE-0485 `OutputSpan`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0485-outputspan.md):
  appending into uninitialized storage, behind `OutputRawSpan`.
- [SE-0453 `InlineArray`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0453-vector.md):
  fixed-size inline storage, whose count is an integer generic parameter
  ([SE-0452](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0452-integer-generic-parameters.md)).
- [SE-0377 `borrowing` and `consuming` parameter
  modifiers](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0377-parameter-ownership-modifiers.md):
  how to say "borrow this" in a signature.
- [SE-0458 Strict memory
  safety](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0458-strict-memory-safety.md): the `unsafe`
  expression and `.strictMemorySafety()` these packages build with.
- [SE-0525 Safe loading API for
  `RawSpan`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0525-rawspan-safe-loading-api.md): checked
  `load`, `storeBytes`, and `append(_:as:)`, the safe forms that cold header code can use ([Part
  IV](#4-the-unsafe-audit)).
- [SE-0524 `withTemporaryAllocation` using
  `Output(Raw)Span`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0524-span-temporary-allocation.md):
  stack scratch space without an `unsafe` buffer.
- [SE-0507 Borrow and Mutate
  Accessors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0507-borrow-accessors.md): accessors that
  return a stored property in place, the answer to the `InlineArray` copy trap.
- [SE-0516 `Iterable`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0516-borrowing-sequence.md) and
  [SE-0519 `Ref` and
  `MutableRef`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0519-ref-mutableref-types.md): `for`
  over borrowed elements, and first-class references.
- [SE-0558 Bulk update operations for `MutableSpan` and
  `MutableRawSpan`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0558-mutablespan-bulk-updates.md):
  what would retire Bytes' `copyBytes` family.
- [SE-0556 `Cell` and `MutableCell`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0556-cell.md):
  interior mutability for memory other parties write.
- [SE-0544 Mutation and consumption in non-`Copyable` type
  `deinit`s](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0544-mutate-or-consume-in-deinit.md):
  wiping a secret held by a noncopyable value.
<!-- src: each link returns 200; titles checked against raw.githubusercontent.com/swiftlang/swift-evolution/main/proposals/NNNN-….md headers (0390 "Noncopyable structs and enums", 0427 "Noncopyable Generics", 0446 "Nonescapable Types", 0447 "Span: Safe Access to Contiguous Storage", 0467 "MutableSpan and MutableRawSpan", 0485 "OutputSpan", 0453 "InlineArray, a fixed-size array", 0452 "Integer Generic Parameters", 0377 "`borrowing` and `consuming` parameter ownership modifiers", 0458 "Opt-in Strict Memory Safety Checking", which also defines SwiftPM's `strictMemorySafety()`); Bytes/Package.swift line 21 `.strictMemorySafety()`; Lifetimes experimental feature in Bytes/Package.swift line 11; ByteBuffer, GenericBytesReader/Writer are `~Copyable` (Bytes/Sources/Bytes/Buffers.swift 287, BytesReader.swift 92, BytesWriter.swift 50) -->

### 2. Swift Evolution: errors, inlining, and packages

- [SE-0413 Typed throws](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0413-typed-throws.md):
  `throws(BytesError)` and why it avoids boxing.
- [SE-0496 `@inline(always)`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0496-inline-always.md):
  the guaranteed form, as against the `@inline(__always)` hint.
- [SE-0450 Package
  traits](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0450-swiftpm-package-traits.md): how Bytes'
  optimized, portable, and no-C builds are selected.
- [SE-0460 Explicit
  specialization](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0460-specialized.md) and [SE-0497
  Controlling function definition visibility in
  clients](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0497-definition-visibility.md):
  `@specialized(where:)`, available and not yet adopted ([Part IV](#5-available-now-and-not-yet-adopted)), and
  `@export(implementation)`, adopted for generic code and internal stored properties (Part II, ["Inlining and
  specialization"](#5-inlining-and-specialization)).
<!-- src: titles checked against the raw proposal headers (0413 "Typed throws", 0496 "`@inline(always)` attribute", 0450 "Package traits"); also as used in Bytes/OPTIMIZATION.md (old) §14; 0460 "Explicit Specialization" and 0497 "Controlling function definition visibility in clients" read from the raw files' first lines on 2026-11-27 (both Implemented, Swift 6.3) -->

### 3. Swift Evolution: concurrency

- [SE-0304 Structured
  concurrency](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0304-structured-concurrency.md): tasks,
  task groups, cancellation.
- [SE-0306 Actors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md):
  isolation and the actor model.
- [SE-0302 `Sendable` and `@Sendable`
  closures](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0302-concurrent-value-and-concurrent-closures.md):
  what may cross a concurrency boundary.
- [SE-0338 Clarify the execution of non-actor-isolated async
  functions](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0338-clarify-execution-non-actor-async.md):
  why a plain `nonisolated async` function runs on the cooperative pool, whoever calls it (Part III, [section
  1.3](#13-isolation-actors-and-where-a-function-runs)).
- [SE-0381
  `DiscardingTaskGroup`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0381-task-group-discard-results.md):
  the task group NativeAEA and NativeZip use for long-lived workers.
- [SE-0392 Custom actor
  executors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md): the
  executor protocols.
- [SE-0417 Task executor
  preference](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0417-task-executor-preference.md):
  `TaskExecutor` and `addTask(executorPreference:)`, which SocketStream is built on.
- [SE-0414 Region-based
  isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0414-region-based-isolation.md): why
  non-`Sendable` values can still move between tasks.
- [SE-0430 `sending` parameters and
  results](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0430-transferring-parameters-and-results.md):
  the ownership-transfer form used in place of `@Sendable`.
- [SE-0461 `nonisolated(nonsending)` and
  `@concurrent`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md): the
  two spellings Part III turns on.
- [SE-0433 `Mutex`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0433-mutex.md) and
  [SE-0410 `Atomic`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0410-atomics.md):
  the `Synchronization` module's primitives.
- [SE-0470 Global-actor isolated
  conformances](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0470-isolated-conformances.md):
  conformances that hold only on a global actor, such as the main actor.
- [SE-0528 `Continuation`: Safe and Performant Async
  Continuations](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0528-noncopyable-continuation.md): the
  noncopyable continuation BytesAsync waits on ([section 1.6](#16-continuations-checked-and-unsafe)).
- [SE-0564 Split
  continuations](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0564-split-continuations.md):
  `resumeSynchronously` and cancellation handlers that cannot race the wait; the PR toolchain's feature ([section
  2.2](#22-which-interfaces-from-which-toolchain)).
- [SE-0504 Task Cancellation
  Shields](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0504-task-cancellation-shields.md) and
  [SE-0568 Task cancellation
  scopes](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0568-task-cancellation-scopes.md): clean-up
  code that runs whatever the task's cancellation state, and a part of a task made cancellable on its own.
- [SE-0538 Disconnected](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0538-disconnected.md):
  a type for modeling disconnected values, which builds on region-based isolation and `sending`.
<!-- src: titles checked against the raw proposal headers (0304, 0306, 0302 "`Sendable` and `@Sendable` closures", 0338 "Clarify the Execution of Non-Actor-Isolated Async Functions", 0381 "DiscardingTaskGroups", 0392 "Custom Actor Executors", 0417 "Task Executor Preference", 0414 "Region based Isolation", 0430 "`sending` parameter and result values", 0461 "Run nonisolated async functions on the caller's actor by default", 0433 "Synchronous Mutual Exclusion Lock", 0410 "Low-Level Atomic Operations", 0470 "Global-actor isolated conformances", whose header names the upcoming feature flag `InferIsolatedConformances`) -->

### 4. Swift performance and compiler docs

- [Swift's `OptimizationTips.rst`](https://github.com/swiftlang/swift/blob/main/docs/OptimizationTips.rst):
  the compiler team's own advice on `final`, access control and whole-module optimization, copy-on-write, and generic
  specialization.
- [swift-platform-executors](https://github.com/swiftlang/swift-platform-executors):
  `TCPConnection`, `PThreadTaskExecutor`, and the executor implementations SocketStream uses.
- [package-benchmark (ordo-one/benchmark)](https://github.com/ordo-one/benchmark): the benchmark harness, with its
  malloc and instruction counters.
- [swift-argument-parser](https://github.com/apple/swift-argument-parser): used by our command-line tools.
<!-- src: OptimizationTips.rst (its "Advice:" headings: final, private/internal with WMO, copy-on-write, generic declarations in the module where used); swift-platform-executors URL in SocketStream/README.md; ordo-one/benchmark in SocketStream/Package.swift (GitHub's repository name is `benchmark`); swift-argument-parser in Package.swift and AGENTS.md "Ground rules" -->

### 5. Arm and CPU documentation

- [Arm Neon intrinsics reference](https://developer.arm.com/architectures/instruction-sets/intrinsics/): each NEON
  intrinsic, the instruction it compiles to, and what it does; covers the instructions in
  [FOUNDATIONS.md](FOUNDATIONS.md) and [Part II](#part-ii-techniques-by-problem).
- [Arm Neoverse and Cortex software optimization guides](https://developer.arm.com/documentation/):
  latency and throughput tables, and the meaning of each pipeline's units, for the Arm cores closest to Apple's.
- [Arm Architecture Reference Manual for A-profile](https://developer.arm.com/documentation/ddi0487/latest):
  the authoritative definition of each instruction and of the memory model.
- [Apple Silicon CPU Optimization
  Guide](https://developer.apple.com/documentation/apple-silicon/cpu-optimization-guide): Apple's description of its
  cores and caches (a developer account may be needed).
- [Dougall Johnson's Apple M1 microarchitecture notes](https://dougallj.github.io/applecpu/firestorm.html):
  per-instruction latency and throughput measured on the M1's performance cores (Firestorm).
- [What Every Programmer Should Know About Memory](https://people.freebsd.org/~lstewart/articles/cpumemory.pdf)
  (Ulrich Drepper): caches, memory, and prefetching in depth.
- [Agner Fog's optimization manuals](https://www.agner.org/optimize/): x86 first, but the chapters on dependency chains,
  branch prediction, and throughput versus latency apply everywhere.
<!-- src: Apple guide, NEON intrinsics, Dougall Johnson, Drepper links from Bytes/OPTIMIZATION.md (old) §14; Arm docs and Agner Fog URLs standard, not from the repository. Link check: intrinsics page 200; developer.arm.com/documentation/ and …/ddi0487/latest answer 301 to support.arm.com, which returns 403 to every automated request (its root too), so those two could not be fetched; Agner Fog 200 on GET (406 on HEAD); the rest 200 -->

### 6. SIMD parsing and text

- [Daniel Lemire's blog](https://lemire.me/blog/): years of posts on SIMD parsing, number formatting, and measuring
  with performance counters.
- [Faster Base64 Encoding and Decoding Using AVX2 Instructions](https://arxiv.org/abs/1704.00605) (Muła, Lemire):
  the SIMD techniques (lookups by byte shuffle, range classification) behind fast Base64.
- [Validating UTF-8 In Less Than One Instruction Per Byte](https://arxiv.org/abs/2010.03090) (Keiser, Lemire):
  table-driven SIMD validation of UTF-8 text.
<!-- src: Bytes/OPTIMIZATION.md (old) §14 (Muła/Lemire, Keiser/Lemire, links); lemire.me/blog is Lemire's well-known blog -->

### 7. Compilers and the vectorizer

- [LLVM's auto-vectorizers](https://llvm.org/docs/Vectorizers.html): what the loop and SLP vectorizers handle, and the
  remarks they print.
- [LLVM Language Reference](https://llvm.org/docs/LangRef.html): the IR that `-emit-ir` prints.
- [llvm-mca](https://llvm.org/docs/CommandGuide/llvm-mca.html): estimates a loop's throughput from its assembly.
<!-- src: Vectorizers.html link from Bytes/OPTIMIZATION.md (old) §14; Tools/mca described in AGENTS.md; LangRef and llvm-mca pages standard LLVM docs, not from the repository -->

### 8. Formats and algorithms

- [RFC 1951, DEFLATE](https://www.rfc-editor.org/rfc/rfc1951): the format of Bytes' first codec.
- [RFC 1950, zlib](https://www.rfc-editor.org/rfc/rfc1950) and [RFC 1952, gzip](https://www.rfc-editor.org/rfc/rfc1952):
  the wrappers and checksums (Adler-32, CRC-32).
- [RFC 7932, Brotli](https://www.rfc-editor.org/rfc/rfc7932): the format, its dictionary, and context modeling.
- [RFC 8878, Zstandard](https://www.rfc-editor.org/rfc/rfc8878): FSE, Huffman literals, and the frame format.
- [libdeflate](https://github.com/ebiggers/libdeflate): the fast DEFLATE library the benchmarks compare Bytes' DEFLATE
  and Adler-32 with.
- [zstd](https://github.com/facebook/zstd) and [Brotli](https://github.com/google/brotli): the reference
  implementations.
- [The xz file format](https://tukaani.org/xz/xz-file-format.txt) and the LZMA specification in the
  [LZMA SDK](https://www.7-zip.org/sdk.html): the range coder and the `.xz` container.
- [RFC 8439, ChaCha20-Poly1305](https://www.rfc-editor.org/rfc/rfc8439): the AEAD whose stitched kernel is in [Part
  II](#part-ii-techniques-by-problem).
- [NIST SP 800-38D, GCM](https://csrc.nist.gov/pubs/sp/800/38/d/final): AES-GCM and GHASH.
- [RFC 8446, TLS 1.3](https://www.rfc-editor.org/rfc/rfc8446): the key schedule and record layer SocketStream's TLS
  follows.
- [RFC 8448, TLS 1.3 example handshake traces](https://www.rfc-editor.org/rfc/rfc8448): the vectors the tests replay.
- [RFC 9180, HPKE](https://www.rfc-editor.org/rfc/rfc9180): the hybrid public-key encryption used for IPSW keys.
<!-- src: DEFLATE, Brotli, zstd, LZMA, xz, ChaCha20-Poly1305, GCM, TLS 1.3 named in AGENTS.md Repository table and Lessons; RFC 8448 and RFC 9180 named in AGENTS.md `Tools/test-data` (rfc8448, rfc9180 sets); libdeflate in SocketStream/RESULTS.md and Bytes/Benchmarks/RESULTS.md (Inflate/Deflate dickens, Adler-32 rows); URLs standard, not from the repository; all return 200 -->

### 9. Swift forums

The forum threads Part IV cites, which are pitches and discussions rather than accepted proposals (Part IV records their
state):

- [Pitch: Aliased Span and Ref types](https://forums.swift.org/t/pitch-aliased-span-and-ref-types/88529) and
  [`exclusive` parameter ownership modifier](https://forums.swift.org/t/exclusive-parameter-ownership-modifier/83503):
  the nearest discussions to splitting a mutable span.
- [Pitch: Non-escapable types and lifetime
  dependency](https://forums.swift.org/t/pitch-non-escapable-types-and-lifetime-dependency/69865) and [Pitch: Add
  Span-providing properties to standard library
  types](https://forums.swift.org/t/pitch-add-span-providing-properties-to-standard-library-types/76138): the background
  of `~Escapable` spans and of immortal spans from static data.
- [Pitch: Span adoption in FileDescriptor
  I/O](https://forums.swift.org/t/pitch-span-adoption-in-filedescriptor-i-o/84323),
  [InputSpan](https://forums.swift.org/t/90942), [async access to span pointers](https://forums.swift.org/t/91016), and
  [What is an immortal static String?](https://forums.swift.org/t/what-is-an-immortal-static-string/88323).
<!-- src: Writeups/Library-Survey-2026-11-23.md "Swift features this code needs" and "Watch list" (the links and titles as the survey gives them; the threads were not fetched or rechecked on 2026-11-27) -->

## Glossary

Each term is bold where the text first defines it; this list collects the terms of all five parts alphabetically, and
the processor and compiler terms the parts use. Those are explained at length in
[FOUNDATIONS.md](FOUNDATIONS.md#glossary).

- **Actor**: a type whose mutable state is isolated to it; only code running on the actor's serial executor touches the
  state, so no lock is needed.
- **AEAD (authenticated encryption with associated data) in place, seal, open**: encryption that also detects changes.
  `seal` turns a message into ciphertext, in the caller's memory, and returns a tag; `open` checks the tag and decrypts,
  and throws for a forgery.
- **All or nothing (read semantics)**: a read that throws consumes nothing, so a streaming parser can retry when more
  data arrives; `position` and `rewind(to:)`, or `atomically { … }`, undo a sequence of reads.
- **`any` (existential)**: a box that holds a value whose type is known only at run time; calls through it look up what
  to call.
- **AppleDouble**: the format macOS uses to carry a file's extended attributes, Finder info, resource fork, and ACL in a
  separate `._NAME` entry (beside the item or under `__MACOSX`) in archives that cannot hold them; Archive Utility and
  NativeZip *merge* such an entry into its item when extracting.
- **ARC (automatic reference counting)**: Swift's retain/release counting for class instances, closures, and array
  storage.
- **Arithmetic coder**: a way to write symbols in fractions of a bit: it narrows a range of numbers in proportion to how
  likely each symbol is. LZMA's form of it is the **range coder**.
- **ASCII tag**: a byte group built from text, such as `Byte4(ascii: "IHDR")`; inlined, it folds to the same hex
  constant as writing the bytes by hand.
- **`assume`, `likely`, `unlikely` (branch weight hints)**: hints to the optimizer. `assume` states that something is
  true, without a check; `likely` and `unlikely` say which way a branch goes, so that the rare code is laid out apart.
  A true statement can still hurt: one about a cursor's position stopped loops from being vectorized.
- **Async frame**: the memory in which an `async` function keeps its variables while it is suspended. It lives on the
  heap, or in a region that belongs to the task.
- **`Atomic`**: the `Synchronization` module's atomic value (SE-0410), such as the `Atomic<Int>` index a lock-free work
  queue increments with relaxed ordering, or an `Atomic<Bool>` stop flag.
- **Attached macro**: a macro written in front of a type you declare, which adds members to it by generating ordinary
  Swift when the program is compiled (`@BitFields`, `@BinaryRecord`).
- **Authentication tag**: the 16 bytes that an AEAD adds to a message. Only somebody with the key can compute them, so a
  changed message is noticed.
- **Back-reference (match)**: a pair of a distance and a length that stands for a copy of earlier output; what LZ77
  formats are made of.
- **Backward bitstream (`BackwardBits`)**: bits that are read from the last byte toward the first, as Zstandard and
  LZFSE store them, because their encoders write the symbols in reverse.
- **Bit buffer (`BitBuffer`)**: up to 64 bits of input held in one integer and refilled 8 bytes at a time, from which a
  decoder takes codes of any length. Past the end of the input it gives zeros, and the error is reported afterwards, so
  the loop needs no check for it.
- **Bit-addressable cursor**: a cursor in the `BitAddressable` mode (`BytesReader`, `BytesWriter`) that reads and writes
  fields of any bit width at any bit position, carrying a bit offset (and, in the writer, the partly written byte).
- **Bit-field extract and insert (`ubfx`, `bfi`)**: take a run of bits out of a register, or put one into a register,
  in one instruction.
- **Bitslicing**: computing a cipher with plain logic on many blocks at once: register k holds bit k of every byte, so
  no table is looked up and the time says nothing about the data.
- **Block mask (`ByteBlock`)**: a test of 64 bytes as one 64-bit integer, a bit for each byte; what a structural index
  is made of.
- **Bounds check**: a test that an index or offset is within a buffer, with a trap or throw if not.
- **Braided CRC**: zlib's table-driven CRC that runs five independent CRCs over interleaved 8-byte words and combines
  them in the last block, which works because a CRC is linear; it turns a latency chain into load-bound work.
- **Branch, branch prediction, mispredict**: an instruction that may change control flow; the core's guess of its
  direction; the cost (about 15 cycles, a pipeline's worth of work thrown away) of a wrong guess. A branch on
  random-looking data is predicted right half the time.
- **Branchless selection**: choosing between values with a select or a mask (`csel`, arithmetic masks) in place of a
  branch, so data-dependent choices cannot mispredict. Where a branch predicts well (LZMA's normalization, rANS
  refills), the branchless forms measured slower.
- **`brk`**: ARM64's trap instruction; where Swift's failed checks land.
- **Burrows-Wheeler transform (BWT)**: a reordering of a block of text that puts letters with similar contexts beside
  each other, which makes it easy to compress. bzip2 is built on it, and decoding undoes it by following a path through
  a table.
- **Byte group (`ByteGroup`, `Byte2`…`Byte16`)**: N consecutive bytes with no byte order applied, stored in the
  narrowest unsigned integer that holds them as a little-endian number; a read is one load (two overlapping loads for
  odd widths).
- **Byte order (endianness)**: whether a multi-byte integer is stored least-significant byte first (little-endian) or
  most-significant first (big-endian); converting is one byte swap (`rev`).
- **Byte-aligned cursor**: a cursor in the `ByteAligned` mode (`AlignedBytesReader`, `AlignedBytesWriter`) whose bit
  offset is the constant 0, so the bit-level paths fold away and a write is one bounds check and one store.
- **Byte-ordered cursor**: a byte-aligned cursor with a fixed byte order (`BigEndianBytesReader`/`Writer`,
  `LittleEndianBytesReader`/`Writer`) that reads and writes integers by type with no order argument.
- **`ByteBuffer`**: a `~Copyable` buffer for bytes waiting between a producer and a consumer: one allocation, never
  moved or grown, filled at its end through an output span and drained from its front.
- **`ByteLanes`, `ByteMatches`**: `ByteLanes` wraps a `SIMD16<UInt8>` and builds byte tests from wrapping arithmetic and
  bitwise operations, so each compiles to a few NEON instructions; a test returns a `ByteMatches`, with the high bit of
  each matching lane set.
- **Cache, cache line**: small fast memories between the core and main memory; filled in fixed blocks (128 bytes on
  Apple silicon).
- **Caller limit (the SIL inliner's)**: the size past which Swift's optimizer stops inlining into a function, so that
  even getters of two instructions become calls. The remedy is to move a rare part out of the loop.
- **Cancellation handler**: `withTaskCancellationHandler` runs a closure, synchronously, in whoever cancels the task.
  NativeAEA uses one per operation, which closes its pools and queues so every waiter wakes.
- **Canonical Huffman code**: a Huffman code defined by the length of each symbol's code, which the format transmits;
  the code assignment follows from the lengths.
- **Carry region**: room in front of a buffer, where the beginning of a header that was cut in two is copied, so that
  the header can be read in one piece. File contents are never copied.
- **Carry-less multiplication (`pmull`), folding**: multiplying bit strings with XOR in place of addition; the core of
  fast CRCs. Folding multiplies each running CRC accumulator by a constant that carries it ahead by a block and XORs in
  the data now at that position, with several independent accumulators.
- **Ceiling (loopback TCP)**: the kernel's local-socket throughput, measured with blocking C sockets on plain threads,
  to compare networking benchmarks against; loopback TCP tops out around 7.5 GB/s for the whole machine.
- **Checksum**: a few bytes that summarize many; archives and network formats compute one per file or message, so it
  must run near memory speed.
- **`cmeq`, `cmhs`**: vector compares that produce all-ones or all-zeros per lane.
- **Code page**: a table of 256 characters for the 256 values of a byte, from the time before Unicode. Old archives have
  names in them.
- **Codec**: code that compresses or decompresses one format.
- **Comb**: a table of multiples of a curve's generator that replaces most of the doublings in signing and making keys.
- **Combine (of checksums)**: computing the checksum of two pieces joined from the pieces' separate checksums
  (`CRC32.combine`, `Adler32.combine`), which lets parallel code checksum chunks on different cores.
- **Compaction**: `ByteBuffer.compact()` moves the unread bytes to the front; `fill` compacts only when fewer than
  `compactionThreshold` bytes (half the capacity by default) are free at the end.
- **Compute-bound, memory-bound**: limited by the core's arithmetic or by memory delivery.
- **`@concurrent`**: a function that always runs on the global concurrent executor (or the task's preferred task
  executor), never on the caller's actor (SE-0461). Its parameters and result cross an isolation boundary, so they must
  be `Sendable` or `sending`. It suits heavy synchronous work that should stay off an actor.
- **Conditional select (`csel`)**: pick one of two registers by the condition flags, with no branch.
- **Content coding**: how the body of an HTTP message is compressed, named by its `Content-Encoding` field (gzip,
  deflate, br, zstd).
- **Context modeling**: choosing the code for a literal by the bytes before it, as Brotli and LZMA do.
- **Continuation, checked continuation, unsafe continuation**: a value an `async` function gets to wait for something
  that is not `async`; it must be resumed exactly once. `CheckedContinuation` verifies that at the price of an
  allocation per wait; `UnsafeContinuation` neither checks nor allocates; the noncopyable `Continuation` (SE-0528, Swift
  6.4), which BytesAsync's waits use, makes a second resume a compile error and a dropped one a trap, and allocates
  nothing.
  <!-- src: LESSONS.md "Noncopyable continuations and buffer leases" -->
- **Cooperative pool**: the default concurrent executor, a fixed set of threads (one per core) shared by every task with
  no other executor; tasks are expected to give their thread back quickly by finishing or suspending.
- **Cost model**: a compiler's estimate of whether an inlining or vectorization pays.
- **Counter mode**: using a block cipher to encrypt the numbers 1, 2, 3, … and XORing the results with the message. Each
  block can be computed by itself.
- **CRC**: the remainder of dividing the data, viewed as a polynomial over bits, by a fixed polynomial; computed with
  tables, by carry-less folding, or with `crc32x`.
- **`crc32x`, `crc32b`**: ARM64 instructions that compute the CRC-32 (IEEE) of 8 or 1 bytes.
- **Critical path**: the longest dependency chain in a loop; sets its minimum time per iteration.
- **Cross-module optimization**: inlining and specializing code from another module. It needs the code's source to be
  visible there, through `@inlinable` or `@export(implementation)`, or the compiler's own choice for small functions
  (Part II, ["Inlining and specialization"](#5-inlining-and-specialization)).
- **Cursor**: a small value that remembers a position in a span and reads or writes fields in order (`BytesReader`,
  `BytesWriter`); fast only while its fields stay in registers.
- **Cursor mode (`BytesCursorMode`)**: the type that specializes `GenericBytesReader` and `GenericBytesWriter`:
  `BitAddressable`, `ByteAligned`, `BigEndianBytes`, or `LittleEndianBytes`.
- **Cycle**: one tick of the core's clock, about 0.25 ns at about 4 GHz.
- **Declared unit size**: a pipeline stage's `maximumUnitByteCount` (most input a call may need before it can consume
  any) and `minimumOutputCapacity` (least free output it needs); `Pipeline` sizes its buffer from them.
- **`decmpfs`**: APFS's transparent file compression: a resource fork, a `com.apple.decmpfs` extended attribute (a
  16-byte header, data inline when small), and the `UF_COMPRESSED` flag, in chunks of 64 KiB.
- **`Decompressor`, `DecompressionFormat`**: one decoder for every format that Bytes knows; `reset(for:)` names the
  format, and the memory for each format is made on its first use and kept.
- **Deflate64**: PKWARE's variant of DEFLATE (zip method 9) with a 64 KB window, matches of up to 65,538 bytes, and two
  more distance codes; `DeflateDecoder(variant: .deflate64)`.
- **Deinterleave**: to sort what comes in turns into streams of its own: RGBRGB… into RR…, GG…, BB….
- **Dependency chain**: instructions that each need the previous one's result, so they cannot overlap; it runs at one
  step's latency per link however wide the CPU is.
- **Descriptor (`BitFlag`, `BitField`, `BitPattern`)**: a bit-level field declared once and used by name: one bit as a
  `Bool`, adjacent bits as a value, or fixed bits checked at once (`0`, `1`, `?` free, `_` between groups).
- **Dictionary (of a compressor)**: the text that back-references may copy from: the last part of the output, or a text
  that both sides have from the start.
- **Differential test**: running two implementations on the same inputs and comparing every output: another library's
  test suite (with a table of deliberate differences), or the previous version of the code as a second module. A
  difference that stops occurring fails the test, so the table stays exact.
- **Discarded cycles**: the share of cycles whose work was thrown away after mispredictions, as CPU counter bottleneck
  analysis reports it beside useful, front-end, and back-end cycles.
- **Discarding task group**: a task group made with `withDiscardingTaskGroup` (SE-0381) for child tasks whose results
  are not collected.
- **Double-fast (`dfast`), fast (Zstandard match-finding strategies)**: how Zstandard's fastest levels look for earlier
  text. `fast` has one hash table of earlier positions, `dfast` a second one for long matches.
- **Draining (QPACK)**: said of an entry that the table of recent fields will soon drop. An encoder doesn't refer to
  such an entry; it copies it to the table's front first.
- **Early exit**: a `return`, `throw`, or failing check inside a loop; it prevents vectorization, because the vector
  loop would already have run the lanes after the exit.
- **Efficiency core (E core), performance core (P core)**: the slower and the faster core types on Apple silicon.
  Queue-fed work gains from E cores; work split statically across lanes waits for the lane that lands on one.
- **Entropy coding**: replacing frequent symbols with short bit strings (Huffman, arithmetic, ANS); a decoder's inner
  loop peeks some bits, looks them up, and consumes the code's length, once per symbol.
- **`~Escapable` (non-escapable)**: a type whose values cannot be stored in a class or a global, captured by an escaping
  closure, or returned unless the function declares whose lifetime they borrow; the span family is non-escapable, which
  is how the compiler guarantees a span never outlives its memory.
- **Event loop**: a loop on one thread that asks the kernel which sockets are ready and then runs the tasks that waited
  for them.
- **Exclusivity enforcement**: the run-time check (`swift_beginAccess`) that a class property is not accessed in
  conflicting ways.
- **Executor**: what runs a task's jobs, one after another (a serial executor) or several at a time (a concurrent one).
- **`ext`**: extract a 16-byte window from two concatenated vectors at a byte offset.
- **First-and-last-byte filter**: a pattern search that compares the pattern's first byte against 16 loaded bytes and
  its last byte against the 16 bytes `byteCount − 1` further on, checking the full pattern only where both match.
- **Flush (`TransformFlush`)**: what a pipeline stage is asked to do with its input: `.none` (transform as it sees fit),
  `.flush` (end the output on a boundary the next stage can use in full), or `.finish` (no more input).
- **Fold (of checks)**: to combine the results of several tests with OR or AND and branch once, at the end.
- **FSE (finite state entropy)**: a table-based ANS entropy coder, used by Zstandard's sequence tables and by LZFSE.
- **Function merging**: LLVM folding identical functions into one, and, in Swift's pipeline, functions that differ only
  in constants into one `merged …` function that takes them as a parameter. It can undo a specialization; it also proves
  two forms compile to identical code.
- **Fused pipeline (`FusedPipeline`)**: a pipeline whose second stage works in place, as a cipher does, so there is no
  buffer between the two.
- **Gate (allocation gate), zero-malloc threshold**: a benchmark threshold of zero `malloc` calls, which fails when
  anything allocates.
- **Gather**: loading each lane from a different, computed address; NEON cannot gather from memory, `tbl` gathers from
  registers. A lookup at a computed index in a loop is a gather and blocks the vectorizer.
- **Generating write**: `write(_:_:count:_:)`, which takes a closure from index to value; a counted loop of stores that
  vectorizes together with the closure.
- **Generic executor**: the cooperative pool, where a `nonisolated async` function runs under SE-0338's rules, switching
  there on entry, after each call returns, and after each suspension.
- **Geometric mean**: the average of ratios used to summarize many benchmark rows at once (time against a reference
  build, or one machine's time against another's).
- **GHASH**: the checksum inside AES-GCM, a multiplication of polynomials for each block. Bytes computes it with the
  instruction `pmull`, eight blocks before each reduction.
- **Global actor**: an actor a function can be isolated to by attribute, such as `@MainActor`.
- **`GroupShuffle`**: Bytes' helper that rearranges bytes within a vector in an order that is fixed in the source, which
  compiles to one instruction, without C.
- **Hop**: a `swift_task_switch` that finds the task on the wrong executor: the runtime enqueues a job on the right one,
  the thread goes back to the pool, and the task continues later, usually on another thread with cold caches.
- **Hash chain**: a list, through a table, of the earlier places in the input whose next bytes have the same hash; an
  encoder follows it to find back-references.
- **HPACK**: HTTP/2's compression of header fields (RFC 7541): a fixed table of common fields, a table of recent ones,
  and a Huffman code for text.
- **IMF-fixdate**: the format of dates in HTTP (RFC 9110 §5.6.7), always 29 bytes, with a name for the day and the
  month.
- **Independent chains**: several dependency chains in one loop, so that each waits for itself while the others run:
  eight blocks of ChaCha20 at once, or eight sums for a checksum.
- **`@inlinable`**: makes a function's body visible to other modules so it can be inlined and specialized; does not by
  itself cause inlining.
- **`@inline(always)`, `@inline(__always)`**: the guaranteed and the hint-only inlining attributes. The SIL inliner
  declined an `@inline(__always)` function once its caller's loop grew; `@inline(always)` (Swift 6.3, SE-0496) inlined
  it ([FOUNDATIONS.md, "Inlining and its cost model"](FOUNDATIONS.md#42-inlining-and-its-cost-model)).
- **`InlineArray`**: `InlineArray<N, T>` stores exactly `N` elements in the value itself, with no allocation and no
  reference count. Indexing a stored one can copy all of it; take its `span` once and index that.
- **Inlining, outlining**: replacing a call with the callee's body; moving code into a separate function.
- **Instruction, micro-op**: what the program is made of; the smaller operations an instruction splits into inside the
  core.
- **Interleaved A/B run**: comparing two versions by running them in turn (old, new, old, new), because times drift
  between runs.
- **Intrinsic**: a function the compiler maps to one specific instruction. Swift has none for NEON; Bytes reaches those
  instructions through `static inline` C functions.
- **Invariant assumption (`_assumeInvariant`)**: the cursor's statement to the optimizer of what is always true of its
  position, which lets it merge bounds checks.
- **Inverse BWT**: bzip2's last step, which undoes its sorting of the text by following a table from byte to byte. Each
  step needs the one before, so Bytes follows 24 places at once.
- **Isolation**: the compiler's record of which actor, if any, may touch a piece of state.
- **Jacobian coordinates**: points of an elliptic curve written with three numbers instead of two, which avoids a
  division in each step.
- **Job**: the piece of a task between two suspension points; the unit an executor runs.
- **Jump threading**: an LLVM pass that, when one branch's outcome decides a later one's, routes control straight to the
  known target; it can turn correlated `if`s into real branches that stop a loop vectorizing.
- **Karatsuba multiplication**: the method by which GHASH multiplies by the hash key with three `pmull`s.
- **kqueue**: the macOS kernel's interface for waiting on many sockets, files, and timers at once.
- **Lane, lane insert**: one element slot of a vector register; moving one value into one lane.
- **Latency, throughput**: cycles until an instruction's result is ready; instructions of that kind the core can start
  per cycle.
- **Lazy initialization**: running a global's or `static let`'s initializer on first use, guarded by a once-token.
- **Lazy parsing**: looking for a longer back-reference at the next position before taking the one just found.
- **`ld1`, `ld3`, `ld4`, `st3`, `st4` (structure loads and stores)**: `ld1` loads consecutive bytes into vectors; the
  others deinterleave or interleave 3–4 registers as they move (`ld2`/`st2` do 2).
- **LEB128**: the variable-length integer of MQTT, Protocol Buffers, WebAssembly, and DWARF: 7 bits per byte, least
  significant group first, with the high bit set on every byte but the last.
- **Lending (`LentBytes`, `LentMutableBytes`, `LentMutableSpan`)**: handing a span's memory to other threads or tasks as
  a pointer, for the length of one call. All work that uses it has to end before the call returns; the `async` forms
  wait for it.
- **Lifetime annotation (`@_lifetime`)**: the declaration of what a returned non-escapable value depends on, which lets
  a function return a span. `@_lifetime(copy data)`: the result inherits the lifetime of `data`, itself non-escapable (a
  span parameter), so it lives as long as the memory `data` views. `@_lifetime(borrow x)`: the result borrows `x` itself
  (an array, a buffer that owns its memory) and is valid only while `x` is. "Copy" refers to the dependence, never to
  bytes.
- **Limit per round (output limit)**: one bounds check for a whole round of a decoder's loop. If each byte of output
  uses at most a known number of bits of input, a limit on the output covers the input too.
- **Link-time optimization (LTO)**: optimizing a whole program when its pieces are put together, when the compiler can
  see across modules.
- **Linked blocks (LZ4)**: blocks whose back-references may reach into the block before, so that they decode in order.
- **Literal**: in a compressed stream, a byte that is written as itself (or as its code), not as a copy of earlier text.
- **LLVM IR**: the lower-level representation SIL is turned into, where LLVM's general passes run.
- **Longest-processing-time scheduling**: sorting work items largest first, so a big item does not start last and leave
  the other workers idle (`checkEach` sorts this way).
- **Loop vectorizer, SLP vectorizer**: LLVM passes that vectorize a loop across iterations, or straight-line scalar
  operations on neighboring data (superword-level parallelism).
- **Lost wake-up**: a wake-up that slips between a waiter's check and its storing of the continuation. Checking again
  under the lock inside the continuation's body prevents it.
- **LZ77**: compression by back-references; DEFLATE, Brotli, Zstandard, LZMA, LZ4, and LZFSE all begin with it.
- **Malloc interposer**: how package-benchmark counts allocations, by standing between the program and `malloc`. It
  costs about 10% in large transfers, so time is measured without it.
- **Mask**: a value with all bits set (`0xFF`) or clear in each lane, used to select or zero values without a branch.
- **Match extension (`commonPrefixLength`)**: counting how many bytes two places in the input have in common, 8 at a
  time: the first bit that differs says where.
- **Montgomery multiplication**: the modular multiplication of Bytes' elliptic-curve and RSA code, computed row by row;
  parsing an RSA key computes R² mod n for it.
- **Move to front**: a list of the 256 byte values in which each that is used moves to the first place. Bytes that were
  used lately then have small numbers. bzip2 does this after the Burrows-Wheeler transform.
- **Multi-symbol Huffman table**: a decoding table whose entries hold up to two symbols, if both codes fit into the bits
  that were looked up, so that one lookup gives two.
- **`Mutex`**: the `Synchronization` module's lock (SE-0433); our waits are `Mutex` state plus a continuation.
- **NAF (non-adjacent form)**: a signed-digit representation of a scalar that needs fewer additions, used for ECDSA
  verification's multiplications.
- **NEON**: Arm's 128-bit SIMD instruction set.
- **Nibble mask**: `ByteMatches.nibbleMask`, which packs the 16 lanes' matches into 64 bits, four bits per lane, in four
  instructions; the first match is `trailingZeroBitCount / 4`.
- **`nonisolated`**: code outside any actor.
- **`nonisolated(nonsending)`**: a function that runs on whatever executor its caller is on (SE-0461): no switch on
  entry and none after calls to other such code. What it receives does not cross an isolation boundary, so it can take
  `inout` parameters and borrowed spans; heavy work in it runs on the caller's actor, if the caller is on one.
- **`NonisolatedNonsendingByDefault`**: an upcoming feature, enabled in Bytes, that makes a plain `nonisolated async`
  function mean `nonisolated(nonsending)`.
- **Normalization**: bringing a number back into its usual range after an operation: refilling a range coder's range
  when it has become small, or carrying between the limbs of a large number.
- **One shot, streaming, parallel (entry points)**: the three shapes of every codec. One shot takes the whole input and
  output (`compressAll`, `decompressAll`, which decodes straight into the caller's output); streaming takes input in
  pieces and keeps a window; parallel works on chunks or segments across lanes.
- **Optimized, portable, portable-no-c (builds)**: Bytes' three builds, chosen by package traits: the default with the C
  modules' NEON, CRC, and crypto instructions; `--traits Portable`, the C modules' fallbacks for other CPUs; and
  `--disable-default-traits`, Swift only.
- **Out-of-order execution**: running later instructions while earlier ones wait for inputs.
- **Output span (`OutputSpan`, `OutputRawSpan`)**: a view of memory that may hold garbage, plus a count of the bytes
  written so far; appending moves the count, so a new array can be filled without zeroing it first.
- **Overrunning write (overrun)**: a write that stores a whole word (or 16-byte moves) and advances by fewer bytes,
  overwriting the bytes after the value with garbage the next write replaces, so it needs no branch on the length; it
  needs room past the end (`copyOverrun`, 32 bytes, for back-reference copies).
- **Package trait**: an optional feature a package's users switch on or off (SE-0450); Bytes uses them to choose its C
  modules and builds.
- **Perfect hash**: a hash function chosen for a fixed set of keys so that no two share a place. A lookup is one hash,
  one load, and one comparison.
- **Pipeline stage (`ByteTransform`)**: a transform from input spans into an output span that reports what it consumed
  and produced, as zlib's `deflate` and `inflate` do; stages compose with `then` into a `Pipeline` that specializes to
  one function.
- **Pipeline, superscalar**: overlapping instruction stages; starting several instructions per cycle.
- **Placement**: which executor each task prefers: in SocketStream, a thread for each task or one pool for all.
- **Prefetching**: loading memory into the cache before it is needed, by the processor itself when it sees a pattern, or
  with the instruction `prfm`.
- **`PThreadTaskExecutor`**: a task executor from the package swift-platform-executors that owns its threads and waits
  for sockets on them.
- **Quarantine (`com.apple.quarantine`)**: the attribute that macOS puts on downloaded files. A tool that extracts an
  archive copies it to every file, which costs a system call for each (13–17% more instructions on small files).
  <!-- src: Disk/RESULTS.md "2026-11-20: the package" "Options, interleaved" bullet "The quarantine costs 13–17%" -->
- **`RawStorage`, resident floor**: memory that is allocated once and shared by reference. What lies past the first 2
  MiB, its resident floor, can be given back to the kernel between uses.
- **QPACK**: HTTP/3's compression of header fields (RFC 9204): HPACK for streams that may arrive out of order, so a
  message may refer to a table entry that hasn't arrived yet (a **blocked stream**).
- **Range coder**: an entropy coder that narrows an interval by each bit's probability, and so spends less than a bit on
  a bit that was expected; LZMA's.
- **rANS**: an entropy coder that spends fractions of bits, as a range coder does, at the speed of a table lookup.
- **Record (`BinaryParsable`, `BinaryWritable`, `FixedSizeBinary`)**: a fixed run of fields read or written in one call;
  `FixedSizeBinary` states a constant `byteCount`, so a record of such fields is read with one bounds check.
- **Reduction**: combining all lanes of a vector into one value (`umaxv`, `addv`).
- **Reference-counted buffer pool**: one allocation divided into buffers, each with a count of the tasks that use it.
  The last one to let go hands the buffer to whoever has waited longest, and the number of buffers bounds the memory.
- **Refill**: loading the next 8 bytes into a bit buffer, so that at least 56 bits are there.
- **Register, register file**: a storage slot inside the core, the only place it computes; ARM64 has 31 general-purpose
  and 32 vector registers.
- **`RelaxedCounter`, `RelaxedCounters`**: counters that several tasks add to without a lock, for statistics and for
  taking the next item of work.
- **Request smuggling**: an attack on a chain of HTTP servers that disagree about where a message ends, so that one
  takes for a new request what the other took for a body. A parser's rules are tested against collections of such
  messages.
- **`resumeSynchronously`**: a way to wake a task, in Swift 6.5's split continuations, that runs it at once on the
  thread that wakes it.
- **Ring**: a buffer whose end continues at its beginning, so that the oldest bytes are overwritten by the newest.
- **Root table, subtable**: the layout of a Huffman decoding table: short codes are found in the first table, and long
  ones through a link to a second.
- **Rounds, queue (`ChunkScheduler`)**: two ways to compress pieces in parallel. In rounds, each core gets one piece and
  all wait for the slowest. With a queue, a core takes the next piece as soon as it is done, which was 8 to 22% faster
  than two rounds and 22 to 41% faster than four.
- **Scalar**: one value at a time, as opposed to SIMD.
- **Scalar replacement**: the optimizer breaking a struct into its fields and keeping each in a register, which it does
  only if nothing takes the struct's address.
- **Sealing lanes**: encrypting the records of one TLS connection on several cores at once.
- **Section (sub-cursor)**: a cursor of its own over the next N bytes (`readSection(byteCount:)`); every read in it is
  bounded by the section, and with N a constant the reads inside need no bounds checks.
- **`Sendable`**: a type whose values are safe to use from several concurrency domains at once: immutable, or protected
  by a lock.
- **`sending`**: a per-value guarantee (SE-0430) that the value is not shared with anything the caller keeps using, so
  it can move to another domain even though its type is not `Sendable`.
- **Sequence (Zstandard, LZ4)**: one step of a compressed block: how many literals to copy, then how far back and how
  long the match after them is.
- **SIL (Swift Intermediate Language)**: the compiler's Swift-aware IR where inlining, specialization, and ARC passes
  run.
- **SIMD, vector instruction**: Single Instruction, Multiple Data: one instruction operating on several values at once.
- **Single-segment frame (Zstandard)**: a frame that says its content is its window, so a decoder needs no memory beyond
  the output.
- **Skip window**: a quick test whether any of the next 256 or 512 bytes needs attention, in a parser for long lines.
- **Slack (`BitWriter.slack`)**: the 8 bytes of room that a bit writer needs past its output, because it always stores 8
  bytes and counts only those that are full.
- **Solid archive**: an archive whose files are compressed as one long stream. It gets smaller, and to reach one file
  everything before it has to be decoded.
- **Span**: a view of contiguous memory, conceptually a pointer and a count, with the compiler's promise that the memory
  stays valid while the view is used (`Span`, `RawSpan`, `MutableSpan`, `MutableRawSpan`).
- **Specialization**: a copy of a generic function for concrete types, removing the metadata calls.
- **Speculative parallel decoding**: decoding pieces of a DEFLATE stream at the same time, each from a likely starting
  point, and keeping a piece only if the one before it ended exactly there.
- **Spill**: storing a register's value to the stack because the compiler ran out of registers or needed its address.
- **Splat**: a vector with the same value in every lane.
- **Split continuation**: a continuation whose two halves, waiting and waking, are separate values (SE-0564, Swift 6.5).
- **Statically initialized global**: a global or `static let` whose initializer the compiler evaluates at compile time
  (literal arrays and `InlineArray`s), so it is stored statically with no `swift_once` check.
- **Stitching**: interleaving two independent computations that use different units, closely enough for the out-of-order
  window to run both, such as Poly1305's multiplies among ChaCha20's vector rounds; it saves time with about the same
  instructions.
- **Store-to-load forwarding**: passing a stored value directly to a load of the same address, without waiting for the
  cache; still several cycles, which can sit on a loop's critical path.
- **Streaming window**: the memory in which a streaming decoder keeps the last part of its output, because later text
  may refer back to it.
- **Strict memory safety**: the Swift mode requiring `unsafe` on every use of an unsafe construct.
- **Structural index**: one bit for each input byte that matters, such as a delimiter. A parser makes it a block at a
  time with vector instructions and then goes from bit to bit, instead of looking at each byte.
- **Structured concurrency**: child tasks that cannot outlive the scope that created them (SE-0304: task groups, `async
  let`); the runtime knows the tree and propagates cancellation and priority escalation down it.
- **Structured Field Values**: HTTP's common syntax for header fields with structure (RFC 9651): lists, dictionaries,
  numbers, text.
- **Suspension point**: an `await` where the task may give up its thread; an `await` of something already ready does not
  suspend and costs only a call.
- **SWAR (SIMD within a register)**: ordinary 64-bit integer operations on eight packed byte fields at once, as in
  reading up to 8 ASCII digits with one load, one check, and three multiplies, or an HTTP date's 14 digits tested with
  an XOR, an add, and a mask per 8-byte word.
- **Sweep (merging into bounded storage)**: joining ranges by finding the lowest that isn't covered yet, again and
  again. It needs room only for the answer, where inserting them in the order they come can need more on the way.
- **`swift_once`**: the runtime call behind lazily initialized globals and `static let`s.
- **`swift_task_switch`, executor check**: the runtime call at the entry of an `async` function, and after each call
  that might have changed executors. When the task is already where it must be, it returns at once (a check) and nothing
  moves.
- **Sync flush**: an empty stored block (bytes `00 00 FF FF`) that leaves a DEFLATE stream between blocks on a byte
  boundary; every chunk of `ParallelDeflateEncoder` ends with one, which is where the parallel decoder splits.
- **Table lookup (`tbl`, `tbx`)**: NEON's lookup of each byte of an index vector in a table of 1–4 registers (16–64
  bytes); `tbx` leaves out-of-range lanes unchanged. Each costs a micro-op per table register on the M3, which bounds
  table-driven kernels.
- **Task**: a unit of asynchronous work, an `async` call tree with its own priority, cancellation flag, and task-local
  values; a heap object the runtime schedules onto threads in pieces.
- **Task executor, executor preference**: an executor a task and its children can prefer (SE-0417), so nonisolated async
  code in them runs there; set per child with `addTask(executorPreference:)`.
- **Task priority**: a task's scheduling priority, which a child inherits from its parent; an `async` `main` runs at 21
  (`.medium`).
- **Test oracle**: a trusted implementation whose output a new one is compared with, byte for byte. An error shows at
  the first byte that differs.
- **Thunk**: a small function that the compiler generates to adapt one way of calling to another.
- **Top-aligned code (Huffman writer)**: a table entry with a symbol's code in its highest bits and the code's length in
  its lowest, so that one register holds both.
- **Type metadata, witness table, value witness table**: the run-time descriptions generic code uses for types it cannot
  see.
- **Typed span of blocks**: a `Span` whose elements are fixed-size blocks (`Span<InlineArray<48, UInt8>>`); loop indices
  come from `indices`, so one comparison of the counts covers every access and the loop can vectorize.
- **Typed throws (boxing)**: `throws(E)`, a function that throws one named error type, traveling as a plain value with
  no box. A `do { } catch` around such a call boxes the error (`swift_allocError`) unless written `do throws(E)`.
- **`udot`**: the dot-product instruction (`FEAT_DotProd`): four byte products summed into each 32-bit lane.
- **`umaxv`**: reduction to the largest lane.
- **Unsigned compare (count check)**: `UInt(bitPattern: n) <= UInt(bitPattern: remaining)`, which rejects a negative and
  an oversized count in one comparison, because a negative `n` becomes a huge unsigned number.
- **Unstructured task**: a task made with `Task { }` or `Task.detached`, outside the task tree; nothing waits for it,
  and cancelling the code that created it does not cancel it.
- **`usra`, `ushr`, `shl`**: vector shifts; `usra` shifts right and accumulates.
- **Vectorization, auto-vectorization**: turning a loop that handles one element per iteration into one that handles
  several (16 bytes on ARM64) with vector instructions; auto-vectorization is the compiler doing it.
- **Waiting primitives**: BytesAsync's types for tasks that wait: a limiter, pools, a queue, a latch, a handoff. Each is
  a lock around a little state and a list of continuations.
- **Worker pool**: a fixed number of child tasks that each take the next item until none are left (BytesAsync's
  `forEachClaimed`).
- **Workspace (caller-supplied scratch)**: scratch memory an algorithm needs, allocated once by the codec or passed in
  by the caller (`Scrypt.deriveKey(…scratch:…)`), so the operation itself allocates nothing.
- **Wrapping arithmetic (`&+`, `&-`, `&*`)**: Swift's operators that wrap on overflow instead of trapping; one bare
  instruction each.
- **`xtn`, `shrn`**: narrowing: keep the low half of each lane, optionally after a right shift.
- **`zip1`, `zip2`, `uzp1`, `uzp2`**: interleave two vectors lane by lane; take the even or odd lanes.

<!-- src: definitions adapted from Bytes/OPTIMIZATION.md (old) §13 Glossary and the sections of this document where each term is defined -->
