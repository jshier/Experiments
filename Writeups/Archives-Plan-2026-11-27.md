# One archive layer: nunarchive, nunzip, and the app on shared code, more formats, instant cancellation (plan, 2026-11-27)

The user's request, 2026-11-27:

1. nunzip stays a zip-only replacement for `unzip`, on a backend shared with the other formats.
2. `nunarchive` is one unarchiver for every format.
3. The app uses the same code.
4. The other disk and archive improvements: progress for nunzip, cancellation that's instant, more archive formats
   (the request was cut off at "more archive support in the"; read here as: in the unarchiver and the app).
5. The archive leftovers: `ENOSPC`, colliding names.
6. Then the macros.
7. HTTP and MQTT later, unless something there helps the archive work (nothing does: see the end).

Sources: `Bytes-Survey-2026-11-24.md` (ergonomics 1, 2, 7, 8; scenarios 1, 5, 6, 12; the macro ranking),
`Extraction-Volumes-Plan-2026-11-27.md` (what's left), `Open-Items-2026-11-25.md` (items 30, 31).

## Review (2026-11-27): all 26 findings accepted

A separate agent reviewed this plan with probes; I confirmed 1, 2, 4, and 15 myself (`ChunkSource` is
`OrderedBlockSource<AEAError>`; `ZipArchive` is a copyable `Sendable` struct over a shared `MappedFile`; `ditto -c`
gives `._two.txt` its file's inode 1 and link count 2; Archive Utility's `Info.plist`). Where a resolution changes a
section below, the section says so; the rest are recorded here.

| # | Finding | Resolution |
|---|---|---|
| 1 | No streaming source exists for a decompressor's output: `ChunkSource` hands out pool buffers writers retain; `ChunkedDecompressor` owns its two buffers; `ExtractionSink` needs every block full but the last; DEFLATE history collides with the walkers' carry region | **New step 3a**: a sequential stream source in BytesCompressionAsync that decodes straight into pool buffers, fills each, keeps history and header carry apart (room for both, an order of use), counts compressed bytes read (a stream's progress fraction), and checks cancellation. Sized and measured before tar is committed to NativeAEA |
| 2 | `ZipArchive.close()` would unmap memory copies still read | Step 3 reads every copy site first; then `~Copyable` with `consuming close()`, or a lease count on `MappedFile` that unmaps at the last release. Never an unmap under a live copy |
| 3 | A PID sweep can delete another Mac's live staging on a shared volume | Staging names carry a short hash of this Mac's hardware UUID, the PID, and the process's start time; the sweep takes only this Mac's names whose process is gone or whose start time differs, only on `MNT_LOCAL` volumes, only directories (`lstat`) |
| 4 | ditto's cpio gives `._NAME` its file's inode and link count, after the file: the walker would make it a hard link | AppleDouble merged for cpio as for ZIP; `._` entries kept out of hard-link grouping; `ditto -x` the reference for ditto-made cpio and cpgz (bsdcpio corrupts them) |
| 5 | tar's hard links name a path, Disk links by token; newc puts data on the last name | Disk gains a hard link to a planned path (targets limited to entries this extraction planned: a path index built only when the archive has links); the sink holds a newc link group's names until the data-bearing entry |
| 6 | macOS tar writes both `._` entries (before the item) and pax `LIBARCHIVE.xattr.*` (base64) / `SCHILY.xattr.*`; the AppleDouble reader can't live in `NativeArchives` | pax attributes become XAT blobs; which wins over `._` is measured against `tar -x` in step 1; the AppleDouble reader moves to Disk (shared by NativeZip and NativeAEA's walkers) |
| 7 | `CpioWalker` has `.xip` policy built in (compression over 16 KiB, no times on links and directories) | A policy parameter: `.xip` keeps its rules, standalone cpio gets times and no compression unless asked |
| 8 | ZIP has nothing to map a summary from | NativeZip returns Disk's report (`ZipExtractor.extract`, `ZipArchive.extract`) in step 3 |
| 9 | nunzip plans several archives into one writer pool with selection, `-f`/`-u`, `-j`, `-L`, per-archive passwords, `-p`/`-c`/`-z`/`-T`: not `Archive.extract` | nunzip keeps `ZipExtractor`; its shared backend is `ArchiveCommandLine` (progress, signals, prompts, notes), `ArchiveError`'s messages, and the summary. It still moves into `NativeArchives`' package with `nunarchive`. There's no nunzip test target today: step 4 adds one (output compared line by line with today's binary) |
| 10 | Ctrl-C at a prompt, a second Ctrl-C, waiting for removal before exit | Ctrl-C at a prompt restores the terminal and exits 130; a second one exits at once; the tools exit without waiting for removal (the renamed tree is swept or finished later) |
| 11 | `.fail` would fail zips the app expands today | `ArchiveExpansion` uses `.replace` (a staging directory's collisions are the archive's own); `-d` keeps `.fail`; settled after step 1's collision measurements |
| 12 | Background removal: path re-open race, task-local faults and audits, process-wide state, removals stranded at quit | The removal owns a duplicate descriptor of the renamed directory (opened `O_NOFOLLOW`); it runs in an unstructured task (task-locals inherited, so faults and audits see it); `discard()` returns a removal handle, no global; the app journals pending removals in Application Support and finishes them at its next launch |
| 13 | Order and app pieces: step 5 tested formats step 6 builds; no document types; `foo.tar.gz` named `foo.tar` | The app's new-format work (document types, `UTImportedTypeDeclarations` for types the system lacks, the open panel, tests) moves into step 6; compound extensions (`.tar.gz`, `.tgz`, `.cpgz`, …) named as Archive Utility names them |
| 14 | An early capacity check on logical bytes refuses extractions that fit (LZVN forks, odc's repeated data) | No early refusal unless Archive Utility makes one (measured in step 1), and then only on bytes certain to be written; otherwise a fast `ENOSPC` and discard |
| 15 | The format set: Archive Utility claims `.Z`, MacBinary, BinHex, uuencode, AppleSingle, 7z, USDZ, not zst/lzma/lzfse/lz4/rar; `xar!` isn't only `.xip` | `.Z` in (an LZW decoder in BytesCompression). 7z: **the user's decision** (below). MacBinary, BinHex, uuencode, AppleSingle: small, offered as a later step. USDZ: a zip (works once its type is declared). Plain XAR and `.pkg` detected as XAR and refused with a message, not read as `.xip`. zst, lzma, lzfse, lz4 are extras beyond Archive Utility |
| 16 | Cancel-at-call-N sweeps need `SyscallFaults` outside Disk | Public in debug builds (it's compiled only there), so NativeZip's, NativeAEA's, and `NativeArchives`' tests sweep too |
| 17 | No capability bit for normalization; every APFS volume treats NFC and NFD as one name | `Destination` learns it from the file system type (APFS, HFS+: folded; exFAT, FAT: measured); NativeZip's claims fold NFC/NFD where the volume does |
| 18 | Long archive names already overflow `NAME_MAX` in staging names | The name part truncated at a character boundary |
| 19 | Single files through `OutputFile` skip quarantine, progress, `decmpfs` | A single compressed file is a one-entry stream through step 3a's source and `ExtractionSink`; a gzip `FNAME`, if used, sanitized as an entry path |
| 20 | Long decoding calls are `decompressAll` per block (a `.xip`'s 16 MiB xz blocks); which volume the 100 ms is for | Cancellation checked inside block decoding; the 100 ms target is for the internal SSD, measured separately on a USB volume (one 8 MiB write there can take longer) |
| 21 | tar and cpio errors would read as `AEAError` | Their own cases in `ArchiveError` (and in NativeAEA's errors where the walkers throw) |
| 22 | `.lz4` only in Apple's frame | The standard LZ4 frame added to BytesCompression (blocks it already decodes, plus the frame and xxHash32), so `lz4`-made files open |
| 23 | Macro rework: tar and newc headers hand-written in step 6, redone in step 8 | Accepted: written as plain fixed-layout records so step 8's migration is mechanical; item 30's rows widened to every macro-using record |
| 24 | CLI naming: `--expand` and the default disagree; `-o` | Expanding beside is the default; no `--expand`. `-o` stays `.aea`'s output (nunarchive isn't unzip-compatible; nunzip is) |
| 25 | `init(url:)`'s ripples | `ZipArchive.url`, `ZipExtractionFailure.archive`, and nunzip's index move to `FilePath` with it |
| 26 | tar details | pax `g` headers honored, base-256 numbers read, absolute paths and `..` handled as bsdtar handles them (stripped or skipped, with a warning), measured in step 1 |

## Step 1's measurements (M1 Max, internal SSD)

**Cancellation** (a driver in `~/Scratch/archives-measure.noindex/cancel`: extract into a staging directory, cancel
after a delay, time the return and the discard; release build):

| Archive | Cancelled at | Returned in | `discard()` took |
|---|---|---|---|
| Xcode 27.3 beta 2 `.xip` | 4 s: 41,227 entries, 1.2 GB | 82.7 ms | 5,042 ms |
| the same | 9 s: 71,232 entries, 3.9 GB | 87.4 ms | 7,280 ms |
| Xcode 27.3 beta 2 `.aea` | 4 s: 53,326 entries, 1.7 GB | 81.5 ms | 4,743 ms |
| the same | 0.3 s: 139 entries | 53.1 ms | 16.0 ms |
| 1 GB entry, deflate (zip) | 0.7 s: 971 MB | 26.2 ms | 4.5 ms |
| 1 GB entry, LZMA (zip) | 0.7 s: 70 MB | 6.2 ms | 0.2 ms |

**Today's formats against every tool** (`hyperfine`, 3 runs after a warm-up, mean wall time, output on the same SSD;
corpora in `~/Scratch/archives-measure.noindex/corpora`: A, the SDK's `usr` (19,734 items, 266 MB); B, six large files
(text and random, 470 MB); C, one 1 GB file, half text, half random; zip by Info-ZIP at `-6` with links, `.aar` by
`aa archive`). 7-Zip got `-snld` (it refuses links leading out of the destination otherwise, and exits 2):

| zip | A | B | C |
|---|---:|---:|---:|
| **nunzip** | **1.023 s** | **213 ms** | **779 ms** |
| `ditto -x -k` | 4.695 s | 370 ms | 1,111 ms |
| `tar` (macOS, bsdtar 3.7) | 2.436 s | 504 ms | 1,397 ms |
| `bsdtar` (Homebrew) | 2.538 s | 407 ms | 1,213 ms |
| `unar` | 3.013 s | 453 ms | 1,411 ms |
| `7zz` | 2.858 s | 845 ms | 2,583 ms |
| `ouch` | 3.169 s | 669 ms | 1,884 ms |
| `unzip` (macOS) | 3.951 s | 2,231 ms | 7,058 ms |
| `unzip` 6.0 (Homebrew) | 3.646 s | 1,989 ms | 6,263 ms |

| `.aar` | A | B | C |
|---|---:|---:|---:|
| **nunarchiver** | **1.550 s** | **84 ms** | **488 ms** (±67) |
| `aa extract` | 1.950 s | 179 ms | 519 ms |

The narrowest lead is C as `.aar` (6%, within nunarchiver's spread): one large file is one writer; a finding for
the performance pass, not a gate (it's ahead).

Stopping is already within the 100 ms target everywhere; **the removal is the whole delay** (5–7 s on the SSD, more
on a USB volume). Step 2's background discard is the fix; review 20's checks inside block decoding only if a later
measurement (USB, or a format added in step 6) misses the target.

## Progress

**Step 2 (Disk), done.** Staging names with this Mac, the process ID, and its start time (`Staging.swift`);
`discard()` renames aside and returns a `Removal` (the tree removed on a background queue); `sweepAbandoned(in:)`;
`ExtractionProgress.Stage`, `readings(every:)`, `Rate`; `DiskError.isVolumeFull`; `SyscallFaults` public in debug with
`cancelAtCall`. Tests: the instant discard, long names, the sweep, stages and readings, a full 16 MB APFS image, a
cancel at every call (every 10th in the fast set). Its review (12 findings, all accepted):

| # | Finding | Resolution |
|---|---|---|
| 1 | Quitting the app leaves a hidden tree; nothing sweeps | The expander sweeps the folder before staging and keeps every `Removal`; quitting waits for them |
| 2 | `proc_pidinfo` fails for another user's process (read as gone) | `sysctl(KERN_PROC_PID)`, any user's, microseconds; only a confirmed-missing process is gone (`ProcessState`) |
| 3 | The removal looked the name up again later | It holds the directory's own descriptor, empties that, and removes the name only if it's still that inode (test: a directory swapped in survives; broken once, failed) |
| 4 | Two waiters on a `Removal` trapped | Any number of waiters |
| 5 | A `done` reading could carry stale counts | The stage loaded first (acquiring), set releasing |
| 6 | `parse` gave up on a name holding `.partial-` | The rightmost marker of either kind |
| 7 | HFS+ counts UTF-16 units after decomposition | `NAME` capped at 126 bytes |
| 8 | Truncation dropped a whole character | Only one cut short is dropped |
| 9 | A retry after `ENOSPC` failed again | The app waits for the removal on a full volume |
| 10 | Readings never end unless someone sets `done` | Documented: the driver sets it (Disk can't know more archives follow) |
| 11 | Test gaps | The discard inside the faults; the cancel registered before the task; the exFAT test sees `.discarded-` names |
| 12 | Uncommented `unsafe`, stale docs | Fixed |

Also found while testing: Xcode again left a stale Disk module (`build.sh` now detects and rebuilds), and the app's
ZIP password retry missed wrong passwords that pass ZipCrypto's one-byte check (1 in 256: they fail decoding or the
CRC; now asked again, with a deterministic test).

**Step 3 (the formats' packages), in progress.** NativeZip: `ZipArchive(path:)` and `path` (with `init(url:)` kept
for Foundation's callers); the mapping still unmapped with the last copy (review 2: no `close()`, which a job's copy
would outlive); `ZipExtractionOptions` and `OverwritePolicy` `Sendable`, the closures in `ZipExtractionObserver`;
`ZipExtractionSummary` (failures and Disk's report) from every extract. Cancellation inside block decoding: not
needed (step 1: every format stops in under 100 ms). The AppleDouble reader moved to Disk (public).

**Step 3a, the stream source: done.** `StreamBlockSource` (BytesCompressionAsync): one compressed stream decoded on
one task with a `ChunkedDecompressor` (its own buffers hold DEFLATE's window, apart from the pool's carry region),
copied into pool buffers filled to the block size (only the last short), published in order through a bounded queue;
`consumedInput` for a stream's progress fraction; `BlockKind.stream` and NativeAEA's `streamDecompressionFailed`.
Tests: gzip (one member and two), Zstandard, bzip2 at four block sizes over 3 MB (several decoder chunks), an empty
stream, a corrupt stream, a failing read, a cut stream, cancellation; every buffer back. Broken once (publishing at
each chunk's end): failed. The copy's cost is measured with tar against bsdtar (step 6). newc, AppleDouble merging
in the walkers, and Disk's hard link to a planned path move to step 6, with the formats that need them.

**Step 4 (`NativeArchives`), done and reviewed.** The package: `ArchiveFormat` (from NativeAEA's
`ArchiveKind`), `Archive`, `ArchiveOptions`/`ArchiveSummary`/`ArchiveFailure`, `ArchiveError`, the credentials (from
the app), `ArchiveExpansion` (from the app's `Expander`, with a registry of pending removals); `ArchiveCommandLine`
(`Console`, `Interrupts`, `ProgressLine` with `around`/`end` so the line ends before any message, `ShortfallNotes`);
`nunzip` moved (`--progress`, Ctrl-C) and `nunarchive` (rewritten from `nunarchiver`). Checked:

- nunzip's output against NativeZipArchive's last binary on all 31 nativezip-formats archives (`-l`, `-v`, `-t`,
  extraction: output, exit codes, trees) and 13 more cases (`-n`, `-o`, prompts without a terminal, wildcards,
  patterns, `-p`, `-z`, no password, a missing archive): identical.
- Ctrl-C: nunzip exits 130 in 10 ms (1 GB LZMA entry, the partial file removed); nunarchive in 33 ms expanding
  corpus C's `.aar` (the tree set aside as `.C.discarded-…`, swept by the next run in that folder).
- Found and fixed while sanity-running: expanding a relative path failed (`Open : …`: `removingLastComponent` of a
  bare name is empty; `ArchiveExpansion` makes it absolute and Disk's `staging(for:)` takes `.`); the progress line
  drew `? 0 of 0` before the totals and wasn't ended before an error; `--info` on a signed `.aea` said "needs a
  signingPublicKey" (now a sentence naming `--sign-pub`); tuning options' help repeated their defaults.
- Tests: `ArchiveTests` (extract, list, verify for zip and aar; the default `.fail` then `.replace`; an encrypted
  ZIP's prompts; expansion beside the archive and `NAME 2`; a damaged archive leaving nothing visible; folder names).

Its review (18 findings; each bug reproduced by a probe in `~/Scratch/review-step4.noindex`, each fix checked by the
same probe):

| # | Finding | Resolution |
|---|---|---|
| 1 | A damaged encrypted ZIP with the right password said "the password is incorrect", and a terminal asked forever | Asked again only for a traditionally encrypted entry when at most one file's check byte vouches for the password (two passing: 1 in 65,536 for a wrong one, so damage, reported as such); prompts stop after three, as Info-ZIP's. Test, broken once: failed |
| 2 | Expanding ignored `--password-file`, `--key-file`, `--sign-pub`, `--recipient-priv`, `--untrusted-chain`, the WKMS keys, a `.xip`'s `--no-verify`; `--password-file` failed for ZIP | One path for every mode: the files read into the credentials; the archive opened as `-d` opens it, then `ArchiveExpansion.expand(_ opened:)` (package) |
| 3 | `--no-quarantine` did nothing when expanding | `expand(…, copiesQuarantine:)`; test |
| 4 | A failed or interrupted expansion left its tree hidden beside the archive (the process exited before the background removal) | nunarchive waits for removals before exiting, saying so after a Ctrl-C; a second Ctrl-C still exits at once. This reverses review 10's "tools don't wait": gigabytes left behind for a `.xip` outweigh the wait, which the second Ctrl-C skips |
| 5 | nunzip's progress line drew over its password and overwrite prompts and over messages | Drawing pauses during a prompt (`ProgressLine.suspended`), and `Console`'s output erases a showing line first; checked on a pseudo-terminal |
| 6 | Usage errors exit 64 (ArgumentParser's), not 2 as the help said | The help says 64 |
| 7 | `-o` with a huge range trapped | Validated |
| 8 | Conflicting options accepted silently | Refused: `-d` with `-l`/`-t`/`--info`/`-o`, ranges without `-o`, `--overwrite` without `-d` or `-o`, `--no-quarantine` without extracting |
| 9 | An archive's own duplicate names fail under `.fail` after everything else is extracted | Step 7 (colliding names), with the reference tools measured first (done 2026-11-28: `ExtractionSettings.duplicates`) |
| 10 | `stopsOnFirstFailure` documented but unused | The docs say every format stops at its first failure |
| 11 | Ctrl-C during `-t` listed unchecked entries as failures | Not listed (nunarchive), no report (nunzip) |
| 12 | nunzip printed "Cancelled." twice | Once |
| 13 | Two quick signals counted as one | The signal source's `data` counted |
| 14 | Ctrl-C at an nunzip prompt ends the process at once | As before the move (Info-ZIP's too): kept |
| 15 | Messages: a malformed key "incorrect", options' errors as "can't be read", the archive's name twice, a ZIP's full volume not "the volume is full" | `ArchiveError.option`, the name once, "the volume is full" for every package |
| 16 | Relative paths not normalized | `lexicallyNormalized()` |
| 17 | Access: `ArchiveCommandLine` a product; `Archive` and friends public with only package users | `package`, no product; the app's surface (expansion, errors, credentials, options, summary) stays public |
| 18 | The rate's window comment; a directory flagged encrypted checked for a password | The password checked against a file only |

Found while fixing: Swift 6.4.4 crashed (LLVM's verifier: "Instruction does not dominate all uses") on
`try String(hexadecimal: f().span.bytes)` (a temporary array's span, `f` throwing) in a typed-throws function: binding the array first avoids it (LESSONS.md).

**Step 5 (the app on `NativeArchives`), done.** `OpenedArchive.swift` and `Adapters/` removed;
`LiveArchiveExpander` calls `ArchiveExpansion.expand`; the credentials are NativeArchives'; `Throughput` keeps only
its label (the arithmetic is Disk's `ExtractionProgress.Rate`, its tests moved to Disk's `RateTests`); a row is
"finishing" from Disk's stage too (`ExpansionProgress.isPastEntries`); `SweepJournal` writes the folders being
expanded in to Application Support before anything is made there, prunes them when no removal is pending, and a
launch sweeps the ones an earlier process left (tests: kept while running, pruned after, read back, an unreadable
journal; broken once, failed). 37 tests pass, no warnings.

**Step 6, single compressed files: `.gz`, `.bz2`, `.xz`, `.zst`, `.lzma` done; `.Z`, `.lzfse`, `.lz4` to come.**
NativeAEA's `CompressedFile` (on `StreamBlockSource` and Disk's new `Planner.beginStreamedFile`, a file whose size is
known at its last piece); `ArchiveFormat.compressedFile` (magic, then extension); `Archive.decompressedName(for:)`
(`notes.txt.gz` → `notes.txt`, `site.tgz` → `site.tar`, `data` → `data.out`); `nunarchive` and the app (document
types: the system's gzip, bzip2, xz; Zstandard and LZMA imported). Tests: every format at 0, 1,000, 1 MiB, and 3 MiB
+ 17 bytes, gzip members, damaged and cut streams (no file left), files that aren't one; Disk's streamed file at 1,
3, 47 pieces and cut off (broken once each: failed); expansion and `NAME 2.txt`; the app's expander. Timings in
NativeAEA/RESULTS.md: ahead of every system tool on every format (1.4–3.6x); behind Homebrew's `xz` only (it decodes
a multi-block file's blocks in parallel): parallel xz blocks and bzip2 blocks are the findings for the performance
pass. Mallocs per extraction flat from 8 to 32 MiB (thresholds). Archive Utility's naming and times for single files
are still to be measured against it.

**Step 6, the rest: done.** Every format in Swift on Bytes' and BytesCompression's tools:
- **More single files**: `.Z` (LZW), `.lz4` (LZ4 frames, XXH32), Apple's framed LZ4 and LZFSE streaming
  (BytesCompression, `StreamedFormatsBenchmarks`, five malloc thresholds).
- **Parallel decoding of multi-unit streams** (`ParallelStreamSource`, BytesCompressionAsync): xz blocks from the
  index, Zstandard frames by their headers, bzip2 blocks by a scan for the magic at every bit, each decoded whole into
  a slot and handed out in order; the in-order decoder for anything irregular. Every single file and compressed tar or
  cpio goes through it.
- **tar and cpio** (NativeAEA `TarWalker`, a rewritten `CpioWalker`, `StreamArchive`): ustar, pax (SCHILY and LIBARCHIVE
  xattrs, creation times), GNU long names; odc, newc, crc; AppleDouble `._` entries merged or attached by path (Disk's
  `addAttachments(toPath:)`), hard links (Disk's `hardLink(_:toPath:)`). Plain or compressed in any streaming format.
  Matched `bsdtar`, `bsdcpio`, and `ditto` with `diff -r` on corpus A. No mallocs per entry (tar 308/316, cpio 302/308
  per extraction from 1,000 to 4,000 files).
- **The Mac encodings** (NativeMacEncodings): MacBinary I–III, BinHex 4.0, uuencode, AppleSingle/AppleDouble, forks and
  Finder info through Disk.
- **7z** (Native7z): every coder 7-Zip writes (LZMA, LZMA2, PPMd, BCJ, BCJ2, ARM/ARM64, Delta, Deflate, BZip2, copy),
  AES-256 with encrypted headers, folders in parallel through Disk.
- **The layer**: `ArchiveFormat` and `Archive` open all of them; `nunarchive` lists, tests, extracts; the app has
  document types for each (imported: Zstandard, LZMA, LZ4, LZFSE, 7z where the system lacks them); 39 app tests pass.
- **Disk: one file's writes in order.** A large plain file's pieces were written in any order by every writer; APFS
  serializes one file's writes and racing for them cost 40% (Disk/RESULTS.md, 2026-11-27, later). Pieces now take
  turns: a pzstd-made `.zst` went from 275 ± 40 ms to 197 ± 7.5 (`pzstd` 242), a 1 GB file from a tar from 266 ± 69 to
  162.

**Step 6's review (2026-11-27): 29 findings, 25 fixed.** Three read-only reviewers with probes (in
`~/Scratch/step6-review-{archives,7z-mac,codecs}.noindex`); every fix has a test that failed with the fix broken.

| Area | Fixed | Left, and why |
|---|---|---|
| tar, cpio, Disk (13) | Traps on 19-digit pax numbers and sizes near `Int.max`; a petabyte reserved when listing; the archive's own quarantine replacing the extraction's (`.aar` too: Disk's); attributes after a read-only file (`ditto -c`); tars without end blocks; GNU's pre-1970 times; chained hard links racing; `._.`; `._NAME` without AppleDouble's magic dropped; a tar whose first name spells a magic; gzipped text read as cpio; v7 directories; empty attribute names; a link to itself; tar links listed as files | A path named twice links its last state; a hard link to a symbolic link; gzip's trailing garbage is an error; cpio `crc` sums unchecked (LESSONS.md, "tar and cpio") |
| 7z, Mac encodings (9) | Traps on a coder with no inputs and an LZMA2 dictionary byte past 40; 2 GB reserved for a claimed link; unsupported methods and damage after a proven password reported as a wrong password; `./a` racing `a`; MacBinary's fork limit; unnamed entries skipped silently | Links pointing outside are made as stored, as for every format (nothing is written through one: tested) |
| BytesCompression (7) | Parallel zstd ignoring the frame's window; an LZ4 `-BD` frame reaching into the previous one; a caller keeping more history stalling; a new decoder per inline zstd frame; bzip2's waste undercounted; the zstd size hint dropped in parallel | xz slots sized from the index's claims (counted in the budget, uninitialized memory) |

**Step 6's timings (M1 Max, idle: Spotlight quiet first; after the review's fixes).** `hyperfine` means of 2–3 runs
(± σ where it's over 5%), warm cache, every output into a fresh directory on the same SSD
(`~/Scratch/archives-measure.noindex/time-all.sh`, results in `results/step6-*.md`). Corpora: A (many files, a few
GB), B (100 MB of text), C (1 GB, half text, half random). **Every format beats every system tool and every Homebrew
tool, on every row.**

| Single files | nunarchive | Others |
|---|---:|---|
| `big.bin.xz` (`xz -T0`, multi-block) | **277 ms** | `xz -dc` 963, `compression_tool` 2,386 |
| `text.txt.xz` | **63** | `xz -dc` 121 |
| `big.bin.bz2` (`bzip2 -9`) | **1.95 s** | `pbzip2 -dc` 29.4, `bzip2 -dc` 30.8 |
| `big.bin.pbzip2.bz2` | **2.67 s** | `pbzip2 -dc` 3.70 |
| `big.bin.pzstd.zst` (pzstd's frames) | **189 ms** | `pzstd -dc` 242, `zstd -dc` 798 |
| `big.bin.gz` | **762** | `libdeflate-gunzip` 871, `gzip -dc` 1,144 |

| 7z (`7zz x`) | nunarchive | `7zz` |
|---|---:|---:|
| A solid / non-solid | **1.05 s** / **1.22 s** | 2.22 / 3.96 |
| B solid / non-solid | **94 ms** ± 14% / **75** | 153 / 277 |
| C solid / non-solid | **256** / **263** | 368 / 366 |

| tar | nunarchive | `/usr/bin/tar` | `gtar` | Homebrew's `bsdtar` |
|---|---:|---:|---:|---:|
| A `.tar` / `.gz` / `.xz` / `.zst` / `.bz2` | **0.99 / 0.94 / 1.05 / 0.94 / 1.22 s** | 9.9 / 10.1 / 11.5 / 10.2 / 14.2 | 3.2 / 3.3 / 3.2 / 3.7 / 6.0 | 5.0 / 5.3 / 6.6 / 5.5 / 9.0 |
| B `.tar` / `.gz` / `.xz` / `.zst` / `.bz2` | **57 / 249 / 124 / 249 / 624 ms** | 231 / 379 / 848 / 342 / 9,466 | 228 / 423 / 313 / 360 / 9,401 | 86 / 354 / 879 / 298 / 9,403 |
| C `.tar` / `.gz` / `.xz` / `.zst` / `.bz2` | **174 / 764 / 267 / 768 ms / 2.02 s** | 728 / 1,153 / 2,480 / 1,056 / 29,752 | 706 / 1,262 / 887 / 1,097 / 30,113 | 249 / 1,085 / 2,613 / 913 / 29,741 |

| cpio | nunarchive | `cpio -i` | `ditto -x` (`.cpgz`) |
|---|---:|---:|---:|
| A `.cpio` / `.cpgz` | **1.01 s** / **1.02 s** | 1.85 | 11.6 |
| B `.cpio` / `.cpgz` | **56 ms** / **252** | 96 | 320 |
| C `.cpio` / `.cpgz` | **159** / **764** | 289 | 985 |

- Since the run before the review: multi-block `.xz` 400 → 277 ms and the pzstd-made `.zst` 247 ± 43 → 189 ± 3.5 (it
  had tied `pzstd`): Disk writing one file's pieces in order. Plain tars' large files gained the same (C `.tar` 204 ±
  66 → 174 ± 10).
- The closest rows: B and C `.tar.zst` against `bsdtar` (1.2x), C `.tar.gz` and `.cpgz` (1.3–1.4x, deflate on one
  core: a gzip stream has no independent units), `libdeflate-gunzip` on one gzip file (1.14x).
- Mallocs per extraction are flat in size (`CompressedFile-*`, `StreamArchive-*`, 7z's and the parallel sources'
  thresholds): the bz2 and xz single-file thresholds were re-taken for the parallel source (278 and 137, from 129 and
  130: each decoder's state, made once).

## Where things are now

- **Formats meet only in the app.** `Nunarchiver/Nunarchiver/OpenedArchive.swift` and `Adapters/` (about 230 lines):
  `ArchiveKind` (NativeAEA) detects, the adapters map credentials and errors, three identical NativeAEA `extract` arms
  discard their `AEAStatistics`, the ZIP arm returns nothing. `Expander.expand` (`LiveArchiveExpander.swift`) stages,
  extracts, publishes unwrapped, discards. `ArchiveCredentials`, `CredentialRequest`, `ExpansionError` and its messages
  are the app's.
- **Two CLIs, two shapes.** `nunarchiver` (NativeAEA, 339 lines) refuses ZIP and writes its three formats' commands
  three times; `nunzip` (NativeZipArchive, 696 lines) is Info-ZIP's interface over `ZipExtractor`, with no progress.
  Neither handles `SIGINT`: Ctrl-C kills the process mid-file.
- **Two option and result shapes.** `ZipArchive(url:)`, `ZipExtractionOptions` (not `Sendable`: `onEvent` and
  `OverwritePolicy.ask` closures), `ZipExtractor.extract` → `[ZipExtractionFailure]`; NativeAEA's `FilePath`,
  `AEAExtractionOptions` (`Sendable`, Disk's settings inside), → `AEAStatistics` (repeats about a dozen of Disk's report
  fields). Existing items: ZIP replaces, NativeAEA fails.
- **Streaming archives already have a pipeline**: NativeAEA's `ChunkSource` (decoded blocks from a pool, decoders in
  parallel) feeds a walker (`ArchiveWalker` for Apple Archive, `CpioWalker` for a `.xip`'s odc cpio) into an
  `ArchiveSink` that plans entries into Disk, file contents never copied. tar and standalone cpio fit it.
- **Cancellation** (survey ergonomics 7): the row says "Stopping…" until the staging directory is removed,
  synchronously (`Destination.discard()` → `TreeRemoval`), about 12 s for Xcode. How long the extraction itself takes
  to stop after a cancel isn't measured.
- **Progress**: `ExtractionProgress` (Disk) has counters and totals; the phase ("Finishing") and the rate
  (`Throughput`) are the app's own guesses from them.
- **Formats**: zip, `.aea`, `.aar`/`.yaa`, `.xip`. No single compressed files, tar, or standalone cpio, though
  BytesCompression decodes gzip, bzip2, xz, Zstandard, LZMA, LZFSE, and LZ4 (Apple's frames), with detection
  (`DecompressionFormat(detecting:)`) and a chunked decoder (`ChunkedDecompressor`).

## The shape

A new package, **`NativeArchives`** (beside the others; the app and both CLIs depend on it):

| Target | Holds |
|---|---|
| `NativeArchives` (library) | `ArchiveFormat` (detection, moved from NativeAEA's `ArchiveKind` and extended), `ArchiveCredentials`/`CredentialRequest` (moved from the app), `Archive` (open, list, verify, extract, close for every format), `ArchiveOptions`, `ArchiveSummary`, `ArchiveError` (composed, with the app's sentence messages), `ArchiveExpansion` (Archive Utility's stage → extract → publish unwrapped → discard, moved from the app), single compressed files |
| `ArchiveCommandLine` (library, for the two tools) | progress line, shortfall notes, failures' messages and exit statuses, `SIGINT`/`SIGTERM` → task cancellation, password prompt |
| `nunarchive` (executable) | every format; replaces NativeAEA's `nunarchiver` (removed: no alias) |
| `nunzip` (executable, moved from NativeZipArchive) | Info-ZIP's interface and exit statuses, unchanged; ZIP only; on `NativeArchives` and `ArchiveCommandLine` |

nunzip has to move: a package can't depend on `NativeArchives` while `NativeArchives` depends on its `NativeZip`.
NativeZipArchive keeps the `NativeZip` library and its benchmarks; NativeAEA keeps its library and benchmarks.

### `Archive`

```swift
let archive = try Archive.open(path, credentials: credentials)   // throws(ArchiveError): .credential(request) before anything is made
defer { archive.close() }
archive.format                    // .zip, .appleEncryptedArchive, .appleArchive, .xip, .cpio(compression), .tar(compression), .compressedFile(DecompressionFormat)
archive.expectedTotals            // (entries, bytes)? from the central directory / root header / xip metadata; nil for a stream
let summary = try await archive.extract(into: destination, options: options)   // ArchiveSummary
try await archive.list { entry in … }   // ArchiveEntry: path, kind, size, mode, time, link target
try await archive.verify()
```

- A closed enum of the formats' readers inside (as the app's `OpenedArchive` is), not a protocol: a fixed set, one
  `switch`, `Sendable`, no existentials.
- **`ArchiveOptions: Sendable`**: `disk: ExtractionSettings` (writers, width, `progress`, `stopsOnFirstFailure`),
  `existingItems: ExistingItemPolicy` (one policy, Disk's; default `.fail`, as `aa extract`; nunzip maps `-o`/`-n`/ask),
  `quarantine` (`.copyFromArchive` default, `.none`, a value), `diskCompression`, `restoresOwnership`,
  `keepsSpecialBits`, and `archiveUtility: Bool` (the app's choices today: the root entry's metadata on the folder,
  `.xip` directory times, links' times, decomposed names, AppleDouble merged). ZIP-only choices (`junkPaths`,
  `lowercaseNames`, `update`, `restoresTimestamps`) in a nested `zip` group the other formats ignore.
- **ZIP's closures leave the options**: `OverwritePolicy.ask` and `onEvent` become an `ArchiveObserver` passed to
  `extract` beside the options (a non-`Sendable` value used only during planning, on the caller's task: what nunzip's
  prompts and listing need). `ZipExtractionOptions` becomes `Sendable`.
- **`ArchiveSummary`**: entries, files, directories, links, bytes, `shortfalls` (`VolumeShortfalls`), `failures`
  (`[ArchiveFailure]`: path, error), seconds, the format's extras (NativeAEA's decode timings). `AEAStatistics` and
  `[ZipExtractionFailure]` stay as the packages' own results; `NativeArchives` maps them.
- **`ZipArchive(path: FilePath)`** replaces `init(url:)`, and **`ZipArchive.close()`** releases the mapping (or the
  private copy exFAT gets) at the end of its use, as every other owner here does; `deinit` audits.
- **`ArchiveError`**: `.credential(CredentialRequest)`, `.unrecognizedFormat`, `.unsupported(String)`, `.zip(ZipError)`,
  `.appleArchive(AEAError)`, `.decompression(BytesError)`, `.disk(DiskError)`, `.cancelled`; `isCancellation`;
  `message` (the app's sentence form, moved).

### `ArchiveExpansion`

What `Expander.expand` does today, for the app and `nunarchive --expand`: detect, open (credentials asked first),
stage beside the archive with its quarantine (none for `.xip`), extract, publish unwrapped (`NAME 2` when taken), return
`(url, summary)`; on failure or cancellation, discard. The app keeps its UI, TCA features, logging, and the warning
alert; `OpenedArchive.swift`, `Adapters/`, and `Expander` go.

### The tools

- **`nunarchive ARCHIVE…`**: `-d DIR` extracts into `DIR` (as `aa extract -d`); without `-d`, expands beside each
  archive as the app does (Archive Utility's rules, the same `ArchiveExpansion`). `-l` lists, `-t` verifies, `--info`,
  `--progress`, `-v` statistics, `--overwrite`, `--no-quarantine`, credentials (`--password`/`--password-file`, `--key`/
  `--key-file`, `--recipient-priv`, `--sign-pub`, `--untrusted-chain`; asked for on a terminal when missing), the decode
  and writer knobs, `--disk-compression`, and the `.aea`-only `-o`/`--range-*`/`--fcs-key`/`--fetch-key` from
  `nunarchiver`. Exit 0 success, 1 failures, 2 usage, 130 interrupted.
- **nunzip**: every option and message as now; `--progress` added (the shared line); `SIGINT` cancels (the file being
  written is removed, as a failed one is; what's done stays, as Info-ZIP leaves it), exit 130. Listing and testing go
  through `Archive`'s list and verify where they match Info-ZIP's output today, ZIP-specific code where they don't.

## Disk and the formats underneath

### Cancellation that's instant

Measured first, on the M1 Max: from `Task.cancel()` to `extract` returning, and to the staging directory gone, for
Xcode's `.xip` and `.aea`, a large zip (deflate and LZMA entries), a 1 GB single entry, and (once they exist) a large
`.tar.gz` and `.gz`. Instrumented with a test hook, not a guess. **Target: under 100 ms to return, removal not
waited for.**

1. **Stop fast.** Check cancellation where work is long: decoders between output chunks (LZMA/xz and bzip2 decode a
   whole entry or block per call today), the parallel block decoder's queue, the planner waiting for queue room, a
   large file's pieces, the single-file decoder loop. Each check measured (none in an inner loop).
2. **Discard without waiting.** `Destination.discard()` renames the staging directory to `.NAME.discarded-PID-XXXXXX`
   in its parent (exclusive: `renameExclusively`), closes, and hands the tree to a removal queue (one utility-QoS
   thread, `TreeRemoval` as now); the caller returns. `Destination.pendingRemovals()` (an `async` wait) for tests and the
   CLIs' exit; the app on quit gives it a moment, then leaves the rest.
3. **Sweep what's left.** Staging names carry the process ID (`.NAME.partial-PID-XXXXXX`); before staging in a
   directory, `Destination.sweepAbandoned(in:)` removes `.*.partial-*`/`.*.discarded-*` whose process is gone
   (`kill(pid, 0)` → `ESRCH`) and that this user owns. The app and `nunarchive --expand` call it.
4. **The app**: a cancelled row ends when the extraction returns ("Stopping…" for the stop only).
5. **Tests**: a cancel at every Nth system call (`SyscallFaults` gains "cancel the task at call N"; survey scenario 6):
   `.cancelled`, nothing visible left after `pendingRemovals`, lifetimes clean. Every 10th call fast, every call bulk.
   Latency rows as tests with a time limit, and a benchmark row (cancel after 100 ms, time to return).

### Progress in Disk

- `ExtractionProgress` gains a **phase** (`opening`, `planning`, `writing`, `finishing` (the passes after the writers),
  `publishing`, `removing`), set by `Extraction.run` and `ArchiveExpansion`, read with the counters.
- **A rate**: `ExtractionProgress.Rate` (bytes per second over the last 2 s of readings), the app's `Throughput` moved
  down.
- **`readings(every:) -> AsyncStream<Reading>`**, ending when the extraction does: what the CLIs' `--progress` and the
  app's poll both use. Nothing is published per entry: writers keep bumping relaxed counters.
- nunzip's totals come from the central directory (as the app's do); a stream (`.tar.gz`) has bytes read of the
  compressed file as its fraction.

### More formats (in `nunarchive` and the app; not in nunzip)

Archive Utility's set (its `Info.plist`: cpio, cpgz, zip, tar, tgz, tbz, txz, gz, bz2, xz, `.Z`, MacBinary, BinHex,
uuencode, AppleSingle, xip, 7z, aar, aea, USDZ), plus zst, lzma, lzfse, and lz4. 7z is the user's decision; the four
old Mac encodings are offered as a later step (review 15).

1. **Single compressed files**: `.gz` (one member or several), `.bz2`, `.xz`, `.zst`, `.Z` (an LZW decoder added to
   BytesCompression), `.lzma` (by extension: no magic), `.lzfse` (Apple's framed, as `compression_tool` writes), `.lz4`
   (Apple's frame, and the standard frame added to BytesCompression). Detected by `DecompressionFormat(detecting:)`,
   decoded as a one-entry stream (step 3a's source, through `ExtractionSink`: quarantine, progress, `decmpfs` as for any
   file; review 19), named as Archive Utility names them (the file's name less its extension; measured against it,
   with gzip's header name and time checked against `gunzip -N`), published unwrapped.
2. **cpio**: odc (`070707`, NativeAEA's walker) and newc/crc (`070701`/`070702`, added to it, with newc's hard links
   by inode, data on the last name); plain, `.cpgz` (Archive Utility's own format), or any compression above. Compared
   with `ditto -x` and `/usr/bin/cpio` (bsdcpio), item by item.
3. **tar**: ustar, pax (path, linkpath, size, fractional times, uid/gid, `SCHILY.xattr.*`/`LIBARCHIVE.xattr.*`), GNU
   long names and links (`L`, `K`); hard links, symbolic links, directories, FIFOs, devices (as root); macOS `tar`'s
   AppleDouble `._` entries merged into their items as NativeZip merges them (a shared AppleDouble reader moved to
   Disk or `NativeArchives`). Sparse and multi-volume archives refused with a message. Compressed by any of the
   formats above (`.tgz`, `.tar.gz`, `.tbz`, `.txz`, `.tar.zst`, …): detected by decoding the first block and finding
   `ustar` at 257 (or a valid v7 checksum). Compared with `/usr/bin/tar` (bsdtar) and Archive Utility.

**Where the readers live**: tar and newc next to `CpioWalker` in NativeAEA's streaming layer: the same `ChunkSource`
(a streaming decompressor's chunks instead of `pbz` blocks), the same `ArchiveSink`, so planning, pieces, hard links,
extended attributes, the deferred pass, and progress come as they are; NativeAEA becomes "Apple's formats and the
streaming archives Archive Utility opens". The alternative, a `NativeTar` package, would need `ArchiveSink` and
`ChunkSource` public, or a second copy. Hostile sizes: every size bounded where parsed (pax records, long names to
`PATH_MAX`, header counts), sums saturated, sizes believed only as far as the input can expand.

### The leftovers

- **A full volume**: a 16 MB APFS image and a small exFAT one, every format: `ENOSPC` fails the extraction with "The
  volume is full" (Disk's error mapped), the staging directory discarded, no partial file, descriptors clean, under a
  time limit. Before staging, when the totals are known (zip, `.aea`, `.xip`, `.aar` with a size): if they plainly
  exceed `volumeAvailableCapacityForImportantUsage` (purgeable space counted), fail at once with both numbers. Archive
  Utility's behavior on the same image measured first, and matched where it's sensible.
- **Colliding names**: `A.txt` and `a.txt`, and `é` composed and decomposed, in a zip, an `.aar`, and a tar, onto
  case-insensitive APFS, case-sensitive APFS, HFS+ (which normalizes), and exFAT. Measure `aa extract`, `ditto -x -k`,
  bsdtar, and Archive Utility first; then one rule for all formats (the later entry replaces the earlier under
  `.replace`, fails under `.fail`, as NativeZip's claims already do case-folded), with NFC/NFD folded where the volume
  folds them (`Destination` learns normalization from `getattrlist`/the file system type).
- **A read-only volume** and **a volume filling mid-expansion** through `ArchiveExpansion` (survey scenario 12).
- **Real-shaped archives** (scenario 5): a `Tools/test-data` set from a 60–100 MB subset of the installed SDK (APFS
  compressed, many symlinks, deep), as `.aar`, `.zip`, `.tar.gz`, `.cpgz`, with a hard-link overlay, for bulk checks
  and one benchmark row per format.

## Performance requirements (every format, every tool, the app)

The user's, 2026-11-27: the new format support allocation-free and meeting the projects' performance rules, and
faster than every system tool.

- **No allocations that grow with the archive.** Mallocs per extraction constant in the entry count (as Disk's rows
  are today: 138 for 2,000 files), none per entry, chunk, or header in the steady state: tar, cpio, and single-file
  rows get zero-malloc thresholds on their per-entry and per-chunk paths (`Thresholds/`), with `Tools/allocations`
  explaining any malloc a row has, and `Tools/calls … --callee swift_allocObject` clean on the walkers and decoders'
  hot functions. pax records, long names, and xattrs decoded into the walker's carry region or the arena, never a
  `String` or `[UInt8]` per entry. `NativeArchives`' layer adds nothing per entry: the summary, failures, and
  progress are counters and a list that grows only with failures.
- **Hot loops checked in the machine code**: tar's header checksum (512 bytes summed: `Tools/loops` must say
  `vector128`), octal and hex fields (no per-digit branches beyond the length), the walkers' entry loops (state in
  locals, no `swift_retain`/`release`, no `outlined destroy`, no unspecialized generics: `Tools/calls`), the
  single-file decode-and-write loop (no copy between the decoder's output and `pwrite`).
- **Faster than every system tool, on the same input, measured** (`hyperfine`, warm cache, output on the same volume
  in a `*.noindex` directory, each tool's output compared with ours item by item first):

  | Format | System tools to beat |
  |---|---|
  | `.zip` | `/usr/bin/unzip`, `ditto -x -k`, Archive Utility |
  | `.aar`, `.aea`, `.xip` | `aa extract`, `xip --expand`, Archive Utility (as measured before: keep the lead) |
  | `.tar`, `.tar.gz`, `.tar.bz2`, `.tar.xz`, `.tar.zst` | `/usr/bin/tar` (bsdtar 3.7), Archive Utility |
  | `.cpio`, `.cpgz` | `/usr/bin/cpio` (bsdcpio), `ditto -x`, Archive Utility |
  | `.gz`, `.bz2`, `.xz`, `.zst`, `.lz4`, `.lzfse`, `.lzma` | `gzip -d`/`gunzip`, `bzip2 -d`, `compression_tool -decode`, bsdtar's raw mode, Archive Utility |
  | `.7z` | Archive Utility (and Homebrew's `7zz`, the reference) |
  | MacBinary, BinHex, uuencode, AppleSingle | Archive Utility, `uudecode` |
  | listing and verifying | `unzip -l`/`-t`, `tar -t`, `aa list`, `zipinfo` |

  On corpora of three shapes: many small files (the SDK-shaped set), a few large files (Xcode-sized), and one large
  single file (1 GB of mixed text and binary). Archive Utility is timed through the app's own measurement method
  (the log line, as before: Disk/RESULTS.md, 2026-11-21). Homebrew's specialists (below) are compared too and recorded;
  a loss to one of them is a finding to work on, not a gate, unless it's a system tool.
- **Where winning needs parallelism a format doesn't offer**: a single-member `.gz` or one-stream `.bz2` decodes on
  one core in `gunzip` and `bzip2` too, so our single-core decoders must be faster per core (BytesCompression's inflate
  and bzip2 against zlib and libbz2: measured first; bzip2's blocks can be found and decoded in parallel, as `lbzip2`
  does, if the single core loses). Multi-member and multi-frame inputs (pigz-made `.gz`, multi-frame `.zst`, multi-block
  `.xz`) decode in parallel (`ParallelBlockDecoder`, `ParallelInflate`). tar's writing is parallel (Disk's writers)
  where bsdtar writes one file at a time.
- **Rules carried over** (AGENTS.md): a baseline before and after every change; benchmarks lazily built fixtures,
  only the work in the measured loop, ~100 iterations up to a millisecond, 1–3 for archives; odd sizes; slimmed
  baselines; times compared only within one interleaved run; vectorization claims from `Tools/loops`, not timing.

**Homebrew tools to compare against** (installed already: `xz`, `zstd`/`pzstd`, `lz4`, `brotli`,
`libdeflate-gunzip`): to install, the user's call, then listed in the `Brewfile` with what they're for:
`sevenzip` (`7zz`, the broadest), `unar` (The Unarchiver's command-line `unar`/`lsar`, Archive Utility's usual
replacement), `libarchive` (a current bsdtar/bsdcpio, keg-only), `gnu-tar` (`gtar`), `pigz` (parallel gzip), `rapidgzip`
(parallel decoding of single-member gzip), `isa-l` (`igzip`, Intel's fast inflate, if it builds for arm64), `lbzip2` and
`pbzip2` (parallel bzip2), `unzip` (Info-ZIP's current release), `ouch` (a multi-format Rust unarchiver).

## Order

Each step ends with its tests, benchmarks against a baseline taken before it, records, SwiftFormat, and every client
built without warnings (the app through `build.sh`).

1. **Measure**: cancellation latency (where the time goes), Archive Utility on single files, cpgz, tar, a full volume,
   colliding names; baselines for Disk, NativeZip, NativeAEA (`arch-before`); the system tools' (and Homebrew's)
   times on the three corpora, so each format step has its target before it starts; BytesCompression's single-core
   inflate and bzip2 against zlib and libbz2.
2. **Disk**: progress phase, rate, `readings(every:)`; fast discard, removal queue, sweep, PID in staging names;
   cancel-at-call-N faults; the full-volume check and error. Tests, then the app and CLIs unchanged but built.
3. **The formats' packages**: `ZipArchive(path:)` and its lifetime (review 2), `Sendable` options with the observer
   split out, Disk's report returned (review 8); cancellation checks in decoders, inside block decoding, and in the
   walkers (measured); the AppleDouble reader moved to Disk; `CpioWalker`'s policy a parameter; NativeAEA's
   `ArchiveKind` moved out.
3a. **The stream source** (review 1): decoding a single stream into pool buffers for the walkers, with history and
   carry apart, full blocks, compressed bytes counted, cancellation; then newc and AppleDouble merging in the cpio
   walker, and Disk's hard link to a planned path. Measured against `ParallelBlockDecoder`'s sources; zero mallocs per
   block.
4. **`NativeArchives`**: `Archive`, options, summary, errors, `ArchiveExpansion`, `ArchiveCommandLine`; `nunarchive`;
   nunzip moved onto it (its tests and benchmarks follow it, its output compared line by line with the old binary on
   the nativezip-formats set); `nunarchiver` removed.
5. **The app** onto `NativeArchives`: adapters and expander removed; phase and rate from Disk; instant cancel; sweep on
   expand; pending removals journaled and finished at launch. Its tests (TCA26) for the cancel. (The new formats'
   document types, imported types, open panel, and tests come with step 6.)
6. **Formats**: single compressed files, then cpio (newc, cpgz), then tar (with compressed tars), each compared item
   by item with the reference tools and Archive Utility, with hostile-size and truncation sweeps, benchmark rows with
   zero-malloc thresholds, the hot loops checked, and done only when it beats every system tool on all three corpora.
7. **Leftovers**: full volume, colliding names, read-only and filling volumes, the SDK-shaped set. (Done 2026-11-28:
   `Writeups/Leftovers-Plan-2026-11-27.md`, its plan, two reviews, and outcome; the SDK-shaped set 1.7–11x faster than
   each reference tool.)
8. **Macros** (below). (Done 2026-11-28: `Writeups/Macros-Plan-2026-11-28.md`, its plan, two reviews, and progress:
   `@inline(always)`, `@Magic`, ASCII octal/hex fields and Bytes' hex reader, the records they unlock; trailing spans
   and client errors not built, measured or traced; zstd's and xz's duplicated headers consolidated by hand.)

An adversarial review after steps 2, 4, and 6 (new concurrency, reshaped public API, new parsers), in parallel with
the step's testing.

## 8. Macros (after the archive work)

From the survey's ranking and Open-Items 30–31, applied to the archive and codec records (HTTP and MQTT records left
for their own work):

1. **Item 30 first**: generated code with `@inline(__always)` against `@inline(always)`, measured on the ZIP and AEA
   records' parse rows; keep what wins.
2. **`@Magic`**: constants that store nothing, ASCII or bytes, one-of (`AA01`/`YAA1`), consecutive constants merged
   into one compare and one throw site. Migrates about 15 records (gzip's header gap closes).
3. **Trailing `RawSpan` fields** sized by earlier fields, one bounds check over the sum, in `~Escapable` records: ZIP's
   central directory and local header, AppleDouble entries (`@Align(4)`), cpio names, tar's pax records, AEA auth data,
   XAR, `pbz` payloads (measured −30% instructions on the central directory).
4. **Validation with the client's errors**: `in:` ranges and a `validate()` the generated initializer calls, throwing
   the client's error type (AEA, `pbz`, ZIP sizes, zlib's check).
5. **ASCII-octal and ASCII-hex fields**: low value with cpio alone, but tar's headers (twelve octal fields, base-256
   for large sizes) and newc (hex) now make three formats; measure against hand parsing.
6. **The write path** into fixed storage (`encoded: InlineArray<N, UInt8>`): gzip/zlib headers and trailers, `decmpfs`,
   LZFSE block headers, zstd's frame header.
7. Conditional fields, TLV unions, odd bit-field widths: after the rest, if a record needs them.

Each expansion lands with the records it unlocks, migrated and measured (instructions per parse, the codecs' and
archives' rows); a record that gets slower stays by hand.

## HTTP and MQTT

Left for later. Nothing there helps the archive work: the shared pieces (Bytes' readers, BytesCompression's decoders)
are already used by both. The macro work's HTTP/2, TLS, and MQTT records wait for theirs.

## Decided

- tar and newc in NativeAEA's streaming layer, on step 3a's source, rather than a new package (decided again once 3a
  is sized).
- `nunarchive` without `-d` expands beside the archive, as the app does (with `-d`, as `aa extract`).
- Existing items: `.replace` in `ArchiveExpansion`, `.fail` with `-d`, nunzip asks as Info-ZIP does (after step 1's
  measurements).
- `.Z` in; rar out (Archive Utility doesn't open it either).

## The user's decisions (2026-11-27)

- **Every new format in Swift on Bytes' tools**, like the other archive types: readers on Bytes' readers, spans, and
  macros, decoders in BytesCompression, crypto in BytesCrypto. No C libraries (libarchive, p7zip, zlib) in what ships;
  C references and Homebrew's tools only in tests and comparisons.

- **7z is in**: its container (signature header, the end header, packed headers, solid folders, the coder graph),
  LZMA and LZMA2 (BytesCompression has both), PPMd (variant H, new), the BCJ (x86), BCJ2, ARM64, ARM, ARMT, PPC,
  SPARC, IA64, and delta filters, Deflate, bzip2, copy, and AES-256 with its SHA-256 key derivation (BytesCrypto has
  both); multi-volume refused with a message. Compared with `7zz` and Archive Utility. Folders decode in parallel (one
  per task, the writers as for every format); a solid folder streams through step 3a's source.
- **The Mac encodings are in**: MacBinary (I–III), BinHex 4.0 (with its RLE and CRCs), uuencode (and base64-encoded
  `begin-base64`), AppleSingle and AppleDouble files on their own. Each restores the data fork, the resource fork
  (`com.apple.ResourceFork`), Finder info, and dates, compared with Archive Utility.
- **Comparison tools installed** (Brewfile): `7zz`, libarchive's `bsdtar`/`bsdcpio`, `gtar`, Info-ZIP's `unzip`,
  `pigz`, `pbzip2`, `ouch`, `unar`/`lsar`, with `xz`, `zstd`/`pzstd`, `lz4`, `brotli`, `libdeflate-gunzip`. Not
  available: `rapidgzip`, `isa-l`, `lbzip2`.

Step 6's order becomes: single compressed files, cpio, tar, the Mac encodings, then 7z; each with the app's document
types and tests.
