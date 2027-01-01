# NativeStuffIt results

What was decided, and what's left: the last section. The codec's own numbers (method 13, memory to memory)
are BytesCompression's (`BytesCompression/RESULTS.md`, "StuffIt method 13").

## 2026-12-25: dates without `mktime` (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 7–17 from another agent: counts only)

The entries' iterator and extraction's planning keep a `LocalTimeConverter`. Going through 20,000 dated entries: 1,300 M → 53.3 M instructions (39.7 M
undated), 20,000 mallocs both. `unwrap list` of them: 188 M, 7.7% over the same archive undated. Dates in an hour that clocks repeat may
move by an hour: which, and why, in `Disk/RESULTS.md`, same date.

## 2026-12-22: Compact Pro (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 20–130 from other agents: counts only)

A fourth container beside classic, StuffIt 5, and StuffIt X (`CompactPro.swift`), and its decoder in BytesCompression
(`CompactProDecoder`: LZ77 with Huffman codes, then `81 82` runs; or the runs alone). Written from The Unarchiver's wiki
(CompactProSpecs, CompactProLzhAlgorithm, Rle8182Algorithm); no reader's source was read.

**Real archives.** 185 distinct ones of 1990–1996: 178 from ftp.funet.fi/pub/mac (its `.cpt` and `.sea` files, all but two in MacBinary or
BinHex) and 7 that the `stuffit-samples` set already had in BinHex (Macintosh Garden's icons). Every directory's CRC and every one of their
1,559 files' CRC-32s hold (36.5 MB in the first 168 archives). Extracted beside `unar`: data and resource forks, Finder type, creator, and flags,
and modification dates all the same. What differs is names `unar` takes for Japanese (two archives; the same with `-e macintosh`), and one
file with no date, which `unar` dates 1904. 23 of them, and two files that aren't whole archives, are the `compactpro-samples` set.

**As published.** Those counts are of the archives themselves, their wrappers cut off. Of the 183 files downloaded from ftp.funet.fi, `unwrap test` reads
182 as they are; the other, `guysmaccontacts.sea`, is cut short, and says so. (Three hold no Compact Pro: `maz143.sea` and `macsampo` are
DiskDoubler's, given as the files in their wrappers, and `survivalanalysis` is StuffIt's. One is there twice.) Ten of them are in MacBinary I files `unar` doesn't read: seven have bytes that aren't zero after the header's
last field, and three have a data fork not padded to 128 bytes. NativeMacEncodings takes such a file for MacBinary only when its sizes end where it
does, its name, type, and creator are text, and its data fork starts as an archive.

**What the wiki leaves out, and what says so:**

| | | Evidence |
|---|---|---|
| Each code's lengths follow a count of their bytes; those past it are 0 | The wiki has a header of 224 bytes | 1,559 files' CRCs |
| A match's length is its symbol, 0–63 | Not said | The same |
| The directory's CRC covers its count, its comment, and its entries | "of the header" | 185 archives |
| Flag 8, on 11 files | Not said | They read as the others do |
| An offset of 0 is 8,192 | Not said | The CRCs of files in 7 of the set's 23; `unar`, on a stream the tests write |
| A match from before the start copies zeros | Not said | `unar`, likewise |
| A run before any byte repeats 0 | Not said | `unar`, likewise |

**What nothing proves.** Encryption and sets of volumes: no sample and no description. An encrypted file is refused by name; in a set, files wholly in the
volume opened are given, and the others refused by name. A run of 1 (`81 82 01`) or a match
of 0 bytes, which no real archive can have, since `unar` gets them wrong and every archive right: nothing here. A fork whose last byte is an 81 with nothing after it: an 81 here,
an error in `unar`; no sample has one.

**One CRC for two forks**, resource first. Extraction and `verify` run it across both (a failure is the file's: `verify` names its data
fork, and the message says which of the two is damaged can't be told; `unwrap cat --no-verify` gives either). `readContents` gives a fork's bytes as they decode, then: both asked for, the resource fork's end says `.noChecksum` and the data
fork's says whether both held; one alone, the other is decoded for its CRC only, the two CRCs are combined
(`CRC32.combine`), and the end says so. A range that ends early, or `verifies: false`, decodes nothing else and claims nothing.

**Counts** (`programming-thinkc405upd.sea`, 124 KB, 82 entries): open 237 K instructions, 5 mallocs; verify on one worker 4.69 M, 2 mallocs; extract 186 M,
443 mallocs, 989 system calls. The rows that were there keep their mallocs. One 659 KB archive (`gcc137min.cpt`, 1.9 MB out) extracted by a small
program around `extract(to:)`: 147 M instructions, `unar` 533 M. Times wait for a quiet machine.

## 2026-12-22: cold archives (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2–3)

Whole `unwrap expand` runs from a fresh APFS clone (its own page cache: cold; read once first: warm), before and after interleaved, medians in ms (Disk's shared read-ahead, `Disk/RESULTS.md`, same date). A classic archive of one stored fork, 145.7 MB: expand
266 → 54 cold (−80%), 37 → 37 warm; test 179 → 34 cold, 17 → 17 warm. Compressed forks, encrypted ones, and StuffIt X's streams ask
the same way (`ForkReader.readAhead`, `readOn`); no large sample of those to time.

## 2026-12-22: verification on every core, classic and StuffIt 5 (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; baselines `check-each-before` → `check-each-after`)

`verify(workers:password:)` checks a fork an item through BytesAsync's `checkEach`; StuffIt X stays in its streams' order. The
rows that were there now ask for one worker, which runs inline: the same mallocs. `Verify-parallel` is `application` with up to
8 workers (its 1.6 MB of forks need 2).

| Row | Instructions | Mallocs | Wall |
|---|--:|--:|--:|
| Verify-application | 19.5 M → 19.5 M | 2 → 2 | 2.29 → 2.32 ms |
| Verify-icons | 7.43 M → 7.47 M | 2 → 2 | 665 → 681 µs |
| Verify-solid (StuffIt X) | 639 M → 638 M | 19 → 19 | 80 → 79 ms |
| Verify-parallel | — → 19.6 M | — → 19 | — → 1.35 ms |

The 30–40 µs more a call is probably the move to the global executor and back, once (`unwrap` is there already): not isolated.

("Before" was built with BytesCompression from earlier the same day, without its gzip padding, RAR, LZX and Brotli changes;
everything else was the same. The mallocs, and the opening rows, don't depend on it.)

## 2026-12-12 first benchmarks, and paths kept as bytes (baselines `initial` → `byte-paths`; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

`swift package --disable-sandbox benchmark` (every row under 5 s; samples from `Tools/test-data fetch
stuffit-samples`): `application` is `StuffItReader/OrgPlus1.0.sit` (490 KB, 19 entries, most bytes in a few method-13
forks), `icons` is `archive.org-mg-icons/scooby_doo_icons.sit` (143 KB, 208 entries, small resource forks in folders).

The first baseline built every entry whole in the walks: a `String` path made by concatenating each folder's name, and
the dates through `mktime`, even when verifying needed only the forks. Now verification reads each file's forks from its
header and makes a path only for a failure, and extraction keeps paths as UTF-8 bytes in one buffer (`PathWalker`: the
open folders and where their paths end, each entry appending only its own name, through Disk's
`MacNames.appendMacRoman(_:to:)`), with one Finder-information blob reused.

| Row | Metric | `initial` | `byte-paths` | Change |
|---|---|---:|---:|---:|
| Verify-icons | Mallocs | 908 | 2 | −99.8% |
| Verify-icons | Instructions | 25.0 M | 9.54 M | −61.8% |
| Verify-icons | Wall clock | 2,363 µs | 1,331 µs | −43.7% |
| Verify-application | Mallocs | 90 | 2 | −97.8% |
| Verify-application | Instructions | 32.0 M | 31.0 M | −3.1% |
| Extract-icons | Mallocs | 2,611 | 599 | −77.1% |
| Extract-icons | Instructions | 347 M | 331 M | −4.6% |
| Extract-icons | Syscalls | 2,303 | 2,309 | +0.3% |
| Extract-application | Mallocs | 624 | 435 | −30.3% |
| Open-icons | Mallocs | 4 | 4 | 0 |
| Open-application | Mallocs | 4 | 4 | 0 |

- Verifying takes one reader for the run (a `Decompressor` and a 1 MiB buffer): 2 mallocs, whatever the entries.
  Thresholds: `Thresholds/NativeStuffItBenchmarks.Verify-*` (2) and `.Open-*` (4: the catalog).
- Extraction's mallocs are fixed per run, not per entry (19 entries take 435, 208 take 599): Disk's setup and a reader
  per writer, made once (`WriterLocal`). Its system calls are Disk's per file (about 11 per entry with a fork and Finder
  information). No malloc threshold: the writers' interleaving moves the counts between runs.
- Opening maps the file and checks each 112-byte header's CRC-16: 286 K instructions for 19 entries, 548 K for 208.

## 2026-12-12 against unar (XADMaster 1.10.7)

`UnarComparisonTests` (bulk) extracts every classic sample with this package and with `unar -D`, item by item: 584
items with the same paths, data, resource forks, and Finder type, creator, and flags, in 39 archives. Two differences
found and fixed: a folder's Finder information is a `DInfo` (its first 8 bytes a window rectangle, which unar leaves as
zeros, as this now does); and, from the review, a file's method byte with bit 0x10 isn't encryption (XADMaster decodes
the low 4 bits and treats only 0x80 as encryption), and a resource fork exists only with a non-zero size. Dates are local
times in both, but unar applies today's offset from UTC to every date (`NSTimeZone.secondsFromGMT`), and this the offset
in effect on the date (`mktime` then, `LocalTimeConverter` since 2026-12-25; daylight saving included), as NativeMacEncodings reads MacBinary's: the comparison
allows exactly an hour's difference
since 1970 (before, the zone's history differs more: one file dated in January 1904, an unset date, is 32 min 11 s off,
Detroit's Local Mean Time).

## 2026-12-12 StuffIt 5, self-extractors, every method but 6 (against unar 1.10.7 and lsar's manifests)

With the StuffIt 5 container, Windows self-extractors, and BytesCompression's decoders for methods 2, 3, 5, 8, and 15
(Arsenic), the samples read as follows (`BULK_TESTS=1 swift test`, debug):

| | Before (classic only, method 13) | Now |
|---|---:|---:|
| Archives opened | 39 | 119 (39 classic, 80 StuffIt 5 and Mac `.sea`) |
| Forks decoded to their CRCs | 584 | 1,876 |
| Forks refused | — | 99 (encrypted, and 3 forks of method 6) |
| Archives refused | — | 37 (33 StuffIt X until Brimstone decodes catalogs; 4 with recovery records, which lsar can't parse either) |
| Items identical to unar's | 584 | 1,530 |

`ManifestTests` compares every listing with `lsar -j` (under `TZ=UTC`): 113 archives, 1,279 forks, paths in order,
Finder information, sizes, methods, stored CRCs, and modification times, all equal. Samples unar also fails are listed
as damaged: one CRC (Jaz), StuffIt 1's "new DES" encryption (methods 19 and 24 with no encryption bit: decoded as 3
and 8, they fail, as in unar), and one Huffman fork whose stored CRC is wrong (the same fork decodes in four others).
Arsenic forks skip the header's CRC-16 (XADMaster checks none; the stream's CRC-32 is checked by the decoder).

## 2026-12-12 StuffIt X, encryption, split files (against unar 1.10.8)

With StuffIt X (its container, catalogs, and the Brimstone, Cyanide, Iron, Deflate, and RC4-obscured streams), classic
and StuffIt 5 encryption given the samples' known passwords, and StuffIt 7's catalogs read as StuffIt writes them
(`BULK_TESTS=1 swift test -c release`):

| | Before (classic and StuffIt 5) | Now |
|---|---:|---:|
| Archives opened | 119 | 151 |
| Forks decoded to their CRCs | 1,876 | 2,416 (method 6's 3, which unar can't read, included) |
| Forks refused | 99 | 79 (encryption this can't decrypt: StuffIt X's AES, Blowfish, and RC4, classic archives without their `MKey`; StuffIt X's method 7; Darkhorse behind M68k preprocessing) |
| Archives refused | 37 | 5 (4 with recovery records, which lsar can't parse either; 1 StuffIt X with an encrypted catalog) |
| Items identical to unar's | 1,530 | 2,035 (decrypted ones included, with the same passwords given to unar) |

Beyond unar: every StuffIt 7 Mac `.sitx` (unar's catalog reader doesn't byte-align key 10's strings), StuffIt 7 Mac's
encrypted `.sit`s, and XADMaster's own 12-character-password archive decode here to their CRCs; StuffIt X archives in
Windows self-extractors (2009, 2010) verify. The whole fast set runs in 1.3 s (debug, 34 tests).

### Solid StuffIt X streams decode once (M3 Ultra 24P+8E, macOS 27.2.1, release `unwrap`, warm cache)

Each fork of a solid stream decoded the stream from its start (quadratic in its forks: iGlasses' Iron stream holds 33
files). `ForkReader` now goes on from where the last fork of the stream ended, with the decoded bytes past it kept in its
buffer, and `verify` reads StuffIt X forks in their streams' order (failures still listed in the entries' order).
Extraction's writers claim files in no particular order, so a writer's reader rarely goes on from its own last fork:
`SolidStreams` decodes each stream that two or more files share once, whole, into memory (the first writer to need it;
the others wait), hands each fork its slice, and frees the stream with its last file. Streams of one file, stored
streams, and streams over 256 MiB stay with the writers' readers, and the streams held at once take at most 256 MiB
(`maximumHeld`: a review found files alternating between streams held them all; one that doesn't fit decodes alone). A fork gets what decoding it alone gives: whole if it
ends before a failure, the error if it reaches it (`damagedSolidStreams` compares extraction with `verify` and
`contents(of:)` over damaged copies). Forks that aren't shared go straight to their reader (`isShared` is decided once).

| `unwrap` (median wall) | iGlasses (860 KB → 2.58 MB, Iron) | BirdFluWAVE (6.8 MB, Cyanide) |
|---|---:|---:|
| `-t` before | 2.59 s | 2.37 s |
| `-t` after | 0.080 s | 0.47 s |
| unar's `lsar -t` | 0.130 s | 1.01 s |
| `-d` (extract), resuming per writer | 0.17 s | 0.33 s |
| `-d`, streams decoded once | 0.080 s | 0.30 s |
| unar's `unar` | 0.140 s | 1.00 s |

package-benchmark (`stuffit-x-resume` → `stuffit-x-inline`):

| | Instructions | Mallocs | Peak resident | Wall |
|---|---:|---:|---:|---:|
| Extract-solid (iGlasses), resuming per writer | 17.0 G | 1,100 | 164 MB | 160 ms |
| Extract-solid, streams decoded once | 0.703 G | 765 | 52 MB | 73 ms |
| Verify-solid | 0.638 G | 19 | | 70 ms |
| Open-solid (StuffIt X slots without an array per fork) | 3.38 M → 3.16 M | 122 → 50 | | |

Opening a classic archive allocates 4 times again (the folder-depth check keeps each record's depth in the record's
padding, not an array), and `verify` 2 (the stream-ordered fork list only for StuffIt X). Extraction's malloc counts
move between runs with Disk's writer interleaving (icons: 670, 695, 694, 773 across four runs), and application's
stays 79 above `byte-paths` (435 → 514): not the writers' own allocations (a reader, its buffer, the decoder's memory,
two task-allocator slabs each, as before), and not traced further; instructions and times are unchanged.

## Parallel cycles per instruction (2026-12-12; Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

The check NativeRar's verification needed (`NativeRar/RESULTS.md`, "Parallel verification's contended reference
counts"). Verification is sequential; extraction (the writers decode) looped in one process, `/usr/bin/time -l`:

| Archive, extract (rounds) | Writers | Wall | User | Instructions | Cycles | Cycles/instruction |
|---|---|---|---|---|---|---|
| BirdFluWAVE.sitx, 18 files (20) | 1 | 10.81 s | 10.60 s | 91.2 G | 39.0 G | 0.427 |
| | default | 6.53 s | 10.55 s | 91.2 G | 39.0 G | 0.428 |
| DiskCopy_6.4.sit, 1 file (20) | 1 | 0.17 s | 0.15 s | 0.88 G | 0.60 G | 0.685 |
| | default | 0.16 s | 0.14 s | 0.87 G | 0.59 G | 0.681 |

No difference; the samples hold no archive with thousands of entries, so many small forks in parallel are unmeasured.

## StuffIt X's headers read by the word (2026-12-21; Apple M3 Ultra 24P+8E, macOS 27.3.1, Swift 6.4.4)

`StuffItX.Bits` read one bit at a time, and since the Bytes API review (2026-12-15) made a reader and an error mapping
for every header byte: Open-solid had gone from 3.15 to 3.23 M instructions. It's now Bytes'
`BitRegister<LeastSignificantFirst>`: a P2 number comes out of one refill (its count by trailing ones, its value's end by
clearing the count's 1s), and the bit loop is left for a number longer than a refill, past the limit, or cut short.

| Row | Before the review | Before | After |
|---|--:|--:|--:|
| Open-solid (iGlasses, 54 entries), instructions | 3.15 M | 3.23 M | **2.32 M** |
| Open-application, Open-icons (classic headers) | 290 K, 611 K | 292 K, 594 K | 289 K, 591 K |

`StuffItXBitsTests` compares it with the format's definition read a bit at a time: the same values, positions, and
errors, on 400 random inputs cut at every length, and on numbers at the limits.

The recorded +4.7% (OrgPlus) and +2.2% (YellowView) of the command-line tool weren't StuffIt's: every archive cost the
tool the same 8–9 M more since 1.2.1 (`Unwrap/RESULTS.md`, 2026-12-21).

## Decisions, and what's left (from the plan of 2026-12-12)

- **A stated size shorter than the stream ends it** (2026-12-12, the user's decision: keep it). StuffIt's decoders stop
  at the entry header's size and report `.finished`, as XADMaster does, though the stream goes on; the shared decoder
  shape says a size the container states is exact, so more output past it is `.mismatch`. Changing it means: the
  decoders keep decoding past the size to the end code and fail if anything follows (method 13 has an end code; methods
  without one, Huffman and LZW, end at the size anyway); check the corpus first (all 433 method-13 forks end at their
  size today, so the change would refuse none of them, but archives from other writers may differ).
- **StuffIt X's English preprocessor isn't supported** (the user's decision, 2026-12-12): its dictionary is XADMaster's, LGPL data. It's refused by name (`unsupportedMethod`). XADMaster is LGPL-2.1: what it says about the formats is used, its code isn't copied.
- **Dates differ from `unar`'s by an hour across daylight saving time**, on purpose. Classic and StuffIt 5 dates are seconds since 1904 in local time without a zone; ours takes the zone's offset at that date, as MacBinary's do, `unar` the offset now. So manifests and comparisons run under one `TZ`. StuffIt X stores UTC.
- **Without a sample that uses a method, it isn't written**: there's nothing to test it against. CRC-32 covers what a preprocessor made, so a wrong guess is caught.

Not supported, each refused by name:

| What | What's known |
|---|---|
| StuffIt X method 4, Blend | Sub-blocks are found by markers of 0x77, and each sub-decoder has to say exactly how much input it took. No sample |
| StuffIt X method 7 | Probably JPEG; samples from 2009 and 2010, no reference |
| StuffIt X preprocessor M68k | One sample, behind Darkhorse: its stream decodes to its exact size and a consistent resource fork, but the filter wasn't found. Rewriting BSR and JSR between absolute and relative in every variant tried misses the CRC. Next: a state machine as x86's, positions counted for each resource, or a StuffIt X to compare with |
| StuffIt X preprocessors x86, BIFF, PEFF, SPARC, TIFF, WAV, WRT | No samples |
| StuffIt X encryption (AES, Blowfish, RC4), encrypted catalogs | Samples, no reference |
| StuffIt 1's "new DES" (methods 19 and 24 without an encryption bit) | `unar` fails too |

**Split files** (`B0 56 00`, NativeMacEncodings' `StuffItSplit.swift`) were never checked against a real one: the corpus has none. Several parts of one set opened together expand it once for each.
