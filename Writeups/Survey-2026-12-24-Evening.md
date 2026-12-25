# Survey: missing Bytes APIs, and performance left to gain (2026-12-24, evening)

A list to choose from, after the shared APIs and secret clearing built the same day. Two surveyors read and measured; nothing here is built. Machine: Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1, Swift 6.4.4, busy, so
figures are instructions (the least of several runs) and cycles only a hint. "Recorded" means taken from a `RESULTS.md`, mostly from the M3 Ultra. S is under an hour, M a few hours, L a day or more.

## What I'd do, in order

1. **F1**, the wrong symlink target: a bug.
2. **P1**, swurl without Foundation: a fifth of what a small request costs.
3. **P2 and P3**, the x86 filters in 7z.
4. **A1**, Mac dates: 88% of listing a large StuffIt archive.
5. **A2 to A6**, the small shared helpers, as one pass.
6. **P4**, `unwrap` without Foundation: the largest gain and the largest job. Its hard part needs a decision first.

## Faults

| ID | What | Where | Size | How sure |
|---|---|---|---|---|
| F1 | A ZIP symlink that can't be read (bad CRC, cut short, wrong password) is listed with whatever bytes came before the error as its target. The comment there says it's listed without one | NativeArchives `ZipReading.swift:109-117`; `Links.swift`, `ExtractionSelection.swift` use the target | S | Reproduced with a bad CRC |
| F2 | RAR and cabinet sets: a folder that can't be read is reported as a missing volume | NativeRar `Volumes.swift:362`, `CabinetSet.swift:165` | S | Read |
| F3 | The record says BCJ "isn't on any default path". Brew's 7zz used it for seven of seven x86 programs at `-mx=5` | `Native7z/RESULTS.md` (corrected) | done | Measured |

## Performance

| ID | What | Measured | Size, risk | Verdict |
|---|---|---|---|---|
| P1 | **swurl without Foundation.** Only argument-parser brings it in, in one file (`LocalizedError`, and `JSONEncoder` for a hidden option). Needs a trait or a small JSON writer in the fork, and a check that error texts stay the same | One small request: 55.4 → 44.5 M instructions, 20.8 → 16.5 M cycles, 734 → 98 libraries loaded. System curl: 42.7 M, 18.4 M cycles. (This Mac has a stand-in for the parser's fast branch, so the saving there may differ) | S, low | Do |
| P2 | **7z's x86 filter (BCJ) looks for the next call 16 bytes at a time.** `X86Calls.forEach` can't be used as it is: it always skips four bytes after a match, BCJ remembers the last three. Probes: `~/Scratch/bcj-probe.noindex` | The filter: 13.8 → 2.15 instructions a byte, 2.45 → 1.08 cycles, same output. A whole 5.2 MB archive: about 9% of instructions, 3% of cycles (arithmetic) | S, low | Do |
| P3 | The same for BCJ2's marker scan | 11.9 → 2.5 instructions a byte, 2.37 → 1.45 cycles | S–M, low to medium | Do, with P2 |
| P4 | **`unwrap` and `nunzip` without Foundation and CoreFoundation.** All or nothing: a Swift program launches in 10.5 M instructions, with CoreFoundation 22.3 M, with Foundation too 23.2 M. NativeAEA (9 of 13 files need only Darwin; that builds) and the parser are easy; `FileManager`, `URL`/`Data` in ZIP's and AEA's API, normal forms, and `URLSession` for WKMS are work; localized numbers and sizes in `unwrap -l` are the hard part | Launch: 57.6 M; about 11 M expected, not built. `unzip -t` on a tiny ZIP takes 10.1 M, 7zz 32.3 M, `unwrap` 57.1 M. Every row `unwrap` loses in `COMPARISONS.md` is launch time (recorded) | M–L, medium | Do in stages |
| P5 | Fewer libSystem symbols in `unwrap` (158 bound; swurl binds 85) | 94 symbols cost a C program 4.95 M instructions, 0.8 M cycles | S–M, low | Maybe, after P4 |
| P6 | Disk's own Unicode case folding in place of CoreFoundation's | 18.7 K instructions a name; 4.6% of extracting 4,000 files with accented names | M, medium | Only with P4, which needs it |
| P7 | swurl `-Z`: state in locals in `ParallelClient`, for fewer exclusivity checks. (Turning the checks off doesn't compile) | 7% of samples: the most there is to gain | M, medium | Maybe |

Where the time goes otherwise: swurl's small requests are 60 to 70% `recvfrom` and `sendto`, a 1 GB download over 90% `recvfrom`; 4,000 small files extracted are nearly all `openat`, `close`, `pwrite`. 5,000 small HTTP/1.1 requests take swurl
458 M instructions and brew's curl 1,598 M.

## Shared APIs

| ID | What | Who gains | Size, risk | Verdict |
|---|---|---|---|---|
| A1 | **Mac dates through `TimeZoneRules`** instead of `gmtime_r` and `mktime` (Disk `FinderInfo.swift:152-166`; StuffIt, MacBinary, AppleSingle, LHA) | `mktime` is 31 to 33 K instructions a call. Listing 20,000 StuffIt entries: 1,426 M with dates, 170 M without | S–M; needs a differential test over skipped and repeated hours | Do |
| A2 | The existing `append(copying:)` at 14 sites that write `withUnsafeBytes { append(contentsOf:) }` | 14 `unsafe`s | S | Do |
| A3 | **`UnsafeMutableRawBufferPointer.withOutputRawSpan`** in Bytes | 24 hand-built `OutputRawSpan`s (17 outside Bytes), about 40 `unsafe`s; at least 10 skip `finalize` when they throw | S | Do |
| A4 | **ASCII blanks**: `isASCIIBlank`, `trimmingASCIIBlanks()`, and the digit, letter, and hexadecimal helpers that exist (`HTTP1/BodyStages.swift:185` writes its own) | About 10 private predicates, 25 inline tests, 6 trims, 45 digit or letter tests, 3 hexadecimal copies | S | Do |
| A5 | swurl's dates on `UTCDateTime` (`UTCTime.swift`, `LooseDate.swift:144`) | Two copies of calendar arithmetic | S | Do |
| A6 | Test and benchmark helpers: endian builders (about 26 in 21 files), `removeOutput()` (8), a `SplitMix64` | Test code only | S | Do |
| A7 | A path buffer for planners in Disk (ZIP, 7z, RAR, cabinets, AEA) | Five copies of the same steps round `EntryPath.sanitize` | S–M | After A2 to A6 |
| A8 | One failure and one summary type for the formats, and their `extract` wrappers | 30 to 40 lines in 7 or 8 packages | M | Maybe |
| A9 | `PathRef` from a C string | 32 to 47 `unsafe`s in Disk | S–M | Maybe |
| A10 | Unicode normal forms in Disk | P4 needs it | M | With P4 |

## Left from before

Not in the tables, and still open: a v6 RPM's payload SHA3-256 (needs a fixture); seeded test handshakes for the NIST curves; PBKDF2-SHA1 two blocks at a time for WinZip AES (4i in `New-Code-Survey-2026-12-24.md`); `--trace`'s hexadecimal column
(4l). `ThreadLock` to `Mutex`: the reason against it was that swurl didn't link `Synchronization`. It does now, so it's worth another look, for the code's sake.

## Rejected

`makeRoom(for:)` in Bytes (the two sites differ), `X509Time`, one byte-keyed hash table, one decimal parser. LZMA against 7zz: 1.5 times the instructions, level in cycles. PPMd: fewer instructions than 7zz.

## Not looked at

Profiles of swurl over TLS and HTTP/3, uploads; the RAR, StuffIt, cabinet, LHA, TNEF, and AEA decoders; a `Tools/loops` pass over everything; SocketStream, MQTT, and the app beyond a search; Linux branches. Two measurements want a quiet machine: P7
(two runs of one binary differed by 9%), and Disk's file-system widths on this Mac, whose formulas rest on the M3 Ultra alone.
