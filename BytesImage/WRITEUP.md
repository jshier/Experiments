# Fast images in Swift: how BytesImage decodes PNG

A PNG file is a photo or a drawing that went through two steps. First every byte was replaced by its difference from a guess, made from its neighbours. Then the
differences were compressed. A decoder undoes both, in the opposite order, and both look like work that has to be done one byte after another: each compressed symbol
begins where the last one ended, and each pixel needs the one to its left. This page explains how BytesImage gets around that. Sixteen rows are finished at once by having each run a pixel
behind the one above it, a guess that needs nine bits is made in eight, and a compressed stream that has no places to cut it is cut anyway. The result is the
fastest PNG decoder we could find to compare with, in any language, with no memory allocated from the second image on.

**What BytesImage is.** A package of image decoders in Swift, on top of Bytes, our package for binary data, and BytesCompression, its codecs. PNG is the first format. It reads every PNG
there is, of 1 to 16 bits a sample, with palettes, transparency, and interlacing, and writes the pixels into memory that the caller owns, in the layout that the caller wants.
<!-- src: BytesImage/Sources/BytesImage; Bytes/Sources/Bytes; BytesCompression/Sources/BytesCompression -->

**How to read it.** §1 has the API and the results in brief. §2 explains what is in a PNG file and why, with real numbers from a photo; skip it if you know the format. §3 is the
shape of the decoder and what each part costs. §4 is decompression, §5 the filters, which is where the vectors are, §6 the pixels' way into the caller's layout, and §7 several cores for one image. §8 is what
Swift and Bytes supply, §9 what it took to have the compiler produce the code we meant, §10 testing, §11 the measurements, and §12 what is missing.
[Swift to Silicon](../Bytes/FOUNDATIONS.md) explains the CPU behind the numbers: latency, caches, vectors. [Fast Swift for Binary Data](../Bytes/OPTIMIZATION.md) has the general
techniques.

**The machine.** All numbers come from one Apple M1 Max (8 performance and 2 efficiency cores), macOS 27.3, Swift 6.4.4, release builds, one thread unless a line says otherwise. Many
are in cycles for each pixel. A performance core runs at 3.2 GHz, so 10 cycles a pixel are 320 million pixels a second.
<!-- src: ImageComparison/RESULTS.md and BytesImage/RESULTS.md, 2026-12-29 -->

## Contents

- [1. At a glance](#1-at-a-glance)
- [2. What is in a PNG file](#2-what-is-in-a-png-file)
- [3. The shape of the decoder](#3-the-shape-of-the-decoder)
- [4. Decompression](#4-decompression)
- [5. Undoing the filters](#5-undoing-the-filters)
- [6. Pixels as the caller wants them](#6-pixels-as-the-caller-wants-them)
- [7. Several cores for one image](#7-several-cores-for-one-image)
- [8. What Swift and Bytes supply](#8-what-swift-and-bytes-supply)
- [9. Getting the compiler to agree](#9-getting-the-compiler-to-agree)
- [10. How it is tested](#10-how-it-is-tested)
- [11. Measurements](#11-measurements)
- [12. Limits and open ends](#12-limits-and-open-ends)
- [13. Further reading](#13-further-reading)

## 1. At a glance

### 1.1 The API

```swift
import BytesImage

let info = try PNGInfo(file)                                  // the size, the type, colors: no pixels, no allocation
var pixels = [UInt8](repeating: 0, count: try info.byteCount(as: .rgba8))

var decoder = PNGDecoder()                                    // keeps its buffers from one image to the next
var span = pixels.mutableSpan
var bytes = span.mutableBytes
try decoder.decode(file, as: .rgba8, into: &bytes)
```

`file` is a `RawSpan`: bytes that somebody else owns, borrowed for the call. It can be a file mapped into memory, an array, or part of a larger message, and nothing is copied to get there. The
pixels go into a `MutableRawSpan`, which can be an array as here, a buffer shared with the GPU, or a texture's staging memory. If its rows are padded, `rowByteCount:` says how far apart they are.

| Asked for | Written |
|---|---|
| `.native` | what the file has: 1 to 16 bits, 1 to 4 samples a pixel |
| `.rgba8`, `.bgra8` | 4 bytes a pixel, in either order |
| `.premultipliedRGBA8`, `.premultipliedBGRA8` | the same, colors multiplied by alpha, as compositors want them |
| `.rgb8`, `.gray8` | 3 bytes, or 1 (only for images without color) |
| `.rgba16` | 8 bytes, in the machine's byte order |

One decoder is meant for many images. It allocates when an image needs larger buffers than all before it, and `releaseMemory()` gives them back. Errors are typed (`throws(BytesError)`), and when a
file ends early the rows that were in it are there, `decodedRowCount` of them, as a browser shows the top of a photo that is still loading.

For large images there are threads. `PNGDecoder(lanes: 4)` lets up to four work on one image, and `BytesImageAsync` has the same call for tasks, on a dispatch queue, which stops when the task is cancelled:

```swift
import BytesImageAsync

var decoder = PNGDecoder(resources: .current)                 // as many threads as pay on this machine
try await decoder.decode(file, into: &bytes, on: .global(qos: .userInitiated))
```
<!-- src: Sources/BytesImage/PNGDecoder.swift, PNGInfo.swift, PixelFormat.swift; Sources/BytesImageAsync/PNGDecoder+Async.swift -->

### 1.2 The results in brief

Millions of pixels a second over the 104 images of all kinds, decoded to 8-bit RGBA in memory:

<!-- viz: png-brief -->
| | One thread | 4 threads for an image | 8 |
|---|--:|--:|--:|
| **BytesImage** (Swift) | **439** | **968** | **1,142** |
| zune-png (Rust) | 301 | | |
| `png` (Rust) | 213 | | |
| libspng (C) | 191 | | |
| libpng (C) | 189 | | |
| Wuffs (C) | 166 | | |
| lodepng (C) | 105 | | |
| stb_image (C) | 101 | | |
| ImageIO (Apple's) | 98 | | |
<!-- /viz -->
<!-- src: ImageComparison/RESULTS.md, rgba, "all of the suite" -->

Every pixel is the same as libpng's, in all 2,848 images of the suite, with any number of threads. §11 has each kind of image.

### 1.3 Where the time goes

Cycles for each pixel, to RGBA, for eight images of each kind of [QOI's benchmark suite](https://qoiformat.org/benchmark/), and what each part takes by itself:

<!-- viz: png-budget -->
| | Decompression | CRC-32 | Adler-32 | Filters and pixels | All |
|---|--:|--:|--:|--:|--:|
| Photos: Kodak | 12.9 | 0.1 | 0.1 | 1.7 | 14.8 |
| Photos: Tecnick | 11.7 | 0.1 | 0.1 | 1.2 | 13.2 |
| Photos: Wikipedia | 12.9 | 0.1 | 0.1 | 1.7 | 14.8 |
| Cut-out photos | 7.1 | 0.0 | 0.2 | 1.9 | 9.2 |
| Textures: photos | 11.6 | 0.1 | 0.1 | 2.2 | 13.9 |
| Textures: `pk` | 4.1 | 0.0 | 0.0 | 0.7 | 4.9 |
| Textures: plants | 6.8 | 0.0 | 0.2 | 2.2 | 9.2 |
| Game screenshots | 4.5 | 0.0 | 0.1 | 1.9 | 6.6 |
| Web screenshots | 4.1 | 0.0 | 0.2 | 0.6 | 5.0 |
| Icons, 512 × 512 | 2.3 | 0.0 | 0.2 | 1.8 | 4.3 |
| Icons, 64 × 64 | 8.5 | 0.1 | 0.2 | 3.1 | 11.8 |
<!-- /viz -->
<!-- src: probe `budget` over 8 images a kind (every 3rd), cycles by proc_pid_rusage, best of 5; "Filters and pixels" is the rest: all − the three others -->

Decompression is 53 to 89% of the work, and it is the part with the least freedom, so most of the effort of any PNG decoder goes there. The rest is the subject of §5 and §6. It is small
here because it was made small. The usual way to undo PNG's most common filter, a pixel at a time, costs 13 cycles for each pixel: as much as everything else on a photo together.

Checksums hardly show. A file has a CRC-32 over each chunk and an Adler-32 over all decompressed bytes, and Bytes computes both with vectors
([how](../Bytes/OPTIMIZATION.md#8-checksums-crc32-adler32-crc64-xxhash64-runningchecksum)), so there is little reason to leave them out as some decoders do.

## 2. What is in a PNG file

### 2.1 Pixels, samples, rows

An image is a grid of pixels. A pixel is one to four **samples**: gray, or red, green, and blue, each perhaps with **alpha**, how opaque the pixel is. Most files have 8 bits a sample. In memory the rows follow each other from
top to bottom, and in a row the pixels from left to right, so a small RGB image is:

```text
              pixel 0   pixel 1   pixel 2   pixel 3
 row 0        R G B     R G B     R G B     R G B
 row 1        R G B     R G B     R G B     R G B
 row 2        R G B     R G B     R G B     R G B

 in memory    R G B R G B R G B R G B R G B R G B …       the byte above another is a whole row earlier
```

The distance from a row to the next is the **stride**. Neighbours in a row are neighbours in memory, neighbours in a column are not, and much of what follows is about that difference.

### 2.2 Neighbours are alike

Here is a part of a photo, the red samples of 6 × 5 pixels:
<!-- src: photo_kodak/kodim23.png, x 299–304, y 199–203, red; probe `stats patch` -->

```text
 158  162  163  172  174  178
 160  166  168  172  178  181
 169  172  176  182  186  188
 170  173  180  187  188  191
 178  184  186  188  191  194
```

No number repeats much, so a compressor that looks for repetition finds little. But no number is a surprise either. Write down how much each differs from the one above it instead:

```text
   2    4    5    0    4    3
   9    6    8   10    8    7
   1    1    4    5    2    3
   8   11    6    1    3    3
```

Now the numbers are small. Over the whole photo, 2% of the bytes are within 3 of zero before this step and 74% after it. How many bits a byte is worth, if only the values' frequencies are used, goes from 7.60 to 4.11.
<!-- src: probe `stats patch kodim23`: filter 0 bits 7.60 / 2%; filter 2 4.11 / 74% -->

That is the first step of a PNG encoder, called **filtering**. Nothing is lost by it. The first row is there as it was, each difference can be added back to the byte above, and additions wrap around in 8 bits, so 3 − 250 is simply another byte.

### 2.3 Five filters

Predicting from above is good for a sky and bad for a fence. So each row begins with a byte that says which of five predictions its bytes were taken from:

<!-- viz: png-filters -->
```text
                 ┌─────┬─────┐
    row above    │  c  │  b  │       x: the byte to predict
                 ├─────┼─────┤       a: the same sample of the pixel to its left
    this row     │  a  │  x  │       b: of the pixel above
                 └─────┴─────┘       c: of the pixel above and to the left
```

| | Filter | Prediction of x | For the pixel of the photo where a, b, c = 160, 162, 158, and x = 166 |
|--:|---|---|--:|
| 0 | None | 0 | 166 is stored |
| 1 | Sub | a | 160: 6 is stored |
| 2 | Up | b | 162: 4 |
| 3 | Average | (a + b) / 2, rounded down | 161: 5 |
| 4 | Paeth | whichever of a, b, c is closest to a + b − c | 162: 4 |
<!-- /viz -->

The last one is Alan Paeth's, from 1991. a + b − c is what x would be if the brightness were a tilted plane through the three known pixels: here 160 + 162 − 158 = 164. Storing the difference from that would work too, but choosing the nearest of the three real
neighbours does better at edges, where there is no plane: on one side of a vertical edge it takes the pixel above, along a horizontal one the pixel to the left.

"The same sample of the pixel to its left" is three bytes back in RGB and four in RGBA. Below 8 bits a sample it is the byte before. Beyond the image's edges everything is 0.

An encoder may choose for each row, usually by trying all five and taking the one whose differences are smallest. This is what the choice does to our photo of 768 × 512 pixels, compressed by zlib at its highest level each time:

| | Bytes |
|---|--:|
| Pixels, uncompressed | 1,179,648 |
| No filter | 775,894 |
| Sub in every row | 593,394 |
| Up | 564,627 |
| Average | 584,647 |
| Paeth | 588,273 |
| Each row by the usual rule | 573,499 |
<!-- src: probe `stats patch kodim23`: zlib 9 -->

The filters are worth a quarter of the file. Which one hardly matters here, and the usual rule isn't even the best, but it never does badly.

What encoders really chose differs a lot between images. In percent of the rows, up to 24 images of each kind:

<!-- viz: png-filter-shares -->
| | None | Sub | Up | Average | Paeth |
|---|--:|--:|--:|--:|--:|
| Photos: Kodak | 4 | 46 | 5 | 19 | 25 |
| Photos: Tecnick | | 100 | | | |
| Photos: Wikipedia | 4 | 6 | 4 | 53 | 33 |
| Cut-out photos (`pngimg`) | 3 | 2 | 7 | 10 | 79 |
| Textures: photos | | | | 65 | 34 |
| Textures: `pk` | 100 | | | | |
| Textures: `pk01` | | 7 | 22 | 33 | 38 |
| Textures: plants | 3 | 8 | 33 | 14 | 42 |
| Game screenshots | 14 | 4 | 22 | 14 | 47 |
| Web screenshots | 100 | | | | |
| Icons, 64 × 64 | 5 | 14 | 21 | 4 | 56 |
<!-- /viz -->
<!-- src: probe `stats` over TestData/image-suite, first 24 of each kind (14 screenshot_web, 20 textures_photo) -->

So all five have to be fast, the two on the right above all, and those are the hard ones (§5.3).

### 2.4 DEFLATE: repetition, then short codes

The second step is DEFLATE, the compression of zip and gzip. It also has two halves.

**Repetition.** Where some bytes have appeared before, at most 32,768 bytes ago, they are replaced by a **match**: go back this far, copy this many (3 to 258). Bytes that aren't part of a match are **literals**. The
distance may be smaller than the length. In a clear sky, where Up leaves nothing but zeros, one zero is a literal, and "back 1, copy 258" makes 258 more of them.

**Short codes.** Literals, lengths, and distances are then written with a **Huffman code**: common ones with few bits, rare ones with up to 15. After filtering, 0, 1, and 255 (which is −1) are common, and a byte such as 113 is rare. The codes are chosen so that none is the beginning of
another. That way no separators are needed, and it also means that nobody knows where the next code begins before this one is read.

```text
 values   0     1     255    2       a match: length 4      …
 codes    0     10    110    1110    11110                  …
 stream   0 0 10 0 110 0 0 …     reads as   0 0 1 0 255 0 0 …     each code's end is found by reading it
```

The stream comes in **blocks**, each with its own codes, described at its start. An encoder begins a new block when the statistics change or its buffer is full, typically every 15 to 35 KB of compressed data in the images here.
Blocks end at any bit, not at whole bytes, and nothing marks where. Matches reach across them.
<!-- src: Writeups/BytesImage-Parallel-Plan-2026-12-29.md, "What was measured first" -->

### 2.5 The file

```text
 89 50 4E 47 0D 0A 1A 0A                    eight fixed bytes
 [length] IHDR [width, height, type …] [CRC]
 [length] PLTE [up to 256 colors]      [CRC]     for images with a palette
 [length] tRNS [transparency]          [CRC]
 [length] IDAT [compressed data]       [CRC]     one, or hundreds of them: cut anywhere
 [length] IDAT [compressed data]       [CRC]
 [length] IEND                         [CRC]
```

The file is a sequence of **chunks**. The compressed data is in the `IDAT` chunks, and it is one stream: where a chunk ends means nothing. An encoder with an 8 KB buffer writes an `IDAT` every 8 KB, in the middle of a code as often as not.

What comes out of the decompression is, for each row, the filter's byte and the row's filtered bytes:

```text
 [filter] [row 0, filtered] [filter] [row 1, filtered] [filter] [row 2, filtered] …
```

## 3. The shape of the decoder

The direct way is to decompress everything, then undo the filters, then convert the pixels. That goes through the image three times. A photo of 12 million pixels has 36 MB of filtered bytes, more than any cache, so each pass
would fetch it from memory again, and the program would need all of it at once besides the result.

BytesImage does all steps on a small part and then takes the next:

<!-- viz: png-pipeline -->
```text
 the file        …IDAT ████████████████████████████████…        read once, from left to right
                       │  decompress up to 192 KB
                       ▼
 filtered bytes  [ the last 32 KB ][ new bytes, up to 192 KB        ]        stays in the L2 cache
                                     │  16 rows at a time: undo the filters
                                     ▼
 rows            [ the row above ][ 16 rows of samples ]                     stays in the L1 cache
                                     │  a row at a time: convert
                                     ▼
 the caller's    [ R G B A  R G B A … ]                                      written once
```
<!-- /viz -->

Then the last 32 KB of the filtered bytes, plus what hasn't been used of them, move to the front of the buffer, and the next part is decompressed behind them. They have to stay because the next matches may copy from there. That is also why the filters are undone from one buffer into
another and not in place: matches refer to the filtered bytes, so those must stay as they are.
<!-- src: PNGSource.swift: capacity = 32 KB + max(2 groups, 192 KB) + 512; fill(_:_:); RowSink.swift -->

For a photo that is 1,200 pixels wide the filtered bytes have a 230 KB buffer, the 17 rows are 66 KB, and nothing else grows with the image. The file and the result are the only large things, and each is touched once.
<!-- src: PNGDecoder.Layout: stride = round64(3600 + 64 + 128) = 3840 → 17 × 3840 = 65,280, +rounded buffers; 32768 + 196608 + 512 = 229,888 -->

Three details turned out to matter:

- **Where the filters' work goes next.** `RowSink` is the part from "filtered bytes" on: it takes a pointer to some rows and knows where they belong in the image. It doesn't know who decompressed them, so the threads of §7 use it as it is.
- **An `IDAT` every 8 KB.** The decompressor's fast loop needs 32 bytes of input ahead of it, so it stops short of every end. A single `IDAT` is decompressed where it lies in the file. If there are several, they are gathered 128 KB at a time first, which costs one copy and saves hundreds of slow
  ends.
- **Rows that collide.** Rows a multiple of 4 KB apart compete for the same few places in the L1 cache. For images of such widths the buffer's rows are spread by another 512 bytes.
<!-- src: PNGSource.swift (stagedByteCount, doc comment); PNGDecoder.Layout.init, "(stride &+ 256) & 4095 < 512" -->

## 4. Decompression

The decompressor is BytesCompression's `DeflateDecoder`, the same that reads zip files and HTTP bodies. How it became fast is told in
[Fast Swift for Binary Data](../Bytes/OPTIMIZATION.md#8-algorithms-and-data-structures-codec-by-codec). Here is what matters for images.

**Codes are looked up, not followed bit by bit.** The next 12 bits of the stream are an index into a table of 4,096 entries. The entry says which symbol the bits begin with and how long its code is, so a symbol costs a load, a shift, and a store. The bits come from a 64-bit
register, refilled eight bytes at a time without asking how many are needed.

**Two literals at once.** Photos are nearly all literals: in the Tecnick photos of the suite there isn't a single match. If two codes together fit in the 12 bits, the table's entry holds both literals, and the decoder writes two bytes without a branch between them. That helps more
than it seems, since the branch that costs most is "is the next one a literal or a match?", and here it is asked half as often.
<!-- src: BytesCompression/Sources/BytesCompression/MessageTables.swift; the plan: photo_tecnick "copied again" 0 ms, "(One set of photos has no matches at all.)" -->

**Images found a mistake in it.** Such a table costs more to build, so the decoder made it only when a block seemed large enough. It judged by the room left in the output buffer. That is a good sign when a whole stream is decoded into one buffer, and a wrong one when it's done in steps: many
encoders make blocks of just under 32 KB, and near the end of each step there was little room, so the whole next block was decoded with the plain table. Some photos took 80% longer. Little room counts now only if the stream is known to end there.
Decoding in steps went from 445 to 493 million pixels a second on photos, against 502 in one piece. A decoder that is only measured in one call hides this kind of thing.
<!-- src: BytesCompression/RESULTS.md, first section (isWorthPairs); LESSONS "PNG in groups of rows" -->

## 5. Undoing the filters

To undo a filter is to compute the same prediction as the encoder, and add. The prediction is made from finished samples, and that decides what can be done at once.

<!-- viz: png-dependencies -->
```text
 None, Up:  each byte needs only the row above         → a whole register at a time
 Sub:       each pixel needs the one to its left       → a running sum
 Average:   the left one, halved, and the one above    → a chain
 Paeth:     the left one, compared, and two above      → a longer chain
```
<!-- /viz -->

### 5.1 Up: sixteen additions in one instruction

A **vector register** has 16 bytes, and an addition of two of them is 16 additions, in one instruction. For Up that is everything:

```swift
let sum = filtered.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
    &+ above.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
target.storeBytes(of: sum, toByteOffset: offset, as: SIMD16<UInt8>.self)
```

`SIMD16<UInt8>` is Swift's own type for it, and `&+` adds lane by lane and wraps around, which is what the format asks for. Four of these side by side make 64 bytes a step. With reading, copying, and checksums this comes to 0.3 cycles for a gray pixel.
<!-- src: Rows.swift, up; BytesImage/RESULTS.md "What a row costs": Up, 1 byte: 0.33 -->

### 5.2 Sub: a running sum in log steps

Undoing Sub means that every pixel is the sum of all differences before it:

```text
 stored       6    2    4    6          (the pixel to the left of the first is 160)
 pixels     166  168  172  178
```

One after the other, that is an addition for each pixel, each waiting for the last. But sums can be made in any order. Shift the register by one pixel and add it to itself, and each lane has the sum of two. Shift that by two and add, and each has
the sum of four:

<!-- viz: png-prefix-sum -->
```text
 stored                 6     2     4     6
 moved by one           ·     6     2     4
 sum                    6     8     6    10
 moved by two           ·     ·     6     8
 sum                    6     8    12    18
 + the last pixel     160   160   160   160
 pixels               166   168   172   178
```
<!-- /viz -->

For four pixels that is two additions in place of four, and for sixteen gray ones four in place of sixteen. What still waits is the last line: the next register needs this one's last pixel. So two registers are summed up by themselves first, and only one addition for the two is in the chain that goes along the row.
<!-- src: Rows.swift, sums, sub -->

The shifts are table lookups (§6.1), so the same few lines of source do pixels of 1, 2, 3, 4, 6, and 8 bytes.

### 5.3 Average and Paeth: a chain

The same trick fails for the other two. Average halves the left pixel and drops a bit, so it isn't a sum any more, and Paeth compares. Neither can be regrouped, and every pixel has to wait until the one to its left is done.

How long that takes is the **latency** of the instructions in between: a CPU core can begin four vector instructions in every cycle, but each has a result only two or three cycles later. Paeth takes a few in a row for each pixel. One row alone therefore takes

- 3.8 cycles a pixel for Average,
- 13.2 cycles a pixel for Paeth,

and no wider register would help, because it isn't the arithmetic that is missing but something independent to do in the meantime. Most of the core sits idle.
<!-- src: BytesImage/RESULTS.md "Rows in groups": 16 rows one by one 211 and 61 cycles a column of 16 -->

That is where decoders usually stop. libpng and others have vector code for Paeth, which works on the three or four samples of a pixel at once, and so go as fast as one pixel can follow another.

### 5.4 Sixteen rows at once

The row below needs this row's pixels too, but not many of them: to do pixel 5, it needs pixels 4 and 5 of the row above. So it doesn't have to wait for the whole row. It can run **one pixel behind**.

And the row below that one a pixel behind it, and so on. In this figure each pixel has the number of the step in which it is made:

<!-- viz: png-wavefront -->
```text
 pixel        0   1   2   3   4   5   6   7
 row 0        0   1   2  [3]  4   5   6   7
 row 1        1   2  [3]  4   5   6   7   8
 row 2        2  [3]  4   5   6   7   8   9
 row 3       [3]  4   5   6   7   8   9  10

 The pixels made in step 3 need nothing of each other: left is step 2, above is step 2, above and to the left is step 1.
```
<!-- /viz -->

All pixels with the same number are independent, so they can be the lanes of one register. The dependency along the row is still there, and a step takes even longer than a pixel did, 21 cycles instead of 13, but it now makes a pixel in every one of 16 rows. This is an old idea in other
fields, where it is called a wavefront. It is rarely used for PNG because the pixels of a register are then in different rows of the image, far apart in memory.

BytesImage takes 16 rows. A pixel of up to 4 bytes gets a lane of 4, so a register has a pixel of 4 rows, and there are four registers. (Pixels of 6 and 8 bytes, which 16-bit colors have, get lanes of 8: 8 rows.)

**The neighbours come for free.** After a step, a register holds the last pixel of each of its rows. Look at what the next step needs:

<!-- viz: png-neighbours -->
```text
                       lane 0        lane 1        lane 2        lane 3
 made in step 5        row 0, px 5   row 1, px 4   row 2, px 3   row 3, px 2
 to make in step 6     row 0, px 6   row 1, px 5   row 2, px 4   row 3, px 3

 left                  row 0, px 5   row 1, px 4   row 2, px 3   row 3, px 2     what was made, as it is
 above                 above, px 6   row 0, px 5   row 1, px 4   row 2, px 3     what was made, moved a lane on
 above and left        above, px 5   row 0, px 4   row 1, px 3   row 2, px 2     what "above" was a step ago
```
<!-- /viz -->

The left neighbours are the last result. The ones above are the last result moved by a lane, with one pixel let in at the front: from the row above the group, or, for the second register, from the last lane of the first. The third row of the table is the second row of the step before. So nothing is loaded again: one
instruction (`ext`) moves the lanes, and the rest is renaming.

In Swift the whole step for a register is this:

```swift
mutating func next(_ prediction: Prediction, _ masks: FilterMasks, _ filtered: ByteLanes, above: ByteLanes, laneByteCount: Int) -> ByteLanes {
    let up = left.movedUp(by: laneByteCount, after: above)
    left = ByteLanes(predict(prediction, masks, left: left, above: up, corner: corner).vector &+ filtered.vector)
    corner = up
    return left
}
```

The four registers don't wait for each other within a step either. The second needs the first's result from the step before, not from this one. So their nearly 50 instructions can overlap freely, and the four vector units have work the whole time.

**In and out.** The filtered bytes of 16 rows have to get into this order: a register with a pixel from each of four rows, each a pixel further back. If the second row's address is a pixel less than a stride after the first's, the third's again, the slant is gone, and what remains is an exchange of rows and columns:

```text
 row 0, from pixel x        A0 A1 A2 A3                      A0 B0 C0 D0      step x
 row 1, from pixel x − 1    B0 B1 B2 B3     exchanged  →     A1 B1 C1 D1      step x + 1
 row 2, from pixel x − 2    C0 C1 C2 C3                      A2 B2 C2 D2      step x + 2
 row 3, from pixel x − 3    D0 D1 D2 D3                      A3 B3 C3 D3      step x + 3
```

Four pixels of each row are loaded at once, exchanged with eight instructions, and used in four steps. The results go back the same way. RGB pixels have 3 bytes and get their lane of 4 by a table lookup before, and lose the fourth byte by another after.
<!-- src: RowGroups.swift: load, store, advance16, unfilter16; ByteLaneArithmetic.swift: transposingWords -->

**The ends.** At the start, row 15 has to wait 15 steps for its first pixel, and at the end row 0 has been done for 15. For the first 16 steps a mask keeps the rows that haven't begun at zero, which is also what the format wants to the left of an image. At the other end the finished rows simply run on, into 128 bytes between the
rows of the buffer that nobody reads.

The result, for a column of 16 pixels, in cycles:

| | One row after the other | 16 rows at once | Cycles a pixel |
|---|--:|--:|--:|
| Paeth | 211 | 21.4 | 1.3 |
| Average | 61 | 9.3 | 0.6 |
<!-- src: BytesImage/RESULTS.md "Rows in groups" -->

### 5.5 Paeth in ten instructions, in eight bits

With the waiting gone, the arithmetic counts, and Paeth has a problem: a + b − c lies between −255 and 510. The definition needs nine bits and a sign, and so 16-bit lanes, twice as many registers, and conversions in both directions. Most vector versions do that. It can be done in 8 bits.

What is compared is only how far a, b, and c each are from p = a + b − c:

```text
 |p − a| = |b − c|
 |p − b| = |a − c|
 |p − c| = |a + b − 2c|
```

The first two are distances of bytes, which NEON has an instruction for (`uabd`), and they fit in 8 bits. The third doesn't. But write it as |(a − c) + (b − c)|, and there are two cases:

- **c lies between a and b.** Then the two terms have different signs, and the third distance is the difference of the first two: 8 bits.
- **c doesn't.** Then they have the same sign, and the third distance is the sum of the first two. It can't be smaller than either, so c isn't chosen, and its size doesn't matter.

So `d = ||b − c| − |a − c||` can stand for the third distance, as long as it's known which case it is. That would be another comparison or two. But in the second case, a and b are both on one side of c, and so |a − b| is exactly d. In the first, |a − b| is the sum of
the two, and never the smallest. Which leads to one question that answers both: *is d at least the smallest of |a − b|, |b − c|, and |a − c|?* If so, c loses.

<!-- viz: png-paeth -->
| | a, b, c | \|b − c\| | \|a − c\| | d | \|a − b\| | Smallest of three ≤ d? | Prediction |
|---|---|--:|--:|--:|--:|---|---|
| c outside | 160, 162, 158 | 4 | 2 | 2 | 2 | 2 ≤ 2: yes | the closer of a and b: b = 162 |
| c between | 100, 110, 104 | 6 | 4 | 2 | 10 | 4 ≤ 2: no | c = 104 |
| c between | 100, 110, 101 | 9 | 1 | 8 | 10 | 1 ≤ 8: yes | b = 110 |
<!-- /viz -->

```swift
static func paeth(_ left: ByteLanes, _ above: ByteLanes, _ corner: ByteLanes) -> ByteLanes {
    let toLeft = above.distance(to: corner)
    let toAbove = left.distance(to: corner)
    let toCorner = toLeft.distance(to: toAbove)
    let closer = toLeft.isAtMost(toAbove).select(left, above)
    return left.distance(to: above).least(toLeft).least(toAbove).isAtMost(toCorner).select(closer, corner)
}
```

Four distances, two minima, two comparisons, two selections: ten instructions, for 16 samples. An earlier version asked the two questions separately and had twelve, and the difference was 14% of the kernel's time. Ties have to come out as the format says (a before b before c), and the test for all of this is simply
to try all 16.7 million combinations.
<!-- src: RowGroups.swift, paeth; BytesImage/RESULTS.md: 25.0 → 21.4; PNGTests.predictorOfEverything (bulk) -->

### 5.6 Sixteen rows with different filters

Encoders choose for every row, so the 16 rows of a group rarely agree. A register's lanes then need different predictions, and lanes can't branch. The common answer is to compute all predictions and select one for each lane with masks.

There is something cheaper. Set some of Paeth's three inputs to zero:

```text
 Paeth(a, b, c)  =  Paeth
 Paeth(a, 0, 0)  =  a        that's Sub
 Paeth(0, b, 0)  =  b        that's Up
 Paeth(0, 0, 0)  =  0        that's None
```

So four of the five filters are one, with its inputs masked: three ANDs before the prediction instead of a row of selections after it. Only one of the three is in the chain that everything waits for. Average is a prediction of its own, and needs a selection where a group has it.

A group gets the cheapest loop that covers its rows. Cycles for a column of 16 pixels:

| All Paeth | All Average | Anything but Average | Anything |
|--:|--:|--:|--:|
| 21.4 | 9.3 | 27.0 | 30.6 |
<!-- src: BytesImage/RESULTS.md "Rows in groups", last row -->

The four loops are one function in the source. `prediction` is an enum that every caller passes as a constant, the function is inlined into each, and the compiler removes what a constant makes impossible. With six pixel sizes that makes 24 loops, each as if it had been written by hand.

### 5.7 When a group is worth it

A group costs the same whatever it holds. If 14 of its rows are Up, which costs next to nothing alone, and two are Average, going row by row is faster. And narrow images lose more to the 15 steps of delay. So it's computed, from the measured costs:

```swift
return (paethCount &* 132 &+ averageCount &* 38) &* width > cost &* (width &+ 15) ? prediction : nil
```

These are tenths of a cycle. A group's `cost` is set 6 to 16% above what the table in §5.6 says, so where it's close the rows go one by one. For an image 768 pixels wide, with rows of anything but Average (`cost` 290):

```text
 2 rows of Paeth:   (2 × 132) × 768 = 202,752   <   290 × 783 = 227,070     one by one
 3 rows of Paeth:   (3 × 132) × 768 = 304,128   >   227,070                 the group
```

The first version had a rule of thumb, "two slow rows are enough", that was wrong by a factor of four for Average. Both sides of such a choice are quickly measured, and then nobody has to guess.
<!-- src: RowGroups.swift, prediction(paethCount:…); LESSONS "PNG in groups of rows": "wrong by a factor of four for Average" -->

### 5.8 What a pixel costs

All together, for images of noise in files that don't compress it, so that nearly nothing is decompression: the filter, a copy to the caller's memory, and both checksums. In cycles for each pixel:

<!-- viz: png-row-costs -->
| Filter | Gray | RGB | RGBA | RGBA, 16 bits |
|---|--:|--:|--:|--:|
| None | 0.26 | 0.70 | 0.92 | 1.87 |
| Sub | 0.44 | 1.13 | 1.34 | 2.55 |
| Up | 0.33 | 0.87 | 1.16 | 2.37 |
| Average | 1.00 | 1.42 | 1.51 | 2.82 |
| Paeth | 1.79 | 2.20 | 2.29 | 4.20 |
| Paeth and Up, 2 to 1 | 2.16 | 2.57 | 2.62 | 4.71 |
| All five in turn | 2.38 | 2.80 | 2.85 | 4.84 |
<!-- /viz -->
<!-- src: BytesImage/RESULTS.md "What a row costs" -->

A photo's decompression takes 12 to 13 cycles a pixel. What once was the larger half of the work is now a tenth of it.

## 6. Pixels as the caller wants them

A row of samples is converted straight into the caller's memory, right after its filter is undone, while it is still in the nearest cache. For every pair of a file's type and an output format, the work is one of three things.

### 6.1 Bytes that move

RGB to RGBA adds a byte to each pixel. Gray to RGBA writes one byte three times. BGRA exchanges two. 16-bit samples to 8 bits drop every second byte, as libpng does. All of these say, for each byte of the output, which byte of the input it is, or none.

That is one instruction, a **table lookup** (`tbl`). It takes 16 bytes as a table and 16 indexes, and gives the 16 bytes that the indexes name. An index that is out of range gives 0:

<!-- viz: png-tbl -->
```text
 the row     R0 G0 B0 R1 G1 B1 R2 G2 B2 R3 G3 B3 R4 G4 B4 R5
 indexes      0  1  2  ·  3  4  5  ·  6  7  8  ·  9 10 11  ·
 looked up   R0 G0 B0  0 R1 G1 B1  0 R2 G2 B2  0 R3 G3 B3  0
 opaque       0  0  0 FF  0  0  0 FF  0  0  0 FF  0  0  0 FF
 OR          R0 G0 B0 FF R1 G1 B1 FF R2 G2 B2 FF R3 G3 B3 FF
```
<!-- /viz -->

```swift
ByteLanes(index).lookup(in: source.loadUnaligned(fromByteOffset: from, as: SIMD16<UInt8>.self)) | opaque
```

The indexes are computed once for an image, by a few lines that know about channels, sample sizes, and orders. After that, one loop does every combination, four registers a step. A decoder written with a loop for each pair would have dozens.
<!-- src: PixelConversion.swift, init (index, opaque), move -->

### 6.2 Pixels that are looked up

With a palette, each pixel is an index to a color. The table of 256 whole output pixels is made once from the palette and its transparency, and each index loads one: 8 pixels a step, two stores. Grays of 1, 2, and 4 bits go the same way, with a table of the 2, 4, or 16 grays.

Pixels smaller than a byte are unpacked first, 16 at a time. A lookup puts each pixel's byte in its lane, a shift with a different count for each lane moves its bits down, and a mask removes its neighbours'.

### 6.3 Alpha, multiplied

Compositors want colors already multiplied by their alpha. For bytes that is `color × alpha / 255`, rounded, and no CPU has a vector division for it. The exact result comes from two shifts:

```text
 t = color × alpha + 128
 (t + (t >> 8)) >> 8

 200 × 128 = 25,600    t = 25,728    t >> 8 = 100    25,828 >> 8 = 100       200 × 128 / 255 = 100.39
```

In 16-bit lanes nothing overflows, and the result is the correctly rounded one for all 65,536 pairs. Alpha itself is multiplied by 255, which leaves it as it is, so the pixel needs no special lane. This is an OR in the obvious version, and an addition in ours, for a reason that §9 tells.
<!-- src: PixelConversion.swift, premultiply -->

### 6.4 Interlaced images

An interlaced PNG stores seven images one after the other, each with more of the pixels, so that a slow connection shows a coarse picture first. In every square of 8 × 8 pixels they come in this order (Adam Costello's, called Adam7):

```text
 1 6 4 6 2 6 4 6
 7 7 7 7 7 7 7 7
 5 6 5 6 5 6 5 6
 7 7 7 7 7 7 7 7
 3 6 4 6 3 6 4 6
 7 7 7 7 7 7 7 7
 5 6 5 6 5 6 5 6
 7 7 7 7 7 7 7 7
```

Each of the seven is a small PNG image with its own rows and filters, so nothing new is needed but spreading its pixels. The seventh is different: it has every second row, whole. It's half of all pixels, and it is written in place as an ordinary image with twice the stride, which took interlaced photos from 153 to 201 million pixels a second.
<!-- src: PNGDecoder.swift, Pass.all; RowSink isWholePass; BytesImage/RESULTS.md "Other steps" -->

## 7. Several cores for one image

A phone's photo of 12 million pixels takes about 50 ms on one core. The other cores could help, if the work could be divided. Undoing the filters in one thread and decompressing in another gains at most a fifth, since decompression is most of the work. It is the compressed stream that has to be cut.

### 7.1 Why that is hard

Two things stand in the way:

1. **Nobody knows where anything begins.** A decoder that starts in the middle of a stream has to start at a block, as only there are the codes described. Blocks begin at any bit, and nothing marks them.
2. **Matches reach back up to 32 KB**, into what the thread before is still working on.

Some encoders help, by making pieces that stand alone. Apple's `iDOT` chunk, which told where the lower half of a screenshot begins, was such a help. In 2,848 test images we found one, and macOS doesn't write it any more. So BytesImage works with streams as they are.
<!-- src: BytesImage/RESULTS.md "Not done"; Writeups/BytesImage-Parallel-Plan-2026-12-29.md -->

The approach is a cousin of [pugz](https://arxiv.org/abs/1905.07224) and [rapidgzip](https://arxiv.org/abs/2308.08955): guess where blocks begin, decode with holes, fill the holes later, and prove at the end that the guesses were right.

### 7.2 Finding a block

The compressed bytes are divided into windows of 128 KB. (Highly compressed data gets smaller ones, so that each makes about a megabyte, and a short stream is cut into six, but of no less than 48 KB each.) In each window a thread looks for the first bit at which a block may begin. Random bits look like a block's beginning rather often if one only
looks at the first three, so more is checked, the cheap things first:

| | Checked | Bits left over, of a million |
|--:|---|--:|
| 1 | Three bits say: not the last block, with its own codes | 125,000 |
| 2 | The numbers of codes, five bits each, are allowed ones | 110,000 |
| 3 | The code that describes the codes is complete: its lengths use up all bit patterns exactly | 440 |
| 4 | The codes themselves can be read, and are complete too | nearly none |

The first two are asked for 48 positions at once, without a vector: with the stream's next 64 bits in a register, "bit n and bit n + 1 are 0, and bit n + 2 is 1" is a line of logic on shifted copies, and bit n of the result is the answer for a block that would begin at bit n.

```swift
let isDynamic = ~word & ~(word &>> 1) & (word &>> 2)
let pairs = word & (word &>> 1)
let fours = pairs & (pairs &>> 2)
var candidates = isDynamic & ~(fours &>> 4) & ~(fours &>> 9)      // counts of 30 and 31 don't exist: 1111x
```
<!-- src: BlockSearch.swift, candidate -->

What passes everything is still a guess. It is believed only when the piece before it, decoded from a place that is known to be right, ends exactly there.

### 7.3 Decoding with holes

A thread that begins in the middle doesn't have the 32 KB before its piece. It decodes anyway, with zeros in their place. Literals come out right. A match that copies from the missing bytes copies zeros, and a later match may copy those again.

Take a stream whose text so far is `the cat `, and a thread that begins after it. `·` is an unknown byte:

<!-- viz: png-mending -->
```text
 the piece's symbols              decoded behind nothing         once "the cat " is known, all matches again

 literal  s                       s                              s
 match    back 4, copy 3          s···                           sat␣
 match    back 12, copy 4         s·······                       sat the␣
 literal  b                       s·······b                      sat the b
 match    back 8, copy 3          s·······b···                   sat the bat␣
```
<!-- /viz -->

The last match doesn't reach back beyond the piece, and still it's wrong, because what it copies was unknown. In real images such chains go on: with 192 KB of input to each piece, 11 to 39% of a piece's bytes came from before its start, by way of other matches, and most pieces never got clear of it. So there is no point from
which the rest could be trusted.
<!-- src: Writeups/BytesImage-Parallel-Plan-2026-12-29.md "What was measured first" -->

pugz and rapidgzip decode into 16-bit units, where an unknown byte is a number that says which of the 32,768 it is, and translate at the end. That takes a second kind of decoder and twice the memory traffic. BytesImage has a simpler rule, as the figure suggests: **remember every match, and when the true 32 KB are there, copy
all of them again, in order.** At each one, everything before it is right already, so what it copies is right. The literals never were wrong.

The decoder itself stays the usual one. The only addition is one store of 8 bytes for each match, with its place, length, and distance. The same source is compiled twice, with and without that store, so one thread alone pays nothing for it.
<!-- src: MatchNotes.swift; DeflateDecoder.swift, the noting loops -->

Copying again costs far less than decoding, since there are no codes to read. In milliseconds for a million pixels, against decoding an image:

| | Copied again | Decoded |
|---|--:|--:|
| Photos: Tecnick (no matches at all) | 0 | 3.9 |
| Photos: Wikipedia | 0.41 | 4.1 |
| Textures: photos | 0.53 | 4.6 |
| Web screenshots | 0.33 | 1.3 |
| Game screenshots | 1.11 | 1.9 |
<!-- src: Writeups/BytesImage-Parallel-Plan-2026-12-29.md, table -->

### 7.4 The chain

Pieces are decoded in any order, and made right in the only order there is: from the front. A piece needs the true last 32 KB of the one before it, so mending goes from piece to piece, but it hands those 32 KB on as soon as it has them.

<!-- viz: png-threads -->
```text
 thread 1   [ decode piece 0                 ][ rows 0  ][ mend 2 ][ find, decode 5 …
 thread 2   [ find ][ decode piece 1            ][ mend 1 ][ rows 1 ][ find, decode 4 …
 thread 3   [ find ][ decode piece 2                 ][ find, decode 3        ][ rows 2 ][ mend 3 …
                                              ▲
                       piece 0 ended exactly where piece 1 began: so that guess was right
```
<!-- /viz -->

There is no thread for a task and no plan. Every thread that is free takes the first of these jobs that there is:

1. mend the next piece of the chain;
2. give the next mended piece's bytes to the image: undo the filters and convert (§5, §6), one thread at a time, since a row needs the one above;
3. go on with a piece whose buffer was full;
4. begin the next window.

Whatever is nearest to the result comes first, so finished pieces don't pile up, and the memory is bounded: two buffers more than there are threads. If a guess was wrong, the piece before simply doesn't end there. It decodes on through that window to the next guess, and the wrong piece is thrown away. So a bad guess costs time and never a wrong pixel.

**A file that means harm.** Files can be made so that every guess fails, or so that looking takes long. The first review found one: data that is full of beginnings, each refused only at the very end of the check. A thread was busy looking through them while the piece before had long arrived at that window, and
everything waited for the search. 64 MB took 50 to 280 times as long as with one thread. Now whoever arrives at a window says so, and a search looks for that before each candidate. The same file takes 1.1 to 3 times as long.
<!-- src: review of 2026-12-29 (873/438/258 ms against 3.1); after: probe `engine hostile 1 64`: lanes 1 3.0–3.4 ms, 2 3.6–3.7, 4 4.1–4.5, 8 7.2–9.4 -->

**When something is wrong with the file**, none of this tries to say what. The image is decoded again on one thread, whose errors and whose surviving rows are well defined.

### 7.5 What it gives

How much faster an image is done than on one thread, by the size of its file, and how much more work all threads together do for it:

<!-- viz: png-speedup -->
| File | 2 threads | 4 threads | 8 threads | More cycles, with 8 |
|---|--:|--:|--:|--:|
| under 192 KB (one thread decodes it) | 1.00 | 1.00 | 1.00 | |
| 192 to 384 KB | 1.30 | 1.84 | 1.85 | 47% |
| 384 to 768 KB | 1.38 | 2.05 | 2.08 | 43% |
| 768 KB to 1.5 MB | 1.33 | 1.97 | 2.17 | 48% |
| more | 1.46 | 2.41 | 3.03 | 37% |
<!-- /viz -->
<!-- src: BytesImage/RESULTS.md, "Several threads" -->

Two things keep it from being 8 times. In a small file there are too few pieces: 300 KB make six windows at best. And one thread at a time finishes rows. For a web page of 27 million pixels in 6 MB, that's what the others wait for: 26 ms on one thread, 11.6 on four, 11.4 on eight. A large photo with much to decompress for each row gains most, up to 3.8 times.

Threads aren't free. The work grows by 37 to 48% with eight, for the search, the second copying, and a cache shared by all. An app that shows one large image wants them. One that makes thumbnails of a thousand images is better off with one thread for each image, and that is why `lanes` is 1 unless asked for.

## 8. What Swift and Bytes supply

BytesImage has about 2,500 lines of Swift and no C. This is what they stand on.

### 8.1 Memory that is borrowed, and checked

**Spans.** The file comes in as a `RawSpan` and the image goes out through a `MutableRawSpan`. Both are an address and a count, like the pair of arguments that a C function takes, but the compiler knows more about them. They can't outlive the memory they point to, which it checks where they are used. While a mutable span exists,
nobody else can read or write that memory. And every access through them is checked against the count. So the borders of the module are safe without a copy, and a caller can't pass a wrong size.

**A decoder that can't be copied.** `PNGDecoder` is a `~Copyable` struct. It owns its buffers directly: no reference counts, no sharing by accident, and freed at a known time. A class would do the same with a retain here and a check for exclusive access there, a value type with copy on write would check for uniqueness at every write.

**Errors as values.** `throws(BytesError)` returns the error in a register. Nothing is allocated for it, which matters to a server that is sent broken files on purpose.

### 8.2 Vectors, and instructions that Swift has no name for

`SIMD16<UInt8>` has additions, logic, and shifts. PNG's filters need a few instructions beyond that, and Bytes has them as methods of `ByteLanes`, a register that is meant as 16 separate bytes:

| `ByteLanes` | Instruction | For |
|---|---|---|
| `distance(to:)` | `uabd` | the distances in Paeth |
| `average(with:)` | `uhadd` | Average: the sum has nine bits, the instruction keeps them |
| `least(_:)`, `isAtMost(_:)`, `select(_:_:)` | `umin`, `cmhs`, `bsl` | Paeth's choice |
| `movedUp(by:after:)` | `ext` | the neighbours above |
| `transposingWords(_:_:_:_:)` | `zip1`, `zip2` | rows to columns |
| `lookup(in:)` | `tbl` | everything in §6, the shifts of §5.2 |

All but the lookup were added for this decoder, in Bytes and not here, because the next image format will want them. Behind each instruction is a one-line function in a C header that names it, inlined until nothing of the call is left, and beside it there is plain Swift that computes the same. A build with the `Portable` trait uses only that, on any CPU, and runs the same tests.
<!-- src: Bytes/Sources/Bytes/ByteLaneArithmetic.swift, ByteLookup.swift; CBytesNEON.h -->

### 8.3 Parts that were there

| From Bytes and BytesCompression | What it does here |
|---|---|
| `DeflateDecoder`, decoding in steps behind a history that the caller keeps | §3, §4: no buffer of its own, so no copy out of it |
| `ParallelInflater` | §7: made for this, but for any DEFLATE stream |
| `CRC32`, `Adler32`, and `Adler32.combine` | the checksums; threads compute theirs apart and join them |
| `RawStorage` | the buffers: aligned, uninitialized, kept |
| `BytesError` | the errors, shared with every other reader |
| `SystemResources` (BytesAsync) | how many performance cores this machine has |
| `perform(on:)`, `withLentBytesAsync`, `CancellableError` (BytesAsync) | the call for tasks: a borrowed span that another thread may read until the call returns |

And from the language: `InlineArray<7, Pass>` for the seven passes, which is in the struct and not on the heap; package traits for the portable builds; `package` access for what tests need and clients shouldn't see.

### 8.4 Where it's unsafe

The kernels work with addresses and without bounds checks. A row's end isn't at a multiple of 16 bytes, and it is much cheaper to write a few bytes too many into a gap than to stop exactly. A check on each load would forbid that.

So there is a line. Outside of it are the public API and all of the parsing, in checked Swift, where a wrong size in a file is an error. Inside are three files of kernels. Between them one place, `PNGDecoder.Layout`, decides how large every buffer is, with 64 bytes before each row and 128 after it for the kernels' overrun, and only after the file's sizes
have been checked against limits. With strict memory safety turned on, Swift demands the word `unsafe` in front of each expression inside, and every place has a comment that says why it's safe. That doesn't prove anything, but it makes the list of what to doubt short, and §10 doubts it.
<!-- src: BytesImage/Package.swift (strictSettings); PNGDecoder.Layout; RowGroups.lead, slack -->

## 9. Getting the compiler to agree

The kernels of §5 exist as we meant them only if the compiler sees it the same way. What came up:

- **State that a nested function captures goes to the heap.** The first group kernel kept its registers in local variables, and a local function advanced them. Swift put the variables in boxes on the heap and checked for exclusive access around each use. The right results came out, at half the speed. Now the state is a struct that is passed `inout` to
  functions marked `@inline(always)`, and it stays in registers: 50 cycles for a column became 24.
- **A choice made by a constant.** `prediction` and the pixel's size are ordinary parameters. Six small functions marked `@inline(never)`, one for each size, call the shared body with constants, and only then does the compiler build 24 loops, and no 25th that does everything slowly.
- **An OR that fell apart.** To give alpha its factor of 255, the obvious code ORs a constant that is zero in most lanes. LLVM noticed the zeros and did the remaining lanes one by one, in general registers: 47 instructions for four pixels. An addition of the same constant does the same thing, LLVM leaves it alone, and it is 19. Time halved.
- **840 bytes copied to read a few.** `RowSink`, the struct that takes rows, has a method that only looks at it. When a mutating method called it, the compiler copied the whole struct first, all 840 bytes, for each group of rows. Marking the method `mutating`, though it changes nothing, made the copy go away. It was 0.5 to 1.9% of the
  instructions, and only a comparison of machine code before and after showed it.
- **Widening through the front door.** Turning 8 lanes of 8 bits into 8 of 16 looks like `SIMD8<UInt16>(truncatingIfNeeded:)`. From half of a register that became moves through general registers. A table lookup that puts a zero after each byte is one instruction.
<!-- src: BytesImage/RESULTS.md "Rows in groups" (50 → 24.2), "Other steps" (918,500 → 454,900 cycles); LESSONS "PNG in groups of rows"; RowSink.swift, unfilter's comment -->

None of these is visible in the source, and the next compiler may bring any of them back. So the compiled code is tested like everything else. A list of rules says, for example, that the group kernels are loops on 128-bit registers that contain `uabd`, `uhadd`, and `ext`; that no loop in them calls a function or touches a single byte; that nothing in undoing filters allocates or
counts a reference; and that premultiplying never moves a lane through a general register. The last rule is how the OR was found: it asked for an instruction that wasn't there.
<!-- src: BytesImage/codegen-gates.tsv -->

## 10. How it is tested

- **A second decoder**, written from the specification with no regard for speed, and an encoder that writes any PNG the format allows. Every type and depth, at every width from 1 to 70, with filters in changing order, and into every output format, must agree with it, and the bytes between and around the rows must be untouched.
- **PngSuite**, the test images that all PNG decoders are measured by, against libpng's pixels.
- **Every image of the benchmark suite**, 2,848 files, against libpng's pixels, in both forms, with 1, 2, 4, and 8 threads.
- **Paeth's prediction** against its definition, for all 2²⁴ inputs.
- **Files that end early**, cut at every byte. What is right then isn't what the decoder says it has, but what a separate program computes: exactly the rows whose bytes the cut stream still contains. This found that up to 192 KB of good rows were thrown away when the next chunk was damaged.
- **Files with any byte changed**: an error or an image, and nothing written outside of it.
- **Memory that can't be touched** right before and after the file and the image, so that reading or writing one byte too far ends the test. A reviewer's program ran 5.7 million damaged files with Address Sanitizer watching.
- **Threads against one thread.** The same streams, with pieces made as small as possible so that every case comes up: buffers that are full, guesses that are wrong, blocks of all kinds. And damaged ones, for which the result must be the same error with the same rows. All of it also under Thread Sanitizer.
- **Allocations** are counted for each image after the first. The limit is 0.
<!-- src: BytesImage/Tests: PNGTests, PngSuiteTests, DamageTests, ParallelTests; BytesCompression/Tests: ParallelInflaterTests; BytesImage/ARCHITECTURE.md (5.7 million); LESSONS "Damaged input" -->

**A test that proves nothing.** All tests of the threads passed for an engine in which only one thread ever did anything, because the results are the same. That was the review's second finding. Now one test holds the first piece back until another thread has finished one without its history, and counts the pieces that were mended. Broken on purpose, so that nothing is decoded
ahead, the engine fails it.

**An equal number is a finding too.** A benchmark for images with a transparent color cost exactly what one without it did. The image didn't contain that color.
<!-- src: LESSONS "PNG in groups of rows"; ParallelInflaterTests.decodesAhead -->

## 11. Measurements

All decoders decode the same image from memory to memory, over and over for 8 ms, taking turns, and the fastest time counts. 104 images are from QOI's suite, eight of each of its 13 kinds. 15 more, made from its photos, have what it lacks: 16 bits, interlacing, gray, palettes. The pixels are compared with libpng's, bit by bit. C and Rust are compiled for this
CPU. libpng and libspng use macOS's zlib.
<!-- src: ImageComparison/README.md, compare -->

### 11.1 One thread

Millions of pixels a second, to 8-bit RGBA:

<!-- viz: png-decoders -->
| | BytesImage | zune-png (Rust) | `png` (Rust) | libspng (C) | libpng (C) | Wuffs (C) | lodepng (C) | stb_image (C) | ImageIO |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Photos: Kodak | 219 | 139 | 91 | 86 | 85 | 96 | 62 | 54 | 63 |
| Photos: Tecnick | 249 | 178 | 122 | 105 | 102 | 91 | 57 | 48 | 78 |
| Photos: Wikipedia | 238 | 157 | 101 | 101 | 98 | 97 | 62 | 50 | 70 |
| Cut-out photos | 613 | 337 | 245 | 180 | 192 | 186 | 108 | 116 | 67 |
| Textures: photos | 215 | 131 | 89 | 89 | 87 | 80 | 62 | 50 | 62 |
| Textures: `pk` | 449 | 351 | 362 | 121 | 108 | 254 | 183 | 166 | 68 |
| Textures: `pk01` | 368 | 255 | 212 | 97 | 103 | 138 | 80 | 84 | 44 |
| Textures: `pk02` | 219 | 139 | 121 | 89 | 90 | 82 | 58 | 49 | 40 |
| Textures: plants | 323 | 204 | 165 | 128 | 134 | 113 | 74 | 74 | 57 |
| Game screenshots | 511 | 292 | 144 | 157 | 157 | 163 | 94 | 95 | 82 |
| Web screenshots | 778 | 647 | 520 | 476 | 462 | 315 | 185 | 226 | 174 |
| Icons, 512 × 512 | 951 | 541 | 310 | 212 | 225 | 276 | 119 | 163 | 88 |
| Icons, 64 × 64 | 332 | 209 | 180 | 76 | 74 | 154 | 82 | 84 | 22 |
| Gray | 528 | 212 | 182 | 92 | 126 | 159 | 153 | 127 | 131 |
| Palette | 617 | 465 | 445 | 254 | 207 | 346 | 232 | 211 | 184 |
| Interlaced | 208 | 144 | 73 | 68 | 47 | 73 | 57 | 42 | 37 |
| RGB, 16 bits | 85 | 71 | 65 | 34 | 38 | 32 | 31 | 24 | 34 |
| RGBA, 16 bits | 78 | 61 | 55 | 25 | 31 | 22 | 21 | 18 | 23 |
| **The whole suite** | 439 | 301 | 213 | 191 | 189 | 166 | 105 | 101 | 98 |
| Geometric mean of its kinds | 371 | 241 | 176 | 128 | 127 | 141 | 87 | 84 | 63 |
| Cycles a pixel, all 119 images | 8.4 | 11.9 | 16.5 | 20.0 | 19.8 | 22.6 | 33.6 | 35.8 | 36.7 |
| Instructions a pixel, all 119 images | 21.0 | 33.4 | 54.0 | 52.0 | 47.6 | 51.6 | 87.2 | 83.7 | 107.8 |
<!-- /viz -->
<!-- src: ImageComparison/RESULTS.md, rgba -->

BytesImage is first in each of the 18 kinds, 1.46 times as fast as the next over the suite, with one thread and all checksums on. The lead is largest where the filters are the hard ones and there is little to decompress, and smallest, 1.2 to 1.3 times, for web screenshots, 16-bit colors, and one kind of texture, where nearly all the time is decompression. (The last two rows count the 15 made images too, whose 16-bit pixels take the most cycles.) ImageIO does more than decode: it makes an image object, new memory, and a
copy each time, and converts colors. For icons that is most of what it does.

In the form the file has the order is the same: 441 million pixels a second against 314 for zune-png and 196 for libpng.
<!-- src: ImageComparison/RESULTS.md, native -->

### 11.2 Several threads

The same images and units, with several threads for each image:

<!-- viz: png-lanes -->
| | 1 thread | 2 | 4 | 8 | The next fastest decoder |
|---|--:|--:|--:|--:|--:|
| Photos: Kodak | 219 | 303 | 449 | 461 | 139 |
| Photos: Tecnick | 249 | 400 | 675 | 945 | 178 |
| Photos: Wikipedia | 238 | 312 | 511 | 620 | 157 |
| Cut-out photos | 613 | 804 | 1,129 | 1,210 | 337 |
| Textures: photos | 215 | 318 | 521 | 704 | 131 |
| Textures: `pk` | 449 | 449 | 449 | 449 | 362 |
| Textures: `pk01` | 368 | 394 | 415 | 442 | 255 |
| Textures: `pk02` | 219 | 294 | 446 | 493 | 139 |
| Textures: plants | 323 | 461 | 734 | 850 | 204 |
| Game screenshots | 511 | 644 | 826 | 826 | 292 |
| Web screenshots | 778 | 1,118 | 1,780 | 2,048 | 647 |
| Icons, 512 × 512 | 951 | 951 | 952 | 952 | 541 |
| Icons, 64 × 64 | 332 | 331 | 331 | 330 | 209 |
| **The whole suite** | 439 | 621 | 968 | 1,142 | 301 |
| Geometric mean of its kinds | 371 | 468 | 632 | 703 | 241 |
<!-- /viz -->
<!-- src: ImageComparison/RESULTS.md, rgba; the next fastest of all one-threaded decoders is zune-png but for textures_pk (png, 362) -->

Images whose files are under 192 KB are decoded on one thread, whatever `lanes` says: icons, most of `pk`, some game screenshots. The gain follows the file's size (§7.5). Of the others only zenpng offers threads, and for these images they change little.

### 11.3 Whole programs

One photo of 1200 × 1200 pixels, from the file to a file of its pixels, the program's start included, the best of ten:

| | Time | Instructions | Memory at most |
|---|--:|--:|--:|
| BytesImage | 16 ms | 91 M | 8.8 MB |
| ImageMagick | 36 ms | 319 M | 22.9 MB |
| `sips` (macOS) | 38 ms | 300 M | 9.0 MB |
| FFmpeg | 64 ms | 612 M | 18.0 MB |
| vips | 91 ms | 960 M | 13.2 MB |
<!-- src: ImageComparison/RESULTS.md, "Whole programs" -->

## 12. Limits and open ends

- **Decompression is what is left.** On photos it is 87% of the time. Undoing the filters faster wouldn't show any more.
- **Rows go through the decoder's memory** on their way to the caller's, which costs about 4%, because the kernels write a little beyond each row.
- **Threads help from 192 KB of file on.** Below that there are too few blocks. The rows of an image are finished by one thread at a time, which limits what many cores can do.
- **With several threads, a cancelled decode has no rows that count**, and one that fails starts over on one thread.
- **Palettes of 1, 2, and 4 bits** could be looked up 16 pixels at a time. They go 8 at a time now.
- **Colors aren't converted.** `PNGInfo` has the color profile, gamma, and code points for whoever displays the image. ImageIO applies some of them, and its time includes that.
- **Animated PNGs** decode to the image that viewers without animation show.
- **No encoder, and no other format yet.**
- **The kernels are made for 16-byte registers.** Other CPUs run the portable code, which is right but not fast.
- **One machine.** No numbers from other Macs yet.
<!-- src: BytesImage/RESULTS.md "Not done"; ParallelData.swift leastParallelByteCount 192 KB of file; "1.07 below 220 KB" -->

## 13. Further reading

- [PNG Specification (Third Edition)](https://www.w3.org/TR/png-3/), W3C, 2025: the format, with the filters in chapter 9.
- [RFC 1951](https://www.rfc-editor.org/rfc/rfc1951): DEFLATE. [RFC 1950](https://www.rfc-editor.org/rfc/rfc1950): the zlib wrapper around it.
- Alan W. Paeth, Image File Compression Made Easy, in Graphics Gems II, 1991: the predictor.
- Maël Kerbiriou and Rayan Chikhi, [Parallel decompression of gzip-compressed files and random access to DNA sequences](https://arxiv.org/abs/1905.07224), 2019: pugz.
- Maximilian Knespel and Holger Brunst, [Rapidgzip: Parallel Decompression and Seeking in Gzip Files Using Cache Prefetching](https://arxiv.org/abs/2308.08955), 2023.
- [Fast Swift for Binary Data](../Bytes/OPTIMIZATION.md): DEFLATE's decoder, checksums, spans, and the other techniques in detail.
- [Swift to Silicon](../Bytes/FOUNDATIONS.md): latency, caches, branches, and vectors.
