# ImageComparison

BytesImage's decoders against others', on the same images, in one harness. PNG so far. The numbers, and what they mean, are in [RESULTS.md](RESULTS.md).

```sh
../Tools/test-data fetch image-suite image-decoders    # once: 1.1 GB of images, and the C decoders' sources
./compare                                              # both forms, whole programs, colors, and encoders: about eight minutes once it's built (the encoders five of them)
./compare --no-build rgba                              # one form
./compare --no-build color                             # colors of one space made another's
./compare --time 0 --all native rgba                   # every image of the suite once, for the checksums
```

`compare` needs `cargo`, and Homebrew's `libpng`, `libspng`, `little-cms2`, `imagemagick`, `vips`, and `ffmpeg` (all in the Brewfile).

## Who

| | What | Notes |
|---|---|---|
| BytesImage | this repository's | with and without checksums; and with 2, 4, and 8 threads for an image |
| ImageIO, ImageIO+vImage | Apple's: `CGImageSource`, its bytes as they come, or made 8-bit RGBA by vImage | makes new memory for each image; converts colors |
| libpng, libspng | brew's, C | on macOS' own zlib; libpng also is what every image's pixels are compared with |
| Wuffs, lodepng, stb_image | one-file C decoders, compiled here with `-O3 -mcpu=native` | lodepng and stb_image make new memory; stb_image checks no checksums |
| `png`, `zune-png`, `zenpng` | Rust's, compiled with `target-cpu=native`; `png` as released and as of its main branch | `zune-png` with its fast options, which check no checksums; `png` checks the CRCs but not Adler-32 (its default); zenpng is AGPL: measured only, on one thread and on several |
| skcms, lcms2, ColorSync, vImage | `color` only: Chrome's converter (fetched once, by its revision), brew's, and Apple's two | told in steps of 8 bits from lcms2 in doubles |
| `vips`, `ffmpeg`, `magick`, `sips` | whole programs | decoding one photo to a file |

## What's measured

- Eight images of each of the suite's 13 kinds (QOI's benchmark: photos, icons, screenshots, textures), and three each of five kinds that it lacks, made by ImageMagick from its photos: 16 bits with and without alpha,
  interlaced, gray, palette.
- Each decoder decodes an image from memory into memory once untimed, then over and over for 8 ms and at least five times; its best time counts, and encoders' does the same way. Decoders that can write to the caller's memory get
  the same memory each time. The programs take turns, 30 images at a time (4 for the encoders), another one first each time.
- `native` is what the file has: its channels and depth, palettes' indexes (some look them up all the same). `rgba` is 8 bits of red, green, blue, and alpha, not multiplied.
- A decoder whose RGBA isn't libpng's, bit for bit, fails the run; ImageIO's are only told.
