# Inside Unwrap: an archive app and a command-line tool that share one fast engine

An archive program has to decode quickly, create files as fast as the file system takes them, and keep its window
moving while it does both. This document explains how Unwrap, a macOS app, and `unwrap`, the command-line tool inside
it, do that with one shared engine, and what it costs to show an archive of 167,552 entries on screen.

**What Unwrap is.** It replaces Archive Utility, the program macOS opens archives with. It expands ZIP, 7z, RAR,
StuffIt, Compact Pro, LHA, Microsoft cabinets, Apple Archive and Apple Encrypted Archive, Xcode's `.xip`, XAR,
installer packages (to look inside and extract, never to install), Outlook's `winmail.dat`, Debian and RPM packages,
`ar`, tar, cpio, compressed files, and the classic Mac encodings, including sets split into parts. The app expands an
archive beside itself, or opens an **inspector** that draws its contents as a map you can zoom into. The tool does the
same from a shell. This document describes version 1.6.0.
<!-- src: ~/Code/Unwrap/README.md ("Opens nearly everything", "Performance" (Unwrap 1.6)); NativeArchives/Sources/UnwrapCommand/Unwrap.swift (`abstract`) -->

**How to read it.** Each Apple term is in **bold** where it is defined and
collected in the [Glossary](#glossary). Sections 1 and 2 describe the architecture, section 3 the interface, and
section 4 the tool. [APFS.md](../Disk/APFS.md), [CONCURRENCY.md](../Bytes/CONCURRENCY.md), and
[OPTIMIZATION.md](../Bytes/OPTIMIZATION.md) cover the layers underneath.

**The machine.** Numbers are from an Apple M3 Ultra (24 performance and 8 efficiency cores, 256 GB), macOS 27.3 and
27.3.1, release builds with Xcode 27.3 and Swift 6.4.4. A few are from macOS 27.2.1 on the same machine, and each
says so.
<!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0, against 1.5.0 and every other tool" (M3 Ultra 24P+8E, 256 GB, macOS 27.3.1, Swift 6.4.4); Unwrap/RESULTS.md "2026-12-13: 1.2.0 against 1.1.2" (macOS 27.2.1) -->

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
  - [2.8 Looking inside without expanding](#28-looking-inside-without-expanding)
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
  - [3.14 Writing the views and features: SwiftUI and TCA26](#314-writing-the-views-and-features-swiftui-and-tca26)
- [4. The command-line tool](#4-the-command-line-tool)
  - [4.1 What it does](#41-what-it-does)
  - [4.2 Launch cost](#42-launch-cost)
  - [4.3 Argument parsing](#43-argument-parsing)
  - [4.4 Parallel expansion, and several archives at once](#44-parallel-expansion-and-several-archives-at-once)
  - [4.5 Against the other tools](#45-against-the-other-tools)
  - [4.6 Where the margins end](#46-where-the-margins-end)
- [5. How it is built, tested, and released](#5-how-it-is-built-tested-and-released)
- [Glossary](#glossary)
- [Further reading](#further-reading)

## 1. What Unwrap is

### 1.1 One engine, two front ends

Opening an archive is one job with two audiences: a person who double-clicks a file, and a script that types a
command. Writing it twice would give two sets of bugs, so Unwrap is two programs built from one library:

- **The app** (a Mac application, made with Apple's Xcode and holding its state with TCA26, described in
  [section 2.7](#27-the-app-features-clients-and-windows)) opens archives from **Finder** (the Mac's file browser), a
  drag onto it, or the system's open dialog. It either expands them, as Archive Utility does, or opens an inspector window for the archive's contents.
- **The tool** (`unwrap`), a program run by typing its name in a terminal, is the `UnwrapCommand` library of NativeArchives (the layer over every format) behind a
  five-line `main`, built twice: as a SwiftPM executable, and as the copy the app embeds at
  `Contents/Helpers/unwrap` (a Mac app is a folder, its **bundle**, that Finder shows as one icon), which Settings can install into `/usr/local/bin`. The two are the same code, and they give
  identical output, exit statuses, and trees.
<!-- src: Unwrap/RESULTS.md "2026-12-13: 1.2.0 against 1.1.2" ("One tool": identical stdout, stderr, exit status, trees); Unwrap/Unwrap/CommandLineTool.swift -->

Neither front end knows a format. Both ask NativeArchives to open a path, and it returns an `Archive` that can extract,
list, verify, and read entries, whatever the format. A new format adds an adapter to that layer, and the app and the
tool gain it with no code of their own ([section 2.3](#23-nativearchives-archive-and-archivereading)). One exception
is a matter of registration: archives inside Windows programs (`.exe` self-extractors and installers that hold a
cabinet) are opened by the tool, and the app does not claim `.exe` files.
<!-- src: ~/Scratch/unwrap-release.noindex/notes-1.4.0.md ("Archives inside Windows programs (.exe), with the unwrap tool") -->

### 1.2 What an expansion does, as Archive Utility does it

People expect a replacement to behave like what it replaces. Double-clicking an archive in Finder expands it next to itself, and the result has a particular shape that people
depend on: an archive with one top-level item expands to that item, and an archive with several expands into a folder
named for the archive. Names, permissions, timestamps, and **extended attributes** (small named pieces of data attached to a file) arrive as the
archive stored them, and what came from the internet keeps its **quarantine** mark, which **Gatekeeper** (macOS's check
on downloaded programs) reads before it lets one run. The work happens in a hidden staging
folder beside the archive, and the finished tree is moved into place at the end, so a failed or cancelled expansion
leaves nothing behind but a folder that is removed in the background.

NativeArchives' `ArchiveExpansion` does all of that on the staging of Disk (the package that writes trees to the file
system): it sweeps stale staging folders, stages, extracts, publishes the result under the right name, and discards
what a failure leaves. The app and `unwrap`'s default command (`expand`) call the same function, which is why they
give the same trees.
<!-- src: NativeArchives/Sources/NativeArchives/ArchiveExpansion.swift -->

An expansion that crashes mid-way is handled too: the app keeps a journal of the folders it is expanding in
(a file in `Application Support/Unwrap` for each running copy) and sweeps them at the next launch.
<!-- src: PACKAGES.md "Unwrap" row (a journal of folders being expanded in, swept at the next launch after a crash or force quit) -->

### 1.3 The headline

Xcode, Apple's development environment, is a large public example: its release candidate comes as a `.xip` and as an
Apple Encrypted Archive (`.aea`), each about 2 GB, holding about 167,500 items. The table says how long each way of
expanding them takes, from the start of the program to its end.

| Archive | Unwrap (app) | Archive Utility | `unwrap` | Apple's command-line tool |
|---|---:|---:|---:|---:|
| `.xip` (2.1 GB, 9.6 GB written) | 11.3 s | 53.8 s | 11.1 s | `xip --expand` 50.0 s |
| `.aea` (2.2 GB, 10.4 GB written) | 9.9 s | 72.2 s | 8.8 s | `aa extract` 42.9 s |

The app expands each in about a fifth to a seventh of Archive Utility's time, and `unwrap` is about 4.5 and 4.9 times
as fast as Apple's tools. The app's figures include the second it waits before quitting; the expansion alone, as it
logs it, takes 9.9 and 8.5 seconds. Archive Utility's were measured the same way on macOS 27.2.1.
<!-- src: ~/Code/Unwrap/README.md "Xcode" (11.3 / 53.8 / 11.1 / xip 50.0; 9.9 / 72.2 / 8.8 / aa 42.9; logged 9.9 and 8.5; Archive Utility on macOS 27.2.1); Unwrap/RESULTS.md "2026-12-31: 1.6.0's app" (.xip 9.9 (11.3), .aea 8.5 (9.9)); Unwrap/COMPARISONS.md "2026-12-31" (11.140, 8.814; xip 50.049; aa 42.923) -->

The rest of this document is about why. The short answer has three parts: decode on every core and write to the file
system only as fast as it can take files (sections 2 and 4), keep everything that is not drawing away from the **main
actor**, Swift's name for the thread that draws the window (section 3), and spend as little as possible before the first byte is read (section 4.2).

## 2. Architecture

### 2.1 The layers

A program that knows about windows, file systems, and twenty archive formats in one place cannot be changed safely. Four
layers sit between an archive's bytes and a window or a terminal, and the lower ones know nothing of the ones above.
The table names what each knows.

<!-- viz: unw-layers -->
The layers, from the bottom (a text version of the figure):

| Layer | Packages | What it knows | What it never knows |
|---|---|---|---|
| Bytes | `Bytes`, `BytesCompression`, `BytesCrypto`, `BytesAsync` | cursors, SIMD scans, every codec and cipher, waiting primitives | any archive format |
| Formats | `NativeZipArchive`, `Native7z`, `NativeRar`, `NativeStuffIt`, `NativeLha`, `NativeCab`, `NativeTNEF`, `NativeAEA`, `NativeMacEncodings` | one family of containers: headers, entries, methods, encryption | the others, or any window |
| Disk | `Disk` | writing a tree: contained paths, staging, writers, metadata, `decmpfs`, quarantine, progress counters | what format the entries came from |
| NativeArchives | `Archive`, `ArchiveReading` adapters, `ArchiveExpansion`, `ExpansionAdmission`, `UnwrapCommand` | which format a path is, which files make its set, one set of options, results, and errors | how any decoder works |
| Front ends | the app's TCA26 features and windows; the `unwrap` executable | what to show, when | any format |
<!-- /viz -->

Each row depends only on the rows above it in the table, so a new archive format touches one row and an adapter.
<!-- src: PACKAGES.md "NativeArchives", "Disk", and format rows; AGENTS.md "Repository" (NativeTNEF) -->

### 2.2 The formats and the shape they share

Each format package is a complete reader and extractor of its container, built on Bytes' cursors and BytesCompression's
decoders, with no use of zlib, libarchive, or any C library for the algorithms. They differ in what they read, but they
keep one shape, so the layer above has no special cases:

- **Decoders** take their limits at `init` (a window or dictionary size past the limit throws before anything is
  allocated), take per-stream parameters in `reset(…)`, and decode with `decompress(_:into:) -> TransformProgress`. A
  call given input or room makes progress unless it returns `.needsInput` with fewer bytes unconsumed than a unit needs,
  so no driver counts stalls.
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

`Archive` is the layer's public face. `Archive.open(at:credentials:)` detects the format (first bytes, then extension),
opens the matching reader, and returns an `Archive` whose `extract`, `verify`, `catalog`, and `read` do what their names
say. Behind it is one protocol, `ArchiveReading`, and one enum of readers:

```swift
package protocol ArchiveReading: Sendable {
    var format: ArchiveFormat { get }
    var knownEntryCount: Int? { get }
    var problems: [ArchiveFailure] { get }   // what is wrong with the archive itself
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
`disk`, `credential`, `cancelled`), so callers switch over cases instead of casting an `any Error`.

`Archive.reading` is the only `switch` over the reader enum, which has one case per container:

```swift
package enum Reader: Sendable {
    case zip(ZipArchive, password: String?)
    case appleEncryptedArchive(AEAArchive)
    case appleArchive(AppleArchiveFile)
    case xip(XIPArchive)
    case compressedFile(CompressedFile)
    case stream(StreamArchive)          // tar, cpio, ar, or RPM, plain or compressed
    case macEncoded(MacEncodedFile)     // MacBinary, BinHex, uuencode, AppleSingle
    case sevenZip(SevenZipArchive)
    case rar(RarArchive)
    case stuffIt(StuffItArchive, password: String?)
    case lha(LhaArchive)
    case cabinet(CabinetArchive)
    case tnef(TNEFArchive)              // winmail.dat
    case xar(XARArchive)
    case package(InstallerPackage, PartFailures)
    case debian(DebianPackage)
    case splitFile(SplitFile)           // numbered parts of a file in none of these formats
}
```
<!-- src: NativeArchives/Sources/NativeArchives/Archive.swift (`Archive.Reader`, trimmed) -->

A new format adds its `Reader` case, its arm in `Archive.reading`, an adapter (`ZipReading`, `RarReading`, and so
on), its `ArchiveFormat`, and its `ArchiveError` case. The app and the tool need nothing.

An installer package shows what the shape buys. A `.pkg` is an archive (XAR) whose members are themselves archives: each
component's files and scripts. Its adapter is a **composite**, a list of parts, each a folder and the reader of what is
in it. Each part is an extraction of its own into its folder, one part at a time on every core, so memory is one part's
worth; a damaged part is reported and the others are still listed and extracted; and one progress count and one
selection span them all.
<!-- src: NativeArchives/ARCHITECTURE.md §1 ("An archive made of archives is a CompositeReading") -->

The layer also owns what is common to them: **credentials** (a password or key asked for once, the request carrying what
kind it is), `ExpansionProgress` (what a row of the progress window or a terminal shows, built from Disk's counters),
and the admission that decides how many expansions run together ([section 4.4](#44-parallel-expansion-and-several-archives-at-once)).

#### Sets of files, and damage

An archive is not always one file. RAR splits into volumes, ZIP has its `.z01`, `.z02`, …, `.zip` sets, and any file
can be cut into numbered parts (`NAME.7z.001`). `ArchiveVolumeSet` groups files by name, so that any volume stands for
its set, and a set opened twice, or with several of its parts selected, expands once. What is opened is an
**archive source**: the file, or the parts joined, with the format detected from their bytes. Formats that find their
own volumes are opened by path, the Apple formats, tar, cpio, and compressed files read the parts through Disk's
multi-part input, and StuffIt, XAR, and the Mac encodings get them joined in a temporary file.
<!-- src: NativeArchives/Sources/NativeArchives/ArchiveVolumeSet.swift; NativeArchives/ARCHITECTURE.md §1 ("ArchiveSource", "A set is one archive") -->

A set that is not whole says so in every use, naming the file. Archives that are damaged in other ways do the same:
`Archive.problems` lists what is wrong with the archive itself (a missing volume, a header that cannot be read and
hides what follows), separately from what goes wrong with an entry. Extracting and verifying report them too. When every
entry the archive lists is whole you still get them, with a warning, because the alternative is to show fewer files
without a word.
<!-- src: NativeArchives/Sources/NativeArchives/ArchiveReading.swift (`problems`); NativeArchives/ARCHITECTURE.md §1; notes-1.4.0.md ("Damage that used to pass quietly is reported") -->

### 2.4 Disk: writing the tree

Decoding is rarely the slow part of expanding a large archive. A hundred thousand files cost a hundred thousand
creations, and APFS does those one transaction at a time. The Disk package is what turns a stream of decoded entries
into a tree on disk without ever starving or flooding the file system: it keeps every path inside the destination,
stages the tree and publishes it at the end, writes each file with one writer per job, limits how many writers are
inside the kernel at once, applies metadata in passes, and compresses transparently where Apple's own tools do.
[APFS.md](../Disk/APFS.md) is the document about that; two facts from it matter here. File creation on APFS peaks at the
number of performance cores in one cluster (6 on this machine) with nothing else running, so Disk caps the writers that
are inside the file system at about that width (5 lanes beside decoders, 6 for the passes after the walk) and lets the
rest of its tasks do CPU work: decoding and compressing. (**APFS** is the Mac's file system.)
<!-- src: AGENTS.md "Ground rules" ("File systems": APFS creation and links peak at a cluster's performance cores (6 on the M3 Ultra) with nothing else running, 5 lanes beside decoders; keep CPU work outside the file-system limiter) -->

Second, Disk reports progress as **polled counters**: an `ExtractionProgress` is a set of atomic integers (bytes
written, files finished, stage) that writers bump and anyone may read at any moment. Nothing is pushed to a UI, and
nothing uses Foundation's `Progress`. That choice is why the progress window costs nothing ([section
3.11](#311-progress-without-pushing)).
<!-- src: AGENTS.md (memory "Progress without Foundation Progress"; "Shared designs": Progress is Disk's `ExtractionProgress` (polled atomic counters), never Foundation's `Progress`) -->

#### Archives that are not in the page cache

A benchmark that rereads one file never sees the disk, because the second read comes from memory. An archive you have
just copied, or open after a restart, does not: every mapped page that is touched for the first time is a page fault,
and a decoder that takes them one at a time waits for the disk once per page. The mapped readers therefore use
**read-ahead**: they ask for what is coming. The request is `fcntl` with `F_RDADVISE`, which queues the reads and returns at once;
`madvise(MADV_WILLNEED)` on macOS waits while the pages are read (54 ms against 5 for 146 MB). The read-ahead is cut by
positions in the file, in stretches of 16 MiB, and remembered in the mapping, so that many writers of small entries and
parallel decoders ask once between them.
<!-- src: LESSONS.md "Cold archives: the advice that waits, and a window its readers share (2026-12-22)"; Disk/Sources/Disk (MappedFile.ReadAhead) -->

One 146 MB entry, not cached, without the read-ahead and with it: a stored ZIP takes 0.263 and 0.040 s, a stored 7z
0.261 and 0.041, a deflated ZIP 0.249 and 0.144.
<!-- src: Unwrap/COMPARISONS.md "2026-12-22: 1.4.0…" ("One 146 MB entry, 8 runs") -->

### 2.5 The pipeline inside a format: chunks, a walker, and writers

NativeAEA, the package for Apple's archives and Xcode's `.xip` (and for tar, cpio, `ar`, Debian, and RPM through its
streaming layer), shows the pipeline shape most clearly. It has three parts.

A **chunk source** decodes the archive into large buffers with many decoders. An AEA archive is cut into segments whose
table is known once the headers are read, so every decoder claims the next segment with one atomic add, reads it, checks
its MAC, decrypts, and decodes into a buffer. A `.xip` holds a pbzx stream of blocks whose sizes are known only by
reading each block's header, so one producer reads the headers and queues jobs for the decoders. Both publish into
numbered slots, and the consumer takes them in stream order. The decoders are child **tasks** of the call, not threads
the library starts: everything runs on Swift concurrency's cooperative pool, with waits that suspend a task instead of
blocking a thread ([CONCURRENCY.md](../Bytes/CONCURRENCY.md)).
<!-- src: NativeAEA/ARCHITECTURE.md "Chunk sources" and §9 ("There are no threads of the library's own: everything runs on Swift concurrency's cooperative pool… as child tasks of the call") -->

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
of the tool's own memory: 1,257 MiB extracting the `.xip` and 1,237 MiB extracting the `.aea`.
<!-- src: NativeAEA/ARCHITECTURE.md "The buffer pool" (Count: decoders + extraBuffers + held + walk; 32 + 8 + 24 + 1 = 65 buffers of 16 MiB, about 1.1 GB); Unwrap/COMPARISONS.md "2026-12-31" (footprint 1257 MiB xip, 1237 MiB aea) -->

A decoder takes a free buffer before it claims work. That ordering prevents a deadlock that is easy to write: if a
decoder claims segment 40 and then waits for a buffer while the walker waits for segment 12, and decoders holding later
numbers have taken every buffer, segment 12 starves. Taking the buffer first means a decoder that holds a number always
has somewhere to put it. [CONCURRENCY.md](../Bytes/CONCURRENCY.md) treats this ordering, and the waiting primitives that
implement it, in depth.

Unencrypted AEA segments are read through a memory mapping on internal volumes, with `madvise(MADV_WILLNEED)` per
segment.
<!-- src: NativeAEA/ARCHITECTURE.md; Unwrap/RESULTS.md "2026-12-19, night: performance pass against 1.2.1, and late opens" (mapped segments, `willNeed`) -->

The mapping is a real trade, and a good example of measuring before believing. It removes the read buffers and 200 MB
of peak footprint (1.26 against 1.46 to 1.55 GB), but every 16 KB page of the 2.17 GB archive still takes its own page
fault: 132,587 faults against 28 for positioned reads, even with the whole segment requested ahead. The extra work is
kernel instructions (2 to 8 G of a roughly 1,020 G run) at identical cycles, system time, and wall time. A first
version without the advice was 8.5% slower than positioned reads; with it, the `.aea` came out 5% faster than Unwrap
1.2.1.
<!-- src: Unwrap/RESULTS.md "2026-12-19, night: performance pass against 1.2.1, and late opens" (132,587 page faults against 28; 1.7 GB more resident; 2-8 G kernel instructions; cycles 401-404 G every run; peak footprint 1.26 against 1.46-1.55 GB); Unwrap/COMPARISONS.md "2026-12-19: archive inspection…" (mapping cost 8.5% against positioned reads; the .aea 5% faster than 1.2.1 and peaks at 1,256 MiB instead of 1,464) -->

#### After the walk: the passes

Some things can only be set once every file exists. When the walk ends, the source is stopped, Disk closes its write queue, waits for the writers, and runs its passes, each
spread over the file-system lanes at a width of its own: hard links (`linkat`, only to files the plan wrote), special
files, symbolic links, files whose extended attributes or ACLs were deferred, and last the directories, one depth at a
time, deepest first. The order is the safety argument. A link can only be made once its target exists. Symbolic links
come after everything else, so no file or hard link is ever created through one (every call refuses links in its path
and stays beneath the destination). A directory's times are set after everything inside it exists, and a read-only
directory mode never blocks a child. Compressed files get their flags and times in one `fsetattrlist`: set separately,
`fchflags` resets the modification time.
<!-- src: NativeAEA/ARCHITECTURE.md §8 ("After the walk: links, metadata, directories": the passes' order and reasons) and §7 "The writers (Disk)" (one `fsetattrlist` with times, mode, owner, and flags; `fchflags` reset them); Disk/RESULTS.md "2026-12-18: the passes' claims spread, and a width of their own" (passes' own width `passWidth`) -->

Making hard links during the writes instead measures 11% slower on the `.xip`.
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

### 2.6 The command: a library, and one executable

`unwrap`'s whole command is a library, `UnwrapCommand`: a `swift-argument-parser` `AsyncParsableCommand` named `Unwrap`
with seven subcommands (`expand`, the default, then `extract`, `list`, `cat`, `test`, `info`, `decrypt`), each taking
selectors after `--` for the entries to act on. The executable, NativeArchives' `unwrap` target, is only:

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

That target compiles nothing. Its one step is a script that has SwiftPM build the package's `unwrap`, with optimization
across the whole program when it's linked, and then signs it. Xcode can't link a package that way: it joins each module's
code into one file first and marks all of it as used, and a program looks up every symbol it imports each time it starts.
The step runs again when something in the packages it's made of changed, beside the app's own compiling. Linking that way
takes a minute, so a Debug app, the one that's built all day, has a debug build of the tool; every Release app, tested or
distributed, has the same program.
<!-- src: Unwrap/Scripts/build-tool; Tools/build-cli; LESSONS.md "What a launch costs, symbol by symbol (2027-01-01)" -->
<!-- src: LESSONS.md "Embedding a command-line tool in the app (2026-12-11)" (targets whose names differ only in case share a folder; `Contents/MacOS/unwrap` and `Contents/MacOS/Unwrap` collide) -->

### 2.7 The app: features, clients, and windows

The app is a **TCA26** app (version 2 of the Composable Architecture): state in value types, changes through actions,
effects as tasks, and every side effect behind a **client**, a protocol that tests replace. Three features carry it:

- **`Archiver`** is the root. It owns the list of running expansions and open inspectors, decides what an opened archive
  does (expand or inspect), shows the progress window after a delay, polls progress, and handles quitting.
- **`Expansion`** is one running expansion: its archive, its credential prompt, its progress, and its outcome.
- **`Inspector`** is one inspector window: reading the archive's catalog, the selection, the search, and what is shown.

The boundary to the file system is the `ArchiveExpander` protocol: `expand(_:id:credentials:selection:)` does a whole
job (staging, extraction, naming, publishing or discarding) and never throws, and `progress(of:)` is a plain read of the
running expansion's counters. The live implementation calls NativeArchives; tests use a scripted one.
<!-- src: Unwrap/Unwrap/ArchiveExpander.swift -->

The windows are not SwiftUI scenes. The launch window, each inspector, and the progress window are `NSWindow`s with a
hosting view, made and closed by the app delegate as the store's state says, so windows follow TCA state. Two reasons:
the app is background-only (`LSBackgroundOnly`) until it has a window to show, so that launching it to open a file
never takes focus from the caller, and the progress window must appear without activating the app, which a scene cannot
do. Several inspectors become tabs of one window through AppKit's window tabbing. Settings stays a SwiftUI `Settings`
scene.
<!-- src: Unwrap/DESIGN.md "Windows"; Unwrap/Unwrap/AppDelegate.swift, HostedWindow.swift -->

Three Mac words from that paragraph recur below. **AppKit** is the Mac's older, object-based framework for windows,
menus, and events, and an `NSWindow` is its window. **SwiftUI** is Apple's newer framework, in which you describe what
the screen should show for the current state; a **scene** is its description of a window.

### 2.8 Looking inside without expanding

The reason to inspect an archive is usually to get one file out of it, or to look at one. Two things in the inspector do
that without expanding the rest.

- **Quick Look** is the Mac's preview panel, opened with the Space bar. In the inspector it shows the selected files,
  at most 1,000, and each is extracted only when the panel comes to it. What was extracted is removed when the panel
  closes. In some archives reaching one file means decoding everything before it, so when more than 500 MB would have
  to be decoded, the app asks first.
- **Dragging** files or folders from the inspector into Finder extracts only what you drag.
<!-- src: Unwrap/DESIGN.md "Quick Look and dragging out"; ~/Scratch/unwrap-release.noindex/notes-1.6.0.md -->

Both are rows in the same list of running expansions, with a destination other than beside the archive, so progress,
cancelling, passwords, failures, and quitting work as they do for any expansion.
<!-- src: Unwrap/DESIGN.md "Quick Look and dragging out" -->

The inspector's toolbar can be customized: you add, remove, and move its items and choose icons, text, or both, and
macOS saves the arrangement. It is an AppKit toolbar, because SwiftUI's forgets a customized arrangement when it sits
beside a split view or a search field. A button you took out has no keyboard shortcut of its own, so every command is
in the menu bar too, and the shortcuts belong to the menus.
<!-- src: Unwrap/DESIGN.md "The toolbar" and "Every command is in the menu bar too"; Unwrap/Unwrap/Inspector/InspectorToolbar.swift, InspectorCommands.swift -->

## 3. How the interface stays fast

The inspector draws a map of an archive while the archive is still being read, and lets you zoom from the whole of
Xcode (167,552 entries) down to a single file. A map like that is easy to make slow: it has a hundred thousand things
to place, a view that changes every frame while you drag, and a reader filling a tree behind it. The design goal is
simple to state and hard to keep: **nothing on the main thread costs more than a frame's share**. A **frame** is one
redraw of the screen, and the **main thread** is the one thread allowed to draw a window. At 120 Hz a frame is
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
(`NonisolatedNonsendingByDefault`). An expander that does only its bookkeeping there, with a
child task doing the work, still waits 46 ms at the end of each expansion at launch, when the main thread is busy. The
tell is several independent tasks all finishing in the same millisecond. Every method that opens an archive or walks a tree is
`@concurrent`, which says it never runs on its caller's actor.
<!-- src: LESSONS.md "The app against its command-line tool: launch, the main actor, cold headers (2026-12-10)" (`nonisolated async` runs on the main actor when called from it; each expansion's end waited ~46 ms); "The inspector: streaming a tree into a drawn view (2026-12-19)" (a TCA26 feature's `.run` task runs on the main actor; mark such methods `@concurrent`) -->

**Two locks.** The document guards what the window sets (its size, zoom, coloring) with one lock and the tree with
another, and never holds one inside the other. With a single lock, the main actor would wait for a whole layout every
time the window resized or the map zoomed, because the layout holds the lock while it runs. With two, the main actor's
lock is held only to read or write a handful of values.

<!-- viz: unw-locks -->
A text version: what the main actor does in one frame while a layout runs, with one lock and with two.

| Lock design | Main actor, one frame | Layout (document's queue) | Result |
|---|---|---|---|
| One lock over everything | `setSize` or `setView` asks for the lock and waits until the layout finishes | holds the lock for the whole layout (1.9 to 2.7 ms median, up to 6.9 ms) | the frame is late by up to the layout's time |
| Two locks | `setSize` takes the small lock for a few values and returns at once | holds only the tree's lock | the frame draws on time |

<!-- web -->In the figure the same frame is a flow: a layout token takes a lock and stays there; a `setSize` token reaches the one lock and waits (the draw token waits behind it, and the frame is late), or takes the small values lock for a few values and returns at once (the draw meets its 8.3 ms deadline).<!-- /web -->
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

The queue is the document's own rather than the cooperative thread pool. Reading an archive decodes in parallel, and
those decoding tasks fill the cooperative pool. A pump scheduled there runs about every 300 ms instead of every 33. A
serial `DispatchQueue` at `userInitiated` quality of service and a `DispatchSourceTimer` on it run on time.
<!-- src: LESSONS.md "The inspector: streaming a tree into a drawn view (2026-12-19)" (Don't pump a feed from the cooperative pool while a walk decodes in parallel: ran about every 300 ms; a serial DispatchQueue of the document's own ran on time); Unwrap/DESIGN.md "Performance rules for UI" (a pump there ran every 300 ms instead of every 33) -->

The lesson generalizes: a feature that must keep a schedule while the machine's thread pool is saturated needs a thread
of its own. [CONCURRENCY.md](../Bytes/CONCURRENCY.md) covers why the cooperative pool has as many threads as cores and
what happens to a timer when every one is busy.

The queue also serializes the tree's mutations, which makes ordering a property you can state: batches are appended in
the order taken. It also avoids a subtle trap. `DispatchSourceTimer.cancel()` does not wait for a handler that
is running. A tick that has taken batches from the feed and is preempted before appending them can be overtaken by
a final take made after the cancel, which appends first, and the tree's precondition for ordered appends traps. So the
document cancels and makes the final take on the timer's own serial queue, where no tick can be mid-run.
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

The transform lives in an `@Observable` object, `MapViewport`, that only the map view reads. That is the first
invalidation rule at work: a frame of a zoom redraws the map's canvases and nothing around the map, so the toolbar, the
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

<!-- web -->The figure draws each step as a token travelling from the gesture to the transform, to the canvases (which draw the last snapshot under it), and to a ratio test; a token goes on to the document (off the main actor) only when the ratio leaves 0.8 to 1.25, and the new snapshot flows back to replace the old one.<!-- /web --> At 3% a step the first layout comes at step 8, at 15% at step 2.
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

We measure it by driving the app itself. A launch argument, `-MapZoomProbe YES`, makes the app zoom in 90 steps of 6%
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
enough to be drawn with borders and labels. Scripted zooms also reach cases that tests miss. Opening a
run of small items whose first members merge into a run again must not find the outer run's cached layout: a cache keyed
by parent and first member recurses until the stack overflows. So runs are keyed by both ends and open with their
largest member alone, and each inner run is strictly smaller.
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

(The one measured count of visible rows is from a separate test window, not the inspector: with lazy row handles, it
loaded 23 elements on macOS where 10,000 had been read before.)
<!-- /viz -->
<!-- src: LESSONS.md "What SwiftUI's List reads…" and "Lazy rows for List, and closures that defeat its diffing (2026-12-14)" (loads fell from 10,000 to the visible rows, 23 on macOS, with lazy handles; `List` still walks every handle and id); Unwrap/Unwrap/Inspector/InspectorOutline.swift (caps); the table is arithmetic on those rules, not a measurement -->

There is a second trap. A row closure that captures another closure makes `List(data) { … }` walk the whole collection
on every parent update, 10,000 elements and ids for an unrelated state change, in a test of ours, while `List {
ForEach(data) { … } }` with the same closure read nothing. SwiftUI compares closures by what they capture: a closure
capturing an `Int`, or the same object, on every update compares equal, and one capturing a new object made in `body`
does not, so every visible row reloads on each unrelated update. The rule: do not make objects in `body` that row
closures capture, and pass row content as function references.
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

<!-- web -->In the figure, finished files travel from four writer lanes either to the main actor's state one by one (each a body evaluation and a diff), or into atomic counters that a 250 ms timer reads, sending one sample to the progress view.<!-- /web -->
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

All of this is checked with tools, not by feel. AppKit signposts every update cycle (`com.apple.AppKit`,
`UpdateCycle`, with a start and a deadline), so a recording made with `xctrace` or Instruments shows each stall as a gap
between them, and a short script turns the recording into frames, the target interval, p50, p95, p99 and max, and the
number of frames over 1.5 and 2 times the target. The map adds its own signposts in the category `inspection`:
`Layout`, `Draw`, `Apply`, and `ZoomProbe` among them. A launch argument, `-FrameProbe YES`, adds a small square that
changes every display refresh, so the signposts have something to measure when the map is still.
<!-- src: LESSONS.md "Frame timing for a SwiftUI app: what records (2026-12-19)"; Unwrap/Unwrap/Inspector/InspectorView.swift (`FrameProbe`) -->

One caveat matters. With the screen locked, AppKit still runs its update cycles, but at 60 Hz on a 120 Hz display, with
a 16.2 ms budget, and a `CADisplayLink` created from a view never fires. The runs below were taken in that state, so
they show the map's own costs and are a 60 Hz measurement; 120 Hz on an unlocked display is unmeasured.
<!-- src: LESSONS.md "Frame timing…" (screen locked: 60 Hz, 16.2 ms budget); Unwrap/RESULTS.md "2026-12-19, later: the inspector" -->

Opening Xcode 27.3 RC's `.aea` (167,552 entries) in the inspector, with the Release build, recorded for 7 seconds from
launch:

| What | Result |
|---|---|
| Reading, open to last entry | 1.89 to 1.92 s (the map laid out about 14 times, 6 transitions while streaming) |
| Frames after the first 0.3 s (three runs) | 389 to 397 frames, p99 19.6 to 19.9 ms, max 24.6 to 28.0 ms |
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
reading ends, so the app does neither.
<!-- src: Unwrap/RESULTS.md "2026-12-19, later: the inspector" (What the window's first frame spends: 91 of 127 main-thread samples); LESSONS.md "The inspector: streaming a tree into a drawn view (2026-12-19)" (What's left at 60 Hz) -->

### 3.14 Writing the views and features: SwiftUI and TCA26

The sections above are about the inspector. This one collects the habits behind it, which apply to any SwiftUI app, and
says where each comes from in Unwrap's code.

#### Read little, in small views

Observation tracks the properties a `body` reads, one property at a time, and a value passed into a view is compared as
a whole. Both point the same way: give each view only what it shows, and put a value that changes often in a view of
its own. The progress window's row is the plainest case:

```swift
struct ExpansionRow: View {
    let store: StoreOf<Expansion>

    var body: some View {
        HStack(spacing: Spacing.standard) {
            ArchiveIcon(archive: store.archive, size: .medium)
            if let request = store.credentialRequest {
                // … the prompt
            } else {
                ExpansionProgressView(store: store)
            }
        }
    }
}
```
<!-- src: Unwrap/Unwrap/ProgressWindow.swift (`ExpansionRow`, trimmed) -->

The row reads the archive and whether a prompt is up. The fraction, the counts, and the title change four times a
second, and only `ExpansionProgressView` reads them. `ArchiveIcon` takes a `URL` and nothing else, because its body
asks `NSWorkspace` for an icon: with the lookup in the same body as the progress, it ran four times a second per row.
Over a 10-second expansion the split views evaluate the icon once, the row once, the list once, and the progress view
39 times.
<!-- src: LESSONS.md "Reviewing the Nunarchiver app (2026-11-21, review pass)" ("Split a row by what the poll timer changes": icon 1, row 1, list 1, progress 39) -->

The inspector follows the same rule with a model. `InspectorModel` is `@Observable`, its snapshot is replaced when a
newer one arrives and the rest is assigned only when it differs, and each small view reads its own: the breadcrumb reads `breadcrumb`, the legend `shares`,
the status line the totals, and the outline `breadcrumb`, `outline`, and `matchCount`. The outline never reads
`snapshot`, which changes up to 30 times a second while an archive streams in. The window's own body passes the model
down without reading it, so it runs only when the feature's state changes, which is when the person does something.
These are separate `View` structs on purpose: a computed property that returns a view is inlined into the caller's
body and shares its dependencies.
<!-- src: Unwrap/Unwrap/Inspector/InspectorView.swift (file header; `InspectorBreadcrumb`, `InspectorStatusLine`, `InspectorLegend`, `InspectorOutline`); InspectorDocument.swift (`InspectorModel.apply`) -->

Which of the inspector's views run when each value changes:

| What changes | Views that run | Views that do not |
|---|---|---|
| a new snapshot (up to 30 a second) | the map pane, the status line | the window, the outline, the legend (unless its shares differ) |
| the map's transform (a pan or zoom frame) | the map view and its canvases | the pane, the window, the toolbar |
| the hovered rectangle | the pane, the map view, the overlay canvas | the base canvas, the window |
| the selection | the window (the Extract button's title), the pane, the outline | the base canvas |

<!-- src: Unwrap/Unwrap/Inspector/InspectorView.swift, MapPane.swift, MapView.swift (which properties each body reads); model, not a measurement -->

#### Tell SwiftUI what equal means

SwiftUI skips a child's body when its inputs compare equal, but only if it can compare them. A closure is compared by
what it captures, and a large value is compared field by field unless you say otherwise. The map says otherwise in two
places. A `MapSnapshot` is equal to another when its layout version is the same, so comparing two costs one integer
and no walk over thousands of rectangles. `MapBaseLayer` holds the snapshot, the drawing transform, and the HDR
setting, is `Equatable`, and is used with `.equatable()`: a hover changes none of the three, so the base canvas is not
drawn again.

The pane above it does run on every pointer move, since the hover tag follows the pointer. What that run must not do is
repeat the work below it. The selected rectangles are kept in `@State` and recomputed in an `onChange` keyed by the
snapshot's version and the selection, and VoiceOver's items, which need a sort of every rectangle, sit behind an
equality that ignores their one closure:

```swift
private struct MapAccessibilityItems: View, Equatable {
    let snapshot: MapSnapshot
    let selection: Set<Int32>
    let open: (Int32, Bool) -> Void

    static func ==(lhs: Self, rhs: Self) -> Bool {
        lhs.snapshot.version == rhs.snapshot.version && lhs.selection == rhs.selection
    }
    // …
}
```
<!-- src: Unwrap/Unwrap/Inspector/MapPane.swift (`MapAccessibilityItems`, trimmed; `selected`, `SelectionKey`); MapView.swift (`MapSnapshot: Equatable`, `MapBaseLayer`) -->

Leaving the closure out of `==` is safe only because it sends to the store, which is the same store for the life of the
view. A closure that captured a value the view shows would have to take part.

#### Identity, lists, and rows

`ForEach` and `List` match rows by id, so ids must be stable and unique: a node number in the inspector's outline, a
`UUID` in the progress window. A `List` also reads every id when its collection changes, while running only the visible
rows' bodies ([section 3.9](#39-the-outline-what-a-list-reads)). Three things follow:

- **Make ids cheap.** The outline's id is an `Int32` already in the row.
- **Bound the collection.** A cap of 5,000 rows bounds what one update costs, whatever the archive holds.
- **Watch what row closures capture.** A row closure that captures another closure made `List(data) { … }` walk all
  10,000 elements of a test collection on every unrelated update of the parent, where `List { ForEach(data) { … } }`
  read nothing. A closure that captures an object made anew in `body` reloads every visible row each time. Capture
  values or long-lived objects, or pass function references.
<!-- src: LESSONS.md "Lazy rows for List, and closures that defeat its diffing (2026-12-14)"; Unwrap/Unwrap/Inspector/InspectorOutline.swift -->

When a collection is too expensive to read in full, a `List` can be given lazy **row handles** instead: small values
holding an id, a position, and the collection, with the element read in the row's `body`. In a test window this cut
element loads from 10,000 to the visible rows, 23 on macOS, though the ids are still walked. Unwrap's outline does not
need this: its rows are a prebuilt array of at most a few thousand values.
<!-- src: LESSONS.md "Lazy rows for List…" (loads 10,000 to 23 on macOS); ListLaziness/RESULTS.md "LazyRows" -->

Past a few thousand items, the question is whether they should be views at all. A `Canvas` is one view with one
identity, however many rectangles it draws.

#### Keep per-frame values out of feature state

A feature's state is for what the person intends and what the app must remember: the focus folder, the selection, how
the map is colored, whether the outline is shown. A pointer position, a hovered rectangle, a drag in progress, and a
zoom transform change on every frame and mean nothing once the gesture ends. In the map pane they are `@State`, and the
transform lives in an `@Observable` object of its own that only the map view reads:

```swift
@MainActor @Observable
final class MapViewport {
    var transform = MapTransform.identity
    private(set) var size = CGSize.zero
    // …
}
```
<!-- src: Unwrap/Unwrap/Inspector/MapView.swift (`MapViewport`); MapPane.swift (`@State` hovered, pointer, marquee, drag, viewport) -->

The feature hears about the gesture when it has an outcome: a click, a marquee's items, the folder the view settled on.
It sends nothing for the frames between.

The same holds for data that is large rather than fast. An archive's tree has hundreds of thousands of entries, and a
feature's state is a value that is copied, compared, and observed. So the tree is not in it. It lives in a document
object held by the `ArchiveInspector` client, keyed by the inspector's id; the state holds the id and the person's
choices, and views draw from the immutable snapshots the document publishes.
<!-- src: Unwrap/Unwrap/Inspector/Inspector.swift (doc comment of `Inspector`); LiveArchiveInspector.swift (`Registry`, `document(for:)`); AppDelegate.swift (`InspectorView(store: child, document: document)`) -->

#### Bindings and state changes

A simple edit needs no action. A view binds to the state (`$store.colorBy`, `$store.searchText`,
`$store.credentialText`), and the feature reacts to the change, not to an event that describes it:

```swift
.onChange(of: ViewKey(zoom: store.zoom, colorBy: store.colorBy)) { _, key, state in
    archiveInspector.setView(of: state.id, zoom: key.zoom, colorBy: key.colorBy)
}
.onChange(of: store.isOutlineVisible) { _, isVisible, state in
    archiveInspector.setWantsOutline(of: state.id, isVisible)
}
```
<!-- src: Unwrap/Unwrap/Inspector/Inspector.swift (`body`) -->

Many things change the zoom (a double-click, the breadcrumb, a search, a settled scroll), and the document hears about
all of them from one place. Actions remain for what has logic: what a click with ⌘ does to the selection, or what
emptying the search field restores.

`onChange` runs in the same transaction as the change that caused it, which matters where two pieces of state must
never disagree. When the last expansion's row is removed, the progress window closes in that same change:

```swift
.onChange(of: store.expansions.isEmpty) { state in
    if state.expansions.isEmpty { state.isProgressWindowVisible = false }
}
```
<!-- src: Unwrap/Unwrap/Archiver.swift (`body`) -->

#### Effects and their lifetimes

`Update` is synchronous: it changes state, and asynchronous work goes through `store.addTask`. The point to hold on to
is that a task **runs until it ends or is cancelled**. Nothing cancels it because the action that started it happens
again, and `addTask(id:)` with an id already in use does not stop the earlier task. So each effect needs an answer to
the question of what ends it.

Work that should restart when a value changes is `run(id:)`, which cancels the previous run when the id changes. It is
to a feature what `task(id:)` is to a view. The archive read restarts when a password is submitted or the window is
first seen, and the search restarts on every keystroke:

```swift
.run(id: ReadKey(attempt: store.attempt, isShown: store.isShown), priority: .userInitiated) {
    guard store.isShown else { return }
    try await read()
}
.run(id: store.query) {
    try await search()
}
```
<!-- src: Unwrap/Unwrap/Inspector/Inspector.swift (`body`); LESSONS.md "TCA26 without autocancellation (2026-12-14)" and "Unwrap's three test sets (2026-12-19)" (`addTask(id:)` doesn't cancel) -->

`search()` sleeps on the feature's clock before it scans, so the cancellation of a superseded run is the debounce. The
progress window has the same structure: one `run(id:)` waits out the 500 ms delay and ends when the last expansion does,
another polls while the window is visible. Without the ids, a quick expansion would leave an empty window to appear
later, and each reopening of the window would add another timer.
<!-- src: Unwrap/Unwrap/Archiver.swift (`showWindowAfterDelay`, `pollWhileVisible`); LESSONS.md "TCA26 without autocancellation" -->

Work that belongs to one row lives in that row's feature. `Archiver` composes `Expansion` with
`.forEach(\.expansions)`, each starts its own task from `onMount`, and a row's cancel button cancels that task through
a `@StoreTaskID` in its state:

```swift
@Trigger public var cancel
@StoreTaskID public var expansion
// …
store.addTask(id: state.expansion, priority: .userInitiated) { /* expand, then send the outcome */ }
// …
store.addTask { store.expansion.cancel() }
```
<!-- src: Unwrap/Unwrap/Expansion.swift (`State`, `expand`, `cancel`; trimmed) -->

A parent commands a child through a **trigger** in the child's state, not by sending the child's actions. When the app
quits, `Archiver` calls `expansion.cancel()` on each row, and the row does what its own button does, including staying
until what it staged is removed. In the other direction, an inspector asks the app to extract or to close by posting an
**event** (`ExtractionRequested`, `InspectorClosed`) that the parent handles with `onEvent`, so the child knows nothing
about its parent.
<!-- src: Unwrap/Unwrap/Archiver.swift (`quitRequested`, `onEvent`); Inspector.swift (`store.post`) -->

#### Which actor the work runs on

A feature's `run` task starts on the store's actor, which in an app is the main actor, and under
`NonisolatedNonsendingByDefault` a `nonisolated async` function awaited there stays on it. The work that must leave says
so: the live expander's `expand` and the inspector's `read` and `extraction(of:)` are `@concurrent`. The reverse also
happens. `Inspector.search()` is `nonisolated(nonsending)` so that its clock sleep runs on the store's actor, where a
test can advance it deterministically.
<!-- src: Unwrap/Unwrap/LiveArchiveExpander.swift (`expand`); Inspector/LiveArchiveInspector.swift (`read`, `extraction`); Inspector/Inspector.swift (`search`) -->

Priority needs saying too. Expansions and reads ask for `.userInitiated`: an app without a window in front otherwise
ran its writers at background quality of service, on the efficiency cores, and Xcode's `.xip` took minutes instead of
10 seconds.
<!-- src: Unwrap/Unwrap/LiveArchiveExpander.swift (comment in `expand`) -->

#### Clients, and tests that are exact

Every side effect is a protocol read with `@FeatureEnvironment`: the expander, the inspector, the workspace (Finder
reveals, the open panel, settings), the clock, and UUIDs. The test value of each reports an issue when called, so a
test that reaches the file system by accident fails. A test then replaces what it uses and runs the feature on a
`TestStoreActor`, on an actor of its own, in parallel with the rest:

```swift
@Suite(
    .ownThreads(timeLimit: .seconds(5)),
    .transformEnvironment {
        $0.archiveExpander = ScriptedExpander()
        $0.continuousClock = TestClock<Duration>()
        $0.uuid = .incrementing
        $0.workspace = MockWorkspace(revealsExpandedItems: true)
    }
)
struct ArchiverTests {
    // …
}
```
<!-- src: Unwrap/UnwrapTests/ArchiverTests.swift; Unwrap/Unwrap/ArchiveExpander.swift (`UnimplementedArchiveExpander`, `UnimplementedWorkspace`) -->

The store is exhaustive: every state change is asserted, so a test that advances the clock past a task's next step and
sees nothing unexpected has shown that the task ended. No test sleeps. One library limit is worth knowing: a
`TestClock` cannot wait for a sleep to begin, so a test that advances it before the feature reaches its `sleep` hangs.
The inspector's tests use a clock that registers its sleepers and lets the test wait for one.
<!-- src: LESSONS.md "Unwrap's three test sets (2026-12-19)" and "TCA26 without autocancellation"; Unwrap/UnwrapTests/ControlledClock.swift -->

#### Windows that follow the store

The same store drives AppKit. The app delegate watches it with `Observations`, an `AsyncSequence` of the values its
closure reads, and makes or closes windows to match:

```swift
for await ids in Observations({ store.inspectors.map(\.id) }) {
    self?.updateInspectorWindows(ids)
}
```
<!-- src: Unwrap/Unwrap/AppDelegate.swift (`observe`, trimmed) -->

A window's close button does not close the window. It sends an action, the feature leaves the state, and the window
goes because its state did, so a window and its feature cannot outlive each other.
<!-- src: Unwrap/Unwrap/HostedWindow.swift -->

#### The rules

| What to do | Why | What it saves or costs |
|---|---|---|
| Put a fast-changing value in the smallest view that shows it | a body depends on everything it reads | the icon lookup runs once, not 4 times a second per row |
| Compare by a version, and mark expensive views `Equatable` | SwiftUI skips equal inputs | one integer compare in place of a redraw of the map |
| Keep a `Canvas` in the hierarchy | a new canvas draws from nothing | 6.9 ms first draw after a swap, against 1.1–1.6 ms |
| Draw thousands of items in a `Canvas` | one view, not thousands | 0.91 ms median to draw Xcode's `.aea` |
| Cap or preprocess what a `List` is given | it reads every id on a change | at most 5,000 rows, built off the main actor |
| Capture values, not fresh objects, in row closures | closures compare by captures | 10,000 element reads per unrelated update avoided |
| Keep hover, drag, and transform out of feature state | they change every frame | a zoom frame redraws the map only |
| Keep large data outside the store | state is copied and observed | a tree of 170,000 entries costs the state one id |
| Poll counters instead of sending an action per event | the UI has no use for more than a few updates a second | 4 updates a second in place of about 93,000 |
| Use `run(id:)` for restartable work | `addTask` is never cancelled for you | no duplicate timers, no stale search |
| Mark work `@concurrent` | async functions stay on their caller's actor | about 46 ms of waiting at launch removed |
<!-- src: the sources given with each rule above; Unwrap/RESULTS.md "2026-12-19, evening: the map's cells and HDR" (Draw p50 0.91 ms); LESSONS.md "The inspector: streaming a tree…" (6.9 ms) and "The app against its command-line tool…" (46 ms) -->

## 4. The command-line tool

### 4.1 What it does

A command-line tool is used by scripts as well as people, so what it prints and how it ends are part of it.
`unwrap ARCHIVE…` expands each archive beside itself, as Archive Utility does. The other subcommands inspect and extract
without the app: `extract -d DIR` writes into a chosen folder, `list [-l]` lists entries, `cat` writes entries to
standard output (or runs `--exec CMD` once per entry with the entry on its standard input), `test` verifies every
checksum and MAC without writing, `info` prints a header, and `decrypt` decrypts an `.aea` to a file, optionally a
byte range. Given any volume or part of a set, a command takes the whole set. Selectors after `--` name the entries to act on, so reading one file out of Xcode's archive does not expand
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
its time. Before a program's `main` function runs, macOS's dynamic linker, **dyld**, loads the libraries the program
links and points each of the program's calls into them at the right address; each library may also run setup code of
its own. Listing a one-file ZIP takes 4.89 ms. Small C tools such as `unzip` take 2 to 3 ms for their smallest
archives, where `unwrap` takes about 5.
<!-- src: Unwrap/RESULTS.md "2026-12-30: the tools without Foundation…" (4.89 ms, medians of 400 runs); Unwrap/COMPARISONS.md "2026-12-31" ("ours needs about 5 ms for the smallest, unzip, tnef, gtar and unrar 2 to 3") -->

A launch can be counted in **instructions**, which vary far less between runs than time does, and `time -l` reports
them. The biggest single choice is which of Apple's libraries a program links. **Foundation** is the framework most
Swift programs use for dates, files, and text, and **Core Foundation** is the C layer under it. The figure shows what
linking each costs a program that does nothing but print a letter, and what `unwrap` saves by loading neither.

<!-- viz: unw-launch -->
Instructions for a whole run, the kernel's included (a text version of the figure):

| Program | Instructions |
|---|---:|
| Prints a letter | 24.2 M |
| The same, linked with Core Foundation | 36.0 M |
| The same, linked with Foundation | 37.0 M |
| `unwrap list` on a one-file ZIP, loading Foundation | 69.3 M |
| `unwrap list` on a one-file ZIP, without it | 57.0 M |
<!-- /viz -->
<!-- src: Unwrap/RESULTS.md "2026-12-30: the tools without Foundation…" (a program that prints a letter 24.2 M, Core Foundation 36.0, Foundation 37.0; list one.zip 69.3 with the merged parser and Foundation, 57.0 without; fewest of 15 launches, kernel's instructions included) -->

So Core Foundation alone costs about what all of Foundation does, and leaving it out takes 12.3 M instructions, about a
sixth, from a launch. In time, `unwrap list` went from 6.21 to 4.89 ms, and from 8.4 to 5.9 MB of peak memory, with 99
libraries loaded instead of 734. One `import Foundation` anywhere in a library the tool links would bring it all back,
so the tool does the few things it used Foundation for by other means: Core Foundation is loaded only when the first
name that is not plain ASCII turns up, progress counts are printed in English, and a key that has to be fetched over the
network is fetched by the system's `curl`.
<!-- src: Unwrap/RESULTS.md "2026-12-30…" (6.21 -> 4.89 ms; 8.4 -> 5.9 MB; 99 libraries, not 734; the list of changes); NativeArchives/ARCHITECTURE.md "The argument-parser branch" ("Without Foundation") -->

The rest is the linker's own work, and it is CPU work, not disk reads. In a measurement made while the tool still loaded
Foundation, binding its 1,543 imported symbols (the names it takes from libraries) was a large share of the launch:
libswiftCore's 1,024 took 11.7 M instructions and libSystem's 166 took 8.1 M. libSystem is the library that holds the C
library and the system calls; it is an umbrella over many smaller ones, and dyld searches them in turn for each name.
<!-- src: Unwrap/RESULTS.md "2026-12-22, night: what a launch costs, by stage" (1,543 imported symbols; libswiftCore's 1,024 are 11.7 M, libSystem's 166 are 8.1) -->

Linking those smaller libraries directly removes most of that search: 3.8 M instructions a launch, 7% when measured.
We do not do it. A name that Apple moves between them in a later macOS would stop the program from starting, where the
umbrella would still find it, and a shipped tool should not trade compatibility for 0.4 ms. Subcommands (`list`, `test`,
and the others) have a price of their own, about 0.5 ms a launch in more imported names and more types for Swift to
build at start.
<!-- src: LESSONS.md "Verifying split folders, and what a Swift tool's launch costs (2026-12-18)"; Unwrap/RESULTS.md "2026-12-18…" and "2026-12-21…" ("Left: 5.5 M instructions, 0.5 ms a launch, the price of the subcommands") -->

### 4.3 Argument parsing

Reading a command line sounds free, and in a program that runs for 5 ms it is not. `unwrap` uses Apple's
swift-argument-parser, which gives it help, errors, shell completions, and a typed description of each command. The
library learns what a command's options are by examining the command's type while the program runs (**reflection**),
so the cost is in describing the command, not in reading what you typed.

The tool builds against a branch of the library that does less of that work. It describes a command once rather than
twice, builds the completion-script parser only when asked for one, and, with an added **macro** (code that writes code
while the program is compiled), generates the code that finds and sets each option instead of discovering it at run
time. The tool also parses a line as the one command it names (`expand` when it names none) rather than examining the
whole tree of commands first; anything that fails is parsed again from the top, so help and errors are the library's
own.
<!-- src: NativeArchives/ARCHITECTURE.md "The argument-parser branch" (one argument set per parse; completion parsers only with the flag; `@DirectParsing`); NativeArchives/Sources/UnwrapCommand/Unwrap.swift (`parseCommand`) -->

The table shows what the macro alone saves, on the same sources built with and without it.

| Command | Without | With `@DirectParsing` |
|---|---:|---:|
| `unwrap --version` | 60.2 M | 53.4 M |
| `unwrap list X.zip` | 60.8 M | 55.3 M |
| `unwrap extract --help` | 77.3 M | 55.6 M |
| `unwrap --generate-completion-script zsh` | 138.0 M | 63.1 M |

Help and completions gain most, because the old way built descriptions of every command for them. These counts were
taken while the tool still loaded Foundation.
<!-- src: Unwrap/RESULTS.md "2026-12-22, evening: unwrap and nunzip with argument-parser's @DirectParsing" (table; 25 launches, minimum) -->

The command also splits its arguments itself, in one place: everything after the first `--` is bound as selectors before
the parser sees the rest, because a selector may look like an option.
<!-- src: NativeArchives/ARCHITECTURE.md §3 ("Selectors after `--`") -->

### 4.4 Parallel expansion, and several archives at once

One core decodes one stream at a few hundred megabytes a second, and this machine has 32 of them, so speed comes from
finding work that can run side by side. On a single large archive that happens in the layers below the command. In a ZIP, each of Disk's writers decodes
its own files (by default one writer per performance core, and never more than the archive has files); a 7z folder is
split into runs at LZMA2 block boundaries, and the runs decode in parallel; a RAR volume set is found by opening
candidate volumes speculatively in batches (4 at a time, doubling up to the core count, stopping at the first volume
that does not continue the set), so a cold set's headers are read concurrently; and AEA and `.xip` archives use the
chunk pipeline in [section 2.5](#25-the-pipeline-inside-a-format-chunks-a-walker-and-writers). A large file that is one
compressed stream, in a ZIP, `.gz`, `.tar.gz`, `.deb`, 7z, or XAR archive, is decoded on several cores too: a 2 GB file
in a 7z archive takes 1.06 s, where one decoder takes 7.90 s.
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

<!-- web -->The figure shows the gate: four Xcode archives wait<!-- /web --><!-- book: Four Xcode archives wait --> under "Waiting to expand…" and are admitted one at a time as each reaches its passes (ready at those times), while eight single-file `.xz` archives are all admitted at once.
<!-- /viz -->
<!-- src: Unwrap/RESULTS.md "2026-12-19, late: many archives at once (1.3)" (table; 4 Xcode archives 64.3 s before, 40.1 s with admission (ready at 12.0 / 23.3 / 30.4 / 40.1 s), 38.9 s in turn; 8 x 400 MB .xz 2.47 / 2.74 / ~17 s; M3 Ultra 24P+8E, 256 GB, one volume); LESSONS.md "Many expansions at once: what the process can and can't see (2026-12-19)" -->

The simpler designs fall short. A shared slot pool per volume (Disk's `VolumeSlots`) brings the four from 64.3 to
44.7 s, and only running many-file archives in turn matches the in-turn time. A backlog fraction read over a single
100 ms tick swings enough to admit a third archive, so the history is a window. And the coordinator that decides whether
`extract -d` archives may run together, by comparing their paths (they may meet in one folder), must not re-check every
waiter against every earlier archive at every event: that is free for eight archives, but with 200 disjoint archives of
500 small files it spends two thirds of its samples on set intersections and takes 6.2 to 14.1 s against 2.4 s in turn.
Looking each archive's paths up once, in an index of those already seen, leaves two comparisons per waiter: 2.35 s.
<!-- src: LESSONS.md "Many expansions at once: what the process can and can't see (2026-12-19)" (VolumeSlots cut the four from 64.3 to 44.7 s; single-sample fractions are noise) and "Coordinators that re-check every waiter against every peer (2026-12-19)"; Unwrap/RESULTS.md "2026-12-19, later: `extract` runs its archives together (1.3)" (200 disjoint ZIPs of 500 small files: together before 6.16-14.1 s, after 2.35 s, 1.2.1 one process in turn 2.44 s) -->

Where archives are few and large, running together pays. Eight ZIPs, each holding one 100 MB base64 file, take 0.75 s
together against 1.65 s in turn (2.1 times less), because each archive is a single decoding stream that leaves the
machine idle. Small files gain nothing and lose nothing: the volume's lanes are the limit, and one archive already fills
them.
<!-- src: Unwrap/RESULTS.md "2026-12-19, later: `extract` runs its archives together (1.3)" (8 x one 100 MB base64 file (77 MB ZIPs, deflate -1): together 0.75 s, in turn 1.65 s; "eight together take 2.1x less time than in turn"; small files: no gain, no loss) -->

### 4.5 Against the other tools

Speed claims mean little without the rules they were measured by. Each tool extracts the same archive into a new, empty
folder (`unwrap` expands a copy beside itself), with the archive already in memory, and the times are mean wall-clock
seconds for the whole process, half the runs taken in the opposite order. `unwrap` uses every core, and so do the
rivals that can.
<!-- src: ~/Code/Unwrap/README.md "Performance" (how measured); Unwrap/COMPARISONS.md "How it's run" -->

The figure sets `unwrap` against each format's usual tool; look at the ratio, which is the other tool's time over
`unwrap`'s.

<!-- viz: unw-compare -->
Mean seconds, `unwrap` 1.6.0 against each format's usual tool (a text version of the figure):

| Archive | `unwrap` | Other tool | Ratio |
|---|---:|---|---|
| SDK zip (19.4 MB, 91 MB written) | 0.186 | `ditto -x -k` 1.690; `unzip` 1.091 | 9.1x; 5.9x |
| SDK 7z | 0.245 | `7zz` 0.785 | 3.2x |
| SDK aar | 0.186 | `aa extract` 1.053 | 5.7x |
| SDK tar.gz | 0.202 | `bsdtar` 0.644; `gtar` 0.543 | 3.2x; 2.7x |
| SDK tar.bz2 | 0.216 | `bsdtar` 1.620 | 7.5x |
| SDK XAR (gzip) | 0.196 | `xar` 1.367 | 7.0x |
| SDK 7z (Zstandard) | 0.195 | `7zz-zstd` 0.616 | 3.2x |
| big.7z (4.8 GB written) | 0.766 | `7zz` 1.192 | 1.6x |
| big.7z, verified | 0.316 | `7zz t` 0.557 | 1.8x |
| one 2 GB file, `xz -9` | 2.303 | `7zz` 1.575; `xz` 2.685 | 0.7x; 1.2x |
| VTK RAR5, solid (1.8 GB) | 0.936 | `unrar` 1.244; `unar` 3.767 | 1.3x; 4.0x |
| sg2 RAR5, 7 volumes (2.66 GB) | 0.424 | `unrar` 7.505; `unar` 11.805 | 17.7x; 27.8x |
| howfar, RAR 4 (29,210 items) | 1.132 | `unrar` 6.068; `7zz` 5.379 | 5.4x; 4.8x |
| S3, RAR 4 PPMd | 0.110 | `unrar` 2.264; `7zz` 1.812 | 20.6x; 16.5x |
| code4bench, RAR 4 (6.86 GB written) | 2.671 | `unrar` 7.791; `7zz` 7.701 | 2.9x; 2.9x |
| deb, linux-headers | 0.465 | `dpkg-deb` 1.382 | 3.0x |
| rpm, git-core | 0.023 | `rpm2cpio` and `bsdcpio` 0.156 | 6.8x |
| cabinet, 10,000 small files | 0.211 | `7zz` 0.716; `cabextract` 0.966 | 3.4x; 4.6x |
| LHA, lh5 | 0.075 | `lha` 1.135 | 15.1x |
| BirdFluWAVE.sitx | 0.303 | `unar` 1.032 | 3.4x |
| Xcode 27.3 RC `.xip` (9.6 GB written) | 11.14 | `xip --expand` 50.05 | 4.5x |
| Xcode 27.3 RC `.aea` (10.4 GB written) | 8.81 | `aa extract` 42.92; `xaea` 7.26 | 4.9x; 0.8x |
<!-- /viz -->
<!-- src: Unwrap/COMPARISONS.md "2026-12-31: 1.6.0, against 1.5.0 and every other tool" (table "1.6.0 against the other tools"; ratios are the other's time over unwrap's) -->

`unwrap` is ahead in most rows, by much where a format's usual tool uses one core and by little where a single stream
decides. With one decoder and one writer it still leads the single-threaded tools on the large rows: the SDK ZIP takes
0.480 s against `bsdtar`'s 0.774, and `howfar.rar` 3.61 s against `7zz`'s 5.38.
<!-- src: Unwrap/COMPARISONS.md "2026-12-31" (SDK zip one decoder 0.480, bsdtar 0.774; howfar one decoder 3.611, 7zz 5.379) -->

### 4.6 Where the margins end

Not every row is a win, and the rows that are not say what the limits are.

- **Tiny archives.** For an archive of a few kilobytes, starting the program is nearly all of the time: `unwrap` needs
  about 5 ms, and small C tools such as `unzip` and `tnef` 2 to 3 ms.
- **A 2 GB file packed by `xz -9`: `7zz` is faster**, 1.58 s against 2.30. Each of the file's blocks needs a large
  window of memory to decode, and `unwrap` allows itself 2 GiB for them (1,958 MiB used, against `7zz`'s 2,635).
- **Xcode's `.aea`: `xaea` is faster**, 7.26 s against 8.81. It takes 4.9 GB of memory against 1.2, may compress what it
  writes more lightly, and sets no dates.
- **One solid RAR5 stream** (VTK, 1.8 GB) is 1.3 times as fast as `unrar` and no more. A solid stream compresses each file
  against the ones before it, so one thread must decode it in order, and only a faster decoder helps.
- **A parallel path for one operation does not cover its sibling.** Verifying big.7z with one decoder takes 7.52 s, as
  `7zz t` on one thread does (7.74). It takes 0.32 s when verification splits the data the way extraction does and
  combines each file's checksum from its pieces. When one mode becomes parallel, time every other mode that reads the
  same data against the reference tool.
<!-- src: Unwrap/COMPARISONS.md "2026-12-31" ("Where it's behind" and the notes after it; big.7z verify 0.316, one decoder 7.516, 7zz one thread 7.741; VTK 0.936 against 1.244); LESSONS.md "Verifying split folders…" -->

**The order of claims matters.** In Xcode's `.xip`, the hard-link pass makes 32,169 links. Workers that claim
consecutive items work on neighbors in one directory and contend on it, and the pass takes 6.2 s. Spreading the claims
so that concurrent workers land far apart, at the width where `linkat`, creation, and `mkdirat` peak (6 threads, one
cluster's performance cores), takes it back to about 3.3 s. CPU time and instruction counts are equal in both, so only
the wall time shows it. [APFS.md](../Disk/APFS.md) covers the file-system side.
<!-- src: Disk/RESULTS.md "2026-12-18: the passes' claims spread, and a width of their own" (3,261 -> 6,165 ms for 32,169 links) -->

## 5. How it is built, tested, and released

Building, testing, and releasing the app are each one command, so they run the same way every time. The pieces
underneath are public tools: `xcodebuild build` and `test`, `xcodebuild archive` with `-exportArchive` for **Developer
ID** signing (the certificate Apple issues to developers who ship outside its App Store), `xcrun notarytool` and `xcrun stapler` for notarization, and `hyperfine` for timing. Measure a Release build;
a Debug build's costs are different ones.

**Three test sets.** Unit tests on scripted clients run in Debug (144 tests). Real-archive tests sweep a set of
generated and downloaded archives through the live expander and inspector in Release (39 tests). UI tests drive the
Release app through XCUIAutomation and take over the screen (15 tests).
<!-- src: Unwrap/RESULTS.md "2026-12-31: 1.6.0's app" (144 unit tests, 39 on real archives, 15 UI tests); LESSONS.md "Unwrap's three test sets (2026-12-19)" -->

**Probes inside the app.** Launch arguments turn the app into its own test rig: `-FrameProbe YES` for a square that
changes every refresh, `-MapZoomProbe YES` for the scripted zoom, and `-MapPanProbe YES` for a pan that UI tests drive
and the app reports. Scripted interaction inside the app beats driving it from outside: it needs no Accessibility
permission and records in the same trace as the signposts.
<!-- src: LESSONS.md "Continuous zoom in Unwrap's map (2026-12-19)"; Unwrap/Unwrap/Inspector/MapPane.swift, InspectorView.swift -->

The UI tests have rules of their own. `XCUIApplication.open(_:)` launches a new instance even when one is running, so
opening an archive in the running app goes through the open panel. Reading a missing element's label in a failure
message is fatal to the runner. Xcode's parallel testing launches several runners that close each other's app, so it is
off. They also catch what no other test does, such as an outline row with no VoiceOver label.
<!-- src: LESSONS.md "Unwrap's three test sets (2026-12-19)" -->

**Release.** **Notarization** is Apple's check of a signed build: you upload the exported app, wait for the verdict, and
staple the ticket to the app. The ticket covers every signed binary in the submission by code hash, so the embedded
`unwrap` copied out on its own passes the check and runs quarantined from Terminal, and shipping the tool needs no
second submission (a bare Mach-O cannot be stapled anyway). The tool's download is therefore the notarized app's own
`Contents/Helpers/unwrap`, and the release step compares the two byte for byte. Publishing is public, so it has a dry
run that checks everything and shows the release notes and the Homebrew casks' changes without sending anything. The
git preconditions are checked before anything is sent, because a push that fails after the irreversible release leaves
a local commit and a second run that reports success.
<!-- src: LESSONS.md "Publishing: releases, casks, and measuring against other tools (2026-12-11)"; Unwrap/mise.toml (`publish`) -->

The app and its tool share one version: the release step writes the string that `unwrap --version` prints and checks
that it agrees with the app's `Info.plist`.
<!-- src: PACKAGES.md "NativeArchives" row (`UnwrapVersion`) -->

## Glossary

Each term is bold where the text first defines it; this list collects them alphabetically. Terms about the CPU are in
[FOUNDATIONS.md's glossary](../Bytes/FOUNDATIONS.md#glossary), terms about tasks, executors, and the concurrency
primitives in [CONCURRENCY.md's glossary](../Bytes/CONCURRENCY.md#glossary), and terms about the file system in
[APFS.md's glossary](../Disk/APFS.md#glossary).

- **archive source**: what is opened, a file or the numbered parts it is one of, joined.
- **aggregate**: a rectangle on the map standing for a run of items too small to draw, labeled with a count.
- **APFS**: the Mac's file system.
- **AppKit**: the Mac's object-based framework for windows, menus, toolbars, and events; `NSWindow` is its window.
- **bundle**: the folder a Mac app is, which Finder shows as one icon.
- **composite**: a reader for an archive made of archives, such as an installer package: parts, each with its own reader.
- **Core Foundation**: the C layer under Foundation.
- **Developer ID**: the certificate Apple issues to developers who ship apps outside its App Store.
- **extended attributes**: small named pieces of data attached to a file.
- **Finder**: the Mac's file browser.
- **Foundation**: Apple's framework for dates, files, text, and other basics.
- **frame**: one redraw of the screen; at 120 Hz there is one every 8.3 ms.
- **Gatekeeper**: macOS's check on downloaded programs before they run.
- **instructions**: how many machine instructions a run executes, a steadier measure than time.
- **macro**: Swift code that writes other code while a program is compiled.
- **main thread**: the one thread allowed to draw a window.
- **notarization**: Apple's check of a signed build, whose ticket is attached to the app.
- **quarantine**: a mark on a file that came from the internet.
- **Quick Look**: the Mac's preview panel, opened with the Space bar.
- **reflection**: a program examining its own types while it runs.
- **scene**: SwiftUI's description of a window.
- **SwiftUI**: Apple's framework in which views describe what the screen shows for the current state.
- **TCA26**: the second version of the Composable Architecture, a library that organizes an app's state and effects.
- **view**: a value that describes part of the screen.
- **writer**: a task that compresses and writes one file at a time, entering the file system through a limit.
- **walker**: the calling task, which parses decoded chunks in order into entries for a sink.
- **transform**: the scale and origin from which the map is seen; panning and zooming change it, and the last snapshot
  is drawn under the matching affine transform.
- **volume set**: the files that make one archive (RAR volumes, ZIP's `.z01` set, numbered parts).
- **trigger**: in TCA26, a command a parent gives a child through the child's state.
- **staging**: expanding into a hidden folder beside the archive and moving the finished tree into place, so a failed
  expansion leaves nothing.
- **signpost**: an `os_signpost` event or interval recorded into a trace, used here to time layouts, draws, and frames.
- **polled counters**: atomic integers that workers bump and a UI reads on a timer, instead of workers pushing updates.
- **ordered strip treemap**: a treemap layout that fills strips across a rectangle's shorter side in the items' own
  order, closing a strip when the next item would worsen its worst aspect ratio.
- **map snapshot**: an immutable struct of arrays (rectangles, fills, names, paths) laid out off the main actor, which
  the main actor only draws.
- **main actor**: the main thread as Swift's type system sees it; code isolated to it runs there.
- **invalidated**: marked by Observation as needing its `body` run again, because a value it read has changed.
- **inspector**: the window that draws an archive's contents as a zoomable map with an outline beside it.
- **hosted window**: an `NSWindow` made by the app delegate with an `NSHostingView` for SwiftUI content, as opposed to a
  SwiftUI scene.
- **dyld**: the dynamic linker, which resolves a process's imported symbols before `main` runs.
- **row handle**: a small value standing for a list row, whose element is read only in the row's `body`.
- **read-ahead**: asking the disk for the parts of a mapped file that will be read next, before they are touched.
- **credentials**: a password or key an archive needs, asked for once and passed to the format's reader.
- **client**: in TCA26, a protocol behind which a feature's side effects live, so tests replace it with a scripted one.
- **event**: in TCA26, a value a child feature posts for an ancestor to handle.
- **chunk source**: the part of a format's pipeline that decodes an archive into large buffers with many decoder tasks,
  delivered in stream order.

## Further reading

- [Apple: SwiftUI](https://developer.apple.com/documentation/swiftui), [AppKit](https://developer.apple.com/documentation/appkit), and [Observation](https://developer.apple.com/documentation/observation).
- [Apple: Quick Look UI](https://developer.apple.com/documentation/quicklookui), for `QLPreviewPanel`.
- [Apple: Notarizing macOS software before distribution](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
- [The Composable Architecture](https://github.com/pointfreeco/swift-composable-architecture), TCA's repository.
- [swift-argument-parser](https://github.com/apple/swift-argument-parser), the command-line library.
- [APFS.md](../Disk/APFS.md) on the file system, [CONCURRENCY.md](../Bytes/CONCURRENCY.md) on tasks and waiting.
- [Unwrap's releases](https://github.com/jshier/Unwrap).
