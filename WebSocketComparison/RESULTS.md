# Results

## 2026-12-31: everyone again, on the M3 Ultra (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2.7)

`./compare --rounds 3`, two passes, the best of each pass's rounds; the first is shown (of 805 figures 789 are within 10% of the second's, 760 within 5%). The versions are those of the 28th. What it says is what it said on the M1 Max ("What we lose, and why" below holds for each row lost), with times mostly 15 to 50% lower for everybody, and these differences:

- **Over TLS with one small message in flight our clients aren't the cheapest any more.** Twelve rounds in turn: 7.80 µs of CPU, fastwebsockets 7.40, tokio-websockets 7.48 (on the M1 Max 9.1, 11.2, and 11.9), and 3% fewer messages a second. Ours still needs the fewest
  instructions (56 K; 59 and 60 K). 85% of its time is `recvfrom` and `sendto`; of the 1.2 µs that are its own, exclusivity checks on `SecureState` are a tenth. With 64 in flight ours needs 0.14 µs to their 2.8 (tokio-tungstenite, next, 0.26), and 1 MB costs it 16% less than anybody.
- **uWebSockets' server uses 6 to 7% less CPU for an echo** with one message in flight (6.0 µs to 6.4), 2 to 7% less at 1,000 connections, and the same with 64 in flight. For 1 MB ours uses 14% less.
- An idle connection takes 1.1 KB, uWebSockets' 0.2, the others' 6 to 144.
- In memory ours is the fastest in 26 of 40 rows (22 then).

### In memory, 2026-12-31

In memory: ns and (instructions) a message. Of a server's sends, HTTPBytes in place, fastwebsockets, and tokio-websockets leave the payload where it is (a header and a reference); the others copy it.

| Work | Size | HTTPBytes | HTTPBytes, in place | uWebSockets | sockudo-ws | fastwebsockets | tungstenite | tokio-websockets | ws (Node) |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| client receives, binary | 16 B | 2.4 (36.0) | | **2.0** (49.0) | 9.3 (180) | 16.9 (366) | 14.3 (334) | 26.2 (335) | 97.9 |
| client receives, binary | 125 B | 2.4 (36.0) | | **2.1** (49.0) | 9.6 (180) | 18.8 (399) | 17.6 (374) | 31.8 (359) | 92.5 |
| client receives, binary | 1 KB | 2.7 (46.0) | | **2.1** (59.0) | 9.5 (192) | 45.0 (778) | 67.9 (736) | 42.0 (599) | 181 |
| client receives, binary | 16 KB | **2.2** (74.0) | | 2.9 (86.0) | 10.6 (237) | 329 (5113) | 1442 (7483) | 254 (3629) | 181 |
| client receives, binary | 1 MB | 13.1 (879) | | **5.2** (594) | 31.2 (1137) | 42.4 K (464.3 K) | 22.8 K (287.6 K) | 17.3 K (198.0 K) | 1471 |
| client receives, text | 16 B | 3.0 (88.0) | | **2.5** (78.0) | 11.9 (284) | 19.8 (471) | 17.6 (440) | 27.6 (479) | 108 |
| client receives, text | 125 B | **3.8** (82.0) | | 6.8 (189) | 11.9 (275) | 23.7 (497) | 22.5 (541) | 30.4 (497) | 111 |
| client receives, text | 1 KB | **9.5** (248) | | 25.8 (718) | 17.3 (393) | 51.5 (982) | 63.3 (1325) | 45.9 (872) | 151 |
| client receives, text | 16 KB | **152** (2916) | | 390 (10.3 K) | 167 (3078) | 466 (7957) | 998 (15.8 K) | 374 (6511) | 309 |
| client receives, text | 1 MB | **9557** (173.0 K) | | 24.6 K (656.0 K) | 10.0 K (181.4 K) | 60.1 K (752.3 K) | 37.9 K (811.9 K) | 23.5 K (378.3 K) | 11.9 K |
| server receives, binary | 16 B | 3.0 (64.0) | | **2.2** (81.0) | 11.2 (266) | 22.1 (476) | 17.9 (450) | 27.6 (460) | 157 |
| server receives, binary | 125 B | 3.8 (82.0) | | **3.4** (87.0) | 13.9 (329) | 27.7 (566) | 22.3 (531) | 30.3 (532) | 161 |
| server receives, binary | 1 KB | 19.3 (253) | | **19.0** (288) | 31.3 (518) | 64.0 (1027) | 56.3 (957) | 54.0 (976) | 205 |
| server receives, binary | 16 KB | **244** (2569) | | 290 (3195) | 256 (3273) | 586 (7767) | 872 (10.1 K) | 528 (8819) | 504 |
| server receives, binary | 1 MB | **15.2 K** (156.7 K) | | 16.4 K (197.2 K) | 15.3 K (181.5 K) | 29.3 K (363.4 K) | 35.6 K (451.5 K) | 29.9 K (525.9 K) | 25.1 K |
| server receives, text | 16 B | **2.5** (78.0) | | 3.2 (108) | 15.7 (370) | 28.7 (581) | 22.6 (556) | 28.9 (602) | 171 |
| server receives, text | 125 B | **4.0** (115) | | 7.7 (225) | 16.6 (424) | 34.6 (664) | 30.0 (698) | 33.6 (667) | 173 |
| server receives, text | 1 KB | **19.3** (316) | | 36.1 (945) | 36.7 (719) | 67.0 (1231) | 72.9 (1502) | 61.9 (1232) | 217 |
| server receives, text | 16 KB | **244** (3532) | | 669 (13.5 K) | 354 (6114) | 681 (10.6 K) | 1178 (18.3 K) | 631 (11.7 K) | 598 |
| server receives, text | 1 MB | **15.2 K** (218.1 K) | | 40.6 K (852.6 K) | 25.2 K (361.7 K) | 38.7 K (543.7 K) | 53.9 K (975.9 K) | 40.1 K (706.2 K) | 34.0 K |
| client sends, binary | 16 B | **2.2** (72.0) | | 7.9 (216) | 3.5 (118) | 36.3 (1038) | 22.9 (550) | 23.3 (671) | 72.6 |
| client sends, binary | 125 B | **4.0** (95.0) | | 42.0 (1220) | 4.5 (152) | 41.8 (1148) | 26.5 (618) | 29.6 (810) | 82.6 |
| client sends, binary | 1 KB | **19.5** (283) | | 314 (9477) | 19.7 (286) | 74.5 (1878) | 46.5 (891) | 59.6 (1438) | 127 |
| client sends, binary | 16 KB | **242** (2586) | | 4926 (150.6 K) | 286 (2472) | 366 (6895) | 472 (6195) | 471 (9379) | 592 |
| client sends, binary | 1 MB | 20.6 K (156.4 K) | | 365.1 K (10682.9 K) | 23.8 K (148.1 K) | 27.3 K (363.6 K) | 28.2 K (361.6 K) | 28.5 K (527.3 K) | **16.3 K** |
| client sends, text | 16 B | **2.3** (72.0) | | 7.6 (216) | 3.5 (118) | 37.0 (1025) | 22.6 (544) | 23.5 (671) | 75.6 |
| client sends, text | 125 B | **4.1** (95.0) | | 41.9 (1220) | 4.6 (153) | 41.6 (1135) | 26.6 (612) | 29.8 (810) | 86.0 |
| client sends, text | 1 KB | **19.5** (283) | | 303 (9477) | 19.7 (286) | 75.4 (1865) | 46.4 (885) | 60.0 (1438) | 107 |
| client sends, text | 16 KB | **242** (2586) | | 4836 (150.6 K) | 286 (2472) | 365 (6932) | 533 (6189) | 470 (9379) | 1079 |
| client sends, text | 1 MB | 20.6 K (156.4 K) | | 368.2 K (10682.9 K) | 23.8 K (148.1 K) | 27.3 K (363.6 K) | 28.1 K (361.6 K) | 28.4 K (527.3 K) | **18.8 K** |
| server sends, binary | 16 B | **1.7** (53.0) | | 2.5 (32.0) | 4.1 (87.0) | 8.6 (234) | 10.8 (293) | 10.6 (262) | 54.7 |
| server sends, binary | 125 B | 3.4 (68.0) | | **2.4** (52.0) | 4.6 (107) | 10.3 (255) | 12.3 (313) | 10.8 (265) | 49.5 |
| server sends, binary | 1 KB | 16.8 (287) | | 15.7 (223) | 18.3 (282) | 19.6 (433) | 21.9 (496) | **11.8** (291) | 49.2 |
| server sends, binary | 16 KB | 151 (3197) | **6.0** (197) | 139 (3129) | 162 (3188) | 8.5 (235) | 248 (3402) | 23.9 (535) | 50.8 |
| server sends, binary | 1 MB | 12.5 K (197.3 K) | **7.8** (739) | 12.5 K (197.2 K) | 12.5 K (197.2 K) | 10.4 (763) | 12.5 K (197.4 K) | 28.6 (1066) | 823 |
| server sends, text | 16 B | **1.7** (53.0) | | 2.5 (32.0) | 4.1 (87.0) | 8.5 (221) | 10.6 (287) | 10.6 (262) | 51.7 |
| server sends, text | 125 B | 3.4 (68.0) | | **2.4** (52.0) | 4.8 (107) | 9.9 (242) | 12.4 (307) | 10.9 (265) | 49.6 |
| server sends, text | 1 KB | 16.8 (287) | | 15.7 (223) | 18.3 (282) | 19.5 (420) | 22.0 (490) | **11.9** (291) | 49.2 |
| server sends, text | 16 KB | 154 (3197) | **6.0** (197) | 139 (3129) | 167 (3188) | 8.3 (222) | 248 (3396) | 23.8 (535) | 543 |
| server sends, text | 1 MB | 12.5 K (197.3 K) | **7.8** (739) | 12.5 K (197.2 K) | 12.5 K (197.2 K) | 13.0 (750) | 12.5 K (197.4 K) | 26.1 (1066) | 745 |

### Servers, 2026-12-31

Servers: one thread each, what a message costs the server.

| 16 B, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 54,061 | 6,374 | 50,820 | 3.00 | 2.2 |
| uWebSockets | 54,575 | 6,034 | 48,713 | 3.00 | 1.8 |
| fastwebsockets | 51,298 | 6,785 | 50,408 | 3.01 | 2.3 |
| tokio-websockets | 51,132 | 6,898 | 51,091 | 3.01 | 2.3 |
| tokio-tungstenite | 47,949 | 7,923 | 59,053 | 3.01 | 2.4 |
| sockudo-ws | 46,356 | 7,283 | 52,119 | 3.01 | 2.5 |
| SwiftNIO | 48,407 | 9,230 | 69,477 | 3.00 | 2.7 |
| ws (Node) | 42,989 | 13,010 | 96,543 | 3.91 | 26.5 |
| (a server that doesn't look at the frames) | 52,592 | 6,030 | 48,009 | 3.00 | 1.8 |

| 16 B, 64 in flight | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 2,963,557 | 124 | 1,002 | 0.05 | 2.3 |
| uWebSockets | 3,026,300 | 124 | 1,053 | 0.05 | 1.9 |
| fastwebsockets | 395,703 | 2,316 | 19,022 | 1.19 | 2.3 |
| tokio-websockets | 373,752 | 2,460 | 19,680 | 1.18 | 2.3 |
| tokio-tungstenite | 2,498,303 | 197 | 1,945 | 0.05 | 2.5 |
| sockudo-ws | 2,487,305 | 193 | 2,004 | 0.06 | 2.5 |
| SwiftNIO | 1,029,270 | 839 | 13,049 | 0.06 | 2.7 |
| ws (Node) | 337,694 | 3,113 | 28,376 | 1.06 | 25.6 |
| (a server that doesn't look at the frames) | 3,081,729 | 106 | 764 | 0.05 | 1.8 |

| 16 B, 1,000 connections | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 245,990 | 3,759 | 34,092 | 2.06 | 3.3 |
| uWebSockets | 244,574 | 3,668 | 33,164 | 2.06 | 2.1 |
| fastwebsockets | 241,462 | 4,001 | 35,036 | 2.04 | 24.6 |
| tokio-websockets | 236,469 | 4,056 | 35,651 | 2.05 | 25.1 |
| tokio-tungstenite | 128,282 | 7,613 | 51,271 | 2.05 | 143.2 |
| sockudo-ws | 239,070 | 3,952 | 35,865 | 2.08 | 49.9 |
| SwiftNIO | 152,336 | 6,510 | 50,676 | 2.01 | 8.1 |
| ws (Node) | 150,891 | 7,294 | 54,907 | 1.99 | 52.2 |
| (a server that doesn't look at the frames) | 249,050 | 3,685 | 32,856 | 2.06 | 1.8 |

| 1 MB, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 2,923 | 188,262 | 1,375,919 | 18.9 | 4.0 |
| uWebSockets | 2,787 | 218,446 | 1,823,443 | 19.0 | 4.2 |
| fastwebsockets | 2,929 | 200,105 | 1,443,952 | 23.8 | 3.3 |
| tokio-websockets | 2,909 | 193,975 | 1,590,983 | 23.6 | 4.4 |
| tokio-tungstenite | 2,797 | 227,558 | 1,788,639 | 24.6 | 4.4 |
| sockudo-ws | 1,766 | 409,411 | 3,679,292 | 25.8 | 5.5 |
| SwiftNIO | 570 | 1,480,368 | 22,864,899 | 27.8 | 5.9 |
| ws (Node) | 2,343 | 422,386 | 3,028,792 | 24.8 | 99.8 |

### Clients, 2026-12-31

Clients, against uWebSockets: one thread each but for what a runtime starts; what a message costs the client.

| 16 B, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 52,795 | 6,383 | 50,053 | 2.00 | 2.2 |
| swurl's loop | 51,514 | 6,729 | 53,329 | 3.00 | 2.3 |
| fastwebsockets | 49,604 | 7,145 | 54,945 | 3.00 | 2.3 |
| tokio-websockets | 49,657 | 7,199 | 55,591 | 3.00 | 2.3 |
| tokio-tungstenite | 44,442 | 9,294 | 67,873 | 3.01 | 2.4 |
| SwiftNIO | 45,806 | 9,604 | 72,626 | 3.00 | 2.7 |
| libcurl | 49,212 | 7,820 | 61,110 | 4.00 | 3.2 |
| URLSession | 16,697 | 58,111 | 469,399 | 22.5 | 4.3 |
| Node's own | 44,089 | 13,398 | 94,922 | 3.91 | 33.8 |
| ws (Node) | 45,845 | 12,757 | 96,587 | 3.68 | 27.3 |

| 16 B, 64 in flight | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 2,809,422 | 131 | 1,047 | 0.03 | 2.3 |
| swurl's loop | 2,800,933 | 129 | 1,033 | 0.05 | 2.4 |
| fastwebsockets | 391,641 | 2,435 | 21,652 | 1.13 | 2.3 |
| tokio-websockets | 376,259 | 2,505 | 21,267 | 1.12 | 2.3 |
| tokio-tungstenite | 2,223,820 | 231 | 2,165 | 0.05 | 2.5 |
| SwiftNIO | 900,524 | 906 | 13,669 | 0.05 | 2.6 |
| libcurl | 383,285 | 2,503 | 22,344 | 1.07 | 3.2 |
| URLSession | 31,837 | 38,167 | 330,413 | 9.50 | 4.9 |
| Node's own | 284,845 | 3,572 | 31,140 | 1.06 | 40.1 |
| ws (Node) | 325,633 | 3,123 | 29,494 | 1.06 | 27.9 |

| 16 B, 1,000 connections | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 243,014 | 4,100 | 36,141 | 2.00 | 6.0 |
| fastwebsockets | 216,634 | 4,601 | 38,282 | 2.00 | 12.3 |
| tokio-websockets | 235,557 | 4,176 | 39,259 | 2.06 | 11.8 |
| tokio-tungstenite | 117,063 | 8,526 | 64,035 | 2.02 | 130.2 |
| SwiftNIO | 145,533 | 6,805 | 55,866 | 2.05 | 4.8 |
| Node's own | 124,371 | 8,504 | 59,437 | 2.04 | 108.9 |
| ws (Node) | 157,793 | 6,413 | 52,982 | 2.03 | 34.5 |

| 1 MB, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 2,419 | 200,457 | 1,491,767 | 4.00 | 5.3 |
| swurl's loop | 2,551 | 201,802 | 1,507,144 | 20.2 | 5.5 |
| fastwebsockets | 2,500 | 224,093 | 1,742,525 | 24.7 | 8.4 |
| tokio-websockets | 2,531 | 218,199 | 1,899,504 | 25.4 | 6.4 |
| tokio-tungstenite | 2,558 | 233,311 | 1,886,778 | 24.6 | 5.5 |
| SwiftNIO | 495 | 1,618,787 | 23,151,512 | 31.2 | 7.9 |
| libcurl | 2,137 | 370,637 | 3,737,336 | 65.3 | 8.6 |
| URLSession | 888 | 915,699 | 16,917,124 | 60.7 | 14.7 |
| Node's own | 561 | 1,643,635 | 31,707,125 | 34.7 | 96.8 |
| ws (Node) | 2,069 | 487,887 | 3,655,245 | 26.0 | 183.7 |

### Clients over TLS 1.3, 2026-12-31

Clients over TLS 1.3 (AES-128-GCM, X25519, for everybody), against uWebSockets on OpenSSL.

| 16 B, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 47,813 | 7,761 | 56,122 | 2.00 | 2.6 |
| swurl's loop | 44,803 | 8,175 | 59,299 | 3.00 | 2.7 |
| fastwebsockets, rustls | 48,949 | 7,273 | 58,682 | 3.01 | 2.7 |
| tokio-websockets, rustls | 48,093 | 7,866 | 60,597 | 3.03 | 2.8 |
| tokio-tungstenite, rustls | 45,364 | 10,067 | 73,906 | 3.01 | 2.8 |
| libcurl, OpenSSL | 41,762 | 10,266 | 74,939 | 4.00 | 3.7 |
| ws (Node), OpenSSL | 33,849 | 19,887 | 140,500 | 3.95 | 29.8 |

| 16 B, 64 in flight | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 2,489,700 | 144 | 1,230 | 0.03 | 2.6 |
| swurl's loop | 2,388,456 | 151 | 1,228 | 0.05 | 2.7 |
| fastwebsockets, rustls | 360,407 | 2,767 | 24,329 | 1.06 | 2.7 |
| tokio-websockets, rustls | 354,836 | 2,801 | 24,733 | 1.06 | 2.8 |
| tokio-tungstenite, rustls | 1,966,753 | 258 | 2,382 | 0.05 | 2.8 |
| libcurl, OpenSSL | 295,908 | 3,377 | 31,015 | 1.02 | 3.7 |
| ws (Node), OpenSSL | 874,107 | 1,044 | 13,192 | 0.13 | 35.1 |

| 1 MB, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 1,249 | 620,012 | 8,327,985 | 82.6 | 5.8 |
| swurl's loop | 1,235 | 640,419 | 8,447,992 | 128 | 6.9 |
| fastwebsockets, rustls | 1,213 | 734,601 | 8,972,405 | 198 | 8.8 |
| tokio-websockets, rustls | 1,193 | 744,583 | 9,158,652 | 201 | 7.8 |
| tokio-tungstenite, rustls | 1,187 | 766,874 | 9,158,308 | 185 | 6.1 |
| libcurl, OpenSSL | 970 | 936,254 | 11,203,563 | 155 | 7.5 |
| ws (Node), OpenSSL | 909 | 1,028,293 | 11,615,753 | 88.2 | 108.0 |

### Idle, 2026-12-31

Servers with 1,000 connections that have said something once and are silent.

| | Memory, MB | A connection, KB |
|---|--:|--:|
| swurl's loop | 3.3 | 1.1 |
| uWebSockets | 2.1 | 0.2 |
| fastwebsockets | 24.7 | 22.9 |
| tokio-websockets | 25.0 | 23.3 |
| tokio-tungstenite | 143.2 | 144.1 |
| sockudo-ws | 50.0 | 48.8 |
| SwiftNIO | 8.3 | 5.9 |
| ws (Node) | 40.1 | 22.3 |

## 2026-12-28: Rust 1.101 and new versions of everything change no place (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3.5)

`./compare --rounds 3` with Rust 1.101.0 (1.100.1 before), curl 8.24.0, and the packages as they are today: 486 of the tables' 519 figures are within 10% of those below. What isn't was measured again, the Rust programs of before and of now in turn:

- **The Rust libraries do what they did**: in memory every count is the same to 0.5%, and times within 10% both ways.
- **sockudo-ws serves 1 MB in one of two ways**, 1.5 M or 3 M instructions a message: both programs show both. The table of the 27th caught the good one, today's the other.
- **1,000 connections cost everybody 11 to 37% more CPU** than on the 27th, the server that doesn't look at frames included: that's this Mac on that evening, not a library.
- **16 KB sent by a server, in memory**: HTTPBytes needs 285 ns now, three runs alike, where the table below has 205, in the same instructions (3,190); sockudo-ws 229, fastwebsockets 206. It's one copy of 16 KB, whose speed depends on where the two buffers
  lie. Not looked into further.

## 2026-12-27, 17:07: ours after its memory was cut (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2.6)

`./compare --no-build --rounds 3 servers clients tls idle`: buffers and coders lent among a loop's peers (`swurl/RESULTS.md`, "what a connection costs in memory"). The others are the same programs as in the section below, which has the full tables.

| swurl's loop, 16 B | messages/s | CPU, ns | instructions | uWebSockets, tokio-tungstenite in the same run (CPU, ns) |
|---|--:|--:|--:|--:|
| server, one in flight | 41,112 | 7,753 | 50,739 | 6,891, 10,502 |
| server, 64 in flight | 2,374,281 | 144 | 1,026 | 136, 254 |
| client, one in flight | 45,189 | 7,236 | 51,431 | -, 10,948 |
| client, 64 in flight | 2,419,759 | 139 | 1,022 | -, 250 |
| client over TLS, one in flight | 37,537 | 9,298 | 58,137 | -, 12,563 |
| client over TLS, 64 in flight | 1,918,927 | 180 | 1,251 | -, 321 |

Idle, 1,000 connections: **1.1 KB each** (3.5 before; uWebSockets 0.2, tokio-tungstenite 144.1).

The first form of the lending cost 12 to 14% more instructions a message with 64 in flight. Old and new program in turn, 5 rounds, medians, before that form and after its repair: client 1,088 -> 1,083 instructions, over TLS 1,242 -> 1,247, server 1,096 -> 1,083;
with one in flight over TLS 60,565 -> 62,978, whose ranges overlap.

## 2026-12-27: everyone, for the first time (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2.5)

`./compare --rounds 5`, the best of the rounds, everyone in turn, with nothing else of ours running. uWebSockets 20.81.0; fastwebsockets 0.10.0, tokio-websockets 0.13.4, tungstenite and tokio-tungstenite
0.30.0, sockudo-ws 3.2.0 (Rust, `target-cpu=native`); swift-nio 2.106.1; ws 8.23.4 on Node 26.15.1; libcurl 8.24.0. No compression anywhere.

### What it says

- **Over sockets most of a small message is the kernel's.** With one in flight ours costs a server 7.2 µs of CPU, as uWebSockets does, and a server that doesn't look at the
  frames 6.7: there's nothing left to win there but system calls. The blocking client has one fewer than anybody else (2, not 3): it waits in `recv`.
- **With 64 in flight** ours and uWebSockets are equal as servers (139 and 140 ns, 1,027 and 1,079 instructions; the server that doesn't look: 119 and 800), and our clients the
  cheapest (149 and 156 ns; tokio-tungstenite, next, 285). fastwebsockets writes every frame by itself, and tokio-websockets what's queued before each read: a system
  call a message, 15 times the time.
- **At 1,000 connections the generator is the limit** (209 thousand a second against the server that doesn't look, 217 against ours): compare the CPU time, not the rates.
- **1 MB** costs our server 199 µs, the least here (fastwebsockets 208, uWebSockets 225): the payload is sent from where it was received. SwiftNIO needs nine times that. An earlier run had 178 µs and 8.6 system calls, not 13.7;
  the same program doesn't today, so that's the system's doing. Being told of 256 KB at a time (`NOTE_LOWAT`) would make it 8.8 calls and 4 to 5% less CPU: not done, since such a mark hides a slow peer from the idle timeout, and has to stay well below what
  the socket's buffer holds.
- **Conformance** (`./conformance`, Autobahn's 517 cases), after the last of these changes: client and server each 512 OK, 2 non-strict, 3 informational, none failed.
- **In memory** ours is the fastest in 22 of 40 rows.

### What we lose, and why

- **uWebSockets reads short frames faster**: 3.2 against 4.8 ns for a client's 16 B, 5.1 against 5.7 for a server's. It checks less: not that a client's frames are masked and a
  server's aren't, nor that a length is as short as it can be (RFC 6455 §5.1, §5.2: both are "MUST"), as `WebSocketProtocol.h` shows; it takes a buffer with room before and
  after the bytes, writes over both, and unmasks up to 7 bytes too many. In instructions ours needs fewer (36 against 49, 64 against 81). With text of 125 B and
  more ours is ahead, with binary messages from 16 KB on.
- **It frames a server's 125 B and 1 KB faster**, 2.8 against 4.1 ns, and 18.9 against 22.3: it writes into memory the caller has made sure of, one `memcpy`; ours is a queue that
  grows, is limited, and keeps what's been sent in part. (Its client's side isn't made for use: it masks byte by byte, with keys from `rand()`.)
- **tokio-websockets sends 16 KB and 1 MB in 16 and 21 ns**, since it's given `Bytes`, which are counted by reference, and keeps them: nothing is copied. That's `sendInPlace` here
  (swurl's loop uses it from 16 KB on), which these rows don't measure: they're `send`, which copies. `ws` keeps a server's payload where it is, too.
- **A client's 1 MB is masked 20% faster by `ws`** (19.5 against 24.4 µs), in Node's own native code (`http.websocketMask`), into new memory as ours. At 0.15 instructions a byte
  ours waits for memory, not for work; why it waits longer isn't traced. Up to 16 KB ours needs less than half of `ws`' time.
- **A frame of 1 MB received by a client**: 26 ns against 5. Neither looks at the payload; ours takes the path for whatever isn't short. It's 20 ns in 200 µs.
- **Memory for idle connections: 3.5 KB, against uWebSockets' 0.3.** 896 bytes are `WebSocketConnection` itself (fixed room for control frames, a waiting pong, and splices);
  the rest are the loop's peer and queues, not taken apart yet. Everybody else needs 6 to 144 KB.
- **1,000 client connections on the loop take 7.6 MB**, where SwiftNIO takes 4 and fastwebsockets 12. (23 before the handshake's buffers were let go.)
- **The loop's clients need 14 system calls for 1 MB, the blocking one 4**, which asks for the whole frame at once (`MSG_WAITALL`). The time's the same.
- Over TLS, 1 MB costs ours 604 µs and 52 calls; `ws` on OpenSSL makes fewer calls (48) for twice the time.

What isn't here: URLSession at 1,000 connections (it opened some 700, and then no more messages came), libcurl at more than one (its interface would need a loop around it),
sockudo-ws as a client, SwiftNIO over TLS. The generator took up to 97% of a core at 1,000 connections, and 15 to 32% with one message in flight.

### Autobahn's testsuite

`./conformance`: AutobahnTestSuite 25.10.1, all 517 cases, `permessage-deflate` offered and accepted.

| | OK | Non-strict | Informational | Failed |
|---|--:|--:|--:|--:|
| The client (`WebSocketClient`) | 512 | 2 | 3 | 0 |
| The server (`WebSocketLoop`) | 512 | 2 | 3 | 0 |

All 216 of compression (12 and 13) are among those that are OK. Non-strict are 6.4.3 and 6.4.4: one frame of text comes in pieces, and is wrong in the second; it's refused once it's all here,
not at the piece that's wrong, since a frame is left in the buffer until it's whole (`keepsFramesWhole`). Informational are 7.1.6, 7.13.1 and 7.13.2, which judge nothing.

What it found at first, and what's been changed since:

- **A client that waited for ever** (1.1.6, 1.2.6: 65,535 B): after a frame that had been waited for, `awaitedByteCount` still told of it, and the client asked the system for as
  many bytes again, which nobody was going to send. No test had two such frames in a row; one has now, at every cut.
- **Pongs** (2.10): of ten pings that come at once, the first and the last were answered, as RFC 6455 §5.5.3 allows. Each is now, up to 2 KB of pongs that wait.

### In memory

ns and (instructions) a message; each library's receiving side gives the message to a callback, and its sending side frames it into memory.

| Work | Size | HTTPBytes | uWebSockets | sockudo-ws | fastwebsockets | tungstenite | tokio-websockets | ws (Node) |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| client receives, binary | 16 B | 4.8 (36.0) | **3.2** (49.0) | 21.2 (181) | 23.5 (361) | 19.8 (330) | 19.8 (348) | 112 |
| client receives, binary | 125 B | 4.9 (36.0) | **3.3** (49.0) | 21.5 (181) | 26.6 (394) | 25.0 (370) | 22.6 (372) | 107 |
| client receives, binary | 1 KB | 5.2 (46.0) | **4.6** (58.0) | 20.5 (192) | 55.6 (775) | 76.5 (732) | 40.6 (612) | 200 |
| client receives, binary | 16 KB | **5.7** (75.0) | 7.8 (79.0) | 23.1 (231) | 425 (5102) | 1626 (7472) | 378 (3633) | 202 |
| client receives, binary | 1 MB | 26.0 (868) | **5.2** (462) | 62.5 (1012) | 66.7 K (464.2 K) | 39.8 K (287.5 K) | 32.4 K (197.9 K) | 1792 |
| client receives, text | 16 B | 5.5 (88.0) | **3.3** (78.0) | 19.8 (285) | 26.9 (465) | 22.4 (434) | 26.2 (489) | 125 |
| client receives, text | 125 B | **5.5** (82.0) | 8.9 (189) | 21.7 (276) | 29.8 (491) | 28.2 (535) | 27.1 (507) | 123 |
| client receives, text | 1 KB | **13.6** (248) | 38.6 (717) | 26.7 (393) | 65.3 (978) | 83.3 (1318) | 52.8 (881) | 188 |
| client receives, text | 16 KB | **195** (2917) | 489 (10.3 K) | 210 (3072) | 589 (7945) | 1362 (15.7 K) | 456 (6512) | 475 |
| client receives, text | 1 MB | **12.3 K** (173.0 K) | 30.9 K (655.8 K) | 14.3 K (181.3 K) | 84.1 K (752.7 K) | 61.8 K (811.8 K) | 29.7 K (378.2 K) | 19.4 K |
| server receives, binary | 16 B | 5.7 (64.0) | **5.1** (81.0) | 19.2 (267) | 26.0 (475) | 22.8 (446) | 25.2 (475) | 179 |
| server receives, binary | 125 B | 6.9 (82.0) | **5.7** (87.0) | 23.5 (330) | 32.7 (565) | 30.1 (527) | 30.1 (547) | 175 |
| server receives, binary | 1 KB | 24.1 (253) | **23.7** (287) | 43.8 (529) | 76.2 (1028) | 71.6 (953) | 63.1 (990) | 242 |
| server receives, binary | 16 KB | **306** (2568) | 349 (3188) | 320 (3278) | 720 (7760) | 1046 (10.1 K) | 642 (8825) | 608 |
| server receives, binary | 1 MB | **18.8 K** (156.6 K) | 20.3 K (197.1 K) | 19.7 K (181.4 K) | 36.3 K (363.3 K) | 45.7 K (451.4 K) | 38.9 K (525.8 K) | 28.7 K |
| server receives, text | 16 B | 5.4 (78.0) | **5.2** (108) | 23.6 (371) | 31.9 (579) | 28.7 (550) | 32.3 (616) | 189 |
| server receives, text | 125 B | **6.5** (115) | 9.9 (225) | 27.3 (425) | 39.8 (662) | 37.0 (692) | 36.7 (681) | 194 |
| server receives, text | 1 KB | **24.3** (316) | 48.2 (944) | 53.0 (730) | 81.6 (1231) | 94.7 (1496) | 75.0 (1246) | 272 |
| server receives, text | 16 KB | **309** (3531) | 840 (13.4 K) | 457 (6119) | 855 (10.6 K) | 1545 (18.3 K) | 783 (11.7 K) | 782 |
| server receives, text | 1 MB | **18.8 K** (218.1 K) | 50.5 K (852.5 K) | 32.1 K (361.6 K) | 48.9 K (543.5 K) | 78.9 K (975.7 K) | 51.8 K (706.1 K) | 41.4 K |
| client sends, binary | 16 B | **3.3** (73.0) | 9.6 (216) | 4.8 (114) | 51.3 (1018) | 32.2 (550) | 125 (1286) | 86.0 |
| client sends, binary | 125 B | **5.0** (96.0) | 57.4 (1220) | 6.4 (148) | 58.6 (1128) | 38.1 (618) | 132 (1425) | 103 |
| client sends, binary | 1 KB | **23.0** (283) | 403 (9477) | 25.5 (281) | 110 (1858) | 60.5 (891) | 176 (2036) | 151 |
| client sends, binary | 16 KB | **299** (2579) | 7442 (150.6 K) | 337 (2461) | 756 (9974) | 567 (6188) | 678 (9800) | 718 |
| client sends, binary | 1 MB | 24.4 K (156.3 K) | 528.3 K (10683.1 K) | 29.0 K (148.0 K) | 52.5 K (560.1 K) | 33.9 K (361.4 K) | 36.4 K (527.5 K) | **19.5 K** |
| client sends, text | 16 B | **3.3** (73.0) | 9.6 (216) | 4.8 (114) | 50.8 (1005) | 31.9 (545) | 125 (1286) | 89.3 |
| client sends, text | 125 B | **5.0** (96.0) | 57.4 (1220) | 6.5 (149) | 57.7 (1115) | 37.6 (613) | 132 (1425) | 110 |
| client sends, text | 1 KB | **23.0** (283) | 403 (9477) | 25.6 (281) | 109 (1777) | 60.7 (886) | 176 (2028) | 138 |
| client sends, text | 16 KB | **299** (2579) | 6802 (150.6 K) | 337 (2461) | 669 (9961) | 581 (6183) | 676 (9749) | 696 |
| client sends, text | 1 MB | **24.4 K** (156.3 K) | 546.5 K (10682.8 K) | 29.1 K (148.0 K) | 55.8 K (560.0 K) | 33.8 K (361.4 K) | 35.6 K (527.5 K) | 24.4 K |
| server sends, binary | 16 B | **2.4** (53.0) | 3.1 (32.0) | 5.0 (83.0) | 11.5 (225) | 15.1 (293) | 18.6 (326) | 64.2 |
| server sends, binary | 125 B | 4.1 (68.0) | **2.8** (52.0) | 5.4 (103) | 12.3 (240) | 17.2 (313) | 18.7 (326) | 59.0 |
| server sends, binary | 1 KB | 22.3 (287) | 18.9 (222) | 23.2 (278) | 24.3 (423) | 29.8 (495) | **18.5** (331) | 62.8 |
| server sends, binary | 16 KB | 205 (3189) | 214 (3122) | 222 (3177) | 202 (3325) | 237 (3395) | **15.8** (361) | 63.6 |
| server sends, binary | 1 MB | 14.6 K (197.2 K) | 16.8 K (197.0 K) | 15.2 K (197.1 K) | 15.5 K (197.3 K) | 14.6 K (197.3 K) | **20.8** (769) | 964 |
| server sends, text | 16 B | **2.4** (53.0) | 3.1 (32.0) | 5.0 (83.0) | 11.5 (212) | 15.1 (288) | 18.6 (326) | 60.4 |
| server sends, text | 125 B | 4.1 (68.0) | **2.8** (52.0) | 5.4 (103) | 12.3 (227) | 17.2 (308) | 18.7 (326) | 60.2 |
| server sends, text | 1 KB | 22.3 (287) | 18.9 (222) | 23.2 (277) | 24.2 (410) | 29.9 (490) | **18.5** (331) | 62.9 |
| server sends, text | 16 KB | 199 (3189) | 216 (3122) | 224 (3177) | 202 (3312) | 241 (3390) | **15.8** (361) | 63.3 |
| server sends, text | 1 MB | 14.6 K (197.2 K) | 16.8 K (197.0 K) | 14.7 K (197.1 K) | 15.6 K (197.3 K) | 14.6 K (197.3 K) | **20.8** (769) | 982 |

### Servers

One thread each; what a message costs the server.

| 16 B, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 44,103 | 7,190 | 51,322 | 3.00 | 1.7 |
| uWebSockets | 43,239 | 7,165 | 49,448 | 3.00 | 1.3 |
| fastwebsockets | 40,649 | 8,560 | 53,547 | 3.11 | 1.8 |
| tokio-websockets | 39,798 | 8,941 | 55,217 | 3.12 | 1.8 |
| tokio-tungstenite | 35,997 | 10,562 | 67,049 | 3.17 | 1.9 |
| sockudo-ws | 36,222 | 9,473 | 56,966 | 3.13 | 2.0 |
| SwiftNIO | 35,680 | 11,857 | 70,545 | 3.00 | 2.1 |
| ws (Node) | 31,610 | 17,495 | 99,891 | 3.89 | 25.1 |
| (a server that doesn't look at the frames) | 44,660 | 6,684 | 48,050 | 3.00 | 1.3 |

| 16 B, 64 in flight | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 2,449,686 | 139 | 1,027 | 0.05 | 1.8 |
| uWebSockets | 2,441,515 | 140 | 1,079 | 0.05 | 1.3 |
| fastwebsockets | 418,260 | 2,248 | 17,634 | 1.05 | 1.8 |
| tokio-websockets | 409,823 | 2,301 | 18,432 | 1.05 | 1.8 |
| tokio-tungstenite | 2,008,512 | 234 | 2,015 | 0.05 | 1.9 |
| sockudo-ws | 1,806,003 | 248 | 2,091 | 0.07 | 2.0 |
| SwiftNIO | 778,475 | 1,060 | 12,990 | 0.05 | 2.2 |
| ws (Node) | 291,729 | 3,607 | 29,154 | 1.05 | 24.7 |
| (a server that doesn't look at the frames) | 2,564,651 | 119 | 800 | 0.05 | 1.3 |

| 16 B, 1,000 connections | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 217,267 | 4,320 | 32,070 | 2.01 | 5.1 |
| uWebSockets | 206,440 | 4,352 | 31,848 | 2.01 | 1.6 |
| fastwebsockets | 204,722 | 4,694 | 33,810 | 2.03 | 24.1 |
| tokio-websockets | 206,727 | 4,529 | 34,275 | 2.03 | 24.5 |
| tokio-tungstenite | 127,680 | 7,693 | 49,751 | 2.02 | 142.4 |
| sockudo-ws | 194,909 | 4,978 | 34,594 | 2.04 | 49.3 |
| SwiftNIO | 146,920 | 6,667 | 48,776 | 2.00 | 7.6 |
| ws (Node) | 125,189 | 8,726 | 55,932 | 1.99 | 51.4 |
| (a server that doesn't look at the frames) | 209,328 | 4,301 | 31,445 | 2.04 | 1.3 |

| 1 MB, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 3,056 | 199,095 | 1,475,023 | 13.7 | 3.5 |
| uWebSockets | 2,963 | 224,569 | 1,827,751 | 10.8 | 3.5 |
| fastwebsockets | 3,019 | 207,875 | 1,551,008 | 17.7 | 2.8 |
| tokio-websockets | 2,930 | 217,795 | 1,738,832 | 18.8 | 2.9 |
| tokio-tungstenite | 2,827 | 246,354 | 1,903,873 | 18.4 | 4.0 |
| sockudo-ws | 2,833 | 220,172 | 1,530,023 | 19.6 | 4.9 |
| SwiftNIO | 473 | 1,770,979 | 22,825,377 | 25.4 | 4.4 |
| ws (Node) | 2,156 | 529,039 | 3,177,159 | 22.6 | 98.7 |

### Clients

Against uWebSockets; what a message costs the client.

| 16 B, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 43,261 | 7,331 | 51,149 | 2.00 | 1.7 |
| swurl's loop | 40,238 | 7,906 | 54,314 | 3.00 | 1.8 |
| fastwebsockets | 38,021 | 9,397 | 60,365 | 3.13 | 1.8 |
| tokio-websockets | 41,955 | 9,725 | 56,312 | 3.07 | 1.8 |
| tokio-tungstenite | 35,017 | 11,446 | 73,206 | 3.13 | 1.9 |
| SwiftNIO | 35,548 | 12,025 | 72,900 | 3.00 | 2.2 |
| libcurl | 37,960 | 9,299 | 62,905 | 4.00 | 2.6 |
| URLSession | 13,554 | 61,888 | 430,760 | 21.3 | 3.7 |
| Node's own | 30,856 | 18,836 | 106,771 | 3.96 | 33.3 |
| ws (Node) | 30,171 | 17,489 | 100,733 | 3.95 | 25.8 |

| 16 B, 64 in flight | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 2,108,839 | 156 | 1,104 | 0.03 | 1.8 |
| swurl's loop | 2,243,443 | 149 | 1,060 | 0.05 | 1.9 |
| fastwebsockets | 380,666 | 2,551 | 20,693 | 1.05 | 1.8 |
| tokio-websockets | 345,384 | 2,844 | 21,790 | 1.04 | 1.8 |
| tokio-tungstenite | 1,693,782 | 285 | 2,241 | 0.05 | 1.9 |
| SwiftNIO | 719,400 | 1,119 | 13,677 | 0.05 | 2.2 |
| libcurl | 369,723 | 2,636 | 21,792 | 1.03 | 2.6 |
| URLSession | 23,999 | 46,605 | 330,566 | 9.83 | 4.2 |
| Node's own | 244,342 | 4,061 | 30,741 | 1.04 | 33.8 |
| ws (Node) | 249,337 | 3,934 | 29,044 | 1.04 | 25.3 |

| 16 B, 1,000 connections | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl's loop | 216,247 | 4,618 | 35,187 | 2.00 | 7.6 |
| fastwebsockets | 190,054 | 5,253 | 37,151 | 1.97 | 11.8 |
| tokio-websockets | 182,540 | 5,469 | 38,664 | 2.02 | 11.6 |
| tokio-tungstenite | 98,415 | 9,945 | 63,250 | 2.02 | 129.6 |
| SwiftNIO | 135,347 | 7,345 | 54,938 | 2.03 | 3.9 |
| Node's own | 126,197 | 8,049 | 54,466 | 2.03 | 86.0 |
| ws (Node) | 125,632 | 8,112 | 52,384 | 2.02 | 32.9 |

| 1 MB, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 2,669 | 205,204 | 1,490,244 | 4.00 | 4.8 |
| swurl's loop | 2,803 | 212,794 | 1,554,783 | 13.7 | 5.1 |
| fastwebsockets | 2,703 | 237,339 | 1,783,526 | 15.7 | 7.9 |
| tokio-websockets | 2,671 | 234,160 | 1,926,131 | 17.9 | 5.9 |
| tokio-tungstenite | 2,687 | 241,515 | 1,874,302 | 19.3 | 5.0 |
| SwiftNIO | 426 | 1,836,765 | 22,909,670 | 27.6 | 5.4 |
| libcurl | 2,241 | 361,520 | 3,609,465 | 63.7 | 6.7 |
| URLSession | 567 | 1,393,227 | 16,902,372 | 55.4 | 8.8 |
| Node's own | 462 | 2,052,087 | 31,314,812 | 28.5 | 96.1 |
| ws (Node) | 1,898 | 623,322 | 3,584,710 | 23.1 | 108.5 |

### Clients over TLS 1.3

Against uWebSockets on OpenSSL.

| 16 B, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 35,233 | 9,063 | 57,239 | 2.00 | 2.0 |
| swurl's loop | 34,764 | 9,570 | 59,688 | 3.00 | 2.1 |
| fastwebsockets, rustls | 34,273 | 11,178 | 65,131 | 3.16 | 2.2 |
| tokio-websockets, rustls | 32,133 | 11,906 | 68,694 | 3.18 | 2.2 |
| tokio-tungstenite, rustls | 31,178 | 12,864 | 77,693 | 3.18 | 2.2 |
| libcurl, OpenSSL | 31,870 | 12,432 | 75,550 | 4.00 | 3.1 |
| ws (Node), OpenSSL | 23,423 | 24,001 | 130,849 | 4.00 | 28.5 |

| 16 B, 64 in flight | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 1,826,302 | 184 | 1,260 | 0.03 | 2.1 |
| swurl's loop | 1,901,831 | 185 | 1,197 | 0.05 | 2.1 |
| fastwebsockets, rustls | 337,891 | 2,946 | 23,588 | 1.04 | 2.4 |
| tokio-websockets, rustls | 308,216 | 3,212 | 24,661 | 1.04 | 2.4 |
| tokio-tungstenite, rustls | 1,546,001 | 313 | 2,423 | 0.05 | 2.2 |
| libcurl, OpenSSL | 249,629 | 3,880 | 30,062 | 1.02 | 3.2 |
| ws (Node), OpenSSL | 640,567 | 1,343 | 13,483 | 0.13 | 32.8 |

| 1 MB, one at a time | Messages/s | CPU, ns | Instructions | System calls | Peak memory, MB |
|---|--:|--:|--:|--:|--:|
| swurl, blocking | 1,085 | 603,872 | 7,701,796 | 51.8 | 6.2 |
| swurl's loop | 1,090 | 616,526 | 7,780,149 | 81.3 | 6.3 |
| fastwebsockets, rustls | 990 | 776,333 | 9,319,020 | 122 | 8.4 |
| tokio-websockets, rustls | 980 | 787,174 | 9,525,785 | 128 | 6.3 |
| tokio-tungstenite, rustls | 997 | 781,722 | 9,357,418 | 114 | 5.5 |
| libcurl, OpenSSL | 855 | 961,780 | 11,780,342 | 119 | 6.8 |
| ws (Node), OpenSSL | 642 | 1,311,778 | 12,626,459 | 47.5 | 101.3 |

### Idle

Servers with 1,000 connections that have said something once and are silent.

| | Memory, MB | A connection, KB |
|---|--:|--:|
| swurl's loop | 5.1 | 3.5 |
| uWebSockets | 1.6 | 0.3 |
| fastwebsockets | 24.2 | 22.9 |
| tokio-websockets | 24.5 | 23.2 |
| tokio-tungstenite | 142.6 | 144.0 |
| sockudo-ws | 49.4 | 48.7 |
| SwiftNIO | 7.5 | 5.6 |
| ws (Node) | 39.6 | 22.0 |
