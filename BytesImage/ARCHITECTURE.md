# BytesImage: how it's built, and why

The numbers are in `RESULTS.md`; the plan with its review in `../Writeups/BytesImage-PNG-Plan-2026-12-29.md`.

## PNG

`PNGDecoder.decode` is a loop over groups of rows:

1. **`PNGSource.swift`** has the image's data inflated in steps, into a buffer that stays in the L2 cache and keeps the last 32 KB for matches. One `IDAT` chunk is inflated from the file in place; several are gathered 128 KB at a time, as the inflater's fast loop ends 32
   bytes before its input does. What's wrong with a chunk (`failure`) is told after the rows before it are out.
2. **`RowSink.swift`** takes rows of filtered bytes, wherever they are, and looks at the filters of the next 16 rows (8 for pixels of 6 or 8 bytes). All None: they're used where they are. Else `RowGroups.prediction` says by the measured costs whether the group's kernel is faster or the rows one by one (`Rows.swift`).
3. **`RowGroups.swift`**: a pixel of each row in a lane of its own, each row a pixel behind the one above, so that left, above, and corner are all there already; four registers a step. Paeth's prediction takes ten instructions in 8 bits. Sub, Up, and None are Paeth's with the
   other neighbours zero.
4. **`PixelConversion.swift`**, a row at a time: a copy, a lookup of whole pixels, or a move of bytes; then transparent colors, alpha multiplied, bytes dropped or doubled.

With more than one lane, and 192 KB of file or more, **`ParallelData.swift`** goes first: the image's data as one piece (the file's only `IDAT`, or all copied together, checksums and all), decompressed by BytesCompression's `ParallelInflater`, whose
output goes to the same `RowSink`, by one thread at a time. If anything at all is wrong, it returns `false`, and the image is decoded again on one thread, which says what it is and leaves the rows there are. **`BytesImageAsync`** is the call for tasks: on a dispatch queue, with a `StopSignal`
that a cancelled task sets, looked at before each group of rows.

### `ParallelInflater` (BytesCompression)

Any raw DEFLATE stream on several threads; the plan with its review is `../Writeups/BytesImage-Parallel-Plan-2026-12-29.md`.

- **Windows** of 128 KB of input, less if that makes more than 1 MB, or if there are fewer than six (48 KB at least). `BlockSearch` finds the first place in each that looks like a dynamic block, at any bit.
- **Decoding without the 32 KB before**: the usual loops, compiled a second time with one more store for each match (`MatchNotes`). Mending puts the true 32 KB there and copies all matches again, in order, with exact ends.
- **The chain** starts with the first block and goes on where a piece ends exactly at the next one's start. Only what's on it is believed. A piece that comes to a window whose start nobody knows says that it's there; whoever searches it stops (`isPlaced`, asked before every candidate: a file can have many that take long to refuse).
- **`lanes + 2` buffers** of 2 MB of output and 2 MB of notes, of which only what's written takes memory. A piece that fills its buffer waits until it's the chain's first and goes on with its history known, as one thread would. So a stream that can't be cut costs about what it costs on one.
- **One lock, four jobs** (mend, give out, go on, begin), the first there is for whoever is free. A thread waits only while others work, so any number of threads will do, one included. Whoever takes a job wakes one other if there's one more; nobody wakes all but at the end.
- It says `nil` for whatever is wrong, never what. `DeflateDecoder` does that.

(For readers who want it explained from the start, with figures: `WRITEUP.md`.)

Decisions:

- **Rows go through the decoder's memory**, not straight to the caller's: kernels write up to 64 bytes before and 128 after a row (`lead`, `slack`), and the filtered bytes have to stay as they are, since later matches refer to them.
- **A kernel's state is in locals** passed to `@inline` functions. Captured by a nested function it goes to the heap, with a check for exclusive access at each use: twice the time. A gate forbids it (`codegen-gates.tsv`).
- **One call decodes an image**, where the codecs work in steps: the output is the caller's whole image, and files are at hand whole.
- **As libpng where files are wrong but clear**: a second `tRNS`, a palette that isn't needed, damaged chunks that the pixels don't need are ignored and named in `warnings`. A missing `IEND`, and bytes after it, aren't looked for.
- **Hostile sizes**: limits on pixels and on a row, checked first; and nothing is allocated if the file, at DEFLATE's best (1,032 to 1), can't have a single row.
- **Unsafe code** is in the kernels, the conversion, and the source, all behind `PNGDecoder`, whose `Layout` has the room they need. The tests put files and output against pages that can't be touched, and the independent review ran 5.7 million damaged files under the address sanitizer.
