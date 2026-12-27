# NativeRar: results

RAR5 archives in Swift (the RAR work's step 3, RAR5 part; "Open items" at the end): the container, volumes, checksums,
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

## Tests (`swift test`: 59 tests in 15 suites pass, the bulk tests skipped; `BULK_TESTS=1 swift test -c release`: all 59 run and pass; one known issue recorded, below)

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
`zenodo-rar5-multivolume` (7 volumes, 640 MB, 6,714 files and a folder in 2.66 GB, each file ~396 KB, not solid,
CRC-32, 6 files split across volumes, `-m5 -md=512k`; corrected 2026-12-11: earlier text said 1,103 files in 437 MB). Every row stops at 5 s (1–3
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
now (50 mallocs for 6,715 entries in 7 volumes: the catalog's arrays, reserved from the first pass's counts). Verify-solid's 3
mallocs for 1.78 GB (425 chunks of 4 MiB) are the check that nothing allocates per chunk or per block; the process's first
verification adds 17 once (the runtime's type records), so its p90 threshold is 20. The parallel rows' counts move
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
  size; the rest is decoded, so a solid stream's next file continues where unrar's does. A file of unknown size isn't
  cut. (Corrected 2026-12-10, below: unrar's `UnpWriteData` caps only the window's bytes at the size; a filtered block
  goes out whole through `UnpWriteBuf`, and unrar writes and checksums it. NativeRar now checksums it too, and still
  writes only the size.)
- **Copies** (superseded below: Disk's `Planner.fileCopy`): planned as Disk hard links to their source's path (Disk claims the path, settles duplicates and existing
  items, keeps it within the destination, copies where links are refused); after the extraction each one still linked
  to its source, made by this extraction (its ctime after the start), is replaced by a clone (`clonefileat`, else
  `fcopyfile`) with the copy's own mode and times, and its directory's times put back. Proposed for Disk:
  `Planner.fileCopy(_:ofPath:metadata:tag:)`, made in its copy pass.
- **Decoder memory** (superseded below: the overrun counted per file): a stream's share is its window as far as its output reaches (`min(dictionary, total + 8 MiB)`,
  plus 1 MiB), granted in stream order (as the chunk pool's reservations); one needing more than the budget runs alone.
  Writers' files of unknown size take theirs from a second budget of the same size (a writer waiting on the workers'
  could hold up the files they need written).
- **Known issue, fixed 2026-12-26**: a file skipped as an existing item (`existingItems = .skip`) still had its stream
  decoded, as Disk's `FileOutput` took the writes as no-ops without telling the source. `FileOutput.isSkipped` says so
  after a write: `ContentSource` stops reading a skipped file's data there, and a stream whose files are all skipped or
  done isn't decoded further (`RobustnessTests.abandonedStream`, `exists-skip`; what later files need of a solid stream
  still is: `skippedInASolidStream`). Such a file's checksum wasn't checked, so it doesn't prove a password.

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

## The decoder's shape (2026-12-10; Apple M3 Ultra, macOS 27.2.1, Swift 6.4.4)

BytesCompression's `RAR5Decoder` took the decoders' common shape (`BytesCompression/ARCHITECTURE.md`,
"Decoder shape"), and NativeRar's readers moved onto it:

- **One decoder per reader, reset per file.** `RAR5Decoder(maximumDictionarySize:)` once; `reset(for: RAR5Parameters,
  solid:, decodedSize:)` per file (`RAR5Parameters(compressionInfo:)` reads the header's field, and the catalog's
  dictionary check uses it); `releaseMemory()` gives the window back where NativeRar used to make a new decoder (three
  places: a worker's release, a writer slot's end, `verify`'s reader), and a solid file after it throws `invalidValue`.
- **It ends by itself.** The decoder returns `.finished` at the stream's last block without `.finish`; `DataReader`
  passes `.finish` only at its input's end. Its stall counters are gone: a call given input or room makes progress
  unless it returns `.needsInput` with less than a unit left.
- **Bounded calls.** `DataReader` feeds the decoder 4 MiB slices of a volume's packed data (`inputSlice`), so a
  cancellation check comes at least that often.
- **Dictionary limit on every path.** `RarExtractionOptions.maximumDictionarySize` (4 GiB default) reaches `extract`,
  `verify`, and `contents(of:maximumDictionarySize:)`; the decoder's `limitExceeded` (thrown before any window is made)
  becomes `dictionaryTooLarge(name, size)`. Test: `DictionaryLimitTests`.
- **Output past the size is checksummed, not written** (unrar parity, the correction above; the "not written" half
  was wrong, and is corrected in "Overrun: give what the checksum covers", below). The decoder writes a
  filtered block whole even past `decodedSize`; `DataReader` moves those bytes out of the file's output into an
  `Overrun` (CRC-32 combined with `CRC32.combine`; for BLAKE2sp, which can't be combined, the bytes, at most 16 MiB,
  else `unsupportedFeature`), and the file's check covers size + overrun. Stream workers hand a file's overrun to the
  writer through the stream table. `OverrunTests` (a 10-byte file whose stream produces 60): unrar 7.30 beta 2 (`t
  -mt1`) says "All OK" for archives whose stored CRC-32 or BLAKE2sp covers all 60 bytes and "checksum error" for ones
  covering the 10; NativeRar now agrees on all four (verify, `contents(of:)`, extraction with and without decoding in
  writers), and writes 10 bytes where `unrar p` writes 60.

Benchmarks, interleaved (old, new, old, new; baselines `ab-old-1`/`ab-new-1`/`ab-old-2`/`ab-new-2` in the session's
snapshots, `decoder-shape-old` → `decoder-shape-new` here). Instructions don't move; an earlier, non-interleaved run's
+0.9% (Extract-solid) and +2.2% (Extract-7volumes) were run-to-run variation (old 9.924 G and 9.932 G, new 9.924 G and
9.915 G):

| Benchmark | Instructions, old | new | Mallocs, old | new |
|---|---|---|---|---|
| Verify-solid | 8.944 G, 8.942 G | 8.942 G, 8.944 G | 16 | 15 |
| Verify-7volumes | 37 G | 37 G | 6,987 | 6,991, 6,987 |
| Extract-solid | 9.924 G, 9.932 G | 9.924 G, 9.915 G | 3,529, 3,549 | 3,545 |
| Extract-7volumes | 46 G | 46 G | 18,000 | 18,000 |

## Shared primitives and Bytes' cursor (phase C1, 2026-12-10; Apple M3 Ultra, macOS 27.2.1, Swift 6.4.4)

The shared extractor shape's NativeRar items (`NativeArchives/ARCHITECTURE.md`): NativeRar's own machinery replaced
by the shared kind.

- **BytesAsync**: the chunk pool is `AsyncSegmentBufferPool`; the stream workers' and the verifier's loops are
  `forEachClaimed` (claiming after cancellation, as before; one stream runs on the calling task); planning beside the
  workers is `withBackgroundWork`; the decoder budget is `AsyncOrderedByteBudget` (every ticket acquired or passed;
  a cancelled verifier worker passes the rest), the writers' windows `AsyncByteBudget`. The probe's
  `largestDecoderMemory` is the larger budget's `largestHeld`, so `RobustnessTests.decoderMemory` is unchanged.
- **Disk**: `WriterLocal` holds each writer's reader and buffer (made on its first decoded file); `MappedFile.ReadAhead`
  the read-ahead; `Extraction.run(…mappingDisk:)`, `EntryError.flattened`, `ExpectedWork` the driver's tail; `.umask`
  permissions (Disk takes the umask; the modes are unchanged); `EntryTimes` and `Timestamp(windowsFileTime:)`; tests
  take `.diskLifetimes` from `DiskTesting`. Options embed `disk: ExtractionSettings` (no default moved).
- **Headers on `LittleEndianBytesReader`**: a section per header, vints as `.leb128(truncatingOverflow: true)` (unrar's
  `GetV`), Bytes' CRC-32; the volume ending inside a header or its data is `truncated`, a field past its header
  `invalidHeader`, with the old messages. Owner names are their bytes up to a NUL, at most 255 (unrar's
  `UnixOwnerName`), looked up by bytes.
- **Checksums**: piece checks and BLAKE2sp hashes are 32-byte inline values (no array per part or per entry);
  `DataChecksum` is an enum ready for MAC'd checksums (unrar's `ConvertHashToMAC`, unexercised until decryption).

**The same output, old and new**: a dump of everything NativeRar makes of each of the 978 archives in `rar-samples` and
`rar-corpora` (open errors, every entry's fields, each file's SHA-256 or error, `verify`'s failures, an extraction's tree
with modes and data), and of every cut and every flipped byte (header CRCs fixed) of 9 small samples: 7,114 cases,
identical but for the times of entries that have none (the extraction's) and for owners (by design). A reviewer's fuzzer
comparing the two header parsers over 1.8 M generated volumes found no difference outside owner records.

Instructions, old and new built side by side and run interleaved twice (`proc_pid_rusage`, the fewest of 20 opens or 2
verifications); mallocs from the benchmarks (`c1-before` → `c1-after`, and a rerun):

| Row | Instructions, old | new | Change | Mallocs, old → new |
|---|---|---|---|---|
| Open-solid | 3.245 M, 3.263 M | 3.261 M, 3.243 M | 0% | 11 → 11 |
| Open-7volumes | 80.85 M, 81.04 M | 76.54 M, 76.51 M | −5.5% (the cursor) | 191 → 191 |
| Verify-solid | 8.9433 G, 8.9459 G | 8.9458 G, 8.9467 G | +0.02% | 15 → 12 |
| Verify-7volumes | 37.134 G, 37.135 G | 37.139 G, 37.143 G | +0.02% | 6,991 → 6,955 |
| Extract-solid | 9.932 G (benchmark) | 9.904–9.926 G | 0% | 3,543 → 3,512–3,721 |
| Extract-7volumes | 46 G | 46 G | 0% | 18,000 → 18,000 |

`Tools/calls --callee 'swift_allocObject|swift_allocBox|swift_task_alloc'` on the writers' paths (`write`,
`writeDecoded`, `writeStored`, `writeStreamed`), planning (`plan`, `planEntries`), and `StreamWorkers.decode`: the same
sites as before; only once-per-run setup moved. Open-7volumes' 191 mallocs were over its threshold (121) before this
change. Times weren't compared: other agents' builds kept the load at 4–24.

Tests: 58 (owner records against `unrar lt`, typed unsupported payloads, modes with and without special bits added),
one known issue. The bulk set fails 4 flips of `rar5_multiple_files_solid` (seeds 2 and 3): a flipped size makes a
file shorter, and the checksum, which covers the decoder's overrun past the size (unrar's rule, the overrun change
above), still matches, so `contents(of:)` returns the shorter data unflagged. The code before this change does the same
on those archives (the dump above); it predates C1 and is left for the overrun's owner to decide. (Fixed: the next
section.)

## Overrun: give what the checksum covers (2026-12-10; Apple M3 Ultra, macOS 27.2.1, Swift 6.4.4)

The 4 bulk flips above, investigated. Committed HEAD (26c0059) passes `HostileBulkTests` (a worktree of it, `BULK_TESTS=1
swift test -c release`): it hashed only the stated size, so each shrunk file failed `crcMismatch`. Today's overrun
change (the decoder's shape, above) made them verify, and returned them short.

- **The flips**: `multiple_files_solid` seed 2, bytes 36, 457, 526, and seed 3, byte 36, each shrink one file's size
  (4096 → 3712, 384, 128, 1408; header CRC fixed). Each file is a filtered block, which the decoder writes whole: the
  bytes past the shrunk size come out of it.
- **unrar 7.30 beta 2** (`TestData/rar-references/unrar`): `t` and `t -mt1` say "All OK" for every file of all four;
  `p` and `x -mt1` write each shrunk file's 4096 bytes, identical to the original's.
- **Where each stops and what it hashes**: the same. unrar's `Unpack5` decodes these small files to their last block
  (the `WrittenFileSize > DestUnpSize` check runs only at a write border); `UnpWriteData` writes window bytes up to the
  size, `UnpWriteBuf` writes the filtered block whole, and `UnpWrite` hashes exactly what it writes. RAR5Decoder stops
  and emits the same bytes (`writeArea` caps window bytes; `emitPending` doesn't), and NativeRar hashed all of them.
- **The cause**: what was hashed wasn't what was given. NativeRar gave the size's bytes and vouched for them with a
  checksum over the size plus the overrun: the checksum matched bytes the caller never got. unrar writes everything it
  hashes, so its file is the original.
- **The fix** (NativeRar only; the decoder is unchanged): readers give the overrun after the size's bytes once the
  checksum over both matches. `Overrun` always keeps its bytes (at most 16 MiB; the decoder can produce under 8 MiB),
  `DataChecksum.check` hashes them for CRC-32 too (no `CRC32.combine`), `contents(of:)` appends them (as `unrar p`),
  extraction writes them after the file's data (`RarContentSource.finish`, both decoded paths). Disk takes them for a
  file planned without a size (one with no checksum: unrar's file, byte for byte); for a checksummed file, held to its
  header's size, Disk refuses them (`invalidMetadata`: more contents than the file's size) and the file fails and is
  removed. That is the one remaining divergence from unrar, which writes it whole; matching it needs Disk to take a
  file longer than planned. A comment shows only its size's bytes (unrar reads it into a buffer of that size).
- **Verdicts now**: verify and `contents(of:)` agree with unrar's `t` and `p` on the four flips and the crafted
  archives (`OverrunTests`, now with a third, unchecked case: unrar "All OK", `p`/`x` 60 bytes, NativeRar 60 bytes
  everywhere). Across every flip of the 9 hostile samples × 3 seeds that NativeRar opens (14,207 file verdicts against
  `unrar t -mt1`), the 4 overrun files agree; the ~90 remaining disagreements involve no overrun (names unrar prints
  differently, an unknown method mid-stream, a decoding error that ends NativeRar's stream where unrar's goes on): not
  investigated here.
- **Tests**: `HostileTests.shrunkSizeInASolidStream` (fast; the seed-2 byte-36 flip: verify passes, `contents(of:)` is
  the original, extraction fails `test1.bin` and writes the other three) fails before the fix (3 issues);
  `OverrunTests.checksumCoversTheOverrun` expects 60 bytes from `contents(of:)`, a failed checksummed extraction, and
  60 bytes extracted without a checksum. `swift test`: 59 tests in 15 suites pass (one known issue);
  `BULK_TESTS=1 swift test -c release` passes; BytesCompression's RAR5 suites, fast and bulk, pass.

Instructions (benchmark baselines, the histogram's minimum and maximum; the change is per file, off every loop):

| Row | `c1-before` | `decoder-shape-new` | `overrun-fix` |
|---|---|---|---|
| Verify-solid | 8.9448–8.9452 G | 8.9417–8.9440 G | 8.9448–8.9461 G |
| Verify-7volumes | 37.070–37.079 G | 37.055–37.070 G | 37.064–37.081 G |

BytesCompression's RAR5 rows (the decoder unchanged), minimum instructions `decoder-shape-new` → `overrun-fix`: Braid
208.23 M → 208.22 M, sg2 36.178 G → 36.185 G, VTK 8.4254 G → 8.4284 G (+0.04%), within noise.

(`c1-after`'s rows read 8.965–8.971 G and 37.64–37.70 G, above all three; the C1 section's interleaved counts show no
such step, so that baseline's run is the outlier.)

## 2026-12-11 sweep: everything since 26c0059 (baselines `sweep-before` → `sweep-after`; Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

A before/after sweep of the change set after 26c0059 (all of the above plus the shared primitives elsewhere): the full
suite in a worktree at 26c0059 and in a frozen copy of the working tree, one after the other. Judged by instructions
and mallocs only (Spotlight and another agent's tests were running). Every row is down: −2.2% to −3.8% decoding (the
bit register and Huffman builder), −4.8% and −7.8% opening (minimums: 89.43 → 85.13 M, 3.736 → 3.443 M). Mallocs flat
or down; syscalls −0.4% to −0.7%.

| Row (p50s, `Tools/bench-table`) | Instructions before | after | change | Mallocs before | after |
|---|---:|---:|---:|---:|---:|
| Extract-7volumes | 46 G | 45 G | -2.2% | 18 K | 18 K |
| Extract-solid | 9.924 G | 9.697 G | -2.3% | 3,555 | 3,509 |
| Open-7volumes | 90 M | 85 M | -5.6% | 191 | 191 |
| Open-solid | 3.738 M | 3.445 M | -7.8% | 11 | 11 |
| Verify-7volumes | 37 G | 36 G | -2.7% | 6,987 | 6,947 |
| Verify-solid | 8.948 G | 8.721 G | -2.5% | 16 | 12 |

Thresholds re-taken from `sweep-after` (`thresholds update sweep-after`, `mallocCountTotal` kept): `Open-7volumes`
121 → 191 (it already measured 191 before this change set, above), `Verify-solid` 42 → 25 (12 for a verification, 25
for the process's first: the budget's types now add 13, not 26); `Open-solid` stays 11. Tolerance ±16 as before.
`thresholds check` passes.

## Verifying and opening under earlier thresholds (2026-12-21; M3 Ultra 24P+8E, macOS 27.3, Swift 6.4.4)

`Verify-solid`'s p90 is the process's first verification (two iterations): 42 against a threshold of 25 taken
2026-12-11. `Open-7volumes` allocated 121 on 2026-12-10, then 191 and 168, and its threshold had followed it; `Open-solid`
was 14 against 10, within its tolerance. Every allocation was named with `Tools/allocations --history`; all are fixed in
code, and the thresholds only go down.

- **One worker verifies in order on the calling task** (`RarVerifier.verifyInOrder`: a single stream, or `maxDecoders`
  1): no claims, budget, batches, or per-worker results, which made 9 allocations a verification and 13 of the runtime's
  once-per-process type records. Memory follows the budget's rules for one holder: a share is given back before the next is
  taken, unless it covers the next (the PPMd model kept counted at its size). A stream whose model outgrows its share is
  verified again at once, with the share for the whole limit, rather than after the others. Streams are read from the
  catalog (`StreamFiles`), without arrays.
- **Volume names are made in place** (`VolumeSearch`, `VolumeSiblings`): every name tried had made arrays, a string, and
  paths, twice over (opening ahead, then searching). Now two name buffers and one path buffer serve all of them, a volume
  opened ahead is taken by its number without being asked for again, and what's opened ahead is one array (it was a
  dictionary and two arrays a batch). The new name functions gave the old ones' answers on 1.65 M random names.
- **Every open**: `KeyCache` is a struct around its cache, a volume's path and bytes share an array, a header is added
  without an array, and `streamStarts` is empty when nothing continues a stream.

| Row (p50; Verify-solid's first run in brackets) | Mallocs before | after | Syscalls before | after | Instructions before | after |
|---|---:|---:|---:|---:|---:|---:|
| Verify-solid | 12 (42) | 3 (20) | 15 (29) | 15 (29) | 9.120 G | 9.123 G |
| Verify-howfar-1thread | 15 (40) | 6 (19) | 6 (8) | 6 (8) | 17 G | 17 G |
| Verify-S3-1thread | 17 (41) | 7 (24) | 10 (11) | 8 (9) | 11 G | 11 G |
| Verify-MITgcm-1thread | 15 (39) | 6 (19) | 13 (14) | 13 (14) | 5.801 G | 5.805 G |
| Verify-7volumes (parallel) | 300 | 303 | 105 | 82 | 38 G | 38 G |
| Open-7volumes | 177 | 50 | 69 | 61 | 90 M | 89 M |
| Open-solid | 14 | 10 | 8 | 8 | 3.750 M | 3.744 M |
| Open-howfar | 14 | 10 | 8 | 8 | 312 M | 309 M |

Left in a verification: the decoder's tables, the 256 KiB buffer, and one outside `RarVerifier`. The first adds 17, once per
process: the machine's description (2), type records for `RawStorage`'s buffer (4) and `ExtractionProbe` (3), a task
allocator slab (1), and the rest in the runtime. Left in `Open-7volumes`: 2 per volume in Disk's `MappedFile`, a path per
volume, and 12 in the two `concurrentPerform`s.

Thresholds: `Verify-solid` 25 → 20, `Open-7volumes` 168 → 50, `Open-solid` 10 (met exactly), `Allocations-Open-howfar`
15 → 10, `Allocations-Verify-howfar-1thread` 42 → 19. The parallel rows have none: `Verify-7volumes` makes 303, against 206
on 2026-12-11 (not looked into here).

## Malloc/syscall round, phase B (2026-12-11; baselines `b-before` → `b-after`; Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load: counts only)

Attribution: `~/Scratch/malloc-round.noindex/rar/FINDINGS.md`. `b-before` already has phase A (Disk's allocation-free lane
jobs: Extract-7volumes 17.5 K → 7.4 K mallocs before anything here). It was taken from a clone of the package with the
original sources (the first attempt compiled edits made during its build).

- **Stream groups without an array per stream** (`StreamGroups`, `RarArchive.swift`): a counting sort over
  `streamStart(of:)` (an offsets array and a files array, a few allocations whatever the number of streams) replaces
  verify's `[[Int]]` plus `[Int: Int]` and extraction's `[Int: [Int]]` plus order: sg2's 6,714 one-file streams made
  6,714 arrays and ~28 growth steps. Verify takes each stream's window when its worker claims it (no `windows` array).
- **No no-op `madvise`s**: a writer's buffer `reuse`s only what its last fill gave back (`WriterKit.givenBack`; files
  under the 2 MiB resident floor, all of sg2's, never give any back), and a stream worker's chunk no longer `reuse`s a
  pool buffer, which is never given back.
- **`StreamTable.drop` returns freed buffers inline** (`Freed`, an `InlineArray<16, Int32>`: a table holds at most its
  reservation, `maximumLiveChunks` = 16, the pool's `maximumReservation` cap); `live` reserved once.
- **Opening**: a continuing file's name compared as spans in the volume check (no two arrays per volume); the
  candidate names tried without arrays; `volumes`/`volumePaths` one array (`ArchiveStorage.Volume`); the catalog's
  `checks` reserved (one per volume boundary at most) and `hashes` reserved at the first hash.
- **Disk clamps writers by the work**: `settings.expectedWork` set from the headers (the totals progress already used).
  No change on these rows (6,714 entries; 1.78 GB), fewer writers for small archives.
- The corpus description is corrected (above): sg2 is 6,714 files in 2.66 GB; the VTK file's dictionary is 32 MiB.

| Row | Mallocs before | after | Syscalls before | after | Instructions |
|---|---:|---:|---:|---:|---:|
| Open-7volumes | 191 | 168 | | | +1.2% |
| Open-solid | 11 | 10 | | | 0 |
| Verify-7volumes | 6,947 | 210 | | | 0 |
| Verify-solid | 10 | 10 | | | 0 |
| Extract-7volumes | 7,411 | 728 | 41 K | 30 K | 0 |
| Extract-solid | 692 | 266 | 3,557 | 2,937 | +3.3% (load; the per-chunk work is unchanged) |

Times aren't comparable (other agents building). Left: volume names derived once into one byte buffer and `fstatat`
against a directory descriptor (Open-7volumes → ~50), 8 MiB chunks (Extract-solid 266 → ~ −200 mallocs and syscalls;
needs a quiet-machine timing and solid archives of small files), verify without an output buffer (decoder shape),
thresholds (phase C).

## Malloc/syscall round total (2026-12-11; `sweep-after` → `round-after`, quiet machine; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

Phase B above plus Disk's allocation-free lane jobs and Bytes' `RawStorage` and waiter queues.

| Row | Metric | sweep-after | round-after |
|---|---|---:|---:|
| Open-7volumes | mallocs | 191 | 168 |
| Open-solid | mallocs | 11 | 10 |
| Verify-7volumes | mallocs | 6,947 | 206 |
| Verify-solid | mallocs | 12 | 10 |
| Extract-7volumes | mallocs | 18,000 | 672 |
| Extract-7volumes | syscalls | 41,000 | 34,000 |
| Extract-solid | mallocs | 3,509 | 267 |
| Extract-solid | syscalls | 3,543 | 3,157 |

Thresholds re-taken: `Open-7volumes` 191 → 168, `Open-solid` 11 → 10, `Verify-solid` 25 (unchanged: the process's first
verification). Extract-7volumes' time: `round-after` read 1,035 ms against 415 with two samples; two quiet reruns read
358–544 ms, so no change is claimed. Fast tests 59 pass (one known issue), bulk 4.

## Parallel verification's contended reference counts (2026-12-12; Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

howfar (RAR 4, 41,231 files) verified 20 times in one process (a release driver, `/usr/bin/time -l`), before and after:

| Run | Wall | CPU | Instructions | Cycles | Cycles/instruction |
|---|---|---|---|---|---|
| 1 thread, before | 30.29 s | 30.24 s | 331.5 G | 111.0 G | 0.335 |
| 1 thread, after | 30.00 s | 29.93 s | 330.6 G | 110.1 G | 0.333 |
| default workers, before | 2.51 s | 53.04 s | 331.8 G | 187.8 G | 0.566 |
| default workers, after | 1.55 s | 32.04 s | 330.7 G | 112.8 G | 0.341 |

Same instructions, 40% fewer cycles in parallel: cycles per instruction within 2.5% of one thread. `Tools/profile
--top-functions` on the parallel run put `swift_retain` and `swift_release` at 35% of every worker's samples (none on
one thread), and stacks from `sample` named the callers: `DataReader.readDecoded` and `ArchiveStorage.ppmdModel`
copying an `ArchiveStorage.Volume` (`archive.volumes[v].file` retains the `MappedFile` and the path's storage) once per
slice and once per stream. Twenty-four threads retaining the same few objects bounce their cache lines. The storage
now keeps `files` (the mappings) and `mappings` (their buffers) apart from the paths; `withBytes` makes its span from
the buffer and touches no reference count. Removing the per-file `let catalog = archive.catalog` copies (`start`,
`window`, the per-stream verify) changed nothing measurable but stays (it's the same hazard).

## Phase 5: verification against unrar and 7-Zip (2026-12-12; Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

Release `unwrap -t` (NativeArchives) against unrar 7.30 (`t -idq`) and 7-Zip's `7zz t` with its RAR codec
(`TestData/rar-references`; Homebrew's `7zz` has none), `Tools/compare-runs --rounds 2`, interleaved. Load average
8–13 from other agents' builds during the run: wall times are a few percent high; instructions and cycles hold.
Fastest wall of two, CPU time, instructions, cycles, peak memory.

One thread (`--decode-threads 1`, `-mt1`, `-mmt1`):

| Archive | unwrap | unrar | 7zz |
|---|---|---|---|
| howfar (41,231 files, LZ) | 1.56 s, 16.9 G, 5.64 G cycles, 15.5 MiB | 3.42 s, 26.5 G, 12.4 G cycles, 6.6 MiB | 3.00 s, 23.8 G, 10.9 G cycles, 16.0 MiB |
| MITgcm_c67k | 0.56 s, 5.67 G, 2.03 G cycles, 9.7 MiB | 1.09 s, 10.3 G, 3.96 G cycles, 10.8 MiB | 0.93 s, 8.68 G, 3.34 G cycles, 9.3 MiB |
| S3 (PPMd) | 1.17 s, 11.2 G, 4.24 G cycles, 10.3 MiB | 2.00 s, 21.0 G, 7.27 G cycles, 11.5 MiB | 1.63 s, 16.2 G, 5.91 G cycles, 9.3 MiB |
| code4bench (solid) | 3.87 s, 39.1 G, 14.1 G cycles, 9.2 MiB | 8.09 s, 53.5 G, 29.3 G cycles, 6.5 MiB | 7.70 s, 52.6 G, 27.9 G cycles, 7.4 MiB |

Defaults (each tool's own threads):

| Archive | unwrap (wall, CPU, cycles, peak) | unrar | 7zz |
|---|---|---|---|
| howfar | 0.11 s, 1.64 s, 5.82 G, 94.8 MiB | 3.63 s, 4.42 s, 15.8 G, 6.9 MiB | 2.99 s, 2.98 s, 10.9 G, 15.9 MiB |
| MITgcm_c67k | 0.09 s, 0.59 s, 2.15 G, 100.5 MiB | 1.14 s, 1.40 s, 5.02 G, 11.0 MiB | 0.92 s, 0.91 s, 3.35 G, 9.2 MiB |
| S3 | 0.07 s, 1.25 s, 4.34 G, 77.0 MiB | 2.04 s, 2.27 s, 8.29 G, 11.8 MiB | 1.62 s, 1.61 s, 5.90 G, 9.2 MiB |
| code4bench | 3.06 s, 3.92 s, 14.2 G, 38.7 MiB | 7.35 s, 8.21 s, 30.5 G, 6.8 MiB | 7.65 s, 7.64 s, 27.8 G, 7.4 MiB |

Single-threaded, unwrap takes 46–58% of unrar's time and 50–72% of 7zz's. In parallel it verifies independent
streams at once (neither tool does for RAR 4: their threads work inside one stream), so howfar takes 3% of unrar's
time; code4bench is one solid stream, which nothing splits. Parallel cycles now match one thread's (howfar 5.82 G
against 5.64 G; 9.61 G before the reference-count fix above).

## Final: verification against unrar and 7-Zip on a quiet machine (2026-12-12, after the lookahead order and the review's fixes)

Apple M3 Ultra (24 performance + 8 efficiency cores), macOS 27.2.1, Xcode's Swift 6.4.4; load average 3–4, no builds
running. Release `unwrap -t` against `TestData/rar-references/unrar t` and `7zz t`, `Tools/compare-runs` (3
interleaved rounds, code4bench 1), minimum wall; instructions and cycles per process; peak memory.

One thread each (`--decode-threads 1`, `-mt1`, `-mmt1`):

| Archive | unwrap | unrar | 7zz | Instructions (unwrap / unrar / 7zz) | Cycles | Peak memory |
|---|--:|--:|--:|---|---|---|
| howfar | 1.32 s | 3.12 s | 2.74 s | 17.1 / 26.5 / 23.8 G | 5.25 / 12.4 / 10.8 G | 15.5 / 6.6 / 15.9 MiB |
| MITgcm | 0.45 s | 0.99 s | 0.82 s | 5.91 / 10.3 / 8.68 G | 1.83 / 3.96 / 3.32 G | 9.8 / 10.8 / 9.1 MiB |
| S3 (PPMd) | 1.02 s | 1.84 s | 1.47 s | 11.6 / 21.0 / 16.2 G | 4.00 / 7.27 / 5.90 G | 10.2 / 11.5 / 9.3 MiB |
| code4bench | 3.50 s | 7.42 s | 7.07 s | 39.1 / 53.5 / 52.6 G | 12.9 / 29.2 / 27.8 G | 9.3 / 6.5 / 7.3 MiB |

Each with its default threads:

| Archive | unwrap | unrar | 7zz | Peak memory (unwrap / unrar / 7zz) |
|---|--:|--:|--:|---|
| howfar | 0.10 s | 3.37 s | 2.72 s | 96.7 / 6.8 / 15.9 MiB |
| MITgcm | 0.07 s | 1.07 s | 0.83 s | 101 / 11.0 / 9.2 MiB |
| S3 (PPMd) | 0.06 s | 1.91 s | 1.47 s | 80.1 / 11.8 / 9.3 MiB |
| code4bench | 2.56 s | 6.98 s | 6.96 s | 35.8 / 6.6 / 7.4 MiB |

- One thread against one thread: 2.1–2.4× unrar's speed and 1.4–2.1× 7zz's, with 26–45% fewer instructions and
  45–56% fewer cycles than either.
- Default against default: 2.7–32× faster (neither reference verifies RAR in parallel; code4bench is one solid stream,
  so ours runs it on one decoder with checksums and reading beside it).
- The stretch goal holds on every archive: our single thread beats both references' defaults.
- Peak memory is the trade: parallel verification holds a decoder window and buffers per worker (80–101 MiB here);
  one thread is within a few MiB of the references.

Leads left: lookahead in the sub-decoders (needs `BitRegister.refill` to take a negative count), range claims in
BytesAsync (`RarVerifier.batches` the only user), and a possible compiler report on copying a class's `let` struct for
a `borrowing` argument.

## RAR 1.5–4.x PPMd budget in extraction, round 1 (2026-12-12; Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

**The gap.** Extraction budgets each stream's decoder memory in stream order: the window, the decoder's overhead, and
the PPMd model the stream's first block asks for (peeked from its first two packed bytes). Every `RAR4Decoder` was
made with `maximumPPMdMemory = 257 MiB`, so a stream starting with LZ or a small model that later reset PPMd with a
larger one took memory its share never paid for, once per stream worker and per writer. (Verification already closed
this: a batch decodes under its share, and a stream past it is verified again alone with the full limit.) What must
hold: `largestHeld ≤ max(decoderMemory, the largest single share)` (a share larger than the whole budget is granted
alone), no deadlock, legitimate archives byte-identical with the same summary and progress, the common path unchanged.
Round 1 takes the larger model at once if it's free; round 2 defers what it can't take.

**What changed:**
- `RAR4Decoder` takes its PPMd limit per stream, in `reset(for:solid:decodedSize:maximumPPMdMemory:)`, and says what
  a refused block asked for (`requestedPPMdMemory`). Changing the limit keeps the decoder: the writer proposal's 3%
  came from the rebuilds this removes.
- A writer decoding a file whole retries with the model asked for. It decodes the file again and checks the prefix
  it already wrote.
- A stream worker takes the model asked for from the budget if it's free at once (`tryAcquire`). It then decodes the
  stream again from its start, comparing the bytes still in the current chunk.

**S3's 34 retries.** These are the files decoded whole whose peek is 0 but that hit PPMd. Their first packed byte has
the top bit clear (an LZ block: 0x00 in 30 files, 0x0D, 0x16, 0x1A), and their second block resets a 25 MiB model.
They're real early switches, and the peek reads them right: it can't see past an LZ block without decoding it. All
have known sizes of at most 8 MiB, so nothing is written before the switch (`written == 0`), and each retry costs its
prefix's decoding once plus a 25 MiB share.

**Measured.** Release `unwrap`, the commit before against this round, `Tools/compare-runs --rounds 5`, fastest of
five. Columns: wall, CPU, instructions, cycles, peak memory.

| Run | Before | After |
|---|---|---|
| S3 `-d` | 0.160 s, 1.83 s, 15.7 G, 6.61 G cycles, 130.7 MiB | 0.170 s, 1.88 s, 15.7 G, 6.09 G cycles, 128.3 MiB |
| howfar `-d` | 1.91 s, 6.06 s, 52.2 G, 21.6 G cycles, 220.8 MiB | 1.37 s, 5.43 s, 46.7 G, 19.5 G cycles, 219.4 MiB |
| S3 `-t` | 0.060 s, 1.13 s, 11.7 G, 4.09 G cycles, 80.6 MiB | 0.060 s, 1.13 s, 11.7 G, 4.09 G cycles, 77.0 MiB |

- S3 extraction is unchanged within noise. The writer proposal measured +0.45 G instructions and +21 MiB peak, from
  rebuilding decoders.
- howfar's rows write 41,231 files and vary with the file system.

## RAR 1.5–4.x PPMd budget in extraction, round 2: deferral (2026-12-13; Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

**The design, and why it can't deadlock.** Waiting mid-stream for a larger share would: a worker that gives up its
share and waits keeps its stream unfinished, and the stream's writers wait on its chunks. So a worker never waits; it
defers the rest of the stream to a second pass.

- Deferral is `DiskError.deferred`, thrown by the source as `.disk(.deferred)`: a thrown error, so no flag can
  disagree with it, and `DiskError` (unlike `EntryError`, switched exhaustively in ~15 client places) already holds
  the extraction's control cases. `StreamTable.deferStream(from:)` marks the table, publishes the current chunk, and
  fails the later ones; a deferral while draining file `k-1`'s overrun defers `k-1` too. Writers check `isDeferred`
  before writing a chunk and before finishing. Files before `k` are written normally.
- Disk parks a deferred job: the partial file removed as for a failure, streamed bytes taken back out of the progress,
  the job's fields and path bytes copied (`ParkedJob`, ordered by a push counter), state `parked` (waiters resume
  `.unmade`). `supersedeParked` and `displace` keep `keepLast` duplicates right; `deferredTags()` drops parked jobs
  displaced without a hide (counted as a superseded skip) and returns the rest in push order; `requeueDeferred(_:)`
  checks for a stop before each job and pushes it with new contents (a job displaced with a hide goes straight to its
  `hN`). Pieces never park. Parked jobs never queued again fail with `deferred` unless the extraction stopped.
- The second pass runs after the first `withBackgroundWork`: wait until each deferred table's files are released
  (writers don't wait on the planner, and every chunk is published or failed, so every queued job reaches
  `release`), build a table per deferred stream with all its files on the pool's spare segment (one spare per RAR
  1.5–4.x stream, so chunk memory isn't doubled) and tickets from the same ordered budget, release every file not
  re-queued, then run the workers and `requeueDeferred` concurrently in one `withBackgroundWork` (one after the other,
  a stream longer than its reservation would block in `pool.acquire` with no writer). A pass-2 share is the stream's
  whole window less the peeked model plus 257 MiB, and its limit is the largest model, so it never defers again.
- Totals are counted once at planning; the summary gets the second pass's failures, never the deferral. Claims stay
  with the job, so the second attempt isn't a duplicate; one run (not a second `Extraction.run`) keeps Disk's
  after-writer passes (directory times and modes) after the deferred files.
- Costs, on archives that defer only: a deferred stream is decoded twice, its drained prefix bounded by one more
  decode; 257 MiB shares serialize (3 at a time in a 1 GiB budget). Replaying moves `ReadAhead` back: performance
  only.

**What changed.**
- A stream worker that can't take a larger PPMd model from the budget at once no longer fails the stream. It defers
  the rest of it: files from the one being decoded on (the one being drained, on that path) throw Disk's new
  `DiskError.deferred`. Disk removes what they wrote, takes their streamed bytes back out of the progress, and parks
  them (a `parked` job state).
- After the first pass, each deferred stream is decoded again by the stream workers, on the pool's spare segment, at
  the largest model's share from the same budget. Disk queues the parked files again meanwhile
  (`Planner.deferredTags()`, `requeueDeferred(_:)`).
- The crafted LZ→PPMd archives now extract through the stream workers at a 1 MiB budget, as `unrar x` does, which
  they failed `limitExceeded` before. So do archive1 and simple4 with no model budgeted.
- The round 1 review's fixes:
  - `raise`, and the writer retry, take twice the model held (at most 257 MiB, or what's asked for if more), so a
    stream is decoded again a few times, not once per larger reset.
  - Replayed bytes count apart in the probe.

**Replays, the review's probe.** A solid stream of 16 files whose PPMd resets ask for 2, 3, …, 17 MiB, through the
stream workers at 1 GiB:
- Before, it was decoded again at every file: 9.1 times the stream's bytes in all (the review's measurement).
- Now the model is raised at 2, 4, 8, 16 and 32 MiB. `largerModelsAreTakenGeometrically` holds replays to at most
  2.5 times the stream and first decodes to 1.25 times. Turning the doubling off fails it.

**Measured.** Release `unwrap`, round 1's code against this round's, `Tools/compare-runs --rounds 5`, fastest of
five. Columns: wall, CPU, instructions, cycles, peak memory.

| Run | Before (round 1) | After (round 2) |
|---|---|---|
| S3 `-d` | 0.150 s, 1.80 s, 15.7 G, 6.50 G cycles, 129.3 MiB | 0.150 s, 1.71 s, 15.5 G, 6.14 G cycles, 127.8 MiB |
| howfar `-d` | 1.27 s, 5.51 s, 47.4 G, 19.7 G cycles, 218.0 MiB | 1.31 s, 5.22 s, 46.6 G, 18.6 G cycles, 216.3 MiB |
| S3 `-t` | 0.060 s, 1.13 s, 11.7 G, 4.09 G cycles, 77.0 MiB | 0.060 s, 1.13 s, 11.7 G, 4.08 G cycles, 76.9 MiB |

Neither archive defers, so the common path costs one `isDeferred` check per chunk written and one scan of the tables
after the first pass. The differences are within noise: howfar's rows write 41,231 files.

### `Allocations-Verify-howfar-1thread`'s threshold: 35 → 42 mallocs (2026-12-13)

Its three samples are 15, 15, and 42 mallocs (p90 of three is the largest). The threshold of 35 predates verification's
batches (a few arrays per verification, `RarVerifier.batches`), which cut parallel verification's syscalls 97%; the
trees before both PPMd budget rounds measure the same 15/42. One verification of howfar's 29,210 entries allocating
15–42 times stays the goal; the threshold follows the measurement.

## Cold archives, again (2026-12-22; Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2–3)

Whole `unwrap expand` runs from a fresh APFS clone (its own page cache: cold; read once first: warm), before and after interleaved, medians in ms (Disk's shared read-ahead, `Disk/RESULTS.md`, same date; "before" had RAR's own 32 MiB windows of `MADV_WILLNEED`, which
waits):

| Archive | Cold | Warm |
|---|---:|---:|
| 7 volumes, 640 MB, 6,714 files | 1,241 → 756 (−39%) | 454 → 450 |
| One solid stream, 189 MB | 1,075 → 940 (−13%) | 955 → 963 |
| `stereo.wav.rar`, 35 MB | 135 → 122 (−9%) | 123 → 123 |
| `MITgcm_c67k.rar`, 99 MB | 168 → 163 | 153 → 130 |

Small files are read ahead now (they were under the shortest run), and an entry going on in the next volume has its start there
asked for. Of the set's 756 ms, 270 are the open, which walks each volume's headers a page fault at a time (`unwrap list`, cold,
272 → 270; 14 warm): asking for the volumes there would help an extraction and make a listing read them whole. Not done: the
open would have to be told which it's for.

## Open items

From the RAR work (begun 2026-12-09; every version 1.4–7.x, encryption, volumes, and parallel streams are done):

- **Minor decoder deferrals** (`RAR5Decoder`, 2026-12-10): register spills from rare calls (`readFilter`, `copyFar`,
  `LZCopy.repeating`); a 32-byte `LZCopy.repeating`; a zero-copy output API. Performance; no gain estimated.
- **BLAKE2sp's review**: recorded as unreviewed on 2026-12-10, and no later review is recorded.
- **BLAKE2sp hashing beside decoding** for one large BLAKE2sp-hashed file: the hash, not the decoder, is the serial
  path there (`BytesCompression/RESULTS.md`, 2026-12-10, "multithreading one stream, declined"). Performance; waits
  for such a file.
- **Multithreading one RAR5 stream**: declined (~1.3× on one large file for ~55% more CPU; the same section).
- Leads left from verification against unrar and 7-Zip (above): lookahead in the sub-decoders, range claims in
  BytesAsync, a possible compiler report; and from the malloc/syscall round's phase B: volume names derived once,
  8 MiB chunks, verify without an output buffer.
- Not built by design: creating archives (the compressor is licensed), repairing with recovery records or `.rev`
  volumes, NTFS ACLs and alternate streams (skipped, as unar does on macOS), executing non-standard RarVM bytecode
  (unrar 5+ refuses it too), trusting quick-open records.
