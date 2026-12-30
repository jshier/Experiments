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
- A hostile stream (64 MB, in stored blocks full of block headers that are nearly right) takes 3.0 ms on one, 3.6, 4.1, and 7 to 9; before the search was told when nobody waits for it, 873 ms.
- Cancelled, a decode is back within 0.4 ms.
- All 2,863 images give libpng's pixels with 1, 2, 4, and 8 threads.

### Not done

- The rows of a group are made in the decoder's memory and copied to the caller's (about 4%): the kernels write a little beyond each row.
- Palettes below 8 bits could be looked up 16 pixels at a time.
- Animated PNGs: the image that viewers without animation show is decoded.
