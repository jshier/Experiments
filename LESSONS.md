# LESSONS.md

What investigations in this repository found, in the order they were learned (moved out of AGENTS.md on
2026-11-25; references elsewhere to "AGENTS.md" plus a date mean the section of that date here). Each section names
the RESULTS.md or writeup with the numbers. AGENTS.md keeps the rules these lead to; read the section for a topic
before working in it.

Where to look:

- An API for programs over an engine for a command: whether a request may have arrived, text checked before it's sent, one service for several threads, `Hop` apart from the options, tests that hang: "A library's own ways (2027-01-02)".
- Tasks resumed inside a lock, `Mutex` for `@unchecked Sendable`, standard descriptors that are closed, named pipes, credentials left in memory, `@unsafe` marks written by a script, hardened entitlements: "Fixing what a survey of the network stack found (2027-01-02)".
- What makes a Swift program big, copies of generic and async functions, cleanup without a source line, `-Osize` for modules, what `strip` leaves, icons stored twice: "Why Swift programs are big (2027-01-01)".
- Tasks on the thread that waits for the sockets, fairness between them and the sockets, work that grows with the square of the requests: "Tasks that run where their bytes arrive (2027-01-01)".
- A script target in Xcode that runs SwiftPM: folders as inputs, compiling meanwhile, signing, Debug builds that stay quick: "SwiftPM's program in an Xcode app, by a script target (2027-01-01)".
- Using both sets of multipliers at once, empty `asm`s that keep two computations in turns, columns whole before their carries, loads across two fresh stores, multiples of a modulus, a model of the core: "Scalar and vector units at once (2027-01-01)".
- dyld's price for a symbol, what brings symbols in, link-time optimization with conditional records, what an `as?` sets up: "What a launch costs, symbol by symbol (2027-01-01)"; mimalloc, jemalloc, and the system's allocator under Swift: "Other allocators under Swift (2027-01-01)".
- Pieces of a file in no order, what `close` still writes, pieces of 8 MiB at their multiples: "A file written in no order (2027-01-01)".
- Lookups in two registers that cost one, shifts that place two values at once, chains of steps that fill the scheduler, constants loaded instead of built: "Writing numbers and Base64 past the fastest (2027-01-01)".
- Cores and file system in turns, what shows waiting, floors, blocks that compression doesn't save, wake-ups, what deferred work leaves behind, tests that hold a design in place: "Two halves that wait for each other (2027-01-01)".
- What a loop loads before its work, questions in the order they can be predicted, steps whose unwanted half goes nowhere, tables that needn't be emptied, tags in entries, output that depends on history, bounds against an adversary: "Codecs past their rivals (2027-01-01)".
- A Developer ID certificate for `codesign`: which team, which keychain, and why it must not be "always trusted": "A Developer ID certificate on this Mac (2026-12-31)".
- SwiftUI's customizable toolbar in an AppKit window, settings that a launch argument writes: "A toolbar the person can change (2026-12-31)".
- Settings that follow the machine, what holds from 10 cores to 32 and what doesn't, efficiency cores: "Sizes chosen on 10 cores, measured on 32 (2026-12-30)".
- Inlining lost to one more field, shuffles that LLVM takes apart, chains of dependent scans, comparing builds by their symbols, optimizing for one kind of data, choosing by a count, output handed over in order, fragmentation, ports that are taken: "Where ours lost on the M3 Ultra, and why (2026-12-31)".
- What libzstd, unrar, and Apple's decoders let pass that ours don't, planted bugs that the compiler removes, sandboxes and `/var`, telling findings apart: "Fuzzing our own decoders (2026-12-30)".
- Compression that never happened, constants hidden from LLVM, a chain through a comparison, floats without conversions: "A PNG encoder (2026-12-30)".
- ACLs that deny a rename, names that differ in case, moves that never replace: "Handing extracted items to another program (2026-12-30)"; references that are wrong, scales that round trips can't show: "Colors in images (2026-12-30)".
- A fall-back that hides a fast path that never runs, sharing cores by what's left, files that shrink after they're opened: "Archives' large streams on several cores (2026-12-29)"; windows, round trips, lossy paths and seeds: "Receive windows that follow the path (2026-12-29)".
- Dead connections against slow servers, a relay that acknowledges what it swallows, a race's loser as a witness, a setting that turns on another's cost, work that nobody owns: "A client for one backend (2026-12-29)".
- A stream without marks cut anyway, copying again instead of a second decoder, a search that nobody waits for any more, waking one, a copy of `self` at each call, tests that a serial engine passes, Dispatch without threads in a full test run: "One DEFLATE stream on several cores (2026-12-29)".
- Tests on loopback that hang or fail now and then: a flood of datagrams loses everyone's, one "port unreachable" per 100 ms, a port that comes again; measuring against an nginx that was just reloaded, and asking a peer why it stopped: "Tests on loopback (2026-12-29)".
- Dependencies between pixels taken across rows, captured state on the heap, masking inputs instead of choosing results, constants that LLVM splits into lanes, what truncated files lose, C names that clash between modules: "PNG in groups of rows (2026-12-29)".
- Several threads that send on one socket, news that's told once, errors behind data, what a sanitizer says of values without a size, test servers that are the bug: "One socket for many connections (2026-12-28)".
- Entries for two symbols, a shift's mask that a guard keeps, tests that must prove which path they took: "DEFLATE two symbols at a time (2026-12-28)"; what a socket costs, records that the kernel keeps, errors of five words, tests that find sockets by number: "A socket for the next connection (2026-12-28)".
- Loops split so that their blocks overlap, state that has to stay in locals, writing before checking, errors after the end, a debugger for tests that die without a word: "JSON in passes (2026-12-28)".
- Tests that hang now and then, runs side by side, yielding, stray datagrams, `SIGPIPE`: "When a test hangs now and then: ask what else runs (2026-12-28)".
- Whether cycles repeat, and where they don't; rounding that hides a change: "Whether benchmarks' cycles can be relied on (2026-12-28)".
- Resumed sessions and revocation, asking again with half a body, client and server taking turns, budgets for memory, windows, what URLSession resumes: "What a second review of the network code found (2026-12-28)".
- Tables for a fixed base, plain values against Montgomery's form, how LLVM takes a masked select apart, a comparison that became a branch in one of two specializations, digits that a prime's shape saves: "A comb for every NIST curve (2026-12-28)".
- TCA26 and cancelled tasks, nodes that aren't shown, who holds the last reference, tests on a Mac without a certificate: "What updating every package found (2026-12-27)".
- Moving benchmarks into a package of their own, what clients resolve: "Dependencies nothing needs (2026-12-27)"; what glibc keeps, Foundation's time zones: "Every package's tests on Linux (2026-12-27)".
- What memory a connection costs, what `malloc` keeps, buffers that come and go, tests that hang now and then: "What a connection costs in memory… (2026-12-27)".
- Waiting for events that come once, locks many tasks share, sending in bursts, noncopyable types that crash the compiler: "One session for many tasks… (2026-12-27)".
- A stored type that isn't frozen and its metadata, fast paths without calls, when to move a queue, aligning stores, the same code measured twice: "WebSocket's frames and masks (2026-12-27)".
- Branches against latency, remembering a value to break a chain, `inout` in hot loops, splitting an entry point: "HTTP past the fastest libraries (2026-12-27)".
- Prebuilt swift-syntax, settings for one package in every build: "swift-syntax, built once (2026-12-27)".
- Deadlines looked at after the work, a control before an explanation, tests that show a cache is used, comparing a rewrite by its machine code, `com.apple.provenance` and time zones in fixtures: "Waiting for small responses… (2026-12-26)".
- What a launch costs and how to see it, text by bytes and by characters, testing that an optimization changes nothing: "`@DirectParsing`, written again (2026-12-26)".
- Where exactly a text is wrong, recursion over input, traits that a dependency turns on, output that somebody set not to block: "The survey's bugs and quick wins (2026-12-26)".
- Reading JSON into types and writing it (perfect hashes for names, texts that flatter a predictor, room after a value): "Typed JSON and writing it… (2026-12-26)".
- Checking a grammar with 64-bit masks, bit planes, what compiles to lane moves, digits that wrap, generic code that a harness kept from being specialized: "The fastest JSON (2026-12-25)".
- 7z: cutting a stream that a cipher or a filter is over, planning that runs alone, what a range decoder waits for: "7z against 7-Zip…".
- Moving bytes through sockets as fast as they go (`NOTE_LOWAT`, `sendmsg_x`), what `kqueue` doesn't see, parsing JSON 16 bytes a step, `mktime`'s repeated hours: "swerf, and
  small items (2026-12-25)".
- What a review of new network code found (starving streams, hostile numbers, output nobody reads), number parsing that aborts: "The review's fixes (2026-12-25)".
- Replacing a small tool: feeding the reference's own function made-up inputs, what a signal has to interrupt, what launching costs: "swing: ping in Swift (2026-12-25)".
- An HTTP client (comparing with curl by a table, state that outlives a response, deadlines against a busy peer, compiler hangs around
  `~Copyable`, Foundation linked unasked): "swurl: curl in Swift in a night (2026-12-23)"; racing QUIC and
  TCP, poll loops that spin, tests on the wrong path: "swurl on the internet…".
- Clearing keys: what the compiler copies, cells that clear themselves, the dead stack, `deinit` in debug builds: "Clearing keys, and finding the copies nobody wrote (2026-12-24)".
- Waiting for a batch without hanging, a test that a debug build can't fail, a survey's clone that wasn't one: "Batches over TLS, and files written when they change (2026-12-24)".
- Beating hand-written assembly from Swift (µop fusion, the scheduler undoing an interleaving, empty `asm`): "AES-GCM past the
  assembly…".
- QUIC over many datagrams, `-Z` on one kqueue, copies of large `~Copyable` structures, early data: "Every TLS method, QUIC in batches…".
- The small formats' day (2026-12-22): LZW without back references, guess or compute, a `~Copyable` value moved whole: "ZIP's old methods…"; space a
  slowly growing file keeps: "A file that grows slowly…"; finding main-thread file calls, TCA26 tasks by ID, `terminate` twice: "File system calls on
  the main thread"; counts that follow timing, context switches, a shell in a measurement, a trait in an update: "Allocations that follow the clock…".
- Vectorization, SIMD, NEON, shuffles, tables: "Vectorization on ARM64", "API design and code generation",
  "Apple's formats, curves…", "A second machine", "Masked tables, word loads, and narrowing", "Block loads, `cmeq`, and
  dense candidates", "Twelve AES chains…", "Patterns from registers…".
- Inlining, allocations, codegen traps, typed throws: "Allocations, concurrency, and codegen", "Compression and
  crypto", "The 2026-11-18 pass", "Every zip method in Swift", "Making decoders…", "The record macros' expansions"
  (forced inlining and its callers, `~Escapable` records, generated names), "Signing, constant time by counts, and
  partial specialization" (a generic parameter left free unspecializes the rest), "A benchmark pass on the M3 Ultra…"
  (`@export(implementation)` against `@inlinable`, default CMO, LTO, a stale inlined body in debug test builds). Why
  another library's reads don't inline (non-inlinable error constants, `@usableFromInline` generics, counted append
  loops): "Bytes against swift-binary-parsing `main`…"; sub-spans that lose their constant length, filling arrays in
  place, clamps in shared inner loops, recording macro snapshots: "Bytes after the comparison…". Typed-throws protocol
  requirements that aren't devirtualized, restoring a replaced cursor: "The parsing plan's phase A…"; when a library
  helper loses to a client's loop, a variable `SIMD16` index, a resilient Foundation type stored on a hot path:
  "The parsing plan's phase B…"; a branchless path beating a loop on varying lengths, what an inline fast path costs
  the paths before it, bounds for a read at an offset: "Bytes API additions…"; an OR-accumulate scan's latency chain,
  testing each pass, redundant overlap only for cheap tests, a branch around an inlined long-input loop: "ASCII
  validation: one accumulator is a latency chain"; the standard library's byte-at-a-time UTF-8 path, gating SIMD
  lookups on `isLookupVectorized`, previous bytes as unaligned loads: "UTF-8 validation: the standard library's slow
  path…"; what `@once`/`@callable(once)` closures cost or save, and what still specializes: "Called-once closures…";
  `rethrowing` limits (inference, `~Escapable` results, `@inlinable` with internal imports), byte groups in output
  spans: "Moving clients onto Bytes' own API". Counting matches without a chain (four counters per test), a pointer-chasing prefetcher in probes, allocations predicted from string lengths: "Counting in vector lanes…".
- Constant time (counts, branch lists, DIT): "Signing, constant time by counts, and partial specialization"; a borrow
  chain that became a branch, guard pages: "A benchmark pass on the M3 Ultra…".
- `~Copyable` optionals, exclusivity between stored properties, `@inlinable` and access: "Growing buffers, checked
  storage…". Secrets (clearing, where `~Copyable` spreads): "One AEAD protocol, fixed-size keys, and secrets";
  wiping keys a cache keeps, and differences that show only at a stream's last byte: "Four small fixes, and the tests
  that had to fail first". Buffer slices unchecked in release, entry points on `MutableRawSpan`, `@_extern(c)` over
  `dlsym`, SE-0524 output spans, redundant `@_lifetime(self: copy self)`, the Edit tool gluing lines: "Spans that
  carry their size, `@_extern(c)`…".
- StuffIt (a staging decoder's `.finish`, margins in one unit, the input checked before the size, a sliding window
  for vector copies, LSB-first streams through `CanonicalCode`): "StuffIt's method 13…". Paths kept as bytes in walks;
  perl's `s|…|…|` and `\|`; build filters that hide a failed build: the same section. StuffIt 5, X, encryption,
  split files, and where unar is wrong (StuffIt 7 catalogs, long passwords; Mac Roman passwords, resuming without
  `.finish`, ranking MTF, `~Copyable` in `#expect`): "StuffIt 5, StuffIt X, encryption, and split files…".
- RAR5 decoding (a 7-Zip-style fast loop, register pressure from rare calls, `inout` readers, unrar's write schedule
  deciding which filters apply, wide copies clobbering history, `unrar -mt1` as the oracle): "RAR5 in Swift
  (2026-12-10)"; whether to decode one stream on several threads (no: ~1.3× for +55% CPU), pairs at a write border,
  checksums' cost: "RAR5 multithreading: measured, reviewed, and declined". A shared bit register and lenient canonical
  Huffman builder (code runs, a slow path's precondition, crafted bzip2 blocks): "One bit register and one lenient
  Huffman builder…". A fixed shape over a mispredicted loop, and inlined helpers that cost cycles at equal
  instructions: "bzip2's move-to-front in one fixed shape…". The decoders' common shape (ending without `.finish`, the
  progress rule, unrar checksumming a filtered block past the size, giving exactly what the checksum covers, `mismatch`
  past a stated size, mapped windows):
  "Decoders in one shape…". RAR 1.5–4.x (legacy loops as locals-only runs, staging slack zeroed at reset, literal
  pairs against table-build cost on small files, typed throws' availability check in profiles, verdicts in codegen
  gates): "RAR 1.5–4.x in BytesCompression…".
- Compression codecs: "Compression and crypto", "Apple Encrypted Archives and the LZMA decoder", "Xcode's `.xip`…",
  "Every zip method in Swift", "Zstandard encoding", "One-shot reuse and gzip members", "The fix plan", "Small inputs
  and making coders", "Matching libzstd 1.6.0's encoder cycle for cycle", "Errors that say what failed…".
- Errors (which `BytesError` case, unsupported versus corrupt): "Errors that say what failed, `Compressor`'s gaps…".
- Dates and time zones without Foundation (TZif and POSIX rules, wall time to UTC as `Calendar` resolves it, how
  `TimeZone.current` reads `TZ`, comparing with Foundation in child processes): "Dates without Foundation"; the
  system zone's change notification without a system call, bounds tests that mutants can't pass, a test run killed by
  `SIGPIPE` from a reference tool's input: "A buffer pool, the system zone's changes…".
- Lifetimes through closures (`@_lifetime(copy value)` on a closure parameter), one-character literals and their
  overloads, value generics' negative arguments, stopping a job's process tree: "Lifetimes through closures…".
- Starting a command per entry from a tool that ignores signals (inherited `SIG_IGN`, a shell holding `SIGTERM`): "A
  command per entry…".
- Measuring: branch predictors memorizing repeated inputs, profilers naming inlined code: "Matching libzstd 1.6.0's
  encoder…".
- Concurrency and parallel work: "Allocations, concurrency, and codegen", "Threads to structured concurrency", "Bytes
  cleanup", "One codec layer", "The fix plan", "Noncopyable continuations and buffer leases", "Growing buffers…"
  (cancellation as `CancellableError`), "A benchmark pass on the M3 Ultra…" (parking workers without lost wake-ups,
  checking a stop before taking work, copying out in parallel), "Against xaea…" (an ordered consumer's decode window).
  Tests of concurrent code that fail only in a full run (the pool's backlog, `.timeLimit`, `Task.sleep`, wall-clock
  watchdogs): "Async tests behind a full run's backlog". Parallel cycles per instruction far above one thread's
  (shared references retained by every worker, many tiny claims): "Parallel RAR verify: cycles, not instructions", "A shared
  verification loop…".
- File systems, extraction, Apple's archive tools, Archive Utility: "Apple Encrypted Archives…", "Xcode's `.xip`…",
  "The Disk package and the Nunarchiver app", "Matching Archive Utility", "The survey's bugs", "The archive-coverage
  set", "exFAT, FAT, and what a volume refuses" (hard links, flags, compression, exclusive renames, AppleDouble),
  "Decoding multi-unit streams in parallel" (one file's writes in order), "Names an archive repeats…" (folding per
  volume, spellings on exFAT/FAT, what each tool keeps), "Disk as a whole, reviewed" (deep trees, re-opens by path,
  link chains, exact bounds), "Against xaea…" (another extractor's syscalls, file-system width re-measured), "Claim
  order in file system passes…" (neighbouring claims share files and folders, a width per phase, `linkat` scaling).
  Several extractions at once, admission by kind and stage, signals the process can't see: "Many expansions at once…".
  Page faults through a mapping, `willNeed` or not: "A mapping faults every page…". Cold archives, `F_RDADVISE`
  against `madvise`: "Cold archives: the advice that waits…".
  Readiness checks of many waiters (archives extracted together): "Coordinators that re-check every waiter…".
- HTTP parsing: "HTTP/1 heads against cursed-http", "HTTPBytes as a whole", "HTTPBytes round 2".
- Linux (swift.org's images in Apple's `container`, the static SDK's exact toolchain, DNS through a loopback proxy,
  Linux's arm64 baseline, what isn't portable yet, making tests portable, swift-crypto as CryptoKit on macOS,
  `moduleAliases` with a condition, cleaning up with `Tools/linux list`/`prune`; porting Disk and `unwrap`: Glibc
  without `_GNU_SOURCE`, a C shim's header, `AT_EMPTY_PATH` by kernel, `openat2` against Darwin's flags, local volumes
  by allow-list, `TZ`, `-wmo` for every error; one interface per platform difference: `System` re-exported from Disk,
  re-exporting a system-library target, `XXH64` without libzstd's, primitives that bypass `Sys`): "Swift on Linux in
  Apple's `container`".
- The app (TCA26, SwiftUI, AppKit; Unwrap since 2026-12-11, Nunarchiver before): "Embedding a command-line tool in
  the app" (targets named apart by case, a tool's derived entitlements, Debug's duplicate packages, `@main` across
  modules, `Process` arguments decomposed), "Publishing: releases, casks, and measuring against other tools" (a
  notarization ticket covers embedded binaries, `brew style`'s Casks folder, what the publish review found, timing
  extractors fairly), "The Disk package and the Nunarchiver app", "Reviewing the Nunarchiver app",
  "Distributing and measuring the app" (Developer ID export, `mise run bench`), "Privacy permissions that survive
  updates and local builds" (TCC and designated requirements, sign-on-copy's flags, brew's quarantine prompt),
  "TCA26 without autocancellation" (`run(id:)` for restartable work, tasks that outlive what started them),
  "Separate Debug and Release apps"
  (per-config keys in `project.xcproj`), "Build actions as mise tasks" (Tera in run scripts, variadic arguments),
  "Versions, a release Xcode, and notarization's checks" (editing `project.xcproj`, beta Xcodes, `syspolicy_check`);
  "The app against its command-line tool" (equal spans, `nonisolated async` on the main actor, launch cost, cold header
  walks); a command-line tool's startup by stage, what dyld's binding costs per import and library: "Verifying split
  folders, and what a Swift tool's launch costs"; a streaming view off the main actor (the cooperative pool starving
  a pump, `DispatchSourceTimer.cancel` not waiting, feature tasks on the main actor, a lock the main actor shares with
  layouts, a canvas swap's first draw): "The inspector: streaming a tree into a drawn view"; tests without real time
  (a test clock that can't wait for a sleep, `addTask(id:)` not cancelling, staging removed under a test's directory)
  and UI tests in Swift Testing (a sandboxed runner, `open(_:)` launching a second instance, a fatal missing-element
  read, parallel runners, XCUI's one-second first check, text in values): "Unwrap's three test sets (2026-12-19)";
  a map zoomed in place (a range cache keyed by its start, XCUI's scroll, in-app scripted probes): "Continuous zoom in
  Unwrap's map (2026-12-19)"; Finder context-menu actions as Services (`NSRequiredContext`, `NSPortName`, a service
  that launches the app, testing with `NSPerformService`), one version for an app and its tool: "Finder services, and
  one version for the app and its tool (2026-12-19)"; a drag SwiftUI held back to mouse-up (`MagnifyGesture`), XCUI
  drags on the Mac (`click`, not `press`), probes a UI test can read, a sidebar's toggle, Automation Mode's prompt:
  "Live panning, a real sidebar, and tabs read when seen (2026-12-20)".
- Tooling, Instruments, LLDB, the Edit tool's traps: "Every zip method in Swift", "The second cleanup pass", "The
  survey's bugs", "Masked tables…". xctrace 27.3's `show`, `triage`, and recording options (annotated source of the
  real function, not an inlined node; stdin without end-of-file; sampling recordings that lock each other out;
  Allocations' intermittent unsymbolicated saves and its quick-exit attach failure): "xctrace 27.3".
- Memory footprint, malloc's caching, `mmap`/`madvise`: "Giving memory back, and positions past 2^32".
- Allocations and system calls per extraction or stream (boxed elements, folding in place, read-ahead windows,
  `concurrentPerform`): "Allocations and system calls in Disk and the parallel sources". Growth policy (`Array` never
  reallocs), stack limits of temporary allocations, allocation-free hand-offs to Dispatch, lazy waiter storage, names
  as byte ranges, grouping by counting sort, caller-provided staging, test hooks instead of delays: "Mallocs and system
  calls toward zero".
- Crypto performance against assembly (carry chains, flags spills, register assignment of destructive instructions,
  latency against throughput at short sizes, bitsliced AES, combining parallel MACs): "Beating BoringSSL: what Swift
  can and can't reach". Stored `InlineArray`s indexed by a variable, header C under `optsize`, Apple's DIT API,
  documenting as a way to find work: "Variable indices into stored arrays, and what writing the docs found". A carry
  saved through general registers as `cinc`, `InlineArray` temporaries in a product, `stride` left out of line, a
  table copy whose cost follows the stack and hides in ct-check's noise: "Montgomery rows without saved flags…".
  Count floors that drift with the machine's state, ct-check's round-robin runs and floor: "Kernel billing drifts in
  time…".
- Swift on WebAssembly (toolchain and SDK, JavaScriptKit, PackageToJS under Node): "Swift on WebAssembly…".
- A macOS app launched to open files without taking focus (`LSBackgroundOnly`, cooperative activation, windows in
  front of the active app): "An app that doesn't take focus…". Priorities and QoS (a child task can't be raised above
  its parent, escalating the current task, raising a utility Dispatch queue for a waiter, `ps -M` against `sample`,
  a stale inlined body after a body-only change): "A child task can't be raised…".
- SwiftUI's `List` reading its whole collection eagerly while building rows lazily, Xcode's `xcodeproj` tool for new
  JSON projects: "What SwiftUI's List reads, and making a project with `xcodeproj`"; lazy row handles for any
  collection, Observation and value semantics, capturing row closures that make `List` re-read everything: "Lazy rows
  for List, and closures that defeat its diffing".

## Vectorization on ARM64

Swift 6.4; details and numbers: `Bytes/Benchmarks/RESULTS-base64.md`, `Bytes/Benchmarks/RESULTS.md`.

- Loops from one typed span to another (`Span<InlineArray<3, UInt8>>` → `MutableSpan<InlineArray<4,
  UInt8>>`) auto-vectorize to `ld3`/`st4`; bounds checks on typed elements fold away. Offset loads from a
  `RawSpan` are each bounds-checked and don't.
- A table lookup in a loop is a gather: it blocks the vectorizer. Compute instead, with arithmetic masks
  (`(v &+ 128 &- k) &>> 7`), not `if`/ternary chains: LLVM threads correlated conditions into branches,
  then reports "loop control flow is not understood".
- `SIMD16<UInt8>` on 6.4: comparisons of two vectors (`a .== b`, `a .>= b`) are one instruction (`cmeq`,
  `cmhs`), but the overloads taking a scalar (`v .== 0`, `v .>= 0x80`) compile lane by lane; `any()`/`all()`
  are inlined (`umaxv`) in some loops and out-of-line calls elsewhere. Splat scalars
  (`SIMD16(repeating:)`), or use `ByteLanes`. All fixed in 6.5-dev. The dynamic subscript is per lane on
  both. NEON `tbl` isn't reachable from Swift: use a small C target (`CBytesNEON`) with `static inline`
  intrinsics.
- LLVM merges consecutive shuffles: two rounds of `zip`s written with Swift lane initializers became
  four-source shuffles lowered to 1 `zip` and 14 lane inserts per vector. `bytes_interleave4` in C keeps
  the rounds apart with an empty `asm("" : "+w"(v))` (a standalone C version without it didn't merge, in a
  later check). Shuffles chosen by a `Bool` parameter, and vectors built from an array literal then mutated
  per lane, also become inserts (16 for the literal).
- The Base64 `tbl` kernel ends up bound by `tbl` throughput (vector unit pressure), not instruction count:
  fewer instructions didn't mean faster. Measure variants.

## Allocations, concurrency, and codegen

Allocations: package-benchmark's malloc counter with a `Thresholds/` file at 0 is the gate (names without
spaces: thresholds for names with spaces break, ordo-one/package-benchmark#373). To find a source:
`Tools/calls … --callee 'swift_allocObject|swift_slowAlloc|malloc'` statically, `Tools/runtime-count
--break swift_allocObject` dynamically, `Tools/allocations` for responsible callers.

Concurrency: find actual hops with `Tools/tasks` (Instruments' `SwiftTaskStateTable`: thread and actor per
Running interval); count executor checks with `Tools/runtime-count --break
swift_task_switch@libswift_Concurrency.dylib` (and `--who …=x0`); check suspension points statically with
`Tools/calls --target PKG TARGET PATTERN --callee swift_task_switch`. In SocketStream, 55–113
`swift_task_switch` calls per transfer turned out to be zero hops for the socket tasks.
`nonisolated(nonsending)` keeps async functions on the caller's executor. System Call Trace (`syscall`
table) counts syscalls without the breakpoint perturbation.

Enums: big `switch`es over payload enums in hot code can get poorly optimized; the MQTT fix was per-type
`init(parsing:)`/`write(to:)` with a single dispatch (`MQTT/Sources/MQTT/Framing.swift`).

Old and new code in one benchmark run (variants of a function chosen by a constant `Bool`, so one run
compares them without drift): check that each variant really is specialized. LLVM's function merging can
fold the two copies back into one `merged …` function taking the constant as a parameter, and a closure
that captures the flag is specialized once, taking it at run time: both variants then test it in their
hot loop. Look for `merged` symbols (`nm --defined-only X.o | xcrun swift-demangle | grep merged`), and pass
the constant as a literal at the inlined call inside the closure (BinaryParsingComparison's LZ4). Likewise
don't measure a new path and its reference in one function behind a run-time flag: changing one path moved
the other's register allocation (an unchanged reference went 70 → 102 K instructions). Give each its own
`@inline(never)` function over a shared `@inline(__always)` body. And compare instruction counts across two
builds of a harness with care: identical code differed by a constant ~1.3 K per iteration between them.

Rare paths stay out of line even when they're the thing being optimized: Bytes' faster short-distance
back-reference, inlined, grew DEFLATE's decode loop 15% and cost 12–14% on text, where it never runs. As a
static function taking values (Bytes' slow-path pattern), it kept its gain (−38% on pixel runs) at no cost
elsewhere. Check the hot loop's size with `Tools/loops` before and after.

`@inlinable` doesn't mean inlined: a new `BytesWriter` initializer, only `@inlinable`, was called out of line
from NativeZip's decode function (789 → 891 instructions, the writer returned through memory). Anything a
hot function calls once per entry, initializers included, should be `@inline(__always)`; check with
`Tools/calls … --callee init` after adding API.

Constant vectors: `SIMD16<UInt8>` array literals (`[0, 16, 32, …]`) inside inlinable library code compiled
to calls to `SIMD.init(_:)` in the caller's loop (Base64's decoder: 3 calls per block, then 5 per call for
its table, ~1,200 instructions); in other functions the same literals folded. Write them as `Byte16`
literals (bytes in memory order, `0x00_10_20_…`) and take `.vector`: integer constants always fold. Check
new kernels with `Tools/calls … --callee 'SIMD.init'`.

LLVM narrows loads to the lanes a shuffle uses: the first round of `uzp1`s needs only the even bytes, so a
64-byte block feeding `ByteLanes.deinterleave` was loaded as 8-, 4-, 2-, and 1-byte lane loads (`ld1.b`,
`mov.h`, `ext`): 91 instructions per block against 45. An empty `asm` on the vectors before the shuffle
(`CBytesNEON.h`) keeps the loads whole.

Shifts bind tighter than multiplication in Swift: `count &* 3 &>> 2` is `count &* (3 &>> 2)`, which is 0.
Parenthesize (`(count &* 3) &>> 2`).

Portable byte shuffles: a `SIMD16<UInt8>` built from `v[k]` picks of one vector with constant `k` (or
constant zeros), `SIMD16(v[4], v[3], …, 0)`, compiles to one shuffle: a single-register `tbl` on ARM64,
`pshufb` on x86-64 macOS (SSE2-only x86-64 expands it into a longer sequence). Bytes' `GroupShuffle` packs
and unpacks 3- and 5–7-byte groups this way with no C; a one-register `tbl` is a quarter of a 64-byte
one's micro-ops, and for iterators it beat the NEON lookups by 22–44%, so every build uses it there. Two traps, both from LLVM merging what it can see:
building the vector from computed scalars and then shuffling became one byte insert per byte (40 per
vector), and taking values out of the vector into a caller's body kept the body scalar. The portable fix
for both (no `asm` barrier) is a small stack buffer (`withUnsafeTemporaryAllocation`, no allocation):
compute values into it with a plain loop and load vectors back, or unpack into it and run the body over
it, so the plain loops vectorize on their own.

Emulating a lookup that's one instruction on one CPU is no portable fallback: Bytes' 64-byte `tbl` shuffles,
emulated a lane at a time in C, ran 37–113x slower than the NEON build and 15–54x slower than the plain
Swift loops. Gate such algorithms on the instruction being there (`ByteLanes.isLookupVectorized`), and
measure the other builds (`Bytes/bench portable`, `portable-no-c`; `BytesCompression/bench` for the codecs).

Table lookups in a `Span` lose their bounds checks only while the optimizer knows the count: 256-entry
spans for a CRC's byte tables folded the checks in one loop and not another, and a precondition stating
the counts fixed that loop and made the other spill and check again. For hot tables, pointers into
borrowed storage, with the reason in a comment (Bytes' `CRC32._Tables`).

On M3, NEON `ld4`/`st3` didn't beat `uzp` and `tbl` shuffles for Base64 decoding (C, 12.9 against 12.5
GB/s): the loop is bound by vector-pipe micro-ops, and each `tbl`/`tbx` costs one per table register. Count
those (a 64-byte `tbx` is 4) when choosing a lookup: Base64's decoder went from a 128-byte table (`tbl` +
`tbx` on 64 each) to an 80-byte window (64 + 16), 69 to 61 micro-ops per block, +11%.

Closures passed to a generic `throws(E)` parameter: unannotated, `{ x in … }` is inferred as
`throws(any Error)` (Swift 6.4, without `FullTypedThrows`), and such a closure wasn't inlined into Bytes'
array builder: the writer went through memory, +3% instructions. Annotated `{ (x) throws(BytesError) in … }`,
it was inlined. An overload taking only `throws(BytesError)` doesn't fix it: the unannotated closure still
infers `any Error`, then fails to convert. Annotate the error type of closures in hot code. (The builder
itself now reserves an empty array and appends, through the standard library's specialized
`append(addingCapacity:)`, where both forms measure the same.)

The standard library's `[UInt8](capacity:initializingWith:)` (the `OutputSpan` initializer) and
`init(unsafeUninitializedCapacity:)` allocate through an unspecialized function: ~500 instructions and ~27
ns per array more than `reserveCapacity` then `append(addingCapacity:)`, or `Array(UnsafeRawBufferPointer)`,
at any size. For small arrays in hot code, use those.

## Compression and crypto

Details: `Bytes/Benchmarks/RESULTS.md`, `SocketStream/RESULTS.md`.

- **Compression bugs often show only as size.** Matches are verified, so a broken match finder still
  round-trips: DEFLATE's 16-bit positions rebased on `position - base == 32768`, positions that weren't
  inserted (a flush's last bytes) stepped over it, and every match after was lost (14% → 62% after 26 MB of
  a socket stream). Use `>=` for boundary checks, and test long streams with flushes against one-shot size.
- **Pick an adaptive path by what the optimization saves, measured, not a proxy.** Brotli's tag filter
  (8 extra hash bits per bucket entry, 16 compared at once) was 17–30% slower on text and 35% faster on
  x-ray. Copied fraction and average match length didn't predict it; the entries the tags rule out did
  (text 3–6 of 16, binaries 10–14). Sampled every 32nd search, decided per meta-block: best of both.
- **Specialize hot loops on a constant, as a copy:** Brotli quality 1's one-entry table ran through the
  bucket code's loop, 7–10% more instructions. Two `@inline(never)` wrappers over an `@inline(__always)`
  body with a constant `Bool` fixed it (check for `merged` symbols, above).
- **Reused state carries stale entries.** A reset that keeps a table by moving the position base leaves
  every old entry out of range but still scanned: check the newest entry first (a 1.6 KB stream −24%).
  Breaking out of the scan loop instead cost large inputs 3–5%.
- **Vector code needs independent chains, not just lanes.** ChaCha20 on four blocks (`SIMD4<UInt32>`) was
  four dependent quarter-round chains, the vector pipes half idle; eight blocks (`SIMD8<UInt32>`, all 32
  registers) +36%. For scalar multiply chains, fewer wide products: Poly1305 in radix 2^64 (4 + 2
  products per block) against 2^44 (9), +12%.
- **`a.f(g(&a))` reads `a` before `g` mutates it:** `Array(wire.prefix(send(into: &wire)))` copied the old,
  empty array (the inout access made a copy-on-write). Take the result into a local first.
- **Never pass a `throws(E)` closure to an untyped generic `rethrows` API** (`Array.withUnsafeMutableBytes`,
  `withUnsafeBytes`, `func f<R>(_: () throws -> R) rethrows -> R`). Swift 6.4.2 throws the wrong error,
  silently: the closure throws an `any Error` box as an `E`, and the caller catches the box's address as the
  enum (a `BytesError` printed `()`). With a `Void` or tuple result the compiler crashes instead.
  `~/Scratch/swift-bugs/25-…`, swiftlang/swift#90291. Use Bytes' `array.withOutputRawSpan { … }` (or
  `array.mutableSpan.withUnsafeMutableBytes`), which are generic over the error type and keep it. A span of
  a class instance's stored array lasts only for that property access: bind the array to a local `let` (a
  retain, no copy). A `~Copyable` stored property (a `ByteBuffer`) can't be bound that way: pass it `inout`
  to a function that does the work.
- **Move bytes with Bytes' helpers, not `withUnsafeMutableBytes` and `copyMemory`** (`Bytes/Sources/Bytes/
  Buffers.swift`): `OutputRawSpan.append(copying:)` and `withFreeCapacity { span, written in … }` (a
  `MutableRawSpan` over the free capacity, counting what the closure reports); `copyBytes(from:toByteOffset:)`
  and `copyBytes(within:toByteOffset:)` (overlapping) on `MutableRawSpan` and `MutableSpan<UInt8>`;
  `[UInt8].withOutputRawSpan(overwritingFrom:)`; and `ByteBuffer`, a buffer filled at the end
  (`fill`, or `receive` from an async source such as a socket) and drained from the front, compacting below a
  threshold. Moving the codecs, TLS records, `Pipeline`, and SocketStream onto them changed no instruction
  count beyond the reported resolution (`Bytes/Benchmarks/RESULTS.md`, 2026-11-16). Two traps: `[1, 2, 3].span.bytes` is an `[Int]`'s 24 bytes (type the literal `[UInt8]`), and a sync
  method and an `async` overload of one name taking a `throws(E)` closure are ambiguous from async code
  (hence `fill` and `receive`).
- **Nonce reuse hides in `reset()`.** A TLS sealer reset with the same keys must not restart its record
  sequence; the opener gets `reset(sequence:)` to replay records in tests and benchmarks.
- **`@inline(__always)` is a hint; `@inline(always)` is a guarantee.** The SIL inliner declined Brotli's
  `@inline(__always)` match search into the parse loop ("Not profitable to inline … cost = 785" in
  `Tools/remarks --passes sil-inliner`) once the loop grew, and LLVM then found it "too costly": quality 5
  ran 2–8% more instructions. `@inline(always)` (Swift 6.3, SE-0496) inlined it. After growing a hot loop, check its
  callees with `Tools/calls`.
- **Byte-only formats use `AlignedBytesReader` and `AlignedBytesWriter`.** These are `GenericBytesReader` and
  `GenericBytesWriter` in the `ByteAligned` mode: the same byte-level API, with a bit offset that's the constant
  0.
  - Measured: MQTT encode −6%, parse −1 to −3%, Base64 encode −2 to −8% on short inputs, DEFLATE decode −2
    to −4%.
  - Builders: `[UInt8](alignedByteCapacity:)`, `withAlignedBytesWriter`. `String(utf8Capacity:)` gives an aligned
    writer.
  - Keep `BytesReader`/`BytesWriter` for sub-byte fields in the stream. `Byte` and its bit fields work in both.
  - Out-of-line helpers on the cursors belong in the `BitAddressable`-constrained extensions, so they aren't
    generic. Check new ones with `Tools/calls … --callee metadata`.
  - One exception measured: QOI's run-filling decoder ran 54% more instructions with the aligned reader. LLVM
    nested its fill loops inside the pixel loop, so it keeps `BytesReader`. Measure when switching a hot loop.
- **A safe helper's one check per call can cost more than the work in a hot loop.** Measure before moving
  a hot loop onto a checked core API.
  - Bytes' `commonPrefixLength` checks its bounds once per call (one sign test of the bounds ORed together,
    about eight instructions). Called per match candidate, it cost the compressors 3–18%.
  - `BitWriter.flush()`'s capacity check cost the encoders 0.2–1.7%.
  - Both have `@unsafe` forms (`unsafeCommonPrefixLength`, `unsafeFlush`) for loops that prove their bounds
    once per block. The safety argument goes in a comment at the call site.
  - Fixing `BitBuffer`'s bit order at compile time saved nothing: the run-time `let` folds wherever the buffer
    is inlined. (Brotli's decoder ran 1–2 K more instructions on 1.6 KB streams with `BitBuffer.rewind(to:)`
    than with a new buffer, inlined or not, cause unknown: it keeps the new buffer.)
- **Hot decode loops keep their state in locals.** Brotli's bit buffer passed `inout` to a function that
  wasn't inlined lived in memory for the whole loop (and its bit order was tested at run time): copy it into
  a local, pass values, and store it back after. Masked indices (`types & 0xFF`, `context & 0x3F`) let span
  checks fold; Huffman tables built from only the used symbols, sorted, cost in proportion to them. Together
  20–42% faster across the corpus, 1.6 KB streams the most.
- **Truncated input looks like data.** A bit reader's zeros past the end can decode as a valid but wrong
  symbol (DEFLATE's code-length code 16 at index 0, "repeat the previous length", threw `invalidValue` when
  the input ended 8 bytes into a dynamic header): when a decoder rejects a value, check `isOverrun` and ask
  for more input instead. Find such bugs by recording a stream's calls and replaying them cut at every point.
- **Copies stop at the data's end, not the buffer's.** A parse whose lazy step reused `maxLength - 1` from
  the first position let a second delay's copy run a byte past `dataEnd`. Sequentially that read past the
  input (unchecked loads); in a parallel chunk, the next chunk's bytes matched and the stream decoded a byte
  long. Random test inputs never triggered it: build inputs that force the path (Bytes'
  `copiesStopAtChunkEnds`), and check parallel outputs with an independent decoder on real corpora.
- **Parallel compression: avoid rounds.** Rounds of one chunk per lane with a barrier after each lost
  0.1–0.7 ms per round to thread wake-ups and cores still at low clocks, plus the serial copy of the round's
  output. One `concurrentPerform` (or task group) per call, workers taking the next chunk, output handed to
  slots by swapping buffers and copied in order by whichever worker finishes the next chunk
  (`ChunkScheduler`): 8–22% faster with two rounds, 22–41% with four, even with one (interleaved; across
  benchmark runs these rows swing 10–30%, so A/B parallel changes in one process). Keep chunks a whole
  number per lane (39 chunks on 24 lanes take as long as 48). State reused across calls must be reset per call: a slot still naming chunk 0 from the last call
  looked ready. Task groups beat `concurrentPerform` by up to 10% here; async APIs that take `inout`
  storage are `nonisolated(nonsending)` (otherwise `@concurrent`, and callers must send `self`).
- **Extracting files: the kernel is the limit** (`NativeZipArchive/Benchmarks/RESULTS.md`, step15). Small files
  cost `open`, `write`, `close`, and metadata syscalls (decoding was 2%), and APFS creation contends beyond about 8
  writers (12 or more got slower, 24 took 3x as long). Writes to one file are serialized: parallel `pwrite`s of a
  1 GB file gained nothing, and parallel copies into a shared mapping of it were 1.4–3x slower. What helped:
  overlapping serial planning with the writes (a queue filled while planning, −17% on 20,000 files), one pool
  for several archives (8 archives of one large entry each, 4.6x), working in cache-sized pieces (checksum
  8 MB, then write it: −29% for 1 GB stored), and setting times and mode in one `fsetattrlist`. Put benchmark
  output in a `*.noindex` directory: Spotlight indexing what you extract loads the machine.
- **Payload structs with resilient fields (`Date?`) copy through value witnesses** (`swift_cvw_initWithCopyImpl`
  in profiles): jobs that are queued, sorted, and handed between tasks are cheaper as final classes.

## API design and code generation (2026-11-17)

The proposals pass; numbers in `Bytes/Benchmarks/RESULTS.md`.

- **Check a new API's codegen from another module** (a throwaway package depending on the dev tree, `@inline(never)`
  probes beside hand-written equivalents, `objdump`): LLVM merges identical functions, which is the proof. Named bit
  fields (`flags[ConnectFlags.userName]`) matched hand shifts; a `BitPattern` literal folded to its two masks only
  with `@inline(__always)` on both initializers (otherwise a run-time parse per call).
- **The standard library's `ByteOrder.==` is a call** (derived `==` of any other module's `@frozen` enum is:
  `~/Scratch/swift-bugs/26`). `switch` over the order instead; a byte-ordered writer went 71 → 53 instructions.
- **Store a checked value unmasked.** An enum field setter with `assert` + mask cost MQTT's PUBLISH encoding 0.8%;
  `precondition(raw <= mask)` then an unmasked store folds both away when the enum's raw values are visible.
- **An empty default closure isn't free, and compilers disagree about it.** MQTT's properties validation with a
  `visit: { _ in }` parameter cost 2% under Xcode's compiler; forced inline, it gained 1% there and cost SocketStream
  (PR toolchain) 10%. Give the plain path its own body; force-inline only the variant that needs it.
- **Generated code needs `@inline(__always)`.** `@BinaryRecord`'s `init(parsing:)` stayed a call (the 17-field record
  returned through memory): 297 K against 199 K instructions for the same hand-written parser. Forced inline, equal.
- **Moving code to another module can cost instructions even when it's inlined.** `HuffmanCodeBuilder` in Bytes
  instead of BytesCompression: +2 K per 1.6 KB Brotli stream with `@inlinable`, `@inline(__always)`, and
  `@inline(always)` alike; it went back. Benchmark every move.
- **Stitch scalar work into vector loops.** Poly1305 (integer multiplies) between ChaCha20's eight-block rounds
  (vector, all 32 registers): sealing 1 MB −40% time, 1.52 → 2.50 GB/s, instructions barely changed.
- **A cheaper mask isn't a cheaper loop.** `ByteMatches.nibbleMask` (one `shrn`, from plain Swift) beats `bitmask`
  for finding the first lane, but Brotli's tag filter walking 4-bit slots ran 2.7% more instructions than with the
  one-bit gather.
- **Spans can't be captured through two closures** ("lifetime-dependent variable escapes its scope"), nor borrowed
  from a property while another property is mutated in a closure: pass both as parameters to a static function
  (TLS sealer's `ByteBuffer`s).
- **Overloads and literals:** a generic `write(_: some FixedWidthInteger, as:)` beside `write(_: T.Integer, as: T)`
  takes integer literals (they default to `Int`) unless `@_disfavoredOverload`; a bare `writer.write(7)` is ambiguous
  between `Byte`, `UInt8`, and `Int8`, which is right: state the width.
- **`.macro` targets need `import CompilerPluginSupport`**; without it the manifest fails as a type-check timeout
  (`~/Scratch/swift-bugs/27`).
- **Cross-toolchain checks:** SocketStream builds with a PR toolchain whose inliner differs; a change that helps MQTT
  under Xcode's compiler can hurt SocketStream. Track both.

## The 2026-11-18 pass

Zstandard, native crypto and TLS, parallel sealing; numbers in each package's RESULTS.md.

- **A count check is one unsigned compare.** `UInt(bitPattern: n) <= UInt(bitPattern: remaining)` rejects negative and
  too-large counts at once; `n >= 0 && n <= remaining` cost BinaryParsingComparison's LZ4 2% in instructions.
- **`InlineArray` passed `borrowing` can be copied at every subscript.** The zstd decoder's FSE spreading loop copied a
  512-byte table (`memmove`) per access: 16,000 copies per 4 KB frame, 22% of its time. Hot tables go in raw memory
  the decoder owns (a workspace), indexed through a pointer, with the safety argument in a comment. Again 2026-12-20:
  Brotli's fragment encoder passed its four code tables (`InlineArray<256|128, …>`) `borrowing` to the command
  writer, and the loop made 6 `memcpy` calls per command: 8.7× Google's instructions on x-ray. Passing each table's
  `span` instead (a `Span` parameter, lookups `[unchecked:]` after one count precondition) made it 0.85× Google's;
  `Tools/calls --callee memcpy` on the hot function finds it.
- **An out-of-line `mutating` call makes its struct live in memory for the whole loop.** The zstd bit reader's reload
  (and Brotli's bit buffer before it) kept the reader spilled while one cold path called a `mutating` method on it:
  make such helpers static functions that take values and return them.
- **Lane-mask tricks need varied test data.** `ByteMatches.nibbleMask` shifted bytes right before narrowing, so odd
  lanes reported bit 3: bytes like `0x70` matched. Tests with one filler byte never showed it. Spread the high bit
  first (an arithmetic shift by 7), and test with varied bytes around each match.
- **`~Copyable` members made on first use:** an `Optional`. `x!.mutate()` works in place, but `x!.property` in a read
  consumes the optional ("cannot partially consume 'self'"): borrow with `switch x { case let .some(y): … }`
  (SE-0432). NativeZip's staging buffer and streaming decoder are made this way, on the first encrypted entry. A
  benchmark that makes its decoder inside the measured closure then counts that first-use setup as per-iteration
  mallocs.
- **Records are independent once their sequence numbers are fixed.** TLS sealing in parallel: full records have known
  sizes, so each lane seals its records straight into their places in the output (`concurrentPerform` over pointers
  in an `@unchecked Sendable` wrapper). 3.6–3.8x on 4 lanes, 5.8–6.9x on 8. Opening isn't symmetric: a record's
  plaintext length (inner type and padding at its end) is known only after decrypting it.
- **Register pressure beats instruction choice:** ChaCha20's rotate by 8 as a `tbl` byte shuffle (one instruction
  instead of shift and insert) took the eight-block double round from 264 to 323 instructions, from spills of the
  shuffle's table. Reverted.
- **A shuffle-heavy SSE kernel isn't a NEON kernel.** Base64's reshuffling encoder (one-register `tbl`s, then shifts
  and masks per 32-bit lane) was 75 instructions per block against the deinterleaving kernel's 32, which LLVM folds
  into `st2` stores. Per-lane shift amounts on `SIMD8<UInt16>` compiled to split halves (143); lane picks across two
  vectors became byte inserts unless written as a contiguous run (one `ext`).
- **Bytes' crypto types share CryptoKit's names** (`SHA256`, `HMAC`, `HKDF`, `AES`, `HashFunction`): qualify with the
  module in code importing both (`CryptoKit.AES.GCM`).
- **Don't take `.span` of a throwing call's result directly**: at `-Onone` the LLVM verifier crashed
  (`~/Scratch/swift-bugs/28`). Bind the result to a local first.
- **Test reads that end exactly at the data's end.** `read(_:asciiDigits:)`'s two-load path lacked a `count > 8`
  condition, so short reads near the end loaded 8 bytes past the data (unchecked loads); every test with bytes after
  the field passed. Every fast path with wide loads gets a test whose input ends where the field does.
- **`pointwiseMin`/`pointwiseMax` on `SIMD16<UInt8>` are calls** (Swift 6.4): use a vector comparison
  (`a .<= b`, one `cmhs`/`cmhi`) and `replacing(with:where:)`.
- **ASCII tags fold:** `Byte4(ascii: "IHDR")` (`@inline(__always)`, a `StaticString` read in a loop over the
  constant width) compiles to the same code as the hex literal; LLVM merged the two benchmark functions. A
  `static let` of it would still be lazily initialized.

## Apple Encrypted Archives and the LZMA decoder (2026-11-18)

NativeAEA/RESULTS.md, Bytes' RESULTS.md; format in NativeAEA/FORMAT.md.

- **APFS file creation peaks at about 4 threads** (46,000 small files a second) and slows beyond 8, in one directory
  or many: the contention is in the file system. Keep CPU work (compression) outside a semaphore around the calls;
  extracting Xcode went 11.4 → 9.0 s with 24 writers and at most 6 in the kernel (Apple's `aa extract`, 32 threads
  in the kernel: 47 s, 347 s of system time). Instrument the stages (time per call kind, summed) before guessing.
- **Creating entries relative to an open parent wasn't faster** than paths from the destination (3% slower: the
  name cache makes lookups cheap, and opening each directory is one more call). Deep paths cost ~20% in a
  microbenchmark but not in the pipeline.
- **Setting an extended attribute checks the file's mode, not the descriptor's**: `fsetxattr` on a file created
  0444 fails with `EACCES` even with the descriptor open for writing. Create owner-writable, `fchmod` at the end.
- **APFS compression (`decmpfs`) is three calls after `open`:** the resource fork (`fsetxattr("com.apple.ResourceFork",
  position)`), `com.apple.decmpfs` (16-byte header, data inline when small), `fchflags(UF_COMPRESSED)`. Chunks are
  64 KiB, 0xFF + raw bytes when they don't compress. `clonefile` keeps all of it but was slower than creating (23,000
  a second on 4 threads, one source).
- **A pool of slots that jobs hold until they finish waits on the queue's latency**, not the work's: 4 large-file
  slots made the walker wait 6.0 s of 9.0 s, because a piece's job sat behind 16,000 queued small files. Size such
  pools for the queue.
- **Overwrite consumed input in place** to compress pieces in parallel without memory: each 64 KiB chunk's output
  moves back over the piece's own consumed bytes while the output stays behind the unread input (it can grow by a
  byte per chunk), falling back to a buffer when it would catch up.
- **Shared mutable state the walker reads to decide reference handoffs is a leak**: a writer cleared a large file's
  fork type while the walker used it to decide whether to pass a buffer reference on; the reference leaked and
  `DispatchSemaphore` trapped at deinit (freed below its initial value). Keep the decider's own copy.
- **package-benchmark's malloc interposer traps on thread exit** (`count_free` → `_tlv_get_addr` → `calloc` in
  `_pthread_tsd_cleanup`): benchmarks that start threads can't count mallocs. Count them in single-threaded ones.
- **`aea` rejects some PEM keys**: a P-256 private scalar with a leading zero byte (1 in 256) DER-encodes in 31
  bytes, and `aea` fails with "Error parsing PEM blob". CryptoKit's PKCS #8 PEM isn't accepted at all; use
  `openssl ecparam -genkey` and check the octet string is 32 bytes.
- **`aea decrypt -o -` doesn't write to stdout**: it writes a file named `-`.
- **LZMA decoding (the decoder agent):** LLVM turned a range coder's `one ? 1 : 0` into a branch that mispredicted
  half the literal bits; the bit from the borrow (`(UInt64(code) &- UInt64(bound)) >> 63`) cut cycles 20%. Load both
  children's probabilities (adjacent `UInt16`s, one 32-bit load) while the parent bit decodes (−14%). `x < 1 << 24`
  compiles to `lsr`+`cmp`; a threshold in a register is one `cmp` (−5%). The normalization branch predicts well:
  every branchless form was 2–10% slower. CRC-64 by `pmull` folding: 24–41 GB/s against a table's 2.2.
- **Destructive shell sequences:** `perl … > new && diff …; cp new file` copied an empty file over a source file when
  the script failed to compile (the `;` ran `cp` anyway), and the new package wasn't in git yet. Chain every step
  with `&&`, or use Edit.

## Apple's formats, curves, and running five agents at once (2026-11-18)

NativeAEA/RESULTS.md, Bytes' and BytesCompression's `Benchmarks/RESULTS-*.md`.

- **CommonCrypto's CTR mode (`kCCModeOptionCTR_BE`) counts only the block's last 8 bytes**, wrapping with no carry
  into the first 8 (checked from an IV at 2⁶⁴ − 1). Apple Encrypted Archives use it: `AES.Counter(bigEndian64BitCounterIn:)`.
  The difference from a 128-bit counter shows only when the low word wraps, so test IVs about to wrap.
- **Undocumented Apple codecs can be read from libcompression**: `ipsw dyld extract` pulls the dylib from the shared
  cache; its local symbols (`_rav_decode_buffer`, `RavGetLitLamContext(unsigned char)::lut`) name the functions and
  tables. Transcribe to a C reference first and check it decodes Compression's output exactly; then write Swift.
- **Generic standard-library SIMD conversions are inlined only while they have few callers**: `SIMD8<UInt16>(
  truncatingIfNeeded:)` in LZBITMAP's decoder was inlined until the LZFSE and LZVN encoders, in the same module,
  used SIMD conversions too; then it stayed a call (6 per 16 groups), and decoding ran 12–15% more instructions
  with no change to the decoder's file. Found by bisecting the module's files in a copy of the package. In hot
  code, widen with a byte zip (lane picks of two vectors: `zip1`/`zip2`) and narrow with Bytes' `_lowBytes`
  (`Builtin.trunc`: one `xtn`, or `shrn` after a shift); picking even bytes to narrow was merged by LLVM into
  lane moves. Recheck hot loops with `Tools/calls --callee 'specialized SIMD'` after adding code to their module.
- **An encoder's output can depend on the room it's given**: Compression's LZBITMAP (and Bytes' copy of it) needs
  working room beyond its result, so a chunk given exactly its own size can fail, or come out larger, where 64 KiB
  of room compresses it. `aa extract` gives every APFS chunk 64 KiB; giving each its own size left 1,604 of Xcode's
  files stored differently. Compare stored bytes, not just storage forms, and find such rules from the data (fit
  the rule against every file: NativeAEA/RESULTS.md, 2026-11-19).
- **Probe a decoder with crafted streams, and expect two rule sets**: Compression's LZBITMAP decoder has a fast loop
  and a careful one for a chunk's end, which disagree on corrupt input. Its buffer API also stops once the output
  is full and returns that count, so it "decodes" streams missing their end; 0 is its only failure.
- **Vectorize independent work, not a dependent chain**: Salsa20/8 as `SIMD4<UInt32>` diagonals was clean
  `vector128` code and 3x slower than scalar (each step 4 dependent vector instructions). And SLP turns a scalar
  kernel's 16 loads or stores into vector ops with lane moves: load and store `UInt64` pairs (−6%); check with
  `Tools/loops --forbid mov.s,fmov,ins,umov`.
- **Write out fixed-count loops of multi-limb arithmetic**: LLVM left Montgomery's row loop rolled with the
  accumulator in memory (P-384 −13% time written out). A field multiply that wins alone (wide integers, special
  reductions) can lose inlined into point formulas: measure the whole operation. Constant-time ladders: Jacobian
  formulas with the special cases selected by masks beat complete formulas (−28%).
- **Spans and Swift Testing**: `#expect`, `#require`, and `Optional.map` don't take `~Escapable` values (compute a
  `Bool` first, use `if let`). `array[i].span` is a temporary's (bind `let x = array[i]`), and so is the span of a `let`
  assigned inside a `switch` ("lifetime-dependent value escapes its scope"): bind it to another constant.
- **Typed throws**: `do { } catch` around a typed-throws call boxes the error (`swift_allocError`) unless written
  `do throws(E)`.
- **C references in SwiftPM build at `-Os` without `NDEBUG`**: their asserts stay in (lzfse's cost 18%): set
  `cSettings: [.define("NDEBUG")]` before comparing. Elliptic-curve code in debug is hundreds of times slower.
  (Release tests with `@testable` needed `-Xswiftc -enable-testing`; since 2026-11-25 no test uses `@testable`.)
- **`Darwin.membership` is an explicit submodule** (`mbr_identifier_to_uuid` for ACL qualifiers): `import
  Darwin.membership`, no shim needed.
- **`aa archive` hangs on a FIFO in the tree** (it opens it to read). `pbz` blocks have no checksums: damage to a
  stored block isn't detected (by `aa` either); test corruption on a compressed block.
- **The first URLSession request to a new domain waits on a security prompt** (the program hangs, curl doesn't): tell
  the user to look for it, as for the attach prompt.
- **zsh's `status` is read-only**: `local status=$?` aborts a zsh script; name it `rc`.
- **Agent worktrees stay locked by the parent session** (`git worktree remove` refuses: "locked working tree, lock
  reason: claude agent"): once the agent has finished and its files are merged, `git worktree unlock` then remove.
  Before removing old worktrees, compare each changed file's added lines with main, not just whole files.
- **Five agents benchmarking under one lock**: their timed runs queue (an hour of a three-hour task was waiting), and
  each run still meets the others' builds. Judge by instruction counts during the work; time on an idle machine after.

## Xcode's `.xip`, bzip2, RSA, and Compression's LZVN (2026-11-19)

NativeAEA/XIP-REPORT.md, FORMAT.md §4, Bytes' RESULTS-rsa.md, BytesCompression's RESULTS-bzip2.md and
RESULTS-lz4-lzfse.md.

- **Find an Apple tool's storage rule from every file, in its units.** `xip --expand` compresses files over 16 KiB
  that aren't PNGs when the fork saves a fifth of the **4 KiB blocks** (`ceil(fork/4096)×5 ≤ ceil(size/4096)×4`); by
  bytes, ratios from 0.787 to 0.864 went both ways. `aa extract`'s rule is in bytes (93%). The room differs too: `xip`
  gives each LZVN chunk only its own size (LZVN needs 1–10 bytes beyond its stream, so 42 short last chunks were stored
  raw where 64 KiB of room compressed them), `aa` gives every LZBITMAP chunk 64 KiB.
- **`fchflags(UF_COMPRESSED)` sets the file's modification time to now**: set times after the flags (and locking flags
  after the times).
- **Compression's LZVN (0x900) is the open lzvn reference with another hash**: `((v & 0xFFFFFF) × 0x9E3779B1) >> 18`
  against the reference's `× 4161 >> 12`, and every room check the reference's (1–10 bytes beyond the stream; under 8
  bytes of input it returns 0). Compression's LZFSE differs from the reference in one constant (pending literals pushed
  past 945, not 2,520). Read the library's code (`ipsw dyld extract`, Binary Ninja) and check a patched C reference on
  every corpus file and capacity before writing Swift; Bytes' encoders now match both byte for byte.
- **A `.xip`'s signature is RSA PKCS #1 v1.5 of the TOC checksum itself** (the 20 SHA-1 bytes as the `DigestInfo`
  digest), chained to the 2006 Apple Root CA; check the certificates' validity at the TOC's `creation-time`. This
  macOS's `xar` no longer signs (`--sign` is gone): tests write their XAR archives in Swift and sign with `openssl
  pkeyutl`.
- **APFS spends ~280 µs of kernel CPU on every `linkat`** (first or later link, plain or compressed file, measured
  alone): Xcode's 26,000 later names cost 2.6 s on 6 threads, and links made during the writes slowed the writers by
  as much. Hard links are the xip's largest serial phase.
- **bzip2 decoding**: a nested function that captures the decoder's state is heap-boxed (7 allocations a block); hot
  loops with any call spill their registers; loading the bit buffer's refill one symbol ahead takes a load off each
  symbol's critical path; the inverse BWT (a dependent load per byte) runs 24 interleaved walks of ~1 KB segments.
- **A program blocked in `open` at 0% CPU on a file in ~/Downloads (or Desktop, Documents; why example files are in
  `~/Scratch` now) waits on a privacy
  prompt**, whatever binary opens it, tests included (a `.enabled(if:)` trait that lists the folder blocks too): tell
  the user to look for it. A `gtimeout`ed `swift test` can leave `swiftpm-testing-helper` behind: find it by its
  `--test-bundle-path` and kill it by PID.

## Threads to structured concurrency (2026-11-19)

NativeAEA/RESULTS.md, ARCHITECTURE.md §9.

- **Mark internal async functions `nonisolated(nonsending)`**, and the public entry points `@concurrent`: without it
  NativeAEA's walker made about 4 `swift_task_switch` checks per entry (21,374 → 1,481 for 1,001 files).
- **Waits are `Mutex` state plus a continuation, taken synchronously under the lock when nothing has to wait**; check
  again under the lock inside the continuation's body, remove a waiter under the lock, resume it outside. A
  `CheckedContinuation` allocates per wait: `UnsafeContinuation` in release builds for waits that happen per file.
- **One `withTaskCancellationHandler` per operation** that closes the pools and queues (every waiter wakes) beats a
  handler per await; workers still drain queued jobs after a failure, to release what the jobs hold.
- **CPU-bound tasks filling the cooperative pool didn't starve the others** (32 decoders, one walker, 24 writers):
  yields and priorities measured no different. Measure before adding an executor.
- **An async main task runs at priority 21**, not user-initiated: start the work in a `Task(priority:)`, or escalate
  the current task (`withPriority`), never a child task with a priority (it runs at its parent's: 2026-12-11, "A
  child task can't be raised").
- **`sending` closures can't append to a caller's local** that's read afterwards; a plain closure parameter can.
- **A buffer sized for the largest item stays resident at that size**: `madvise(MADV_FREE_REUSABLE)` past a floor
  after each use, `MADV_FREE_REUSE` before (32 read buffers of 16 MiB: −170 to −230 MB, no system time).
- **`stat`'s block counts of freshly extracted `decmpfs` files vary run to run**: compare contents and sizes.
- **`xargs -P` interleaves its children's output lines**: hash files serially, or one output file per process.

## Bytes cleanup (2026-11-19, later)

Bytes' RESULTS.md.

- **Offload synchronous work with a `@concurrent` function taking a non-escaping `@Sendable` closure**
  (`BytesAsync`'s `perform(_:)`, `ByteTransform.concurrently()`): off any actor, no thread switch from a nonisolated
  task, nothing allocated. DEFLATE level 1 in 64 KiB calls: same time as in place, a Dispatch queue hop +7%. A generic
  `@concurrent` function called on a type parameter warns that its conformance "may be isolated" under
  `InferIsolatedConformances`, even with `SendableMetatype`; the closure form doesn't. APIs that borrow caller storage
  (`inout`, spans) stay `nonisolated(nonsending)` and move only their workers off the caller.
- **Values mutated by `@inline(__always)` nested functions can stay in memory behind `swift_beginAccess`**: SHA-512's
  state and schedule as captured variables cost 12 access checks a block (638 instructions); as structs with mutating
  methods, 519, then 489. Prefer structs with mutating methods to nested functions over captured `var`s in kernels.
- **A table that becomes a compile-time constant can make LLVM rematerialize its address in the loop**: CRC-32's
  literal tables (no more `swift_once`) cost 64-byte checksums +10.7% until the inner update was `@inline(never)`
  (the address opaque again). Measure after removing a lazy global, not just `Tools/calls`.
- **Literal `static let` arrays and `InlineArray`s are statically initialized** (no `swift_once`): only computed
  initializers (`(0..<n).map`, closures) are lazy. Check with `nm` (no once token) or `Tools/calls --callee swift_once`.
- **A stitched decrypt-and-authenticate must restore the buffer on a bad tag** (re-encrypt with the same counter):
  AES-GCM open in one pass, −12% instructions, TLS open −14%; every forged case leaves the buffer byte-identical.

## A second machine (M1 Max, 2026-11-19)

`Writeups/M1-Max-vs-M3-Ultra.md`, `Bytes/OPTIMIZATION.md`, Part III "The second machine".

- **One core is the clock** (1.31x time for 1.25x clock, over 773 benchmarks with identical instruction counts); more
  cores change parallel work by the lane count. Keep Instructions beside times when comparing machines: they show whether
  the same code ran.
- **After moving to new hardware, re-run something unchanged on an idle machine first.** Spotlight/`mediaanalysisd` were
  indexing the new files during the first runs; one memory-bound row read 2.2x slow. A standalone probe (a C copy of the
  kernel, or a plain Swift loop over the API) that disagrees with a benchmark row is the signal. `TestData/` has a
  `.metadata_never_index` marker for this.
- **`udot` (FEAT_DotProd) was the unused instruction:** Adler-32's two sums are dot products against ones and against
  64…1, 1.9x faster than the 16-bit Swift SIMD version (57 GB/s, within 10% of libdeflate). Swift SIMD has no widening dot
  product; a `static inline` C wrapper (`bytes_crc_udot`), loop in Swift.
- **Efficiency cores:** queue-fed workers gain from them (the DEFLATE encoder 3–9%, the decoder 7–12% once it took
  segments from a queue); statically split work loses (the decoder with one even segment per lane: 20–35%, because one
  segment lands on a slow core). "Lanes = performance cores" suits only the second kind.
- **Measure a core's instructions rather than assuming** (`Tools/cpu-probe insn`): on the M1 Max, `tbl` with 3 or 4 table
  registers is 2–3 vector slots and `tbx` one per register (4: 8 cycles of latency); 1–2 `tbl` registers are full speed;
  `udot`, `pmull`, `aese` run 4 a cycle at 3 cycles of latency, and `aese`+`aesmc` fuse (3 cycles a round).
- **A throughput probe needs latency × rate independent chains:** the first M1 Max probe had 8, so every 3-cycle
  instruction read 2.7 a cycle instead of 4, and two conclusions built on it were wrong (Adler-32 "bound by `udot`",
  AES-CTR "90% of the bound": it is at the bound of its eight round chains, and 12 blocks could reach about 1.5x).
  Calibrate cycles with a dependent scalar `add` chain (1 cycle); a vector `add` reading 2.00 cycles confirms it.
- **Change a parallel splitter, sweep the corpus:** the decoder's four segments per lane rejected its speculation on one
  stream (mozilla level 1) at 6 of 16 lane counts, sequentially 7x slower; the benchmarks' inputs never hit it. Check
  `lastSegmentCount` over every corpus file and lane count.
- **A throughput probe needs latency × width independent chains** (12 for a 3-cycle instruction on four pipes). The M1 Max
  probe used eight and read 8/3 = 2.7 a cycle for `udot`, `pmull`, `aese`: its own limit (the M3 Ultra reads 2.7 with 8
  chains, 4 with 16; 2026-11-20). Measure with `Tools/probe` (below), which takes the best of 8, 16, and 24.
- **Break a latency bound with chains that nothing carries, not more accumulators.** Adler-32's `udot` loop was bound at
  3 cycles per 64 B by `udot`'s latency *and* by its `prefix` adds (one per byte-sum accumulator a block); 16
  accumulators doubled the adds (+3%). Computing each 128-byte step's byte sum as one `udot` chain from zero, folded in
  with two carried adds, took 19 vector operations per 128 B and 1 MB from 76 to 101 GB/s. Count every vector operation
  (adds, `movi`) against the pipes, not just the expensive instruction, and check both bounds before adding accumulators.
- **Compare machines with `Tools/probe`, not one-off probes** (`Tools/probes/README.md`): `Tools/probe all` on each, then
  `Tools/probe compare`. It takes the best of 8, 16, and 24 chains (on the M3 Ultra, three-source instructions like
  `eor3` fall to 2.8 a cycle at 24) and calibrates the clock next to each instruction (a P cluster's clock moved
  3.6–4.06 GHz under load; a cold first calibration made the first M3 probe's latencies 3% low).
- **Compare instruction counts only between rows measured with the same metrics.** Rows that also counted mallocs (the
  interposer active) read about 700 fewer instructions per sample on 1–100 K-instruction rows than the same rows without
  it (`m3-1120` against `speed-after`, system libraries included).
- **Speculation must fail locally.** `ParallelDeflateDecoder` decoded the whole stream sequentially if any of its
  `4 × lanes` split points was a false `00 00 FF FF` (one inside Huffman-coded data, not just stored data): mozilla level
  1 was 14x slower at 11, 22, 25, and 28–32 lanes, and the benchmarks ran only 8 and 24. Now the segment before a bad
  split decodes on past it, and a failed region is decoded again in place after the real history. Sweep every lane count
  from 1 to the machine's cores in tests (`Tools/probe bytes segments`), not just the counts the benchmarks use.
- **Profile the calling thread of a parallel call, not just the workers.** The parallel decoder's serial copy of the
  joined output was a quarter of its time, and a serial split scan another 8%. Hand each finished piece to the output
  from whichever worker makes it ready, and make each worker's setup depend only on its own piece so workers do it.

## The Disk package and the Nunarchiver app (2026-11-20)

`Disk/RESULTS.md`, `NativeAEA/RESULTS.md`.

- **A GUI app working with no frontmost window runs at background QoS** (App Nap): every thread at priority 4 in `ps -M -p PID`,
  efficiency cores only. Xcode's xip in Nunarchiver was past 83 s against the CLI's 11. Start the work at `.userInitiated`
  and hold `ProcessInfo.beginActivity([.userInitiated, .idleSystemSleepDisabled], …)` while it runs.
- **Xcode 27's autogenerated scheme can instrument Release builds for coverage, packages included**: the LZVN encoder's
  loop went from 188 to 585 instructions (an `adrp`/`ldr`/`add`/`str` per counter), and 24 threads sharing the counters
  made Xcode's expansion over 3 minutes. `-enableCodeCoverage NO` applies only to `test`: commit a shared scheme with
  coverage off, and check built apps with `otool -l APP | grep __llvm_prf_cnts`. Compare an app's hot loop with the CLI's
  (`Tools/loops` on both binaries) when the app is slower.
- **`fsetattrlist` sets times, mode, and flags in one call and keeps the times** even with `UF_COMPRESSED`, where `fchflags`
  resets them; with flags alone it costs 62 K more kernel instructions than `fchflags`.
- **TCA26's `onMount(id:)` remounts the whole feature it modifies, children included**: put it on an empty `Update` of its
  own, or every child's effect restarts when the id changes. Fixed in TCA26 `96e8544` (2026-12-14 for Unwrap): it now
  restarts only its own tasks, and Unwrap's `Archiver` puts both on its `forEach` again. `onMount(id:)` is gone since
  TCA26 `9545f88`: "TCA26 without autocancellation" (2026-12-14).
- **`NSApp.terminate` called on the main queue** (from a task or a dispatch source) hangs if it can return
  `.terminateLater`: its nested run loop doesn't drain the main queue. Request it with `RunLoop.main.perform(inModes:)`.
- zsh has a `log` builtin: use `/usr/bin/log`.

## One implementation each (2026-11-21)

`Disk/RESULTS.md`, `NativeAEA/RESULTS.md`, `NativeZipArchive/Benchmarks/RESULTS.md`.

- **Shared concurrency primitives go in BytesAsync, and moving them there cost nothing** when every type is `@frozen`
  or has `@usableFromInline` state and every method is `@inlinable`: Disk's, NativeAEA's, and NativeZip's waits
  (`Continuation`, `WaiterQueue`, limiter, index pool, latch, queue, handoff) and `RawStorage` moved with identical
  mallocs, calls, and (within the rows' spread) instructions. Check a move with `Tools/calls --target PKG TARGET '.*'
  --callee 'MODULE|swift_getGenericMetadata' --sum`: specialized copies in the client are fine, calls into the other
  module's unspecialized generics aren't. `#if DEBUG` in inlinable code is decided when the *defining* module is built.
- **Before writing a helper, look for it one module down**: two packages had the same 160 lines of waiting code, and
  three had a class around `Atomic<Int>`. But one user and a format's own layout (NativeAEA's segment pool, Disk's
  job-and-path queue) stay where they are.
- **A sync method and an `async` one of the same name are ambiguous across modules too** when the closure names its
  error type: Disk can't call BytesAsync's `RawSpan.withLentBytes` (Bytes has the sync one) and keeps a two-line helper.
- **package-benchmark prints "Build complete!" for its tool, then builds the benchmark targets.** An edit made after
  that line broke a queued baseline's build. Don't touch a package (or what it depends on) until its first result
  table prints; queue every "before" baseline before the first edit.
- **Build new Bytes API with SocketStream's PR toolchain as well**: it warned ("result of 'offer' cannot be returned":
  region isolation) about enums returned from `Mutex.withLock` that Xcode's compiler accepted. Make such types `Sendable`.
- **A directory isn't always made by its own entry.** Disk's planner assumed a listed directory had the mode its
  `mkdir` gave it; one made earlier as a file's parent (an archive listing it after its contents), or already there,
  kept 0755. And parents an archive never lists (ZIP) got no quarantine. Test archives that list directories last, and
  not at all.
- **A quarantine belongs in the writers, not in a walk afterwards**: one `fsetxattr` on the open file (and one
  `setxattr` per directory in the passes) against a second traversal on one thread, which doubled an 8,060-entry
  archive's time in the app.

## Matching Archive Utility (2026-11-21, later)

`Disk/RESULTS.md`, `NativeZipArchive/Benchmarks/RESULTS.md`, `NativeAEA/RESULTS.md`.

- **Compare with the real tool, item by item, before believing what it "reportedly" does.** Archive Utility
  (`open -W -a "Archive Utility" FILE`, each archive copied into a directory of its own under `~/Scratch`, the
  copy given a `com.apple.quarantine`) against Nunarchiver, both trees through one manifest (type, mode, flags,
  owner, size, mtime, link target, SHA-256, every extended attribute, the ACL's text), then `diff`. Times the
  expansion itself set are normalized (anything later than the corpus is NOW). What it showed that nobody had
  written down: the folder for several items is 0700 unless the archive has an entry for its root (`aa archive -d`:
  then that entry's mode and time); AppleDouble entries are merged (beside the item or under `__MACOSX`), ACLs
  included (`com.apple.acl.text`); symbolic links get their archived times; ZIP names are written decomposed
  (`fileSystemRepresentation`), Apple Archive names as stored; everything is quarantined, the folder too, except a
  `.xip`'s contents.
- **A tool's output can be an accident of its pass order: decide whether to copy it.** Archive Utility restores a
  `.xip`'s directory times before it writes the files, so only directories holding nothing but directories keep
  them (1,877 of Xcode's 30,068, found by classifying every directory by what it holds). Nunarchiver restores all
  of them and says so.
- **A GUI tool's failures are dialogs on the user's screen.** Archive Utility's alerts block `open -W` until someone
  clicks OK, and nothing in a session without Screen Recording or Accessibility can see or dismiss them. Run it
  only on archives it should accept (ordinary `ditto`/`zip`/`aa` output, Xcode's archives), with a timeout, add one
  feature at a time to a known-good archive, and never bisect a failing one by running it again. Its reason is in
  the log: `log show --last 2m --predicate 'process == "ArchiveService"'` ("Main key derivation failed", "Couldn't
  read the header of the entry: … Code=79"). Don't run two `open -W` of one app at once: the second waits on the
  first's dialog.
- **Foundation's directory enumerators leave `._` files out** (`FileManager.enumerator(atPath:)`): a test that lists
  an extracted tree to show no AppleDouble file is left passes whatever is there. List with `readdir`.
- **macOS's `unzip` and `ditto -x -k` merge AppleDouble entries too**, so a raw copy of one for a test comes from an
  extraction with merging off (NativeZip's `mergesAppleDouble = false`) or `python3 -m zipfile -e`.
- **A directory can't have a resource fork**: `fsetxattr("com.apple.ResourceFork")` on one fails with `EPERM`
  (`ditto` warns and goes on; Archive Utility refuses the archive). Leave it out rather than fail the entry.
- **Throughput in a polled UI is the counter's gain over the last n ticks of the poll timer**: no clock reads, no
  Foundation `Progress`; a sample every tick even when nothing changed, so a stalled rate falls to zero. State
  what the bytes are (here: file contents written to disk, before APFS compression).
- **A progress bar by bytes is full before the work is** (a `.xip`'s hard links and directory passes: 3.4 s of
  Xcode's 10.2, measured from the app's polls). A finishing state from `fraction >= 1` left the bar indeterminate for
  that third; now each entry counts as 64 KiB beside the bytes (`ExpansionProgress.fraction(entries:of:bytes:of:)`),
  so the bar moves through the links too, and the app keeps the largest fraction read (totals go from an estimate
  to exact mid-run).
- **`aea encrypt -profile 5` refuses short passwords** ("Password is too short"): tests use a long one.
- **`open` as an instance method hides Darwin's `open`** inside the type: write `Darwin.open`.

## Reviewing the Nunarchiver app (2026-11-21, review pass)

The app's sources and tests.

- **The pfw-tca26 skill's interface is older than the TCA26 the app builds with** (module `ComposableArchitecture`,
  `forEach(\.x)` and `scope(\.x)` without `action:`, `.transformEnvironment` test traits, `store.run`, `store.trigger`).
  Read the checkout: `Nunarchiver/.build/DerivedData-Debug/SourcePackages/checkouts/TCA26` (DocC articles under
  `Sources/ComposableArchitecture/Documentation.docc/Articles`, behaviour in `Tests/` and `Examples/`).
- **A parent commands a child with a `@Trigger` in the child's state, not by sending the child's actions**
  (TCA26's Triggers article): `for expansion in store.expansions { try expansion.cancel() }` in a store task. In a
  `TestStoreActor` the trigger's state changes are asserted in the `send` that caused it; no extra `receive`.
- **A `TestStoreActor` applies an effect's actions as they arrive, before `receive` asserts them**: after anything
  that can end a child (a cancel), `store.send(to: \.children[0], …)` or reading `$0.state.children[0]` races the
  removal and traps (index out of range, taking the whole test process with it). Test a row's own guards on a store
  of the child feature alone.
- **Is the bar really determinate? Ask AppKit**: SwiftUI's linear `ProgressView` is an `NSProgressIndicator` on
  macOS, so a temporary timer walking the window's views can log `isIndeterminate` and `doubleValue` (and count
  `body` evaluations) to the system log, read with `/usr/bin/log stream --level debug --predicate 'subsystem == …'`
  started before the app. `cacheDisplay(in:to:)` does not capture SwiftUI's text. `open --env NAME=VALUE` passes
  the switch; remove the code afterwards.
- **`open -a APP symlink` hands the app the link's target**: an expansion "next to the archive" went to `~/Scratch`.
  Give the app a hard link (same volume) or a copy in the scratch directory.
- **Automatic grammar agreement (`^[\(n) item](inflect: true)`) isn't applied by `String(localized:)`** for an app
  with no String Catalog: the markup came out as written (in tests, and it's what VoiceOver's value would read).
  Use two keys ("1 item", "%lld items") until a catalog carries plural variations.
- **Rates: `Int64.formatted(.byteCount(style: .file).locale(…))` plus a localized "\(amount)/s"**. Foundation has no
  data-rate format style (macOS 27 SDK: `Measurement` has no information-per-time dimension). Other locales put a
  no-break space (U+00A0, or U+202F in French) before the unit: tests spell it out.
- **`#expect(try localFunction(…) == x)` inside a closure failed to compile** ("errors thrown from here are not
  handled", Swift Testing in Xcode 27.2) where `#expect(try Data(contentsOf:) == x)` beside it compiled: bind the
  result with `let` first.
- **A user-facing string held in a `String` property is never localized** (`Text(string)` is verbatim): computed
  titles and captions are `LocalizedStringResource`s (on the feature's state, so tests read them with
  `String(localized:)`), AppKit's take `String(localized:)`.
- **Split a row by what the poll timer changes**: with the icon lookup in the same `body` as the polled progress,
  `NSWorkspace.icon(forFile:)` ran 4 times a second per row; as views of their own (icon by URL; progress by store),
  the counts over a 10 s expansion were icon 1, row 1, list 1, progress 39.
- **An xcodebuild failure can hide behind `| tail`**: `./build.sh … | tail -3` exits 0 with a stale app in place
  (the measurement then ran the old binary). Read build.sh's first line (`exit N`) before using the product.
- **`SWIFT_STRICT_MEMORY_SAFETY = YES` in an app target with TCA26's macros** produced no warnings of the macros'
  own: only the app's two C calls needed `unsafe`. It's on for Nunarchiver, so the "every `unsafe` has its reason"
  rule is checked there too.

## Every zip method in Swift (2026-11-22, M1 Max)

NativeZipArchive's RESULTS.md step17, Bytes' RESULTS.md.

- **A whole-output decoder becomes a streaming one by its window, not its loop.** LZMA and xz kept their decode loops
  and got a flat window that slides the dictionary to its front (within 0.1–0.8% of the whole decode); bzip2 decodes a
  block into its workspace and makes only the run expansion resumable (+0.2–0.5%). Split input costs nothing when the
  careful path near the input's end decodes each symbol first without effect, then for real.
- **A per-symbol bounds check can become an output limit computed per round**: when each iteration reads at most k
  bits per byte it writes, a limit on output guarantees the input. DEFLATE's decode loop: −8 to −11% instructions,
  with named `BitField` reads of table entries instead of range subscripts worth 3–5% of that.
- **Instructions aren't the cost for range coders**: Bytes' xz runs 7.6% more instructions than Compression's liblzma
  and finishes 29% sooner. The trade was memory: a window of the dictionary plus as much room (16 MiB for 8 MiB),
  against a circular one.
- **A quarantined terminal app makes every file this session creates carry `com.apple.provenance`** (iTerm installed
  by Homebrew Cask: its descendants are provenance-tracked, and the kernel owns the attribute, so `xattr -d` and
  `setxattr` silently do nothing). Tests comparing extended attributes must ignore it; `ditto -c` then writes a `._NAME`
  for every symbolic link, and `aa extract` run from such a session writes a fresh `com.apple.quarantine` instead of the
  archive's. A `launchctl submit` job runs untracked when a clean reference is needed.
- **Checked helpers in a loop whose bounds are proven per round cost 12–20 instructions a match.** DEFLATE's fast loop
  on locals with unchecked refills, stores, and its own match copy (libdeflate's design, the round's proof in comments):
  −36 to −39% instructions, below libdeflate's, but only −4 to −7% cycles (the loop is latency- and
  misprediction-bound). Weigh instruction wins against `Tools/counters`.
- **Codegen traps met there:** an `@inline(__always)` throwing helper taking an `inout MutableRawSpan` stayed a call in
  a large loop (`@inline(always)` inlined it: −10% → −35%); an `inout` span's base address is reloaded before every
  store (rebind it to a local); constants the loop keeps in registers are rematerialized after every call in it (a
  division's magic number: use shifts, keep rare cases' constants off the loop); table entries with flags beat a kind
  field (one `tbnz` per decision); a failed vector check should skip to the failing lane, not step a byte.
- **Fewer instructions can be slower for range coders:** LZMA's branchless matched-literal coder runs 1.14x liblzma's
  instructions on x-ray (mostly matched literals) and 20% fewer cycles. A cheaper index formula: −1.7% instructions,
  +0.8% cycles; not kept.
- **Bytes' `Pipeline` didn't fit decrypt-then-decode** (ZipDecoder's encrypted entries): +2–3% instructions, because the
  second stage is driven only through `transform` (DEFLATE loses its decode-into-the-output-buffers path), an encrypted
  LZMA header must be decrypted before the format is known, and an in-place stage can only follow another stage. The
  hand-written pump stays.
- **Read-ahead (`F_RDADVISE`) cut cold-cache read stalls ~60% and changed no wall time** (decoding dominates). For a cold
  cache per run, read an APFS clone (`cp -c`): its page cache is its own.
- **`#expect` can't read a `~Copyable` value's property**: bind it to a `let` first. `URL.resolvingSymlinksInPath()`
  drops `/private` from `/private/var/…`: use `realpath`. Nunarchiver's `project.xcproj` has trailing commas (jq can't
  parse it): edit it by hand. Without the team's certificate, `./build.sh … CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual
  DEVELOPMENT_TEAM=` builds and tests ad hoc.
- **Baseline names are shared with the repository**: `ab-old-*`/`ab-new-*` are tracked in several packages, and
  `baseline update` overwrites them silently. Name a session's baselines after the work (`zipnative-old-1`), and check
  `git status` for modified `results.json` files after a run.
- **Attribute every allocation with LLDB when Instruments' callers are truncated.** Breakpoints on `swift_slowAlloc`,
  `malloc`, `malloc_type_malloc`, `calloc`, `realloc` with `bt 14; continue`, on the `-debuggable` release binary, then
  group stops by the first frame in your own code (drop a `malloc` stop whose frame #1 is `swift_slowAlloc`: the same
  allocation). 7,000 stops took 40 s. A condition (`-c '$x0 > 1000000'`) lists the large ones. NativeAEA/RESULTS.md,
  2026-11-22 evening. Why Instruments wasn't enough: its stacks are full (4–85 frames), but the `<Call stack limit
  reached>` rows are allocations made before it attached (all at time 0, one placeholder frame), and the only
  per-allocation table `xctrace export` gives (`Allocations List`) holds live allocations only: anything freed, such as a
  per-segment box, never appears there, only in the Statistics counts. `discardEventsForFreedMemory` is already false.
- **Malloc stack logging is a run-time switch, and its full mode changes what it measures.** `MallocStackLogging=1` is
  lite mode now (live allocations only, like `leaks --atExit`). `MallocStackLoggingNoCompact=1` (full) records every
  event with its stack, and `malloc_history PID -allEvents` prints them while the process lives (stopped at `exit`
  under LLDB: `Tools/allocations --history` does it): every allocation of a 6 s extraction in 8 s. But in full
  mode libobjc gives every autorelease pool push a fresh 4 KiB page, and Swift Concurrency pushes one per job run on
  Darwin: 42,148 page allocations that a normal run doesn't make (LLDB without stack logging: 44,695 pushes, 31 pages,
  no `malloc_zone_memalign`; Instruments: 2). Use full mode for stacks; count with breakpoints or Instruments.
  LLDB's `platform shell` runs its command without a shell (a `>` reaches the program as an argument): `platform
  shell -- /bin/sh -c "…"`. `malloc_history` takes a process name as well as a PID.
- **A local `var` pointer assigned in branches and borrowed by spans was heap-boxed**: `var stored:
  UnsafeRawBufferPointer` in `SegmentStream.decode`, one 32-byte `swift_allocObject` per segment (find the size and the
  call with `disassemble`). Constants, each set once on every path (`let x: T; if … { x = … } else { x = … }`), need no
  box. `Tools/calls … --callee swift_allocObject` on hot functions catches it statically.

## The second cleanup pass (2026-11-22, late)

Disk/RESULTS.md, NativeAEA/RESULTS.md, Bytes' RESULTS.md.

- **Narrowing a module's public surface by usage:** list its public symbols from a symbol graph (`swift build --target
  T -Xswiftc -emit-symbol-graph -Xswiftc -emit-symbol-graph-dir -Xswiftc /abs/dir`, then jq on `accessLevel`), and look
  for each name in the other packages' and the app's sources: a name that appears nowhere can't be used there (`package`
  if the package's own tests, benchmarks, or support products name it, `internal` otherwise). Initializers, enum
  cases (they take their enum's access), and types used only implicitly (`options.permissions = .exact` names no type)
  need the compiler: change the rest, build every client, and revert what it rejects. Disk: 26 symbols to `package`,
  12 to `internal`, one dead method removed; six types stayed public for implicit uses.
- **The Edit tool drops trailing whitespace from its strings**: replacing `options.writerThreads = ` with
  `options.disk.writers = ` produced `options.disk.writers =threads` in 18 places (a build error each). End a
  replacement at a non-space character; grep the diff for `[a-z)] =[^ =]` after a batch of edits.
- **zsh ties `path` to `PATH`**: `while read … path …` in a zsh loop emptied `PATH`, and every command after it was "not
  found". Name the variable `symbol` or `file`.
- **`ManagedBuffer` is explicitly not `Sendable`**: a subclass declaring `@unchecked Sendable` warns ("inherits an
  unavailable Sendable conformance"). For one allocation holding atomics (`RelaxedCounters`), keep the subclass internal
  and wrap it in an `@unchecked Sendable` struct.
- **Range coders, again: take the latency off the chain, even at more instructions.** LZMA's matched literal forms the
  next step's four candidate probability indexes two bits ahead and selects between them by the bit (the loads start
  one select after it): x-ray −1.8% cycles alone. Choosing a tree's child by the comparison (`one ? node1 : node0`)
  rather than from the borrow: −1.8 to −3.5% on four Silesia files, mechanism unknown. Together −1.8 to −4.1% cycles
  on every file at +5 to +10% instructions. Every branchless normalization tried cost more than its mispredictions
  saved (+4 to +12% on x-ray). The agent's driver measured cycles per byte with `proc_pid_rusage` around each decode.
- **`bench-table` prints 3 significant digits**: too coarse for checks within 0.3%. Read exact p50s from an unslimmed
  `results.json`'s histograms before slimming, or compare codegen (identical object code settles it).
- **Check a claim about manifests before acting on it**: MQTT's and SocketStream's libraries never enabled
  `NonisolatedNonsendingByDefault`, so their tests "lacking" it matched; only NativeAEA's and NativeZip's test and
  benchmark targets did, and now have it.
- **A nearly full volume inflates kernel-heavy rows.** At 98% full, every 32 MB extraction read +5% instructions (kernel
  allocation) and a parallel row ran 3–5x slower, which looked like a regression of the change under test; an
  interleaved control showed it in both trees, and freeing 20 GB removed it. Check `Tools/disk-space` before believing a
  file-system row, and remove scratch trees (copies of the repository with `.build`s are 2–5 GB each) when they're merged.
  `df` counts only blocks free now, not purgeable space the system frees on demand: on 2026-11-24 it said 98% full (17.7
  GB) while Finder, and macOS's "available for important use", said 274.8 GB. Judge whether a large write fits by the
  available figure; "free now" is what the kernel sees at once.

## HTTP/1 heads against cursed-http (2026-11-23)

HTTPBytes/RESULTS.md.

- **A loop of `@inline(always)` code can outgrow the inliner's caller limit**, and then ordinary functions stay calls
  in it: HTTPBytes' parse loop called `RawSpan.byteCount` (a two-instruction function) three times per field, each call
  clobbering the vector registers the loop kept tables in. Moving a once-per-head scan out of line fixed it (−16% on
  short fields). After forcing inlining, grep the hot function's disassembly for `bl` to trivial getters.
- **Fewer instructions on the critical path can be slower**: cursed-http's mask packing (`ld4`, then shift-right-inserts:
  5 instructions for 64 bytes) lost 5–16% cycles to plain loads and a weighted `addp` sum (9) where each block's mask
  gates the next line; `ld4` is 0.5 a cycle (`Tools/cpu-probe insn ld4`). Batching masks ahead to avoid a branch per
  block also lost, twice: classifying past a short head's end, and lines longer than the window tested again.
- **A differential against the previous code catches what tests don't**: the old parser compiled as a second module in
  the measuring harness, events and errors compared on corpus heads and their mutations, whole and fed in pieces under
  several option sets (1.6 M inputs in 9 s). It found a scan that skipped a block on its first run.

## HTTPBytes as a whole (2026-11-23)

HTTPBytes/RESULTS.md, WRITEUP.md.

- **A benchmark that sums results measures failures.** The first HTTP/1 baseline read 3.4x picohttpparser because a head
  limit checked against the whole remaining buffer failed most heads at once, and the row summed results. Every setup
  now checks every item succeeded (`everyHead`), never a total.
- **Prototype the scanning strategy before the API.** Three throwaway parsers on the real corpus (per-line
  `firstByteOffset`, a 64-byte structural index, picohttpparser) decided the design in an hour: the per-line scans ran
  fewer instructions and more cycles (short scans mispredict). Judge parsers by cycles and mispredicts, not
  instructions.
- **A `static let` `InlineArray` can't back an immortal span**: reading it may produce a temporary copy, and a span
  overridden to `immortal` then points at dead stack (the last field names read as garbage). Use a `StaticString`
  literal (constant data in the binary) for bytes that spans borrow forever.
- **A `var` pointer assigned in branches and borrowed by a span is heap-boxed again** (QPACK's literal decode: one
  allocation per field, 5.2 M → 2.5 M instructions as `let`s): the lesson from NativeAEA's `SegmentStream`, met anew. A
  zero-malloc gate caught it; check new decoders with `Tools/calls … --callee swift_allocObject`.
- **Import other implementations' test suites as differential tests, with a table of deliberate differences**: llhttp's
  markdown suite, Go's net/http, h11, httparse, http-parser, picohttpparser, cursed-http's extractor, HTTP Garden,
  PortSwigger's DesyncBox permutations, h2o's fuzz corpus. They found 11 real gaps (raw UTF-8 targets, empty
  `Transfer-Encoding`, chunk-extension grammar and limits, CONNECT with a body, CL+TE persistence, `100-continue` in
  HTTP/1.0, HTTP/1.2). A `differences` entry that stops differing, or a `withKnownIssue` that stops recording, fails the
  test, so the tables stay exact.
- **An adversarial review agent given the code, not the conclusions, finds what tests don't**: two reviews found 15
  confirmed defects (HTTP/2-to-HTTP/1 CR LF injection through an unchecked store append, `Content-Length: ,` slipping
  past CL+TE checks, unbounded trailers and leading empty lines, a dropped QPACK Section Acknowledgment that would
  freeze the peer's table, quadratic re-scans when input arrives a byte at a time). Probe packages that reproduce each
  finding become regression tests.
- **Every incremental parser needs a "fed a byte at a time" test with a time limit**: four separate quadratic re-scans
  (HTTP/1 partial lines, chunk trailers, QPACK encoder-stream literals, a stacked content decoder's stalled middle
  buffer, which looped forever) passed every correctness test.
- **Strictness costs real traffic**: RFC 3986 request-target validation rejected 52 of 401 real browser requests
  (Facebook's `?filter[0]=`: raw brackets in a query) and cost 15–69%: it's an option, off by default. Measure a
  validator against real corpora before making it the default.
- **Benchmark packages separate from the library** keep C references, NIO, and swift-http-types out of the library's
  build; when the C references change, delete the stale `CReferences-*.pcm` under the benchmark package's
  `SwiftExplicitPrecompiledModules` if the build can't find new symbols.
- **A simulated peer must be consistent with itself** (QPACK, 2026-11-23; HTTPBytes/RESULTS.md): a check that decoded
  each section after 16 sections' encoder stream failed an encoder whose acknowledgments arrived 4 sections late, and
  rightly: an acknowledgment says the peer has decoded the section, so the encoder may evict its entries after it. Deliver
  late only as far as the feedback says. And break the code on purpose once (here: evictions ignoring unacknowledged
  sections, one blocked stream too many) to see the harness fail.

## HTTPBytes round 2 (2026-11-23)

HTTPBytes/RESULTS.md "round 2".

- **A pipeline ends when its last stage ends: a framing stage must not be followed by one that can end first.**
  `dechunker.then(gzipDecoder)` finished a body at the gzip stream's end, leaving the chunked body's last bytes (or an
  attacker's request inside it) to be read as the next message. Decode framing and coding in one stage that ends where
  the framing ends and requires the coded stream to end there (`HTTPBodyDecoder`).
- **Don't give a hot loop a second exit or a new call to test an idea**: `farStop` with "after 3 blocks, try skip windows"
  became nested duplicated loops (85 instructions with calls against 29), and adding a call to it left
  `RawSpan.byteCount` an out-of-line call. Cap the loop's bound instead (`min(count - 64, block + 128)`) and call the new
  path after the loop.
- **A public generic function over `some Sequence` that isn't `@inlinable` runs unspecialized and boxes its iterator**:
  `HTTPContentCoding.negotiated` allocated 6 times a call. `Tools/calls` on the caller shows `specialized` when it isn't.
- **A case-insensitive comparison against a `StaticString` that folds only one side is a trap for callers**:
  `isScheme("Basic")` never matched (the literal must be lowercase). Public helpers taking a caller's literal fold both
  sides; the one-sided overload asserts its literal is lowercase.
- **Merging into bounded storage: sweep, don't insert in arrival order.** Ranges merged as they came needed more slots
  on the way than in the end (`3-5, 25-41, 4-`); re-reading the set for the lowest uncovered range needs only the answer's
  slots. Test such code against a plain unbounded reference at every storage size.

## Zstandard encoding (2026-11-23)

BytesCompression/Benchmarks/RESULTS-zstd-encoder.md.

- **Port a reference encoder decision for decision, and its frames become the test oracle**: whole-frame comparison
  found each porting slip at its first differing byte (a repeat-offset limit, libzstd's RLE check on blocks it stores
  raw). libzstd shrinks the window and tables to a known content size even with every parameter set
  (`ZSTD_adjustCParams_internal`): a port must too.
- **LLVM turns `a == b && valid` into a branch on `valid` ahead of the loads** (also from `(a ^ b) | invalid == 0`):
  libzstd's cmov candidate check became an unpredictable branch, +18–31% cycles where many table entries are stale
  (small windows, the HTTP window). `unlikely(a == b) && valid` kept the comparison first: `csel`, `cmp`, `ccmp`, one
  branch.
- **`Builtin.int_prefetch_RawPointer(p._rawValue, rw, locality, cache)` emits `prfm`** (modules with the Builtin
  feature): libzstd's prefetches took 2.5–8% off level 1's cycles (dickens, mozilla); level 3 didn't move.

## One-shot reuse and gzip members (2026-11-23)

Bytes' RESULTS.md.

- **A format of concatenated streams (gzip members, zstd frames, xz and bzip2 streams) needs a new stream to start with
  no history in every API**: decoding into the caller's buffer, the earlier stream's output sits right before it, so a
  corrupt match reaches it silently (and its trailer can be made to match). Cut the output span at the stream's start
  (`_mutatingExtracting(start...)`): the loop's `distance <= out` check then rejects it at no cost. Compare members
  against the same data as one stream with a full flush at each boundary: smaller members are slower for any decoder
  (no history, a new dynamic block), and only the difference is the members' cost.
- **Every whole-buffer call starts a new stream as `reset()` would**, keeping the memory: a reused decoder or encoder
  answering the same input differently (nothing, or a precondition) was the survey's bug. Reset lazily where the reset
  isn't free (the DEFLATE encoder's two hash tables: only when already used).

## The survey's bugs (2026-11-23)

Disk/RESULTS.md, ARCHITECTURE.md §8.

- **Close where the use ends, and make every test check it.** No RAII: owners have `close()` (Disk's `Destination`,
  `InputFile`, `OutputFile`; NativeAEA's archives) and `deinit` only audits (`DescriptorAudit`, per task). Bytes'
  `LifetimeChecks` trait (`.diskLifetimes` in Disk's, NativeZip's, and NativeAEA's suites) fails a test that drops a
  descriptor or leaves a file open under its `TemporaryDirectory`s (`OpenFiles`, `proc_pidinfo`). A descriptor several
  threads read is closed by an atomic exchange to -1, so a late reader gets `EBADF`, never a reused number.
- **A shared fixture made lazily inside a test is charged to that test**: make its directory with
  `TemporaryDirectory.$lifetimeRecord.withValue(nil)` (NativeAEA's `SharedFixtures.make`).
- **Reach rare failure paths by injecting them, then break the fix once to see the test fail.** Disk's `Sys` wrappers
  take task-local failures in debug builds (`SyscallFaults`: a call kind and its `errno`) and record opens and closes;
  the double-close test failed all three checks against the old code. Check the injection fired (`injected > 0`): two
  of nine kinds never ran in the first extraction tried.
- **A truncated mapping faults on FAT and exFAT, not on APFS or HFS+** (`SIGBUS` on 675 of 676 pages of an exFAT image;
  original bytes on APFS, cold pages too). Probe file-system behaviour on `hdiutil` images (`-fs ExFAT`, `MS-DOS`,
  `HFS+`; no sudo). An APFS clone is no cheap private copy to read: its page cache is its own (a cached gigabyte through
  a fresh clone, 1.5 s against 46 ms).
- **Compose typed errors instead of boxing them**: a protocol's `associatedtype Failure: Error = Never`, an
  `EntryError<Failure>` of `.disk`/`.source`, and an operation error with a case per origin. Where a closure's type
  can't carry the source's failure (the plan closure), throw a "stopped" case and let the operation's error carry the
  real one. An enum's static method can't share a case's name (`fromDisk`, not `disk`).
- **The Edit tool's trailing-space trap, again**: `replace_all` of `@Suite struct ` gave `@Suite(.x) structName` in 15
  suites. After a batch edit, grep for the glued form (`struct[A-Z]`, `=try`).
- **Xcode's derived data can hand a package target a stale module**: Nunarchiver's build gave DiskTestSupport a
  `Products/Debug/Disk.swiftmodule` from the day before ("cannot find 'DescriptorAudit'"), and its tests a stale
  `BytesCompression.swiftmodule`: NativeZip compiled against the old layout, and the test process died freeing a
  decoder's workspace (`pointer being freed was not allocated`, in `GrowableWorkspace.deinit`). Xcode no longer wrote
  those files (it builds `-t` variants elsewhere) but its module map still preferred them. When an app build disagrees
  with `swift build`, compare `ls -lT …/Build/Products/Debug/*.swiftmodule` dates with the sources' and remove the stale
  ones. Also: Xcode's builds didn't give DiskTestSupport Disk's `package` symbols; SPI (`@_spi(Testing) public`)
  works in both.
- **`storeBytes(repeating:count:as:)` and typed views require the start aligned for the type**; a `UniqueArray<T>` or
  `[T]` promises only `T`'s alignment. Storing `SIMD8<Int16>` groups into a `UniqueArray<Int16>` worked only because
  `malloc` returns 16-byte blocks (a probe at offset 2 traps in debug; release is undefined). Check the address once,
  or type the storage by its store stride. Unaligned `storeBytes(of:toByteOffset:as:)` is always safe but its bounds
  checks didn't fold (8 instructions per 16 bytes against 3).
- **An app composes its packages' errors too**: Nunarchiver's `ExpansionError` (`.credential`, `.failure`, `.zip`,
  `.appleArchive`, `.disk`, `.cancelled`) replaced `any Error` and a message-suffix test for a wrong key
  (`AEAError.incorrectKey` now); the outcome is decided by case.

## One codec layer (2026-11-23, latest)

BytesCompression/RESULTS.md, ARCHITECTURE.md.

- **A shared engine with a per-client hook costs nothing when it's generic over the hook and inlinable.** NativeAEA's
  two parallel decoders became BytesCompressionAsync's `ParallelBlockDecoder<Stage>` (`@inlinable`, state
  `@usableFromInline`): `Tools/calls` on the client shows only `specialized ParallelBlockDecoder.*`, no
  `swift_getGenericMetadata`, the stage called as `specialized BlockStage.decode`; instructions equal. Errors cross it
  typed: the client's failure type conforms to a protocol that makes it from the engine's own error.
- **A pump that needs more input returns `.needsInput` and resumes the same chunk**, rather than taking a refill
  closure: ZIP's decryption stayed in NativeZip, and every decode row stayed equal.
- **An engine over an upstream source doesn't run the upstream**; its maker does (NativeAEA's payload runs both). A test
  that drained only the downstream hung at 0% CPU, with no thread in the stacks (`sample`): suspended tasks, not threads.

## Input conversions (2026-11-23, stage 3)

NativeZipArchive/Benchmarks/RESULTS.md, NativeAEA/RESULTS.md, BytesCompression/RESULTS.md.

- **Bound every size and offset where it's parsed, and still saturate its sums.** Below 2^62 a value converts to `Int`
  and adds to one other (an offset plus leading bytes), but four of them overflow a total: NativeZip's expected bytes, an
  Apple Archive header's blob total, and Disk's progress totals across archives all trapped on values each bounded alone.
  Bound the running total as each value (`count < (1 << 62) - total`), or saturate (`addingReportingOverflow`).
- **A size from a header is a claim: believe it only as far as the input can expand.** A Zstandard frame's content size
  made an array of 2^62 bytes (an abort in `malloc`) before a block was read; no stream decodes to more than its blocks'
  largest ratio (Zstandard: 128 KiB per 4-byte RLE block, 32,768×). Reserve from claims with a cap (AppleDouble: 64 KiB).
- **Confirm a reported trap by disabling its fix once**: the new test then aborts or traps (signal 5 or 6), which a
  `swift test --filter` of that one test shows without taking down the others.
- **Byte-splat fills are `memset` already**: `-1` in `Int` and `0xFF` in `UInt8` compile to `memset` calls; only patterns
  that aren't a repeated byte (LZMA's `UInt16` 0x0400) loop an element at a time. Fill those in 16-byte groups on storage
  the owner sizes and aligns by its group (LZMA's `LZMAWorkspace`), not on a pointer whose type promises less.
- **A defaulted associated value changes construction, not patterns**: after `case zstd(maximumWindowSize: Int = …)`,
  `.zstd` must be written `.zstd()` where a value is made; `case .zstd:` still matches.

## The fix plan (2026-11-24)

Numbers in each package's RESULTS.md.

- **Review a fix plan adversarially against the code before implementing it.** The first draft would have corrupted
  output silently (a Zstandard size hint shrinking the window's memory but not the window matches may use: the decoder
  wraps at its allocation), asserted on attacker-controlled sizes (a stored ZIP entry's two sizes aren't tied), and
  refused archives Apple's own tools write (a 64 MiB attribute limit; `aa` round-trips 80 MB). A reviewer given the plan
  and the files found all three, with probes.
- **For concatenating formats, a stream's end with input still to come is tentative.** gzip, Zstandard, and xz report
  `.finished` only with all their input consumed; bzip2 also with 1–3 bytes left. Staged input ending exactly at a
  stream's end (a ZipCrypto entry's frame filling the staging buffer) dropped the rest silently. Track whether the input
  has ended, and make "the caller added nothing" mean only that (not also "the buffer is full").
- **A header parsed all-or-nothing makes the whole header the streaming unit and trickled input quadratic.** Brotli's
  meta-block header (up to 189 KB crafted) and bzip2's tables were re-read from their start each call; `Pipeline`
  trapped on valid Brotli with 1–2 KB buffers. Commit each part (a prefix code, a table) as it completes: units fell to
  451 and 1,324 bytes. Retrying only when the held bytes double was rejected: an interactive stream that flushes and
  waits for a reply would deadlock.
- **A stop without a failure must still wake whatever waits on what it ends.** `stop(nil)` passed `nil` upstream, and
  the upstream's only consumer (a `pbz` producer mid-block) waited forever. When work is claimed in index order,
  failures in block order cost only a limit at the failing index.
- **A liveness minimum counts what the consumer holds while it waits**, not only the workers: Disk's planner keeps up
  to 4 pieces until a 64 KiB chunk completes, so a pool of 3 small segments deadlocked (before any budget). Break each
  part of a sizing rule once to see which one liveness depends on (the writers' share wasn't).
- **Speculative parallel work spends a shared budget in time order**: segments decoding from guessed splits overlap, so
  running out must fail the segment locally (its region decoded again in place), never the call.
- **Size defaults that bound hostile input by the machine**: a flat 1 GiB buffer budget would have cut Xcode's decoders
  on 32 cores; a flat 2 GiB left 128 MiB segments at 2.0 GB on 10. 64 MiB per core (at least 1 GiB) keeps real archives'
  counts everywhere.
- **A closure type with an unsafe-pointer parameter makes every use of the enum holding it unsafe**: capture the
  specialized loop (a producer method) rather than the stage's `read(at:into:)`.
- **Parallel agents on one package**: a COW clone (`cp -cR`, then remove its `.build`s) let one agent change a package's
  decoders while another changed the same package's async engine in the main tree; merge by copying the clone's files
  after checking main's copies are older than the clone.

## Small inputs and making coders (2026-11-24, fix plan C)

BytesCompression/RESULTS.md.

- **Type a table by its store stride**: BytesCompression's `StrideTable<Group: SIMD>` allocates whole groups at a 64-byte
  boundary, so a group fill can't be misaligned and needs no run-time check. Step a pointer in fill loops, not an offset:
  stores post-index (`str q0, [x9], #16`, 3 instructions a 16-byte group), and a 64-byte group's `stp` pair, which has no
  register-offset form, loses its address `add` (6 → 4 instructions).
- **Making a coder touched every page it allocated**: `UniqueArray(repeating: 0, count:)` for windows, staging, and
  command lists that are written before they're read. Allocated uninitialized (`UninitializedBuffer`), a Brotli encoder
  made for a 64-byte stream went from 816 K to 75 K instructions (its 4 MB window is never used one-shot). Zero only what's
  read before it's written; test with `MallocPreScribble=1 MallocScribble=1` (fresh memory 0xAA) and compare output.
- **A separate allocation is one more pointer live in a hot loop**: LZBITMAP's hash table moved out of its workspace
  (where it was the base) ran 1.8% more instructions on large inputs, with or without the change it was moved for. Keep
  hot regions in one allocation off one base.
- **Loop strength reduction can split `x + (k − c)` into one loop invariant per k**: biasing LZBITMAP's eight inserts by
  −8 made eight invariants that spilled. A value stepped as its own (16-bit) induction variable kept immediates.
  `Builtin.freeze_Int64` exists (`import Builtin`) but InstCombine drops a freeze of a value that can't be poison.
- **`bfi` is destructive**: a store of a loop-carried register's value through `bfi` costs a `mov` first (+1 instruction,
  no cycles: the move is eliminated at rename). Measure cycles before chasing it.
- **A clear the tests don't notice can still be the one that matters**: DEFLATE's 3-byte heads are read only for inputs
  under 512 bytes (minimum match 3), so leaving them uncleared passed every test until one encoded a short stream after a
  long one (then an index out of bounds). Test resets with short streams after long ones.

## Making decoders, one-shot spellings, limits (2026-11-24, fix plan E1)

BytesCompression/RESULTS.md.

- **Profile construction before guessing**: a probe package that makes a coder in a loop, under `Tools/profile`. Zeroing
  was bzip2's cost (7.8 MB), but Brotli's was computing a 704-entry table (79%), DEFLATE's building its fixed tables
  (over 90%), LZRAVEN's filling its model a `UInt16` at a time. Constant tables: a literal, or built once in a lazy
  `static let` and copied in (one `swift_once` check per coder).
- **The global-table lesson again**: Brotli's fast loop reading the literal command table (a global array) instead of the
  decoder's copy ran 1.1–1.7% more instructions on every decode row. Copy constants into the coder's own storage. Its
  literal context map as an `UninitializedBuffer` rather than a `UniqueArray` cost another 0.4% on the q11 rows
  (mechanism not chased): a construction change that touches a hot loop's storage type needs the decode rows too.
- **Uninitialized needs a proof per region, including reads whose values are unused**: bzip2's segment copy loaded the
  next page's link after a segment's last piece (a page that may not be full, so never linked); harmless while zeroed,
  a read of unwritten memory after. Restructure such loads rather than argue them away.
- **`MallocPreScribble=1` alone left fresh aligned allocations zero** in a probe (Swift's `allocate(byteCount:alignment:
  64)`, 64 B to 8 MB); with `MallocScribble=1` too they read 0xAA. Set both, and check a probe reads 0xAA first.
- **A lazily made buffer is one more malloc**: a window allocated on first use (an empty placeholder, then the real one)
  took HTTPBytes' per-body decoders from 4 to 5 mallocs for 1–2 K instructions saved; uninitialized memory costs nothing
  until touched, so allocate it eagerly.

## Masked tables, word loads, and narrowing (2026-11-24, E2)

BytesCompression/RESULTS.md, Bytes' and HTTPBytes' RESULTS.md.

- **A masked table is free only where the optimizer still sees the index's range.** Bytes' `MaskedTable` (`index & mask`)
  replaced span checks and hand masks at −2 to −9% in DEFLATE's chained parsers, but a run-time mask (Zstandard's hash
  log) cost +1–5% even in registers, and per-array masks cost HPACK/QPACK's encoder index 0.2–0.8% (one load each where
  one shared mask served six arrays). State a fixed table's count once (`precondition(table.count == 1 << 16)`): the
  stored mask becomes a constant. And InstCombine merges masks across a shift: `((h & 0x7FFF) << 1) & 0xFFFF` became
  `(h << 1) & 0xFFFE`, which no longer folds into a loop-carried hash's phi (+5% at DEFLATE level 1); keep such bucket
  arithmetic on a span with the count stated.
- **A SIMD type's stride isn't always its lanes**: `SIMD3<Int32>` is 16 bytes, and `SIMD3(repeating: 5)` is
  `[5, 5, 5, 0]` in memory, so a fill that stores whole groups zeroes every fourth entry. A check that the stride divides
  the line let it through; `MaskedTable.fill(_:groupedAs:)` also requires `stride == scalarCount × element stride` (a
  constant, folded). Its exit test first read the entry back and `fatalError`ed on a wrong value, which made the test
  pass without the fix too: an exit test's body must exit cleanly unless the check under test traps.
- **A noncopyable table passed `inout` through a large function has its base reloaded per use** (LZFSE's search, +1.2%),
  as `inout` spans do: bind `var lines = table.mutableSpan` once at the top, state its count, and pass the span.
- **A "no-op" refactor needs every specialization compared, not the hot loop**: `Tools/loops` saw nothing, but a
  per-function instruction count over the whole object (objdump, then a diff) found XXH64 +3 (a helper taking an
  `InlineArray` stripe by value loaded it into vector registers and moved lanes out) and one of Zstandard's 16 match
  finders +1 (the same load through a shared helper, even `@inline(always)`, moved its register allocation). Diff all
  functions' sizes before and after; keep a client on its own helper when it moves.
- **Narrowing traps:** symbol graphs' `location.position.line` is 0-based; a text search for a type's initializer misses
  calls through the client's typealiases (`SegmentStream(stage:)` is `ParallelBlockDecoder.init`), and generic
  arguments between name and parenthesis; a public enum case's default argument can't name a `package` type (write
  the value, and test the two agree); a public type's conformance to a public protocol keeps its witnesses public; and
  `package import Bytes` makes Bytes' types `package` in that file ("its result uses a package type").
- **The Edit tool's trailing-space trap, a third time**: `replace_all` of `    public ` with `    package ` glued 80
  declarations (`packagevar`, `packageinit`). Replace `public` alone where the context is unique, or end the strings
  at the keyword (`public var` → `package var`).

## The archive-coverage set (2026-11-24)

NativeAEA/RESULTS.md, NativeZipArchive/Benchmarks/RESULTS.md.

- **Foundation's file APIs decompose names** (`Data.write(to:)`, `FileManager.moveItem`, `createFile(atPath:)` pass
  paths through `fileSystemRepresentation`): a test meaning to make an NFC name made an NFD one. Make names whose
  bytes matter with `open`/`rename` (a Swift `String` passed as a C string keeps its bytes), and compare paths by
  `utf8`: Swift's `==` treats NFC and NFD as equal. Python's `os.setxattr`/`listxattr`/`getxattr` are Linux-only;
  generators call Darwin's through `ctypes`.
- **`aa archive` of an APFS-compressed file records `FLG` `UF_COMPRESSED` and no `AFT`**; `aa extract` compresses it
  again with its default codec, NativeAEA stores it plain. `ditto --hfsCompression` on one volume clones rather than
  compresses: make compressed fixtures with `aa extract -afsc CODEC -afsc-all`.
- **`ditto -x -k` reads Info-ZIP's times as local time with today's daylight-saving offset** (an hour late for
  September times read in November), and sets directories' times before their files (only directories of
  directories keep theirs). A reference manifest from it depends on where and when it was made: compute such
  differences in the test rather than listing them.
- **`aa extract` with several threads resolves colliding names differently run to run**: reference extractions of
  case-colliding archives use `-t 1 -wt 1`.
- **`aa extract` of a profile 0 `.aea` needs `-sign-pub`** (the keys derive from it; without it "Main key derivation
  failed"): take the leaf's key from the archive's certificate chain (`openssl x509 -pubkey`). And **`xip --expand`
  keeps the archived times only of directories holding nothing but directories** (1,874 of Xcode 27.3 beta 2's), as
  Archive Utility does. The conformance check found both; NativeAEA matched `aa extract` on all 167,541 items.
- **Check a generator's determinism by running it twice into two directories and comparing the manifests' items**
  (the `.aar` bytes matched too; `aea` and `ditto` archives don't, by keys and stored times).

## Giving memory back, and positions past 2^32 (2026-11-25)

BytesCompression/RESULTS.md ("Memory given back"); probes in `~/Scratch/release-memory.noindex/`.

- **Freeing a large malloc block doesn't lower the footprint.** A touched 96 MiB block, freed, stayed in
  `ri_phys_footprint` (four of them: 385 MB), after 1.5 s and after `malloc_zone_pressure_relief` (which released 0):
  malloc keeps freed large blocks for reuse. `munmap` of an `mmap`ed block lowers it at once. So "drop the decoder" and
  "free the window" released nothing until BytesCompression mapped its allocations of 9 MiB or more (just above HTTP's
  windows, which are made per message and want malloc's reuse; 16 MiB missed `xz -6`'s 12 MiB window).
- **A test's large input may not make the large allocation**: xz records each block's size, so a 6 MiB stream with a
  16 MiB dictionary got a 6 MiB window (under the threshold), and the footprint test failed for its premise, not the code.
  A temporary in-process test printing the numbers found it; an exit test's `observing: [\.standardErrorContent]` gave
  back nothing on failure here.
- **`madvise` give-backs aren't free, and they outlive `free`.** `MADV_FREE_REUSABLE` then `MADV_FREE_REUSE` cost
  about 220 µs per 8 MB (about 430 ns a 16 KiB page), touched or not: too much after every stream. And a block freed
  while reusable came back from malloc with its pages still reusable (touching them didn't count toward the footprint):
  `REUSE` before freeing, or never mix advice with malloc's memory. `RawStorage` does `REUSE` before every reuse.
- **Measure footprint in an exit test** (`#expect(processExitsWith: .success) { … precondition(drop >= …) }`): the
  child process runs only that body, so parallel tests can't move the number. Break the fix once: with the mapping
  turned off, the test trapped (`DecompressorTests.releaseMemoryGivesALargeWindowBack`).
- **A hand-made zstd frame is the cheapest large window**: no content size, window descriptor exponent 15 (32 MiB),
  then 300 RLE blocks of 128 KiB: nine bytes of header and 4 bytes a block, decoded with `memset`s even in debug.
- **Check whether a wrap is a bug before "fixing" it.** Brotli's encoder keeps table positions as `UInt32`, and every
  comparison is a wrapping difference (`absolute &- entry`): exact for anything a window apart, and an aliased stale
  entry still names a position inside the window whose bytes are compared. A libzstd-style correction was written and
  reverted (it only added code to the hot path); a hook that starts positions just below 2^32 and a 4.5 GiB bulk stream
  test the wrap instead.
- **A Homebrew upgrade can break builds and benchmarks that link it.** zstd 1.5.7 → 1.6.0 left SwiftPM's `CZstd-*.pcm`
  stale ("file … has been modified since the module file … was built": delete the `.pcm`s under
  `.build/out/Intermediates.noindex/SwiftExplicitPrecompiledModules/`), and every benchmark building the libzstd reference
  trapped on its `ZSTD_versionNumber() == 10507` precondition. A crash report in `~/Library/Logs/DiagnosticReports/`
  names the failing frame when package-benchmark only says "error code [5]". Pin what the comparison needs (identical
  frames, checked per setup), not a version: 1.6.0 made the same frames with 2–18% fewer instructions, which is worth
  knowing rather than refusing to measure. Keep the reference's *inputs* fixed (cached frames) so its versions compare.

## Block loads, `cmeq`, and dense candidates (2026-11-25)

Numbers: `Bytes/Benchmarks/RESULTS.md` (2026-11-25), BytesCompression's and HTTPBytes' RESULTS.md the same day.

- **Checked offset loads don't fold into an enclosing check.** `byteBlock(at:)`'s precondition covered all 64 bytes, and
  comments said the four `load(fromByteOffset: o + 16k)` checks folded into it; in a loop each kept a compare and a
  branch (HTTPBytes' `farStop` 48 instructions a block, 29 unchecked). Count the loop before believing a "folds" comment.
  The same in the 16-byte scans (19 → 7) and SHA (8 compares and 9 branches a block).
- **Two ways out, chosen by length.** Unchecked loads under the loop's own bound (with an `unsafe` comment), or a typed
  view, `Span<InlineArray<n, UInt8>>(viewing:)` (now `RawSpan.chunks(of:)`) read by `bitCast`: as tight in the loop,
  no `unsafe`, but about 6 instructions to set up (the `extracting` clamp, a nil-base select, the stride check). Views
  for whole-block loops (hashes, checksums), unchecked loads for scans whose spans are often a few dozen bytes.
- **With unchecked loads, use `&+=`.** `offset += 16` was there to tell the optimizer the offset stays non-negative
  for the checked loads; with unchecked ones it only leaves an overflow check (9 instructions against 7).
- **Comparing with a splat is one `cmeq`**, so `ByteLanes.matching(_:)` needs no SWAR: `v .== SIMD16(repeating: b)` is
  two vectors. Its lanes are all ones, so the high-bit spread before `shrn` or the NEON gather disappears; and LLVM merges
  tests one bit apart (`== 0x2B | == 0x23` → `and #0xF7` and one `cmeq`). A test that once caught low-bit garbage
  through `matching(0)` (the 0x70 bug) stops testing anything once matching is clean: build its input with
  `init(highBits:)`.
- **Don't walk dense candidates one at a time; compute the answer for the block.** The pattern search tested each
  candidate lane (about 100 instructions a candidate block). Walking them as a mask (9 a candidate) looked better on
  paper and ran 2–3x slower when every offset was a candidate: a serial chain against the old fully unrolled lane
  tests. Comparing every pattern byte at all 16 offsets (n shifted loads, `cmeq`, AND) in a block that has candidates
  gives the first or last match directly: −78% instructions, 5.5x faster dense; 18x faster at a quarter density
  (branch-bound before); candidate-free blocks untouched. Benchmark rows without candidates can't show this: add dense
  ones before changing the code, so they have a "before".
- **Removing checks can make a loop worse.** GHASH's 128-byte batches through a typed view lost 9 compares, but LLVM
  moved Karatsuba's middle XOR into general registers (171 → 173 instructions, 14 → 22 lane moves). Count after every
  such change; keep what's better.
- **Fewer instructions needn't mean faster** where a latency bounds the loop: SHA's 19–21% fewer instructions left its
  1 MB time flat (the `sha256h` chain), and one run's +19% on 64-byte messages was noise (re-run alone: +2.6%).
- **Swift Testing's `#expect` can't decompose a method call on a non-escapable span** (`#expect(span.bytesEqual(o))`:
  "requires that 'RawSpan' conform to 'Escapable'"): put the result in a local first. Comparisons (`== nil`) are fine.

## Noncopyable continuations and buffer leases (2026-11-25)

BytesAsync on the standard library's `Continuation`, `withPermit`, a closable `AsyncIndexPool`, and
`BlockBufferPool.Buffer` leases. Numbers: `Bytes/Benchmarks/RESULTS.md`, Disk's and NativeAEA's RESULTS.md (2026-11-25).

- **macOS 27's `Continuation<Success, Failure>` is noncopyable**: `resume` consumes it, and one dropped unresumed traps
  ("deinitialized without being resumed"). A lost path is now a crash where it was a hang, and a double resume doesn't
  compile; it's unconditionally `Sendable`, and allocates nothing (no checked/unsafe split for debug and release).
- **A closure can't consume a parameter it captures**, so the continuation can't go into a `Mutex.withLock` closure as
  it is: `var held = Optional(consume c)` outside, `held.take()` inside. Written once, as `wait(in:_:)` (decide under
  the lock: keep the continuation or answer now; the helper traps with a message if a path does neither, or both).
- **Noncopyable shapes that work**: `withLock` returning a noncopyable value; a noncopyable enum switched on directly
  (`switch state.withLock { … }`, or `switch consume x`); optional stored properties moved out with `take()`; a ring of
  `UniqueArray<Element?>`. **Ones that don't**: tuples and arrays of noncopyable values (structs and `WaiterQueue`
  instead); `Optional.map` on one (`if let`); `discard self` in a type with a class reference (a sentinel value the
  deinit checks instead: `Buffer.detach()` sets −1).
- **Noncopyable lifetimes are lexical**: a lease's deinit runs at the end of its scope, not after its last use, even at
  `-O` (the review's probe): `pool.bytes(block.buffer.index, …)` then a write, in a `while let block` body, is safe.
- **Assigning across an `await` keeps the old value until the call returns**: `block = try await source.nextBlock()`
  holds the previous lease while it waits. Set `block = nil` first where a pool is small; moving it into what keeps it
  (`previous = consume chunk`) before the next wait is fine.
- **A closure returning a noncopyable value in `compactMap` compiles to a discard**, with only an "unused result"
  warning: two tests dropped every lease they meant to collect. Treat that warning as an error near noncopyable values.
- **Swift Testing**: `#expect`/`#require` can't decompose a call on a noncopyable value either: locals first.
  `.timeLimit` can't end a test whose task waits on a continuation nobody resumes (cancellation doesn't reach it): a
  lost-wakeup break hangs until `gtimeout` kills it (kill the `swiftpm-testing-helper` left behind).
- **Other compilers' region checks need `Sendable` on what leaves a lock.** Xcode's compiler accepted a `WaiterQueue` or
  an enum of continuations returned from `withLock`; SocketStream's PR toolchain warned ("cannot be returned"). A
  conditional `Sendable` on `WaiterQueue`, and `Sendable` on the enums and structs that carry continuations out, cleared
  both: build BytesAsync's clients with every toolchain that uses it.
- **Compiler bugs** (`~/Scratch/swift-bugs/`, ready to file): `holder?.token.use()` on an optional noncopyable `let` is
  "consumed more than once", or "copy of noncopyable typed value" when the payload is generic (29; unwrap with `if let`);
  IRGen overflows its stack on a `Continuation<Element, Never>??` in generic code at `-Onone` (30; a noncopyable enum
  instead of the double optional).
- **Contended async rows measure the scheduler.** Baselines from two runs put the 8-task index pool at +64% (2.06 →
  3.38 ms, instructions +6%); an A/B in one process (old design, new, and the old logic on the new continuation,
  alternated 35 times) put the medians within 9–19% with overlapping spreads, the new continuation sometimes slower and
  sometimes faster. Judge such rows by instructions, mallocs, and the clients' rows (Disk, NativeAEA: flat), and compare
  times only within one process. `withPermit`'s body crosses modules as a partial apply (one `swift_task_alloc` a
  permit, no `swift_allocObject`): fine around a syscall, not in a hot loop.
- **Don't run several packages' suites at once when tests have time limits**: NativeAEA's budget-0 extraction (2.4 s
  alone, 34 s in its own full suite) passed 60 s while Disk's, BytesCompression's and NativeZip's suites ran beside it.

## Matching libzstd 1.6.0's encoder cycle for cycle (2026-11-25)

The zstd encoder against libzstd 1.6.0, levels 1–4 (open items 10, 11, 13a). Numbers and steps:
`BytesCompression/Benchmarks/RESULTS-zstd-encoder.md` ("Against libzstd 1.6.0").

- **libzstd 1.6.0's gain isn't in its source** for this path: `zstd_fast.c`/`zstd_double_fast.c` changed 4 lines each
  (asserts), the Huffman encoder only a BMI2 dispatch; 1.6.0's histograms gained SVE2 (not on M1). Homebrew's bottle is
  built by a newer clang (minimum OS 27.0): its 2–18% fewer instructions are the compiler's.
- **LLVM rematerializes 64-bit constants inside loops** (`mov` + 3 `movk` per use: the hash primes) rather than keep
  them in a register. Loading them from a stored property (a runtime value, set in `init`) put them in registers for
  the loop: fast's search 59 → 51 instructions a position. Look for `movk` runs in `Tools/loops`' output.
- **Swift emits no TBAA**: after a store into a `UInt32` table, LLVM reloads every byte value it loaded before it from
  the input (it may alias). Carry the loaded value (`value0`, the next position's candidates) in locals instead of
  re-reading `base + position`.
- **A call in the loop (`memmove` for literals) costs the registers around it**: values live across it spill to the
  stack, every position, even when the call is rare. An inline copy (16-byte chunks, then 8/4/2/1) kept them in
  registers; the last literals, copied once a block, keep `memcpy` (an inline copy was 8% of random input's profile).
- **Branch mispredictions bound dfast** (dickens level 3: about 40% of cycles discarded, 70% of the mispredictions the
  match tests themselves). Fetching the next position's long and short candidates a position ahead, and coding an
  invalid candidate as the complement of the position's bytes (`csinv`, no flag), made each test one compare with
  nothing to branch on before it. LLVM split a separate `valid` flag back into `cset`/`tbnz` branches.
- **Index-space positions** (`base = source − indexBase`, as libzstd's `base`) turn table entries into addresses with
  one add: no conversion per candidate.
- **Writing blocks straight into the caller's output needs room for every check the block encoder makes before it
  writes**, not just the block stored raw: the entropy stage reserves 3 table descriptions (240 bytes) and stored 31–211-
  byte blocks raw when given less, where libzstd compressed them (707 bulk-test failures; caught only by the bulk
  sweep, now by a fast test at every size 24–300 into `maximumCompressedSize`).
- **A block with no sequences gains nothing from raw literals**: skip copying them and read them in place.
- **Fusing a copy with the hash that reads the same bytes** (XXH64 over raw blocks while copying): random decode −23%.
- **`defer` for state that must advance however a function exits**: `compressAll` advanced its next frame's index
  after the loop, so a `throw` for a full output left the next frame starting at the same index, matching against the
  failed frame's positions (offsets pointing ahead: corrupt frames).
- **Comments in reference sources can be wrong about constants**: libzstd's `RANK_POSITION_DISTINCT_COUNT_CUTOFF` is
  `158 + ZSTD_highbit32(158)` = 165, though its comment says 166. The port followed the comment, so the bucket of
  symbols counted exactly 164 times wasn't quicksorted as libzstd's is, and two tied symbols swapped code lengths:
  frames 1–2 bytes off on 2 of 6.15 M sweep frames. Evaluate macros (compile them and print) instead of reading them.
  Found by decoding both frames' Huffman weights with libzstd's `HUF_readStats` and comparing libzstd's `HUF_sort`
  order (static functions reached by `#include "huf_compress.c"` in a probe) with ours.
- **Compressing one input over and over lets the branch predictor learn it**: M1's predictor memorizes a 4–64 KB
  input's match outcomes across repeated calls, and how well depends on the loop's branch layout, not its work.
  Repeated bodies showed us 7–16% behind libzstd at level 3 with instructions at parity (all of it "discarded" work);
  a different body each call (slices of the same file, the same sequence for both) cost both sides 30% more cycles
  and put us at −2.3 to +0.7%. Measure codecs on varied inputs (the harness's `enc bodies` rows), and suspect
  memorization when a small repeated input's mispredictions don't match a larger one's.
- **Pipeline what misses, not what hits**: fetching dfast's long candidate a position ahead pays for itself (its table
  misses on large inputs); fetching the short one ahead too cost 1.5–2% instructions for nothing. The libzstd shape
  (only indices ahead) was 5–17% slower in our build at equal instructions.
- **Profilers name inlined code after its origin**: `Tools/profile` (inlined frames from the dSYM) and LLDB
  breakpoints by name (inlined locations too) reported "protocol witness for `Equatable.==` in `Int`",
  `IndexingIterator.next`, and `Strideable.advanced` in the entropy stage: integer compares and loop steps inlined
  from the standard library, not calls. `Tools/calls` (static call sites) settles it.
- **Tried and not kept**: workspace coloring and zeroing the histogram on read (no change in store misses; the latter
  kept for simplicity), dropping dfast's `ip+256` prefetch (neutral), a branch-free 8-byte backward catch-up (2–9%
  slower: the byte loop's branch predicts), folding `rep1 > 0` into the repeat test with a select (LLVM rebuilt the
  branch; libzstd's clang unswitches its loop on `offset_1 == 0` instead).

## Errors that say what failed, `Compressor`'s gaps, detection, and limits that aren't reservations (2026-11-25)

Open items 27, 25, 24, and 15. Numbers: `BytesCompression/RESULTS.md` (2026-11-25, "Errors, `Compressor`, detection").

- **One rule tells "unsupported" from "corrupt"**: what a format's specification *reserves for future use* (gzip's
  reserved FLG bits, xz's reserved flags and check types, zstd's reserved frame bit) is `unsupported`, since a newer
  writer may set it (RFC 1952 says so of gzip's bits; liblzma reports xz's as unsupported options); what the
  specification rules out or calls corrupt (zstd's block type 3) is `invalidValue`. Decide each site from the
  specification's own words, and check the CRC before the reserved bits: damage first.
- **An error enum that every codec throws stays payload-free**: `BytesError` is one byte in a register on every hot
  path's error edge. `unsupported(feature)` or a located error would make it a multi-word value there; offsets stay the
  readers' opt-in (`located(_:)`).
- **A streaming decoder that remembers its failure should remember *which***: bzip2's rethrew `invalidValue` after
  any error, so a `checksumMismatch` became `invalidValue` on the next call. Keep the error in the failed state.
- **An enum gaining an associated value loses its synthesized `==`**: bzip2's `Stage.failed(BytesError)` broke an
  `== .streamHeader` test; use `if case`.
- **A struct that force-unwraps optional members by a "current format" breaks when they're freed**: `Compressor`
  dispatched on `format` and unwrapped encoders; `releaseMemory()` needed a ready flag and its kept-format markers
  cleared (the review caught both traps before they shipped).
- **A limit isn't an allocation size**: `decompressAll(_:maximumSize:)` reserved `maximumSize` when the size was
  unknown; `maximumSize: .max` trapped ("failed to allocate 9223372036854775839 bytes"). Start from a stated size or an
  estimate, floor it (BGZF's empty last member states 0: a retry that multiplies 0 never grows), and grow by retrying.
  Believe stated sizes only as far as the input can expand.
- **Detection by magic has a zlib-shaped hole**: zlib's two-byte header passes on about 1 in 1,000 random inputs
  (measured 200 in 200,000), twice the 1-in-2,000 estimate once preset dictionaries are accepted (so their decoder can
  say `unsupported`). Test it last; no other recognized format's first two bytes pass it.
- **A variable-size header doesn't fit a fixed staging buffer**: gzip names and comments have no limit, so the encoders
  deliver a custom header ahead of their staged output (one compare per delivery), not through the staging buffer or
  the parallel encoder's 16-byte `small`.
- **`#require` can't take an expression producing a span** (`RawSpan` isn't `Escapable`): bind the result to a local
  first, as with `~Copyable` values.

## Growing buffers, checked storage, and cancellation as its own error (2026-11-25)

Bytes' API items 18–21 and 23; numbers in `Bytes/Benchmarks/RESULTS.md`.

- **A `~Copyable` optional stored property**: `x!.method()` works for a `mutating` method, but `x!.property` in a read
  consumes it ("cannot partially consume 'self'", or "'self' used after consume"); borrow with `switch x { case let
  .some(v): … }`. Inside a `mutating` method, a `switch` borrow of one stored property can coexist with `inout` access
  to others (`&last`, `&first!`, `&middle!`), but not with a call to another `mutating` method on `self`: make that
  method `static` and pass the properties it needs `inout`.
- **`private(set)` setters can't be used from `@inlinable` code**: give a `@frozen` type `@usableFromInline` stored
  properties and public computed getters.
- **`bitCast` needs a `ConvertibleFromBytes` destination**: tuples aren't; `InlineArray<2, UInt64>` is (Poly1305 reads
  a 16-byte element as two words that way).
- **Test literals viewed as raw bytes**: `[1, 2, 3].span.bytes` is an `[Int]`'s 24 bytes. Type the array (`let b:
  [UInt8] = …`); an `OutputRawSpan`'s `append(copying:)` has a `Span<UInt8>` overload that infers bytes.
- **A package builds its dependencies in its own `.build`**: after breaking and restoring a file in Bytes, a build of
  BytesCompression doesn't refresh Bytes' own test binary. Rebuild the package whose tests run, or they test the break.
- **A break test can be masked by the next check**: with a stop flag set before the call, no worker takes segment 0, the
  join gives up at once, and the check before the sequential decode reports the stop: removing the check before the
  join changes nothing a test can see. That check matters only when workers stop midway, which no test can arrange.
- **Moving a helper's public uses to a new member of another module** needs that module imported in every file that
  uses it, and `public import` where `@inlinable` code does (member import visibility).

## Twelve AES chains, a GCM loop that's busy not waiting, and arrays lent across an await (2026-11-27)

Items 7 and 8; numbers in `Bytes/Benchmarks/RESULTS.md`.

- **Count every vector µop, not just the bound you're attacking**: 12 AES chains gave −18% (AES-128) and −25% (AES-256),
  not the 1.5x of counting rounds alone; once the chains don't bind, every vector µop does: the rounds, the counter,
  the last round, and the final XOR, about 12.5 a block in all (corrected 2026-11-29: this said "besides the rounds").
  `aese`+`aesmc` fuse into one slot. (A count here of "152 of them in 33 cycles" was dropped 2026-11-29: 4.6 a cycle is
  above the 3.7–3.95 pairs a cycle measured, and the record doesn't say what was counted.)
- **Specialize a kernel per key size and layout** with an `@inline(__always)` body called with constants from one
  `@inline(never)` switch: the last keys become real registers (a `(lastKey, finalKey)` select cost two copies), and
  12 states plus 15 keys fit with no spill. Check fusion in the disassembly: every `aesmc vN` right after `aese vN`.
- **A loop running 65 cycles against a 32-cycle chain bound isn't necessarily waiting on a chain**: GCM's stitched loop
  retires useful work in 67% of slots at 2.3 SIMD instructions a cycle. Shortening its GHASH recurrence cut 7% of
  instructions and no time. Measure `Tools/counters --mode bottlenecks` and `simd_fp_unit_instructions` before
  restructuring for latency.
- **The compiler's scalarization can be the better code**: LLVM computes Karatsuba's `x₀ ⊕ x₁` (only lane 0 of
  `x ⊕ swap(x)` is used) in general registers, four moves and an `eor`. Forcing it into vectors (`ext`) made GCM open
  18% slower: in a loop bound by vector throughput, integer pipes are free capacity. Schoolbook's fourth `pmull` lost the
  same way.
- **An array's new capacity can be lent across an await**: reserve (which also makes shared storage unique), take
  `withUnsafeMutableBufferPointer`'s base past `count`, let the body write it, then `append(addingCapacity: written)`
  setting `initializedCount` without writing (enough capacity: same storage, bytes kept). The array is `inout` for the
  whole call, so nothing moves it. Count `finalize`'s result, not what the body reports.
- **Exact `reserveCapacity(count + n)` each round reallocates each round** (256 of 256). Count capacity changes.
  (Corrected 2026-12-11: Swift's `Array` never calls `realloc`, so each round is malloc, move, free: quadratic. See
  "Mallocs and system calls toward zero".)

## Patterns from registers, complemented tables, and one more fold lane (2026-11-27, later)

Item 9; numbers in `Bytes/Benchmarks/RESULTS.md`.

- **A short back-reference is a pattern, not a copy**: load the 16 bytes before the destination once, `tbl` them into
  the pattern from phase 0 and from byte 16 (index `(16 − d) + i % d`), store, then store the first register at a stride
  of `16 − 16 % d` from `32 − 32 % d`. No load waits on a store; distances 1–15 all ran at the same speed, 2–5x the
  old paths. The note blamed store forwarding; the instruction counts (3x a distance-8 copy) said the path.
- **Check which API the hot loop actually calls** before changing one: DEFLATE's fast loop had its own copy and never
  reached the overrunning API the plan targeted. And an inlined fallback grows every loop that inlines the API: move
  it out of line taking values (Brotli +1.4% instructions → +1.0%).
- **Out-of-range lanes of `tbl` are 0, so store a table complemented** when its "invalid" value is 0xFF: a `tbl`
  plus one `mvn` replaces `movi` 0xFF plus `tbx` (one vector slot fewer per 16 lanes on the M1 Max). Write the
  constants complemented: complementing literals in an initializer didn't fold, and cost every call.
- **Read per-iteration work before quoting a throughput**: a Base64 row's iteration is several megabytes; dividing by
  one call's size read 2.35 GB/s for a 10 GB/s kernel.
- **"More accumulators can't help" was wrong for CRC-32's fold**: eight ran at 90% of the vector bound and twelve at
  about 98% (−11%, libdeflate's count). A pipe-bound estimate isn't a reason to skip the measurement.
- **Exact minimums from a baseline** (`.statistics.histogram.minNonZeroValue` per row) settle millisecond rows that
  `bench-table` rounds to two digits; compare them against a control row (libdeflate) in the same runs.

## exFAT, FAT, and what a volume refuses (2026-11-27)

The survey's extraction bugs; numbers in `Disk/RESULTS.md`. `hdiutil` images on macOS 27.2.

- **exFAT and FAT refuse far more than hard links**: `link` and `mkfifo` are `ENOTSUP`; of the user flags only
  `UF_HIDDEN` and `UF_IMMUTABLE` stick (`UF_NODUMP`, `APPEND`, `OPAQUE`, `COMPRESSED`, `TRACKED`, `DATAVAULT`:
  `EINVAL`); there's no `decmpfs` (`VOL_CAP_FMT_DECMPFS_COMPRESSION` off), so a `.xip` failed at its first compressed
  file; and `renameatx_np(RENAME_EXCL)` is `ENOTSUP`, so publishing a staging directory failed whatever the archive
  held. Symbolic links, `lchmod`, times, and extended attributes (AppleDouble) work; modes all read 0700. Ask the volume
  (`fgetattrlist` capabilities) once per destination, and retry what a volume refuses without it.
- **Every item on such a volume has a `._NAME` file** (the kernel's `com.apple.provenance` alone makes one), listed by
  `readdir`; a rename of `NAME` takes it along. Anything counting a directory's items (unwrapping one top-level item)
  must see past it, only where `VOL_CAP_INT_EXTENDED_ATTR` is off.
- **`fcopyfile`'s metadata isn't Disk's**: `COPYFILE_STAT`/`ALL` rewrite the quarantine (agent dropped, time set to
  now), and `COPYFILE_SECURITY` copies `uchg` before the quarantine can be set. `COPYFILE_DATA | COPYFILE_XATTR` keeps a
  compressed source compressed on APFS/HFS+ (and sets `UF_COMPRESSED`: keep it when setting flags afterwards, or the
  copy reads empty) and decompresses onto exFAT.
- **`EPERM` from `linkat` isn't the volume**: a locked (`uchg`) target gives it on every volume. A fallback keyed on it
  would hide an ordering bug as silent copies.
- **A copy standing in for a hard link has to wait for the deferred pass**, which gives hard-linked files with locking
  flags, extended attributes, or an ACL their metadata after the writers.
- **Fault injection didn't find the publish bug; a real exFAT image did** on its first run. Both: faults for the error
  paths in the fast set, one image there too (2 s), the matrix of four in bulk (7 s).
- **`hdiutil create -fs MS-DOS` at 64 MB is FAT16**: name `MS-DOS FAT32`. `hdiutil create`/`attach`/`detach` now warn
  that they're deprecated for `diskutil image`; exit statuses are unchanged.
- **Xcode can keep a stale product module of a local package**: after a file was added to Disk, Nunarchiver's build
  emitted Disk's module but never copied it to `Products/Debug/Disk.swiftmodule` (still two days old), so NativeAEA
  failed with "cannot find 'VolumeShortfalls' in scope" while `swift build` passed. Compare the product's date with
  `Intermediates.noindex/Disk.build/…/Disk.swiftmodule`; removing the product module directory made the next build copy
  it. It happened again after the next Disk change (a link error, the old `discard()`), so `Nunarchiver/build.sh` now
  checks after every build: a product module older than its intermediate is removed and the build run once more.
- **ZipCrypto's check is one byte**: about 1 wrong password in 256 passes it and decrypts garbage, failing the entry's
  decoding or CRC. The app asked again only on `.incorrectPassword`, so its password test failed 1 run in 256; an
  encrypted entry failing either way now asks again. Find such a password with `passwordMatches` in a loop (about 256
  tries) for a deterministic test.
  - **…but not when it's damage**: "asks again" alone made a damaged archive with the right password say "the password
    is incorrect" forever (the step-4 review). Each file has its own check byte: two or more passing means the password
    is right (1 in 65,536 otherwise), so the failure is damage. Ask again only when at most one vouches, and stop
    after three prompts.

## One archive layer, two tools, and the app (2026-11-27)

`NativeArchives` (the archive layer's steps 4 and 5; `NativeArchives/ARCHITECTURE.md`).

- **A moved tool is checked against its old binary, output and exit status and tree**: a script running both on every
  archive of a set in every mode, and on prompts, wildcards, and errors, diffing all three. 44 cases, 0 differences,
  rerun after every fix.
- **A tool that cleans up in the background must wait before exiting**: a discard renamed aside and removed on a queue
  returns at once, but a process that exits then leaves the hidden tree (19,000 files in the review's probe). Wait at
  exit, say so, and let a second Ctrl-C skip it.
- **A progress line on standard error collides with everything else on the terminal**: prompts (`readpassphrase`
  writes to the tty) and messages on either stream. Pause drawing from a prompt's question to its answer, erase the line
  before other output, end it (or erase it) before a failure is printed.
- **`script(1)` sends EOF when its input ends**: a probe piping answers into it must keep the pipe open (`sleep` after
  the last answer), or the program's next read gets EOF and it looks like the prompt lost the answer.
- **ArgumentParser's validation errors exit 64** (`EX_USAGE`), not 2: say so in the help, or map them.
- **Swift 6.4.4 crashed in LLVM's verifier** ("Instruction does not dominate all uses", a `swift_bridgeObjectRelease`
  of a phi) on `try String(hexadecimal: f().span.bytes)` in a function with typed throws, `f` throwing and returning an
  array: binding the array to a `let` first compiles. Not reduced or reported yet.
- **The Edit tool's trailing-space trap struck again** (`public ` → `package ` glued `packagestatic`): replace
  `public static` with `package static`, never a bare keyword with its space.
- **Disk's large files needed their size first** (APFS compression's chunk table is sized by it); a single compressed
  stream's size is known only at its end. `Planner.beginStreamedFile` writes such a file plain, its pieces in order,
  the last one marked (`piece(…, isLast: true)`), its size set then.

## tar and cpio (2026-11-27)

NativeAEA's `TarWalker` and generalized `CpioWalker` (`NativeArchives/RESULTS.md`, "Step 6's timings").

- **The archivers' own quirks decide the tests**: macOS `tar`'s ustar and gnutar carry no extended attributes (pax
  does, as AppleDouble `._` entries before each item and, with `--mac-metadata`, as records); bsdcpio has no `crc`
  format; `ditto -c` writes its `._` entries *after* their items, with the item's link count; `ditto` and macOS
  `tar`'s pax read a FIFO's contents (they block forever on one), bsdcpio and ustar don't.
- **An AppleDouble entry after its item needs Disk to attach by path** (`Planner.addAttachments(…toPath:)`): the item
  is planned before its `._` entry is read. Applied in the deferred pass, mode and times left as written; a symbolic
  link (`ELOOP`) passed over.
- **tar names hard links' targets by path**: `Planner.hardLink(_:toPath:)` stores the target's path in the arena, as a
  token's link does; no table of every path in the walker.
- **macOS `tar` puts `com.apple.provenance` on every entry** (a pax `LIBARCHIVE.xattr` and `SCHILY.xattr` record, and
  a `._` AppleDouble entry): left out, compared as bytes before anything is made, or it's 20 mallocs an entry. It's
  the system's attribute; Disk's AppleDouble reader leaves it out for ZIP too.
- **`firstRange(of:)` on `[UInt8]` allocated as it searched** (200 an entry in a pax header); `removeLast()` on an
  `ArraySlice` of a shared array copies it. Byte loops and narrowed ranges instead: tar's per-entry mallocs went from
  23 to none (308 → 316 for 1,000 → 4,000 files), instructions down a third.
- **`??` with a throwing right side rethrows untyped** in a typed-throws function: spell it out with `if let`.
- **A grep pipeline buffers a hung test's output**: run long suites as `Tools/job`s and read the log; `sample` on the
  test process (0% CPU) showed the archiver blocked on the FIFO, not our code.
- **The step-6 review found what every tool-made archive passed** (`TarEdgeTests` builds tars byte by byte):
  - Numbers: 19 pax digits and `position + size` overflowed (a trap on a hostile tar); a pax or base-256 size reserved
    as claimed (a petabyte when listing, whose limit was `.max`). Digits capped at 18, sizes at 2^60, gathers at
    256 MiB, reservations at 1 MiB until the bytes come.
  - The archive's own `com.apple.quarantine` (pax, AppleDouble-less `XAT`, `.aar` too) replaced the extraction's:
    Disk's deferred pass set it after the writer's. It now skips the archive's whenever the extraction sets one.
  - Attributes by path after a file is finished (`ditto -c`'s `._NAME` after a read-only `NAME`) failed `EACCES`:
    owner-write and `UF_IMMUTABLE`/`UF_APPEND` are lent for the calls, and those records run after the full ones.
  - Hard links by path made in parallel lanes: a link to a link's name raced its target (301-link chain). The planner
    resolves a chain to its first file.
  - Detection: a tar whose first member is named `bvx2…`/`BZh9…`/`PK…` is a tar by its checksum, checked first; a
    gzipped text starting `070701` isn't cpio unless the whole first header parses and its name's NUL is in place.
  - Also: tars without end blocks whatever the last size; GNU's negative base-256 times; `._.` (the root); v7
    directories; `._NAME` without the AppleDouble magic is a file (the header is carried when its magic is in the
    next chunk); empty attribute names passed over; a link to itself kept.
  - Left as they are: links resolve to a path's last state (an archive naming one path twice), a hard link to a
    symbolic link (links before symlinks), gzip's trailing garbage is an error (gzip warns), cpio `crc` sums unchecked.

## Decoding multi-unit streams in parallel (2026-11-27)

BytesCompressionAsync's `ParallelStreamSource` (BytesCompression/RESULTS.md).

- **Decode a unit whole into a slot, hand it out in order from one emitter.** LZMA and Zstandard need their window, so
  a unit can't be decoded straight into the consumer's pool buffers; decoding ahead needs about decoders × unit size of
  memory however it's arranged (`xz -T0` holds as much). Decoders take a slot, then the next unit, so the units in
  flight are consecutive and a ring indexed by unit % slots needs no more checks.
- **Find independent units without decoding**: xz's indexes from the end, Zstandard's frame and block headers, bzip2's
  48-bit magic at every bit. Fall back to the in-order decoder for anything irregular, so errors stay that decoder's.
- **bzip2 false matches are cheap to make on purpose** (the symbol map after a block's header can spell the magic):
  accept a block only where the previous one ended; budget the wasted decoding and decode in order past it.
- **Check a block before handing out any of it**: expanding into the slot in the decoder, CRC included, also halved
  the emitter's work (+2.9% instructions against serial on 1 GB, from +9.8%).
- **A fallback can hide a bug from tests**: with the scan's chunk overlap removed, the in-order fallback decoded the
  missed blocks and every test passed; a counter of fallback decodes asserted at 0 caught it.
- **"protocol witness for Equatable.== in conformance Int" in a profile can be an inlined scope, not a call**: a
  `Range` iterator's compare carries the witness's debug scope. Confirm with `Tools/calls` (no call sites) and `sample`
  before chasing it.
- **Rolled loops over an `InlineArray` of SIMD constants stay rolled** (through memory, about 150 instructions per 16
  bytes); spelled out with locals: 16 `cmeq`, constants rematerialized with `movi`.
- **One file's writes go one at a time, in order** (APFS, M1 Max, 1 GiB in 1 MiB `pwrite`s; probe in
  `~/Scratch/step6-parallel.noindex/probe-pwrite`): one thread 234 ms; 4–8 threads on the same file 323–331 ms (1.4x),
  truncated to its size first 264–270, preallocated (`F_PREALLOCATE`) 321–377, in piece order (turns) 246–253. Disk
  wrote a large plain file's pieces in any order, so `nunarchive` lost to `pzstd -dc > file` (275 ± 40 ms against
  242) though it decoded 27% faster (`-t`: 131 against 167). Plain pieces now take turns, as compressed ones did:
  197 ± 7.5 ms, and a 1 GB file from a tar 162 ms with 8 writers (was 266 ± 69; 160 with one). When a decoder wins
  and the extraction doesn't, time the writer counts (`--writer-threads 1`) before the decoder.
- **Two decoders of one format must refuse the same streams** (review, 2026-11-27): Zstandard's one-shot decoder had the
  whole frame as history and never checked offsets against the frame's window (streaming does, through its window's
  size), so frames decoded one-shot in slots took what decoding in order refused; the format's size hint was dropped
  too. One-shot now moves its history's start to the window before each block: per block, nothing per sequence, the
  instruction counts unchanged. The two still differ within a block past the window (libzstd's do too): test matches
  well past it, and break the bound once to see the test fail.
- **A per-unit fallback is easy to make a per-unit allocation**: each frame too large for a slot made its own
  `ChunkedDecompressor` (2.5 MB of buffers). Keep one, made at the first, and count how many were made in a test.
- **Budget what a retry read, not what the first try planned**: bzip2's waste budget added a false match's count cut at
  the next match, though its decoder had read on to a block's reach.

## The classic Mac encodings (2026-11-27)

NativeMacEncodings (its RESULTS.md).

- **Archive Utility shells out for the old Mac formats**: it runs `/usr/bin/macbinary`, `/usr/bin/binhex`,
  `/usr/bin/applesingle` (one Apple tool under three names) and `uudecode -p`. `strings` on an app finds what it runs;
  measure those tools directly (scriptable, no dialogs).
- **Apple's tools have bugs not to copy**: `binhex` fails on any non-ASCII name (EEXIST); `macbinary` sets the
  modification time to the creation time; `applesingle` refuses the specification's 4-byte Mac file info entry and
  ignores version 1's dates. Flag masks measured bit by bit: 0x4EFF (MacBinary), 0xAC4E (BinHex, AppleSingle).
- **MacBinary I has no checksum: "the forks fit the file" is its strongest check**; with it none of 17,092 real `.bin`
  files matched.
- **Swift 6.4.4's optimizer crashed** (CopyPropagation, "Found ownership error", release only) on
  `MutableRawSpan(_unsafeStart: storage.base, …)` with `storage` a class in a `~Copyable` struct, in a `mutating`
  method: binding `let base = storage.base` first compiles. Not reduced or reported
  (`~/Scratch/step6-mac.noindex/compiler-crash/BinHex-crashing.swift`).
- **A job queued just before a planner failure is skipped by Disk's writers**: a "nothing left on disk" test needs the
  failure late enough that the job was written.
- **6-bit alphabets with gaps**: a 96-byte window of complemented values (a `tbl` of 64 and two `tbx` of 16) keeps
  BinHex's kernel at `vector128`; uuencode is arithmetic, `(c − 32) & 63`.
- **`#expect(slice == array)` compiled and always failed** (`ArraySlice` against `Array`): convert first.
- **Every format's resource fork goes through `maximumResourceForkSize`** (2026-11-27, review): MacBinary's skipped it
  (its fork is copied into Disk's plan like the others'); the limit test now runs every format with a fork.

## 7z extraction (2026-11-27)

Native7z (its RESULTS.md).

- **`7zz x` on macOS**: refuses links that point through other links ("Dangerous link via another link", exit 2)
  unless given `-snld20`; a `\` is part of a name, not a separator; modes are the archived ones less the umask,
  directories always owner-writable; links get their times.
- **7zz's multithreaded LZMA2 encoder resets the dictionary every 4 dictionaries** (128 MiB at the default 32 MiB):
  each such block decodes on its own, so one solid folder decodes in parallel (7zz `t` does the same).
- **Raw LZMA2 can go through the xz decoder** behind a stream and block header you make; never feed it an index, and
  stop at the coder's output size. (A raw `DecompressionFormat.lzma2` would save two CRCs per folder: proposed.)
- **Believe declared sizes only as far as the packed bytes can expand**: a table sized from a claimed size grew to
  26 GB on a hand-made 2^62-byte folder. Bound every coder size at parse time.
- **A 7z folder has one binding fewer than it has coders**, so a coder loop always leaves coders unreachable from the
  output: check reachability, not just indices.
- **Arrays stored in a decoder struct check their uniqueness on every write**: PPMd's 256-byte mask reset made 256
  calls per escape; raw tables with a `nonmutating set` removed them.
- **Decoders that run ahead and FIFO writers deadlock unless buffers are reserved in segment order**: the earliest
  unwritten segment must always hold its buffers. (Breaking the order failed no test: the race needs a worker
  preempted between claiming a segment and reserving for it.)
- **7zAES's key derivation (2^19 SHA-256 rounds) takes about 1 s per open in debug**: tests that reopen
  encrypted-header archives need a stride there.
- **Review fixes (2026-11-27, later)**: a coder declaring 0 inputs left its folder with no pack stream, and a size
  check indexed pack offsets that weren't there (refused at parse now); LZMA2's dictionary byte is checked in
  `FolderDecoder.check`, which every path runs before decoding or splitting into blocks (the block split read it raw).
  A link's claimed size made its capture buffer before decoding (176 bytes of archive took 2 GB): links of 4 × `PATH_MAX`
  or more are refused at planning, and their chunks used and given back as a file's.
- **A password check that's only plausible isn't proof**: a Copy folder under 7zAES accepts any key's first bytes.
  `checkPassword()` decodes the smallest first file (≤ 4 MiB, with a CRC) of an encrypted folder when there is one, and
  an encrypted header that matched its CRC proves the password too (7-Zip uses one for everything): after either,
  failures in encrypted folders are damage, not `incorrectPassword` (`isPasswordVerified`). Errors that aren't the
  password's (an unsupported method) are thrown, not `false`.
- **Duplicate claims key on the cleaned path**: `EntryPath.sanitize` drops `.` and empty components without setting
  `adjusted`, so keying on the raw name let `./a` race `a`. Keys are `String`s, which compare by canonical equivalence:
  NFC and NFD spellings are one claim (one file on APFS too); case collisions aren't (cross-format, planned separately).
- **`7zz x` names an unnamed file after the archive** (its name less the last extension, or with `~` when it has none)
  and skips an unnamed directory; a file named `.`/`..` becomes `_`. Native7z does the first and reports the second as
  a failure (`unsafePath`) rather than skipping it silently.

## Streaming block formats, `.Z`, and XXH32 (2026-11-27)

BytesCompression's `LZWDecoder`, `LZ4FrameDecoder`, `AppleFrameStream` (BytesCompression/RESULTS.md).

- **A block format streams by where each block goes, not by a resumable block decoder**: decode straight into the
  chunk when the block fits the room left; end the chunk early when it would fit an empty one; decode it apart (a
  window after a copy of the history) only when it fits none. Collect partial compressed blocks rather than declaring a
  block-sized unit, which would have become every pipeline's buffer size. Streaming cost 0.8–1.6% instructions.
- **Apple's LZ4 and LZFSE blocks reach into earlier blocks**: breaking the history made Compression's own streams
  fail. `lz4 -BD` blocks only do with `--single-thread` (multithreaded jobs start fresh): tests need that flag.
- **XXH32: four scalar chains beat one vector** (a SIMD4 of lanes is one dependent chain: 2.34 → 1.48 ms per 10 MB);
  keeping the word's multiply off the lane's chain gave 1.26 ms. LLVM's SLP vectorizer kept re-vectorizing the lanes
  (from word loads, a `SIMD4`, adjacent stores): read 64-bit halves, store lanes apart, re-check with `Tools/loops`.
- **Long matches at offsets under 16**: store the 16-byte period pattern every multiple of the offset rather than
  re-reading what was just stored (that copy was 26% of LZ4's time on binary data).
- **compress(1)**: writes nothing for empty input; macOS's `uncompress` and `gzip -d` refuse code widths under 12
  though `compress -b 9` writes them; a cut-short group's padding is stale buffer bytes, not zeros.
- **Comparing a Swift CLI with C tools at 1 MB is comparing startup** (about 10 M cycles for an empty run): measure
  cycles per process and subtract an empty run.
- **A failed rebuild after reverting a deliberate break leaves the broken test binary**: `--skip-build` then tests the
  break.
- **A dependent LZ4 frame starts with no history** (review, 2026-11-27): libLZ4 gives every frame an empty dictionary.
  Matches may reach only the frame's own output in the buffer (`min(end, decodedInFrame)`), in the caller's buffer and
  in the window alike; reaching the whole buffer read the previous frame's output.
- **"Wait for an emptier buffer" needs a progress rule the caller can't defeat**: deciding from the numbers alone (more
  than the least history in the buffer means output) mistook a caller keeping 256 KiB of history for output, and
  deferred its block every call. A block now waits once (a flag): the next call places it, in the window if needed.

## Names an archive repeats, full and read-only volumes (2026-11-28)

Step 7 (numbers in Disk/RESULTS.md, NativeAEA/RESULTS.md, Native7z/RESULTS.md,
NativeZipArchive/Benchmarks/RESULTS.md).

- **No folding function matches every volume**: APFS folds full case (σ/ς, ß/ss) and composes; HFS+ keeps Kelvin and K
  apart and ignores some characters; exFAT folds case but no diacritics; FAT folds no non-ASCII case. Find candidates
  with a fold more generous than any volume (uppercase, case/width/diacritic fold, ignorables stripped), and let the
  volume decide: the parents' inodes, then two `O_EXCL` creates in a probe directory. NFC/NFD are one name on all five
  volume types, FAT included.
- **exFAT and FAT find an item only through the spelling that made it** for rename and unlink, though `stat` and an
  exclusive create see either: exFAT for case pairs, FAT for NFC/NFD (it lists a composed name decomposed, then
  `rename` through the listed name fails `ENOENT`). Every rename or unlink of an item the extraction made goes through
  its own spelling (the claim's path), and a rename through a listed name retries the other normalizations on
  `ENOENT` (`Destination.publishUnwrapped`).
- **What the tools do with a name twice**: the command-line tools keep the last (`aa extract` and `ditto` keep the
  first entry's spelling and, for `aa`, its attributes, with the later contents; bsdtar the later spelling; bsdtar
  replaces a file with a later directory, the others don't); Archive Utility keeps the first (aar varies); unzip asks,
  `-n` keeps the first silently, `-f` on in-archive duplicates extracts nothing; 7zz asks, `-y` keeps the last and
  replaced a directory with a file, then failed what was beneath. bsdcpio keeps the first. `xip --expand` refuses any
  `.xip` Apple didn't sign, so it can't be probed with made ones.
- **Archive Utility counts names for one item or a folder from the archive**, not the disk: duplicates dropped still
  count; zip and 7z names counted decomposed, tar/aar/cpio as stored.
- **Unspecialized `filter` and `sort` on large structs box every element**: two `filter`s and a `filter`+`sorted` over
  Disk's post-pass records cost about 4 mallocs a file and 17 a directory (SDK-shaped aar 36,712 → 654 mallocs with
  index arrays instead). `--allocation-stacks` showed `_ArrayProtocol.filter<A>` and `_stableSortImpl`. Collect
  indices (`[Int]`) and sort those.
- **`benchmark thresholds update` writes `./Thresholds` under the working directory**, not the package's, and a file
  for every row (all metrics): pass `--path PKG/Thresholds`, keep only the rows and metrics meant (this repository's
  files hold `mallocCountTotal` alone). `--package-path` doesn't change it.
- **Foundation's `Process` decomposes its arguments**: a test passing NFC and NFD names to a tool got one name twice.
  Pass non-ASCII names through a file or `bash printf %b`.
- **`ditto` reads Info-ZIP's DOS time, not its extended timestamp** (odd seconds round up), and gives symbolic links
  and the directories it makes the extraction's time.
- **A test's orderings are forced, not repeated**: gates holding one entry's writer (earlier held, later held, both
  queued behind a held file with one writer) caught what 20 repetitions didn't.
- **`nunarchive -d` doubled ZIP's progress totals**: it set them from the central directory, and NativeZip (and
  Native7z) add their own. Each format sets its totals; nothing above it should.

## Disk as a whole, reviewed (2026-11-28, review 3)

Disk/RESULTS.md, "2026-11-28, review 3: the package as a whole" (14 findings, all fixed).

- **Recursion on a dispatch queue overflows**: its threads have 512 KB stacks; removing a tree recursively crashed at
  about 380 levels (a hostile archive's paths allow 512), and with a GUI app's 256-descriptor limit left everything.
  Walk iteratively with a descriptor budget; reopen a closed parent through the child's `..` (checked by device and
  inode), which is one call where walking down from an open ancestor is quadratic.
- **`withUnsafePointer(to: entry.pointee.d_name)` copies the 1 KB name**: take its address with
  `MemoryLayout<dirent>.offset(of: \.d_name)`.
- **exFAT and FAT inode numbers change after a file is written**: trust identity checks only where the volume reports
  `VOL_CAP_FMT_PERSISTENTOBJECTIDS`.
- **A re-open by path can land on a file swapped in**: `O_NOFOLLOW_ANY` stops links, not a hard link to someone else's
  file in a directory another user can write. A pass that re-opens by path checks device, inode, and link count. One
  `fstat` per small file costs about 1% of instructions and 25% more syscalls: record identity only where a later pass
  re-opens.
- **`com.apple.decmpfs` is invisible to `fgetxattr` without `XATTR_SHOWCOMPRESSION`**, and setting
  `com.apple.ResourceFork` on an APFS-compressed file decompresses it.
- **A worst-case size bound must be exact**: written with full chunks (`chunks * (chunkSize + 1)`) it was too strict,
  and a boundary test built on it passed against the code that trapped. Test at the exact bound.
- **Lexical symbolic-link checks are bypassed by chains** (`a/b -> ..`, then `a/escape -> b/..`), and a hard link to a
  symbolic link resolves its target from the new name's directory: resolve each component through the plan's links.
- **A mode-0200 file still takes `fsetxattr` through an `O_WRONLY` descriptor**; mode 0000 needs read lent by path.
- **`fcopyfile` from a file truncated mid-copy makes a shorter copy**: size a mapping from the copy, not the original.
- **Wall-clock watchdogs in tests fail under parallel load**: five packages' tests at once starved one for 30 s and
  its watchdog failed 39,558 waits. Watch progress (no wait ending for 30 s) and report the hung item once.
- **Moving calls onto the `Sys` wrappers changes `SyscallFaults`' `cancelAtCall` counts**.

## The record macros' expansions (2026-11-28)

Numbers in NativeAEA/RESULTS.md,
NativeZipArchive/Benchmarks/RESULTS.md, Bytes/Benchmarks/RESULTS.md.

- **Forcing a callee inline can push its caller over the hint**: with `@BinaryRecord`'s initializer `@inline(always)`,
  Bytes' generic `read(_:)` wrapper around it stayed a call (`specialized GenericBytesReader.read<A>`) under its own
  `@inline(__always)`. Make the wrappers `@inline(always)` too, and check the call site with `Tools/calls`, not the
  callee.
- **A function of many forced-inline calls still calls its trivial callees**: newc's header parser with 13
  `read(_:asciiHexDigits:)` (`@inline(always)`) keeps `RawSpan.byteCount`, `extracting`, and the reader's initializer as
  calls, so the per-field bounds checks don't fold (LESSONS 2026-11-23 again). Reshaping the input read cost 3% more.
- **A `switch` per digit mispredicts**: hexadecimal fields a digit at a time ran 11.6 ms for 260,000 fields, the SWAR
  reader 0.52 ms (22×) on 4.8× fewer instructions; validation per lane needs only the lane's high bit cleared first
  (`(b ^ 0x30) + 0x76` for digits, `(b | 0x20) ^ 0x60` in 1…6 for letters).
- **A large `~Escapable` struct is destroyed through its value witness**: 17 integers and 3 `RawSpan`s, stored to the
  stack and `outlined destroy`ed every iteration, in its own module too; up to about 3 spans and an `Int` stay in
  registers. Keep variable parts in small view structs beside an escapable fixed record. Even clean, the one-bounds-check
  shape saved 0.3% on ZIP's directory: the extra loads weren't the cost.
- **Macros must emit expressions, not interpret their text**: the byte order of an integer magic was taken from the
  attribute's spelling (`hasSuffix("littleEndian")`), so a constant order came out swapped, silently. Emit
  `ByteN(value, order)` and let the compiler fold it.
- **Generated code needs names no property can take**: `record`, `writer`, `start`, and `<field>Index` collided with
  properties; a prefix for fixed names (`__record`) and a suffix for per-field ones (`<field>__`) can't meet, where
  `__<field>` met `__record` for a field named `record`. Write properties through `self.`.
- **swift-syntax has no prebuilt for this toolchain** (`.build/prebuilts/swift-syntax/603.0.2` is empty though
  prebuilts are on): every package using `BytesMacros` builds it from source, ~3 minutes, again on each debug/release
  flip. Keep the macros out of low packages (BytesCompression, Disk) that everything else builds.
- **A record macro's feature pays only with clients**: three of the planned expansions (trailing spans, client errors,
  merged magics) had no record that gained from them once measured or traced through; plan each expansion with its
  migrations and drop it when they don't pay.

## One AEAD protocol, fixed-size keys, and secrets (2026-11-28, later)

Numbers in Bytes/Benchmarks/RESULTS.md.

- **An enum over two ciphers costs nothing when its methods are `@inline(__always)`**: TLS's and HPKE's switch moved
  into one `KeyedAEAD` with the same instructions on every row; a protocol existential would have dispatched per call.
- **A `~Copyable` secret spreads to whatever holds it**: NativeAEA's public `AEADecryptionKey` enum, NativeArchives'
  credentials, and the app would all have become `~Copyable` (pattern matches turned into consuming switches) for one
  wiped key. An immutable `final class` cleared in `deinit` wipes the same bytes once, when the last copy goes. Keep
  secrets inline where something hot or zero-allocation holds them (cipher states, TLS's and HPKE's), and clear only
  what lives long.
- **Clear with `memset_s`/`explicit_bzero`, not a store**: clearing memory about to be freed or leave scope is a dead
  store the optimizer may drop. BytesCrypto's `secureZero` is the one place it's done (scrypt's scratch, `SecretBytes`,
  `withRawRepresentation`'s stack buffer).
- **Wiping one copy is only as good as the copies on the way**: the review found the key still in the file's bytes and
  in PEM's decoded DER after `SecretBytes` took its copy. Trace a secret from where it's read and clear every buffer
  the code owns; say plainly which (a `String`) can't be.
- **Choose by exhaustive `switch`, not `==`**: `chaCha: suite == .chaCha20Poly1305SHA256` would make any new suite
  AES-GCM without a compiler error.

## Signing, constant time by counts, and partial specialization (2026-11-28, latest)

Numbers in Bytes/Benchmarks/RESULTS.md.

- **One generic parameter left unbound keeps everything below it unspecialized**: `signature<H>(digest:hashedWith:)`
  called from another module with `H` generic ran its curve arithmetic unspecialized too, though the curve was concrete:
  14.9 M instructions a P-256 signature against 2.0 M. Swift doesn't specialize partially. Split such a function: the
  part generic in the free parameter alone (the nonce's HMAC), and the heavy part called from where every type is known.
  `Tools/calls --callee 'specialized|witness'` and an instruction count per operation find it.
- **Instruction counts from `proc_pid_rusage` include the kernel's work for the process**: 170 instructions per
  operation of noise between identical runs, 1,400 before a warm-up pass took the page faults and first-use costs.
  Take each secret's minimum over repeats (noise only adds), compare it with the noise, and prove the check with a
  positive control (verification, variable-time by design, differs by 3,400 per operation). Counts catch paths of
  different length; equal-length secret branches need the static list (`Tools/calls --branches`, each forward branch
  traced to its compare).
- **PSTATE.DIT is nearly free on Apple's cores**: within noise on signing and ECDH (+0.1–0.2% cycles). Set it by the
  register's generic name (`S3_3_C4_C2_5`) so it assembles for any target, and only where `hw.optional.arm.FEAT_DIT`
  says the CPU has it (the instruction traps otherwise).
- **A key's algorithm identifier is a restriction**: an `id-RSASSA-PSS` key verifies PSS only, and with its stated
  parameters only (RFC 4055); test that PKCS #1 v1.5 and other parameters fail with such a key, as the Wycheproof
  `_params` sets allow.
- **`#expect` can't take a `RawSpan` argument, and a `#require` on an optional parameter's value is a no-op**: bind
  results to locals first; unwrap what must not be nil before passing it where nil means "the default".
- **Noise as the widest spread lets one outlier hide the signal**: one interrupted run widened `ct-check`'s limit
  past a real 500-instruction difference. Measure noise robustly (the gap between the two smallest runs), and test the
  check with an outlier as well as a positive control.
- **A test that fails for the wrong reason proves nothing**: "salt + 1 must fail" passed because a longer salt also
  breaks decoding, while the rule it meant (the key's salt as a minimum) was wrong. Test a restriction with a signature
  that's otherwise valid.
- **Disassembler operands aren't positional by kind**: `tbz w0, #0x3, 0x38` has two hex numbers; the branch target is
  the last operand.
- **DIT set around the computation, not part of it**: wrap the whole loop that touches secrets (nonce generation and
  conversions too), and check the compiled code for arithmetic after the restore (a volatile `msr` orders memory, not
  registers).
- **Strict memory safety on a class with pointer storage**: the class is flagged ("has storage involving unsafe types")
  until it's `@safe` (it hides the pointer behind a safe interface) or `@unsafe`; every read of the stored pointer, even
  `.count`, then needs `unsafe`, and `withUnsafeBytes` on a span doesn't.
- **A nested type shadows a module-level one of the same name**: `HPKE.AEAD` (an enum of identifiers) hides the
  `AEAD` protocol inside `HPKE`; it resolves as intended there, but a public protocol of that name would need
  qualifying wherever the two meet.

## Beating BoringSSL: what Swift can and can't reach (2026-11-28, later)

CryptoComparison/RESULTS.md, phases 3–9 (what changed and the numbers).

- **Borrows through UInt128's bit 127 compile badly**: `sbb` as `(a − b − borrow) >> 127` on UInt128 became five
  instructions a limb (`subs`, `ngc`, `adds`, `adc`, `asr`); two `subtractingReportingOverflow` calls become one `sbcs`.
  P-256's ECDH lost 13% of its instructions to that alone. Additions through UInt128 compile fine (`adcs`).
- **Interleaved carry chains make LLVM save the flags** (`mrs`/`msr NZCV`): folding a chain into its neighbor removed
  the saves (−10% instructions) and cost 3.5% of the cycles (the rounds then waited on each other). Judge carry-chain
  changes by cycles; clang's `__builtin_addcll` in an `always_inline` C function did better than any Swift form (−12%
  cycles an ECDH), while a plain C CIOS Montgomery product for RSA was twice as slow as the Swift product scanning
  (that was the C's form, not CIOS: Swift CIOS in four-limb windows replaced the product scanning on 2026-12-21, "RSA's
  products at the multipliers' bound").
- **C in a module header is compiled by Swift's LLVM, with its limits**: a helper with loops over computed bounds
  (`count` parameters) stayed rolled with the limbs in stack arrays, and a helper taking `uint64_t z[9]` by pointer cost
  8% more cycles than the same code in one function. Constant bounds, one function.
- **Dedicated squares and fewer instructions can lose**: P-256's square (10 products instead of 16) took fewer
  instructions and more cycles in Swift and in C; its doubling shifts form one serial chain. Count cycles, not
  instructions, for anything latency-bound.
- **A destructive instruction run on a just-copied register costs latency**: SHA-256's `sha256h` is tied to its first
  operand, so the abcd it overwrites must be copied for `sha256h2`. LLVM ties `sha256h` to the copy: 93 cycles a block;
  BoringSSL's assignment (copy for `sha256h2`'s source, both in place) 85 in a C probe that pins it. No source order
  changes LLVM's choice; only inline assembly does. `Tools/cpu-probe insn sha` gives the latencies.
- **At short sizes, the shortest chain wins, not the fewest instructions**: ChaCha20's key block in scalar code (four
  independent quarter rounds of 1-cycle operations) beat the 4-lane vector pass (2–3-cycle operations in one chain) for
  an empty message, 0.12 against 0.30 µs, while the vector pass won from 16 bytes (it also makes the keystream). GCM's
  short path is limited by loop exits mispredicted between calls of different lengths (`Tools/counters`: 12.8% of
  cycles discarded), not by AES or GHASH.
- **A struct's fields stay in registers; an `InlineArray` passed through helpers is copied**: bitsliced AES with its
  eight planes in an `InlineArray<8, UInt64>` made 33 `memcpy` calls a batch (22 ms a megabyte); as eight fields, 4.3 ms,
  ahead of BoringSSL's C. Read large constant tables (the round keys) through a pointer taken once.
- **Inserting bytes into a vector one at a time is a dependent chain**: a 13-byte TLS header padded that way cost more
  than its GHASH. Overlapping word loads shifted into place (8+8, 4+4, bytes below 4) read any 1–15 bytes without
  reading past them.
- **Parallel MACs combine by powers**: chunk c's GHASH from zero is g_c; the whole is y ← y·Hᴸ ⊕ g_c in order (L its
  blocks), Poly1305 likewise mod 2¹³⁰ − 5 with rᴸ, which isn't clamped: the general product needs 26-bit limbs (the
  64-bit absorb's trick relies on the clamp). A product's rare final carry escaped whole-message differential tests;
  a direct test at the limbs' extremes against schoolbook arithmetic caught it. Test arithmetic directly, not only
  through the protocol built on it.
- **Constructed inputs reach "rare" branches**: RSA's long division adds back with probability of order 2/b (Knuth),
  about once in 2⁶³ steps for random inputs with 64-bit limbs; Hacker's Delight's divmnu case (normalized top limbs 2⁶³ − 1 and 2⁶³ over 2⁶³, 0, …, 1) reaches it every
  time, so the test fails when the add-back is removed. And prove before claiming: the ladder's last-window doubling
  case, believed reachable at k = n − 2, needs m ≡ n (mod 32) for a 1…16 digit, impossible for both curves' orders.
- **Inline-asm-free AES on 64-bit is bitsliced**: BearSSL's `aes_ct64` port matched FIPS 197 and 600 random
  comparisons on its first run; check each block position, since the transposes place blocks differently.

## BytesCrypto against BoringSSL, and a regression nobody saw (2026-11-28, last)

CryptoComparison/RESULTS.md, "Method" and "2026-11-28: phase 0, the curves' 2.4× regression"; numbers also in
Bytes/Benchmarks/RESULTS.md.

- **A function past the inliner's budget keeps `InlineArray`'s index checks as calls**, even for constant indices:
  P-256's ladder, with point doubling and addition inlined into it, had 5,383 calls to `specialized
  InlineArray<>._checkIndex` and ran 2.4× the instructions it had two days before. Nothing in its source changed but
  access levels (`internal` → `package`), which moved the inliner's decisions. Out-of-line point operations, each small
  enough to fold its checks, brought it back. Check hot functions with `Tools/calls --callee _checkIndex`; compare
  instruction counts against old baselines after any sweeping change, even an access-level one.
- **Ask the old baselines first**: `Tools/bench-table PKG --metric Instructions OLD NEW` across the history found the
  regression in seconds; a plan built on today's numbers alone had blamed the whole gap to BoringSSL on missing tables.
- **swift-crypto on Darwin is CryptoKit** (5.x has no switch); its BoringSSL build needs its `canImport(CryptoKit)` and
  `canImport(CommonCrypto)` gates forced, BoringSSL linked on Darwin, and a macOS 26 minimum. `OPENSSL_NO_ASM` gives
  BoringSSL's portable C (AES-GCM 1 MB 155 → 8,276 µs), the fair competitor for portable builds.
- **Swift's `Builtin` reaches `aese`, `aesmc`, `sha256h`, and `pmull`** (`pmull64` is one `pmull.1q`), not overloaded
  intrinsics (`tbl1`); the C shims are `always_inline` already, so this changes which module holds them, not the code.

## Allocations and system calls in Disk and the parallel sources (2026-11-28, last)

Numbers in Disk/RESULTS.md and BytesCompression/RESULTS.md ("allocations and system calls"); surveys in
`~/Scratch/disk-alloc-survey.noindex` and `~/Scratch/compression-alloc-survey.noindex`.

- **`contains(where:)` across a module can box every element**: Disk's post passes called it with a key path on an
  array of structs from another module, unspecialized, a malloc per element (4,195 for 2,000 hard links). An index
  loop, or `@inlinable` callers that let it specialize; `Tools/allocations --history` names the frame.
- **CoreFoundation can fold without allocating**: a reused `CFMutableString` pointed at the caller's UTF-16 buffer
  (`CFStringSetExternalCharactersNoCopy`) folds in place; when the fold outgrows the buffer CF reallocates it, which
  `CFStringGetCharactersPtr` returning another pointer reveals (then fall back). Differential-test the in-place path
  against the copying one on names whose fold grows.
- **Make a path's directories from the full path down**: `mkdirat` of the whole path first, recursing to the parent
  only on `ENOENT`, costs one call where everything or nothing but the leaf exists (most extractions), against one per
  level before.
- **A read-ahead window should follow the gap between reads**: the zstd walk's headers are a block apart. A fixed
  window too small leaves a `pread` per header for small blocks; too large copies every large block between headers.
  Read far ahead only after a small gap; a refill starting at the offset asked for means the window's end is hit only
  by chance, so a test needs a sweep of shifts (a leading skippable frame a byte longer each time) to reach it.
- **`DispatchQueue.concurrentPerform` allocates every call** (a closure box, two block copies, libdispatch's
  continuations: 5 mallocs, about 3 system calls); `dispatch_apply_f` is unavailable in Swift. Run a one-item round on
  the calling thread.
- **Measure before believing a fix took**: the ParallelDeflate change targeted one-chunk rounds, but the probe's
  64 KiB flushes were split into two 32 KiB chunks (the job sizing spreads short input over lanes), so its count
  didn't move until the probe flushed 16 KiB.
- **A streaming decoder's `.finished` isn't always the end**: `.Z` reports it wherever its input runs out, and the
  concatenating formats when a stream ends with more to come; ask `DecompressionFormat.endIsFinal(unconsumed:
  inputEnded:)`. And input ending inside a stream is a failure, never a shorter result.
- **`fgetxattr` into a buffer smaller than the value may work, until it doesn't**: reading `com.apple.decmpfs`'s
  16-byte header succeeded from the kernel's cached header and failed `ERANGE` (once in 300) when the file system
  answered, for an inline file whose value is longer. Read a prefix only where the call promises it (the resource
  fork's `position`); otherwise handle `ERANGE`. A test that fails once in hundreds: `swift test --repeat-until fail
  --maximum-repetitions N`, then print what the call returned.

## Variable indices into stored arrays, and what writing the docs found (2026-11-29)

Numbers in CryptoComparison/RESULTS.md "2026-11-29: round 2"; the review's findings and counts in its "Round 2 in
detail".

- **A stored `InlineArray` indexed by a variable is copied to the stack for the access**, around every round of a
  loop: `AES.encryptBlocks` (`roundKeys[round]`) and `AESGCM.absorbAggregated` (`powers[count − 1 − index]`) moved the
  whole array through memory each iteration. Cycles fell far more than instructions when it went (a 64-byte GCM seal:
  −38% instructions, −66% cycles): each copy's loads wait on its stores (store-to-load forwarding). Read such tables at
  constant indices: all the keys into `let`s and a `switch` on the count (`batches12` had found the same), or one
  value-generic specialization per count. A local copy of the array (`let keys = roundKeys`) doesn't help (LLVM merges
  it back), and neither does going through its `span` (a `memcpy` of the whole struct). Look for `ldp`/`stp` pairs of
  q-registers around each round in `objdump`.
- **The Release configuration compiles a module header's C with `optsize`**: SwiftPM's Xcode-style Release build
  gives the header functions `optsize`, and LLVM doesn't fully unroll under it. Inlined into Swift, they take the
  caller's attributes and unroll; only an out-of-line copy (a protocol witness) stays rolled. Read the function's
  attributes in the IR (`Tools/swiftc-target … -emit-ir`) before blaming the C. A first reading of the out-of-line copy
  (rolled loops, called with `bl`) as "the product is rolled everywhere" was wrong: check the hot callers with
  `Tools/calls --callee` and `Tools/loops`.
- **DIT on Apple platforms**: `timingsafe_enable_if_supported()`/`timingsafe_restore_if_supported(_:)` (macOS 15.2, iOS
  18.2) check the CPU, put the speculation barrier Apple asks for after the write, and nest. Swift's `Darwin` doesn't
  export them: wrap them in a C header. An enable and restore cost about 38 ns on an M1 Max (20 for a bare `msr` pair):
  nothing on a signature, a third of a short AEAD message.
- **`@inline(__always)` on a function a caller grew past was ignored three times in one function**
  (`Poly1305.blocks` in `ChaCha20Poly1305.seal`): `@inline(always)`, and no nested function capturing `var`s (one cost a
  `swift_beginAccess` call per message).
- **A carry written as a `Bool` can become a branch, depending on where it's inlined**: Poly1305's `(c ? 1 : 0)`
  compiled to `adds; b.lo` in some inlined copies and `cset` in others of the same function, so a MAC over secret
  state branched on its carries. Take carries as a 128-bit sum's top word (`UInt128(a) &+ UInt128(b)`, then `&>> 64`),
  and check every inlined copy with `Tools/calls --branches`: each `b.lo`/`b.hs` must follow a compare of a length or
  offset, never an `adds` on secret data. Constant time can cost: the empty ChaCha20-Poly1305 seal lost 20 ns, the
  serial carry chain replacing a branch the core had predicted.
- **Writing the documentation was a performance review.** Explaining each path, with its listing, to a reader found
  four leads in an afternoon that two optimization phases had walked past: the key copies, the out-of-line calls, the
  capture, and a stale comment that sent the docs the wrong way. Describe the code from its object file, not from its
  comments, and treat every "why is this here" as a measurement to take.

## Distributing and measuring the app (2026-11-29)

`Nunarchiver/RESULTS.md`.

- **A distributable build without a Developer ID certificate on the Mac**: `xcodebuild archive -allowProvisioningUpdates`,
  then `-exportArchive` with `method` `developer-id`, `destination` `export`, `signingStyle` `automatic`, and the team:
  Xcode makes the Developer ID Application certificate through the signed-in account. Check with `codesign -dvv`
  (Authority, `flags=0x10000(runtime)`, Timestamp) and `spctl -a -vv -t exec`. Notarizing uploads the app to Apple: ask first.
- **Time the app by its own log line, not `open -W`**: `open -W -n -a APP ARCHIVE` (with the archive cloned into an
  empty directory) also counts the launch and the second the app waits before quitting, ~1.35 s of every row.
  Nunarchiver's `mise run bench` does it for every format; a failure's alert holds `open -W` until someone clicks OK or
  the time limit kills the app.
- **Read a fixture's generator before adding it to a benchmark list**: `nativezip-formats/ppmd.zip` is method 98 on a
  payload that isn't PPMd, the unsupported-method case, and the app's alert for it is right.
- **archive-coverage's trees have a read-only directory** (`modes/read-only-directory`): `rm -rf` of an expanded tree
  fails until `chmod -R u+w` (and `chflags -R nouchg` for flags).

## Separate Debug and Release apps (2026-12-04)

`Nunarchiver/mise.toml`.

- **In an Xcode 27 JSON project (`project.xcproj`), a plain setting beats its `[config=…]` variant in the same
  dictionary**: a target's `"PRODUCT_NAME": "Nunarchiver"` beside `"PRODUCT_NAME[config=Debug]": "Nunarchiver Debug"`
  built Debug as `Nunarchiver.app`, silently (xcconfig files resolve the other way). Write every configuration's key
  (`[config=Debug]` and `[config=Release]`) and check with `xcodebuild -showBuildSettings -configuration Debug`.
- **Two builds of one app need more than two bundle identifiers to stay apart**: Nunarchiver's Debug build is
  "Nunarchiver Debug" (`com.jonshier.Nunarchiver.debug`, `AppIcon-Debug`), and also logs under its own subsystem, keeps
  its own Application Support folder (both builds rewrote one sweep journal, each dropping the other's folders), and
  ranks its document types `Alternate` (`LSHandlerRank` in Info.plist takes `$(NUNARCHIVER_HANDLER_RANK)`), so it never
  becomes the default for archives. Keep `PRODUCT_MODULE_NAME` fixed when the product name changes, and point the tests'
  `TEST_HOST` at each configuration's executable. Remove (and `lsregister -u`) the old build under the old name.

## Build actions as mise tasks (2026-12-04)

`Nunarchiver/mise.toml` (mise 2026.12.2) replaced Nunarchiver's `build.sh` and `bench.sh` and the icon commands.

- **mise renders every `run` script as a Tera template**: Bash's `${#array[@]}` opens a Tera comment ("Closing comment
  tag `#}` not found"), and `{{`/`{%` would be read too. Wrap each script's Bash in `{% raw %}` … `{% endraw %}`.
- **Shared shell functions without a separate file**: a `[vars]` string inserted with `{{vars.lib}}` before the raw
  block. mise expands `$VAR`s in vars as it loads them, warning about every undefined local variable in the functions:
  `[settings] env_shell_expand = false` in that file stops it.
- **Arguments through `usage`** (a KDL spec; options are `flag "--app <app>"`, not `option`): each lands in an
  environment variable (`usage_app`, `usage_release=true`); a variadic `arg "[x]..." var=#true` arrives shell-quoted in
  one variable (`'a b' 'C=1'`), so `args=(); eval "args=(${usage_x:-})"`. `$@` is empty. Options for a variadic
  argument go after `--`.
- Inline scripts run with `sh -o errexit -c` unless the task says `shell = "bash -c"` (macOS's Bash 3.2); `quiet =
  true` drops the echoed first line, so stdout carries only the script's output; the task's exit status is mise's; the
  working directory is the file's directory from anywhere below it (`mise -C DIR` from elsewhere). A new file needs
  `mise trust FILE` once.
- `sources`/`outputs` skip a task while every output is newer than every source (`mise run --force TASK` runs it).
- **`grep -q` under `pipefail` can turn a match into a failure**: grep exits at the first match, the writer (`otool -l`)
  dies of SIGPIPE, and the pipeline's status is the writer's. Use `grep … > /dev/null` where pipefail is on (shellcheck's
  SC2337 finds it).

## A benchmark pass on the M3 Ultra: `@export`, CMO, bounds that wrapped, parking workers (2026-12-05)

Numbers: `Bytes/Benchmarks/RESULTS.md`, `BytesCompression/RESULTS.md`, `CryptoComparison/RESULTS.md`; what was
deferred, with the reasons: the first two's 2026-12-05 sections.

**`@export` and cross-module optimization** (Swift 6.4.4, measured on every benchmark binary):

- `@export(implementation)` (≈ `@_alwaysEmitIntoClient`) on **generic** code gives clients the same code as
  `@inlinable` and stops the library emitting unspecialized generic copies, which survive `-dead_strip` in executables:
  613 declarations in Bytes took 9.6–20.3% of `__text` off each benchmark binary (535 after the exception below; the
  binaries ended the pass 331–363 KB, 8.5–19.5%, smaller), instruction counts the
  same except LEB128's read, 8.7% fewer (an `@usableFromInline` helper had been a thunk to a signature-optimized copy
  made only because Bytes emitted the generic caller). On **non-generic** code that isn't inlined it compiles one copy
  per client module, differently (Base64's 40 B rows ±0.6%): keep `@inlinable` there. On internal stored properties it
  replaces `@usableFromInline` and drops the unused accessors.
- It refuses what `@inlinable` allows: "cannot partially consume … of non-frozen usableFromInline type within a function
  annotated `@_alwaysEmitIntoClient`" (four of `AsyncQueue`'s, left `@inlinable`). It's a silent no-op on a type.
- **Not inside an internal or `package` type**: a 6.5-dev compiler (SocketStream's PR toolchain) fails SIL verification
  ("alwaysEmitIntoClient function must be serialized") on any `@export(implementation)` member of a non-public type,
  nested or not, under `-enable-testing`, which every debug `swift build` passes; members of public types, `package`
  members of public types, and top-level declarations are fine, and 6.4 accepts all of them. swiftlang/swift#90225,
  fixed upstream after that toolchain. The 78 such declarations (`Load`, `Store`, the shuffles, `AsyncQueue`'s and
  `AsyncLimits`' states, `HashBuffer`, `P256Field`, `FieldElement`, …) went back to `@inlinable`/`@usableFromInline`.
  Found only by building every package: build the toolchain-pinned ones after a change to Bytes' attributes.
- `@export(interface)` can't be combined with `@usableFromInline`, and an internal or `package` declaration with it
  can't be called from `@inlinable` code: it's for public API only, and changed nothing on helpers already out of line.
- **Default CMO is load-bearing**: SwiftPM's release builds (whole-module, with the driver's `-enable-default-cmo`)
  carry small public and `@usableFromInline` bodies, synthesized `==` of public enums (`BitOrder`, 14 calls in a hot
  loop), and small getters to clients unmarked. Without it (`-disable-cmo`, the driver flag; `-Xfrontend -disable-cmo`
  is overridden) Bits rows took +267%. A mark matters only for what CMO doesn't carry: generics, large bodies.
- Rejected: `-Xswiftc -cross-module-optimization` (breaks linking swift-argument-parser's conformance descriptor in
  package-benchmark's tool; on library targets alone it took CRC-32 of 64 B −14%, which `@inlinable` wrappers over an
  `@usableFromInline` `_update` give without it); full LTO (`--experimental-lto-mode=full`; `-Xswiftc -lto=llvm-full`
  breaks Swift Build): Bytes rows +50–200%, `__text` +7–9%; one LLVM module per Swift module (`-num-threads 0`, which
  Swift Build overrides with its own `-num-threads 32`): LLVM then inlined `BrotliStream.decodeCommands` and
  `decodeCommandsFast` into `run` (+8% on Brotli decode). A hot callee that must stay out of line says
  `@inline(never)`; the file split isn't a promise.

**Bounds that wrapped** (each found by review, each test seen failing first):

- A guard `count + overrun <= room` in signed arithmetic wraps for a count near `Int.max` and lets unchecked moves
  write past the buffer (`BytesWriter.copy(fromDistance:count:allowingOverrun:)`); `offset + width <= limit` likewise
  (bit fields, `commonPrefixLength`). Compare in unsigned, or subtract on the side that can't go negative. One more
  instruction per copy costs Brotli's decode 0.8–2.1% (millions of short copies): measure each form.
- An exit test's `.failure` passes on any crash, an out-of-bounds read's SIGBUS included, so a test meant to see a
  precondition passed with the fix reverted: `#expect(processExitsWith: .signal(SIGTRAP))`.
- **SwiftPM's debug builds didn't recompile a test file after an `@inline(always)` body in Bytes changed**: the test
  ran the old body inlined, passed with the fix reverted, and crashed with it in. Touch the test files after changing an
  inlined body, before believing a before/after test result. Again on 2026-12-06 with an `@export(implementation)
  @inline(__always)` body (`ifComplete`) under the Swift Build backend (`manifest.pif` in the scratch directory),
  which also prints no "Compiling" lines, so a log can't tell you whether the client was rebuilt.
- A corrupt Zstandard block wrote past its 128 KiB maximum until the output ended (a 37-byte frame filled 4 MiB, and
  `Decompressor` grew its buffer to its limit for it): bound each block by the maximum plus the wild copies' overrun,
  and report reaching that bound as corrupt. A content size the input can't expand to is input that ended (a cut
  frame looks the same), which the truncation tests expect.

**Constant time**: `subtractWithBorrow` rewritten with two `subtractingReportingOverflow`s became one `sbcs` per limb
where the differences are used, but in a loop keeping only the borrow (`Residue.init(canonicalWords:)`, which sees RFC
6979's nonce candidates and imported keys) LLVM made it a limb-by-limb comparison with an early `b.lo`. A borrow through
a UInt128's bit 127 still left one on P-384's order (top three limbs all ones); bit 64 (`>> 64 & 1`) left none.
`CryptoComparison/codegen-check` now has `nobranch PATTERN KINDS` to hold it (since 2026-12-21 a `nobranch` row of
`Bytes/codegen-gates.tsv`, `Tools/codegen-gates`). Guard pages (`mmap`, `PROT_NONE` either
side) catch over-reads a guard band in an array can't: a padded load reading past the message and masking the extra
gave correct results and died only there (`GuardPageTests`).

**Parking workers** (`ChunkScheduler`, the parallel encoders): spinning on `sched_yield` while a slot's previous chunk
was undelivered made 1,600–1,900 syscalls per call at 32 lanes. Waking every parked worker on each delivery tripled the
syscalls of a 24-lane row (52 → 160). Parking after 16 rounds on a semaphore per slot looked right and had a lost
wake-up: workers for chunks `i` and `i + slotCount` share the slot, and the later one could take the signal meant for
the earlier, which then waited for a delivery only it could cause (seen only with delays injected between registering
and waiting). One semaphore per worker, the registry (`waitingFor`) under the lock and out of the slots (TSan flagged
the slots' shared field), each registration signalled exactly once. The same review found an older hang: a worker took
an index, then saw the stop flag and dropped the chunk, and the worker `slotCount` later waited for it forever: check
the stop before taking work, never after.

**Copying out in parallel**: decoders of multi-unit streams copy their own units into the consumer's blocks (offsets
assigned in order under the lock, buffers acquired strictly in block order, full blocks pushed by whoever holds a
token, re-checking after each push: without the re-check a block filled meanwhile was stranded): zstd at 32 decoders
−20%, not the −40% hoped, because the rest is decode and task start-up (a version copying nothing reached only −30%).
Measure what a removed stage would save before restructuring for it.

**Tools**: package-benchmark runs every executable target whose directory is `Benchmarks`, so a driver there (Bytes'
`CryptoTiming`) fails the whole run: `--skip-target` (Bytes' `bench` passes it). `Tools/syscalls` (System Trace, no
sudo) names the calls behind package-benchmark's `.syscalls` count and their callers; no events dropped at a million
calls; ~28 µs of recording per call. Patching with `patch` leaves `.orig` files beside a hunk applied with an offset:
SwiftPM then warns about an unhandled file. A Perl substitution whose replacement holds a non-ASCII character upgrades
the whole file to characters and writes every existing UTF-8 byte encoded again (`…` became `â¦`): `-CSD`, or the
Edit tool.

## Against xaea: a decode window by its reader (2026-12-05)

NativeAEA/RESULTS.md, 2026-12-05. xaea (Rust, v0.2.2) extracts Xcode's `.aea` with 7-Zip's LZMA decoder (hand-written
aarch64 loop), all file-system calls on 6–10 writer threads, and up to 160 decoded segments buffered ahead.

- **An ordered consumer needs a window several times the decoders when nothing else limits it.** Segments decode in
  parallel but are consumed in order, and LZMA's time per byte varies 4x with content: one slow segment holds every
  buffer decoded after it, and with 8 extra buffers on 32 decoders the rest stopped. Verifying used 21 of 32 cores
  (54 s of CPU in 2.60 s) where xaea used 28 with more CPU (58 s in 2.08 s). Twice the decoders: 2.04 s (`.aea`),
  1.64 s from 2.03 (`.xip`). Read cores busy (CPU over wall) before blaming the decoder.
- **The same window bought an extraction nothing**, compressed or plain: it's bound by the file system (six writers
  in the kernel stayed best; 4, 8, and 10 were slower, 8 and 10 with 7–12 s more system time; 32 writers equal to 24;
  16 decoders equal to 32). So the window is chosen by the reader: deep when nothing holds buffers (verify, list,
  decrypt), 8 when writers do, rather than 0.85 GB more for every extraction.
- **Speculating on a file's storage form buys no wall time**: Xcode's two plain `.pkg`s (483 MB, 85% of the way
  through) are compressed, found not to pay, and read back and rewritten (17,664 `fgetxattr`s); storing them plain from
  the start (a throwaway build) saved 1.4 s of CPU and nothing of the 8 s. xaea's early give-up (2 MiB saving under
  2%) can't keep `aa extract`'s bytes: later chunks can make a fork pay.
- **Our other ideas' counterparts were already in place**: mode, times, and flags in one `fsetattrlist` (xaea's
  skipped `fchmod`s), 30,083 `mkdirat`s against xaea's 90,486 (60,404 `EEXIST`), positioned reads with MACs checked on
  the decoders. Each file's wait for a file-system permit is a task resume: 94,000 `workq_kernreturn` wakes from
  `swift_task_enqueueGlobalImpl` and 130,000 `bsdthread_ctl` QoS changes from `flagAsRunning`, off the critical path.

## Against xaea, second pass: lanes off the pool, the tail, two SHA streams (2026-12-05)

NativeAEA/RESULTS.md and Disk/RESULTS.md, 2026-12-05 (later).

- **Blocking work fed from the cooperative pool waits for the pool.** A writer resumed with a file system permit
  needed a pool thread first, and the decoders had them: the file system idled. Jobs on threads outside the pool
  (dispatch's global queues, or threads of one's own) start at once: compressed extraction 7.97 → 7.57 s, and the best
  file system width fell from 6 to 5 (system time grows with every lane: 15.9 s at 4, 36.1 s at 12, plain).
- **A thread per extraction costs a small extraction 40%** (141–145 against 100–104 µs for one file): drain on
  dispatch's threads and run the first few jobs on the caller (101–107 µs). Task-locals (injected faults, audits)
  don't follow work to another thread: capture and re-bind them in the job.
- **Whoever batches work must let a waiter take the batch.** Files prepared by a writer and made later were waited
  for by the planner while that writer's source waited for the planner. Offer the batch while blocked; the waiter sets
  its waited bit, then looks at the offers; the writer checks waited bits under the offers' lock, so one sees the other.
- **The end of an ordered parallel decode is one block long unless the tail is ordered by cost.** The last
  `decoders + extraBuffers` blocks claimed largest-stored-first: verify 2.04 → 1.87 s with a deeper window.
- **The kernel serializes writes to one file less than an in-order writer does**: decoders `pwrite` their own segments
  as they finish (2.22 → 2.00 s decrypting); truncate through the open file on failure, never by path.
- **Two interleaved SHA-256 streams run 1.52x one** on Apple cores (`sha256h` is latency-bound): worth it where two
  messages are at hand (MAC-only verification, 62 → 47 ms), a loss when it halves the tasks (pair only when messages
  outnumber cores).
- **`/.vol/DEVICE/INODE/path` with `XATTR_NOFOLLOW_ANY`** sets an attribute on a just-made directory in one call,
  safely against renames (the inode anchors it; no symlink is followed).
- **Swift 6.4 -Onone miscompiles a noncopyable enum with an `Optional<noncopyable>` payload** moved through a
  `switch consume` (a continuation destroyed without being resumed, debug builds only, intermittent): made the type
  copyable. Reproducer (25 lines, not filed): `~/Scratch/aea-fix-write.noindex/repro-cont/`.
- **Watchdogs in tests are tasks too**: one polling with a deadline reported a rescue when the full run kept it off
  the pool past the deadline; check the condition once more after the deadline. BytesCompression's full debug run
  starves async tests the same way (130–160 s before some run; a 1-minute limit then fails now and then).
- **Timing sweeps**: a few variants around the expected optimum, 2–3 rounds; stop when the trend is clear.

## APFS compression's codecs, chosen (2026-12-05)

NativeAEA/RESULTS.md, 2026-12-05 (later still). Every `decmpfs` codec is in BytesCompression.

- **zlib's resource-fork form (type 4) works** with afsctool's Resource Manager layout; the resource map at its end
  is required (without it `open` fails `EINVAL`, which an earlier probe took for "unsupported").
- **Rank codecs by the whole extraction, not the encoder**: with the file system the limit on 24 cores, LZFSE's 27%
  more CPU than LZBITMAP cost 0.2 s, and zlib 9's 1.7x zlib 6's CPU 3 s for no space. A 10-second chunk-level sweep
  on a 1/16 sample found the same order and ratios as the 2-minute Xcode runs: sweep small, confirm the finalists.
- **Read-back speed differs too**: zlib decodes at a quarter of LZBITMAP's speed per core (reading Xcode back: 5.1 s
  against 3.2 s); offer it as the smallest, not the default.

## Versions, a release Xcode, and notarization's checks (2026-12-06)

`Nunarchiver/mise.toml`: the `version` and `notarize` tasks, and `archive`'s `--bump`, `--notarize`, `--xcode`.

- **An Xcode 27 `project.xcproj` is JSON with trailing commas**: jq and yq both refuse it ("Expected another array
  element", "invalid character ']'"). Change a setting by line (Perl matching `"KEY": "value",`, counting the
  replacements) to keep the file's formatting; `agvtool` looks only for `project.pbxproj` and finds nothing.
- **A beta Xcode has `Contents/Resources/BetaVersion.plist`** (and `XcodeBeta.icns`); its build number's letter suffix
  isn't a test (release Xcodes have had one). `mdfind "kMDItemCFBundleIdentifier == 'com.apple.dt.Xcode'"` lists every
  Xcode, without hardcoding paths; `DEVELOPER_DIR` switches `xcodebuild` to one for a command.
- **A deployment target with a patch level the SDK doesn't know** (27.2.1, from the machine that made the project)
  makes the asset catalog compiler warn with the release Xcode 27.2 ("only knows how to compile for macOS 27.2"), and
  keeps the app off 27.2.0 for no API: use MAJOR.MINOR.
- **`syspolicy_check notary-submission` failed every Nunarchiver export on macOS 27.2.1** with "Gatekeeper rejected this
  file" and nothing more, while `spctl` accepted them and every check notarization documents passed (Developer ID
  Application, secure timestamp, Hardened Runtime, no `get-task-allow`). Its log shows `SecAssessmentCreate` failing
  with -50 (a parameter error) for our binaries only; an already-notarized third-party app passed. Built by Xcode 27.2
  or the 27.3 beta, the same. **It was wrong**: the notary service accepted 1.0.0 (1) with no issues in about two
  minutes. Don't gate on it; `syspolicy_check distribution` after stapling passed and is the useful one. (Probe apps
  signed with Apple Development fail it too, as they should: they say nothing about the SDK.)
- **The release flow that worked**: archive with a release Xcode, export as Developer ID, `ditto -c -k --keepParent`,
  `notarytool submit --wait`, `stapler staple`, then re-zip the stapled app. A quarantined copy unzipped from that zip
  assesses as "source=Notarized Developer ID" (`spctl -a -vv -t exec`).
- **notarytool's keychain profiles are invisible to `security find-generic-password`** (the data-protection keychain).
  Prove a profile with `xcrun notarytool history --keychain-profile NAME`: it authenticates and uploads nothing.

## Bytes against swift-binary-parsing `main`: why a library's reads don't inline (2026-12-06)

`BinaryParsingComparison/RESULTS.md` (2026-12-06) and `COMPARISON.md` (the write-up, with the patch in
`BinaryParsingComparison/Patches/`).

- **A counted append loop with a throwing call inside runs at store-to-load forwarding speed**: `for _ in 0..<count
  { try a.append(read()) }` stores the array's new count and reloads it from the header next iteration (7.3 cycles
  per `UInt32`, 343 µs for 196,608 values). `while input.count >= 4` with the same append took 76 µs (the count stays
  in a register), and `Array(unsafeUninitializedCapacity:)` with an index 12.8 µs (27×). A local array instead of
  `self.append` in an initializer changed nothing. Building an array from a throwing read: write in place, bounded by
  what the input can hold.
- **In place isn't free behind an untyped closure**: the untyped-`rethrows` form isn't inlined, so the second loop
  and the allocation call cost ELF's small tables 5–22%. Write in place where the closure inlines (typed throws).
- **`@usableFromInline` without `@inlinable` on a generic means clients call the unspecialized copy** (309
  instructions through witness tables for a two-guard divide). Check a library's hot internals with `Tools/calls`
  for `unspecialized` or plain generic callees.
- **An out-of-line getter on a throw path blocks inlining of the success path**: a public non-`@inlinable` `static
  var` used as an error constant is a call at every throw site, and with typed throws' availability check
  (`_stdlib_isOSVersionAtLeast…`) and `swift_willThrowTypedImpl` it pushed a 3-line slice past the inliner (44–48
  instructions). Making the constants `@inlinable` and dropping preconditions the guard had proven cut the zip parser
  34–54% in instructions.
- **An error that carries its location makes every throw site its own block** (no merging, more register pressure:
  the cursor spilled in the loop). A one-byte error enum merges them; the location can come from the cursor, since a
  throwing read consumes nothing.
- **Run-time byte order as `cond ? readBig() : readLittle()`** inlines two whole reads with their checks; one check,
  one load, and a select between `bigEndian`/`littleEndian` inlines.
- **Odd widths**: an 8-byte load at the value's start (or ending at its end, near the buffer's end) and a shift
  replaces a byte fold (4,461 K → 2,886 K instructions for 24-bit), but the run-time choice of position keeps the
  loop scalar; a literal width's overlapping loads inside the value (Bytes' `Byte3`) have no branch and vectorize.
- **Bytes lacked an in-place bulk read into an array**: the patched `Array(parsing:count:)` was 5× faster than Bytes'
  `forEach` and append (14 µs against 76 µs). Added the same day (`read(_:_:count:)`, `readArray`): the next section.
- **Reserving from an untrusted count**: `reserveCapacity(count)` before reading crashed on a claim of 2^53 elements
  (a 14-byte input) and reserved 4 TB on 2^40. Cap reservations at what the input can hold (AGENTS.md's hostile sizes).

## Bytes after the comparison: sub-spans, arrays in place, review fixes (2026-12-06)

`Bytes/Benchmarks/RESULTS.md` and `BinaryParsingComparison/RESULTS.md` (2026-12-06, later), `COMPARISON.md` ("What
Bytes changed").

- **`RawSpan.extracting(unchecked:)` loses a constant length**: it computes the count as `upper − lower` with an
  overflow check behind the range's `lower <= upper` precondition, and after it LLVM didn't fold a 46-byte section's
  field checks against 46. Building the sub-span from `withUnsafeBytes`' base address plus an offset the caller
  already proved (`RawSpan(_unsafeBytes:)`, then `_overrideLifetime(_:copying: span)`) cut fixed-size records 28% and
  prefixed sections 24%. Check a sub-span helper by whether the reads after it still compare against the length.
- **`Array.append(addingCapacity:)` and `Array(capacity:initializingWith:)` aren't inlined**: their closure, and any
  element closure inside it, become indirect calls. Cheap integers still win (in place, 127 K against 2,365 K
  instructions for 196,608 `UInt32`s), but 9–56 ELF headers through a closure were 20% slower in time than
  `reserveCapacity` and `append`. `append(addingCapacity:)` reserves exactly: a `reserveCapacity` before it cost
  20% more for 8 values.
- **A closure called from two sites isn't inlined**: `readArray` with an append path and an in-place path calls the
  element closure from both, and lost 12% to a written-out loop on 56 headers (10,131 against 9,013 instructions).
  A generic helper taking a closure stays one call site, or loses to the hand loop.
- **A clamp inside a shared inner loop costs every caller whose limit isn't constant**: `max(0, …)` in `_forEach`
  added 8.6–8.9% to `for`-`in` over 3-, 5-, 6-, and 7-byte values (through `nextSpan`, whose limit is variable). Clamp
  where the untrusted value enters (once per chunk in `nextSpan`), and document the inner function's precondition.
- **A negative count reaching an unchecked loop is a memory-safety bug**, not just a wrong result: `nextSpan(maxCount:
  -1)` moved the cursor before the span and the unchecked loads read there. Audit every `Int` parameter that becomes a
  loop bound or an offset for its negative case.
- **Macros must keep the read contract too**: a generated `write(to:)` that throws mid-record left a partial record,
  and a generated `init(parsing:)` that validated after reading consumed the bytes. Generate a position save and a
  `rewind(to:)` in a `do throws(BytesError)` around anything that can throw after the first write or read.
- **Macro arguments differ between the compiler and the test harness**: `0...11` reaches a macro as a
  `SequenceExprSyntax` from the compiler and as an `InfixOperatorExprSyntax` in `assertMacro`; handle both, or a check
  passes in tests and does nothing in builds (or the reverse).
- **Re-recording MacroTesting snapshots**: the environment variable isn't honored; set `record: .failed` in the
  suite's `.macros(…)` trait, run, and put `.missing` back.
- **A test touching the kernel's provenance can fail in an agent's shell** while the tracking probe says untracked
  (NativeZipArchive's `restoresALinksAttributes`): check the same entry's ordinary attributes before suspecting the
  parser.

## The parsing plan's phase A: protocol requirements, restored cursors, conformers (2026-12-06)

Numbers in `Bytes/Benchmarks/RESULTS.md` (the parsing additions).

- **Swift 6.4.4 doesn't devirtualize a `throws(E)` protocol requirement**, even on a concrete type in fully
  specialized code: `reader.read(.quic)` and `.leb128()` called `IntegerEncoding.decode` through the witness table
  (`witness_method` and `try_apply` survive in the optimized SIL; a `blr` per integer in the loop), 2.2× the
  instructions of a hand-written loop. A non-throwing requirement on the same protocol (`byteCount(of:)`) was
  devirtualized and inlined; the same typed-throws requirement on a protocol local to the client wasn't either (so
  it's typed throws, not the module boundary; Swift 6.0.3 devirtualized it: report 29 in `~/Scratch/swift-bugs/`). The
  requirement now returns its failure in the result (a byte count of 0: incomplete, negative: invalid) and the
  generic reads throw: LEB128 2.01 M → 1.35 M instructions, QUIC 831 K → 500 K (a hand loop: 382 K). Probe:
  `~/Scratch/bytes-bench-1206.noindex/probe`. Don't put a typed-throws requirement on a hot path; check a new
  protocol's generic users with `Tools/loops` (`+calls`, `blr`), because `Tools/calls` lists an indirect call as
  "(indirect)", not under a witness's name, and an agent's "no witness calls" check missed it.
- **A read that hands `&self` to code it doesn't control must restore the whole cursor on a throw**, not its
  offsets: the closure or a hand-written `init(parsing:)` can replace the cursor (`r = try r.readSection(…)`), and
  the old offsets written into a shorter span broke the invariant unchecked loads rely on (the review read 8 bytes
  past an array). Save `span` and `bitOrder` with the position and rebuild (`_restore`); `rewind(to:)` is safe
  (it preconditions), the offset stores weren't.
- **A public protocol's conformer is untrusted input to memory safety**: check a returned byte count against what
  remains (one unsigned compare: `UInt(n &- 1) < UInt(remaining)`) and precondition a prefix width against the
  reservation; a conformer's bug then traps instead of reading or writing past the span (+5% instructions on the
  LEB128 rows).
- One 8-byte big-endian load shifted by the length code (branch-free) decoded QUIC varints in 10% more instructions
  than a four-way switch on the length: try the branchy form before assuming branch-free is cheaper.

## The parsing plan's phase B: clients on the new API, and what each move cost (2026-12-06)

Numbers in each client's RESULTS.md (`parsing-1206-after` against
`pr-1206-before`). Five agents in four layers (BytesCrypto and MQTT; BytesCompression; Disk with NativeMacEncodings,
and HTTPBytes with SocketStream; NativeZip, and NativeAEA with Native7z), each replaced parser checked against a copy
of the old one kept in its tests (cuts at every byte, mutations, walkers at many block sizes).

- **A library helper isn't automatically cheaper than a hand-tuned client loop: measure each adoption.** Kept by hand
  after measuring: HPACK/QPACK prefix integers (Bytes' LEB128 decode, identical results over 200 K inputs: 41.8 → 49.8
  instructions at 2 bytes, 49–70 → 94.8 at 3–5, through the out-of-line longer path), HTTPBytes' scalar token test (a
  two-word map, 11 instructions a byte in `tokenEndNearEnd` against `ASCIISet.contains`'s 19, 12 after the fix below),
  and the two-member `matching` chains (MQTT's crossover rule: a set wins from about three members). Mixed: chunk sizes
  through `read(_:asciiHexDigitsUpTo: 8)` cost 117 instructions at 1–6 digits (85–201 before) but 334 at 8, where the
  second read throws.
- **Indexing a `SIMD16` by a variable shifts a 128-bit value** (16 instructions for `ASCIISet.contains`): reinterpret
  the vector as `SIMD2<UInt64>`, bind `.x`/`.y` to locals, and select the word with `byte & 8 != 0 ? high : low`
  (9 instructions, no branch). A dynamic subscript on the `SIMD2` went through the stack instead; the select on two
  locals became one `csel`.
- **A Foundation value type stored in a struct on a hot path costs hundreds of instructions a call**: `Calendar` is
  resilient, so a struct holding `Calendar?` sized its frame and found its fields at run time on every call (more than
  the 115-instruction DOS date conversion itself). Box it in a `final class` stored by reference. For scale:
  `Calendar.date(from:)` costs 4,500–6,500 instructions, `TimeZone.secondsFromGMT(for:)` about 2,300; NativeZip now
  converts DOS times by days-from-civil minus an offset cached for the stretch between transitions, shrunk 26 hours at
  each end (the largest offset difference, so a wall time there has exactly one reading), and asks `Calendar` only
  for out-of-range fields and times near a transition. It also fixed DOS years read in a non-Gregorian
  `Calendar.current` (Buddhist 2024 is 1481 CE).
- **`@BinaryRecord` on a `package` struct needs `package import Bytes`** in that module: its generated conformance
  members are `package` (a witness must be as visible as the type's conformance) and name Bytes' types. Under
  `internal import Bytes` it fails to compile; the macro can't generate narrower witnesses.
- **The macros' generic members (`init(parsing:)`, `write(to:)` over any cursor mode) were `@inlinable`** in public
  types, so every client linked unspecialized copies (38 indirect calls in one record's unused `write<A>`). They are
  now `@export(implementation)` in public types and stay `@inlinable` in `package` ones (swiftlang/swift#90225).
- **A test branch that only runs in an untracked process can be wrong for months**: NativeZip's link-attribute test
  expected `com.apple.provenance` restored, which Disk has deliberately never done; terminals are provenance-tracked,
  so only agents (untracked) took that branch and failed it. Run such tests with `Tools/untracked` after changing what
  they check.
- **A typed-throws closure literal passed to a generic untyped-throws parameter** still crashes Swift 6.4.4 for a
  `Void` result (IRGen at `-Onone`, `SILCloner` at `-O`): report 25 in `~/Scratch/swift-bugs` (also 6.0.3 and 6.5-dev),
  related to swiftlang/swift#92312. AGENTS.md's typed-throws rule already forbids the shape; NativeAEA hit it through a
  helper and moved to a generic typed-throws one.
- An adversarial review of BytesCompression's move onto `InputCarry` (30,007 mutated, split, and trickled inputs old
  against new, 25 LZMA2 chunk sequences against liblzma) found nothing; the review that found defects was the
  smaller-scoped one on cursor restoration (phase A). Reviews pay most where an invariant is implicit.

## Bytes API additions: digits, a third exit, positioned reads (2026-12-06)

`Writeups/Bytes-API-Additions-2026-12-06.md`; numbers in `Bytes/Benchmarks/RESULTS.md` and the clients' RESULTS.md
(same date).

- **A branchless word path can beat a loop with fewer instructions, when lengths vary.** `Int(asciiDigits:)` for 1–8
  digits as one word (overlapping loads, SWAR check and combine) runs 8% more instructions than an inlined digit loop
  over fields of 1–5 digits, and takes two thirds of its time: the loop's exit mispredicts as the length changes. A
  probe that timed one length per run found the loop ahead at short lengths, because the predictor learned the exit.
  Benchmark parsers of variable-length fields on mixed lengths. The same holds at 9–16 digits with two words (the
  leading digits shifted to the top of a load at the start, the last 8 from a load at the end, both checks ORed into
  one branch): 2.9× the inlined loop's speed.
- **An inline fast path costs the paths before it a little, even when never taken.** LEB128's 2-byte case inlined:
  46 → 22 instructions per 2-byte value, but +2–3 per 1-byte value at every call site (MQTT's 1-byte-only rows
  +0.4–1.1%): a third return merging with the 1-byte one and the call's result costs moves where they meet. Two
  different forms of the new path (one `UInt16` load, two byte loads) gave identical counts, so look at the merge, not
  the path. Measure the common case with the new path disabled (`if false &&`) in the same build, not against an
  older baseline that other changes also moved.
- **Gate a two-load fast path per load, not on the whole.** Requiring 16 bytes before even the first 8-byte load sent
  every input with 8–15 bytes left down the byte loop, which the one-word path had covered.
- **Bounds for a fixed-size read at an arbitrary offset take two compares**: `byteCount >= size && offset <=
  byteCount - size`. Each single-compare form has a hole: `UInt(offset) <= UInt(byteCount - size)` passes every
  offset when the span is shorter than `size`; `UInt(offset) + size <= byteCount` wraps for −1. `size` is usually a
  constant, so the first compare folds.
- **An incremental build kept a deliberately broken inlined body after the source was fixed**: a test run of Bytes'
  suite failed on a bound restored minutes earlier, because only the library's file had changed back (the test file,
  where the generic body is inlined, wasn't recompiled). Touch the test files after reverting a deliberate break, as
  after any change to inlinable code (as in "A benchmark pass on the M3 Ultra…").
- **Before adding a protocol for one consumer, count the calls.** The wished-for `MagicNumbered` (for the macro's
  generated `hasMagic`) had one client with three static calls; it would have meant the macro's conformance lists,
  snapshot re-records, and a witness nothing dispatches through. A clamped `RawSpan.bytes(from:)` served the same
  calls and the non-record `hasMagic`s too.

## ASCII validation: one accumulator is a latency chain (2026-12-07)

Numbers in `Bytes/Benchmarks/RESULTS.md` (same date). Prompted by an article on ASCII validation in Dart
(modulovalue.com, "ASCII Validation from 2.5 to 114 GB/s with SIMD").

- **An OR-accumulate scan with one accumulator runs at one vector OR's latency, not its throughput.**
  `containsByte(where:)`'s loop is 5 instructions per 16 bytes (`ldr q`, `orr.16b`, add, compare, branch). Each
  `orr` waits on the last, so the loop runs at 16 bytes per 2 cycles, about 32 GB/s at any size. The standard library's
  `UTF8Span(validating:)` executes about as many instructions (298 K against 329 K for 64 KB × 16) at 3.5× the
  speed. Unrolling 8 blocks into the same accumulator only doubled the speed: LLVM kept most of the chain. Four
  independent accumulators over 64 bytes per iteration (two `ldp q`, 11 instructions) ran at 127–135 GB/s in L1
  and L2. The Dart article found that a tree of ORs and a chain of them performed the same; that doesn't carry
  over here, because its loop had other limits.
- **What else the article did, Bytes already had**: unchecked loads in the loop, overlapping loads for the tail
  instead of a byte loop (Dart can't load unaligned vectors), constants that aren't lazy globals.
- **Accumulate-then-test reads the whole input**: with a 0xFF at 1 KB of 64 KB, `containsByte` took 36 µs for 16
  scans. The standard library stops at the byte, and took 5.9 µs, mostly in its failure path.
- **Test each pass instead of accumulating.** A 128-byte pass whose eight blocks are ORed as a tree and tested
  (`cbnz`) has no chain to the next pass. It ran at 160–165 GB/s in L1, stops within 128 bytes of a match, and the
  test cost nothing measurable. ORing the same trees into one accumulator ran at 45–49 GB/s: LLVM reassociated
  the tree into the chain. (Now `containsByte(where:)`'s passes and `RawSpan.isASCII`.)
- **Keep the loop's offset free of anything but an add.** Folding the last pass into the loop with
  `offset = min(offset + 128, count - 128)` made the address of every load wait on a compare and a select:
  92–103 GB/s against 163. Peel the last pass instead.
- **Redundant overlapping work is free only for cheap tests.** Covering the last 1–128 bytes with two 64-byte
  strides, some bytes tested twice, made `isASCII` faster everywhere. The same ending in `containsByte(where:)` made
  HTTP's token-set test (two `tbl` per block) 59–75% slower at 64–129 bytes, because heavier tests are bound by
  the vector pipes, not by the chain. A generic scan over caller-supplied tests should never test more blocks than
  the simple loop; a dedicated entry point for a known-cheap test can. An adversarial review found this, with a
  timing harness over the clients' real tests; the benchmarks' rows used only cheap ones.
- **An inlined loop for long inputs can cost short inputs a taken branch.** LLVM placed the pass loop inline, so
  spans of 16–128 bytes jumped around it: a cycle, 10–20% at 32–96 bytes, for every test. `if unlikely(count >
  128) { repeat … while … }` (Bytes' `unlikely`) moved the loop aside, so the short path falls through and pays
  only the compare. Check the entry with `objdump` (the first few instructions) after adding a size class.

## UTF-8 validation: the standard library's slow path, and SIMD that needs its instruction (2026-12-07)

- **The standard library's `UTF8Span(validating:)` validates a byte at a time once any byte isn't ASCII**, from byte
  0: it tests the whole input for ASCII first (32 bytes per test), and on failure starts over in a scalar state
  machine. One accent at the end of 64 KB: 3.9 GB/s against 110 for pure ASCII. Read the standard library's source
  (`StringUTF8Validation.swift`) before assuming its paths are vectorized.
- **Keiser and Lemire's lookups need single-instruction table lookups to pay.** With NEON `tbl`, 16 GB/s on
  three-byte text against the standard library's 2. With `ByteLanes.lookup`'s lane-at-a-time fallback (the portable
  builds), the same code tied the byte loop (0.96–1.24× its time). Gate a lookup-heavy kernel on
  `ByteLanes.isLookupVectorized` and keep the scalar code as the fallback, here applied only after the ASCII prefix.
- **The bytes before each lane can be unaligned loads** at `offset - 1`, `- 2`, `- 3` rather than `ext`s across two
  registers: they go to the load pipes, not the vector ones, and no state crosses iterations. The first block's
  bytes before the span come from a 32-byte local (16 zeros, then the block); inputs under 32 bytes, from a
  zero-padded 64-byte local, whose zeros also end an unfinished last sequence as an error.
- **An inline scan that reports where it stopped** (`_asciiPrefixBound`, a multiple of 128 bytes) lets an
  out-of-line kernel start there, rather than a `Bool` scan followed by a second pass over the prefix.

## Called-once closures (SE-0571, `@once` and `@callable(once)`) on the main snapshot (2026-12-07)

Probed with the 2026-12-01 main snapshot (now `Tools/toolchains.json`'s rolling `main`; `-enable-experimental-feature OnceFunctions`; release/6.5
doesn't have the feature). Probes and numbers in `~/Scratch/once-functions.noindex`.

- **Where the closure is inlined or specialized, `@once` changes nothing**: an inlined `with…` scope over a span still
  vectorizes (`udot`), the closure specializer still makes `Tf1c_n`/`Tf1E_n` copies of non-inlined callees (escaping,
  non-escaping, async), typed throws are unchanged, and LLVM merges every `@once` function into its ordinary twin.
  Bytes' closure-taking API is all inlinable, so adopting `@once` there would change no code it generates.
- **Across a module boundary the conventions differ.** `@once` and `@callable(once)` closures are `@callee_owned`:
  the callee consumes the context, so the caller doesn't release it. But an `@once` context is always a box of its own
  whose destructor traps (how a dropped `@once` closure is caught); it never uses a single captured reference as the
  context, as ordinary and `@callable(once)` closures do. Per call to an opaque function:

  | Closure | Against the ordinary closure |
  |---|---|
  | escaping `@once`, one class capture | a heap box: +310 instructions, +11.5 ns (2.6×) |
  | non-escaping `@once`, one class capture | a stack object: +34 instructions, about +1 ns |
  | escaping `@once`, two captures (both box) | −66 instructions, −4.5 ns (16% faster): no release at the caller |
  | escaping `@callable(once)`, one capture | the same |
  | `@callable(once)` callback slot, set then fired | −16 instructions: no retain in `set`, no release after |

  So `@once` on a non-inlinable API is a cost for one-reference captures and a gain for larger ones;
  `@callable(once)` is never worse.
- **Captures are moved only when noncopyable.** A copyable capture (a class reference) passed to a `consuming`
  parameter is still borrowed from the context and retained; a noncopyable capture is passed `@owned`.
- **What doesn't work yet:** `Optional<@callable(once) …>.take()` (SE-0571's own `Completion` example) and `swap` are
  rejected: SILGen copies the function to reabstract it for `Optional`'s generic `inout` method
  (`~/Scratch/swift-bugs/` report 30). Wrap the function in a noncopyable struct and take that. `Optional<@once …>`
  can't be formed (not `Deinitable`). The snapshot's `Task`, `TaskGroup.addTask`, and continuations haven't adopted
  `@once`, so `[sending x]` in them is an error (`withPriority` had a `nonisolated(unsafe)` hand-off for it, until it
  became an escalation of the calling task on 2026-12-11 and needed none).
- **The always-boxed context buys a free `withoutActuallyDeiniting`; the alternative was prototyped** (a compiler patch
  on `main` behind environment switches, the measurements, and a discussion draft in
  `~/Scratch/once-functions.noindex/context-tradeoff/`). Letting an `@once` closure adopt a single class capture as
  its context (trapping where the value is destroyed instead) makes the escaping one-capture case cost what an
  ordinary closure does (446 → 134 instructions, 0.38 → 0.14 s per 20 M), but conversion to `@callable(once)` then
  has to wrap every value in a thunk with a trapping context: +320 instructions for captureless and multi-capture
  closures, a wash for one capture. The hybrid works: a builtin compares the context's metadata destructor (address
  point − 2 words; null, Embedded, and arm64e answer "wrap") with a trapping destructor the runtime exports, so boxes
  from every module match (older deployment targets fall back to the per-module one and recognize only their own).
  The free branch costs ~7 instructions and brings captureless and two-capture conversions back to the current
  design's cost. Measure such runtime changes in-process (`proc_pid_rusage`'s `ri_instructions`):
  `DYLD_LIBRARY_PATH` doesn't survive SIP-protected launchers like `/usr/bin/time`. Passing copyable captures
  `@owned` to escaping consuming-call closures is independent of either design and removes the copy before a
  `consuming` use (`@callable(once)`: 197 → 146 instructions, below the ordinary closure's 196).
- **Building the compiler with such a change**: anything run on every capture during lowering sees interface types;
  `SILType::isMoveOnly()` on one with type parameters asserts in `computeInvertibleConformances` (the stdlib's
  `_getAtPartialKeyPath` hit it). Ask the contextual type, and test cheap closure conditions first.
- **Two more upstream bugs** (`~/Scratch/swift-bugs/` 31, 32): reabstracting an `@isolated(any) @once` function, or
  reading its `.isolation`, fails the move checker (fixed for reabstraction by treating `function_extract_isolation`
  like `switch_enum` in borrow-to-destructure; patch in the report); and at `-O` a dropped `@once` closure doesn't trap
  when the drop is inlined or a captureless closure is specialized into the callee that drops it. Refusing to delete
  dead `@once` closures is not the fix: after an inlined call the leftover destroy isn't a drop, and called closures
  then trap.

## Swift on WebAssembly: toolchain, Swift SDK, and JavaScriptKit under Node (2026-12-09)

Set up for `SwiftWASMFetch` (`README.md`).

- **Xcode's toolchain can't build for WebAssembly**, even at 6.4.4: install the open-source release (`swift-6.4.3`
  in `Tools/toolchains.json`, ~1.5 GB through swiftly; swiftly's default stays as it was) and the Swift SDK for exactly
  that version (`swift sdk install URL --checksum SUM` run with the toolchain; ids `swift-6.4.3-RELEASE_wasm` and
  `…_wasm-embedded`, installed per user in `~/Library/org.swift.swiftpm/swift-sdks`). The SDK id follows from `swift
  --version`'s `(swift-X-RELEASE)`.
- **Every link prints `clang: warning: argument unused during compilation: '-rdynamic'`**: the SDK's flags, not the
  package's; nothing to fix in sources.
- **JavaScriptKit 0.65's PackageToJS** (`swift package --swift-sdk ID js --product P`) writes
  `.build/plugins/PackageToJS/outputs/Package/` and cleans it when the build graph changes. Its JS imports
  `@bjorn3/browser_wasi_shim` without installing it: a `package.json` at the package root with that dependency lets
  Node resolve it upward from `.build`. No sandbox flag needed.
- Errors: `JSException(message:)` makes one from Swift (its `init(_ thrownValue:)` is `package`); `JSPromise.value`
  throws `JSException`, so `do throws(JSException)` and map to the wrapper's own error. `JSClosure.async` with
  `JavaScriptEventLoop.installGlobalExecutor()` in a synchronous `main` gives JavaScript a promise-returning Swift
  function. Node's fetch rejects a refused connection with `TypeError: fetch failed`.

## RAR5 in Swift: a register loop, rare calls, and unrar's write schedule (2026-12-10)

`RAR5Decoder`, `RARHuffman`, `RARFilters` in BytesCompression; numbers in `BytesCompression/RESULTS.md`, 2026-12-10;
what's left in `NativeRar/RESULTS.md` ("Open items"). Result: fastest of Swift, 7-Zip, and unrar (`-mt1` and
multithreaded) in time and cycles on every stream, 37.2 G instructions on sg2 from 42.7 G.

- **An `inout` bit reader stays in memory.** Passing the reader `inout` to an out-of-line function kept it in memory
  for the whole loop. `readFilter` takes it by value and returns it.
- **Register pressure comes from rare calls.** An `@inline(never)` `decodeLong` (a slow path, about once per 30 K
  symbols) forced spills of the hot state around its call site; `@inline(__always)` cut 1.5 G instructions on sg2
  (39.5 G → 37.9 G). The remaining spills come from other rare calls (`readFilter`, `copyFar`, `LZCopy.repeating`),
  deferred as minor.
- **7-Zip's split beat one general loop with per-symbol checks:** a fast loop that stops a longest match short of the
  window's end and the read border (`decodeFast`), and a one-symbol general path for everything else (wrap, block
  ends, the write border: `decodeOne`).
- **Distance entries carry their work.** A slot's table entry holds its base and length bonus, so a match computes
  nothing per symbol. `mainBits` = 12 instead of 11 cost more (44.2 G against 42.7 G at the time): reverted.
- **Profilers name the wrong function.** A load's cost was attributed to the getter after it; read the disassembly
  around the hot address.
- **Matching unrar's write schedule is correctness, not only timing.** Filters apply at write-outs, so when write-outs
  happen decides which filters apply. Out-of-order filters, a full queue, and a filter one window ahead each produced
  different bytes until the schedule matched `UnpWriteBuf` exactly (every 4 MiB or a window's worth if smaller, a full
  filter queue, the file's end; filtered blocks written whole, even past the file's size, so a file can finish at a
  write point past its size).
- **A wide-copy overrun can clobber history.** A 16-byte copy writes up to 16 bytes past a match's end. On the
  window's later passes those bytes are the previous pass's data, which a later match at a distance in (W−16, W] still
  reads. The fix saves and restores the 16 bytes after each match once the window has wrapped: +2% instructions on VTK,
  no cycles. No sample archive caught it; the review did.
- **Use unrar's single-threaded decoder as the oracle (`-mt1`).** Its multithreaded decoder differed on a crafted
  stream. The same review found 13 defects every sample test passed (more than 8,192 filters, empty or table-only
  blocks, negative staging counts on truncated input, huge or larger-than-window dictionaries, incomplete Huffman
  tables, a quadratic write-out); a 100-seed fuzz against `unrar -mt1` across input and output chunkings agreed after.
- **A tool for whole-program comparison:** `Tools/compare-runs` interleaves programs under `time -l` (wall,
  instructions, cycles, peak memory); with it the driver's 400 and 726 MiB peaks were seen to be the input volumes the
  driver holds, not the decoder.

## RAR5 multithreading: measured, reviewed, and declined (2026-12-10)

M3 Ultra. `BytesCompression/RESULTS.md` (2026-12-10, "multithreading one stream, declined") has the numbers.

- **Split the work before designing it.** A probe that decoded VTK's blocks into sequences (A, parallelizable) and
  applied them (B, serial) gave A 0.76 s and B 0.56–0.6 s. B is slow because matches reach 1–32 MB back (cache misses
  the fused loop hides behind Huffman work). The first estimate (1.6–2×) left out what the real B also does: copying
  out, border checks, filters. Against the fused decoder's 0.86 s that is ~1.3× for ~55% more CPU.
- **Compare with the reference's parallel mode before building one.** unrar's multithreaded `t` took 1.11 s on VTK and
  0.62 s on DEF CON flac; NativeRar took 0.86 s and 0.42 s (one thread per stream, streams in parallel).
- **Exact speculation is a second decoder.** The review found six exactness rules a token design must follow before it
  matches the fused loop on crafted input (block boundaries inside a group, errors against the true input end,
  block-level errors before the border write-out, history around literal stores, when the tables' copy is taken,
  symbols that produce nothing after a border write-out). It also found a real bug in the fused loop.
- **A two-literal Huffman entry must not cross a stop that unrar checks per literal.** `decodeFast` stored a pair at
  `limit − 1`, so the border write-out came a byte late (`RAR5CraftedTests.pairAtTheWriteBorder`). Any multi-symbol
  table entry needs the same split wherever the reference checks between symbols.
- **Time the checksum too.** CRC-32 (hardware) was 0.025 s for 1.7 GB; BLAKE2sp (4-lane NEON) was 1.29 s. For a single
  large BLAKE2sp-hashed file the hash, not the decoder, is the serial path worth overlapping.

## The app against its command-line tool: launch, the main actor, cold headers (2026-12-10)

M3 Ultra. Numbers in `Nunarchiver/RESULTS.md` and `NativeRar/RESULTS.md`, 2026-12-10, later.

- **Compare equal spans.** `nunarchive -v` times the extraction after opening; the app's log line times from before
  the open. On a cold 7-volume RAR the open was 0.5 s, enough to make the app look a third slower when it wasn't.
  `mise run bench --cli NUNARCHIVE` now times both on their own cold clones, as whole processes.
- **`nonisolated async` runs on the main actor when called from it** (approachable concurrency:
  `NonisolatedNonsendingByDefault`). A service method called from a TCA `addTask` closure ran its bookkeeping on the main
  thread while its child task did the work. At launch the main thread is busy, and each expansion's end waited ~46 ms.
  The tell: several independent tasks all finishing within the same millisecond. Fix: `@concurrent` on methods that
  should never wait on the caller's actor. Log a timestamp inside the work as well as around it.
- **An app's launch costs ~0.33 s, mostly waiting**: LaunchServices, `launchd`, `dyld`, then the open-documents event.
  The process itself used ~8 ms of CPU (Time Profiler `--all-processes` samples only running threads). AppKit doesn't
  open documents passed on the command line, so per-process profilers need the `open` path.
- **Header walks on cold mapped files are latency-bound.** Each RAR header's place comes from the previous one, so a
  volume's walk is a chain of page faults (~70 µs each), slower than reading the whole file. Independent files
  (volumes) can be walked concurrently by predicting their names, but bound the speculation: unbounded, every
  existing name was parsed, and non-members doubled the open. Within one file only a read-ahead of the whole thing
  helps.
- **Archive Utility can't read Deflate64**, and its error alert waits for a click. Compare against it only with archives
  it reads (`ditto -c -k`).

## Decoders in one shape: self-termination, stated sizes, and windows that cost what they touch (2026-12-10)

`BytesCompression/ARCHITECTURE.md` ("Decoder shape"), `NativeRar/RESULTS.md` ("The decoder's
shape").

- **A format that marks its last block can end without `.finish`.** RAR5's last block header says so; the decoder
  returns `.finished` once that block is staged whole, decoded, and delivered. One header ahead isn't enough: several
  small blocks can sit in staging, so it walks every staged header until it finds the last one whole (or an incomplete
  one). A test that cut the input one byte short still decoded (the last bytes were padding): cut ten.
- **The progress rule replaces stall counters.** Given input or room, a call consumes or produces unless it returns
  `.needsInput` with less than a unit unconsumed. Checking it in the tests' drive loop needs the "took everything"
  test made before the next piece is appended, or it flags the switch itself.
- **unrar checksums what it writes, and it writes a filtered block whole.** `UnpWriteData` caps only the window's
  bytes at the file's size; a filtered block goes out through `UnpWriteBuf` whole, into `p`'s output and the file's
  CRC/BLAKE2sp. Crafted archives settled it (`unrar t -mt1`: "All OK" only for checksums over the overrun).
- **Give exactly what the checksum covers.** NativeRar first wrote only the size and hashed the overrun too, so a
  header flipped to a smaller size verified while `contents(of:)` returned the file short: the checksum vouched for
  bytes the caller never got (4 bulk flips of a solid sample; unrar said "All OK" and `p`/`x` wrote the original).
  When a reference hashes more than a stated size, deliver those bytes as well (NativeRar now does, unrar's way); where
  the writer can't take them (Disk holds a checksummed file to its planned size), fail the file rather than write it
  short. The hostile tests' rule, "whatever verifies is the original's data", is what caught it.
- **Past a stated size is `mismatch`, not `limitExceeded`.** `limitExceeded` is for limits the caller sets (windows,
  dictionaries, budgets); a container's size disagreeing with the stream is data. Renaming the parameter
  (`maximumSize` → `endsWithMarker`) made the misuse visible at every call site.
- **A large dictionary limit is cheap when windows are mapped.** From 9 MiB a window is `mmap`ed: a 512 MiB-dictionary
  xz stream decoding 8 MiB grows the footprint by under 32 MiB (`phys_footprint` in an exit test), so 4 GiB is a fine
  default; what the limit guards is the address space a hostile header asks for, refused before allocating.
- **Enforcing a decoded size inside a streaming decompressor splits the check.** For concatenating formats
  `.finished` is tentative, so an early end is known only to the caller; the overrun half needs the room capped at
  what's left plus one byte (DEFLATE at exactly its size reports `.needsOutput` until it has room to read its
  end-of-block). Dropped: the callers count anyway.
- **Compare instruction counts interleaved before believing a 1–2% move.** NativeRar's Extract rows read +0.9% and
  +2.2% against an older baseline; old and new alternated showed 0.0% and −0.1%.

## One bit register and one lenient Huffman builder for RAR5 and bzip2 (2026-12-11)

M3 Ultra. `Bytes/Benchmarks/RESULTS.md` and
`BytesCompression/RESULTS.md`, 2026-12-11.

- **Filling a primary table by code runs, not by index, is where the gain was.** One `update(repeating:count:)` per
  code (and one for every long code's slot) instead of a loop over the table's indices: RAR5 −2.7% (VTK) to −12%
  (Braid, small files: table builds are a larger share) in whole-decode instructions; bzip2 unchanged to −0.14%. RAR
  could have had it without sharing anything.
- **A shared builder's shape decides what it costs.** The plan's first per-index version cost RAR5 +1.8% and bzip2's
  1.6 KB JSON +49%; closures for the entry and its length, specialized (Tools/calls: five specializations, no
  indirect calls), cost nothing.
- **A precondition on a runtime count in a slow path still costs.** Viewing bzip2's code with its block's alphabet
  size put an init precondition in the per-long-code path: +0.06–0.17% on every bzip2 row. Viewing it with the constant
  258 (the result is the same under `.invalid`: places past the used symbols are rejected whatever the view's size)
  folded it: −0.02 to −0.10%.
- **A `switch` over a protocol's static `bitOrder` folds after specialization; `==` on another module's enum doesn't**
  (a call). `StaticBitOrder` requires only the case; the primitives switch in an extension.
- **The register's slow refill runs to 56–63 bits, never 64**: a word refill with 64 bits held shifts the word by 64,
  which a masking shift makes a shift by 0: the whole word ORed over the held bits. A test refills slowly, then by word.
- **Random bzip2 symbols aren't a block.** A crafted block of random move-to-front values has links that make several
  cycles; libbzip2 walks one chain from the origin, the decoder walks forward and back at once, so their outputs differ
  with nothing wrong in either. Crafted bzip2 blocks come from a real sort of generated data
  (`BZip2CraftedTests.block`), and libbzip2 needs 2–6 tables.
- **"Both failed" isn't agreement.** A broken `.invalid` check still failed the crafted stream, by its checksum, so the
  differential passed; it now requires the unassigned code to be rejected where it's read.
- **`LZRingWindow`: when a second user arrives** (RAR 1.5–4.x is the likely one), extract from both: static copy
  kernels taking values, `(window, position, length, distance, windowSize, safeWindow, windowDone) -> position`, with
  the wrap policy (mask or compare) as a type parameter the way `Order` is the register's. Tools/calls on the decode
  loop must show no copy of the decoder (`outlined copy`, a `memcpy` of its size). One user now; RAR5's rules
  (fractional windows, zero-filled reads before the first wrap, the 16-byte history) are its own.

## Async tests behind a full run's backlog (2026-12-11)

BytesCompression's parallel-engine tests and Disk's lane-hazard test
failed only in full debug runs; neither was a library bug.

- **A full debug run fills the cooperative pool for minutes** (all ~24 threads running synchronous test bodies,
  `sample`d at 67 s), and the pool is FIFO per priority: an async test that has started and then suspends resumes only
  after that backlog. `.timeLimit`'s timer runs meanwhile (a `Task.sleep` racing the body in a group), fires, and
  cancels the body, which then fails its expectations: 2 s alone, "Time limit was exceeded: 60 s" in the run. CPU load
  from other processes (48 `yes`) changed nothing; pool occupancy did.
- **Reproduce it on purpose with a pool hog**: a temporary test that, half a second in, blocks more cooperative threads
  than the pool has (`usleep` in 48 child tasks) for longer than the limit. Every async test in flight fails, every run.
- **Run such tests on threads of their own**: BytesTesting's `.ownThreads(timeLimit:)` runs each test case under
  `withTaskExecutorPreference` on a `TaskExecutor` with its own threads, the limit as a sibling on them. Child tasks,
  `async let`, continuations resumed from Dispatch, `@concurrent` and `nonisolated(nonsending)` calls all stay there;
  unstructured `Task {}` doesn't inherit the preference (`Task(executorPreference: OwnThreads.executor)`).
- **`Task.sleep` wakes through the global pool whatever the executor preference** (Swift 6.4: no scheduling task
  executor): under the hog, 5 ms took 73.5 s on the test's own threads, and so did a `DispatchQueue.global()`
  `asyncAfter`; a continuation resumed from a private serial queue's `asyncAfter` took 6 ms. The first version of the
  trait timed with `Task.sleep` and still failed 22 tests. Sleep with `OwnThreads.sleep(for:)`.
- **A watchdog with a wall-clock deadline is a timing assumption**: Disk's 3 s "rescue" (an earlier lesson's fix only
  rechecked after it) fired when the replacement got its turn 3.1–8.3 s late in a full run, 20 s late under a 20 s
  hog, never hung (a probe that kept waiting past the deadline). Open the gate on the code's own ordering signal (the
  replacement's write starting) and let the time limit's cancellation be the only rescue: a regression then fails by
  the limit instead of hanging the run (seen with `PreparedOffers.take` broken).
- To tell a hang from slowness: let the deadline pass without acting and record whether the awaited signal still
  comes, and `sample` the process (threads idle in waits with work queued elsewhere is starvation; threads idle with
  nothing queued is a lost wake-up).

## xctrace 27.3 (2026-12-11)

`Tools/README.md`, "xctrace 27.3", has every command's options from `xctrace help` and what the Tools adopted; M3
Ultra, macOS 27.2.1, Xcode 27.3 (27C47), small C, Objective-C, and Swift programs recorded with the Tools.

- **`xctrace show` is the fast way into a recording**: a call tree or summary in about 1 s as JSON (flat nodes in
  depth-first order, `parentIndex`, raw values in ns), where exporting the table's XML and reading it through yq and
  jq takes seconds to minutes. A System Trace of 200,000 writes: `Tools/syscalls --summary` 5 s against 16 s, the
  counts identical. Start from `xctrace toc` (details per track, with schemas and focus destinations) and `show
  --overview` (columns, units, the functions a detail takes). Not everything is there: Allocations' details are "not
  supported by xctrace show" (export them as before), and CPU Counters' `Summary: Metrics` prints its averages as
  `-922,337,203,685.4776%`, an overflow (`Tools/counters` keeps its export).
- **Annotated source covers the node, not the function.** `--source ID` on a node of the ordinary call tree shows that
  call path's samples only (a function called from two places: 300 of its 896 ms); the roots of `--function
  no-separate-by-thread --function hide-inlined --function invert-calltree` hold each function's whole self time. On an
  `[inlined]` node it is wrong (every sample on the function's first instruction); with inlined frames hidden, the
  caller's disassembly carries the inlined loop's cost per instruction (`add` 81.9%, `cmp` 18.1% for an
  `@inline(__always)` helper), while source mode puts it all on the call's line. Source lines need debug info: a
  one-step `clang -g` build deletes its object ("Can't find source code"); SwiftPM's objects stay in `.build`.
- **Symbolication mostly happens at record time now**: a raw Time Profiler recording of a SwiftPM release binary
  already names its functions and inlined frames (`mixInline(_:) [inlined]`), with the dSYM moved away, from the
  objects' debug info, and Swift 6.4's SwiftPM release builds make a dSYM besides. `Tools/profile`'s dSYM and
  `symbolicate` pass (about 1.5 s) is kept for binaries whose objects are gone. `xctrace symbolicate` can't repair
  an Allocations recording ("No dSYMs were found or relevant"), and its log has ANSI colors.
- **Allocations is sometimes saved unsymbolicated**: 3 of 13 recordings of a program making 100,000 allocations (none
  of 5 at 1,000) had every responsible caller as an address, the system libraries' too; the next run of the same
  binary was named. `Tools/allocations` notes it; rerun.
- **Allocations attaches after the launch**, by injecting `liboainject.dylib`: a program that ends within a few
  milliseconds fails with "Failed to attach to target process … likely exited" (consistently, every run), which reads
  like the authorization prompt but isn't. Give it work; the tool now says which.
- **`--template NAME` is tried as a path first**, case-insensitively: in `Tools/`, `--template Allocations` opened the
  `allocations` script ("Incompatible Template Error"). Every earlier `Tools/allocations` run from inside `Tools/`
  failed so; the tool now passes the template's file there.
- **Two sampling recordings can't overlap**: a Time Profiler recording started while another ran failed at once
  ("_lockKPerf: could not lock kperf. Likely another session just started") and still saved an empty recording, which
  the Tools then reported as "no samples". With agents recording in parallel (Time Profiler, CPU Counters, and the
  templates that include Time Profiler: System Trace, Swift Concurrency), retry rather than read the empty result;
  `profile`, `counters`, `tasks`, and `syscalls` now exit 2 saying so. (Only Time Profiler against Time Profiler was
  seen; the others share the instrument or kperf.)
- **`--target-stdin FILE` never ends the input**: the program gets the file's bytes through a pipe xctrace keeps
  open, so one that reads to end-of-file blocks until `--time-limit` (a 3-line file: three lines, then `feof` 0); `-`
  (xctrace's own input) and `/dev/null` behave the same, and without the option the program's input is also a pipe
  that never ends. Wrapping the program in an `exec` stub that opens the file breaks Allocations (it injects into the
  stub's process, which `exec`s away: "Failed to execute loader thread"). Programs to record take their input as a
  file argument; the Tools don't offer stdin.
- **Hangs come only from apps**: the Time Profiler template includes Hangs, and `xctrace triage --style hangs` reports
  them with the main thread's CPU use and call tree; a command-line program, even one whose main thread runs
  `CFRunLoopRun` and blocks it for a second, has none, while an `NSApplication` (activation policy `.prohibited`: no
  window or Dock icon) blocked for 0.6 s does. `hangsThreshold` (ms) is a recording option; 100 adds "Brief
  Unresponsiveness" rows (a 200 ms block). The report's `xctrace show` commands name the recording's path.
- **The Task Forest holds structured tasks only**: a task group's and `async let`'s children with their parents, never
  `Task {}` or `Task.detached`; 5 nodes of the 85 tasks a recording had (`Task.sleep`'s own aren't in it). Its JSON
  gives each node `outgoing`/`incoming` edges and a creation backtrace in `backtraces`.
- **`--live-only` (`discardEventsForFreedMemory`)** turns every Allocations count into a live count and shrinks the
  recording: 1 M freed mallocs, 124 MB against 14 MB, saved about 1 s sooner.
- Exit statuses: `record` 54 when `--time-limit` ended it, 2 when attaching failed; `symbolicate` 55 when no dSYM
  applied; `show` and `triage` 1 for a missing track or detail. `xctrace toc` and `list runs --verbose` report the core
  layout (24 Performance and 8 Efficiency here); the export's `<device>` has it as `<cpu><core-type …>`.
- Other recordings may have been running while these were made: Time Profiler recordings here and other agents' could
  have failed on kperf. Time figures above are single runs on a busy machine; the counts and formats are what's solid.

## Mallocs and system calls toward zero (2026-12-11)

A round across Bytes, BytesCompression, Disk, and every format (research:
 `Writeups/Growth-Research-2026-12-11.md`; numbers in each
package's RESULTS.md, "2026-12-11" sections). Apple M3 Ultra (24P+8E), macOS 27.2.1, Swift 6.4.4.

Growth and the stack:
- **Swift's `Array` never calls `realloc`**: growth is malloc, move, free (a `malloc_logger` probe counted 0 reallocs).
  An exact `reserveCapacity(count + n)` in a loop is quadratic in time and page faults: 64 MiB in 4 KiB rounds took
  4,103 mallocs and 10.0 s against 16 mallocs and 12 ms with ×2 growth. Grow ×2 (or `max(count + n, 2 × capacity)`),
  or reserve once from a stated total. Only C `realloc` extends xzone blocks in place, and the 1.5× reuse argument
  doesn't hold under xzone malloc.
- **`withUnsafeTemporaryAllocation` is on the stack only up to 1,024 bytes** (`_isStackAllocationSafe`; the runtime
  hook it would ask is a stub returning false): 1,025 bytes is a malloc on every thread. An `InlineArray` local stays on
  the stack at any size measured (64 KiB), but only in a synchronous frame: in an async frame it comes from the task
  allocator, which mallocs past its slab. Decode through a stack buffer in a synchronous helper.
- **A tail-allocated buffer is a struct over a `ManagedBuffer`**, not a subclass (a subclass inherits an unavailable
  `Sendable`); a 16-byte-aligned element (`SIMD16<UInt8>`) aligns the tail; page alignment pads by `alignment − 16`
  and keeps one resident page for the header. `RawStorage` went from two mallocs to one (−18/−19 per parallel stream).

Hand-offs and waiting:
- **A job queued as an escaping closure costs its context, its wrapper, a reabstraction box in a generic queue, and a
  `_Block_copy` per `DispatchQueue.async`**: per 1,000 jobs 2,004 mallocs; `withoutActuallyEscaping` with an async body
  3,015 (worse); a capture-free body and its values in a reused node from a free list ~5; `dispatch_async_f` through
  `dlsym` (Swift marks it unavailable) ~2. Pattern: `run(values, body)` with a body capturing nothing, values and result
  in the node's raw storage through a metatype conforming to a protocol, the submitter waiting on an
  `UnsafeContinuation`, the worker moving the call out, writing the result, resuming, touching nothing after. A closure
  literal in a generic context that names a generic type captures its metadata and allocates. Check sizes before an
  inline fast path (a size precondition folds away in release). Disk's 20,000-file rows went ~4,300–6,400 → ~100–600
  mallocs; Dispatch's 4 syscalls per job remain (persistent parked lanes trade them for semaphore traps).
- **A waiter queue needs storage only when two wait**: the oldest in a slot of its own, a ring made on the second wait at
  the reserved capacity, a drain of one match into the result's slot, `removeAll()` handing its ring over.
- **Workers claim only once they run** (`forEachClaimed`): claiming a worker's first item in the parent lets an
  unstarted task hold an early item while later ones run (ordered tickets then wait on it). Check the counter before
  `addTask` and make per-worker state at the first claim. Then size workers by the work (`min(maximum, items with data,
  1 + MiB)`), never `min(workers, count)`: Native7z Verify-copy 113 → 36, ZIP Verify 265 → 169.
- **Count a deferred write before any wait** (ParallelStreamSource): counting a copier's last write in its next
  critical section saves lock rounds, but an await while holding an uncounted block-completing write deadlocks with a
  consumer waiting on that block once the pool is down to decoders + 1. A relaxed counter changed only under the owning
  lock is a safe skip-the-lock hint. Merge "mine is ready" into a worker's first delivery claim; split gzip's CRC
  combine into a per-length power of x (outside the lock) and one multiply (inside).
- ChunkScheduler's `sched_yield` spin is most of the parallel encoders' syscalls; parking or spinning on an atomic cut
  them 75–92% but didn't time better under load: undecided until an idle-machine timing.

Per-item allocations in formats:
- **Names as byte ranges into the mapping** (ZIP): `(MappedFile, offset, count)` with an owned String only for converted
  names and a computed `path`: Parse 2,290 → 3 mallocs, 5.8 → 1.8 M instructions. Carry the bytes through decoders and
  planners; Strings only in `throw`s. Byte keys aren't canonical equivalence (an NFD `._café` no longer attaches to NFC
  `café`), and every entry now retains the mapping.
- **Group by counting sort** (counts, prefix sums, place; hand out `ArraySlice`s), not an array per group: RAR's 6,714
  one-file streams paid 6,714 (Verify-7volumes 6,947 → 210).
- **Per-entry metadata buffers belong to the walker**, reused with `removeAll(keepingCapacity:)` and swapped with the
  emitted entry's (AEA tar.gz 1,971 → 1,079); a parsed header keeps the bytes it read once and exposes `RawSpan` getters
  (`@_lifetime(borrow self)`); a signature over "bytes with the field zeroed" hashes three pieces; parallel per-item
  tables read together go in one array of a struct with inline fixed-size fields (AEA Open and verify 30 → 9).
- **Decoder staging belongs to the caller** (an `UnsafeMutableRawBufferPointer` carved from a pool's allocation, or a
  stack `InlineArray` in a synchronous helper); CRC a fork as it streams; a result carrying sizes doesn't copy the
  collection it describes. Every NativeMacEncodings Verify row is 0.
- `RawStorage.reuse` before every fill is a `madvise` per fill above the resident floor even when nothing was given
  back: pair it with the last `giveBack` (RAR Extract-7volumes −6,714 syscalls).
- A per-format writer clamp must equal Disk's `usefulWriters` (entries + bytes >> 20, now `ExtractionSettings.expectedWork`)
  and run before per-writer state is sized (one output file no longer starts 24 writers: 233 → 61). A window hint is
  capped by what the decoder will decode, never by a size a header claims.
- `setattrlistat` with `FSOPT_NOFOLLOW_ANY | FSOPT_RESOLVE_BENEATH` accepts any non-link, including a hard link to a
  file outside the destination swapped in at a directory's name: a trailing `/` makes it resolve only a directory.

Measuring:
- **Benchmark closures run once per iteration** (`scalingFactor: .one`): what's made outside `scaledIterations` but
  inside the closure is measured every iteration (Bytes' append rows 1/5/3 mallocs, all harness).
- `benchmark baseline update` compiles whatever is in the tree when its release build starts, after the debug "Build
  complete": two agents broke their "before" baselines by editing then. Take "before" first, or from a COW clone.
- **Incremental builds miss `@export(implementation)` body changes in dependents**: a test module kept its own emitted
  copy of the old body, so a deliberate break "passed". Touch dependents' sources after changing such a body.
- package-benchmark's process-wide syscall totals vary ~18% between runs under contention: judge syscalls by name
  (`Tools/syscalls`). At load 25–73 time medians spread 3–10×: judge by counts and instructions, time on a quiet machine.

Tests without delays:
- Waits that depend on "the earlier job is under way when the later one waits" need the library to say when a wait
  begins: Disk's `ExtractionSettings.onJobWait`, `ParallelBlockDecoder.observer` and `ParallelStreamSource.observer`
  (`package` closures, nil by default, called under the lock after the waiter registers, signal only). Removing the
  call made the gated test hang, proving the old 20 ms delays raced a wait. A gate needs a release for every path the
  later entry can take, including being dropped by the planner (why Native7z's duplicate test keeps one 60 ms sleep
  until Disk reports each planning decision). A test-side wait must honour cancellation, or a missing signal outlives
  `.ownThreads(timeLimit:)`.
- Replacing sleeps with signals moves async tests into the full run's backlog: add `.ownThreads(timeLimit:)` in the
  same change; don't replace "wait a bit" with "loop until it throws" (it ran 30 s under the backlog). Random
  microsecond sleeps in stress tests become random `Task.yield()` counts; a race against a thread's `usleep` keeps delay
  0 in the regular set and moves the rest under `.bulk`.
- The benchmark's `SegmentDecoder` as a `~Copyable` struct crashed in `_swift_release_dealloc` in release (Swift 6.4.4)
  but didn't reproduce standalone (`~/Scratch/malloc-round.noindex/noncopyable-crash`): not a confirmed compiler bug.

Running agents: seven at once pushed load to ~50 on 32 cores and made every timing useless; time-boxed agents of
15–38 minutes with itemized budgets, started only when unblocked and at most three at once, mostly finished in half
their box (AGENTS.md, "Parallel agents").

## Debug test time is `for … in` over ranges (2026-12-11)

BytesCompression's fast set took 289 s with 7,914 s of CPU (27 of 32 cores busy throughout), while its heaviest suites
ran in 3–18 s each alone. Sampling the whole run (`Tools/sample-top --pid` on `swiftpm-testing-helper
--test-bundle-path …BytesCompressionTests --testing-library swift-testing`, with `DYLD_FRAMEWORK_PATH` and
`DYLD_LIBRARY_PATH` set to the macOS platform's `Developer/Library/Frameworks` and `Developer/usr/lib`: the tool's own
launcher drops `DYLD_*`) put 85% of busy samples in the runtime's metadata caches
(`LockingConcurrentMap<TupleCacheEntry>::getOrInsert`, `getGenericContext`). The chain: at `-Onone`, `for i in
range`/`indices` calls libswiftCore's unspecialized `IndexingIterator.next()` → `Range.formIndex(after:)` →
`swift_getTupleTypeMetadata2` on every element; generic `max`, `ClosedRange.count` likewise. A probe: 88 ns per
element against 14 for a `while` loop at one thread, scaling only with core sharing (not a contention collapse).
Rewriting `DeflateCompressor.rebase` (three 32 K-entry tables per 32 KB window slide) as a `while` loop with a
ternary halved the suite: 289 → 145 s, CPU 7,914 → 3,855 s; release codegen is unchanged (the same `smax.8h` count
per function; the add of `Int16.min` is an `orr.8h`). What's left is still 77% runtime overhead, spread over
`LZMALoop.run`, Bytes' `ByteGroup.init(integerLiteral:)` and `BitField.init`, `DeflateCompressor.skip`,
`ZstdHistogram.count`, and test helpers (`Collection.map`, `firstDifference`, `RAR5TestEntry.entries`,
`SplitMix64.bytes`). Finding them: charge each libswiftCore leaf of a kept `sample` report (`--keep`) to its
innermost frame in the test binary. A loop run per byte or per table entry in a
debug test is worth a `while`; check the release build kept its vectorization (`Tools/loops`).

Those, as `while` loops (the per-byte, per-sequence, per-entry ones only; 256-iteration loops once per block stay),
took the suite to 52 s, CPU 1,485 s: 5.6x faster than the start. Checked in release by every function's instruction
and vector-instruction counts before and after: the rewrites moved 1–21 instructions and no vector counts, except
`ZstdHistogram.count`'s 256-entry `max` tail, whose `while` form changed the vectorized code of both callers (+36
and −159 instructions): kept as `for … in`. Instructions retired on DEFLATE/Brotli/Zstd encode and LZMA/bzip2/xxHash
rows: equal or lower (DEFLATE 6 −2.4%), Zstd L3 +0.3%. `@inline(always)` is the one inlining attribute that works
unoptimized: `@inline(__always)` leaves a call at `-Onone`, `@inline(always)` inlines it, and a generic body inlined
into a concrete caller is concrete there (a probe's generic `a &+ b` became a plain add). It helps per-element
generic helpers of our own (Bytes' `ByteGroup.init(integerLiteral:)` now has it); it can't reach the standard
library's iterators, so loops still need `while`. The literal initializer's constants still fold: no
`integerLiteral` call or new `swift_once` in NativeZip or NativeAEA, and Bytes' release object is unchanged.

## Embedding a command-line tool in the app (2026-12-11)

Renaming Nunarchiver to Unwrap and embedding `unwrap` (`Unwrap/RESULTS.md`, 2026-12-11) found five traps, each
invisible until a build or a run failed in an unhelpful way.

- **Targets whose names differ only in case share a folder.** An app target `Unwrap` and a tool target `unwrap` get
  intermediates `Unwrap.build/Debug/Unwrap.build` and `…/unwrap.build`: one directory on APFS's default
  case-insensitive volume. The build failed with "unable to open dependencies file (…/AppDelegate.d)" from a clean
  DerivedData, and left the compilers' objects in the project folder. Name targets apart (`UnwrapTool`) and give the
  product the name you want (`PRODUCT_NAME = unwrap`); embed it in `Contents/Helpers`, since `Contents/MacOS/unwrap`
  and `Contents/MacOS/Unwrap` collide the same way.
- **A tool target gets `com.apple.application-identifier` from Xcode's derived entitlements** when
  `CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO` (where the app gets only `get-task-allow`). That's a provisioning profile's
  entitlement, and a bare executable can't carry one. An explicit empty `CODE_SIGN_ENTITLEMENTS` file leaves the tool
  with none; the release preflight fails on a profile entitlement under `Contents/Helpers`.
- **Debug links a shared package twice.** Package products the app and its test bundle both link become dynamic
  frameworks in Debug (`…_PackageProduct.framework`), and a tool linking a static product whose targets depend on
  them gets the frameworks *and* static copies: two copies of BytesCompression's types in one process, with `objc`
  "implemented in both" warnings. The tool needs `LD_RUNPATH_SEARCH_PATHS = @executable_path/../Frameworks` even to
  start in Debug. Release is fully static. The app's own debug dylib already had the same duplicates.
- **An async command from another module needs an `@main` type of its own.** `@main extension Unwrap {}` on an
  imported `AsyncParsableCommand` crashes Swift 6.4.4's IRGen ("While emitting IR SIL function @async_Main"). A
  top-level `await Unwrap.main()` resolves to argument-parser's synchronous `main()`, which refuses an async command
  at run time ("needs availability annotation"). What works: `@main enum UnwrapMain { static func main() async {
  await Unwrap.main() } }`. Under `MemberImportVisibility` that also needs `import ArgumentParser`, unless the command
  declares its own `public static func main() async` (it does: the Xcode target doesn't link ArgumentParser).
- **`Process` decomposes its arguments.** Text passed as an argument arrives NFD (`Café` → `65 cc 81`), so a script
  comparing a path against `readlink`'s raw bytes fails for a link another tool wrote precomposed. Send scripts on
  standard input (`osascript -`), which keeps the bytes; FileManager's paths are decomposed too, so a test making an
  NFC link uses `symlink(2)`. Found by the review, which ran the real script through `osascript` without privileges
  against hostile paths.
- Two more from the review: `ln -s` onto a path that became a directory, or a link to one, writes the link inside
  it, so a guard that "makes nothing over an item" must test `-e` and `-L` first. And resolving a relative link
  with `URL(filePath:relativeTo:)` depends on the directory URL's trailing slash: use `directory.appending(path:)`.

## Publishing: releases, casks, and measuring against other tools (2026-12-11)

`mise run publish` (Unwrap/mise.toml) and the README's comparison (`Unwrap/RESULTS.md`, 2026-12-11, latest).

- **A notarization ticket covers every signed binary in the submission**, by code hash: the app's embedded `unwrap`,
  copied out on its own, passes `codesign --check-notarization -R=notarized` (online) and runs quarantined from
  Terminal. Shipping the tool alone needs no second submission; a bare Mach-O can't be stapled anyway.
- **`brew style` lints a file as a cask only under a `Casks` folder**; elsewhere it applies Homebrew's own-code
  rules (Sorbet sigils, frozen-string comments). Homebrew 7 writes `depends_on macos: :golden_gate` (">=" is
  implied) and can't express a minor version: a caveat says 27.2.
- **The adversarial review of the publish task found what no happy-path run would**: a push that failed after the
  release left a local commit, and the re-run, seeing the casks unchanged, reported success without pushing (push
  whenever the branch is ahead of origin's, not when files changed); casks built before the pull reverted edits made
  upstream (build them from the fetched branch); every git precondition was checked after the irreversible release
  (check branch, fast-forward, clean casks, `git push --dry-run`, before anything is sent, in dry runs too);
  `ls -td` chose a stale export after a dry run wrote into it (choose by build number); a re-published release kept
  stale notes. Its probes stubbed `gh` and `curl` on PATH and used local bare repositories; a pre-receive hook in the
  bare origin makes a push fail after `--dry-run` succeeded.
- **Timing extractors**: extract into a new `mktemp -d` folder per command; an `rm -rf` of the last tree inside the
  timed command doubled every row. `Tools/compare-runs` measures a compound command (`cd D && tool`) as bash: its
  times are the tree's, its instructions and memory bash's (end it with `exec`). 7-Zip 26 refuses relative symbolic
  links through other links even with `-snld` (exit 2 on a macOS SDK); `-snld20` extracts it. macOS's bsdtar 3.5.3
  has no zstd.
- mise runs tasks in the config's directory: resolve a task's relative path arguments against `MISE_ORIGINAL_CWD`.

## An app that doesn't take focus when launched to open files (2026-12-11)

Unwrap, macOS 27.2.1. Measured by sampling `lsappinfo front` every 50 ms while the app was launched by `open -a` (no
activation handed over) and by a probe app opening it through `NSWorkspace`, as Finder does (which yields activation
to it). `RESULTS.md`, 2026-12-11, "last".

- **LaunchServices makes a launched regular app frontmost before any of its code runs**: setting
  `.prohibited` or `.accessory` in `applicationWillFinishLaunching` still left the app frontmost for one sample. Only
  launching background-only (`LSBackgroundOnly` in Info.plist) never takes focus; the app then makes itself
  `.regular` in `applicationDidFinishLaunching` (Dock, menu bar), which doesn't activate it.
- **Then it can't activate itself the usual way**: `NSApp.activate()` and `activate(ignoringOtherApps: true)` were
  refused even with Finder-style yielding (the yield was spent on the background-only launch).
  `NSRunningApplication.current.activate(from: NSWorkspace.shared.frontmostApplication, options: [])` was granted in
  both kinds of launch.
- **An inactive app's `orderFront` puts its window behind the active app's**; `orderFrontRegardless()` puts it in front
  without taking the keyboard (`CGWindowListCopyWindowInfo` order).
- Test focus with a probe app that launches the target as Finder does; `open` from a terminal hands over no
  activation and misleads about anything that depends on a yield.

## A child task can't be raised above its parent, and other priority traps (2026-12-11)

Why `unwrap` expanded Xcode 27.3's RC `.aea` slower than the app on the same code path, and the review that followed
(`Unwrap/RESULTS.md`, 2026-12-11, "priority"). Swift 6.4 (Xcode 27.3), macOS 27.2.1, M3 Ultra.

- **`group.addTask(priority: .userInitiated)` under a `.medium` task runs at `.medium`**: `Task.basePriority` reports
  `.userInitiated`, but `Task.currentPriority` is `.medium` and the threads run at default QoS (an app's priority 31,
  not 37).
  BytesAsync's `withPriority` was built on it, so the tool's decoders and writers ran at default QoS for every
  release. An unstructured `Task(priority:)` does run at its priority, but drops the caller's task executor preference
  (`.ownThreads` tests left on the shared pool) and needs cancellation forwarded.
- **Escalate the calling task instead** (SE-0462, macOS 26): `withUnsafeCurrentTask { $0?.escalatePriority(to:) }`,
  then run the work inline. Its jobs after the next suspension, and the child tasks it starts, run at the new priority
  with the matching thread QoS; cancellation, task-locals, and the executor preference stay the caller's, and nothing
  is allocated. It's permanent for the task and never lowers one; `basePriority` keeps the old value, so test
  `currentPriority`. A tool's main task can simply start its work in `Task(priority: .userInitiated)`.
- **A task's thread QoS doesn't follow escalation by a waiter**: a `.utility` task awaited by a `.medium` one reports
  `currentPriority` medium, but `qos_class_self()` stays utility (the class requested, not the override). The
  override does reach the scheduler: its thread runs at 31, not utility's 20 (`thread_info`, a command-line process).
- **The priority a QoS class buys depends on how the process was started** (2026-12-12, `ps -M` of one spinning
  thread per class): a regular GUI app 46/37/31/20/4 (user-interactive to background); a tool from an iTerm2 shell
  31/31/31/20/4; the same binary as a launchd job (`Tools/untracked`) 20/20/20/20/4. So a tool at user-initiated never
  gets the app's 37; its class still changes. Which policy applies the cap wasn't found, and Terminal.app wasn't tried.
  Probes: `~/Scratch/docs-conc-disk.noindex/conc-a/probes/qos-ps.swift`, `qos-app.swift`, `out-qos-ps-*.txt`.
- **A waiter can't lift a Dispatch queue through a continuation**: work on a serial `.utility` queue that a
  user-initiated task awaits runs at thread priority 20. `queue.async(qos: waitersQoS, flags: .enforceQoS) {}` behind
  it raises the queue, the running block included (20 → 31; the class still reads utility). Disk's `Removal.wait()`
  does this.
- **`ps -M` priorities lie about pools**: parked workqueue threads (in `__workq_kernreturn`) keep the priority of
  their last work. `sample`'s per-thread queue names (`com.apple.root.user-initiated-qos.cooperative`) say what ran
  where.
- **Raising the priority was worth ~0.3 s of the tool's ~1.6 s gap on the `.aea`**; most of the rest was the
  comparison: the app's saved "don't quarantine" choice took 1.2–1.5 s off its 167 K items, against the tool's
  defaults. A measurement of an app reads its saved preferences: `mise run bench` now pins every Settings choice in the
  argument domain. With both at their defaults the tool still takes ~0.7 s (6%) longer on both Xcode archives, for the
  same CPU time; not the launch context (the tool launched as an app by LaunchServices measured the same) and not its
  exit (15 ms).
- **SwiftPM didn't recompile a client after a body-only change** to an `@export(implementation)` function in another
  module: the tests ran the old inlined body (an old version passing, a fixed one failing). Touch the clients' files
  after changing an inlinable body, before believing a test or a measurement.

## StuffIt's method 13: staging, `.finish`, and a sliding window (2026-12-12)

`StuffIt13Decoder` (BytesCompression/RESULTS.md, "2026-12-12 StuffIt method 13").

- **A decoder that stages its input ends the stream only when all of `input` is staged.** Given 130 KB with `.finish`,
  it staged 64 KiB and decoded as if the stream ended there: reads past it hit the staging's zeros and threw
  `.insufficientData` on every fork over ~190 KB. The 128 KiB ring hid it (the ring filled, and the call staged more,
  before the 64 KiB ran out); a 256 KiB window exposed it. Test: incompressible input larger than the staging area,
  given whole with `.finish`.
- **Margins compared in one unit.** The caller measured available input in bytes, the loop in bits: with the reader
  1–7 bits past the margin, each said "go on" to the other, forever. Hang-detecting tests (a time limit, every cut)
  caught both this and the next.
- **At the input's end, check the input before the stated size.** Checking the size first let a stream cut short
  "finish" with its last symbol read from zeros. A cut at every byte with the size known is the test.
- **A linear window that slides 64 KiB back beats a masked ring** for an LZ77 decoder: matches become `LZCopy.match`
  (16-byte moves, `vector128`), −29% instructions, −20% time. The window needs the longest match plus `LZCopy.overrun`
  of room past the cursor before each symbol, and slides only once everything is delivered.
- **LSB-first streams with MSB-first canonical codes** decode through `HuffmanTable.CanonicalCode` (MSB-first, lenient,
  up to 24 bits) by reversing the register (`bits.bitReversed`, one `rbit`); `HuffmanTable` stops at 16 bits and
  StuffIt's fixed codes reach 18.
- **A stated size can end inside the match that crosses the slide line.** The symbol loop checked the limit only before
  each symbol, so one long last match left the cursor past both the size and the slide point, and the next pass slid
  bytes never delivered (a debug assertion; release output was right, which is why only a debug client found it). End
  the stream where the stated size is reached before any slide.
- **Walks over every entry keep paths as bytes** (NativeStuffIt's `PathWalker`: the open folders and where their paths
  end in one reused buffer, names appended by `MacNames.appendMacRoman(_:to:)`); entries made whole (a `String` path
  concatenated per folder, dates through `mktime`) cost 908 mallocs to verify 208 entries, now 2, −44% time.
- **Agent tooling: perl's `s|…|…|` makes `\|` an alternation**, not a literal bar: twice an escaped `||` in the
  pattern matched the empty string at the file's start and wrote the replacement there. Use `s{…}{…}` or Edit for any
  pattern with `|`. And a build filter of `grep "^/.*error"` misses the driver's own failure line: a failed build then
  looks clean and the tests run the previous binary (12 tests expected, 11 ran). Filter with `grep -E "error|warning:"`
  and check the test count.

## StuffIt 5, StuffIt X, encryption, and split files: where the reference tool is wrong (2026-12-12)

NativeStuffIt (`NativeStuffIt/RESULTS.md`; `BytesCompression/RESULTS.md`, the StuffIt sections).

- **The reference tool fails where the format is simple, so test against the archives, not just the tool.** unar
  1.10.8 fails every StuffIt 7 Mac `.sitx`: in a catalog's key 10 (a count of strings), each string starts at a whole
  byte, and XADMaster doesn't flush the bit reader before each. It also rejects 12-character classic passwords that
  StuffIt accepts. Both were found by reading the samples it refused, not by comparing with it.
- **A second StuffIt X catalog** after the files (StuffIt 7's archive comment, referenced by a type-9 element) lists no
  new objects: each catalog covers the objects since the previous one, and one with none is skipped. Finder info
  `slnkrhap` marks a symbolic link whose target is its data fork.
- **Classic encryption needs the archive file's resource fork** (the `MKey` resource): a wrapper (MacBinary, BinHex,
  AppleSingle) carries it, a bare `.sit` loses it unless the file keeps `com.apple.ResourceFork` (a copy from a Mac disk).
  Read it only when a classic archive has encrypted forks, so no other archive costs the system call.
- **Long passwords**: XADMaster's PR #156 takes classic passwords 8 bytes at a time (XOR into the key, encrypt with the
  initial schedule), but its loop runs one more zero block when the length is exactly 8, which rejects a real
  "password" archive. `max(1, ⌈n/8⌉)` blocks accept every sample.
- **`MacNames` decomposes** (`é` is `e` + U+0301), as Finder names want, so a table built from it for the reverse
  direction (a password to Mac Roman) never maps accented letters: compose both sides (NFC) first.
- **A differential reviewer beats a sample set for ciphers**: the review re-encrypted 798 forks of 37 unencrypted
  samples with its own encryptor at three piece sizes and compared byte for byte, covering refills, carried bytes, and
  padding that the 12 real encrypted samples never reach.
- **Self-extractors**: Windows `.exe`s keep the archive in the PE overlay, at its start or after a 32-byte tag (StuffIt
  6.5 and 7); Mac `.sea` data forks are byte-identical to `.sit`s.
- **Names**: one choice per archive, as unar makes it: UTF-8 when every name is valid UTF-8 and one isn't ASCII, else
  Mac Roman (Mac Roman text is valid UTF-8 only by rare accident). Manifests from `lsar -j` are made under `TZ=UTC`:
  it prints local wall-clock times.
- **Decoders that fail must stay failed** (Arsenic's latch): a call after an `.invalidValue` must not resume from the
  broken state; a crafted stream and 20 calls after the failure is the test (breaking the latch failed it).
- **Resuming without `.finish`** (Cyanide, Iron): a self-terminating stream's tail never has the lookahead an unchecked
  fast path wants, so near the end, copy the models to a checkpoint, run checked trial steps, and on an overrun
  restore and replay what succeeded. A stepping decoder must share its input position with its staging (a separate
  copy never compacted it: an endless loop).
- **Ranking MTF** (Iron): XADMaster's lookup reads past its list relying on a sentinel (bound the walk at 255: same
  output); its decay reaches exactly 2048 back, so a 2048-entry history ring aliases the current slot (4096 needed).
- **Testing macros and `~Copyable` generics**: `#expect` over an `inout` `~Copyable` generic decoder, or a property
  read on one, crashed the compiler (MoveOnlyChecker) or failed with "`__checkPropertyAccess` requires Copyable": read
  into locals first. `#expect(try await …)` inside closures doesn't compile either: hoist into `let`s.
- **Split files have no checksum**: joined from the parts found beside the opened one (XADMaster's rule), they're
  checked only by what they contain (an archive's own CRCs).
- **A blanket "unsupported" in a corpus test hides bugs**: counting every `.unsupportedMethod` as an expected refusal
  hid 13 StuffIt X files with only a resource fork, whose empty data fork got StuffIt X's stored method and no stream
  and was refused as "unsupported method stored". List the methods without decoders and count anything else as a
  failure. Likewise name what's really missing: a preprocessed stream is refused for its filter ("M68k
  preprocessing"), not for a compression that decodes.
- **Reverse-engineering with known plaintext** (method 6, which nothing else reads): the same files compressed and
  stored in one archive set. The symbols after a short header were ordered by frequency and included PackBits headers
  never in the plaintext, so encode the plaintext with PackBits and match the stated length (exact); then search prefix
  codes whose lengths never decrease with rank. A block with all 256 values pins the long codes. A filter after
  compression (Darkhorse's M68k) with no plaintext and one sample resisted the same approach: check such a stream's
  structure (sizes, a resource map), refuse it by name, and keep the decoder that's right below it.
- **Agent tooling, again**: perl's `s{…}{…}` fails when the replacement holds braces (and `s|…|` with `|` in the
  pattern prepends text to the file; it happened five times). Use the Edit tool for code, or `/` delimiters with
  escaped slashes, and check `head -1` of a script's output before copying it over the file.

## Carry chains as clang writes them: P-256's product back in Swift (2026-12-12)

Bytes/CRYPTO-OPTIMIZATION.md §3.8 has the numbers (CryptoTiming, M3 Ultra).

- **Write carries as LLVM's overflow intrinsics through `Builtin`, and Swift matches clang's `__builtin_addcll`**:
  clang lowers it to two `llvm.uadd.with.overflow` calls and the OR of their overflow bits, zero-extended. The same in
  Swift (`Builtin.uadd_with_overflow_Int64` twice, `Builtin.or_Int1`, `Builtin.zextOrBitCast_Int1_Int64`, in a
  `@_transparent` helper; `usub_with_overflow` for borrows) compiled P-256's Montgomery product to the C's exact
  instruction mix (the squaring loop: 109 instructions, 35 `adcs`, no flag saves), and with the C's structure (each
  reduction round's carry run on to the top word) ECDH took 4.3% fewer cycles than the C (139 K → 133 K) and 1.6%
  fewer instructions. The earlier "C beats Swift by 12%" was the `UInt128` form of the carries, not Swift. No `Bool`
  in the chain, so no branch where it's inlined.
- **A C `static inline` function can stay out of line in the unspecialized path**: the generic protocol witnesses for
  `*` and `squared` called a standalone copy of the C product with its loops rolled (compiled `optsize`); the Swift
  product inlines into them.
- **Instruction counts of variable-time rows move with random fixtures**: CryptoComparison's "P-256 verify digest"
  read 557 K and 548 K for the same source in two processes. Judge variable-time operations with a fixed key
  (CryptoTiming), not a row whose fixture is random per process.

## RAR 1.5–4.x in BytesCompression: what the decoder work taught (2026-12-12)

`BytesCompression/RESULTS.md` ("RAR 1.5–4.x") has the numbers.

- **Legacy loops get the modern loop's shape: a run with every piece of state in locals.** RAR 2.0's loop ran its
  whole top (write-out state, staging, borders) once per symbol, from `self`. Stepping until a border would act, then
  a static `decode20Run` holding bits, position, the distance ring and the counts in locals and storing them back only
  at its exits (2.9's `decodeFast` shape), took tmm030a1 from 33.8 G to 11.1 G instructions (7-Zip: 17.0 G). Old
  formats aren't slow by nature; their loops are just written the old way. Helpers the run calls are static and take
  values (`symbol`, `extra`), shared with the instance path rather than copied.
- **Resumable decoders zero their staging slack at every reset.** Wide bit reads run past the staged input; after a
  reset those bytes are the last stream's, so a cut or failed stream decodes differently depending on what came
  before. Zero the slack at reset (64 bytes, a `memset`), and check the reader against the data's end before
  committing anything read there (tables built from slack must not replace the real ones: unrar keeps the old
  tables). Crafted streams for each case, confirmed with `unrar p`, are the tests.
- **A per-table speed-up has a per-table cost: judge it by the block it serves.** Literal pairs (two literals per
  lookup entry) cost a pass over the 2,048-entry main lookup at every table read; small files and short blocks never
  earn it back (MITgcm: `CanonicalCode.build` 6.5%, `addPairs` 4.7% of the profile). Pairing only when the last block
  ran ≥ 64 KiB, or for a file's first table when ≥ 64 KiB is left, cut MITgcm 14% and nothing rose (prec_asc lost 8%
  in cycles with no pairs at all). The same rule moved RAR5's rows by 0–4.5%. Sweep the threshold briefly (2–3
  values) and decide by cycles: 256 KiB saved instructions and cost cycles.
- **`_stdlib_isOSVersionAtLeast` in a hot function's profile is typed throws' availability check**, guarding
  `swift_willThrowTypedImpl` at each `throw` site. It runs only on throw paths; it costs the success path only through
  code size and inlining (see "An out-of-line getter on a throw path…" above).
- **Look the next symbol up before refilling, and judge it by cycles.** A Huffman loop written refill → peek →
  table load → consume puts the refill's load, `rev`, shift, and OR on every symbol's chain. Ending each symbol with
  the next lookup, then the refill, takes them off: RAR4 and RAR5's `decodeFast` 4–12% fewer cycles on every archive,
  with up to 8% more instructions. It works only where every path does it: refilling at the top as well (matches
  refilled twice) cost prec_asc 15% in cycles, and refilling before the lookup after matches left their chain as it
  was (flat to +2%). After matches the lookup reads past `bitCount`, which is sound because an unchecked
  `BitRegister` refill leaves all 64 bits the stream's and a symbol's consumption is bounded (assert the lookahead
  against a fresh read in debug). Exit conditions that read `nextByte` see the reader refilled earlier: check that the
  drivers stay equivalent (a differential against the old loop did here).
- **Gates name verdicts as well as mnemonics.** `Tools/loops --require vector128,ldr,str` says "a vectorized loop
  that copies by `q` registers" in one row; a forbid-only row (`blr`) checks every loop of a function. Each package's
  `codegen-gates.tsv` (BytesCompression's decoders, Bytes' checksums, Base64 and crypto) runs with
  `Tools/codegen-gates PKG`; gates require ops, not counts, so blocks in flight (AES-CBC's 8) are still read from the
  mix by eye. Anchor patterns to the function holding the loop: a public wrapper with no loops fails the gate.

## Parallel RAR verify: cycles, not instructions (2026-12-12)

`NativeRar/RESULTS.md` has the numbers.

- **Compare cycles per instruction between one thread and many; a gap is contention.** Parallel verify of howfar
  (29,210 tiny streams, 24 workers) ran the same 331 G instructions as one thread but at 0.566 cycles per instruction
  against 0.335. Instruction counts and wall time both looked fine (wall was already 20× ahead of unrar), so only
  the ratio showed it.
- **Copying a struct of references out of a shared class retains every reference in it, on every worker.**
  `archive.volumes[v].file` and `withBytes` copied a `Volume` (a `MappedFile` and a path) once per read slice and once
  per stream; with 24 workers on the same few objects, `swift_retain`/`swift_release` took 35% of every worker's
  samples (none on one thread). `Tools/profile --top-functions` shows it; `sample`'s stacks grouped by caller name the
  copy. Keep what hot paths read in arrays of trivial values beside the references (the mappings as
  `UnsafeRawBufferPointer`s, valid while the class owns the files): parallel cycles fell 40%, wall 38%, to 0.341
  cycles per instruction. `let catalog = archive.catalog` copies are the same hazard even where they measured nothing.
- **Tiny work items cost a claim and a budget ticket each, and each is a lock and often a wake.** 33 K syscalls
  (`ulock_wait`/`wake` in the ordered budget, `workq_kernreturn` for suspended tickets) against 252 on one thread.
  Batching consecutive small streams per claim (about 1/16 of a worker's share, at most 256, one ticket sized by the
  largest window) cut them 97%. Batching can make a test that relied on waiting stop waiting: keep an unbatched
  option for it and add a test where batches wait.
- **Fewer critical sections per call don't help a contended lock; fewer calls do.** Folding the budget's
  release-then-wake into one lock (and skipping `wake` with no waiters) measured nothing on unbatched howfar: about
  15 K `ulock_wait`s per verify before and after, cycles and wall unchanged, since each call still takes the contended
  lock once. Declined: concurrency code in a shared primitive needs a measured win to justify its review.
- **A worker that finds mid-task it needs more of an ordered budget must not wait for it** (2026-12-13,
  `NativeRar/RESULTS.md`, PPMd budget round 2). A RAR stream switching to PPMd mid-stream holds its share while
  writers wait on its chunks; waiting for more deadlocks against later streams holding theirs. What holds: take the
  extra only if it's free now (`AsyncOrderedByteBudget.tryAcquire`, never ahead of a waiting ticket), doubled each time
  so a hostile stream replays a bounded number of times (exact raises were quadratic: 9× the stream's work after 16
  steps); otherwise end the task cleanly (Disk parks its files with `DiskError.deferred`) and redo it in a second pass
  with the full share. Two reviews found the plan's real hazards (a parked job under `keepLast`, chunks pinned by files
  never re-queued, decoding and re-queueing run in sequence), none of which the first draft's tests would have hit.

## Privacy permissions that survive updates and local builds (2026-12-13)

Unwrap from Homebrew asked for Downloads again after updates, though every release had the same Developer ID
signature, notarized and stapled (`Unwrap/mise.toml`, `team_requirement`).

- **TCC keeps a grant against the designated requirement of the build it was granted to**, and the default one names
  the certificate's kind: releases get Developer ID's (team-wide, so one release honors another's grants), local
  builds a specific "Apple Development: NAME (ID)" certificate. A local Release build with the release's bundle
  identifier and the brew-installed app then invalidate each other's grants: tccd logs `Failed to match existing code
  requirement for subject com.jonshier.Unwrap and service kTCCServiceSystemPolicyDownloadsFolder`, followed by both
  requirements, and asks again. Find it with `/usr/bin/log show --predicate 'process == "tccd" AND eventMessage
  CONTAINS "Failed to match existing code requirement"'` (the user's TCC.db needs Full Disk Access to read).
- **The fix is an explicit designated requirement every build shares**: `codesign --requirements '=designated =>
  anchor apple generic and identifier "ID" and certificate leaf[subject.OU] = "TEAM"'` through
  `OTHER_CODE_SIGN_FLAGS` (Developer ID and Apple Development leaves both carry the team in OU). **Xcode's Developer
  ID export drops it**: `-exportArchive` re-signs with the default requirement (1.2.1's export), and with a
  cloud-managed Developer ID certificate there's no local key to re-sign with. That's enough: the default Developer
  ID requirement is the same in every release, and a release satisfies the team requirement, so once a local build
  holds the grant (it asks once more), releases match it too. Check a release with `codesign --verify -R
  '=REQUIREMENT'`, not by comparing `codesign -d -r-` text.
- **Sign-on-copy re-signs embedded code with the embedding target's `OTHER_CODE_SIGN_FLAGS`**: the embedded tool
  got the app's requirement, naming the app's identifier, and failed `codesign --verify --strict --deep` ("nested code
  is modified or invalid"; the tool alone: "does not satisfy its designated Requirement"). Turn sign-on-copy off for a
  tool its own target already signed. The app's flags also sign Xcode's debug and preview dylibs in Debug
  (identifiers `NAME.debug`, `__preview`), so the requirement goes on the app's Release configuration only.
- **The Gatekeeper prompt after each `brew upgrade` is the quarantine, not the signature**: Homebrew quarantines every
  cask download (`01c1;…;Homebrew Cask;…` on Dash, Slack, Tower too), and a quarantined app's first launch asks once
  even when it's notarized (syspolicyd: `Prompt shown`, then `Marked application as user approved`). Apps that update
  themselves don't show it again; one installed by `brew upgrade` asks at its first launch after each update.

## Four small fixes, and the tests that had to fail first (2026-12-13)

StuffIt's classic padding crash, RAR5's stale staging slack, 7-Zip's key cache, and compound folder names. Each new
test was run on the old code first: two of the four planned tests wouldn't have failed (the review found it).

- **Wiping a cached key in place takes care with copy-on-write and arrays**: `guard case var .ready(keys) =
  entries[i]`, wipe, write back (NativeRar's old `deinit`) works for a trivial value, but with an array key the bound
  copy shares the storage, so `secureZero` copies it and clears the copy, and the write-back frees the original
  uncleared. Removing an entry from an array (`remove(at:)`, `removeAll()`) leaves a trivial value's bytes in the
  buffer's tail. BytesCrypto's `KeyDerivationCache` wipes through the slot itself (`wipe(&slots[i].ready!)`: an
  in-place access, no copy), reuses a dropped slot rather than shifting, and keeps no second copy for waiters (they
  look the key up again). Its test checks the storage address before and after the wipe.
- **A difference that shows only when a truncated stream still finishes**: RAR5 left old bytes in the slack after a
  compaction with no new input, but a symbol read from them reaches the output only if it completes the file (the
  next symbol's bounds check throws first, and the window isn't flushed then). A sweep of random cuts, whole against
  pieces, passed on the broken code; cuts in the last 16 bytes failed it (a file cut by one or two bytes "finished"
  with different last bytes). Truncation sweeps need the stream's last bytes as cuts.
- **A fixture can hide a race**: `aes-nonsolid` encrypts its header with the folders' salt, so opening derives the key
  before any worker starts; the parallel duplicates showed only with a plain header (`aes-data-nonsolid`).
- **Tests of waiting**: "8 callers derive once" passes on a cache that doesn't wait if each derivation is fast; the
  test's derivation holds on until all 8 callers have arrived (threads of their own, not the cooperative pool).
- **A count per round must subtract only this round's padding**: StuffIt's enciphered reader computed each 1 MiB
  piece's valid bytes as `held − (deciphered − plainCount)`, the whole padding again each round; padding is a byte
  (0–255, unchecked, as XADMaster takes it), so a piece ending inside it went negative and `plain[..<valid]` trapped.
  The count is `max(0, min(deciphered, plainCount) − (deciphered − held))`.

## Spans that carry their size, `@_extern(c)`, and lifetimes the compiler already infers (2026-12-13)

RAR's filters on `inout MutableRawSpan`, StuffIt's buffer views checked in release, `dispatch_async_f` and
`ZSTD_XXH64` bound by the linker instead of `dlsym`, SE-0524's `withTemporaryAllocation` for C strings, and 297
redundant `@_lifetime(self: copy self)` lines removed.

- **An unsafe buffer's slice is checked only in debug builds** (`UnsafeMutableRawBufferPointer`'s subscript and
  `copyMemory(from:)` use `_debugPrecondition`): `RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: buffer[..<n]))`
  reads past the buffer in release if `n` is wrong. `unsafe buffer.bytes.extracting(..<n)` is the same view with
  `RawSpan`'s own check, which stays; for a mutable part, a helper with a `precondition`.
- **Check once at the entry, keep the loops on pointers**: the filters take `inout MutableRawSpan` and a
  `precondition` on what each touches (the block, or the block and the output after it), then run the unchanged
  pointer bodies (`…Unchecked`) inside `withUnsafeMutableBytes`. Instructions unchanged to 4 digits (RAR4 audio and
  RGB filters, MITgcm, RAR5 Braid). Codegen gates name functions, not overloads: a wrapper sharing its body's name has
  no loop and fails the gate, so the bodies got their own names. An empty span may have no base address: guard it.
  The traps are tested in-process with exit tests, `.signal(SIGTRAP)` (not `.failure`), and failed with the
  precondition weakened.
- **`@_extern(c, "name")` over `dlsym`** (the user's rule: no `dlsym` unless the question is whether a symbol is
  loaded): for a C function Swift hides (Dispatch marks `dispatch_async_f` unavailable) or no header declares
  (libzstd's `ZSTD_XXH64`). The target enables `.enableExperimentalFeature("Extern")`; clients needn't. It drops a
  lazy global (`swift_once` per use), an `unsafeBitCast`, and a fallback path; `nm` shows `(undefined) external
  _dispatch_async_f`. Not `@_silgen_name`: that's Swift's calling convention.
- **SE-0524's `withTemporaryAllocation` with an output span** (Xcode 27.3) keeps `withUnsafeTemporaryAllocation`'s
  stack rule (1,024 bytes) and makes the building safe: checked appends (Bytes' `append(copying:)` for a span; the
  standard library has no span append), then `bytes.withUnsafeBytes` for the C pointer. Buffers rewritten per chunk
  and read back as other types fit too, zeroed once and used through `mutableSpan` (2026-12-20, "Small CRC-32…");
  NativeRar's replay scratch doesn't (an output span can't shrink to what's left each round).
- **`@_lifetime(self: copy self)` on a `mutating` method of a `~Escapable` type restates the default**: SILGen
  declarations identical across Bytes, BytesAsync, BytesCrypto, BytesCompression, MQTT, Native7z, NativeISO8601,
  NativeRar, NativeStuffIt before and after removing 297 lines (compare `-emit-silgen`, not optimized SIL, which drops
  inlined functions). Annotations naming another source (`copy span`, `copy self, copy other`) stay: without them a
  store of the other span into `self` is an error (which only a SIL build reports, not `-typecheck`).
- **The Edit tool can't delete a whole line by matching its leading newline**: `old_string` "\n    @attr" with an empty
  `new_string` also took the newline *after* the line, gluing the lines around it (a doc comment onto `@inline`); the
  diff showed it, the build would have too. Line deletions across many files: check every file is HEAD plus only your
  intended change, then rebuild from HEAD with a line filter and confirm the diff is deletions only.

## Swift on Linux in Apple's `container` (2026-12-13)

`Tools/linux` runs swift.org's official images for linux/arm64 in Apple's `container` 1.7.1, on the newest Ubuntu
base with an image (`swift:X.Y.Z-resolute`, `-slim`: Ubuntu 26.04; `noble` until the same day), and cross-compiles
with the static Linux SDK (`Tools/README.md`, "Linux").

- **Use the newest base, and choose it from Ubuntu's list, not by name**: a hardcoded `noble` gave Ubuntu 24.04's
  OpenSSL 3.0.13, too old for the X.509 tests' certificates; `resolute` has 3.5.5. Docker Hub's tags can't order
  bases by themselves (Debian's `trixie` sorts after `resolute`, and Ubuntu 26.10 is listed by Ubuntu before swift.org
  has images), so the tool ranks tags by Ubuntu's own release list and takes the newest that has one. The nightlies
  name newer bases differently: `nightly-main-ubuntu-resolute`, beside `nightly-main-noble`.

- **Xcode's compiler has no image of its own**: Xcode's Swift is 6.4.4, swift.org's newest is 6.4.3 (Docker Hub
  and the static SDK alike). The image is the newest of the same X.Y at or below Xcode's, said in a note; the static
  SDK needs its exact open-source toolchain (`swift-6.4.3`), never Xcode's.
- **DNS through a loopback proxy fails in the VM**: the container network's resolver (the gateway, 192.168.64.1)
  forwards to the Mac's, which here is Cloudflare WARP's 127.0.2.2; every lookup failed and SwiftPM reported it
  as "cannot change to '…/repositories/swift-syntax-…'", not as DNS. `--dns` with a reachable server fixed it.
- **Linux's arm64 baseline (armv8-a) lacks CRC, AES, and DotProd**, which arm64 macOS's `apple-m1` has: Bytes'
  `HardwareCRC` Swift code compiled but `CBytesCRC`'s header, guarded by `__ARM_FEATURE_CRC32` and the rest, left out
  the functions it calls ("cannot find 'bytes_crc_pmull_low'"). `-Xswiftc -target-cpu -Xswiftc apple-m1 -Xcc
  -mcpu=apple-m1` builds it as on the Mac.
- **What isn't portable yet**: the format packages' and Disk's tests and benchmarks (`import System`, Darwin-only
  helpers). `swift test` builds every target first (benchmark executables included), so one target that doesn't
  compile stops the package's tests. Bytes was made portable the same day, and `unwrap` and `nunzip` (below).
- **Porting Disk, the formats, and `unwrap`** (2026-12-13; `Disk/ARCHITECTURE.md` §10, "Linux"):
  - **Swift's Glibc module is imported without `_GNU_SOURCE`**: no `O_PATH`, `openat2`, `renameat2`, `RENAME_NOREPLACE`,
    `copy_file_range`, `AT_EMPTY_PATH`, `UTIME_OMIT`, `FNM_CASEFOLD`, `fstatfs`, `mallinfo2`. A C target's `.c` can
    define it before its includes, but its **header must include no system header**: one that did claimed `struct
    stat` from Glibc ("not available due to missing import of defining module 'CDiskLinux'", under
    `MemberImportVisibility`). Declarations and `extern const`s in the header, definitions in the `.c`.
  - **There is no `System` module**: swift-system's `SystemPackage` has the same API, as a dependency conditioned on
    Linux (re-exported from Disk since: below). Dispatch doesn't bring `Glibc` along as it brings `Darwin`. `URLSession` is in
    `FoundationNetworking`.
  - **`AT_EMPTY_PATH` depends on the call and the kernel**: `fchownat` since 2.6.39, `utimensat` 5.8, `fchmodat` only
    through `fchmodat2` (6.6; glibc's fallback refuses the flag, `EINVAL`). An adversarial review caught it; the kernel
    in `container` is 6.18, so nothing here would have. Old kernels are tested by making the syscall return `ENOSYS`
    under seccomp (`~/Scratch/linux-review2.noindex/probe`, `enosys NR PROGRAM`); `/proc/self/fd/N` is the fallback
    for an `O_PATH` descriptor.
  - **`openat2(RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH)` matches Darwin's `O_NOFOLLOW_ANY | O_RESOLVE_BENEATH`** (probed
    on 6.18): a trailing link opened `O_PATH | O_NOFOLLOW` is the link itself, `link/` is `ELOOP`, `file/` `ENOTDIR`, a
    way out `EXDEV` (mapped to an escape only from that call). It refuses `O_PATH` with an access mode or `O_NONBLOCK`,
    and wants `open_how.mode` 0 unless creating (`O_TMPFILE` includes `O_DIRECTORY`'s bit: test `__O_TMPFILE` alone).
  - **Volumes by allow-list**: Linux has no `MNT_LOCAL`; a list of network file systems to skip missed the cluster ones
    hosts share (Lustre, GPFS, OCFS2, GFS2). List the local ones by `f_type` instead.
  - **swift-foundation's `TimeZone.current` takes `TZ` only as a zone name** (`America/Detroit`, from the image's
    zoneinfo); a POSIX rule (`EST5EDT,M3.2.0,M11.1.0`), which glibc's `date` honours, gave UTC.
  - **`-Xswiftc -wmo` lists every error of a module at once** (a normal build stops each module at its first failing
    file, and swift-build stops the other jobs), with `--disable-index-store` and after the dependencies were built
    once without it. It fails at the end ("unable to open dependencies file …/NAME.d") and **writes its objects
    (`Disk.o`, `SwiftSyntax.o`, …) into the working directory, the repository root**: delete them after.
  - A container volume attaches to one VM at a time: two concurrent `Tools/linux swift` runs failed "The storage
    device attachment is invalid" until the tool chose a free `swift-linux-cache-N`. `Tools/linux exec` mounts the
    program's own directory: `exec /usr/bin/perl` runs the Mac's (`Exec format error`); run a script instead.
  - The slim image's `perl-base` has no `File::Find` or `Digest::SHA` (`sha256sum` is there).
- **Making Bytes' tests portable** (2026-12-13):
  - Platform imports as `#if canImport(Darwin) … #elseif canImport(Glibc)`; `sysconf(Int32(_SC_PAGESIZE))` for
    `getpagesize()`; open files from `/proc/self/fd` and `readlink` instead of `proc_pidinfo`.
  - Comparisons with Apple-only references (CommonCrypto, Security, CoreFoundation's encodings, Foundation's
    `NSData.decompressed`) keep their `@Test` and take `.appleReference("…")` (BytesTesting: `.enabled(if:
    hasAppleFrameworks, …)`), with the body under `#if canImport(…)`. Never wrap a whole `@Test` in `#if`: it would
    vanish instead of being reported as skipped. `canImport` is compile-time only, so it can't go in `.enabled(if:)`.
  - Where a portable reference is cheap, it replaces the Apple one: CBC written out over `AES.decrypt` for
    CommonCrypto's CBC, PBKDF2 through BytesCrypto for `CCKeyDerivationPBKDF`, a byte-at-a-time Adler-32 for zlib's,
    BytesCrypto's own `isSigned(by:)` for Security's `SecKeyVerifySignature` (nil for the algorithms Security's form
    leaves out, and P-521).
  - **`moduleAliases` with a platform condition doesn't work**: `.product(name: "Crypto", package: "swift-crypto",
    moduleAliases: ["Crypto": "CryptoKit"], condition: .when(platforms: [.linux]))` still passed `-module-alias` on
    macOS ("cannot refer to module as 'CryptoKit' because it has been aliased"), and on Linux swift-crypto's own
    build failed under it. It isn't needed: **swift-crypto's `Crypto` is CryptoKit on Apple's platforms** (`#if
    canImport(CryptoKit) @_exported import CryptoKit`) and CryptoKit's API over BoringSSL elsewhere, and qualified
    lookup goes through the re-export (`Crypto.SHA256` is CryptoKit's `SHA256` on macOS). So the tests `import Crypto`
    everywhere, unconditionally, and still compare with CryptoKit itself on macOS: no `#if`, no typealiases.
  - **Linux work leaves gigabytes in places no other cleanup sees**: the image (1.3 GB of layers, 4 GB unpacked in
    `~/Library/Application Support/com.apple.container/snapshots`, freed with the image), each package's
    `.build-linux/<tag>` (1.3–1.5 GB for Bytes; a new base or version makes the old one stale), the static SDK (1 GB
    per Swift version), and the cache volume. `Tools/linux list` and `prune` find them by what the tool would use
    now; builds outside the repository are found because `swift`/`cross` record every build directory they use.
  - swift-corelibs-libdispatch has no `DispatchSerialQueue`: a queue isn't an executor there. A small
    `SerialExecutor` over a `DispatchQueue` stands in on Linux only; macOS keeps testing Dispatch's own.
  - The `resolute` image has OpenSSL 3.5.5 (`noble`'s 3.0.13 lacks `-not_before`/`-not_after`, which need 3.4: tests
    check `openssl version`), Mozilla's CA bundle at `/etc/ssl/certs/ca-certificates.crt` (112 roots in both, no
    Apple ones: tests needing Apple's roots check for them by name, the rest take the first root of each kind), and
    no `python3`, `xz`, `zstd`, `bzip2`, `7z`, or `unrar`.
  - `RawStorage`'s `madvise` is Darwin-only, so `giveBack`/`reuse` do nothing on Linux (left as is: memory hints, not
    behavior).
- **One interface per platform difference, for tests and benchmarks too** (2026-12-13):
  - **swift-system doesn't provide `System`**: it builds `SystemPackage`, whose `FilePath`/`FileDescriptor`/`Errno`
    are different types even on macOS, and the app passes Apple's `FilePath` into Disk, so macOS stays on `System`.
    One file in Disk, `@_exported public import System` (or `SystemPackage`), replaces the `#if canImport(System)` pair
    in every file of every package: clients `import Disk` and nothing else, and only Disk depends on swift-system.
  - **`import Foundation` re-exports Darwin and Glibc; `System` doesn't re-export Darwin.** Tests' `import Darwin`
    goes where Foundation is imported.
  - **A system-library target can't be in a product**, so a support library that wraps one re-exports it
    (`BytesReferenceCodecs`'s `@_exported public import CZlib`): the SDK's `zlib` module exists only on Darwin.
  - **Ubuntu's libzstd doesn't export `ZSTD_XXH64`** (a static symbol in its build); libxxhash's `XXH64` is the
    reference on Linux, by `@_extern(c, …)` per platform, and the tools image adds `libxxhash-dev`, `libbz2-dev`,
    `libdeflate-dev`.
  - **A shared primitive calls libc itself, not Disk's counted `Sys`**: a test's own setup through `Sys` would add to
    package-benchmark's syscall counts and trip debug fault injection meant for the extraction under test
    (`Sys.volumeCapabilities` was split into a counted call and an uncounted reader for this).
  - Wrappers take the platform's absence as an answer, not an `#if` at the call site: readers return none, writers
    throw `.notSupported` (setting no flags succeeds), and `TestCapability`/`.needs(…)` skips the tests whose premise
    is missing, naming it. glibc's `FNM_CASEFOLD` is GNU-only (hidden without `_GNU_SOURCE`): its value, `1 << 4`,
    stands in.
  - Linux's `umask` can be read without setting it only from `/proc/self/status` (`Umask:`, kernel 4.7+), so
    `Umask.current` reads it on every call rather than caching what `umask(2)`'s set-and-restore would race on.
  - What the adversarial review found that both builds passed:
    - **`/proc/self/status` puts a tab after the colon** (`RssAnon:\t    1234 kB`, padded to 8 columns): splitting on
      spaces alone read nil, and `physicalFootprint` would have trapped on every Linux call.
    - **ntfs3 has its own `f_type`** (`0x7366746E`, `fs/ntfs3/super.c`), not the old driver's `0x5346544E`: Disk's
      volume list treated ntfs3 volumes as `.other`. **virtiofs reports FUSE's number**, like every FUSE volume.
    - **Case sensitivity can't be told by file system on Linux**: shares (virtiofs, 9p, SMB, NFS) follow the host's
      volume, so the container's mount of a Mac folder is case-insensitive under any name; HFS+ may be HFSX, and
      ext4/F2FS fold case per directory. `VolumeTraits.isCaseSensitive` is `Bool?`.
    - A trait that enables a test when either of two lookups finds a tool lets the body's own lookup crash (`sysctl`
      is in `/usr/sbin`, which `locate` didn't search; `xz` only in Homebrew): one trait per lookup.
    - Opening a path to ask its volume (`fgetattrlist`) needs read permission; `getattrlist` on the path doesn't.
- **`--target` of a macro target is ambiguous under the new build system**: `swift build --target BytesMacrosPlugin`
  in Linux failed "Found multiple targets named 'BytesMacrosPlugin'" (the host and target copies); build the library
  that uses it (`--target BytesMacros`).
- **swift-syntax comes prebuilt** for macros in debug (13.6 s for `BytesMacros` from clean); timing a parallel build
  needs `--disable-experimental-prebuilts`.
- **More VM doesn't build faster**: a clean release swift-syntax build took 189–195 s with 8, 16, or 32 CPUs and 8–32
  GB (peak 6.4 GB), against 137 s on the Mac; debug went 15.8 → 13.5 → 12.8 s for 8 → 16 → 32 CPUs. The build
  directory on the Mac's disk through the mount cost nothing against the VM's own disk (11.14 against 11.15 s).
- **Static and dynamic products**: `cross`'s musl executables run in any Linux image; the image's own builds link
  `libswiftCore.so` and need the slim image (plain `ubuntu:24.04` fails to load them). BytesBase64's throughput on
  Linux was a fraction of the Mac's in every build (encode ~1.3 against 7.0 GiB/s): unexplained so far.

## What SwiftUI's List reads, and making a project with `xcodeproj` (2026-12-13)

`ListLaziness/RESULTS.md`; Xcode 27.3, macOS 27.2 and the iOS 27.3 simulator.

- **`List` subscripts every element and reads every id eagerly**, at first appearance and whenever the collection's
  value changes (macOS twice per element, iOS once), whether the data is passed directly, through a `ForEach`, with a
  key-path id, or beside static rows; only visible rows' bodies run. A key-path id skips `Identifiable.id`, not the
  subscript. An identical collection value (rebuilt in a body that re-ran) reads nothing; the same contents as a new
  value re-read everything. `LazyVStack` touches only visible elements, except that `scrollTo` scans ids from the start.
- **macOS's `List` calls the row closure for every row `scrollTo` passes** (4,900 for a jump to row 5,000) and ~300 at
  launch, without evaluating their bodies; iOS calls it only for rows it shows.
- **Xcode 27.3 ships `xcodeproj`** (`$(xcode-select -p)/usr/bin/xcodeproj`: `init`, `target add`, `group add
  --filesystem-path`, `group include`, `setting set`) and `xcprojformatter` (`--update` for the canonical format), so a
  JSON project needs no template or hand-written file. `target add` makes a target with no build phases: a synchronized
  folder's sources compile only after `target phase add --target T sources` (and `frameworks`, `resources`). It
  seeds only `PRODUCT_NAME` and `GENERATE_INFOPLIST_FILE`; without the template's `ALWAYS_SEARCH_USER_PATHS = NO` the
  build warns "Traditional headermap style is no longer supported". `xcodebuild` autocreates the scheme.
- Printing per run-loop turn (a `beforeWaiting` observer at order `CFIndex.max`, after SwiftUI's own) groups each
  update's accesses into one line; `setvbuf(stdout, nil, _IOLBF, 0)` keeps an app's `print` from sitting in a buffer
  when stdout is a pipe.

## Lazy rows for List, and closures that defeat its diffing (2026-12-14)

`ListLaziness/RESULTS.md`, "LazyRows"; `ListLaziness/ListLaziness/LazyRows.swift`.

- **Making `List` lazy over any collection**: hand it cheap handles (`LazyRows`: id, position, a copy of the base) and
  read the element in the row's `body` (`Deferred`), never in the row closure. Loads fell from 10,000 to the visible
  rows (23 on macOS, 15 on iOS) at launch and on every change; `List` still walks every handle and id, so ids must be
  cheap. Handles copy the base, so they're values (`Sendable` when the base is) and snapshots: under Observation,
  building the rows in `body` from the model's property tracks it, a handle's `value` tracks nothing of the model,
  and `@Observable` elements are still tracked per row.
- **A row closure that captures another closure makes `List(data) { … }` walk the whole collection on every parent
  update** (all 10,000 elements and ids for an unrelated state change); `List { ForEach(data) { … } }` with the same
  closure read nothing. A load closure capturing a value (stored in the data) re-read only when that value changed.
  **SwiftUI compares closures by what they capture**: a row's content closure capturing an `Int` or the same object on
  every update compared equal, one capturing a new `NSObject` per update didn't, and every visible row reloaded on
  each unrelated update (macOS and iOS). Don't make objects in `body` that row closures capture.
  Pass row content as function references (`ItemRow.init`), and when a generic helper forwards a row closure, check
  with an unrelated update that the list reads nothing.
- Checks of an app target's internals, where tests would need `@testable`, can run as `-Checks YES` in the app itself
  (PASS/FAIL lines, exit status); `withObservationTracking` checks need a positive case beside each negative one.

## TCA26 without autocancellation (2026-12-14)

Unwrap's `Archiver`, TCA26 `b22e6c3` → `1131b24` (#360 removes autocancellation, #361 adds `run`/`run(id:)`, #363
`taskError = nil`, #366 `TestStore.modify` rethrows, #365 and #359 TCA1 and case studies only).

- **An update that removes autocancellation compiles wherever it leaks**: only the removed `onMount(id:)` failed to
  build. Every `addTask` now runs until it ends or is cancelled: no cancelling by "location" (an `Update`'s action case,
  an `onChange`) and none by a reused `StoreTaskID`. Read each task for what used to end it: Unwrap's window delay would
  have shown an empty window after a quick expansion, and its poll timer would have run on with the window closed and
  doubled each time it opened again. Concurrent tasks from one location were cancelled too, before: two expansions
  finishing close together could cancel the first one's Finder reveal.
- **Restartable work is `run(id: value) { … }`** (SwiftUI's `task(id:)` for a feature's lifetime): it cancels the
  previous run when the id changes. A state change that must land in the same transaction (the window closing with
  the last row's removal) stays in an `onChange`, since `run`'s body is asynchronous. Without `run`, the pattern is a
  `@StoreTaskID` in the state (an identifier not installed as a feature or state property reports an issue now),
  `store.addTask { store.id.cancel() }`, then `store.addTask(id: state.id) { … }`. `cancel()` called synchronously in a
  body reports an issue.
- **A multi-statement `run(id:)` closure crashed the type checker's diagnostics** ("failed to produce diagnostic for
  expression", pointing at `var body`, Xcode 27.3): a timer loop with `let clock = AnyClock(self.clock)` and
  `for await` inline. A three-line body compiled; the loop as a private `async throws` method compiled. Move a long
  body into a method before suspecting the library.
- **The tests that catch a missing cancel are exhaustive `TestStoreActor`s that advance the clock past the old
  task's next step**: an expansion ending before the window delay, then a second of clock time; and a second archive's
  progress set while the old timer would tick, before its own window delay. Removing the cancels failed both.

## Moving clients onto Bytes' own API (2026-12-15)

`Writeups/Bytes-API-Review-2026-12-15.md`: five reviewers' list, then group A done (about 180 error mappings on
`rethrowing`, NativeStuffIt on `@BinaryRecord`, NativeRar's flags on `BitFlag`, hex constants as `ByteN(ascii:)`).

- **`rethrowing(as:)` can't infer its error type from the enclosing `throws(E)`**: `{ _ in .malformed("x") }` fails
  ("type 'Error' has no member"). Name the type in the transform (`{ _ in MQTTError.malformed("x") }`, `{ XError($0) }`).
- **It can't return a `~Escapable` value** (a `RawSpan`, a reader section, Disk's `EntryPath`, `X509Certificate`): those
  blocks stay `do throws(E) { } catch { }`. Capturing one in the closure compiled in NativeZip and NativeAEA but failed
  in NativeRar's planner ("lifetime-dependent variable escapes its scope"); returning one never compiles.
- **`@inlinable` code under `internal import Bytes` can't call it**: leave those blocks (NativeZip's `readContents`)
  rather than widen the import.
- **A block whose `let`s are assigned inside `do` becomes a tuple returned from the closure**; stored properties set
  in an `init` the same way (`let (flags, keepAlive) = try rethrowing(…)`, then `self.keepAlive = keepAlive`).
- **`OutputRawSpan.append(_:as:)` is unsafe for a byte group** under strict memory safety: `ByteGroup` isn't
  `ConvertibleToBytes`, and `Byte3`, `Byte5`–`Byte7`, `Byte9`–`Byte15` are stored wider than their bytes (appending
  `MemoryLayout` bytes would write past the group). Bytes' `append(_: some ByteGroup)` stores exactly `byteCount`.
- **A read's result type follows how the value is used after parsing** (the user's rule): used as a number (a
  count, a length, a version) it's an integer, read directly (`read(UInt8.self)`) or widened (`read(Int.self, as:
  Byte.self)`; bit readers `as: Crumb.self`, `Bits<N>`); bytes underlying a higher-order representation (an IPv4
  address, a packet's fields, a type letter, flags) stay Byte types (`read(Byte.self)`, `Byte(ascii:)`). Bytes keeps
  API for both, so neither needs `read(Byte.self).rawValue`, `UInt32(UInt8(read(Byte.self)))`, or the redundant
  `read(UInt8.self, as: Byte.self)`.
- **`@BinaryRecord` gaps are `Padding<ByteN>` fields**: a 240-byte gap is 15 of them, which made Disk's Decmpfs header
  no clearer as a record; a byte-count `Padding` would.
- **ASCII literals as bytes** (`writer.write("\r\n")`, `reader.expect("qoif")`, `case "5":` over a `Byte`): `Bits<8>`
  conforms to `ExpressibleByUnicodeScalarLiteral` (a conditional conformance `where width == 8` works on a value
  generic, and `let n: Bits<4> = "a"` is a compile error), `ByteGroup` to `ExpressibleByStringLiteral`, and the
  writer and reader take a `StaticString` in a `@_disfavoredOverload`: without it, `write("/")` is ambiguous between
  `Byte` and `StaticString`; with it, one character is a `Byte` and longer text the `StaticString` form, which
  switches on the literal's length into groups. Release code is identical to `ByteN(ascii:)`: LLVM merged each pair
  of probe functions into one (`…Tm`), and a 28-byte write is the same two constant stores. Dropping `Bits`'
  binary-digit string literal made `Nibble("1010")` optional (an `==` against it still compiles) and `Byte("1")`
  ASCII `0x31`; `0b` integer literals replace it.
- **A stale inlined body misleads a "break the fix" check both ways**: after editing an `@export(implementation)`
  function, a debug `swift test` ran the test file's old inlined copy until the test file itself was recompiled.
  Removing a restore left its test passing (the old, correct body), which looked like a vacuous test and was blamed
  on `#expect(throws:)` copying the reader; a probe showed it doesn't (a struct, an `Int`, and a reader all keep the
  closure's mutations), and after the restore came back a full run still failed on the broken body. Touch the test
  file (or use a fresh scratch path) after every library edit before believing a debug result, broken or fixed.

## Dates without Foundation (2026-12-15)

`Writeups/Bytes-API-Review-2026-12-15.md` ("B in detail"). Bytes' `TimeZoneRules` (TZif and POSIX rules),
`Timestamp` and `UTCDateTime`'s civil helpers, Disk's `TimeZoneRules.current`/`init?(identifier:)` and the native
`DOSTimeConverter`; the libraries' only `Date` left is where a caller passes one in.

- **Wall time to UTC as `Calendar.date(from:)` resolves it**: at a transition at UTC `T` from offset `a` to `b`, a wall
  time `w` reads with `a` when `w < T + max(a, b)`, else `b` (a gap's times take the offset before; an overlap's its
  first occurrence). As thresholds with a running maximum and a binary search, every zone matches Foundation
  1900–2107. Tested by brute force over `offset(at:)`: of the offsets in effect within ±26 h, the largest that reads
  the time back, else (a gap) the smallest.
- **A POSIX rule's changes in order need the running offset, not each change's `before`**: a rule whose start and end
  swap order between years (`<A>6<B>5,M12.5.3,353/137`) has two changes in a row to one offset, and a period computed
  from `before` was an hour off for a year (the review's probe; no real zone does it).
- **Rules need a domain**: `period(containingLocal: .max)` trapped on `+ 1`, and years past ±2.9e11 wrapped `days *
  86_400`. Rules are computed within ±2⁶⁰ s (the TZif parser's own bound), farther times read as that end, over the
  rest of `Int64`.
- **Hinnant's `days_from_civil` already reads month 0 as the previous December and 13–14 as next year's January and
  February**: only month 15 needs DOS's explicit carry (a break of the 0 carry passed; of the 13–15 carry, failed).
- **Foundation's Gregorian `Calendar` is Julian before October 1582**: compare proleptic arithmetic from 1583.
- **How `TimeZone.current` reads the environment** (swift-foundation's `findCurrentTimeZone` and `fixed(_:)`):
  `TZFILE` as an identifier; `TZ` through the abbreviation table first (`EST` is New York, not zoneinfo's fixed `EST`),
  then as an identifier; else `/etc/localtime`; else GMT. An identifier is `GMT`, `GMT`/`UTC` plus an offset (east,
  ≤ 18 h, one or two hour digits, minutes after `:`/`.`; after punctuation the minutes' first character isn't checked:
  `GMT+05:99` is 6:39, and a byte below `0` traps Foundation), or any TZif file under zoneinfo but `posixrules`, named
  with its exact case: APFS opens `america/new_york`, which Foundation rejects. Exact case is checked with `readdir`
  per component (`F_GETPATH` gives the case but resolves links, which Linux zoneinfo uses). A POSIX rule or a path in
  `TZ` is ignored (the file is used).
- **Tests that set the environment run in an exit test** (`#expect(processExitsWith:)`): the child is its own process,
  so `setenv` there breaks no rule. `NSTimeZone.resetSystemTimeZone()` makes Foundation re-read `TZ`, so one child
  compares ours with `TimeZone.current` under 30 values; disabling the abbreviation step failed it.
- **A rotate on a signed integer is wrong with `&>>`** (it copies the sign bit in): Bytes' rotates are for unsigned
  integers only.
- **`#` lines aren't comments in manifests**: a manifest's first field is often a file name, which may start with `#`,
  so `TabSeparated` drops a header only on request.
- **A test that compares nothing passes**: the all-zones DOS sweep finished in 0.9 s, so it now asserts it compared
  over a million times (it does).

## A buffer pool, the system zone's changes, and a test runner killed by `SIGPIPE` (2026-12-15)

`Writeups/Bytes-API-Review-2026-12-15.md` ("Progress", the follow-ups). BytesAsync's `AsyncBufferPool` (under
`BlockBufferPool`, `ParallelStreamSource`'s slots, NativeMacEncodings' pieces), `TimeZoneRules.current` following the
system's zone, `Timestamp(seconds:plusNanoseconds:)`, a fuzz of the zone parsers, `byte(at:)` codegen gates.

- **Bounds tests need patterns that depend on position, and out-of-range cases on index 0.** The pool's first tests
  filled each buffer with one byte and tried ranges past buffer 1: a pool that ignored the offset passed (every offset
  read the same byte), and so did one without its `offset <= stride` check (past the last buffer the storage's own
  check traps first). The review's mutants found both; a byte that encodes its buffer and offset, and ranges past
  buffer 0 (which run into buffer 1 rather than off the storage), catch them.
- **A read accessor over shared storage is "safe" by convention only**: nothing ties a `RawSpan` from
  `bytes(_:at:count:)` to holding the index, so safe code can read a buffer another holder writes. `RawStorage.bytes`
  and `BlockBufferPool.bytes` already work this way; the pool keeps the convention and its writes are `@unsafe`.
  Changing the convention is one decision for all three.
- **Darwin's zone-change notification costs no system call to check**: `notify_register_check` once (one Mach
  message), then `notify_check` reads shared memory: 29 ns a check, and `Tools/syscalls` counted none in a million.
  `notify.h` isn't in Swift's Darwin module: declare the two functions with `@_extern(c)`. CoreFoundation's zone
  cache follows the same key (`com.apple.system.timezone`). Don't post it from a test: every process's zone resets.
- **`ExternalTool`'s input writer killed whole test runs**: a reference tool that exits before reading all of its
  standard input (a decoder stopping at damage) makes the next `write` raise `SIGPIPE`, and the test process dies
  with signal 13 in the middle of an unrelated test (it showed in `damagedStreams(fixture: bzip2)`, which passes
  alone). `F_SETNOSIGPIPE` on the pipe's write end (Darwin; `SIG_IGN` elsewhere) and `write(contentsOf:)`, which
  throws, fix it; `/usr/bin/true` with 8 MiB of input reproduces it every time.
- **Gate inlining with `--forbid bl`**: a `Tools/loops` row requiring the loop's load and forbidding calls fails as
  soon as a helper like `byte(at:)` stops inlining (six of seven gates failed with it `@inline(never)`); a loop that
  never calls it (the substring search's vector loop) can't detect that, so gate the loops that do.

## Lifetimes through closures, literal overloads, and stopping a job's whole tree (2026-12-16)

`Writeups/Bytes-API-Review-2026-12-15.md` ("Recommendation 6 done", "Measurements"). `rethrowing` for `~Escapable`
results, `RawSpan.integer(at:byteCount:_:)`, value-generic `Padding<N>`/`Reserved<N>`, the part A and B regressions.

- **A closure's result can depend on its parameter in 6.4**: `_ body: @_lifetime(copy value) (_ value: inout Source)
  throws(F) -> R`, with the function `@_lifetime(copy source)`, compiles and is checked (returning a span of anything
  else is "escapes its scope"). What doesn't work: `@_lifetime(copy 0)` (doesn't parse), `@_lifetime(copy body)` on an
  escapable closure (an error), `@_lifetime(borrow body)` (the result escapes). A non-escaping closure can already
  capture `~Escapable` values, so plain `rethrowing` covers bodies that only use one. `on: &reader` holds the access
  for the whole call: a transform that reads `self` while `self.reader` is passed is an overlapping access.
- **One-character literals pick the `Byte` overload**: with `write(_: Byte)` beside a `@_disfavoredOverload
  write(_: StaticString)`, `write("é")` is `Byte("é")` and traps on its ASCII check (so do `expect` and `hasPrefix`).
  Un-disfavoring the `StaticString` form would route every ASCII literal through the slower path; name the type
  instead (`"\u{FEFF}" as StaticString`).
- **`@inline(__always)` was declined on `write(_: StaticString)`** inside Base64's encoder, leaving a call and an
  unfolded literal: +15% instructions at 64 bytes, from changing `write(0x3D_3D as Byte2)` to `write("==")`.
  `@inline(always)` fixed it. A literal convenience needs a `Tools/calls` check at its hot users.
- **A checked span load after a precondition doesn't always fold**: `byte(at:)`'s precondition plus
  `load(fromByteOffset:)` measured the same as an unchecked load in X.509, but cost HTTPBytes' weight parsers 7–9%.
  Precondition, then `unsafeLoad(fromUncheckedByteOffset:)`.
- **Value generics need a space before a negative argument**: `Padding<-1>` lexes `<-` as one operator. SwiftFormat
  0.64.8's `spaceAroundOperators` and `spaceInsideGenerics` remove the space (report in
  `~/Scratch/swiftformat-bugs.noindex/negative-value-generic-argument`).
- **Readers are `~Copyable`**: a helper can't read ahead from a copy, so a long check off a byte boundary needs one
  load per group (`peek(Byte16.self, …)`), or a precondition. Writers are `inout` and can loop.
- **`#expect` can't take a `RawSpan` receiver apart** (`__checkFunctionCall requires RawSpan conform to Escapable`):
  call through a static helper returning `Bool`.
- **Grep builds for `error: ` anywhere**: macro-expansion errors print after `|` and `` `- `` prefixes, not at a
  line's start, so `'^/.*error:'` misses them. Check the build's exit status too.
- **Stop a job by its process tree, not its group**: SwiftPM's compiler and test children start their own process
  groups, so killing the job's group left `swift-frontend`s running. `Tools/job stop` walks descendants by parent
  PID and start time (`stop_tree`), TERM then KILL.

## Counting in vector lanes, and probing a core that prefetches pointers (2026-12-17)

Numbers: `Bytes/Benchmarks/RESULTS.md` ("`RawSpan.countBytes`"), `FastSwiftExamples/RESULTS.md` ("Finding bytes",
"Where versions 0 and 1 allocate"), `Tools/probes/README.md` (`core`, `summary`).

- **A counting loop with one counter per test is a latency chain**, like the OR-accumulate scan (2026-12-07): each
  block's `sub.16b` into a counter waits 2 cycles for the last, so one 16-byte block every 2 cycles, 32 GB/s at
  4.05 GHz however few instructions the loop has. Four counters per test (one per block of a 64-byte pass) make it
  throughput-bound: two tests, 16 vector ops per 64 bytes, 59 GB/s measured; one test, 107 GB/s, near the L2's 114.
  Finding tools (`bitmask` + popcount per block) are the wrong shape for counting: 10.8 GB/s.
- **A comparison's lanes are already full**, so `cmeq` then `sub` counts a match with no `and #1`; spreading a high-bit
  mask with `sshr #7` (`ByteMatches._fullLanes`) is free after a compare and one instruction after `nonASCII`.
- **A constant `.none` second test costs nothing**: `countBytes(where:)` is the two-test core with `{ _ in .none }`,
  and LLVM drops the second set of counters (4 `cmeq` + 4 `sub` per 64 bytes, checked with `Tools/loops`).
- **A closure-taking `@inline(__always)` API has no loop of its own to gate**: `Tools/loops` on the library target
  finds "no loops". Gate a concrete caller in the benchmark target (`BytesBenchmarks` rows in `codegen-gates.tsv`).
- **The M3's data memory-dependent prefetcher chases pointers it finds in memory**: a pointer-chase window probe
  overlapped its misses at any filler size until the stored pointers were XOR-scrambled (and unscrambled with an
  `eor` per hop). Latency probes over random chains are unaffected (the prefetcher can't run ahead of a random
  chain far enough to matter), but anything that relies on misses *not* overlapping must scramble.
- **Strings predict their allocations**: Swift stores up to 15 UTF-8 bytes inline, so a `String`-based header parser's
  mallocs are the lines, values, and names over 15 bytes plus collection growth (73 for the 747-byte head, exactly).
  Measure by cutting the code off after each stage (`HeaderStages.swift`) and reading the malloc count per row.
- **Count the fixture, don't copy its description**: the sample head was described as "15 headers, 763 bytes" in every
  document; compiling the literal gave 14 headers, 747 bytes.
- **A lookup written as control flow mispredicts on random data**: Base64's character `switch` (ranges, or an `if`
  chain, which LLVM compiles identically and merges) ran 2.4–6.3x slower than a table, with 36–49% of cycles
  discarded, at the same or fewer instructions. A 64-case switch becomes a lookup table in a group loop (no
  mispredicts) but a jump table in a one-character loop (the slowest). Measure branchy code on input as random as
  the real data: a patterned fixture made the same switches 2–3x faster (`FastSwiftExamples/RESULTS.md`, "Side
  experiment").

## Claim order in file system passes, and a width per phase (2026-12-18)

Disk/RESULTS.md and Unwrap/RESULTS.md, 2026-12-17 and 2026-12-18.

- **Workers that claim neighbouring items share their files and folders.** Moving Disk's passes from strided lanes to
  `forEachClaimed` in order (a cleanup, no measurement asked for) doubled Xcode's hard-link pass (3.2 → 6.2 s): the
  `.xip`'s links are in archive order, two in three name the same file as the one before, and the next file's links
  go into the same sibling folders. Spread the claims (slot `k` → item `(k % w) * stride + k / w`, slots past the end
  doing nothing) so workers start `stride` items apart, whatever drift would do. Grouping each file's links on one
  worker gained nothing more. A shared primitive swapped in for a hand-written loop changes the work's order: time the
  callers, not just the instruction counts (CPU time and instructions were unchanged here; only the wall time moved).
- **A phase with the machine to itself has its own best width.** `linkat`, file creation and `mkdirat` from threads
  of their own all peak at 6 on the M3 Ultra (its performance cores to an L2 cluster) and fall at 7 (links 12.8 →
  8.7 K/s); the writers' file system lanes, beside running decoders, stay best at 5. Disk's passes now have
  `passWidth` (cluster cores) beside `fileSystemWidth`. Find a width with a probe of the bare call on threads of its
  own, then confirm on the real workload.
- **A test sweep over widths has to leave remainders.** Every existing test passed with the spread slots miscounted
  (items silently skipped); widths 1–7 over 13 links and 7 folders caught it at four widths.
- **A benchmark has to have the real input's order, not just its counts.** Disk's hard-link row (each folder's links
  together, one link a file) showed no difference between the loops; the same counts laid out as the `.xip` has them
  (a file's links in 4 sibling folders, one after another) showed 763 → 436 ms.

## Verifying split folders, and what a Swift tool's launch costs (2026-12-18)

Numbers: `Native7z/RESULTS.md` and `Unwrap/RESULTS.md`, 2026-12-18.

- **A parallel path for one operation doesn't cover its siblings.** Extraction split LZMA2 folders into segments in
  2026-11; verification of the same folder stayed on one thread (big.7z: 7.48 s against `7zz t`'s 0.56 s) because the
  run planning lived inside extraction's layout. Factored out, both share it, and verification combines each entry's
  CRC from its runs' pieces (`CRC32.combine`). When a mode gets parallel, list the other modes reading the same data
  (verify, list, read-through) and time each against the reference tool.
- **Pieces' merges must cover every item, not only those in some piece.** An empty entry at a split folder's start
  fell in no run and went unchecked; the merge now walks the folder's entries, not the runs' ranges.
- **A Swift command-line tool's launch, by stage** (a scratch executable linking the same modules and returning at
  chosen points; instructions from `time -l`, medians): a Swift "hello" with Foundation 23.5 M (async: 24.9 M);
  `unwrap` returning at the top of `main` 45.9 M; after swift-argument-parser's parse +9.1 M; listing a one-file zip
  +1.8 M; `--help` +8 M. Page faults differ by 17, so the 21 M before `main` is CPU work.
- **What's before `main` is dyld binding imports**: profiles of 800 launches each (`xctrace record --all-processes`
  while a loop runs, read with `Tools/profile --trace`) put the difference in `GenericTrie::find`, `parse_segment_command`,
  and `hasExportedSymbol`. C programs importing exactly the binary's symbols from one library, against a baseline
  loading the same libraries: libSystem's 137 cost 39 K instructions each (dyld searches its ~40 re-exported
  sub-libraries in turn), libswiftCore's 927 about 10 K each, Foundation's 67 and Concurrency's 82 next to nothing.
  Lazy binding (`-no_fixup_chains`) is worse (+3 M): most imports are data (descriptors, metadata), bound at load either
  way.
- **Binding libSystem's sub-libraries directly saves the re-export walk**: passing `/usr/lib/system/*.tbd` to the
  linker before libSystem makes the imports name `libsystem_kernel`, `libsystem_c`, … (the linker allows it): 137
  imports +6.4 M → +1.8 M in C, `unwrap` −3.8 M a launch (−7%). The risk: a symbol Apple moves between sub-libraries
  in a later macOS fails the launch (the umbrella would have found it), which is why the linker doesn't do this itself.
  Declined for shipped tools (2026-12-18): compatibility over 0.4 ms.

## A command per entry, and the signals a child inherits (2026-12-18)

`unwrap cat --exec CMD` starts `/bin/sh -c CMD` per entry with the entry on its standard input
(`NativeArchives/Sources/UnwrapCommand/EntryCommand.swift`).

- **An ignored signal is inherited across `execve`, and so is the mask**: unwrap ignores `SIGPIPE` (to see `EPIPE`)
  and `SIGINT`/`SIGTERM` (routed to cancellation through dispatch sources, which need `SIG_IGN`). A child started with
  `posix_spawn` kept all three ignored: its own `| head` got errors instead of ending, and the `SIGTERM` meant to end
  it on a failed read did nothing, so it read to end-of-file and took a cut-off entry as whole. Spawn with
  `POSIX_SPAWN_SETSIGDEF` over every signal the parent ignores and `POSIX_SPAWN_SETSIGMASK` with an empty set.
- **A shell holds `SIGTERM` until its foreground command ends**: signalling `sh -c 'cat; echo done'` alone lets `cat`
  run on. Put the child in a process group of its own (`POSIX_SPAWN_SETPGROUP`, 0) and signal the group (`kill(-pid,
  …)`) before closing its input, so nothing sees end-of-file first.
- **A pipe's write end whose reader left reports `POLLHUP`** to a zero-timeout `poll` for `POLLOUT` (probed): how to
  tell "the child died of `SIGPIPE` because our shared standard output is gone" (a quiet stop) from a child killing
  itself (a failure).
- **An orphaned child shows up in a test without a sleep**: it inherits the test's output pipe, so reading that pipe to
  end-of-file waits for the child; a marker file it writes on finishing is then there or not, deterministically.

## Frame timing for a SwiftUI app: what records (2026-12-19)

Proving an animating window keeps its frame rate (`Tools/frames`, `Tools/README.md`); the test app is a
`TimelineView(.animation)` Canvas with an optional main-thread stall each second (`Tools/tests/frames.sh`). xctrace
27.3, M3 Ultra, screen locked, display asleep.

- **Check the display before judging a frame recording**: with the screen locked (`ioreg -n Root -d1 -a`,
  `CGSSessionScreenIsLocked`) and the display asleep (`system_profiler SPDisplaysDataType`), AppKit still runs its
  update cycles, but at 60 Hz (a 16.2 ms budget) on a 120 Hz display, and a `CADisplayLink` from a view never fires
  (0 callbacks in 2 s, while `NSScreen.maximumFramesPerSecond` says 120).
- **Animation Hitches recorded nothing for a launched app** in that state: `hitches`, `hitches-frame-lifetimes`,
  `display-vsyncs-interval`, `display-surface-swap`, `displayed-surfaces-interval` empty with 50 ms stalls running;
  Metal command buffers (one per 16.8 ms) and run-loop events recorded. Unproven with the display awake.
- **AppKit signposts every update cycle**: `com.apple.AppKit`/`UpdateCycle`/`UpdateTiming`, message `start=S,
  deadline=D`, one per frame of any AppKit or SwiftUI app; the gaps between them show each stall (52–64 ms against
  16.7). The os_signpost instrument records them (`--instrument os_signpost`); the Time Profiler template's signpost
  table doesn't hold them. `UpdateCycle.Stalls` and CoreAnimation's `Transaction.Stalls` mark slow update sequences
  and commits, not a stall in a timer outside them.
- **Instruments prints signpost integers with grouping** (`target_us=8,333`): parse `[\d,]+`. An event costs about
  0.4 µs whether recorded or not, and none were dropped at 200,000 in 78 ms.

## The inspector: streaming a tree into a drawn view (2026-12-19)

Unwrap's inspector reads an archive's catalog into a tree off the main actor and draws a treemap of it while entries
arrive (Unwrap/DESIGN.md, "Performance rules for UI"; numbers in Unwrap/RESULTS.md, 2026-12-19, "The inspector").
Xcode 27.3 RC's `.aea` (167,552 entries), Release build, M3 Ultra, screen locked (60 Hz).

- **Don't pump a feed from the cooperative pool while a walk decodes in parallel**: the walk's decoding tasks fill the
  pool, and a 33 ms pump and its layouts there ran about every 300 ms. A serial `DispatchQueue` of the document's own
  (userInitiated) and a `DispatchSourceTimer` on it ran on time.
- **`DispatchSourceTimer.cancel()` doesn't wait for a running handler**: a tick that took batches from the feed and was
  preempted before appending them lets the final take (after the cancel) append first, out of order (the tree's
  precondition traps). Cancel and take the last batches on the timer's own serial queue, where no tick can be running.
  (The adversarial review found it; every test passed.)
- **A TCA26 feature's `.run` task runs on the main actor** (it starts as an immediate task inheriting the store's
  isolation), so a dependency's `nonisolated async` method awaited there runs on the main thread too: opening an
  archive (key derivation, signature checks) and walking a selection. Mark such methods `@concurrent`, as the expander
  already was.
- **A lock the main actor takes must not be the one held across a layout**: `setSize` on every resize step, `setView`
  on a zoom, waited a whole layout behind the tree's lock. Two locks: a small one for what the window sets, and the
  tree's, taken only by the document's queue and `@concurrent` calls.
- **Keep a `Canvas` in the hierarchy rather than swap it for another**: replacing the base canvas with a transition
  canvas (an `if`/`else`) cost a 6.9 ms first draw after each transition; drawing the transition over a base that stays
  brought the worst draw to 1.44 ms.
- **What's left at 60 Hz is the window's own first appearance** (one frame at 1.5–1.7× the budget, about 385 ms after
  the open, in every run; 91 of 127 main-thread samples in that gap made the window and its SwiftUI hierarchy) and,
  in some runs, the frame where reading ends (toolbar, status line). Hiding rather than removing the status line's
  spinner, and keeping its "grouped" text's place, didn't remove the end-of-read frame; neither did loading ICU's
  formatters early.
- **Tests of a feature whose task finishes at once see its changes in `send`**: with a scripted dependency that answers
  immediately, `store.modify` in a `.run` lands within `send`, so its trailing closure asserts the change (a later
  `expect` reports "state unexpectedly changed").

## Unwrap's three test sets (2026-12-19)

Unwrap's tests became three sets (`mise run test`, `--archives`, `--ui`, `--all`): unit tests on scripted clients in
Debug (46 tests, 0.02–0.04 s), real archives in Release (`UnwrapArchiveTests`: TestData's archive-coverage set swept
through the live expander and inspector, 35 tests, 6.5–8.3 s), and UI tests in Swift Testing with XCUIAutomation in
Release (`UnwrapUITests`, 7 tests, 27 s). Xcode 27.3 RC, M3 Ultra.

- **swift-clocks' `TestClock` can't wait for a sleep to start**: a test that advances it before the feature's task
  reaches its `sleep` hangs until the receive times out ("Did not receive expected action"), and it reports "cannot
  sleep in nonisolated contexts" under `NonsendingClock`. `UnwrapTests/ControlledClock.swift` registers sleepers and
  has `waitForSleep(endingIn:)`; the test waits for the debounce's sleep, then advances.
- **TCA26's `store.addTask(id:)` groups tasks but doesn't cancel an earlier one with the same id**: a superseded
  search still ran. `.run(id:)` restarts.
- **A failed or cancelled expansion's staging is removed in the background**: a test that removes its temporary
  directory right after sees Disk's descriptors still open there (`.diskLifetimes`). Wait with
  `LiveArchiveExpander.waitForRemovals()` first, as quitting does; it also replaced a 10 ms polling loop.
- **Expansions of the coverage tree leave user-immutable files and read-only folders**: cleaning up takes
  `chflags -R nouchg` and `chmod -R u+w` before `rm -r`.
- **ZIP names come out decomposed through the archive layer** (`archiveUtility`, Archive Utility's measured rule,
  2026-11-21), while `ditto -x -k` (whose trees the manifests record) keeps them as archived: compare ZIP expansions
  against the manifest's names decomposed.
- **The UI tests' runner is sandboxed**: it reads anywhere but writes only in its container
  (`~/Library/Containers/…xctrunner/Data/tmp`), and the app may not open what's in another app's container. The mise
  task makes the folder the app works in and passes it as `TEST_RUNNER_UNWRAP_UI_WORK` (xcodebuild hands the runner
  `TEST_RUNNER_` variables without the prefix).
- **`XCUIApplication.open(_:)` launches a new instance with the launch arguments and the URL, even when one is
  running**: the archive went to a second process the test never saw. It's a launch only. It also waits to set up its
  session with the app, so an app that expands and quits first makes it wait out a 60 s timeout. Opening an archive in
  the running app goes through the open panel (⌘O, Go to Folder, the default button once it's enabled). AppKit doesn't
  open paths given as launch arguments (`NSTreatUnknownArgumentsAsOpen` didn't either).
- **Reading a missing element's `label` in a failure message is fatal**: XCUIAutomation's failure ends the runner
  process, xcodebuild starts another for the remaining tests ("Selected tests"), and every suite's shared launch
  repeats per test. Failure messages read through a check for existence.
- **Xcode's parallel testing runs several runner processes**, each launching the app and closing the one another
  drives: `parallelizable = "NO"` in the scheme and `-parallel-testing-enabled NO`. A parent suite's `.serialized`
  didn't keep a nested suite's tests apart: each suite says it itself.
- **XCUIAutomation's waits make their first check a second after they start**: looking once with `exists` before
  `waitForExistence` (every action already waits for the app to go idle) took the run from 62 s to 34 s.
- **On macOS a static text's string is its accessibility value, not its label**: queries match either.
- **The open panel took 13 s to enable its default button for a file in `$TMPDIR`** (tens of thousands of entries
  beside the work folder) and none in `~/Scratch/unwrap-ui-tests.noindex`.
- **The UI tests found an accessibility defect every other test passed**: the outline's rows, combined with a chevron
  button inside, had no label or value (VoiceOver read nothing). Rows now say their name and size, with expand,
  collapse, and "show on map" as actions.

## Continuous zoom in Unwrap's map (2026-12-19)

The map became one picture magnified in place, laid out again only off the main actor and only when the drawn snapshot
would show too little (`Unwrap/DESIGN.md`, "Data colors", "Zoom"; numbers in `Unwrap/RESULTS.md`,
2026-12-19, "Continuous zoom").

- **A cache keyed by a range's start collides with the ranges inside it**: a run of small items, opened, merges its
  smallest members into a run again, often from the same first member. Keyed by `(parent, first)`, the inner run found
  the outer one's layout and opened it again: a stack overflow in the walk, and an endless loop in the fit-to-item
  lookup. Key ranges by both ends, and make each step strictly smaller (the run's largest member always stands alone)
  so recursion ends whatever the floating point does. The tests passed; a scripted deep zoom on a real archive found it.
- **XCUIAutomation's `scroll(byDeltaX:deltaY:)` posts one precise scroll event of the points given**, and it never
  starts hover: a local scroll monitor checks the event's location against the view's bounds rather than
  `onContinuousHover`.
- **A scripted interaction inside the app beats driving it from outside** for timing: a launch argument
  (`-MapZoomProbe YES`) that zooms in signposted steps once the archive is read needs no Accessibility permission and
  records in the same trace as the layout and draw signposts.

## Many expansions at once: what the process can and can't see (2026-12-19)

Unwrap 1.3 opens several archives together (`Unwrap/DESIGN.md`, "Archives together"; `Unwrap/RESULTS.md`).

- **Contention inside APFS is invisible from the process.** A lone Xcode archive leaves two-thirds of the cores and
  most of its lanes idle, and its lanes' queue barely backlogs, yet a second one beside it on the same volume gains
  nothing (2 together = 2 in turn) and four together took 1.65× in turn. A shared slot pool per container (Disk's
  `VolumeSlots`) cut the four from 64.3 to 44.7 s; only running many-file archives in turn matched in turn (40.1 s
  against 38.9 s), with the first result at a quarter of the time. Admit by what the archive is (entries) and its
  stage, and use the measured backlog only where it can be seen (archives of few large files, which then run
  together).
- **Ramp-up hides saturation.** An extraction shows no backlog for about a second while its decoders fill (and 0%
  before its first write): a signal read right after admission admits everything. Wait a settle time per kind, measured
  from when the work started, not from the first write.
- **Single-sample fractions are noise.** A backlog fraction over one 100 ms tick swung enough to let a third archive
  in; keep a short history and take the fraction over a window, and give no fraction when the points are further apart
  than the window (after a quiet spell with no ticks, a fraction over the whole spell dilutes a saturated last second).
- **Compute each allowance once per evaluation**, from the state before it admits anything: recomputed per waiter, the
  just-admitted (which show nothing yet) let the next in, one per tick. And doubling ("as many as run there") is right
  only for work known to be small: at a batch's tail it put two Xcode archives in at once (41.2 s).
- **Clocks read before a lock can go backwards relative to it.** A sum of start times read outside the lock, with a
  later begin summed first, wrapped to ~292 years (`Int64(clamping:)` hid it as `Int64.max`): read the clock inside.
- **A pool narrower than a client's own width makes the client queue behind itself**: it hands over to itself every
  64 jobs, churning lanes. Cap clients at the pool's width.

## A mapping faults every page, `willNeed` or not (2026-12-19)

NativeAEA reads unencrypted segments through a mapping on internal volumes (2026-12-19). Against positioned reads, an
Xcode `.aea` took 132,587 page faults (one per 16 KB page of the 2.17 GB archive) against 28, although each segment is
asked for whole with `madvise(MADV_WILLNEED)` before it's decoded: the advice reads ahead into the page cache, but every
page is still mapped into the process by its own fault. The cost is kernel instructions (2–8 G, up to 0.8% of the
run) and resident size (1.7 GB of file pages), at the same cycles, system time, and wall time; what it buys is 200 MB
less footprint and no read buffers. When an instruction count moves and cycles don't, read `/usr/bin/time -l`'s page
faults and resident size before profiling user code (`Unwrap/RESULTS.md`, "Performance pass against 1.2.1").

- A queue's order can make a rule's test pass without the rule: an older extraction was protected by the slot pool's
  seniority order alone (a younger lane handing over queues behind it), so breaking the hand-over check changed
  nothing a test could see; break each mechanism separately and keep a test that fails for each.

## Coordinators that re-check every waiter against every peer (2026-12-19)

`unwrap extract -d DIR` runs archives together, each waiting for the earlier ones whose paths it may meet. The first
version re-evaluated, at every event (an archive saying its paths, starting, ending), every waiter against every earlier
archive by intersecting path sets under the lock. It passed every test and cost nothing for eight archives; with 200
disjoint 500-entry ZIPs it was two thirds of the samples, +44 G instructions, and wall 6–14 s against 2.4 s in turn,
because disjoint archives (the common case) never stop the scan early. Found once per archive instead (look its paths
up in an index of those already said, record each pair's meeting as the later archive's set of blockers, remove an
ended archive from the sets it's in), a waiter's check is two comparisons and the whole run matches one process's
instruction count. A coordinator's readiness check runs per event per waiter: make it O(1) with state updated
incrementally, and measure it with hundreds of participants, not the handful the tests use (`Unwrap/RESULTS.md`,
"`extract` runs its archives together").

- Differential-test the incremental form against the pairwise one (`ExtractionFootprintIndex` against `meets`): they
  must agree on every pair.
- An adversarial review measured the slowdown (200 archives, more CPU, no gain) but couldn't attribute it; one
  `Tools/profile --calltree 3` did.

## Finder services, and one version for the app and its tool (2026-12-19)

An "Inspect with Unwrap" item in Finder's context menu, whatever a double-click does, is a Service in the app's
Info.plist (`NSServices`: `NSMenuItem`, `NSMessage`, `NSSendFileTypes` as UTIs, `NSRequiredContext`), provided by an
object set as `NSApp.servicesProvider` with `@objc func NAME(_: NSPasteboard, userData: String?, error:
AutoreleasingUnsafeMutablePointer<NSString?>)` reading file URLs off the pasteboard. No extension target: an Action
extension (Quick Actions) is off until the person turns it on, and a Finder Sync extension covers only folders it
watches.

- `NSRequiredContext`, even an empty dictionary, is what shows a service without a trip to System Settings; without
  it the service is registered but not presented (Apple's Services Implementation Guide).
- `NSPortName` must be the executable's name, which AppKit registers the provider under: write `$(EXECUTABLE_NAME)`.
  A literal "Unwrap" in a Debug build named "Unwrap Debug" launched the app, which even read the pasteboard, and
  `NSPerformService` returned true, but the method never ran.
- A service that launches the app arrives before `applicationDidFinishLaunching`, as `application(_:open:)` does:
  treat it as a launch with documents (no launch window; quit when done), or the launch window opens behind the
  result.
- Test without Finder: register the build (`lsregister -f`), `pbs -update`, then a small AppKit program calling
  `NSPerformService("Inspect with Unwrap", pasteboard)` with file URLs written to a named pasteboard: the same
  request the menu sends, cold or warm. `pbs -dump_pboard` lists what's registered. Unregister the build after
  (`lsregister -u`, `pbs -update`).
- `plutil -insert` rewrites the whole plist and drops its XML comments: edit commented plists as text.

The `unwrap` tool's `--version` first read `Bundle.main.infoDictionary`, which the app's embedded copy has (an
`__info_plist` section) and the package's build doesn't. Both builds now compile the same literals
(`UnwrapCommand/Version.swift`), which the app's `mise run version` writes with the project's settings and checks
against them (it fails when they disagree), and archiving's preflight checks the embedded tool says the app's
version: one source, checked at both ends, and no Info.plist read at launch.

## Live panning, a real sidebar, and tabs read when seen (2026-12-20)

Unwrap 1.3.0's map panned only when the button came up. The drag's `onChanged` ran 195 times, but all at once at
mouse-up, after every `leftMouseDragged` event had reached the app over 1.7 s (an event monitor logged them as they
came). The cause was a `MagnifyGesture` attached with `simultaneousGesture` beside the `DragGesture`: without it, each
step came and was drawn while the button was down. The two `SpatialTapGesture`s (count 1 and 2) and `.contextMenu`
weren't the cause (each bisected alone). The map now takes pinches from AppKit's `.magnify` events through the same
event monitor as its scrolls, and press, click, double-click, pan, and marquee are one `DragGesture(minimumDistance:
0)`: up within 4 pt is a click (a second within `NSEvent.doubleClickInterval` a double-click), moved further a pan,
or a marquee with ⌥/⌘/⇧ held.

- **Find a gesture's timing from inside the app.** Log the gesture's steps and the draws, and a local event monitor's
  `NSEvent`s beside them. The difference between when events arrive and when the gesture sees them is the answer.
- **Events made with `NSEvent.mouseEvent` and `NSApp.postEvent` reach the hosting view but never SwiftUI's gestures**
  (the monitor saw all 62, `onChanged` none). The drag has to come from XCUIAutomation.
- **On the Mac, XCUI's mouse drag is `XCUICoordinate.click(forDuration:thenDragTo:…)`.** The `press(forDuration:
  thenDragTo:…)` forms are touch: they passed without posting a single event to the app.
- **A probe a UI test can assert on**: the app, launched with a probe argument (`-MapPanProbe YES`, through
  `.appSession(arguments:)`), puts a measurement in an accessibility element's *label*: how long the last pan followed
  the pointer, its first step to mouse-up. A live pan reads about the drag's length; with the `MagnifyGesture` put
  back it read 0.0012 s, and the test failed. Container elements (`children: .contain`) publish no value; an
  `.accessibilityElement()` of role Other publishes its label but not its value; a background or overlay on the map
  took the map's identifier. A sibling in a `ZStack` works.
- **XCUI's `scroll(byDeltaX:deltaY:)` isn't one event**: 50 points arrived as one event or as two of 25. Per-event caps
  then make the result vary (two uncapped 1.133× steps make 1.284×, one capped step 1.25×). This made the zoom-out
  test fail about 3 runs in 7. A test that undoes a scroll undoes it with margin.
- **`toolbar(removing: .sidebarToggle)` goes on the sidebar column's view.** On the `NavigationSplitView` itself the
  system toggle stayed, beside the app's own.
- **A screenshot from a UI test**: `Attachment.record(window.screenshot().pngRepresentation, named:)`, then `xcrun
  xcresulttool export attachments` from DerivedData's result bundle. The runner's temporary folder is emptied when it
  exits, and other apps' containers are closed to the shell ("Operation not permitted"). Shoot the window, not
  `XCUIScreen.main`, which captures everything on the screen.
- **UI test runs prompt for authentication** because `automationmodetool` reports "This device requires user
  authentication to enable Automation Mode", and every run enables it. A run whose prompt goes unanswered fails
  before any test with "Timed out while enabling automation mode". `sudo automationmodetool
  enable-automationmode-without-authentication` is the user's call. The runner's signature is stable (Apple
  Development), so it isn't a code-signing problem.

Tabs of archives inspected together now read when first seen. The inspector's read waits for `windowBecameVisible`,
which the hosting window sends once it's visible, unoccluded, and its tab group's selected window. A unit test checks
that the second archive isn't read until its window is shown; the UI test selects the other tab and waits for its
Extract button.

## Small CRC-32 by folding, divisions a loop hoists, and output spans rewritten per chunk (2026-12-20)

Numbers in `Bytes/Benchmarks/RESULTS.md`, "2026-12-20: small CRC-32…".

- **Under 256 bytes, a four-lane `pmull` fold beats interleaved `crc32x` chains**: three chains merged by `pmull`
  (x^(8m − 33), bit-reflected: `crc32x(0, a·K)` multiplies by x^33 more) cut one chain's time by a quarter to a half
  but took *more* instructions, and stay bound by the one CRC unit; four 16-byte accumulators folded 64 bytes a step
  took fewer instructions and half the chains' time at 255 bytes, and already won at 64. The vector pipes are the
  wider resource: try the fold before more scalar chains.
- **A gate on a benchmark can miss what a decoder pays**: a `% distance` on a loop-invariant distance was hoisted out
  of the benchmark's loop, so `--forbid udiv` there passed with the division in place; the decoders' loops (distance
  per match) failed as they should. Check a gate fails with the defect put back.
- **SE-0524 output spans fit chunk buffers**: `append(repeating: 0, count: capacity)` once, then the span's
  `mutableSpan` (checked stores, `unsafe` raw views for vector loads where every bit pattern is valid) compiled to the
  same vector loops as `withUnsafeTemporaryAllocation` (group shuffle, staged `forEach`: +0.0% instructions).

## bzip2's move-to-front in one fixed shape, and helpers that cost cycles (2026-12-20)

Numbers in `BytesCompression/Benchmarks/RESULTS-bzip2.md`, "2026-12-20: move-to-front past the front…".

- **A loop with a data-dependent trip count can lose to doing all the work**: moving a byte past index 15 shifted
  16 bytes at a time down to the index, and the loop's exit mispredicted on most large indices (x-ray: 34% of issued
  work discarded). Shifting every block of the list under a mask (load, `ext`, `cmhi`, `bsl`, store: ~90
  instructions, no branch on the index) took +26% instructions and −23% cycles (discarded 18%). Pick the shape by
  something fixed for many items (here the block's byte count: 7 blocks or 15), not by the data per item. Tiers by
  index (another data-dependent branch) and a loop bounded per block (not unrolled) both lost.
- **`@inline(__always)` helpers can keep instructions and still cost cycles**: sharing the front-register path and
  the push with `move` as `@inline(__always)` functions retired the same instructions (±0.7%) but took dickens from
  14.3 to 17.4 cycles a byte, in two interleaved runs; writing them out in the caller restored 14.3. The cause wasn't
  analyzed (same work, so likely the hot loop's block layout or scheduling around the front register's dependency
  chain, not extra instructions). After moving hot code into helpers, compare cycles, not only instruction counts.

## Montgomery rows without saved flags, and a table copy that hid in the noise (2026-12-21)

Numbers in `CryptoComparison/RESULTS.md`, "2026-12-21: P-256 order and field products"; the code in
`Bytes/Sources/BytesCrypto/P256Scalar.swift`, `P256Field.swift`, and `ECField.swift` (`Residue.montgomeryRow`).

- **A carry added to another carry can save the flags**: with a CIOS row as two `Builtin` carry chains per half, one
  `mrs`/`msr` pair a row remained. The first half's top carry, added (`&+`) to the second half's last, became a `cinc`
  on flags LLVM saved through a general register across the reduction. Where the two carries can't both be set (here
  t + top·R < 2m < 2R), OR them: the carry stays a register, and P-256 order's `power` went from 24 `mrs`/`msr` to 0
  (P-384 −14% instructions and cycles). Look for `cinc` beside `mrs`/`msr` in `Tools/loops`' counts.
- **`InlineArray` temporaries in a product cost 4.6×**: the row's halves held in `InlineArray`s left 3,643
  `_checkIndex` calls in P-384's `power`; signing took 4.6× the instructions. Scalar locals per column (a counted loop
  over the stored limbs) compiled to the chains.
- **`stride(from:through:by:)` stays out of line in a hot loop**: the inversion's window loop called the iterator
  (1.3% of a signature's instructions); a counted `0..<16` loop with the shift computed from the index didn't.
- **A by-value table copy whose cost follows the stack masks ct-check**: a 512-byte `InlineArray` passed by value to an
  `@inline(__always)` step was copied with `memcpy` at every step (32 an inversion). The copy's cost depends on the
  stack's alignment, so the same secret ran at two counts 192 instructions apart by the size of the environment
  (`PADX=` of 0–88 bytes): a per-process mode, not a secret's, but large enough to set ct-check's noise at 189 and hide
  a real leak of about three times that. Pass a `Span` (`table.span` once, taken by the steps): no copy, noise 0–30.
  To tell a process mode from a secret, rerun one secret under different environment sizes; gate the loops with
  `bl` forbidden (`codegen-gates.tsv`, forbid-only rows check outer loops too) so a copy can't come back. And
  `InlineArray(repeating:)` of a non-trivial value calls its closure out of line: write the literal.

## RSA's products at the multipliers' bound (2026-12-21)

Numbers in `CryptoComparison/RESULTS.md`, "2026-12-21: RSA Montgomery products"; the code in
`Bytes/Sources/BytesCrypto/RSA.swift` (`RSAModulus.row`, `multiply`, `square`, `reduceWide`).

- **CIOS rows that carry their own top limb, in a shared window, reach the multipliers' bound**: a row adds
  x[k…k+3]·y plus its own carry limb into a four-limb window held in registers (the row's five limbs in one
  `adds`/`adcs` chain, their sum into the window in a second), and a row a limb higher reads x a limb lower, so four
  rows share one window: 16 products in 84–85 instructions (5.3 a product, no spills) at 1.05–1.13 cycles a product,
  the bound of the two multipliers (a product is a `mul` and a `umulh`). Product scanning took 7.9–9.5 and about 1.3
  cycles. The earlier "CIOS is slower" (2026-11-28) was that code's form, a row's carries through memory and one
  chain, not the method. At the bound, cycles fall less than instructions (−37% instructions, −18% cycles a 2048-bit
  verify): beyond it takes fewer multiplications.
- **A gate's `require` is met by any innermost loop**: `umulh,adcs` on `square` was met by its doubling loop, so the
  windows could have lost their form unnoticed. Require an instruction only the loop you mean has (`cinc`, the rows'
  top limbs), and confirm by breaking the loop once (an `@inline(never)` row passed the old gate and failed the new).
- **Rare branches need constructed operands per modulus shape**: random moduli and signatures never reach the long
  division's `top == d` digit or (rarely) its add-back; signatures q·(d·2⁶⁴ + d₂)·2^(64(m−3)) with q near 2⁶⁴ − 1 over
  structured moduli (lower limbs all ones or tiny, d₂ all ones, a single-bit top) do, and a broken `top == d` or
  add-back fails them (`RSAHostileModulusTests`).

## Kernel billing drifts in time, not per process (2026-12-21)

- **A count's floor can move with the machine's state, not the secret or the process**: P-384 signing's minimum read
  2,113,828 instructions an operation for six secrets and 2,113,861 for the one run last; minutes later every secret
  sat at 2,113,860–2,113,861 over about 70 processes, and P-384 ECDH's same secrets moved 32 an operation between whole
  reruns. Not the code: no library call per iteration (`Tools/runtime-count`: `memcpy`, `memset`, `bzero`, `memset_s`,
  `__chkstk_darwin` fixed between 2 and 6 iterations), environment padding of 0–96 bytes doesn't move it, and the
  levels cluster in time (35 processes of a rerun all high) where a stack or ASLR mode would mix within a rerun. Two
  signs it's kernel work: floors at two iteration counts don't fit a straight line, and short runs' minimums step by 25.
  So compare variants measured in the same minutes (`Tools/ct-check` runs them round-robin), and accept a whole run's
  few hundred (`--floor`): noise 0 doesn't mean nothing is billed.

## Decoder counts from what takes the output (2026-12-21)

`NativeArchives/RESULTS.md`, same date.

- **The useful decoders are the rate of whatever takes the output in order over one core's decoding rate**, not a property
  of the format: LZ4 with a content checksum is flat from 4–6 decoders, Zstandard into one file from 6–8, and both use all
  32 when nothing is in order. A ratio of two core-bound rates carries to other chips; a disk's rate has to be seen.
- **More workers than a memory budget runs at once is slower, not idle**: their turns fall to efficiency cores too, which
  hold their share of the budget longest (7z with 64 MiB dictionaries in 1 GiB: 1,026 ms with 24 workers, 1,109 with
  32). Doubling the budget didn't win it back.
- **Timing a disk from an extraction's own writes needs all of them, over the time any is in flight.** Summed per call,
  five at once read as a fifth of the rate; with some large writes left out, a third. Err high: too few decoders cost time
  in proportion, too many a little processor time and memory.
- **A count read from `hw.perflevel0` isn't the performance cores** on an M5 Pro or Max (its "Super" cores: 5–6 of 15–18).
- **glibc hides `sched_getaffinity` without `_GNU_SOURCE`**: declare it with `@_extern(c)`. A macOS build says nothing about
  the `#else` branch: run `Tools/linux swift PKG test` after touching one.
- **One run of a file-system row proves nothing**: Xcode "20% slower at 32 decoders" and RAR's 12% were both noise over
  several rounds.

## One slab for a task's async frames (2026-12-21)

`Disk/RESULTS.md`, same date; `Bytes/Sources/BytesAsync/TaskStack.swift`.

- **An async function with a large frame costs a malloc each time a task first gets that deep**: frames come from the task
  allocator's slabs (1 KiB, or the frame's size), and growing a struct held across an `await` can add one per task with
  nothing in the source to show it (`FileOutput` with resource forks: +43 an extraction). `Tools/allocations --history
  --keep` shows them as `swift::StackAllocator` under the caller.
- **The allocator reuses a slab that empties, so take one large slab first**: `await reserveTaskStack()` as a child task's
  first call, with everything large in a function called after it (a closure's own frame is allocated before it runs). Only
  where a task takes several slabs: elsewhere it's a malloc more. `swift_task_alloc` can't be called by name (the compiler
  reserves it, and says it will be an error).
- **An optional large struct held across an `await` costs its full size, `nil` or not**: the frame reserves it, so a rarely
  used writer or decoder state belongs behind a reference or in the function that needs it.
- **A threshold left failing hides the next regression**: these rows had been over since 2026-12-13, explained in passing
  as "slabs", and never fixed or re-taken.
- **A name with spaces has no threshold**: package-benchmark writes none for it (#373), so ZIP's rows were never gated.
  Gated rows get names of their own (`Allocations-…`).
- **`isEmpty` and `indices` on an array of a type of your own are unspecialized calls** (Swift 6.4.4): `links.isEmpty`
  called `Collection.isEmpty` through the array's conformance, looked up at run time: 6–9 mallocs a type, once a process,
  even in a pass that returned at once. `count == 0` and `0..<count` are a load. `Tools/calls BINARY . --callee
  '^(Collection\.isEmpty|RandomAccessCollection<>\.indices)'` lists them. Fixing one line moves the lookup to the next.
- **Start tasks from `withThrowingDiscardingTaskGroup`, `try?`, even where nothing throws**: the non-throwing discarding
  group boxes each child's closure once more (32 bytes a task; 23 of an extraction's 364 mallocs with 24 writers).
- **Levels, batches, and other small loops in turn each start their own workers**: `min(width, count)` started six tasks for
  a level of six directories, 22 times. Give a worker several items, and run one worker's worth without a task.
- **Counts that follow the cores need rows with fixed cores**: re-taking thresholds on a Mac with more cores hid a real rise
  (+8 on `SDK-aar`) among ten that were only the extra workers. Rows sized by a described `SystemResources` compare across
  Macs. It describes worker counts, never the hardware: name them so (`-8P2E`), and ask `Tools/machine` what this Mac is.
- **Reserving a task's stack isn't free where the frames already fit**: `reserveTaskStack()` in the block decoders' tasks
  added a malloc each (their first frame, 100 KB, is a slab of its own). Read the stacks before applying a fix by analogy.
- **A tolerance isn't a threshold**: `thresholds:` in a benchmark's configuration only says how far from the recorded value
  is allowed. With no file in `Thresholds/`, nothing is compared: HTTPBytes' 26 zero-malloc gates never ran. After adding
  a gate, record it and see `thresholds check` say EQUAL.
- **Context switches in a zero-threshold row are macOS preempting it**: they move between rows from run to run, with no
  mallocs or system calls. Repeat the row; don't raise the threshold.
- **Choosing a free resource by listing who holds it is a race**: two `Tools/linux` runs started together both saw
  `swift-linux-cache` free, and one VM failed to start ("The storage device attachment is invalid"). A run now claims its
  volume with `flock` on a descriptor the `exec`ed `container` inherits: released by the kernel, however the run ends.
- **Tests that state what a Mac's disk does fail everywhere else, and hide what they were for**: Disk's suite had 47
  failing tests on Linux (1,479 issues) and one that hung, none of them Disk's bug. Say what's expected in terms of a disk
  measured apart from the code under test (DiskTestSupport's `TestDisk`): `spelling(_:of:)` for a name that collides
  here, `kept(_:_:)` for metadata, `.needs(…)` only where nothing is left to check. Converted that way, most run rather
  than skip.
- **A finish order isn't a scheduling rule**: "the younger extraction ends last" held only while the older one's queue
  never ran dry, which Linux's faster disk calls ended. Count the event the rule forbids (`VolumeSlots.handOvers`), and
  break the rule once to see the count move.
- **A reference must read the same data**: swift-foundation on Linux carries its own zone database (another version, with
  names the system doesn't install), so it can't check a reader of `/usr/share/zoneinfo`; `localtime_r` can. Darwin's
  `localtime_r` in turn is an hour off after 2037 in Greenland.
- **An exit test's reasons**: what the child writes to stderr isn't shown, so a failed `precondition` says only `SIGTRAP`.
  Print the findings, exit with success, and check `observing: [\.standardOutputContent]`.
- **A closure literal in `addTask` is a malloc for every task, even one capturing a single object**: its context holds the
  `@isolated(any)` isolation too. Make one `ChildTaskBody` (BytesAsync) before the loop, pass it to every `addTask`, and let
  each task take what differs (its index) from a counter: 5–111 fewer mallocs in 32 gated rows.
- **A count that varies within one run is a choice made at run time**: print each iteration's allocation sizes
  (`malloc_logger`) and subtract the usual run's; the difference names the thing (a writer more: 304 + 1,016 + 8,336).
- **Reference tools fail quietly, and some write where they shouldn't**: Apple's `ar x` extracts nothing from a GNU
  long-name archive and exits 0, and wrote `../../e` outside its directory; 7zz stops at a `.deb`'s `data.tar`, and joins a
  split file with a middle part missing, "Everything is Ok"; bsdtar 3.8 can't open RPM 6's payload; `dpkg-deb -R` loses
  some folders' times; cabextract stops early at Quantum windows 10, 13, 14. Choose the reference per form, count its
  files, and run none of them on hostile names.
- **A verdict needs its "couldn't check"**: `test` passed a tampered RPM whose header digest was unreadable, because a digest
  that didn't parse became "no digest" and nobody read the result. Present but malformed is a failure; absent is said.
- **A range of a file is already a stream**: `ParallelStreamSource` and `StreamBlockSource` take one, so a container holding a
  compressed tar or cpio needs a header reader and no decoder (`.deb`, `.rpm`; `.pkg` next).
- **Two extractions into one destination aren't one**: totals restart, the first run's folder times are spoiled by the second,
  a stateful filter is spent, and failures lose their prefix. Walk both sources into one plan.
- **Installing a formula can change the tools under the Tools**: Homebrew's `dpkg` brings a Perl without `syscall`. Name
  `/usr/bin/perl` where it matters; a `perl()` shell function isn't a substitute (a process between, so Ctrl-C breaks).
- **Damage that shortens an archive looks like its end**: in all three containers written on 2026-12-22 a reviewer found damage
  that passed `test` silently (an LHA header after the first, a cabinet set's middle member, an RPM's digest), and their
  suites didn't. Test every byte of every header, one at a time, and require each change to be reported or harmless; say
  `Archive.damage` for what isn't an entry's own.
- **A checksum can cost more than the decoder it checks**: CRC-16 a byte at a time took 0.21 s for what LHA's decoder does in
  0.11; folded with PMULL it's 42 GB/s (`CRCFold`).
- **A type's constants belong in a rules protocol's static properties**: `PairedCodeTable<RARCodeRules>` compiled to the machine
  code the hard-coded table had; a stored `maximumLength` is loaded wherever a function isn't inlined.
- **Being valid Shift-JIS proves nothing**: `référence` in code page 437 or Latin-1 is valid double-byte text. Weigh characters
  that can't be an accented letter and a plain one against those that can, over the whole archive (`CodePage932.Evidence`).
  Split names at 0xFF before decoding, and at `\` and `|` after (both are trail bytes).
- **Bits that aren't a code near the input's end may be a code still arriving**: ask for input before calling them invalid.
- **Swift 6.4.4 crashes in IRGen** on `Task { () async throws(SomeError) in … }` in a debug test build: leave that closure's
  throws untyped (not reduced or reported).
- **A specification can be wrong where it's most precise**: the Cabinet SDK's LZX document has the sign of the code-length
  differences reversed, the aligned code in the wrong place, two slot counts wrong, and 6 for 10 in E8's exempt bytes. An
  encoder written from the text and decoded by two other tools finds each in minutes; the same misreading in our encoder and
  decoder would have agreed with itself.
- **A division whose divisor is known before its dividend**: take the reciprocal early (`2^40 / d + 1`, then a multiply and a
  shift), out of the dependency chain (Quantum: −6% cycles).
- **`array.first { }.map { }` in unspecialized generic code** (a generic class in another module) allocated twice a call; a
  loop allocates nothing.
- **A parameter only some archives need costs all of them**: disk numbers in ZIP's entry parser took 19 instructions an entry
  through register allocation alone. A second pass, for sets only, costs the others none.
- **Spans inside `#expect` crashed Swift 6.4.4** ("Broken module found"): copy to an array first.
- **A set's own damage hides behind an archive stored in it**: a ZIP set of `.docx` files without its last part ends inside a
  stored archive, whose end record opens as the whole, one file listed, exit 0. The "bytes before the archive" that explain a
  self-extractor explain this away too: a set that starts with a local header has none. A `try?` on the set's error hid it.
- **A decoder's "finished" may be a frame's end**: LZ4's and Zstandard's report it when their input stops between frames, so a
  volume (or a staging buffer) ending there read as a damaged stream. Ask for more input before believing it.
- **Say what shows a format's end before reading it from parts**: a size in its header (ZIP, 7z, StuffIt, XAR, cabinets with
  their signature), an end mark (RAR5's header, tar's zeros with only zeros after them, LHA's 0 byte, cpio's trailer), or
  nothing (Apple Archive, `ar`, `.Z`, a joined file). A tar missing part of an entry can still end well, in the zeros after a
  file's data; only the part's size shows that. `7zz x` joins numbered parts over a gap and says "Everything is Ok".
- **StuffIt 5's headers do carry CRCs** (CRC-16/ARC with its own bytes as zeros; every archive StuffIt wrote matches, and some
  tools' never do), and all 154 signed cabinets among the samples place their signature exactly after their stated size.
- **A table over formats, damage, and uses found what a review didn't**: 15 kinds of set, about 40 kinds of damage, and `list`,
  `test`, `extract`, `info`, each required to be reported or right. Silent until then: a tar with a part cut to a byte or two
  parts swapped, a `.z02` cut short, a RAR 4 file header with a wrong CRC, a StuffIt or cabinet set with another's first part.
  Undo each fix once to see a test fail: two of twelve weren't covered.
- **`7zz-zstd` can't read its own `brotli:long` archives**, and malloc rows that follow the number of workers move by 5 to 10
  under load: compare with the base, interleaved, before blaming a change.
- **Agents of one session share its scratchpad**: an agent wrote its own `e.pl` over the coordinator's edit script of the same
  name, and the next "edit" ran the agent's unfinished changes on the repository, silently. Give each worker a directory
  of its own for scripts, make a script print what it did, and read that line (a copy of the tree taken just before
  showed the fifteen files and put them back).

## A shared verification loop, and what a generic one costs its workers (2026-12-22)

`checkEach` (BytesAsync) replaced ZIP's and LHA's verification loops and made StuffIt's and XAR's parallel. The first form
had the same instructions as ZIP's own loop and 190 mallocs for 150, and 17% more CPU time.

- **Equal instructions, more cycles: again a count that every worker writes.** `entries[item]` inside a conformance's
  `check` (its `self` a large struct, passed indirectly) was copied before it was used, and the copy retains the archive's
  mapping: 2,000 small files on 17 workers, +17% CPU. In the closure it replaced, the array was a captured value and the
  entry was borrowed in place. Neither a local `let` of the array nor `entries.span[item]` changed that; an
  `@inline(never)` method taking the array and the index did. Look for it with `Tools/calls … --callee 'copy|retain'` on
  the item's function, and compare CPU time, not instructions.
- **A noncopyable state made inside an async closure costs its frame.** `if worker.state == nil { worker.state = make() }`
  put four copies of a 3.4 KB decoder in the closure's async frame: two more slabs a worker (`Tools/allocations --history`
  names the partial apply). Made by a synchronous closure (`forEachClaimed`'s `state:`) it costs none.
- **Two escaping closures that capture a struct are two boxes; capturing one object, none.** Putting what both need in a
  final class made one allocation of three.
- **A protocol for what a closure would do**, where the caller's budget is a decoder's mallocs and nothing else: a
  conforming struct is passed without a box (StuffIt verifies on one worker with 2).
- **`associatedtype State: ~Copyable` works in Swift 6.4** without a feature flag, constraints on its users, or a class.
- **A debug build doesn't rebuild the clients of an `@export(implementation)` function whose body changed** (Swift Build,
  6.4.4): the tests passed with the function broken until a file of theirs was touched. Touch the client before
  believing a mutation test, or a pass.
- A function made `@concurrent` that wasn't took 30–40 µs more a call, whatever its size: probably the hop (not isolated).

## Cold archives: the advice that waits, and a window its readers share (2026-12-22)

Every mapped reader got about 500 MB/s from an archive that wasn't cached, and no benchmark said so: each rereads one file.
Numbers: `Disk/RESULTS.md`, "cold archives", and each format's.

- **Measure cold as well as warm.** A fresh APFS clone (`cp -c`) is cold, and read once (`cat`) it's warm: `hyperfine -N
  --prepare` with a new clone for each run, before and after interleaved. A stored ZIP was 258 ms cold and 32 warm.
- **`madvise(MADV_WILLNEED)` waits on macOS; `fcntl(F_RDADVISE)` doesn't.** The first took 54 ms for 146 MB (the reading itself,
  on the caller's thread), the second 5, for the same reads; cached already, 54 and 12 µs for 16 MiB. Time the advice
  call apart from the work: the windows of `WILLNEED` RAR had since 2026-12-10 looked like a gain because a fault a page is worse still.
  `F_RDADVISE` takes a descriptor: keep the one the file was mapped with. (Linux's `madvise` starts the reads and returns.)
- **Try the ways before believing one is slow.** `pwrite` from a cold mapping looked like the slow part; with its pages on
  their way it beat `fcopyfile`, a read buffer, and eight threads reading.
- **Cut the read-ahead by the file's positions, not by each reader's.** Stretches of 16 MiB, remembered in the mapping, one to four
  ahead of a reader: many writers of small entries, runs decoded in parallel, and one long stream ask once between them, one call
  for 64 MiB. A
  window per reader asked for nothing under 1 MiB, so archives of small files had none.
- A window of 16 MiB refilled at half fell behind the disk (60 ms against 37 at 32 MiB): size it by what's read while one
  request is on its way, then stop (128 MiB did no better).
- **A walk over headers is a chain of faults** (LZMA2's chunks, RAR's volumes): each place comes from the header before, so
  nothing overlaps. If what's between them is read next anyway, ask for it as the walk goes.
- An end estimated anew at every step moves: a request "to the end" then asks for a few bytes more each time. Ask again only
  from the end last asked for.
- Debug suites can run three times slower on every core than on 8 (`--experimental-maximum-parallelization-width 8`: Disk's 76 s →
  21 s, 1,980 → 217 s of CPU): unoptimized code's reference counts, contended. Two suite times compare only at the same width.
- **A benchmark that rereads one file never sees the disk**: every mapped reader here stalled on page faults for an archive not
  in the page cache (146 MB stored: 260 ms against 37), and every row was warm, so none showed it. A comparison script did, by
  accident: it gave `unwrap` a fresh clone (cold) and the other tools the original (warm). Time both, and start every tool
  alike (`compare-cli`, `--cold`). `F_RDADVISE` on a descriptor returns at once; `madvise(MADV_WILLNEED)` waits on macOS.
- **A limit that isn't recorded isn't checked, again**: NativeArchives' records said "thresholds of 0 mallocs on every `Match`
  row", and it had no `Thresholds/` folder. After writing such a sentence, run the check and see it name the rows.

## A second location for a package, and checking verdicts against other tools (2026-12-22)

- **SwiftPM warns of two locations for one package identity, even when the root's is a path** ("Conflicting identity … will be
  escalated to an error"): package-benchmark asks for apple/swift-argument-parser, NativeArchives wanted the fork. A mirror
  (`swift package config set-mirror`, both spellings of the URL, with and without `.git`) sends every request to the fork, takes
  `branch:`, pins the commit in `Package.resolved`, and shows none of the dependency's own warnings. Xcode reads the same file from
  `PROJECT.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/configuration/mirrors.json`.
- **A launch's instructions include the runtime's first uses**: argument-parser's first parse costs 6–8 M and the next 1.9 M. An inserted
  dylib that interposes `swift_dynamicCast`, `swift_getGenericMetadata`, and the like, reading `proc_pid_rusage` around each, says which.
- **Sweep real archives with every tool before trusting "damaged"**: `unwrap test` over all of `TestData`, then `7zz`, `unar`, and `unrar` on
  what it refused, found two wrong verdicts the suites had missed. `lsar -t` passes nearly anything, so `unar` alone means little; and check
  that each tool ran (`unrar` wasn't on PATH, which looked like "passes none").
- **macOS's `tar` writes pax sparse entries** (`GNU.sparse.major=1`) for any file with holes, without being asked.
- **APFS fills a file's holes when it flushes it**: those under 16 MiB whole, and up to 12 KiB beside each piece of larger ones.
  `st_blocks` before an `fsync` says nothing. The kernel writes a page (16 KiB) whole, so a hole of 4 KiB lasts only if `F_PUNCHHOLE`
  comes after the *last* write to its page: past the file's end it does nothing (and doesn't fail), growing a file rewrites the page
  it ended in (set the size first), and a piece cut in two by a buffer's end needs the hole before it punched again. Five pieces of 16 KiB
  with 1 MiB holes took 5,200 KB unpunched, and 80 KB punched. macOS's `tar` and GNU's don't punch. The offset and length must be whole
  blocks; past the last bytes, go to the end of the block the file ends in. **Batch them** (64 writes, then their 64 punches: 30 µs a piece
  against 74), or better, don't write around small holes at all: next section but one, "A hole costs least as zeros".
- **Test what a file takes to the block, with holes smaller than a page**: a test allowing two blocks a piece, over holes of 48 KiB and
  up, passed while one hole a chunk was lost (and 3,000 of 20,000 between pieces of 100 bytes).
- **A size nothing backs overflows a sum**: until sparse files, every size in a tar had its bytes behind it. Two files of 8 EB trap
  `+=`: count what's stored, or add saturating.
- **A disk image can start like a compressed file** (ULFO: `bvx2`, ULMO: xz, UDBZ: bzip2): only `koly`, 512 bytes from the end, says what it is.

## LLVM's remarks vanish when the object is already there (2026-12-22)

- **`-save-optimization-record` without removing the old `.o` loses LLVM's half**: the first compile records `inline` and
  `loop-vectorize`, the next ones only the SIL passes, because the compiler skips LLVM when the object already matches the code
  (Swift 6.4.4, four runs in a row; with the object removed, every run has both). `Tools/remarks` writes to a fresh directory and
  isn't affected; by hand, delete the object first.

## ZIP's old methods: when to guess and when to compute (2026-12-22)

`BytesCompression/RESULTS.md`, "ZIP's old methods".

- **The same choice went opposite ways in one decoder.** Shrink's partial clear keeps or drops 8,000 strings by a flag no predictor can guess: without the
  branch, all of decoding was 1.7 to 1.9 times as fast. Reduce's next byte is a follower or written out, mostly the first, and the byte before picks the next
  lookup: *with* the branch, 15% fewer cycles, since a follower then waits only for its table entry. Ask how often the guess is right, and what the loop waits for.
- **Maintenance work can outweigh the loop it serves**: the clear ran once in about 13,000 decoded bytes and took over half the time. A profile by loop shows it;
  the symbol loop's own numbers don't.
- **LZW without back references to the output**: keep each string's last 1–8 bytes and the code of what's before them, and write it from the end, 8 bytes a store.
  Most strings take one load and one store, and no history is kept.
- **A guess stored ahead removes a special case**: LZW's string that uses itself (`KwKwK`) needs no test if the next entry is written before it's known.
- **`bench`'s context switches count the machine's other work**, in bursts: while other programs built, a loop of arithmetic had about 20 in
  130 ms and up to 10 in 20 ms, all involuntary, and a row of a few milliseconds failed as often as one of 100. A thread that makes no system
  call can't give itself up, so zero system calls says what the row is asked; read a failed one again with nothing else running.
- **Encoders for tests are worth checking against the other tools too**: a Reduce encoder here wrote matches the format can't hold (V = 0 is a literal), which looked
  like the decoder's fault until hwzip's archives all decoded.
- **A method on a large `~Copyable` value can move all of it.** A client's inlined loop called a non-mutating method of an `inout` decoder, and the compiler copied its 7 KB for each call:
  1,312 of a small entry's 1,796 instructions, in a `memmove` no source line shows. Make such helpers static and pass what they read. When a count moves by a few and no function's code
  changed, step through one item in both builds and count by function (lldb, `StepInstruction`): what grew was the copy.
- **Bounding the worst case can slow the usual one**: a clear by bitmaps and counts was 25 times as fast on a hostile stream and 60% slower on real ones, where thousands of strings change
  between clears. Keep both, and choose by how much changed.
- **"It ends where its input does" isn't a check**: a stream decoded by the wrong rule ended in the right byte 2% of the time at 40 bytes. Use the checksum.

## A file that grows slowly keeps space it doesn't use (2026-12-22)

- **APFS gives a file that grows over seconds more than it needs, and never takes it back**: 100,000 bytes written in 512-byte pieces
  over about 1.5 seconds took 128 KiB, 64 files of 64; written within 0.1 s, or with the size set by `ftruncate` first, 100 KiB, always.
  A flush part-way (`sync`) changes nothing.
- **A test that fails in every full run and never alone is timing, not chance**: a full run stretches one file's writes over seconds. Three
  C probes that finished each file in 50 ms showed nothing; the fourth took as long as the test did.

## File system calls on the main thread (2026-12-22)

- **An inserted dylib shows which thread touches files, Foundation's and AppKit's calls included**: interpose `open`, `stat`, `lstat`, `access`,
  `getattrlist`, `readlink`, `pathconf`, `opendir`, log those where `pthread_main_np()` with `backtrace` and `dladdr`. In a test host
  (`TEST_RUNNER_DYLD_INSERT_LIBRARIES`) keep Xcode's `libXCTestBundleInject.dylib` first in the list, or no tests load, and build with
  `ENABLE_HARDENED_RUNTIME=NO`, or an ad-hoc signed one is dropped without a word.
- **An `NSImage` looked up off the main thread opens its cached image when it's first drawn, on it.** `cgImage(forProposedRect:context:hints:)`
  where it was looked up leaves nothing for the draw. It takes points, and the display's scale as a `.ctm` hint: given pixels, it picks another
  size's artwork at the main screen's scale.
- **A reducer that asks the disk judges the answer against the state it finds**, in the change that uses it: then the questions may overlap,
  and two for one archive still open it once. Ask only about what's new: asking again about what's open lets one dead server stop everything.
- **TCA26's `addTask(id:)` doesn't cancel the task before it** (its skill says it does; `StoreTaskID.attach` appends): cancel the ID first, then
  `withStoreTaskCancellation(id:)`.
- **A second `NSApp.terminate` while the first's reply is pending quits at once**, without asking the delegate; a quit Apple event waits.
- **A test clock left to its default can spin the main actor** (a poll loop on an immediate clock): a `@MainActor` test then never comes back.

## Allocations that follow the clock, and "noise" that wasn't (2026-12-22)

`NativeAEA/RESULTS.md`, "one writer for one file".

- **A row over its limit by a few, and over in the old code too, still has a cause.** Two agents called `CompressedFile-xz-32MiB` noise (81 against 74 ± 4). Alone
  on the machine it read 79–82 every time: writers were started whenever none waited as a piece came, for a file whose pieces go in order.
  Finding it lowered 28 limits, the SDK rows' by a third. Recordings of every allocation's stack from two runs of *one* program show what
  timing decides.
- **A new set of workers for each level of a tree costs more than the ordering it buys.** Order only what needs it: directories that stay open to
  their owner can be finished in any order.
- **A counter wrapped in a shell measures the shell**: `Tools/compare-runs` with `COMMAND; true` read 17 M instructions and 1.8 MB for every
  command. Peak memory that never changes is the sign.
- **SwiftPM and Xcode read a dependency's pinned manifest before updating it**, so a trait only the new version has stops the update: take the
  trait out, update, put it back; for Xcode, resolve into an empty folder.

## A hole costs least as zeros, punched later (2026-12-22)

`Disk/RESULTS.md`, "sparse files written in stretches". 5,000 pieces of 4 KiB on APFS, best of five, C probes and then Disk's own.

- **`pwrite` into a hole costs 15 µs, most of it allocating; into a file being written end to end, a twentieth of that.** So the holes between
  small pieces are written too, as zeros, gathered with the pieces in one `pwritev` (no copying: the buffers point at the data and at one block of
  zeros), and punched afterwards: 50 ms against 130 with a write and a punch in turn, and against 76 for the writes alone, which keep no hole. Above about 128 KiB
  a hole's zeros cost more than the write they save.
- **What a punch costs depends on how the file was written**: 7 µs each over a stretch without a gap, 26 µs when a few holes in it were left
  out, and as much right behind each write. So fill the hole a stretch starts after too, and let the punches trail (16 MiB is as good as the end,
  and bounds the space the zeros take).
- **What didn't help**: reserving space (`F_PREALLOCATE`) before or after setting the size, punching the whole file first, marking it sparse, writing back to front, four
  threads (the file's lock: 1.5 to 2 times slower), `F_NOCACHE`. A mapping with an asynchronous `msync` was as fast on small pieces, but it can't report a full disk.
- **Space borrowed for a moment is taken from someone**: on a nearly full disk the sparse file that borrowed it could fall back, and the plain file written beside it
  couldn't: "No space left on device" for data that fits (a reviewer's 64 MB image: 28 files of 38). A test of the borrower alone passed. Borrow only where there's
  far more than everyone needs.
- **`tar`'s time leaves out its bill**: its files take four times the space, and the flush after it writes all of it (118 ms more; 0.01 ms after ours).

## swurl: curl in Swift in a night (2026-12-23)

Numbers: `swurl/RESULTS.md`. Design: `swurl/ARCHITECTURE.md`.

- **A table of command lines run through the original and the copy finds what reading its source doesn't.** About 720 lines through curl
  and swurl against one scripted server, comparing requests, output, messages, files, connections, and exit codes, take three
  seconds. The first run found 90 differences in code written with curl's source open. Exceptions carry a reason and fail when
  they no longer differ, so the list can't rot.
- **An adversarial review finds what the table can't**: 20 more in the same code, four of them wrong data with exit code 0 (a second
  `-T -` sent empty, one response's decoded bytes at the start of the next, a `Content-Range` from a redirect vouching for the
  whole document, secrets sent on because of a blank before a colon). All were state that outlived the thing it described. Ask of every stored
  property: what resets it, and does that happen on the throwing path?
- **Deadlines checked only when a call would block don't hold against a peer that never lets it block.** Look at the clock after
  every receive too, and count messages that carry nothing (records, frames), which loop below the level that looks.
- **A `~Copyable` structure around large values can hang the compiler** (Swift 6.4.4, the move checker counting sub-elements: over two
  minutes for one file, SIL stage, no diagnostics). It happened to a structure holding 85 property wrappers and to one holding a
  parser and options, when a method grew. `sample` on the frontend names `TypeSubElementCount`; a `final class` compiles in
  seconds.
- **Reading a getter through a class's `~Copyable` optional consumes it** ("cannot consume noncopyable stored property"): keep the
  value non-optional in a class of its own and make the reference optional. Spans of a class's properties don't outlive the
  access: pass the properties to a static function that borrows them.
- **SwiftPM links Foundation into every program**, imported or not: 24.2 M instructions and 3.2 ms for a bare one, 12.1 M and 1.1 ms with
  `-Xlinker -dead_strip_dylibs`. argument-parser imports it, which costs its users about 12.7 M of 36 M (90 options).
- **Launching is binding**: every import the program keeps costs instructions at each start. swiftc marks every public function as used
  (`.no_dead_strip`), so the linker keeps whole modules and what they import; `-Xfrontend -internalize-at-link` on every module lets it
  drop them (1,027 imports to 934, 10.0 MB to 7.3 MB, −1.1 M instructions of 45.7 M in swurl).
- **argument-parser's `EnumerableFlag` describes its default through `Mirror` at every launch** (−0.9 M without it), and `` can
  put off making only plain definitions: `allowingJoined:`, `inversion:`, and a second long name each prevent it (−1.05 M).
- **`sendfile` can raise `SIGPIPE`**: `MSG_NOSIGNAL` covers `send` and `sendmsg` on macOS, `sendfile` needs `SO_NOSIGPIPE`.
  Its length counts the header iovecs, and 0 means "to the end of the file".
- **`"\r\n"` is one `Character`**: splitting a `String` at `"\n"` passes over every CR LF. Split its UTF-8 or scalars.
- **Check that a transfer happened before timing it**: nginx's `return 200` answers `Expect: 100-continue` at once, so a row that uploaded
  20 MB uploaded nothing, in both programs. Print `%{size_upload}`.
  The row "fixed" by dropping `Expect` still uploaded nothing: its fixture was a file of 0 bytes, which `[[ -f ]]` takes for made. Test with
  `-s`, and believe no row whose instructions don't fit its bytes. Over HTTP/2 and HTTP/3 a server that answers before the body is in
  ends the upload, so time those against one that reads it all first.
- **A pipeline that ignores its reader's end never ends**: `while :; do cat …; done || true | head -c N`.
- **"Written" isn't "sent" when the transport lives in the process.** QUIC's send buffer empties only while the program runs its loop: an upload answered
  early looked finished, the program ended, and up to 1 MiB was never sent, with exit code 0. TCP hides this, since the kernel goes on. Wait for
  the acknowledgement (`isDelivered`) before calling an upload done.
- **A scripted server must act on every datagram, not after draining its socket**, or its "early" answer comes last: the regression test for that defect passed
  with the fix taken out. Take each fix out once and see its test fail.
- **A test suite that finishes in a millisecond tested nothing**: a scripted edit had emptied the check's body, and all 17 cases passed. Look at the
  duration, not only the check mark.
- **A response that takes longer than QUIC's idle timeout needs pings** (at half of it, while a request is open); TCP clients never notice.
- **A mutation test that doesn't crash hasn't shown there's no over-read.** An empty QUIC frame far past a gap made the receive ring copy 8 MB from a
  16 KB allocation; millions of mutated packets had passed over it, since the bytes read were mapped. Run fuzzing suites once under
  `--sanitize=address` (its own `--scratch-path`), and put the precondition next to the `unsafe` whose comment claims it: "`kept` bytes are the ring's"
  was true only as long as every caller was right.
- **State taken from a packet before it authenticates must be undone on every way out**, not only on "forged": one that was too short to check kept a
  stranger's connection ID, and a single datagram ended the handshake.
- **Reviews by someone who didn't write it found what the authors' tests couldn't**, five times out of five that night (HTTP/1.1, TLS 1.3, HTTP/2, HTTP/3,
  QUIC); TLS 1.2's found only small things. Each reviewer built a hostile peer rather than reading alone.
- **Closed connections slow the next `connect`.** The kernel keeps each for 30 seconds (TIME_WAIT), and a loopback `connect` went from 44 µs with none to
  185 µs after two thousand, in bare C. Benchmarks that open connections, run one after another, make the last look worst: swurl seemed to take 450–690 µs a request, and took
  110 with the others' gone (`swurl/fresh-connections` waits for that). A row with much time and little CPU time is waiting: ask for what.
- **A server that answers an upload early measures each client's manners.** curl, wget, and nscurl went on sending to an nginx that had answered; hyper (xh) gave up with an
  error. Upload to something that reads it all and answers with the count (`swurl/Tests/Servers/Sink`).
- **`Tools/compare-runs` sends output to a file**, so a "pipe" row needs its own: `exec TOOL … > >(exec cat > /dev/null)` keeps the tool the process measured.
- **Give the other libraries their best API**: a delegate that counts, not URLSession's `data(from:)`, which gathers the body; AsyncHTTPClient on NIO's sockets as well as its
  default on macOS, Network.framework (100 MB in 14 ms and 172).

## swurl on the internet, uploads, and a race of two protocols (2026-12-23, M1 Max)

Numbers: `swurl/RESULTS.md`.

- **The first answer isn't a connection.** The plan let QUIC win the race once the server had answered, and closed TCP. Anyone on the way can write a first packet, and the
  rest of a handshake can be lost: keep the loser until the winner is really through. Count the patience from the *first* answer; counted from the last, a peer that repeats
  one datagram holds the other protocol back for good.
- **A socket that's ready and that nobody takes wakes every `poll`.** Keeping a TCP winner while another attempt stayed in the poll set took 2.7 s of CPU in 4 s, with every
  test passing. Whatever leaves the race leaves the poll set, and a time that's only relevant in one state mustn't shorten the wait in another.
- **Decide in a value that's given the time, and do it elsewhere.** `ProtocolRace` has no sockets, so 0 ms, short deadlines, ties, and "refused, then a late answer" are tests of
  microseconds. What the value can't show (the poll loop) needs a proxy that misbehaves: both defects above were found with one.
- **`Deadline(after: 0)` is "none"** (as in curl's options): a delay computed from an option can be 0, which would have meant never.
- **Check that a test takes the path it's about.** A comparison of uploads "from memory" sent a file (`--data-binary @FILE` isn't read into memory; 2.8 MiB of peak memory told), and tests of
  HTTP/2 ran over HTTP/1.1, since the option that offers it is off by default. Assert the protocol, and break the code once to see each case fail.
- **A script that builds and then tests must stop when the build fails**: `swift test --skip-build` runs yesterday's tests and passes.
- **Copies aren't always the cost.** Not copying a 20 MB body saved a tenth of an HTTP/2 upload's CPU time; `send`s of 128 KB in place of 64 saved about as much again. Without TLS nothing could be saved: 90 combinations of send size, `SO_SNDBUF`, `SO_SNDLOWAT`, and blocking in bare C were no faster.
- **Which roots are trusted shows only on the internet**: example.com's chain ends at one that's missing from macOS's `/etc/ssl/cert.pem`.

## AES-GCM past the assembly, and uploads past AsyncHTTPClient (2026-12-23, M1 Max)

Numbers: `CryptoComparison/RESULTS.md`, `swurl/RESULTS.md`.

- **Read the machine code for the order, not only the mix.** The source interleaved AES rounds with GHASH; LLVM's scheduler had put each block's ten rounds in a row, with the same
  instructions. An empty `asm` statement with the values as operands is no instruction and keeps the order: most of 64 → 41 cycles a group, at equal instruction counts.
- **Fusion decides which algorithm is cheaper.** `pmull` and the `eor` right after it are one µop only if the `eor` overwrites the product's register. Then schoolbook (four products, free XORs)
  beats Karatsuba (three products, more XORs), and `eor3`, one instruction for two XORs, loses to two fused `eor`s. LLVM picks the register: one instruction of inline assembly ties it.
- **Hand-written assembly isn't the bound.** Probes of each layout and each pair (timing only, generated) showed a floor of 39–41 cycles, below BoringSSL's 49, before any Swift was written.
- **Data just stored is slow to load again**: hashing the group before the last one, not the last, saved 2–3 cycles a group.
- **A `--require` gate passes if any one loop of the function does**, and a function with a body per key size has several: a forbid-only row checks them all.
- **Check that the row compared is the one named.** A filter ending in `AsyncHTTPClient$` matched the default client, never "AsyncHTTPClient (POSIX)", and the table said POSIX: the default takes
  1.7 to 12 times the CPU time. Another session, reading the script beside the table, saw it.
- **Check that the binary compared is the current one.** AES-GCM figures in swurl's results had come from an old build of the comparison and were wrong.
- **State captured by nested functions or closures brings dynamic exclusivity checks** into a hot loop: written flat, with values copied into locals, there are none.
- **Tune the sizes again after the hot loop changes.** 1 MB batches were worth 9% of an upload with the old AES-GCM, and 512 KB 4% with the new one: the plan's 1 MB became 512 KB.
- **A zero-tolerance instruction threshold can fail by the process, not the code**: two swurl rows land 4,096 instructions apart from run to run, in the committed code as well (`SwurlBenchmarks`'
  Request head and Response). Run the old and the new program in turn before believing either.

## Every TLS method, QUIC in batches, and many transfers on one thread (2026-12-24, M1 Max)

Numbers: `CryptoComparison/RESULTS.md`, `swurl/RESULTS.md`.

- **A QUIC stream's receive window needs two round trips' worth, not one**: after a loss nothing is read for a round trip, and the server stands still when the window is full. A trace of a relay's traffic per round
  trip showed it in a minute (one row next to empty); guesses about acknowledgements didn't, and measured as nothing once the window was right. Test against a second server (Caddy): nginx never filled the path.
- **"Readable" isn't "an answer"**: a TLS ticket or a proxy's frame makes the socket readable, and a blocking receive then waits past every time limit. Wait for the layer above to have something, and look at the clock
  before going round again. The same for wake-ups: whatever reads a connection has to look for a window that came along, in every place that reads.
- **A request that moves to another connection takes its old stream number along**: `-Z`'s table preferred a transfer's QUIC stream to its HTTP/2 one, and an early HTTP/3 attempt that failed left it set, so the answer on HTTP/2 stream 3
  was dropped and the transfer hung until `-m`. What identifies a transfer on a connection is set, both kinds, where a stream is opened. The test needs a server whose UDP goes quiet for its second client (`DatagramRelay`),
  and a filler request that a gate releases: found by a reviewer, not by any suite.
- **A second attempt has what the first left of its time**: `--connect-timeout` started over after a fallback, and those waiting behind a handshake that timed out queued for the next one.
- **Events already queued come before the socket's error**: a handshake's helper had the whole answer in QUIC's queue when the next `recvmsg` said ECONNREFUSED. Read events first, on every path that can throw.
- **Loopback datagrams on macOS are delivered by a kernel thread**, possibly after their sender has exited, and a refusal can overtake them: a test server that ends must wait for the client, or send something of its own last.
- **AddressSanitizer in `swift test` stops at an `#expect(optionalUInt64 == literal)`** (Swift 6.4.4: Swift Testing's thunk copies 9 bytes from an 8-byte slot, "thread T-1", no stack). `Tools/debuggable` on a copy of
  `swiftpm-testing-helper` gives lldb the stack; `ASAN_OPTIONS=replace_intrin=0` gets past it, instrumented loads and stores still checked.
- **Lists of what's revoked fail closed**: `try?` around reading them dropped good lists because of one bad block, and a check inside a "make it once" block was skipped for the second user of the cache.
- **Swift 6.4 copies a large `~Copyable` structure to call a nonmutating method on it** (as a class's property, a `borrowing` parameter, or `self` in a mutating method), if it could load it whole: 7 KB of
  `memcpy` for each question a QUIC connection was asked, 30% of a profile. A stored existential makes the type address-only and the copies go (Bytes' `StaysInPlace`: 148 → 93 M instructions for 1,000 small HTTP/3
  requests). Look for `memcpy` under getters in a profile. Likewise, `.span` of an `InlineArray` stored in a class can copy the array, secrets included.
- **Reading back what was just stored costs a GCM of a few blocks more than its rounds**: 222 or 269 cycles for 192 bytes, by where the stack happened to be. Hash what's in registers.
- **Values with many arrays are dear to copy even when nothing in them changes**: options copied five times for each request, and read through a property wrapper from another module, were a third of a small request.
  Share them copy-on-write, and read a parser's wrappers once. A profile hides it: retains, `memmove`, `outlined copy`, and `<deduplicated_symbol>` each look small, so add them up by caller.
- **Check a library for work that grows with the square of its input** before giving it thousands of anything: argument-parser copies the set of an option's places for each value (2,000 URLs: 8 G instructions).
- **A call for one block pays for all that LLVM hoists out of the loop over blocks**: 40 round-constant vectors loaded and spilled were 13% of a 64-byte SHA-512. Look at what comes before the loop, not just in it;
  an index hidden from the optimizer keeps a table's loads inside.
- **Two carry chains beat a better product.** P-256's product was ahead of BoringSSL's and its point formulas behind: independent products written next to one another gained 7–10% at equal instruction counts.
- **A datagram a system call is most of QUIC's cost**: `recvmsg_x` took 100 MB in 2,260 calls instead of 45,773. `NOTE_LOWAT` on the socket does the same for the event loop's wake-ups.
- **Loopback UDP arrives a little later than `send` returns**: a test that reads right after sending must `poll` first.
- **Register `EVFILT_USER` when the queue is made**: a wake-up triggered before it's registered is lost, and the loop waits for good.
- **Benchmarks of new connections run this Mac out of its 16 K local ports**, nginx's own to its upstream too: what fails then is another row. `netstat -an -p tcp | grep -c TIME_WAIT` tells.
- **Early data that got no answer isn't safe to repeat.** A server that hangs up may have acted on it. Only a server that showed it couldn't read it (an alert, an older version) gets it again by itself.
- **A comparison with curl fails when curl is starved**: brew's curl missed its own one-second wait for `100 Continue` at a load of 60. Give both a longer time rather than repeat the test.


## Batches over TLS, and files written when they change (2026-12-24)

`swurl/RESULTS.md`, "2026-12-24: TLS downloads in batches".

- **A low-water mark needs an end of its own.** `NOTE_LOWAT` with a timeout of 2 ms makes every wrong guess (about the body, the window, the socket's buffer) cost that, not a hang. `SO_RCVLOWAT` has no timeout and stays on the socket.
- **`SO_RCVBUF` isn't what a socket holds.** A new connection said 408,300 and its sender stalled with 131,072 bytes readable; with 20-byte writes 44,864. Begin low, halve after a wait that expired, double after some that didn't.
- **Give a wait a time, not a size.** "What comes in a millisecond at the rate things come at" is 8 KB at 100 Mbit/s and 192 KB on loopback, and nothing for a small request. The gain was largest on a link of 40 to 400 MB/s (a half to three quarters of the cycles), which loopback alone
  doesn't show: there the client is seldom idle. A relay that paces the bytes took 40 lines of C.
- **Break the code to see the test fail, always.** The test of stalls passed with a wait of 100 s in place: in a debug build records open so slowly that no server ever looked fast, so nothing waited. An option for tests that says how fast the server is made it hang as it should.
- **Benchmark each size.** AES-GCM's short paths looked like a gain for every short record. Copy-then-seal saves a fifth at 16 and 40 bytes and costs 3 to 5% at 100 and 200.
- **Alternate the order, not only the programs.** 1,000 handshakes had the new program 35% slower, always second; with the order alternating it was faster.
- **A copy of a tree may hold links into it.** A survey's "clone" was made with `rsync`, which copied `Sources`, a symbolic link to the live tree: an experiment in it changed three live files, and the report said nothing had been edited. Look for links in a clone
  (`find CLONE -type l`), and after every read-only agent for files newer than its start in the live tree (`find … -newermt`).

## Shared API for swurl, TLS, and the archives (2026-12-24)

What's left of it: `Writeups/Open-Work.md`.

- **macOS' `inet_pton` is looser than it says**: it takes zeros in front (`127.0.0.01`), IPv6 groups over four digits, and zones
  (`fe80::1%en0`, the scope put inside the address). Bytes' `IPAddress` is strict; what a user types goes on to `getaddrinfo` with
  `AI_NUMERICHOST`.
- **curl never resends over HTTP/2 after a clean end** (exit 16, not even a GET), and resends any method after a reset. A survey said
  otherwise from reading: probe each case.
- **A struct's `deinit` can't clear its own fields** (`self` is immutable there): secrets that have to go with their owner belong in a
  class (`SecretBytes`), or are cleared by a method called at the end.
- **Clearing secrets at the end of a connection breaks calls that come late**: `acceptCertificate()` after the peer hung up found
  nothing left and trapped. A state that ends early needs a test for every call that may still come.
- **A generic function over `Array` closures that isn't inlinable** added 11 symbols and about 0.3 M instructions to swurl's launch;
  `@export(implementation)` removed them.
- **Wall-clock limits fail under load**: with several builds running, tests that pass alone failed, curl's own among them. Rerun alone,
  and compare with an unchanged clone before looking for a cause.

## Clearing keys, and finding the copies nobody wrote (2026-12-24)

Before and after, and what it doesn't promise: `Bytes/Benchmarks/RESULTS.md`.

- **Reading the source finds half of it.** Code that cleared every named key still left hundreds of words of them on the stack: a returned structure, a `guard let` of a stored optional,
  a call that takes a large value are each a copy. Only a search of the process's memory shows them (`Bytes/Benchmarks/SecretScan`). The searcher must know the secret only masked, and get
  it from another process, or it finds its own.
- **A `~Copyable` structure can't clear itself**: its `deinit` can't change its fields. A field that can is a type with `@_rawLayout(like:)`, whose storage has an address even in `deinit`
  (`SecretCell`). It costs nothing: no allocation, no copy on reading.
- **An owner with a `deinit` defeats it in debug builds**: the whole value is moved into that `deinit`, the copy is cleared, and the original stays. What such a `deinit` would do goes in
  the `deinit` of another field (`DeadStackEraser`). Found by a test that destroys the owner in memory it keeps; the release build had hidden it.
- **`= nil` and assigning over an array clear nothing**: an optional may change only its tag. And an optional of all zero bytes may be *some* value of zeros, not `nil`: a cleared key that
  reads as a zero key is worse than a crash, so `clear()` on an optional zeroes and then assigns `nil`. (Two generic overloads of `clear()`, one for `Value == Wrapped?`, picked the wrong
  one, silently; a constraint on `ExpressibleByNilLiteral` picks right.)
- **The dead stack is cleared from a frame below the caller**: the operation runs in an `@inline(never)` function, then another one overwrites as much as it used. How deep that is has to be
  measured (`SecretScan --addresses`): 16 KB does for a signature, a TLS handshake's steps go down to 40 KB.
- **Padding keeps what was there**: up to seven bytes after a `Bool`. A test that looks for a word of a random secret fails one run in a hundred, when the secret's byte equals the `Bool`'s.
- **Optimized clients name another module's internal types** (Swift 6.4.4): BytesQUIC, destroying a `TLSClientHandshake` whose cell held an internal structure of BytesTLS, referred to that structure's type
  descriptor, which isn't exported, and no release program with both linked. Debug builds and all the tests were fine. `package` on the type is enough. Link one release executable
  (`swift build -c release --product SecretScan`) after giving a noncopyable type of another module a new generic field.
- **Reserve a reused buffer to a total, not `count + n`**: a request's head buffer, reserved for what's there and what comes, grew on every request. (Room for all of it is needed at all
  because an array that grows leaves the secret in the memory it frees.)
- **A test that crashes prints no failure**: `swift test` ran six targets, five printed a summary, and the sixth (HTTPBytes' own) had ended with signal 11, one run in three, for who knows
  how long. Count the summaries, and look for "unexpected signal". It was `try latin1(base.resolving(…).bytes)`: a span taken of a throwing call's result in the same expression, which a debug build
  miscompiles (the bug report `28-swift-span-of-throwing-call-result-verifier-crash.md`): on the error's way out it releases the result that was never made. Bind the result first.

## swerf, and small items (2026-12-25)

iperf3 in Swift (`swerf/RESULTS.md`, `swerf/ARCHITECTURE.md`), and what the evening's survey had left.

Sockets:

- **Wake for a millisecond's worth of bytes, not for any** (`kqueue`'s `NOTE_LOWAT`, sized by the rate so far): each wake-up costs the receiver two calls and the sender an acknowledgement to handle. 1 ms rather than 300 µs gained up to 8%
  and cost nothing. The mark must stay under a quarter of a buffer of fixed size (`SO_RCVBUF` for datagrams), or it's never reached.
- **Receive into the same memory again and again** (one 64 KB piece named eight times in a `readv`) when the bytes aren't kept: it stays in the cache.
- **`kevent` doesn't hear of what's written to a named pipe while it waits**, nor does `poll`; both see what's there when they begin, and neither ever that its last writer has gone. `select` does (`waitUntilReadable`). Anonymous pipes are fine. A test with a FIFO that hung found it.
- **Whatever blocks without a descriptor to wait for** (`getaddrinfo`, `open` of a FIFO nobody reads) goes on a thread that's left behind when a signal comes, or the program can't be ended politely.
- **Per-process CPU isn't the machine's**: loopback's receiving work is done on a kernel thread that neither end's numbers have. Compare builds with whole-machine counts too before calling something cheaper.
- **A loopback benchmark's sender closes its connection**: a run needs a new one, and a time limit that isn't the test's own, or the next run waits for ever.
- **Copy a reference tool's order of checks, not only its checks**: iperf3 and `ping` tell of the first wrong option as they reach it. A pass over the arguments before swift-argument-parser does that (`swerf`'s `Arguments`).

JSON:

- **Classify 16 bytes a step** (`cmeq`, `cmhi`, `shrn` to a 64-bit mask) for strings and whitespace; what's between needs no SIMD.
- `Array(unsafeUninitializedCapacity:)` allocated through unspecialized generic code in an inlinable client; `reserveCapacity` and `append` specialized. A nested function in an `@inline(__always)` initializer stayed a call.

Small items:

- **`mktime` with `tm_isdst = -1` has no rule for an hour that comes twice**: it depends on the zone's history. `LocalTimeConverter` takes the first; and being ours, it costs 4,114 instructions instead of 31,568, and nothing when the next date is in the
  same stretch between two changes.
- **x86 call filters look for one byte in a hundred**: `ByteMatches.firstIndex` over 16-byte steps instead of a byte loop took BCJ from 14.5 to 2.4 instructions a byte; asking for the first index straight away, not `any` and then a bitmask, was
  18–26% of that. A search that isn't inlined and takes a `withUnsafeBytes` closure stays a call.
- `let x = optional ?? …` on a structure with arrays costs a retain for each.
- **A symbolic link whose data fails its check must not be made**: its target is the data.
- A test that parks as many lanes as it has workers hangs on a machine with fewer cores than the one it was written on (`jitteredWithWorkersParked`). Fixtures with local dates need their zone (`TZ=America/New_York` for NativeMacEncodings).

## swing: ping in Swift (2026-12-25)

macOS' ping (`swing/RESULTS.md`, `swing/ARCHITECTURE.md`).

- **Build the reference's own function and give both a file of made-up inputs.** ping's `pr_pack`, compiled from Apple's source with a small `main`, and swing's printed the same 40,000 packets (half of them noise, cut, or with random IP options). That found
  a route's address one byte beyond the header, and microseconds that wrap as C's do, neither of which any command line had shown. What still differs is then a list with reasons, not a guess.
- **Published source isn't the installed program**: `ping.c` 741.100.2 has IPsec and lacks a check that the program makes. Run the program to know.
- **Compare two runs of the reference first**: ping's `-t 1` sends a second packet in one run of six (its alarm and its timer come together).
- **A mask that hides times can hide too much or change the line it's on**: the first comparison had 40 "differences", all from the order of two substitutions.
- **`getprogname()` is the file's name, not `argv[0]`**, so a test can't rename a program by its arguments.
- **What a peer says must not choose how long to wait, or index memory**: ping waits for twice a round trip that it reads from the answer; swing's first version crashed on an answer to a sweep that was longer than anything it had sent. Remember what was
  sent, and clamp by what there is.
- **An empty signal handler, not `SIG_IGN`, where a blocked `write` has to end**, and every loop that retries `EINTR` must look at the signals before it goes on: a full stderr pipe otherwise makes Control-C do nothing. (`EventQueue.watchSignal(_:interruptsCalls:)`.)
- **`select` takes descriptors under 1,024 only**, and a program can be started with more than that open.
- UDP over loopback isn't there yet when `send` returns: a test waits for it.
- **swift-argument-parser is more than half of a small tool's launch**: 24 of 42 M instructions, Foundation included (ping: 10.7 M; an empty Swift program: 10.3 M).
- SwiftFormat can break a file that a filtered build doesn't compile: build everything after the last formatting, as the rules say.

## The review's fixes (2026-12-25)

What a review of the week's network and JSON code found, and fixing it.

Sockets:

- **One stream that never blocks starves the others** if `kevent` is only asked once all are blocked: `-P 4` gave one stream 19 MB and the rest 5,000. Ask in every round, without waiting; it costs nothing measurable. The total had looked right: print each
  stream's share.
- **A number from a packet goes into no sum before it's bounded**: two datagrams numbered 2^63 − 1 ended the server.
- **`poll` calls a named pipe writable when a write to it would still block** (92 bytes free, 100 to write). `O_NONBLOCK` belongs to everybody who has the file open, so a blocked `write` is interrupted instead: a timer with an empty handler and no `SA_RESTART`.
- **An interrupted `write` that had written something returns a short count, not `EINTR`**: a loop that only looks at signals after `EINTR` misses them.
- **A connection that was reset before `accept` refuses `setsockopt`** (`EINVAL`), `SO_NOSIGPIPE` too: set it on the listener, whose sockets inherit it.
- **`setsockopt` given an `Int` passes 8 bytes**, which some options refuse and nobody notices: `SocketOptions.set` takes an `Int32`.
- **Shutting a stream down early makes iperf3's client spin** until it's killed: leave it open.
- Set what workers share before the first of them starts.
- **A buffer that grows on demand makes an allocation gate depend on the scheduler** (22 or 26). Where its largest size is small, start with it.

Numbers and text:

- **`Double(_: String)` isn't safe for a peer's text** (Swift 6.4.4): it stops the process at some valid numbers, halves some near 2^-1021, misrounds ties followed by many zeros, and refuses about 16,384 characters and more. macOS' `strtod` stops too, rarer. BytesJSON
  has its own exact reader. (No bug report written yet.)
- Test rounding with expected values that are exact by construction (what's halfway between two doubles), not with another function that has its own faults.
- **Importing a module for one function links its other types' conformances**: swurl launched 0.3 M instructions slower for BytesJSON's string escaping, which is in Bytes now.
- Subscripting another value's `InlineArray` in a loop copied all of it each time; a span doesn't.

Secrets:

- **Clear the stack before an `await`, not at the stream's end**: the next stretch may run on another thread, and the first one's stack keeps the keys.
- `InlineArray(initializingWith:)` with `secureZero` as the initializer clears once; an array of zeros cleared afterwards is written twice.

Measuring:

- `/usr/bin/time -l gtimeout …` counts `gtimeout`'s instructions, not the program's.
- An estimate isn't a result: clearing 7z's stack less often was to save 20% for many small files, and saves 4%.

## 7z against 7-Zip on everything it writes (2026-12-25; `Native7z/RESULTS.md`, `BytesCompression/RESULTS.md`)

- **Time what a tool writes by default, not only each coder.** Every coder alone was level or faster; 7-Zip's default for a large folder of programs (a filter over LZMA2 blocks) took
  5 to 6 times 7-Zip's time, because folders were split only when they had one coder. `Native7z/compare` now has every coder plain, encrypted, behind filters, and in blocks.
- **CBC decryption is random access** (a block needs only the ciphertext before it), so a cipher before a compressor is no reason to decode on one core.
- **A filter with memory can start anywhere it provably has none.** Aligned ones start at their unit; x86's BCJ after 4 bytes without E8 or E9, Thumb's after a halfword that can't begin a
  pair, RISC-V's after three. The bytes before that place in a block belong to the run before, which carries them. Test it as a property: any such cut, any bytes, the same output.
- **Delta and BCJ2 can't**, so what's before them is decoded side by side and they read it in order. Workers of their own, a pool of their own, and folders taken in order keep that free
  of deadlocks: nobody who holds what another waits for waits for something later.
- **CPU that adds up and a wall time that doesn't means something runs alone.** Print when each item starts: planning took 45 ms of 155 (the first bytes of each block, whose decoders
  decode 256 KiB to 2 MiB at the least). `Decompressor.decompressStart` decodes only those.
- **A chain of dependent instructions is the whole cost of a range decoder.** Look for what waits on its end without needing it: a literal's context is known three bits into the byte.
  LLVM merges a comparison and a subtraction it finds equal, which puts one on the chain; an empty `asm` (`optimizerBarrier`) keeps them apart.
- **`time -l` has 10 ms steps**: programs of 50 ms need a clock around them (`Tools/compare-runs` has one now).
- `span ?? other` doesn't compile with a span in the autoclosure, nor `map` over one's bytes: a loop does. A class's stored `RawStorage` must be bound to a local before its `bytes(_:)`
  can be kept.
- **What reads in order is the ceiling on a big machine.** Delta a byte at a time was 0.7 GB/s, invisible with one core and nearly the whole time with ten. Time the in-order part alone (behind Copy), not only the total.
- **Size units by what the cores do together and by the slowest of them**, not by their count: `SystemResources.decodingUnit(of:decoders:)`. A last unit on an efficiency core takes two and a half times as long.
- **A test may need more cores than the machine has.** `concurrentPerform` runs at most one iteration a core: a gate waiting for 11 parked workers hung forever on 10 cores (it had only run on 32). Take the count from `Machine.cores`.
- **A pool that a reader holds parts of needs room for the most it can hold plus the next reservation.** Count with the shortest pieces, not the usual ones: a run's last chunk can be one byte. The hang needed uneven blocks and one or two decoders.
- **A failure found in a larger unit must be narrowed before it's reported**: a damaged 2 MiB chunk made intact files "corrupt". Decode again in one piece where something failed; good archives pay nothing.
- One-minute limits fail on a slower machine's full run: async tests take `.ownThreads(timeLimit: .minutes(5))`, and a debug sweep leaves out what has its own test.
- `find -exec … {} + -exec … {} +` runs the last one first on macOS.

## The fastest JSON (2026-12-25; `JSONComparison/RESULTS.md`)

Speed:

- **A grammar can be checked by masks alone, all tokens of 64 bytes at once.** simdjson finds tokens and then branches on each one. Following runs by an addition (`RunScan`: digits to their end, blanks to the next token) and comparing what's there with
  what may be there has no branch for a token, so numbers and short strings, which mispredict most, cost the same as anything else. That is the difference between 1.4 and 3 GB/s.
- **More than about ten masks of a block: transpose it into bit planes** (`InterleavedByteBlock.bitPlanes`) and make each class by logic on 64-bit words. LLVM pushes the operations back through the `uzp`s and ends lane by lane, unless an
  `optimizerBarrier` on the vectors stands *before* the `uzp`s.
- **`replacing(with:where:)` and array-literal vectors are made lane by lane** (Swift 6.4.4): masks with `&` and `~`, and `Byte16` literals. That was a third of the time of making values.
- **`Array(unsafeUninitializedCapacity:)` looks up metadata and asks `malloc` for the size each time**: `Array(exactCount:element:)` allocates as a literal does.
- **A harness can keep generic code from being specialized.** Types handed over as `any P.Type` made swift-serialization's generated code run through witness tables, at half to a third of its speed. Name the concrete type where it's decoded, as a program would.
- Measure every use, not the one that looks best: finding values was level with simdjson, reading them all afterwards (`walk`) 30% behind, since simdjson converts while it parses.

Wrong answers that the usual texts never showed:

- **A number that is 0 modulo 2^64 isn't 0**: 60 and more zeros after a digit wrap to it. Test the digits for zero, not the product.
- **Smart shifts change direction for a negative count**: `~0 << (offset - block)` lost backslashes late in a block. Clamp the count, or use masking shifts.
- **A small string made from raw bits must be valid UTF-8**, also in a mode that repairs text: repair all of it first, then make strings.
- **Reading a whole number by way of a `Double` changes it past 2^53** (`123456789012345678.0`), and rounding to `Double` and then to `Float` can round twice, for subnormal floats at other bits than for the rest.
- **`-0` is a double of its own** even where integers have a fast path.
- Compare with a second implementation by behaviour, errors and their paths included, and list what differs with the reason. JSONDecoder (macOS 27.3) accepts `[1,]`, refuses `0e5` as a `Double`, and reads `1e-400` as the integer 0.
- `"\r\n"` is one `Character`: replacing `"\n"` in a test's `String` leaves it. Work on bytes.

Time that grows with the square of the text, which every test and benchmark missed and a review found in six places:

- **A shortcut that's right for usual texts needs a budget.** Looking for a member from the last one found is fastest in order, and one name written twice turned it into a search from the start for each. Count what searches pass; past the size of
  the text, make a table. Usual texts never get there, and the worst ones take no longer than a table for everything would.
- **What's only "for errors" is called for every element** by a type that tries one thing and then another, or by a library that asks for the path before it reads. The same budget, then a table of parents.
- **Look for `count` that walks, `removeSubrange` at the front, and a copy of everything for a part of it** (3,000 kept decoders had 921 MB). `append` moves what's left only once it's the smaller half.
- **A stream's error that stays makes a loop that skips bad values endless.** Each error once, then the end.
- Test it with 50,000 elements and a time limit: linear is well under a second, square is minutes.

Swift:

- A `~Escapable` view of two of a structure's own parts (a buffer and a reader) needs the span detached with `_overrideLifetime(_:copying: ())` first; the method's `@_lifetime(&self)` then says what's true. Find places first, and make the view last.
- A view can't depend on a variable that a closure captures: pass it `inout` to a function.
- `Decodable`'s cost is the runtime's: generic metadata, existentials, `Array.init(from:)` that nobody specializes. Asking for `[Double]`, `[String]`, and `[Int]` by type before calling `init(from:)` avoids the worst of it.

## Typed JSON and writing it, past direct-json and glaze (2026-12-26; `JSONComparison/RESULTS.md`)

What made it fast:

- **To read everything, read once.** An index of the text first is the fastest way to check it or to read a little of it; for whole types, values, and visitors one pass that converts as it goes won everywhere (`JSONScanner`).
- **Names are told apart by a perfect hash the macro finds**: one multiplication of the first bytes and the length, a `switch` on a few bits, one comparison. Trying members in the order they're declared is as fast on texts in that order, and
  that's what every public benchmark has: with members shuffled (`TestData/json-varied`) it falls behind. The branch predictor learns a text that's repeated, so measure with varied ones too.
- **Go past a value with the validator, not the reader**: 64 bytes a step by masks (`JSONIndexer.containerEnd`), errors after the value's end masked away.
- **Escapes by masks too**: checking and writing them 64 bytes at a time, not a branch for each, took texts full of them to a half or a third of the time. The same for `true`, `false`, and `null` was slower: the masks no longer fit in registers.
- **The writer's place lives in a register**, given to each function and given back; room is made by constants, once for a member's name, value, and comma.
- **A stack for a builder starts in the caller's temporary memory** (1 KB): small texts then allocate only what they return.

What the compiler does:

- LLVM turns a selection into a branch, or into lane-by-lane work, when it thinks it sees through the condition: `optimizerBarrier` on the *condition* stops it.
- `copy value` of a structure with a span, and iterating over a span, bring retains; a structure of up to four words is passed in registers, a larger one isn't.
- `@export(implementation)` bodies that change don't rebuild their clients in an incremental build: touch the clients (tests, benchmarks), or old code is what's tested.
- `x &* m &>> n` is `x &* (m &>> n)`. This came up in a macro and in the code it has to agree with, which hid it from the test that compared the two.

Measuring:

- **A solo run reads higher than an interleaved one** (3.08 against 2.36 GB/s for the same code): the predictor and the caches hold only this parser's work. Compare only what took turns.
- **Name what a competitor checks.** glaze by default accepts invalid UTF-8 and sonic-rs' and serde_json's way to "validate" isn't the whole grammar: a differential over 1,430 damaged texts shows it in a minute.

What the review found, after every test had passed:

- **Room made for "the next byte" has to be made again by whatever ends with one.** Each array's `]` used the comma's room, so many arrays closing together wrote past the memory. Say in one place what's true after every value (`roomAfter`), and test
  with every capacity.
- **`reserveCapacity(max(count * 2, …))` before every append reallocates every time**, since `count * 2` grows with each: only when there isn't room. An array of `Int` hid it (`realloc` in place); one of strings or records showed it.
- **A failure kept beside copies of a cursor needs a rule for the copies that are dropped.** Here: success counts, and a cursor that can still go on replaces what's noted. Whatever else the copies share (the depth) leaks, so offer the
  look-ahead that puts it back.
- **A macro pastes expressions: parenthesize them** (`?? (default)`), or their operators bind to yours.
- **A large tuple is expensive to compile.** Region isolation asks whether it's `Sendable` at every use, and each time asks all of its elements: 300 members took 248 s, the same in a nested struct 37 s. (`sample` on `swift-frontend` found
  it in a minute, after two wrong guesses.) For up to about 48 the tuple makes better code: the struct cost 7% of reading speed.

## The survey's bugs and quick wins (2026-12-26)

- **Where a text is wrong is one byte: the first with which it can't be right any more.** With that as the rule there's an oracle for it that isn't the reader: cut the text there and some ending makes it valid, one byte later none does.
  A reader has to look at a byte before it goes past it, or its place is one too far.
- **Recursion over input is a stack limit that nobody wrote down.** The byte-by-byte JSON reader needed 1.1 MB for 1,000 arrays in a debug build, on threads that have 512 KB. It was only reached when such a text was wrong too, so no test had. With a stack of its own it also knows the way to
  the error for nothing.
- **A path noted by a fast reader stops where that reader gives up**: in half of 400,000 damaged texts it was shorter than the way to the error. Take reason, place, and path from the same reader.
- **SwiftPM adds up the traits that anyone in the graph asks for, built or not.** A package that depends on another only for its benchmark program turns that one's default traits on for all of its clients, and `traits: []` in the client does nothing. And
  SwiftPM checks `traits:` against the version that's checked out, before it updates to the one that has them.
- **An `Encoder` of one's own costs launch time**: 157 more symbols to bind and 2.4 M instructions, used or not. A mapping by hand costs neither.
- **A write to a descriptor that somebody else set not to block isn't an error, it's a wait**: `O_NONBLOCK` belongs to the open file, which a parent or a sibling may share. Without waiting swing lost the end of its output and said 0. To see in a test that a program *is* waiting, ask it something
  it answers on another channel until the answer stands still.
- **bash's `IFS=$'\t' read` merges empty fields**, since a tab is white space: every later field moves one to the left, silently. Print `-` for nothing.
- **A tool that reads results through another tool's report pays for that tool** (83 s, for its build): `bench-table` reads the files itself in 0.13 s. What made that safe was comparing all 1,090 saved baselines with the old output, and a test found the one difference.

## `@DirectParsing`, written again (2026-12-26; `NativeArchives/ARCHITECTURE.md`, "The argument-parser branch")

- **Read the instruction counter inside the process to see where a launch goes** (`proc_pid_rusage`, `ri_instructions`, printed at points through the
  code): a launch is over before a sampler has seen anything, and 1 M of 50 M shows. It counts the first touch of code and of types too, so what a
  step costs changes with what ran before it: move the points, and compare whole launches (fewest of 15) before believing a saving.
- **What's described for people is made for nobody most of the time.** Default values, possible values, and completions were turned into text for
  every option of every launch. As closures they cost nothing until help asks.
- **`Character` is dear where every byte is a character.** Escaping, wrapping, and indenting ASCII text by bytes took a completion script from 128 M
  instructions to 78 M. The way by characters stays for the rest, and is the test's oracle: the same text with one letter that isn't ASCII has to give
  the same result.
- **An optimization that must change nothing is tested by declaring everything twice**, with and without it, and sending both the same made-up command
  lines; and by every option of the real programs, old build against new, output and exit status (4,400 lines in under a minute).
- **Look at whether a comparison compared anything**: three of the four tools don't have the hidden help dump the script took the options from, and "0
  differ" of 13 lines looks as good as of 1,888. A failed build looks good too: the tests ran the build before it.

## Waiting for small responses, remembered chains, and tests on another Mac (2026-12-26)

- **A deadline that's looked at after the work it was for has always passed.** The wait for a batch ended full, using the batch took longer than the wait may last, and the same turn of the loop then counted it as expired: batching backed off on a busy
  machine, where it was needed most. Every test passed and the gate was met; counters of real and false expiries showed it.
- **Before explaining a difference, compare the old program with a copy of itself.** 7% more wall time at 1 ms of delay had two rounds of explanation and a back-off written for it; 31 runs in turn with a control showed 244.6, 246.3, 245.3 ms.
- **A cache's test has to show that it's used**, not only that its answers are right: with the lookup taken out everything passed. Put something in it that no check would accept, and see it accepted.
- **Fixtures that agree with each other hide what isn't looked at**: every issuer in the certificates' fixtures had the same dates, so leaving the root's out of an interval would have shown nowhere. Give each part another value.
- **To show that a rewrite changes nothing, compare the machine code function by function**, relocations and addresses aside: 5,907 functions the same and 29 to read took three minutes to build and one to compare; timing 253 changed places couldn't have
  said it at all.
- **Files made by a program macOS tracks carry `com.apple.provenance`**, which can't be removed, and every process it starts passes it on: `tar` then writes `._` entries, and `xar` and bsdtar can't extract some of their own archives. Tests that run them say `COPYFILE_DISABLE=1`
  (`ExternalTool.withoutMacMetadata`) and don't expect a tree without attributes.
- **MacBinary holds local time**: fixtures made in one time zone fail in another. Make them with `TZ=UTC`, and convert what's expected to the zone the test runs in.
- **What a record was also used for goes when the record does.** Files whose attributes their writers set need no record for the pass after them; attributes given later by path had taken from that record whether the file was made, and landed on the user's own file. Before
  leaving a record out, look for everyone who reads it.
- **Test every kind of entry over something that's already there**, not one kind: the test for a kept file, given a link, a copy, a FIFO, and a path no entry has, never ended: `open` on a FIFO waits for a writer (`O_NONBLOCK` for any path that an archive chose).
- **The same sources built in two folders made programs 1–4% apart** in instructions. Compare programs built, or copied, into one folder.
- **After breaking code on purpose, build again once it's restored**: `--skip-build` ran the broken program and failed 28 times.

## swift-syntax, built once (2026-12-27; `Tools/swift-syntax-prebuilt`)

- **A missing prebuilt is silent.** SwiftPM asks swift.org for one named after the exact compiler and SDK (`swiftlang-6.4.4.3.6-macosx27.3`), gets
  a 404, leaves an empty directory in `.build/prebuilts`, never asks again, and compiles swift-syntax: half of a clean release build here. `swift build -v`
  says so at the `info:` level; an empty `.build/prebuilts/swift-syntax/VERSION` says it too.
- **The hidden options are supported ones**: `--experimental-prebuilts-download-url` (a `file:` URL works) and `--experimental-prebuilts-root-cert`; in
  Xcode the defaults `IDEPackagePrebuiltsDownloadURL` and `IDEPackagePrebuiltsRootCert`, which xcodebuild also takes as `-KEY=VALUE`.
- **A global xcconfig wasn't the answer** (`XCODE_XCCONFIG_FILE`, or the default `OverridingXCConfigPath`; `$(SETTING_OF_$(PROJECT_NAME:c99extidentifier):default=$(inherited))`
  picks out one package's targets): swift-syntax at `-O` by whole modules took Unwrap's clean build from 66 to 214 s, file by file to 75 s, and
  either way an app-only rebuild won 1 s.
- **The first build after resolving doesn't use the prebuilt**, the next ones do. Measuring only the first said it did nothing.
- **SwiftPM uses it only if every host-only target can**: one macro test target that also uses the package's library turns it off for the whole
  graph (Bytes).

## Dependencies nothing needs (2026-12-27)

- **What any product reaches, every client resolves**, whichever products it uses: swift-crypto given to Bytes' TLS test helpers (behind the product
  `BytesQUICTestSupport`, and only on Linux) put swift-crypto and swift-asn1 into 13 other packages' `Package.resolved`. Dependencies of test targets
  and of targets without a product stay private. After a change to a manifest, look for other packages' lock files in `git status`; a resolve
  doesn't take the needless pins out again.
- **A shared helper target decides what its small users build**: `ArchiveCommandLine` named `NativeArchives` without importing it, so `nunzip`, which
  needs ZIP alone, compiled all nine formats. Declare what the sources import; what's only linked, run, or a macro's plugin gets a comment.
- **Benchmarks are a package of their own** (`PKG/Benchmarks`, every package's since today): a benchmark target in a package makes its tests, and its
  clients' resolutions, carry package-benchmark and its eight dependencies. The sources can stay where they are: the plugin asks only that a target's
  folder is in one named `Benchmarks`. The rest of the move:
  - `package` access ends at the package, and SwiftPM's own `-package-name` comes after any `unsafeFlags`, so it can't be borrowed. A whole fixture moved into a target of the
    package, with only its entry points `public`, keeps what a client shouldn't have (record numbers set back, handshakes from a seed) out of the API.
  - A trait that only the benchmarks turn on (`SyscallCounting`) goes with them: their package passes it straight to Disk, and seven manifests lost it.
  - A new package without a lock file resolves the newest versions, and package-benchmark's newest didn't compile a suite here. Start it from a copy of the
    package's `Package.resolved`; the next resolve takes out what it doesn't need and keeps the versions.
- **package-benchmark 1.47 (from 1.40) runs `setup:` as a `@Sendable` closure**, so what a setup shares with its body has to be `Sendable`. Where a suite
  registers through one function, rebind the closures there (`nonisolated(unsafe) let run = run`: a benchmark's setup and body run in turn), rather than mark every call site.
  Its `.cycles` comes from the same `proc_pid_rusage` as `.instructions`, so a row that has one has the other for nothing.
- **A reference tool's default is part of a fixture: state it.** lz4 1.12 writes 256 KB linked blocks (`-B5 -BD`) where 1.11 wrote 4 MB independent ones (`-B7 -BI`): 80 failures in the suite that decodes blocks in parallel, none of
  them ours. The tests and benchmarks pass `-B7 -BI` now, before any option of their own, and the new default is a case. What it means for users: linked blocks decode in order, so an `.lz4` made with the new
  default has nothing for `ParallelStreamSource` to split, and decodes on one core.
- What it saves, measured the day after on the M1 Max (a clean `swift build --build-tests`, the prebuilt swift-syntax in both): NativeLha 64 s with 9 packages checked out -> 47 s with 2, MQTT 22 s with 9 -> 12 s with 1. HTTPBytes, whose benchmarks were a package of their own already, 44 and 43 s.

## Every package's tests on Linux (2026-12-27; numbers in `Tools/README.md`, "Linux")

- **glibc keeps large blocks that other threads freed**: its `mmap` threshold rises to the size of the largest block freed (up to 32 MB), and from then on such buffers
  come from arenas that aren't trimmed. After 256 buffers of 1 MB were freed 175 MB stayed; with pages of their own from 256 KB up, as on macOS, 2 MB.
  `mremap` also grows them without copying: 1.5 ms to 8 MB instead of 14.2.
- **A test of memory given back needs enough buffers to fail without the fix**: with a few, glibc gave them back by itself, and the new test passed with the old code. 128
  buffers in three rounds don't. Run it once against the code before.
- **Foundation on Linux reads its own time zone data**, and before 1970 it differs from the system's (São Paulo 1965, Dublin 1925; `date` on both systems agrees with ours): it's
  no reference there.
- **`#if` around a file's platform half isn't enough when a manifest names it**: a target that can't build stops `swift test` for the package. The manifest's `#if os(Linux)`
  at the end takes out such targets, and products whose dependencies (swift-crypto as the reference) clients would resolve.

## HTTP past the fastest libraries (2026-12-27; `HTTPBytes/RESULTS.md`, `HTTPComparison/RESULTS.md`)

- **A chain of dependent instructions costs its latency, a branch that's guessed right costs nothing.** Chunk sizes took 24 cycles a chunk computed without
  branches (load, classify, shift, combine, then the next line's address) and 7 with a branch on the number of digits: the address is guessed, and the digits are
  read meanwhile. Branch-free is for what can't be predicted.
- **Remembering the last value breaks the same chain**: compare the next size line with the last one, and go on as if it's equal.
- **A variable passed `inout` anywhere lives in memory everywhere**: its store has to be forwarded to the next load (4 to 5 cycles a round). Give the slow path a
  variable of its own and copy.
- **Split a hot entry point by an inlinable choice, not by a call**: `next` inlinable, asking `takeData` and else calling an out-of-line `nextEvent`, made HTTP/3
  frames 40% cheaper. The same split made HTTP/2's exchanges dearer, where most calls go the long way. Measure both kinds of caller.
- **`_fastPath` moves spills**: it says which side may have the registers. Worth trying where a rare call's saves show in the hot path.
- **Do the usual thing first, whole**: a header read as one word and compared with the usual kind's bits replaces six tests that all say yes.
- **A comparison needs the job each library is really given.** "HTTPBytes encodes from its store" was first in every table and "from text" was last: the store had to be made. A way to encode from text without it was the missing API.
- **A noncopyable type in a public generic container needs its metadata**: `UniqueArray<Stream>` with a private `Stream` fails to link or crashes the compiler in other modules: `package` or internal.
- **Two implementations of one rule are each other's test**: every QPACK round trip now also writes each section field by field and wants the same bytes.
- **Measure from a snapshot while others edit** (`rsync` of the packages, the unfinished one as committed): builds that fail in someone else's file cost more
  time than the copy.

## One session for many tasks, and QUIC in bursts (2026-12-27; `swurl/ARCHITECTURE.md`, "WebSockets and WebTransport", `WebTransportComparison/RESULTS.md`)

- **An event that comes once has to be waited for by a count, not by a condition.** "Is there room? No: sleep until writable" hangs when another task has used up the event in between, and so does looking again before sleeping. Whoever tries in vain takes a counter of all
  events with the lock, and only sleeps if it's the same (an eventcount). Tests with one task never showed it; 100 tasks did in seconds.
- **A contended lock is made cheaper by visiting it less.** Spinning for it made it worse (36 → 47 µs of CPU a stream), and moving the system calls out of it gained nothing; fewer visits for each operation did (38 → 31 µs). Whoever can't have it leaves word for who has it.
- **The thread that sees an event should do the work**, if the lock is free: waking a task to do it costs a hop (22 → 17 µs a trip).
- **An acknowledged packet is a bad reason to send one.** With a full congestion window each acknowledgement opened it by a packet or two, and with a pacer each packet had a timer: 39,561 system calls for 64 MB. Waiting for an eighth of the window (8 datagrams at most), and pacing by
  half a millisecond's worth, took uploads from 5.4 to 2.2 µs of CPU a KB, and on 100 streams from 10.9 to 5.7. The first of the two alone did nothing for the async client: count who sends the small packets, and why, before the second guess.
- **macOS**: ~~datagrams get to an unconnected loopback socket about ten times slower than to a connected one; `connect` of a UDP socket costs 32 µs back to back, and 345 µs when calls are far apart~~ (a kernel full of stale UDP records: "A socket for the next connection", below. On a clean one 1.5 times slower, and 4 to 13 µs).
- **A look before the lock has to be repeated with it.** `while isDue, !isDriving, lockIfFree()`: between the look and the lock the session's task had been called to take over, and the turn that came late took back the call. The session was deaf for good. No test
  met it; two pauses of up to 1 ms, put in at the two places, met it within minutes (three of four runs; with the second look none of four, 130 such meetings caught). To test a hand-over, put pauses where a thread may be taken off its core.
- **What a call causes itself, no socket tells of.** A stream stopped, reset, or ended by one task while another waited on it; room that a reset gave back to the others; a violation that one reader found: nobody was woken, and a turn every 25 ms hid the last. One place asks after
  every call whether there's news (letting go of the lock), rather than each call remembering to.
- **Who's told that there's room needs room worth being told of**, on every path that tells: the connection's buffer had a threshold, but a stream's own acknowledgements told its writer past it, 38,192 times for 40 MB, a packet's room each (now 561).
- **What the window holds back may be what opens it.** A lost Finished waited for room in a window full of data that the server couldn't read without it: 40 seconds, then the idle timeout. Handshake data doesn't wait for the window.
- **A test server that's kinder than the rules hides defects.** Ours acknowledged data from before the client's Finished, and didn't count a reset's bytes: both hid findings. The best of the review is kept as a test: whole connections at random (`SendingSimulationTests`), whose counts are
  counted again after every step.
- **A failure of one direction isn't the end of the other.** A send that failed ended the whole WebSocket, and with it messages that had come already, and the server's reason for closing. The same mistake was made in three places that day (a session's datagrams, a refused socket's last
  datagrams, a stream's last bytes). The end is told once there's nothing left to read, and only by who reads.
- **Somebody has to answer when nobody receives.** TCP's kernel acknowledges for a busy program; QUIC in the process does it only if it's called. The task that had its message was away, and the server heard nothing for 15 s.
- **`shutdown` of a UDP socket isn't an error for who reads it**: `recvmsg_x` returns 0, at once and for ever, and `poll` says readable. 0 datagrams without an error is the end (a connect that was cancelled used a core for 30 s).
- **Never undo a fix in the tree to see its test fail while anything else uses the tree**: two such scripts at once put one file's text into another. In a copy, with a lock (`mkdir`), one at a time.
- **Another field, or a second caller, can turn an inlined function into calls**: one more field in `encodeRequest` made 24 calls of `byteCount`. LLVM merges closures alike into one function with a parameter: 10 instructions a frame. The gates on machine code found both; the tests can't.
- **Swift 6.4.4, noncopyable types**: an initializer can't throw once every property is set (write a static function); `#expect` takes no noncopyable value and no `inout` call; a method reference on a noncopyable value crashes the compiler (write a closure); so does changing `UniqueBox.value`
  through an optional.
- **A script that measures must stop if the build failed.** Twice an "improvement" was the old program's noise.

## WebSocket's frames and masks (2026-12-27; `HTTPBytes/RESULTS.md`, `Bytes/Benchmarks/RESULTS.md`)

- **One stored property of a type that isn't frozen makes the whole layout a run-time matter.** A `ContinuousClock.Instant?` in `WebSocketConnection` put a call of its
  metadata accessor into every function that touches the connection, `send` and `next` among them. All tests passed; the codegen gate that forbids `etadata` failed.
  Store what's frozen: a `Duration` since `ContinuousClock().systemEpoch`.
- **A fast path has no call but tail positions, and asks its callee's own questions.** `send` for a short message has one path without a call: no registers saved, 110
  instructions → 85. It works because the test for room is the same expression that the inlined append makes, so that one falls away with its slow call. The same tests
  merged into one sign bit, to save branches, no longer implied it: the call came back, and 12 to 14 instructions with it.
- **Compact a queue only once as much was taken out as remains.** "Compact if what's free would do" moves a long queue for every frame when its reader is slow: quadratic. The
  price is a queue of up to four times the most that waited.
- **Aligning stores pays for long payloads** that begin anywhere (after a header): unmasking in place, −37% time at 16 KB and −27% at 1 MB. At 1 KB the kernel alone said
  −24%, whole frames 1 to 3% one way and 2% the other: choose a threshold in the work it serves. The last block is loaded just before the end, not first of all: far ahead of the
  loop it cost more than it saved.
- **Write a number down from its measurement, not from memory.** This section first said −12% at 16 KB; nothing had measured that.
- **Two rows of the same code, before a row is explained.** A 1 MB copy took 15 to 20 µs with the same `memmove` and the same instructions, by where the allocation lay. A
  row that repeats another on a second object shows how much of a difference is that.
- **Unmasking in place is its own inverse**: a harness that runs its work twice on one buffer gives masked text the second time. Use a key that keeps text ASCII, or fresh copies.

## What a connection costs in memory, and hangs under load (2026-12-27; `swurl/RESULTS.md`, "what a connection costs in memory", `Writeups/Network-Survey-2026-12-27.md`)

- **Memory is what's touched, by the page.** A connection with TLS had 400 KB of buffers and cost 80 KB: each of its buffers one page of 16 KB, however little was in it. What
  counts is how many separate buffers a small message passes through, not how large they are. Headers laid out behind the slots of a datagram batch cost a page more
  than the same headers in front of them.
- **Freed isn't returned.** `malloc` keeps the pages of what's freed, above all of large blocks: 300 clients that had each seen one message of 1 MB held 1 MB each for good, though every buffer was freed.
  `malloc_zone_pressure_relief` gave nothing back. Above 256 KB `ByteBuffer` now takes its pages from the system and returns them: 1,054 KB → 5. That costs 45 µs of page faults for each
  megabyte that's made anew, so what's made in a loop has to be kept instead.
- **Give back early, and the peak never comes.** Buffers freed five seconds after a handshake lowered nothing, since by then every connection had had its own. Freed at the
  handshake's end the next handshake has them: 49 KB → 17 for each of 300 idle ones. Look at both: the footprint, and `malloc_zone_statistics`' bytes in use.
- **Whoever may find a buffer without memory has to look inside the call that uses it.** `recv` into no room returns 0, which means the end; doubling a capacity of 0 gives 0. So the
  room is made in `open`, `seal`, and every receive, not by their callers.
- **News that's only told to who listens already is lost.** Cancelling closed a pipe that the connecting thread polls, but the thread made the pipe when it first polled: cancelled between its last
  look at the flag and that, it waited for ever. Whoever makes the signal late has to raise it at once if its time has passed.
- **A batch may end with something that didn't fit.** The last TLS record of a batch stayed in the sealer until something else was sent: each check said "nothing queued" and looked only at
  its own queue. Ask every layer that can hold bytes.
- **A test that hangs one time in eight is a finding.** Both of the above, and a lone last packet that nobody acknowledged, came from tests that "failed under load". Repeat the suite 40 times, eight at a time;
  have the side that waits say what it waits for, only after a few seconds (printing at once hid it).
- **An empty `~Copyable` value passed `inout` has no address of its own**: the thread sanitizer reported 17 "Swift access races" and a crash for one, all gone with a stored byte. Confirm a
  sanitizer's report about an empty type that way before looking for the race.
- **`UniqueArray` of `UniqueArray`s (Swift 6.4.4)**: changing an element of the inner one through the outer one's `mutate` accessor destroyed the inner one. Peers that must not move are in chunks behind raw pointers instead.
- **A timer that frees memory must not be armed by the look that finds nothing.** Resting QUIC connections gave their datagrams' memory back after 5 s; the next look for something to send took some, which set the timer again, in the past: a whole core for each
  silent connection. No test was silent for 5 s, and none has to be: set the resting time to 0 and check that a turn leaves nothing to come back for.
- **Buffers that come and go have indices that outlive them**: `DatagramBatch` kept "8..<8, empty" after its slots went from 8 to 2, and wrote the next datagram past the end. Whatever frees the memory resets every position in it.
- **"Has it bytes" isn't "does it owe bytes".** A message given to the handler stayed in its buffer, and the time limit for messages that aren't whole cut its sender off. Empty a buffer where its content has been given. Nor the reverse:
  a message whose first frame is empty, or brings a DEFLATE header without a symbol, leaves every buffer empty, and was never timed while it held a decoder lent for it. Whether a message is under way is the parser's to say (`isWithinMessage`).
- **A test that counts turns counts the scheduler.** Send a ping after what matters and wait for its pong: then the loop has read all of it. And what must grow should grow with the first arrival, not with a full batch: datagrams trickle in.
- **Lending costs instructions a turn, and no threshold saw it.** Peers in pieces that never move, with buffers lent for a turn, took 12 to 14% more instructions a message with 64 in flight than the array before them, and
  10% more a turn with TLS. The allocation and memory gates passed. What showed it was the old program against the new one, in turn, on a quiet machine. Look an element's place up once a turn (`WebSocketPeers.Place`) rather than index for each access,
  and leave what's lent with whoever had it last until another needs it: one peer that's heard again and again then gives and takes nothing.
- **An acknowledgement sent early sends everything else early too.** Acknowledging each finished stream at once made four to five times the `sendto` calls with 100 streams at a time (5,200 -> 28,000) and took a fifth of the rate: each send took along the few
  bytes that would have gone in one batch. Send only where something is owed, and judge a path short by its *least* round trip: with much on its way the smoothed one is long on loopback too.
- **Check which file a comparison runs.** `find -perm +111` picked `wt-ours-debuggable`, a signed copy from the morning, as the new program: the regression was gone, until the right one ran.
- **What a phase leaves is released at every way out of it, not only at its good end.** Handshakes that were closed, cut, or alerted kept their 8 KB, as only `.complete` and `.failed` gave it back; a test for each way out.
- **A limit shared by several loops needs a rule for whose turn it is**: with "whoever notices sheds", the loop with little lost its peers for another's. Now: only a loop with more than an nth of the budget, and one of them always has.
- **A package's own release build doesn't link what its clients need.** A client that stores a public noncopyable type destroys its internal parts itself, and asks for the metadata of an internal struct in a `UniqueArray`: undefined only when the client links (twice in
  a day: `WebSocketConnection.Splice`, `WebSocketPeers`). `@usableFromInline` on the type is enough. HTTPBytes' benchmarks store each such type now, which has the package's own check find it.
- **After breaking an `@inlinable` body, touch the test files**: an incremental build doesn't compile them again, and the old code passes the test. And side by side, `swift test` waits for the package's lock: run the bundle with `swiftpm-testing-helper` (`DYLD_FRAMEWORK_PATH` of the platform).

## What updating every package found (2026-12-27; Unwrap, swurl)

- **TCA26 from `4d478306`: a cancelled task can't `send`, `modify`, or `post`** (it throws `CancellationError`, where it threw only for a dismounted feature). An expansion that reported its own cancelling never did: its row stayed and quitting hung.
  What a cancelled task still has to say goes through `withTaskCancellationShield { try store.send(…) }` (macOS 27), and what it says is decided before: an archive that asked for its password as it was cancelled ends, rather than prompts.
  Its incrementing UUIDs are version 4's shape now (`00000000-0000-4000-8000-000000000001`).
- **A node that isn't shown is still a node.** The inspector's search went over every node of `ArchiveTree`, those of `._NAME` files merged into theirs included: three matches for one folder, shown at the archive's top. Whatever walks indices rather than
  `children(of:)` asks `isShown(_:)`, and again after entries have come (`TreeSearch.follow`): an AppleDouble file before its entry is shown until then. The tests' tars had no such members until this Mac's `tar` wrote them for `com.apple.provenance`.
- **A result kept beside its continuation outlives the hand-over.** `connectOnThread` left the session in its state for the thread to drop: scheduled late, the thread held the last reference, and a session let go of closed only then (1 in 15 beside 40 busy loops, never
  on a quiet Mac). A result is `consuming`, handed over, and the state says `over`. "The deinit sends it" is only true at the last reference: look for who else has one.
- **A flaky check that joins two claims with `&&` hides which failed**: split them first. Then repeat the bundle itself in 24 processes beside 24 busy loops: 350 runs in 45 s, where `swift test` waits for its lock.
- **Unwrap without a development certificate** (`security find-identity -v -p codesigning` says none): `mise run build CODE_SIGN_IDENTITY=-`; tests on Release also need `ENABLE_HARDENED_RUNTIME=NO`, as the hardened runtime loads no framework that's signed ad hoc.

## A comb for every NIST curve (2026-12-28)

`Bytes/Benchmarks/RESULTS-ecc.md` has the numbers.

- **A fixed base wants a table before it wants a faster multiplication.** P-384's key generation went from 514 K cycles to 68 K: the comb does a sixth of the ladder's products. The new field and inversion alone, which ECDH shows, are 39%.
- **Signed digits make a comb without special cases.** With every digit ±1 (k or n − k, made odd), no sum in the loop is ever zero or equal to what's added, so the plain mixed addition is enough: no masks, no doubling computed along. The argument needs all the
  digits' sum to stay below n: bits beyond the order's length are what breaks it, hence P-521's 520 digits and a top block with fewer teeth.
- **Read a table by whole vectors, under a mask LLVM can't see through.** Told that a mask is all ones or zero, LLVM turns the select into one `csel` a limb. `optimizerBarrier` on the mask keeps `cmeq` and `bit`. Where there's no barrier (the portable builds), or-ing
  the masked entries stays in vectors by itself: 17 to 23% fewer instructions there than the select's form. Count the portable builds too: a barrier does nothing in them.
- **A gate on one function found what the counts couldn't.** `nobranch` on the recoding failed for `b.hi`: a bounds check of a public index, harmless, but in the list that has to be empty to be worth reading. Moving the one variable index to the caller, where it's a
  constant, emptied it.
- **Write out loops over limbs that skip zeros.** The modulus' zero limbs, public, had become conditional branches in the inversion's column loop. Eight inlined calls with constant indices leave neither the loop nor the branches.
- **A prime with a sparse shape doesn't need Montgomery's form.** Six rounds of Montgomery's reduction each wait for the last; folding the high half twice (2³⁸⁴ ≡ 2¹²⁸ + 2⁹⁶ − 2³² + 1) has two long carry chains and one short one. The values are then plain: no conversion on the way in or out.
- **Halving the table can cost nothing.** P-256's comb went from 151 KB to 21 KB at the same time an operation: more doublings (three) against fewer entries scanned, and it fits the first-level cache.
- **A count of products decides before any code does.** Ed25519's and X25519's combs were left alone: 12 fewer additions are worth about 85 products, and the entries to scan for them cost as much.
- **Random tests don't reach the last rounds of divsteps.** 150,000 inputs needed 14 of 15 rounds, or 19 of 21. The proven bound sets the number, and a test pins it.

## What a second review of the network code found (2026-12-28; `Writeups/Network-Survey-2026-12-28.md`, `swurl/RESULTS.md`)

- **A resumed TLS connection asks nothing about the certificate.** What was found out about it is only as good as when it was found out: a revocation list that has come to name it, or a chain that has ended since, has to
  be asked about before a ticket is offered. A cache for a whole process makes such a gap larger, so look for it before sharing.
- **Whoever asks again must ask whether the body is still whole**, in every place: resends and redirects did, a 417 didn't, and sent the rest of standard input as if it were all of it, exit code 0. One function for all of them.
  The case that shows it needs input that isn't finished when the answer comes: a file, or little input, is out before.
- **Times that differ by less than 30% need rows run in turn** (`swurl/turns`): a "loss" of 40% at 100 MB over loopback, twice in the records, was drift. Each client's rows had run together.
- **Requests that leave all at once make client and server take turns.** 100 answers, then 100 requests: each side sleeps while the other works, at less CPU than a client that's faster by the clock. In groups of 25 both work at once.
  A client with fewer cycles and more wall time is waiting: count what the *server* does meanwhile.
- **Count what memory was ever filled, not what's announced nor what's unread.** Announced: anybody can use up a budget with a few bytes. Unread: a buffer lent to the next connection has its pages, and 14 bytes in it.
- **A window that's renewed once half is used only guarantees half**: a connection's has to be twice what all its streams may hold, or paused ones stop the rest for good.
- `onCancel` runs before the operation when the task is cancelled already: a cancel can come before what it cancels, so it's kept as state, not only sent as a message.
- **What URLSession does with TLS sessions** (macOS 27.3.1, over TCP): 1.2 resumes within one `URLSession`, every second connection; 1.3 never did, with four servers that resume for others. No two `URLSession`s share.
- `contextSwitches: 0` as a threshold measures what else the machine does.
- **A copy by size and time isn't a copy**: `rsync -a` passed over a changed file of the same size written in the same second. Between clones, `rsync -c`.
- **A test that replaces a port in an output replaces it anywhere**: "53182" stood in the middle of a hash, one run in many. Numbers are replaced as whole numbers.
- **A flag at the end of a record can cost more than the work it saves**: one `Bool` after the last `Int` took HTTP/2's stream from 64 bytes to 72, and finding a stream from a shift to a multiplication: +1.6% on every exchange. Beside the other flags it took no room. The threshold saw it; whole suites and `-Z` within 0.5% didn't.
- **A hang limit has to have room for the machine's worst day**: 18 connections in turn, each waiting for two round trips as they were measured, take 2 s alone and more than 10 beside two test suites.
- **Look at a measuring script's first row before the rest**: `tail -n +2` for a heading that wasn't there took away the program compared against, in every row.

## Whether benchmarks' cycles can be relied on (2026-12-28, Apple M1 Max, macOS 27.3.1, package-benchmark 1.47.0; `Tools/bench-spread`)

Ten rows of Bytes in four processes each, lightly loaded and beside eight busy processes, and in two on the efficiency cores; five rows with tasks lightly loaded only. How far the processes' medians were apart:

| Work | Instructions | Cycles | Time |
|---|---|---|---|
| One core, in the caches (CRC-32, Adler-32, SHA-256, ECDH, JSON, `Byte6`), lightly loaded | 0–1.3% | 0.1–1.5% | 0.8–4.6% |
| The same beside eight busy processes | 0–0.1% | 0–1.1% | 0.1–2.3%, and up to 3.4% slower as a whole |
| scrypt (32 MB at random) | 0–0.1% | 1.2–2.4%, 3% apart between the two loads | 2.3–4.7% |
| A copy of 4 MB through a stage, lightly loaded | 0% | 30% | 30% |
| Ten cores reading 512 MB | 0.1–0.4% | 11–50% | 16–45% |
| Tasks that hand work to each other, lightly loaded | 1–510% | 1–230% | 1–240% |
| Nothing else running (three processes): one core in the caches, scrypt | 0–0.1% | 0–1.5% | 0–4.0% |
| The same: ten cores reading 512 MB | 0% | 0.1% | 0.3% |
| The same: tasks | 0.6–50% | 0.9–70% | 0.8–54% |

- **Worth having**: medians of cycles on one core were within 0.3% of each other between a quiet and a busy machine. They compare versions from separate runs, where times need runs in turn.
- **They say what instructions don't**: SHA-256 of 1 MB is 1.66 M instructions and 1.36 M cycles, reading 4 MB by `Byte6` 2.10 M and 0.59 M: fewer instructions, more than twice the work.
- **Not for work that waits for memory or for others, unless nothing else runs**: there they're as unsteady as the time. Alone on the machine the ten cores repeated within 0.1%; tasks never did. On an efficiency core the same instructions take 1.1 to 2.6 times the cycles.
- **Not a gate**: they belong to one kind of core, and how far a rebuild alone moves them (code lands elsewhere) wasn't measured.
- **What prints them hid them**: package-benchmark's table, and `bench-table` after it, rounded to whole K or M, so 16.4 M against 15.6 M was "16" twice. `bench-table` keeps exact values now. Tables made before with
  two-digit values are that coarse. The JMH export leaves out rows without a throughput and says nothing.

## When a test hangs now and then: ask what else runs (2026-12-28; `swurl`'s `AsyncClientHostileTests`, Bytes' `ScriptedQUICServer` and `LoopbackServer`)

New tests of a new client hung in some runs. It looked like the client's, and was the tests' own machinery, four times over:

- **Several `swift test` in one package wait for each other**: SwiftPM locks the build directory, `--skip-build` too, so six at once took 13 s each for a test of 1.2 s, and a time limit around them measured the queue. To have runs
  side by side, start the bundle with `swiftpm-testing-helper` (as `Tools/check` does); `DYLD_…` variables are to be set at that call, since `/bin/bash` loses them.
- **`Task.yield()` as a way to let time pass is a change of threads each** on an executor of many threads (`OwnThreads`): up to 2,048 of them before each cancel made 2.5 million in a run, 25 s of system time in 5 s, and everything beside
  it crawled. A loop on the clock with one yield before it: 16,000, and 1.1 s instead of 4.8. `/usr/bin/time -l` shows it at once ("involuntary context switches").
- **A test server without a `deinit` outlives its test**: some fifty scripted QUIC servers went on sending to clients that were gone, whose ports others had by then. And **a UDP server takes whoever writes for a client**: a stray datagram
  that came first took the first connection's script, and the client waited for ever. A first datagram is a connection only if it can be an Initial packet (a long header, 1,200 bytes). Four runs of the suites side by side went from none ending
  to all of them.
- **`SO_NOSIGPIPE` after `accept` fails with `EINVAL` when the client has reset the connection already**, and the next write ends the process (exit code 141). Set on the listener, connections have it from the start.
- **What a client leaves to detached helpers happens after it has gone**: a socket that a helper closes a moment later isn't a leak. Wait until it's closed, and let the time limit find the leak.
- What found them: the samples of a run that hangs *while nothing overloads the machine* (two side by side), its threads grouped by what they wait in, and the list of tests that hadn't ended.
- **The kernel ends sockets when its network memory runs out**, which the four runs side by side bring about, each with hundreds of bodies nobody reads. Such a socket gives `ENOTCONN` (57) for every call, UDP's too, `poll` says
  for ever that it's readable, and `getsockopt(SOL_SOCKET, 0x1101)` (`SO_ISDEFUNCT`) isn't 0. In 60 runs `sysctl kern.ipc.sodefunct_calls` rose by 292 and `netstat -m`'s "requests for memory denied" by 15,000, and what failed in two of them
  were dead sockets. A server that takes an error for "nothing there" spins; a datagram sent on one raises `SIGPIPE` without `SO_NOSIGPIPE`. It wasn't why the runs hung (leaving out the tests that fill the memory changed nothing).
- **The port of a server that has stopped isn't one where nobody listens**: another test's server may have it a moment later. A socket that's bound and doesn't listen is no answer either: macOS drops what comes for it, without a refusal,
  and the client waits. Port 1 refuses, and is nobody's.
- **"Full" lasts only while the other end doesn't read**: a test that filled a connection and then expected its ping to time out failed once on a busy machine, as its server went on reading. It takes what it should now, and stops.
- **A gate passed by one half says nothing of both**: bodies held back cost `-Z` 0–0.3%, within the 0.5% allowed; with the other half merged it was 0.6–1.1%, found at the very end. Measure after each merge, against the first state.

## 70 GB of leftovers in the temporary folder (2026-12-28; `Tools/check`, `Tools/lib/common.sh`, BytesTestSupport's `TemporaryDirectory`)

The user saw 50 to 80 GB gone. 68 GB were in `$TMPDIR`, in 144,000 entries, all of five days:

- **xctrace leaves its raw recording behind, after every ordinary run** (`instruments??????.ktrace`: 9 MB for half a second of Time Profiler, 100 MB of CPU Counters, one of 17 GB): 252 files, 42.6 GB. It doesn't go by `TMPDIR`. The C library
  does take `DIRHELPER_USER_DIR_SUFFIX`, which it appends to the user's temporary and cache directories: the Tools' `record_trace` gives xctrace the scratch directory that way, and it goes with it. The launched program would inherit it, and
  gets `.` (xctrace refuses an empty value). Make the directory first: one that the C library makes itself is protected (`sunlnk`, `com.apple.rootless`), and only root can remove it.
- **About 170 places in nine packages' tests never removed their directory**: 56,000 directories, 23 GB. "Must be removed explicitly" in a type's documentation isn't enough; nothing failed for it. Now `Tools/check` does: an empty `EXPERIMENTS_TEST_DIRECTORY` for each bundle, and
  what's in it afterwards is an error.
- **`removeTree` gave up on locked files** (`uchg`, `uappnd`, which extracted archives have), silently. It drops the flags now.
- **`chmod -N` opens what it changes, and waits for ever at a named pipe**: a clean-up by `chmod -R -N` hung on a test's FIFO. `find … \( -type f -o -type d \) -exec chmod -N {} +`.
- **A test that dies leaves its disk images attached**: 25 volumes were mounted inside those directories, and `rm -rf` goes on into a mounted volume. Detach what `mount` lists below a directory before removing it.
- **`/private/tmp` hands its group, `wheel`, to what's made in it**, and nobody may set the setgid bit on a file of a group they aren't in: an extraction's test failed there and nowhere else. `chgrp` the directory to the user's own.
- **Disk's tests want the machine to themselves**: alone they take 57 s and seven cores. Beside other suites and a build of eight jobs (load 50 on an M1 Max) dozens of them, and NativeAEA's, ran into their limits of 60 s, twice, and one that takes any
  error for fatal ended the process. It looked like what had just been changed. Run them alone (`Tools/check --workers 1`) before looking for a cause.

## JSON in passes (2026-12-28)

Numbers: `Bytes/Benchmarks/RESULTS.md` and `JSONComparison/RESULTS.md`, 2026-12-28.

- **A long chain in one loop is bound by latency even when nothing is mispredicted.** An M1 looks some 630 instructions ahead; at 450 a block, hardly two overlap. The same work in four short loops over 1 KB took 20 to 30% fewer
  cycles with about as many instructions. Ask it of any loop with hundreds of instructions a step and one value carried from step to step. The masks between the loops belong on the stack (1,024 bytes a buffer).
- **What pays for passes is what they leave out.** Texts where every block has something for every pass got 5% slower, and the check without nodes gained nothing on average, so it kept its one loop. Measure per kind of input, with
  one made to be the worst.
- **Keep all state in one function's locals.** Each step as a structure with `mutating` steps, or as a function of its own, cost 5 to 10%, or 250 cycles a text. A nested function in SIMD code was called, not inlined.
- **Storing before checking needs a proof of the room, for wrong inputs above all.** Nodes are written before the grammar is known to hold, which let what followed the root link through brackets that had no partner: out of bounds, found by a
  review, by no test. The test for it passed without the fix, too, until the text read before was one whose leftovers did harm. Break the fix to see the test fail.
- **"Ignore what's after the end" ignores errors as well.** A lone half of a surrogate pair at a root's last string was reported a block later, and dropped with the rest there.
- **A function that loses its second caller changes shape**: its closure was no longer inlined, and gates by its name looked at an empty shell. Name the function that has the loops.
- **A test process that dies without a word**: run `swiftpm-testing-helper` in `lldb --batch` with `bt 900` and count the frames by name. Under Address Sanitizer that needs its runtime in `DYLD_INSERT_LIBRARIES`. Three such deaths were recursion
  in tests' own readers or in code that wasn't new, at 150 to 560 levels.
- Swift 6.4.4 crashes in release on an `async` test with a loop around an `await` and typed state (`emitSetAndGetSwiftErrorValueAround`): `@_optimize(none)` on the one function (`DueTimesTests.many`). Fast sets don't notice; `BULK_TESTS=1 swift test -c release` does.
- Tried and dropped: masks kept in vector registers (more latency, no fewer instructions); brackets and grammar in one pass (10 instructions more).

## DEFLATE two symbols at a time (2026-12-28)

Numbers: `BytesCompression/RESULTS.md`, 2026-12-28.

- **A table's entry that stands for two literals, or a literal and a length, needs no branches if its layout is right**: a length's base less 3 fits in 8 bits, and a count of literals in bits the shift ignores moves the output by one `ubfx` and one `add`. It costs 14% more
  instructions on large inputs and saves a quarter of the cycles: what's gone is mispredictions.
- **It pays from some 2 KB of input and 8 KB of output.** The size of the last block says enough about the next one's. Always making the large tables had JSON flushed every 1 KB take 1.7 times as long. The builder has a copy of its own for small blocks: sharing one cost small messages 5.6%.
- **A guard between two uses of a masked shift amount keeps the `and`** in the bit buffer's chain. The next lookup before the guard: 4%.
- **A test for a path that depends on size must prove that it's taken**: the first test with random codes never made a table with pairs, since a block of one byte came first.
- **Random streams against the previous decoder** found a precedence bug (`a & b &<< c`) in their first 20 seconds, that no test had.

## A socket for the next connection (2026-12-28)

Numbers: `WebTransportComparison/RESULTS.md` and `swurl/RESULTS.md`, 2026-12-28.

- **Making, connecting, and closing a UDP socket can cost a short QUIC connection more than its handshake**: 5 to 7 of its 7 ms, in a kernel with 69,800 stale UDP records. After a restart it was 8 µs, and what had been built for it was worth 2 to 5% instead of three times. **When a system call takes milliseconds that should take microseconds, find out why before building around it.** Trace the system calls (`Tools/syscalls`) before tuning a protocol, and try the change as a hack first: it took an hour to know that it was worth building.
- **Check what a call returns before believing its time.** `kevent64` seemed to answer in 0.2 µs what takes `kevent` 12: it failed, as the queue had been `kevent`'s. (With a queue of its own and `KEVENT_FLAG_IMMEDIATE` it does take 0.2.)
- **Asking the kernel without waiting is dear when there's nothing**: 12 µs for `kevent` with a time of zero, 8 for `poll`, 0.2 to 0.3 for `kevent64` told not to wait and for a `recv` with `MSG_DONTWAIT` (`Tools/probe sys`).
- **A measurement leaves its own traces in the kernel**: a thousand sockets closed in one round slowed the next round's `connect` down from 4 to 12 µs. What leaves much goes last.
- **When everybody got slower, ask the system**: `sysctl net.inet.udp.pcbcount` said 69,800 where 50 sockets were open, and sockets that aren't connected took more than twice as long for a trip. Compare it with `netstat -an -p udp | wc -l` before comparing rates with those of another day.
- **Have each client in a comparison prove what it did**: ours resumed TLS sessions, by a default of its own, where the README said that everybody shook hands in full. Its lead was reported as one over clients that had more to do. A count of full handshakes from every client shows it; run what's optional both ways.
- **An error of more than four words is moved through memory by every function it may pass through**, whether it's thrown or not. `TransferError` got a fifth with a property of its own, and reading a response 1% more instructions. Order small members so that they share a word.
- **A socket's port says nothing without its type**: TCP and UDP count apart. A test that looked for its UDP sockets by the other end's port took another test's connection for its own, now and then, and both hung (`OpenSockets.descriptors(_:peerPort:)`).
- **A program that hangs up isn't gone yet**: a test that starts the next one on its port waits for its end first.
- **A descriptor that outlives its owner stays registered** with a kqueue that relied on `close` to forget it.
- **A fallback after some time needs that time told by the test**, or a busy machine sets it off; and the time should follow the round trip that's known, or whoever is far away always pays for it.
- **A test of what happens after a failure must first reach that failure**: one passed with its safeguard taken out, until it waited for a datagram.
- **Sockets that stand still at 1% CPU may be waiting for the kernel's memory**: `netstat -m`, "requests for memory denied". Some thousand connections with a megabyte each on their way are enough: fewer at a time.
- **Turn the order round every other time**, too: with a fixed one a row of memory looked 7% worse when nothing had changed.

## One socket for many connections (2026-12-28)

Design: `swurl/ARCHITECTURE.md`, "Sharing one at the same time"; numbers: `WebTransportComparison/RESULTS.md`.

- **Only one thread at a time may be in `sendmsg_x` with a socket.** With 8 threads on one connected UDP socket macOS 27.3.1 said that it had sent 320,000 datagrams, and 49,664 arrived; no error, no count of drops. On one that isn't connected the same calls say `EAGAIN` for most, which sends the caller to wait for a socket that isn't full.
  `send` and `sendto`, and `sendmsg_x` with a lock around it or without `MSG_DONTWAIT`, lose nothing that isn't counted (`netstat -s`: "DLIL burst limit exceeded", the loopback queue being full). The cause: `sosend_list` finds the socket's send lock taken, frees the packets, and returns `EWOULDBLOCK` without resetting the count, which `sendmsg_x` takes for a partial success. It looked like a slow handshake: a p99 of exactly 1, 2, or 3 seconds. **Times that are round numbers are somebody's timer**: look for what was lost before it.
- **What's told once has to be told again if something is left.** An edge-triggered event, a wake-up that merges with an earlier one, `so_error`: each says "look", not "one thing". Whoever takes a part and leaves the rest has to say so to himself. A datagram with an error behind it lost the error in three places, and ten tests of whole
  connections passed; they'd have shown it as a connection that hangs for 15 s now and then.
- **An error found by sending overtakes what was received**: read the socket empty before telling anybody that it's gone.
- **"Since when is it idle" is stamped by whoever makes it idle.** Stamped at the next look, a socket was five seconds old at most, however long nobody had looked.
- **Test the layer that sorts and tells by itself, with a server of three lines.** Such tests take 20 ms, and each of the defects above is one `poll` that never returns.
- **Thread Sanitizer takes the address of a value without a size for a variable's.** `inout SystemRandomNumberGenerator` got reported as races with functions of Foundation's and other people's heap blocks, 50 of them, and crashed the sanitizer once. Tell: the "location" has nothing to do with the code. Give the value a stored property in a copy,
  so that the reports that are left mean something.
- **A test server is a suspect, too.** Ours gave all connections one ID, and echoed bytes that hadn't arrived yet as zeros; both looked like the client's faults.
- **nginx calls a request early only if it reads it before the handshake ends**; busy, it has both at once, and says 200 where 425 was expected (1 in 100 with 12 clients). A test of what a server saw has to allow for the server's day.
- **macOS never frees a connected IPv6 UDP socket that was refused** (ICMPv6 port unreachable; 27.3.1): 100 of 100 stay in `net.inet.udp.pcbcount` after `close` and the program's end, until a restart, whatever is called before `close`; IPv4 has no such thing. The cause: `udp6_ctlinput` looks the socket up, which takes a reference, and never releases it (`udp_ctlinput` does); `nc -6 -u` and `NWConnection` leak too. Anything that tries HTTP/3 at `localhost` where only 127.0.0.1 is listened at leaves one each time, curl too.
  Our own suite left 80 a run, and tens of thousands slow every UDP socket of the machine down 500 times. **Test servers listen at `::1` as well**, or tests ask for IPv4. Found by counting before and after each thing that had run, then 100 sockets of each kind. Reproducers of this and of `sendmsg_x`'s losses: `~/Scratch/macos-bugs.noindex`.

## PNG in groups of rows (2026-12-29)

`BytesImage/RESULTS.md`, `ImageComparison/RESULTS.md`.

- **A chain of dependencies along a row is none across rows.** Paeth and Average need the pixel to the left: 13 and 4 cycles for each, whatever the registers' width. 16 rows at once, each a pixel behind the one above, keep the units busy: 1.3 and 0.6 cycles a pixel. Ask of
  any recurrence whether several of them can run side by side.
- **State captured by a nested function is on the heap**, each access checked (`swift_beginAccess`), even in a function that's inlined: twice the time. Locals in a struct passed `inout` to `@inline(always)` functions stay in registers. `Tools/calls PATTERN` with no callee filter shows it at once; now a gate (`none` with
  `swift_allocObject|swift_beginAccess`).
- **Mask inputs rather than choose among results**: Sub, Up, and None are Paeth's prediction with the other neighbours zero. Three ANDs, of which one is in the chain, instead of three selects one after the other in it.
- **An OR with a constant that's mostly zeros LLVM does lane by lane in general registers**; the addition that does the same it doesn't. Bytes widened by a table lookup don't take that way either. (47 instructions to 19 for premultiplied alpha; the gate that asked for `umull` found it.)
- **When is a batch worth it? Measure both sides** and compute it: the guess ("two slow rows") was wrong by a factor of four for Average.
- **A step's end is a new table**: decoding DEFLATE in steps, the choice of a table by the room that's left chose the slow one for the rest of a 32 KB block (up to 80% lost on photos). A decoder that's fast in one call has to be measured in steps too.
- **Damaged input: finish what's there before looking for more.** Asking for the next chunk first lost up to 192 KB of good rows when that chunk was cut off, and the test only compared the rows that the decoder said it had. Compute what the answer should be: here the bytes that the cut stream inflates to.
- **Rows that a benchmark should tell apart and doesn't**: a transparent color cost exactly what none did, because the image had none. Equal numbers are a finding.
- **C names are shared by all modules**: `static inline` functions of the same name in two C modules fail only where both are imported (`bytes_ext8` in CBytesNEON and CBytesCrypto), so a package's own tests can pass while its neighbours don't build.
- `lodepng.cpp` compiles as C (`-x c`), `split -n` isn't macOS'.

## One DEFLATE stream on several cores (2026-12-29)

`BytesImage/RESULTS.md` ("Several threads"), `BytesImage/ARCHITECTURE.md`.

- **What was decoded wrong can be put right by doing the cheap part again.** Behind 32 KB of zeros literals are right and matches copy garbage. Noted, and copied again in order once the true bytes are there, they're right too: no second decoder with 16-bit output, and copying costs a tenth to a half of decoding.
- **A guess is checked by whoever arrives at it**, not by whoever made it: a piece counts when the one before ends exactly at its start. Then a bad guess costs time and never a wrong byte.
- **Whoever does work that others may make superfluous has to be told**, and look as often as its smallest expensive step: a search that looked every 1 KB went on for a thousand refused candidates while all waited (a hostile file: 280 times slower).
- **Wake one, not all.** Who changes something looks for its own next job; who takes a job wakes one other if there's one more. All woken at every change: 240 system calls an image with eight threads; so, 55 to 110.
- **A method that only reads can copy all of `self`**: called from a `mutating` method of a `~Copyable` struct of 840 bytes, a borrowing one got a `memcpy` of it each time (0.5 to 1.9% of a decoder's instructions). Marked `mutating`, none. Look for `memcpy` in `Tools/calls` after moving state into a struct.
- **Tests of parallel code pass when nothing is parallel.** Count what only happens beside another thread, and force it: hold one back until the other has been there. And break the engine once to see it fail.
- **`concurrentPerform` promises no second thread**: in a full test run every worker is taken, and the calling thread does all lanes. Right for the engine, which never waits for a job that nobody has begun; a test that needs two threads brings them (a serial `DispatchQueue` of its own has one).
- **Leaving out copies that change nothing any more** (a check whether a piece had got clear of its unknown bytes) made everything slower: in images pieces hardly ever get clear.
- **Checking decoders against each other: clear the memory first.** libpng leaves the bits after a row's last pixel as they were, so five 1-bit images "differed" from every other decoder's.
- **`magick -define png:compression-filter=1` to `4` wrote the same file four times**: compare sizes before believing an option.

## Tests on loopback (2026-12-29)

- **Never send until a refusal comes.** The kernel answers one flow with at most one "port unreachable" per 100 ms, and a shared socket's reader may take the error before the sender sees it: a test sent up to 61,000 datagrams in one call. Meanwhile loopback lost other datagrams, other processes' too (in C, without our code: the last of a socket's lost in 95 of 300 rounds, in 0 of 2,000 without the flood).
  One datagram, then two round trips on another socket: the refusal is there by then.
- **A test server that knows its clients by port mixes two up when a port comes again.** Eighteen connections in turn from one process get the same random port twice about once in a hundred runs; the second's first packet went to the first's dead connection, and the client timed out (exit 56). A first packet from the port of a closed connection begins a new one. `--local-port` makes the rare case happen every time.
- A rare failure under load is proven by making its cause certain, not by running it until it's gone.
- **Reloading nginx before each run spoils QUIC measurements.** The old workers live on while they have connections, and keep getting some of the packets of new ones, which costs a second here and there. `swurl/servers` reloads only what changed, and waits until the old workers are gone.
- **When a peer stops, have it say why.** nginx never sent the rest of a lost ServerHello again, though we acknowledged and probed as we should. Its source suggested the congestion window, and a second nginx with `error_log … debug` (brew's is built `--with-debug`) showed it in one run: window 2,400, in flight 2,838 and growing. A client can't rely on
  a server's recovery: every wait that's for the server alone needs an end, a handshake that is still being acknowledged too.

## A client for one backend (2026-12-29)

`AsyncClient` for an app that asks one server: `swurl/RESULTS.md`, `swurl/ARCHITECTURE.md`.

- **The question was which socket, and the answer was which connection.** Four ways to come by a UDP socket differed in CPU (up to twice) and in nothing that anybody waits for; the protocol made 24 ms of 63, and a dead connection 20 s of none. Measure the case that was named (one server, one client, a network with a delay) before tuning what the question is about.
- **Silence says nothing, a missing acknowledgement does.** A server that thinks and a path that's gone look the same to whoever waits for an answer. The system knows: `TCP_CONNECTION_INFO` has what's unacknowledged and how often it was sent again. (`tcpi_snd_sbbytes` counts what was never sent, too: alone it would doubt a slow upload.)
- **A relay that swallows data isn't a dead network**: its own system acknowledges. For TCP on loopback the accepted socket is bound to an interface that's down (`IP_BOUND_IF`, `gif0`): its acknowledgements go nowhere.
- **Clocks that stop while a Mac sleeps** (`CLOCK_UPTIME_RAW`, `poll`'s) are wrong for "idle since": `CLOCK_MONOTONIC_RAW` goes on.
- **A race's loser is a witness.** "TCP won, and QUIC had said nothing" was taken for blocked UDP, and in an even race TCP mostly wins, so one false alarm kept QUIC out for five minutes. The loser's socket kept for as long as the winner's next step takes anyway tells slow from blocked, and costs no wait.
- **One setting may turn on what another needs.** A limit for silence was built as a speed limit, and any speed limit had every transfer looked at in every turn: 60% more instructions at 100 at a time, from an option that reads like a constant. Ready-made options are measured against the bare ones, at load.
- **Work that no request owns has nobody to cancel it.** Connections made ahead lived on in a handshake after the client was gone, for as long as the server kept quiet: only the test in which the server never answers TLS showed it. Whoever starts something for nobody ends it, too.
- **An instruction gate that crept over its limit**: build the commit that set it, and compare the machine code function by function; the creep was one to three instructions in each of many. Then don't look for the culprit but for what's called most often: inlining the one function that runs for each field took off 7%, nine times what had crept in.
- **A second way out of a state forgets what the first one cleans up.** Requests left their connection in one place for years; the new one, for moving them, forgot what was still to be sent, and the leftover came to the next connection. One function ends a request's sending now, and leaving asserts that it was called.
- **"Handed over" isn't "arrived"**: the system takes a megabyte at once, so an upload's speed counted by `send` is infinite for a moment, and then nothing for minutes. Where slowness ends a request, count acknowledged bytes.
- **`defer` judges failures too**: what's learned from a race's outcome belongs behind the success it's drawn from.
- **`swift test --num-workers` needs `--parallel`**, and stops at once without it: read a job's exit code, not its duration.

## Archives' large streams on several cores (2026-12-29)

`BytesCompression/RESULTS.md`, `swurl/RESULTS.md`.

- **A fall-back hides that the fast path never runs.** 7z's folders fell back to one decoder at once, every time, with the right bytes and every test green: only wall time equal to CPU time said so. Whoever gives up tells a hook, and tests count both.
- **Share the machine by what's left to decode, not by workers**: an item gets its part of the bytes that nobody has decoded. The last one, or the only one, gets every core, one of many alike one. Count bytes off as they're decoded, not as an item begins or ends: at its beginning the next ones think the machine idle,
  at its end the last alike one gets a single core.
- **Mapping a file that's shorter than it was when it was opened** succeeds, and reading past its end is `SIGBUS`, on APFS too. `fstat` after `mmap`, not before.
- **Mapped input that several tasks read out of order needs read-ahead told by unit**: the kernel's own sees no sequence.
- **`compare-runs`' third and fourth columns are the least and the greatest wall time**, not the median. The greatest of a parallel program is its first, cold run.
- `Date` counts from 2001 in a `Double`: a time in the last ~0.1 µs of a second formats as the next one, and days before 1582-10-15 are Julian. What replaces Foundation's dates has to be compared at those too.
- `cp -cR` makes files of hard links: `TestData/linux-packages/reference` in such a clone fails `rpmExtractsAsCpio`, whatever the code.
- `dir/.` given to `tar` or `find | cpio` puts a `.` component in the middle of every name. (`tar -C dir .` only puts one first, which was handled.)
- **Opening a named pipe a second time waits for ever** once its writer has gone: a check of a file's end asked only of files that have a size. It showed as a test that failed "under load" now and then: a test that fails there by anything but its time limit is looked into.
- **A rare `await` in a function called per item costs every item**: what's in a suspending function's frame is allocated for every task. The rare way goes into an `@inline(never)` function of its own. And a property's initial value is made before `init?`'s `guard`: an object that's only for the large ones is made after it.
- **A slot per lane in one allocation**: buffers, notes and tails of all of `ParallelInflater`'s in one `RawStorage` took a gzip stream from 53 mallocs more than one task's to 37.
- `Tools/check` on 19 packages at once fails by time limits what each passes alone (NativeAEA 93 s alone, 391 s so): several calls of a few packages.

## Allocation limits and the machine's width (2026-12-29)

How the rows are read: `Tools/README.md`, Benchmarks. Numbers: `NativeAEA/RESULTS.md`, `NativeZipArchive/Benchmarks/RESULTS.md`.

- **One limit for a parallel row says nothing on another Mac**: recorded on 32 cores it lets 200 more mallocs pass on 10, recorded on 10 it fails on 32. One core's count is the code's own and the same everywhere; several cores' is that and a slope per core, which describing 4, 16, 24 and 32 cores to the row shows.
- **An option that a layer above doesn't pass on is silent**: `--decoders 1` did nothing for a XAR's large member. Describing one core to each format and counting what's allocated (or split) finds it.
- **Fixtures made from this Mac's files carry its attributes**: `sdk-ditto.zip` had `com.apple.quarantine` in 6,642 companions here and not on the Mac that recorded the limit. What looked like the machine was a code path (two mallocs a file) that the other never ran.

## Receive windows that follow the path (2026-12-29)

Numbers: `swurl/RESULTS.md`, "windows that follow the path". The rule: `Bytes/Sources/Bytes/ReceiveWindow.swift`.

- **A goal for long transfers needs a row for short ones.** Windows that began at 256 KB and grew met every goal (a small answer beside a download, 10 MB by themselves) and made bodies of 0.3 to 2 MB, an app's usual ones, take 2 to 4 times as long: what's learnt a round trip later comes too late for them. Now each begins with
  all of its window, and is only told of less once there's something to know.
- **Withholding credit is as good as a smaller window**, and simpler: nothing in the handshake changes, nothing is taken back, and no short body notices.
- **A rate measured while the sender still looks for it says nothing.** Wait until it stands still: three samples without a quarter more, as BBR ends its startup.
- **Credit at half of a window never lets it grow by what comes in a round trip**: whole packets overshoot the half, what's left is less than the other half, and only half a window comes per round trip. A quarter does.
- **Measure the round trip before anything queues.** A PING that went with the first data took 108 to 254 ms on a path of 70. The SETTINGS' acknowledgement is free, and clean. The time `connect` takes is that to whoever accepts: 0 through a relay or a proxy.
- **The largest of the last samples follows bursts behind lost packets up to any limit**; the lower median of four doesn't.
- **A `private` type as a `HeapBlock`'s value in another module's type doesn't link in release builds**: `@usableFromInline`.
- **One seed says little on a path that loses packets**: the same choice's runs differ by 3 times. Eight, and the median of their medians, repeat within 5 to 10%.
- `wait PID` of a killed program returns 143, which ends a script (and its subshells, silently) under `set -e`.

## Memory of archives, and what's buffered (2026-12-29)

Numbers: `Native7z/RESULTS.md` ("a compact catalog"), `NativeAEA/RESULTS.md`.

- **Measure the footprint, not the resident size.** An archive that's mapped counts as resident for as long as its pages stay: the 2.65 GB that an `.aea` "needed" were 694 MB of its own (`/usr/bin/time -l`'s "peak memory footprint").
- **The peak is often one moment.** A smaller catalog didn't lower 7z's peak at all, because the header was still decoded into a buffer that grew by copying. Its size is stated: reserve it once.
- **An array of structs with a `String` each costs 100 bytes and more an entry**, and a retain for whoever touches one. Records of 32 bytes and one buffer of names took a third off listing 291,000 entries, and a sixth off the instructions to open an archive.
- **Buffers between a decoder and an order**: what's decoded early waits for what's late, and what's late is the largest item. Claiming the largest first, near the front, needs fewer buffers than allowing more of them: Xcode's `.aea` and `.xip` are checked as fast with 2 segments waiting for each decoder as with 3, in a quarter less memory.
- **Measure before lowering, too.** 7z's decoded chunks may take 256 MiB on 10 cores: with 128 extracting 290,000 files took 2.5% longer, with 64 a quarter, and with 512 no less.
- **`swift test` takes a lock on the package**: six copies started at once ran one after the other and proved nothing about a busy machine. Start the bundle itself (`swiftpm-testing-helper --test-bundle-path …`), as `Tools/check` does.
- **`--skip-build` after a build that failed tests the old code**, and passes.
- **Threads of its own don't free a test from the pool.** Tests under `.ownThreads` failed their limits in full runs, always the same ones: Disk's file system lanes are Dispatch's, on a global queue, and the system adds no thread at a quality of service whose threads (a pool full of synchronous tests) keep every core busy. A `sample` in the middle of such a run showed 113 cases waiting and no lane. They run at `.userInitiated` now (`OwnThreads`): NativeAEA's suite passes at a load of 100, in 136 s where it failed after 170. The same tests failing every time "because of the load" is a reason to sample, not to run them again.

## Colors in images (2026-12-30)

Numbers: `BytesImage/RESULTS.md`, `ImageComparison/RESULTS.md` (`./compare color`).

- **A reference can be the one that's wrong.** ColorSync departs from macOS' own BT.709, BT.2020 and Generic RGB profiles by up to 94 steps of 255. Compare with the profile's formulas in `Double` first, and with two other implementations where one disagrees.
- **Tables by a float's own bits** (exponent and first bits choose a line, the rest a place on it) make a power as precise as 16 bits need without a `pow`; half floats as an index were faster, and up to 9 steps off.
- **`SIMD3<Double>` array literals allocate**: three times an image, until written as values.
- **A struct of 400 bytes held by value cost 18 instructions a row** in a loop that only reads two of its fields: an address of the one copy costs none.
- **Tests of conversions there and back can't see a scale that both ways have**: `rgba16Float` in HLG's space was light divided by 4.9, and every test passed. Test each output against a number from outside (white is 1).
- **Tables that begin at 2^-32 aren't right for 0**: black came out 2 to 24 of 65,535 where a curve starts steeply. The first line is black's.
- **A gray profile over Lab holds L\*, not Y**: up to 70 steps of 255 apart. The connection space matters for one-channel profiles too.
- **Bound decompression by the size that's wanted, not by the memory that's there**: a buffer kept from a larger input read on into damage after the profile, so the same file gave other pixels in a decoder used before.
- Swift 6.4.4 crashes on `try ICCProfile(info.profileContents(of: file).span.bytes)` as one expression; with a `let` between it doesn't (`~/Scratch/next-work.noindex/color-scratch.noindex/PNGInfo+Color-crashes-6.4.4.swift.txt`).

## A PNG encoder (2026-12-30)

Numbers: `BytesImage/RESULTS.md` ("Encoding"), `ImageComparison/RESULTS.md`.

- **Round trips don't show that a compressor compresses.** `~mask.nibbleMask` has ones in the three bits between lanes, so no run was ever found, LLVM removed the code for them, and every test passed. A test of sizes for input that has to compress finds it. Complement the lanes, not the mask.
- **LLVM takes apart what it can see through**: `and` with a constant mask before an opaque shift, or a lookup with constant places, became 19 `mov.b` in a hot loop. The same constants in a struct that comes from a function that isn't inlined stay one instruction each.
- **A position that waits for a comparison** (load, compare, narrow, to a general register, count, add) is a chain of 15 cycles. A branch for "all equal" that adds a constant breaks it: runs went from 2.1 to 0.7 cycles a byte with the same instructions.
- **Fewer, larger writes can lose**: joining eight codes where they fit needs a branch that photos mispredict, 15% slower than always four.
- **`SIMD4<Int32>(floats, rounding:)` and conversions from `SIMD4<UInt8>` compile to scalar code** (600 instructions a pixel). Integers below 2^23 as the low bits of a `Float` from 2^23 on, there and back, are `orr` and `fsub`, `fadd` and `and`. A tie-breaking half goes up if a small bias that nothing else crosses is added first.
- **`withoutActuallyEscaping` allocates**, once a call. One lane doesn't need it.
- **A rule that `init` keeps, a public `var` can break.** "No alpha, so not premultiplied" was settled when a `PixelLayout` was made; `layout.channels = .rgb` afterwards left the encoder reading a fourth byte of the last pixel, past the image. Unsafe code that relies on a relation between two properties needs it kept by `didSet`, or checked where it's used. (The review found it; no test changed a layout.)
- **Fewer bits aren't always fewer bytes.** Black and white packed into 1 bit is half as large again as in 8 with a coder that looks for runs of pixels (79 KB against 50), and a third smaller with DEFLATE's levels (19 against 31). What a reduction is worth depends on what compresses after it.
- **A cancelled image** finished the band it was in: checks between units of work are as far apart as the largest unit.

## Fuzzing our own decoders (2026-12-30)

`Tools/fuzz` and the package `Fuzzing`: 58 targets (61 now, with PNG colors, ICC profiles, and the encoder), each a minute with AddressSanitizer, and the 19 parallel ones a minute with ThreadSanitizer. No crash, no read out of bounds, nothing slow
or large, no race of ours. One bug: verifying and `contents(of:)` refused a stored RAR5 file of an unknown algorithm, which extracting and unrar read (`Catalog.dictionary`).
The other differences are rules that one side has and the other hasn't, worth knowing before anyone reads them as bugs again:

- **libzstd reads damaged frames that ours refuses**: its fast loop for four streams of literals doesn't check that each stream is used up; ours does,
  as RFC 8878 asks.
- **Apple's LZBITMAP takes a period under 8 for one that leads to the output's start**, but for a chunk's last groups (Benchmarks/RESULTS-lzbitmap.md).
- **RAR5 in steps**: a damaged last block's last symbol reads on into what follows the block, which is there or not by how the input was cut up. Cut the
  input at the last block's end before comparing. A RAR file that ends before its stated size is whole if its checksum is right, in unrar and in ours.
- **`verify` and `extract` differ on purpose**: a copy whose source isn't in the RAR archive passes a check (`unrar t` too), an RPM's digests are only looked
  at by a check (`rpm -K`), and so is a RAR 4 link's checksum (`unrar x` makes the link and says OK, `unrar t` counts an error), and ZIP's extraction passes over an entry whose name is nothing once it's made safe, with only an event to say so.
- **A one-shot call with exactly the stream's size as room** needs the size in the format (`.ppmd7z`, `.lha`, `.stuffIt`): `decodedSize:` alone gives `insufficientCapacity`,
  since the decoder looks for the end only with room for another byte.

What building it taught:

- **ThreadSanitizer reports races that Swift's own library has**, since that isn't built with it (each reproduced or proven without our code): a continuation's result,
  written by `resume(returning:)` before the task waits; the count of the empty array that all empty arrays share, which `append(addingCapacity:initializingWith:)`
  writes for no elements; and every `inout` access to a class's property, marked at the object's address, where each use of the object reads its type. The last stopped nearly every run of 7z
  and ZIP until `__tsan_external_write` was replaced by nothing (`coverage.c`). Look at a target's number of runs, not only at its findings. A planted race through such a property is still found.
- **Ask unrar about each case, not the first one**: it reads a stored file of any algorithm, but refuses one with a dictionary over its limit.
- **The compiler removes a planted bug**: `malloc`, `memset`, `free` with nothing read in between is no code at all. Read a byte that depends on something at run time.
- **`sandbox-exec` compares real paths**: a profile for `/var/folders/…` denies everything there; it's `/private/var`, and Foundation's `resolvingSymlinksInPath()` takes `/private` off. Use `realpath`.
- **A `dirent` is as long as its name**: `withUnsafeBytes(of: entry.pointee.d_name)` copies all 1,024 bytes, past the end of `readdir`'s buffer, and AddressSanitizer stops it. Point at the name.
- **Coverage needs room for every edge**: a program with NativeArchives, HTTPBytes, and BytesCrypto has 1.3 million; those past a table's end are never seen, silently.
- **Findings by their text** become hundreds when a message has an entry's name in it: tell them apart by the first line without digits, and put names after it.
- **What an archive leaves can't always be removed**: clear flags, access control lists, and modes first, or the next run finds the folder there.

## Handing extracted items to another program (2026-12-30)

`Disk/ARCHITECTURE.md` (`publishItem`), `Unwrap/DESIGN.md` ("Dragging rows"). What an outside review of the app's
drags and previews found after every test had passed:

- **`FileManager.moveItem` doesn't promise not to replace**: it looks, then renames, so something made in between is
  lost. `renameatx_np` with `RENAME_EXCL` is one call. An extraction that already has that in one place (publishing) should lend it,
  not have it written again beside it: the second copy lacked half of what the first had learned (read-only folders, FAT's spellings).
- **An ACL can deny deleting, and a rename is a delete.** macOS puts `group:everyone deny delete` on a home folder's own
  folders, and archives made with `aa`, `ditto`, or `pkgbuild` keep it, so an extracted `Pictures` could be neither
  published nor removed. Tests that make their own fixtures never have one.
- **Asking for a file by name on a Mac may give another's contents**: of `Same.txt` and `same.txt` the volume keeps one, and `open`
  of either succeeds. What the directory lists (`getattrlistat`, `ATTR_CMN_NAME`) says which it is; compare case but not
  normalization, since volumes list names composed or decomposed as they please.
- **An archive may never mention a folder** that its files are in, so "everything is selected" and "nothing has to be
  stripped" are two questions.
- **A wait that checks "nothing changed since" must be started again by whatever changes it**, or the last change is
  the one nobody waits for.

## Tools without Foundation (2026-12-30)

Numbers: `Unwrap/RESULTS.md`; how it's kept so: `NativeArchives/ARCHITECTURE.md`, "The argument-parser branch".

- **Measure what stays, not only what goes.** Core Foundation by itself costs a launch as much as Foundation (12 of 36 M instructions): with `import CoreFoundation` left in one library, removing every `import Foundation` saves 1 M.
  Three programs of three lines (nothing, Core Foundation, Foundation) said so in a minute, before anything was changed.
- **A library that's rarely needed is loaded by who needs it** (`dlopen`), in one place: that's where `dlsym` is right. The linker's `-delay_framework` measures nearly as well (28.8 M, against 24.2 without and 36), but it puts off the library's initializers, and nothing says that they've run by the first call.
- **A trait that's on by default is on for everybody**: SwiftPM adds up what the whole graph asks for, and a dependency that never heard of the trait asks for the defaults.
- **Removing `import Foundation` shows what else came with it**: `memcmp`, `PATH_MAX`, `mode_t`, `errno`. Import Darwin and Glibc where they're used.
- **Replace a formatter by comparing it with the original over thousands of values**: Foundation writes 999 bytes as "1 kB", and has no unit above PB.
- **Two versions of one thing: keep one whole, and run the other's tests on it.** They found what its own had missed: a command without the macro refused a group with it that has a plain `var`.
- **A copy of a program under another name is another program to a firewall** (Little Snitch), and so is each new build: its connections hang until somebody allows them. Compare builds in folders of their own under the tool's own name, with commands that need no network. `swing`'s
  tests of `fe80::1%lo0` failed that way while `ping6` answered: link-local isn't loopback to it.
- **`sevenZipCollisions` (d) failed since brew's 7-Zip became 26.07**: its `rn` puts renamed folders in another order, and the test's model had the old one. A model of an archive that another program makes reads from it what that program chooses.

## Sizes chosen on 10 cores, measured on 32 (2026-12-30; Apple M3 Ultra)

- **Most rules that name the machine's parts held** (32 MiB of decoded chunks a performance core, 5 file system lanes, 5 tasks for a DEFLATE stream): what follows a cause carries over. What didn't was chosen as a number on one Mac: 2 waiting segments
  a decoder (an `.aea` wants 3 past 16 decoders), 8 lanes for a PNG (12), and all cores for JSON (its 8 efficiency cores made it 30% slower for 1.7 times the CPU time).
- **A simulated wide machine doesn't show it**: describing 32 cores to 10 gives the tasks, not what they wait for.
- **Sweep with one build whose settings come from the environment**, in a copy of the packages: 30 settings took the time of one build.
- **Efficiency cores help where work is arithmetic and hurt where it makes memory**: check both ends (`cores`, `performanceCores`) before taking either.

## Where ours lost on the M3 Ultra, and why (2026-12-31; Apple M3 Ultra)

The plan and every loss: `Writeups/Comparisons-Plan-2026-12-30.md`. Fast paths first, numbers in the projects' `RESULTS.md`.

- **A field kept up to date can cost far more than its instructions.** Four instructions in `ByteBuffer.compact()` (the highest place ever filled) cost an HTTP/2 frame 100: `compact()` is inlined into `fill(_:)`, which grew past
  what the inliner takes, so every small write became two calls. Making the bookkeeping cheaper changed nothing; putting the rare part out of line and the wrapper `@inline(__always)` did, and made HTTP/3 13% faster than it had
  ever been. Compare the symbols of the two builds (`nm`, sizes by name): a function that's there in only one of them is the answer.
- **LLVM takes a shuffle apart when it's XORed with something**: `ext` by 12 with zeros and `eor` became 40 moves and XORs of single bytes through general registers. Hiding the zeros made it worse; hiding the shuffle's *result*
  (an empty `asm`, `bytes_in_register`) leaves it whole. An AES-256 key schedule: 930 cycles a word at a time, 366 taken apart, 98 whole.
- **Many cycles for few instructions is a chain, not work.** Looking for the next line break from where the last one was found is 25 cycles that nothing can overlap. Taking the next line to be as long as the last, and letting the
  decoder's own check catch it when it isn't, turns the chain into a branch that's predicted (Base64 in lines, 2.4 times as fast). What the guess can't answer right, errors above all, is done again without it.
- **A script that fails half way leaves the last build in place, and it measures well**: three variants gave exactly the numbers of a fourth. `set -e`, and equal sizes and counts of different code are a sign.
- **An occasional slow run isn't a stall of ours until the other version has had as many runs**: one of 0.4 s in 28 runs of 1.6.0 and none in 1.5.0 looked like a lost wakeup; in 60 pairs both had them, up to 8 s, waiting for the disk.
- **`bsdtar` compresses files again that a tar says were compressed** (their file flag; macOS' own and Homebrew's): 33 MiB on the disk for everybody else's 99. `--nopreserveHFSCompression` turns it off, for a comparison of the same work.
- **When a row that was level falls behind, look at the rival's release notes first**: libdeflate 1.27 had changed its hash chains, ours hadn't changed. The profile said the same (our chain loads were 2 bytes, theirs 8), three experiments later.
- **A chain of loads is broken by carrying the next steps along**: four 16-bit positions in one link, copied from the next link when it's made, and one load in four waits. Works where nodes are only ever put at the front.
- **One compare of two conditions waits for the slower one**: `next > cutoff && left > 0` became a `ccmp`, and the end that the counter knew at once waited for the load. Two branches, the cheap one first.
- **More in registers isn't always faster**: the same change (state out of an `inout` struct into locals) took 3 to 7% off one parser and added 1 to 3% to a larger one, which spilled.
- **An optimization measured on text is an optimization of text.** Four hops a link made every text file faster and flat images up to 53% slower; only the PNG encoder's instruction limits, in another package, said so. Before a codec's change is done: text, records, photos, screenshots with flat areas, and noise, and the thresholds of every client.
- **Where neither way is best, count and choose**: the exact count of what the choice depends on, kept by the loop itself, was cheaper and right where a sample wasn't. When the output is the same either way, the choice can't be wrong, only slow.
- **A generic parameter can cost the inlining**: a hot loop over `Walk: ChainWalk` lost its `@inline(__always)` callee and began to copy an `InlineArray` argument at every use. `Tools/calls --sum` on the parser before believing any variant's numbers.
- **A test waiting for a connection that a firewall holds back waits for ever**: a check stood still for six hours. What a script starts gets a time limit (`Tools/check`: ten minutes for a package's own tests), and a long run is looked at when it should be over.
- **A comparison that has every coder can still lack the ordinary case.** One large file at a tool's default settings was in none of 62 archives, and there `unwrap` took six times as long as 7-Zip, in released versions too. Vary the *shape* (one file larger than several blocks, many small ones, both) before the options,
  and run every mode the script has: `Native7z/compare --mode extract` existed and wasn't in the driver.
- **Decoders that hand their output over in order need room for a whole unit, or they run one after another.** Bounded per decoder, a unit that doesn't fit stands still until the consumer reaches it: time over memory is then a cliff, not a slope, and a cliff in a sweep is a bug to look for. Let the consumer take what's there
  (write at offsets, join the checksums): then two buffers a decoder do.
- **Reordering the steps of replacing a file is a change to what a failure costs.** Asking "may I write in any order?" made the file, and so deleted the old one before the first byte was decoded. No test had a failure over a file that was there; a reviewer who was asked for "partial files, changed errors" did. A question must not act.
- **What's kept for later out of a bounded pool can be what the next one waits for.** Two chunks at a file's edges, left for the end because it was simpler, stopped a pool of two. The smallest pool belongs in the tests: large ones never showed it.
- **A condition that's asked twice mustn't take what it finds** (`wait(in:until:park:)`'s recheck): one lost item in some ten runs, none in the eight right after. Tests of a wait need thousands of them in a run.
- **Footprint far above what's allocated is fragmentation**: `vmmap -summary PID` in the middle of a run says so (68% here), `heap` what's live. Buffers that double, freed and made again by a hundred streams, cost 23 to 45 MB where 7 were in use. Blocks of one size from one pool, without a header that pushes them into malloc's
  next size, brought it to 8 to 12 at the same instructions. Smaller limits would have hidden it, and slowed fast paths.
- **A new way for the case that stood still is a cost for the cases that didn't.** Writing chunks in any order made a file in long runs six times as fast, and one in short runs 20% slower with single runs of 5 s, which a median of
  five hadn't shown. Take the new way where the old one's trouble can happen (a run that doesn't fit), not wherever it's possible. A row's spread growing is a finding too: 0.74 to 1.21 s where the last version had 0.74 to 0.81.
- **Three rounds don't tell a loss of 5% from a tie.** Of eleven rows that two passes of three rounds each called lost, nine to twenty rounds in turn left four. Whatever is about to be worked on is measured again first, alone.
- **A random port may be somebody's.** A server that listens at all addresses starts beside another program's listener at 127.0.0.1, and clients then reach that one: "received an unknown control message". Ask `netstat` first, and stay below 49152.

## A toolbar the person can change (2026-12-31; macOS 27.3.1)

Unwrap's inspector window is an `NSWindow` with an `NSHostingView` (`Unwrap/DESIGN.md`, "The toolbar").

- **SwiftUI's `toolbar(id:)` forgets the arrangement beside a `NavigationSplitView`, or with `searchable(placement: .toolbar)`.**
  Either alone does it, in an `NSHostingView` (a scene's window wasn't measured). The customization sheet works, the change is
  saved, and the next launch shows every item again and overwrites what was saved; only the display mode stays. Without both it's
  kept. Seven variants of one small program, each with its own defaults, run twice, showed it in 20 seconds. AppKit's `NSToolbar` with
  `hosting.sceneBridgingOptions = []` keeps it.
- **Customize, quit, and launch again before believing a toolbar is customizable**: `allowsUserCustomization` and
  `autosavesConfiguration` were true all along.
- **A toolbar button's keyboard shortcut goes with the button.** The shortcuts belong to the menu bar's commands.
- **AppKit saves a toolbar arrangement that came from the launch arguments** (`-NSToolbar Configuration NAME`) with the app's settings. Tests that
  need one give the toolbar another identifier.
- A scene's commands don't see AppKit's windows as focused values: the window's delegate says which is the main one.

## A Developer ID certificate on this Mac (2026-12-31)

`Tools/release-cli notarize` signs with a key of our own, where Unwrap's export uses the one that Apple keeps.

- **"You are not the Account Holder" can mean the wrong team.** The account is in two: Detroit Labs' and the user's own (555RUP2XT7), which is the one to choose, in Xcode and on developer.apple.com.
- **A request without Keychain Access**: `openssl genrsa` and `openssl req -new`, then `security import key.pem -k login.keychain-db -t priv -T /usr/bin/codesign`. The certificate pairs with the key by itself once it's in the same keychain.
- **Error −25294 on opening the `.cer`**: Keychain Access had iCloud selected, which takes no certificates. Select login, or `security import FILE -k ~/Library/Keychains/login.keychain-db`.
- **Never "Always Trust" it.** The certificate then counts as a root, the chain ends there, and `codesign` fails with "unable to build chain to self-signed root" and `errSecInternalComponent`. Use System Defaults (`security remove-trusted-cert`).
- **After "Accepted", don't ask at once whether it's notarized.** The ticket needs some seconds to get around, and `codesign --check-notarization` (through `syspolicyd`) keeps a "no" for 300 s (`cloudkit request cache info: … max-age=300` in its log), for copies of the program too. `Tools/release-cli` waits 30 s before its first question, then asks for 7 minutes. Whether the ticket is really there, without that cache: look up `2/2/CDHASH` at `api.apple-cloudkit.com/database/1/com.apple.gk.ticket-delivery/production/public/records/lookup`.
- **A ticket belongs to a code directory's hash** (`ticketContents[].cdhash` in the submission's log), not to a zip: a program that was accepted can be zipped again without signing or sending anything, which is what `notarize` does when it's run again.

## Codecs past their rivals (2027-01-01)

Numbers: `BytesCompression/RESULTS.md`, 2027-01-01.

### Brotli, every quality

- **One loop over one mask, not a loop a vector.** Bucket searches that left an inner loop at every 16 tags had 12% fewer instructions than Google's and 23% more cycles; all tags in one 64-bit mask and one loop brought quality 6 from 1.04 to 0.91 of its time. Count the loop exits an algorithm can't predict, not its instructions.
- **Size a table by its stream, and give the stream's own data the say.** Zeroing 2.8 MB cost 1 KB inputs more than compressing them. Growing in place is cheap if older positions can be moved out of reach and the history inserted again; the table's allocation may be larger than the stream's shape, but the shape can't depend on it, or used and fresh encoders differ.
- **A bit buffer passed `inout` is memory**: each code of a serial decode waits for its store to come back. Take its bits into a register for as many codes as a refill holds, and consume once.
- **A store that's kept or overwritten beats a branch** where the choice is data: write the symbol always, add 0 or 1 to the count.
- **"Is this reachable?" has an adversary's answer.** To break a bound, work out what each byte of the input buys and what it costs, and build the input at the balance; random inputs said "28 bytes under" and nothing else. And where the answer is no, make the code say why.
- **`env $vars` in zsh passes one word**: a sweep of two settings silently tested the first (`W8=64 LAZY=115` read as 64). Sweeps belong in a bash script, with a setting that must change the output.

### LZ4 and LZFSE

- **Measure a coder on data it sees for the first time.** An M3's predictor learns a file of 24 KB in a few passes, and much of 1 MB: liblz4's encoder gains 20% at 1 MB and 42% at 256 KB, one built on selections 9 and 22%. From 4 MB on, next to nothing. One pass a process, several processes, the least.
- **A runner that picks any binary picks a stale one:** a lab's rival column came from a build of a deleted variant for half an hour. Name the binary, and delete what's built with its source.
- **State that a loop carries across copies ends on the stack.** LZFSE's three FSE states were computed late, or spilled and loaded again, on the longest chain. Carry what comes next in the chain (the table entries) and load it before the copies: -8 to -17%.
- **A bit buffer refilled under what's left keeps the load off the chain;** one reloaded from the place reached puts it on.
- **Say what LLVM should keep, then look.** A condition written with `||` became two branches, twice as many mispredictions; through `optimizerBarrier`, one.
- **A tag in a table entry beats the word it stands for:** half the cache, no load of the candidate, and the rare wrong one costs a comparison.
- **The kernel is the reference for what APFS reads:** a file with our chunks as `com.apple.ResourceFork`, a `com.apple.decmpfs` header (`XATTR_SHOWCOMPRESSION`), and `UF_COMPRESSED` needs no privileges, and reading it back is the test.

### Brotli's metablocks

- **Switch the rival's features off before porting them.** Google's Brotli was 2 to 6% smaller "because it models contexts and splits blocks"; building its source with switches took five minutes and said 0.2% and 0.4%. The hash table's shape and the static dictionary were the rest. The record's cause was a guess from reading the code.
- **Where there's a 64-bit mask with a nibble a lane, one rotation reorders it**: a ring of 16 entries newest first is `ror #(4 * head)` and then count trailing zeros, no doubled mask.
- **Collect the finer statistics always and cluster them, rather than sample to decide.** 13 contexts of literals, with the blocks, cost 3 to 5 cycles a byte of text to count and code; clustering by real cost finds what sampling misses, and falls back to one code by itself. Below some hundred literals the fixed cost shows: count, then decide.
- **An entropy check that samples a whole block takes a mixture for noise.** Sample pieces no larger than the blocks that could be coded apart.
- **A table that grows, or whose slots depend on absolute positions, makes output depend on history.** A reused encoder must write a fresh one's bytes: the stream's own size picks how much of the table it uses, and stream bases are multiples of the slot count.
- **Tuning by environment variables in one build** (a `TUNE` enum, removed after) swept some 60 settings in five builds.

### LZBITMAP and LZMA

- **A misprediction costs what it delays, not a fixed price.** LZMA's direct bits had 15% of all mispredictions; removing them saved nothing, because the loop's count was known long before the chain of bits reached it. Count mispredictions to find candidates, then ask when the branch is decided.
- **Shortening one chain shows nothing while another is as long.** LZMA has two of about six cycles a bit: the range, and the load of the next probability. Cut dependencies one at a time in a copy of the loop (a constant probability, no store) to see which binds before rewriting either.
- **Mispredictions by instruction, without sudo:** `Tools/counters --mode discarded_sampling --keep X.trace`, then `xcrun xctrace export --xpath '…/table[contains(@swift-table,"SamplingModeSamples")]'`: a program counter for every 10,000 mispredicted branches. The `time-sample` table gives the same for time. Scripts: `~/Scratch/codec-lzma.noindex/misp.sh`, `pcs.sh`, `pcs.pl` (worth a Tool).
- **Mark a data-dependent selection as one** (`unpredictableSelect`, Bytes): LLVM otherwise decides from the surroundings, and an unrelated edit can turn `csel` into branches. An optimizer barrier only prevents some of it.
- **A mode that has to be a constant is a type, not a stored property:** once the loop grew, `careful: false` stayed a run-time value, and every bit tested it.
- **A value compared in vector registers and branched on comes about ten cycles later** than one compared in general registers. Where the branch is mispredicted often, load the word again.
- **Undoing work from the input needs the input that was worked on.** Callers lend mappings, which another process can change. Record what was done, or work from a copy.
- **M3's loads of values that don't change take a third of a cycle** (they're predicted): a latency probe needs a random ring, not one cell.
- `perl -pe 's|…\|…|'`: an escaped delimiter in the pattern is the metacharacter again, here an alternation. Use a delimiter that the code doesn't contain.

### DEFLATE

- **Count what a hot loop loads before its work begins.** Three noncopyable tables passed `inout` were six loads and five masks a position; nothing in the profile names them. One address, constant offsets, and masks that the compiler knows took a third of the instructions.
- **A plain copy from an `inout` argument into a local isn't a local**: Swift makes the argument itself of it, and every step is stored. Copy a property at a time, both ways, and look for `str` in the loop.
- **Where a loop's end can't be predicted, do a fixed number of steps and send the unwanted ones to memory that's nobody's.** More instructions, 8% fewer cycles. It pays only where the loop is a large part: the lazy parsers lost by it.
- **Order the questions by what can be predicted, not by what's cheap.** "Is it in the window?" first made noise and photos three times as slow as "is it the same?" first.
- **Resolve a branch early**: one branch that waits for two loads, an XOR, and a count of zeros was slower on text than two that wait for a load each, though it was missed less often.
- **Merging two stores into one can make a chain**: a 32-bit read, shift, and write waits for the same word's last write, where two 16-bit ones had no use for the value.
- **LLVM turns a select whose operand is a load into a branch**, and `&&` into two. Arithmetic masks stay, and so does the smaller of two numbers compared with zero.
- **A table needn't be emptied for a stream that knows where it begins.** What's older than the stream is out of its window by definition; empty it when positions run out.
- **Whatever leaves something in a reused table must say so, not only the usual way out.** History without a block did and didn't say. Assume the worst until the end is known.
- **A differential test is as wide as its driver**: it had one of three public encoders. List who calls the code first.
- **Run a new test on the defect before the fix**: two of three passed at first. Reading past a buffer shows nothing unless what's there is chosen: give the code part of a larger buffer, and put behind it what would fool it.

## Two halves that wait for each other (2027-01-01)

Numbers: `Disk/RESULTS.md` and `NativeAEA/RESULTS.md`, 2027-01-01.

- **Nothing that counts work shows waiting.** CPU time, instructions, and profiles of an extraction that used a quarter of the cores for two thirds of its run and no file system for the rest were those of one that overlaps them. Plot the cores over time first (`Tools/shape`), for anything meant to fill a machine.
- **The floor first.** A program that only makes the same tree, from memory (`replay.c`), said what the file system takes whatever we do (4.9 to 5.6 s of 8.5), and so what there was to win, before any design.
- **Price a file's calls by asking the volume.** `st_blocks` of files of every size showed that half of the compressed ones saved no block. "As Apple's tool does it" had hidden that: its rule counts bytes.
- **The kernel accepts more than it reads.** A `decmpfs` attribute of 3,803 bytes is set without an error and reads back as nonsense; 3,802 is the limit. Write limits down with a test that reads back through the kernel.
- **Handing one thing at a time to a thread that sleeps costs more than the thing.** 5 µs a wake-up against 18 for a file. Look again for about as long as a wake-up takes before sleeping, one thread at a time, and take several at once. Waking in a chain saves the waker's time but not the wake-ups.
- **A short critical section deserves a second look before the kernel's wait**: `withLockIfAvailable`, a pause, again. A system call to wait for 0.2 µs costs more than the wait. And ask for the callers (`Tools/syscalls --callers`) before fixing: two plausible causes, fixed first, changed nothing.
- **One's own load generators count as load.** 33 busy loops, started to provoke a failure and not stopped by `kill $(jobs -p)`, ran for 50 minutes under limits that were then set to what they made of the counts. Look for what's left by its number (`ps`) before measuring.
- **Work moved off a path takes its guarantees along.** The planner set a folder's quarantine before anything went into it; lanes do it some time later, and "the extraction stops" then left folders without it. For everything deferred ask what a stop, a failure, and a kill leave.
- **A queue of finished work needs a limit in bytes, and an end.** Whoever waits for room must have given up what the others wait for, and a stop must free it without the workers.
- **An extraction's time beside others' file system work says nothing.** 5.9 s, and 36 while another program deleted gigabytes, with all lanes inside the kernel and the same CPU time. Sample a stall before believing it's one's own (`catch.sh`: watch the CPU time, `sample` when it stops).
- **Tests that state how, not what, hold a design in place.** A third of Disk's had to be looked at for a change that no user could see. One table of trees, ways of handing bytes over, and machines, compared with what should be on the disk, found more and runs in a quarter of the time.
- **Two functions that call each other once a path component use a stack as deep as the path.** 500 levels overflowed a task's 512 KB in a debug build.
- **An existing file in the way of `cat >`**: a new test file took an existing one's name and its tests with it; the count of tests showed it (358 for 373). Check that a name is free, and compare the number of tests before and after.
- **The thread sanitizer with BytesCompression**: the compiler's own verifier refuses its instrumentation; `-Xswiftc -Xfrontend -Xswiftc -disable-llvm-verify` builds. It reports a race on `inout` values of no size that isn't one.

## Writing numbers and Base64 past the fastest (2027-01-01)

Numbers: `JSONComparison/RESULTS.md` and `Bytes/Benchmarks/RESULTS.md`, 2027-01-01.

- **A lookup in two registers costs what one in a single register does** (M1 Max and M3 Ultra: 4 a cycle; three registers 2, four 1.33). It's any 16 of 32 bytes in any order, so it replaces `zip`, `uzp`, and `ext`, and can do an exchange of neighbours on the way.
- **Before counting instructions, look for a shift that does two fields' work**: 12 bits in a 16-bit lane, shifted by 2, have one 6-bit field in place and the other 2 bits off.
- **A long chain in a small function is a limit though no number waits for the one before.** All of a number's steps wait in the scheduler until it's their turn, and with two or three numbers in it the core can't take more. 16 instructions fewer of 180 gained 3 cycles of 34; taking steps off the chain (a table for a product, a conditional multiplication replaced by another row of a table, the bits loaded as an integer and not through a vector register) took off 6 with as many again. Instructions per cycle well below the rival's at the same kind of work are the sign.
- **LLVM builds 64-bit constants from up to four instructions each, in every call.** Loaded from one table by an index that it doesn't know (`optimizerBarrier(0)`), they're one load for two. A static `InlineArray` read through `.span` was copied to the stack, 480 bytes of it; `[unchecked:]` with such an index reads it where it is.
- **A static method on a type without a value gets a second symbol and a jump** (the type is a parameter that isn't used): hot calls across modules go to a free function.
- **SIMD's low half added to a product became `mul` and `uaddw`** (5 cycles for `mla`'s 3). A barrier on the widened vector keeps `mla`.
- **The table is the argument of `lookup(in:)`, not its receiver.** Exchanged, both compile, and only tests tell.
- **A scan of the input before a pass over the input** is worth folding into it, where the pass has its vectors in hand: 4 instructions a block for 11, and a text that's larger than the cache is read once.

## A file written in no order (2027-01-01)

Numbers: `BytesCompression/RESULTS.md`, 2027-01-01, "in no order".

- **Time `close` too.** Writes that come back at once aren't free: pieces of 1 or 4 MiB from ten places cost 0.11 s in `pwrite` and 0.5 in `close`, where from the start they cost 0.5 and nothing. In a pipeline the first is overlapped with the decoding, the second never is. It looked like slow decoding until the calls were timed apart.
- **Whole clusters of 8 MiB, at their multiples, go to the disk as they're written**, in any order. macOS gathers smaller writes, in 8 places at most.
- **An order that isn't needed costs memory first and time second**: blocks that waited for their turn took their whole size. Ask what the consumer can do before sizing the slots.
- **What a budget counts and what's allocated have to be compared by a test.** Both defects that a review found in this one's (18.8 GB for a budget of 2) were a size worked out in one place and a window made in another, from other numbers. A count of what was made, beside what was counted, and files that lie, would have shown both.
- **A claimed size that only sizes memory is harmless when it's bounded; one that says where to write isn't.** Believe it as far as the stored bytes can decode to, and know the format's most: 7,090 for LZMA.
- **An order that's gone takes its guarantees along**: what a file replaced stayed until its first megabytes had proved right, as long as they came first.
- **Shared pools encode an order.** `AsyncSegmentBufferPool` keeps consumers that take segments in order from waiting for ever; without that order a plain pool needs fewer buffers and no turns.
- **Compare errors, not only bytes, when a second decoder of a format takes over**: changing every byte of one small block three ways, and cutting it at every byte, against the old decoder found a chunk running into the block's check reported as another error. No test that only decodes shows it.
- **Every check type, "none" too**: a block without a check or padding ends with its last byte of data, and a decoder that asks for more input before it looks at what's next calls it cut short.
- **A class's failing initializer makes the object first**, and its properties' initial values: two mallocs for every file that it then refuses, which a threshold found (`CompressedFile-xz-32MiB-serial`, 60 by its limit, up to 66). A static `make` that decides before there's an object costs none.

## What a launch costs, symbol by symbol (2027-01-01)

- **A launch is mostly dyld looking up symbols**, before `main`. M instructions of `--version`, by programs that stop after each stage (a C program with the same libraries; one that also names the same symbols; the tool
  with `mov w0, #0; ret` written over its `main` and signed again, which works on a released binary too):

  | | swing (1) | swerf 1.0.0 | swurl 1.0.0 | unwrap 1.6.0 |
  |---|--:|--:|--:|--:|
  | A C program that returns | 8.3 | 8.3 | 8.3 | 8.3 |
  | Its 12 to 15 libraries loaded | 1.3 | 1.6 | 1.7 | 1.8 |
  | **Its symbols looked up** | **12.4** (870) | **17.4** (1,193) | **15.8** (1,059) | **25.0** (1,645) |
  | The program's own pages and the rest before `main` | 0.4 | 0.5 | 0.6 | 0.9 |
  | `main`: arguments, printing, ending | 2.8 | 3.2 | 4.9 | 6.9 |
  | Together | 25.3 | 31.0 | 31.4 | 42.9 |

  (1) Built without the compatibility library below, so 0.3 M less than 1.0.0.

  An empty Swift program is 8.5: the runtime by itself is nearly free. Page faults are 300 to 400, a C program's 198.
- **What one costs depends on where it is** (`dlsym` of each, 64 times, by the process's instruction counter): libswiftCore's 7 to 17 K instructions, 11 on average. libSystem's are searched for in its libraries one after
  the other: `dispatch_*`, `dlsym` 15 K, libsystem_c (`memcpy`, `getenv`, `time`) 28 to 35, `getaddrinfo` 50, `malloc_size`, `free` 53 to 57, **the kernel's calls (`close`, `read`, `socket`) 64 to 70, and pthread's and
  `os_unfair_lock_*` 72 to 74**. One system call nobody else uses costs a launch as much as six of Swift's symbols. unwrap's 79 of those were 5.5 M, 13% of its launch.
- **Swift's are mostly conformances, once for each protocol**: the first type of ours that is a `Collection` names 24 requirement descriptors, `Sequence` 10, `BidirectionalCollection` 8, `RandomAccessCollection` 6,
  `OptionSet` with `SetAlgebra` 24 (30 symbols in all), `KeyedDecodingContainerProtocol` 44 and the encoding one 43, the unkeyed ones 42 and 41, the single-value ones 19 each. The second type costs nothing more. So a
  protocol is worth removing only from everywhere. The argument parser's one `OptionSet` and one `RandomAccessCollection`, both internal, were 90 symbols and 0.9 M of each of our tools.
- **Linked isn't used, and the records keep it**: swiftc lists every type and conformance in sections the linker may not touch, so BytesJSON's `Encoder` and `Decoder` were in swerf and unwrap, which use neither, with 160
  symbols and 1.8 M. `-conditional-runtime-records` is meant for that, and did nothing when tried before because it speaks to LLVM's optimizer, not to the linker: **with `-lto=llvm-full` it works**. swerf 1,193 → 888
  symbols, 31.0 → 26.9 M, 2.5 → 1.6 MB; unwrap 41.1 → 36.5 M. `-enable-llvm-vfe` and `-wme` on top: 7 symbols, and they break the macro plugin, which gets the same flags. Not used.
- **The default build system undoes it**: SwiftPM's (6.4) links each module by itself with `ld -r` first, and that writes every symbol of it into `llvm.compiler.used`. 865 symbols, not 765. `--build-system native` hands the linker
  the modules as compiled; it's deprecated, so `Tools/tests/run build-cli` says when something changes. LTO's object file has to be kept for `dsymutil` (`-object_path_lto`).
- **LTO left the codecs' speed alone** (11 archives with `unwrap test`, −8 to +1% instructions, cycles within 2%). By 28 archives later that day: 25 up to 7% faster, two level, and StuffIt X's Cyanide 5% slower, its loop laid out with 270 instructions for 248, whatever was kept out of line (`Unwrap/COMPARISONS.md`). The constant-time gates hold on an LTO build: all 63 rows (two crossed their limits once each at load 36, and were within
  them with 15 repeats, as on the plain build). `SecretScan` exits 0.
- **One `as? any P` can cost a tenth of a launch.** The runtime's first question about a conformance that isn't cached sets up its tracing log (`swift::runtime::trace::setupLogs`, `os_log_create`, which asks XPC about the program's bundle):
  8.8% of swing's launch, 1.2 M instructions, for the parser asking whether `Options` is a command, which the compiler knew. swing, swerf, and swurl make no such lookup now. Creating the first task does the
  same for the concurrency library (6.8% of unwrap's): an `async` main pays it.
- **See where a launch goes with Time Profiler over a loop of launches**: `xctrace record --all-processes` for 5 s while a program starts the tool again and again, then the stacks of every process of that name added up. lldb with a breakpoint
  on `swift_conformsToProtocolSlow` names each lookup.
- **A package without `platforms:` is built for macOS 12, and brings `libswiftCompatibility56`** into the program: C++'s library, weak definitions, six libSystem symbols, 0.3 M. `-runtime-compatibility-version none`.
- **Overlays that nothing uses are still loaded** (`swiftObjectiveC`, `swiftXPC`, `swift_Builtin_float`, weak, by a symbol each module has): 0.1 M each. `-Xfrontend -disable-autolink-library -Xfrontend NAME`.
- ld has `-lazy_library` and `-lazy-l` (macOS 27: `LC_LAZY_LOAD_DYLIB_INFO`), not in its manual. Not for libSystem, whose `__dyld_lazy_load` it needs. Not tried on another.

## Other allocators under Swift (2027-01-01)

- **Swift allocates with `malloc_type_malloc`** and its relatives (`swift_slowAlloc`, `swift_allocObject`; C compiled for macOS 27 does as well), and the system answers with xzone malloc. Nothing in the environment brings an older one back:
  `MallocNanoZone=0` turns off its per-CPU path, `MallocSecureAllocator=0` and `MallocXzone=0` do nothing.
- **There are two ways to put another under it.** Registered as the default zone (`malloc_zone_register`, then the old default unregistered and registered again): works linked into the program, signed and hardened, and mimalloc and jemalloc do it
  themselves. Or interposed, for which it must be a library of its own that the program loads. Setting `DYLD_INSERT_LIBRARIES`, as these tests did, isn't open to a hardened program.
- **snmalloc and rpmalloc don't go under Swift as they are**: snmalloc 0.7.6 keeps its state in thread-local variables, which dyld makes with `malloc`: endless recursion as a zone. rpmalloc 2.1.0 interposes `malloc` but not
  `malloc_type_malloc`, and can't be a zone, as it can't tell whose memory a pointer is.

  | | System | mimalloc 3.7.3, zone | the same, interposed | jemalloc 5.4.0, zone |
  |---|--:|--:|--:|--:|
  | JSON values as trees, 20 files, mean GB/s | 0.847 | 0.860 | **0.930** | 0.773 |
  | `unwrap list -l`, 6,649 entries, M cycles / MB | **46.2** / 4.6 | 57.6 / 14.5 | 60.3 / 9.3 | 48.3 / 5.8 |
  | `unwrap extract`, the same ZIP, s / MB | 0.169 / 89.6 | 0.190 / 105.5 | 0.167 / 95.2 | 0.164 / 97.7 |
  | the same tree as `.aar`, s / MB | 0.190 / 146.8 | 0.223 / 165.6 | 0.203 / 157.1 | 0.199 / 154.7 |
  | `unwrap test vtk.7z`, s / MB | 0.643 / 39.5 | 0.633 / 49.6 | 0.645 / 41.1 | 0.637 / 40.8 |
  | swurl for tasks, HTTP/2, 100 at a time, M cycles a 2,000 (medians of 5) | 123.8 | 115.3 | **109.3** | 114.4 |
  | swurl in parallel, HTTP/1.1, 16 at a time, the same | 65.6 | 65.9 | 73.5 | 72.7 |
  | 8 MB allocated, touched, freed: µs, faults | 8.7, 8 | 8.8, 7 | | 385, 512 |
  | 64 MB, the same | **79**, 64 | 1,909, 64 | | 3,219, 4,096 |
  | A launch, M instructions / ms | 8.2 / 1.55 | 12.2 / 1.93 | | 12.4 / 1.95 |
  | Size of a program, KB | 17 | 383 | | 498 |

- **None is worth shipping.** As a zone, the only way without a library beside the program, mimalloc gives 1.5% on trees of JSON and 7% of cycles on one network row, costs every launch 4 M instructions and 0.4 ms (a fifth of swing's launch after this
  work), and more memory in every row. What's lost: what xzone malloc does for safety (blocks of different types kept apart, freed ones zeroed), and
  `leaks` and `heap`, which see nothing of it (999 leaked blocks: "0 leaks").
- **For large blocks the system's is the best**: it keeps a freed one and gives it back with its pages (64 MB in 79 µs, where `mmap` takes 3.2 ms and 4,096 faults). That's why decoders make their windows with `malloc`, and why the
  footprint stays up after one is freed (2^32's section).
- **What helps whoever allocates is fewer**: swurl's client for tasks made 29 mallocs a request, 15 of them because the response took its fields and body from the gatherer, which then emptied its own copies, and `removeAll(keepingCapacity: true)` of an
  array that's shared allocates as much again at once. Now it gives them away and makes room once. See `swurl/RESULTS.md`.

## Scalar and vector units at once (2027-01-01; Apple M3 Ultra; `Bytes/Benchmarks/RESULTS-ecc.md`, `RESULTS-rsa.md`)

- **When one kind of unit is the bound, ask what the others do meanwhile.** X25519's ladder was within a third of its multipliers' bound, and the record said what's left is scheduling. Giving half of the work to the vector units took 26% off.
- **LLVM begins a sum with what comes last.** z₁ = (ten products) + (the carry of z₀) became a chain that starts with the carry, so every column waited for the one before: 366 cycles against 223. Put a sum through an empty `asm` (`bytes_in_register_…`) before its carry is added.
- **Two computations in turns need something that holds them in turns.** LLVM's scheduler gathers each one's instructions again. An empty `asm` with values of both as operands, in and out, orders them without an instruction or a dependency in hardware. What's before it must have its results among the operands, or it doesn't count as before.
- **The place of work that waits matters too**: the same instructions in another order of turns were 164 to 178 cycles a step. Try orders with a script that takes seconds, not with the package's build.
- **A load that spans two recent stores waits for both to leave the core**, and since stores leave in order, for everything before them. It doesn't show in instruction counts or in a latency model; an IPC far below the ports' bound with nothing else wrong is the sign.
- **Measured here**: `smlal`, `ssra`, `mla`, `shrn` 3 cycles, also from the sum; `add`, `and`, `ext`, `trn`, `uzp`, `sshl` 2; between general and vector registers 5 each way, with an insert 7; `extr` and `bfi` one a cycle; about three instructions a cycle that read or write the flags.
- **A model of the core from `objdump`'s loop** (100 lines of Perl: latencies, ports, window) names the critical path in a second. It was 3 to 20% too optimistic, the more so the more flags and multiplications the code had; use it for which dependency to cut, not for how much.
- **Montgomery with limbs without carries**: pick a multiple of the modulus that's −1 modulo as many limbs as a pass clears. The multiples are then the columns' own low bits.
- **A larger workspace moves what it calls further down the stack.** Two numbers a vector and limbs of 28 bits took RSA's deepest frames from under 48 KB to 62 KB, past what `erasingDeadStack(depth:)` erases, with every test passing. Run `SecretScan` after any change to an operation's buffers, and compare with an older build's output.
- **Arm's list of data-independent instructions has gaps**: look an instruction up before it touches a secret.

## Tasks that run where their bytes arrive (2027-01-01; `swurl/RESULTS.md`, `WebTransportComparison/RESULTS.md`)

- **Compare runtimes before comparing code.** "Ours from tasks takes 2.5 times Rust's CPU" was ours on many threads against theirs on one; on several, theirs took 2 to 6 times ours for the same echoes. What a client like that needs is a `TaskExecutor` on the thread that has the sockets (`LoopJobs`, BytesSockets), not faster code: 46 → 13.5 µs, with 42% fewer instructions and twice as many a cycle.
- **A loop that also runs tasks has to stop by the clock, not by a count.** 256 jobs a turn looked like nothing, and one task that worked for 50 µs and yielded held every socket up for 12.9 ms. 200 µs a turn costs nothing that could be measured. (From the second job on: a small request's one job needs no clock.)
- **Whoever skips a wake-up because it's on the loop's own thread relies on the loop looking once more before it waits.** So nothing between that look and the wait may resume a task or let go of a user's object; say so where the next one would add it.
- **A class's computed list, sorted, under a question with one answer** ("is anybody here still reading?") is work squared once a hundred ask it. It was 30% of a profile and in nobody's benchmark, since 16 at a time don't show it. Look at inclusive time with a hundred at a time.
- **Fewer mallocs aren't less time.** One shared default in place of seven small objects was no faster on one thread, and 11 times slower on eight, which all count the same references. Measure what replaces a malloc on several threads.
- **A `_read` with two `yield`s isn't inlined** (Swift 6.4.4), and its frame can be a malloc of its own. One `yield`, or a getter.
- **A random test that bounds time fails by chance**: count how often the bad case comes before looking for the bug. A fifth lost each way, two packets a probe, seven probes in 30 s, thousands of seeds: about once. The trace took ten minutes, and showed every timer going off. Then take the limit out of the test, so that the real defect (a client that goes quiet) still can't pass.
- **Little Snitch also holds back link-local addresses** (`fe80::1%lo0`) for a program it doesn't know: swing's `answers(_:)` fails in a new clone, and passes in the tree.

## SwiftPM's program in an Xcode app, by a script target (2027-01-01; `Unwrap/Scripts/build-tool`)

The app's `unwrap` is built by SwiftPM now, since Xcode's own link of a package keeps what nothing uses ("What a launch costs, symbol by symbol").

- **A script phase's folder inputs are only the folders themselves**: a change inside one doesn't run the script. `USE_RECURSIVE_SCRIPT_INPUTS_IN_SCRIPT_PHASES = YES` has it look at everything in them (an edit, a new file, and a
  deleted one each ran it once; no change, never). List `Sources` and `Package.swift`, not the package's folder, whose `.build` changes with every build.
- **An app waits for a script in a target it depends on before it compiles anything**, parallel as Xcode is otherwise: 71 s with nothing else running. `EAGER_COMPILATION_ALLOW_SCRIPTS = YES` on the script's target lets it compile meanwhile; only the copy into the
  app waits.
- **Xcode signs what it links, not what a script makes**, and doesn't say so. In a target of the type `tool` the script has `EXPANDED_CODE_SIGN_IDENTITY` and the flags to do it with. It makes no dSYM either, nor an archive's link from `BUILT_PRODUCTS_DIR`.
- **SwiftPM under Xcode takes its settings for its own** (`SDKROOT`, `TOOLCHAINS`): run it with `env -i` and the few variables it needs. Homebrew's folder among them: without `pkg-config` SwiftPM warns of a library some tests use.
- **A list of inputs kept by hand goes stale without a word**: the script works out which packages the program needs from the manifests and fails if one isn't listed.
- **Linking the whole program takes a minute on one core** (65 s for `unwrap`'s 61 MB of code, whatever changed). Worth it for a program that's measured or given to somebody, not for every Debug build: those have a debug build of it, 3 to 5 s.
- **Xcode 27's JSON project**: `"kind": "script"` takes `shell`, `script`, `input-paths`, `output-paths`, `input-file-list-paths`. Keys it doesn't know are ignored, so a misspelled one only shows in the build ("does not specify any outputs"); values it doesn't know are errors
  with their place, by `xcodebuild -list`.

## Why Swift programs are big (2027-01-01)

Numbers, every variant, and what to do: `Writeups/Binary-Size-2027-01-01.md`. The tool: `Tools/binary-size`.

- **Look at copies, not at functions.** `nm` shows 20,000 functions of a few KB and nothing to blame. Added up by the function in the source, 42% of `unwrap`'s 10 MB of code was further copies: specializations, times the parts
  an async function is cut into at every `await`. A walker of headers, generic over its source and its sink, came in 13 versions of 10 parts: 665 KB. Not specializing nine such functions took 2 MB off and no cycle was
  lost. Generic code that handles headers, entries, or settings wants one version; only code that handles bytes needs its types known.
- **An opened existential keeps the unspecialized version alive** beside all the specialized ones, and may be the only one that runs: one
  source handed out as `any` and every copy for a concrete one was dead weight. Ask which version runs before keeping any for speed.
- **To have a generic function once, call it as a requirement of an `any` protocol**: a generic method behind a witness can't be
  specialized, by the language and not by an attribute. What makes the value (`walker(files:)`) must be `@inline(never)`, or the optimizer sees its
  type. `codegen-gates`' `shared` checks it, in the packages and in what's released; `Tools/calls` can't, as async calls go through pointers.
- **An `async` call costs a frame of the task's allocator, two behind a witness** (330 instructions an entry for two calls). A requirement
  that never waits is a plain function; a sink that never waits has plain functions for the `async` requirements too, which Swift allows.
  That made the shared walkers 3 to 8% faster than the specialized ones had been.
- **Half of an async program's code has no source line**: releasing and destroying, repeated at each exit, throw, and suspension. A `deinit` or a release that's `@inlinable` is inlined at all of them.
- **Typed throws call a hook at every `throw`** (`swift_willThrowTyped`, 373 KB here); 6.4 also asks for the version of macOS first, whatever the deployment target (6.5's snapshots don't). A `Result` has neither.
- **`-Osize` belongs on modules, not programs**: on everything it cost bzip2 45%; on the containers and Disk, 1% of the codecs' cycles and nothing measurable in extractions, for a fifth of the program.
- **LLVM's outliner** (`-Xlinker -mllvm -Xlinker -enable-machine-outliner=always`) takes 20% off the file and 1% off the download: what it finds twice, gzip finds too. Say which size is meant.
- **Xcode's `strip` empties the export table and leaves its bytes** (721 KB in Unwrap): a program that nobody links against has `LD_EXPORT_SYMBOLS = NO`, on its own target only, or packages' macros don't link; and only where it's stripped
  (`$(NAME_$(DEPLOYMENT_POSTPROCESSING))`), since a test bundle links against the app's exports.
- **An Icon Composer icon brings a 1,024-pixel bitmap for the App Store**, twice, unless `ASSETCATALOG_COMPILER_SKIP_APP_STORE_DEPLOYMENT = YES`: 2.2 MB. Comparing icons by program needs the app registered with
  LaunchServices: until then every size is the placeholder, and placeholders compare as equal.
- **Link-time optimization does nothing for an app whose packages Xcode links one by one first** (`ld -r`): everything public is kept by then. `-internalize-at-link` breaks those links.
- **A C function put in the place of a runtime's in LTO is only inlined if it has the symbol's own name**: with an `asm` label it's another name in the merged module, and stays a call.

## Fixing what a survey of the network stack found (2027-01-02)

The list: `Writeups/Network-Survey-2027-01-01.md`. What was learned while 41 of its items were fixed.

Locks and waiting:

- **Never resume a task with a lock held that its cancellation handler takes.** `withTaskCancellationHandler` runs the handler with the task's status locked, and resuming takes that lock: two threads, each with one and waiting
  for the other, and every WebSocket of the process stands still. Take the continuations out of the lock as a value and resume them after it. With `Mutex`, the standard library's noncopyable `Continuation`, and a list that gives them
  away whole (BytesWaiting's `WaiterQueue`), the compiler refuses the version that can do it wrong.
- **What a `Mutex` can't hold shows what was shared by habit.** Of 28 `@unchecked Sendable` in SwurlCore, half had no reason but their `os_unfair_lock`. The others have one, and say it: a lock taken in one function and let go of in
  another, one lock for two types, an object handed from thread to thread. The library that `Mutex` needs was linked already, by `Atomic`.
- **ThreadSanitizer can't see a task that's resumed before it has suspended**: it goes on with no job, and what the other thread wrote before `resume(returning:)` looks like a race (fifteen lines without any code of ours say the same). A result that's kept in a `Mutex`, with a
  continuation that only wakes, is in order for it too, and hides no real race as a suppression would.
- **A class costs every program that links its module, used or not**: it's in the list of classes, which the linker never drops, and what its methods import is looked up at each launch. Two classes more in BytesSockets cost `swing`, which has no
  tasks, 24 symbols and 0.5 M instructions of 21. What only one client needs goes into a target of its own (BytesSocketsAsync), not into the module that all have.
- **A time that means "never" needs somebody who takes it back.** The client looked at silent connections at the earliest of their times; once that was `.max`, what a server said was noted for the next look, which never came, and a network that went away
  then was noticed by nobody. A test that failed once in twenty runs on a busy machine was this, not the load: find out why before calling a test flaky.
- **Counting a file's changes goes before reading what's known of it.** A snapshot read first and counted after loses what another client wrote in between, and the next write makes that final.
- **Values that come back from another thread are returned, not written into captured variables**: a `@Sendable () -> Result` and a `takeResult()` that's `nil` until the thread is done need no comment to be safe.

Descriptors:

- **A program can be started without descriptors 0, 1, or 2**, and then the first thing it opens is one of them: its progress meter goes into its own connection. Open `/dev/null` on the missing ones before anything else
  (`FileIO.openStandardDescriptors`).
- **macOS says once that a named pipe's last writer has gone**, to one `select`, and afterwards a `read` says 0 and a new `select` waits. Who watches one remembers the answer.
- `select` with descriptors over 1,023 is `select$DARWIN_EXTSN` with a set as large as needed: reached by `@_extern(c)` with that name, as Swift's import has the limited one.

Tests:

- **A timer that's right for the network fails on a busy machine**: a client that tries again beside a silent socket after 150 ms made seven connections instead of six at a load of 50. Where a test counts what a client does, the
  timer is a parameter and the test turns it off. And one `#expect` for each condition: three in one said only that something was wrong, for weeks.
- **Late isn't yet busy: measure the thread's CPU time beside the clock.** An acknowledgement that should take 10 ms took seven seconds under ThreadSanitizer. A thread that only slept and looked at the clock was never late, so the machine wasn't the reason; the thread that all
  sockets share stood still for 4.6 s with no CPU used, at the lock of one WebSocket whose task was encrypting a large message. In production that's a closure that takes its time with a message, and every other WebSocket of the process waits for it. A thread
  that serves many tries a lock, and leaves word for who has it.
- **A freed port is anybody's, in the test beside it or in another process**: of four suites at once one connected to another's server, which never says a thing, and both waited for five minutes. A test that wants to be refused keeps the port: TCP bound and not listened to, UDP
  bound and connected to a port where nobody is (the kernel refuses everybody else's datagrams, macOS 27.3.1).
- **Two kinds of durations, with nothing in between, are a timeout**: 10 s or 42 s was QUIC's idle time of 30 s behind an acknowledgement that nobody was left to send.
- **Four copies of a suite at once find what one doesn't** in an evening: each of these failed once in ten to thirty runs, and was a fault of the client's or the test's, none "load".

Secrets:

- **Ask the memory, not the code.** A list of four places that cleared a head missed the user's own `Authorization` line; a search of the process's memory (`mise run scan` in swurl) found what each of sixteen ways of sending credentials
  leaves, in four seconds. Turn the clearing off once to see that the search finds it.
- **A budget of work counts what the work costs, not how often it's begun.** Comparisons of names were limited to 250,000, each of which could read 60 KB again: 100 KB of certificates from anybody, before any signature, kept a core busy for seven seconds.
  Check a structure's form once, and charge the bytes of what each step reads.
- **A buffer that grows leaves its contents behind.** Reserve all of it before the secret goes in, or clear the old memory.

Swift 6.4.4:

- **Marking a function `@unsafe` makes the compiler list every use**, and its warnings say where `unsafe` is missing: a script can write the 110 marks, and only the reasons are left to think about. Looking for each reason found one that didn't hold: a parser
  that remembers where it stopped, given other bytes the next time, made a slice that ended before it began.
- **A closure literal with `throws(E)` crashes the compiler** (IRGen, without optimization) where a closure that throws anything is wanted. Leave the annotation out.
- **SwiftFormat's `redundantSelf` also drops a `self.` that a tuple's assignment needs** (`(until, self.changeCount) = …` beside a local `changeCount`): another name for the local, and a build after every formatting.
- **A look into a large optional copies all of it, also when it's `nil`**: `proxy?.tunnels` on a property of 333 bytes is a `memcpy` to the stack and a look at the copy's tag, 100 instructions for a yes or no. A second such look, for credentials in a
  proxy's headers, made a request's head 9% dearer. The answers that are asked for each time are kept beside the property by its `didSet`: 2,609 instructions, fewer than before there was a second question (2,662).

Sandboxes and signing:

- **The `hardened-process` entitlements cost a launch nothing** and give a program the hardened heap: five keys that aren't restricted, so an ad-hoc signature may have them too, and tests can run the program as it's released
  (`Tools/lib/hardened-process.entitlements`).
- **`hdiutil info` can list a detached image for some seconds** (macOS 27.3.1; its mount point's folder had been renamed), its devices gone at once. A check waits for the list, or looks at `/dev`.

## A library's own ways (2027-01-02)

Items 42 to 49 and 51 to 53 of `Writeups/Network-Survey-2027-01-01.md`. A review of the plan, before any code, found the worst of what follows.

What a caller is told:

- **"May I try again?" is about all that was sent, not the last request.** A POST that was answered with a redirect whose target isn't there fails with "couldn't connect", and was paid for. The state is counted over hops and tries, taken back only by the server's own word, and stored as the exception
  ("never sent"): an error that's made anywhere else then says "maybe", which is never wrong.
- **A property for the method makes what was a command's business everybody's.** `-X GET -d` was a POST with another word; `method = .get` with a body would have sent the body without a length, and the server have read it as the next request. One function decides whether there's a body, for the
  head and for what's sent.
- **Text that programs put into a head is checked where the library takes the request**, once, for all fields; not in each setter alone, which somebody passes by, and not in the writer, which the command uses too and where curl sends what was typed.
- **An event stream's ID counts from its empty line on**, not when it's read: the one of a block that was cut off would skip that event for good (WHATWG HTML §9.2.6).
- **Examples in documentation are compiled** (`DocumentationTests.swift`, as they stand in the article): the first run found one that wasn't Swift any more. And `docc convert --analyze` found links to four things that were never public, and a promised error that doesn't exist.

Sharing among threads:

- **Who waits for somebody else's work brings their own queue.** Each asker of the name service waits on an `EventQueue` of theirs with their own deadline; the service and an abort each wake it by one call. No lock is taken under another, and nobody's time counts for anybody else. The queue leaves the
  service's list, with its lock, before it goes.
- **"Nothing left to do, I end" is decided with the lock that takes new work**, and whoever comes after it starts another thread.
- **A connection that lives longer meets its server's end.** As long as each helper thread had a name service of its own, its connection was always new. A shared one needs what the client's connections have: doubt about silence, and one more try on a new connection.

Structures (Swift 6.4.4):

- **A structure whose initializer calls its own mutating functions is copied on the way out**, with all it holds: `Hop` cost each request 640 instructions that way. `~Copyable` stops it, and says where a copy is meant.
- **State that's changed and put back is a structure of its own that's made anew.** Three "usual" values, and two bugs, went with `Hop`. Members without defaults make the compiler ask for a new one wherever it's made; a test that changes each member by a key path, and a mirror that counts them, do it where the
  compiler can't.
- **A closure can't take a noncopyable value along, a `Mutex` can**: `Mutex<Parts?>` with the loop and its handler, taken once by the thread, needs no `@unchecked`. For a generic handler the thread gets an existential with one method: a closure that names the generic type captures its metatype, which isn't `Sendable`.
- **A library that grows costs the command's launch, if little**: 15 symbols more were looked up with all of this, for 0.27 M instructions (1%). Five went again: four were a string trimmed with `reversed()` (bytes do without), one a class
  that's generic over a sequence. That saved nothing measurable, and the symbols of `AsyncSequence` stayed: no code calls them, only tables name them. Compare `nm -u` of the released build before and after, and the instructions too.

What the code's own review found (11, all confirmed by a test that failed first):

- **What's handed on at a response's head must not be handed on again at its end**: cookies stored twice brought a session back that somebody had logged out of meanwhile.
- **One question for many askers needs a time of its own.** Without one, a question that got stuck was inherited by everybody who asked for that name later; with the first asker's, others fail for that one's impatience.
- **"All of it has come" isn't "all of it was read".** A body's `cancel()` did nothing for what was still in the reader's buffer: the end is when the reader was told so.
- **Two ways to read one stream share one buffer and one parser**, kept with the stream, not with each iterator: who stops and goes on otherwise loses what was read ahead.
- **Closing has to end what's only being made, too**: a connection in its handshake kept its thread and socket though nobody was left to use it.

Tests:

- **Each test in a process of its own, all at once** says in 15 seconds which of sixteen hangs, where the whole suite only says that something does.
- **A kept connection takes the next request along, in a scripted server too**: a script that's over reads on and answers nothing. The last answer says `Connection: close`.
- **Tests that are skipped without their servers pass without them**: three that broke were found by the run that has them (`mise run test`), not by `swift test`.
