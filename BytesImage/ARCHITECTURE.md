# BytesImage: how it's built, and why

The numbers are in `RESULTS.md`.

## PNG

`PNGDecoder.decode` is a loop over groups of rows:

1. **`PNGSource.swift`** has the image's data inflated in steps, into a buffer that stays in the L2 cache and keeps the last 32 KB for matches. One `IDAT` chunk is inflated from the file in place; several are gathered 128 KB at a time, as the inflater's fast loop ends 32
   bytes before its input does. What's wrong with a chunk (`failure`) is told after the rows before it are out.
2. **`RowSink.swift`** takes rows of filtered bytes, wherever they are, and looks at the filters of the next 16 rows (8 for pixels of 6 or 8 bytes). All None: they're used where they are. Else `RowGroups.prediction` says by the measured costs whether the group's kernel is faster or the rows one by one (`Rows.swift`).
3. **`RowGroups.swift`**: a pixel of each row in a lane of its own, each row a pixel behind the one above, so that left, above, and corner are all there already; four registers a step. Paeth's prediction takes ten instructions in 8 bits. Sub, Up, and None are Paeth's with the
   other neighbours zero. Average and Paeth wait for the pixel to the left, 4 and some 12 cycles each, with most of the core idle; the rows together fill it. Cycles a pixel for RGBA, in a prototype in C on the M1 Max:

   | | 1 row | 4 | 8 | 12 | 16 |
   |---|--:|--:|--:|--:|--:|
   | Paeth | 17.6 | 4.4 | 2.3 | 1.6 | 1.3 |
   | Average | 3.7 | 1.4 | 0.8 | 0.6 | 0.6 |
   | any filter in any row, chosen by masks | | 6.3 | 3.2 | 2.2 | 1.8 |

4. **`PixelConversion.swift`**, a row at a time: a copy, a lookup of whole pixels, or a move of bytes; then transparent colors, colors of another space, alpha multiplied, bytes dropped or doubled.

With more than one lane, and 192 KB of file or more, **`ParallelData.swift`** goes first: the image's data as one piece (the file's only `IDAT`, or all copied together, checksums and all), decompressed by BytesCompression's `ParallelInflater`, whose
output goes to the same `RowSink`, by one thread at a time. If anything at all is wrong, it returns `false`, and the image is decoded again on one thread, which says what it is and leaves the rows there are. **`BytesImageAsync`** is the call for tasks: on a dispatch queue, with a `StopSignal`
that a cancelled task sets, looked at before each group of rows.

### Colors of another space

`decode(…, in:)` makes the file's colors those of another space, relative to white; without a space nothing looks at the file's color chunks, and no loop knows of any.

- **What a file's colors are** (`PNGInfo+Color.swift`): `cICP`, `iCCP`, `sRGB`, `gAMA` with `cHRM`, or sRGB. The first that can be right counts; one that can't is passed over and told. A profile (`ICCProfile.swift`) is read in place; every place in it is checked when it's parsed, so that loops needn't.
  Tables of colors count before a matrix, A2B1 before A2B0, as the ICC says for relative colorimetric.
- **A `ColorSpace` is numbers** (`ColorModel`): a matrix to XYZ with D50 as white, and three curves, or a profile's tables. Curves that are tables are places in the profile's bytes. Two that come to the same numbers in 8 bits make a conversion that does nothing (`comesToTheSame`): most files that name
  their space are sRGB one way or another.
- **`ColorConversion.swift` makes tables** for a pair of spaces, a depth, and an output, once: a decoder keeps them for the next image. They take 470 KB, and 670 with a profile's tables.
- **8 bits to 8** (`ColorKernels.bytesToBytes`): a channel's sample gives what it adds to all three of the output's, curve and matrix in one, as four numbers of 32 bits. Three of them added are the pixel's light in 1/65,535ths and 8 bits more, cut to 16 bits, and a table of 65,536 has the sample. Two pixels a step; the same two
  as before aren't converted again.
- **16 bits**, HLG, and tables of colors: a line for each 16 values of a word makes light in `Float`, the matrix is three multiply-adds, and samples are bytes from the table above, words from lines for each 128th of a power of 2, or half floats of light itself. HLG needs all three channels for a display's gamma, by one more table.
- **Tables of colors** are looked up in the profile's own bytes, with the four points of a tetrahedron around each color, as lcms2 does.

Decisions:

- **Tables, not powers, and no half floats for the matrix**: powers by polynomials in `Float` go at 480 million pixels a second where tables go at 650 to 760; half floats at 1,010, but up to 9 steps off. Where bright contributions cancel, as in saturated colors, their 11 bits aren't enough, whatever comes after.
- **65,536 entries for samples, not 16,384**: the smaller table was 7% faster (693 to 650 Mpix/s) but had four times as many samples a step off, and two steps for the darkest where the target's curve is a power without a line (Adobe RGB). 255 thresholds fill either.
- **The profile counts, not ColorSync**: for the BT.709 and BT.2020 profiles that come with macOS ColorSync uses another curve than they have (up to 94 steps in 8 bits), starts some powers with a line, and is up to 24 off after Lab. lcms2 without shortcuts, skcms, and the formulas in `Double` (tests) agree with this library within a step.
- **PQ and HLG only where light fits**: 203 nits are 1 in `rgba16Float`, and brighter is more. In 8 bits a tone curve would have to be chosen, and that's the caller's.
- **Grays**: a gray profile over XYZ is a curve to light, one over Lab a curve to lightness (L*). A space of grays takes any image of grays, whatever says what they are.
- **HLG by BT.2100**, with the display's gamma of the scene's luminance. In `rgba16Float` it's the display's light, as for every other space. CoreGraphics is brighter for saturated colors; it agrees for grays.

### Turned images

`decode(…, orientation:)` puts pixels where they belong while they're decoded (`Orientation.swift`, `RowSink.swift`): `Placement` has the output's step for a pixel to the right and for a row down. Mirrored rows are written backwards. For quarter turns 32 rows are
collected and written as columns, 4 × 4 pixels at a time, as each pixel alone would touch another cache line. An interlaced image's passes go straight to their places. `eXIf` is only read when asked: the specification leaves it to the reader.

### `ParallelInflater` (BytesCompression)

Any raw DEFLATE stream on several threads.

- **Windows** of 128 KB of input, less if that makes more than 1 MB, or if there are fewer than six (48 KB at least). `BlockSearch` finds the first place in each that looks like a dynamic block, at any bit.
- **Decoding without the 32 KB before**: the usual loops, compiled a second time with one more store for each match (`MatchNotes`). Mending puts the true 32 KB there and copies all matches again, in order, with exact ends.
- **The chain** starts with the first block and goes on where a piece ends exactly at the next one's start. Only what's on it is believed. A piece that comes to a window whose start nobody knows says that it's there; whoever searches it stops (`isPlaced`, asked before every candidate: a file can have many that take long to refuse).
- **`lanes + 2` buffers** of 2 MB of output and 2 MB of notes, of which only what's written takes memory. A piece that fills its buffer waits until it's the chain's first and goes on with its history known, as one thread would. So a stream that can't be cut costs about what it costs on one.
- **One lock, four jobs** (mend, give out, go on, begin), the first there is for whoever is free. A thread waits only while others work, so any number of threads will do, one included. Whoever takes a job wakes one other if there's one more; nobody wakes all but at the end.
- **Why a search asks before each candidate whether the place is taken**: a file could make threads 50 to 280 times slower than one, with stored blocks full of dynamic headers that are refused only at their last table. The budget of candidates is in proportion to the window. 64 MB of that now: 3.0 ms with one lane, 3.6 with two, 4.1 with
  four, 7 to 9 with eight. (With more to do than cores it can still be tens of times slower.)
- **Not taken**: 16-bit output with marks for what's unknown (pugz, rapidgzip): a second decoder and twice the memory traffic. Unfiltering on another thread alone wins 20% at most.
- It says `nil` for whatever is wrong, never what. `DeflateDecoder` does that.

(For readers who want it explained from the start, with figures: `WRITEUP.md`.)

Decisions:

- **Rows go through the decoder's memory**, not straight to the caller's: kernels write up to 64 bytes before and 128 after a row (`lead`, `slack`), and the filtered bytes have to stay as they are, since later matches refer to them.
- **A kernel's state is in locals** passed to `@inline` functions. Captured by a nested function it goes to the heap, with a check for exclusive access at each use: twice the time. A gate forbids it (`codegen-gates.tsv`).
- **One call decodes an image**, where the codecs work in steps: the output is the caller's whole image, and files are at hand whole.
- **As libpng where files are wrong but clear**: a second `tRNS`, a palette that isn't needed, damaged chunks that the pixels don't need are ignored and named in `warnings`. A missing `IEND`, and bytes after it, aren't looked for.
- **Hostile sizes**: limits on pixels and on a row, checked first; and nothing is allocated if the file, at DEFLATE's best (1,032 to 1), can't have a single row.
- **Unsafe code** is in the kernels, the conversion, and the source, all behind `PNGDecoder`, whose `Layout` has the room they need. The tests put files and output against pages that can't be touched, and the independent review ran 5.7 million damaged files under the address sanitizer.

## PNG encoder

`PNGEncoder.encode` checks sizes, looks for what the image doesn't use (`Reductions.swift`, if asked), makes the chunks before the data, and has `BandWork` do the rest:

1. **Bands**: rows of about 256 KB are an `IDAT` chunk each. A lane reads, filters, compresses, and checksums one by itself, into one of `lanes + max(2, lanes / 2)` slots. Whoever finishes the next band in order gives it out, and those after it that are ready. A lane waits only if all slots
   are full, and then the band they wait for is being made by one that runs: any number of threads will do. The Adler-32 of the whole is combined from the bands', and put behind the last one's data.
2. **`RowReader.swift`**: the caller's row to the file's bytes: copied, moved by `tbl`, divided by alpha, or looked up in a palette. Rows are copied so that filters may read and write beyond them.
3. **`RowFilters.swift`**: every neighbour is known, so 16 bytes go at once. `best` has the sums of absolute differences of all five in one pass.
4. **DEFLATE**: for levels BytesCompression's encoder, with the 32 KB before a band filtered again as its history (`DeflatePieceEncoder`). For `.fastest` and `.fast` **`RunCoder.swift`**.

`RunCoder` finds matches at one distance, a pixel, 16 bytes at a time, and writes 16 literals at once from tables in registers. Those have 16 places, so the code has a shape: -16 to 15 have codes of their own, the other 224 values one for each 16, with four bits after it. In a canonical code that's
legal DEFLATE: neighbours of the same length have consecutive codes. The code is made for each band, from one byte in eight.

Decisions:

- **The file depends on the band size, never on the lanes.** Tests compare the bytes.
- **Premultiplied colors are divided to the nearest value**, halves up; a color above its alpha becomes the highest, and one without alpha 0. What was lost by multiplying doesn't come back.
- **Reductions are the caller's choice**: they cost a pass, and a file's type may matter to its reader. None to gray with a space that needs an ICC profile, which would be one for colors, and no palette for what was given as grays, which
  couldn't be read as grays any more.
- **Grays below 8 bits only for DEFLATE's levels**: `RunCoder` finds runs of whole pixels, and there black and white in 1 bit came out half as large again as in 8 (3 × 3 blocks of a random pattern; 79 KB against 50). The levels go from 31 KB to 19.
- **Colors chosen to collide** get no palette: one more than 32 places from where it's looked for first ends the search for one. The hash has no secret, and following 256 such colors took 190 ns a pixel.
- **Cancelling** is looked at every 16 rows, from each band's first, and once before a band is compressed, which isn't interrupted: some 15 ms for 256 KB at level 9.
- **A color space is written as shortly as it can be said** (`PNGColorChunk`): `sRGB`, `cICP`, else a profile. Nothing is said unless asked.
- **One matching distance, not the row above too**: Paeth's and Up's filters leave zeros there already.
- **Constants in `RunCoder.Registers`**: LLVM makes dozens of moves of single bytes of the masks and lookups if it can see them. A gate forbids those.
- **Unsafe code** is in the reader, filters, coder, and `BandWork`, whose `Job` has the room each needs; tests put pixels against pages that can't be read.
