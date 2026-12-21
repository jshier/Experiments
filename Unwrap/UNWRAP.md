# Inside Unwrap: an archive app and a command-line tool that share one fast engine

Unwrap is a macOS app that replaces Archive Utility, and `unwrap` is a command-line tool inside it. Both open the same
archives, in every format the repository's Native packages read, entirely in Swift: ZIP, 7z, RAR, StuffIt, Apple
Archive and Apple Encrypted Archive, Xcode's `.xip`, XAR, tar, cpio, the single-file compressors, and the classic Mac
encodings. The app expands an archive beside itself, or opens an **inspector** that draws the archive's contents as a
map you can zoom into byte by byte. The tool does the same from a shell. This document explains how the pieces fit,
why the app's windows stay smooth with an archive of 167,552 entries, and why the tool runs several times faster than
the tools it replaces.

**Who it is for.** You write Swift, and you have used SwiftUI enough to know a `View` has a `body`. Everything past
that is built from first principles here: what makes SwiftUI redraw, which thread runs what, why a list can cost more
than the rows it shows, how a process's launch costs instructions before `main` runs, and how a program that writes a
hundred thousand files decides how many of them to write at once. No knowledge of archive formats is assumed.

**Where it comes from.** Every example is from the repository: the app in `Unwrap/Unwrap/`, the shared layer in
`NativeArchives/Sources/`, the formats in the `Native*` packages, and the writing layer in `Disk/`. Every number is from
the measurements in `Unwrap/RESULTS.md` and `Unwrap/COMPARISONS.md`, or from the investigations recorded in
`LESSONS.md`. The sibling documents cover the layers underneath: [APFS.md](../Disk/APFS.md) explains the file system
and how Disk writes a tree, [CONCURRENCY.md](../Bytes/CONCURRENCY.md) the Swift concurrency the decoders and writers
run on, and [OPTIMIZATION.md](../Bytes/OPTIMIZATION.md) the Bytes APIs and codecs that decode the formats. A part of
this document revisits the architecture of the app's earlier name, Nunarchiver, which was written up on 2026-11-19; what
is still true is kept, and what changed is updated.

**How to read it.** Each term is in **bold** where it is defined, and the [Glossary](#glossary) collects them. Every
number is followed by an HTML comment naming its source, which rendered Markdown hides and the online page shows on
request. The online page draws the figures as interactive diagrams you can step through; in the Markdown, each figure
has a text version in its place.

**The machine.** Unless a section says otherwise, numbers are from an Apple M3 Ultra (24 performance and 8 efficiency
cores, 256 GB), macOS 27.3, release builds, with the Xcode 27.3 toolchain. A few older rows are from macOS 27.2.1 on the
same machine, and each says so.
<!-- src: sysctl -n machdep.cpu.brand_string hw.perflevel0.physicalcpu hw.perflevel1.physicalcpu on the authoring machine (Apple M3 Ultra, 24, 8); Unwrap/COMPARISONS.md "2026-12-19: archive inspection, the selection followups, and the `.aea`'s mapping" (M3 Ultra 24P+8E, 256 GB, macOS 27.3 (26C62)); Unwrap/RESULTS.md "2026-12-13: 1.2.0 against 1.1.2" (macOS 27.2.1 (26B131)) -->

## Contents

- [1. What Unwrap is](#1-what-unwrap-is)
  - [1.1 One engine, two front ends](#11-one-engine-two-front-ends)
  - [1.2 What an expansion does, as Archive Utility does it](#12-what-an-expansion-does-as-archive-utility-does-it)
  - [1.3 The headline](#13-the-headline)
- [2. Architecture](#2-architecture)
  - [2.1 The layers](#21-the-layers)
  - [2.2 The formats and the shape they share](#22-the-formats-and-the-shape-they-share)
  - [2.3 NativeArchives: `Archive` and `ArchiveReading`](#23-nativearchives-archive-and-archivereading)
  - [2.4 Disk: writing the tree](#24-disk-writing-the-tree)
  - [2.5 The pipeline inside a format: chunks, a walker, and
    writers](#25-the-pipeline-inside-a-format-chunks-a-walker-and-writers)
  - [2.6 The command: one library, two executables](#26-the-command-one-library-two-executables)
  - [2.7 The app: features, clients, and windows](#27-the-app-features-clients-and-windows)
  - [2.8 What changed since the Nunarchiver page](#28-what-changed-since-the-nunarchiver-page)
- [3. How the interface stays fast](#3-how-the-interface-stays-fast)
  - [3.1 What SwiftUI does, and what it costs](#31-what-swiftui-does-and-what-it-costs)
  - [3.2 The rule: the main actor draws, nothing else](#32-the-rule-the-main-actor-draws-nothing-else)
  - [3.3 The inspector's document](#33-the-inspectors-document)
  - [3.4 The map: a treemap built off the main actor](#34-the-map-a-treemap-built-off-the-main-actor)
  - [3.5 Drawing: one canvas, three paths per color](#35-drawing-one-canvas-three-paths-per-color)
  - [3.6 Live panning and continuous zoom](#36-live-panning-and-continuous-zoom)
  - [3.7 Gestures without conflicts](#37-gestures-without-conflicts)
  - [3.8 Hover, selection, and the second canvas](#38-hover-selection-and-the-second-canvas)
  - [3.9 The outline: what a `List` reads](#39-the-outline-what-a-list-reads)
  - [3.10 Tabs read only when shown](#310-tabs-read-only-when-shown)
  - [3.11 Progress without pushing](#311-progress-without-pushing)
  - [3.12 Search and selection](#312-search-and-selection)
  - [3.13 Measuring frames](#313-measuring-frames)
- [4. The command-line tool](#4-the-command-line-tool)
  - [4.1 What it does](#41-what-it-does)
  - [4.2 Launch cost](#42-launch-cost)
  - [4.3 Argument parsing](#43-argument-parsing)
  - [4.4 Parallel expansion, and several archives at once](#44-parallel-expansion-and-several-archives-at-once)
  - [4.5 Against the other tools](#45-against-the-other-tools)
  - [4.6 Where the margins end](#46-where-the-margins-end)
- [5. How it is built, tested, and released](#5-how-it-is-built-tested-and-released)
- [Glossary](#glossary)

## 1. What Unwrap is

### 1.1 One engine, two front ends

Unwrap began as Nunarchiver, a tool for Apple's `.aea`, `.aar`, and `.xip` archives, and grew into a replacement for
Archive Utility that reads every format its sibling packages implement. It is two programs built from one library:

- **The app** (`Unwrap/Unwrap/`, an Xcode project, TCA26 for its state) opens archives from Finder, a drop, or the open
  panel. It either expands them, as Archive Utility does, or opens an inspector window for the archive's contents.
- **The tool** (`unwrap`) is `NativeArchives`' `UnwrapCommand` library behind a five-line `main`, built twice: as a
  SwiftPM executable, and as the copy the app embeds at `Contents/Helpers/unwrap`, which Settings can install into
  `/usr/local/bin`. The two are the same code, and their output was compared for identical text, exit statuses, and
  trees over a set of archives.
<!-- src: Unwrap/RESULTS.md "2026-12-13: 1.2.0 against 1.1.2" ("One tool": the two mains are the same five lines; 8 archives x list, test, extract with -d, expand beside: identical stdout, stderr, exit status, and trees; 0 differences); PACKAGES.md "NativeArchives" and "Unwrap" rows -->

Neither front end knows a format. Both ask one layer, NativeArchives, to open a path, and it returns an `Archive` that
can extract, list, verify, and read entries, whatever the format. A new format adds an adapter to that layer, and the
app and the tool gain it with no code of their own ([section 2.3](#23-nativearchives-archive-and-archivereading)).

### 1.2 What an expansion does, as Archive Utility does it

Double-clicking an archive in Finder expands it next to itself, and the result has a particular shape that people
depend on: an archive with one top-level item expands to that item, and an archive with several expands into a folder
named for the archive. Names, permissions, timestamps, and extended attributes arrive as the archive stored them, and
the quarantine flag that Gatekeeper reads is set on what came from the internet. The work happens in a hidden staging
folder beside the archive, and the finished tree is moved into place at the end, so a failed or cancelled expansion
leaves nothing behind but a folder that is removed in the background.

NativeArchives' `ArchiveExpansion` does all of that on Disk's staging: it sweeps stale staging folders, stages,
extracts, publishes the result under the right name, and discards what a failure leaves. The app and `unwrap`'s default
command (`expand`) call the same function, which is why they give the same trees.
<!-- src: NativeArchives/Sources/NativeArchives/ArchiveExpansion.swift; PACKAGES.md "NativeArchives" row (`ArchiveExpansion` (Archive Utility's expansion on Disk's staging: sweep, stage, extract, `publishUnwrapped`, discard in the background)) -->

An expansion that crashes mid-way is handled too: the app keeps a journal of the folders it is expanding in
(`Application Support/Unwrap/Sweep Folders.json`) and sweeps them at the next launch.
<!-- src: PACKAGES.md "Unwrap" row (a journal of folders being expanded in, swept at the next launch after a crash or force quit) -->

### 1.3 The headline

Expanding Xcode 27.3 RC's two archives, the `.xip` (what you download from Apple) and the `.aea` (its encrypted-archive
form), 167,000 entries each, took Archive Utility 54 and 72 seconds, took Unwrap 11.5 and 9.4 to 9.8 seconds by wall
time around the whole launch, and took `unwrap` on the command line 10.2 and 8.2 seconds. The tool Apple ships for
`.xip` files, `xip --expand`, takes 47.5 seconds for the same archive.
<!-- src: Unwrap/RESULTS.md "2026-12-13: 1.2.0 against 1.1.2" ("Archive Utility on the RC archives": .xip 53.76-53.98 s against Unwrap open -W 11.49-11.63 s; .aea 72.16-73.05 against 9.42-9.82; macOS 27.2.1); Unwrap/COMPARISONS.md "2026-12-19: archive inspection…" (`unwrap` .xip 10.17 s, .aea 8.24 s; `xip --expand` 47.5 s (4.7x; 186 s CPU)) -->

The rest of this document is about why. The short answer has three parts, each a section below: decode on every core
and write to the file system only as fast as it can take files (sections 2 and 4), keep every thread that is not
drawing away from the main actor (section 3), and spend nothing before the first byte is read (section 4.2).

## 2. Architecture

### 2.1 The layers

Four layers sit between an archive's bytes and a window or a terminal. The lower layers know nothing of the ones above
them.

<!-- viz: unw-layers -->
The layers, from the bottom (a text version of the figure):

| Layer | Packages | What it knows | What it never knows |
|---|---|---|---|
| Bytes | `Bytes`, `BytesCompression`, `BytesCrypto`, `BytesAsync` | cursors, SIMD scans, every codec and cipher, waiting primitives | any archive format |
| Formats | `NativeZipArchive`, `Native7z`, `NativeRar`, `NativeStuffIt`, `NativeAEA`, `NativeMacEncodings` | one container's headers, entries, methods, encryption | the others, or any window |
| Disk | `Disk` | writing a tree: contained paths, staging, writers, metadata, `decmpfs`, quarantine, progress counters | what format the entries came from |
| NativeArchives | `Archive`, `ArchiveReading` adapters, `ArchiveExpansion`, `ExpansionAdmission`, `UnwrapCommand` | which format a path is, one set of options, results, and errors | how any decoder works |
| Front ends | the app's TCA26 features and windows; the `unwrap` executable | what to show, when | any format |
<!-- /viz -->
<!-- src: AGENTS.md "Repository" table and "Shared designs"; PACKAGES.md "NativeArchives", "Disk", and format rows -->

### 2.2 The formats and the shape they share

Each format package is a complete reader and extractor of its container, built on Bytes' cursors and BytesCompression's
decoders, with no use of zlib, libarchive, or any C library for the algorithms. They differ in what they read, but the
repository's "Shared designs" rules give them one shape so the layer above has no special cases:

- **Decoders** take their limits at `init` (a window or dictionary size past the limit throws before anything is
  allocated), take per-stream parameters in `reset(…)`, and decode with
  `decompress(_:into:) -> TransformProgress`. A call given input or room makes progress unless it returns `.needsInput`
  with fewer bytes unconsumed than a unit needs, so no driver counts stalls.
- **Extractors** embed Disk's `ExtractionSettings` rather than copying its fields, run through Disk's
  `Extraction.run`, report through Disk's polled `ExtractionProgress`, and make their failures the format's own with
  `EntryError.flattened`.
- **Answers agree across formats**: verification throws `.cancelled` when cancelled before every item was checked,
  never partial results that look clean; an unsupported method's error carries the method first and then the entry's
  name; an unsupported version is typed, and the archive layer reports it as unsupported, not damaged; a limit that
  needs more memory reads "needs more memory to decompress than allowed", never "corrupt".
<!-- src: AGENTS.md "Shared designs" ("Decoders share one shape", "Extractors share one shape", "Same answers across formats") -->

The shape is why `unwrap` and the app can treat a RAR set that spans seven volumes, an encrypted classic StuffIt
archive, and a ZIP with WinZip AES the same way: each is an adapter's three or four calls.

### 2.3 NativeArchives: `Archive` and `ArchiveReading`

`Archive` is the layer's public face. `Archive.open(_:credentials:)` detects the format (first bytes, then extension),
opens the matching reader, and returns an `Archive` whose `extract`, `verify`, `catalog`, and `read` do what their names
say. Behind it is one protocol, `ArchiveReading`, and one enum of readers:

```swift
package protocol ArchiveReading: Sendable {
    var format: ArchiveFormat { get }
    var knownEntryCount: Int? { get }
    func close()
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure]
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult
}
```
<!-- src: NativeArchives/Sources/NativeArchives/ArchiveReading.swift (trimmed) -->

Two details matter for performance. The first is `@concurrent`: a call made from the app's main actor would otherwise
run on it (a `nonisolated async` method runs on its caller's actor under the approachable-concurrency settings), so
every call that opens an archive or walks it says it never waits on the caller's actor
([section 3.2](#32-the-rule-the-main-actor-draws-nothing-else)). The second is typed throws, `throws(ArchiveError)`:
every entry point declares the one error type, an enum composed from each package's own error (`zip`, `appleArchive`,
`disk`, `credential`, `cancelled`), so callers switch over cases instead of casting an `any Error`. (The repository's
rule is to write `do throws(E)` where a `do`/`catch` would otherwise box; this document does not measure the cost of the
conversion between layers.)

`Archive.reading` is the only `switch` over the reader enum, which has one case per container:

```swift
package enum Reader: Sendable {
    case zip(ZipArchive, password: String?)
    case appleEncryptedArchive(AEAArchive)
    case appleArchive(AppleArchiveFile)
    case xip(XIPArchive)
    case compressedFile(CompressedFile)
    case stream(StreamArchive)          // a tar or cpio archive, plain or compressed
    case macEncoded(MacEncodedFile)     // MacBinary, BinHex, uuencode, AppleSingle
    case sevenZip(SevenZipArchive, password: String?)
    case rar(RarArchive)
    case stuffIt(StuffItArchive, password: String?)
    case xar(XARArchive)
}
```
<!-- src: NativeArchives/Sources/NativeArchives/Archive.swift (`Archive.Reader`, trimmed) -->

A new format adds its `Reader` case, its arm in `Archive.reading`, an adapter file (`ZipReading.swift`,
`RarReading.swift`, and so on), its `ArchiveFormat`, and its `ArchiveError` case. The app and the tool need nothing.

The layer also owns what is common to them: **credentials** (a password or key asked for once, the request carrying what
kind it is), `ExpansionProgress` (what a row of the progress window or a terminal shows, built from Disk's counters),
and the admission that decides how many expansions run together ([section
4.4](#44-parallel-expansion-and-several-archives-at-once)).

### 2.4 Disk: writing the tree

Decoding is rarely the slow part of expanding a large archive. A hundred thousand files cost a hundred thousand
creations, and APFS does those one transaction at a time. The Disk package is what turns a stream of decoded entries
into a tree on disk without ever starving or flooding the file system: it keeps every path inside the destination,
stages the tree and publishes it at the end, writes each file with one writer per job, limits how many writers are
inside the kernel at once, applies metadata in passes, and compresses transparently where Apple's own tools do.
[APFS.md](../Disk/APFS.md) is the document about that; two facts from it matter here. File creation on APFS peaks at the
number of performance cores in one cluster (6 on this machine) with nothing else running, so Disk caps the writers that
are inside the file system at about that width (5 lanes beside decoders, 6 for the passes after the walk) and lets the
rest of its tasks do CPU work: decoding and compressing.
<!-- src: AGENTS.md "Ground rules" ("File systems": APFS creation and links peak at a cluster's performance cores (6 on the M3 Ultra) with nothing else running, 5 lanes beside decoders; keep CPU work outside the file-system limiter) -->

Second, Disk reports progress as **polled counters**: an `ExtractionProgress` is a set of atomic integers (bytes
written, files finished, stage) that writers bump and anyone may read at any moment. Nothing is pushed to a UI, and
nothing uses Foundation's `Progress`. That choice is why the progress window costs nothing ([section
3.11](#311-progress-without-pushing)).
<!-- src: AGENTS.md (memory "Progress without Foundation Progress"; "Shared designs": Progress is Disk's `ExtractionProgress` (polled atomic counters), never Foundation's `Progress`) -->

### 2.5 The pipeline inside a format: chunks, a walker, and writers

The oldest of the format packages, NativeAEA (Apple's archives and Xcode's `.xip`), established the pipeline shape the
others follow, and the earlier Nunarchiver architecture page documents it end to end. It has three parts.

A **chunk source** decodes the archive into large buffers with many decoders. An AEA archive is cut into segments whose
table is known once the headers are read, so every decoder claims the next segment with one atomic add, reads it, checks
its MAC, decrypts, and decodes into a buffer. A `.xip` holds a pbzx stream of blocks whose sizes are known only by
reading each block's header, so one producer reads the headers and queues jobs for the decoders. Both publish into
numbered slots, and the consumer takes them in stream order. The decoders are child **tasks** of the call, not threads
the library starts: the earlier page described threads, and since then everything runs on Swift concurrency's
cooperative pool, with waits that suspend a task instead of blocking a thread
([CONCURRENCY.md](../Bytes/CONCURRENCY.md)).
<!-- src: NativeAEA/ARCHITECTURE.md "Chunk sources" and §9 ("There are no threads of the library's own: everything runs on Swift concurrency's cooperative pool… as child tasks of the call"); the earlier Nunarchiver Architecture page (artifact 623b0d38…, 2026-11-19), section 4 and 9 (threads, `--scheduler tasks`: since replaced) -->

A **walker** (the calling task) takes the chunks in order and parses entry headers in place: it hands the sink
a pointer into the buffer for each header and for each piece of a file's contents, and never copies a file's bytes. A
header that straddles two chunks is copied into a small carry region in front of the next chunk, so every header is
contiguous. The cpio walker that reads a `.xip`'s content turns each cpio header into the Apple Archive entry model, so
the extraction side never learns an entry came from a `.xip`.

A **sink** turns entries into work. For extraction the work is a job for a **writer** (one of Disk's 24 on Xcode's
archives), which compresses a file's bytes (for the file system's transparent compression) outside the file-system limit
and then enters it, a few writers at a time (6 was the width that measured best on this machine; the writers' lanes are
5 beside decoders), to create, write, and close. A job holds pointers into the decoded buffers and a reference count on
each buffer it points into. A buffer returns to the pool only when the walker has moved past it and every job pointing
into it has been written. That one rule bounds memory: decoders stop when the pool is empty, and the walker stops when
the decoders have not caught up.
<!-- src: NativeAEA/ARCHITECTURE.md §5 and §7 (buffer pool: references per buffer, the last release returns it; jobs hold pointers, never a copy); earlier Nunarchiver Architecture page sections 5-7 -->

The pool is sized so a decoder can always get a buffer for the block the walker is waiting on. For Xcode's archives
that is 32 decoders plus 8 extra, plus 24 held by writers, plus 1 for the walk: 65 buffers of 16 MiB, about 1.1 GB, most
of the peak memory of 1.21 GB extracting the `.xip` and 1.37 GB extracting the `.aea`.
<!-- src: NativeAEA/ARCHITECTURE.md "The buffer pool" (Count: decoders + extraBuffers + held + walk; 32 + 8 + 24 + 1 = 65 buffers of 16 MiB, about 1.1 GB; 1.21 GB extracting the xip, 1.37 GB the .aea) -->

A decoder takes a free buffer before it claims work. That ordering prevents a deadlock that is easy to write: if a
decoder claims segment 40 and then waits for a buffer while the walker waits for segment 12, and decoders holding later
numbers have taken every buffer, segment 12 starves. Taking the buffer first means a decoder that holds a number always
has somewhere to put it. [CONCURRENCY.md](../Bytes/CONCURRENCY.md) treats this ordering, and the waiting primitives that
implement it, in depth.

The pipeline described on the earlier page has changed in detail. Unencrypted AEA segments are now read through a memory
mapping on internal volumes with `madvise(MADV_WILLNEED)` per segment, instead of `pread` into per-thread buffers, and
a listing or a verification takes three times the decoders' count of extra buffers. The shape is the same.
<!-- src: NativeAEA/ARCHITECTURE.md "extraBuffers by reader" (three times the decoders when nothing holds buffers; four until 2026-12-19); Unwrap/RESULTS.md "2026-12-19, night: performance pass against 1.2.1, and late opens" (mapped segments, `willNeed`); LESSONS.md "A mapping faults every page, `willNeed` or not (2026-12-19)" -->

The mapping was a real trade, and a good example of measuring before believing. It removes the read buffers and 200 MB
of peak footprint (1.26 against 1.46 to 1.55 GB), but every 16 KB page of the 2.17 GB archive still takes its own page
fault: 132,587 faults against 28 for positioned reads, even with the whole segment requested ahead. The extra work is
kernel instructions (2 to 8 G of a roughly 1,020 G run) at identical cycles, system time, and wall time. A first
version without the advice was 8.5% slower than positioned reads; with it, the `.aea` came out 5% faster than the
previous release.
<!-- src: Unwrap/RESULTS.md "2026-12-19, night: performance pass against 1.2.1, and late opens" (132,587 page faults against 28; 1.7 GB more resident; 2-8 G kernel instructions; cycles 401-404 G every run; peak footprint 1.26 against 1.46-1.55 GB); Unwrap/COMPARISONS.md "2026-12-19: archive inspection…" (mapping cost 8.5% against positioned reads; the .aea 5% faster than 1.2.1 and peaks at 1,256 MiB instead of 1,464) -->

#### After the walk: the passes

When the walk ends, the source is stopped, Disk closes its write queue, waits for the writers, and runs its passes, each
spread over the file-system lanes at a width of its own: hard links (`linkat`, only to files the plan wrote), special
files, symbolic links, files whose extended attributes or ACLs were deferred, and last the directories, one depth at a
time, deepest first. The order is the safety argument. A link can only be made once its target exists. Symbolic links
come after everything else, so no file or hard link is ever created through one (every call refuses links in its path
and stays beneath the destination). A directory's times are set after everything inside it exists, and a read-only
directory mode never blocks a child. Compressed files get their flags and times in one `fsetattrlist`: set separately,
`fchflags` resets the modification time.
<!-- src: NativeAEA/ARCHITECTURE.md §8 ("After the walk: links, metadata, directories": the passes' order and reasons) and §7 "The writers (Disk)" (one `fsetattrlist` with times, mode, owner, and flags; `fchflags` reset them); Disk/RESULTS.md "2026-12-18: the passes' claims spread, and a width of their own" (passes' own width `passWidth`); earlier Nunarchiver Architecture page §8 -->

The earlier page offered hard links made during the writes, which measured 11% slower on the `.xip` and went away with
the move to Disk.
<!-- src: NativeAEA/ARCHITECTURE.md §8 ("Making them during the writes… measured 11% slower on the xip and went with the move") -->

#### Tasks, queues, and locks

During an `.xip` extraction on Xcode's archive, 59 tasks run: the calling task (the walker and the planner), 32
decoders, 1 block producer, 24 writers, and 1 content check (an `async let` hashing the content for the archive's
checksum). They talk through a few primitives, all shared with the other packages and none of them blocking a thread:

| What | Primitive | Where |
|---|---|---|
| Producer to decoders | a bounded async queue (66 jobs) whose `push` and `pop` suspend | the block stream |
| Decoders to the walker | slots under a `Mutex`, the consumer waiting on a continuation | the chunk source |
| Walker to writers | Disk's job queue (16,384 jobs plus a ring for paths), suspending when full | Disk |
| Writers to APFS | an async limiter, so only a few are in the kernel | Disk |
| Free buffers | a pool with a `Mutex` free list, waiters in a reserved queue, a reference count per buffer | BytesCompressionAsync |
| Whose turn to write a fork | a large file's turn counter | Disk |
<!-- src: NativeAEA/ARCHITECTURE.md §9 ("59 tasks: the calling task (the walker), 32 decoders, 1 block producer, 24 writers, and 1 content checker (an `async let`)"; the primitives table: AsyncQueue (66), Disk's JobQueue (16,384 + path ring), AsyncLimiter, BlockBufferPool, RelaxedCounters, large-file turns) -->

The ordering guarantees fall out of who does what. The planner makes directories, in stream order, before queuing
anything inside them. It also opens a large file before queuing its pieces, so the pieces can be written in any order,
while a compressed file's fork pieces take turns, because chunk offsets accumulate (compression runs before waiting for
the turn, in place over the piece's own consumed input). A buffer outlives every pointer into it because its reference
count, not a timer, decides. In steady state nothing allocates: every buffer, decoder state, and writer scratch is
allocated once, and a file costs one job copied into a ring slot. A trace of every heap allocation of a synthetic
extraction found about 540 in the pipeline, none per file or per segment.
<!-- src: NativeAEA/ARCHITECTURE.md §9 "Ordering guarantees, and how they're kept" and "No allocations in the steady state" (about 540 allocations in the pipeline, none per file and none per segment; synthetic archive of 189 segments, 30,363 entries) -->

#### Listing, verifying, and decrypting

Listing and verifying use the same source and walker with a sink that ignores contents, and they hold no buffers, so
they decode with a deeper window (extra buffers three times the decoders' count). Every segment is still decoded and
checked, so a listing of Xcode's `.xip` is a full verification: 2.1 s with 22.6 cores busy. Authenticating an `.aea`
(the MACs over every segment, no decryption) takes 0.05 s. Decrypting to a file decodes only the segments that overlap
the requested byte range, each decoder writing its segment's overlap at its own offset once its checks pass; written in
order by one task, the last segments' writes came after all the decoding (2.22 s against 2.00 s).
<!-- src: NativeAEA/ARCHITECTURE.md §10 ("Listing": 2.1 s for Xcode's xip, with 22.6 cores busy; "Authenticating": Xcode's .aea 0.05 s; "Decryption": 2.22 -> 2.00 s) and "`extraBuffers` by reader" (three times the decoders when nothing holds buffers) -->

#### Failure and cancellation

The first error wins. A decoder that fails stops the stream: the failure is stored, the waiting consumer throws it, and
the pool and queues close so every other decoder ends. A writer's failure stops Disk's extraction: writers skip the
remaining jobs (releasing what they hold), a skipped large-file piece marks its file failed so no piece waits for its
turn forever, and the planner's next call throws. Cancellation has one handler per layer (the source's, which ends the
consumer's wait, and Disk's, which stops its planner and writers), and Disk's queue is not closed early: the writers
drain it, skipping the work, so every reference is released. After the tasks end the tests check that the buffers in use
are 0 after successful, failed, and cancelled operations.
<!-- src: NativeAEA/ARCHITECTURE.md §11 ("The first error wins", "Cancellation has two handlers, one per layer", "After the tasks end, everything is released"; tests check `buffersInUse` is 0) -->

### 2.6 The command: one library, two executables

`unwrap`'s whole command is a library, `UnwrapCommand`: a `swift-argument-parser` `AsyncParsableCommand` named `Unwrap`
with seven subcommands (`expand`, the default, then `extract`, `list`, `cat`, `test`, `info`, `decrypt`), each taking
selectors after `--` for the entries to act on. Two executables call it: NativeArchives' own `unwrap` target for
SwiftPM, and the app's `UnwrapTool` target. Each is:

```swift
import UnwrapCommand

@main
enum UnwrapMain {
    static func main() async {
        await Unwrap.main()
    }
}
```
<!-- src: NativeArchives/Sources/unwrap/UnwrapMain.swift -->

The odd shape is forced by the compiler. `@main extension Unwrap {}` on an async command imported from another module
crashed Swift 6.4.4's IR generation, and a top-level `await Unwrap.main()` resolves to argument-parser's synchronous
`main()`, which refuses an async command at run time. An `@main` type of its own whose async function calls it is the
form that works.
<!-- src: LESSONS.md "Embedding a command-line tool in the app (2026-12-11)" ("An async command from another module needs an `@main` type of its own") -->

The tool is embedded in the app at `Contents/Helpers/unwrap`, not `Contents/MacOS/`, because the app's executable is
`Unwrap` and a tool named `unwrap` would be the same file on APFS's default case-insensitive volume. The same collision
broke builds when the app target and the tool target differed only in case: both produced an intermediates folder named
`unwrap.build`. The Xcode target is therefore `UnwrapTool`, with `PRODUCT_NAME = unwrap`.
<!-- src: LESSONS.md "Embedding a command-line tool in the app (2026-12-11)" (targets whose names differ only in case share a folder; `Contents/MacOS/unwrap` and `Contents/MacOS/Unwrap` collide) -->

### 2.7 The app: features, clients, and windows

The app is a **TCA26** app: state in value types, changes through actions, effects as tasks, and every side effect
behind a **client** (a protocol the tests replace). Three features carry it:

- **`Archiver`** is the root. It owns the list of running expansions and open inspectors, decides what an opened archive
  does (expand or inspect), shows the progress window after a delay, polls progress, and handles quitting.
- **`Expansion`** is one running expansion: its archive, its credential prompt, its progress, and its outcome.
- **`Inspector`** is one inspector window: reading the archive's catalog, the selection, the search, and what is shown.

The boundary to the file system is the `ArchiveExpander` protocol: `expand(_:id:credentials:selection:)` does a whole
job (staging, extraction, naming, publishing or discarding) and never throws, and `progress(of:)` is a plain read of the
running expansion's counters. The live implementation calls NativeArchives; tests use a scripted one, so the unit
tests (46 of them) run in debug in 0.02 to 0.04 s.
<!-- src: Unwrap/Unwrap/ArchiveExpander.swift (doc comment of `ArchiveExpander`); LESSONS.md "Unwrap's three test sets (2026-12-19)" (unit tests on scripted clients in Debug: 46 tests, 0.02-0.04 s) -->

The windows are not SwiftUI scenes. The launch window, each inspector, and the progress window are `NSWindow`s with an
`NSHostingView`, made and closed by the app delegate as the store's state says, so windows follow TCA state. Two
reasons: the app is background-only (`LSBackgroundOnly`) until it has a window to show, so that launching it to open a
file never takes focus from the caller, and the progress window must appear without activating the app, which a scene
cannot do. Several inspectors become tabs of one window through AppKit's window tabbing. Settings stays a SwiftUI
`Settings` scene.
<!-- src: Unwrap/DESIGN.md "Windows" (SwiftUI content in AppKit-hosted windows; several archives as tabs); LESSONS.md "An app that doesn't take focus when launched to open files (2026-12-11)" (only launching background-only never takes focus) -->

### 2.8 What changed since the Nunarchiver page

The earlier page, written for the tool before Unwrap existed, described `nunarchiver` as a synchronous
`ParsableCommand` for three formats. What it described is still the core of NativeAEA, and what moved is in this table.

| Then (2026-11-19) | Now |
|---|---|
| A command for `.aea`, `.aar`, and `.xip`, choosing a path by the file's first four bytes | `unwrap`, one command for every format: `Archive.open` detects it, and seven subcommands act on it |
| The command was a synchronous `ParsableCommand`, with threads the library starts itself | an `AsyncParsableCommand` in a library both the tool and the app embed; the decoders and writers are child tasks on Swift concurrency's cooperative pool, with no threads of the packages' own |
| No admission or progress rows are described | progress rows from the polled counters the app also reads, and several archives together, admitted by what they are ([section 4.4](#44-parallel-expansion-and-several-archives-at-once)) |
| `.aea` segments read with `pread` into per-thread buffers | read through a mapping with `willNeed` where the volume allows ([section 2.5](#25-the-pipeline-inside-a-format-chunks-a-walker-and-writers)) |
| The pool held decoders + 8 extra + writers + 1 buffers | `decoders + extraBuffers + held + walk`, with the extras three times the decoders when nothing holds buffers (listing, verifying) |
| No app: results were a command's output | a TCA26 app on the same layer, with an inspector over a catalog feed |
<!-- src: the earlier Nunarchiver Architecture page (claude.ai artifact 623b0d38…, 2026-11-19), sections 1, 4, 5, 7; NativeAEA/ARCHITECTURE.md "The buffer pool" and "`extraBuffers` by reader"; Unwrap/RESULTS.md heading note (Nunarchiver until 1.1, 2026-12-11); PACKAGES.md "NativeArchives" row -->

What did not change is the discipline: a decoder takes a buffer before it claims work, jobs hold pointers and not
copies, and a buffer's reference count, not a timer or a heuristic, decides when memory comes back.

## 3. How the interface stays fast

The inspector draws a map of an archive while the archive is still being read, and lets you zoom from the whole of
Xcode (167,552 entries) down to a single file. A map like that is easy to make slow: it has a hundred thousand things
to place, a view that changes every frame while you drag, and a reader filling a tree behind it. The design goal is
simple to state and hard to keep: **nothing on the main thread costs more than a frame's share**. At 120 Hz a frame is
8.3 ms, and the design aims at under 5 ms of main-thread work in any frame.
<!-- src: Unwrap/DESIGN.md "Principles" 5 ("Smooth at display rate. Nothing on the main thread costs more than a frame's share (8.3 ms at 120 Hz, aiming at under 5 ms)") -->

### 3.1 What SwiftUI does, and what it costs

To find where time goes, start with what SwiftUI is doing for you. A view is a value with a `body` property, a function
from state to a description of the screen. SwiftUI does not run `body` on every frame; it runs it when something the
body *read* has changed. With the Observation framework, that tracking is exact: while a `body` runs, every read of an
`@Observable` object's property is recorded, and a later write to that property marks the views that read it as
**invalidated**. An invalidated view's body runs again on the next update, and SwiftUI compares the new description to
the old one to decide what to update on screen.

Three costs follow, and each shapes a decision below.

1. **A body that reads too much runs too often.** If a window's root view reads a value that changes four times a
   second, the whole window's body runs four times a second, including every child body whose inputs the parent
   rebuilds. The remedy is structural: read the fast-changing value in the smallest view that shows it.
2. **Identity decides what is reused.** SwiftUI matches old and new descriptions by identity: a view's position in the
   structure, or the `id` a `ForEach` or `List` is given. A collection of rows must therefore give SwiftUI an id for
   each row, and to diff a changed collection it has to read them all. A list of ten thousand rows pays for ten thousand
   ids on a change even though only a screenful of rows is shown ([section 3.9](#39-the-outline-what-a-list-reads)).
3. **Bodies, layout, and drawing run on the main thread.** A `Canvas`'s drawing closure also runs there, recording
   the commands that the render server later rasterizes. If the main thread is waiting on a lock, or laying out ten
   thousand rectangles, nothing is drawn, and the frame is late.

The main thread is a single resource that every view in the window shares, so the question for each piece of work is
whether it must run there. Drawing must. Almost nothing else must.

### 3.2 The rule: the main actor draws, nothing else

Swift's **main actor** is the main thread as the type system sees it: code isolated to it runs there. The app's rule is
that the main actor reads small immutable values and records drawing, and every layout, every tree walk, and every
decode happens elsewhere. Three mechanisms keep the rule true.

**Snapshots.** The main-actor model, `InspectorModel`, holds only immutable values that the document made elsewhere: a
map snapshot, the breadcrumb, the legend, totals. It never reads the tree.

```swift
@MainActor @Observable
final class InspectorModel {
    private(set) var snapshot = MapSnapshot.empty
    private(set) var breadcrumb: [Crumb] = []
    private(set) var outline = OutlineRows()
    private(set) var shares: [Share] = []
    // …
    func apply(_ update: Update) {
        guard update.snapshot.version > snapshot.version else { return }
        snapshot = update.snapshot
        if let crumbs = update.breadcrumb, breadcrumb != crumbs { breadcrumb = crumbs }
        // …
    }
}
```
<!-- src: Unwrap/Unwrap/Inspector/InspectorDocument.swift (`InspectorModel`, trimmed) -->

`apply` is the only main-actor work a layout causes, and it is an assignment: the snapshot is replaced whole, and only
the views that read `snapshot` are invalidated. Its measured cost is 0.02 ms at the median.
<!-- src: Unwrap/RESULTS.md "2026-12-19, later: the inspector" (Apply (main) 0.02 ms, max 0.03) -->

**`@concurrent`.** A TCA26 feature's effect task starts on the main actor. A dependency method declared
`nonisolated async` and awaited there runs on the main actor too, under the approachable-concurrency settings
(`NonisolatedNonsendingByDefault`). The app's first expander did its bookkeeping on the main thread while its child
task did the work, and at launch, when the main thread is busy, each expansion's end waited 46 ms. The tell was several
independent tasks all finishing in the same millisecond. Every method that opens an archive or walks a tree is
`@concurrent`, which says it never runs on its caller's actor.
<!-- src: LESSONS.md "The app against its command-line tool: launch, the main actor, cold headers (2026-12-10)" (`nonisolated async` runs on the main actor when called from it; each expansion's end waited ~46 ms); "The inspector: streaming a tree into a drawn view (2026-12-19)" (a TCA26 feature's `.run` task runs on the main actor; mark such methods `@concurrent`) -->

**Two locks.** The document guards what the window sets (its size, zoom, coloring) with one lock and the tree with
another, and never holds one inside the other. An earlier single lock made the main actor wait for a whole layout every
time the window resized or the map zoomed, because the layout held the lock while it ran. Now the main actor's lock is
held only to read or write a handful of values.

<!-- viz: unw-locks -->
A text version: what the main actor does in one frame while a layout runs, with one lock and with two.

| Lock design | Main actor, one frame | Layout (document's queue) | Result |
|---|---|---|---|
| One lock over everything | `setSize` or `setView` asks for the lock and waits until the layout finishes | holds the lock for the whole layout (1.9 to 2.7 ms median, up to 6.9 ms) | the frame is late by up to the layout's time |
| Two locks | `setSize` takes the small lock for a few values and returns at once | holds only the tree's lock | the frame draws on time |

In the figure the same frame is a flow: a layout token takes a lock and stays there; a `setSize` token reaches the one lock and waits (the draw token waits behind it, and the frame is late), or takes the small values lock for a few values and returns at once (the draw meets its 8.3 ms deadline).
<!-- /viz -->
<!-- src: Unwrap/Unwrap/Inspector/InspectorDocument.swift (doc comment of `InspectorDocument`: "Two locks, never one inside the other"); LESSONS.md "The inspector: streaming a tree into a drawn view (2026-12-19)" (a lock the main actor takes must not be the one held across a layout); Unwrap/RESULTS.md "2026-12-19, later: the inspector" (Layout p50 1.9-2.7 ms, max 3.5-6.9 ms) -->

### 3.3 The inspector's document

`InspectorDocument` is the other half of that boundary. It is a `Sendable` class that owns the tree and everything
derived from it, and it does its work on a serial dispatch queue of its own. While the archive is read, a catalog feed
(`CatalogFeed`) collects batches of entries as the reader walks the archive, and a timer on the document's queue takes
them every 33 ms (a quarter of the display rate, so a new snapshot never competes with every frame), appends them to the
tree, and lays the map out again.

```swift
func pump(_ feed: CatalogFeed) -> DispatchSourceTimer {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(Self.publishInterval / .nanoseconds(1))), leeway: .milliseconds(2))
    timer.setEventHandler { [self] in
        ingest(feed.take(), expectedBytes: feed.expectedSize, isComplete: false, isFinished: false)
    }
    timer.resume()
    return timer
}
```
<!-- src: Unwrap/Unwrap/Inspector/InspectorDocument.swift (`pump`; `publishInterval` = 33 ms) -->

What the feed carries and what the tree keeps are designed to be small. The catalog every format builds appends each
entry through the feed, which flushes a batch every 1,024 entries (and when the walk returns, throws, or is cancelled);
a batch is a struct of arrays sharing one arena reference, so a batch costs one retain, not one per entry. The tree
(`ArchiveTree`) is built on the same path-claim records extraction uses, so it shows what extraction would make: an
entry beneath a file or link is counted aside rather than drawn, AppleDouble `._X` files merge into the file they belong
to and take no area, a later duplicate is counted aside and never in the totals, and a hard link's bytes count once.
Each node is about 28 bytes in arrays (12 to 15 MB at 170,000 entries) and holds an arena reference, never a copy of an
entry. The map's total comes from the archive when it says so (an `.aea`'s root header gives the decoded size exactly);
where it cannot, the map scales to what has been read and re-scales as the read grows.
<!-- src: NativeArchives/Sources/NativeArchives/CatalogFeed.swift (`batchSize` = 1024; flush on return, throw, cancellation); Unwrap/DESIGN.md "The inspector: data, extraction, outline, search", "Entries as they're recorded" and "The tree shows what expanding would write" (ArchiveTree on PathClaims, ~28 bytes a node, 12-15 MB at 170 K; batches of arrays sharing one arena reference; `.aea` reports its decoded total exactly; otherwise the map scales to what's read and re-scales as it grows) -->

The queue is the document's own rather than the cooperative thread pool, for a reason that cost a measurement to find.
Reading an archive decodes in parallel, and those decoding tasks fill the cooperative pool. A pump scheduled there ran
about every 300 ms instead of every 33. A serial `DispatchQueue` at `userInitiated` quality of service and a
`DispatchSourceTimer` on it ran on time.
<!-- src: LESSONS.md "The inspector: streaming a tree into a drawn view (2026-12-19)" (Don't pump a feed from the cooperative pool while a walk decodes in parallel: ran about every 300 ms; a serial DispatchQueue of the document's own ran on time); Unwrap/DESIGN.md "Performance rules for UI" (a pump there ran every 300 ms instead of every 33) -->

The lesson generalizes: a feature that must keep a schedule while the machine's thread pool is saturated needs a thread
of its own. [CONCURRENCY.md](../Bytes/CONCURRENCY.md) covers why the cooperative pool has as many threads as cores and
what happens to a timer when every one is busy.

The queue also serializes the tree's mutations, which makes ordering a property you can state: batches are appended in
the order taken. That is also where a subtle bug lived. `DispatchSourceTimer.cancel()` does not wait for a handler that
is running. A tick that had taken batches from the feed and was preempted before appending them could be overtaken by
the final take, made after the cancel, which appended first. The tree's precondition for ordered appends then trapped.
The fix is to cancel and make the final take on the timer's own serial queue, where no tick can be mid-run. An
adversarial review found it; every test had passed.
<!-- src: LESSONS.md "The inspector: streaming a tree into a drawn view (2026-12-19)" (`DispatchSourceTimer.cancel()` doesn't wait for a running handler); Unwrap/Unwrap/Inspector/InspectorDocument.swift (`finish` runs on the queue) -->

### 3.4 The map: a treemap built off the main actor

The map is a **treemap**: each file is a rectangle whose area is proportional to its size, and a folder is a rectangle
that contains its children's. The layout is an *ordered strip* treemap. Given a list of areas, in the archive's order,
and a rectangle, it fills strips across the rectangle's shorter side. A strip closes when adding the next area would
make the worst aspect ratio in the strip worse, which is squarified treemaps' rule but with the order kept, so neighbors
in the archive stay neighbors on screen. The worst ratio of a strip of thickness *t* is `max(largest / t², t² /
smallest)`, so running minimum and maximum values score each candidate in constant time, and the whole layout is linear
in the areas.

<!-- viz: unw-strips -->
A text version: eight areas, 12, 9, 8, 6, 4, 3, 3 and 3 (total 48), laid into an 8 by 6 rectangle. The rectangle is
wider than tall, so strips are columns across its 6-point height. Each row scores the strip with the next area added, by
the worst aspect ratio in it (lower is better).

| Strip being built | Next area added | Worst ratio after adding | Decision |
|---|---|---|---|
| (empty) | 12 | 3.00 | start the strip |
| [12] | 9 | 1.36 | better: keep |
| [12, 9] | 8 | 2.92 | worse: close the strip at [12, 9] (3.5 wide) |
| (empty) | 8 | 4.50 | start the next strip |
| [8] | 6 | 1.47 | better: keep |
| [8, 6] | 4 | 2.25 | worse: close at [8, 6] (2.33 wide) |
| [4] | 3, then 3 | 2.94, then 1.44 | better each time: keep |
| [4, 3, 3] | 3 | 1.56 | worse: close at [4, 3, 3] (1.67 wide); the last strip is [3] (0.5 wide) |
<!-- /viz -->
<!-- src: Unwrap/Unwrap/Inspector/MapLayout.swift (`MapLayout.strips` doc comment: ordered strip treemap, squarified's rule kept in order, linear in the areas); the table is that function's rule run by hand on the stated areas (notes/UNWRAP-update-scratch/strips.mjs), not a measurement -->

Placing a hundred thousand rectangles is not the goal; drawing a few thousand is. The layout merges runs of items too
small to see into **aggregates**, rectangles labeled with a count, so a snapshot holds at most a few thousand shapes
however many entries the archive has. A folder shows its insides only once its short side reaches about 26 points on
screen, and a run of small items opens when its largest member can stand alone. The result is a `MapSnapshot`: a struct
of arrays (x, y, width, height, fill, node, parent, name, bytes) in drawing order, one set of cell paths per palette
entry, the few labels that fit, and a grid for finding what is under the pointer without walking anything.
<!-- src: Unwrap/Unwrap/Inspector/MapLayout.swift (file header: "Runs of items too small to see are merged into aggregates, so a layout holds at most a few thousand shapes however many entries the archive has"; `MapSnapshot` fields); Unwrap/DESIGN.md "Data colors" ("Zoom": a folder's insides appear once its short side is about 26 pt; a run opens when its largest member can stand alone) -->

The geometry follows one rule so that zoom can be continuous: a world rectangle is its byte area alone, with no gaps or
insets in world units except the top levels' header bands (folders of depth 3 or less and larger than 92 by 72 points at
zoom 1). Gaps, a folder's inset, borders, and corners are drawn in screen space at every zoom. A folder's insides appear
from the scale at which its shorter side is 26 points, and an aggregate opens at the scale where its largest member
stands alone, so runs never nest into identical aggregates. A click on an aggregate selects its run, and a double-click
on it or on a folder fits it; the folder the view settles on (the deepest one at the view's centre spanning at least 90%
of the view in one dimension) becomes the focus that the breadcrumb, legend, and outline follow, without clearing the
selection. Each aggregate also keeps its eight largest members' ids as the layout merges, so its hover tag can name them
by fetching only those names, on the document's queue.
<!-- src: Unwrap/DESIGN.md "Data colors", "Zoom", "The geometry" (depth <= 3, larger than 92 x 72; k = max(k(parent), 26 / shorter side)); Unwrap/Unwrap/Inspector/MapPane.swift (focus: the rectangle at the centre spanning >= 0.9 of the view's width or height); Unwrap/DESIGN.md "The inspector: data, extraction, outline, search", "Smallest items" (aggregate tags: the 8 largest members' ids) -->

A struct of arrays, not an array of structs, because the main actor reads one field at a time. Hit-testing reads
positions, the hover tag reads one name, and VoiceOver reads names and sizes. None of those needs the tree, and the
snapshot owns everything they ask for, so the main actor never touches the tree even for a name.

### 3.5 Drawing: one canvas, three paths per color

The map is drawn by SwiftUI's `Canvas`, a view whose content is a closure that draws into a `GraphicsContext`. A canvas
is the right tool when the content is thousands of shapes that change together, because it is one view to SwiftUI (one
identity, one body) rather than thousands. The wrong way to use it is one `fill` per rectangle: each call is work on the
main thread. The map fills **paths**, built in the layout off the main actor: for each palette entry, three paths. The
interiors (translucent), the borders (filled even-odd, each cell's outline with its interior's outline inside), and the
whole shapes (for veils and hatching). A snapshot of five thousand cells is therefore about twenty fills.

The data colors come from the type family of the name's extension, looked up packed in an integer so no string is made
per entry: seven families (code, images, audio and video, documents, archives, programs and libraries, data) and
"other", chosen and validated so that color-vision deficiencies still separate neighbors. Because in an area layout any
two families can touch, color never works alone: fills are separated by a gap of the surface color, the legend names
each family with its share, and hovering names the item.
<!-- src: Unwrap/DESIGN.md "Data colors" ("A fill is three paths per palette entry (`MapCells`…), never a shape per rectangle"; seven families; "In an area layout every pair of families can touch"); Unwrap/Unwrap/Inspector/MapLayout.swift (`MapCells`) -->

The cost of the richer cells (rounded corners, a border, translucency) was checked against the flat fills they replaced:
drawing took a median 0.91 ms and at most 1.36 ms on Xcode's `.aea` with the cells, against 0.85 to 1.09 ms and at most
1.34 ms for flat fills. Building the paths moved the layout's median from 1.9 to 2.7 ms to 2.25 ms, which is off the
main actor. The drawing interval measures what the canvas records on the main thread; rasterizing happens later in the
render server and is not in it.
<!-- src: Unwrap/RESULTS.md "2026-12-19, evening: the map's cells and HDR" (Draw p50 0.91 ms, max 1.36 ms with cells SDR, 0.85-1.09 ms and 1.23-1.34 ms flat fills; Layout p50 2.25 ms; screen locked, 60 Hz) -->

Two more decisions keep drawing cheap. The base canvas stays in the view hierarchy while a transition runs; the
transition draws over it. Replacing the base canvas with a transition canvas (an `if`/`else`) tore down the canvas and
cost a 6.9 ms first draw after each transition, against 1.1 to 1.6 ms for a snapshot landing in a canvas that exists.
And the layers are `Equatable` views: `MapBaseLayer(...).equatable()` tells SwiftUI to skip its body when its inputs
(the snapshot and the transform that draws it) compare equal, so a hover change cannot redraw the base.
<!-- src: LESSONS.md "The inspector: streaming a tree into a drawn view (2026-12-19)" (Keep a Canvas in the hierarchy: 6.9 ms first draw; worst draw 1.44 ms); Unwrap/Unwrap/Inspector/MapView.swift (`MapView.body`: `.equatable()`, comment "swapping the canvas back in cost a 6.9 ms first draw, against 1.1-1.6 ms") -->

### 3.6 Live panning and continuous zoom

When you drag or pinch, the map must follow your fingers every frame. Laying out a few thousand rectangles takes 2 to
7 ms off the main actor, which is too slow to do per event and would arrive a frame or two late. The answer is that a
zoom or pan does not lay out anything. It changes a **transform**, and the last snapshot is drawn under the matching
affine transform.

```swift
/// What's drawn for `other` as seen from this transform: `other`'s view points to this one's.
func drawing(from other: MapTransform) -> CGAffineTransform {
    let ratio = scale / other.scale
    return CGAffineTransform(a: ratio, b: 0, c: 0, d: ratio,
                             tx: (other.origin.x - origin.x) * scale, ty: (other.origin.y - origin.y) * scale)
}
```
<!-- src: Unwrap/Unwrap/Inspector/MapLayout.swift (`MapTransform.drawing(from:)`) -->

The transform lives in an `@Observable` object, `MapViewport`, that only the map's canvases read. That is the first
invalidation rule at work: a frame of a zoom invalidates the two canvases and nothing around them, so the toolbar, the
legend, the outline, and the pane are not re-evaluated while the map moves.

Magnifying a picture only gets you so far: scaled up four times, a snapshot is blurry rectangles and missing detail,
because it was laid out for a scale where small items were merged away. So a new snapshot is laid out, off the main
actor and for the new transform, when the scale leaves 0.8 to 1.25 times the last snapshot's, or the view leaves the
snapshot's 25% overscan (the margin laid out beyond the visible edge), or the gesture settles. In between, the old
snapshot is stretched, and each new one lands in a canvas that already exists.

<!-- viz: unw-relayout -->
A text version: a scripted zoom of 6% per step into the centre, with the rule "lay out again when the scale leaves 0.8
to 1.25 of the last snapshot's".

| Step | Scale | Ratio to last snapshot | Action |
|---|---|---|---|
| 0 | 1.00 | 1.00 | snapshot made |
| 1 | 1.06 | 1.06 | draw the snapshot under a 1.06 affine transform |
| 2 | 1.12 | 1.12 | the same |
| 3 | 1.19 | 1.19 | the same |
| 4 | 1.26 | 1.26 (outside 0.8 to 1.25) | lay out again (off the main actor), then draw the new snapshot |
| … | | | one layout per four steps in this model |

The figure draws each step as a token travelling from the gesture to the transform, to the canvases (which draw the last snapshot under it), and to a ratio test; a token goes on to the document (off the main actor) only when the ratio leaves 0.8 to 1.25, and the new snapshot flows back to replace the old one. At 3% a step the first layout comes at step 8, at 15% at step 2.
<!-- /viz -->
<!-- src: Unwrap/DESIGN.md "Performance rules for UI" (a new snapshot is laid out when the scale leaves [0.8, 1.25] of the last's, the view leaves its 25% overscan, or the gesture settles); the figure's table is arithmetic on a 6% step, not a measurement; Unwrap/RESULTS.md "2026-12-19, night: continuous zoom" for the measured run -->

Zoom itself is designed around one idea: the map is one picture that is magnified, never laid out again for a folder.
Every item's place is fixed by its bytes. Gaps, insets, borders, corners, and labels are in screen points at every zoom,
so a border is one point wide at 1x and at 190x. Nothing moves while zooming, and an item can be followed down to its
bytes, to a deepest scale of 100,000 times. The folder the map has settled on (the one spanning nearly the whole view at
its centre) becomes the focus that the breadcrumb, legend, and outline follow, and it changes when a scroll, pinch, or
pan ends, never during one. Double-clicking a folder, choosing a breadcrumb, or a search's matches animate to fit,
interpolating the scale's logarithm so the zoom feels even.
<!-- src: Unwrap/DESIGN.md "Data colors" ("Zoom", "The geometry"); Unwrap/Unwrap/Inspector/MapLayout.swift (`MapTransform.maximumScale` = 100,000) -->

It was measured by driving the app itself. A launch argument, `-MapZoomProbe YES`, makes the app zoom in 90 steps of 6%
into the view's centre, 8 ms apart, to about 190 times once the archive is read, settle, and zoom back out; the map's
own signposts record each layout and draw into the same trace as everything else. A scripted interaction inside the app
needs no Accessibility permission and puts the probe's events beside the work they cause.

| Signpost (Release build, Xcode 27.3 RC's `.aea`, M3 Ultra) | Count | p50 | p95 | Max |
|---|---|---|---|---|
| Layout (a snapshot for the transform; off the main actor) | 62 | 0.42 ms | 3.23 ms | 3.86 ms |
| Draw (the base canvas; main actor) | 199 | 3.14 ms | 4.94 ms | 5.99 ms |
| Apply (main actor) | 62 | 0.01 ms | 0.03 ms | 0.05 ms |
<!-- src: Unwrap/RESULTS.md "2026-12-19, night: continuous zoom" (table; 90 steps each direction, ZoomProbe 911 ms per direction) -->

A layout ran about one step in three, as the rule predicts, and every draw was under the 8.3 ms of a 120 Hz frame. At
deep zoom a draw is slower than at the opening view (3.14 ms against about 0.9 ms) because more of the cells are large
enough to be drawn with borders and labels. The probe also found a bug the tests did not: opening a run of small items
whose first members merged into a run again found the outer run's cached layout, because the cache was keyed by parent
and first member, and recursed until the stack overflowed. Runs are now keyed by both ends and open with their largest
member alone, so each inner run is strictly smaller and recursion ends whatever the floating point does.
<!-- src: Unwrap/RESULTS.md "2026-12-19, night: continuous zoom" (the first runs of the probe crashed… keyed by both ends); LESSONS.md "Continuous zoom in Unwrap's map (2026-12-19)" -->

### 3.7 Gestures without conflicts

A map is clicked, double-clicked, dragged to pan, dragged with a key to select a rectangle, scrolled, and pinched.
SwiftUI offers gestures for most of these, and combining them is where interactions go wrong: a `MagnifyGesture` placed
beside the drag held every drag step back until the mouse came up, so the map did not follow the pointer at all. The map
settles it by separating the two kinds of input.

- **Clicks, drags, and double-clicks are one SwiftUI gesture**, a `DragGesture(minimumDistance: 0)`. A press that comes
  up within 4 points of where it went down is a click and selects; a press that moves further pans, following the
  pointer from its first move (a closed hand while dragging); holding ⌥, ⌘, or ⇧ as it starts moving draws a marquee
  instead (⌘ and ⇧ add to the selection).
- **Scroll and pinch come from AppKit's events**, observed by the pane: `scrollWheel` and `magnify`. A scroll zooms at
  the pointer by default, and moves the map when a chosen key is held; Settings can swap the two and choose the key.
  Pinching always zooms and dragging always moves.

<!-- viz: unw-gesture -->
A text version: what a pointer gesture means.

| Input | Condition | Meaning |
|---|---|---|
| press and release | released within 4 points of the press | click: select |
| press, drag | moved more than 4 points, no ⌥ ⌘ ⇧ at the first move | pan, following from the first move |
| press, drag | ⌥, ⌘, or ⇧ held as it starts moving | marquee (⌘ and ⇧ add to the selection) |
| scroll | no key held | zoom (a wheel's notch 15%, a trackpad's swipe smoothly) |
| scroll | the chosen key held (⌘ by default) | move the map (a wheel's line 20 points) |
| pinch | any | zoom, at where it started |
<!-- /viz -->
<!-- src: Unwrap/DESIGN.md "Data colors" ("Zoom": Scroll and pinch zoom at the pointer…; a press that comes up within 4 pt of where it went down is a click…; ⌥, ⌘, or ⇧ held as it starts moving draws the marquee); Unwrap/Unwrap/Inspector/MapScrolling.swift (`effect(deltaX:deltaY:isPrecise:holding:)`: a wheel's notch 15% (`pow(1.15, …)`), a precise scroll's factor capped 0.8 to 1.25, `pointsPerLine` = 20) -->

The scroll decision is a pure function of the event's deltas and the keys held, so it is unit-tested without a window:

```swift
public func effect(deltaX: Double, deltaY: Double, isPrecise: Bool, holding flags: NSEvent.ModifierFlags) -> Effect? {
    switch action(holding: flags) {
    case .zoom:
        // … a mostly vertical scroll zooms; with ⇧ the sideways delta zooms (the system turns a wheel sideways)
        return .zoom(isPrecise ? min(1.25, max(0.8, exp(delta * 0.005))) : pow(1.15, min(4, max(-4, delta))))
    case .pan:
        let scale = isPrecise ? 1 : Self.pointsPerLine
        return .pan(CGSize(width: deltaX * scale, height: deltaY * scale))
    }
}
```
<!-- src: Unwrap/Unwrap/Inspector/MapScrolling.swift (`MapScrolling.effect`, trimmed) -->

While a drag pans, the pointer shows a closed hand (`pointerStyle(.grabActive)`), and the drag decides between pan and
marquee once, when it starts moving: the modifier keys are read then, not on every event, so releasing ⌥ mid-drag does
not turn a marquee into a pan. A pinch applies the ratio since its last event, and a scroll's setting (zoom or move for
a plain scroll, the chosen key for the other) is read per event from `UserDefaults`.
<!-- src: Unwrap/Unwrap/Inspector/MapPane.swift (`.pointerStyle(isPanning ? .grabActive : nil)`; the drag's `NSEvent.modifierFlags.isDisjoint(with: [.option, .command, .shift]) ? .pan(.zero) : .marquee` chosen at the drag's start); Unwrap/DESIGN.md "Data colors", "Zoom" (a pinch applies each event's magnification to the current scale); Unwrap/Unwrap/Inspector/MapPane.swift (`magnified(_:at:)`); Unwrap/Unwrap/Inspector/MapScrolling.swift (`init(defaults:)`) -->

The cap on a precise scroll's factor (0.8 to 1.25 per event) matters because a trackpad flick keeps sending events
with decaying momentum: uncapped, a flick falls a thousandfold into the map. The pane also reads the setting per event,
so a change in Settings applies to the next scroll with no restart.

### 3.8 Hover, selection, and the second canvas

Hover must feel instant, and it fires on every pointer move. The rule is that **per pointer move, only the hover is
computed**: what depends on the snapshot and the selection (the selected rectangles, VoiceOver's items) is worked out
when those change, not on each move. A pointer move finds the rectangle under it from the snapshot's grid, with no tree
access, and sets one value, `hovered`. The base canvas does not read it, so it is not redrawn. A second canvas above it,
`MapOverlayLayer`, draws the hover outline, the selection rings, the search marks, and a dimming veil over every other
family when you click one in the legend. A selection outline is drawn in the primary ink with a ring of the surface
color inside it, so it shows on any fill without changing a hue.
<!-- src: Unwrap/DESIGN.md "Performance rules for UI" ("Per pointer move, only the hover…"; "hover and selection draw in a second canvas above it") and "Color" (Selection: an outline in the primary ink with a ring of the surface inside it); Unwrap/Unwrap/Inspector/MapView.swift (`MapOverlayLayer`) -->

Drawn content has no accessibility tree of its own, so the map builds one: VoiceOver gets the current level's largest
items as synthetic children (each with a name, size, share, selection state, and an Extract action) and the rest as one
"N smaller items" element, and the outline beside it is the complete accessible form. The UI tests found a defect that
every other test missed here: the outline's rows, combined with a chevron button inside, had no label or value, so
VoiceOver read nothing. Rows now say their name and size, with expand, collapse, and "show on map" as actions.
<!-- src: Unwrap/DESIGN.md "Accessibility"; LESSONS.md "Unwrap's three test sets (2026-12-19)" (The UI tests found an accessibility defect every other test passed) -->

### 3.9 The outline: what a `List` reads

Beside the map is an outline, the archive as a tree of rows in a `List`. A `List` looks cheap, because it only builds
the rows on screen, and that is true of row *bodies*. What it reads is another matter. Measured on macOS, a `List`
subscripts every element of its collection and reads every id, at first appearance and whenever the collection's value
changes, whether the data is passed directly, through a `ForEach`, or beside static rows. Only visible rows' bodies run.
An identical collection value reads nothing, but the same contents as a new value re-reads everything.
<!-- src: LESSONS.md "What SwiftUI's List reads, and making a project with `xcodeproj` (2026-12-13)" (`List` subscripts every element and reads every id eagerly…; an identical collection value reads nothing; the same contents as a new value re-read everything); ListLaziness/RESULTS.md -->

So the cost of an update is in the number of rows, not the number you can see. Two defenses are in the outline. First,
the row list is capped: at most 1,000 children are listed under any folder, at most 5,000 rows overall (2,000 while
searching), with a final "N more" row that stands for the rest and points at the map. Second, the rows are built off the
main actor as one array, replaced whole, and compared by a generation number, never row by row on the main actor; while
entries arrive, the outline is rebuilt at most every 250 ms, and only while it is shown.
<!-- src: Unwrap/Unwrap/Inspector/InspectorOutline.swift (`maximumChildren` = 1000, `maximumRows` = 5000, `maximumSearchRows` = 2000; `OutlineRows` compared by generation); Unwrap/Unwrap/Inspector/InspectorDocument.swift (`outlineInterval` = 250 ms; the outline built only while wanted) -->

<!-- viz: unw-list -->
A text version: how many ids a `List` reads on a change, by archive size (model: `List` reads all, the outline caps).

| Entries in the archive | `List` over every entry reads | Unwrap's outline reads (cap 5,000) | Row bodies that run |
|---|---|---|---|
| 1,000 | 1,000 | 1,000 | the visible ones |
| 10,000 | 10,000 | 5,000 | the visible ones |
| 167,552 (Xcode's `.aea`) | 167,552 | 5,000 | the visible ones |

(The one measured count of visible rows is ListLaziness's, not the inspector's: in its test window, with lazy row
handles, 23 row bodies ran on macOS where 10,000 elements had been read before.)
<!-- /viz -->
<!-- src: LESSONS.md "What SwiftUI's List reads…" and "Lazy rows for List, and closures that defeat its diffing (2026-12-14)" (loads fell from 10,000 to the visible rows, 23 on macOS, with lazy handles; `List` still walks every handle and id); Unwrap/Unwrap/Inspector/InspectorOutline.swift (caps); the table is arithmetic on those rules, not a measurement -->

The 2026-12-14 investigation behind the design found a second trap that the app avoids. A row closure that captures
another closure made `List(data) { … }` walk the whole collection on every parent update, 10,000 elements and ids for an
unrelated state change, while `List { ForEach(data) { … } }` with the same closure read nothing. SwiftUI compares
closures by what they capture: a closure capturing an `Int`, or the same object, on every update compares equal, and one
capturing a new object made in `body` does not, so every visible row reloads on each unrelated update. The rule: do not
make objects in `body` that row closures capture, and pass row content as function references.
<!-- src: LESSONS.md "Lazy rows for List, and closures that defeat its diffing (2026-12-14)" -->

### 3.10 Tabs read only when shown

Open ten archives at once and Unwrap opens one window with ten tabs. Reading all ten at once would decode ten archives
while the person looks at one, and make the first one slower: reads that walk a stream (the Apple formats, tar,
StuffIt) go one at a time. A tab's archive is therefore read only once its tab is shown.

The hosted window reports when it **became visible**: it is the selected tab of its tab group, it is on screen, and it
is not covered. A `windowBecameVisible` action sets `isShown`, and the inspector's read task starts only when `isShown`
is true. The check is deliberately deferred to the end of the run loop turn, because adding tabs selects each in turn,
and only the one still selected when the event is over counts.

```swift
RunLoop.main.perform(inModes: [.common]) { [weak self] in
    MainActor.assumeIsolated {
        guard let self, let becameVisible = self.becameVisible else { return }
        let window = self.window
        let isSelectedTab = window.tabGroup?.selectedWindow.map { $0 === window } ?? true
        guard window.isVisible, window.occlusionState.contains(.visible), isSelectedTab else { return }
        becameVisible()
    }
}
```
<!-- src: Unwrap/Unwrap/HostedWindow.swift (`noteIfVisible`, trimmed); Unwrap/Unwrap/Inspector/Inspector.swift (`isShown`, `.windowBecameVisible`) -->

Two bookkeeping rules go with it. The same archive opened twice finds its existing inspector (by the volume set's name,
or by file identity) instead of reading it again, and the app counts an inspector, its walk, or its extraction as work
in progress, so quitting cancels them and waits for removals as it does for expansions.
<!-- src: Unwrap/DESIGN.md "The inspector: data, extraction, outline, search", "Opening" (idle and quitting count inspectors; duplicate inspectors are found by `ArchiveExpansion.volumeSet(of:)` and file identity); Unwrap/Unwrap/Archiver.swift (`isIdle`) -->

Two Xcode archives opened together read in 1.61 s for the first (1.6 to 1.9 s alone) and 3.49 s from its open for the
second, which reads in turn. Three archives inspected one after another made one window of three tabs.
<!-- src: Unwrap/RESULTS.md "2026-12-19, night: performance pass against 1.2.1, and late opens" (Inspecting both Xcode archives opened together: the first read 1.61 s (alone 1.6-1.9 s), the second 3.49 s from its open) -->

### 3.11 Progress without pushing

An expansion's progress window shows a bar, counts, a rate, and a stop button per archive. The obvious design is for the
work to tell the UI each time it finishes a file. For an archive of 33,552 small files expanded in 0.36 seconds, that is
about 93,000 events a second, each one a state change, a body evaluation, and a diff, from many threads, to a main
thread that can show 120 frames a second.
<!-- src: Unwrap/RESULTS.md "2026-12-19, later: `extract` runs its archives together (1.3)" (SDK frameworks split by framework: 33,552 files, 298 MB; together 0.36 s); the events-per-second figure is 33,552 / 0.36 s, arithmetic -->

Unwrap pushes nothing. The expansion's writers bump atomic counters in Disk's `ExtractionProgress`. The app's `Archiver`
runs a timer, `pollInterval` = 250 ms, only while the progress window is visible, and each tick calls `progress(of:)` on
each running expansion, which reads the counters and computes one sample for the rate (an average over 8 ticks, 2
seconds). The UI sees four updates a second whatever the work is doing. The progress window itself does not appear for
the first 500 ms of an expansion, since quick work needs no window.

```swift
for await _ in clock.timer(interval: Self.pollInterval) {
    try pollProgress()
}
```
<!-- src: Unwrap/Unwrap/Archiver.swift (`pollWhileVisible`, `pollInterval` = 250 ms, `windowDelay` = 500 ms); Unwrap/Unwrap/Throughput.swift (8 ticks, 2 s); Unwrap/DESIGN.md "Principles" 2 (the progress window waits 500 ms) -->

The invalidation rule finishes the job. A row's body reads only what changes rarely (the archive, whether a credential
prompt is up). The polled values are read by `ExpansionProgressView`'s body alone, so a tick re-evaluates that view and
nothing else: not the window, not the other rows, not the icon, whose lookup runs once when the row appears.

<!-- viz: unw-poll -->
A text version: body evaluations per second for the progress window, by design (model arithmetic, not a measurement).

| Design | Updates reaching SwiftUI per second | Why |
|---|---|---|
| Each finished file pushes an update (33,552 files in 0.36 s) | about 93,000 | one per file |
| Pushes coalesced to the display rate | 120 | at most one per frame |
| Unwrap: polled counters | 4 | one per 250 ms tick, whatever the writers do |

In the figure, finished files travel from four writer lanes either to the main actor's state one by one (each a body evaluation and a diff), or into atomic counters that a 250 ms timer reads, sending one sample to the progress view.
<!-- /viz -->
<!-- src: Unwrap/Unwrap/Archiver.swift (`pollInterval`); Unwrap/RESULTS.md "2026-12-19, later: `extract` runs its archives together (1.3)" (33,552 files, 0.36 s); the table is arithmetic -->

The same rule holds in the terminal. `unwrap` draws its rows at the bottom of standard error every 250 ms from the same
polled counters, one `ioctl` for the terminal's size and one `write` per tick. A 20-second Xcode expansion with rows
cost nothing measurable: 1,021.5 and 1,020.4 G instructions against 1,022.0 G twice without.
<!-- src: Unwrap/RESULTS.md "2026-12-19, late night: the tool takes several archives as the app does (1.3)" (rows redrawn every 250 ms from polled counters; the .aea alone, rows against --no-progress: instructions 1,021.5 and 1,020.4 G against 1,022.0 G twice) -->

### 3.12 Search and selection

Two more features touch the whole tree, and both follow the same rules. **Search** matches names across every node,
which for 167,552 entries must not stall the document's queue, where batches arrive and layouts run. A query matches a
name that contains it, case-insensitively: a plain byte comparison when both are ASCII (no `String` is made per name),
and Foundation's case-insensitive range, which also respects canonical equivalence, otherwise. It matches names only,
not paths, since building every path is the cost the design review named. `search(_:)` takes a generation number from an
atomic, sets the query on the queue, and scans 20,000 nodes at a time, each slice taking the content lock alone and then
re-queuing itself, so a batch or a layout runs between slices; a slice that finds its generation superseded ends, and
the awaiting caller gets `nil`. The feature debounces typing with a clock sleep keyed by the query, so a newer query
cancels the wait. A search that has caught up with the tree matches new nodes as they arrive; one still scanning reaches
them in its slices. The map draws matches outlined and everything else veiled, and the outline lists only matches and
the folders holding them (capped at 2,000 rows).
<!-- src: Unwrap/Unwrap/Inspector/InspectorDocument.swift (`search(_:)` and `scanSlice`: generation from an Atomic, `.superseded` returns nil, `searchSlice` = 20000); Unwrap/Unwrap/Inspector/InspectorSearch.swift (`SearchQuery.matches`: ASCII byte scan, else `.caseInsensitive` range); Unwrap/DESIGN.md "The inspector: data, extraction, outline, search", "Search" (names only; Debounce: `.run(id:)` keyed by the query sleeps on the feature's clock first); Unwrap/Unwrap/Inspector/InspectorOutline.swift (`maximumSearchRows` = 2000); LESSONS.md "Unwrap's three test sets (2026-12-19)" (a superseded search must stop: `.run(id:)` restarts) -->

**Extracting a selection** asks the same document for the selected nodes' entries, from a `@concurrent` call, never the
main actor. The result is an `ExpansionSelection`: the entries, and how many leading folders to drop from their paths
(the common parent's depth), so one selected item comes out as itself beside the archive and several come out in a
folder named for them, as Finder does. The extraction then runs through the same `ArchiveExpander` as a whole-archive
expansion, with Disk's `strippedComponents` doing the re-rooting.
<!-- src: Unwrap/Unwrap/ArchiveExpander.swift (`ExpansionSelection`: entries, strippedComponents, itemCount; "so one item comes out as itself beside the archive and several in a folder named for it, Finder-like"); Unwrap/Unwrap/Inspector/InspectorDocument.swift (`extraction(of:)`, off the main actor) -->

### 3.13 Measuring frames

All of this was verified with tools, not by feel. `Tools/frames` reads an app's frame timing from `os_signpost` events:
AppKit signposts every update cycle (`com.apple.AppKit`, `UpdateCycle`, with a start and a deadline), so the gaps
between them show each stall, and the tool reports frames, the target interval, p50, p95, p99 and max, and the number of
frames over 1.5 and 2 times the target. The map adds its own signposts, in the category `inspection`: `Layout`, `Draw`,
`Apply`, `Ingest`, `Transition…`, `ZoomProbe`. A launch argument, `-FrameProbe YES`, adds a small square that changes
every display refresh, so the signposts have something to measure when the map is still.
<!-- src: LESSONS.md "Frame timing for a SwiftUI app: what records (2026-12-19)" (AppKit signposts every update cycle); Tools/README.md `frames`; Unwrap/Unwrap/Inspector/InspectorView.swift (`FrameProbe`); Unwrap/DESIGN.md "Performance rules for UI" -->

One caveat took a day to learn. With the screen locked, AppKit still runs its update cycles, but at 60 Hz on a 120 Hz
display, with a 16.2 ms budget, and a `CADisplayLink` created from a view never fires. Animation Hitches recorded
nothing for a launched app in that state. So the runs below show the map's own costs and are a 60 Hz measurement; 120 Hz
remains to be confirmed on an awake, unlocked display.
<!-- src: LESSONS.md "Frame timing for a SwiftUI app: what records (2026-12-19)" (screen locked: update cycles at 60 Hz, a 16.2 ms budget; Animation Hitches recorded nothing); Unwrap/RESULTS.md "2026-12-19, later: the inspector" ("The screen was locked for every run… 120 Hz remains to be confirmed") -->

Opening Xcode 27.3 RC's `.aea` (167,552 entries) in the inspector, with the Release build, recorded for 7 seconds from
launch:

| What | Result |
|---|---|
| Reading, open to last entry | 1.89 to 1.92 s (the map laid out about 14 times, 6 transitions while streaming) |
| Frames after the first 0.3 s (last three runs) | 389 to 397 frames, p99 19.6 to 19.9 ms, max 24.6 to 28.0 ms |
| Frames over 1.5 times the budget | one or two per run: the window's first appearance (about 385 ms in) and, in one run of three, the frame where reading ends |
| Layout (off the main actor) | p50 1.9 to 2.7 ms, max 3.5 to 6.9 ms |
| Draw (main actor) | p50 0.85 to 1.09 ms, max 1.23 to 1.34 ms |
| Apply (main actor) | p50 0.02 ms, max 0.03 ms |
| A transition frame | 0.14 ms, max 0.21 ms |
| Ingesting a feed burst (off the main actor) | up to 20.6 to 26.6 ms |
<!-- src: Unwrap/RESULTS.md "2026-12-19, later: the inspector" (M3 Ultra 24P+8E, macOS 27.3, `-OpenAction inspect -FrameProbe YES`, screen locked, 60 Hz) -->

What remains at 60 Hz is the window's own first appearance: in the 143 ms gap at the open, 91 of 127 main-thread samples
were spent making the inspector's `NSWindow` and its SwiftUI hierarchy (type metadata, generic instantiation). Hiding
rather than removing the status line's spinner, and loading ICU's formatters early, did not remove the frame where
reading ends, and those experiments were not kept.
<!-- src: Unwrap/RESULTS.md "2026-12-19, later: the inspector" (What the window's first frame spends: 91 of 127 main-thread samples); LESSONS.md "The inspector: streaming a tree into a drawn view (2026-12-19)" (What's left at 60 Hz) -->

## 4. The command-line tool

### 4.1 What it does

`unwrap ARCHIVE…` expands each archive beside itself, as Archive Utility does. The other subcommands inspect and extract
without the app: `extract -d DIR` writes into a chosen folder, `list [-l]` lists entries, `cat` writes entries to
standard output (or runs `--exec CMD` once per entry with the entry on its standard input), `test` verifies every
checksum and MAC without writing, `info` prints a header, and `decrypt` decrypts an `.aea` to a file, optionally a
byte range. Selectors after `--` name the entries to act on, so reading one file out of Xcode's archive does not expand
the rest: that took 8,315 heap allocations in the whole process, none per entry walked.
<!-- src: NativeArchives/Sources/UnwrapCommand/Unwrap.swift (`Unwrap.configuration`: subcommands Expand, Extract, List, Cat, Test, Info, Decrypt; selectors after `--`); Unwrap/RESULTS.md "2026-12-19: inspection and the selection followups, no app regression" (One file out of Xcode's `.aea`: 8,315 heap allocations in the whole process, none per entry walked) -->

The tool behaves as a Unix tool should, and some of that took care. Exit status is 0 for success, 1 for a failure, 64
for a usage error, and 130 for an interruption. The first Ctrl-C cancels and waits while what a stopped expansion made
is removed, and a second exits at once. A reader of standard output that goes away (`| head`) ends the work quietly:
`SIGPIPE` is ignored so the tool sees `EPIPE`, which cancels the work. That choice has a consequence for `cat --exec`.
An ignored signal is inherited across `execve`, so a child started with `posix_spawn` would inherit the ignored
`SIGPIPE` and `SIGTERM` and its own `| head` would get errors instead of ending. The tool spawns children with the
signals the parent ignores reset to their defaults and an empty signal mask, in a process group of their own, so a stop
reaches the whole group.
<!-- src: NativeArchives/Sources/UnwrapCommand/Unwrap.swift (`discussion`: exit status; Ctrl-C; `signal(SIGPIPE, SIG_IGN)`); LESSONS.md "A command per entry, and the signals a child inherits (2026-12-18)" -->

### 4.2 Launch cost

For most archives, `unwrap` finishes before a person could notice, so how long it takes to *start* is a large share of
its time. A listing of a one-file ZIP takes 5.6 ms, `unar` takes 5.6 ms, and `unzip` takes 1.6 ms. A Swift program that
does nothing takes 1.9 ms, and one that links Foundation takes 2.4 ms. For the small StuffIt archives in the
comparisons, launch is about 40% of the time (the rows take 12 to 16 ms).
<!-- src: Unwrap/RESULTS.md "2026-12-18: the `.xip` fixed, howfar cleared, and what the margins are made of" (The small rows' floor: `unwrap --help` 5.2 ms, a one-file zip 5.6 ms (`unar` 5.6 ms, `unzip` 1.6 ms), against 1.9 ms for a Swift "hello" and 2.4 ms with Foundation: 40% of the 12-16 ms StuffIt rows) -->

A process's launch is instructions the CPU runs before your code does. To see where they go, a scratch executable
linking the same modules returned at chosen points, and `time -l` counted instructions (medians):

<!-- viz: unw-launch -->
Instructions by stage of `unwrap`'s launch (a text version of the figure; each row includes the ones above):

| Stage | Instructions | What the step added |
|---|---:|---|
| A Swift "hello" with Foundation (async) | 24.9 M | the process, dyld, the runtime, Foundation |
| The top of `unwrap`'s `main` | 45.9 M | +21 M: dyld binding 1,365 imports (927 libswiftCore's, 137 libSystem's) |
| Arguments parsed | 55.1 M | +9.1 M: swift-argument-parser (conformance lookups, Unicode properties, allocations) |
| A one-file zip listed | 56.9 M | +1.8 M: the work |
<!-- /viz -->
<!-- src: Unwrap/RESULTS.md "2026-12-18: the `.xip` fixed, howfar cleared, and what the margins are made of" (table; "A scratch executable linking the same modules, returning at chosen points; medians of `time -l`'s instructions"; M3 Ultra, macOS 27.3) -->

Listing a ZIP is 1.8 M instructions of the 56.9 M. The rest is the cost of being a Swift program with a few thousand
symbols to bind. **dyld**, the dynamic linker, resolves every imported symbol when the process starts. Page faults
differed by only 17 between the stages, so this is CPU work, not I/O. Profiles of 800 launches each put the time in
dyld's symbol lookup (`GenericTrie::find`, `parse_segment_command`, `hasExportedSymbol`). C programs importing exactly
the binary's symbols from one library measured what each import costs: about 39 K instructions for each of libSystem's
(dyld searches its roughly 40 re-exported sub-libraries in turn) and about 10 K for each of libswiftCore's, with
Foundation's 67 and Concurrency's 82 imports costing next to nothing.
<!-- src: LESSONS.md "Verifying split folders, and what a Swift tool's launch costs (2026-12-18)" (page faults differ by 17; GenericTrie::find, parse_segment_command, hasExportedSymbol; libSystem's 137 cost 39 K instructions each, libswiftCore's 927 about 10 K each, Foundation's 67 and Concurrency's 82 next to nothing); Unwrap/RESULTS.md "2026-12-18…" -->

There is a trick that removes most of libSystem's cost: link `/usr/lib/system/*.tbd` directly so the imports name
`libsystem_kernel`, `libsystem_c`, and the others instead of the umbrella. It saved 3.8 M instructions a launch (7%),
and it was declined. A symbol that Apple moves between those sub-libraries in a later macOS would fail the launch,
where the umbrella would have found it, and a shipped tool should not trade compatibility for 0.4 ms. Lazy binding is
worse, adding 3 M, since most imports are data (descriptors, metadata) that bind at load either way.
<!-- src: LESSONS.md "Verifying split folders, and what a Swift tool's launch costs (2026-12-18)" (Binding libSystem's sub-libraries directly saves the re-export walk: unwrap -3.8 M a launch (-7%); declined); Unwrap/RESULTS.md "2026-12-18…" (Lazy binding is worse (+3 M)); AGENTS memory "Compatible dylib binding" -->

The cost is not static. Version 1.3 added subcommands (expand, extract, list, cat, test, info, decrypt), growing the
binary's `__text` by 22% (5.74 to 7.02 MB). `unwrap --version` went from 61.5 M to 67.7 M instructions, about 1.5 ms: a
launch of about 7 ms, of which dyld binding is about 3.8 ms (20 K fixups against 17 K) and argument-parser building the
command tree about 2 ms.
<!-- src: Unwrap/RESULTS.md "2026-12-19, night: performance pass against 1.2.1, and late opens" (Small archives: `unwrap --version` runs 67.7 M instructions against 61.5 M (about 1.5 ms)… dyld binding (~3.8 ms; 20 K fixups against 17 K) and swift-argument-parser building the command tree (~2 ms, `ArgumentSet.init`)… `__text` (5.74 → 7.02 MB)) -->

### 4.3 Argument parsing

The repository's rule is that executables with options use swift-argument-parser, never hand-parsed
`CommandLine.arguments`. That makes its cost the program's cost, so it was measured on a fork. A parse's cost is in
describing the command, not reading the arguments: one argument costs 4.42 M instructions where eight cost 4.56 M,
because each parse builds the argument set by reflecting over the command's properties, and builds it twice (78% of a
warm parse), then makes two more parsers to check for a completion-script request (10%). A prototype in a copy of the
fork (one argument set per command, an ASCII fast path for snake-casing names, and the completion check only when an
argument could match) cut a warm parse from 4.56 M to 2.19 M instructions (−52%), and a launch by 2.7 M of 9.7 M. For
`unwrap` that is about 0.25 ms of a 5.5 ms launch. It remains a prototype and a candidate upstream change; the shipped
tool uses the stock parser.
<!-- src: Writeups/SwiftArgumentParser-Performance-2026-12-18.md ("What it costs": Wide.parse (8 arguments) warm 4.56 M, (1 argument) 4.42 M; "Where a warm parse goes" 1 (78%) and 3 (10%); "A prototype of the three cheapest fixes": 4.56 M to 2.19 M (-52%), one launch +9.7 M to +7.1 M (-2.7 M); "For `unwrap` that's about 0.25 ms of its 5.5 ms launch"); AGENTS.md "Executables with options use swift-argument-parser" -->

The command also splits its arguments itself, in one place: everything after the first `--` is bound as selectors before
the parser sees the rest (`CommandLineSplit`, bound in a task-local), because a selector may look like an option.

### 4.4 Parallel expansion, and several archives at once

The command's speed on a single large archive comes from the layers below it. In a ZIP, each of Disk's writers decodes
its own files (by default one writer per performance core, and never more than the archive has files); a 7z folder is
split into runs at LZMA2 block boundaries, and the runs decode in parallel; a RAR volume set is found by opening
candidate volumes speculatively in batches (4 at a time, doubling up to the core count, stopping at the first volume
that does not continue the set), so a cold set's headers are read concurrently; and AEA and `.xip` archives use the
chunk pipeline in [section 2.5](#25-the-pipeline-inside-a-format-chunks-a-walker-and-writers).
<!-- src: NativeZipArchive/Sources/NativeZip/ZipArchive+Extraction.swift (`writers`: "Default: one per performance core", "No more writers than the archive has files"; each writer decoding its own); LESSONS.md "Verifying split folders…" and Native7z/RESULTS.md (LZMA2 runs); NativeRar/Sources/NativeRar/Volumes.swift (batches of 4, doubling up to a core's worth, `DispatchQueue.concurrentPerform`); LESSONS.md "The app against its command-line tool…" (header walks on cold files are latency-bound; independent volumes walked concurrently, speculation bounded) -->

The interesting problem arrives with more than one archive. A lone Xcode archive leaves about two thirds of the cores
and most of the file-system lanes idle, yet a second one beside it on the same volume gains nothing: the two together
take as long as the two in turn, and four together took 1.65 times as long as in turn. The limit is the file creation
inside APFS, which nothing the process can see (CPU, its own lanes) reports. So `ExpansionAdmission`, one object per
process, decides what starts:

- Many-file archives on one volume start in turn, each as the last reaches its passes. The first result arrives in a
  quarter of the time.
- Archives of few large files (a single big stream each) run together, since each one uses a decoder and the volume's
  lanes are nearly idle.
- A waiting expansion shows "Waiting to expand…" and its stop button cancels it before anything is staged.
- Memory is admitted by estimate against half of physical memory, and a container's backlog, measured as the fraction of
  a window its slot queue was waiting (with a settle time per kind of work, since an extraction shows no backlog while
  its decoders fill), is used only where it can be seen.

<!-- viz: unw-admission -->
Time to finish, by how the archives are started (seconds; a text version of the figure):

| Set (M3 Ultra) | Each takes the machine | Admission (`ExpansionAdmission`) | In turn (sum of each alone) |
|---|---:|---:|---:|
| 4 Xcode archives (2 `.aea`, 2 `.xip`, 167 K entries each) | 64.3 | 40.1 | 38.9 |
| 8 x 400 MB single-file `.xz` | 2.47 | 2.74 | about 17 |

With admission, the four Xcode archives are ready at 12.0, 23.3, 30.4, and 40.1 s.

The figure shows the gate: four Xcode archives wait under "Waiting to expand…" and are admitted one at a time as each reaches its passes (ready at those times), while eight single-file `.xz` archives are all admitted at once.
<!-- /viz -->
<!-- src: Unwrap/RESULTS.md "2026-12-19, late: many archives at once (1.3)" (table; 4 Xcode archives 64.3 s before, 40.1 s with admission (ready at 12.0 / 23.3 / 30.4 / 40.1 s), 38.9 s in turn; 8 x 400 MB .xz 2.47 / 2.74 / ~17 s; M3 Ultra 24P+8E, 256 GB, one volume); LESSONS.md "Many expansions at once: what the process can and can't see (2026-12-19)" -->

The design came from measurements that failed. A shared slot pool per volume (Disk's `VolumeSlots`) cut the four from
64.3 to 44.7 s, and only running many-file archives in turn matched the in-turn time. A backlog fraction read over one
100 ms tick swung enough to admit a third archive, so the history is a window. And the coordinator that decides whether
`extract -d` archives may run together by comparing their paths (they may meet in one folder) was first written to
re-check every waiter against every earlier archive at every event. It passed all tests and was free for eight archives.
With 200 disjoint archives of 500 small files it spent two thirds of its samples on set intersections, and the run took
6.2 to 14.1 s against 2.4 s in turn. Each archive's paths are now looked up once in an index of those already said, and
each waiter's check is two comparisons: 2.35 s, as fast as one process doing them in turn.
<!-- src: LESSONS.md "Many expansions at once: what the process can and can't see (2026-12-19)" (VolumeSlots cut the four from 64.3 to 44.7 s; single-sample fractions are noise) and "Coordinators that re-check every waiter against every peer (2026-12-19)"; Unwrap/RESULTS.md "2026-12-19, later: `extract` runs its archives together (1.3)" (200 disjoint ZIPs of 500 small files: together before 6.16-14.1 s, after 2.35 s, 1.2.1 one process in turn 2.44 s) -->

Where archives are few and large, running together pays. Eight ZIPs, each holding one 100 MB base64 file, take 0.75 s
together against 1.65 s in turn (2.1 times less), because each archive is a single decoding stream that leaves the
machine idle. Small files gain nothing and lose nothing: the volume's lanes are the limit, and one archive already fills
them.
<!-- src: Unwrap/RESULTS.md "2026-12-19, later: `extract` runs its archives together (1.3)" (8 x one 100 MB base64 file (77 MB ZIPs, deflate -1): together 0.75 s, in turn 1.65 s; "eight together take 2.1x less time than in turn"; small files: no gain, no loss) -->

### 4.5 Against the other tools

Each comparison runs every command on a fresh folder (unwrap expands an APFS clone beside itself; the others extract
into an empty folder), with hyperfine in two passes with the commands in opposite orders, then again under
`Tools/compare-runs` for instructions, cycles, and peak memory. The numbers below are mean seconds from the 2026-12-18
run, on the M3 Ultra (24P+8E, 256 GB, macOS 27.3), with load around 3 to 7; the ratio is the other tool's time over
`unwrap`'s.

<!-- viz: unw-compare -->
Mean seconds, `unwrap` against each format's usual tool (a text version of the figure):

| Archive | `unwrap` | Other tool | Ratio |
|---|---:|---|---:|
| SDK zip (19.4 MB, 91 MB written) | 0.19 | `ditto -x -k` 1.63; `unzip` 1.07 | 8.7x; 5.7x |
| SDK 7z | 0.25 | `7zz x -snld20` 0.76 | 3.0x |
| SDK aar | 0.17 | `aa extract` 1.06 | 6.1x |
| SDK tar.gz | 0.17 | `bsdtar -xf` 1.60 | 9.2x |
| SDK tar.bz2 | 0.17 | `bsdtar -xf` 2.52 | 15.1x |
| SDK XAR (gzip) | 0.19 | `xar -xf` 1.40 | 7.3x |
| big.7z (4.8 GB written) | 0.80 | `7zz x` 1.01 | 1.3x |
| big.7z, verified | 0.36 | `7zz t` 0.56 | 1.5x |
| VTK RAR5, solid (1.78 GB) | 1.02 | `unrar x` 1.26; `unar` 3.84 | 1.2x; 3.7x |
| sg2 RAR5, 7 volumes (2.66 GB) | 1.21 | `unrar x` 7.49; `unar` 11.74 | 6.2x; 9.7x |
| howfar, RAR 2.9 (29,210 items) | 1.20 | `unrar x` 5.88; `7zz x` 5.22 | 4.9x; 4.4x |
| MITgcm, RAR 2.9 | 0.16 | `unrar x` 1.42; `7zz x` 1.17 | 8.8x; 7.3x |
| S3, RAR 2.9 PPMd | 0.19 | `unrar x` 2.25; `7zz x` 1.80 | 11.7x; 9.4x |
| code4bench, RAR 2.9 (6.86 GB written) | 3.04 | `unrar x` 7.61; `7zz x` 7.65 | 2.5x |
| BirdFluWAVE.sitx | 0.32 | `unar` 1.01 | 3.1x |
| OrgPlus1.0.sit (classic StuffIt) | 0.012 | `unar` 0.020 | 1.7x |
| Xcode 27.3 RC `.xip` (9.57 GB) | 11.21 | `xip --expand` 48.94 | 4.4x |
<!-- /viz -->
<!-- src: Unwrap/COMPARISONS.md "2026-12-18: the passes spread and split 7z verification, against 1.2.1 and every other tool" ("The README's tables, new `unwrap` against each format's usual tool"); tool versions in "2026-12-17" and Unwrap/RESULTS.md "2026-12-13" (7-Zip 26.06, UnRAR 7.30 beta 2, unar 1.10.7, bsdtar 3.5.3) -->

A later run, on 2026-12-19 with the new inspection subcommands and the `.aea`'s mapping, repeats the picture with larger
ratios (`ditto` 2.63 s, 13.1 times) because the other tools' SDK rows ran slower under `fseventsd` and Spotlight load
while `unwrap`'s rows did not move, so the 2026-12-18 ratios above are the steadier figures. The `.xip` in that run:
`unwrap` 10.17 s against `xip --expand` at 47.5 s (4.7 times, 186 s of CPU).
<!-- src: Unwrap/COMPARISONS.md "2026-12-19: archive inspection, the selection followups, and the `.aea`'s mapping, against 1.2.1 and every other tool" (the final paragraph about the other tools' SDK rows running slower; `.xip` 10.17 vs 47.5 (4.7x; 186 s CPU)) -->

Against its own previous release, `unwrap` changes less than the noise: in the 2026-12-19 run, every row but the flagged
ones is within about 7% and its standard deviation, with instructions within 2.7%, except the two changes that were made
on purpose (7z verification at 95% less time, and the `.aea` at 5% less). The comparison tooling flags a row where the
new build is more than 5% slower and by more than the old build's standard deviation, or runs 3% more instructions, and
every flagged row is re-run with more rounds. Five were flagged on 2026-12-19, and one was real: the `.aea` was 10%
slower, and an A/B on one binary put it on the mapping, which asking for each segment ahead (`MADV_WILLNEED`) fixed.
<!-- src: Unwrap/COMPARISONS.md "How it's run" (flags: more than 5% slower and by more than old's sigma, or more than 3% more instructions) and "2026-12-19: archive inspection…" (Five rows were flagged and re-run; The `.aea` was real: +10% in the re-run; "Every other row is within ±7% and its σ, with instructions within ±2.7%") -->

### 4.6 Where the margins end

Not every row is a big win, and the thin ones say what the limits are.

- **VTK (RAR5, one solid 1.78 GB stream) is 1.2 times `unrar`.** One thread decodes a single solid stream, with `pwrite`
  overlapped on the file-system lanes: 853 ms busy, with `RAR5Decoder.decodeFast` 59% of it, the bit refill 9%, and
  unaligned loads and stores 13%. A single solid stream cannot be split, so a faster decoder is the only lever.
- **big.7z (LZMA2, one 4.8 GB file) is 1.3 times `7zz`.** 95% of samples are in the LZMA range decoder on 25 threads,
  and the wall time is flat from 12 to 32 decoders (700 to 740 ms), so decoding stops being the limit at about 12; `7zz
  t` decodes it in 0.56 s, so writing costs about 0.15 s.
- **Verifying big.7z took 7.48 s, 13 times `7zz t`'s 0.56 s,** until verification learned to split a folder the way
  extraction did. The parallel path for one operation did not cover its sibling, because the run planning lived inside
  extraction. It was factored out, and verification now combines each entry's CRC from its runs' pieces (CRC-32's
  combine operation): 0.36 s. When a mode becomes parallel, list the other modes reading the same data and time each
  against the reference tool.
<!-- src: Unwrap/RESULTS.md "2026-12-18: the `.xip` fixed, howfar cleared, and what the margins are made of" (VTK 853 ms busy, decodeFast 59%, bit refill 9%, unaligned loads and stores 13%; big.7z 95% of samples in the LZMA range decoder on 25 threads, flat from 12 to 32 decoders: 700-740 ms; 7zz t 0.56 s; `unwrap -t big.7z` 7.48 s on one thread, now 0.36-0.62 s); Unwrap/COMPARISONS.md 2026-12-18 table; LESSONS.md "Verifying split folders, and what a Swift tool's launch costs (2026-12-18)" -->

The `.xip` is a case where the margin was lost and recovered. A change to Disk's pass loop made the hard-link pass
(32,169 links in Xcode's `.xip`) take 6.2 s instead of 3.3 s, and the `.xip` 22% slower than the previous release,
though CPU time and instructions were equal. The cause was claim order: workers claiming consecutive items worked on
neighbors in the same directory and contended on it. Spreading the claims so concurrent workers land far apart, at the
width where `linkat`, creation, and `mkdirat` peak (6 threads, one cluster's performance cores), put the `.xip` at 10.72
s against the release's 10.96 s. A new test sweeping widths 1 to 7 failed with the slots miscounted where the 244
earlier tests had passed. [APFS.md](../Disk/APFS.md) covers the file-system side of that.
<!-- src: Disk/RESULTS.md "2026-12-18: the passes' claims spread, and a width of their own" (hard links 3,261 -> 6,165 ms for 32,169 links; the claim order; probes found linkat, creation and mkdirat peak at 6 threads; `.xip` 13.98 -> 10.72 s (1.2.1: 10.96 s); a new test sweeps widths 1-7: it failed where the 244 earlier tests passed); Unwrap/RESULTS.md "2026-12-18…" (10.96 ± 0.40 s for 1.2.1, 10.72 ± 0.50 s new) -->

## 5. How it is built, tested, and released

Everything about the app's lifecycle is a `mise` task in `Unwrap/mise.toml`, so a build or a release is one command
whoever runs it:

| Task | What it does |
|---|---|
| `mise run build [--release]` | builds the app, Debug as "Unwrap Debug.app" or Release as "Unwrap.app", the one to measure |
| `mise run test` | unit tests (Debug); `--archives` real-archive tests; `--ui` the UI tests; `--all` |
| `mise run version` | prints or changes the version and build; the literals `unwrap --version` prints are written from it |
| `mise run archive [--notarize]` | archives a Release build, exports it with Developer ID signing, and checks it for notarization |
| `mise run notarize` | uploads the export to Apple, staples the ticket, and zips it |
| `mise run publish` | makes the GitHub release with the app's and the tool's zips, and updates the Homebrew casks |
| `mise run bench` | expands every format's test archives through the app, timed by its own log line |
| `mise run compare` | times `unwrap` against the older release and each format's usual tool, interleaved |
| `mise run icons` | draws the app's icons |
<!-- src: Unwrap/mise.toml (task descriptions: build, test, version, archive, notarize, publish, bench, compare, icons) -->

**Three test sets.** Unit tests on scripted clients run in Debug and take a few hundredths of a second (46 tests).
Real-archive tests (`UnwrapArchiveTests`) sweep the archive-coverage set through the live expander and inspector in
Release, in 6.5 to 8.3 s (35 tests). UI tests drive the Release app through XCUIAutomation (7 tests, 27 s) and take over
the screen. The unit tests need no sleeps: a controlled clock that registers sleepers and lets the test wait for a
sleep to start before advancing it replaced polling.
<!-- src: LESSONS.md "Unwrap's three test sets (2026-12-19)" (46 tests, 0.02-0.04 s; 35 tests, 6.5-8.3 s; 7 tests, 27 s; `ControlledClock.waitForSleep(endingIn:)`) -->

`mise run bench` times each format's test archives through the app, from the app's own log line (the expansion from its
start to the tree published, without the launch). On the SDK-shaped set (one tree of 6,649 items, 91 MB, in six formats)
the app's expansions took 0.156 to 0.260 s (aar 0.168, ditto's ZIP 0.177, 7z 0.252, tar.lzma 0.260), and the
archive-coverage set 0.054 to 0.073 s.
<!-- src: Unwrap/RESULTS.md "2026-12-19: inspection and the selection followups, no app regression" (`mise run bench`, one round: the SDK-shaped set 0.156-0.260 s, archive-coverage 0.054-0.073 s) and "How it's measured" (sdk-shaped: 6,649 items, 91 MB, in six formats; timed by the app's log line); M3 Ultra (24P+8E), macOS 27.3 -->

**Probes inside the app.** Launch arguments turn the app into its own test rig: `-FrameProbe YES` for a square that
changes every refresh, `-MapZoomProbe YES` for the scripted zoom, and `-MapPanProbe YES` for a pan the UI tests drive
and the app reports. Scripted interaction inside the app beats driving it from outside: it needs no Accessibility
permission and records in the same trace as the signposts. Every launch of the app for measurement passes `--args
-RevealsExpandedItems NO`, or each archive opens a Finder window.
<!-- src: LESSONS.md "Continuous zoom in Unwrap's map (2026-12-19)" (A scripted interaction inside the app beats driving it from outside); Unwrap/Unwrap/Inspector/MapPane.swift (`MapZoomProbe`), InspectorView.swift (`FrameProbe`); Unwrap/UnwrapUITests/UnwrapUITests.swift (`-MapPanProbe`); AGENTS.md "Repository" (`Unwrap` row: bench and any launch pass `--args -RevealsExpandedItems NO`) -->

The UI tests have their own rules, learned by failing: `XCUIApplication.open(_:)` launches a new instance even when
one is running, so opening an archive in the running app goes through the open panel; reading a missing element's label
in a failure message is fatal to the runner; and Xcode's parallel testing launches several runners that close each
other's app, so it is off. They also found what no other test did, an outline row with no VoiceOver label.
<!-- src: LESSONS.md "Unwrap's three test sets (2026-12-19)" -->

**Release.** `archive` builds the Release app and exports it with Developer ID signing. Notarization is Apple's check of
a signed build: `notarize` zips the export, uploads it, waits for the verdict, and staples the ticket to the app. The
ticket covers every signed binary in the submission by code hash, so the embedded `unwrap` copied out on its own passes
the notarization check and runs quarantined from Terminal, and shipping the tool needs no second submission (a bare
Mach-O cannot be stapled anyway). The tool's zip is therefore the notarized app's own `Contents/Helpers/unwrap`, and
`publish` checks the zip holds exactly that binary (`cmp`). Publishing is public and outward-facing, so it has a
`--dry-run` that checks everything and shows the release notes and the casks' diff without sending anything. The git
preconditions (branch, fast-forward, clean casks, `git push --dry-run`) are checked before anything is sent, because an
adversarial review found that a push failing after the irreversible release left a local commit and a re-run that
reported success.
<!-- src: LESSONS.md "Publishing: releases, casks, and measuring against other tools (2026-12-11)" (A notarization ticket covers every signed binary in the submission; the adversarial review of the publish task); Unwrap/RESULTS.md "2026-12-13: 1.2.0 against 1.1.2" (`mise run notarize` zips the notarized app's own `Contents/Helpers/unwrap`; `publish` checks the zip holds exactly that binary (`cmp`)); Unwrap/mise.toml (`publish`) -->

The app and its tool share one version: `mise run version` writes the literals that `unwrap --version` prints, and
checks they agree with the app's `Info.plist`.
<!-- src: PACKAGES.md "NativeArchives" row (`--version` from `UnwrapVersion`, literals `mise run version` writes with the app's and checks (2026-12-19)) -->

## Glossary

Each term is bold where the text first defines it; this list collects them alphabetically. Terms about the CPU are in
[FOUNDATIONS.md's glossary](../Bytes/FOUNDATIONS.md#glossary), terms about tasks, executors, and the concurrency
primitives in [CONCURRENCY.md's glossary](../Bytes/CONCURRENCY.md#glossary), and terms about the file system in
[APFS.md's glossary](../Disk/APFS.md#glossary).

- **aggregate**: a rectangle on the map standing for a run of items too small to draw, labeled with a count.
- **chunk source**: the part of a format's pipeline that decodes an archive into large buffers with many decoder tasks,
  delivered in stream order.
- **client**: in TCA26, a protocol behind which a feature's side effects live, so tests replace it with a scripted one.
- **credentials**: a password or key an archive needs, asked for once and passed to the format's reader.
- **dyld**: the dynamic linker, which resolves a process's imported symbols before `main` runs.
- **hosted window**: an `NSWindow` made by the app delegate with an `NSHostingView` for SwiftUI content, as opposed to a
  SwiftUI scene.
- **inspector**: the window that draws an archive's contents as a zoomable map with an outline beside it.
- **invalidated**: marked by Observation as needing its `body` run again, because a value it read has changed.
- **main actor**: the main thread as Swift's type system sees it; code isolated to it runs there.
- **map snapshot**: an immutable struct of arrays (rectangles, fills, names, paths) laid out off the main actor, which
  the main actor only draws.
- **ordered strip treemap**: a treemap layout that fills strips across a rectangle's shorter side in the items' own
  order, closing a strip when the next item would worsen its worst aspect ratio.
- **polled counters**: atomic integers that workers bump and a UI reads on a timer, instead of workers pushing updates.
- **signpost**: an `os_signpost` event or interval recorded into a trace, used here to time layouts, draws, and frames.
- **staging**: expanding into a hidden folder beside the archive and moving the finished tree into place, so a failed
  expansion leaves nothing.
- **transform**: the scale and origin from which the map is seen; panning and zooming change it, and the last snapshot
  is drawn under the matching affine transform.
- **walker**: the calling task, which parses decoded chunks in order into entries for a sink.
- **writer**: a task that compresses and writes one file at a time, entering the file system through a limit.
