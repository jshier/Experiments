# New formats: split sets, 7z's added codecs, Debian and RPM packages, cabinets, LHA (2026-12-22)

Items 2–6 of `Archive-Formats-2026-12-22.md`. The user is away: decisions are made here and recorded, not asked.

## Scope

| Stream | Items | Packages it edits |
|---|---|---|
| **A** split sets and 7z codecs | 2, 3 | Disk, Native7z, NativeZipArchive, NativeArchives (volume sets), BytesCompression (mapping) |
| **B** `.deb`, `.rpm`, plain `ar` | 4 | NativeAEA (the streaming layer tar and cpio live in) |
| **C** cabinets | 5 | BytesCompression (MSZIP, LZX, Quantum), a new `NativeCab` |
| **D** LHA | 6 | BytesCompression (the LH methods), a new `NativeLha` |

Out of scope: `.pkg`, `.msi`, `.chm`, WIM, images, LZ5, Lizard, writing any of these formats.

## Requirements every stream meets

1. **Performance gates**, as `AGENTS.md` and the other codecs have: zero mallocs and syscalls per decode after setup
   (thresholds at 0), mallocs per extraction flat in the entry count, no syscall a file doesn't need, output written
   once in large pieces through Disk; hot loops checked with `Tools/loops`/`Tools/calls` (`codegen-gates.tsv` rows for
   those that must be `vector128` or call-free), and a benchmark per decoder and per extraction (≤ 5 s each).
2. **Reuse first**: `Decompressor`/`ChunkedDecompressor`, `BitRegister`, `HuffmanTable.CanonicalCode`, `LZCopy`,
   `forEachClaimed`, `ChildTaskBody`, `AsyncSegmentBufferPool`, the byte budgets, `WriterLocal`, `Extraction.run`,
   `Planner`, `ExpectedWork`, `Timestamp`, `SystemResources`. A second copy of any is a defect.
3. **Swift only.** C is one-instruction wrappers and OS calls. No code ported from a GPL or LGPL source: work from
   specifications, permissively licensed code (named where followed), and black-box comparison with the tools.
4. **Portable builds** (`Portable`, no-C) build, pass, and are optimized after the main one is done.
5. **Linux** builds and passes (`Tools/linux swift PKG test`); no tuning there yet.
6. **Faster than every other tool** that reads the format, like for like (one thread against one, all against all):
   `7zz`, `unar`, `bsdtar` (Homebrew's libarchive), and `lha` (lhasa), `cabextract`, `gcab`, `dpkg-deb`, `rpm2cpio`.
7. **Same shapes**: decoders and extractors as `AGENTS.md`'s "Shared designs" has them; hostile sizes bounded where
   parsed; typed errors; credentials, cancellation, selection, `list`/`cat`/`test`, progress, and quarantine as the other
   formats do.
8. **Correct against the reference tools, item by item**, on real archives and on generated ones; truncated, trickled,
   and corrupted input tested; no sleeps in tests.
9. **When a piece would serve another format, it goes where both reach it**, and the plan says who else could use it.

## Working arrangement

- Each stream has one owner, who designs it, then builds it after the review. Each works in its own copy of the tree,
  `~/Scratch/formats.noindex/NAME/` (copy-on-write, no `.build`), so nobody's half-made change breaks another's build.
  Merging into the repository is the coordinator's, stream by stream, against the common base.
- `NativeArchives`' wiring (`ArchiveFormat`, `Archive.Reader`, adapters, errors), Unwrap's file types, and docs shared by all
  are the coordinator's after the merges, except A's volume sets.
- At most 8 build jobs and 8 test workers a stream; timings only when the coordinator says the machine is quiet.
  Counts (instructions, mallocs, syscalls) can be taken at any time.

## Designs and reviews

Each stream's design was attacked by its own reviewer (Opus) before anything was built. The full texts are in
`~/Scratch/new-formats-plans-2026-12-22.noindex/`. What the reviews changed:

| Stream | Changed by its review |
|---|---|
| A | One mechanism, pieces of mapped parts (contiguous mapping dropped: ZIP needs the parts' starts, and one path gets tested by every set). A lone `.zip` costs nothing new. Keys keep case. Quarantine from every part. Parts not held open. A numbered file that is itself an archive opens as one. Zstandard's window bounded by its charge |
| B | One extraction over both of a `.deb`'s tars with a path prefix, not two runs (progress, failures, `DEBIAN`'s own metadata, selection). Control before data. An `.rpm` is a ranged stream archive. Hard links held as indices (a small header could have held 4 GB). Header and payload digests only |
| C | A one-segment shared stream table over sorted file ranges (cabinets' files may leave gaps, overlap, and be out of order: the first design could deadlock); no Native7z adoption yet. LZX's byte swap from the bitstream's position, not per block. MSZIP's history in the decoder's window. Reserved bytes in checksums both ways |
| D | The payload pump with an async body. A code page 932 rule that leaves Western names alone. 0xFF split before decoding. Wider entries for lh7 and lhx. PMarc's methods, OS-9 permissions, and owner names dropped |

Shared by C and D, built once by D: `PairedCodeTable` (from `RARCodeTable`), `CodePage932`, `CodePage1252`.

## Status: done 2026-12-22

- [x] Designed, reviewed, built, reviewed again, merged: split sets and 7z codecs; `.deb`, `.rpm`, `ar`; cabinets; LHA
- [x] The review pass (below), and what it led to: read-ahead for archives not in the page cache, in every mapped reader
- [x] macOS, portable, no-C and Linux: every suite passes (NativeAEA skips 127 of 247 on Linux, for lack of `aa` and `aea`)
- [x] Every threshold and codegen gate holds, none raised; NativeArchives got the ones its records claimed
- [x] Unwrap: file types, Open panel, inspector, warnings; `unwrap`'s help; `compare-cli` with the new sets and `--cold`
- [x] Compared with 1.3.2 (no row slower) and every other tool (first but for one 3 MB cabinet): `Unwrap/COMPARISONS.md`
- [x] 1.4.0 (11) notarized and published, 2026-12-22 (GitHub release v1.4.0, casks a9f7e5d)
- [x] No other front end for `unwrap`: argument-parser stays, made faster (the user, 2026-12-22): the fork's `unwrap` branch
  (`NativeArchives/ARCHITECTURE.md`, "The argument-parser branch")

## The review pass (one round)

Two plans, reuse and speed (`~/Scratch/new-formats-plans-2026-12-22.noindex/REUSE.md`, `SPEED.md`), read against the merged tree.

**Built**: gzip padded with zeros (macOS's `tar cz > file` writes it; refused until now); RAR's damage through `problems`;
RAR and ZIP archives in Windows programs; StuffIt's errors with their file; `problems` in the inspector; an expansion whose
files are all whole but whose archive isn't publishes them and says so; one verification loop
(ZIP, LHA, StuffIt, XAR); ZIP names in code page 932; the drivers' small repeats in Disk; Brotli's loop on `BitRegister`;
LZX's early lookup, if it wins.

**Declined, with the reasons in the plans**: `PayloadPump` in ZIP, `SolidStreamTable` in RAR and 7z, `MappedParts` for RAR's
volumes, one window for every decoder, one contents reader; lh5's and Quantum's loops (tried, nothing gained).

**The user's decision: starting `unwrap`.** Every row another tool still wins is start-up: 22–23 M cycles for `unwrap list`
against `7zz`'s 13.7 M (about 2 ms). Foundation is about 4 M of it, argument-parser's imports and parse about 6 M, our own
imports 4 M, our own code 1.5 M; the trims within reach save 1 M. Winning those rows takes a front end without Foundation or
argument-parser for the common commands (two hours or more, two parsers to keep equal), against the argument-parser rule, or
the upstream argument-parser fixes. Not built.

**Later**: StuffIt X's streams on `SolidStreamTable` (bounded memory), 7z self-extractors, a classic StuffIt whose stated size
is short, a tar with headers after a zero block, lh1's tree update, the quarter system call a file from hand-offs.
