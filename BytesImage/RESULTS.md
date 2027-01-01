# BytesImage: results

Against other decoders: `../ImageComparison/RESULTS.md`. Rows here: `swift package --disable-sandbox benchmark` in `Benchmarks`; gates: `Tools/check BytesImage`.

## PNG (2026-12-29)

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4.

### What a row costs

Cycles a pixel for images of 512 × 512 of noise in a file that doesn't compress it: filters, the copy to the caller, and both checksums (baseline `second`). No row allocates.

| Filter | 1 byte | 3 bytes | 4 bytes | 8 bytes |
|---|---:|---:|---:|---:|
| None | 0.26 | 0.70 | 0.92 | 1.87 |
| Sub | 0.44 | 1.13 | 1.34 | 2.55 |
| Up | 0.33 | 0.87 | 1.16 | 2.37 |
| Average | 1.00 | 1.42 | 1.51 | 2.82 |
| Paeth | 1.79 | 2.20 | 2.29 | 4.20 |
| Paeth and Up, 2 to 1 | 2.16 | 2.57 | 2.62 | 4.71 |
| all five | 2.38 | 2.80 | 2.85 | 4.84 |

### Rows in groups

Sub, Average, and Paeth need the pixel to the left before the next can be made, so a row alone goes as fast as one pixel follows another: 13.2 cycles for Paeth, 3.8 for Average, whatever the registers' width. 16 rows at once, each a pixel
behind the one above, have no such limit (8 rows for pixels of 6 and 8 bytes). Cycles for a column of 16 pixels, 1,024 wide, 4 bytes a pixel:

| | All Paeth | All Average | Without Average | All five |
|---|---:|---:|---:|---:|
| 16 rows, one by one | 211 | 61 | – | – |
| first version: the state captured by a local function | 50 | 25 | – | 60 |
| the state in locals, passed on | 24.2 | 9.2 | 34.7 | 34.7 |
| Paeth's inputs masked, not its result chosen from | 25.0 | 9.3 | 30.7 | 34.7 |
| Paeth in ten instructions instead of twelve | 21.4 | 9.3 | 27.0 | 30.6 |

- The first version had its registers in boxes on the heap for the captured variables, and checks for exclusive access around each use.
- Whether a group is worth it follows from these costs (`RowGroups.prediction`): two rows of Average among 14 of Up are faster alone.

### Other steps

| Change | Before | After |
|---|---:|---:|
| 8-bit gray to RGBA: moved, not looked up (cycles for 512 × 512) | 230,000 | 111,500 |
| Alpha multiplied without lanes going through general registers | 918,500 | 454,900 |
| Interlaced RGB: the last pass written in place (Mpix/s) | 153 | 201 |
| DEFLATE in steps of 96 KB on photos (Mpix/s; BytesCompression's `isWorthPairs`) | 445 | 493 |

### Several threads

`PNGDecoder(lanes:)`, to RGBA, against one thread. By the files' size (`ImageComparison`'s 104 images of the suite, all their time added up; in parentheses all threads' cycles against one's):

| File | Images | 2 threads | 4 threads | 8 threads |
|---|---:|---:|---:|---:|
| under 192 KB (decoded on one) | 40 | 1.00 | 1.00 | 1.00 |
| 192 to 384 KB | 11 | 1.30 (1.30) | 1.84 (1.38) | 1.85 (1.47) |
| 384 to 768 KB | 15 | 1.38 (1.29) | 2.05 (1.33) | 2.08 (1.43) |
| 768 to 1,536 KB | 6 | 1.33 (1.34) | 1.97 (1.40) | 2.17 (1.48) |
| more | 32 | 1.46 (1.25) | 2.41 (1.29) | 3.03 (1.37) |

By kind: photos 1.3 to 1.6, 2.1 to 2.7, and 2.1 to 3.8 times; web screenshots 1.44, 2.29, 2.63. A file of 6 MB with 27 million pixels takes 26.3 ms, 18.7, 11.6, and 11.4: past four threads such images wait for the one that unfilters.

- An image allocates 6, 8, and 12 times with 2, 4, and 8 lanes (Dispatch's work), whatever its size, and makes 6, 14 to 20, and 54 to 109 system calls.
- A decoder with lanes keeps `lanes + 2` buffers of 2 MB of output and as much of notes; only what's written of them takes memory.
- Smaller buffers don't pay (2026-12-30; every fourth of the suite's files over 1.5 MB, least of 5 each, medians of 3 runs in turn; the footprint has the files and the pixels too):

  | Output of a window, of a piece, notes (KB) | 4 threads | 8 threads |
  |---|---:|---:|
  | **1024, 2048, 256** | 195.1 ms, 285 MB | 152.1 ms, 359 MB |
  | 1024, 1536, 192 | 197.3 ms, 303 MB | 155.7 ms, 324 MB |
  | 512, 1024, 128 | 200.6 ms, 303 MB | 158.0 ms, 299 MB |
  | 512, 768, 96 | 203.0 ms, 302 MB | 163.6 ms, 326 MB |
  | 256, 512, 64 | 208.8 ms, 285 MB | 166.2 ms, 306 MB |

  One thread: 493 ms, 244 MB.
- A hostile stream (64 MB, in stored blocks full of block headers that are nearly right) takes 3.0 ms on one, 3.6, 4.1, and 7 to 9; before the search was told when nobody waits for it, 873 ms.
- Cancelled, a decode is back within 0.4 ms.
- All 2,863 images give libpng's pixels with 1, 2, 4, and 8 threads.

### Not done

- The rows of a group are made in the decoder's memory and copied to the caller's (about 4%): the kernels write a little beyond each row.
- Palettes below 8 bits could be looked up 16 pixels at a time.
- Animated PNGs: the image that viewers without animation show is decoded.

## Colors and turning (2026-12-29)

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4; other work ran beside it, so there are cycles and instructions, not times. Against skcms, lcms2, ColorSync, and vImage: `../ImageComparison/RESULTS.md`, "Colors of another space".

Cycles a pixel, for noise of 512 × 512 pixels that isn't filtered or compressed (baseline `color-after`). "Without" is the same without a space, or not turned. No row allocates.

| Decoded | With | Without |
|---|---:|---:|
| RGB, Display P3 to sRGB, as RGBA | 5.45 | 0.82 |
| RGBA, as premultiplied BGRA | 6.48 | 1.77 |
| RGBA, as 16 bits | 12.19 | – |
| RGBA, as half floats of light | 4.11 | – |
| Palette of 256 | 0.88 | 0.88 |
| RGBA whose space is the target's | 0.97 | 0.95 |
| 16-bit RGBA, as RGBA | 9.89 | 1.82 |
| 16-bit RGBA, as 16 bits | 19.49 | 2.10 |
| 16-bit RGBA, as half floats of light | 7.33 | – |
| PQ in 16 bits, as half floats of light | 7.02 | – |
| HLG in 16 bits, as half floats of light | 14.25 | – |
| RGB with a profile's table of colors | 87.2 | 0.82 |
| RGBA, mirrored | 1.54 | 0.95 |
| RGBA, turned by a quarter | 1.44 | 0.95 |
| 16-bit RGBA, turned by a quarter | 3.38 | 1.91 |
| Interlaced RGBA, turned by a quarter | 11.38 | 1.32 |
| RGBA in P3, turned by a quarter, as premultiplied BGRA in sRGB | 7.03 | 1.77 |

- **What doesn't ask for colors doesn't pay for them**: against `color-before` the rows that were there need 0.2% more instructions at most, 1 to 5 a row of pixels, and copies up to 3.1% fewer. (With the kernels in `PixelConversion` by value it was 18 a row: 400 bytes copied for each. They're behind an address now.)
- **Three allocations an image** with `cICP` came from `SIMD3<Double>` made of array literals (Bradford's matrix): initializers make none.

Ways to convert 8 bits, measured alone on noise (millions of pixels a second, and the largest difference from exact colors in steps):

| | Speed | Difference |
|---|---:|---:|
| Tables of what each sample adds, 32-bit whole numbers, 16,384 entries for samples | 762 | 1 (2 for a target that is a power) |
| the same, stored byte by byte | 552 | 1 |
| the same with the usual matrix in `Float` | 436 | – |
| Powers by polynomials in `Float` | 482 | – |
| Half floats, eight lanes | 1,010 to 1,053 | 9 |
| `SIMD8<UInt16>(clamping:)` instead of two choices by mask: it isn't inlined | 375 | 1 |

What's in the library has 65,536 entries, 8 more bits for the sum, and half a step added, and is within a step for every profile of macOS and for made ones of every kind of curve and table (tests, by the formulas in `Double`; `ImageComparison`, by lcms2).

Not done: profiles with tables of colors go no faster than in lcms2 (87 to 130 cycles a pixel on noise, most of it for tables that don't fit the first cache); interlaced images that are turned are written a pixel at a time, each in another cache line.

## Encoding (2026-12-30)

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4. Other work ran on the machine meanwhile: instructions and allocations are exact, cycles within a few percent, times aren't final. Against other encoders: `../ImageComparison/RESULTS.md`.

`Encode…` rows: 512 × 512 pixels, a third of the rows flat, the others ramps with 3 bits of noise. No row allocates on one thread.

| Cycles a pixel | 1 byte | 3 bytes | 4 bytes |
|---|---:|---:|---:|
| `.fastest` | 1.9 | 5.8 | 9.2 |
| `.fast` | 2.2 | 6.1 | 8.2 |
| `.level(1)`, `.level(6)`, `.level(9)` | | | 61, 130, 145 |

BGRA costs 0.2 more than RGBA, premultiplied alpha 2.9, 16 bits a channel twice as much as 8, a color space nothing (its chunk is kept).

What the fast coder's steps came to, over 26 images of ImageComparison's suite, all bytes of pixels by all cycles (`.fastest`):

| | Size | Cycles a byte | Instructions a byte |
|---|---:|---:|---:|
| Runs never found: a mask's complement had ones between its lanes, and all round trips passed | 25.1% | 3.54 | 14.65 |
| Runs found, masks and lookups hidden from LLVM | 17.2% | 2.23 | 5.79 |
| A run's next 16 bytes don't wait for the last comparison | 17.2% | 1.38 | 5.63 |
| Eight codes written at once where they fit, four else (dropped: photos 2.30 cycles instead of 1.99) | | | |
| Bands of 256 KB instead of 512 | 17.1% | 1.38 | 6.01 |

- **The filter for `.fastest`**: Paeth 17.15% at 1.30 cycles a byte, Up 18.15% at 1.26, Average 19.70% at 1.32, Sub 19.81% at 1.30. So Paeth.
- **Bands**: 128, 256, and 512 KB make files of the same size within 0.02 points; eight threads with level 6 make 702, 669, and 590 MB/s, one thread 162, 166, and 168.
- **Undoing premultiplied alpha**: 600 instructions a pixel became 11, with one division for four. A test has all 65,536 pairs of color and alpha.
- **Threads**: 1.44 million pixels (5.8 MB) on 8 lanes take 1.1 (`.fast`) to 1.07 times one thread's cycles, and Dispatch allocates 12 times for each image.
- 91,000 images of every layout, setting, and width up to 34, with and without reductions, decode to the same pixels (`BULK_TESTS=1`, 16 s), and so does the fast set in the portable build.

### Not done

- Interlaced files, animations, gamma without a profile, density, orientation, and other metadata aren't written; palettes come from reductions, not from the caller.
- A premultiplied image of 16 bits, or of gray and alpha, is divided a sample at a time: about 120 instructions a pixel of 16-bit RGBA.
- Looking for palettes looks at one pixel after another until there are more than 256 colors.

## Threads on 32 cores (2026-12-30; Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 8)

Decoding, medians of files of each kind added up, in ms by `lanes`:

| QOI's suite | 1 | 4 | 8 | 10 | **12** | 16 |
|---|---:|---:|---:|---:|---:|---:|
| `photo_tecnick`, 10 files | 50.6 | 18.9 | 12.5 | 11.7 | **11.1** | 10.7 |
| `photo_wikipedia`, 10 | 41.4 | 18.1 | 14.0 | 13.8 | **13.7** | 13.7 |
| `textures_photo`, 7 | 26.4 | 10.9 | 8.3 | 8.2 | **8.2** | 8.2 |
| `screenshot_web`, 6 | 57.4 | 25.7 | 21.8 | 21.7 | **22.1** | 22.3 |
| `pngimg`, 10 | 51.2 | 24.2 | 22.5 | 22.3 | **22.5** | 22.7 |
| `screenshot_game`, 10 | 20.6 | 10.3 | 9.2 | 9.3 | **9.2** | 9.1 |

`PNGDecoder(resources:)` takes up to 12 lanes now, 8 before: 11% less time for one kind of photo, within 3% for the rest, for 2 to 12% more CPU time.

Encoding goes on getting faster to 24 lanes, every performance core, in ms:

| Lanes | 1200×1200, level 1 | level 6 | 1313×6097, level 1 | level 6 |
|---:|---:|---:|---:|---:|
| 8 | 2.98 | 10.63 | 8.28 | 21.32 |
| 12 | 2.18 | 7.55 | 5.77 | 14.73 |
| 16 | 1.87 | 6.74 | 4.57 | 11.79 |
| 24 | **1.44** | **4.08** | **3.33** | **8.59** |
| 24, bands of 128 KB | 1.20 | 3.90 | 3.33 | 8.04 |

The bands stay at 256 KB: a file differs by them, so they can't follow the machine, and smaller ones cost up to 20% more CPU time at the fastest setting.
