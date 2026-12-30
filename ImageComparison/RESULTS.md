# ImageComparison: PNG

## The fastest PNG decoder (2026-12-29)

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4. `./compare`, 104 of the suite's images and 15 made ones, one thread unless a name says otherwise.

- **BytesImage is the fastest in every one of the 18 kinds, in both forms, with its checksums on.** Over the suite, on one thread: 441 million pixels a second as the file has them, 1.40 times the next (zune-png); 439 as RGBA, 1.46 times. By the
  geometric mean of the kinds 1.50 and 1.54 times. Against libpng 2.3, against Apple's ImageIO 4.5 times.
- **With several threads for an image: 621, 968, and 1,142 million pixels a second with 2, 4, and 8** (RGBA, whole suite), 3.0 times one thread's for files of 1.5 MB and more. Files under 192 KB are decoded on one. Nobody else has that for files without marks: zenpng's threads change nothing in most kinds. What it costs: `../BytesImage/RESULTS.md`, "Several threads".
- Checksums (the chunks' CRC-32 and the data's Adler-32) cost 3%. Every decoder but ImageIO was given the same images and has the same RGBA pixels.
- What's left is DEFLATE: inflating the same data alone, without looking at a row, goes at about 500.
- Closest are images where nearly all the time is DEFLATE's: 16 bits (1.1 to 1.3 times), and web screenshots and one kind of photo (1.2 as the file has them), whose rows have the simplest filters or none.
- ImageIO's time is mostly not PNG's: it makes an image object, new memory, and a copy each time. Its small icons (20 million pixels a second) show that.

### native

Millions of pixels a second:

| | BytesImage, 8 threads | BytesImage, 4 threads | BytesImage, 2 threads | BytesImage, unchecked | BytesImage | zune-png | png | png (main) | zenpng, threads | zenpng | libspng | libpng | ImageIO | stb_image |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| icon_512 | 939 | 937 | 933 | 976 | 921 | 542 | 311 | 312 | 249 | 249 | 212 | 225 | 89 | 163 |
| icon_64 | 325 | 325 | 323 | 332 | 324 | 209 | 180 | 180 | 158 | 158 | 76 | 74 | 22 | 82 |
| photo_kodak | 463 | 445 | 298 | 219 | 216 | 150 | 131 | 131 | 137 | 137 | 90 | 90 | 64 | 54 |
| photo_tecnick | 923 | 679 | 401 | 256 | 253 | 196 | 209 | 209 | 214 | 214 | 111 | 110 | 79 | 48 |
| photo_wikipedia | 590 | 511 | 306 | 240 | 236 | 171 | 154 | 154 | 157 | 157 | 109 | 108 | 73 | 51 |
| pngimg | 1263 | 1199 | 818 | 647 | 632 | 336 | 250 | 250 | 233 | 206 | 182 | 189 | 68 | 81 |
| screenshot_game | 828 | 832 | 651 | 532 | 516 | 321 | 208 | 208 | 193 | 192 | 165 | 167 | 83 | 95 |
| screenshot_web | 2063 | 1777 | 1120 | 821 | 780 | 648 | 522 | 522 | 528 | 511 | 467 | 452 | 167 | 223 |
| textures_photo | 720 | 522 | 320 | 221 | 218 | 140 | 126 | 126 | 127 | 126 | 95 | 93 | 63 | 50 |
| textures_pk | 487 | 487 | 487 | 494 | 487 | 346 | 401 | 401 | 381 | 381 | 125 | 123 | 80 | – |
| textures_pk01 | 434 | 416 | 382 | 372 | 363 | 256 | 212 | 212 | 198 | 198 | 97 | 103 | 45 | 84 |
| textures_pk02 | 492 | 447 | 291 | 222 | 219 | 143 | 125 | 124 | 124 | 123 | 90 | 91 | 40 | 49 |
| textures_plants | 842 | 732 | 460 | 335 | 328 | 202 | 164 | 162 | 148 | 148 | 128 | 134 | 57 | 73 |
| made_gray | 750 | 748 | 653 | 555 | 550 | 263 | 327 | 326 | 327 | 324 | 115 | 148 | 139 | 128 |
| made_interlaced | 548 | 458 | 296 | 209 | 206 | 150 | 99 | 99 | 99 | 100 | 72 | 51 | 37 | 42 |
| made_palette | 798 | 805 | 685 | 708 | 698 | 468 | 485 | 493 | 458 | 452 | 270 | 227 | 191 | – |
| made_rgb16 | 355 | 242 | 139 | 90 | 89 | 74 | 67 | 68 | 64 | 63 | 36 | 41 | 34 | – |
| made_rgba16 | 334 | 217 | 125 | 81 | 79 | 63 | 56 | 56 | 55 | 54 | 26 | 33 | 23 | – |
| **all of the suite** | 1138 | 972 | 620 | 453 | 441 | 314 | 268 | 267 | 264 | 258 | 196 | 196 | 98 | – |
| geometric mean of its kinds | 704 | 638 | 469 | 382 | 373 | 249 | 208 | 208 | 199 | 196 | 131 | 132 | 65 | – |
| cycles a pixel, all images | 11.4 | 10.7 | 10.4 | 8.0 | 8.2 | 11.4 | 13.4 | 13.3 | 13.9 | 13.9 | 19.3 | 19.0 | 35.7 | 32.9 |
| instructions a pixel, all images | 28.0 | 27.6 | 26.9 | 19.5 | 20.5 | 30.5 | 43.5 | 43.5 | 39.9 | 40.0 | 46.8 | 43.9 | 107.5 | 74.6 |

zune-png: 12 of 119 images differ from libpng's, such as ../TestData/image-suite/pngimg/darth_vader_PNG6.png
zenpng, threads: 18 of 119 images differ from libpng's, such as ../TestData/image-suite/pngimg/darth_vader_PNG6.png
zenpng: 18 of 119 images differ from libpng's, such as ../TestData/image-suite/pngimg/darth_vader_PNG6.png
libspng: 6 of 119 images differ from libpng's, such as .build/made/made_rgb16/kodim05.png
ImageIO: 47 of 119 images differ from libpng's, such as ../TestData/image-suite/photo_kodak/kodim01.png
The pixels are libpng's in every image for the others.
### rgba

Millions of pixels a second:

| | BytesImage, 8 threads | BytesImage, 4 threads | BytesImage, 2 threads | BytesImage, unchecked | BytesImage | zune-png | png (main) | png | libspng | libpng | wuffs | lodepng | stb_image | ImageIO+vImage |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| icon_512 | 952 | 952 | 951 | 1004 | 951 | 541 | 310 | 310 | 212 | 225 | 276 | 119 | 163 | 88 |
| icon_64 | 330 | 331 | 331 | 339 | 332 | 209 | 180 | 180 | 76 | 74 | 154 | 82 | 84 | 22 |
| photo_kodak | 461 | 449 | 303 | 222 | 219 | 139 | 91 | 91 | 86 | 85 | 96 | 62 | 54 | 63 |
| photo_tecnick | 945 | 675 | 400 | 256 | 249 | 178 | 122 | 122 | 105 | 102 | 91 | 57 | 48 | 78 |
| photo_wikipedia | 620 | 511 | 312 | 245 | 238 | 157 | 101 | 101 | 101 | 98 | 97 | 62 | 50 | 70 |
| pngimg | 1210 | 1129 | 804 | 636 | 613 | 337 | 246 | 245 | 180 | 192 | 186 | 108 | 116 | 67 |
| screenshot_game | 826 | 826 | 644 | 526 | 511 | 292 | 145 | 144 | 157 | 157 | 163 | 94 | 95 | 82 |
| screenshot_web | 2048 | 1780 | 1118 | 821 | 778 | 647 | 522 | 520 | 476 | 462 | 315 | 185 | 226 | 174 |
| textures_photo | 704 | 521 | 318 | 217 | 215 | 131 | 89 | 89 | 89 | 87 | 80 | 62 | 50 | 62 |
| textures_pk | 449 | 449 | 449 | 454 | 449 | 351 | 362 | 362 | 121 | 108 | 254 | 183 | 166 | 68 |
| textures_pk01 | 442 | 415 | 394 | 376 | 368 | 255 | 212 | 212 | 97 | 103 | 138 | 80 | 84 | 44 |
| textures_pk02 | 493 | 446 | 294 | 222 | 219 | 139 | 122 | 121 | 89 | 90 | 82 | 58 | 49 | 40 |
| textures_plants | 850 | 734 | 461 | 335 | 323 | 204 | 164 | 165 | 128 | 134 | 113 | 74 | 74 | 57 |
| made_gray | 720 | 726 | 636 | 533 | 528 | 212 | 181 | 182 | 92 | 126 | 159 | 153 | 127 | 131 |
| made_interlaced | 540 | 455 | 300 | 211 | 208 | 144 | 73 | 73 | 68 | 47 | 73 | 57 | 42 | 37 |
| made_palette | 715 | 719 | 617 | 622 | 617 | 465 | 445 | 445 | 254 | 207 | 346 | 232 | 211 | 184 |
| made_rgb16 | 362 | 242 | 139 | 90 | 85 | 71 | 65 | 65 | 34 | 38 | 32 | 31 | 24 | 34 |
| made_rgba16 | 329 | 217 | 124 | 80 | 78 | 61 | 55 | 55 | 25 | 31 | 22 | 21 | 18 | 23 |
| **all of the suite** | 1142 | 968 | 621 | 454 | 439 | 301 | 213 | 213 | 191 | 189 | 166 | 105 | 101 | 98 |
| geometric mean of its kinds | 703 | 632 | 468 | 381 | 371 | 241 | 176 | 176 | 128 | 127 | 141 | 87 | 84 | 63 |
| cycles a pixel, all images | 11.4 | 10.8 | 10.5 | 8.1 | 8.4 | 11.9 | 16.5 | 16.5 | 20.0 | 19.8 | 22.6 | 33.6 | 35.8 | 36.7 |
| instructions a pixel, all images | 28.5 | 28.0 | 27.3 | 20.0 | 21.0 | 33.4 | 54.1 | 54.0 | 52.0 | 47.6 | 51.6 | 87.2 | 83.7 | 107.8 |

ImageIO+vImage: 6 of 119 images differ from libpng's, such as .build/made/made_rgb16/kodim05.png
The pixels are libpng's in every image for the others.

### Whole programs

One photo of 1200 × 1200 to a file of its pixels, ten rounds, the least of each (a process's start included). `vips`, `ffmpeg`, and `magick` wrote the same bytes.

| | Wall | Instructions | Cycles | Peak memory |
|---|---:|---:|---:|---:|
| BytesImage | 16 ms | 90 M | 37 M | 8.7 MB |
| magick | 36 ms | 318 M | 103 M | 22.9 MB |
| sips (a BMP) | 37 ms | 300 M | 103 M | 9.1 MB |
| ffmpeg | 64 ms | 613 M | 191 M | 18.3 MB |
| vips | 91 ms | 961 M | 279 M | 13.4 MB |
