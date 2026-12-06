# Bytes and BytesCompression: new baselines, review, fixes, `@export` (plan, 2026-12-05)

The request: update every package's dependencies to their latest versions; take new baselines on this machine (M3
Ultra) for Bytes and BytesCompression, and the comparison suites (the compression and HTTP references have new
versions); review the libraries adversarially for performance, correctness, and concurrency; fix the bugs and implement
the top performance improvements; benchmark again. Explore Swift's `@export(implementation)` and `@export(interface)`
as alternatives to, or alongside, `@inlinable` and `@usableFromInline`. Also review the performance tools and MCP
connections. The repository's order of priorities holds: no (or minimal) allocations and system calls, maximum
vectorization, minimal instructions, then saturating the CPU.

## What's there (surveyed 2026-12-05)

- **Machine**: M3 Ultra (`Mac15,14`, 24 P + 8 E), macOS 27.2.1, Xcode 27.3, Swift 6.4.4 (`swiftlang-6.4.4.3.6`).
  `Tools/doctor`: all required tools present, the Brewfile installed, Developer Mode on (attaching doesn't prompt),
  Binary Ninja's MCP server listening. Two broken `swift-latest.xctoolchain` links and an unregistered 6.0.3 toolchain:
  not this work's (report, don't remove).
- **Code**: Bytes 14.8 K lines, BytesCrypto 15.6 K, BytesAsync 1.6 K, BytesBase64 1.2 K; BytesCompression 32.5 K,
  BytesCompressionAsync 3.2 K. 1,057 `@inlinable`, 267 `@usableFromInline`, no `@export` or `@_alwaysEmitIntoClient`.
- **Suites**: `BytesBenchmarks` and `Base64Benchmarks` (Bytes; full run about 1.2 min plus build), `CompressionBenchmarks`
  (BytesCompression, about 5.5 min; it holds the comparison rows against zlib, libdeflate, Google's Brotli, libzstd,
  liblzma, libbzip2, Apple's Compression, and BytesCrypto's rows against CryptoKit), `HTTPBytesBenchmarks` (against
  swift-nio-http2's NIOHPACK, swift-http-types, swift-http-structured-headers, llhttp, picohttpparser, ls-hpack,
  ls-qpack), `CryptoComparisonBenchmarks` (BoringSSL, swift-crypto, CryptoKit, Security, CommonCrypto),
  `ComparisonBenchmarks` (Bytes against swift-binary-parsing). Portable builds: `./bench portable|portable-no-c` in
  Bytes and BytesCompression (the `portable-subset.txt` rows).
- **Last baselines on this machine**: `m3-final` (2026-11-20) in both Bytes and BytesCompression (also `m3-1120`,
  `m3-api`, `m3-enc`, `m3-time` in BytesCompression); everything since is M1 Max or loaded runs. HTTPBytes has no M3
  baseline at all (its RESULTS.md is M1 Max throughout, `final-1` included); CryptoComparison's are M1 Max. Against M1
  Max baselines only instruction counts compare.
- **Load**: the user runs other Claude sessions (load 2–3 at idle); no run here is on a quiet machine unless the user
  pauses them. Each suite's `uptime` is recorded with its numbers; claims rest on instruction counts, and the final
  timing comparison is the one place to ask the user for a pause.
- **Dependencies with newer versions**: benchmark 1.38.1/1.39.1 → 1.40.0; swift-nio 2.105.0 → 2.105.3; swift-nio-http2
  1.46.0 → 1.46.1; swift-system 1.8.1 → 1.9.0 in two packages; swift-syntax 603.0.2 → 604.0.0 (a new major, matching
  Swift 6.4; Bytes requires `from: "603.0.0"`, which stops at 604; swift-macro-testing allows `..<605`). The C
  references pinned in `Tools/test-data`: llhttp release v9.4.4 → v9.5.0; ls-hpack's pin (`1e86be7`, 2026-10-29) is
  nine commits past v2.3.5 and one behind master (`604c00f`, 2026-11-28: custom allocators); ls-qpack (v2.7.1) and
  picohttpparser (`dd573d8`) are at their heads. `llhttp-cases` is made from the separately pinned `llhttp-tests`
  set (`85c5d42`), which moves to the v9.5.0 tag too.
- **The compression references were already upgraded** (these are the user's "updates to the compression
  libraries"): Homebrew's install receipts say libdeflate 1.27 on 2026-12-01 (RESULTS: 1.26), xz 5.8.5 on 2026-12-04
  (5.8.4), zstd 1.6.0 and brotli 1.2.1 on 2026-11-29; `brew outdated` lists none of them. The old kegs are gone, so
  their effect is read from the C reference rows (which don't depend on Bytes' code) against `m3-final`. zlib and
  libbzip2 are the SDK's (Homebrew's keg-only zlib 1.4 isn't used; switching the zlib reference would be the user's
  call, and isn't part of this plan).
- **`@export`, probed** (`swiftc -O`, Swift 6.4.4, scratchpad `export/`):
  - `@export(implementation)` is `@_alwaysEmitIntoClient`: the body goes into the module's interface, no symbol is
    emitted, and it has `@inlinable`'s restrictions (the diagnostic names `@_alwaysEmitIntoClient`).
  - `@export(interface)` emits the symbol only: the body never reaches clients (never inlined across modules).
  - Neither combines with `@inlinable`, and `@export(implementation)` doesn't combine with `@usableFromInline` ("cannot
    be used with"): they're alternatives per declaration, combined within an API (an `@inlinable` function calling
    `@export` helpers).
  - An **internal** `@export(implementation)` function or computed property is callable from `@inlinable` code
    without `@usableFromInline`, appears in the interface, and emits no symbol (only a property descriptor for a
    property).
  - On an internal **stored property** it's accepted too (the plan review's probe): usable from `@inlinable` code with
    no getter, setter, or modify symbols, where `@usableFromInline` emits all three. On a **type** it's accepted
    silently and does nothing (the type stays "internal and cannot be referenced"): a trap.
  - What it would replace here: of the 267 `@usableFromInline`, about 175 are stored properties and about 40 types;
    there are no `@inlinable @usableFromInline` pairs (Swift 6.4 warns the second "has no effect"). BytesBase64's 12
    are `@usableFromInline @inline(never)` entry points (an `@export(interface)` question); BytesAsync (54) and
    BytesCompressionAsync (55) carry the most stored-property ones. BytesCompression has only 9 `@inlinable`.
  - These hold under WMO; compiled file by file (`-O` without `-wmo`), the library does emit symbols for
    `@export(implementation)` functions. Size is measured on linked products (benchmark executables, Nunarchiver), not
    with `nm -gU` on an object.
  - SwiftPM's release builds pass `-enable-default-cmo`: small non-generic internal functions are already serialized
    for clients, so `@inlinable`'s effect (and `@export`'s) is to be measured, not assumed.

## Phases

### 0. Before anything changes: the HTTP references as they are

`HTTPBytesBenchmarks` as it stands → `m3u-1205-predeps` (the first M3 baseline of the suite), so the HTTP libraries'
updates (llhttp, swift-nio, swift-nio-http2) can be told apart from the rest. The compression references can't get
this (already upgraded): their C rows are read against `m3-final`. `benchmark thresholds check` on each suite records
the threshold failures that exist before this work.

### 1. Dependencies

- **Scope**: Bytes' client graph (Bytes, BytesCompression, HTTPBytes and its Benchmarks, Disk, NativeZipArchive,
  NativeAEA, Native7z, NativeMacEncodings, NativeArchives, MQTT, SocketStream, `Tools/probes/BytesProbe`) and the
  comparison packages (CryptoComparison, BinaryParsingComparison): `swift package update`, build, fast tests. The
  unrelated experiments with their own `Package.resolved` (about a dozen) are listed in the report, not updated.
- **Nunarchiver isn't updated**: its pins live in the xcodeproj (with the user's uncommitted changes), and TCA26 tracks
  a private repository's `main` (an unreviewed beta). It's only rebuilt against the changed local packages (`mise run
  build`); updating its pins is offered to the user.
- **Requirements**: Bytes' swift-syntax becomes `"603.0.0"..<"605.0.0"` (as TCA26, swift-case-paths, and
  swift-macro-testing write it), so 604 resolves without forcing it on every graph. benchmark's `from: "1.38.1"`
  already admits 1.40.0: unchanged.
- **The C references**: llhttp to release v9.5.0 and `llhttp-tests` to tag v9.5.0 (`f2bab8c`); ls-hpack to master's
  `604c00f` if its one commit (custom allocators) doesn't change the decoder's hot path or API used here (read the
  diff first) (`Tools/test-data`: URL, SHA-256, file name); fetch, regenerate the sets made from them (`llhttp-cases`,
  `cursed-http-cases`, `h2o-http1-corpus`), and run HTTPBytes' differential tests, including the bulk
  `H2OCorpusBulkTests` (`BULK_TESTS=1 swift test -c release`); a verdict that changed is examined, not accepted.
- Bytes' macro tests against swift-syntax 604, and a look at the macros' expansions (they generate record hot
  paths). Only 603.0.2 has a prebuilt swift-syntax here: the bump may turn the macro build into a source build
  (2.5–3 minutes per scratch path); measured once, and if it's a standing cost on every benchmark build, reported.
  No warnings anywhere.

### 2. Baselines (before any code change)

With no agents of this session building (`uptime` recorded per suite), `Tools/disk-space --check 20` first, one suite
at a time:

- Bytes: `BytesBenchmarks`, `Base64Benchmarks` → `m3u-1205-before`; `./bench portable` and `portable-no-c` →
  `m3u-1205-before-portable`, `…-portable-no-c`.
- BytesCompression: `CompressionBenchmarks` (every comparison row) → `m3u-1205-before`; both portable builds.
- Comparison suites: `HTTPBytesBenchmarks`, `CryptoComparisonBenchmarks` (optimized; BoringSSL with assembly),
  `ComparisonBenchmarks` → `m3u-1205-before`.
- `Tools/slim-baselines` on each; tables with `Tools/bench-table` against `m3-final` (Bytes, BytesCompression: Bytes'
  rows show the recent work, the C reference rows the library upgrades) and `m3u-1205-predeps` (HTTPBytes: the
  reference rows show the HTTP libraries' updates). Record them in each project's `RESULTS.md` (2026-12-05 section),
  with the old and new reference versions named.
- **The A/B snapshot**: before phase 5 touches code, a COW copy (`cp -cR`, without `.build`s) of Bytes and
  BytesCompression together (BytesCompression depends on `../Bytes`) and of each client measured, in
  `~/Scratch/perf-pass-1205.noindex/old/`: the "old" side of every interleaved comparison. Baselines named after the
  work (`m3u-1205-…`), never the tracked `ab-old-*`/`ab-new-*`.

### 3. Tools and MCP connections

- `Tools/tests/run` (the Tools' regression checks) on Xcode 27.3 and Swift 6.4.4; fix what fails.
- Each analysis tool used in phase 5 checked on the M3 Ultra: `loops`, `calls`, `remarks`, `sil-trace`, `mca`,
  `counters` (which modes record on the M3), `profile`, `sample-top`, `allocations`, `runtime-count`. (Processor
  Trace is unsupported on the M3 Ultra: `Tools/README.md`.)
- **System calls**, the user's second priority, have no Tool: xctrace's System Call Trace template (LESSONS.md's
  section on system calls) is checked here and used in phase 5 on every change touching I/O, async, or parallel paths.
  If it takes more than a command line each time, a small `Tools/syscalls` wrapper is the one tool worth adding.
- MCP connections: Binary Ninja (listening; CFG and IL of the hot loops the review names, alongside `Tools/loops`),
  Xcode's (builds and tests of Nunarchiver, documentation search for APIs); the others available (Proxyman, Safari,
  artifacts, docs) aren't performance tools. Gaps found go into `Tools/README.md` and the report: a tool that would
  have saved time is proposed, not built speculatively.

### 4. Adversarial review (read-only agents, in parallel)

Six agents, each given its area, the repository's rules (AGENTS.md, the LESSONS.md sections named in its index for
the area), the new baseline tables, and nothing of my conclusions. Each looks for all three kinds (bugs, performance
in the user's order, concurrency) and reports findings with evidence (a probe in
`~/Scratch/perf-review-1205.noindex/AREA/`, `Tools/loops`/`calls`/`counters` output, a failing input) and, per
finding: kind, the rows it affects, the expected gain or failure, confidence, and the change's size. No edits to the
repository. Every source file is in exactly one area (checked against `find Bytes/Sources BytesCompression/Sources`
before launching):

- **A. Bytes core**: readers and writers, scanning (`ByteLanes`), checksums, buffers, `CBytesNEON`, `CBytesCRC`,
  BytesBase64, BytesFoundation, BytesMacros and its plugin (the generated code is in records' hot paths, and it moves
  to swift-syntax 604).
- **B1. BytesCrypto, symmetric**: AEADs (AES-GCM, ChaCha20-Poly1305), hashes, HMAC/HKDF/scrypt, TLS records,
  `CBytesCrypto`.
- **B2. BytesCrypto, public key**: P-256/P-384, HPKE, RSA, DER/PEM/X.509.
- **C. BytesCompression I**: DEFLATE/zlib/gzip/Deflate64 both directions, `ParallelDeflate`, `ParallelInflate`, Brotli
  both directions and `ParallelBrotli`, bzip2, LZW, `HuffmanCodeBuilder`, `LZCopy`.
- **D1. BytesCompression II**: Zstandard both directions, LZMA/LZMA2/xz, XXHash32/64, CRC-64 and `CRCFold`.
- **D2. BytesCompression III and concurrency**: LZ4/LZFSE/LZVN/LZBITMAP/LZRAVEN both directions, `Compressor`,
  `Decompressor`, `ChunkedDecompressor`, `PBZ`, `ContainerFormats`, `AppleFrameStream`, `FramedBlocks`,
  `StrideTable`, `Workspace`, `ParallelScheduler`, BytesAsync, and BytesCompressionAsync (where more parallelism would
  pay: inputs that decode sequentially today, idle cores during multi-unit streams).

Probes build in the agents' own scratch directories, so timings during the review aren't trusted (instruction counts
and codegen are); no benchmark timing runs while they work.

### 5. Triage and implementation

- Every finding confirmed or rejected with a probe; rejected ones listed with the reason.
- **Bugs**: all fixed, each with a test that fails before the fix (break the fix once to see it fail).
- **Performance, the selection rule**: in the user's order. (1) Any allocation removed from a per-call or per-block
  path; (2) any system call removed from one; (3) a hot loop vectorized that isn't (`Tools/loops`: `scalar` →
  `vector128`); (4) instructions: 3% or more on a family of rows (a codec's decode rows, a hash's sizes), or 10% on a
  single row that a client depends on; (5) using idle cores, where a measurement shows them idle on a real input.
  Within a tier, by rows and clients reached against size and risk. At most three hot-loop restructurings (each needs
  its own review); everything below the bar, or past the cap, goes into the report as deferred, with its numbers.
- Each change: `Tools/loops` and `Tools/calls` (no new `swift_allocObject`, `swift_retain`, unspecialized generics,
  `swift_task_switch` in hot code); System Call Trace for I/O, async, and parallel paths; zero-malloc thresholds still
  passing; instruction counts compared on the same metrics; timings from interleaved runs of the snapshot ("old") and
  the tree ("new"), never while a change review is building; BytesCrypto changes also through CryptoComparison's
  `codegen-check`.
- **Concurrency**: implemented where a measurement shows the win (cores idle on a real input) and the API fits;
  otherwise recorded with the measurement.
- Tests: small groups first (`--filter`), then the whole fast set; bulk sets (`BULK_TESTS=1 swift test -c release`) for
  the touched codecs; BytesCrypto changes also in both portable builds; clients' suites (NativeZipArchive, NativeAEA,
  Native7z, NativeMacEncodings, NativeArchives, Disk, HTTPBytes, MQTT, SocketStream) and Nunarchiver's `mise run
  build`. DocC links checked for renamed public API. SwiftFormat at the end; no warnings.
- Changes that reach the bar in AGENTS.md (a hot loop's restructuring, new concurrency or unsafe code, reshaped
  public API) get their own read-only review in parallel with testing.

### 6. `@export` and whole-module optimization

Questions, each answered by measurement, old and new built side by side, sizes on linked products:

1. **`@usableFromInline internal` stored properties and helpers → `@export(implementation) internal`**, in BytesAsync
   (54 of them) and then one Bytes file group: same instructions in the clients' rows? Linked size of the benchmark
   executables, symbols, build time. Types stay `@usableFromInline` (the attribute does nothing on them).
2. **Public `@inlinable` → `@export(implementation)`** (no library symbol): does the client's inliner decide
   differently (a shared copy in the client instead of a call into the library), for generic and non-generic
   functions; does anything break (a function used through a protocol witness, a key path, or a function value
   needs a symbol somewhere: the client emits its own).
3. **Cold paths → `@export(interface)`** (error construction, slow paths now `@inline(never) @usableFromInline`,
   such as BytesBase64's 12 entry points):
   does keeping the body out of clients shrink hot loops or free registers (`Tools/loops`, `Tools/calls`), against a
   call that can't be specialized?
4. Interaction with default CMO: does a plain internal function, unmarked, already reach clients; when does a mark
   change codegen at all?

Adopt where instructions are equal or better and size or build time improves; record what was learned in LESSONS.md,
and change AGENTS.md's "public API `@inlinable`" rule only if the measurements support a general rule.

**Whole-module optimization** (the user's addition). Found so far: SwiftPM's release builds compile each module with
`-O -whole-module-optimization -num-threads 32` (multi-threaded WMO); SwiftPM passes no CMO flag, and the driver adds
`-enable-default-cmo` to each frontend job itself (seen in `-###`), so default CMO is on too. Debug builds are
`-Onone`, incremental, no WMO. Nunarchiver's Release and archive logs show the same three flags for every package
module, not only the app (`SWIFT_COMPILATION_MODE = wholemodule`): item 7 below is answered from those logs, cited in
the results. So WMO is on wherever performance is measured. What's left, measured on the same rows as above:

5. **Multi-threaded WMO's split**: with `-num-threads`, SIL optimization sees the whole module but LLVM gets one IR
   module per source file, so LLVM's own inlining and constant propagation stop at file boundaries. Does
   `-num-threads 0` (one LLVM module) change hot loops' instructions (`-Xswiftc` in a scratch copy, never in the
   manifests unless it wins), and what does it cost in build time? `-Xswiftc` reaches every module (dependencies
   too) and the flag then appears twice: confirm one `.o` per module before believing a result.
6. **WMO stops at the module**: across modules only `@inlinable`/`@export(implementation)`, default CMO's serialized
   functions, or `-cross-module-optimization` (aggressive CMO) carry bodies. Does aggressive CMO, or full LTO
   (`-experimental-lto-mode=full`), reach anything the marks miss (instructions, size, build time)? Both apply to
   every module (swift-syntax and package-benchmark included: build time), and an LTO'd Swift row against C references
   built `-O3` without LTO isn't a fair comparison: Bytes' own rows only.
7. **Xcode's builds of the packages** for Nunarchiver: confirm from the Release and archive logs that its package
   targets also build with WMO, not only the app target.

### 7. The final run

The full suites again (`m3u-1205-after`, same order and conditions as phase 2) and the comparison suites whose code
changed; `Tools/bench-table` against `m3u-1205-before`; allocations thresholds; RESULTS.md sections (Bytes,
BytesCompression, HTTPBytes, CryptoComparison as touched), LESSONS.md (dated), PACKAGES.md for API changes, and a
summary of findings (fixed, implemented, deferred with reasons) at the end of this file.

### 8. The explanatory documents (Sonnet agents, last)

The user's addition: an update pass on the introduction and optimization documents, Markdown and online, with the
latest improvements, written as the current state (no timeline to keep), then an adversarial review of the updates
and fixes. The documents and their published pages (artifacts, owned here):

| Markdown | Online page |
|---|---|
| `Bytes/FOUNDATIONS.md` (the introduction: "From Swift to silicon") | "Swift to Silicon" |
| `Bytes/OPTIMIZATION.md` | "Fast Swift for Binary Data" (`862a092d…`; an older page of the same title, `7c9b45ba…`, is from 2026-11-18 and isn't updated) |
| `Bytes/CRYPTO-FOUNDATIONS.md` | "From Bits to Ciphertext" (only if BytesCrypto changed) |
| `Bytes/CRYPTO-OPTIMIZATION.md` | "Fast, Safe Cryptography in Swift" (only if BytesCrypto changed) |

- "INTRODUCTION" is read as FOUNDATIONS.md (no file or heading has that name; CRYPTO-FOUNDATIONS.md opens "You have
  read FOUNDATIONS.md"); the user was told and can correct it.
- **The pages differ**: "Fast Swift for Binary Data" is a multi-file artifact, `OPTIMIZATION.md` plus an `index.html`
  that renders it: republish by replacing only the `.md` (`list_files` first, then `publish_files`), and check that the
  figures, keyed to anchors and markers, still match. "Swift to Silicon" is one HTML file with no Markdown in it:
  `edit_version` edits mirroring the Markdown's changes. Both are private (`read: owner`).
- **Size**: OPTIMIZATION.md is 11.4 K lines, FOUNDATIONS.md 4.0 K: Sonnet agents assigned by part (OPTIMIZATION.md in
  two or three parts by section, FOUNDATIONS.md and its page one agent), each given this work's results (the RESULTS.md
  sections, LESSONS.md entries, the `@export` and WMO findings).
- **No timeline**: the prose describes what the code does now and why, superseded numbers and techniques replaced in
  place, no "on DATE we changed" narrative. The provenance comments (`<!-- src: … (DATE) -->`) keep their dates: they
  say where a claim comes from, not when it happened.
- Then separate Sonnet agents, not given the writers' notes, review the edits adversarially against the code and the
  RESULTS files (wrong numbers, claims the code doesn't support, broken links and anchors, Markdown and page out of
  step); the findings are fixed and the pages republished.

## Constraints

- Nothing committed or staged. Files with the user's uncommitted or staged changes that this work will still edit
  (`Tools/test-data`, `AGENTS.md`, `LESSONS.md`, `PACKAGES.md`, the RESULTS files, `Bytes/FOUNDATIONS.md` and
  `OPTIMIZATION.md`): edits additive and in place, listed in the report; the index left as it is.
- Installing or upgrading Homebrew formulae is the user's call (none needed: all current).
- Files outside the repository in `~/Scratch/*.noindex`; delete only what this work created.
- Timings only on an idle machine, never while agents build; interleaved A/B for every timing claim.

## Review of this plan (2026-12-05): 18 findings, all accepted

A read-only agent reviewed the first draft and then the added sections (probes in
`~/Scratch/plan-review-1205.noindex/export/`). Every finding was checked and accepted; the changes above are its:
phase 0 (an M3 HTTP baseline before the references move; HTTPBytes had none); the last M3 baselines corrected
(`m3-final` in BytesCompression too); the Homebrew references named as already upgraded, read against `m3-final`;
`llhttp-tests` moved with llhttp (it, not llhttp, feeds `llhttp-cases`); Nunarchiver rebuilt, not updated (TCA26 on a
private `main`, pins in the modified xcodeproj); files with the user's changes edited additively, nothing staged;
the update scope bounded to Bytes' graph and the comparison packages; swift-syntax as `"603.0.0"..<"605.0.0"`;
`@export` question 1 aimed at stored properties (the `@inlinable @usableFromInline` pattern doesn't exist here) and the
type trap recorded; the WMO facts corrected (no CMO flag from SwiftPM; the driver's default CMO; Nunarchiver's logs
answer item 7); Processor Trace dropped, System Call Trace added; a selection rule with numbers and a cap; the A/B
snapshot; six review areas covering every file; load recorded rather than assumed away; the two pages' different
mechanics; `thresholds check` and `codegen-check` added.

## Progress

- **Phase 0** (done): `m3u-1205-predeps` in HTTPBytes/Benchmarks (418 rows, load 2.5–3.2).
- **Phase 1** (done): 15 packages updated (benchmark 1.40.0, swift-syntax 604.0.0, swift-system 1.9.0, swift-nio 2.105.3,
  swift-nio-http2 1.46.1, swift-collections 1.7.7; BinaryParsingComparison stays on swift-syntax 603.0.2, capped by
  swift-binary-parsing); llhttp v9.5.0, ls-hpack `604c00f`; every package builds without warnings and passes its fast
  tests, but NativeZipArchive's `AppleDoubleTests/restoresALinksAttributes` (a provenance read-back on a symlink: fails
  under `Tools/untracked` too, unrelated to this work). The h2o bulk set passes with its one catalogued known issue.
- **Phase 2**: `m3u-1205-before` for BytesCompression (and both portable builds), HTTPBytesBenchmarks,
  CryptoComparison, BinaryParsingComparison (loads 2.7–7.2: instruction counts are the record). Bytes' three builds
  failed: package-benchmark runs every executable target under `Benchmarks/`, and Bytes' `CryptoTiming` (ct-check's
  driver, added 2026-11-29) exits without an operation. `Bytes/bench` now passes `--skip-target CryptoTiming
  --skip-target CryptoTables`; Bytes' "before" is taken from the snapshot (`~/Scratch/perf-pass-1205.noindex/old/`,
  made before any change) in phase 7, beside "after".
- **Phase 3**: Tools' regression checks pass. System calls had no metric in Bytes' and BytesCompression's suites: the
  parallel, stream-source, and async rows now record `.syscalls` and `.contextSwitches` (package-benchmark's).
- **Phase 4** (done): six reviews; findings and their dispositions in `~/Scratch/perf-pass-1205.noindex/triage.md`
  (summarized at the end of this file in phase 7).
- **Phase 5** (done): bugs fixed with tests seen failing first: `BytesWriter.copy(fromDistance:count:allowingOverrun:)`
  and `RawSpan.commonPrefixLength` bounds that wrapped (an unchecked write and read past the buffer), field
  preconditions that wrapped; Zstandard one-shot blocks bounded by the block maximum (a 37-byte frame wrote the whole
  output, and `Decompressor` grew its buffer for it to the limit), impossible content sizes refused; a forged `.xz`
  index that trapped the parallel source. Performance: Brotli streaming's window slides freeing as much as they copy;
  parallel Brotli's priming capped at the chunk; the parallel encoders' slot wait parks instead of spinning on
  `sched_yield`. In agents' copies: BytesCrypto (tails, GCM counters, TLS record copies, AES key schedule on `aese`,
  `expandLabel`'s allocation, scrypt's zeroing, P-384's borrow and squares, specialized RFC 6979), and the parallel
  copy-out of `ParallelStreamSource` and `ParallelDeflateDecoder`.
- **Phase 6** (done): question 7 answered: Nunarchiver's archive build compiles every package
  module with `-O -whole-module-optimization -num-threads 32` (`.build/archive.log`), no library evolution.
  Questions 1–6 (an agent's copies, measured on every benchmark binary): `@export(implementation)` adopted for generic
  code and internal stored properties (535 declarations in Bytes, after 78 in internal or `package` types went back
  because a 6.5-dev compiler crashes on them under `-enable-testing`, swiftlang/swift#90225; `__text` −8.5 to −19.5%,
  instructions equal but LEB128's −8.7%); `@export(interface)` rejected (public-only, changed nothing); default CMO is on in every release build and
  load-bearing (without it Bits rows +267%); WMO is on in SwiftPM release builds and Nunarchiver's archive;
  `-num-threads 0` (Swift Build overrides it; mixed: Brotli decode +8%), full LTO (Bytes rows +50–200%), and
  `-cross-module-optimization` as a flag (breaks linking swift-argument-parser) rejected; CRC-32's wrappers made
  `@inlinable` instead (its 64 B row −13% instructions). AGENTS.md's Swift style rule says when to use which.
- **Reviews of the changes** (each a read-only agent, each finding confirmed by a probe):
  - BytesCrypto: a secret-dependent `b.lo` in `Residue.init(canonicalWords:)` (RFC 6979's candidates, imported keys),
    from the borrow chain's rewrite: fixed (`borrowOut`), and `codegen-check` holds it (`nobranch`). Also adopted:
    guard-page tests (`GuardPageTests`, seen catching an over-read), 192-bit keys in the tail tests, an assertion on
    the raw partial block, comments on scrypt's uninitialized table and `KeyedAEAD`'s two optionals.
  - The parallel encoders' slot wait: a lost wake-up (workers for chunks `i` and `i + slotCount` shared a slot's
    semaphore; one took the other's signal) and an older hang (a chunk taken, then dropped on a stop): one semaphore
    per worker, the stop checked before taking work. ~17,000 stress runs with injected delays and TSan clean afterward.
  - The parallel copy-out: no defect (13 jittered points, four deliberate breaks each caught by the tests, segment
    buffers poisoned with random bytes); a suite time limit added so a lost wake-up fails rather than hangs.
- **Phase 7** (done): `m3u-1205-after` for every suite and build (Bytes' "before" from the snapshot); interleaved timing
  of the changed rows at load 3–6; every allocation threshold passes (the stream rows now with a fixed ten decoders:
  their thresholds came from a 10-core machine). Results: `Bytes/Benchmarks/RESULTS.md`, `BytesCompression/RESULTS.md`,
  `CryptoComparison/RESULTS.md`, `HTTPBytes/RESULTS.md`, `BinaryParsingComparison/RESULTS.md`; lessons: `LESSONS.md`,
  2026-12-05. New tool: `Tools/syscalls` (System Trace per syscall and caller, no sudo).

## Findings and what became of them

Fixed (each with a test seen failing first): A1 copy bounds, A2 `commonPrefixLength`, A5 field offsets; D1-1 zstd block
bound, D1-2 `.xz` index sums, D1-3 impossible zstd content sizes; the constant-time branch and the two scheduler hangs
the reviews of this pass's own changes found.

Implemented: B1-1–B1-4, B1-6, B1-7 (crypto tails, GCM counters, TLS copies, `aese` key schedule, `expandLabel`,
scrypt); B2-1–B2-3 (P-384's borrow and squares, RFC 6979 specialized); C1, C2 (Brotli streaming room, parallel Brotli
priming); C3 (parallel inflate's concurrent copies, uninitialized segments); D2-1 (stream decoders copy their units);
D2-3 (parked slot waits); CRC-32's inlinable wrappers; `@export(implementation)`.

Rejected: A6 (a 64-bit field covering its whole storage is out of range either way); `@export(interface)`, LTO,
`-num-threads 0`, aggressive CMO (above).

Deferred, with the reason:
- A3, CRC-32 under 256 B by three `crc32x` streams merged with `pmull` (~2× at 128–255 B): new hot code for a size the
  codecs rarely checksum alone; the wrappers took the call overhead.
- A4, `HuffmanTable.build`'s scratch zeroing: under 1%.
- B1-5, PBKDF2's per-iteration overhead (677 against 214 instructions): a dedicated loop, medium; PBKDF2 is
  ZIP's AES key derivation, 1,000 iterations once per encrypted entry: worth doing for archives of many small
  encrypted files.
- B1-8, decrypting TLS records in parallel: a design, not a fix.
- B2-4, a dedicated P-256 order product (−3–8%): new constant-time code, needs its own review cycle.
- B2-5, P-384 inversion chains: ~1%.
- C4, Brotli's fast loop bounds-checked arena loads: speculative, a few percent.
- C5, `copyShortMatch`'s divisions: a rare branch; inflate already beats libdeflate.
- C6, ParallelDeflate's streaming rounds barrier: a large change.
- D1-4, CRC-64 with more lanes (~0.3% of xz decode); XXH64's small inputs (checksums off by default).
- D2-2, `.lz4` frames decoded in parallel (~2–2.5× on large files): a new plan case, a feature.
- D2-4, rapidgzip-style sequential `.gz`, BGZF members: projects.
- The stream source's lock contention (823 lock syscalls per 32 MiB at load 27): fewer lock round trips per unit.
- The parallel encoders could copy chunks concurrently as inflate now does (one copier through `deliverInOrder`).
- Signalling parked workers after unlocking (a shorter lock hold; parking is rare).
- Reported, not caused here: NativeZipArchive's `AppleDoubleTests/restoresALinksAttributes` fails on this machine
  (a link's `com.apple.provenance`); llhttp v9.5.0 takes 4–7% more instructions than v9.4.4.
