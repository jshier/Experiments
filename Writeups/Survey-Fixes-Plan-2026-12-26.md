# Plan: the bugs and quick wins of the 2026-12-26 survey

From the survey's reports (`~/Scratch/survey-1226.noindex/*/REPORT.md`). Numbers in brackets are the survey's. Machine: M1 Max (8P+2E). Not in here: everything else on its list.

| Lane | Owns | Items |
|---|---|---|
| JSON and swing | `Bytes`, `BytesSerialization`, `JSONComparison`, `swerf`, `swing`, NativeAEA's `WKMS.swift`, NativeArchives' `ContentCommands.swift` | 1, 13, 14, 3 |
| archives | `NativeAEA` (else), `Disk`, `BytesCompression`, `NativeArchives` (else) | 2, 5, 6, 7 |
| tools | `Tools`, the packages' `bench`, `compare`, `servers` scripts | 4, 23 |
| parser | `~/Code/swift-argument-parser`, branch `combined`, in a clone | 8 |

*Archives* and *parser* work in clones, and are merged afterwards; the others in the live tree, where they are alone in what they own.

## JSON

**[1] Where a text is wrong.** One rule for `.text` errors: `offset` is the first byte that can't be there. For `insufficientData` it's the text's end, for `trailingData` the first byte after the value that isn't a blank, for `limitExceeded` the value or
bracket that is one too many. `JSONScalarReader`, which reads a wrong text again anyway, knows it once it doesn't step over a byte before it has accepted it. `[1, nope]` 5, `[1,]` 3, `[01]` 2, `{"a" 1}` 5; in a string that isn't UTF-8 the first such
byte; for half a surrogate pair its backslash. The path stays the one the type's reading noted. The description names the byte for these too. Only the failing path changes.

**[13] One way to read a `JSONValue`.**
- `JSONValue(json: RawSpan | [UInt8], maximumDepth:, maximumValueCount:, invalidText:) throws(JSONReadingError)`. `init(parsing:)` goes. Clients: swerf (catches everything), `WKMS` (throws `BytesError` on: maps a `.text` reason to it), comparisons, tests.
- `JSONReader`, `JSONReader.validate`, and `JSONStream.next()` keep `BytesError`: they are the index's, which knows no place.
- `JSONView.PathStep` goes, `JSONPathComponent` stays; a path's text (`[0].id`) is public.
- `JSONValue.text(_:)` becomes `json(_ style:)`, beside `JSONWritable.json()`.

**[14] Integers.** `JSONValue(_: some BinaryInteger)` and `JSONObject.append(_:_: some BinaryInteger)`: what `Int64` doesn't hold becomes a `.double`, as when it's read. `JSONValue.integer(as:) -> T?`, strict as `JSONView`'s: a `.double` counts if it's
whole and within ±2^53 (past that it may have been rounded). `integer` stays as it is: lossy, documented, the same in `JSONView`, and what iperf3's protocol needs. swerf's `wholeNumber`, `number`, and `integer(_:)` go.

Checks: the differential and grammar tests as they are, on `error.reason`; a table of places; every error's offset against a slow oracle (the shortest prefix that no longer can be completed, found by trying) over the mutated corpus; `JSON*` instruction and
allocation thresholds; codegen gates.

## [3] swing's output

`put`, `complain`, and `flush` wait when the descriptor takes no more (`EAGAIN`): `poll` for it and, in a run, for the signals' queue too, so that a signal which came just before isn't missed. What ends a wait is what ends a write that blocks: `complain` at
the first stop, `flush` at the second. This differs from `/sbin/ping`, which loses text; said in `ARCHITECTURE.md`. Test: more than a pipe holds, through one that doesn't block, arrives whole.

## Archives

**[2] The short file.** `LateFileSink` treats a file whose entry says `mayContinue` as `ExtractionSink` does: opened with `beginStreamedFile`, its last piece held back until the entry ends, planned bytes counted. The state both keep (pending range, large
file, last piece) moves into one struct that both own, so that the next branch can't be missed. Test: `segprobe`'s case (`~/Scratch/survey-1226.noindex/dedup-archives/seg`), several members with only a later, empty name selected, for sizes around a member's.

**[5] Lanes.** `min(5, clusterCores ?? 5, max(2, performanceCores / 2))`: 4 here, 5 on the M3 Ultra as now, and still 2 with 4 performance cores, which nobody has measured. Checked for each kind of `SystemResources` in Disk's tests. Measured again here with
small files, large files, compression, and quarantine; `VolumeSlots.defaultWidth` follows it, so two extractions at once are measured too.

**[6] Zstandard after the window wraps.** The probe copies in 16-byte steps where `memmove` was called, and may write up to `wildCopyOverrun` bytes past the copy. **In a wrapped window those bytes are old history**, which a later match may still reach unless
the buffer is larger than the window by at least that much: prove it from how the buffer is sized, for every window size and block size, or don't write past the end (a last step that overlaps backwards does without). Tests: matches at exactly the window's
size right after each such copy; small windows; the truncation sweeps; the reference decoder's output.

**[7] `unwrap test A B C…`.** Archives side by side when they are small, one that fills the machine by itself. Limits: cores, and memory (a small archive can ask for a large window). What's printed, on both outputs, stays in the command line's order and in
one piece for each archive; the exit status, Ctrl-C, and password prompts as now. One archive alone takes the path it takes today.

## Tools

**[4]** Empty fields in tab-separated lines (`doctor`, `codegen-gates`); `--help` from any folder in the seven drivers; `swurl/compare` says why a tool failed; `swerf/compare`'s usage; exit 2 for an option without its value; `doctor` tells when a package's mirror
for swift-argument-parser is missing. **[23]** `bench-table` reads `results.json` itself: the same output as now over every saved baseline, compared before the old way goes. `slim-baselines --check` in batches; `codegen-gates` rows side by side, output in the
file's order. Each with a test in `Tools/tests`.

## [8] The parser without Foundation

A package trait, on by default, that keeps `LocalizedError`; the tools without Foundation of their own (swurl, swing, swerf) turn it off. The help dump's JSON is written by a small encoder in the parser, the same with and without the trait, equal to
Foundation's sorted and indented output byte for byte. What changes without the trait: an error that only has `errorDescription` is described by `String(describing:)`. The three tools throw none. Checks: the parser's tests both ways, the tools' suites, launch
instructions before and after.

## Order, and what ends it

1. This plan is reviewed. 2. The lanes run. 3. Merge, then the tests, thresholds, and codegen gates of what changed and of its clients. 4. One reviewer reads the merged change (new public API, unsafe code in [6], concurrency in [7]). 5. Quiet timings, records,
`swiftformat`, and a last build without warnings. Nothing is committed in this repository; the parser's change is a commit on its local `combined` branch, which SwiftPM needs.

## After the review (these replace what's above where they differ)

The review's report: `~/Scratch/survey-1226.noindex/fix-reviews/REPORT.md`. All of its findings are accepted.

- **[1]** One rule, no exceptions but one: the first byte with which the text can't become JSON any more (so the `x` of `["\ud800x"]`). A character that isn't UTF-8 is named by its first byte, and counts before what's wrong after it. For every `.text` error, the depth's limit too, the byte-by-byte reader's
  reason, place, **and path** are taken: the scanner's path stops short of the place in half of the cases. `JSONStream`'s own errors (no array, something after it) have no place in a value: 0, documented. The oracle tries completions on the *other* reader.
- **[14]** Below 2^53, not up to it: 2^53 + 1 is read as 2^53.
- **[2]** Simpler: the first walk goes past all of a refused file's bytes anyway. It notes the true size with the refused entry when that ends, so the totals are right, and the late walk opens a plain file whose size is known. The header's size stays apart for the check of its first member; what's left over from a block
  (`pending`) isn't used for such files. Tests: 2, 3, and 4 members, an exact multiple, two late names, compression asked for; contents, `expectedBytes`, `fileBytes`, `unreleasedBuffers`.
- **[5]** `max(2, min(5, clusterCores ?? 5, performanceCores / 2))`; `NativeArchives`' `DecoderCountTests` and `unwrap`'s help follow; thresholds of every format.
- **[6]** Safe as the probe has it: a window's end is at least its size + 33 bytes into the buffer when it wraps, a copy writes at most 31 bytes past its end, so none reaches what a match still can. The proof goes beside the code. Only `destination + count + 32 <= limit` is asked. The test: a fresh decoder, blocks that sum to
  exactly the window + 33 before it wraps, copies of 17 bytes, an offset of the whole window; it must fail with 32 bytes less in `reserve`.
- **[7]** An archive is admitted before it's opened, in the command line's order: `min(cores, --decoders)` shares, by its size on disk, all of them for a large one; then memory, half of the machine's over the estimate, one at least. Dictionary and window limits are never divided. One list of what's printed, with its stream, per
  archive; the first unfinished one writes directly. An archive asks for a password only once all before it are printed. After Ctrl-C, what finished archives found is printed.
- **[8]** The parser's manifest needs tools version 6.1 for traits: a `Package@swift-6.1.swift` beside it, so that nothing changes for older ones.
- **[23]** `bench-table` is compared within the digits that `baseline read` prints. Other tools that read tab-separated lines the same way are checked too.
