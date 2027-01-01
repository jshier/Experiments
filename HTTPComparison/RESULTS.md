# Results

HTTPBytes against the HTTP code of C, C++, Rust, and Zig that's written to be fast, in one process, on the same bytes. `./compare` builds everything and runs it (a minute and a half; `--filter RE`, `--rounds N`, `--seconds S`, `--list`). It needs cargo, zig, and `Tools/test-data fetch qifs http-corpus http-top1k hpack-test-case picohttpparser llhttp cursed-http ls-hpack ls-qpack nghttp2 nghttp3 ada hparse quiche`.

Each cell is ns / instructions / cycles for one unit of work: the least of 15 rounds in which everyone takes turns, another one first each round. One core, half a second each in all. The least of a row is in bold. Allocations are counted in a run of their own. Before anything is timed, everyone's result has to be the same: every field's place and length, the status or target, and the head's length; every slice of a body, or every byte of a decoded copy; what's decoded against the corpus itself; what an encoder wrote, decoded by HTTPBytes to the sets it was given; the fields and bytes of every exchange.

## 2026-12-31: everything on the M3 Ultra (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 7.5 falling to 3.5)

One pass, everyone in turn, nothing else running; raw output `~/Scratch/comparisons-1231.noindex/first`. The first run on this Mac. **HTTPBytes is first in 35 of the 39 rows**; the instructions are the M1 Max's (below) within 0.5% in most, so the order is too.

Where it isn't, by cycles:

- **Tiny requests of 38 B**: hparse 1.99 times as fast, cursed-http 1.09. hparse checks less.
- **HTTP/2, 16 MB received**: cursed-http 1.05 times. 1,000 exchanges are level (692 and 690 cycles), with 19% more instructions.
- **Chunks of 16 B to 4 KB, varied**: httparse's sizes 1.38 times (1.03 on the M1 Max): a wrong guess costs the same, and the rest got faster. It reads sizes and decodes no body.

Two differences in what's compared, since the tables below: encoding from text is the row that's ranked now, as everybody else's input is text (the one that had its names identified before is shown beside it), and cursed-http's copying decoder of chunks was added.

| HTTP/1 heads: ns / instructions / cycles | per  | HTTPBytes                      | cursed-http         | picohttpparser       | llhttp              | httparse            | hparse                        | verilith-http      | verilith-http as httparse |
|------------------------------------------|------|-------------------------------:|--------------------:|---------------------:|--------------------:|--------------------:|------------------------------:|-------------------:|--------------------------:|
| 401 requests, 232 KB                     | head | **52.0** / **1,160** / **210** | 73.6 / 1,376 / 297  | 167 / 4,555 / 674    | 173 / 3,950 / 697   | 111 / 1,793 / 449   | 246 / 1,320 / 994             | 71.9 / 1,576 / 290 | 79.8 / 1,739 / 322        |
| 383 responses, 365 KB                    | head | **87.6** / **1,895** / **354** | 101 / 2,387 / 403   | 254 / 6,995 / 1,023  | 271 / 6,260 / 1,096 | 184 / 2,959 / 741   | 489 / 2,352 / 1,977           | 133 / 2,932 / 536  | 141 / 3,147 / 570         |
| top-1k, 3,533 requests                   | head | **108** / **2,176** / **435**  | 159 / 2,894 / 640   | 359 / 9,049 / 1,451  | 364 / 7,592 / 1,471 | 251 / 3,373 / 1,015 | refused                       | refused            | 173 / 3,396 / 699         |
| top-1k, 2,054 responses                  | head | **152** / **2,899** / **612**  | 167 / 3,558 / 673   | 519 / 13,226 / 2,097 | 475 / 8,828 / 1,916 | 334 / 4,657 / 1,349 | refused                       | 230 / 4,554 / 931  | 237 / 4,835 / 958         |
| tiny requests, 38 B                      | head | 11.9 / 361 / 44.8              | 10.6 / 294 / 41.3   | 14.6 / 426 / 55.7    | 36.8 / 900 / 149    | 14.1 / 409 / 53.1   | **5.86** / **198** / **22.5** | 12.9 / 419 / 48.7  | 14.2 / 463 / 53.2         |
| requests of 20 fields of 128 B           | head | **182** / **3,752** / **736**  | 264 / 4,212 / 1,068 | 593 / 17,692 / 2,400 | 336 / 9,210 / 1,357 | 244 / 5,404 / 988   | 1,425 / 5,337 / 5,759         | refused            | 235 / 5,438 / 949         |

| HPACK decoded: ns / instructions / cycles | per     | HTTPBytes                       | cursed-http         | ls-hpack                           | nghttp2                             | loona-hpack                                | httlib-hpack                           |
|-------------------------------------------|---------|--------------------------------:|--------------------:|-----------------------------------:|------------------------------------:|-------------------------------------------:|---------------------------------------:|
| 401 requests                              | section | **233** / **2,748** / **940**   | 312 / 3,944 / 1,260 | 416 / 5,224 / 1,683 (0.35 mallocs) | 562 / 6,014 / 2,270 (2.39 mallocs)  | 39,024 / 540,231 / 157,734 (124 mallocs)   | 1,675 / 26,515 / 6,765 (43.0 mallocs)  |
| 383 responses                             | section | **399** / **4,947** / **1,613** | 549 / 7,086 / 2,219 | 735 / 8,929 / 2,968 (4.09 mallocs) | 979 / 11,001 / 3,954 (9.64 mallocs) | 93,276 / 1,226,449 / 377,322 (330 mallocs) | 2,594 / 42,768 / 10,487 (67.6 mallocs) |
| story 30, 646 responses                   | section | **229** / **3,398** / **927**   | 321 / 4,964 / 1,297 | 427 / 6,363 / 1,727 (3.07 mallocs) | 545 / 7,498 / 2,197 (7.68 mallocs)  | 67,094 / 888,339 / 263,898 (273 mallocs)   | 1,529 / 27,546 / 6,177 (56.5 mallocs)  |

| HPACK encoded: ns / instructions / cycles | per     | HTTPBytes from text             | HTTPBytes, store made too | HTTPBytes, names identified before (not ranked) | nghttp2                             | cursed-http          | ls-hpack                            | loona-hpack                         | httlib-hpack                           |
|-------------------------------------------|---------|--------------------------------:|--------------------------:|------------------------------------------------:|------------------------------------:|---------------------:|------------------------------------:|------------------------------------:|---------------------------------------:|
| 401 requests                              | section | **193** / **5,016** / **735**   | 417 / 9,935 / 1,648       | 160 / 4,145 / 628                               | 297 / 6,528 / 1,155 (1.71 mallocs)  | 423 / 7,421 / 1,704  | 385 / 7,307 / 1,555 (2.34 mallocs)  | 543 / 12,685 / 2,194 (0.02 mallocs) | 1,864 / 40,212 / 7,523 (38.9 mallocs)  |
| 383 responses                             | section | **325** / **7,804** / **1,269** | 590 / 13,771 / 2,354      | 283 / 6,608 / 1,095                             | 724 / 13,858 / 2,892 (9.87 mallocs) | 658 / 10,452 / 2,659 | 620 / 10,675 / 2,494 (4.99 mallocs) | 863 / 20,333 / 3,479 (0.09 mallocs) | 2,669 / 59,569 / 10,770 (60.1 mallocs) |
| story 30, 646 responses                   | section | **239** / **5,597** / **925**   | 481 / 10,735 / 1,889      | 201 / 4,700 / 789                               | 521 / 9,491 / 2,098 (7.44 mallocs)  | 453 / 7,494 / 1,828  | 449 / 7,796 / 1,809 (4.54 mallocs)  | 969 / 21,323 / 3,897 (0.09 mallocs) | 2,649 / 54,882 / 10,672 (50.8 mallocs) |

| HTTP/2 client: ns / instructions / cycles | per         | HTTPBytes                     | nghttp2                            | cursed-http                   | h2                                    |
|-------------------------------------------|-------------|------------------------------:|-----------------------------------:|------------------------------:|--------------------------------------:|
| 1,000 exchanges                           | exchange    | 178 / 4,625 / 692             | 366 / 7,998 / 1,481 (7.00 mallocs) | **172** / **3,899** / **690** | 1,050 / 20,875 / 4,074 (10.0 mallocs) |
| 16 MB received                            | 16 KB frame | 6.97 / 156 / 26.3             | 19.3 / 531 / 74.4                  | **6.61** / **148** / **25.1** | 543 / 8,241 / 2,192 (3.00 mallocs)    |
| 16 MB sent                                | 16 KB frame | **11.8** / **336** / **44.4** | 24.6 / 620 / 93.3 (0.01 mallocs)   | 231 / 3,243 / 933             | 164 / 3,835 / 630 (0.01 mallocs)      |

| Chunked body, 1 MB: ns / instructions / cycles | per   | HTTPBytes                      | llhttp            | httparse's sizes           | picohttpparser (copies) | cursed-http (copies) | verilith-http (copies) |
|------------------------------------------------|-------|-------------------------------:|------------------:|---------------------------:|------------------------:|---------------------:|-----------------------:|
| chunks of 64 B                                 | chunk | **1.59** / **49.0** / **6.02** | 6.95 / 162 / 28.0 | 3.47 / 86.0 / 14.0         | 5.82 / 158 / 22.5       | 4.79 / 160 / 18.0    | 17.0 / 300 / 67.6      |
| chunks of 1 KB                                 | chunk | **1.89** / **49.6** / **7.06** | 7.33 / 185 / 29.4 | 4.99 / 104 / 20.1          | 31.3 / 529 / 124        | 13.7 / 346 / 53.0    | 37.2 / 694 / 150       |
| chunks of 4 KB                                 | chunk | **1.63** / **51.2** / **6.39** | 8.04 / 210 / 32.4 | 5.51 / 123 / 22.3          | 115 / 1,697 / 462       | 56.7 / 934 / 227     | 118 / 1,886 / 477      |
| chunks of 16 B to 4 KB, varied                 | chunk | 7.03 / **89.0** / 28.4         | 20.1 / 175 / 81.3 | **5.15** / 96.7 / **20.6** | 19.4 / 345 / 78.5       | 13.0 / 256 / 52.0    | 33.0 / 500 / 133       |

| QPACK decoded: ns / instructions / cycles | per     | HTTPBytes                       | cursed-http            | ls-qpack                            | nghttp3                               | quiche                                |
|-------------------------------------------|---------|--------------------------------:|-----------------------:|------------------------------------:|--------------------------------------:|--------------------------------------:|
| 401 requests, static                      | section | **463** / **5,749** / **1,869** | 735 / 8,454 / 2,973    | 718 / 9,214 / 2,900                 | 1,439 / 12,757 / 5,811 (8.55 mallocs) | 1,650 / 23,652 / 6,667 (26.8 mallocs) |
| 383 responses, static                     | section | **714** / **8,338** / **2,889** | 1,043 / 11,380 / 4,219 | 1,089 / 12,332 / 4,398              | 2,115 / 18,214 / 8,556 (12.8 mallocs) | 2,339 / 32,237 / 9,451 (32.8 mallocs) |
| 401 requests, 4 KB table                  | section | **219** / **2,959** / **885**   | 319 / 3,958 / 1,288    | 405 / 5,236 / 1,630 (0.26 mallocs)  | 612 / 6,123 / 2,474 (2.32 mallocs)    |                                       |
| 383 responses, 4 KB table                 | section | **225** / **3,489** / **908**   | 390 / 5,243 / 1,572    | 522 / 6,471 / 2,112 (0.83 mallocs)  | 676 / 7,606 / 2,733 (4.36 mallocs)    |                                       |
| fb-resp-hq by nghttp3, 4 KB table         | section | **511** / **6,361** / **2,067** | 783 / 9,204 / 3,160    | 901 / 10,728 / 3,632 (3.05 mallocs) | 1,467 / 13,699 / 5,918 (10.2 mallocs) |                                       |

| QPACK encoded: ns / instructions / cycles | per     | HTTPBytes from text              | HTTPBytes, names identified before (not ranked) | cursed-http          | ls-qpack                              | nghttp3                             | quiche               |
|-------------------------------------------|---------|---------------------------------:|------------------------------------------------:|---------------------:|--------------------------------------:|------------------------------------:|---------------------:|
| 401 requests, static                      | section | **290** / **7,322** / **1,092**  | 270 / 6,993 / 1,036                             | 365 / 8,185 / 1,450  | 628 / 13,675 / 2,507 (0.01 mallocs)   | 445 / 10,570 / 1,723                | 463 / 10,647 / 1,765 |
| 383 responses, static                     | section | **426** / **10,653** / **1,639** | 390 / 10,140 / 1,526                            | 595 / 11,805 / 2,383 | 864 / 18,614 / 3,442 (0.01 mallocs)   | 677 / 15,286 / 2,582                | 730 / 16,278 / 2,754 |
| 401 requests, 4 KB table                  | section | **220** / **5,375** / **852**    | 204 / 5,043 / 796                               | 410 / 7,276 / 1,654  | 1,402 / 22,980 / 5,640 (0.30 mallocs) | 380 / 8,756 / 1,477 (4.58 mallocs)  |                      |
| 383 responses, 4 KB table                 | section | **294** / **6,863** / **1,170**  | 266 / 6,348 / 1,069                             | 631 / 10,166 / 2,548 | 2,380 / 37,008 / 9,549 (0.83 mallocs) | 518 / 11,102 / 2,072 (5.65 mallocs) |                      |

| HTTP/3 client: ns / instructions / cycles | per         | HTTPBytes                     | nghttp3                             |
|-------------------------------------------|-------------|------------------------------:|------------------------------------:|
| 1,000 exchanges                           | exchange    | **203** / **5,345** / **794** | 454 / 10,134 / 1,802 (8.00 mallocs) |
| 1,000 exchanges, table                    | exchange    | **214** / **5,294** / **818** | 405 / 8,796 / 1,588 (5.00 mallocs)  |
| 16 MB received                            | 16 KB frame | **5.01** / **110** / **20.2** | 9.14 / 199 / 35.4                   |
| 16 MB sent                                | 16 KB frame | **17.6** / **454** / **69.0** | 47.3 / 1,137 / 182 (0.01 mallocs)   |

| Field values and URLs: ns / instructions / cycles                                             | per   | HTTPBytes                                   | httpdate         | ada                               | url                                | cookie              | sfv                              |
|-----------------------------------------------------------------------------------------------|-------|--------------------------------------------:|-----------------:|----------------------------------:|-----------------------------------:|--------------------:|---------------------------------:|
| dates read (Date, Last-Modified)                                                              | date  | **8.73** / **222** / **34.0**               | 35.1 / 798 / 141 |                                   |                                    |                     |                                  |
| dates written                                                                                 | date  | **13.2** / **320** / **53.1**               | 26.4 / 567 / 105 |                                   |                                    |                     |                                  |
| URLs of requests (ada and url normalize by WHATWG; HTTPURL follows curl's rules, and doesn't) | URL   | **36.6** / **835** / **148** (0.35 mallocs) |                  | 49.8 / 1,064 / 201 (0.81 mallocs) | 414 / 8,585 / 1,675 (1.00 mallocs) |                     |                                  |
| cookies (Cookie)                                                                              | field | **60.2** / **1,328** / **244**              |                  |                                   |                                    | 266 / 4,435 / 1,070 |                                  |
| Priority                                                                                      | field | **12.8** / **345** / **50.2**               |                  |                                   |                                    |                     | 17.2 / 420 / 69.1                |
| dictionary of 6 members                                                                       | field | **98.2** / **2,525** / **383**              |                  |                                   |                                    |                     | 154 / 3,835 / 605 (1.00 mallocs) |
| list of 5 members                                                                             | field | **67.5** / **1,669** / **271**              |                  |                                   |                                    |                     | 102 / 2,387 / 412                |


## 2026-12-28: Rust 1.101 for 1.100.1 changes nothing (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4.1)

The program as recorded below against one built again with everything as it is today (Rust 1.101.0; nghttp3 1.20.0 and the rest were current already), in turn (old, new, new, old), the better of each one's two runs, by cycles:

- **HTTPBytes and the C, C++, and Zig libraries** are within 0.4% in every table (cursed-http's HTTP/2 client 1.3%, llhttp's chunked bodies 1.4%).
- **The Rust ones** are within 1.6%, both ways, but for loona-hpack, whose decoder is 4.6% faster over the three rows (166 K -> 156 K cycles for the 401 requests, 388 K -> 359 K for the 383 responses; HTTPBytes needs about 1 K and
  1.7 K), and sfv, 2.7% slower.

No place in any row changes, so the tables below stand.

## 2026-12-27: after the pass over HTTPBytes (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 9 falling to 3, nothing else of ours running)

HTTPBytes is first in every row but those below. What was done, and the cycles before it: `../HTTPBytes/RESULTS.md`, "every hot path against the fastest libraries".

picohttpparser dd573d8, llhttp 9.5.0, cursed-http 5e10ca8, httparse 1.10.1, hparse 4fb3d83, verilith-http 0.1.0; ls-hpack 604c00f, nghttp2 1.72.0, loona-hpack 0.4.3, httlib-hpack 0.1.3; ls-qpack 2.7.1, nghttp3 1.20.0, quiche 0.30.2; h2 0.4.21; httpdate 1.0.4, ada 4.1.1, url 2.5.9, cookie 0.18.4, sfv 0.17.0. C and C++ with `-O3 -mcpu=apple-m1 -DNDEBUG`, Rust with `target-cpu=native`, fat LTO, one codegen unit, and `panic = "abort"`, Zig with `-OReleaseFast -mcpu=native`.

| HTTP/1 heads: ns / instructions / cycles | per  | HTTPBytes                      | cursed-http         | picohttpparser       | llhttp              | httparse            | hparse                        | verilith-http       | verilith-http as httparse |
|------------------------------------------|------|-------------------------------:|--------------------:|---------------------:|--------------------:|--------------------:|------------------------------:|--------------------:|--------------------------:|
| 401 requests, 232 KB                     | head | **69.6** / **1,160** / **222** | 102 / 1,376 / 327   | 222 / 4,555 / 714    | 219 / 3,950 / 696   | 147 / 1,792 / 468   | 319 / 1,320 / 1,030           | 97.0 / 1,576 / 312  | 110 / 1,739 / 349         |
| 383 responses, 365 KB                    | head | **116** / **1,895** / **369**  | 136 / 2,387 / 436   | 338 / 6,995 / 1,080  | 342 / 6,260 / 1,087 | 240 / 2,959 / 773   | 598 / 2,352 / 1,931           | 175 / 2,932 / 565   | 187 / 3,147 / 601         |
| top-1k, 3,533 requests                   | head | **184** / **2,176** / **587**  | 259 / 2,894 / 820   | 507 / 9,049 / 1,624  | 486 / 7,592 / 1,550 | 365 / 3,372 / 1,178 | refused                       | refused             | 279 / 3,396 / 896         |
| top-1k, 2,054 responses                  | head | **286** / **2,899** / **921**  | 308 / 3,558 / 991   | 775 / 13,226 / 2,498 | 653 / 8,829 / 2,106 | 526 / 4,657 / 1,696 | refused                       | 432 / 4,554 / 1,392 | 449 / 4,835 / 1,446       |
| tiny requests, 38 B                      | head | 15.8 / 361 / 50.3              | 16.3 / 294 / 52.3   | 17.9 / 426 / 57.5    | 49.3 / 900 / 159    | 21.9 / 408 / 70.4   | **12.7** / **198** / **40.8** | 22.0 / 419 / 70.9   | 23.9 / 463 / 77.0         |
| requests of 20 fields of 128 B           | head | **238** / **3,752** / **767**  | 352 / 4,212 / 1,136 | 823 / 17,692 / 2,655 | 435 / 9,210 / 1,394 | 317 / 5,403 / 1,019 | 1,773 / 5,337 / 5,719         | refused             | 310 / 5,438 / 1,000       |

| HPACK decoded: ns / instructions / cycles | per     | HTTPBytes                       | cursed-http         | ls-hpack                           | nghttp2                               | loona-hpack                                 | httlib-hpack                           |
|-------------------------------------------|---------|--------------------------------:|--------------------:|-----------------------------------:|--------------------------------------:|--------------------------------------------:|---------------------------------------:|
| 401 requests                              | section | **306** / **2,745** / **989**   | 400 / 3,944 / 1,292 | 530 / 5,233 / 1,712 (0.35 mallocs) | 738 / 6,014 / 2,381 (2.39 mallocs)    | 45,320 / 537,940 / 146,251 (124 mallocs)    | 2,353 / 26,220 / 7,592 (43.0 mallocs)  |
| 383 responses                             | section | **528** / **4,923** / **1,705** | 738 / 7,086 / 2,383 | 921 / 8,929 / 2,972 (4.09 mallocs) | 1,306 / 11,005 / 4,215 (9.64 mallocs) | 107,992 / 1,221,680 / 338,719 (330 mallocs) | 3,645 / 42,277 / 11,764 (67.6 mallocs) |
| story 30, 646 responses                   | section | **311** / **3,379** / **1,004** | 444 / 4,964 / 1,432 | 563 / 6,369 / 1,817 (3.07 mallocs) | 722 / 7,495 / 2,328 (7.68 mallocs)    | 73,976 / 883,863 / 238,769 (273 mallocs)    | 2,156 / 27,111 / 6,961 (56.5 mallocs)  |

| HPACK encoded: ns / instructions / cycles | per     | HTTPBytes                       | HTTPBytes from text | HTTPBytes, store made too | nghttp2                             | cursed-http          | ls-hpack                            | loona-hpack                           | httlib-hpack                           |
|-------------------------------------------|---------|--------------------------------:|--------------------:|--------------------------:|------------------------------------:|---------------------:|------------------------------------:|--------------------------------------:|---------------------------------------:|
| 401 requests                              | section | **203** / **4,128** / **655**   | 239 / 4,999 / 761   | 525 / 9,918 / 1,662       | 405 / 6,528 / 1,284 (1.71 mallocs)  | 607 / 7,421 / 1,958  | 527 / 7,297 / 1,701 (2.34 mallocs)  | 683 / 12,686 / 2,204 (0.02 mallocs)   | 2,524 / 39,944 / 8,148 (38.9 mallocs)  |
| 383 responses                             | section | **354** / **6,557** / **1,143** | 408 / 7,753 / 1,315 | 737 / 13,720 / 2,380      | 994 / 13,848 / 3,193 (9.87 mallocs) | 938 / 10,452 / 3,027 | 846 / 10,675 / 2,731 (4.99 mallocs) | 1,067 / 20,331 / 3,442 (0.09 mallocs) | 3,577 / 59,139 / 11,545 (60.1 mallocs) |
| story 30, 646 responses                   | section | **270** / **4,657** / **871**   | 313 / 5,554 / 1,010 | 609 / 10,691 / 1,959      | 743 / 9,493 / 2,400 (7.44 mallocs)  | 689 / 7,494 / 2,222  | 647 / 7,795 / 2,090 (4.54 mallocs)  | 1,186 / 21,322 / 3,829 (0.09 mallocs) | 3,579 / 54,486 / 11,550 (50.8 mallocs) |

| HTTP/2 client: ns / instructions / cycles | per         | HTTPBytes                     | nghttp2                            | cursed-http                   | h2                                    |
|-------------------------------------------|-------------|------------------------------:|-----------------------------------:|------------------------------:|--------------------------------------:|
| 1,000 exchanges                           | exchange    | **219** / 4,758 / **699**     | 447 / 7,998 / 1,420 (7.00 mallocs) | 235 / **3,903** / 755         | 1,371 / 20,738 / 4,391 (10.0 mallocs) |
| 16 MB received                            | 16 KB frame | 8.51 / 154 / 27.5             | 24.0 / 531 / 77.4                  | **8.46** / **148** / **27.3** | 740 / 8,363 / 2,374 (3.00 mallocs)    |
| 16 MB sent                                | 16 KB frame | **15.4** / **334** / **49.6** | 30.0 / 620 / 96.7 (0.01 mallocs)   | 325 / 3,243 / 1,037           | 226 / 3,775 / 730 (0.01 mallocs)      |

| Chunked body, 1 MB: ns / instructions / cycles | per   | HTTPBytes                      | llhttp            | httparse's sizes           | picohttpparser (copies) | verilith-http (copies) |
|------------------------------------------------|-------|-------------------------------:|------------------:|---------------------------:|------------------------:|-----------------------:|
| chunks of 64 B                                 | chunk | **2.11** / **49.0** / **6.82** | 8.36 / 162 / 26.9 | 5.04 / 86.0 / 16.3         | 7.39 / 158 / 23.7       | 20.5 / 300 / 66.2      |
| chunks of 1 KB                                 | chunk | **2.61** / **49.6** / **8.42** | 8.86 / 185 / 28.4 | 7.32 / 104 / 23.6          | 38.5 / 529 / 123        | 46.7 / 694 / 149       |
| chunks of 4 KB                                 | chunk | **2.27** / **51.2** / **7.32** | 9.75 / 210 / 31.5 | 6.90 / 123 / 22.3          | 142 / 1,697 / 458       | 153 / 1,886 / 494      |
| chunks of 16 B to 4 KB, varied                 | chunk | 11.0 / **89.0** / 35.4         | 24.4 / 175 / 78.7 | **10.7** / 96.7 / **34.4** | 27.4 / 345 / 88.4       | 43.1 / 500 / 139       |

| QPACK decoded: ns / instructions / cycles | per     | HTTPBytes                       | cursed-http            | ls-qpack                              | nghttp3                               | quiche                                |
|-------------------------------------------|---------|--------------------------------:|-----------------------:|--------------------------------------:|--------------------------------------:|--------------------------------------:|
| 401 requests, static                      | section | **609** / **5,741** / **1,965** | 989 / 8,454 / 3,193    | 937 / 9,214 / 3,024                   | 1,833 / 12,752 / 5,915 (8.55 mallocs) | 2,120 / 23,519 / 6,842 (26.8 mallocs) |
| 383 responses, static                     | section | **948** / **8,327** / **3,059** | 1,377 / 11,379 / 4,443 | 1,385 / 12,331 / 4,468                | 2,674 / 18,250 / 8,631 (12.8 mallocs) | 3,004 / 32,106 / 9,697 (32.8 mallocs) |
| 401 requests, 4 KB table                  | section | **288** / **2,956** / **929**   | 411 / 3,958 / 1,325    | 536 / 5,243 / 1,731 (0.26 mallocs)    | 807 / 6,133 / 2,603 (2.32 mallocs)    |                                       |
| 383 responses, 4 KB table                 | section | **311** / **3,481** / **1,003** | 523 / 5,243 / 1,688    | 666 / 6,475 / 2,149 (0.83 mallocs)    | 929 / 7,609 / 2,998 (4.36 mallocs)    |                                       |
| fb-resp-hq by nghttp3, 4 KB table         | section | **694** / **6,340** / **2,241** | 1,068 / 9,204 / 3,445  | 1,179 / 10,746 / 3,807 (3.05 mallocs) | 2,003 / 13,717 / 6,464 (10.2 mallocs) |                                       |

| QPACK encoded: ns / instructions / cycles | per     | HTTPBytes                        | HTTPBytes from text  | cursed-http          | ls-qpack                              | nghttp3                             | quiche               |
|-------------------------------------------|---------|---------------------------------:|---------------------:|---------------------:|--------------------------------------:|------------------------------------:|---------------------:|
| 401 requests, static                      | section | **344** / **6,993** / **1,111**  | 358 / 7,322 / 1,157  | 457 / 8,185 / 1,475  | 797 / 13,675 / 2,574 (0.01 mallocs)   | 580 / 10,571 / 1,872                | 577 / 10,658 / 1,863 |
| 383 responses, static                     | section | **506** / **10,140** / **1,635** | 535 / 10,653 / 1,727 | 743 / 11,805 / 2,395 | 1,092 / 18,614 / 3,525 (0.01 mallocs) | 864 / 15,286 / 2,786                | 874 / 16,290 / 2,819 |
| 401 requests, 4 KB table                  | section | **247** / **5,022** / **797**    | 263 / 5,354 / 850    | 589 / 7,276 / 1,901  | 1,802 / 22,992 / 5,818 (0.30 mallocs) | 506 / 8,756 / 1,633 (4.58 mallocs)  |                      |
| 383 responses, 4 KB table                 | section | **339** / **6,313** / **1,095**  | 370 / 6,828 / 1,195  | 897 / 10,166 / 2,894 | 2,996 / 37,048 / 9,670 (0.83 mallocs) | 670 / 11,104 / 2,160 (5.65 mallocs) |                      |

| HTTP/3 client: ns / instructions / cycles | per         | HTTPBytes                     | nghttp3                             |
|-------------------------------------------|-------------|------------------------------:|------------------------------------:|
| 1,000 exchanges                           | exchange    | **261** / **5,583** / **842** | 547 / 10,134 / 1,767 (8.00 mallocs) |
| 1,000 exchanges, table                    | exchange    | **270** / **5,563** / **871** | 482 / 8,787 / 1,555 (5.00 mallocs)  |
| 16 MB received                            | 16 KB frame | **9.75** / **109** / **31.5** | 11.5 / 199 / 37.1                   |
| 16 MB sent                                | 16 KB frame | **24.5** / **563** / **79.0** | 60.6 / 1,136 / 196 (0.01 mallocs)   |

| Field values and URLs: ns / instructions / cycles | per   | HTTPBytes                                   | httpdate         | ada                               | url                                | cookie              | sfv                              |
|---------------------------------------------------|-------|--------------------------------------------:|-----------------:|----------------------------------:|-----------------------------------:|--------------------:|---------------------------------:|
| dates read (Date, Last-Modified)                  | date  | **11.7** / **222** / **37.6**               | 51.3 / 766 / 166 |                                   |                                    |                     |                                  |
| dates written                                     | date  | **18.7** / **320** / **60.3**               | 34.6 / 542 / 112 |                                   |                                    |                     |                                  |
| URLs of requests                                  | URL   | **49.2** / **835** / **159** (0.35 mallocs) |                  | 74.5 / 1,063 / 241 (0.81 mallocs) | 543 / 8,576 / 1,751 (1.00 mallocs) |                     |                                  |
| cookies (Cookie)                                  | field | **101** / **1,328** / **326**               |                  |                                   |                                    | 383 / 4,299 / 1,236 |                                  |
| Priority                                          | field | **16.7** / **345** / **54.1**               |                  |                                   |                                    |                     | 21.1 / 420 / 68.1                |
| dictionary of 6 members                           | field | **126** / **2,525** / **406**               |                  |                                   |                                    |                     | 190 / 3,831 / 613 (1.00 mallocs) |
| list of 5 members                                 | field | **91.5** / **1,669** / **295**              |                  |                                   |                                    |                     | 123 / 2,387 / 397                |

### Where HTTPBytes isn't first

| Row | HTTPBytes, cycles | First, cycles | Why |
|---|--:|---|---|
| Tiny requests, 38 B | 50.3 | hparse 40.8 | hparse checks less (below); HTTPBytes is first of those that check as much. |
| HTTP/2 client, 16 MB received | 27.5 | cursed-http 27.3 | Level: 154 instructions a frame against 148. |
| HTTP/2 client, 1,000 exchanges | **699** | cursed-http 755 | First in time and cycles, with 4,758 instructions against 3,903: the fields come out one event at a time. |
| Chunked body, varied sizes | 35.4 | httparse 34.4 | httparse's is a loop over its size parser, without a decoder's state, limits, or trailers. Of the decoders HTTPBytes is first by a factor of two. |
| HPACK encoded, "store made too" | 1,662 (requests) | nghttp2 1,284 | That row makes an `HTTPFieldStore` for each section first. Whoever has text uses `encode(stream:into:instructions:fields:)`, which is the row "from text": 761. |

### What each does and doesn't

- **HTTP/1 heads.** All find the same fields. HTTPBytes, cursed-http, picohttpparser, httparse, and llhttp check characters; HTTPBytes also has limits on the head and the target's length (raised for top-1k's requests, one of which has a target of 57 KB), the others only on the count of fields. llhttp gives the method as a number and calls back for each piece. hparse knows nine methods and gives the rest as unknown, checks little of names, refuses tabs in values and leaves spaces at their ends (it refuses 3 of top-1k's requests and 7 of its responses); its 16-byte steps each wait for the last one's result, about one instruction a cycle on long fields. It's built from a copy with `std.meta.Int` changed to `@Int`, which Zig 0.17 needs. verilith-http's own interface also decides the body's framing, and refuses a request without `Host` (all of the 20-field ones, one of top-1k's); its copy of httparse's interface doesn't.
- **Tiny requests and 20 fields** are one head a thousand times over: everyone's branches are predicted.
- **Chunked.** httparse has no body decoder: the row is a loop over `parse_chunk_size` that checks the line ends, with no limits, no trailers, and no state for a body in pieces. picohttpparser and verilith-http decode in place, so theirs includes the copy of the body that a benchmark needs. llhttp's includes a response's 47-byte head.
- **HPACK and QPACK decoded.** HTTPBytes and cursed-http check fields' characters. ls-hpack, nghttp2's inflater, loona-hpack, httlib-hpack, and quiche check nothing here (nghttp2's session does, in the HTTP/2 rows). loona-hpack looks each code of Huffman's up in a hash table, and that's its time. Everyone starts each corpus with an empty table: HTTPBytes by resetting its coder, the others by making or initializing one.
- **HPACK and QPACK encoded.** HTTPBytes' own row starts from an `HTTPFieldStore`, which knows its names, as its benchmarks do; "from text" writes field by field from the text the others are given, and "store made too" makes a store from it first. nghttp2 and nghttp3 are given arrays of fields made beforehand. loona-hpack doesn't use Huffman's code, and httlib-hpack takes only vectors, whose making is counted. Sizes aren't the same with a table: 53,137 bytes for the responses by QPACK against cursed-http's 77,790, nghttp3's 61,806, and ls-qpack's 53,087; 51,813 for the requests by HPACK (nghttp2 and cursed-http the same) against ls-hpack's 61,097 and loona-hpack's 195,018.
- **quiche's QPACK** is its module alone, without the crate, which would build BoringSSL: `Header` and `NameValue` are copied beside it. It has no dynamic table.
- **HTTP/2 connections.** All are given the same bytes and the same windows (32 MB and 64 MB), but cursed-http's connection window is fixed at 16 MB, so it opens it more often. h2's futures are polled by hand, with a waker that does nothing; it copies what it receives into its own buffer, and its fields into a `HeaderMap`. cursed-http copies the body it sends; the others send the caller's.
- **URLs.** ada and `url` follow WHATWG and write a normal form; `HTTPURL` follows curl's rules and leaves the host's case. These 3,934 (`https://`, `Host`, and target of the corpora's requests) are read alike by all three.
- **Cookies** are the 790 of 818 that `cookie` and HTTPBytes read alike. **Dates** are 3,343 that both read, of 3,375. `httpdate` takes and gives a `SystemTime`.
- **Structured Fields.** sfv through its visitors, which collect nothing; it decodes byte sequences, which HTTPBytes leaves until asked, so the dictionary's row has an allocation for it.

### Left out

cursed-http's decoder of chunked bodies (in the rows since 2026-12-30, after these tables) and its HTTP/3 client, quiche's connection (it needs BoringSSL), and servers of any kind.
