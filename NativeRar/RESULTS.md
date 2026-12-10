# NativeRar: results

RAR5 archives in Swift (Writeups/RAR-Plan-2026-12-09.md, step 3, RAR5 part): the container, volumes, checksums,
encryption parsed, and extraction through Disk, decoding with BytesCompression's `RAR5Decoder`. M3 Ultra (32 cores),
macOS 27.2, Xcode 27.3's toolchain (Swift 6.4.4); unrar 7.30 beta 2 (`TestData/rar-references`) and unar 1.10.7
(Homebrew) as references.

**Times are provisional**: other agents built and benchmarked throughout (load averages 5–7 on 32 cores when these
rows and unrar were timed; the parallel rows' CPU times moved 4–8x between runs), and the decoder was being changed
under this package. The instruction counts are the firm figures, with mallocs and the comparisons with unrar's and
unar's output.

## What's there

| Part | Files | Notes |
|---|---|---|
| Container | `Headers.swift`, `Encryption.swift`, `Catalog.swift`, `RarArchive.swift` | Signature (at the start or within 4 MiB: self-extractors), header CRCs and 2 MiB sizes, main/file/service/crypt/end headers, extra records read as unrar reads them (fields up to the header's end), names cut at a NUL or invalid UTF-8, versions as `name;N`, links, file copies, owners, times to the nanosecond, the `CMT` comment; RAR 1.5–4 refused (`unsupportedVersion`) |
| Volumes | `Volumes.swift` | Both naming schemes (`.partN.rar`; `.rar`, `.r00`, …, `.s00`, `.a00` after `.999`), the first found from any volume (a first volume may be `.exe`), each mapped once; number, solid flag, and split continuation checked; per-part packed checksums |
| Data | `DataReader.swift`, `Streams.swift`, `ContentSource.swift` | Stored files from the mappings (checked per packed part); compressed through one reused `RAR5Decoder` per worker; CRC-32 or BLAKE2sp (preferred when both) checked; as unrar, never a size check: the checksum decides |
| Extraction | `Extraction.swift`, `Planning.swift` | Native7z's shape over Disk's `Extraction.run`: small files decoded by the writers, solid streams and large files by stream workers into chunks, decoders' windows from a budget; older versions skipped, unsafe links skipped, hard links as hard links, file copies as Disk's planned copies (`Planner.fileCopy`: made from the destination after the writers, before the hard links), targets and names resolved as unrar's `ConvertPath` |

Encryption: AES-256-CBC with PBKDF2-HMAC-SHA256 isn't implemented. Its parameters are parsed (`EncryptionParameters`);
`Decryption.unavailable` is where it slots in, giving `passwordRequired` without a password and
`unsupportedFeature("encryption (AES-256-CBC) of …")` with one; headers encrypted fail at open.

## Tests (`swift test`: 50 tests in 10 suites pass, the 4 bulk tests skipped; `BULK_TESTS=1 swift test -c release`: all 50 run and pass; one known issue recorded, below)

`TestData/rar-samples` has 373 RAR5 samples (of every project's test suite) with unrar 7.30's `t` verdict on each.
Every one is opened, listed against `unrar lt`, and verified against the verdict:

| unrar's verdict | NativeRar | Samples |
|---|---|---|
| ok | verifies | 197 |
| warning: only the end header missing | verifies | 2 |
| bad password (encrypted files) | opens; files fail `passwordRequired` | 69 |
| bad password (encrypted headers) | `passwordRequired` at open | 74 |
| crc (a header's) | `invalidHeader` | 20 |
| crc (a file's) | `crcMismatch` 2, `hashMismatch` 2 | 4 |
| crc "in the encrypted file" | `passwordRequired` | 1 |
| fatal: dictionary over the limit | `dictionaryTooLarge` (rar7 6 GiB) | 1 |
| no files / warning / open (damaged, missing volume) | `invalidHeader` 2, `truncated` 2, `missingVolume` 1 | 5 |

- **Extraction against unrar and unar** (`TestData/rar-extractions`, TestDataGenerators/make-extractions.sh): the 133
  samples unrar extracts with exit 0 (first volumes), extracted and compared item by item: contents identical to
  unrar's tree for all 133, modification times equal to unrar's, modes equal to unar's; 10 samples differ from unar
  for the reasons below. Again with the stream workers forced (4 KiB chunks, 32 KiB of decoding memory, 2 decoders):
  133 identical. Unsafe links (3 samples) leave unrar's tree with the unsafe links skipped; `appliesUnixModes` gives
  unrar's modes (4 samples).
- **Volumes** (4 sets: 1- and 2-digit numbering, BLAKE2sp, solid): opened from every volume; every volume missing in
  turn from every other; out of order; a foreign volume; old names (`.rar`, `.r00`, `.r01`); `.part1.exe`; a flipped
  byte in a split file's data (its part's checksum).
- **Hostile**: every cut and every flipped byte of 2 samples each (fast), of 9 (bulk, three seeds); each fails cleanly
  or verifies with the original's data. A byte flipped inside a header gets its header's CRC recomputed, so the
  header itself is parsed (at least a quarter of those archives must still open). RAR4 refused; SFX found; hand-made headers; names' UTF-8 prefix against
  `String(validating:)` over every 2-byte sequence and every 3/4-byte lead and second byte (broken once to see it fail).
- **Corpora** (bulk): the solid 1.78 GB file and the 7-volume set verify.

### Differences from unar, and why

| Sample(s) | unar | NativeRar (as unrar) |
|---|---|---|
| rar5-links, rar5_hardlink, rar5-hlink, rar5_unicode, rar5-dups | hard links and file copies as symbolic links | hard links, copies |
| rar5-links-hostile | Windows links and junctions as empty directories | symbolic links with unrar's conversion (`\??\` dropped, `\` → `/`), unsafe ones skipped |
| bad_tables, solid_window_grow, solid_window_history | fails or differs | decodes as unrar 7.30 (byte-identical, checksums pass) |
| rar5-subdirs | NFD names | names as stored (NFC) |
| every sample with times | seconds | nanoseconds (unrar's) |
| Unix modes | ignored: 0666/0777 less the umask | the same by default; `appliesUnixModes` applies them as unrar does |

## Benchmarks (`swift package --disable-sandbox benchmark`; baselines `nativerar-initial`, `nativerar-review-fixes`, `nativerar-review2-fixes`)

`TestData/rar-corpora`: `zenodo-rar5-solid` (189 MB holding one 1.78 GB VTK file, solid, 32 MiB dictionary) and
`zenodo-rar5-multivolume` (7 volumes, 640 MB, 1,103 files in 437 MB, `-m5 -md=512k`). Every row stops at 5 s (1–3
iterations for the corpora); the codec rows are BytesCompression's. After the review's fixes (2026-12-10, compact
catalog, decoder budget, new stream tables; times provisional as above):

| Row | Instructions | Mallocs | Wall | CPU | Peak resident | Instructions, initial | Mallocs, initial |
|---|---:|---:|---:|---:|---:|---:|---:|
| Open-solid | 3.76 M | 11 | 0.16 ms | 0.16 ms | 10 MB | 3.75 M | 20 |
| Open-7volumes (from `part03`) | 89 M | 121 | 6.0 ms | 6.0 ms | 102 MB | 113 M | 27,119 |
| Verify-solid | 8.88 G | 16–42 | 0.86 s | 0.86 s | 234 MB | 8.90 G | 10 |
| Verify-7volumes | 37 G | ~7,000 | 0.16 s | 3.69 s | 684 MB | 40.0 G | ~6,900 |
| Extract-solid | 9.88 G | ~3,550 | 0.94 s | 1.09 s | 280 MB | 9.88 G | ~3,100 |
| Extract-7volumes | 47 G | ~18,000 | 0.83 s | 5.09 s | 732 MB | 49.0 G | ~18,000 |

unrar 7.30 `t -mt1` (`/usr/bin/time -l`, the same machine): the volume set 62.9 G instructions, 7.6 s; the solid file
15.7 G instructions, 1.96 s. NativeRar retires 37–43% fewer instructions.

**Read-ahead** (`DataReader.readAhead`, Disk's `MappedFile.willNeed`: `madvise(MADV_WILLNEED)` kept 32 MiB ahead of the
reader, pieces under 1 MiB skipped): cold-cache extraction of the solid VTK stream went from 1.6 s to 1.07–1.35 s; the
7-volume set's is unchanged. Warm-cache rows don't see it.

**Opening a volume set cold** (2026-12-10, later; `nunarchive -l` on fresh clones, three rounds): opening walks each
volume's headers, and each header is a page fault on a cold file whose position comes from the one before. sg2's 6,715
headers took 0.48 s cold against 0.021–0.024 s warm, a third of the whole expansion. `VolumeSet.ParsedAhead` now
predicts the set's other volume names from the opened one's, as the search tries them (new numbering, else old), and
maps and parses the volumes that exist concurrently. The search is unchanged: it takes a parsed volume where its path
and number match, and the rest are dropped. Cold opens: 0.25–0.28 s from `part01` or `part03`, warm unchanged.
Expansions through the app and `nunarchive`: 1.41–1.42 → 1.17–1.25 s.

The review found the first version unbounded. It parsed every name that existed, so 33 non-member `sg2.part08…40.rar`
took 0.94 s and 724 MB (against 0.47 s), and on volumes that `MappedFile` copies (exFAT, network) each was copied.
Opening from the middle of a set without `part1` also predicted every volume at the wrong number. Now batches start
at 4 and double up to the core count, stop after a volume that fails, has another number, or ends the set, and nothing
is predicted when the only first volume is the opened one. Cold:

| Case | Before | Bounded |
|---|---|---|
| sg2 | 0.46 s | 0.275 s |
| sg2 plus 33 non-member successors | 0.47 s | 0.28 s |
| sg2, no `part1` / a `.exe` first | 0.08 / 0.46 s | 0.08 / 0.46 s |
| sg2, volume 2 foreign or truncated (an error either way) | 0.08 s | 0.17–0.25 s (one batch of 4) |

The review's 321 crafted directories (each volume missing, foreign, truncated, empty, a directory, unreadable;
swapped; old and new names mixed; self-extractors; links) give the same volumes and errors as before, on 2,149
opens. Reading all 640 MB cold takes 0.10–0.12 s, so the walk is
still latency-bound. Asking for whole volumes at open (`willNeed`) would come close to that, but it would read every
byte even to list the set: left out.

Malloc thresholds (`Thresholds/`): Open-* and Verify-solid, the deterministic rows. Opening allocates nothing per entry
now (121 mallocs for 1,103 entries: the catalog's arrays, reserved from the first pass's counts). Verify-solid's 16
mallocs for 1.78 GB (425 chunks of 4 MiB) is the check that nothing allocates per chunk or per block; the process's first
verification adds 26 once (the budget's types on first use), so its p90 threshold is 42. The parallel rows' counts move
by thousands between runs (task interleaving), so they have none.

Open-7volumes was 363 M instructions before names' UTF-8 check stopped calling `String(validating:)` per scalar (an
unspecialized generic, metadata lookups each time): −69%.

## Review fixes (2026-12-10)

An adversarial review's probe (hand-made archives with valid CRCs) found nine defects; each is fixed, with a test in
`RobustnessTests` that failed with its fix broken. Before and after, the probe's own counts (instructions of the
operation, peak resident memory of the process):

| Probe | Before | After |
|---|---|---|
| `time-trap`: a Windows FILETIME of 2^63 | trap opening the archive (and when scanning siblings for a first volume) | opens (year 30828); overflow-free conversion |
| `huge-claims 400`: files claiming 2 TiB, 53 bytes each | 27.5 G, 3,277 MiB | 0.59 G, 39 MiB (tables: chunk boundaries arithmetic, state only for published chunks) |
| `windows 4`: 1 GiB dictionaries, verified | 5.14 G, 4,110 MiB | 5.10 G, 1,106 MiB (decoder memory budget, 1 GiB) |
| `short-files N`: files of a stream ending at once | 20k files 17.0 G (80k: 106 G, quadratic) | linear: 5k 2.7 G, 10k 5.3 G, 20k 10.8 G, 40k 21.7 G, mostly the kernel making the files (20k: 0.13 s user) |
| `exists-stop`: Disk fails at once on a 1.78 GB stream | 8.45 G decoded anyway | 0.027 G (a stream with no live file is abandoned) |
| `cancel-verify 100` | returned `[]` (intact) | throws `cancelled`, checked once per buffer |
| `copies N`: copies of a solid stream's last file | +0.69 G per copy (the stream decoded again) | 1.350 G with none, 1.367 G with 4 (a hard link, then a clone) |
| `empty-copy`: a compressed empty file with no data | `insufficientData`, its copy failed | verifies, extracts both (the decoder given empty input) |
| `tiny-headers 1000000`: 17 MiB of headers | 5.34 G, 1,194 MiB | 2.90 G, 161 MiB (catalog: 88-byte records, names in one arena) |

Decisions:

- **Output past a file's size** (the decoder writes a filtered block whole, and finishes at a write point): cut at the
  size, as unrar's `UnpWriteData` writes; the rest is decoded and dropped, not checksummed, so a solid stream's next
  file continues where unrar's does. A file of unknown size isn't cut.
- **Copies** (superseded below: Disk's `Planner.fileCopy`): planned as Disk hard links to their source's path (Disk claims the path, settles duplicates and existing
  items, keeps it within the destination, copies where links are refused); after the extraction each one still linked
  to its source, made by this extraction (its ctime after the start), is replaced by a clone (`clonefileat`, else
  `fcopyfile`) with the copy's own mode and times, and its directory's times put back. Proposed for Disk:
  `Planner.fileCopy(_:ofPath:metadata:tag:)`, made in its copy pass.
- **Decoder memory** (superseded below: the overrun counted per file): a stream's share is its window as far as its output reaches (`min(dictionary, total + 8 MiB)`,
  plus 1 MiB), granted in stream order (as the chunk pool's reservations); one needing more than the budget runs alone.
  Writers' files of unknown size take theirs from a second budget of the same size (a writer waiting on the workers'
  could hold up the files they need written).
- **Known issue**: a file skipped as an existing item (`existingItems = .skip`) still has its stream decoded: Disk's
  `FileOutput` takes the writes as no-ops without telling the source. Proposed: `FileOutput.isSkipped` (or `write`
  throwing a skip), so a source can stop. Recorded as a known issue in `RobustnessTests.abandonedStream`.

Tests fixed: header flips recompute the header's CRC (the old ones never got past it); `packedChecksum` expects only
`packedChecksumMismatch` for the damaged volume; `cancellation` requires the extraction to fail with `cancelled`
(before it starts, and from the planning task); `SampleTests.entries` runs over the samples that open with a listing,
skipped visibly by `.enabled(if:)` without them.

## Second review's fixes (2026-12-10)

A second review, of the first one's fixes, confirmed seven defects. Each is fixed, with a test that failed with its fix
broken; the probes, before and after, against unrar 7.30 `-mt1`:

| Probe | Before | After | unrar |
|---|---|---|---|
| `window 8 64 11 64 1`: 8 solid streams, 256 MiB dictionaries, 64 files each declaring a byte and decoding ~4 MiB; 64 MiB budget, verify | 63 MiB granted, footprint +1,816 MiB | each stream alone (265 MiB granted), +291 MiB | `t` 270 MB |
| the same, extract (`… 64 0`) | | +304 MiB | |
| `window 8 64 11 1024 1` / `… 0`: a 1 GiB budget, verify / extract | 72 MiB granted, ~2 GB | 795 MiB granted (three streams), +851 / +827 MiB | |
| `copy-hardlink`: `a`, copy `c`, hard link `c` → `a` (keepLast; and the keepFirst order) | `c` separated | `a` and `c` one inode | one inode |
| `skip-linked`: the user's `c` hard-linked to their `a`, `existingItems = .skip` | `c` replaced (600, mtime 3e6) | untouched, still linked | |
| `copy-twice`: two copies at `c`, keepLast | first copy's mode and mtime | last's (600, 3e6) | last's |
| `copy-dup`, `copy-dup-bad`: `a`, copy `c`, a later `a` | `c` kept the old inode with `a`'s mtime | `c` its own file, its own mtime (2e6) | the same |
| `copy-readonly`: a copy in a 0555 directory | `d/c` left a hard link | a copy (directory modes come last) | fails, "Permission denied" (exit 9) |
| `copy-simple` on a FAT image | the source's mtime | the copy's own | |
| `link-to-copy`: `h` a hard link to copy `c` of `a` | `h` linked to `a` | `h` linked to `c` | linked to `c` |
| `copy-of-link`: a copy of a hard link's path | `missingLinkSource` | copied | copied |
| `copy-names`: targets `./a`, `/a`, `d/../a` (copies and hard links) | failed | resolved | resolved |
| `copy-backslash`: a Windows archive's `d\f` targets | failed | resolved | resolved |
| `redir0`: a redirection record of type 0 on a solid file | `f1` failed (`invalidValue`), listed `linkTarget "x"` | all three extract | all three |
| `redir6`: a redirection of type 6 | `f1` failed (`invalidValue`) | `f1` fails `unsupportedFeature("a redirection of unknown type 6")`; `f0`, `f2` extract | "Unknown extra field", `f1` skipped, exit 0 |

Decisions:

- **Decoder memory**: the decoder can run each file to its next write-out past the file's end (about 4 MiB, up to a
  filtered block more), into its window, and a solid stream builds that up file by file. A stream's share is now
  `min(dictionary, Σ (size + 8 MiB))` plus 9 MiB (the decoder's two 4 MiB filter blocks and its tables), the whole
  dictionary when a size is unknown. No decoder API was needed. Measured in the bulk test with the reviewer's archive:
  the pages the decoders' windows hold (BytesCompression maps windows of 9 MiB or more as untagged anonymous memory,
  so they're told apart from malloc's and files', and other tests' memory doesn't count, as it does in the process's
  footprint: 3–4 GB of it in the bulk set), under 640 MiB, and 1,758 MiB with the old formula. The fast test checks
  the share.
- **Copies are Disk's**: `Planner.fileCopy(_:ofPath:metadata:tag:)` (new) claims the copy's path as a file, with the
  duplicates and existing-items policies applying to it like any file's. Disk's copy pass makes it after the writers,
  from the destination's source item (`fcopyfile`, data only), with the copy's own mode, times, and flags, before the
  hard links. A hard link to a copy's path links the copy; a copy of a hard link or copy copies what that resolves to;
  a copy of a symbolic link is refused (as unrar). NativeRar's link-then-separate post-pass (`Copies.swift`) is gone.
- **Targets and names as unrar's `ConvertPath`**: hard links' and copies' targets get `\` → `/` (any host, as
  `SlashToNative`), then everything through the last `/../` dropped and leading `.`/`/` runs and `//server/share/`
  skipped, then Disk's sanitizing. Entry names get the same `ConvertPath` (a name that only lost leading `./` isn't
  `adjusted`). `copySource(of:)`/`contents(of:)` use an index built once (by destination, binary-searched by position),
  not a backward scan.
- **Redirections**: type 0 (`FSREDIR_NONE`) is no redirection. Types 6 and up fail their file with `unsupportedFeature`
  (unrar warns and skips it, exit 0; NativeRar reports it as a failure rather than succeed with a file missing);
  their data isn't part of the solid stream, as in unrar.
- **Small decoding memory**: `decodingMemory` under two chunks makes the chunks smaller (`chunkSize` ≤ half of it, 4 KiB
  at least) instead of the pool's 2-chunk minimum exceeding it.
- **Writers' decoders** (files of 8 MiB or less alone in their stream, decoded by the writer) are outside
  `decoderMemory`, at most 26 MiB each: documented on the option.

Differences left, from unrar:

- `link-to-copy` with modes: unrar applies the hard link's attributes to the shared inode (`c` and `h` 644, the link's);
  NativeRar's hard links take no attributes (Disk's `hardLink` has no metadata), so they keep the copy's (600).
- A name that converts to nothing (`a/..`) fails as an unsafe path; unrar extracts nothing for it, silently.
- `fcopyfile` copies data; it doesn't clone (a clone would carry the source's flags and ACL).

Tests: `CopyTests` (new, 8 tests: copies of replaced files, a copy and a link at one path in both orders, copies twice,
links and copies of each other, targets as unrar, `.skip` with linked items, a read-only directory, redirection types 0
and 6); `RobustnessTests.solidOverrun` and `RobustnessBulkTests.solidOverrunWindows`. `claimedSizes` now measures
what the extraction's layout allocates (`malloc_zone_statistics` around making it: a byte per chunk in each table
showed 336 MB against the 64 MiB bound). Disk: `FileCopyTests` (7). `StreamTable.fileFailed`/`fileFailures` (unused)
are removed.

Benchmarks after these fixes (baseline `nativerar-review2-fixes` against `nativerar-review-fixes`; times provisional
as above): instructions and mallocs unchanged within rounding (Open-solid 3.76 M → 3.46 M; Extract-solid 9.88 G →
9.85 G; Verify-7volumes 37 G and 6,987 mallocs both). Open-7volumes' peak resident is 123 MB (was 102 MB), with the
same 89 M instructions and 121 mallocs. A first run caught a regression: each stream's share now includes the
decoder's 9 MiB, so every stream exceeded the size under which a worker keeps its decoder (`keptWindow`, 8 MiB).
Verify-7volumes then made a decoder per file: 27,000 mallocs, +2.7% instructions. `keptWindow` is now compared with
the window part of the share.

### Disk's copy pass, reviewed (2026-12-10)

A review of Disk's new copy pass found three defects, each fixed in Disk with a test in `FileCopyTests` (and
`CopyTests` for NativeRar) that failed with its fix broken:

| Probe | Before | After | unrar |
|---|---|---|---|
| `rar-copyoflinktocopy`: `a`, copy `c` of `a`, hard link `h` → `c`, copy `d` of `h` | `d`: "Open c: No such file or directory" (3 of 3; the extraction stops) | `d` its own file, `A`, mtime 3e6 (APFS, exFAT) | the same |
| `rar-forward`: copy `c` of `a`, then file `a` | `c` = "later", no failure | `c` fails `missingLinkSource` (as `contents(of:)`) | exit 6, "You need to unpack the entire archive" |
| `forward-race`, `forward-race2`: a copy of a later copy | ENOENT 4 of 4 / copied whole 5 of 5 | fails, "a copy of y, which a later entry makes" | |
| `fifo`: the user's FIFO at a copy's source, `.skip` | blocked in `open`, uncancellable | fails at once (not a file) | hangs |

- A copy's source is resolved when the copy is planned, a link to a copy included (`HardLinkRecord.linkedCopy`):
  copies are made in parallel, so none reads another.
- A copy of a path with nothing planned may copy a file already in the destination (unrar's), but fails if a later
  entry makes one there (checked before the copy pass); NativeRar fails it earlier, as `missingLinkSource`, when the
  archive has only later entries at the path.
- Copy sources are opened `O_NONBLOCK` (a regular file reads the same); `copyRefusedHardLink` shares the open.
