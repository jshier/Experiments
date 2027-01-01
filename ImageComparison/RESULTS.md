# ImageComparison: PNG

## Everything on the M3 Ultra (2026-12-31)

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5 falling to 3. `./compare`: decoding, encoding, colors, and whole programs. One pass, everyone in turn, nothing else running; raw output `~/Scratch/comparisons-1231.noindex/first`. The places are the M1 Max's (below).

- **Decoding, one thread: the fastest in all 18 kinds, in both forms.** Over the suite 544 million pixels a second as the file has them, 1.36 times zune-png; 540 as RGBA, 1.41 times. Against libpng 2.2, against ImageIO 4.2 times.
- **With 2, 4, and 8 threads: 771, 1,188, and 1,452** (as the file has them), 2.7 times one thread's. Up to 32 cores: `../BytesImage/RESULTS.md`, "Threads on 32 cores".
- **Encoding: still nobody makes files as small any faster.** `.fastest` 3.0 GB/s on one thread, 1.3 times `png`'s fastest, whose files are larger by 16%; only on drawings `png` is faster (6.5 GB/s against 5.1). Level 6 is 4.3 times libpng's, 1.28 times zune-png's. Eight threads: 18.1 GB/s for `.fastest`, 5.9 times one
  thread's for level 6, and 4.4 times mtpng's.
- The encoder's chains that follow the data (`../BytesCompression/RESULTS.md`, 2026-12-31) show in cycles, which a faster clock doesn't change: levels 6 to 9 take 11 to 14% fewer than on the M1 Max (level 6: 16.6 a byte for 18.8), where our other levels take 2 to 4% fewer and the other encoders 0 to 9% (libspng 14 and 22%).
- **Colors**: ahead of vImage or level with it in every row (1.0 to 5.4 times), 3 to 21 times skcms, 6 to 27 times lcms2, 15 to 31 times ColorSync.

#### native

Millions of pixels a second:

| | BytesImage, 8 threads | BytesImage, 4 threads | BytesImage, 2 threads | BytesImage, unchecked | BytesImage | zune-png | png (main) | png | zenpng | zenpng, threads | libspng | libpng | ImageIO | stb_image |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| icon_512 | 1340 | 1311 | 1288 | 1314 | 1077 | 794 | 417 | 416 | 333 | 334 | 282 | 296 | 117 | 311 |
| icon_64 | 412 | 414 | 415 | 423 | 413 | 252 | 232 | 232 | 207 | 207 | 109 | 106 | 30 | 141 |
| photo_kodak | 577 | 548 | 385 | 287 | 281 | 193 | 171 | 169 | 179 | 180 | 117 | 115 | 85 | 72 |
| photo_tecnick | 1197 | 789 | 472 | 307 | 302 | 250 | 261 | 260 | 265 | 265 | 139 | 137 | 100 | 61 |
| photo_wikipedia | 755 | 605 | 382 | 303 | 298 | 215 | 205 | 204 | 210 | 210 | 141 | 138 | 96 | 72 |
| pngimg | 1609 | 1516 | 1021 | 819 | 789 | 433 | 321 | 320 | 269 | 300 | 233 | 238 | 89 | – |
| screenshot_game | 1090 | 1040 | 802 | 697 | 656 | 421 | 268 | 267 | 251 | 252 | 213 | 215 | 112 | 152 |
| screenshot_web | 2619 | 2173 | 1401 | 1028 | 959 | 814 | 635 | 629 | 668 | 606 | 596 | 578 | 219 | 294 |
| textures_photo | 902 | 652 | 405 | 271 | 264 | 174 | 162 | 160 | 164 | 164 | 119 | 117 | 84 | 67 |
| textures_pk | 612 | 612 | 612 | 616 | 612 | 456 | 515 | 514 | 501 | 501 | 174 | 171 | 110 | – |
| textures_pk01 | 613 | 579 | 547 | 528 | 514 | 364 | 284 | 283 | 263 | 263 | 135 | 143 | 62 | 133 |
| textures_pk02 | 626 | 552 | 379 | 287 | 283 | 183 | 160 | 158 | 155 | 157 | 118 | 119 | 53 | 69 |
| textures_plants | 1031 | 888 | 547 | 401 | 392 | 264 | 212 | 212 | 194 | 197 | 166 | 172 | 74 | 109 |
| made_gray | 985 | 985 | 827 | 707 | 707 | 339 | 457 | 459 | 457 | 465 | 152 | 191 | 183 | 160 |
| made_interlaced | 699 | 552 | 347 | 256 | 246 | 193 | 131 | 130 | 130 | 130 | 92 | 66 | 51 | 55 |
| made_palette | 1187 | 1127 | 918 | 1038 | 977 | 644 | 665 | 660 | 595 | 599 | 373 | 309 | 265 | – |
| made_rgb16 | 476 | 284 | 166 | 107 | 106 | 92 | 83 | 82 | 79 | 79 | 51 | 53 | 46 | – |
| made_rgba16 | 418 | 257 | 153 | 98 | 96 | 78 | 69 | 68 | 66 | 68 | 37 | 46 | 33 | – |
| **all of the suite** | 1452 | 1188 | 771 | 565 | 544 | 400 | 340 | 338 | 336 | 331 | 252 | 250 | 128 | – |
| geometric mean of its kinds | 909 | 800 | 596 | 488 | 468 | 324 | 269 | 268 | 256 | 257 | 172 | 172 | 86 | – |
| cycles a pixel, all of the suite | 9.8 | 9.5 | 9.3 | 7.1 | 7.4 | 10.1 | 11.9 | 11.9 | 12.1 | 12.3 | 16.0 | 16.2 | 31.4 | – |
| instructions a pixel, all of the suite | 25.0 | 24.6 | 23.9 | 17.2 | 18.1 | 27.3 | 39.2 | 39.2 | 34.7 | 35.2 | 36.1 | 36.2 | 95.9 | – |

Decoded only stb_image: 7 of the 8 images of pngimg
zune-png: 12 of 119 images differ from libpng's, such as ../TestData/image-suite/pngimg/darth_vader_PNG6.png
zenpng: 18 of 119 images differ from libpng's, such as ../TestData/image-suite/pngimg/darth_vader_PNG6.png
zenpng, threads: 18 of 119 images differ from libpng's, such as ../TestData/image-suite/pngimg/darth_vader_PNG6.png
libspng: 6 of 119 images differ from libpng's, such as .build/made/made_rgb16/kodim05.png
ImageIO: 47 of 119 images differ from libpng's, such as ../TestData/image-suite/photo_kodak/kodim01.png
The pixels are libpng's in every image for the others.

#### rgba

Millions of pixels a second:

| | BytesImage, 8 threads | BytesImage, 4 threads | BytesImage, 2 threads | BytesImage, unchecked | BytesImage | zune-png | png (main) | png | libspng | libpng | wuffs | lodepng | stb_image | ImageIO+vImage |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| icon_512 | 1428 | 1423 | 1416 | 1526 | 1423 | 801 | 423 | 420 | 288 | 308 | 376 | 180 | 324 | 120 |
| icon_64 | 389 | 390 | 389 | 392 | 391 | 251 | 232 | 232 | 107 | 105 | 203 | 110 | 150 | 30 |
| photo_kodak | 574 | 542 | 382 | 284 | 277 | 177 | 118 | 118 | 114 | 110 | 124 | 81 | 78 | 84 |
| photo_tecnick | 1199 | 800 | 490 | 310 | 303 | 224 | 155 | 154 | 133 | 129 | 114 | 74 | 64 | 99 |
| photo_wikipedia | 749 | 601 | 385 | 301 | 295 | 198 | 134 | 134 | 133 | 128 | 127 | 80 | 69 | 95 |
| pngimg | 1547 | 1441 | 983 | 798 | 774 | 432 | 313 | 312 | 233 | 245 | 238 | 149 | 183 | 88 |
| screenshot_game | 1062 | 1040 | 817 | 681 | 655 | 382 | 187 | 187 | 204 | 201 | 208 | 123 | 149 | 108 |
| screenshot_web | 2586 | 2158 | 1344 | 1010 | 950 | 813 | 644 | 639 | 592 | 568 | 391 | 261 | 288 | 223 |
| textures_photo | 870 | 631 | 375 | 257 | 256 | 162 | 114 | 114 | 115 | 111 | 103 | 78 | 69 | 83 |
| textures_pk | 564 | 564 | 564 | 570 | 564 | 461 | 469 | 467 | 168 | 148 | 345 | 240 | 255 | 93 |
| textures_pk01 | 613 | 584 | 554 | 524 | 510 | 363 | 282 | 281 | 135 | 143 | 182 | 112 | 138 | 61 |
| textures_pk02 | 620 | 548 | 364 | 287 | 283 | 183 | 158 | 153 | 118 | 118 | 104 | 75 | 68 | 52 |
| textures_plants | 1040 | 879 | 534 | 409 | 395 | 267 | 214 | 214 | 165 | 171 | 142 | 100 | 111 | 73 |
| made_gray | 936 | 930 | 810 | 671 | 670 | 282 | 256 | 255 | 120 | 161 | 201 | 192 | 164 | 163 |
| made_interlaced | 703 | 537 | 348 | 259 | 253 | 186 | 96 | 97 | 86 | 59 | 94 | 71 | 54 | 50 |
| made_palette | 1009 | 1017 | 902 | 917 | 914 | 671 | 572 | 578 | 359 | 280 | 460 | 310 | 295 | 229 |
| made_rgb16 | 468 | 288 | 170 | 108 | 107 | 89 | 82 | 81 | 48 | 50 | 42 | 39 | 32 | 45 |
| made_rgba16 | 425 | 257 | 153 | 97 | 95 | 76 | 69 | 68 | 35 | 43 | 30 | 28 | 22 | 32 |
| **all of the suite** | 1435 | 1177 | 755 | 558 | 540 | 382 | 273 | 272 | 245 | 241 | 210 | 140 | 140 | 128 |
| geometric mean of its kinds | 895 | 790 | 587 | 483 | 470 | 313 | 228 | 227 | 168 | 167 | 183 | 116 | 128 | 84 |
| cycles a pixel, all of the suite | 9.9 | 9.5 | 9.3 | 7.2 | 7.5 | 10.6 | 14.8 | 14.9 | 16.4 | 16.8 | 19.2 | 28.7 | 29.4 | 36.0 |
| instructions a pixel, all of the suite | 25.4 | 25.0 | 24.3 | 17.5 | 18.5 | 29.8 | 49.2 | 49.2 | 39.4 | 39.1 | 40.9 | 80.5 | 72.3 | 96.5 |

ImageIO+vImage: 6 of 119 images differ from libpng's, such as .build/made/made_rgb16/kodim05.png
The pixels are libpng's in every image for the others.

#### encode

One thread:

| | size, % of the pixels' bytes | MB/s | cycles a byte | instructions a byte | photos: size, MB/s | screenshots: size, MB/s | drawings: size, MB/s | textures: size, MB/s |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **BytesImage 6, reduced** | 14.44 | 275 | 14.66 | 55.62 | 59.6, 82 | 7.4, 455 | 2.3, 830 | 24.0, 142 |
| BytesImage 8 | 14.70 | 112 | 36.21 | 136.40 | 59.4, 54 | 7.7, 138 | 2.9, 327 | 24.0, 51 |
| BytesImage 9 | 14.70 | 84 | 47.69 | 195.14 | 59.4, 49 | 7.7, 97 | 2.9, 230 | 24.0, 40 |
| zune-png, high | 14.72 | 65 | 62.42 | 230.15 | 59.4, 33 | 7.7, 80 | 2.9, 211 | 24.0, 26 |
| png, high | 14.77 | 38 | 106.23 | 272.01 | 59.4, 19 | 7.7, 46 | 2.9, 191 | 24.3, 17 |
| png, balanced | 14.83 | 91 | 44.08 | 123.26 | 59.7, 29 | 7.7, 144 | 2.9, 379 | 24.6, 41 |
| BytesImage 7 | 14.84 | 187 | 21.56 | 80.26 | 59.5, 72 | 7.8, 259 | 2.9, 516 | 24.3, 92 |
| lodepng | 15.04 | 80 | 50.71 | 225.45 | 61.1, 33 | 7.8, 109 | 2.5, 114 | 25.5, 43 |
| BytesImage 6 | 15.11 | 241 | 16.57 | 64.94 | 59.6, 81 | 8.1, 360 | 3.0, 592 | 24.6, 132 |
| zune-png, balanced | 15.14 | 189 | 21.17 | 76.50 | 59.6, 61 | 8.2, 295 | 2.9, 503 | 24.6, 97 |
| mtpng | 15.19 | 64 | 62.96 | 134.23 | 60.1, 17 | 8.1, 121 | 3.0, 213 | 24.9, 29 |
| libspng 6 | 15.21 | 40 | 99.58 | 376.10 | 60.2, 15 | 8.2, 57 | 3.0, 72 | 24.9, 23 |
| libpng 6 | 15.21 | 56 | 72.52 | 194.44 | 60.2, 17 | 8.2, 94 | 3.0, 137 | 24.9, 27 |
| **BytesImage 4** | 15.57 | 303 | 13.16 | 57.87 | 60.5, 107 | 8.6, 427 | 3.1, 613 | 25.4, 201 |
| **BytesImage 2** | 15.76 | 331 | 11.95 | 56.20 | 60.7, 121 | 8.7, 455 | 3.1, 642 | 25.8, 235 |
| **BytesImage 1** | 15.84 | 545 | 7.40 | 28.89 | 61.3, 209 | 8.7, 728 | 3.1, 979 | 26.1, 405 |
| **BytesImage fast, reduced** | 16.18 | 2335 | 1.73 | 8.42 | 64.1, 1625 | 8.7, 2570 | 2.6, 2274 | 27.7, 1982 |
| BytesImage fast | 16.80 | 2243 | 1.80 | 8.25 | 64.1, 1651 | 9.3, 2332 | 3.4, 3216 | 28.7, 1936 |
| mtpng, fast | 16.81 | 257 | 15.63 | 49.73 | 61.8, 87 | 9.8, 370 | 3.7, 552 | 27.7, 181 |
| ImageIO | 16.83 | 246 | 16.42 | 65.80 | 61.8, 66 | 9.8, 422 | 3.7, 677 | 27.7, 197 |
| libpng 1 | 16.84 | 160 | 24.83 | 109.88 | 61.9, 75 | 9.8, 196 | 3.7, 226 | 27.8, 124 |
| libspng 1 | 16.84 | 76 | 51.94 | 291.55 | 61.9, 50 | 9.8, 82 | 3.7, 90 | 27.8, 68 |
| **BytesImage fastest** | 17.13 | 3027 | 1.34 | 6.01 | 65.5, 2000 | 9.5, 3211 | 3.6, 5063 | 28.8, 2487 |
| zune-png, fast | 17.15 | 581 | 6.94 | 25.16 | 62.6, 214 | 10.1, 796 | 3.9, 1727 | 26.8, 337 |
| zune-png, fastest | 17.34 | 725 | 5.58 | 18.16 | 63.7, 286 | 10.1, 965 | 4.0, 2602 | 27.8, 374 |
| png, fast | 17.89 | 1323 | 3.05 | 12.78 | 69.0, 763 | 9.9, 1477 | 3.6, 2044 | 29.6, 1049 |
| fpng, slower | 18.33 | 1135 | 3.55 | 14.04 | 68.1, 538 | 10.5, 1381 | 3.8, 2090 | 31.0, 727 |
| fpng | 19.53 | 1350 | 2.97 | 12.20 | 72.1, 649 | 11.2, 1620 | 4.1, 2259 | 33.5, 979 |
| png, fastest | 19.83 | 2323 | 1.75 | 5.77 | 72.6, 1026 | 11.5, 2815 | 4.5, 6506 | 33.1, 1624 |

Eight threads:

| | size, % of the pixels' bytes | MB/s | cycles a byte | instructions a byte | photos: size, MB/s | screenshots: size, MB/s | drawings: size, MB/s | textures: size, MB/s |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **BytesImage 6, reduced, 8 threads** | 14.44 | 1484 | 14.76 | 55.63 | 59.6, 455 | 7.4, 2792 | 2.3, 1937 | 24.0, 592 |
| BytesImage 8, 8 threads | 14.70 | 649 | 36.30 | 136.41 | 59.4, 287 | 7.7, 971 | 2.9, 1213 | 24.0, 190 |
| BytesImage 9, 8 threads | 14.70 | 489 | 47.81 | 195.15 | 59.4, 250 | 7.7, 689 | 2.9, 915 | 24.0, 135 |
| BytesImage 7, 8 threads | 14.84 | 1092 | 21.67 | 80.28 | 59.5, 394 | 7.8, 1795 | 2.9, 2011 | 24.3, 364 |
| BytesImage 6, 8 threads | 15.11 | 1417 | 16.67 | 64.96 | 59.6, 448 | 8.1, 2521 | 3.0, 2430 | 24.6, 541 |
| mtpng, 8 threads | 15.19 | 325 | 63.43 | 134.34 | 60.1, 84 | 8.1, 751 | 3.0, 714 | 24.9, 112 |
| **BytesImage 4, 8 threads** | 15.57 | 1822 | 13.22 | 57.88 | 60.5, 603 | 8.6, 3005 | 3.1, 2781 | 25.4, 828 |
| **BytesImage 2, 8 threads** | 15.76 | 2023 | 12.02 | 56.22 | 60.7, 676 | 8.7, 3228 | 3.1, 2953 | 25.8, 1044 |
| **BytesImage 1, 8 threads** | 15.84 | 3295 | 7.45 | 28.90 | 61.3, 1156 | 8.7, 5094 | 3.1, 4535 | 26.1, 1708 |
| **BytesImage fast, reduced, 8 threads** | 16.18 | 9037 | 1.76 | 8.43 | 64.1, 8484 | 8.7, 10812 | 2.6, 4385 | 27.7, 6246 |
| **BytesImage fast, 8 threads** | 16.80 | 13753 | 1.83 | 8.26 | 64.1, 8650 | 9.3, 16373 | 3.4, 14954 | 28.7, 6962 |
| mtpng, fast, 8 threads | 16.81 | 1040 | 16.07 | 49.92 | 61.8, 318 | 9.8, 1733 | 3.7, 2138 | 27.7, 529 |
| **BytesImage fastest, 8 threads** | 17.13 | 18080 | 1.38 | 6.02 | 65.5, 10356 | 9.5, 22264 | 3.6, 21147 | 28.8, 8622 |

Bold: nobody makes files as small any faster.

#### color

Millions of pixels a second, cycles a pixel, the largest difference in steps of 8 bits, and the share of samples that differ:

| | BytesImage | skcms | lcms2 | ColorSync | vImage |
|---|---:|---:|---:|---:|---:|
| Display P3 to sRGB, photo.rgba | 817, 4.9, 1, 0.6% | 144, 27.4, 1, 9.1% | 121, 32.2, 1, 1.5% | 34, 117.8, 1, 44.9% | 741, 5.3, 1, 5.9% |
| Display P3 to sRGB, drawing.rgba | 1151, 3.6, 1, 0.4% | 149, 27.4, 1, 4.2% | 126, 32.4, 1, 0.9% | 49, 83.5, 1, 23.4% | 760, 5.3, 1, 3.7% |
| Display P3 to sRGB, page.rgba | 3140, 1.3, 1, 0.0% | 148, 27.3, 1, 0.3% | 124, 31.5, 1, 0.1% | 114, 35.5, 1, 18.7% | 753, 5.3, 1, 0.1% |
| Display P3 to sRGB, random.rgba | 775, 5.2, 1, 1.1% | 143, 27.5, 1, 4.9% | 118, 32.4, 1, 0.9% | 33, 117.4, 1, 39.7% | 774, 5.3, 1, 3.8% |
| Display P3 to sRGB, photo.rgba16 | 548, 7.4, 1, 1.1% | 148, 27.5, 1, 10.6% | 58, 67.7, 12, 4.7% | 36, 113.8, 1, 46.2% | 104, 39.0, 1, 1.2% |
| AdobeRGB1998 to Display P3, photo.rgba | 817, 4.9, 1, 0.3% | 162, 24.3, 1, 0.4% | 119, 32.2, 1, 1.6% | 34, 116.3, 1, 49.9% | 771, 5.3, 1, 6.6% |
| AdobeRGB1998 to Display P3, drawing.rgba | 1158, 3.6, 1, 0.2% | 168, 24.3, 1, 0.2% | 113, 35.6, 1, 1.3% | 48, 84.3, 1, 29.8% | 777, 5.2, 1, 5.6% |
| AdobeRGB1998 to Display P3, page.rgba | 3179, 1.3, 1, 0.0% | 163, 24.3, 1, 0.1% | 116, 33.0, 1, 58.1% | 102, 35.5, 1, 62.8% | 737, 5.3, 1, 0.3% |
| AdobeRGB1998 to Display P3, random.rgba | 760, 5.2, 1, 0.2% | 165, 24.3, 1, 0.5% | 124, 32.1, 1, 1.0% | 34, 114.6, 1, 47.5% | 723, 5.3, 1, 4.5% |
| AdobeRGB1998 to Display P3, photo.rgba16 | 557, 7.4, 1, 0.4% | 167, 24.4, 1, 0.5% | 57, 68.4, 10, 3.1% | 35, 111.6, 1, 52.9% | 104, 39.1, 1, 2.2% |
| sRGB to Display P3, photo.rgba | 829, 4.9, 1, 0.7% | 159, 25.6, 1, 0.7% | 121, 32.1, 1, 1.2% | 34, 117.7, 1, 50.1% | 758, 5.3, 1, 4.8% |
| sRGB to Display P3, drawing.rgba | 1159, 3.6, 1, 0.5% | 156, 25.7, 1, 0.4% | 121, 32.8, 1, 1.0% | 49, 83.6, 1, 27.7% | 776, 5.3, 1, 4.3% |
| sRGB to Display P3, page.rgba | 3172, 1.3, 1, 0.0% | 158, 25.7, 1, 0.1% | 125, 31.8, 1, 0.1% | 114, 35.6, 1, 28.0% | 740, 5.3, 1, 0.3% |
| sRGB to Display P3, random.rgba | 776, 5.2, 1, 1.1% | 159, 25.6, 1, 0.9% | 121, 32.3, 1, 0.9% | 34, 116.8, 1, 50.3% | 708, 5.3, 1, 4.0% |
| sRGB to Display P3, photo.rgba16 | 545, 7.4, 1, 1.0% | 161, 25.4, 1, 0.8% | 60, 67.9, 1, 1.3% | 35, 113.3, 1, 50.2% | 104, 39.2, 1, 1.0% |

#### programs (RGB_OR_1200x1200_044.png to raw pixels in a file)

| | Runs | Wall | CPU, user | CPU, system | Instructions | Cycles | Peak memory |
|---|--:|--:|--:|--:|--:|--:|--:|
| BytesImage | 10 | 0.015 s | 0.017 s | 0.000 s | 94.1 M | 38.6 M | 9.2 MiB |
| vips | 10 | 0.074 s | 0.506 s | 0.060 s | 964 M | 283 M | 16.4 MiB |
| ffmpeg | 10 | 0.085 s | 0.498 s | 0.070 s | 1.09 G | 327 M | 21.0 MiB |
| magick | 10 | 0.029 s | 0.056 s | 0.010 s | 321 M | 97.1 M | 23.5 MiB |
| sips | 10 | 0.031 s | 0.034 s | 0.010 s | 305 M | 102 M | 9.7 MiB |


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

## Colors of another space (2026-12-29)

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4; other work ran beside it, so cycles say more than times. `./compare color`: RGBA from one of macOS' ICC profiles to another, relative to white, to 8 bits, one thread. BytesImage's is a decoding into the target's space
less one without. skcms is of 2026 (revision 72cb7cc), lcms2 brew's 2.20.

- **BytesImage is the fastest in all fifteen rows, and never more than a step off** the exact colors (lcms2 in doubles without its shortcuts): on photos 1.2 times vImage, 6 times skcms, 8 times lcms2, 26 times ColorSync; of 16 bits 4.8 times vImage and 3.6 times skcms.
- Where pixels repeat, as on web pages, they aren't converted again: 2,600 million a second.
- **ColorSync's own colors aren't a yardstick**: up to 63% of its samples are a step off (never more in these rows). With the BT.709 and BT.2020 profiles that come with macOS both it and vImage are 26 to 94 steps from what the profiles' curves say, with DCI P3's 12 to 20; skcms, lcms2, and BytesImage agree there.
- **Profiles whose colors are in a table** (scanners', printers'; made ones, on noise): BytesImage 23 to 37 million pixels a second, lcms2 37 to 38, skcms 25 to 31, ColorSync 11 to 14, **vImage 140 to 220**. That's the one kind where others are faster. vImage and ColorSync are 2 to 25 steps off
  there (1 for BytesImage, 1 to 2 for lcms2, 1 to 68 for skcms).

Millions of pixels a second, cycles a pixel, the largest difference in steps of 8 bits, and the share of samples that differ:

| | BytesImage | skcms | lcms2 | ColorSync | vImage |
|---|---:|---:|---:|---:|---:|
| Display P3 to sRGB, photo.rgba | 676, 4.7, 1, 0.6% | 104, 29.3, 1, 9.1% | 87, 34.8, 1, 1.5% | 25, 123.3, 1, 44.9% | 551, 5.7, 1, 5.9% |
| Display P3 to sRGB, drawing.rgba | 922, 3.4, 1, 0.4% | 107, 29.3, 1, 4.2% | 88, 35.2, 1, 0.9% | 35, 87.5, 1, 23.4% | 546, 5.7, 1, 3.7% |
| Display P3 to sRGB, page.rgba | 2621, 1.2, 1, 0.0% | 104, 29.3, 1, 0.3% | 87, 35.1, 1, 0.1% | 83, 37.0, 1, 18.7% | 536, 5.7, 1, 0.1% |
| Display P3 to sRGB, random.rgba | 635, 4.8, 1, 1.1% | 104, 29.3, 1, 4.9% | 88, 35.2, 1, 0.9% | 24, 124.9, 1, 39.7% | 537, 5.7, 1, 3.8% |
| Display P3 to sRGB, photo.rgba16 | 384, 8.2, 1, 1.1% | 106, 29.6, 1, 10.6% | 43, 72.3, 12, 4.7% | 25, 119.4, 1, 46.2% | 78, 39.5, 1, 1.2% |
| AdobeRGB1998 to Display P3, photo.rgba | 663, 4.7, 1, 0.3% | 119, 26.4, 1, 0.4% | 88, 35.0, 1, 1.6% | 25, 122.3, 1, 49.9% | 538, 5.7, 1, 6.6% |
| AdobeRGB1998 to Display P3, drawing.rgba | 918, 3.4, 1, 0.2% | 117, 26.3, 1, 0.2% | 87, 35.3, 1, 1.3% | 34, 88.5, 1, 29.8% | 554, 5.7, 1, 5.6% |
| AdobeRGB1998 to Display P3, page.rgba | 2668, 1.2, 1, 0.0% | 116, 26.3, 1, 0.1% | 87, 35.3, 1, 58.1% | 83, 36.8, 1, 62.8% | 539, 5.7, 1, 0.3% |
| AdobeRGB1998 to Display P3, random.rgba | 639, 4.8, 1, 0.2% | 116, 26.6, 1, 0.5% | 87, 35.4, 1, 1.0% | 26, 120.5, 1, 47.5% | 542, 5.7, 1, 4.5% |
| AdobeRGB1998 to Display P3, photo.rgba16 | 380, 8.2, 1, 0.4% | 117, 26.8, 1, 0.5% | 43, 73.2, 10, 3.1% | 26, 117.9, 1, 52.9% | 80, 39.6, 1, 2.2% |
| sRGB to Display P3, photo.rgba | 665, 4.8, 1, 0.7% | 108, 28.6, 1, 0.7% | 88, 35.0, 1, 1.2% | 25, 124.0, 1, 50.1% | 552, 5.8, 1, 4.8% |
| sRGB to Display P3, drawing.rgba | 926, 3.5, 1, 0.5% | 110, 28.8, 1, 0.4% | 90, 35.3, 1, 1.0% | 35, 88.8, 1, 27.7% | 542, 5.7, 1, 4.3% |
| sRGB to Display P3, page.rgba | 2657, 1.2, 1, 0.0% | 110, 28.4, 1, 0.1% | 89, 34.9, 1, 0.1% | 84, 36.8, 1, 28.0% | 552, 5.7, 1, 0.3% |
| sRGB to Display P3, random.rgba | 654, 4.8, 1, 1.1% | 109, 28.7, 1, 0.9% | 88, 35.6, 1, 0.9% | 25, 123.8, 1, 50.3% | 554, 5.7, 1, 4.0% |
| sRGB to Display P3, photo.rgba16 | 375, 8.2, 1, 1.0% | 106, 28.6, 1, 0.8% | 42, 72.3, 1, 1.3% | 26, 119.1, 1, 50.2% | 77, 39.9, 1, 1.0% |

## The fastest PNG encoder (2026-12-30)

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4. `./compare encode`: two images of each of the suite's 13 kinds as 8-bit RGB or RGBA, 190 MB of pixels, each file decoded again and compared. Measured on a quiet machine.

- **Nobody makes files as small any faster**, on one thread or eight: for each other encoder there's a setting here with files at most as large in less time and fewer cycles. That takes reductions for lodepng's drawings (it makes palettes too); `png`'s Balanced (14.83%, 69 MB/s) is met by level 8 (14.70%, 79 MB/s).
- `.fastest` makes 17.1% at 2.3 GB/s on one thread, 1.4 times `png`'s fdeflate at its fastest (19.8%) and 2.3 times fpng (19.5%). On drawings `png` is faster still (4.4 GB/s against 3.9), with files a quarter larger.
- Level 1 is 3.6 times libpng's with files 6% smaller; level 6 is 4 times libpng's, 1.1 times zune-png's (whose files are 0.2% larger).
- Eight threads: 14.4 GB/s for `.fastest`, 6.2 times one thread's; level 6 has 6.0 times one thread's and 4.0 times mtpng's.
- fpng's fast paths are x86's; here its portable code runs. zenpng is AGPL: its encoder isn't measured. ImageIO chooses its own filters and level, and makes an image object first.

One thread:

| | size, % of the pixels' bytes | MB/s | cycles a byte | instructions a byte | photos: size, MB/s | screenshots: size, MB/s | drawings: size, MB/s | textures: size, MB/s |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **BytesImage 6, reduced** | 14.44 | 196 | 16.41 | 57.62 | 59.6, 61 | 7.4, 316 | 2.3, 560 | 24.0, 98 |
| BytesImage 8 | 14.70 | 79 | 40.53 | 124.96 | 59.4, 37 | 7.7, 102 | 2.9, 225 | 24.0, 33 |
| BytesImage 9 | 14.70 | 57 | 55.44 | 176.52 | 59.4, 34 | 7.7, 66 | 2.9, 168 | 24.0, 25 |
| zune-png, high | 14.72 | 51 | 62.65 | 230.14 | 59.4, 28 | 7.7, 62 | 2.9, 159 | 24.0, 21 |
| png, high | 14.77 | 28 | 114.06 | 271.99 | 59.4, 14 | 7.7, 34 | 2.9, 130 | 24.3, 13 |
| png, balanced | 14.83 | 69 | 46.54 | 123.26 | 59.7, 22 | 7.7, 109 | 2.9, 272 | 24.6, 30 |
| BytesImage 7 | 14.84 | 133 | 24.16 | 80.50 | 59.5, 51 | 7.8, 188 | 2.9, 334 | 24.3, 62 |
| lodepng | 15.04 | 63 | 50.89 | 225.46 | 61.1, 26 | 7.8, 86 | 2.5, 91 | 25.5, 34 |
| BytesImage 6 | 15.11 | 171 | 18.82 | 68.56 | 59.6, 61 | 8.1, 248 | 3.0, 371 | 24.6, 93 |
| zune-png, balanced | 15.14 | 150 | 21.51 | 76.47 | 59.6, 50 | 8.2, 229 | 2.9, 372 | 24.6, 76 |
| mtpng | 15.19 | 50 | 64.69 | 134.13 | 60.1, 13 | 8.1, 95 | 3.0, 170 | 24.9, 22 |
| libpng 6 | 15.21 | 42 | 76.47 | 194.43 | 60.2, 13 | 8.2, 70 | 3.0, 102 | 24.9, 21 |
| libspng 6 | 15.21 | 28 | 115.64 | 376.09 | 60.2, 11 | 8.2, 37 | 3.0, 46 | 24.9, 17 |
| **BytesImage 4** | 15.57 | 234 | 13.76 | 56.21 | 60.5, 84 | 8.6, 330 | 3.1, 480 | 25.4, 151 |
| **BytesImage 2** | 15.76 | 257 | 12.50 | 54.29 | 60.7, 95 | 8.7, 350 | 3.1, 495 | 25.8, 188 |
| **BytesImage 1** | 15.84 | 424 | 7.59 | 28.89 | 61.3, 169 | 8.7, 557 | 3.1, 750 | 26.1, 312 |
| **BytesImage fast, reduced** | 16.18 | 1809 | 1.78 | 8.42 | 64.1, 1279 | 8.7, 1999 | 2.6, 1671 | 27.7, 1510 |
| BytesImage fast | 16.80 | 1744 | 1.85 | 8.25 | 64.1, 1276 | 9.3, 1814 | 3.4, 2534 | 28.7, 1508 |
| mtpng, fast | 16.81 | 206 | 15.86 | 49.69 | 61.8, 71 | 9.8, 292 | 3.7, 434 | 27.7, 142 |
| ImageIO | 16.83 | 188 | 17.15 | 65.79 | 61.8, 50 | 9.8, 326 | 3.7, 504 | 27.7, 158 |
| libpng 1 | 16.84 | 118 | 27.36 | 109.87 | 61.9, 58 | 9.8, 142 | 3.7, 159 | 27.8, 91 |
| libspng 1 | 16.84 | 48 | 66.49 | 291.54 | 61.9, 35 | 9.8, 51 | 3.7, 55 | 27.8, 44 |
| **BytesImage fastest** | 17.13 | 2329 | 1.39 | 6.01 | 65.5, 1546 | 9.5, 2464 | 3.6, 3888 | 28.8, 1950 |
| zune-png, fast | 17.15 | 446 | 7.23 | 25.14 | 62.6, 166 | 10.1, 609 | 3.9, 1251 | 26.8, 259 |
| zune-png, fastest | 17.34 | 554 | 5.81 | 18.15 | 63.7, 214 | 10.1, 745 | 4.0, 1882 | 27.8, 289 |
| png, fast | 17.89 | 993 | 3.20 | 12.77 | 69.0, 575 | 9.9, 1111 | 3.6, 1521 | 29.6, 773 |
| fpng, slower | 18.33 | 872 | 3.70 | 14.04 | 68.1, 418 | 10.5, 1054 | 3.8, 1578 | 31.0, 570 |
| fpng | 19.53 | 1006 | 3.21 | 12.20 | 72.1, 465 | 11.2, 1227 | 4.1, 1722 | 33.5, 729 |
| png, fastest | 19.83 | 1709 | 1.86 | 5.76 | 72.6, 795 | 11.5, 2040 | 4.5, 4364 | 33.1, 1150 |

Eight threads:

| | size, % of the pixels' bytes | MB/s | cycles a byte | instructions a byte | photos: size, MB/s | screenshots: size, MB/s | drawings: size, MB/s | textures: size, MB/s |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **BytesImage 6, reduced, 8 threads** | 14.44 | 1081 | 16.50 | 57.63 | 59.6, 344 | 7.4, 2018 | 2.3, 1393 | 24.0, 399 |
| BytesImage 8, 8 threads | 14.70 | 462 | 40.70 | 124.97 | 59.4, 199 | 7.7, 734 | 2.9, 887 | 24.0, 120 |
| BytesImage 9, 8 threads | 14.70 | 342 | 55.61 | 176.53 | 59.4, 178 | 7.7, 493 | 2.9, 670 | 24.0, 87 |
| BytesImage 7, 8 threads | 14.84 | 785 | 24.27 | 80.51 | 59.5, 280 | 7.8, 1358 | 2.9, 1375 | 24.3, 237 |
| BytesImage 6, 8 threads | 15.11 | 1025 | 18.94 | 68.57 | 59.6, 343 | 8.1, 1791 | 3.0, 1597 | 24.6, 366 |
| mtpng, 8 threads | 15.19 | 259 | 65.40 | 134.39 | 60.1, 67 | 8.1, 603 | 3.0, 543 | 24.9, 89 |
| **BytesImage 4, 8 threads** | 15.57 | 1409 | 13.88 | 56.22 | 60.5, 459 | 8.6, 2353 | 3.1, 2143 | 25.4, 641 |
| **BytesImage 2, 8 threads** | 15.76 | 1570 | 12.64 | 54.31 | 60.7, 529 | 8.7, 2529 | 3.1, 2273 | 25.8, 754 |
| **BytesImage 1, 8 threads** | 15.84 | 2596 | 7.71 | 28.90 | 61.3, 935 | 8.7, 3966 | 3.1, 3499 | 26.1, 1312 |
| **BytesImage fast, reduced, 8 threads** | 16.18 | 6977 | 1.81 | 8.42 | 64.1, 6905 | 8.7, 8484 | 2.6, 3139 | 27.7, 4622 |
| **BytesImage fast, 8 threads** | 16.80 | 10870 | 1.88 | 8.25 | 64.1, 6740 | 9.3, 13078 | 3.4, 12092 | 28.7, 5223 |
| mtpng, fast, 8 threads | 16.81 | 843 | 16.51 | 49.98 | 61.8, 263 | 9.8, 1390 | 3.7, 1601 | 27.7, 432 |
| **BytesImage fastest, 8 threads** | 17.13 | 14424 | 1.42 | 6.02 | 65.5, 8125 | 9.5, 17789 | 3.6, 16908 | 28.8, 7056 |

Bold: nobody makes files as small any faster.
