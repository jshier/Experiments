# Fuzzing, PNG's colors and encoder, `@JSONRecord` enums, small features, memory

Status: planned and reviewed 2026-12-29 (two reviews; **the section "After the reviews" at the end wins over what is above it**). The user: "Plan, review, and implement 2 [the fuzzing tool], 4 [PNG] (implementing the color management and other bits natively, only bridging to CoreGraphics for comparison), as well as @JSONRecord for enums, the check tool improvement, the
smaller feature improvements [PPMd in ZIP, IPv6 in swing, Quick Look and drag-out in the app's inspector], the aea memory (and other archive types) investigation. We should try to minimize the memory needed to maintain maximum performance, buffering only what's needed."

Not in it: creating archives, WebP, servers, committing, releasing.

## 1. Fuzzing: `Tools/fuzz` and the package `Fuzzing`

Why now: 43,000 damaged archives went through `unwrap` before the parallel decoders existed, `extract` wasn't among them, and most mutants died at a header's CRC.

- **In process, guided by coverage.** A package `Fuzzing` (depends on what it tests, nothing depends on it). Built with `-sanitize-coverage=edge,trace-pc-guard` (and `trace-cmp` if it helps), the callbacks are ours, a few lines of C in the package: Xcode has no libFuzzer runtime. The loop is Swift: corpus, mutations (bits, bytes,
  integers of interest, blocks copied, removed, and spliced, sizes edited, a dictionary for each format), new edges keep an input, the corpus is minimized. Seeds fixed by `--seed`, so a run repeats.
- **Checksums don't stop it**: a target may repair its input's checksums after a mutation (ZIP's CRCs, PNG's chunks, gzip's trailer, 7z's headers, xz's blocks).
- **Targets**: every decoder of BytesCompression (whole and in steps); `ParallelInflater` and `ParallelInflateSource`; each archive format through `Archive`: list, verify, **extract** (into a directory of its own on a RAM-free scratch folder, removed after each run); PNG decoding and color profiles; JSON (index, records, the text writer's round trip); DER, X.509, PEM; HTTP/1, HPACK, QPACK, HTTP/2 and
  HTTP/3 frames, QUIC packets, TLS records and handshakes, WebSocket.
- **Differential where there's a second answer**: one lane against several, one step against whole, each decoder against its reference codec (`BytesReferenceCodecs`), list against extract. That finds wrong output, not only crashes.
- **Properties checked for every input**: no crash (traps included), no sanitizer report, a time limit and a memory limit in proportion to input and output, nothing written outside the destination, nothing left behind, all buffers returned.
- **Crash handling**: each worker is a process; the parent keeps the input that a worker was at (a file mapped by both), starts another, and minimizes what it found. Findings go to `~/Scratch/fuzz.noindex/TARGET/`.
- **`Tools/fuzz [--time S] [--workers N] [--sanitize address|thread|none] [--seed N] TARGET…|--list|--all|--replay FILE`**; exit 1 if anything was found. A minute by default. Regressions go into the packages' tests as made inputs, never as a fuzzer's file without a generator.
- What it finds is fixed as part of this.

## 2. `Tools/check --changed`

- **`--changed [REV]`**: packages with files that differ from `REV` (default `HEAD`), untracked ones included, and then every package that depends on them, by the `path:` dependencies of the manifests (`Benchmarks` packages count as their parent's). `--no-clients` leaves those out. `--list` prints what would run, and why. Files outside any package: `Tools/` runs `Tools/tests/run` for the tools changed;
  Markdown alone changes nothing.
- **Too much at once**: five bundles beside each other failed today by time limits alone (load 130), and passed one after the other. Bundles get weights: those known to fill the machine (measured: CPU time over wall time, kept beside the tool) run with less beside them. A bundle that failed *only* by time limits runs once more alone, and the line says so.

## 3. PNG: colors, orientation, encoder (BytesImage)

CoreGraphics, ColorSync, vImage are for comparison in tests and `ImageComparison`: never linked by the library.

**3a. What a file's numbers mean.** `ColorSpace`: primaries, white, and a transfer function (parametric of seven numbers, PQ, HLG, or a table), or an ICC profile's lookup tables. `PNGInfo.colorSpace(of:)` by the third edition's order: `cICP`, `iCCP`, `sRGB`, `gAMA` with `cHRM`, else sRGB (and says that it was assumed). `ICCProfile` reads versions 2 and 4: matrix and curves (`curv`, `para`), gray, `chad`,
the `cicp` tag, and `mft1`, `mft2`, `mAB`. Anything damaged: a `BytesError`, and the decoder goes on as if there were no profile, with a warning.

**3b. Conversion.** `decode(…, in: ColorSpace?)`: `nil` as today, no cost. Else each converted row goes from the file's space to the target's (sRGB, Display P3, any other), relative colorimetric, to all formats, before alpha is multiplied; `rgba16Float` (linear, extended) is new, the only one that keeps HDR. Tone mapping isn't done: PQ and HLG to an 8-bit format is `.unsupported` rather than wrong.
- *The same space, or one that comes to the same in 8 bits*: found before the first row, and nothing is done.
- *Palettes*: the 256 colors are converted, not the pixels.
- *8 bits*: decoded by table to linear, matrix in SIMD, encoded by a table or a polynomial, whichever is faster and within one step of ColorSync. *16 bits*: in Float, polynomials.
- Goal: faster than skcms, lcms2, vImage and ColorSync on one core; a quarter of decoding's time or less for 8 bits. Memory: tables of some KB per decoder, one row.

**3c. Orientation.** `PNGInfo.orientation(of:)` from `eXIf`. `decode(…, orientation: .applied)` writes upright: flips by where rows go and how they're written, quarter turns by transposing each group of rows into the output's columns as it comes. No second image in memory.

**3d. `PNGEncoder`.** Any `PixelFormat` in, a file out, in the caller's memory or in pieces to a closure (so that a file needs no buffer of its own size).
- `level`: from "fast" (one filter, matches at one place) to 9; `lanes`, over `ParallelDeflateEncoder`. Filters by the least sum of absolute differences, all five made in one pass over a row, 16 bytes at a time; levels say how many are tried.
- *Smaller types without losing anything*: opaque images without alpha, gray, 16 bits that are 8, up to 256 colors as a palette (1, 2, 4 bits). One pass over the pixels, which stops as soon as nothing is left to win.
- Metadata: color space as `sRGB`, `cICP`, or `iCCP`; density; orientation.
- Memory: two rows, one group of filtered rows, and the compressor's.
- Goal: at each file size, faster than every other encoder of `ImageComparison` (libpng, libspng, lodepng, fpng, fpnge, the Rust `png` and `mtpng`, zune-png, ImageIO); and at each speed no larger. `./compare --job encode` draws that.
- Every file is decoded again by BytesImage and by libpng in tests: the same pixels.

## 4. `@JSONRecord` for enums with associated values (Bytes)

Three shapes of text are in use:

```swift
@JSONRecord enum Shape { case circle(radius: Double), square(side: Double), empty }          // {"circle":{"radius":1}}, as Swift's own Codable writes it
@JSONRecord(tag: "type") enum Event { case push(Push), ping }                                 // {"type":"push", …Push's members…}
@JSONRecord(tag: "type", content: "data") enum Event { case push(Push), count(Int), ping }    // {"type":"push","data":{…}}
```

- Without a tag it's `Codable`'s shape exactly (`_0` for unlabeled values), compared with `JSONEncoder` and `JSONDecoder` case by case.
- With a tag among the members: a payload of one unlabeled value has to be a record; labeled values are members beside the tag. The tag is nearly always first: then it's one pass. If it isn't, the members before it are gone past, and the object is read again from its start once the tag is known: at most twice, whatever the text.
- With a tag and content: the content waits in place (its offset) if it comes before the tag.
- `@JSONName` for cases; `@JSONUnknown` on a case without values takes tags that nobody knows. Without it they're refused by name.
- Cases are told apart as names are today (`Slots`); no allocation beyond the values' own. Writing: literals.
- Gates: a tagged enum with the tag first costs at most 10% more instructions than the struct itself. Compared with serde's three representations in `JSONComparison`.

## 5. Small features

**5a. PPMd in ZIP** (method 98): PPMd variant I, revision 1, with its three ways to restore a full model. `PPMdH`'s memory, allocator, and range decoder's protocol are shared where they're the same; a port of 7-Zip's `Ppmd8` (public domain) as `PPMdH` is of `Ppmd7`. `Decompressor` gets the method, ZIP a case; `unwrap` and the app need nothing. References: `7zz`, and files at every order, memory size, and restoration method. Also 7-Zip's
own limits (order 2 to 16, 1 to 256 MB) and the memory budget.

**5b. IPv6 in swing.** `/sbin/ping` has none; macOS has `ping6`, with other letters for other things. So: `swing -6 HOST`, an IPv6 address as the host, or a name that has only IPv6 addresses, sends ICMPv6 echoes with *swing's* options where they have a meaning there (`-m` is the hop limit, `-S`, `-b`, `-I`, `-z`, `-K`, sweeps), and `ping6`'s lines and statistics. Those with none (`-M`, `-R`, `-r`) are refused by name. `-4` is what it is today. A
program named `ping6` or `swing6` (a link) means `-6`. The kernel makes ICMPv6's checksum. Hop limits come as `IPV6_RECVHOPLIMIT`. A scope (`fe80::1%en0`) is taken and shown. Compared line by line with `/sbin/ping6` on `::1` and, opt-in, beyond.

**5c. Quick Look and drag-out in the inspector.** Space (and the context menu) previews the selected files; dragging rows or map tiles to Finder extracts them there.
- Nothing is extracted before it's asked for: `QLPreviewPanel` asks for an item's URL as it's shown; dragging gives file promises (`NSFilePromiseProvider`), kept on a queue of their own.
- Both use the extraction there is: a private staging folder on the destination's volume for promises, a temporary one for previews, which goes when the panel closes or the window does, and by the sweep at the next launch after a crash.
- Only the files asked for are decoded, and in a solid archive only as far as they need. One extraction for one drag. Quarantine as an expansion has it. Previews over some size ask first. Passwords: as entered in the window.

## 6. Memory of decoding

**What the numbers were**: `compare-cli`'s "peak memory" is the resident size, mapped pages of the archive included. Xcode's `.aea`: 2,871 MB resident of which 694 MB are ours (footprint) in `test`; the `.xip` 827 and 765. So:

- **6a. Report the footprint** in `compare-cli`, beside the resident size, and correct `COMPARISONS.md`.
- **6b. Measure each format**: wall, CPU, and footprint of `test` and `extract` with each of the numbers that decide it (decoders, buffers waiting, writers' queue, dictionaries), one at a time, on this Mac, and by described machines for the counts. Formats: `.aea`, `.xip`, `.aar`, `.tar.*`, `.pkg`, 7z (solid, large dictionaries), RAR 4 and 5, ZIP (large entries, many), XAR, `.deb`, `.rpm`, cabinets, StuffIt.
- **6c. The rule**: the least memory within 1% of the best time (within the noise of eight interleaved runs) is the default. What may bring it, in the order of promise:
  1. fewer buffers waiting: they exist so that a slow first segment doesn't stop the others; how many are really used is counted, not assumed;
  2. buffers taken when a decoder starts to write, not when it's planned, and given back as the consumer goes through them, in parts, not when it's through;
  3. memory made as it's first touched, and never zeroed;
  4. writers' copies: write from the decoder's buffer where a file is whole in it;
  5. dictionaries no larger than what the stream really has left.
- **6d. PNG and the image encoder** by the same rule (`lanes + 2` buffers of 4 MB today).
- Budgets stay bounds for hostile files; defaults are what's needed. Everything by `SystemResources`, as now.

## Order and who does what

Six pieces that touch different packages: (A) fuzz and check, (B) PNG color and orientation, (C) the encoder, after B's interface is there, (D) JSON enums, (E) PPMd in ZIP, then swing's IPv6, (F) the app. (G) memory: measured first, while the machine is quiet, during this plan's review; its changes after that. At most three that build at once. Each with its own scratch clone where packages are shared (Bytes: D; BytesCompression: E and C), merged by
hand into the tree. Then: fuzz everything that's new, an independent review of all of it, `Tools/check --changed`, the record.

## After the reviews

Two independent reviews (`~/Scratch/next-work.noindex/review-a-REPORT.md`, `review-b-REPORT.md`). What changes:

**Fuzzing.** Coverage callbacks need a sanitizer: `address`, `thread`, or `undefined` (passed with `-Xswiftc`; that's what "none" means). AddressSanitizer doesn't see reads past mapped memory, so codecs and parsers get an exact-size copy from `malloc`, files end at a page's end, and workspaces come from `malloc` under the
fuzzer. Edges are recorded only while a target runs. `--runs N` beside `--time`; a run repeats exactly with one worker and one lane. A trap has no report: the parent goes by the exit status. First the codecs, archives, JSON, and PNG; then DER/X.509, HTTP, QUIC, TLS, WebSocket. No `trace-cmp` until a target is seen to stall.

**`check --changed`.** Dependencies from `swift package dump-package` (cached by the manifest's hash), not a search. Packages with a `.swift-toolchain` run through `Tools/toolchain`; Unwrap through `mise run test`; what can't be run is said. A bundle that failed by time limits alone runs again alone *as a diagnosis*: the exit stays 1, since lost wakeups show only under load. Weights keep that from happening.

**PNG colors.**
- The goal is to be faster than skcms, lcms2, vImage, and ColorSync within one step of ColorSync; the share of decoding is reported, not promised. Half floats, Float, and tables are tried; runs of one color are skipped if that pays.
- Conversion from 16 bits happens before anything is cut to 8, after `tRNS` is compared. `.native` with a color space is refused; `.gray8` goes to a gray target; `rgba16Float` with no space given is the file's numbers from 0 to 1.
- 1.0 in extended linear is 203 nits, as CoreGraphics has it. HLG's system curve is a step of its own, across the channels. `cICP` with a matrix other than 0, unknown code points: the next chunk in the order counts. Narrow range is supported or falls through, and says so.
- `cHRM` gets parsed. Limits: an inflated profile of 16 MB at most; tables checked before products can overflow; no NaN or infinity reaches an integer conversion; a singular matrix is damage. An RGB profile only for color types 2, 3, 6, a gray one for 0 and 4. `A2B1`, else `A2B0`, before matrix and curves.
- Orientation: opt-in; `byteCount` takes it into account; `decodedRowCount` counts the file's rows; bad Exif offsets are ignored with a warning.

**PNG encoder.** It gets a description of its input of its own (channels, depth, alpha premultiplied or not, stride), not `PixelFormat.native`. Lanes: each converts, filters, and compresses its own band of rows, with the 32 KB before it filtered again, no barrier. "Fast" is a matcher of its own for one distance (a pixel or a row), in BytesCompression only if a second user
could want it. Reduction to gray isn't done with an RGB profile. Compared: libpng, libspng, lodepng, fpng (24 and 32 bits), Rust `png`, `mtpng`, zune-png, ImageIO; fpnge has no ARM build. The curve of size against speed is shown with where it's lost.

**`@JSONRecord`.** Tagged: the tag is found with `lookAhead` and the payload's own `read(from:)` runs from the object's start, the tag let through where unknown members are refused; writing puts the tag first and patches the payload's brace. Payloads are records by a marker protocol, a compile error otherwise. Nested enums with their tag last cost size times depth: documented, tested at full depth.
Externally tagged as `Codable`, unknown keys beside the case included; a missing value with a default takes the default, as our structs do (a documented difference). An enum without values, raw type, or tag stays an error; the raw type is decided by the cases. `names:` covers cases and labels. Labels equal to the tag, tag equal to content, overloaded cases: refused by the macro.
`@JSONUnknown` keeps nothing and refuses to be written unless it has one `String` value, which holds the tag. Gate: against the struct on the same text.

**PPMd in ZIP.** A type of its own for variant I sharing only `CarrylessRangeDecoder<RARRangeBottom>`. Restart and cut-off; freeze is refused as unsupported, as 7-Zip does. ZIP reads the parameters from the payload as it does LZMA's. Workers are bounded by the memory they need.

**swing.** `-6` and addresses only, no `ping6` name. `ICMP6_FILTER`, and the identifier compared (every such socket gets everyone's replies). `-D` is refused (the kernel does too). 56 data bytes, swing's timeout lines and statistics; `ping6`'s header and reply lines. Addresses in `PingSession` and BytesSockets' `DatagramReceiver.sender` become `IPAddress`. After D has finished with Bytes.

**The app.** Rows can be dragged, map tiles can't (a drag pans there). A probe first: whether Finder takes files and folders from SwiftUI's `dragContainer`. Promises and previews are expansions in the store, so that quitting, passwords, and failures are what they are for any other. `.quickLookPreview` if it's enough. Previews ask by the bytes to *decode*.

**Memory.** A table of format by step, done or open, first: for `.aea`, `.xip`, and `.aar` most of the list is done. Not done: giving buffers back in parts (one buffer of 41). Measured is how long decoders wait for a buffer. To try: segments with the most stored bytes first within the window, one buffer kept for the lowest unclaimed one, so that a smaller window is as fast. The 1% rule is for `test`; `extract` is
judged by CPU time and waiting. The Ultra's defaults change only where the formula has a reason that was measured here, or not at all.

First sweep (M1 Max, `unwrap test`, best of three, wall and footprint; the machine wasn't quite quiet):

| Extra buffers | `.aea` | `.xip` |
|---:|---:|---:|
| 1 | 8.53 s, 207 MB | 7.38 s, 318 MB |
| 4 | 7.87 s, 257 MB | 6.64 s, 370 MB |
| 8 | 7.57 s, 325 MB | 6.39 s, 434 MB |
| 16 | 7.25 s, 459 MB | 6.14 s, 539 MB |
| 30 (today) | 7.04 s, 694 MB | 6.19 s, 768 MB |

Order: first colors (B), JSON (D), and PPMd (E); memory measured between their builds; then the fuzzer and `check` (A), the encoder (C), the app (F), swing.

## How it went (2026-12-30)

Everything above is implemented; each part's numbers are in its project's `RESULTS.md`, what was learned in `LESSONS.md` (2026-12-29 and 30).

- **Reviews** found: a race and missing errors in the app's drags, a possible read past the image in the encoder when a layout is changed after it's made, colors chosen to collide, cancelling that waited for a whole band, gray images that weren't reduced below 8 bits. All fixed, each with a test that fails without the fix.
- **The fuzzer** (61 targets) found no crash, read out of bounds, or race in any decoder. It found one wrong answer: `verify` refused stored RAR5 files with a dictionary of an unknown algorithm.
- **Memory, measured on a quiet machine** (`unwrap`, footprint, M1 Max):

  | | Before | After | Time |
  |---|---:|---:|---|
  | Check Xcode's `.aea` | 694 MB | 526 MB | the same |
  | Check Xcode's `.xip` | 770 MB | 530 MB | the same |
  | List a 7z of 291,000 items | 333 MB | 205 MB | a sixth fewer instructions to open it |
  | Check it | 377 MB | 253 MB | not measured apart |

  Left as they are, because less memory took longer: 7z's decoded chunks (half: +2.5%), PNG's buffers for threads (three quarters: +1 to 2%). ZIP and tar streams were small already (33 to 54 MB checking).
- **Not done**: buffers given back in parts; the new default measured on 32 cores (a simulation only).

Checked at the end (M1 Max): the tests of every changed package and its clients without warnings, 138 app tests (signed ad hoc), all codegen gates, the Tools' 43 checks, BytesImage's bulk sweeps, `Tools/bulk-tests` (only the 4 small sets that this Mac has), and Xcode 27.3 beta 2's `.aea` extracted by a fresh build and by `aa` (167,541 entries, no difference; 18.7 s against 46.1). Thresholds: `Package-gzip` allocates 168 times for a limit of 163, as at the last commit; three rows of NativeMacEncodings vary between 41 and 48 mallocs around a limit of 48, and are reported when they're lucky. Not run: the app's UI tests, a drag to the real Finder, `SWING_NETWORK=1`, `Tools/bulk-tests` on the large trees.
