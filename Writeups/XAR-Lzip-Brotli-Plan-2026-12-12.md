# Plain XAR, Lzip, and standalone Brotli (plan, 2026-12-12)

The user's request, 2026-12-12: "Implement 1, 2, and 3, except for the pkg part. Make a plan, review it, then
implement." From the list of unimplemented formats: (1) `.pkg` and plain `.xar`, (2) Lzip, (3) Brotli as a standalone
file. Everything in native Swift, on the shared decoder and extractor shapes (AGENTS.md, "Shared designs"), with the
general requirements: no allocations or system calls per item in steady state, vectorized where it's a loop over
bytes, thresholds, fast tests and benchmarks.

## Scope

| Item | In | Out |
|---|---|---|
| XAR | Any `xar!` file not named `.xip`, `.pkg`, or `.mpkg`: its members extracted as `xar -x` writes them (folders, files, symbolic and hard links, FIFOs and device nodes, modes, owners, times, flags, extended attributes), listed, and verified | `.pkg`/`.mpkg` (the user's decision: they stay "recognized, not read", by extension); a package's `Payload` (gzipped cpio) or `Bom`; signatures (`xar -x` doesn't check them either: listed, not verified); ACLs (`<acl>` text) and `FinderCreateTime` (noted as differences from `xar -x`) |
| Lzip | `.lz`, `.tlz`, `.tar.lz` (by the `LZIP` magic, whatever the name): versions 0 and 1 (`xz` decodes both: version 0, lzip 0.x's, has a 12-byte trailer without the member size; found while implementing, the plan had said `xz` refuses it), every member, trailers checked; members decoded in parallel when there are several (plzip's files) | Versions past 1: typed unsupported. lzlib's sync-flush marker (`LZ_compress_sync_flush`, never written by `lzip`/`plzip`): damaged, as the trailer's check then fails |
| Brotli | `.br`, `.tar.br`: one stream, by extension only (Brotli has no magic) | Brotli's framing proposals (none is used by the `brotli` tool) |

## What exists

- **XAR**: `NativeAEA/XAR.swift` parses the header (`XARHeaderRecord`) and a flat TOC (top-level `xar/toc/file` only,
  name, type, data, checksums) for `.xip`; `XMLScanner` reports String paths (capped at 128 bytes: deeper paths read as
  `""`) and String text, allocating per event. `XIPArchive` verifies the TOC checksum (SHA-1, SHA-256) and the
  signature. `ArchiveFormat.xar` throws `.unsupported("… a XAR archive (a package, not a .xip)")`.
- **Lzip**: `LZMADecoder` streams raw LZMA with an end marker (`uncompressedSize: nil`), and `CRC32` is Bytes'. No lzip
  container. `CompressedFile.format(of:pathExtension:)` maps magics, and `.lzma` by extension.
- **Brotli**: `BrotliDecoder` streams (`DecompressionFormat.brotli`); nothing maps a file to it.
- **References installed**: `/usr/bin/xar` 1.8dev (writes none, gzip, bzip2; `--file-cksum`/`--toc-cksum` sha1,
  sha256, sha512), `/usr/bin/bsdtar` 3.7.4 (writes XAR with none, gzip, bzip2, lzma, xz, and raw lzip: `--format raw
  --lzip`), Homebrew `xz` 5.8.5 (decodes lzip), Homebrew `brotli` 1.2.1. No `lzip`/`plzip` (installing them is the
  user's call; not needed: `cat a.lz b.lz` makes multi-member files, which is all plzip's output is).

Probed (scratchpad): `xar` hard links are `<type link="original">hardlink</type>` on the member holding the data and
`<type link="3">hardlink</type>` (an id) on the others; times end in `Z` (`creation-time` doesn't); bsdtar writes
`application/x-lzma` as LZMA_Alone (`5D 00 00 80 00 FF…`), while Apple's xar (when built with LZMA) writes xz under the
same name, so the stream's magic decides; `x-gzip` is zlib (`78 9C`/`78 DA`). `xz --format=lzip -d` ignores trailing
bytes after the last member unless they start `LZIP` (then a truncated member: error); `brotli -d` fails on any byte after
the stream ("corrupt input"), concatenated streams included.

## Design

### Brotli

`CompressedFile.format(of:pathExtension:)` maps `br` to `.brotli` when no magic matches, as it maps `lzma`;
`ArchiveFormat.compressedExtensions` gains `br`; `.tar.br` is a compressed tar as `.tar.gz` is (StreamArchive sniffs the
decoded prefix). Brotli doesn't concatenate (`allowsConcatenation` stays false): bytes after the stream are an error, as
`brotli -d` says. Decoding is in order (one stream). No decoder change.

### Lzip

A new `LzipDecoder` in BytesCompression (`~Copyable`, `@unchecked Sendable`, the shared shape: limits at `init`,
`reset()`, `decompress(_:into:) -> TransformProgress`, `ResettableByteTransform`), wrapping `LZMADecoder`:

- **Header** (6 bytes): `LZIP`, version 0 or 1 (2+: `.unsupported`), the coded dictionary size (bits 4–0 the base-2
  log, 12–29; bits 7–5 subtract that many sixteenths; outside 4 KiB–512 MiB `.invalidValue`).
- **Data**: raw LZMA with lc 3, lp 0, pb 2 and the dictionary size, no size, so it must end with the end marker (the
  LZMA decoder's existing mode); `maximumDictionarySize` at `init` as the other LZMA formats' (`.limitExceeded`).
- **Trailer** (20 bytes, little-endian; version 0's 12, without the member size): CRC-32 of the data, the data size,
  the member size (header + data + trailer). All checked: `.checksumMismatch`, `.mismatch`, `.mismatch`. CRC-32 over the delivered output with Bytes'
  `CRC32` (PMULL folding), so it's vectorized; `Tools/loops` checks the update loop's `vector128`.
- **Members**: after a trailer, the next 4 bytes decide: `LZIP` starts another member; 4 or more other bytes end the
  data (left unconsumed and ignored, as `xz` ignores them); fewer than 4 bytes at the input's end end it too. The format
  concatenates (`allowsConcatenation`), and its end is final only when it saw what follows (`endIsFinal`: the bzip2
  rule, 4 or more bytes left). An empty file isn't lzip (no magic); a file of just a header is truncated
  (`.insufficientData`).
- **`DecompressionFormat.lzip`**, detected by `DecompressionFormat(detecting:)` (`4C 5A 49 50`), `maximumUnitByteCount`
  20 (an LZMA symbol, a trailer), in `Decompressor` (one more optional decoder), `ContainerFormats.swift`'s list, the
  DocC catalog. `CompressedFile` and `ArchiveFormat.streamsAsAFile` take it; `compressedExtensions` gains `lz`, `tlz`;
  `decompressedName` makes `.tlz` a `.tar`. A `.tlz` without the magic is tried as LZMA_Alone (the older meaning of
  `.tlz`, `tar.lzma`).
- **Parallel members** (step 3): `ParallelStreamSource` gains an lzip plan. Members are found from the file's end, each
  trailer's member size stepping back to the previous member (as `lzip -l` and plzip find them), checked to land on a
  header; each member's decoded size is its trailer's, so slots are sized and units placed exactly as `.xz` blocks are
  (its copy-out path, no new machinery). Anything irregular (a size that doesn't land on `LZIP`, trailing data before
  the last member's trailer) chooses the in-order source, which reports it. One member: in order, as today's xz
  without an index. Trailing data after the last member: the walk starts at the last `LZIP`-headed member whose trailer
  ends the members; bytes after are skipped as the in-order decoder skips them (found by scanning back for a trailer
  whose member size lands on a header, bounded to 64 KiB of trailing bytes, else in order).

### XAR

In NativeAEA's target (it has the header, the scanner, the digests, Disk, and BytesCompression), with its own error:

- **`XARError`** (typed throws, the shared answers): `invalidArchive(String)`, `truncated(String)`,
  `unsupportedEncoding(String, String)` (the encoding first, then the entry's name), `checksumMismatch(String, which:
  archived|extracted)`, `sizeMismatch(String)`, `decoding(BytesError, String)`, `limitExceeded(String)`, `disk(DiskError)`,
  `cancelled`. NativeArchives: `ArchiveError.xar(XARError)`, `Archive.Reader.xar`, `XARReading`, `ArchiveFormat.xar`
  read (`.pkg`/`.mpkg` still `.unsupported`).
- **TOC**: header as now; the TOC's compressed size bounded by the file, its decoded size by 1 GiB and by 1,032 × the
  compressed size (zlib's most), not 64 MiB (64 MiB of XML is about 60,000 members; a large tree is more). Decoded
  whole (`decompressAll`, exact size), then the TOC checksum: SHA-1, SHA-256, SHA-512, MD5 (BytesCrypto has all four);
  `none` or no `<checksum>` is accepted if `xar` accepts it (probed in step 4), an unknown style refused.
- **Scanner**: `XMLScanner` gains an index-based event (`next(into:)` filling a small struct: kind, depth, the element
  name's byte range, the text's range and whether it holds a reference, the `style` and `link`/`id` attributes' ranges),
  allocating nothing; the String API becomes a wrapper over it for XIP's and the plist's readers (their tests unchanged).
  Text with a reference is unescaped into one reused buffer. Depth isn't capped by a path length (the 128-byte cap
  goes for this reader), but by the TOC's size, and the path a member gets is checked by Disk's `EntryPath`.
- **Catalog**: one flat array of fixed-size records (parent index, depth, kind, mode, uid, gid, times, flags, the name's
  range in a byte arena, the link target's range, the data's offset/length/size/encoding/checksum ranges, the first of
  its attributes in a side array, the hard-link id), built in one pass; names stay bytes until shown. Hard links: the
  `id`s of `original`s sorted once (pairs of id and record), each link found by binary search: no dictionary. A link to
  an id that isn't an `original` with data (or to itself, or missing) fails that entry. Records are bounded by the TOC
  (no count from the archive is trusted), offsets and sizes by the heap and the file (saturating sums).
- **Planning** (Disk's `Extraction.run(…mappingDisk:)`, `ExpectedWork` totals from the catalog): folders, files, symbolic
  links (`<link>` text), FIFOs and device nodes (`specialFile`; sockets and unknown types skipped and counted, as the
  stream walkers skip them), then hard links after every file (`hardLink(_:toPath:)`), in TOC order otherwise.
  Metadata: `mode` (octal; setuid/setgid/sticky only with `keepsSpecialBits`), `uid`/`gid` with `restoresOwnership`,
  `mtime` and `atime` (`…Z`, `XAR.time` extended to take it), `<flags>` names mapped to `UF_`/`SF_` bits (those `xar`
  writes). Extended attributes (`<ea>`) other than the resource fork are decoded while planning into the entry's blob
  (one reused `ExtendedAttributeBlob` and decode buffer), their checksums checked, bounded per entry by
  `maximumMetadataByteCount` (256 MiB, as the Apple formats); `com.apple.ResourceFork` is written by the writer
  (`writeResourceFork`), as StuffIt's forks are.
- **Writers** (`ContentSource`): per writer (Disk's `WriterLocal`), a reader made once: a `Decompressor`, a 1 MiB
  buffer, and the hash states. A member's bytes are a slice of the mapped archive (no read calls); stored data is written
  from the mapping, compressed data decoded a buffer at a time and written as it's decoded. The archived checksum is
  over the slice, the extracted one over the decoded bytes, both while it's written; the decoded size must equal
  `size`. A failure fails the file (Disk removes it). Encodings by the stream's own magic where the name is ambiguous
  (`x-lzma`: xz or LZMA_Alone; `x-gzip`: zlib, or gzip's `1F 8B`); `octet-stream` must have `length == size`.
- **Listing**: the catalog, no decoding (sizes are the TOC's). **Verifying**: every member's data and attributes
  decoded and checked on `writers` tasks (`forEachClaimed`), each failure reported, cancellation thrown before the last
  is checked (the shared rule).
- **Options**: `XARExtractionOptions { disk, existingItems, restoresOwnership, keepsSpecialBits, restoresTimestamps,
  maximumMetadataByteCount }`; `XARSummary { failures, report }`, as StuffIt's.

### Unwrap and the tools

- Info.plist: imported types for lzip (`org.nongnu.lzip-archive`: `lz`, `tlz`) and Brotli
  (`org.brotli.brotli-compressed-data`: `br`), conforming to `public.archive`/`public.data` as the existing imports; the
  system's `com.apple.xar-archive` added to the document types (`.pkg`'s `com.apple.installer-package-archive` not).
- `AppDelegate.archiveTypes` (the open panel) gains the three, and StuffIt's two, which the StuffIt work left out.
- `unwrap` needs nothing: it opens by `ArchiveFormat`.

## Order

1. **Brotli**: the mapping, tests (in-process `Compressor(.brotli)` fixtures; trailing bytes; a `.tar.br`; a `.br` that
   isn't Brotli fails as damaged), `compare-runs` against `brotli -d` on a large file.
2. **Lzip decoder**: `LzipDecoder`, the format case, detection, `CompressedFile`. Tests: bsdtar's raw lzip of sizes 0,
   1, 1 MiB, 3 MiB + 17 (and `.tar.lz`), decoded against `xz --format=lzip -d`; two and three members (`cat`); trailing
   bytes (`garbage`, `LZ`, `LZIP` alone); every truncation of a small file; every single-byte mutation of a small file
   (each fails or decodes what `xz` decodes); version 0 and 2; dictionary codes at the edges; input a byte at a time;
   output a byte at a time. A benchmark row (decoding 16 MiB of text against `.lzma` of the same data: the container's
   cost, target < 1% more instructions) and a zero-malloc threshold for a reset decoder.
3. **Lzip parallel members**: the plan in `ParallelStreamSource`, tests as the xz plan's (units found, sizes, failure of
   the k-th member reported in order, trailing data, a walk that doesn't land, cancellation), a benchmark row (32 MiB in
   8 members, in order vs parallel). Reviewed on its own (concurrency).
4. **XAR**: scanner API, catalog, archive, extraction, listing, verification, the adapter. Tests: trees made by `xar -c`
   (none, gzip, bzip2; sha1, sha256, sha512) and `bsdtar --format xar` (lzma, xz), extracted and compared with `xar -x`
   trees by `readTree` (modes, times, xattrs, links); hard links in either order; resource forks; empty files and
   folders; deep trees; names with `&amp;`, `&#…;`, and non-ASCII; hostile TOCs (sizes past the heap, unbalanced XML,
   a link to itself, ids missing, paths escaping with `..` and `/`, a 1 GiB claim with a tiny file, a TOC checksum
   wrong); damaged data (each checksum); truncation of the heap; cancellation. Bulk: a 20,000-file tree. Benchmarks:
   open (TOC parse) of 2,000 members with a malloc threshold, extract of the same, against `xar -x` and `bsdtar -xf`
   with `compare-runs`.
5. **Unwrap**: Info.plist and the open panel; `mise run build`, `mise run test`.
6. Records: `NativeAEA/RESULTS.md` (XAR), `BytesCompression/RESULTS.md` (lzip), PACKAGES.md and AGENTS.md's table rows,
   `swiftformat .`, every touched package's `swift build --build-tests` without warnings, the fast sets, then the bulk
   sets.

Adversarial reviews: this plan; step 3 (concurrency); step 4 (a new subsystem and hostile input), each in parallel with
testing.

## Decisions to revisit

- `.pkg`/`.mpkg` stay unsupported (the user's decision); opening one as a plain XAR (its `Payload`, `Bom`, and scripts
  as files) would be a one-line change.
- ACLs and `FinderCreateTime` aren't restored (both are in `xar -x`'s output; ACLs as text Disk doesn't parse).

## Risks

- XAR writers other than Apple's and libarchive's (old `xar` 1.5, third-party) may use TOC shapes not seen here: the
  parser ignores unknown elements and fails only on what it needs.
- The lzip walk from the end costs a read per member before decoding starts (plzip's members are 2× the dictionary:
  16 MiB at its default, so a few dozen reads for a large file).

## Decisions after review

The plan's review (a read-only agent; its probes are now tests: the tool-written trees of `XARArchiveTests` (MD5 and no
checksums, `--coalesce-heap`, `--link-same`, flags, empty hard links, names with a newline and a tab, raw control
characters), `LzipDecoderTests`, and `CompressedFileTests.brotliDoesNotConcatenate`). Findings confirmed with probes
here are marked *probed*; they override the design above where the two disagree.

Accepted:

- **XAR catalog memory** (H1): the TOC's size doesn't bound the catalog (`<file/>` is 7 bytes and compresses ~1000:1;
  a record is ~150 bytes). Records, the name arena, and extended attributes are charged against a budget as they're
  appended (`maximumMetadataByteCount`, the option the other extractors have), `limitExceeded` past it, tested with a
  small file whose TOC is millions of `<file/>`.
- **Depth** (H2): each record carries its path's length (parent's + 1 + name), and a record whose path would pass
  Disk's `EntryPath.maximumByteCount` (1,023, *probed*) fails with its subtree at parse time; the element stack is
  capped at 512. Paths are built once from parents' lengths, never per member from the root (the 2026-11-23 quadratic).
- **Hard links** (H3, M1): an original with no `<data>` is an empty file (*probed*: `xar -c` writes `e1`'s original
  without one). Links use Disk's token form, `hardLink(_:to: EntryToken)` (*probed*: Planner.swift:1100), with
  referenced originals planned `hardLinked: true` so locking flags wait; a duplicate `id`, or a link to an id that's no
  original, fails that link.
- **lzip parallel walk** (H4, M10): from the end, each member size is ≥ 36, ≤ 2 PiB, and ≤ what precedes it; the walk
  must land on offset 0 exactly, each landing on `LZIP` and version 0/1 (version 0 members, which have no member size,
  make the file decode in order); each member's LZMA data must end exactly at its trailer (consumed == size − 26), else
  the decode fails rather than falls back. Trailing data that starts `LZIP` after the last member makes the file
  decode in order (where it fails as `xz` does). xz's unit rules apply: a member over `maximumUnitSize` or an average
  member under 64 KiB decodes the whole in order, and the walk gives up after `count / 64 KiB + 1` members.
  Differential tests of in-order against parallel on forged trailers, `LZIP` planted in data, and `LZIP` trailing.
- **TOC checksums** (M4): the TOC's `style` names the algorithm (sha1, sha256, sha512, md5); the header's must be
  nonzero exactly when the TOC has a `<checksum>`. `none` and MD5 archives open, as bsdtar opens them (Apple's `xar`
  refuses both); an unknown style is unsupported. Data without archived/extracted checksums extracts unchecked.
- **References** (M5): `bsdtar -x` for bsdtar-made archives, `xar -x` only for xar-made ones (this `xar` has no LZMA,
  writes `x-xz` data raw, and misses bsdtar's forward hard links). Apple's xz-under-`x-lzma` is a hand-built fixture.
- **Base64 names** (M6): `<name enctype="base64">` decoded, as libarchive does.
- **Coalesced heaps** (M7): ranges may be shared (*probed*: `--coalesce-heap` puts two files at offset 20); a claimed
  `size` is capped by `length` × the encoding's expansion before it sizes anything.
- **One XAR reader** (M9): XIP's open, header, TOC decode, and checksum move into `XAR` and both formats use them
  (XIP keeps its smaller TOC limit); `digest` gains sha512 and md5. x-lzma/x-xz entries get their `size` as the
  decoder's size hint and a dictionary limit, decoder memory through `AsyncByteBudget`.
- **Low**: a typed unsupported XAR version; extended attributes repeated on extra hard-link names are dropped (`hardLink`
  takes none; Apple's `xar` repeats them, bsdtar doesn't); `id`/`link` compared as decimal integers;
  `FinderCreateTime` dropped from the differences (`xar` writes invalid days).
- **Stale "What exists"** (M8): Brotli by extension was already in the tree when reviewed; step 1 then had tests and
  Unwrap left.

Already done when the review came: **version 0** (M2) is decoded, as `xz` decodes it (found by probe first).

Kept as designed:

- **Trailing data after lzip members** (M3) follows `xz --format=lzip -d`: bytes not starting `LZIP` end the data and
  are left; `LZIP` then anything invalid fails. lzip itself errors on 2–3 of the magic's bytes unless
  `--loose-trailing`; `xz` is the tool installed here, and the more lenient choice extracts what both agree on.
- **lzip's header through `@BinaryRecord`** (Low): a 6-byte header and a 20-byte trailer read with
  `LittleEndianBytesReader`, Bytes' cursor, which is what the rule asks for.

## Step 3's review (lzip in parallel)

A read-only agent (its probe is now `lzipForgedTrailers`) found no input where parallel succeeds and in
order fails, and one the other way, confirmed by its probe:

- **Accepted, fixed**: trailing bytes forged as a trailer (`55 66 77 88`, the last member's data size, its member size
  plus 20) walk to a "member" spanning the last real one and them; it failed (`mismatch`) where decoding in order and
  `xz` give the data. A version 0 last member could steer the walk the same way. Fix: a member that doesn't decode on
  its own has the rest of the file decoded in order by the emitter, from its start (the Zstandard frames' inline path,
  `streamInline` generalized to a format and a range); every member before it checked out exactly, so this is decoding
  in order's answer, at the cost of one member decoded twice at most. Regression in `lzipForgedTrailers` (20 and 40
  trailing bytes), seen failing with the fallback disabled.
- **Checked sound**: the walk's reads and arithmetic, `decodeLzipMember`'s edges (empty members, data ending before or
  running into the trailer, an early end marker), dictionary limits (lzip's 512 MiB is under the default 4 GiB), the
  window shared between `.lzma`, `.xz`, and `.lzip` (no allocation per reset, windows move only between streams).

## Step 4's review (XAR)

A read-only agent (its probes are now `XARForgeryTests`: `reviewProbes` and the tests named below; its real bsdtar archive, a base64 name with an attribute, is regenerated by `XARArchiveTests.makeTree` for every bsdtar writer) found nothing
escaping the destination, no unsafe code whose comment fails, and the scanner's String events as before but for one
case. Each finding, and what became of it:

- **Fixed** (found here first too): an `<ea>`'s `<name>` read with the last file name's `enctype`. A bsdtar archive
  with a base64 file name and an attribute failed. `attributes()` regression.
- **Fixed**: failure lists amplified past the TOC's budget (a 26 KB TOC: 200,000 failures, 180 MB of paths, 568 MB
  peak). Verify now skips members beneath one that failed, as extraction does. Failures' paths come from the walker
  and are held to the TOC's limit (`XARFailureList`, `.limitExceeded("list of failures")`). Listing streams
  (`forEachEntry`; NativeArchives uses it). `failuresAreBounded()`.
- **Fixed**: duplicate original ids failed the originals, and only when the archive had a link. Now the originals
  extract; a link to a duplicated id fails (`duplicateID`), as does a link to an original that isn't a file
  (`originalNotAFile`).
- **Fixed**: `contents(of:)` on a hard link returned `[]`. It now follows the original and checks the member's own
  problems first.
- **Fixed**: character references parse as the old scanner's `UInt32(_:radix:)` did: leading zeros, a sign, and `-0`.
  Added to the differential test, which fails with the earlier parser.
- **Fixed**: verify now checks what extraction checks (`XARCatalog.check`): attribute names, and a hard link's
  original.
- **Fixed**: a TOC claiming more than deflate's ~1,032:1 of its compressed size is refused before its buffer is sized.
- **Fixed**: progress believes a member's size only as far as its stored bytes expand (`plausibleSize`). Decoding
  holds data to the TOC's size exactly; the listing reports the TOC's claim.
- **Fixed**: failures are in the TOC's order (Disk's arrive as writers finish), and `XARFailure` carries its index.
  Sockets and unknown types are counted as skipped.
- **Fixed**: `.xip` keeps exactly `sha1` and `sha256` (its signature covers the TOC through this checksum). Plain XAR
  takes all four styles, case-insensitively.
- **Fixed, second copies**:
  - Checksums are decoded by Bytes' new `[UInt8].append(hexadecimal:)`.
  - Numbers are read by Bytes' `read(_:asciiDigitsUpTo:)` and `read(_:asciiOctalField:)`, and `XAR.integer` uses the
    same reader.
  - `maximumTOCSize` is clamped to 1 GiB (32-bit catalog offsets).
- **Kept, plan amended (M4)**: a header checksum algorithm of 0 skips the TOC check even when the TOC has a
  `<checksum>`, as bsdtar does. A plain XAR has no signature, so the checksum only detects damage, and the header saying
  "none" is the writer's word.
- **Kept, deviations noted (M9)**: verify is sequential (checksums are checked as data decodes; extraction is the
  parallel path). There's no `AsyncByteBudget` for LZMA and xz windows: they're mapped as they fill, and each writer
  has one decoder.

## Steps 4–6, as done

- **Step 4's test list**, in `XARArchiveTests.swift`:
  - Trees written by `xar` (gzip, bzip2, none; SHA-1, SHA-256, SHA-512 for the TOC and every member) and by bsdtar
    (gzip, bzip2, lzma, xz, none), compared item by item with the writer's own extraction.
  - A name the TOC escapes, with non-ASCII in it.
  - Forged TOCs: `names`, `attributes`, `hardLinks` (either order, in folders, duplicates, a link to a symbolic link),
    `escapesAndStructure` (references, unbalanced XML, a link to itself, an original without an id),
    `checksumsAndClaims` (archived and extracted checksums wrong, 1 GiB claimed of 4 bytes, stored and zlib),
    `dataAndEncodings`, `tableOfContents`, `failuresAreBounded`, `cancellation`.
  - `damage` (the TOC, data, a cut heap).
  - Bulk: `XARBulkTests`, 20,000 files in 200 folders against `xar -x` (21 s in debug).
  - Break-fix checks: the resource fork, names, the ea name's encoding, character references, the failure budget and
    skipping, cancellation.
- **Benchmarks**: open and extract at 1,000 and 4,000 members (the StreamArchive trees, so XAR sits beside tar and
  cpio) instead of 2,000, with malloc gates. `compare-runs` against `xar -xf` and `bsdtar -xpf`: `NativeAEA/RESULTS.md`.
- **Step 5**: Unwrap's `mise run build` (no warnings) and `mise run test` (59 tests) on the final packages.
- **Step 6**: records in both RESULTS files, PACKAGES.md and AGENTS.md; `unwrap --help` names `.xar`, `.lz`, `.br`;
  `swiftformat .`; warning-free builds; the fast sets (Bytes 355 + its other targets, BytesCompression 641,
  NativeAEA 150, NativeArchives 44); bulk sets in release.
- **The review's probes, kept as tests** (`reviewProbes`):
  - a member inside a file;
  - hard links to a FIFO, a symbolic link, or a folder;
  - a header saying "no checksum" over a TOC with a wrong one;
  - names split by comments;
  - members through symbolic links, under both existing-item policies;
  - 2^60-byte claims against progress.

  One probe showed members beneath a socket, an unknown type, or an untyped member being made, with an invented folder
  for their parent. Now they're skipped and counted with it, and progress doesn't expect them (break-fix checked).
- **Scratch removed** once its contents were regenerable:
  - the StuffIt samples by `stuffit-samples` (all 443 distinct SHA-256s);
  - XADMaster by `stuffit-reference-sources`;
  - unar's trees by `coverage.sh`;
  - the review probes as these tests.
- **The plan review's examples, now made by the tests** (`~/Scratch/xar-lzip-review.noindex` removed):
  - New writers: bsdtar's MD5 and unchecked archives, and `xar --coalesce-heap` and `--link-same`.
  - The tree gains flags, an empty hard-linked pair, identical files, and names with a newline and a tab.
  - `rawControlCharacters`: a name with `\u{1}` is written raw by both tools, and neither can read its own archive back
    ("PCDATA invalid Char value 1"). This reads it, deliberately.
  - Flags: `xar` archives `nodump` and bsdtar writes `<flags/>`; neither archives `hidden`. We match each tool's own
    extraction.
