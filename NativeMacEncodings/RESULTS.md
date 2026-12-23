# NativeMacEncodings: results

The classic Mac encodings Archive Utility opens (NativeArchives/RESULTS.md, step 6), in Swift on Bytes and
Disk: MacBinary I–III, BinHex 4.0, uuencode and `uuencode -m`'s Base64, AppleSingle and AppleDouble. M1 Max, macOS
27.2, Swift 6.4.4 (Xcode 27.3), 2026-11-27. **Other agents were building throughout: wall times here are provisional;
instructions and malloc counts are the measurements.**

## 2026-12-22: MacBinary I that only nearly is

Transfer programs of about 1992 wrote version I headers with bytes that aren't zero after the last field (memory they didn't clear), or didn't pad
the data fork. `unar` and Apple's tool refuse them, and so did this. `MacEncodingFormat(detecting:…holdsArchive:)` now takes one where the caller says
the data fork starts as an archive (NativeArchives: StuffIt's signatures, or a Compact Pro header whose directory would be inside it) and
everything else holds: the bytes every version has as 0, a name without control characters, a printable type and creator, and sizes that end where the
file does (or past it, for a file cut short). A caller that doesn't say gets the strict checks alone.

Over 79,056 files (TestData, /usr/share, /usr/lib, /usr/bin, CoreServices, the system's fonts), 69 more are taken, all of them archives from
ftp.funet.fi that then verify: 68 of `stuffit-samples` and `da/appledraw51.cpt`. No other file passed even without looking inside.

## What Archive Utility does (measured)

Archive Utility doesn't decode these itself. Its binary names `/usr/bin/macbinary`, `/usr/bin/binhex`,
`/usr/bin/applesingle` (one tool under three names, Apple's, 2005–2012), and `/usr/bin/uudecode` with `-p`; it picks the
format by UTI (MacBinary, BinHex, AppleSingle) and by libmagic's "uuencoded or xxencoded text". So Apple's tools are
the reference, scriptable without Archive Utility's dialogs, and were measured directly (Fixtures/make-fixtures.sh
records their output for the tests); Archive Utility itself was run on four samples to confirm.

| Behavior | Measured | NativeMacEncodings |
|---|---|---|
| MacBinary name | Mac Roman → UTF-8, decomposed (NFD), `/` → `:`, cut at a NUL | the same |
| MacBinary names `.`, `..`, `:`-holding | Apple's tool fails (EEXIST, -1401) | `.`/`..`/empty: the input's name less its extension; `:` kept |
| BinHex with a non-ASCII name | **Apple's `binhex` fails** (it falls back to the output directory's own name: EEXIST); Archive Utility shows a dialog | decoded (as unar decodes it) |
| `begin-base64` (`uuencode -m`) | libmagic calls it "ASCII text": Archive Utility refuses it (dialog) | decoded |
| uuencoded file's name | Archive Utility: the input's name less its extension (`sample.uu` → `sample`; `plain` → `plain 2`), mode 0644 (it runs `uudecode -p`) | `begin` line's name, sanitized to one component, mode applied (masked to 0o777, umask) as uudecode does; Archive Utility's naming with `MacEncodingOptions.archiveUtility` |
| Several files in one uuencoded input | uudecode decodes only the first; Archive Utility would write their concatenation | each file |
| A `begin` line that isn't one (`begin is …`) | uudecode stops: "unable to parse file mode" | skipped as text |
| Finder flags kept, BinHex and AppleSingle | 0xAC4E (color, shared, custom icon, stationery, bundle, alias); cleared: on desk, inited, name locked, **invisible**, reserved | the same |
| Finder flags kept, MacBinary | 0x4EFF (the low byte, bit 9, custom icon, stationery, invisible); cleared: inited, name locked, bundle, alias | the same |
| MacBinary's position and folder | kept (`FInfo` 10–15) | the same |
| MacBinary III's extended flags and script | byte 107 & 0x04 → `FXInfo` offset 8; byte 106 → offset 9 (script ≥ 64: the tool fails) | the same (any script; names read as Mac Roman) |
| AppleSingle `FXInfo` | offset 8 & 0x04, the comment ID (12–13) cleared, the rest kept | the same |
| BinHex position | none (the format has none): zeros | the same |
| MacBinary dates | local time since 1904; **creation and modification both set to the creation date** (a bug: its encoder writes both) | both, as the header says (unar does too) |
| AppleSingle v2 dates | UTC since 2000, both kept | the same |
| AppleSingle v1 | decoded; its dates (entry 7) ignored: 2000-01-01 | dates from entry 7 (local time since 1904) |
| AppleSingle's Mac file info (entry 10) | 8 bytes written; **4 bytes (the specification's) refused**: "invalid AppleSingle Mac File info" | either |
| AppleDouble on its own | `applesingle` refuses it; Archive Utility doesn't open it | an empty file with the attributes (Disk's AppleDouble reader for `copyfile`'s), named by its real-name entry or `._NAME` → `NAME` |
| Quarantine | copied from the input to the output | the destination's (NativeArchives copies the input's) |
| Resource fork, Finder info | `com.apple.ResourceFork`, `com.apple.FinderInfo` (none when all zero) | the same |

## Detection

MacBinary's checks, each broken alone in a header and given to `macbinary probe` and unar's `lsar` (probes in
`~/Scratch/step6-mac.noindex/probes`):

| Header | Apple | unar | NativeMacEncodings |
|---|---|---|---|
| byte 0, 74, or 82 not 0 | refused | refused | refused |
| name length 0 | accepted | refused | refused |
| name length 64 | refused | refused | refused |
| a NUL in the name | accepted (cut there) | refused | accepted (cut there) |
| fork ≥ 2^31 | refused | refused (data) | refused |
| II/III: wrong CRC | refused (version I's checks then fail) | refused | refused |
| II/III: minimum version 130 | accepted, a warning | accepted | accepted (refused past 130) |
| I: byte 99 set | accepted | refused | refused |
| I: bytes 101–125 set | refused | refused | refused |
| I: both forks empty | refused ("false-positive MacBinary-I") | — | refused |
| I: forks past the file | accepted (fails decoding) | accepted | refused (MacBinary I has no CRC: this is its strongest check) |

No `.bin` file on this Mac was taken for MacBinary: 17,092 outside the simulators and Siri's assets, and a 1-in-1,000
sample of the other 1.35 million; neither Apple's probe nor these rules accepted any. 20,000 random 256-byte heads:
none of the six formats.

BinHex: the banner `(This file must be converted with BinHex`, case and spacing exact, anywhere (both tools found it
after 100 KB of mail headers); a file named `.hqx` without one in its first 64 KiB is scanned whole when opened.
uuencode: a `begin` or `begin-base64` line with 1–4 octal digits and a name.

## Performance

### Kernels (`Tools/loops`)

| Function | Verdict | Instructions |
|---|---|---|
| `SixBit.decodeUUBlocks` (uuencode: arithmetic values) | `vector128` | 45 per 64 characters (48 bytes) |
| `SixBit.decodeBinHexBlocks` (BinHex: 96-byte window, `tbl` + 2 `tbx`) | `vector128` | 59 per 64 characters |
| BytesBase64's block kernel (Base64) | `vector128` | (Bytes' RESULTS-base64.md) |
| `CRC16.Tables.update` (slicing by 8; `CRC16.update` before 2026-12-06) | scalar | 30 per 8 bytes |

### Benchmarks (package-benchmark, `macenc-initial`)

Inputs: SampleBytes' mixed text and random bytes, a 2 KB resource fork. `Verify` decodes on one task, writing nothing;
`Extract` decodes and writes through Disk (the file replaced each iteration).

| Row (32 MiB decoded) | Instructions | per byte | CPU | Wall (provisional) | Mallocs, 8 MiB / 32 MiB |
|---|---:|---:|---:|---:|---:|
| Verify-uuencode | 137 M | 4.1 | 10.0 ms | 10.0 ms (3.4 GB/s) | 4 / 4 |
| Verify-base64 | 157 M | 4.7 | 13 ms | 13 ms | 4 / 4 |
| Verify-binHex | 298 M | 8.9 | 32 ms | 32 ms | 10 / 10 |
| Extract-uuencode | 161 M | 4.8 | 15 ms | 11 ms | 81 / 81 |
| Extract-base64 | 180 M | 5.4 | 18 ms | 14 ms | 81 / 81 |
| Extract-binHex | 323 M | 9.6 | 37 ms | 33 ms | 102 / 102 |
| Extract-macBinary | 32 M | 0.95 | 5.7 ms | 5.9 ms | 88 / 88 |
| Extract-appleSingle | 32 M | 0.95 | 6.2 ms | 6.2 ms | 88 / 88 |

Mallocs are flat from 8 to 32 MiB (thresholds in `Thresholds/`): no allocation per line, pass, or piece. `Verify`'s 4
(uuencode, Base64) and 10 (BinHex) are the decoder's buffers and the result.

### Against the system's tools

Inputs from macOS's own encoders (`~/Scratch/step6-mac.noindex/make-inputs.sh`: `uuencode`, `uuencode -m`, `base64`,
`binhex encode`, `macbinary encode -t 3`, `applesingle encode`) of `archives-measure.noindex/single/text.txt` (99.8 MB)
and the first 200 MiB of `big.bin`, and 1 MiB of each. Ours: the `File-NAME-extract` rows (`NATIVEMACENCODINGS_INPUTS`;
in process, after opening; the file written through Disk). The tools: `/usr/bin/time -l` (instructions retired, user
+ system, real: the whole process, the best of 3; `measure-tools.sh`), each writing its file into a `.noindex`
directory. All 20 inputs decode byte for byte to their originals (`SystemEncodedTests`).

| Input | Tool | Instructions | CPU | Wall (provisional) |
|---|---|---:|---:|---:|
| text, 99.8 MB, `.uu` (137 MB) | **NativeMacEncodings** | **483 M** | **54 ms** | **46 ms** |
| | `uudecode` | 32.2 G | 2.05 s | 2.40 s |
| text, `begin-base64` (135 MB) | **NativeMacEncodings** | **533 M** | **58 ms** | **41 ms** |
| | `uudecode` (`-m` input) | 16.3 G | 1.62 s | 1.66 s |
| | `base64 -d` (plain Base64, 133 MB) | 14.5 G | 1.45 s | 1.48 s |
| text, `.hqx` (135 MB) | **NativeMacEncodings** | **1.07 G** | **127 ms** | **111 ms** |
| | Apple's `binhex` (Archive Utility's) | 4.10 G | 0.36 s | 0.38 s |
| | `unar` | 43.8 G | 3.28 s | 3.41 s |
| text, `.bin` (MacBinary III) | **NativeMacEncodings** | **88 M** | **17 ms** | **17 ms** |
| | Apple's `macbinary` | 137 M | 0.02 s | 0.03 s |
| | `unar` | 169 M | 0.02 s | 0.04 s |
| text, `.as` | **NativeMacEncodings** | **88 M** | **17 ms** | **18 ms** |
| | Apple's `applesingle` | 135 M | 0.02 s | 0.04 s |
| | `unar` | 167 M | 0.02 s | 0.03 s |
| binary, 210 MB, `.uu` (289 MB) | **NativeMacEncodings** | **998 M** | **96 ms** | **67 ms** |
| | `uudecode` | 67.5 G | 4.44 s | 5.84 s |
| binary, `begin-base64` (283 MB) | **NativeMacEncodings** | **1.12 G** | **113 ms** | **85 ms** |
| | `uudecode` (`-m` input) | 33.9 G | 3.42 s | 4.89 s |
| | `base64 -d` (280 MB) | 30.2 G | 3.13 s | 3.32 s |
| binary, `.hqx` (284 MB) | **NativeMacEncodings** | **2.24 G** | **288 ms** | **247 ms** |
| | Apple's `binhex` | 8.56 G | 0.75 s | 0.79 s |
| | `unar` | 92.0 G | 6.85 s | 6.96 s |
| binary, `.bin` | **NativeMacEncodings** | **184 M** | **36 ms** | **36 ms** |
| | Apple's `macbinary` | 221 M | 0.04 s | 0.05 s |
| | `unar` | 280 M | 0.05 s | 0.07 s |
| binary, `.as` | **NativeMacEncodings** | **186 M** | **37 ms** | **37 ms** |
| | Apple's `applesingle` | 217 M | 0.04 s | 0.06 s |
| | `unar` | 276 M | 0.05 s | 0.07 s |
| text, 1 MiB, `.uu` | **NativeMacEncodings** | **6.6 M** | **0.74 ms** | **0.68 ms** |
| | `uudecode` | 356 M | 0.01 s | 0.02 s |
| text, 1 MiB, `.hqx` | **NativeMacEncodings** | **13 M** | **1.5 ms** | **1.4 ms** |
| | Apple's `binhex` | 102 M | — | 0.01 s |
| | `unar` | 508 M | 0.03 s | 0.04 s |
| text, 1 MiB, `.bin` | **NativeMacEncodings** | **2.6 M** | **0.36 ms** | **0.33 ms** |
| | Apple's `macbinary` | 63 M | — | 0.01 s |

(An empty process, `/usr/bin/true`, is 10 M instructions; the 1 MiB rows' tools are mostly start-up and libraries.)

uuencode and Base64 run 27–67x fewer instructions than `uudecode` and `base64 -d` (322 and 145 a byte against 4.8 and
5.4) and finish 36–87x sooner; BinHex 3.8x fewer than Apple's `binhex` and 41x fewer than unar's, 3.2–3.4x and 28–31x
sooner. MacBinary and AppleSingle are copies (the data fork written from the mapping): the kernel's work, about level
with Apple's tools (which spend the difference starting up); `time -l`'s 10 ms resolution can't split them further.

### Where BinHex's instructions go

Of 8.9 a byte: the 6-bit kernel 1.2, CRC-16 by slicing (30 per 8 bytes) 3.75, the rest the run-length expansion's
scan for 0x90 and copies, and gathering the lines. A carry-less-multiply CRC-16 (as Bytes' CRC-32 folds) would take
most of the 3.75: an open item, not needed to lead (3.2x ahead of Apple's tool).

## Tests

- **Fast** (`swift test`, 30 tests, 21 s debug): every fixture against the reference tools' output, recorded at
  generation time (names byte for byte, data, resource forks, Finder info against Apple's, dates against Apple's and
  unar's, uuencode's modes against uudecode's); several files per input; a `copyfile` AppleDouble (extended
  attributes, via Disk's reader); detection (each MacBinary check broken alone, 20,000 random heads, banners past
  mail headers, extensions); round trips at every boundary (0–3 bytes, a line, a block, the 64 KiB pass, the 1 MiB
  piece) of all eight forms, every line ending (LF, CRLF, CR), files of several pieces; every 17th cut; wrong CRCs
  in each part (and nothing left on disk); absurd sizes (a 2 GiB MacBinary fork, 4 GiB BinHex forks in a few
  characters, a resource fork over the limit, an AppleSingle entry past the file); names with `/`, `..`, `.`, NUL,
  `:`; malformed text; existing items; quarantine and progress; cancellation (no file left).
- **Bulk** (`BULK_TESTS=1 swift test -c release`, 38 s): every cut, every size to 300 bytes of every form, every
  uuencode line length 1–63, 40 MiB of each text form, forks and Finder info on exFAT, FAT32, and HFS+ images;
  with `NATIVEMACENCODINGS_INPUTS`, the 20 system-encoded inputs above against their originals.
- **Each new check broken once**: the BinHex data fork's CRC, the expansion bound on BinHex's claimed sizes,
  MacBinary I's forks-fit check, `..` as a name, and queueing BinHex's file before its resource fork's CRC (which a
  2 KB fork hid: a job queued just before a failure is skipped, so the test now damages the end of a 256 KiB fork):
  each failed its test.

## 2026-11-27, step 7: Disk's duplicate names

One item per file, except a uuencoded input with several sections: Disk's `ExtractionSettings.duplicates` reaches the
planner through `MacEncodingOptions.disk` unchanged (no code changed). Tests: two sections naming one item on this
volume (`a.txt`, then `A.txt`) keep the first (`.keepFirst`), the last under its own spelling (`.keepLast`), or fail
(`.fail`), counted in `report.duplicatesDropped`, the progress at its totals; a second extraction into the same
destination meets the first's file and `existingItems` decides (fail, replace, skip) under every duplicates policy.
Each broken once (the policy forced to `.keepLast`; `existingItems` forced to `.replace`): both failed.

## 2026-12-11 sweep: everything since 26c0059 (baselines `sweep-before` → `sweep-after`, Apple M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4, under load)

A before/after sweep of the change set after 26c0059 (Bytes' and Disk's shared primitives, the archive packages'
adoption): the full suite in a worktree at 26c0059 and in a frozen copy of the working tree, one after the other.
Judged by instructions and mallocs only (Spotlight and another agent's tests were running). No row regressed: by each
row's minimum every instruction count is within +0.3% (`Extract-base64-8MiB`'s p50 +2.2% is its spread: minimum
46.35 → 46.40 M), and the extractions take 2–3 fewer mallocs.

| Row (p50s, `Tools/bench-table`) | Instructions before | after | change | Mallocs before | after |
|---|---:|---:|---:|---:|---:|
| Extract-appleSingle-32MiB | 32 M | 31 M | -3.1% | 106 | 103 |
| Extract-appleSingle-8MiB | 10 M | 9.88 M | -1.2% | 105 | 103 |
| Extract-base64-32MiB | 182 M | 182 M | 0% | 252 | 250 |
| Extract-base64-8MiB | 46 M | 47 M | +2.2% | 132 | 130 |
| Extract-binHex-32MiB | 324 M | 324 M | 0% | 268 | 267 |
| Extract-binHex-8MiB | 83 M | 83 M | 0% | 148 | 146 |
| Extract-macBinary-32MiB | 31 M | 31 M | 0% | 106 | 103 |
| Extract-macBinary-8MiB | 10 M | 9.961 M | -0.4% | 105 | 103 |
| Extract-uuencode-32MiB | 162 M | 163 M | +0.6% | 252 | 251 |
| Extract-uuencode-8MiB | 42 M | 42 M | 0% | 133 | 130 |
| Verify-base64-32MiB | 157 M | 157 M | 0% | 4 | 4 |
| Verify-base64-8MiB | 39 M | 39 M | 0% | 4 | 4 |
| Verify-binHex-32MiB | 298 M | 298 M | 0% | 8 | 8 |
| Verify-binHex-8MiB | 74 M | 74 M | 0% | 8 | 8 |
| Verify-uuencode-32MiB | 137 M | 137 M | 0% | 4 | 4 |
| Verify-uuencode-8MiB | 34 M | 34 M | 0% | 4 | 4 |

**Thresholds re-taken for this machine** (`thresholds update sweep-after`; they were the M1 Max's: Extract 81–102,
failing here before this change set too). The text formats' extractions aren't flat in the size on the M3 Ultra (Base64
130 at 8 MiB, 250 at 32 MiB; the binary formats 103 at both): each 1 MiB piece goes to a Disk writer, and the mallocs
follow the writers that start, at most one per piece and up to the performance cores (24 here, 10 on the M1 Max, where
8 and 32 pieces both used every writer). So the `Extract-*` values are for an **M3 Ultra (24 performance cores, 32 in
all)**; another Mac needs its own (`thresholds update`). Values: appleSingle 103/104, macBinary 104/105, Base64 253/133,
BinHex 269/147, uuencode 252/131 (32/8 MiB); `Verify-binHex-*` 10 → 8, the rest 4 as before. The files now hold
`mallocCountTotal` alone, as every other package's: they held every metric, and the times and peak memory (with no
tolerance) failed every check. Tolerances unchanged (±4 extraction, 0 verification). `thresholds check` passes.

## 2026-12-11 malloc round: decoders' staging from the caller (baselines `b-before` → `b-after`, under load)

The decoders allocated their own staging (`UUDecoder` one 64 KiB `RawStorage`, `BinHexStream` two), verification a
1 MiB scratch array, BinHex's header an 85-byte array, its name a copy, its resource fork an array only to CRC it.
Now `UUDecoder(input:section:staging:)` and `BinHexDecoder(text:staging:)` take the caller's memory: extraction's is
the tail of `PiecePool`'s one allocation (112 KiB for BinHex, 64 KiB for uuencode/Base64); verification's a
48 KiB `InlineArray` on the stack of synchronous helpers (an async frame's comes from the task allocator, which
mallocs), 32 KiB staging and 16 KiB scratch; opening reads the header through 1 KiB on the stack. The header is an
`InlineArray<85, UInt8>`, the name inline (`InlineArray<63, UInt8>`), and verification CRCs the resource fork as it
streams (`checkResourceFork(through:)`). MacBinary and AppleSingle get no `PiecePool` (written from the mapping), and
`ExpectedWork` goes to Disk (`settings.expectedWork`; uuencode's bytes estimated).

| Row (p50s, `Tools/bench-table`) | Mallocs before | after | Instructions change |
|---|---:|---:|---:|
| Verify-binHex-8MiB / 32MiB | 6 | 0 | +1.4% / +1.0% |
| Verify-uuencode-8MiB / 32MiB | 3 | 1 | 0% / +0.7% |
| Verify-base64-8MiB / 32MiB | 3 | 1 | 0% |
| Extract-binHex-8MiB / 32MiB | 91 | 87 | 0% / −0.3% |
| Extract-uuencode-8MiB / 32MiB | 74 | 73 | +2.4% / 0% |
| Extract-base64-8MiB / 32MiB | 74 | 73 / 74 | 0% / −0.5% |
| Extract-macBinary-8MiB / 32MiB | 80 / 81 | 77 | 0% / +3.1% |
| Extract-appleSingle-8MiB / 32MiB | 80 / 81 | 76 | 0% |

Verify-binHex's +1% is its smaller staging (16 KiB of characters a pass, not 64 KiB) and zeroing 48 KiB; extraction's
instruction changes are within its spread (counts at the M granularity). uuencode's and Base64's last verify malloc is
the copy of `files` that carries the decoded sizes back (`verify()`'s `[MacEncodedItem]`): removing it needs a
different return shape. Times need a quiet machine.

## 2026-12-11 malloc round, follow-up: `verify()` returns counts, names as spans (baselines `f-before` → `f-after`, under load)

`verify()` returns `MacVerification` (`fileCount`, `dataForkBytes`) instead of a copy of `files` with the decoded
sizes; NativeArchives discarded the result. `planMapped`/`planBinHex`/`planStreamed` read the name's bytes from the
`String` itself (`name.utf8.span.bytes` where each path is made) rather than `Array(name.utf8)`. New `StagingTests`:
BinHex at staging sizes 7, 8, 13, 128, 1031, 64 KiB and uuencode/Base64 at 128, 129, 1031, 64 KiB (their minimum is
a line's 128), each against the 64 KiB decode and the original (rounding a pass to 8 characters instead of 4 fails
the 7, 8, 13 cases).

| Row (p50s) | Mallocs before | after | Instructions |
|---|---:|---:|---:|
| Verify-uuencode-8MiB / 32MiB | 1 | 0 | 0% |
| Verify-base64-8MiB / 32MiB | 1 | 0 | 0% |
| Verify-binHex-8MiB / 32MiB | 0 | 0 | 0% |
| Extract-uuencode-8MiB / 32MiB | 74 | 72 / 73 | −2.4% / 0% |
| Extract-base64-8MiB / 32MiB | 73 | 72 | 0% |
| Extract-binHex-8MiB / 32MiB | 87 | 86 / 87 | 0% |
| Extract-macBinary-8MiB / 32MiB | 76 / 77 | 75 / 76 | 0% |
| Extract-appleSingle-8MiB / 32MiB | 76 | 75 / 76 | 0% |

Extraction's −1 is the name copy (counts vary by one or two between processes). Every Verify row now reaches 0.

## Found on the way

- **Swift 6.4.4's optimizer crashed** (CopyPropagation, the ownership verifier: "Found ownership error", a
  `mark_dependence` on a `RawStorage`'s borrow that ended first) on `MutableRawSpan(_unsafeStart: storage.base, …)`,
  `storage` a class stored in a `~Copyable` struct, in a `mutating` method; release builds only. Binding the pointer
  to a local first compiled (`BinHexStream.gather`, `UUDecoder.readUU`/`readBase64`). The crashing file is in
  `~/Scratch/step6-mac.noindex/compiler-crash`; not reduced or reported yet.
- An `ArraySlice` compared with `==` to an `Array` inside `#expect` compiled and always failed: compare `Array`s.

## 2026-12-11 malloc round total (`sweep-after` → `round-after`, quiet machine; M3 Ultra 24P+8E, macOS 27.2.1, Swift 6.4.4)

The two sections above plus Disk's allocation-free lane jobs and writer clamp (`expectedWork`), and Bytes' `RawStorage`.

| Row | sweep-after mallocs | round-after mallocs |
|---|---:|---:|
| Verify-binHex-8MiB / 32MiB | 8 / 8 | 0 / 0 |
| Verify-uuencode-8MiB / 32MiB | 4 / 4 | 0 / 0 |
| Verify-base64-8MiB / 32MiB | 4 / 4 | 0 / 0 |
| Extract-binHex-8MiB / 32MiB | 146 / 267 | 84 / 84 |
| Extract-uuencode-8MiB / 32MiB | 130 / 251 | 72 / 72 |
| Extract-base64-8MiB / 32MiB | 130 / 250 | 72 / 72 |
| Extract-macBinary-8MiB / 32MiB | 103 / 103 | 73 / 74 |
| Extract-appleSingle-8MiB / 32MiB | 103 / 103 | 73 / 74 |

Thresholds re-taken: every Verify gate 0 (was 4–8), Extract gates 73–86 (were 103–269: the text formats no longer
grow with the input). Fast tests 38 pass (with the staging-size differential), bulk 5.

## 2026-12-21: one writer for one file (Apple M3 Ultra 24P+8E, macOS 27.3.1, Swift 6.4.4; mallocs per extraction)

An encoded file is one or two forks, and Disk now starts one writer for it instead of one per core
(`Disk/RESULTS.md`, 2026-12-21). Thresholds lowered: MacBinary and AppleSingle 60 → **48**, BinHex 73 → **63**.

## 2026-12-22: cold files (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2–3)

Whole `unwrap expand` runs from a fresh APFS clone (its own page cache: cold; read once first: warm), before and after interleaved, medians in ms (one file of 145.7 MB; Disk's shared read-ahead, `Disk/RESULTS.md`, same date):

| File | Cold | Warm |
|---|---:|---:|
| MacBinary | 261 → 42 (−84%) | 32 → 32 |
| BinHex | 420 → 157 (−63%) | 153 → 153 |
| uuencode | 276 → 79 (−71%) | 64 → 65 |
| Base64 | 270 → 80 (−70%) | 64 → 64 |

A mapped data fork is written up to where the next stretch is asked for (it was one write). uuencode's open looks for the files'
end lines over all of the text, so it asks for the text first (256 MiB at most).
