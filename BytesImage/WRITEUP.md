# Fast images in Swift: how BytesImage reads and writes PNG

A PNG file is an image that went through two steps: every byte was replaced by its difference from a guess, made from
its neighbors, and the differences were compressed. A decoder undoes both in the opposite order, and both look like work
that has to be done one byte after another. This page explains how BytesImage finishes sixteen rows at once instead, how
it cuts a compressed stream that has no places to cut, and how its encoder chooses what to write. The result decodes
faster than every decoder we compared it with.

**What BytesImage is.** A Swift package that decodes and encodes images, on top of Bytes, our package for binary data,
and BytesCompression, its codecs. PNG is the first format. It reads every PNG there is, of 1 to 16 bits a sample, with
palettes, transparency, and interlacing, and writes the pixels into memory that the caller owns, in the layout that the
caller wants. Its encoder writes files as fast as it can, or as small as it can, or anything between.
<!-- src: BytesImage/Sources/BytesImage; Bytes/Sources/Bytes; BytesCompression/Sources/BytesCompression -->

**How to read it.** §1 has the API and the results in brief. §2 explains what is in a PNG file and why, with real
numbers from a photo; skip it if you know the format. §3 is the shape of the decoder and what each part costs, §4
decompression, §5 the filters, which is where the vectors are, §6 the pixels' way into the caller's layout, and §7
several cores for one image. §8 goes the other way and writes files. §9 is what Swift and Bytes supply, §10 what it took
to have the compiler produce the code we meant, §11 testing, §12 the measurements, and §13 what is missing. Terms are in
**bold** where they are explained, and the [Glossary](#glossary) collects them. [Swift to
Silicon](../Bytes/FOUNDATIONS.md) explains the CPU behind the numbers: latency, caches, vectors. [Fast Swift for Binary
Data](../Bytes/OPTIMIZATION.md) has the general techniques.

**The machines.** Speeds come from an Apple M3 Ultra (24 performance and 8 efficiency cores, 256 GB) with macOS 27.3.1
and Swift 6.4.4: release builds, one thread unless a line says otherwise. Many costs are in cycles for each pixel. We
measured its performance cores at 3.92 GHz, so 10 cycles a pixel are 392 million pixels a second. What single steps of
the decoder cost was measured on an Apple M1 Max (8 performance and 2 efficiency cores, 3.2 GHz), and each of those
tables says so. Compare numbers of one machine with each other only.
<!-- src: ImageComparison/RESULTS.md "Everything on the M3 Ultra (2026-12-31)"; clock: Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv, 3.92; M1 Max: BytesImage/RESULTS.md, 2026-12-29 and -30 -->

## Contents

- [1. At a glance](#1-at-a-glance)
- [2. What is in a PNG file](#2-what-is-in-a-png-file)
- [3. The shape of the decoder](#3-the-shape-of-the-decoder)
- [4. Decompression](#4-decompression)
- [5. Undoing the filters](#5-undoing-the-filters)
- [6. Pixels as the caller wants them](#6-pixels-as-the-caller-wants-them)
- [7. Several cores for one image](#7-several-cores-for-one-image)
- [8. Writing a PNG file](#8-writing-a-png-file)
- [9. What Swift and Bytes supply](#9-what-swift-and-bytes-supply)
- [10. Getting the compiler to agree](#10-getting-the-compiler-to-agree)
- [11. How it is tested](#11-how-it-is-tested)
- [12. Measurements](#12-measurements)
- [13. Limits and open ends](#13-limits-and-open-ends)
- [Glossary](#glossary)
- [Further reading](#further-reading)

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

`file` is a `RawSpan`: bytes that somebody else owns, borrowed for the call. It can be a file mapped into memory, an
array, or part of a larger message, and nothing is copied to get there. The pixels go into a `MutableRawSpan`, which can
be an array as here, a buffer shared with the GPU, or a texture's staging memory. If its rows are padded,
`rowByteCount:` says how far apart they are.

These are the layouts that a caller can ask for:

| Asked for | Written |
|---|---|
| `.native` | what the file has: 1 to 16 bits, 1 to 4 samples a pixel |
| `.rgba8`, `.bgra8` | 4 bytes a pixel, in either order |
| `.premultipliedRGBA8`, `.premultipliedBGRA8` | the same, colors multiplied by alpha, as programs that draw layers over each other want them |
| `.rgb8`, `.gray8` | 3 bytes, or 1 (only for images without color) |
| `.rgba16`, `.rgba16Float` | 8 bytes, as integers or half-precision numbers, in the machine's byte order |

One decoder is meant for many images. It allocates when an image needs larger buffers than all before it, and
`releaseMemory()` gives them back. Errors are typed (`throws(BytesError)`), and when a file ends early the rows that
were in it are there, `decodedRowCount` of them, as a browser shows the top of a photo that is still loading.

For large images there are threads. `PNGDecoder(lanes: 4)` lets up to four work on one image, and `BytesImageAsync` has
the same call for tasks, on a dispatch queue, which stops when the task is cancelled:

```swift
import BytesImageAsync

var decoder = PNGDecoder(resources: .current)                 // as many threads as pay on this machine
try await decoder.decode(file, into: &bytes, on: .global(qos: .userInitiated))
```
<!-- src: Sources/BytesImage/PNGDecoder.swift, PNGInfo.swift, PixelFormat.swift; Sources/BytesImageAsync/PNGDecoder+Async.swift -->

The encoder has the same shape: it is made once, used for many images, and keeps its memory.

```swift
var encoder = PNGEncoder(.level(6))                           // or .fastest, .fast, and levels 1 to 9
var output = ByteBuffer(capacity: 1 << 20)
try encoder.encode(pixels.span.bytes, width: 640, height: 480, as: .rgba8, in: .displayP3, appendingTo: &output)
```
<!-- src: Sources/BytesImage/PNGEncoder.swift, doc comment and encode(_:width:height:as:in:rowByteCount:appendingTo:) -->

### 1.2 The results in brief

The first chart compares decoders on one thread, the second shows what more threads add. Both are in millions of pixels
a second over 104 images of all kinds, decoded to 8-bit RGBA in memory:

<!-- viz: png-brief -->
| On an M3 Ultra | One thread | 4 threads for an image | 8 |
|---|--:|--:|--:|
| **BytesImage** (Swift) | **540** | **1,177** | **1,435** |
| zune-png (Rust) | 382 | | |
| `png` (Rust) | 272 | | |
| libspng (C) | 245 | | |
| libpng (C) | 241 | | |
| Wuffs (C) | 210 | | |
| lodepng (C) | 140 | | |
| stb_image (C) | 140 | | |
| ImageIO (Apple's) | 128 | | |
<!-- /viz -->
<!-- src: ImageComparison/RESULTS.md "Everything on the M3 Ultra (2026-12-31)", rgba, "all of the suite" -->

On one thread that is 1.41 times the next decoder. Every pixel is the same as libpng's, in all 2,848 images of the
suite, with any number of threads. §12 has each kind of image, and §8.6 the encoder's numbers.
<!-- src: 540 / 382; BytesImage/RESULTS.md "Several threads", "All 2,863 images give libpng's pixels" -->

### 1.3 Where the time goes

To make a decoder faster you have to know which of its steps takes the time. Here are the cycles for each pixel, to
RGBA, for eight images of each kind of [QOI's benchmark suite](https://qoiformat.org/benchmark/), and what each part
takes by itself. The first column is the one to look at:

<!-- viz: png-budget -->
| Cycles a pixel, on an M1 Max | Decompression | CRC-32 | Adler-32 | Filters and pixels | All |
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
<!-- src: M1 Max only: probe `budget` over 8 images a kind (every 3rd), cycles by proc_pid_rusage, best of 5; "Filters and pixels" is the rest: all − the three others -->

Decompression is 53 to 89% of the work, and it is the part with the least freedom, so most of the effort of any PNG
decoder goes there. The rest is the subject of §5 and §6. It is small here because it was made small. The usual way to
undo PNG's most common filter, a pixel at a time, costs 13 cycles for each pixel on the same machine: as much as
everything else on a photo together.

**Checksums**, numbers computed from data so that damage to it shows, take hardly any time. A file has one over each of
its parts (CRC-32) and one over all decompressed bytes (Adler-32), and Bytes computes both with vectors
([how](../Bytes/OPTIMIZATION.md#8-checksums-crc32-adler32-crc64-xxhash64-runningchecksum)). On the M3 Ultra they take 3%
of the time, so there is little reason to leave them out as some decoders do.
<!-- src: ImageComparison/RESULTS.md, 2026-12-31, rgba: unchecked 558, checked 540 -->

## 2. What is in a PNG file

### 2.1 Pixels, samples, rows

An image is a grid of pixels. A pixel is one to four **samples**: gray, or red, green, and blue, each perhaps with
**alpha**, how opaque the pixel is. Most files have 8 bits a sample. In memory the rows follow each other from top to
bottom, and in a row the pixels from left to right, so a small RGB image is:

```text
              pixel 0   pixel 1   pixel 2   pixel 3
 row 0        R G B     R G B     R G B     R G B
 row 1        R G B     R G B     R G B     R G B
 row 2        R G B     R G B     R G B     R G B

 in memory    R G B R G B R G B R G B R G B R G B …       the byte above another is a whole row earlier
```

The distance from a row to the next is the **stride**. Neighbors in a row are neighbors in memory, neighbors in a column
are not, and much of what follows is about that difference.

### 2.2 Neighbors are alike

Here is a part of a photo, the red samples of 6 × 5 pixels:
<!-- src: photo_kodak/kodim23.png, x 299–304, y 199–203, red; probe `stats patch` -->

```text
 158  162  163  172  174  178
 160  166  168  172  178  181
 169  172  176  182  186  188
 170  173  180  187  188  191
 178  184  186  188  191  194
```

No number repeats much, so a compressor that looks for repetition finds little. But no number is a surprise either.
Write down how much each differs from the one above it instead:

```text
   2    4    5    0    4    3
   9    6    8   10    8    7
   1    1    4    5    2    3
   8   11    6    1    3    3
```

Now the numbers are small. Over the whole photo, 2% of the bytes are within 3 of zero before this step and 74% after it.
How many bits a byte is worth, if only the values' frequencies are used, goes from 7.60 to 4.11.
<!-- src: probe `stats patch kodim23`: filter 0 bits 7.60 / 2%; filter 2 4.11 / 74% -->

That is the first step of a PNG encoder, called **filtering**. Nothing is lost by it. The first row is there as it was,
each difference can be added back to the byte above, and additions wrap around in 8 bits, so 3 − 250 is another byte
too: 9.

### 2.3 Five filters

Predicting from above is good for a sky and bad for a fence. So each row begins with a byte that says which of five
predictions its bytes were taken from:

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

The last one is Alan Paeth's, from 1991. a + b − c is what x would be if the brightness were a tilted plane through the
three known pixels: here 160 + 162 − 158 = 164. Storing the difference from that would work too, but choosing the
nearest of the three real neighbors does better at edges, where there is no plane: on one side of a vertical edge it
takes the pixel above, along a horizontal one the pixel to the left.

"The same sample of the pixel to its left" is three bytes back in RGB and four in RGBA. Below 8 bits a sample it is the
byte before. Beyond the image's edges everything is 0.

An encoder may choose for each row, usually by trying all five and taking the one whose differences are smallest. This
is what the choice does to our photo of 768 × 512 pixels, compressed by zlib, the best-known DEFLATE library, at its
highest level each time:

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

The filters are worth a quarter of the file. Which one hardly matters here, and the usual rule isn't even the best, but
it never does badly.

What encoders really chose differs a lot between images. The next figure counts the filters in existing files, in
percent of the rows, up to 24 images of each kind:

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

The second step is **DEFLATE**, the compression of zip and gzip. It also has two halves.

**Repetition.** Where some bytes have appeared before, at most 32,768 bytes ago, they are replaced by a **match**: go
back this far, copy this many (3 to 258). Bytes that aren't part of a match are **literals**. The distance may be
smaller than the length. In a clear sky, where Up leaves nothing but zeros, one zero is a literal, and "back 1, copy
258" makes 258 more of them.

**Short codes.** Literals, lengths, and distances are then written with a **Huffman code**: common ones with few bits,
rare ones with up to 15. After filtering, 0, 1, and 255 (which is −1) are common, and a byte such as 113 is rare. The
codes are chosen so that none is the beginning of another. That way no separators are needed, and it also means that
nobody knows where the next code begins before this one is read.

```text
 values   0     1     255    2       a match: length 4      …
 codes    0     10    110    1110    11110                  …
 stream   0 0 10 0 110 0 0 …     reads as   0 0 1 0 255 0 0 …     each code's end is found by reading it
```

The stream comes in **blocks**, each with its own codes, described at its start. An encoder begins a new block when the
statistics change or its buffer is full, typically every 15 to 35 KB of compressed data in the images here. Blocks end
at any bit, not at whole bytes, and nothing marks where. Matches reach across them.
<!-- src: measured before ParallelInflater was built (2026-12-29) -->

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

The file is a sequence of **chunks**, each with its length, a name of four letters, its data, and a checksum. The
compressed data is in the `IDAT` chunks, and it is one stream: where a chunk ends means nothing. An encoder with an 8 KB
buffer writes an `IDAT` every 8 KB, in the middle of a code as often as not.

What comes out of the decompression is, for each row, the filter's byte and the row's filtered bytes:

```text
 [filter] [row 0, filtered] [filter] [row 1, filtered] [filter] [row 2, filtered] …
```

## 3. The shape of the decoder

The direct way is to decompress everything, then undo the filters, then convert the pixels. That goes through the image
three times. A photo of 12 million pixels has 36 MB of filtered bytes, more than a core's caches hold, so each pass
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

Then the last 32 KB of the filtered bytes, plus what hasn't been used of them, move to the front of the buffer, and the
next part is decompressed behind them. They have to stay because the next matches may copy from there. That is also why
the filters are undone from one buffer into another and not in place: matches refer to the filtered bytes, so those must
stay as they are.
<!-- src: PNGSource.swift: capacity = 32 KB + max(2 groups, 192 KB) + 512; fill(_:_:); RowSink.swift -->

For a photo that is 1,200 pixels wide the filtered bytes have a 230 KB buffer, the 17 rows are 66 KB, and nothing else
grows with the image. The file and the result are the only large things, and each is touched once.
<!-- src: PNGDecoder.Layout: stride = round64(3600 + 64 + 128) = 3840 → 17 × 3840 = 65,280, +rounded buffers; 32768 + 196608 + 512 = 229,888 -->

Three details matter more than they seem to:

- **Where the filters' work goes next.** `RowSink` is the part from "filtered bytes" on: it takes a pointer to some rows
  and knows where they belong in the image. It doesn't know who decompressed them, so the threads of §7 use it as it is.
- **An `IDAT` every 8 KB.** The decompressor's fast loop needs 32 bytes of input ahead of it, so it stops short of every
  end. A single `IDAT` is decompressed where it lies in the file. If there are several, they are gathered 128 KB at a
  time first, which costs one copy and saves hundreds of slow ends.
- **Rows that collide.** A cache keeps each address in one of a few places, chosen by some of its bits, so rows a
  multiple of 4 KB apart compete for the same places in the L1 cache. For images of such widths the buffer's rows are
  spread by another 512 bytes.
<!-- src: PNGSource.swift (stagedByteCount, doc comment); PNGDecoder.Layout.init, "(stride &+ 256) & 4095 < 512" -->

## 4. Decompression

The decompressor is BytesCompression's `DeflateDecoder`, the same that reads zip files and HTTP bodies. How it became
fast is told in [Fast Swift for Binary Data](../Bytes/OPTIMIZATION.md#8-algorithms-and-data-structures-codec-by-codec).
Here is what matters for images.

**Codes are looked up, not followed bit by bit.** The next 12 bits of the stream are an index into a table of 4,096
entries. The entry says which symbol the bits begin with and how long its code is, so a symbol costs a load, a shift,
and a store. The bits come from a 64-bit register, refilled eight bytes at a time without asking how many are needed.

**Two literals at once.** Photos are nearly all literals: in the Tecnick photos of the suite there isn't a single match.
If two codes together fit in the 12 bits, the table's entry holds both literals, and the decoder writes two bytes
without a branch between them. That helps more than it seems, since the branch that costs most is "is the next one a
literal or a match?", and here it is asked half as often.
<!-- src: BytesCompression/Sources/BytesCompression/MessageTables.swift; the plan: photo_tecnick "copied again" 0 ms, "(One set of photos has no matches at all.)" -->

**When such a table is worth making.** It costs more to build than one with single literals, so the decoder makes it
only for a block that seems large enough. The room left in the output buffer is a good sign of that when a whole stream
is decoded into one buffer, and a wrong one when it is done in steps: many encoders make blocks of just under 32 KB, and
near the end of each step there is little room, so the whole next block would be decoded with the plain table. Some
photos took 80% longer that way. So little room counts only if the stream is known to end there. On photos, decoding in
steps then runs at 493 million pixels a second instead of 445, against 502 in one piece (on an M1 Max). A decoder that
is only measured in one call hides this kind of thing.
<!-- src: M1 Max only: BytesCompression/RESULTS.md (isWorthPairs); BytesImage/RESULTS.md "Other steps"; LESSONS "PNG in groups of rows" -->

## 5. Undoing the filters

To undo a filter is to compute the same prediction as the encoder, and add. The prediction is made from finished
samples, and that decides what can be done at once. The figure shows which finished pixels each filter needs:

<!-- viz: png-dependencies -->
```text
 None, Up:  each byte needs only the row above         → a whole register at a time
 Sub:       each pixel needs the one to its left       → a running sum
 Average:   the left one, halved, and the one above    → a chain
 Paeth:     the left one, compared, and two above      → a longer chain
```
<!-- /viz -->

### 5.1 Up: sixteen additions in one instruction

A **vector register** has 16 bytes, each of them a **lane**, and an addition of two such registers is 16 additions, in
one instruction. For Up that is everything:

```swift
let sum = filtered.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
    &+ above.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
target.storeBytes(of: sum, toByteOffset: offset, as: SIMD16<UInt8>.self)
```

`SIMD16<UInt8>` is Swift's own type for it, and `&+` adds lane by lane and wraps around, which is what the format asks
for. Four of these side by side make 64 bytes a step. With reading, copying, and checksums this comes to 0.33 cycles for
a gray pixel on an M1 Max.
<!-- src: Rows.swift, up; M1 Max only: BytesImage/RESULTS.md "What a row costs": Up, 1 byte: 0.33 -->

### 5.2 Sub: a running sum in log steps

Undoing Sub means that every pixel is the sum of all differences before it:

```text
 stored       6    2    4    6          (the pixel to the left of the first is 160)
 pixels     166  168  172  178
```

One after the other, that is an addition for each pixel, each waiting for the last. But sums can be made in any order.
Shift the register by one pixel and add it to itself, and each lane has the sum of two. Shift that by two and add, and
each has the sum of four:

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

For four pixels that is two additions in place of four, and for sixteen gray ones four in place of sixteen. What still
waits is the last line: the next register needs this one's last pixel. So two registers are summed up by themselves
first, and only one addition for the two is in the chain that goes along the row.
<!-- src: Rows.swift, sums, sub -->

The shifts are table lookups (§6.1), so the same few lines of source do pixels of 1, 2, 3, 4, 6, and 8 bytes.

### 5.3 Average and Paeth: a chain

The same trick fails for the other two. Average halves the left pixel and drops a bit, so it isn't a sum any more, and
Paeth compares. Neither can be regrouped, and every pixel has to wait until the one to its left is done.

How long that takes is the **latency** of the instructions in between: a CPU core can begin four vector instructions in
every cycle, but each has a result only two or three cycles later. Paeth takes a few in a row for each pixel. One row
alone therefore takes, on an M1 Max,

- 3.8 cycles a pixel for Average,
- 13.2 cycles a pixel for Paeth,

and no wider register would help, because it isn't the arithmetic that is missing but something independent to do in the
meantime. Most of the core sits idle.
<!-- src: M1 Max only: BytesImage/RESULTS.md "Rows in groups": 16 rows one by one 211 and 61 cycles a column of 16 -->

That is where decoders usually stop. libpng and others have vector code for Paeth, which works on the three or four
samples of a pixel at once, and so go as fast as one pixel can follow another.

### 5.4 Sixteen rows at once

The row below needs this row's pixels too, but not many of them: to do pixel 5, it needs pixels 4 and 5 of the row
above. So it doesn't have to wait for the whole row. It can run **one pixel behind**.

And the row below that one a pixel behind it, and so on. In this figure each pixel has the number of the step in which
it is made:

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

All pixels with the same number are independent, so they can be the lanes of one register. The dependency along the row
is still there, and a step takes even longer than a pixel did, 21 cycles instead of 13 on an M1 Max, but it now makes a
pixel in every one of 16 rows. In other fields this old idea is called a **wavefront**. It is rarely used for PNG
because the pixels of a register are then in different rows of the image, far apart in memory.

BytesImage takes 16 rows. A pixel of up to 4 bytes gets a lane of 4, so a register has a pixel of 4 rows, and there are
four registers. (Pixels of 6 and 8 bytes, which 16-bit colors have, get lanes of 8: 8 rows.)

**The neighbors come for free.** After a step, a register holds the last pixel of each of its rows. Look at what the
next step needs:

<!-- viz: png-neighbors -->
```text
                       lane 0        lane 1        lane 2        lane 3
 made in step 5        row 0, px 5   row 1, px 4   row 2, px 3   row 3, px 2
 to make in step 6     row 0, px 6   row 1, px 5   row 2, px 4   row 3, px 3

 left                  row 0, px 5   row 1, px 4   row 2, px 3   row 3, px 2     what was made, as it is
 above                 above, px 6   row 0, px 5   row 1, px 4   row 2, px 3     what was made, moved a lane on
 above and left        above, px 5   row 0, px 4   row 1, px 3   row 2, px 2     what "above" was a step ago
```
<!-- /viz -->

The left neighbors are the last result. The ones above are the last result moved by a lane, with one pixel let in at the
front: from the row above the group, or, for the second register, from the last lane of the first. The ones above and to
the left are what was "above" a step ago. So nothing is loaded again: one instruction (`ext`) moves the lanes, and the
rest is renaming.

In Swift the whole step for a register is this:

```swift
mutating func next(
    _ prediction: Prediction, _ masks: FilterMasks, _ filtered: ByteLanes, above: ByteLanes, laneByteCount: Int
) -> ByteLanes {
    let up = left.movedUp(by: laneByteCount, after: above)
    left = ByteLanes(predict(prediction, masks, left: left, above: up, corner: corner).vector &+ filtered.vector)
    corner = up
    return left
}
```

The four registers don't wait for each other within a step either. The second needs the first's result from the step
before, not from this one. So their nearly 50 instructions can overlap freely, and the four vector units have work the
whole time.

**In and out.** The filtered bytes of 16 rows have to get into this order: a register with a pixel from each of four
rows, each a pixel further back. If the second row's address is a pixel less than a stride after the first's, the
third's again, the slant is gone, and what remains is an exchange of rows and columns:

```text
 row 0, from pixel x        A0 A1 A2 A3                      A0 B0 C0 D0      step x
 row 1, from pixel x − 1    B0 B1 B2 B3     exchanged  →     A1 B1 C1 D1      step x + 1
 row 2, from pixel x − 2    C0 C1 C2 C3                      A2 B2 C2 D2      step x + 2
 row 3, from pixel x − 3    D0 D1 D2 D3                      A3 B3 C3 D3      step x + 3
```

Four pixels of each row are loaded at once, exchanged with eight instructions, and used in four steps. The results go
back the same way. RGB pixels have 3 bytes and get their lane of 4 by a table lookup before, and lose the fourth byte by
another after.
<!-- src: RowGroups.swift: load, store, advance16, unfilter16; ByteLaneArithmetic.swift: transposingWords -->

**The ends.** At the start, row 15 has to wait 15 steps for its first pixel, and at the end row 0 has been done for 15.
For the first 16 steps a mask keeps the rows that haven't begun at zero, which is also what the format wants to the left
of an image. At the other end the finished rows run on, into 128 bytes between the rows of the buffer that nobody reads.

The result, for a column of 16 pixels, in cycles on an M1 Max:

| | One row after the other | 16 rows at once | Cycles a pixel |
|---|--:|--:|--:|
| Paeth | 211 | 21.4 | 1.3 |
| Average | 61 | 9.3 | 0.6 |
<!-- src: M1 Max only: BytesImage/RESULTS.md "Rows in groups" -->

That is 10 times as fast for Paeth and 6.6 times for Average, with the same instructions as before: only the waiting is
gone.
<!-- src: 211 / 21.4 = 9.9; 61 / 9.3 = 6.6 -->

### 5.5 Paeth in ten instructions, in eight bits

With the waiting gone, the arithmetic counts, and Paeth has a problem: a + b − c lies between −255 and 510. The
definition needs nine bits and a sign, and so 16-bit lanes, twice as many registers, and conversions in both directions.
Most vector versions do that. It can be done in 8 bits.

What is compared is only how far a, b, and c each are from p = a + b − c:

```text
 |p − a| = |b − c|
 |p − b| = |a − c|
 |p − c| = |a + b − 2c|
```

The first two are distances of bytes, which NEON, ARM's set of vector instructions, has an instruction for (`uabd`), and
they fit in 8 bits. The third doesn't. But write it as |(a − c) + (b − c)|, and there are two cases:

- **c lies between a and b.** Then the two terms have different signs, and the third distance is the difference of the
  first two: 8 bits.
- **c doesn't.** Then they have the same sign, and the third distance is the sum of the first two. It can't be smaller
  than either, so c isn't chosen, and its size doesn't matter.

So `d = ||b − c| − |a − c||` can stand for the third distance, as long as it's known which case it is. That would be
another comparison or two. But in the second case, a and b are both on one side of c, and so |a − b| is exactly d. In
the first, |a − b| is the sum of the two, and never the smallest. Which leads to one question that answers both: *is d
at least the smallest of |a − b|, |b − c|, and |a − c|?* If so, c loses.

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

Four distances, two minima, two comparisons, two selections: ten instructions, for 16 samples. Asking the two questions
separately takes twelve, and 25.0 cycles for a column of 16 pixels where this takes 21.4 (on an M1 Max). Ties have to
come out as the format says (a before b before c), and the test for all of this tries all 16.7 million combinations.
<!-- src: RowGroups.swift, paeth; M1 Max only: BytesImage/RESULTS.md "Rows in groups": 25.0 → 21.4; PNGTests.predictorOfEverything (bulk) -->

### 5.6 Sixteen rows with different filters

Encoders choose for every row, so the 16 rows of a group rarely agree. A register's lanes then need different
predictions, and lanes can't branch. The common answer is to compute all predictions and select one for each lane with
masks.

There is something cheaper. Set some of Paeth's three inputs to zero:

```text
 Paeth(a, b, c)  =  Paeth
 Paeth(a, 0, 0)  =  a        that's Sub
 Paeth(0, b, 0)  =  b        that's Up
 Paeth(0, 0, 0)  =  0        that's None
```

So four of the five filters are one, with its inputs masked: three ANDs before the prediction instead of a row of
selections after it. Only one of the three is in the chain that everything waits for. Average is a prediction of its
own, and needs a selection where a group has it.

A group gets the cheapest loop that covers its rows. Cycles for a column of 16 pixels, on an M1 Max:

| All Paeth | All Average | Anything but Average | Anything |
|--:|--:|--:|--:|
| 21.4 | 9.3 | 27.0 | 30.6 |
<!-- src: M1 Max only: BytesImage/RESULTS.md "Rows in groups", last row -->

Even the loop that can do anything makes a pixel in less than two cycles. The four loops are one function in the source.
`prediction` is an enum that every caller passes as a constant, the function is inlined into each, and the compiler
removes what a constant makes impossible. With six pixel sizes that makes 24 loops, each as if it had been written by
hand.

### 5.7 When a group is worth it

A group costs the same whatever it holds. If 14 of its rows are Up, which costs next to nothing alone, and two are
Average, going row by row is faster. And narrow images lose more to the 15 steps of delay. So it's computed, from the
measured costs:

```swift
return (paethCount &* 132 &+ averageCount &* 38) &* width > cost &* (width &+ 15) ? prediction : nil
```

These are tenths of a cycle. A group's `cost` is set 6 to 16% above what the table in §5.6 says, so where it's close the
rows go one by one. For an image 768 pixels wide, with rows of anything but Average (`cost` 290):

```text
 2 rows of Paeth:   (2 × 132) × 768 = 202,752   <   290 × 783 = 227,070     one by one
 3 rows of Paeth:   (3 × 132) × 768 = 304,128   >   227,070                 the group
```

A rule of thumb such as "two slow rows are enough" is wrong by a factor of four for Average. Both sides of such a choice
are quickly measured, and then nobody has to guess.
<!-- src: RowGroups.swift, prediction(paethCount:…); LESSONS "PNG in groups of rows": "wrong by a factor of four for Average" -->

### 5.8 What a pixel costs

All together, for images of noise in files that don't compress it, so that nearly nothing is decompression: the filter,
a copy to the caller's memory, and both checksums. In cycles for each pixel; the rows further down need more of their
neighbors:

<!-- viz: png-row-costs -->
| Filter, on an M1 Max | Gray | RGB | RGBA | RGBA, 16 bits |
|---|--:|--:|--:|--:|
| None | 0.26 | 0.70 | 0.92 | 1.87 |
| Sub | 0.44 | 1.13 | 1.34 | 2.55 |
| Up | 0.33 | 0.87 | 1.16 | 2.37 |
| Average | 1.00 | 1.42 | 1.51 | 2.82 |
| Paeth | 1.79 | 2.20 | 2.29 | 4.20 |
| Paeth and Up, 2 to 1 | 2.16 | 2.57 | 2.62 | 4.71 |
| All five in turn | 2.38 | 2.80 | 2.85 | 4.84 |
<!-- /viz -->
<!-- src: M1 Max only: BytesImage/RESULTS.md "What a row costs" -->

On the same machine a photo's decompression takes 12 to 13 cycles a pixel. What costs 13 cycles a pixel for Paeth alone
when rows are done one by one is about a tenth of a photo's work here.
<!-- src: §1.3's table: 1.7 of 14.8, 1.2 of 13.2 -->

## 6. Pixels as the caller wants them

A row of samples is converted straight into the caller's memory, right after its filter is undone, while it is still in
the nearest cache. For every pair of a file's type and an output format, the work is one of three things: bytes move,
pixels are looked up, or colors are computed.

### 6.1 Bytes that move

RGB to RGBA adds a byte to each pixel. Gray to RGBA writes one byte three times. BGRA exchanges two. 16-bit samples to 8
bits drop every second byte, as libpng does. All of these say, for each byte of the output, which byte of the input it
is, or none.

That is one instruction, a **table lookup** (`tbl`). It takes 16 bytes as a table and 16 indexes, and gives the 16 bytes
that the indexes name. An index that is out of range gives 0:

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

The indexes are computed once for an image, by a few lines that know about channels, sample sizes, and orders. After
that, one loop does every combination, four registers a step. A decoder written with a loop for each pair would have
dozens.
<!-- src: PixelConversion.swift, init (index, opaque), move -->

### 6.2 Pixels that are looked up

A **palette** is a list of up to 256 colors, and each pixel of such an image is an index into it. The table of 256 whole
output pixels is made once from the palette and its transparency, and each index loads one: 8 pixels a step, two stores.
Grays of 1, 2, and 4 bits go the same way, with a table of the 2, 4, or 16 grays.

Pixels smaller than a byte are unpacked first, 16 at a time. A lookup puts each pixel's byte in its lane, a shift with a
different count for each lane moves its bits down, and a mask removes its neighbors'.

### 6.3 Alpha, multiplied

A **compositor**, the part of a graphics system that lays windows and layers over each other, wants colors already
multiplied by their alpha. For bytes that is `color × alpha / 255`, rounded, and no CPU has a vector division for it.
The exact result comes from two shifts:

```text
 t = color × alpha + 128
 (t + (t >> 8)) >> 8

 200 × 128 = 25,600    t = 25,728    t >> 8 = 100    25,828 >> 8 = 100       200 × 128 / 255 = 100.39
```

In 16-bit lanes nothing overflows, and the result is the correctly rounded one for all 65,536 pairs. Alpha itself is
multiplied by 255, which leaves it as it is, so the pixel needs no special lane. This is an OR in the obvious version,
and an addition in ours, for a reason that §10 tells.
<!-- src: PixelConversion.swift, premultiply -->

### 6.4 Interlaced images

An **interlaced** PNG stores seven images one after the other, each with more of the pixels, so that a slow connection
shows a coarse picture first. In every square of 8 × 8 pixels they come in this order (Adam Costello's, called Adam7):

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

Each of the seven is a small PNG image with its own rows and filters, so nothing new is needed but spreading its pixels.
The seventh is different: it has every second row, whole. It's half of all pixels, and it is written in place as an
ordinary image with twice the stride, which takes interlaced photos from 153 to 201 million pixels a second on an M1
Max.
<!-- src: PNGDecoder.swift, Pass.all; RowSink isWholePass; M1 Max only: BytesImage/RESULTS.md "Other steps" -->

### 6.5 Colors of another space

The numbers in a file mean colors only together with a **color space**: which red, green, and blue they mix, and how a
number becomes an amount of light. Display P3, for example, mixes a stronger red and green than sRGB, so the same three
numbers are two different colors. `decode(file, as: .rgba8, in: .sRGB, into: &bytes)` converts on the way. Without `in:`
nothing looks at the file's color space, and nothing is paid for it.

By the book a conversion is a power function for each sample, a product with a 3 × 3 matrix, and another power for each
result. Powers are slow, so BytesImage computes them once for all 256 values. A table says, for each value of a channel,
what it adds to red, green, and blue of the result, curve and matrix in one. A pixel is then three lookups, two
additions, and one more lookup for each result, which turns light back into a sample. Two pixels go at a time, and two
that are the same as those before aren't converted again.
<!-- src: BytesImage/ARCHITECTURE.md "Colors of another space"; ColorKernels.swift, bytesToBytes; ColorSpace.swift, Primaries.sRGB, .p3 -->

Millions of pixels a second, from Display P3 to sRGB on one thread of an M3 Ultra, against Apple's vImage, Chrome's
skcms, and lcms2, the usual C library:

| | BytesImage | vImage | skcms | lcms2 |
|---|--:|--:|--:|--:|
| A photo, 8 bits | **817** | 741 | 144 | 121 |
| A drawing, 8 bits | **1,151** | 760 | 149 | 126 |
| A web page, 8 bits | **3,140** | 753 | 148 | 124 |
| A photo, 16 bits | **548** | 104 | 148 | 58 |
<!-- src: ImageComparison/RESULTS.md, 2026-12-31, color, "Display P3 to sRGB" photo.rgba, drawing.rgba, page.rgba, photo.rgba16 -->

On a photo of 8 bits vImage is close. The lead is large where pixels repeat, and for 16 bits. None of BytesImage's
samples is more than one step of 8 bits from the exact color.
<!-- src: the same, largest difference 1 -->

## 7. Several cores for one image

A phone's photo of 12 million pixels takes about 40 ms on one core of an M3 Ultra. The other cores could help, if the
work could be divided. Undoing the filters in one thread and decompressing in another gains at most a fifth, since
decompression is most of the work. It is the compressed stream that has to be cut.
<!-- src: 12 M / 277 to 303 M pixels a second (photos, rgba, ImageComparison/RESULTS.md, 2026-12-31) = 40 to 43 ms; "20% at most": BytesImage/ARCHITECTURE.md, "Not taken" -->

### 7.1 Why that is hard

Two things stand in the way:

1. **Nobody knows where anything begins.** A decoder that starts in the middle of a stream has to start at a block, as
   only there are the codes described. Blocks begin at any bit, and nothing marks them.
2. **Matches reach back up to 32 KB**, into what the thread before is still working on.

Some encoders help, by making pieces that stand alone. Apple's `iDOT` chunk, which told where the lower half of a
screenshot begins, was such a help. In 2,848 test images we found one, and macOS doesn't write it any more. So
BytesImage works with streams as they are.
<!-- src: BytesImage/RESULTS.md "Not done"; BytesImage/ARCHITECTURE.md, "ParallelInflater" -->

The approach is a cousin of [pugz](https://arxiv.org/abs/1905.07224) and [rapidgzip](https://arxiv.org/abs/2308.08955):
guess where blocks begin, decode with holes, fill the holes later, and prove at the end that the guesses were right.

### 7.2 Finding a block

The compressed bytes are divided into **windows** of 128 KB. (Highly compressed data gets smaller ones, so that each
makes about a megabyte, and a short stream is cut into six, but of no less than 48 KB each.) In each window a thread
looks for the first bit at which a block may begin. Random bits look like a block's beginning rather often if one only
looks at the first three, so more is checked, the cheap things first:

| | Checked | Bits left over, of a million |
|--:|---|--:|
| 1 | Three bits say: not the last block, with its own codes | 125,000 |
| 2 | The numbers of codes, five bits each, are allowed ones | 110,000 |
| 3 | The code that describes the codes is complete: its lengths use up all bit patterns exactly | 440 |
| 4 | The codes themselves can be read, and are complete too | nearly none |

The first two are asked for 48 positions at once, without a vector: with the stream's next 64 bits in a register, "bit n
and bit n + 1 are 0, and bit n + 2 is 1" is a line of logic on shifted copies, and bit n of the result is the answer for
a block that would begin at bit n.

```swift
let isDynamic = ~word & ~(word &>> 1) & (word &>> 2)
let pairs = word & (word &>> 1)
let fours = pairs & (pairs &>> 2)
var candidates = isDynamic & ~(fours &>> 4) & ~(fours &>> 9)      // counts of 30 and 31 don't exist: 1111x
```
<!-- src: BlockSearch.swift, candidate -->

What passes everything is still a guess. It is believed only when the piece before it, decoded from a place that is
known to be right, ends exactly there.

### 7.3 Decoding with holes

A thread that begins in the middle doesn't have the 32 KB before its piece. It decodes anyway, with zeros in their
place. Literals come out right. A match that copies from the missing bytes copies zeros, and a later match may copy
those again.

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

The last match doesn't reach back beyond the piece, and still it's wrong, because what it copies was unknown. In real
images such chains go on: with 192 KB of input to each piece, 11 to 39% of a piece's bytes came from before its start,
by way of other matches, and most pieces never got clear of it. So there is no point from which the rest could be
trusted.
<!-- src: measured before ParallelInflater was built (2026-12-29), on 58 images -->

pugz and rapidgzip decode into 16-bit units, where an unknown byte is a number that says which of the 32,768 it is, and
translate at the end. That takes a second kind of decoder and twice the memory traffic. BytesImage has a simpler rule,
as the figure suggests: **remember every match, and when the true 32 KB are there, copy all of them again, in order.**
At each one, everything before it is right already, so what it copies is right. The literals never were wrong.

The decoder itself stays the usual one. The only addition is one store of 8 bytes for each match, with its place,
length, and distance. The same source is compiled twice, with and without that store, so one thread alone pays nothing
for it.
<!-- src: MatchNotes.swift; DeflateDecoder.swift, the noting loops -->

Copying again costs far less than decoding, since there are no codes to read. In milliseconds for a million pixels,
against decoding an image, on an M1 Max:

| | Copied again | Decoded |
|---|--:|--:|
| Photos: Tecnick (no matches at all) | 0 | 3.9 |
| Photos: Wikipedia | 0.41 | 4.1 |
| Textures: photos | 0.53 | 4.6 |
| Web screenshots | 0.33 | 1.3 |
| Game screenshots | 1.11 | 1.9 |
<!-- src: M1 Max only: measured before ParallelInflater was built (2026-12-29), ms a megapixel -->

On photos the second copy is a tenth of the decoding. Game screenshots are nearly all matches, and there it is more than
half.

### 7.4 The chain

Pieces are decoded in any order, and made right in the only order there is: from the front. A piece needs the true last
32 KB of the one before it, so this **mending** goes from piece to piece, but each hands its 32 KB on as soon as it has
them.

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
2. give the next mended piece's bytes to the image: undo the filters and convert (§5, §6), one thread at a time, since a
   row needs the one above;
3. go on with a piece whose buffer was full;
4. begin the next window.

Whatever is nearest to the result comes first, so finished pieces don't pile up, and the memory is bounded: two buffers
more than there are threads. If a guess was wrong, the piece before it doesn't end there. It decodes on through that
window to the next guess, and the wrong piece is thrown away. So a bad guess costs time and never a wrong pixel.

**A file that means harm.** Files can be made so that every guess fails, or so that looking takes long: data that is
full of beginnings, each refused only at the very end of the check. A thread would be busy looking through them while
the piece before has long arrived at that window, and everything would wait for the search. Such a file of 64 MB took 50
to 280 times as long as with one thread. So whoever arrives at a window says so, and a search looks for that before each
candidate. The same file now takes 1.1 to 3 times as long (both on an M1 Max).
<!-- src: M1 Max only: review of 2026-12-29 (873/438/258 ms against 3.1); after: probe `engine hostile 1 64`: lanes 1 3.0–3.4 ms, 2 3.6–3.7, 4 4.1–4.5, 8 7.2–9.4 -->

**When something is wrong with the file**, none of this tries to say what. The image is decoded again on one thread,
whose errors and whose surviving rows are well defined.

### 7.5 What it gives

How much faster an image is done than on one thread depends on what is in it. Here are files of six kinds, the times of
each kind added up, on an M3 Ultra. Look at where a row stops growing:

<!-- viz: png-speedup -->
| Files | 1 thread | 4 threads | 8 threads | 12 threads |
|---|--:|--:|--:|--:|
| Photos: Tecnick, 10 | 50.6 ms | 2.68 | 4.05 | 4.56 |
| Textures: photos, 7 | 26.4 ms | 2.42 | 3.18 | 3.22 |
| Photos: Wikipedia, 10 | 41.4 ms | 2.29 | 2.96 | 3.02 |
| Web screenshots, 6 | 57.4 ms | 2.23 | 2.63 | 2.60 |
| Cut-out photos, 10 | 51.2 ms | 2.12 | 2.28 | 2.28 |
| Game screenshots, 10 | 20.6 ms | 2.00 | 2.24 | 2.24 |
<!-- /viz -->
<!-- src: BytesImage/RESULTS.md "Threads on 32 cores (2026-12-30)": medians of files added up, ms: 50.6/18.9/12.5/11.1, 26.4/10.9/8.3/8.2, 41.4/18.1/14.0/13.7, 57.4/25.7/21.8/22.1, 51.2/24.2/22.5/22.5, 20.6/10.3/9.2/9.2; times are ratios of these -->

Two things keep it from being 8 times with 8 threads. One thread at a time finishes rows, and the others wait for it: a
web page compresses so well that there is little to decompress for each row, and from eight threads on nothing more is
gained. A large photo with much to decompress for each row gains most. And in a small file there are too few pieces: 300
KB make six windows at best. Files under 192 KB are left to one thread. On an M1 Max, files of 192 to 384 KB gained 1.85
times with eight threads, and those of more than 1.5 MB 3.03 times. `PNGDecoder(resources:)` therefore uses at most 12
threads, whatever the machine has.
<!-- src: the same section ("takes up to 12 lanes now"); M1 Max only: BytesImage/RESULTS.md "Several threads", by the files' size -->

Threads aren't free. Over the whole suite the work grows from 7.5 cycles a pixel to 9.3 with two threads and 9.9 with
eight, a third more, for the search, the second copying, and a cache shared by all. An app that shows one large image
wants them. One that makes thumbnails of a thousand images is better off with one thread for each image, and that is why
`lanes` is 1 unless asked for.
<!-- src: ImageComparison/RESULTS.md, 2026-12-31, rgba, "cycles a pixel": 7.5, 9.3, 9.5, 9.9; 9.9 / 7.5 = 1.32 -->

## 8. Writing a PNG file

A decoder has nothing to decide: the file says which filter each row has, where to copy from, and which bits mean what.
An encoder makes all of these choices, and every combination of them is a correct file of the same image. Only the size
differs, and the time it took. So an encoder is mostly a question of where to spend time.

One thing is easier than before. Undoing a filter had to wait for the pixel to the left (§5.3). The encoder has all
pixels from the start, so it reads the left neighbor from the image like any other, and every filter, Paeth too, is a
loop over 16 bytes at once, whatever a pixel's size is. No wavefront is needed.
<!-- src: BytesImage/Sources/BytesImage/RowFilters.swift, type comment -->

### 8.1 Which settings there are

Three kinds of settings spend time in different places:

| Setting | Filters | Compression |
|---|---|---|
| `.fastest` | Paeth in every row | runs, and one Huffman code for 256 KB of rows |
| `.fast` | the best of five for each row | the same |
| `.level(1)` to `.level(9)` | the best of five for each row | DEFLATE with a search for matches, longer at each level |
<!-- src: PNGEncoder.swift, Compression; BandWork.swift -->

The next three sections explain them in the order in which a row goes through them: the filter, the fast compression,
the thorough one.

### 8.2 Choosing a filter, sixteen bytes at once

Which filter makes a row smallest after compression? To know, you would have to compress the row five times, and even
that isn't exact, since each row's result changes what the next can copy. Encoders use a guess that the [PNG
specification recommends](https://www.w3.org/TR/png-3/#12Filter-selection): **the filter whose differences are smallest
in sum**. Small numbers are common ones, and those get short codes.

A difference counts as its distance from zero, and 255 is −1, so it counts as 1. Here are five pixels of the photo in
§2.2, from the second row, with the row above it. Each step of the figure tries a filter, and its sum is at the end of
the row:

<!-- viz: png-choose -->
```text
                     lane 0   1    2    3    4     sum
 the row               166  168  172  178  181
 left                  160  166  168  172  178
 above                 162  163  172  174  178
 above and left        158  162  163  172  174

 None leaves            90   88   84   78   75     415
 Sub leaves              6    2    4    6    3      21
 Up leaves               4    5    0    4    3      16
 Average leaves          5    4    2    5    3      19
 Paeth leaves            4    2    0    4    3      13     the smallest: Paeth
```
<!-- /viz -->
<!-- src: the photo's patch of §2.2 (kodim23, y 200, x 300–304); the rule: RowFilters.swift, best; https://www.w3.org/TR/png-3/#12Filter-selection -->

In the encoder there are 16 lanes, and all five filters go through the row together: one pass loads the row, its left
neighbors, and the two above, and adds to five sums. Two details keep that in 8 and 16 bits. The distance of a byte from
zero is the smaller of the byte and its negative, without a sign or a branch. And each sum's 16-bit lanes take two bytes
of at most 128 in a step, so they can't overflow in 128 steps, and are added up before.

```swift
let rest = (row.vector &- predicted.vector) & mask
return ByteLanes(rest).least(ByteLanes(SIMD16<UInt8>.zero &- rest))      // −1 is 255, and its negative 1
```
<!-- src: RowFilters.swift, Sums.add, best -->

`.fastest` skips even that and takes Paeth for every row. Of the five it makes the smallest files when all rows have the
same one: 17.15% of the pixels' size over 26 images, against 18.15% for Up and 19.8% for Sub.
<!-- src: BytesImage/RESULTS.md "Encoding": "The filter for .fastest" (sizes; they don't depend on the machine) -->

### 8.3 The fastest setting: runs, and sixteen codes at once

An ordinary compressor looks each position of its input up in a table of earlier ones, to find a match. That is a load
from a large table and a branch that is hard to predict, for nearly every byte. For filtered rows most of it is wasted.
They are small numbers with zeros where nothing changes, so what shrinks them is the Huffman code, and runs of zeros.

So the fast settings look at one distance only, the pixel before. Sixteen bytes are compared with the sixteen a pixel
earlier, in one instruction, and if the end of them agrees a run has begun. Nothing is looked up and nothing remembered.
All other bytes become literals.

That leaves one expensive thing, the literals. Writing one means to look up its code and its length, shift the code
behind the bits that are there, and add the length: a chain again, as each code's place depends on the lengths of all
before it. BytesImage writes sixteen at once, in two steps.

**Codes from registers.** A table lookup (§6.1) finds sixteen entries at once, but its table has only 16, or a few times
as many, and a byte has 256 values. So the code gets a shape that fits. The values from −16 to 15 have codes of their
own. All others share a code with the 15 values that have the same upper four bits, and the lower four bits follow it as
they are. Values far from zero are rare after filtering, so little is lost, and the lookups need a handful of tables of
16 entries, which stay in registers. DEFLATE allows such codes: in it, neighbors of the same length have consecutive
codes, which is what "a code, then four bits" gives.
<!-- src: RunCoder.swift, type comment; BytesImage/ARCHITECTURE.md "PNG encoder" -->

**Codes joined in pairs.** Each code is now in a lane of its own, with a gap behind it. Two neighbors become one by
moving the second to where the first ends, in all lanes at once. Then pairs are joined to fours in the same way. The
figure does it for eight bytes, with the codes of §2.4:

<!-- viz: png-join -->
```text
 bytes        0     0     1     0     255   0     0     2
 codes        0     0     10    0     110   0     0     1110
 lengths      1     1     2     1     3     1     1     4
 pairs        00          100         1100        01110
 fours        00100                   110001110
 stream       00100110001110
```
<!-- /viz -->
<!-- src: RunCoder.swift, Writer.literals: join (16 → 8 pairs, 32-bit lanes), joinWords (→ 4 fours, 64-bit lanes), then four additions to the output -->

Sixteen codes become eight pairs and then four fours, and only those four are appended to the stream one after the
other. The chain is there still, but it has four links for 16 bytes and not 16.

**The code is made from a sample.** To choose codes an encoder has to count how often each value occurs, which is
another pass over the data. Here one byte in eight is counted, and values that the sample didn't have get a long code in
case they come up.

**A branch that helps.** While a run goes on, the next 16 bytes' address depends on how long the run was so far, which
would wait for the comparison. It is written as a branch instead, "all sixteen were equal", so that the CPU guesses it
and loads on. Over all images that takes a byte from 2.23 cycles to 1.38 on an M1 Max.
<!-- src: RunCoder.swift, compress (1 KB of 8), parse; M1 Max only: BytesImage/RESULTS.md "Encoding": 2.23 → 1.38 -->

On an M3 Ultra `.fastest` writes 3.0 GB of pixels a second with one thread, 1.34 cycles for each byte, into files of
17.1% of the pixels' size. `.fast`, which chooses filters by §8.2, writes 2.2 GB a second into 16.8%.
<!-- src: ImageComparison/RESULTS.md, 2026-12-31, encode: fastest 3027, 1.34, 17.13; fast 2243, 16.80 -->

### 8.4 Levels 1 to 9: how long to look

The levels use BytesCompression's DEFLATE encoder, which does look for matches. It keeps the last 32 KB in **hash
chains**: the next few bytes are hashed, and each entry of the table leads to the last place with that hash, from there
to the one before it, and so on. Following a chain further may find a longer match, and every step costs a load. What
changes from level to level is how far it goes, and how soon it is content:

- **Level 1** looks at two earlier places and takes the better.
- **Levels 2 to 4** follow chains, and take the longest match they find at once.
- **Levels 5 to 7** are **lazy**: before taking a match they look whether a longer one begins a byte later. If `abc` and
  `bcde` came before, `abcde` is a match of 3 and two literals when the first match is taken, and a literal and a match
  of 4 when it isn't.
- **Levels 8 and 9** look two bytes ahead, and follow chains further.
<!-- src: BytesCompression/Sources/BytesCompression/DeflateEncoder.swift, type comment (libdeflate's levels) -->

What that is worth, over the same 26 images on one thread of an M3 Ultra:

| | Size, % of the pixels | MB a second |
|---|--:|--:|
| `.fastest` | 17.13 | 3,027 |
| `.fast` | 16.80 | 2,243 |
| Level 1 | 15.84 | 545 |
| Level 4 | 15.57 | 303 |
| Level 6 | 15.11 | 241 |
| Level 8 | 14.70 | 112 |
| Level 9 | 14.70 | 84 |
<!-- src: ImageComparison/RESULTS.md, 2026-12-31, encode, one thread -->

From the first row to the last a file gets 14% smaller and takes 36 times as long. Most images are written once and read
many times, so that can be worth it. A screenshot that is sent once is better off at the top.
<!-- src: 17.13 → 14.70: −14.2%; 3027 / 84 = 36.0 -->

**Leaving out what isn't used.** Sometimes a smaller file costs no time at all. An image may have an alpha that is
opaque everywhere, colors that are all grays, 16 bits whose lower half repeats the upper, or no more than 256 colors.
`reductions: .all` has the encoder look for these first, in one more pass, and write the smaller type: a palette's index
is one byte where a pixel had four. At level 6 files go from 15.11 to 14.44%, in less time (275 MB a second instead of
241), as there is less to compress. Drawings gain most, from 3.0 to 2.3%. The pixels stay the same. The file's type
doesn't, which may matter to whoever reads it, so it is done only when asked for.
<!-- src: PNGEncoder.swift, Reductions; Reductions.swift; ImageComparison/RESULTS.md, 2026-12-31: "BytesImage 6, reduced" 14.44, 275; 6: 15.11, 241; drawings 2.3 and 3.0 -->

### 8.5 Several threads, one file

§7 was difficult because somebody else had decided where the stream can be cut. Here we decide. Rows are divided into
**bands** of about 256 KB, and a thread makes one band by itself: it reads the pixels, filters, compresses, and computes
the checksums. An RGB image of 1200 × 1200 pixels has 3,601 bytes in a filtered row, so a band is 72 rows, and there are 17.
<!-- src: PNGEncoder.rowsPerBand: 262,144 / 3,601 = 72; (1,200 − 1) / 72 + 1 = 17 -->

Three things make the bands one file:

- **Each is an `IDAT` chunk.** A chunk may end anywhere (§2.5), and a band is made to end at a whole byte: an empty
  block of DEFLATE's stored kind, 4 bytes and a few bits, fills up the last one. So a finished band is appended as it
  is.
- **Matches reach across.** A band that began with no history would lose everything that the rows before it have in
  common with it. So its thread filters the 32 KB before the band once more, and the compressor may copy from them. That
  is a little work done twice, and no thread waits for another's result.
- **The checksum of the whole** is combined from those of the bands. Adler-32 is made of sums, so the sum of two parts
  can be computed from theirs and their lengths.

Whichever thread finishes the band that is next in the file writes it out, and those after it that are ready. A thread
waits only if all buffers hold bands whose turn hasn't come.
<!-- src: BytesImage/ARCHITECTURE.md "PNG encoder", 1, 4; BandWork.swift; DeflatePieces.swift -->

**The file is the same, byte for byte, with any number of threads.** Where bands begin depends on `bandByteCount` and
nothing else. That is why it isn't made smaller on machines with more cores, though it would help there: the same image
would give another file on another Mac, and whoever caches or compares files by their contents would see two images.

An image takes, in milliseconds on an M3 Ultra:

| Threads | 1200 × 1200, level 1 | Level 6 | 1313 × 6097, level 1 | Level 6 |
|--:|--:|--:|--:|--:|
| 8 | 2.98 | 10.63 | 8.28 | 21.32 |
| 12 | 2.18 | 7.55 | 5.77 | 14.73 |
| 16 | 1.87 | 6.74 | 4.57 | 11.79 |
| 24 | **1.44** | **4.08** | **3.33** | **8.59** |
<!-- src: BytesImage/RESULTS.md "Threads on 32 cores (2026-12-30)", encoding -->

It goes on getting faster up to 24 threads, one for every performance core, where decoding gains little beyond 8 to 12
(§7.5). Nothing here has to be guessed, and no step is for one thread alone.

### 8.6 Against other encoders

A fast encoder with large files and a slow one with small files can't be compared by speed. So look for this: for an
encoder of somebody else's, is there a setting of ours with files at most as large that takes less time? The list goes
from small files to large ones:

<!-- viz: png-encoders -->
| One thread of an M3 Ultra | Size, % of the pixels | MB a second |
|---|--:|--:|
| **BytesImage, level 8** | 14.70 | 112 |
| zune-png, high | 14.72 | 65 |
| `png`, high | 14.77 | 38 |
| `png`, balanced | 14.83 | 91 |
| **BytesImage, level 7** | 14.84 | 187 |
| lodepng | 15.04 | 80 |
| **BytesImage, level 6** | 15.11 | 241 |
| zune-png, balanced | 15.14 | 189 |
| mtpng | 15.19 | 64 |
| libpng, level 6 | 15.21 | 56 |
| **BytesImage, level 1** | 15.84 | 545 |
| **BytesImage, `.fast`** | 16.80 | 2,243 |
| mtpng, fast | 16.81 | 257 |
| ImageIO | 16.83 | 246 |
| libpng, level 1 | 16.84 | 160 |
| **BytesImage, `.fastest`** | 17.13 | 3,027 |
| zune-png, fastest | 17.34 | 725 |
| `png`, fast | 17.89 | 1,323 |
| fpng | 19.53 | 1,350 |
| `png`, fastest | 19.83 | 2,323 |
<!-- /viz -->
<!-- src: ImageComparison/RESULTS.md, 2026-12-31, encode, one thread: two images of each of the suite's 13 kinds, 8-bit RGB or RGBA, 190 MB of pixels, each file decoded again and compared ("The fastest PNG encoder (2026-12-30)") -->

There is one for every row: over these 26 images nobody else makes files as small in less time. Level 6 is 4.3 times as
fast as libpng's with files of nearly the same size. Single kinds of image can differ. On drawings, with large areas of
one color, `png`'s fastest setting writes 6.5 GB a second and ours 5.1, into files of 4.5 and 3.6% of the pixels. And
lodepng makes drawings smaller than our levels do, as it looks for palettes without being asked. With `reductions` ours
are smaller again, 2.3% against 2.5.
<!-- src: the same: 241 / 56 = 4.3; drawings: png fastest 4.5, 6506; BytesImage fastest 3.6, 5063; lodepng 2.5; 6 reduced 2.3 -->

With eight threads `.fastest` writes 18.1 GB a second, 6.0 times as much as with one, and level 6 writes 1.4 GB. mtpng,
the only other encoder here with threads, writes 325 MB a second at about level 6's size.
<!-- src: the same, eight threads: 18080 / 3027 = 5.97; 1417; mtpng 15.19, 325 -->

## 9. What Swift and Bytes supply

BytesImage has about 6,700 lines of Swift, comments included, and no C. This is what they stand on.
<!-- src: wc -l over BytesImage/Sources: 6,672 -->

### 9.1 Memory that is borrowed, and checked

**Spans.** The file comes in as a `RawSpan` and the image goes out through a `MutableRawSpan`. Both are an address and a
count, like the pair of arguments that a C function takes, but the compiler knows more about them. They can't outlive
the memory they point to, which it checks where they are used. While a mutable span exists, nobody else can read or
write that memory. And every access through them is checked against the count. So the borders of the module are safe
without a copy, and a caller can't pass a wrong size.

**A decoder that can't be copied.** `PNGDecoder` is a `~Copyable` struct. It owns its buffers directly: no reference
counts, no sharing by accident, and freed at a known time. A class would do the same with a retain here and a check for
exclusive access there, a value type with copy on write would check for uniqueness at every write.

**Errors as values.** `throws(BytesError)` returns the error in a register. Nothing is allocated for it, which matters
to a server that is sent broken files on purpose.

### 9.2 Vectors, and instructions that Swift has no name for

`SIMD16<UInt8>` has additions, logic, and shifts. PNG's filters need a few instructions beyond that, and Bytes has them
as methods of `ByteLanes`, a register that is meant as 16 separate bytes:

| `ByteLanes` | Instruction | For |
|---|---|---|
| `distance(to:)` | `uabd` | the distances in Paeth |
| `average(with:)` | `uhadd` | Average: the sum has nine bits, the instruction keeps them |
| `least(_:)`, `isAtMost(_:)`, `select(_:_:)` | `umin`, `cmhs`, `bsl` | Paeth's choice |
| `movedUp(by:after:)` | `ext` | the neighbors above |
| `transposingWords(_:_:_:_:)` | `zip1`, `zip2` | rows to columns |
| `lookup(in:)` | `tbl` | everything in §6, the shifts of §5.2, the codes of §8.3 |
| `pairSums(addedTo:)` | `uadalp` | the sums that choose a filter (§8.2) |

Most of them were added for this package, in Bytes and not here, because the next image format will want them. Behind
each instruction is a one-line function in a C header that names it, inlined until nothing of the call is left, and
beside it there is plain Swift that computes the same. A build with the `Portable` trait uses only that, on any CPU, and
runs the same tests.
<!-- src: Bytes/Sources/Bytes/ByteLaneArithmetic.swift, ByteLookup.swift; CBytesNEON.h; BytesImage/codegen-gates.tsv, RowFilters.best -->

### 9.3 Parts that were there

| From Bytes and BytesCompression | What it does here |
|---|---|
| `DeflateDecoder`, decoding in steps behind a history that the caller keeps | §3, §4: no buffer of its own, so no copy out of it |
| `ParallelInflater` | §7: made for this, but for any DEFLATE stream |
| `DeflatePieceEncoder` | §8.5: compresses a band, given the 32 KB before it |
| `CRC32`, `Adler32`, and `Adler32.combine` | the checksums; threads compute theirs apart and join them |
| `RawStorage` | the buffers: aligned, uninitialized, kept |
| `BytesError` | the errors, shared with every other reader |
| `SystemResources` (BytesAsync) | how many performance cores this machine has |
| `perform(on:)`, `withLentBytesAsync`, `CancellableError` (BytesAsync) | the call for tasks: a borrowed span that another thread may read until the call returns |

And from the language: `InlineArray<7, Pass>` for the seven passes, which is in the struct and not on the heap; package
traits for the portable builds; `package` access for what tests need and clients shouldn't see.

### 9.4 Where it's unsafe

The kernels, the innermost loops, work with addresses and without bounds checks. A row's end isn't at a multiple of 16
bytes, and it is much cheaper to write a few bytes too many into a gap than to stop exactly. A check on each load would
forbid that.

So there is a line. Outside of it are the public API and all of the parsing, in checked Swift, where a wrong size in a
file is an error. Inside are the files of kernels: the filters in both directions, the conversions, and the fast coder.
Between them one place, `PNGDecoder.Layout`, decides how large every buffer of the decoder is, with 64 bytes before each
row and 128 after it for the kernels' overrun, and only after the file's sizes have been checked against limits. The
encoder has the same in the job that its threads share. With strict memory safety turned on, Swift demands the word
`unsafe` in front of each expression inside, and every place has a comment that says why it's safe. That doesn't prove
anything, but it makes the list of what to doubt short, and §11 doubts it.
<!-- src: BytesImage/Package.swift (strictSettings); PNGDecoder.Layout; RowGroups.lead, slack; BandWork.Job -->

## 10. Getting the compiler to agree

The kernels of §5 exist as we meant them only if the compiler sees it the same way. What came up, with costs from an M1
Max:

- **State that a nested function captures goes to the heap.** The natural way to write the kernel keeps its registers in
  local variables, and has a local function advance them. Swift puts such variables in boxes on the heap and checks for
  exclusive access around each use. The right results come out, at half the speed. So the state is a struct that is
  passed `inout` to functions marked `@inline(always)`, and it stays in registers: 24 cycles for a column in place of 50.
- **A choice made by a constant.** `prediction` and the pixel's size are ordinary parameters. Six small functions marked
  `@inline(never)`, one for each size, call the shared body with constants, and only then does the compiler build 24
  loops, and no 25th that does everything slowly.
- **An OR that fell apart.** To give alpha its factor of 255, the obvious code ORs a constant that is zero in most
  lanes. LLVM, the compiler's back end, notices the zeros and does the remaining lanes one by one, in general registers:
  47 instructions for four pixels. An addition of the same constant does the same thing, LLVM leaves it alone, and it is
  19, in half the time.
- **Masks taken apart.** The fast coder's masks and lookups (§8.3) are constants, and where LLVM can see them it
  replaces them by dozens of moves of single bytes. They are kept in a struct that it can't see into.
- **840 bytes copied to read a few.** `RowSink`, the struct that takes rows, has a method that only looks at it. When a
  mutating method called it, the compiler copied the whole struct first, all 840 bytes, for each group of rows. Marking
  the method `mutating`, though it changes nothing, made the copy go away. It was 0.5 to 1.9% of the instructions, and
  only a comparison of machine code before and after showed it.
- **Widening through the front door.** Turning 8 lanes of 8 bits into 8 of 16 looks like
  `SIMD8<UInt16>(truncatingIfNeeded:)`. From half of a register that became moves through general registers. A table
  lookup that puts a zero after each byte is one instruction.
<!-- src: M1 Max only: BytesImage/RESULTS.md "Rows in groups" (50 → 24.2), "Other steps" (918,500 → 454,900 cycles); LESSONS "PNG in groups of rows"; RowSink.swift, unfilter's comment; RunCoder.swift, Registers' comment -->

None of these is visible in the source, and the next compiler may bring any of them back. So the compiled code is tested
like everything else. A list of rules says, for example, that the group kernels are loops on 128-bit registers that
contain `uabd`, `uhadd`, and `ext`; that no loop in them calls a function or touches a single byte; that nothing in
undoing or choosing filters allocates or counts a reference; and that premultiplying never moves a lane through a
general register. The last rule is how the OR was found: it asked for an instruction that wasn't there.
<!-- src: BytesImage/codegen-gates.tsv -->

## 11. How it is tested

- **A second decoder**, written from the specification with no regard for speed, and an encoder that writes any PNG the
  format allows. Every type and depth, at every width from 1 to 70, with filters in changing order, and into every
  output format, must agree with it, and the bytes between and around the rows must be untouched.
- **PngSuite**, the test images that all PNG decoders are measured by, against libpng's pixels.
- **Every image of the benchmark suite**, 2,848 files, against libpng's pixels, in both forms, with 1, 2, 4, and 8
  threads.
- **Paeth's prediction** against its definition, for all 2²⁴ inputs.
- **Files that end early**, cut at every byte. What is right then isn't what the decoder says it has, but what a
  separate program computes: exactly the rows whose bytes the cut stream still contains. This found that up to 192 KB of
  good rows were thrown away when the next chunk was damaged.
- **Files with any byte changed**: an error or an image, and nothing written outside of it.
- **Memory that can't be touched** right before and after the file and the image, so that reading or writing one byte
  too far ends the test. A reviewer's program ran 5.7 million damaged files with Address Sanitizer watching, a
  compiler's option that reports accesses outside of allocated memory.
- **Threads against one thread.** The same streams, with pieces made as small as possible so that every case comes up:
  buffers that are full, guesses that are wrong, blocks of all kinds. And damaged ones, for which the result must be the
  same error with the same rows. All of it also under Thread Sanitizer, which reports unsynchronized accesses.
- **Written images read again**: 91,000 of every layout, setting, and width up to 34, with and without reductions, give
  the same pixels. The files of any number of threads are compared byte for byte.
- **Allocations** are counted for each image after the first, on one thread. The limit is 0, for decoding and for
  encoding.
<!-- src: BytesImage/Tests: PNGTests, PngSuiteTests, DamageTests, ParallelTests; BytesCompression/Tests: ParallelInflaterTests; BytesImage/ARCHITECTURE.md (5.7 million; "Tests compare the bytes"); BytesImage/RESULTS.md "Encoding" (91,000; no row allocates on one thread); LESSONS "Damaged input" -->

**A test that proves nothing.** All tests of the threads would pass for an engine in which only one thread ever does
anything, because the results are the same. And for a while they did. So one test holds the first piece back until
another thread has finished one without its history, and counts the pieces that were mended. Broken on purpose, so that
nothing is decoded ahead, the engine fails it.

**An equal number is a finding too.** A benchmark for images with a transparent color cost exactly what one without it
did. The image didn't contain that color.
<!-- src: LESSONS "PNG in groups of rows"; ParallelInflaterTests.decodesAhead -->

## 12. Measurements

All decoders decode the same image from memory to memory, over and over for 8 ms, taking turns, and the fastest time
counts. 104 images are from QOI's suite, eight of each of its 13 kinds. 15 more, made from its photos, have what it
lacks: 16 bits, interlacing, gray, palettes. The pixels are compared with libpng's, bit by bit. C and Rust are compiled
for this CPU. libpng and libspng use macOS's zlib. The machine is an M3 Ultra.
<!-- src: ImageComparison/README.md, compare; ImageComparison/RESULTS.md, 2026-12-31 -->

### 12.1 One thread

Millions of pixels a second, to 8-bit RGBA. The second column is the one to compare the first with:

<!-- viz: png-decoders -->
| | BytesImage | zune-png (Rust) | `png` (Rust) | libspng (C) | libpng (C) | Wuffs (C) | lodepng (C) | stb_image (C) | ImageIO |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Photos: Kodak | 277 | 177 | 118 | 114 | 110 | 124 | 81 | 78 | 84 |
| Photos: Tecnick | 303 | 224 | 154 | 133 | 129 | 114 | 74 | 64 | 99 |
| Photos: Wikipedia | 295 | 198 | 134 | 133 | 128 | 127 | 80 | 69 | 95 |
| Cut-out photos | 774 | 432 | 312 | 233 | 245 | 238 | 149 | 183 | 88 |
| Textures: photos | 256 | 162 | 114 | 115 | 111 | 103 | 78 | 69 | 83 |
| Textures: `pk` | 564 | 461 | 467 | 168 | 148 | 345 | 240 | 255 | 93 |
| Textures: `pk01` | 510 | 363 | 281 | 135 | 143 | 182 | 112 | 138 | 61 |
| Textures: `pk02` | 283 | 183 | 153 | 118 | 118 | 104 | 75 | 68 | 52 |
| Textures: plants | 395 | 267 | 214 | 165 | 171 | 142 | 100 | 111 | 73 |
| Game screenshots | 655 | 382 | 187 | 204 | 201 | 208 | 123 | 149 | 108 |
| Web screenshots | 950 | 813 | 639 | 592 | 568 | 391 | 261 | 288 | 223 |
| Icons, 512 × 512 | 1,423 | 801 | 420 | 288 | 308 | 376 | 180 | 324 | 120 |
| Icons, 64 × 64 | 391 | 251 | 232 | 107 | 105 | 203 | 110 | 150 | 30 |
| Gray | 670 | 282 | 255 | 120 | 161 | 201 | 192 | 164 | 163 |
| Palette | 914 | 671 | 578 | 359 | 280 | 460 | 310 | 295 | 229 |
| Interlaced | 253 | 186 | 97 | 86 | 59 | 94 | 71 | 54 | 50 |
| RGB, 16 bits | 107 | 89 | 81 | 48 | 50 | 42 | 39 | 32 | 45 |
| RGBA, 16 bits | 95 | 76 | 68 | 35 | 43 | 30 | 28 | 22 | 32 |
| **The whole suite** | 540 | 382 | 272 | 245 | 241 | 210 | 140 | 140 | 128 |
| Geometric mean of its kinds | 470 | 313 | 227 | 168 | 167 | 183 | 116 | 128 | 84 |
| Cycles a pixel, the whole suite | 7.5 | 10.6 | 14.9 | 16.4 | 16.8 | 19.2 | 28.7 | 29.4 | 36.0 |
| Instructions a pixel, the whole suite | 18.5 | 29.8 | 49.2 | 39.4 | 39.1 | 40.9 | 80.5 | 72.3 | 96.5 |
<!-- /viz -->
<!-- src: ImageComparison/RESULTS.md, "Everything on the M3 Ultra (2026-12-31)", rgba; `png` as released -->

BytesImage is first in each of the 18 kinds, 1.41 times as fast as the next over the suite, with one thread and all
checksums on. The lead is largest where the filters are the hard ones and there is little to decompress, and smallest,
1.17 to 1.25 times, for web screenshots, 16-bit colors, and one kind of texture (`pk`), where nearly all the time is
decompression. ImageIO does more than decode: it makes an image object, new memory, and a copy each time, and converts
colors. For icons that is most of what it does.
<!-- src: 540/382; web 950/813 = 1.17, pk 564/467 = 1.21, rgb16 107/89 = 1.20, rgba16 95/76 = 1.25; gray 2.38, pngimg 1.79, icon_512 1.78, screenshot_game 1.71 -->

In the form the file has the order is the same: 544 million pixels a second against 400 for zune-png and 250 for libpng.
<!-- src: ImageComparison/RESULTS.md, 2026-12-31, native, "all of the suite" -->

### 12.2 Several threads

The same images and units, with several threads for each image:

<!-- viz: png-lanes -->
| | 1 thread | 2 | 4 | 8 | The next fastest decoder |
|---|--:|--:|--:|--:|--:|
| Photos: Kodak | 277 | 382 | 542 | 574 | 177 |
| Photos: Tecnick | 303 | 490 | 800 | 1,199 | 224 |
| Photos: Wikipedia | 295 | 385 | 601 | 749 | 198 |
| Cut-out photos | 774 | 983 | 1,441 | 1,547 | 432 |
| Textures: photos | 256 | 375 | 631 | 870 | 162 |
| Textures: `pk` | 564 | 564 | 564 | 564 | 467 |
| Textures: `pk01` | 510 | 554 | 584 | 613 | 363 |
| Textures: `pk02` | 283 | 364 | 548 | 620 | 183 |
| Textures: plants | 395 | 534 | 879 | 1,040 | 267 |
| Game screenshots | 655 | 817 | 1,040 | 1,062 | 382 |
| Web screenshots | 950 | 1,344 | 2,158 | 2,586 | 813 |
| Icons, 512 × 512 | 1,423 | 1,416 | 1,423 | 1,428 | 801 |
| Icons, 64 × 64 | 391 | 389 | 390 | 389 | 251 |
| **The whole suite** | 540 | 755 | 1,177 | 1,435 | 382 |
| Geometric mean of its kinds | 470 | 587 | 790 | 895 | 313 |
<!-- /viz -->
<!-- src: ImageComparison/RESULTS.md, 2026-12-31, rgba; the next fastest of all one-threaded decoders is zune-png but for textures_pk (png, 467) -->

Images whose files are under 192 KB are decoded on one thread, whatever `lanes` says: icons, most of `pk`, some game
screenshots. The gain follows what there is to decompress (§7.5). Of the others only zenpng, a Rust decoder that isn't
in these tables, offers threads, and for these images they change little.
<!-- src: the same, native: zenpng 336, with threads 331 -->

### 12.3 Whole programs

One photo of 1200 × 1200 pixels, from the file to a file of its pixels, the program's start included, the best of ten:

| On an M3 Ultra | Time | Instructions | Memory at most |
|---|--:|--:|--:|
| BytesImage | 15 ms | 94 M | 9.2 MiB |
| ImageMagick | 29 ms | 321 M | 23.5 MiB |
| `sips` (macOS) | 31 ms | 305 M | 9.7 MiB |
| vips | 74 ms | 964 M | 16.4 MiB |
| FFmpeg | 85 ms | 1,090 M | 21.0 MiB |
<!-- src: ImageComparison/RESULTS.md, 2026-12-31, "programs" -->

BytesImage takes half the time of ImageMagick and `sips`, with under a third of their instructions. Starting a program
and writing 4 MB are in all of these numbers, so they say less about the decoders alone than §12.1 does.
<!-- src: 15 of 29 and 31 ms; 94 of 321 and 305 M; 1200 × 1200 × 3 = 4.3 MB -->

## 13. Limits and open ends

- **Decompression is what is left.** On photos it is 87% of the cycles (§1.3). Undoing the filters faster wouldn't show
  any more.
- **Rows go through the decoder's memory** on their way to the caller's, which costs about 4% (on an M1 Max), because
  the kernels write a little beyond each row.
- **Threads help from 192 KB of file on.** Below that there are too few blocks. The rows of an image are finished by one
  thread at a time, which limits what many cores can do.
- **With several threads, a cancelled decode has no rows that count**, and one that fails starts over on one thread.
- **Palettes of 1, 2, and 4 bits** could be looked up 16 pixels at a time. They go 8 at a time now.
- **Color profiles made of tables**, as printers and scanners have them, go no faster than in lcms2. vImage converts 140
  to 220 million pixels a second of those and BytesImage 23 to 37, on an M1 Max, though vImage's colors are 2 to 25
  steps off.
- **Animated PNGs** decode to the image that viewers without animation show.
- **The encoder writes no interlaced or animated files**, and no metadata but the color space.
- **No other format yet.**
- **The kernels are made for 16-byte registers.** Other CPUs run the portable code, which is right but not fast, and we
  have no numbers for them.
<!-- src: BytesImage/RESULTS.md "Not done" (both), ParallelData.swift leastParallelByteCount 192 KB of file; "1.07 below 220 KB"; M1 Max only: 4%; table profiles: ImageComparison/RESULTS.md "Colors of another space (2026-12-29)": BytesImage 23 to 37, vImage 140 to 220 -->

## Glossary

- **Adler-32**: a checksum of two running sums, over a stream's decompressed bytes.
- **alpha**: a pixel's opacity, from transparent to opaque.
- **band**: some 256 KB of rows that one thread filters and compresses, one `IDAT` chunk of the file.
- **block**: a part of a DEFLATE stream with Huffman codes of its own, described at its start.
- **checksum**: a number computed from data, so that damage to the data shows.
- **chunk**: a part of a PNG file: a length, a name of four letters, data, and a checksum.
- **color space**: what the numbers of a pixel mean: which three colors are mixed, and how a number becomes light.
- **CRC-32**: the checksum of each chunk, a remainder of a division of polynomials.
- **DEFLATE**: PNG's compression, and that of zip and gzip: matches, then Huffman codes.
- **filtering**: replacing each byte by its difference from a prediction. PNG has five: None, Sub, Up, Average, Paeth.
- **hash chain**: a list of earlier places whose next bytes have the same hash, searched for matches.
- **Huffman code**: a code with short bit patterns for common values, none of which is the beginning of another.
- **interlaced**: stored as seven images of growing detail, so that a partial file shows all of the picture coarsely.
- **lane**: one of the equal parts of a vector register that an instruction works on separately.
- **latency**: how many cycles after an instruction begins its result can be used.
- **lazy matching**: looking whether a longer match begins at the next byte before taking one.
- **literal**: a byte that is written as itself, not copied by a match.
- **match**: an instruction to copy a number of bytes from a distance back in the output.
- **mending**: copying a piece's matches again once the 32 KB before it are known.
- **palette**: a list of up to 256 colors that pixels refer to by number.
- **premultiplied**: with colors already multiplied by alpha, ready to be laid over another image.
- **sample**: one of a pixel's numbers: gray, red, green, blue, or alpha.
- **stride**: the distance in memory from the start of a row to the start of the next.
- **table lookup (`tbl`)**: an instruction that picks 16 bytes from a table in registers by 16 indexes.
- **vector register**: a register of 16 bytes whose lanes are computed with at once.
- **wavefront**: computing in the order in which results become possible, along a slanted line through a grid.
- **window**: 128 KB of compressed data in which a thread looks for the start of a block.

## Further reading

- [PNG Specification (Third Edition)](https://www.w3.org/TR/png-3/), W3C, 2025: the format, with the filters in chapter 9.
- [RFC 1951](https://www.rfc-editor.org/rfc/rfc1951): DEFLATE. [RFC 1950](https://www.rfc-editor.org/rfc/rfc1950): the
  zlib wrapper around it.
- Alan W. Paeth, Image File Compression Made Easy, in Graphics Gems II, 1991: the predictor.
- Maël Kerbiriou and Rayan Chikhi, [Parallel decompression of gzip-compressed files and random access to DNA
  sequences](https://arxiv.org/abs/1905.07224), 2019: pugz.
- Maximilian Knespel and Holger Brunst, [Rapidgzip: Parallel Decompression and Seeking in Gzip Files Using Cache
  Prefetching](https://arxiv.org/abs/2308.08955), 2023.
- [Fast Swift for Binary Data](../Bytes/OPTIMIZATION.md): DEFLATE's decoder, checksums, spans, and the other techniques
  in detail.
- [Swift to Silicon](../Bytes/FOUNDATIONS.md): latency, caches, branches, and vectors.
