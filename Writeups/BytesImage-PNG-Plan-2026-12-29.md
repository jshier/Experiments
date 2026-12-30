# BytesImage, and its first decoder: PNG (planned 2026-12-29)

Status: **built on 2026-12-29, and its code reviewed; steps 1 to 5 done.** Step 6 (several threads for one image, `iDOT`, animated PNGs) isn't: `BytesImage/RESULTS.md`, "Not done", says why. Other changes: conversions go row by row through the decoder's memory; no warnings for a missing `IEND` or bytes after it; no `PNGChunks`. (Planned and reviewed first: 19 findings, taken in below.) Asked for: a Bytes library of fast image decoders, PNG first, compared with Apple's, brew's, and other interesting ones; fewest instructions and cycles, most vectorization, no allocations. Unattended.

## What was measured first (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

`ImageComparison`: 104 images, 8 of each of the 13 kinds in the QOI benchmark suite (2,848 PNGs), each decoded in memory over and over for 8 ms, the best time told; the CRC-32 of the pixels is printed beside each time (`compare` is to fail where they differ; ImageIO's own form has its own order and premultiplies, so it's checked through vImage only). Megapixels a second over the whole sample, to the file's own channels:

| libpng 1.6.59 | libspng 0.7.4 | stb_image | ImageIO | Rust's png 0.18.1 | zune-png 0.5.4 | zenpng 0.2.1 (one thread / threads) |
|--:|--:|--:|--:|--:|--:|--:|
| 175 | 175 | 90 | 88 | 233 | **290** | 218 / 238 |

To RGBA8: Wuffs 147, lodepng 91, ImageIO with vImage 88, png 193, zune-png **278**. zune-png is first in 9 of 13 kinds, `png`, zenpng and Wuffs in the rest. (zune-png and zenpng don't check checksums as they were run; `png` skips Adler-32 by default.)

Our `DeflateDecoder` alone on the same streams: **500** with Adler-32, 513 without; in steps of a 96 KB buffer 445, of 256 KB 482, and on some photos 25% and 9% slower than whole (a flaw of ours, found since: see "Inflating in steps"). Adler-32 alone 18,600, CRC-32 82,000. So decompression decides, as everybody found, and there's room above the fastest by 1.7 times if the rest costs nothing.

What the images are like: photos and textures have 50 to 100% of their bytes in Average or Paeth rows that follow another such row; web screenshots are all None, games' two thirds Paeth; `photo_tecnick` all Sub. 1 to 349 IDATs a file, most of 8 KB where there are many. No iDOT, one in 104 with a palette of 4 bits.

## The design

**Package `BytesImage`** (`../Bytes`, `../BytesCompression`; the traits passed on as BytesCompression does), module `BytesImage`. Later formats go in the same module, sharing `PixelFormat`, the geometry, and the limits. `BytesImageAsync` (parallel) and a CoreGraphics bridge are modules of their own, so that a client of the decoder links neither. `Benchmarks` is a package of its own.

### API

```swift
let info = try PNGInfo(file)                       // header, palette, transparency, color, density: no pixels, no allocation
var decoder = PNGDecoder()                          // tables and buffers once; ~Copyable
try decoder.decode(file, as: .rgba8, into: &pixels) // MutableRawSpan, rowByteCount: when rows are padded
```

- `PNGInfo`: width, height, `colorType`, `bitDepth`, `isInterlaced`, `hasTransparency`, ranges into the file for the palette, `tRNS`, ICC profile, Exif; `sRGB`, `gAMA`, `cHRM`, `cICP`, `pHYs`, `acTL` parsed. `PNGChunks` walks all chunks.
- `PixelFormat`: `.native` (the file's: packed below 8 bits, 16 bits big-endian), `.rgba8`, `.bgra8`, `.rgb8`, `.gray8` (only from gray), `.rgba16` (the machine's order), and `premultiplied` for the first two. `info.byteCount(as:)`. Colors aren't converted: samples mean what the file says.
- Limits at `init`: `maximumPixelCount` (default 2^28) and `maximumRowByteCount` (default 2^26), checked before anything is allocated; sizes multiplied with overflow checks; a dimension of 0 or over 2^31 - 1 is invalid. Nothing is allocated for more than the IDATs can expand to (1,032 to 1). `verifiesChecksums` (default true: it costs 3%).
- Errors: `BytesError` as documented (`invalidValue`, `checksumMismatch`, `insufficientData`, `limitExceeded`, `insufficientCapacity`, `unsupported`), typed throws. After an error the rows decoded so far are in the buffer, and `decodedRowCount` says how many.
- One call decodes a whole image: an exception to the shared decoder shape, as `CabinetDecoder` is, since the output is the caller's and random access.
- Memory: the inflate buffer (history, two groups of rows, and room, with a cap) and, for converted formats, a group of rows and the one above; grows with the row, stays for the next image. **No allocation from the second image on, and none a row or an IDAT ever.**
- `warnings`, an option set, says what didn't fail the image: a bad CRC of an ancillary chunk (a `tRNS` with one isn't applied), bytes after the image's data or after the end, a missing IEND. A stream shorter than the image is `insufficientData`; a longer one gives the image and a warning, and its excess is never inflated (it could be a bomb), so its Adler-32 isn't checked; order rules that matter for pixels (PLTE before IDAT, IDATs in a row) do.

### The pipeline

1. **Chunks**: one IDAT is inflated from the file in place. Many are gathered into a staging buffer of 64 KB (the CRC goes over them as they're copied), so that the decoder's fast loop, which ends 32 bytes before its input does, doesn't start over every 8 KB.
2. **Inflating in steps** into a buffer that stays in the L2 cache with 32 KB of history before the new bytes (`decompress(_:into:historyCount:)`). It lost up to 80% on photos whose encoder makes blocks of 32,767 bytes: each header was read just before a step ended, with too little room to choose the table with entries for two symbols, so all of the next block went without (`MessageTables.isWorthPairs`). Fixed in BytesCompression, for every caller that decodes in steps.
3. **Unfiltering out of place**: from the inflate buffer (whose filtered bytes later matches refer to) into the output for `.native`, or into two row buffers for the other formats, and conversion from there row by row, all in the L1 cache.
4. **Adler-32** over each step while it's in the cache.

### Unfiltering

For 1, 2, 3, 4, 6, 8 bytes a pixel:

- **None** copies; **Up** adds 64 bytes at a time.
- **Sub** is a prefix sum: within 16 bytes by shifted adds, the last pixel carried on. The carry's chain is one `add` for 64 bytes when each block's own sum is taken apart from it.
- **Average and Paeth depend on the pixel to the left**, 4 and some 12 cycles of latency for each pixel, with most of the core idle. **So rows that follow each other are decoded together, one pixel of each in a lane of the same register**, each row a pixel behind the one above it, whose result it needs: `a` is the last result, `b` that result moved on by a lane with the row above's pixel let in, `c` the last `b`. Two or more such registers run beside each other. In C, RGBA, cycles a pixel on the M1 Max:

  | | 1 row | 4 | 8 | 12 | 16 |
  |---|--:|--:|--:|--:|--:|
  | Paeth | 17.6 | 4.4 | 2.3 | 1.6 | 1.3 |
  | Average | 3.7 | 1.4 | 0.8 | 0.6 | 0.6 |
  | any filter in any row, chosen by masks | | 6.3 | 3.2 | 2.2 | 1.8 |

  The masked kernel takes any mixture, so short runs don't break groups; the pure ones where all rows of a group are alike. The group's size follows the row's length (the rows of a group and their output should stay in the L1 cache), measured at several widths.
- **Groups and steps**: only whole groups are unfiltered until the image ends; what's left stays in the buffer, which keeps the larger of 32 KB and the bytes not yet unfiltered when it moves on.
- Paeth in 8 bits: `pa = |b−c|`, `pb = |a−c|`, and `pc = |pa−pb|` where `c` lies between `a` and `b`, else at least both: no widening.
- First rows, first pixels, and widths too small for the kernels take a scalar path that is also the tests' reference.

### Conversion

Palette to RGBA with `tbl` for up to 64 entries (all of 1, 2, and 4 bits), a table of 32-bit loads for 256, all entries beyond the palette opaque black, as the specification now requires, and alpha 255 beyond a short `tRNS`; gray and RGB to RGBA with `st4`/`tbl`; 16 to 8 bits as libpng's `strip_16` does (the high byte); below 8 bits unpacked with shifts and `cmtst`, 16 to 128 pixels a step; `tRNS` for gray and RGB by comparing (all 16 bits, before they're reduced; below 16 its other bits masked off); a row's padding bits below 8 bits left as they are in `.native` (they may not be cleared before the next row is unfiltered, and nothing specifies them; comparisons mask them); premultiplying with `umull` and rounding exactly (`(x*a + 128) * 257 >> 16`).

### Interlacing

Adam7's passes are small images (an empty one has no filter bytes), unfiltered as rows, then scattered. (Rare: correct first, then no worse than the others.)

### Parallel (`BytesImageAsync`), after the serial decoder is done

One thread inflates while another unfilters; `iDOT` segments by themselves, if they prove to be. Not `ParallelDeflateDecoder`: ordinary PNGs have matches across every split, where it falls back to one thread. Compared with zenpng's threads and with ImageIO.

## Tests

- PngSuite (`Tools/test-data`: `png-suite`) against libpng's pixels, recorded when it's fetched; its broken files fail with the right error.
- `BytesImageTestSupport`: an encoder with chosen filters for each row, IDAT sizes, types, depths, interlacing; a decoder written straight from the specification as the reference. Every type × depth × width 1 to 70 × filters in every order of 5 rows; random ones; every output format; widths around every group's edge, a step's end at every row of a group, padded output with guard bytes between the rows, IDATs of no and one byte, images of 1 to 8 pixels a side interlaced.
- Cut at every byte; each byte changed (no crash, no read or write outside: guard pages around output); hostile sizes; the same image after a failed one; decoding a second image allocates nothing.
- A bulk set: the QOI suite's 2,848 files against libpng's checksums.
- Thread and address sanitizers once.

## Measuring and gates

- `BytesImage/Benchmarks`: rows for each filter and pixel size, each conversion, and one image of each kind; thresholds on instructions, mallocs (0), and system calls (0). `codegen-gates.tsv`: `vector128` in every kernel, no `bl` or `brk` in them.
- `ImageComparison/compare`: everybody above with pinned versions, ours among them; whole programs (`magick`, `vips`, `ffmpeg`, `sips`) in a table of their own, since they do more. Checked and unchecked checksums told apart, and who allocates the output inside the timed part (stb_image, lodepng, ImageIO, zenpng); libpng and libspng inflate with Apple's zlib. The suite has no 16-bit and no interlaced images: generated ones are added. Totals by time and a geometric mean over the kinds, since totals favour large images.
- **Goals**: first in every kind of image and both forms on one thread, checksums on; over the sample at least 1.3 times zune-png in both forms. A budget for each kind is what inflating takes plus 10% for copies and conversions, plus the slow rows' share at 2.5 cycles a pixel.

## Steps

0. This plan reviewed by somebody else.
1. Done: kernels as prototypes in C (above: 8 rows are 7 times as fast as one), and the loss of inflating in steps explained and fixed.
2. The package: chunks, `PNGInfo`, pipeline, all types and depths to `.native` and `.rgba8`, tests.
3. The other formats, interlacing, hostile input, the bulk set.
4. Benchmarks, gates, comparison, records (`RESULTS.md`, `ARCHITECTURE.md`, `AGENTS.md`, `PACKAGES.md`, `LESSONS.md`).
5. An independent review of the code; fixes.
6. Parallel decoding. Then APNG's frames.

Left out: encoding, color management, progressive display, `CgBI` (Apple's private variant; said to be unsupported by name).
