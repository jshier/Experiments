# Six small formats: sparse tars, installer packages, self-extractors, winmail.dat, Compact Pro, ZIP's old methods

2026-12-22. The items marked small in `Archive-Formats-2026-12-22.md` (1, 2, 5, 6, 7, 8). Machine:
Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4.

**Status: built (2026-12-22).** The text below is the plan as it was reviewed; what was built differently, and what was measured, is in
"What was built", at the end.

## What each one is

| | Item | Where it goes | New code (estimate) | Compared with |
|---|---|---|--:|---|
| **S** | Sparse files in tar | `TarWalker`, the sinks, Disk's planner | 700 lines | `bsdtar`, `gtar`, `7zz` |
| **P** | `.pkg`, `.mpkg`: inspect and extract | NativeAEA, NativeArchives | 500 | `pkgutil --expand-full`, `7zz` |
| **X** | 7z's `.exe`; RAR's Linux and Mac self-extractors | Native7z, detection | 150 | `7zz`, `unrar`, `unar` |
| **T** | `winmail.dat` (TNEF) | a new package, `NativeTNEF` | 700 | `tnef` |
| **C** | Compact Pro | BytesCompression (LZH, runs), NativeStuffIt (container) | 700 | `unar` |
| **Z** | ZIP Shrink, Reduce, Implode | BytesCompression; NativeZip maps them | 900 | `unzip` (not Reduce), `7zz`, `unar` |

Tests and generators roughly double that. For scale: NativeLha is 1,505 lines and its decoders 1,287.

## Checked before planning

- **Packages have four payload forms, and two fail in our readers today.** Built with `pkgbuild` and read as XAR: gzipped cpio (default)
  and `LargeSegmentedPayload` (`--large-payload`, here also gzip) list; `pbzx` and `pbze` payloads say "no entry magic", since `pbz` is taken
  for an Apple Archive and holds a cpio. `XIPArchive` already walks a cpio in `pbzx`, with the letter fixed.
- **`pkgutil --expand-full` is fast**: two 30 MB payloads in 0.14 s. It's the mark to beat, and its layout is the one to give:
  `X.pkg/{Bom,PackageInfo,Payload/…,Scripts/…}`, `Distribution` at the top of a product archive.
- **APFS fills holes under 16 MiB when it flushes**, whatever order they're written in: four 1 MB gaps are 80 KB on disk until `fsync`, then 4,176 KB. `F_PUNCHHOLE` on each gap keeps them (80 KB after
  `fsync`; about 30 µs each; aligned to the volume's block). From 16 MiB up they stay by themselves. `bsdtar` and `gtar` don't punch, so they lose the small ones and keep the large.
- **Every package numbers its files from the same start**: in two components built here, both `f`s are device 0, inode 2. Our hard links are found by device and inode for a whole extraction, so one walk over both would link one
  component's file to the other's. `._NAME` members, how packages store attributes, must be merged (`pkgutil` does; our package walk doesn't).
- **RAR's reader already finds an archive after a program that isn't Windows'**; only detection, which asks for `MZ` and `.exe`, stops it.
- **7-Zip's own installer** (`7z2606-x64.exe`, 1.6 MB) is a 7z self-extractor: archive at 45,568, LZMA with BCJ2. A pinned download for tests.
- **hwzip 2.4 is public domain** (its LICENSE) and its article describes compressors for all three old ZIP methods. *Not yet built or run here*: the first thing the generators do. It isn't in Homebrew.
- **`unzip` can't read Reduce** ("unreducing method not supported", Apple's and Homebrew's). The original file is the reference there.

**Not settled**: Compact Pro's format is described by The Unarchiver's wiki, which doesn't give the length code's mapping, and **we hold no `.cpt` file**
(the one mirror tried refused). See "What I need from you".

## Reuse

What exists and is used as it is: `BitRegister`, `HuffmanTable.CanonicalCode`, `LZCopy`, `SlidingOutput`, `CodecWorkspace`, `Decompressor`; `CpioWalker`, `StreamArchive(part:)`,
`FileBlocks`, `PBZ`, `XARTableOfContents`; NativeStuffIt's forks, Finder info, dates, and item-by-item comparison with `unar`; Disk's `PayloadPump`, `Extraction.run`, `MappedFile.ReadAhead`,
`MacNames`; `read(utf16TerminatedBy:)`, `CodePage1252`/`932`; `forEachClaimed`, `checkEach`.

Shared pieces to make:

| Piece | From | Goes in | Users |
|---|---|---|---|
| `EscapeScan`: find the next escape with NEON, copy the literals, fill a run. Each format keeps its own rules around it | BinHex's 0x90 loop | Bytes | Compact Pro; BinHex if its counts don't rise |
| A cpio in `pbz` blocks, any letter | `XIPArchive.source` | NativeAEA | `.xip`, `.pkg` |
| `hole` on the walkers' sinks; `skip(to:)` and an explicit finish on Disk's large files | new | NativeAEA, Disk | the four sparse encodings |
| `CompositeReading`: parts, each a reader of its own under a folder | new | NativeArchives | `.pkg`; `.msi` and nested archives later |
| Byte sums (`udot`, as Adler-32's loop has it) | Adler-32 | Bytes | TNEF's attributes |
| `BenchmarkLimit`; `Tools/bulk-tests` | new | BytesTestSupport; Tools | every package |

Looked at and left alone: `LZWDecoder` for Shrink (partial clearing reuses codes in a way `.Z` can't); `PairedCodeTable` for Implode and Compact Pro (neither has literals and lengths in one code); `PackageWalk` for `.pkg` (two parts
are built into its pools, offsets, and links; a `.deb`'s two share one tree, a package's don't); tar's and LHA's header sums (short, and tar's is 8 bytes at a time already); StuffIt's method 1 (no sample has it).

## Designs

**S. Sparse tar.** Four encodings give one map of (offset, count): GNU's type `S` with its extension blocks; pax 0.0 (repeated keys), 0.1 (`GNU.sparse.map`), and 1.0 (the map before the data, what
macOS writes, and it can cross a chunk's end). The walker checks it (ascending, no overlap, inside the real size, bytes adding up to the stored size, bounded count).
- Every sparse file, whatever its size, is one of Disk's large files: opened at its entry (the first bytes may be a hole, or all of them), pieces at their true offsets, and an explicit finish that sets the size (the last may be too).
  Never APFS-compressed.
- `skip(to:)` punches a hole under 16 MiB, rounded inward to blocks, on a lane; larger ones, and volumes that can't, need nothing. One system call a hole, in the threshold.
- Listing and verifying never make the zeros, so a header claiming 8 EB costs nothing. `cat` does, from one static page, and stops when cancelled.
- `cat` and ranges by location assume an entry's data is in one piece: a sparse entry is read again from its header instead.
- Both of `Extraction.swift`'s sinks, `PackageSink`, `Listing`, `Contents`, `ContentsAt`, and the progress totals (actual bytes, not the real size) change with it.

**P. Packages.** Each part is an extraction of its own into its own folder: the XAR's plain members, then each `Payload` and `Scripts` as the cpio it is, through the reader that already gets a bare payload's attributes and links right. So two components can't be
confused, and nothing in the package walk changes. One part at a time, each on every core, so memory doesn't grow with components.
- The layout is `pkgutil --expand-full`'s, down to `LargeSegmentedPayload/` keeping its name, 0755 folders and 0644 for the files the contents give no mode. Its `PayloadEncoding` attribute is left out.
- A payload's form comes from its first bytes. No payload, no scripts, or neither are all valid. The SHA-1 the contents give each payload is checked beside its decoding, as `.xip`'s is.
- Old packages that are folders are refused by name. No scripts run, nothing is installed; ownership is dropped as elsewhere.
- In the app, opening a package inspects it, and Unwrap registers as an alternate, never the default: Installer keeps double-click.
- First to settle: that one progress count and one staging folder can cover several extractions. Open: how `LargeSegmentedPayload` splits past 8 GB (the generator makes one, from zeros).

**X. Self-extractors.** 7z's archive is at the end of the program's sections (`PortableExecutable`), after a text block in installers (`;!@Install@!UTF-8!`), so the first 64 KB there are searched. Native7z reads from an offset already. RAR's reader finds its own;
only detection's `MZ`-and-`.exe` test loosens, to programs by their first bytes, searched no further than `unrar` does. Every program in `TestData` without an archive is a negative test.

**T. winmail.dat.** A signature, a key, then attributes (level, id, length, data, 16-bit sum). Attachments come out as files with their long names (MAPI's, then the short one), dates, and code page; embedded messages as folders. Stored data, so it's ranges of
the mapping through `PayloadPump`: no copy, no allocation per attribute. Its attributes' sums are the one bulk pass over the data. The message's own text isn't extracted (as `tnef` by default). Recognized by its signature whatever its name.

**C. Compact Pro.** A fourth container in NativeStuffIt, since everything after the directory is what StuffIt has: two forks, Finder info, 1904 dates. LZH: 8 KB window, three codes with lengths in nibbles, blocks counted by symbol weight; then the
`81 82` runs. One CRC-32 covers both forks together, resource first, where StuffIt has a CRC-16 each: an extraction runs it across both, and reading one fork alone reads the other for the check. Sets of volumes and encryption are refused by name (neither is documented).

**Z. ZIP's old methods.** Three decoders behind `DecompressionFormat(zipMethod:)`, so extraction, listing, and `cat` need nothing. None has an end marker, so each needs the entry's size, and Implode its flags (window, literal tree): the mapping carries both, and still answers "is this method read?" without them.
Shrink's partial clear and Reduce's follower sets are written from APPNOTE and hwzip's article.

## Performance

**The gates**, as for the last four formats: zero mallocs and system calls a decode after setup; extraction's mallocs flat in the entry count; no system call a file doesn't need, plus one a small hole; no threshold in any package rises.

| Loop | Must be | Why |
|---|---|---|
| `EscapeScan`'s scan and fill, TNEF's sums, match copies | `vector128` | bytes in bulk |
| Sparse map parsing, TNEF attributes, package headers | no calls, no allocations; scalar | a few dependent fields each, nothing to widen |
| Implode, Shrink, Reduce, Compact Pro symbols | no calls, no spills; scalar | each symbol's place depends on the last; tables of 9–11 bits, `ldp q` copies |

**Beating every tool, like for like: where it's certain, and where it isn't.**
- S, P, and X run on decoders that already win. P has the closest rival: `pkgutil` in 0.14 s.
- **Tiny files are the risk.** `unwrap` takes about 6.5 ms to start. A small C program (`tnef`, `cabextract`) starts in about a quarter of the instructions, so it wins on a 50 KB
  `winmail.dat` or `.zip` whatever we do. The honest target: first on every archive above 1 MB, first in decoding per byte on all, and start-up reported beside the rest.

## Benchmarks: five seconds, enforced

`maxDuration` only bounds the measured loop; setup and one long iteration escape it. package-benchmark runs each benchmark in a process of its own, so `BenchmarkLimit` puts the limit there. Its hook runs when a benchmark starts, before its setup: it stops at once if
any registered benchmark's `maxDuration` is over 2 s, and sets an `alarm` for 5 s that the closing hook clears. A benchmark still running then is ended and named, on the error stream kept from before `--no-progress` silences it, and
the run fails. `alarm` takes no thread and no allocation, so counts don't move. Profiling a benchmark on purpose turns it off by an environment variable. A deliberately slow benchmark proves it works. Fixtures are made by `Tools/test-data`, never in setup.

About 26 new rows, about 1.5 s each expected: **40 s, 130 s at worst**. Existing suites get the limit as a report first, then for real once each is known to pass.

## Bulk expansion tests

- **One target, `ArchiveBulkTests`, in NativeArchives**, which reaches every format, so there's one release build and not one a package (each would compile Bytes and BytesCompression again). The manifest declares it only when `BULK_TESTS` is set: SwiftPM otherwise builds and runs
  every test target with the fast set.
- **`Tools/bulk-tests`** (new) builds it with `-c release` in its own folder (`.build-bulk`) and runs it, one worker a performance core, then the packages' existing `.bulk` suites when asked (`--all`). It refuses a debug build and is never part of `swift test`.
- One case an archive, largest first, each into its own folder, compared with a **manifest made when the data was**, so no reference tool runs during tests. Archives over 1 GB run after the rest, two at a time.
- Expected: 3.5 minutes to build the first time, 1 after a change, and under a minute to run.

## Test data

| Set | Made from | Reference |
|---|---|---|
| `tar-sparse` | `gtar -S` in its four forms, `bsdtar`; holes at the start, end, everywhere; 1, 4, 25, and 5,000 pieces; hostile maps by script | the original tree, and `bsdtar` |
| `installer-packages` | `pkgbuild` and `productbuild`: every form × one or several components, scripts, links, a file over 8 GB of zeros (bulk only); Xcode's own packages for local timing | `pkgutil --expand-full` |
| `self-extractors` | 7-Zip's installer (pinned); the RAR ones we hold; ELF and Mach-O programs with archives appended | `7zz`, `unrar` |
| `tnef-samples` | Apache POI's six (Apache 2.0, pinned); a script for names, code pages, embedded messages, bad sums | `tnef` |
| `compactpro-samples` | an encoder in a test target; real archives if found | `unar` |
| `zip-legacy` | hwzip, built from its pinned source; three sizes, both windows, both trees, every Reduce level | the original; `unzip` for Shrink and Implode; `7zz` and `unar` where they read it |

`Tools/test-data` gets a row for each, with its tools' versions among the inputs, so a changed tool makes the set again; `Tools/doctor` and the `Brewfile` learn the new ones. Generated timestamps and seeds are fixed. `compare-cli` gets a set, `small`.

## Schedule

Measured today, used below:

| Step | Time |
|---|---|
| A format stream, design to second review (four of them) | 2.3, 3.0, 3.5, and 5.7 h, reviews and waits included |
| Suites, debug: BytesCompression / Disk, NativeAEA / NativeArchives / NativeLha, NativeCab | 90–160 s / 30–75 s / 30 s / under 20 s |
| Release build with the benchmarks' macros, from clean | 190–210 s |
| Threshold check: NativeAEA / BytesCompression (allocations) / NativeCab | 3–9 min / 3 min / 4.7 min |
| Linux, one package | 1–3 min |
| Codegen gates, three packages | 200 s |
| Unwrap: release build / unit tests | 80 s / 107 s |
| `compare-cli`, every set | 46 min |

```
minutes 0      15                         100      140        190      215   230        260
        |------|--------------------------|--------|----------|--------|-----|----------|
coord   |shared| X, wiring, app types, docs        | merges   |        |     |
data    |all six generators ------|                |          |        |     | quiet:
S       |sparse tar ---------------------------------- review, fix     |     | compare-cli,
P       |packages ------------------------ review, fix        | suites,| thre-| noisy reruns
Z       |ZIP methods --------------------- review, fix        | Linux, | sholds
C       |Compact Pro --------------------- review, fix        | port-  | and
T       |winmail.dat -------- review, fix  |                  | able,  | gates
                                                              | bulk   |
```

1. **From the start, all at once.** S, P, Z, and C on Opus, T and the generators on Sonnet, each in its own copy of the committed tree. Only C (the escape scan) waits for a shared piece, and has its container to write meanwhile. I make the shared pieces in the first 15 minutes,
   with the cases C and Z both add to `Decompressor` and `ContainerFormats` already in place, so their merges don't collide; then X, the archive layer's wiring, and the app's types.
2. **Reviews overlap.** Each stream's reviewer (Opus, 20 minutes, read-only) starts when its code passes its tests, not when all are done. Merges go one at a time as fixes land.
3. **Correctness, 25 minutes, nothing timed**: suites three packages at a time, both portable builds, Linux two at a time, `Tools/bulk-tests`, Unwrap's tests.
4. **Thresholds and gates, 15 minutes.** Bytes and Disk change, so all 14 packages with thresholds are checked: 3 to 9 minutes each, about 45 one after another, so four at once. They're counts, not times. Any that fails is run again in the quiet part: today one row
   failed once and then passed three times.
5. **Quiet, 30 minutes, the only part that needs the machine to itself**: `compare-cli small`, the rows whose code changed (tar, xar, zip, 7z, deb), and step 4's reruns. The full 46-minute comparison waits for the release.

**About 4.5 hours, 6 if two streams need a second round.** S sets the length: 140 minutes, then review, fixes, and merging. More agents wouldn't shorten it. With at most three heavy agents at a time, the standing limit, it's about 45 minutes longer.
S and P alone, for a 1.4.1, are about 3.5 hours.

## Risks

| Risk | What happens then |
|---|---|
| No real `.cpt` files | C is checked only by our encoder and `unar`: good for the decoder, weak for the container. It ships last, or waits |
| hwzip can't write a method, or no tool reads it | Our own encoder in the test target, checked by `unzip` |
| `tnef` differs from Outlook's intent (names, code pages) | POI's samples and the specification decide, differences recorded |
| Holes slow ordinary large files | New calls, not branches in `piece`; the big-file thresholds say |
| One extraction a part costs too much with many small components | Set-up is a few milliseconds each; measured on a package of 100, and small parts then run side by side |

## What I need from you

1. **`brew install tnef`** (1.5.0): the one new tool in Homebrew the comparison needs. Already here: `gnu-tar`, `sevenzip`, `libarchive`, `unar`, `unzip`, `lhasa`, `cabextract`; `unrar` is in `TestData`. Optional: `brew install --cask rar`, to make our own self-extractors.
2. **Leave to build and run hwzip** from its pinned source: it makes every test archive for ZIP's old methods.
3. **Five build-heavy agents at once** instead of three: 28 of 32 cores, about 45 minutes sooner.
4. **Any Compact Pro archives you have** (`.cpt`), in `~/Scratch`.

## What the review changed

An independent reviewer (Opus, read-only, with probes) found 19 things. Those on holes, on inodes shared between components, and on Reduce were confirmed by separate probes before this was rewritten.

- **Holes**: the draft said APFS keeps them from 64 KB. It had read the size before the flush. Now punched, and measured after `fsync`.
- **Packages**: the draft put every component through the `.deb`'s walk, which would have linked files across components and dropped attributes. Now an extraction each.
- **Sparse files in the extraction sinks**: a leading hole would have dropped the file's data silently, a trailing one never finished it. Now an explicit open and finish.
- **Bulk tests**: a separate target alone still runs with `swift test`. Now declared only for bulk runs, and one target, not one a package.
- **The benchmark limit** couldn't name or refuse a benchmark as drafted. **Thresholds** in every client didn't fit the quiet time: counts moved out of it.
- Dropped: StuffIt's method 1, ELF and Mach-O parsing, shared sums for tar and LHA.
- Not taken: running P after S. With an extraction a part, they no longer change the same code.

## What was built

All six, the same day, each reviewed once by someone who hadn't written it. Numbers are in each package's `RESULTS.md`. **The timed
comparison with every other tool isn't run yet** (the user's choice, the same evening): `Unwrap/Scripts/compare-cli small` has its rows.

| | Checked against | Different from the plan |
|---|---|---|
| **S** | the original tree from seven archives in GNU's and pax's four forms, three of 9–10 GiB, 62 hostile maps; `tar` and `gtar` round trips | No `skip(to:)`: Disk takes the whole map, and one decoded chunk is one job. A bad map fails its entry, not the archive |
| **P** | `pkgutil --expand-full`, item by item, over Apple's and built packages | — |
| **X** | 7-Zip's own installer, `7zz`'s and `rar`'s modules for Windows, Linux, and the Mac | Any program, not only `.exe` names |
| **T** | Apache POI's messages, generated ones, `tnef` | Names from code pages Bytes has no table for are read on Darwin only |
| **C** | 185 archives of 1990 to 1996 and `unar`; 182 of 183 downloads read as published, the other is cut short | Samples were found, so nothing rests on generated archives alone |
| **Z** | 73 archives and their originals; hwzip on 1.7 million fuzzed streams | PKZIP 1.01's lengths are tried when a CRC fails |

**Found on the way, all in 1.4.0**: `extract --existing skip` failed on any existing file for the tar-like formats and Apple's, and on files over
about 1 MB for every format; folder attributes given by path (`ditto`'s cpio) failed the extraction; files with resource forks lost their dates; a selected hard link
to an unselected file got its ACL twice; a tar entry whose size is only in its pax records couldn't be read by location; some disk images were
taken for compressed files.

**Also done with it**: nothing of Unwrap's own touches the file system on the main actor any more (`Unwrap/DESIGN.md`), checked in debug builds
by Disk's `MainThreadCalls`; every benchmark stops at five seconds (`BytesBenchmarking`); and `Tools/bulk-tests` expands every archive that has
a reference tree, 174 of them, in release, side by side, in about a minute.
