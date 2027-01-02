# AGENTS.md

How to do performance and compiler investigations here: the rules, the workflow, and where the detail lives. Project
READMEs are for people; this file, its companions, and each project's `RESULTS.md` are the working record.

| File | Holds |
|---|---|
| `PACKAGES.md` | What every package and target contains, in detail |
| `Tools/README.md` | Every tool's full reference (options, edge cases, exit codes), toolchains, the two LLVMs, compiler flags, xctrace, Binary Ninja, Homebrew; the full Tests, Benchmarks, and Parallel agents rules with their numbers |
| `LESSONS.md` | Everything investigations found, by date, with a topic index: **read the sections for your area before starting** |
| `PROJECT/RESULTS.md`, `Writeups/` | Numbers, per project; surveys, plans, and cross-machine comparisons; `Writeups/SERIES.md`: the documents published online, their links, and how to update them |
| `~/Scratch/swift-bugs/` | Compiler bug reports (`NN-swift-…md`, `repro-NN-…/`, a zip in `attachments/`, an index row in its READMEs); package-benchmark's in `~/Scratch/package-benchmark-bugs.noindex/`, SwiftFormat's in `~/Scratch/swiftformat-bugs.noindex/` |

Add new lessons to `LESSONS.md` under a dated heading; add a rule here only when it applies to all work.

## Repository

Independent experiments, each its own SwiftPM package (no root package):

| Project | What | Record |
|---|---|---|
| `Bytes` | Span-based binary reading/writing (bit and byte cursors, bit fields, records), SIMD scanning (`ByteLanes`, NEON via `CBytesNEON`), checksums, buffers; `BytesBase64`; `BytesAsync` (async pipelines and the waiting primitives Disk, NativeAEA, NativeZip share); `BytesMacros`; `BytesFoundation`; `BytesCrypto` (AEADs on ARM's AES/PMULL, hashes, KDFs, TLS 1.3, P-256/P-384, HPKE, X25519, RSA, DER/PEM/X.509); `BytesTLS` (a TLS client without I/O, certificate validation) and `BytesQUIC` (a QUIC v1 client without I/O); `BytesJSON` (JSON checked and indexed 64 bytes at a time, read as `JSONValue`, in place, by `Decodable` types, or from pieces, and written, from `Encodable` types too); `BytesJSONMacros` (`@JSONRecord`: types, enums with associated values too, read and written in one pass, without `Codable`) and `BytesJSONAsync` (lines and arrays on all cores); `BytesJSONFoundation` (dates, `Data`, `URL`, `Decimal` for those types); `BytesSockets` (kqueue, datagrams in batches, addresses, lookups, threads); `BytesSocketsAsync` (tasks that wait for sockets, tasks on a loop's thread); `BytesCommandLine` (`getopt_long`'s reading, before swift-argument-parser's; C's numbers and `strftime`); `BytesTerminal` (the password prompt) | `Benchmarks/RESULTS.md`, `RESULTS-*.md` |
| `BytesCompression` | The codecs: DEFLATE/zlib/gzip, Brotli, Zstandard (and encoding at levels 1–4), LZMA/LZMA2/xz/lzip, bzip2, RAR, LHA, PKZIP 1's (Shrink, Reduce, Implode), StuffIt's, Apple's LZFSE/LZVN/LZ4/LZBITMAP/LZRAVEN; containers' identifiers mapped to formats, `Compressor`, `ChunkedDecompressor`, `PBZ`; `ParallelInflater` (any DEFLATE stream on several threads, no flushes needed); `BytesCompressionAsync` (`ParallelBlockDecoder`); `BytesReferenceCodecs` | `RESULTS.md`, `Benchmarks/RESULTS-*.md` |
| `BytesImage` | Image decoders into the caller's memory, and encoders (`PNGEncoder`: from faster than anything else to level 9, any number of threads making the same file, reductions, color spaces), PNG so far: every type, depth, and interlacing, to `PixelFormat`s; 16 rows unfiltered at once (`RowGroups`); no allocations from the second image on; several threads for one image (`lanes:`, over BytesCompression's `ParallelInflater`), `BytesImageAsync` for tasks | `RESULTS.md`, `ARCHITECTURE.md`, `WRITEUP.md` |
| `MQTT` | MQTT 5 packets on Bytes | `Benchmarks/RESULTS.md` |
| `SocketStream` | MQTT over sockets with a PR toolchain's I/O, compressed and TLS-encrypted through Bytes pipelines | `RESULTS.md` |
| `NativeZipArchive` | ZIP extraction, every method and encryption in Swift, split sets (`.z01`, `.zip.001`); `ZipExtractor`; typed `throws(ZipError)` | `Benchmarks/RESULTS.md` |
| `NativeAEA` | `.aea` (all six profiles), `.aar`, `.xip`, plain `.xar`, extracted as `aa extract`/`xip --expand`/`xar -x` do; tar, cpio, `ar`, Debian (`DebianPackage`) and RPM packages through its streaming layer (`StreamArchive`), sparse files in every tar form; installer packages (`InstallerPackage`: inspected and extracted as `pkgutil --expand-full` does, never installed); `FORMAT.md`, `ARCHITECTURE.md` | `RESULTS.md`, `XIP-REPORT.md` |
| `Native7z` | 7z extraction (every coder 7-Zip writes, 7-Zip-zstd's Zstandard, Brotli and LZ4, AES, volumes), folders and the blocks within them in parallel (behind AES and filters too) through Disk; `./compare` times it against `7zz` on every coder (`TestData/native7z-speed`) | `RESULTS.md` |
| `NativeRar` | RAR 1.4–5 extraction (multi-volume sets in every naming, solid streams, links and file copies; RAR5 AES-256, RAR 2.9–4.x AES-128, RAR 2.0/1.5/1.3 ciphers, encrypted headers) on BytesCompression's `RAR5Decoder` and `RAR4Decoder` (1.5, 2.0 with audio, 2.9 LZ with the standard filters and PPMd), streams in parallel through Disk; references unrar and 7-Zip in `TestData/rar-references` | `RESULTS.md` |
| `NativeMacEncodings` | MacBinary, BinHex, uuencode, AppleSingle/AppleDouble, StuffIt split files decoded through Disk; a wrapped file's data and resource forks for read-through | `RESULTS.md` |
| `NativeStuffIt` | StuffIt: the classic container (StuffIt 1.5–4.5), StuffIt 5, StuffIt X, Windows and Mac self-extractors; Compact Pro (`.cpt`); every method but StuffIt X's Blend and preprocessing (BytesCompression's StuffIt decoders, method 6 and Darkhorse beyond unar), and classic and StuffIt 5 encryption; forks and Finder info through Disk, compared item by item with unar (what isn't supported and why: its `RESULTS.md`) | `RESULTS.md` |
| `NativeCab` | Microsoft cabinets (`.cab`, and the one in an IExpress or self-extracting program): stored, MSZIP, LZX, Quantum (BytesCompression's `CabinetDecoder`), sets from any member with what's missing or damaged in `problems`; folders in parallel through BytesAsync's `SolidStreamTable` and Disk, compared item by item with cabextract | `RESULTS.md`, `ARCHITECTURE.md` |
| `NativeLha` | LHA and LArc (`.lzh`, `.lha`, `.lzs`): header levels 0–3, lh0–lh1, lh4–lh7, lhx, LHARK, lzs, lz5 (lh2, lh3 and PMarc's refused by name), names in the archive's code page, MacBinary inside, self-extractors; each entry decoded on its own through Disk's `PayloadPump`, compared item by item with lhasa | `RESULTS.md`, `ARCHITECTURE.md` |
| `NativeTNEF` | Outlook's `winmail.dat` (TNEF): attachments as files, embedded messages as folders, names from the MAPI properties in any code page; stored data written through Disk's `PayloadPump`, compared with `tnef` | `RESULTS.md`, `ARCHITECTURE.md` |
| `BytesBenchmarking` | `BenchmarkLimit`: five seconds a benchmark, setup included; a package of its own so that only benchmark targets resolve package-benchmark; `BytesBenchmarkCores`: `MeasuredCores`, the machine a counted row describes | — |
| `Fuzzing` | What `Tools/fuzz` runs: `FuzzCore` (coverage, mutations, workers and the parent that survives them), `FuzzTargets` (a target for each codec, archive format, JSON, PNG, and protocol parser; whole HTTP, TLS, and QUIC clients against servers that the input writes, through Bytes' `BytesFuzzing` and swurl's `SwurlFuzzing`). Nothing depends on it | — |
| `NativeArchives` | The archive layer over every format (`Archive`, `ArchiveExpansion`, credentials, errors) the tools and the app share; `nunzip`, `unwrap` (its command in the `UnwrapCommand` library; the app embeds the program) | — |
| `Disk` | Writing extracted trees (contained paths, staging, writers, `decmpfs`, metadata, quarantine, progress), `MappedFile`/`InputFile`/`OutputFile`, explicit `close()` | `RESULTS.md`, `ARCHITECTURE.md` |
| `HTTPBytes` | HTTP/1.1, HTTP/2, HTTP/3 framing and fields, no allocations per message; URLs as curl reads them (`HTTPURL`), HTTP/2 and HTTP/3 client connections without I/O; `WebSocket` (client and server, over all three), `WebSocketDeflate`, `WebTransport` (client, over HTTP/3), without I/O too; benchmarks are their own package | `RESULTS.md`, `WRITEUP.md` |
| `HTTPComparison` | HTTPBytes in memory against the fastest of C, C++, Rust, and Zig (picohttpparser, llhttp, cursed-http, nghttp2, nghttp3, ls-hpack, ls-qpack, quiche, httparse, h2, hparse, ada): `./compare` (90 s; needs cargo and zig) | `RESULTS.md` |
| `WebSocketComparison` | Our WebSockets against uWebSockets, Rust's, `ws`, SwiftNIO, libcurl, URLSession: `./compare` (memory, servers, clients, TLS, idle connections), `./conformance` (Autobahn, in a container); `HTTP3`, a server for swurl's tests over HTTP/3 | `RESULTS.md` |
| `WebTransportComparison` | Our WebTransport client against Rust's, Go's, Node's, and a browser's, on a Rust and a Go server: `./compare` | `RESULTS.md` |
| `swurl` | curl in Swift: HTTP/1.1, HTTP/2, HTTP/3, TLS 1.3 and 1.2 on HTTPBytes, BytesTLS, and BytesQUIC, with curl's command line, output, messages, and exit codes, compared case by case with brew's curl (`Tests/…/Parity*.swift`); in `SwurlCore` also `AsyncClient` (HTTP for tasks: responses whole or read as they come, bodies that tasks write; connections prepared ahead, dead ones left, `TransferOptions.api` for one backend, `./choices` measures the ways to use sockets for it), WebSocket clients and servers and a WebTransport client, blocking, for tasks, and in a loop; tests on loopback, `mise run test` starts a Firewalk; `./footprint` checks what a connection of each kind costs in memory; `./compare` times it against both curls, wget, xh, and nscurl, `mise run libraries` its client against libcurl, URLSession, AsyncHTTPClient, and Rust's (hyper, reqwest, ureq, `h3`) (both on `./servers`' nginx); its argument-parser is NativeArchives' (a mirror to set on a new clone: `ARCHITECTURE.md`) | `RESULTS.md`, `ARCHITECTURE.md` |
| `swerf` | iperf3 in Swift, client and server, speaking its protocol with its options, output, messages, and exit codes, on BytesSockets and BytesJSON; compared with brew's iperf3 in both roles by its tests; `mise run compare` times both over loopback, `mise run bench` checks the allocation gates (`Benchmarks`, its own package); argument-parser as swurl's | `RESULTS.md`, `ARCHITECTURE.md` |
| `swing` | macOS' ping in Swift: its options, output, messages, and exit codes, compared line by line with `/sbin/ping`, and over IPv6 (`-6`) with `/sbin/ping6`, by its tests (`SWING_NETWORK=1` for those beyond loopback); a run without its socket is `SwingCore`'s `PingSession`; `mise run bench` checks that a packet allocates nothing | `RESULTS.md`, `ARCHITECTURE.md` |
| `Unwrap` | macOS app (TCA26, Xcode project; Nunarchiver until 1.1) replacing Archive Utility, embedding the `unwrap` tool (`Contents/Helpers/unwrap`, installed from Settings; built by `mise run tool`, which Xcode's UnwrapTool target runs); build, test, version, archive, notarize, measure, and draw its icons with its mise tasks (`Unwrap/mise.toml`: `mise run build`, `test`, `version`, `archive`, `notarize`, `publish`, `bench`, `icons`; notarizing uploads to Apple and publishing makes a public GitHub release on jshier/Unwrap and pushes the casks in jshier/homebrew-tap (`~/Code/Unwrap`, `~/Code/homebrew-tap`): both the user's call; `bench` and any launch of the app pass `--args -RevealsExpandedItems NO`, else a Finder window per archive) | `RESULTS.md`; `COMPARISONS.md` (`mise run compare`: the CLI against the release and every other tool) |
| `BinaryParsingComparison` | Bytes vs swift-binary-parsing | `RESULTS.md`, `COMPARISON.md` |
| `BytesSerialization` | swift-serialization's JSON types (`../swift-serialization`, the user's fork, not changed from here) read through BytesJSON's index | `JSONComparison/RESULTS.md` |
| `JSONComparison` | BytesJSON vs simdjson, yyjson, glaze, sonic-rs, serde_json, JSONDecoder, swift-serialization, direct-json, reading and writing: `./compare` (values; `--job write`, `lines`), `Typed/compare` (types; `--job write`, `enums`); needs cargo | `RESULTS.md` |
| `ImageComparison` | BytesImage vs ImageIO, vImage, libpng, libspng, Wuffs, lodepng, stb_image, Rust's `png`, zune-png, zenpng, and whole programs, on 104 images of QOI's suite, and encoders (`./compare encode`, 2 min: mtpng and fpng too): `./compare` (4 min; needs cargo; `Tools/test-data fetch image-suite image-decoders`, 1.1 GB) | `RESULTS.md` |
| `CryptoComparison` | BytesCrypto vs CryptoKit, Security, CommonCrypto, BoringSSL, swift-crypto on BoringSSL (with and without assembly) | `RESULTS.md` |
| `SwiftWASMFetch` | The web Fetch API from Swift compiled to WebAssembly (JavaScriptKit); open-source toolchain `swift-6.4.3` plus its wasm Swift SDK (Xcode's can't target wasm); `./run` packages it and drives it under Node against the local Firewalk server | `README.md` |
| `ListLaziness` | Xcode project (macOS and iOS app): what SwiftUI's `List` reads from its collection versus which row bodies it evaluates, per step; `LazyRows`, lazy row handles over any collection; `./run.sh [--ios] [--lazy indices\|ids] [MODE…]`, `--checks` | `RESULTS.md` |
| `AsyncSequenceLaziness` | Standalone: what an `AsyncSequence` chain (`compactMap(\.property).first(where:)`) pulls from its source, over custom sequences, `AsyncStream`s, Combine's `.values`, and `FileHandle.bytes.lines`; what each source's producer is told when the consumer stops (`onTermination`, `onCancel`, cancellation, `yield`'s result); `.lazy`, which ends a source (`Sendable` iterators, `AsyncStream`, `AsyncThrowingStream`) when its iterator is released early (a cancelled `next()` in a `Task.immediate`); `swift run laziness` prints both tables | `RESULTS.md` |
| `NativeISO8601`, `*Benchmark` | Smaller benchmarks | READMEs |

**Standalone experiments** (for now, those the user asks for as such: `AsyncSequenceLaziness`) depend on nothing in
this repository: Xcode's toolchain and the SDK only, no Bytes or its support products (`BytesTesting`,
`BytesTestSupport`), no `Tools/toolchains.json` entry. Their tests are plain Swift Testing, with `.timeLimit` as the
hang detector where the shared rules say `.ownThreads`. The rules about the shared packages (Bytes first, Shared
designs, support products) don't apply to them; the rest (measure, no warnings, SwiftFormat, scratch, cleanup) do.

Benchmarks use [ordo-one/package-benchmark](https://github.com/ordo-one/package-benchmark) and are **a package of their own,
`PKG/Benchmarks`** (its own `Package.swift`, with the suites' sources, `.benchmarkBaselines/`, and `Thresholds/` beside it), so that nothing that uses or
tests PKG resolves or builds package-benchmark: a new package's too. (SocketStream, the comparisons, and the small `*Benchmark` packages still have theirs inside.)
What a suite uses of PKG is `public`; what no client should have goes behind a fixture in PKG (`BytesBenchmarkFixtures`).

## Ground rules

- **Measure, don't assume**: a baseline before and after every optimization claim, numbers in the project's
  `RESULTS.md` (`Tools/bench-table` makes the table).
- **Ask the system what the machine is** (`Tools/machine`; `--line` heads a section of results) before saying or writing
  anything about it: never from memory, an older record (many name another Mac), or a described `SystemResources`, which
  sets worker counts and nothing else.
- **Check the machine code, not just the timing**: "vectorized" means `Tools/loops` says `vector128` for the hot loop
  (and `Tools/counters --mode simd_fp_unit_instructions` shows SIMD work); "no allocations" means a zero-malloc
  threshold passes (`Tools/allocations` explains any that don't). Fewer instructions isn't the whole goal: hot code
  uses every instruction the CPU offers where one fits (`Tools/machine` lists what this
  Mac's has and lacks; every M series: CRC32, SHA-1/256/512/SHA-3, AES, PMULL, DotProd, FP16, RDM, LSE; from M2 on I8MM and BF16; none SVE, SME from M4 on): `crc32x`/PMULL folding,
  `aesd` with blocks in flight, `sha1*`, `tbl`/`tbx` lookups and gathers, `ld2`–`ld4`/`st2`–`st4` for channels,
  `udot` for byte sums, `ldp q` copies. Gate with `Tools/loops --require`, and say why a loop that stays scalar must.
- **Thresholds are gates**: work that breaks a threshold a previous correct version met (allocations, system calls,
  instructions, codegen and constant-time gates) isn't done. Fix the code. Raising a threshold isn't an acceptable
  change, except where the old value came from a bug or an incorrect implementation (say which, in `RESULTS.md`). Lower
  them after improvements; check them in every package a change reaches, its clients included (`Tools/check --only thresholds PKG…`).
- **Swift-native primitives**: every crypto primitive and compression method is Swift. C only exposes what Swift
  can't reach: one-instruction `static inline` wrappers (`pmull`, `aesd`, `sha1c`, `tbl`, `udot`, `eor3`, `crc32x`),
  empty `asm` statements (no instruction: they only order code or hide a value from the optimizer), and OS calls Swift's
  modules don't export. No algorithms, arithmetic chains, or fallbacks in C. "Swift compiles it
  worse" is a codegen problem to fix (Builtin, UInt128 carries, unrolling) or report, not a reason for C. Reference C
  libraries (zlib, brotli, zstd, xz, bzip2; unrar/7-Zip in scratch probes) only in tests, benchmarks, comparisons.
- **Bytes first, then new shared API, custom code last**: start from what the Bytes libraries already offer (readers
  and writers, `@BinaryRecord`, `BitFlag`, `ByteN(ascii:)`, `rethrowing(as:)`, BytesAsync's waits and loops, the
  "Shared designs" primitives below); when they lack something a second user could need, add it to Bytes (or the
  shared package its users reach) rather than to the client; write a custom helper only when it can't be reusable,
  and say why in a comment. `Writeups/Bytes-API-Review-2026-12-15.md` lists the known gaps.
- Don't touch project READMEs beyond what the user asks. Don't commit unless asked.
- **Access control follows usage, not API stability**: nothing here is stable. `public` for what another package or
  the app uses, `package` for the package's own targets, `internal` otherwise; reshape public API freely, no
  deprecated aliases. Find the real surface with the symbol graph and clients' sources (`LESSONS.md`, 2026-11-22).
- **No warnings** in sources, tests, or benchmarks with Xcode's toolchain (unless the warning is the experiment):
  `swift build --build-tests` after touching files (an incremental build doesn't repeat warnings for files it doesn't
  recompile). In tests, `#expect(throws:) { _ = try … }`.
- After renaming or moving public API, check the DocC links of the module (catalogs: Bytes, BytesCrypto,
  BytesCompression, BytesCompressionAsync): `swift build --target MODULE -Xswiftc -emit-symbol-graph -Xswiftc
  -emit-symbol-graph-dir -Xswiftc /abs/sg`, copy only `MODULE.symbols.json` and `MODULE@*.symbols.json` into their own
  directory (a dependency's graph makes docc see several main modules), then `xcrun docc convert
  Sources/MODULE/MODULE.docc --additional-symbol-graph-dir /abs/sg-MODULE --output-path /abs/out --analyze
  --diagnostics-file /abs/d.json`, and look for "doesn't exist" naming the module's own symbols (links into other
  modules, such as `BytesError` from BytesCompression, never resolve in one module's build; non-public symbols can't be
  linked from public docs: write them in code voice). Link reader/writer members on `GenericBytesReader`/`GenericBytesWriter`.
- **Swift style**: public API `@inlinable` (measure: it changes codegen), but generic code (its own generic
  parameters, or a member of a generic type or protocol extension) `@export(implementation)`, and internal stored
  properties inlinable code reads `@export(implementation)`, not `@usableFromInline` (same client code, no
  unspecialized copies or unused accessors linked: −8–20% `__text`; `LESSONS.md`, 2026-12-05), except inside an
  internal or `package` type, whose members keep `@inlinable`/`@usableFromInline` (6.5-dev compilers crash on them
  under `-enable-testing`, every debug build: swiftlang/swift#90225); `sending` over
  `@Sendable` where it fits, every `unsafe` expression with a comment saying why it's safe.
- New Xcode projects and targets: set `SWIFT_DEFAULT_ACTOR_ISOLATION` to `nonisolated` (templates say `MainActor`);
  Xcode 27 projects are JSON (`X.xcodeproj/project.xcproj`): check no target still says `MainActor`.
- Executables with options use swift-argument-parser (`@main struct …: ParsableCommand`, option enums
  `ExpressibleByArgument`), never hand-parsed `CommandLine.arguments`. Examples: `nunzip`, `socket-stream`. Benchmark
  executables are the exception, and `Bytes`' must not depend on it (its default trait would bring Foundation back to every client: BytesCommandLine reads theirs).
- **Adversarial review for plans and the biggest changes only**: a plan before implementing it; a new subsystem, a
  rewrite, new or reshaped public API, new concurrency or unsafe code, or a hot loop's restructuring. Smaller changes
  get one when the user asks. It runs in parallel (a separate read-only agent given the changed files and the reason,
  not your conclusions; probes in `~/Scratch/…noindex`) while you test and document. Confirm each finding with a
  probe, fix the real ones, say which you rejected and why. Fixes don't get another review unless large. A
  review-and-fix cycle the user asks for runs until a review comes back clean or the user ends it. (Reviews have found
  defects every test passed.)
- **SwiftFormat**: `swiftformat .` from the root (options and their reasons in `.swiftformat`) at the end of every
  change set, after tests pass; then only `swift build --build-tests` per package (and Unwrap's `mise run
  build`), no warnings. Never while another agent edits the tree. Agents format the files they changed before reporting. Known
  traps: `redundantParens` turns `!(unsafe f())` into unparseable `!unsafe f()` (write `unsafe !f()`); `redundantSelf`
  can drop a TCA26 `@FeatureEnvironment` `self.` (`// swiftformat:disable:next redundantSelf`);
  `docCommentsBeforeModifiers` breaks an enum's `case a, required` with a documented case after it. Bug reports:
  `~/Scratch/swiftformat-bugs.noindex/`. The `isEmpty` rule is off: write `isEmpty` yourself where it's cheaper than
  `count == 0` (a collection whose `count` walks or computes), and measure when unsure.
- **Edit/Write for file changes**, not `sed -i` or scripts; jq for JSON, yq for XML/YAML/TOML, no inline Python; never
  `rm -rf "$VAR"` without checking the variable. The Edit tool drops trailing whitespace from its strings (it glued
  `packagevar`, `structName`, `=try` in three batch edits): end replacements at a non-space character, and after a
  batch edit grep for the glued form. Chain destructive shell steps with `&&`, never `;`.
- **Test data isn't checked in**, only the scripts that make it: `Tools/test-data` downloads or generates `TestData/`
  sets from fixed seeds and times (archives: `archive-coverage`, `nativeaea-synthetic`, `nativezip-formats`). The
  Xcode archives in `~/Scratch` are for opt-in local runs only (`NATIVEAEA_ARCHIVE=… benchmark`,
  `NATIVEAEA_CONFORMANCE=1`); a test that needs one is skipped visibly (`.enabled(if:, "reason")`), never by
  returning early. New coverage goes into a generator, with the reference tool's manifest made at generation time.
  Writers of test data call `in_testdata PATH` (`Tools/lib/testdata.sh`) before every write or delete.
- **Files outside the repository live in `~/Scratch`**. Never read or write `~/Downloads`, `~/Desktop`, or
  `~/Documents`: a privacy prompt there hangs the program.
- **Delete only what your work created.** `~/Scratch` mixes the user's files (Xcode archives, bug reports) with
  agents' outputs; an agent once deleted the archives. Before any `rm` outside the session scratchpad, confirm the
  target is yours; when freeing space, list candidates and ask about the rest. The same holds for reverting: the tree
  carries everyone's uncommitted work, so never `git checkout`/`restore`/`stash` a file to undo yours (one agent wiped
  another's merged change that way); save a copy before experimenting and undo with Edit.
- **Where agents write**: `$TMPDIR`/`mktemp -d`/tests' `TemporaryDirectory` for files that live as long as a command;
  otherwise `~/Scratch/<work>.noindex` or `TestData/`. Never the workspace root. SwiftPM runs `swiftc` from the root,
  so pass absolute paths with `-Xswiftc`.
- Analysis tooling goes in `Tools/`, generalized (extend a Tool rather than add a project script); projects keep only
  their own experiment drivers.
- **Never hardcode a toolchain's path, bundle id, or an Xcode path**: name a `Tools/toolchains.json` entry in the
  package's `.swift-toolchain` and run through `Tools/toolchain`; use `xcode-select -p` and `xcrun` for Xcode.

### Attaching needs `get-task-allow`, and prompts need the user

Instruments' attaching templates, lldb, and `sample` need the target signed with `get-task-allow` (else xctrace's
"Failed to attach to target process"). The Tools that launch programs use `PROGRAM-debuggable`; do the same by hand:
`"$(Tools/debuggable PROGRAM)" ARGS`. With Developer Mode off, the first attach shows an authentication prompt (valid
10 hours) the user may not see: use timeouts, and when something hangs or fails to attach, **tell the user to look for
the prompt**. `sudo DevToolsSecurity -enable` is the user's call, never yours. Also the user's: `sudo` (powermetrics,
dtrace, `fs_usage`), starting Binary Ninja's MCP server, `gh` authentication. A program blocked at 0% CPU in `open`
of a protected folder, or on its first URLSession request to a new domain, is waiting on a prompt too.

## Start here

```sh
Tools/machine       # what this Mac is and whether it's quiet, from the system
Tools/doctor        # CPU, SIP, Xcode, toolchains, generators' dependencies, Homebrew and the Brewfile; exit 1 if anything required is missing
Tools/tests/run     # the Tools' own regression checks (or `run NAME…`; some attach: the prompt above)
Tools/test-data fetch   # TestData on a fresh clone
```

Tool conventions (`Tools/lib/common.sh`): `--help`; results on stdout, tab-separated where tabular (`column -t -s
$'\t'`); notes on stderr; exit 0 success, 1 a check failed, 2 bad usage or missing dependency. `TOOLCHAINS=<bundle
id>` switches every tool's toolchain. Bash and Perl only, plus jq/yq.

## The workflow

1. **Benchmark** and save a baseline, in `PKG/Benchmarks`: `swift package --disable-sandbox benchmark baseline update NAME
   --no-progress` (`--filter` for a subset); then `Tools/slim-baselines PKG`.
2. **Find the hot loop's machine code:** `Tools/loops --target PKG TARGET PATTERN`.
3. **Not vectorized? Ask the compiler why:** `Tools/remarks --target PKG TARGET --function PATTERN`.
4. **Something called that shouldn't be** (retain/release, `outlined destroy`, `swift_task_switch`, unspecialized
   generics): `Tools/calls`, then `Tools/sil-trace` for the pass that left it.
5. **Estimate** throughput with `Tools/mca` (a lower bound); **measure** with `Tools/counters`; time per function with
   `Tools/profile` or `Tools/sample-top`.
6. **Count runtime events** with `Tools/runtime-count`; explain allocations with `Tools/allocations`.
7. Re-benchmark, `Tools/bench-table PKG old new`, record in `RESULTS.md`.

## Tools

One line each; the reference is `Tools/README.md`.

| Tool | Use |
|---|---|
| `loops FILE\|--target PKG TARGET PATTERN [--require OPS] [--forbid OPS] [--forbid-operand RE]` | Natural and irreducible loops of matching functions with a verdict (`vector128`, `scalar`, `+lane-moves`, `+calls`); an assertion with `--require`/`--forbid` (ops are mnemonics or a verdict: `vector128`), `--forbid-operand '\[sp'` for spills. PATTERN is a regex on demangled names without parameter types: anchor it (`…:\)`) |
| `codegen-gates PKG [--filter RE]` | The package's `codegen-gates.tsv` (target, pattern, require, forbid, reason): every `loops` gate on a release build, ok/FAIL per row, exit 1 on any failure; a forbid-only row checks outer loops too; a require of `none` (no call matching the forbid), `nobranch` (no conditional branch whose mnemonic matches), or `shared` (a generic function not copied for the types that match) checks whole functions; `--dependencies`: every local package it uses too; `--program FILE`: the `shared` rows in a finished program. Releases run all of it (`mise run archive`, `release-cli build`) |
| `remarks` | Swift's own LLVM optimization remarks (vectorized or why not; `--passes sil-inliner`, `inline`, …) |
| `swiftc-target PKG TARGET -- ARGS` | A target's exact `swiftc` command plus yours: SIL, IR, assembly with real flags |
| `calls FILE\|--target … PATTERN [--callee REGEX] [--sum] [--branches \| --loads]` | Static call sites per caller and callee; exit 1 when nothing matches (that's the answer to "no `swift_retain`"); `--branches`: conditional branches and their direction, constant-time code's review list; `--loads`: loads whose address could depend on data (`table indexed`: a lookup table, the cache-timing leak counts can't see; gate with `--callee 'table indexed'`) |
| `ct-check --variant V… -- PROGRAM ARGS`, `ct-check --gates FILE -- PROGRAM '{op}' … '{}' … '{per}'` | Constant time by counts: a program's retired instructions per secret (`{}` in ARGS), minimum of repeats, against the noise; Bytes' `CryptoTiming` is the driver; `--gates` runs a list (`Bytes/ct-gates.tsv`: every secret-key operation), exit 1 on any difference |
| `SecretScan [--strict] [--addresses] [OPERATION…]` (Bytes: `swift run -c release SecretScan`) | What an operation leaves of its secrets in the process's memory, compiler's copies included; exit 1 for anything on the heap, with `--strict` on a dead stack too. A new operation on a secret gets a row; swurl's credentials have theirs in `mise run scan`, on the same search (`BytesSecretScan`) |
| `binary-size FILE [--dsym DSYM] [--by VIEW] [--copies PATTERN]` | What a program's bytes are: sections (a dead export table too), kinds of functions, modules, source functions with all their specializations and async parts, and what's inlined of each, from the dSYM; the answer to "why is it so big" |
| `sil-trace` | SIL instructions matching MATCH after every pass that changed them |
| `mca` | llvm-mca on the loop `loops` finds; a lower bound (Apple models derive from Cyclone) |
| `bn` | Binary Ninja's MCP server from the shell; `loop-il` prints loops' IL |
| `counters` | CPU Counters: bottlenecks, `simd_fp_unit_instructions` (run-time proof of vectorization); some modes record nothing on the M1 Max |
| `profile [--top-functions] [--calltree PCT] [--source RE] [--hangs]` | Time Profiler symbolicated from a dSYM, inlined frames included; xctrace 27.3 views: inclusive time, the call tree, cost-annotated source or disassembly (`--source-mode disassembly`), an app's hangs with `xctrace triage` |
| `frames [--source appkit\|signpost] [--max-hitches N] [--list] -- APP` | An app's frame timing from os_signposts (AppKit's update cycles, or the app's `Frame`/`FrameTiming` display-link events): frames, target interval, p50/p95/p99/max, frames over 1.5×/2× the target; exit 1 past `--max-hitches`. Screen locked: 60 Hz, no display link |
| `sample-top` | macOS `sample`, self samples per thread; attaches to a running process |
| `runtime-count` | LLDB breakpoints that count (`swift_task_switch`, `swift_allocObject`, `malloc`); `--who SYM=REG`; perturbs timing |
| `allocations [--history] [--live-only]` | Instruments' Allocations, live callers; `--history` for freed ones (malloc stack logging); `--live-only` records no freed events (long runs) |
| `tasks [--forest]` | Swift Concurrency template: real hops per task (moves, not executor checks: pair with `runtime-count`); `--forest`: the structured-task tree |
| `shape [--period MS] [--summary] -- PROGRAM` | Cores busy over a run, in user code and the kernel, a line a period: a program whose halves wait for each other has the same CPU time as one that overlaps them, and only this shows it. No attaching |
| `compare-runs [--rounds N] [--fresh DIR] NAME=COMMAND…` | Whole programs interleaved under `time -l`: wall, CPU, instructions, cycles, peak memory per process; `--fresh` empties a folder before each run (extractions); a driver against reference tools (`7zz`, `unrar`) |
| `syscalls [--summary] [--threads] [--callers N] [--call RE] -- PROGRAM` | System Trace (no sudo): every syscall by name with count, time, errors, per thread and by caller; the breakdown behind package-benchmark's `.syscalls` count; `--summary` reads xctrace's own summary (min/avg/max, faster on big recordings, no callers) |
| `bench-spread PKG TARGET FILTER` | How far a row's metrics move when nothing changed, over processes of their own: a smaller difference says nothing |
| `bench-rivals [--rounds N] [--raw DIR] PKG TARGET` | A package's rows beside their rivals': one process a row, rounds in rotated order, medians of cycles and time with the spread, and won, lost, or a tie |
| `bench-table PKG BASELINE…` | Baselines side by side, units normalized, four significant digits, changes from the exact values |
| `slim-baselines` | Shrinks saved baselines ~9x without changing what they report; run after every `baseline update` |
| `build-cli PACKAGE PRODUCT [--without LIBRARY]` | A command-line tool as it's released (`mise run build`): link-time optimization and what else makes it launch quickly, 7 to 10 M instructions less than a plain release build |
| `release-cli swurl\|swing\|swerf build\|notarize\|cask\|publish [--dry-run]` | Releases a command-line tool (`mise run release COMMAND` in its package): the checked, stripped program with its dSYM and zip, signed and notarized, a GitHub release, its cask in jshier/homebrew-tap; notarizing uploads to Apple and publishing is public: both the user's call |
| `debuggable PROGRAM` | Prints a `get-task-allow`-signed copy |
| `job start\|run\|wait\|stop\|status\|log NAME` | A long command that can be waited for reliably (`~/Scratch/jobs.noindex`); `stop` ends it and everything it started (benchmark runs when the user needs the machine) |
| `check [--quick] [--only tests,gates,thresholds,asan,tsan] [--workers N] [--jobs N] PACKAGE…\|--changed\|--since REV [--no-clients] [--list]` | Everything a change to a package has to pass, side by side (`--changed` finds the changed packages and every one that uses them, `--list` only says which): tests built without warnings, every test bundle at once, codegen gates, then thresholds for the rows that have one; a row of result and seconds each, exit 1 on any failure or a row that didn't run. `--only asan,tsan`, never unasked: the tests in `Tools/sanitizers.tsv` with the sanitizers, after a change to unsafe code, locks, or threads |
| `machine [--line\|--json]` | What this Mac is and its state now, read from the system: chip, cores by level, caches, CPU features it has and lacks, memory, macOS, Xcode, Swift, SIP, load, power, thermals, busiest processes. `--line` is the heading of a `RESULTS.md` section |
| `disk-space [--check GB]` | Free, available (with purgeable), and opportunistic space: use instead of `df` before large writes |
| `swift-syntax-prebuilt build\|status\|flags\|install` | swift-syntax once, in release mode, for macros: clean release builds take half as long. `swift build $(Tools/swift-syntax-prebuilt flags) …`; `build` again after an Xcode update; `install` sets Xcode's defaults for every project: the user's call |
| `untracked -- CMD` | Runs CMD as a launchd job, outside provenance tracking |
| `socket-ceiling` | The kernel's local-socket throughput: the ceiling for networking benchmarks |
| `cpu-probe`, `probe` | What a core can do (clock, instruction latency/throughput, widths, what stays in flight, mispredict penalty, memory) and what the kernel's calls cost (`probe sys`: files, sockets, kqueue, threads, loopback); `probe all` per Mac and after a macOS update, `summary` (headline figures) and `compare` across Macs (`Tools/probes/README.md`) |
| `toolchain` | Non-Xcode toolchains: list, install, register, run with one |
| `linux image\|swift\|shell\|cross\|exec\|sdk\|list\|prune` | Swift on Linux arm64 in Apple's `container`, swift.org's image for the compiler in use on the newest Ubuntu: `swift PKG build\|test\|run` in the full image, `cross` with the matching static Linux SDK on the Mac, `exec` a Linux program in the slim image; `list`/`prune` what Linux work leaves (images, builds, SDKs, containers) |
| `bulk-tests [--filter RE] [--all]` | Every archive `TestData` has a `tree.tsv` for, expanded and verified against its reference tool's tree, in release, side by side (about a minute; never part of `swift test`); `--all` adds the packages' `.bulk` suites |
| `fuzz [--time S \| --runs N] [--workers N] [--sanitize address\|thread\|none] TARGET…\|--all\|--list\|--replay FILE` | Our decoders, archives, JSON, PNG, protocol parsers, and network clients on changed inputs, in process and guided by coverage (package `Fuzzing`): traps, reads out of bounds, races, hangs, too much time or memory, and answers that differ from a second way of asking; a minute a target, findings made small and kept in `~/Scratch/fuzz.noindex`, exit 1 if there are any |
| `tree-manifest [--label NAME] DIR` | A tree as lines of kind, size, SHA-256 or link target, and path: what `tree.tsv` holds |
| `test-data`, `corpus` | `TestData/` sets (downloaded and pinned, or generated); the compression corpus in `~/Scratch/corpus.noindex` |

## Toolchains

Xcode's toolchain is the default. Others live in `~/Library/Developer/Toolchains`, selected with `TOOLCHAINS=<bundle
id>`, never on PATH. `Tools/toolchains.json` is the registry (`{"swiftly": SPEC}` or `{"url": TARBALL}` for PR builds,
which expire); a package names its entry in `.swift-toolchain` (SocketStream: `pr-91981`).

- swiftly is installed without shell integration: use it only to install and remove (`Tools/toolchain install NAME`),
  never `swiftly use` or `swiftly run`. PR builds are ~3 GB: ask first.
- `Tools/toolchain list` shows entries, users, unregistered toolchains, and broken links. The rolling `main` and
  `release-6.5` entries stay at the latest snapshot (`swiftly list-available main-snapshot`, `6.5.x-snapshot`: update
  the entry's spec, `install`, then `swiftly uninstall` the old one), except while bisecting; older toolchains are
  deleted unless a package pins them or the registry notes why they stay.
- Use: `eval "$(Tools/toolchain SocketStream env)"`, `Tools/toolchain SocketStream -- swift run …`, `Tools/toolchain
  SocketStream test`, `Tools/toolchain pr-91981 -- Tools/loops …`. Code needing the toolchain's runtime embeds
  `DYLD_LIBRARY_PATH` computed in Package.swift (see SocketStream's).
- Two LLVMs: Swift's own (in `swiftc`: what ships; ask with remarks, `-emit-ir`, `-S`, `-Xllvm`) and Homebrew's
  keg-only `llvm` (`llvm-mca`, `opt`, `llc`). Brew `opt` on Swift IR is an approximation: confirm with Swift's remarks.

## Rules the lessons keep teaching

The details and numbers are in `LESSONS.md`; these came up more than once.

- **Inlining**: `@inlinable` isn't inlined. Anything a hot function calls once per entry, initializers included, is
  `@inline(__always)`; when the SIL inliner declines that hint in a grown loop, `@inline(always)`. After growing a hot
  loop or adding API to its module, check its callees with `Tools/calls` (trivial getters, `SIMD.init`,
  `specialized SIMD`, `metadata`).
- **Hot state in locals**: an out-of-line `mutating` call, an `inout` struct, or an `inout` span keeps state in memory
  for the whole loop. Pass values to static functions, rebind spans to locals, keep rare paths out of line as static
  functions taking values.
- **Hidden allocations**: a `var` pointer assigned in branches and borrowed by a span is heap-boxed (use `let`s set on
  every path); `do { } catch` around typed throws boxes (write `do throws(E)`); nested functions capturing state are
  boxed; a closure literal in `addTask` is boxed for every task, so alike workers share one `ChildTaskBody` made before
  the loop. Check new hot code with `Tools/calls … --callee swift_allocObject`.
- **Allocations per item** (`LESSONS.md`, "Mallocs and system calls toward zero"): `Array` never reallocs, so reserve
  once from a known count or grow ×2, never an exact `reserveCapacity(count + n)` in a loop; `withUnsafeTemporaryAllocation`
  is on the stack only up to 1,024 bytes, an `InlineArray` only in a synchronous frame; work handed between threads
  carries no closure per item (values in a reused node); names stay bytes (ranges into the input) until shown; group by
  counting sort, not an array per group; walkers and decoders reuse buffers the caller or the walker owns; workers are
  sized by the work, not `min(workers, count)`.
- **Typed throws**: annotate closures' error type (`{ (x) throws(BytesError) in … }`), and never pass a `throws(E)`
  closure to an untyped `rethrows` API (wrong error, silently; swiftlang/swift#90291): use Bytes' span helpers. A
  `throws(E)` protocol requirement isn't devirtualized, even on a concrete type: hot requirements return their
  failure (`IntegerEncoding.decode`), and new protocols' callers get a `Tools/loops` check for `blr`.
- **No lazy globals in measured or hot loops** (each read checks `swift_once`); literal `static let`s are static. A
  table that becomes a constant can be rematerialized per iteration: measure after removing a lazy global.
- **SIMD on Swift 6.4**: scalar-operand comparisons, `pointwiseMin`/`Max`, and array-literal vectors compile badly;
  splat scalars, use `ByteLanes`, write constants as `Byte16` literals. Count micro-ops per pipe (`tbl`/`tbx` cost one
  per table register) rather than instructions.
- **Instructions aren't cycles** for latency- and misprediction-bound loops (range coders, parsers, Huffman): judge by
  the rows' `Cycles` (every row that times something has them since 2026-12-27) or `Tools/counters`, not instruction counts alone. On one core and in the caches cycles repeat within
  0.1–1.5%, on a busy machine too, where times move up to 5%; to memory, across tasks, or on several cores they don't (`Tools/bench-spread` says how far a row moves by itself). Gates stay on instructions and allocations.
- **Comparing variants in one binary**: look for LLVM's `merged` functions, and give each variant its own
  `@inline(never)` function over a shared `@inline(__always)` body.
- **Tests that catch what others missed**: input ending exactly where a wide-load field ends; trickled input a byte at
  a time with a time limit (quadratic re-scans); truncated input at every cut; short streams after long ones (resets);
  varied filler bytes around matches; every lane count and capacity in sweeps; a differential against the previous
  code or another implementation. Break a fix once to see its test fail.
- **Hostile sizes**: bound every size where it's parsed and saturate sums; believe a header's size only as far as the
  input can expand; reserve from claims with a cap.
- **Compare with the real tool, item by item** (manifests of every attribute) before believing what it reportedly
  does; find its rules from every file, in its units.
- **File systems**: measure archives cold as well as warm (a fresh `cp -c` clone is cold: a benchmark that rereads one file never sees
  the disk). APFS creation and links peak at a cluster's performance cores (6 on the M3 Ultra) with nothing
  else running, 5 lanes beside decoders; keep CPU work outside the file-system limiter. Parallel file system work
  claims spread items, not neighbours (they share files and folders). A nearly full
  volume inflates kernel-heavy rows (`Tools/disk-space`); benchmark output goes in a `*.noindex` directory.
- Swift's `&>>` binds tighter than `&*`: parenthesize. Foundation's file APIs decompose names; compare paths by `utf8`.

## Shared designs

Every codec and archive format has the same shape, so the archive layer, the CLIs, and Unwrap take a new one
without special cases. The decisions and their reasons: `BytesCompression/ARCHITECTURE.md` ("Decoder shape") and
`NativeArchives/ARCHITECTURE.md` ("The shared extractor shape").

- **Decoders share one shape**: limits at `init` (`maximumWindowSize`/`maximumDictionarySize`; a negative one is a
  `precondition`; exceeding one throws `.limitExceeded` before allocating); per-stream parameters in `reset(…)`, whose
  `reset()` repeats the last and allocates nothing; `decompress(_:into:) -> TransformProgress` (never a byte count
  returned as `Int`) and `ByteTransform` + `ResettableByteTransform`. A call given input or room makes progress unless
  it returns `.needsInput` with fewer than `maximumUnitByteCount` bytes unconsumed (drivers keep no stall counters).
  The input's end comes as `.finish` (then `.finished`, `.needsOutput`, or `.insufficientData`, never `.needsInput`);
  formats that end themselves (RAR5, raw LZMA2) return `.finished` without it. A size the container states is exact:
  past it `.mismatch`, never `.limitExceeded`; a size hint only sizes memory. Where a decoder has `releaseMemory()`,
  decoding throws `.invalidValue` until the next reset with parameters. Decoders owning memory are `~Copyable` and
  `@unchecked Sendable`. `BytesError` cases as their docs define them, `- Throws:` on every public call, public
  decoders in the DocC catalog. Containers reach decoders through `Decompressor`/`DecompressionFormat` and
  `ContainerFormats.swift`'s mappings, never a decoder's internals. Entry-point changes are checked by instruction
  counts; hot loops don't change for the shape.
- **Extractors share one shape**: options embed `disk: ExtractionSettings` (writers, progress, duplicates,
  `stopsOnFirstFailure`, timings) rather than copying its fields; the driver sets `fileSystemWidth =
  min(disk.fileSystemWidth, writers)` and runs through Disk's `Extraction.run(…mappingDisk:)`, with failures made the
  format's by `EntryError.flattened(_:)` and totals from `ExpectedWork`. The caller describes the machine and the
  format chooses: options that choose decoders or memory have `init(resources: SystemResources = .current)` (cores by
  level, memory, the disk's rate once seen), and counts and budgets come from it where the format and the output are
  known (`decoders(decodingAt:into:)`, `memoryBudget`), never from `activeProcessorCount`; what's set by hand wins.
  Progress is Disk's `ExtractionProgress` (polled atomic counters), never Foundation's `Progress`. Format-specific
  options sit beside `disk`, not in it.
  NativeArchives reaches each format through its `package` `ArchiveReading` adapter (one `*Reading.swift` per
  format; `Archive.reading` is the only switch over `Archive.Reader`), whose `ArchiveOptions.disk` wins over the
  format's own; summaries come from `ArchiveSummary.init(report:failures:)`. A new format adds an adapter and a
  `Reader` case, says what shows its end when it's cut into parts (`Archive.setProblems`, a row in `DamagedSetTests`), and
  then the CLIs and Unwrap need nothing of their own.
- **Shared primitives, not copies**: tasks that wait for each other do it by BytesWaiting's `wait(in:_:)` and `WaiterQueue` (BytesAsync re-exports them), resumed outside the lock; worker loops are BytesAsync's `forEachClaimed` (it keeps claiming after
  cancellation, which is what wakes waiting writers), verifying items that stand alone `checkEach`, how many tasks a large item gets beside the others `DecodingShares` (with BytesCompressionAsync's `MappedBlockStage` and `ParallelStreamSource.makeShare` for a large member of a mapped container; check that tests see it when a split is given up), buffers `AsyncSegmentBufferPool`, decoder memory
  `AsyncOrderedByteBudget`/`AsyncByteBudget` (every early return passes its ticket), planning beside the workers
  `withBackgroundWork`, a task that goes deep in large async frames `reserveTaskStack()` first, per-writer state Disk's `WriterLocal`, a mapped archive's read-ahead
  `MappedFile.ReadAhead`/`readAhead(at:within:)` (every reader of a mapping; `readsWhole` when all entries are read), test lifetimes `DiskTesting`'s `.diskLifetimes`. Headers parse on Bytes' cursors and
  `IntegerEncoding`s; errors map with `rethrowing(as:)` (closure form: a method reference captures a stale `self`);
  Windows FILETIMEs with `Timestamp(windowsFileTime:)`; test builders with `append(_:as:)`. A payload compressed on its own (stored, whole, or overlapped with its writing) is Disk's `PayloadPump`; a stream of files
  decoded by one worker and written by others BytesAsync's `SolidStreamTable` with Disk's `FileOutput.write(_:of:checking:)`;
  one large file whose parts are decoded in no order BytesCompressionAsync's `UnorderedStreamSource` with `FileOutput.takesAnyOrder()`, in pieces of 8 MiB at their multiples (smaller ones are left for `close`);
  a Windows program's overlay and resources Disk's `PortableExecutable`; x86 call filters `X86Calls`; what's wrong with an
  archive itself, not with an entry, `ArchiveReading.problems`; a file cut into parts Disk's `MappedParts` (readers of
  mappings) or `InputFile(parts:)` (readers at offsets), its parts' names `NumberedParts`, opened through NativeArchives'
  `ArchiveSource`, grouped by `ArchiveVolumeSet`, and what's wrong with it said by `SetReading`; names in a
  Windows code page `CodePage932` (with `Evidence`, deciding over a whole archive), `CodePage1252`, `CodePage437`, others and all Unicode normalization and case folding of names Disk's `UnicodeForms` (**no library that the
  tools link imports Foundation or CoreFoundation**: either costs every launch 12 M instructions; `URL` and `Data` go into a `…Foundation` module beside it). Slack-refilled bit reading
  is Bytes' `BitRegister<MostSignificantFirst|LeastSignificantFirst>`, canonical Huffman codes with lenient lengths
  `HuffmanTable.CanonicalCode` (`.firstPlace` or `.invalid` for codes past the used symbols, as the reference tool
  does), with literal pairs `PairedCodeTable` (RAR's, LHA's, LZX's); CRCs of 64 bytes and up fold with Bytes' `CRCFold`;
  secrets are cleared with BytesCrypto's `secureZero`, and kept in what clears itself: `SecretBytes` (any length, shared), `SecretBox` (a value, shared),
  `SecretCell` (a value in place in a `~Copyable` owner, which then has no `deinit`); an operation on a private key or password ends with `erasingDeadStack`, checked with Bytes'
  `SecretScan`; a hash chosen at run time is its `HashAlgorithm`, a certificate's key its
  `VerificationKey`; buffers that several users need in turn are lent by their one owner with Bytes' `SpareBuffers`
  (what's lent out may be missing: whoever fills a buffer makes room first), coders of WebSocket messages with `WebSocketDeflateCoders`, and a connection that's idle gives back the rest with
  its `releaseMemory()`; state that only a phase needs goes into a `HeapBlock` that's released with it; whole files read, replaced, or listed on the calling thread Bytes' `FileBytes` (`FileIO.Version`: whether one is still the file it was), whose `FileIO.openStandardDescriptors()` is a tool's first line (started with one closed, it would write what it has to say into what it opens first); what an `errno` says `String(systemError:)`; how much memory a buffer really has `ByteBuffer.heldByteCount`; sockets and pipes opened by `Descriptors` (never `socket` or `accept` by hand: a started program would get them), a socket's options `SocketOptions` (never `setsockopt` by hand), this machine's addresses `NetworkInterfaces`, tasks that run on a loop's own thread `LoopJobs` (behind `SocketReadiness.executor`, `AsyncClient.executor`, and `AsyncWebTransport.executor`),
  DSCP names `DifferentiatedServices` (BytesSockets); numbers and times as C reads and writes them `CNumber` and `CTime` (BytesCommandLine); a typed password BytesTerminal's `PasswordPrompt`; a program run by a test BytesTestSupport's `Program`; decimal, hexadecimal, and
  case-ignoring ASCII and `IPAddress` Bytes'; percent-encoding and host trimming HTTPBytes' `HTTPPercentEncoding` and `HTTPHost`;
  keys and checksums BytesCrypto's (BLAKE2 keyed, `AES.CBCDecryptor`, `PBKDF2.Chain`). A second copy of any of
  these is a review finding; a new primitive goes where its second user can reach it.
- **Same answers across formats**: verification throws `.cancelled` when cancelled before every item was checked
  (never partial results that look clean); results, failures, and skipped entries are structs, not tuples; an
  unsupported method's error carries the method first, then the entry's name; an unsupported version is typed, and
  the archive layer reports it as unsupported, not damaged; `limitExceeded` reads "needs more memory to decompress than
  allowed", never "corrupt"; names and owners stay raw bytes until shown. Give exactly what a checksum covers: a reader
  never vouches for bytes it doesn't hand back (`NativeRar/RESULTS.md`, "Overrun").
- **Regexes**: avoid them in libraries (byte scans are cheaper and exact); where one is needed, build it once in a
  `static let`, since Swift doesn't cache compiled regexes.

## Tests

- **Two sets**: `swift test` (debug) is the fast set; `BULK_TESTS=1 swift test -c release` adds the bulk sweeps
  (`--filter BulkTests` for only those). Large inputs, corpora, and every size/capacity go in a `@Suite(.bulk) struct
  XxxBulkTests` sharing a static helper with the fast test; the fast form keeps every edge case.
- **Whole archives are expanded in `Tools/bulk-tests` only** (NativeArchives' `ArchiveBulkTests`, a target the manifest declares when `BULK_TESTS`
  is set): a new format's generator writes a `tree.tsv` beside its archives (`Tools/tree-manifest`), and nothing else is needed.
- **Tests import modules plainly**: no `@testable`, no `@_spi`, no `-enable-testing`. What a test needs is `package`
  (or `public`, by the access rule above).
- **BytesCrypto changes run the portable builds' suites too** (`swift test --traits Portable --scratch-path
  .build-portable` and `--disable-default-traits --scratch-path .build-portable-no-c`): the fallback code (bitsliced
  AES, the Swift P-256 product, portable SHA) is the only code there, and the default build tests only its block
  functions.
- **Small groups first, the whole suite last**: `swift build --build-tests`, then `swift test --skip-build --filter
  'Suite/'` (several `--filter`s work) plus clients' suites; the full set once at the end.
- **Shared helpers are Bytes' support products**, not copies: `BytesTestSupport` (`SplitMix64`, `SampleBytes`, `LoopbackServer`,
  `TestData.file`, `TemporaryDirectory`, `ExternalTool.run`), `BytesTesting` (`.bulk`), `BytesReferenceCodecs`, Disk's
  `DiskTestSupport` (`readTree` with `readdir`, `TreeParts`, xattrs/ACLs/`decmpfs`; `com.apple.provenance` ignored by
  default).
- **Expectations about files are the disk's, not the platform's**: DiskTestSupport's `TestDisk.current` (`kept`,
  `spelling(_:of:)`, `has`), `.needs(…)` only where nothing is left to check; Disk's suite passes on Linux too
  (`Tools/linux swift Disk test`).
- **A test removes what it writes**, when it fails too: `defer { directory.remove() }` on the line after `try TemporaryDirectory()`; a fixture that several tests read is a
  `TemporaryDirectory.fixture { … }` (removed at exit); a suite that owns its directory is a class that removes it in `deinit`. Never `FileManager`'s temporary directory by hand. `Tools/check` gives every bundle
  an empty directory and fails for what's left in it.
- Every suite that touches Disk carries `.diskLifetimes`: close what a test opens at the end of its use.
- **Tests run as fast as they can, with no real-time delays**: no sleeps, wall-clock deadlines, or "wait a bit and
  check" in the regular sets. Wait on the signals the code gives (hooks, gates, continuations), or inject a clock and
  advance it; where a wait has no signal, add a `package` hook (Disk's `onJobWait`, the block decoders' `observer`), and
  make test-side waits honour cancellation. A test that truly needs real time is opt-in (its own trait or environment flag, like `.bulk`) and not part
  of `swift test`. Time limits are hang detectors only (a generous `.ownThreads(timeLimit:)` on async tests of
  concurrent code; `.timeLimit` is fine on synchronous bodies).
- **Time-limited tests that suspend run on threads of their own**: new async tests of concurrent code, and any
  `.timeLimit` test that fails only in a full run, take `.ownThreads(timeLimit:)` (BytesTesting), and
  `Task(executorPreference: OwnThreads.executor)` for unstructured tasks. A full run's synchronous tests fill the
  cooperative pool for minutes, and `.timeLimit` and wall-clock watchdogs count a suspended test's wait behind them (a
  synchronous body keeps its thread). `OwnThreads.sleep(for:)` exists for opt-in timed tests, not the regular sets
  (`LESSONS.md`, 2026-12-11).
- **No `.serialized`, no global actors, no process-wide state** in tests (umask, working directory, environment):
  per-test temporary directories, port 0, immutable `static let` fixtures.
- In debug, helpers can cost more than the code tested: decode into uninitialized room, build fixtures once.

## Benchmarks

- Run `swift package --disable-sandbox benchmark [--filter REGEX]` in `PKG/Benchmarks`, or `PKG/bench` where there is one (Bytes, BytesCompression,
  Disk), from anywhere (the filter matches the whole name: `'.*Bytes.*'`; a filter matching nothing still prints "Updated baseline"). Save with `baseline update NAME`, named after the work
  (`ab-old-*`/`ab-new-*` are tracked and get overwritten); check `git status` for modified `results.json`; slim with
  `Tools/slim-baselines PKG` before committing. Compare with `Tools/bench-table`.
- Bytes has three builds by trait (`Bytes/bench optimized|portable|portable-no-c`); BytesCompression mirrors them.
- **A benchmark runs at most 5 seconds** (`maxDuration` ≤ `.seconds(5)`, fixture setup included in what you expect to
  wait), unless what it tests is inherently long, such as a single large file's expansion, **and one run is enough.** The `benchmarks` closure only registers (it runs in
  every process start): fixtures are made lazily in `setup:` (the `Lazy`/`register` pattern in
  `BytesCompression/Benchmarks/CompressionBenchmarks/Fixtures.swift`), results checked there. No data-derived names.
  Check registration with `time .build/release/TARGET --filter NOTHING`.
- **The limit is enforced**: a suite's `benchmarks` closure ends with `BenchmarkLimit.enforce()` (the `BytesBenchmarking` package), which stops and names any
  benchmark still running 5 s after its setup began, and refuses a `maxDuration` over 3 s. An inherently long one is named there with its own limit
  (`enforce(inherentlyLong: ["Expand the 4 GB archive": 20])`). `BENCHMARK_NO_LIMIT=1` turns it off to profile one.
- **Only the work inside `for _ in benchmark.scaledIterations`**: no clocks, fixture lookups, result checks, or lazy
  globals. Throughput from `.throughput` times work per iteration (SocketStream's transfers are the exception).
- Iterations by the work: ~100 or 0.5–1 s up to a millisecond, 20 for 5–50 ms, 1–3 for archives and transfers. Don't
  change `scalingFactor` on an existing benchmark.
- **Compare times only within one interleaved run** (old and new built side by side, alternated): times drift 5–10%
  between runs. Instruction counts don't drift, but compare them only between rows measured with the same metrics.
  File-system rows vary 20–40%; counts under ~100 K instructions ±10% between processes.
- Every plugin invocation rebuilds (~25 s, swift-syntax 2.5–3 min after a change): batch filters, run `benchmark list`
  first, and don't edit a package (or its dependencies) until a queued run's first table prints.
- **Expansions have allocation limits for one task and for several, apart** (`MeasuredCores`, BytesBenchmarking's `BytesBenchmarkCores`): `NAME-serial` describes one core, and its limit is the code's own cost, the same on every Mac;
  `NAME-8P2E` describes 8P+2E everywhere; `NAME` is this Mac's, **its limit relative to the machine's width**: that of 10 cores, and so much more for each core beyond (`tolerance(_:perCore:)`). More tasks allocating more isn't a
  regression; `-serial` over its limit is. A new row of something that decodes in parallel gets all three (`Tools/README.md`, Benchmarks).
- Include odd sizes (remainder paths). Thresholds' names have no spaces (package-benchmark#373). The malloc
  interposer costs ~10% and traps on thread exit: count mallocs in single-threaded benchmarks, time separately.

### Parallel agents

- **Budget wall time and tokens**: every agent gets a time box in its prompt ("report within N minutes: what's done,
  what's measured, what's left") and a narrow scope. Size the box from the scope: items with minutes each, build, test,
  and report included (typically 15–30 minutes); cut or split scope rather than grant a long box. Don't start an agent whose work depends on another's unfinished
  work: sequence it after the blocking work lands. Keep the machine below overload, by its
  cores (`Tools/machine`): at most 2–3 build- or test-heavy agents at once, `swift build -j` and test workers for each a third of the performance cores
  or 4, whichever is more (8 on an M3 Ultra, 4 on an M1 Max), one heavy job per agent at a time, never benchmarks alongside tests; check `uptime`
  before launching more.
- Timings aren't trustworthy while other agents build: judge by instruction and allocation counts and codegen; time on
  an idle machine afterwards. No shared benchmark locks or waiting for quiet, except for a final timing the user asks
  for.
- Each agent gets its own packages to edit and its own scratch directory; a shared dependency (Bytes) stays read-only
  (propose new API, prototyped in the consumer). A COW clone (`cp -cR`, without `.build`s) lets two agents change one
  package.
- **How to wait**: (1) don't: run with the Bash tool's background mode and let the harness notify you; (2) when a step
  needs the result, `Tools/job start NAME -- …` then `Tools/job wait NAME --timeout S`; (3) other agents' work: their
  task notification. Never poll with `pgrep -f` loops (they match themselves), `grep` on logs (NUL bytes; `baseline
  update` prints no results table), or `while kill -0` loops. When an agent finishes, check `ps -eo
  pid,ppid,etime,command` for shells it left and stop them.

## macOS and Homebrew tools

`xcrun objdump` (`-d --no-show-raw-insn --symbolize-operands`, `-r`) is the workhorse; `otool -tV` resolves stubs;
`nm --defined-only` with `xcrun swift-demangle --simplified`; `dsymutil` for symbolication. DTrace, `fs_usage`,
`powermetrics` need sudo: avoid. xctrace details (27.3's `toc`, `show`, `triage`: call trees, summaries, annotated source,
object graphs as text, Markdown, or JSON) and Binary Ninja's MCP server (complementary to the scripts: CFGs, IL,
cross-references; close what you open) are in `Tools/README.md`. Sampling recordings (Time Profiler, CPU Counters, System
Trace, Swift Concurrency) can't overlap, even across agents: the second records nothing ("could not lock kperf"), and
`profile`, `counters`, `tasks`, `syscalls` exit 2 saying so: retry.

macOS userland is BSD: no `gawk`, GNU `sed`, `timeout` (`gtimeout` from coreutils), or `%N` in `date`. Prefer Perl for
anything non-trivial. The `Brewfile` lists what the Tools use (`Tools/doctor` checks it; installing is the user's
call); lint Tools scripts with `shellcheck`. Script gotchas:

- The Bash tool runs zsh: quote `======`, unmatched globs are errors, `$flags` isn't word-split (`${=flags}`), and
  `status`, `path`, and `log` are special (name them `rc`, `file`; use `/usr/bin/log`). Scripts use a `#!/bin/bash`
  (3.2) or `#!/bin/zsh` shebang.
- Bash reads `$var–` (non-ASCII after a name) as part of the name: `${var}`. Functions in `$(…)` don't inherit `set -e`.
- `cat -vet`, not `cat -A`; `plutil` key paths split on `.` (escape them), `-replace` won't create a key (`-insert`).
- Strip ANSI codes from Xcode-style build logs before grepping; read `mise run build`'s exit line before using its
  product.

## Compiler bug reports

Search first (`gh search issues --repo swiftlang/swift "…"`, `gh search prs`, the forums; space out queries). Source:
a sparse, shallow clone of swiftlang/swift or `raw.githubusercontent.com`. Reports follow `~/Scratch/swift-bugs/`'s
format (summary, minimal reproducer with `repro.sh` and expected output, analysis down to the pass, workarounds,
timing); `Tools/sil-trace` finds the pass, `-Xllvm -sil-disable-pass` confirms it.

## Cleanup

- Your scratch goes in the session scratchpad; no `*.opt.yaml`, `.ll`, `.sil`, or `.o` files in the workspace root.
- `PROGRAM-debuggable` copies live in `.build`; compiled helpers in `~/Scratch/tools-cache.noindex` can be deleted any
  time.
- Kill background processes you started (`xctrace`, drivers, servers); close Binary Ninja tabs and browser tabs you
  opened.
- Linux work: `Tools/linux list` shows what it left (swift.org images, leftover containers, `.build-linux`
  directories, static Linux SDKs, the cache volume) as current or stale; `Tools/linux prune` removes the stale ones
  (`--dry-run` first; `--all` is a full reset, the user's call). Stop containers you started (`container stop ID`);
  `Tools/doctor` notes stale items and running containers.
