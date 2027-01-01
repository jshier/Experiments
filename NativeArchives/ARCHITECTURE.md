# NativeArchives: the archive layer's design

One archive layer over every format package: what `unwrap`, `nunzip`, and the Unwrap app share. This document holds
the decisions behind it (made 2026-11-27 to 2026-12-19) and the inspection features' spec as built; numbers are in
`RESULTS.md` and the format packages' own records.

## 1. The layer

- **`Archive`** opens every format (`ArchiveFormat` detects by magic, then extension, then a ZIP's end record), and extracts, lists, verifies,
  reads contents, and closes. Credentials are asked for before anything is made (`ArchiveError.credential`).
- **Inside, a closed enum of readers** (`Archive.Reader`), not a public protocol: a fixed set, `Sendable`, no
  existential at the API. Behaviour sits behind it in a `package` protocol, **`ArchiveReading`**, with one adapter
  file per format (`ZipReading`, `RarReading`, `SevenZipReading`, `StuffItReading`, `XARReading`,
  `MacEncodedReading`, `AppleReading`, `SplitFileReading`; `CompositeReading` for an archive made of others); `Archive.reading` is the only switch over the enum, and opening stays a switch
  on `ArchiveFormat` (it takes credentials and makes the reader). A new format adds its `Reader` case, its arm in
  `reading`, its adapter, its `open` arm, its `ArchiveFormat`, and its `ArchiveError` case; the CLIs and the app then
  need nothing of their own. The existential call is once per archive operation (not measured).
- **What's opened is an `ArchiveSource`**: the file, or the numbered parts it's one of (`NAME.EXT.001`, …), and the format,
  detected from the parts' bytes together and the name without its number. The formats that find their own volumes (RAR;
  ZIP's `.z01`; ZIP's and 7z's numbered parts) are opened by path; Apple's formats, tar, cpio, and compressed files read the
  parts through Disk's `InputFile(parts:)`; StuffIt, XAR, RAR, and the Mac encodings get them joined in a temporary file;
  anything else is `splitFile`, the file the parts make. A later part that's a whole archive beside another
  (`backup.tar.gz.002`) is opened as itself, as `7zz` opens it: a format whose entries start as its archives do (tar, cpio,
  ZIP) only when the first ends as a whole one does.
- **A set is one archive**: `ArchiveVolumeSet` groups files by name (`identities(of:)`: the app's list; `unique`: the CLI's
  arguments), `Archive.volumePaths` lists its files, and the strictest quarantine among them is the expansion's. A `.zip` by
  itself is no set until its end record, or a `.z01` given with it, says so: opening one asks nothing more of the disk.
- **A set that isn't whole says so in every use**, naming the file, through `SetReading` (around a set's adapter) and
  `Archive.problems`. What shows it, by format (`Archive.setProblems`): ZIP and 7z state their length and don't open; an
  archive found *inside* a part (a stored `.docx`) never stands for the set, since it would have bytes before it; RAR5's end
  header, StuffIt's and XAR's stated sizes; a tar's end blocks, with only zeros after them, cpio's trailer, and
  compression's checksums, by reading to the end (so `info` reads such a set, and only a set). For the rest, a part before
  the last shorter than another. Where nothing would show it (a joined file, an Apple Archive, `.Z`, RAR 2.x), `test` says
  that. `DamagedSetTests` is the table: each part missing, extra, swapped, short, foreign, and header bytes changed.
- **An archive made of archives is a `CompositeReading`** (2026-12-22): parts, each a folder and the reader of what's in it. An
  installer package is the first (`PackageReading.swift`): the XAR archive's own members at the top, then each component's
  `Payload` and `Scripts` as the cpio it is, in the layout `pkgutil --expand-full` gives. An `.msi`'s cabinets, or an archive in an
  archive, would be parts too.
  - **Each part is an extraction of its own**, into its folder opened beneath the one destination (Disk's
    `Destination.beneath(_:)`: no link followed, the same quarantine and shortfall counts). Every component numbers its files from
    inode 0, so one walk over two would link one component's file to the other's; the catalog's hard-link clusters carry the part's
    number for the same reason.
  - **One part at a time, each on every core**, so memory is one part's. 100 tiny components take 3% more
    instructions than one component of the same files (`RESULTS.md`): not worth running parts side by side.
  - **Two parts for one place** (`App.pkg` and `app.pkg`, on a volume that takes them for one; a folder in another part's): the later
    is left out by name and the rest extracted. Folded names say which may meet, and the volume whether they do
    (`Destination.isSameFolder`).
  - **Damage stays in its part**: one that can't be opened, or whose walk fails, is a problem of the archive (`PartFailures` keeps what
    listing found), and the others are listed, read, and extracted.
  - **One progress**: every part's estimate is in the totals before the first starts, and each part's exact totals replace its own
    (`AEAExtractionOptions.countedBytes`); the stage is the composite's to set (`ExtractionSettings.setsStage`).
  - **One selection**, matched against names in the whole: a stream part's filter is the whole's, given the part's folder
    (`SelectionFilter.folder`), and a part no exact selector can reach isn't read. Stripped components come off the folder first.
  - A reader used as a part honours `ArchiveOptions.part`; `AppleReading` does. Its catalog's locations get the part's number above
    bit 48, taken off again before its reader sees them. A read by selection lists only the parts it may match, and the whole when a
    link or an unmatched selector needs it.
- **`ArchiveOptions.disk` wins** over a format's own Disk settings; summaries come from
  `ArchiveSummary.init(report:failures:)`, phase timings with them.
- **`ArchiveExpansion`** is Archive Utility's flow, shared by the app and `unwrap expand`: detect, open, stage beside
  the archive with its quarantine (none for `.xip`), extract, publish unwrapped (`NAME 2` when taken), and on failure
  or cancellation discard. Existing items: `.replace` when expanding, `.fail` by default for `extract -d`.
- **tar and cpio live in NativeAEA's streaming layer** (its `ChunkSource`, walkers, and `ArchiveSink`), not a
  `NativeTar` package: planning, pieces, hard links, extended attributes, the deferred pass, and progress come as
  they are, where a new package would need those public or copied.
- **Cancellation returns at once; removal is in the background.** Measured before the design (M1 Max, 2026-11-27:
  `RESULTS.md`): every format stopped within 100 ms, and removing the staged tree was the whole delay (5–7 s for
  Xcode). So `Destination.discard()` renames the tree aside and removes it on a background queue; staging names carry
  the Mac, process ID, and start time, and `sweepAbandoned(in:)` removes what a dead process left. The CLIs wait for
  removals before exiting (a second Ctrl-C skips the wait): gigabytes left behind outweigh the wait.

## 2. The shared extractor shape

Every format's extractor has one shape, so the layer above has no special cases (decided 2026-12-10 after an
adversarial review; AGENTS.md's "Extractors share one shape" and "Shared primitives" are the rule's short form).

| Piece | Where | Replaced |
|---|---|---|
| `AsyncSegmentBufferPool` (chunk buffers handed between decoders and writers) | BytesAsync | NativeRar's and Native7z's identical chunk pools |
| `forEachClaimed` (workers claiming items) | BytesAsync | RAR's, 7z's, and Zip's claim loops |
| `checkEach` (verifying items that stand alone, each an `ItemChecker`'s: workers by the work, largest first, failures in order) | BytesAsync | Zip's and LHA's loops; StuffIt's and XAR's one at a time |
| `withBackgroundWork` (planning beside decoders, with a stop) | BytesAsync | per-format task-group code |
| `AsyncOrderedByteBudget`, `AsyncByteBudget` (decoder memory) | BytesAsync | `DecoderBudget` (its two modes made two types) |
| `SystemResources` (cores by level, memory, the disk's rate) with `decoders(decodingAt:into:)` and the memory budgets | BytesAsync | each format's reading of the core count and fixed budgets |
| `WriterLocal<Value: ~Copyable>` (per-writer state, a slot per writer index) | Disk | per-writer kits |
| `Extraction.run(…mappingDisk:)`, `EntryError.flattened(_:)`, `ExpectedWork` (the driver's tail) | Disk | each driver's own tail |
| `MappedFile.readAhead(at:within:)`, `ReadAhead` (one read-ahead for all of a mapping's readers; its rule a `package` step tested alone) | Disk | RAR's window of its own; every mapped reader has it |
| `Timestamp(windowsFileTime:)` | Disk | RAR's and 7z's conversions (Zip's differ) |
| `rethrowing(as:)`, `RawSpan.utf8ValidPrefixByteCount`, `.leb128(truncatingOverflow:)`, `[UInt8].append(_:as:)` | Bytes | per-format error mapping, UTF-8 scans, RAR's `FieldReader`, test builders' byte pushing |
| `.diskLifetimes` | Disk's `DiskTesting` product | six copies in the formats' tests |

Decisions that aren't visible in the names:

- **The caller describes the machine, the format decides** (2026-12-21): `ArchiveOptions(resources:)` and
  `ContentOptions(resources:)` carry a `SystemResources` to each format, whose own options turn it into decoders and
  budgets when the work and the compression are known. Useful decoders = the rate of whatever takes the output in order
  over one core's decoding rate; with nothing in order (verifying), every core. A count set by hand (`decoders`,
  `read.decodeThreads`, `disk`'s widths) wins. `Archive.extract` fills in the volume's rate when the process has seen
  one. `Fixtures/DecoderWidths` checks the choices on another Mac.
- **`forEachClaimed` keeps claiming after cancellation**: each later stream or folder then fails its table, which is
  what wakes writers waiting in uncancellable waits. Its `body` is `@concurrent`; the single-worker path installs the
  cancel handler too; items are claimed in the order given (`checkEach` hands them over largest first, its single worker in the archive's order; RAR and 7z sort
  largest first themselves).
- **Pools and budgets**: a `reserve`/`acquire` with a ticket below the next one is a precondition failure (it would
  hang forever); waits can't be cancelled (`close()` wakes them); every early return passes its ticket. 7z budgets per
  segment, and writer-decoded folders (PPMd's full model) take budget too. RAR's probe reports the maximum of the
  workers' budget and the writers' windows.
- **Options embed `disk: ExtractionSettings`** rather than copying its fields; format-specific options sit beside it.
  Each driver sets `fileSystemWidth = min(disk.fileSystemWidth, writers)`: Disk doesn't clamp. Zip's
  `stopOnFirstError` stays `false` by default (nunzip relies on it) and Zip clamps writers to its file count.
- **Same answers**: verification throws `.cancelled` in every format when cancelled before every item was checked
  (Zip only when entries went unchecked); owner names are raw bytes capped at 255, as unrar caps them.
- **`LEB128.truncatingOverflow`** matches unrar's `GetV` (the 10th byte's high bits dropped); a 10th byte announcing an
  11th still throws, where unrar returns 0.
- **Dropped**: a generic `ChunkTable<Failure>`; `Timestamp?(unixSeconds:nanoseconds:)`; variable-length tag/length
  records in `forEachRecord` (an option to stop quietly at an incomplete record instead, for Zip); a `Planner` overload
  of `rethrowing(as:)`; an MSB-first `BitWriter` (`BytesWriter` already does it); `@BitFields`; modes through Disk's
  `.umask` for 7z and Zip (kept for RAR).

## 3. Inspection: `unwrap`'s command line

**Subcommands for what to do**: `expand` (the default, so `unwrap X.zip` works as Finder-style use expects),
`extract -d DIR`, `list [-l] [-j]`, `cat`, `test`, `info [-j]`, `decrypt [-o FILE] [-r RANGE]`. Each subcommand takes
only its options. Every option has a long name; shorts only for common ones, one meaning everywhere (`-d` directory,
`-o` output file, `-v`, `-q`, `-l` long, `-r` range, `-a` all, `-j` JSON). Secret material from a file ends in `-file`
(`-` for standard input); a boolean on by default has a `--no-` form; concurrency is counted by `--decoders`,
`--writers`, `--file-system-width`, `--pass-width` in a tuning section. Output: results on stdout, notes and errors on
stderr, exit 0, 1, 64, or 130. Writes go through `write(2)`, looping on short writes and `EINTR`; `EPIPE` (`| head`)
cancels the work and exits quietly.

**`test` reads several archives side by side** (`ArchiveRun.runReading`); one archive, or `--decoders 1`, takes the way every other
subcommand's archives take.

- *How many* is `ReadingAdmission`'s: shares of the cores taken in the command line's order before an archive is opened, by its size on
  disk (one, and one more for every 16 MiB, up to all; a volume set takes all), so small archives fill the cores and a large one, which fills
  them itself, runs alone; then memory once the format is known, through `ExpansionAdmission` without a container (whose limits are a
  volume's, of no use where nothing is written). The size is a guess at the work: a small file that expands to gigabytes runs
  its decoders beside its neighbours', which costs time, not memory. An archive's own limits don't change in company.
- *What it prints* is `OrderedOutput`'s: byte for byte what one archive at a time prints, on both outputs, in the same order. The first
  unfinished archive writes directly; the others' lines are kept until those before them have ended. Everything prints through `Console`, which finds
  its place in a `@TaskLocal`, so no command knows of it.
- *Passwords* are asked for in the archive's turn, once what's before it is printed. An archive waiting to ask holds its share of the cores
  and no memory, so nothing before it waits for it.
- *Ctrl-C* still prints what the finished archives had found, whatever was unfinished before them, and nothing for the interrupted ones; the status is 130.

The renames from the flat command: modes became subcommands; `--range-offset`/`--range-size` became `-r START:LENGTH`
(`START:`, `:LENGTH`, K/M/G suffixes); `--overwrite` became `--existing fail|replace|skip`; `--recipient-priv`,
`--sign-pub`, `--fcs-key`, `--fetch-key` became `--recipient-key-file`, `--signer-key-file`, `--wkms-key-file`,
`--fetch-wkms-key`; `--untrusted-chain` became `--no-trust-evaluation`; `--decode-threads`/`--writer-threads`/`--input`
became `--decoders`/`--writers`/`--read-mode`; `extract` exposes `--keep-going`, `--duplicates`, `--owners`,
`--special-bits`, `--archive-utility`.

**Selectors after `--`** (git's convention): every subcommand takes `ARCHIVE… [-- SELECTOR…]`. argument-parser 1.8.2
parses `@Argument(parsing: .postTerminator)` after another positional array in release builds, but a debug-only
validator (`PositionalArgumentsValidator`) traps on that shape, so `unwrap` splits at `--` itself
(`CommandLineSplit.swift`), following argument-parser's own rules exactly, each a case in a table-driven test:

1. Only `argv[1...]`; no split when `argv[1]` is `---completion`.
2. The terminator is the first argument that is exactly `--` (`--opt=--`, `-p--`, `---` aren't).
3. Everything after it is selectors, later `--`s included.
4. The part before goes to `parseAsRoot`; an option left without its value fails with "Missing value", as natively.
5. Subcommands without selectors (`expand`, `info`, `decrypt`) take them as more archives, as `.remaining` would.
6. No `.unconditional`, `.remaining`, `.upToNextOption`, `.captureForPassthrough`, or `.allUnrecognized` parsing
   anywhere in the tree: the only places the native parse and the split would disagree.

The tail reaches the command through a `@TaskLocal` bound around the parse (validation runs inside it; no
process-wide state, so tests parse in parallel). The split costs about 140 instructions against argument-parser's
1.1 M a parse. Help can't show selectors (each subcommand's usage and discussion describe them), and completions don't
offer them until the native declaration can be used.

**The default subcommand's trap**: an option before the subcommand's name sends everything to `expand`
(`unwrap -v list X.aea` would expand `list`), so a first archive named like a subcommand, given before `--` without an
explicit `expand`, is refused with both hints, whether or not the file exists.

### The argument-parser branch

`unwrap`, `nunzip`, `swurl`, `swing`, and `swerf` build on the `combined` branch of the fork, through its clone in `~/Code/swift-argument-parser` (on
GitHub since 2026-12-30): upstream's `main` (56a2bc5) with a merge commit for each improvement not merged there yet.

**It's one branch again** (9eddf02, 2026-12-30). `@DirectParsing` had been written twice, on the M3 Ultra's local `unwrap` (from `performance`) and on the M1 Max's `combined`.
Measured on one Mac, `unwrap`'s took 21 to 58% fewer instructions for a process's first parse in every case, and printed the same 592,754 lines, so its parser and macro were taken
whole; `combined` gave its two traits, the help dump without an encoder, and its tests, which found a defect in the other's. The numbers and what measures them: `Benchmarks/README.md` in the fork.

| Branch | Upstream | What |
|---|---|---|
| `build-argument-set-once` | #1023 | One argument set per parse, not two |
| `skip-completion-check` | #1024 | The completion script's parsers only when its flag is given |
| `ascii-snake-case` | #1025 | Option names from property names by bytes |
| `post-terminator-positional-validation` | no PR yet | A `.postTerminator` array beside another positional array |
| (a commit on `combined` itself, 22cff63) | no PR yet | The trait `Foundation`, **off unless a package asks for it**: without it the parser has no Foundation. The hidden help dump is written by hand either way |
| `unwrap`, `performance` (merged in 9eddf02) | no PR yet | `@DirectParsing`, behind the trait `Macros`; each command's arguments made once, an option's definition only if the input names it, what help shows only when it's shown; no time in the square of how often an option repeats; `Benchmarks/` |
| (a commit on `combined` itself, 2b80ddb) | no PR yet | The traits `DynamicParsing` and `Codable`, **both off unless a package asks for them**: without them the parser neither reflects nor decodes (below). In every build `ArgumentSet` is no `Collection` and its options no `OptionSet`, and parsing a command or ending with an `ExitCode` looks up no conformance |

(`parse-performance` is the first three's older, combined form, not merged: its parsing code is the same as `combined`'s, its
snake-case code an earlier version, and its tests are among the others'.)

- **What `@DirectParsing` does** (`ArgumentParserMacros`, behind the package's `Macros` trait): the code that finds and sets a type's
  properties is generated, instead of reflecting an instance and decoding another. **Every command and option group has it: without it one
  doesn't compile** (the compiler's message names the macro and the trait), as no package here asks for `DynamicParsing`. It makes three members: that the type hands over its properties, one that describes each (with
  its names, where the attribute has them as literals), and one that gives each its parsed value. A type of eight properties and more has an option's definition made
  only once the command line names it.
- **`DynamicParsing` and `Codable`** (2027-01-01): what reflects and decodes a type without the macro, and the `Decodable` conformances that decoding needs (so the first turns on the second).
  Without them a tool imports a quarter fewer symbols, each looked up at every launch: 3 to 4 M instructions of swing's 25 (its `RESULTS.md`). **package-benchmark's own commands don't have the macro**, and a mirror gives it the
  fork: each `Benchmarks` package of a tool asks for `DynamicParsing` itself (SwiftPM adds up what everybody in the graph asks for), and only there. The fork's examples, tools, and plugins need it too. Its tests, in the fork: `swift test --traits DynamicParsing`, `--traits MacroTests`,
  `--traits Foundation,MacroTests` (the last two with `--disable-experimental-prebuilts`, as the plugin's tests need swift-syntax itself), and `--package-path Tests/WithoutTraits`, the library as the tools have it.
- **Without Foundation** (2026-12-26, `unwrap` and `nunzip` since 2026-12-30): none of the tools loads it, nor Core Foundation, which costs a launch as much by itself (12 M instructions of
  a bare program's 24; Unwrap/RESULTS.md). What `unwrap` had it for: names' Unicode forms and other code pages are Disk's `UnicodeForms`, which loads Core Foundation with the first name that isn't ASCII;
  progress rows' numbers `ReadableNumbers`, in English as everything else they say, where they followed the system's language before; `--fetch-wkms-key` the system's `curl` (`KeyDownload`).
  `URL` and `Data` for NativeZip and NativeAEA are modules of their own (`NativeZipFoundation`, `NativeAEAFoundation`). **An `import Foundation` anywhere in a library these tools link brings it all back**: the linker drops what nothing
  uses (`-dead_strip_dylibs`), and `otool -L` of the release build should name no `Foundation.framework`. Without the parser's trait an error that is only a
  `LocalizedError` is described by its case: such errors need `CustomStringConvertible`. **SwiftPM adds up the traits that anybody in the graph asks for, built or not**, defaults too, which is why the trait isn't one:
  package-benchmark, and `Bytes` for two programs in `Benchmarks/`, had turned Foundation back on for every client.
- **A SwiftPM mirror sends every request for apple/swift-argument-parser to the fork**, package-benchmark's included. Two
  locations for one package are a warning SwiftPM says will be an error, by path or by URL; a mirror leaves one. `Package.swift`
  asks for the branch `combined`, so without the mirror nothing resolves (upstream has no such branch). On a new clone, in every package that
  `Tools/doctor` names (`packages` rows: here, swurl, swing, swerf, Fuzzing, some `Benchmarks` and comparisons; `Writeups/Moving-Macs-2026-12-30.md` does all in one loop):
  `swift package config set-mirror --original URL --mirror ~/Code/swift-argument-parser`, once for
  `https://github.com/apple/swift-argument-parser` and once for the same with `.git` (`.swiftpm/` isn't checked in). The app's is
  `Unwrap.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/configuration/mirrors.json`.
- **`Package.resolved` pins the commit**, here and in the app's project, whatever the fork has checked out: a release's
  parser is the one it names. Uncommitted changes in the fork aren't built.
- **Updating across a change of the fork's traits**: SwiftPM and Xcode both read the *pinned* version's manifest before they update, and
  refuse a trait it doesn't have. Here: take `traits:` out, `swift package update`, put it back. The same, with
  `--scratch-path DIR resolve`, for each other build folder in use (`.build-bulk`, `.build-linux/TAG`). The app: resolve into an empty folder
  (`xcodebuild -resolvePackageDependencies -clonedSourcePackagesDirPath`) with its `Package.resolved` moved away.
- **To update it**: in the fork, `git switch combined`, `git merge` the changed branch (or `main`, once upstream's is in the
  fork), keep both sides of `CHANGELOG.md`, run its tests (above); then `swift package update swift-argument-parser` here, and the same
  revision in the app's `Package.resolved`; then the suites here and Unwrap's.
- When upstream ships all of it, go back to `from:` and unset the mirrors.
- **What it saves** (Unwrap/RESULTS.md, 2026-12-22): 1.7–2.0 M of a launch's 62 M instructions, 5.6 M for a refused command line; with
  `@DirectParsing` and the rest of `performance`, another 5.5–8.4 M, and 18 M for a refused one. `combined` against upstream's `main` on the
  M1 Max (2026-12-25, `mise run build`'s flags, fewest of 15 launches): `swurl --version` 54.7 M, not 63.8; `swing -c 1 127.0.0.1` 42.5 M, not 44.9.
  With `combined`'s own `@DirectParsing` (2026-12-26, M1 Max): 5 M less for a plain command line of `unwrap`, 11 M for one of `swurl`, 15 to 19 M for a refused one or a help screen (Unwrap/RESULTS.md).

## 4. Reading contents

The public contents API (`Contents.swift`) every adapter implements, for `cat`, `list`, `test`, and the app:

- **`Archive.catalog(options:)`** gives an `ArchiveCatalog`: the archive's entries as they are (none made up or
  merged), so `index` is archive order and final once recorded; struct of arrays, tagged with the archive's identity
  (a read given another archive's catalog, or an index past it, throws). A derived tree with synthesized folders is
  `ArchiveTree`, separate.
- **`Archive.read(_:options:into:)`** into a `ContentSink` (`~Copyable`, synchronous `begin`/`piece`/`end`, each
  returning Bytes' `ContentFlow`: `.continue`, `.skipEntry`, `.stop`). Nothing throws through the sink: a
  `throws(E)` requirement isn't devirtualized, and a stop isn't an error. `ContentFlow` is in Bytes so every format
  package's per-entry loop acts on the same enum. `read` returns a `ContentReadResult` (unmatched selectors, whether
  it stopped early, the catalog it made). `contents(of:range:limit:)` covers previews without a sink.
- **The app's pattern**: a value sink in a local variable read from a `@MainActor` model, published after the read
  returns (a main-actor object can't be the sink: its conformance can't cross into the `@concurrent` read).
- **`ArchivePath`**: names normalized when stored (no leading `./` or `/`, no trailing `/`), bytes in a `NameArena` of
  chunks that never move, so a name handed out mid-walk stays valid and nothing is copied (a shared `[UInt8]` arena
  was copied on every append while a sink kept names: quadratic, ~85 s for Xcode's 170 K entries).
- **`ContentRequest`**: `.selection(EntrySelection)` or `.items([Int], of: ArchiveCatalog)`; a range within each
  entry; `.first` or `.all` occurrences; following links or not. Progress is Disk's `ExtractionProgress`.
- **`Verification`** per entry: `.checked` (every byte given was verified: per segment for `.aea`, per block for
  `pbz`/pbzx, the whole entry for CRCs), `.unchecked(.noChecksum | .partialRange | .disabled | .noContents |
  .skipped)`, `.failed(ArchiveError)` for the entry's own check. Damage to the container (a segment's MAC, a broken
  header) is thrown. `.credential` is thrown only before anything of that entry was given.
- **One pass per folder or stream**: a format's primitive gets the selected entries sorted by location and decodes
  each 7z folder, solid RAR stream, and StuffIt X stream once, discarding what isn't selected (entry by entry would
  re-decode a solid prefix per entry). Pieces are at least 64 KiB where the data allows (tar's 512-byte records are
  gathered first), so the witness call per piece is negligible.
- **Per format**: ZIP, 7z, RAR, StuffIt, XAR, and the Mac encodings read from their directory or header (a range is
  a slice of a stored entry's mapping, else decode, discard to the start, stop after); the Apple formats and
  tar/cpio walk, recording each entry's location, and stop early once every exact selector matched.
- **No skipping walker.** Skipping segments under large files would save at most 21% of a walk of Xcode's `.aea`, less
  in practice (the decoders have claimed a read-ahead window, 128 segments on 32 cores, before the walker sees a
  header), and would change `ParallelBlockDecoder`'s ordered claims, `ParallelStreamSource`'s gapless filling, and
  the walkers extraction shares. Instead: stop early, and **go back by location** for a link resolved late or a hard
  link's target (an `.aea`'s overlapping segments, a pbz/pbzx stream's blocks, `pread` for plain streams, a second walk
  stopped at the entry for the rest).
- **Hard links have contents**: a tar hard link reads its target; newc cpio and AAR clusters carry data under their
  last name; RAR file copies resolve as unrar does.
- **Names resolve as `expand` would write them**: the first occurrence of a path wins (Archive Utility's rule); an
  entry beneath a path an earlier file or link claims is shadowed, and the path resolves through the link; a path's
  NFC and NFD forms are one claim (as on every Mac volume), case isn't folded (`cat` has no volume). Links resolve
  inside the archive only (no absolute targets, no `..` past the root), at most 40 hops, a loop an error. `extract --
  NAME` matches stored names and never follows a link (as `tar -x NAME`); `cat` and `test` follow them. Claims use a
  keyed table after 128-slot runs, so forged colliding names can't make them quadratic.

### Selection (`EntrySelection`, public)

- An exact `PATH` (a leading `./` or `/` ignored) is compiled in its NFC and NFD forms into one byte arena with an
  open-addressing table built once: a name costs one hash and a few compares however many selectors (`--paths-from`
  of 150 K paths against 170 K names). A name mixing the two forms in one path matches neither form of a selector;
  a glob's wildcard steps over the mixed part.
- A selector with an unescaped `*`, `?`, or `[` is a glob **and** its literal path (a union decided before any walk,
  so nothing printed is taken back); `\` escapes, and the library's `literal:` makes every selector literal.
  `--paths-from` paths are literal. Glob semantics (`Glob.swift`'s header has the details): `*` and `?` within a
  component, `**` across, classes; Darwin's `fnmatch(3)` with `FNM_PATHNAME` on ASCII, wildcards counting scalars.
  Globs run cheapest test first: literal prefix and suffix in place, minimum length, then components. No allocation and
  no call per byte.
- `-i/--ignore-case`: Unicode full case folding for matching only; claims and link resolution stay case-exact.
- `scope`: `.entries` (`cat`: a directory is an error) or `.subtrees` (`extract`, `list`, `test`).
- `--paths-from FILE|-` (one a line, `-0` NUL-separated, `base64:` lines for names that aren't UTF-8) takes back what
  `list -j` gives (`path`, plus `pathBase64` for a name that isn't UTF-8): jq chooses, unwrap reads. With `-` it
  can't share standard input with `--password-file -`; prompts read `/dev/tty`.
- No regex, filters, or embedded query language: no pure-Swift jq exists, JMESPath lacks recursive descent and regex,
  either would duplicate jq on `list -j`, and only exact paths let a stream walk stop early.

### `cat`'s output and integrity

- Each selected entry's bytes, raw, nothing between them, in archive order; each name's first occurrence, `-a` every
  one. With exact paths only, the walk stops once each has matched. A selector matching nothing is an error (exit 1)
  after the rest print. No selectors: an archive of one entry prints it.
- **Bytes go out only once checked, up to `--hold`** (64 MiB by default): such an entry is decoded, checked, then
  written, and a failed check writes nothing and exits 1 (in `unwrap cat … | jq` the pipeline's status is jq's, so a
  corrupt entry would otherwise give a plausible wrong answer). Larger entries stream, a failure reported after them.
  Entries checked before the walker sees them (`.aea` segments, pbzx blocks' xz checks) stream at once. One hold buffer
  is reused across entries. A wrong password found only at an entry's end is asked for again only if nothing of the
  entry was written.
- `--exec CMD`: `/bin/sh -c CMD` per entry, its bytes on standard input (checked first, as above), `UNWRAP_ARCHIVE`,
  `UNWRAP_PATH`, `UNWRAP_SIZE`, `UNWRAP_KIND` in its environment; started with `posix_spawn` restoring SIGPIPE's
  default (an ignored signal is inherited across `execve`); a failing command stops the rest unless `--keep-going`;
  `EPIPE` on a child's pipe ends that entry only. A child that never reads and never exits hangs the run (the help
  says so).
- A `.xip`'s whole-content SHA-1 is checked only with `--authenticate` when selecting (each pbzx block's xz check
  catches corruption by default).

### `extract` with selectors

Decided on the catalog, each format given a subset (a filter in Disk's `Planner` was unsound: drops came after
folders were made, formats threw for unselected entries before planning, links lost unselected targets, solid streams
decoded everything):

- **NativeArchives decides** (`ExtractionSelection.swift`): the selection is matched against the catalog with subtree
  scope, then closed over what selected entries need (a hard link's or file copy's data entry, a cluster's carrier, a
  `._NAME` attachment): `selected` entries are planned as usual, `sources` are planned hidden with their links made by
  token.
- **Each format honours it at planning**, never in the per-byte loops; no selection takes today's path, and each
  format's extraction benchmarks gate it. Unselected entries aren't checked, planned, or announced; 7z folders and RAR
  streams with nothing needed are skipped, and a solid stream is decoded up to its last needed entry.
- Folders above a selected entry are made with default metadata, as `tar -x NAME` does. `ArchiveExpansion` is
  unchanged.
- **Stream formats** (`.aar`, `.aea`, `.xip`, tar, cpio) have no catalog without a walk, so their walk asks a Disk
  `EntryFilter` per entry (NativeArchives' conformance applies the selection and the first-claim rule over the same
  `PathClaims` the catalog uses). The filter's `isComplete` says when nothing later can be selected, so the walk may
  stop. A file only a selected hard link needs is written by a second walk (streamed, never held: a 1 GiB file's peak
  went from 1,083 to 58 MiB).

## 5. Open items

- **`DiskComposedError`** (a Disk protocol the formats' errors conform to, so `ArchiveError` derives `isCancellation`,
  `diskError`, and `description` from one switch instead of three): not built; worth it only if its value grows. An
  `init(DiskError)` extension must not be added (it would shadow AEAError's internal mapping); `diskError` would be a
  requirement. Not performance-related.
- **Linux**: the library builds; `unwrap`'s command library doesn't (`posix_spawn` with Darwin's types and flags in
  `EntryCommand.swift`), and the tests depend on it.
- **Split sets, what's left**: WinZip's own `.zipx` sets are read by the specification and Info-ZIP's files, not against
  WinZip; a set of parts whose tail is missing is found only by formats that say how long they are (a joined file can't
  know); a RAR volume set cut again into numbered parts is refused.
- **Selectors declared natively**: the argument-parser branch (below) accepts `@Argument(parsing: .postTerminator)` beside
  another positional array, so `CommandLineSplit` could go, and help, usage, and completions would show the selectors.
- **A cached catalog** (not built): a walk's catalog saved under the user's cache directory, keyed by device, inode,
  size, mtime and the archive's own identity, each location re-checked against the entry's header before use; a
  second `cat` on Xcode's `.aea` would decode one segment (~0.1 s) instead of walking. Off unless chosen (it writes
  entry names to disk). Performance-related.
- **Later, if wanted**: `--regex`, find-like filters (`--type`, `--size`, `--newer`), nested archives
  (`outer.zip//inner.tar.gz//file`), a CLI `--literal` flag.
- **Revisit a skipping walker** only if a probe that models the read-ahead window shows a gain on real archives.
