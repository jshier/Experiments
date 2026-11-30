# Step 7: colliding names, full and read-only volumes, the SDK-shaped set (plan, 2026-11-27)

Step 7 of `Archives-Plan-2026-11-27.md` ("The leftovers"), with what earlier steps deferred to it:

- the plan's leftovers: a full volume (every format), colliding names (case and NFC/NFD, every format and volume), a
  read-only volume and one filling mid-expansion through `ArchiveExpansion`, and the real-shaped archives of the
  survey's scenario 5 (a `Tools/test-data` set from the installed SDK);
- its review rows 11 (`.replace` in expansion, `.fail` with `-d`), 14 (no early capacity refusal unless Archive
  Utility makes one), and 17 (`Destination` learns normalization; claims fold NFC/NFD where the volume does);
- step 4's review row 9 (an archive's own duplicate names fail under `.fail` after everything else is extracted);
- step 6's review: tar's "a path named twice links its last state", and the 7z fixer's note that case and
  normalization collisions are a cross-format item;
- Archive Utility's naming of single compressed files (unmeasured until now), and `..tar.gz`'s folder name (".",
  which fails the rename).

## What was measured (`~/Scratch/step7-measure.noindex/REPORT.md`, `~/Scratch/step7-review.noindex/`)

Five collision cases ((a) one path twice; (b) `Readme.txt` then `README.txt`; (c) `é.txt` NFC then NFD; (d) `Docs/a.txt`
and `docs/b.txt`; (e) a file `data` then `DATA/x.txt`), each as zip, aar, tar, cpio, and 7z, on case-insensitive APFS,
case-sensitive APFS, HFS+, and exFAT images, through aa, ditto, both bsdtars, unzip, 7zz, unar, Archive Utility, and
ours (five runs each). Full 16 MB APFS and exFAT images; read-only images and a 0555 folder. The plan's review added
30 name pairs created with `O_EXCL` on APFS, case-sensitive APFS, HFS+, exFAT, and FAT, and Archive Utility on aar,
cpio, and 7z.

**The volumes.** NFC and NFD are one name on all four measured types (case-sensitive APFS included); case folds on all
but case-sensitive APFS. APFS keeps the creating spelling; HFS+ and exFAT store NFD. On exFAT a file can be unlinked only
through the spelling that made it (the other gives `ENOENT`), but renamed through either. **No folding function matches
them all**: APFS folds σ/ς, ſ/s, ß/ss, µ/μ, which `lowercased()` doesn't; HFS+ keeps apart Kelvin sign/K, Å (Angstrom
sign)/Å, CJK compatibility ideographs, and the newer Unicode case pairs, which `lowercased()` and canonical equivalence
join; exFAT keeps combining marks in different orders apart; FAT folds no non-ASCII case at all. Foundation's
case-insensitive folding with NFD matched case-insensitive APFS on all 30 pairs. No capability reports normalization.

**The tools.**

| Case | Command-line tools (ditto, bsdtar, unzip -o, 7zz, aa) | Archive Utility | Ours today |
|---|---|---|---|
| (a), (b), (c) on folding volumes | The later entry wins (bsdtar, 7zz, unzip -o: with the later name; aa, ditto on APFS: the first's name, the later content) | **The first wins, later ones dropped silently** (zip, tar, cpio, 7z); **aar varies run to run** in Archive Utility itself | Zip: later wins (`--overwrite`, beside) or fails (`-d`); aar, tar, cpio, 7z: **which one wins changes run to run**; zip (c): **an intermittent crash** ("Duplicate keys of type ClaimKey", 9 of 60 runs) |
| (d) | Merged into the first-made directory | Merged | Merged |
| (e) | `data` stays; `DATA/x.txt` fails "Not a directory" (exit 1) | `data` stays; `DATA/x.txt` dropped silently. With the directory first (7z), `data` dropped | Fails "Already exists: data" even with `--overwrite` (directories are made first); on exFAT, zip `-d` lost `data` with exit 0 |
| Without overwriting | unzip asks (EOF: keeps the first, goes on, exit 1 at the end); bsdcpio keeps the first, exit 0 | — | Fails any collision (one of the two written) |

**One item or a folder** (expansion): Archive Utility counts the archive's top-level names: as stored for tar and aar,
after decomposing for zip and 7z. Ours counts what survived. **Single compressed files**: the archive's name less its
last extension (`notes.Z` → `notes`, `data.gz` → `data`, `renamed.gz` → `renamed`; the gzip header's name ignored);
`.tgz` and `.tar.gz` expand through the tar; `..gz` becomes `..gz 2` (ours: "Unsafe path: .").

**A full volume.** No tool refuses before writing; every one fails at its first failed write and leaves what it wrote.
Ours fails fast with "The volume is full.", no partial file (`-d`) or nothing at all (beside).
`volumeAvailableCapacityForImportantUsage` is 0 on every disk image. exFAT answers `EINVAL` (256 KB image, 32 KiB still
shown free) or `ENOSPC` (8 MB image, 24 KiB shown free) once it can't take a write; it also answers `EINVAL` for a name
that isn't valid UTF-8.

**Read-only.** Every tool fails at its first `mkdir` or `open` and writes nothing; the reference tools print an error per
entry, ours one line ("Mkdir RO: Read-only file system", naming the archive's folder when expanding).

## Decisions

1. **The volume decides what collides; the planner finds the candidates and applies one rule.** Disk's `Planner` keeps
   a claim for every planned path under a deliberately generous fold (Foundation's case, width, and diacritic
   insensitive folding, then NFKD; ASCII folded byte by byte to the same bytes), so every pair any volume treats as one
   name is a candidate (and some that no volume does). A candidate is confirmed by the volume itself: the two parents
   are the same directory (`fstatat` inodes, only for candidates), and the two leaf names collide in a private probe
   directory in the destination (`open(O_CREAT | O_EXCL)` of the first leaf, then of the second: `EEXIST` means one
   name; both unlinked). The probe directory is made on the first candidate, named like a staging directory (so the
   sweep removes one a crash leaves), and removed at the end. Exact on every volume type, unknown ones included (SMB),
   at a few calls per candidate and none otherwise.
2. **The rule** is a new `ExtractionSettings.duplicates` (where every client's settings already flow; the format matrix
   checks it reaches each one):
   - `.keepFirst` (expansion: Archive Utility keeps the first for zip, tar, cpio, and 7z; for aar, where Archive
     Utility varies, the same rule by choice): a later entry that collides is dropped, its entry and bytes counted
     done in the progress, counted in `ExtractionReport.duplicatesDropped`, no failure.
   - `.keepLast` (`-d --overwrite`, and nunzip once it decides to replace): the later entry replaces the earlier, in
     archive order: an earlier file not yet started is skipped (superseded); one started is waited for, then renamed
     aside through its own spelling and unlinked (rename works on exFAT where unlink through the other spelling
     doesn't); an earlier link or special file is struck from the post-pass lists. The replacement doesn't depend on
     `existingItems`: it's the extraction's own item.
   - `.fail` (`-d`): the later entry is a failure that doesn't stop the extraction (as unzip without `-o`: the first
     stays, the run goes on, and fails at the end), whatever `stopsOnFirstFailure` says.
   - Kinds: directories merge (d), with one directory fix per folded path (the first's under `.keepFirst` and
     `.fail`, the last's under `.keepLast`); **a directory never replaces a file, and a file never replaces a
     directory**: the later is dropped (`.keepFirst`) or fails without stopping (`.keepLast`, `.fail`), as the
     command-line tools fail (e); an entry beneath a path a file or link claims is treated as the directory that path
     would need; a later directory or entries beneath replace an earlier symbolic link under `.keepLast` (the link
     struck), are dropped under `.keepFirst`.
   - Whatever an entry drags along goes with it: a dropped or superseded entry's deferred record (attributes, ACL,
     flags), attachments given by path (`addAttachments(toPath:)`, ditto's `._NAME`), and directory fix are struck; a
     claim is taken only after the entry's plan succeeds (a failed `parent()` or `create` leaves none).
   - Hard links: a dropped or superseded file that other names link to is still written, under a hidden name in the
     probe directory, and its links made from there (an aar cluster whose first name drops keeps its contents; a tar
     link planned to a file later superseded keeps the first's contents, as bsdtar gives it); the hidden names go when
     the probe directory does. A link by path to a name that resolves to a survivor links the survivor.
   - Staging uses `existingItems = .fail` (its collisions are now the claims'): an `EEXIST` left over is a bug to see,
     not a race to lose; `makeDirectory`'s `.replace` unlink of a planned file can't happen there.
3. **The claims table** (Disk, beside `DirectoryTable`): open addressing over a keyed 64-bit hash (`Hasher`, so a crafted
   pair can't be precomputed) of the folded path; each claim holds the hash, its kind, its job or record index, and the
   path's offset and length in an arena kept for the claims (the probe needs both paths). Equal hashes are only
   candidates, so the hash's strength matters only for cost. Memory: the paths (Xcode's 167,541 entries: about 15 MB)
   and about 24 bytes a claim; growth by doubling (allocations logarithmic in the entry count). Folding an ASCII path
   allocates nothing; a non-ASCII path allocates (Foundation's folding): documented, measured with a benchmark row of
   non-ASCII names and its own malloc threshold, so it can't hide.
4. **Ordering** (for `.keepLast` only): every write job gets a sequence number; a job's state (queued, started, done,
   superseded, plus a "waited" bit) is one byte in chunks allocated as jobs are pushed, through a chunk directory
   allocated once (never moved). A writer starts a job with a compare-and-exchange from queued (superseded: skipped,
   contents released, "done" stored) and ends it with an exchange to done; if the exchange returns the waited bit, it
   takes the lock and resumes the waiters. A waiter takes the lock, sets the waited bit by compare-and-exchange (if
   the job is already done, it returns), and appends its continuation before unlocking: no lost wake-up. The wait
   happens outside any file-system permit. Skipped jobs (after a stop) store done too. Jobs are popped in push order,
   so the job waited for was popped earlier: no deadlock (checked by the review against the queue, large files'
   turns, and Native7z's chunk pool). A large or streamed file the planner opens itself waits in the planner before
   its `create`.
5. **NativeZip and Native7z drop their own ordering** (`SourceState.waitUntilWritten`, `replaces`, Native7z's
   `claims`) and **plan symbolic links in archive order** (Disk strikes a replaced link). Native7z's segmented links,
   whose targets are decoded later, use a new `Planner.reserveSymbolicLink` (claims the path in order) and
   `fillSymbolicLink` (gives the target). NativeZip keeps deciding *whether* to replace (`-n`, `-o`, the prompt) and its
   `-f`/`-u` comparisons from a new read-only `Planner.claim(at:)` (the claimed entry's kind and time, folded and
   probed as above) before looking at the disk; its `ClaimKey` (with the NFC/NFD hash bug) goes away.
6. **One item or a folder** comes from the archive's names, as Archive Utility counts them: the planner keeps the first
   top-level name and whether a different one was seen (exact bytes, the root entry and `./` excluded, dropped
   duplicates included); zip plans decomposed names already and Native7z counts its names decomposed; `publishUnwrapped`
   takes that answer, and still checks the listing: one name but nothing there (a refused symbolic link, a skipped
   device) publishes the folder.
7. **No early capacity refusal** (review 14 settled): no reference tool refuses, and the "important usage" figure is 0
   on disk images. A full volume stays a fast failure: `ENOSPC` and `EDQUOT`; and on exFAT and FAT only, `EINVAL` from
   a data write or `ftruncate` when the volume's free bytes are below what the call needed, and from a create of a
   valid UTF-8 name when they're below a cluster.
8. **Read-only and permission messages** name what failed in the user's terms. Beside the archive (as implemented: the
   folder, which is what the user chose, rather than the volume): `EROFS` "“FOLDER” is on a read-only volume, so the
   archive can’t be expanded beside itself." and `EACCES`/`EPERM` "You don’t have permission to save in “FOLDER”, so
   the archive can’t be expanded beside itself." (`ArchiveError.notWritable`; `nunarchive` adds "Use -d to extract it
   elsewhere."). Under `-d`, from any package: "The destination is on a read-only volume (making “PATH”)." and "You
   don’t have permission to write “PATH”." Nothing is made in either case (checked).
9. **Names**: an archive whose name less its extension would be empty, `.`, or `..` (`..gz`, `...tar.gz`, `.zip`)
   expands as Archive Utility names it: the whole file name, uniqued (`..gz 2`); single files the same. tar and aar
   names stay as stored (Archive Utility counts them as stored).

## Review (2026-11-27): 20 findings, all accepted

A read-only reviewer with probes (`~/Scratch/step7-review.noindex`: 30 name pairs on five volume types, Archive Utility
on aar, cpio, 7z, exFAT's unlink and `EINVAL`).

| # | Finding | Resolution |
|---|---|---|
| 1 | No folding matches every volume; ASCII and non-ASCII hashed differently; invalid UTF-8 collapses | Decision 1: a generous fold finds candidates, the volume confirms (parents' inodes, a probe); one canonical byte form hashed once; invalid bytes left as they are |
| 2 | Archive Utility keeps the first for zip, tar, cpio, 7z, but aar varies; 7z counts decomposed; a file after a directory dropped | Decisions 2 (aar by choice; a file never replaces a directory) and 6 (7z decomposed) |
| 3 | NativeZip and Native7z plan links after every file | Decision 5: links in archive order; `reserveSymbolicLink`/`fillSymbolicLink` for 7z |
| 4 | Hard links to dropped or superseded files: a failure, lost contents | Decision 2: such files written under hidden names, their links made from there |
| 5 | Deferred records, attachments by path, directory fixes of dropped entries still applied | Decision 2: struck with their entry; one directory fix per path |
| 6 | The job state could lose a wake-up | Decision 4: an exchange at the end, a waited bit set under the lock |
| 7 | Claims for entries whose plan failed | Decision 2: claimed after success only |
| 8 | Undefined kind combinations; replacing our own item tied to `existingItems`; staging's `.replace` | Decision 2: every combination stated; own items replaced by the job; staging `.fail` |
| 9 | `.fail` at once contradicts unzip and bsdcpio | Decision 2: a failure that doesn't stop the extraction |
| 10 | Progress never reaches 1.0 with duplicates | Decision 2: dropped and superseded entries counted done |
| 11 | exFAT's `EINVAL` with free space shown | Decision 7: compared with what the call needed; creates only for valid UTF-8 names |
| 12 | `O_TRUNC` in place keeps the old item's attributes and can mix writes | Decision 2: rename aside through our spelling, then unlink |
| 13 | The folder count: the root entry, a missing single item, memory | Decision 6 |
| 14 | `..gz` naming | Decision 9 |
| 15 | NativeZip's `-f`/`-u` race the writers on duplicates | Decision 5: from `claim(at:)` first |
| 16 | `DestinationOptions` is rebuilt by every client | Decision 2: `ExtractionSettings.duplicates`, checked per format |
| 17 | An unkeyed hash; memory understated | Decision 3: `Hasher`, the hash only finds candidates; memory restated |
| 18 | Non-ASCII names allocate; nothing would catch it; the planner's own time | Decision 3's benchmark row and threshold; planning time measured (below) |
| 19 | Test gaps; five runs miss 1-in-5 races | The test list below; orderings forced with injected delays |
| 20 | A large file waits for its pieces; `EPERM` from privacy protection; the SDK version | Accepted as is (the wait is rare); `EPERM` in decision 8; the set records its SDK |

## Work

**Disk** (the most of it):
- `ExtractionSettings.duplicates` (`DuplicatePolicy`), `ExtractionReport.duplicatesDropped` and the top-level answer.
- `ClaimTable`, the generous fold, the probe directory and its confirmation; claims checked in `directory`, `file`,
  `beginLargeFile`/`beginStreamedFile`, `symbolicLink` (and `reserveSymbolicLink`/`fillSymbolicLink`),
  `hardLink(_:to:)`, `hardLink(_:toPath:)`, `specialFile`, `addAttachments(toPath:)`, and `ensureDirectory` for each
  parent it makes (only on a `DirectoryTable` miss); `claim(at:)`.
- Job sequence numbers, the job-state chunks, supersede, `after`, rename-aside replacement, struck records, hidden names
  for linked files, progress for dropped and superseded entries; `pieceDone` and `finishLargeFile` end a large file's
  state.
- `isVolumeFull` for exFAT's and FAT's `EINVAL`; `publishUnwrapped` with the top-level answer.
**NativeZip, Native7z**: their ordering removed, links in archive order, `claim(at:)` for NativeZip's decisions,
Native7z's names counted decomposed. **NativeAEA**: cluster tokens of hidden names, its statistics and progress for
dropped entries; the policy through its settings. **NativeMacEncodings**: the policy through its settings.
**NativeArchives**: `ArchiveOptions` sets the policy by mode (expansion `.keepFirst`; `-d` `.fail`; `--overwrite`
`.keepLast`), staging `.fail`, the folder decision, the messages, the names; `nunarchive`'s hint. **The app**: the
summary's dropped count in its log.

**The SDK-shaped set** (`Tools/test-data` set `sdk-shaped`, generator `NativeArchives/Fixtures/sdk-shaped/make-sdk-shaped.sh`):
a fixed list of SDK subtrees adding up to 60–100 MB (headers, several frameworks with their symlinks, deep paths),
copied preserving APFS compression (`ditto`), with a hard-link overlay (a few dozen files given second names); archived
as `.aar` (`aa archive`), `.zip` (`ditto -c -k` and Info-ZIP `zip -ry`), `.tar.gz` (`tar -czf`), `.cpgz` (`ditto -c
-z`), and `.7z` (`7zz a`); each extracted at generation time by its reference tool (aa, ditto, bsdtar, 7zz) into a
manifest kept beside the archives; the SDK's version recorded with the set.

## Tests

- **Folding, every volume type**: the 30 name pairs (the review's `pairs.txt`, plus invalid UTF-8 for FAT) planned as
  colliding entries on APFS, case-sensitive APFS, HFS+, exFAT, and FAT images: ours collides exactly where the volume
  does (fast: the boot volume; bulk: the images).
- **Collisions, fast** (case-insensitive APFS): cases (a)–(e) for every format, in every mode (`-d`, `--overwrite`,
  beside), with both orderings forced (a source that delays the earlier or the later entry), not repetition. Plus:
  aar clusters whose first name drops or is superseded, tar links to dropped and superseded names, `._NAME` after a
  dropped or superseded entry, a superseded entry with attachments and locking flags, duplicate directories with
  different modes, a link then a file and a file then a link (zip, 7z), a link with entries beneath it, progress
  reaching 1.0, a claim for an entry that failed, a stop and a cancellation while a writer and the planner wait.
- **Ordering stress**: many superseding pairs with slow sources, 1 writer and many, under a time limit.
- **Collisions, bulk**: the matrix on case-sensitive APFS, HFS+, exFAT, and FAT images.
- **A full volume, bulk**: every format (zip, aar, aea, a `.xip`-shaped archive, tar, tar.gz, cpio, 7z, a single `.gz`,
  a Mac encoding) through `-d` and beside, on a 16 MB APFS image and small exFAT ones (8 MB and 256 KB): `isVolumeFull`,
  nothing left beside, no partial file under `-d`, every descriptor closed, a time limit; then room made and the same
  expansion succeeding. Fast: one format on APFS.
- **Read-only, bulk**: a read-only image and a 0555 folder, beside and `-d`: the messages, nothing made.
- **SDK-shaped, bulk**: each archive extracted by ours, compared with its reference manifest item by item (deliberate
  differences listed in the test); skipped visibly without the set.
- The collision matrix run against today's code first (it must fail where the report says ours fails); each fix
  broken once and its test seen failing.

## Performance

- Candidates are rare, so the steady cost is a fold, a hash, and a probe of the table per entry: Disk's small-file
  rows and NativeAEA's `StreamArchive-*` rows compared by instructions (`step7-before`, taken, → `step7-after`), and
  the planner's own time (`phaseSeconds`, planner waits) on the serial walkers; timed on an idle machine; budget: under
  1% of an extraction's instructions.
- A benchmark row with non-ASCII names (accented and CJK) and its malloc threshold (one fold allocation an entry,
  documented); every other row's mallocs flat in the entry count (thresholds re-taken only where the logarithmic growth
  adds a few, with the numbers).
- One benchmark row per SDK-shaped archive (NativeAEA: aar, tar.gz, cpgz; NativeZip: both zips; Native7z: 7z), and a
  `hyperfine` comparison of each against its reference tool, recorded here.

## Order

1. Disk: the claims, the probe, the policy, job states, the rest; its tests (folding, ordering, stress).
2. NativeZip and Native7z onto it; NativeAEA and the rest; NativeArchives' modes, folder decision, messages, names; the
   app's log.
3. The collision matrix (fast and bulk), the full-volume and read-only matrices.
4. The SDK-shaped generator, its tests and benchmark rows (in parallel with 1–3: it touches only Tools and fixtures).
5. Measurements before and after; records (`Disk/RESULTS.md`, `LESSONS.md`, this plan, `Archives-Plan`); SwiftFormat;
   every package and the app built without warnings and tested.

An adversarial review of the Disk change (new concurrency) after step 1, and of the whole after step 3.

## Outcome (2026-11-28)

Done as planned, with these differences and results (numbers in each package's RESULTS.md; lessons in LESSONS.md,
"Names an archive repeats, full and read-only volumes").

- **Disk** (Decisions 1–4, 6, 7): as planned, plus what the volumes taught: exFAT and FAT rename and unlink an item only
  through the spelling that made it, so set-asides go through the earlier item's own path, publishing retries the
  other normalizations, and `.replace`'s unlinks too (`Destination.unlinkItem`). The plan's first NFKD pass dropped;
  APFS's full case folding (uppercase first) and HFS+'s ignorables added. A claim is ~48 bytes, not 24.
- **Clients**: NativeZip and Native7z lost their own ordering (NativeZip's `ClaimKey` trap on NFC/NFD gone); NativeZip
  decides `-n`/`-f`/`-u`/the prompt from `claim(at:)`; Native7z's solid-folder links are reserved in order. Defaults
  follow each tool's reference: `.keepLast` (unzip `-o`, 7zz `-y`, `aa`, bsdtar); nunzip `-n` `.keepFirst`. NativeAEA's
  statistics and NativeArchives' summary carry the dropped count, top-level names, and failures; the expansion keeps
  the first with staging `existingItems = .fail`; `-d` fails without stopping; `--overwrite` keeps the last.
- **Allocations**: step 7's post passes boxed every record through unspecialized `filter`/`sorted` (SDK aar 36,712
  mallocs); index arrays put every row below its level before step 7 (SDK aar 654).
- **Reviews**: the Disk core's (6 defects), and the whole's after the clients moved (6 confirmed and 5 suspicions, all
  real, all fixed with tests seen failing): clusters whose first name's parent collides, hard links to symbolic links,
  FAT and exFAT spellings in publishing and replacing, `..gz` uniquing, `nunarchive`'s duplicates line by mode, the
  probe directory's cleanup, ACLs and errors, a reserved link's failed fill, names beneath a mount point. The cross-
  format matrix found two more: a FAT publish of an NFC name, and `nunarchive -d` doubling ZIP's and 7z's progress
  totals.
- **Tests**: Disk `DuplicateTests` and bulk on five volume types; per-package duplicate tests with forced orderings;
  NativeArchives' collision matrix (6 formats × 7 cases × 3 modes, on the boot volume and four images), full-volume
  matrix (9 formats, beside and `-d`, 16 MB APFS and 8 MB/256 KB exFAT), read-only matrix; SDK-shaped bulk tests against
  each reference tool's manifest, deliberate differences listed.
- **Timings** (SDK-shaped set, `nunarchive -d` against the reference tool, hyperfine mean of 5, idle M1 Max,
  `~/Scratch/step7-timing.noindex/`):

  | Archive | Ours | Reference |
  |---|---:|---:|
  | `sdk.aar` | 585 ms | `aa extract` 981 ms (1.7x) |
  | `sdk-ditto.zip` | 544 ms | `ditto -x -k` 4,845 ms (8.9x), `unzip` 2,279 ms (4.2x) |
  | `sdk-zip-ry.zip` | 359 ms | `ditto -x -k` 1,425 ms (4.0x), `unzip` 1,319 ms (3.7x) |
  | `sdk.tar.gz` | 531 ms | bsdtar 4,455 ms (8.4x; it compresses the `UF_COMPRESSED` files again, ours are written plain) |
  | `sdk.cpgz` | 363 ms | `ditto -x` 4,105 ms (11.3x) |
  | `sdk.7z` | 427 ms | `7zz x` 958 ms (2.2x) |

- **Left**: tar's `UF_COMPRESSED` isn't used to choose storage (bsdtar's difference above); NativeAEA's pax xattr
  records cost ~5 mallocs an item (SDK tar.gz 40 K); one 7z `-d` full-volume run of six failed the retry once (not
  reproduced; the test now records free bytes); a signed build of the app needs the "Mac Development" certificate back.
