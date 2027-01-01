# Results

`./compare`; what's measured, by whom, and what the system does to it: `README.md`. CPU, instructions, and cycles are the client's, for one unit of work: a session, a trip, a stream, a KB, a datagram.

## 2027-01-01: tasks on the thread that waits for the sockets (the same machine, load 14)

Five rounds in turn against Rust's server, `compare`'s counts; the medians. `--runtime one-thread` is `AsyncWebTransport` under `withTaskExecutorPreference(AsyncWebTransport.executor)`; `compare` runs it too.

| | | ours (async), before | ours (async) | ours (async, one thread) | web-transport-quinn (current) | wtransport (current) |
|---|---|--:|--:|--:|--:|--:|
| 1 KB echoed, 100 streams at a time | streams/s | 38,525 | 40,665 | **51,843** | 47,155 | 48,555 |
| | CPU, µs | 47.2 | 45.7 | **13.5** | 17.7 | 17.7 |
| | instructions, cycles | 150 K, 162 K | 146 K, 153 K | **84 K**, **45 K** | 117 K, 61 K | 120 K, 61 K |
| Download on 100 streams | CPU, µs a KB | 7.6 | 7.8 | **2.1** | 4.3 | 4.0 |
| | instructions, cycles | 33 K, 25 K | 33 K, 26 K | **20 K**, **6.9 K** | 30 K, 15 K | 31 K, 14 K |
| Upload on 100 streams (3 rounds, before the time budget) | CPU, µs a KB | 3.9 | 3.9 | **3.8** | 6.0 | 5.4 |
| A datagram there and back (3 rounds, before the time budget) | CPU, µs | 15.2 | 15.0 | **11.0** | 17.2 | 19.9 |

- **The losses of 2026-12-31 are gone**: 2.5 to 2.8 times Rust's CPU with a hundred streams from tasks is 0.76 now, 2 times on downloads 0.5. The bytes were never the cost: threads that wait for one lock were (1.9 instructions a cycle on one thread, 0.9 on many).
- On tasks' usual threads ours costs 46 µs, Rust's own clients 267 with tokio's several threads.

## 2026-12-31: everyone on the M3 Ultra, with the new send buffer (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 6 to 9)

One pass, everyone in turn, nothing else running; raw output `~/Scratch/comparisons-1231.noindex/first`. The first run on this Mac.

- **Ours that waits is first or level in every row, on both servers, with the least CPU in all.** To Rust's server 1.45 times the sessions of the next (1,321 and 909 a second, 194 µs of CPU and 629), 1.28 times the trips of a datagram, 1.46 times the upload of Rust's clients; Chrome uploads as fast (341 MB/s on one stream to
  our 342, 324 on a hundred to 323). To Go's 1.47 times the sessions of the next (Node's) and 1.8 times webtransport-go's.
- **Uploads on 100 streams take 11 MB now** (23 to 29 before): blocks of 16 KB from one pool in place of a ring for each stream (`BytesQUIC`'s `SendBlocks`). Rust's clients take 5 to 6.
- **Behind**: for tasks, 1 KB echoed on a hundred streams at a time (46,057 a second, wtransport 54,161; 53,794 and 75,706 on Go's server), with 2.5 and 2.8 times the CPU, and the CPU of downloads on a hundred streams (6.6 µs a KB, Rust's 3.3). Every stream there wakes a task of its own.

web-transport-quinn 0.15.1 (rind) and wtransport 0.7.2 (ring) on quinn, tokio's faster runtime told; webtransport-go 0.14.0, go1.27.5; @fails-components/webtransport 1.6.14, Node v26.15.1.
What UDP does here by itself (trips a second; datagrams of 1,452 B a second), to a socket that's connected to its sender and to one that isn't:
trips, connected: 41494/s
datagrams, connected: 231426/s
trips, unconnected: 33058/s
datagrams, unconnected: 177691/s
UDP records in the kernel: 99, sockets: 49.

### Against web-transport-quinn 0.15.1

#### A session, each on a connection of its own, with a full handshake

| Client | Sessions/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 1,321 | 732 | 930 | 194 | 1,574,781 | 664,902 | 3.25 | 0.62 |
| ours (async) | 1,276 | 785 | 890 | 277 | 1,914,133 | 908,178 | 3.69 | 0.60 |
| web-transport-quinn (current) | 909 | 1,072 | 1,271 | 629 | 7,225,497 | 2,248,219 | 98.8 | 0.58 |
| wtransport (current) | 710 | 1,392 | 1,601 | 882 | 12,138,803 | 3,191,516 | 79.1 | 0.46 |
| fails-components (Node) | 897 | 1,079 | 1,377 | 666 | 4,865,676 | 2,259,556 | 43.8 | 0.36 |
| Chrome 159 | 83.3 | 12,445 | 18,390 | 2,804 | 15,861,804 | 8,205,411 | 1063 | 0.08 |

Full handshakes, and sockets made: ours (waits) 220, 220; ours (async) 220, 220; web-transport-quinn (current) 220, 1; web-transport-quinn (multi) 220, 1; wtransport (current) 220, 1; wtransport (multi) 220, 1.

#### A session, each on a connection of its own, that resumes the TLS session before it

| Client | Sessions/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 1,386 | 702 | 799 | 174 | 1,224,693 | 585,768 | 3.39 | 0.65 |
| ours (async) | 1,291 | 773 | 918 | 257 | 1,566,794 | 841,501 | 3.70 | 0.61 |
| web-transport-quinn (current) | 949 | 1,037 | 1,194 | 590 | 6,681,238 | 2,118,786 | 106 | 0.58 |
| wtransport (current) | 932 | 1,070 | 1,176 | 617 | 7,006,559 | 2,184,442 | 102 | 0.61 |

Full handshakes, and sockets made: ours (waits) 1, 220; ours (async) 1, 220; web-transport-quinn (current) 1, 1; web-transport-quinn (multi) 1, 1; wtransport (current) 1, 1; wtransport (multi) 1, 1.

#### A datagram of 32 B there and back

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 35,237 | 29.2 | 43.5 | 9.18 | 60,755 | 28,901 | 3.03 | 0.38 |
| ours (async) | 30,157 | 32.5 | 46.0 | 14.0 | 92,684 | 42,693 | 3.14 | 0.34 |
| web-transport-quinn (current) | 27,425 | 35.7 | 53.7 | 16.8 | 152,259 | 51,744 | 4.66 | 0.31 |
| wtransport (current) | 26,818 | 35.8 | 50.8 | 18.0 | 166,882 | 56,289 | 4.63 | 0.30 |
| fails-components (Node) | 19,005 | 51.4 | 71.5 | 37.1 | 282,572 | 115,405 | 32.2 | 0.18 |
| Chrome 159 | 16,764 | 60.0 | 115 | 66.0 | 463,383 | 204,484 | 1072 | 0.09 |

#### 32 B there and back on a stream of its own

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 28,780 | 34.2 | 48.0 | 10.6 | 63,782 | 32,152 | 3.05 | 0.60 |
| ours (async) | 26,030 | 37.7 | 51.3 | 15.7 | 102,579 | 47,787 | 3.23 | 0.55 |
| web-transport-quinn (current) | 23,188 | 43.2 | 55.4 | 19.6 | 155,778 | 59,892 | 4.66 | 0.46 |
| wtransport (current) | 23,755 | 41.5 | 56.5 | 18.2 | 157,853 | 56,816 | 4.64 | 0.43 |
| fails-components (Node) | 10,673 | 91.3 | 131 | 95.0 | 799,735 | 302,364 | 92.2 | 0.43 |
| Chrome 159 | 6,894 | 145 | 200 | 163 | 1,226,500 | 499,859 | 1121 | 0.18 |

#### 32 B there and back on one stream

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 33,462 | 29.5 | 43.3 | 9.36 | 59,177 | 28,248 | 3.03 | 0.43 |
| ours (async) | 29,996 | 32.7 | 46.2 | 14.0 | 92,215 | 42,936 | 3.13 | 0.29 |
| web-transport-quinn (current) | 27,902 | 34.7 | 49.9 | 16.4 | 152,463 | 51,722 | 4.61 | 0.31 |
| wtransport (multi) | 26,507 | 36.5 | 54.6 | 17.3 | 156,100 | 53,435 | 5.47 | 0.30 |
| fails-components (Node) | 18,785 | 52.5 | 71.1 | 36.9 | 282,065 | 115,356 | 31.8 | 0.17 |
| Chrome 159 | 16,688 | 60.0 | 85.0 | 61.0 | 415,701 | 191,068 | 1075 | 0.09 |

#### 1 KB echoed on a stream of its own, 100 at a time

| Client | Streams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 56,787 | 9.93 | 57,791 | 30,397 | 3.97 | 2.67 |
| ours (async) | 46,057 | 40.3 | 148,623 | 129,696 | 5.20 | 2.85 |
| web-transport-quinn (current) | 51,660 | 17.2 | 113,962 | 55,937 | 5.25 | 2.70 |
| wtransport (current) | 54,161 | 16.2 | 119,087 | 51,921 | 5.08 | 2.64 |
| fails-components (Node) | 13,239 | 83.5 | 732,281 | 262,343 | 147 | 0.55 |
| Chrome 159 | 15,931 | 146 | 1,148,179 | 459,416 | 1153 | 0.52 |

#### Download on one stream

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 326 | 1.67 | 13,689 | 5,049 | 3.17 | 1.06 |
| ours (async) | 333 | 2.58 | 19,126 | 7,818 | 3.52 | 1.04 |
| web-transport-quinn (current) | 306 | 3.27 | 29,708 | 10,804 | 4.80 | 1.22 |
| wtransport (current) | 311 | 3.20 | 30,695 | 10,455 | 4.66 | 1.28 |
| fails-components (Node) | 144 | 7.59 | 83,712 | 25,242 | 42.1 | 0.42 |
| Chrome 159 | 268 | 6.67 | 48,507 | 21,537 | 1132 | 0.43 |

#### Download on 100 streams

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 323 | 1.69 | 14,162 | 5,126 | 3.55 | 1.11 |
| ours (async) | 300 | 6.64 | 35,270 | 21,361 | 7.05 | 1.12 |
| web-transport-quinn (current) | 298 | 3.31 | 29,997 | 10,762 | 5.08 | 1.33 |
| wtransport (current) | 273 | 3.65 | 30,043 | 12,613 | 4.92 | 1.27 |
| fails-components (Node) | 141 | 7.73 | 84,107 | 25,437 | 42.7 | 0.45 |
| Chrome 159 | 255 | 10.2 | 83,929 | 34,412 | 1158 | 0.48 |

#### Upload on one stream

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 342 | 3.00 | 19,474 | 9,714 | 4.97 | 1.05 |
| ours (async) | 330 | 3.53 | 22,023 | 11,003 | 4.16 | 0.97 |
| web-transport-quinn (current) | 235 | 4.36 | 39,731 | 14,964 | 5.06 | 0.80 |
| wtransport (current) | 218 | 4.69 | 41,314 | 14,171 | 5.03 | 0.83 |
| fails-components (Node) | 79.3 | 13.5 | 109,370 | 40,892 | 35.4 | 0.53 |
| Chrome 159 | 341 | 3.60 | 31,197 | 11,941 | 1058 | 0.37 |

#### Upload on 100 streams

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 323 | 3.17 | 19,551 | 10,376 | 11.0 | 2.20 |
| ours (async) | 297 | 3.65 | 20,492 | 11,541 | 11.4 | 1.70 |
| web-transport-quinn (current) | 225 | 4.55 | 39,697 | 14,462 | 5.53 | 1.24 |
| wtransport (current) | 214 | 4.77 | 41,568 | 14,882 | 5.23 | 1.27 |
| fails-components (Node) | 78.8 | 13.8 | 112,248 | 43,415 | 67.0 | 0.46 |
| Chrome 159 | 324 | 4.04 | 32,685 | 13,675 | 1092 | 0.44 |

#### Datagrams of 1,000 B received

| Client | Datagrams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Lost | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 223,551 | 2.30 | 17,833 | 6,949 | 3.13 | 0.0% | 1.11 |
| ours (async) | 224,551 | 3.81 | 26,868 | 12,042 | 3.31 | 0.0% | 1.02 |
| web-transport-quinn (current) | 213,444 | 4.46 | 39,507 | 14,313 | 4.70 | 0.0% | 1.24 |
| wtransport (current) | 216,671 | 4.59 | 45,426 | 14,641 | 6.98 | 0.0% | 1.21 |
| fails-components (Node) | 96,018 | 12.4 | 128,312 | 40,792 | 70.1 | 0.0% | 0.37 |
| Chrome 159 | 187,825 | 14.1 | 107,935 | 47,405 | 1141 | 0.0% | 0.44 |

#### Datagrams of 1,000 B sent, as the server got them

| Client | Datagrams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Lost | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 258,449 | 3.72 | 26,468 | 12,517 | 5.28 | 0.0% | 0.93 |
| ours (async) | 224,542 | 5.00 | 29,875 | 16,374 | 3.95 | 0.0% | 1.14 |
| web-transport-quinn (current) | 167,411 | 5.97 | 54,903 | 20,237 | 5.88 | 0.0% | 0.75 |
| wtransport (current) | 168,248 | 5.90 | 57,085 | 20,741 | 5.80 | 0.0% | 0.82 |
| fails-components (Node) | 36,274 | 21.9 | 162,500 | 70,441 | 33.9 | 0.0% | 0.35 |
| Chrome 159 | 31,092 | 33.1 | 226,579 | 98,941 | 1096 | 0.0% | 0.26 |

### Against webtransport-go 0.14.0

#### A session, each on a connection of its own, with a full handshake

| Client | Sessions/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 2,259 | 406 | 752 | 181 | 1,539,937 | 578,522 | 3.33 | 0.93 |
| ours (async) | 1,995 | 473 | 818 | 265 | 1,880,167 | 836,361 | 3.69 | 0.94 |
| web-transport-quinn (multi) | 1,217 | 782 | 1,302 | 886 | 7,759,517 | 3,028,464 | 282 | 1.40 |
| wtransport (current) | 924 | 1,056 | 1,432 | 851 | 11,409,572 | 2,908,390 | 112 | 0.61 |
| webtransport-go | 1,267 | 718 | 1,138 | 892 | 8,129,146 | 2,857,475 | 12.7 | 0.75 |
| fails-components (Node) | 1,536 | 606 | 1,133 | 524 | 4,067,341 | 1,731,409 | 42.4 | 1.03 |
| Chrome 159 | 106 | 10,915 | 13,860 | 2,667 | 16,836,920 | 8,308,245 | 1085 | 0.18 |

Full handshakes, and sockets made: ours (waits) 220, 220; ours (async) 220, 220; web-transport-quinn (current) 220, 1; web-transport-quinn (multi) 220, 1; wtransport (current) 220, 1; wtransport (multi) 220, 1; webtransport-go 220, 1.

#### A session, each on a connection of its own, that resumes the TLS session before it

| Client | Sessions/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 2,588 | 345 | 642 | 150 | 1,108,867 | 469,673 | 3.45 | 1.00 |
| ours (async) | 2,137 | 410 | 796 | 226 | 1,435,408 | 715,974 | 3.70 | 0.92 |
| web-transport-quinn (current) | 1,258 | 765 | 1,292 | 615 | 6,637,152 | 2,173,809 | 278 | 1.35 |
| wtransport (current) | 1,331 | 734 | 1,039 | 528 | 6,210,827 | 1,895,946 | 150 | 0.62 |
| webtransport-go | 1,289 | 759 | 1,296 | 879 | 7,724,584 | 2,792,736 | 13.6 | 0.71 |

Full handshakes, and sockets made: ours (waits) 1, 220; ours (async) 1, 220; web-transport-quinn (current) 1, 1; web-transport-quinn (multi) 1, 1; wtransport (current) 1, 1; wtransport (multi) 1, 1; webtransport-go 1, 1.

#### A datagram of 32 B there and back

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 27,267 | 35.9 | 48.0 | 11.7 | 71,219 | 35,931 | 3.05 | 0.75 |
| ours (async) | 23,293 | 42.5 | 55.1 | 18.2 | 105,740 | 54,864 | 3.16 | 0.73 |
| web-transport-quinn (multi) | 22,418 | 44.1 | 61.6 | 21.9 | 167,609 | 67,802 | 5.59 | 0.67 |
| wtransport (current) | 22,736 | 43.2 | 77.7 | 21.4 | 178,084 | 69,571 | 4.59 | 0.68 |
| webtransport-go | 20,587 | 47.6 | 68.1 | 45.6 | 271,372 | 139,513 | 11.1 | 0.75 |
| fails-components (Node) | 15,502 | 64.2 | 83.6 | 44.4 | 321,351 | 132,625 | 32.1 | 0.43 |
| Chrome 159 | 14,334 | 70.0 | 115 | 67.4 | 428,653 | 211,790 | 1070 | 0.21 |

#### 32 B there and back on a stream of its own

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 20,058 | 49.1 | 84.1 | 15.1 | 95,514 | 46,382 | 3.08 | 0.93 |
| ours (async) | 17,959 | 55.0 | 101 | 21.5 | 136,444 | 65,324 | 3.19 | 0.87 |
| web-transport-quinn (multi) | 16,014 | 62.0 | 88.9 | 35.2 | 255,828 | 105,430 | 5.63 | 1.00 |
| wtransport (current) | 16,013 | 61.9 | 86.8 | 34.3 | 252,631 | 102,736 | 4.58 | 1.02 |
| webtransport-go | 14,767 | 65.7 | 121 | 74.1 | 418,509 | 227,499 | 13.2 | 1.08 |
| fails-components (Node) | 9,984 | 97.8 | 163 | 94.3 | 761,751 | 306,599 | 92.4 | 0.70 |
| Chrome 159 | 6,634 | 145 | 230 | 186 | 1,317,568 | 581,225 | 1123 | 0.45 |

#### 32 B there and back on one stream

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 28,985 | 33.9 | 45.6 | 10.1 | 61,022 | 30,421 | 3.06 | 0.75 |
| ours (async) | 24,855 | 39.6 | 51.6 | 16.1 | 95,124 | 48,332 | 3.13 | 0.65 |
| web-transport-quinn (current) | 23,457 | 42.2 | 64.6 | 18.9 | 154,710 | 60,909 | 4.64 | 0.62 |
| wtransport (current) | 23,758 | 41.7 | 56.0 | 18.4 | 154,866 | 58,814 | 4.63 | 0.63 |
| webtransport-go | 23,266 | 42.2 | 56.5 | 32.7 | 202,961 | 101,885 | 9.20 | 0.65 |
| fails-components (Node) | 16,449 | 60.2 | 76.7 | 39.3 | 285,032 | 117,741 | 31.7 | 0.41 |
| Chrome 159 | 15,026 | 65.0 | 110 | 62.0 | 407,197 | 193,120 | 1070 | 0.21 |

#### 1 KB echoed on a stream of its own, 100 at a time

| Client | Streams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 80,567 | 8.46 | 45,095 | 28,531 | 4.25 | 5.82 |
| ours (async) | 53,794 | 30.9 | 123,251 | 102,280 | 5.42 | 3.87 |
| web-transport-quinn (current) | 75,271 | 11.1 | 69,005 | 38,682 | 5.41 | 5.61 |
| wtransport (current) | 75,706 | 11.2 | 71,374 | 38,782 | 5.16 | 5.84 |
| webtransport-go | 60,392 | 58.7 | 183,445 | 201,266 | 16.0 | 5.32 |
| fails-components (Node) | 13,297 | 83.4 | 705,951 | 279,515 | 149 | 1.19 |
| Chrome 159 | 15,069 | 157 | 1,148,776 | 532,756 | 1151 | 1.50 |

#### Download on one stream

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 282 | 2.28 | 16,395 | 6,974 | 3.19 | 2.02 |
| ours (async) | 283 | 3.72 | 23,787 | 12,113 | 3.48 | 2.00 |
| web-transport-quinn (current) | 237 | 4.28 | 33,826 | 14,859 | 4.98 | 2.24 |
| wtransport (current) | 239 | 4.24 | 35,536 | 14,250 | 4.91 | 2.26 |
| webtransport-go | 151 | 19.6 | 66,338 | 65,964 | 12.5 | 2.44 |
| fails-components (Node) | 136 | 8.10 | 85,161 | 26,925 | 42.8 | 0.80 |
| Chrome 159 | 231 | 7.42 | 44,388 | 26,118 | 1129 | 0.84 |

#### Download on 100 streams

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 292 | 2.25 | 16,597 | 6,923 | 3.95 | 2.15 |
| ours (async) | 257 | 8.45 | 35,090 | 27,921 | 7.48 | 2.18 |
| web-transport-quinn (current) | 250 | 4.04 | 33,213 | 13,576 | 5.39 | 2.35 |
| wtransport (current) | 246 | 4.09 | 33,503 | 13,983 | 5.19 | 2.34 |
| webtransport-go | 163 | 18.1 | 64,822 | 59,707 | 23.9 | 2.47 |
| fails-components (Node) | 130 | 8.44 | 85,626 | 29,331 | 41.6 | 0.83 |
| Chrome 159 | 216 | 13.6 | 100,368 | 46,432 | 1159 | 0.92 |

#### Upload on one stream

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 281 | 3.48 | 20,323 | 11,782 | 4.95 | 2.89 |
| ours (async) | 249 | 4.49 | 23,532 | 15,271 | 5.03 | 2.86 |
| web-transport-quinn (current) | 201 | 5.09 | 40,881 | 16,842 | 5.19 | 1.98 |
| wtransport (current) | 207 | 4.94 | 41,764 | 16,192 | 4.97 | 2.00 |
| webtransport-go | 142 | 18.3 | 81,381 | 61,304 | 11.8 | 2.24 |
| fails-components (Node) | 77.5 | 13.8 | 110,428 | 44,644 | 36.5 | 1.19 |
| Chrome 159 | 217 | 5.33 | 35,966 | 18,402 | 1061 | 1.21 |

#### Upload on 100 streams

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 289 | 3.52 | 20,121 | 12,020 | 11.4 | 3.02 |
| ours (async) | 276 | 4.29 | 22,404 | 14,563 | 11.4 | 2.96 |
| web-transport-quinn (current) | 205 | 4.98 | 41,080 | 15,994 | 5.45 | 2.15 |
| wtransport (current) | 207 | 4.95 | 41,842 | 15,731 | 5.09 | 2.10 |
| webtransport-go | 150 | 17.7 | 80,190 | 59,080 | 13.3 | 2.33 |
| fails-components (Node) | 75.4 | 14.4 | 113,144 | 48,135 | 71.7 | 1.21 |
| Chrome 159 | 221 | 5.31 | 37,945 | 17,867 | 1094 | 1.31 |

#### Datagrams of 1,000 B received

| Client | Datagrams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Lost | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 218,649 | 2.86 | 20,995 | 8,950 | 3.09 | 0.0% | 2.25 |
| ours (async) | 223,426 | 4.58 | 31,008 | 15,196 | 3.30 | 0.0% | 2.16 |
| web-transport-quinn (current) | 178,293 | 5.46 | 42,032 | 18,805 | 5.13 | 0.0% | 2.43 |
| wtransport (current) | 202,429 | 4.83 | 47,425 | 16,299 | 8.47 | 0.0% | 2.42 |
| webtransport-go | 113,574 | 27.1 | 94,384 | 90,492 | 13.7 | 0.0% | 2.66 |
| fails-components (Node) | 91,770 | 12.8 | 128,702 | 45,312 | 71.2 | 0.0% | 0.85 |
| Chrome 159 | 167,642 | 16.3 | 107,975 | 56,428 | 1141 | 0.0% | 0.96 |

#### Datagrams of 1,000 B sent, as the server got them

| Client | Datagrams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Lost | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 202,449 | 4.63 | 27,346 | 15,592 | 5.27 | 0.0% | 3.00 |
| ours (async) | 191,744 | 5.77 | 31,411 | 19,305 | 5.38 | 0.0% | 2.34 |
| web-transport-quinn (current) | 147,708 | 6.76 | 55,025 | 22,456 | 5.92 | 0.0% | 1.72 |
| wtransport (current) | 141,753 | 6.91 | 56,380 | 22,835 | 5.84 | 0.0% | 2.21 |
| webtransport-go | 105,246 | 26.1 | 117,986 | 87,278 | 14.9 | 0.0% | 1.93 |
| fails-components (Node) | 35,420 | 22.9 | 164,187 | 71,504 | 33.6 | 0.0% | 0.82 |
| Chrome 159 | 31,618 | 35.4 | 228,891 | 106,389 | 1095 | 0.0% | 0.66 |

UDP records in the kernel: 102, sockets: 49.


## 2026-12-28, 23:45: all four ways, by our own client (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 7.85 from what had just ended)

`./compare --sockets --rounds 4 --clients '^ours'`, every other round in the opposite order. **Shared**: one socket for each server, connected. **By all**: one for all servers, not connected. 624 UDP records for 48 sockets before, 625 for 47 after. Everybody made as many sockets as its way says: 420, 1 or 2, 1, 1 in turn (for tasks handing on made 298 and 52 to Rust's server); 5 of 420 with 8 servers when shared; 1 of 1,001 when they stay open.
Sessions, trips, or MB a second (the client's CPU for each, µs; of downloads for each KB).

| Rust's server | waits: own | handed on | shared | by all | async: own | handed on | shared | by all |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| sessions in turn, full handshakes | 1,100 (235) | **1,155** (217) | 1,147 (221) | 1,067 (280) | 1,028 (325) | **1,048** (307) | 1,033 (347) | 909 (467) |
| resumed | 1,140 (203) | **1,185** (194) | 1,181 (196) | 1,103 (248) | 1,068 (293) | **1,095** (270) | 1,089 (308) | 989 (397) |
| 16 at a time | 2,047 (332) | **2,073** (306) | 2,032 (400) | 2,047 (461) | 2,035 (454) | **2,039** (429) | 2,023 (530) | 1,991 (619) |
| with 8 servers | 1,096 (237) | **1,101** (237) | 1,088 (249) | 1,066 (278) | 1,023 (327) | **1,027** (328) | 1,014 (342) | 958 (430) |
| 1,000 open | – | – | – | – | 1,715 (490) | 1,701 (494) | **1,733** (540) | 1,718 (644) |
| 8 downloads, MB/s | 93 (10.3) | 88 (10.7) | 92 (18.7) | **97** (19.2) | 83 (13.4) | **85** (13.2) | **85** (13.5) | **85** (15.6) |
| trips beside a download | 14,600 (44) | **15,473** (44) | 11,557 (94) | 8,402 (154) | 12,336 (83) | **12,349** (83) | 11,595 (91) | 8,637 (139) |

| Go's server | waits: own | handed on | shared | by all | async: own | handed on | shared | by all |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| sessions in turn, full handshakes | **1,620** (222) | 1,465 (198) | 1,475 (202) | 1,336 (259) | 1,240 (305) | **1,305** (279) | 1,266 (308) | 1,178 (367) |
| resumed | 1,508 (190) | 1,572 (166) | **1,629** (164) | 1,448 (218) | 1,340 (276) | **1,409** (249) | 1,377 (280) | 1,282 (329) |
| 16 at a time | 4,006 (321) | **4,067** (286) | 3,934 (366) | 3,781 (439) | 3,749 (461) | **3,795** (414) | 3,657 (497) | 3,561 (582) |
| with 8 servers | 1,328 (229) | **1,341** (228) | 1,311 (241) | 1,278 (264) | 1,197 (318) | **1,204** (317) | 1,176 (331) | 1,125 (376) |
| 1,000 open | – | – | – | – | 5,740 (463) | **5,782** (454) | 5,584 (499) | 4,724 (587) |
| 8 downloads, MB/s | 142 (4.7) | 143 (4.7) | 139 (8.4) | **146** (10.5) | 138 (7.5) | 138 (7.1) | 138 (7.7) | **145** (8.2) |
| trips beside a download | 4,249 (136) | **4,670** (127) | 4,480 (235) | 3,627 (328) | **4,487** (219) | 4,429 (220) | 3,978 (248) | 3,870 (298) |

- **A socket of its own stays the default.** Nothing is ahead of it by more than 5% but handing on or sharing for sessions in turn (up to 8%), and those let others link connections by their port. (1,620 to Go's server is one row against the other three, with more CPU than those: chance, as at 23:30.)
- **Handed on**: the least CPU for short sessions, 4 to 13% less than own, one after the other to one server. It isn't slower anywhere.
- **Shared, one for each server**: as good as handing on for blocking sessions in turn. For tasks it takes as much CPU as an own one, or 7% more, since one thread reads for all and wakes the reader. With several connections at once each datagram goes through that thread and a copy: 14 to 20% more CPU for blocking sessions 16 at a time (8 to 17% for tasks), and
  **for threads twice as much for trips beside a download and 80% more for downloads**, as they had read by themselves (tasks: 1 to 13%, as somebody waited for them before, too).
- **One for all servers**: 15 to 45% more CPU for each session than own, and up to 40% fewer trips beside a download. That's the system's work for sockets that aren't connected: it looks for the way with every send (400,000 instructions more for each session).
- **What sharing saves is descriptors**, 1 instead of 1,001, and 4% of the memory (153 against 160 MB for 1,000 sessions). It isn't faster at 1,000 at once: 1% more, or 3% fewer.
- So: `own` unless there's a reason; `handedOn` for many short connections one after another; `sharedPerServer` for hundreds of connections to one server where descriptors are few; `sharedByAll` for the same to many servers.

The first trial of sharing had sessions that took exactly 1, 2, or 3 s: several threads in `sendmsg_x` with one socket at a time lose datagrams (`../LESSONS.md`, "One socket for many connections"). Sends take turns since.

## 2026-12-28, 23:30: own, shared, or handed on (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2.5)

`./compare --sockets --rounds 3`, every other round in the opposite order; 52 UDP records for 48 sockets before, 51 after. What the ways are: `README.md`. Everybody made as many sockets as its way says: ours that hands on 1 or 2 instead of 420 in turn, 32 to 78 of 880 with 16 at a time, 416 of 420 with 8 servers, 1,000 of 1,001 when they stay open.
Sessions, trips, or MB a second; the better of a pair is bold where they're more than 3% apart.

| Rust's server | ours (waits): own / handed on | ours (async) | quinn, one thread: own / shared | quinn, many threads | wtransport, one thread |
|---|--:|--:|--:|--:|--:|
| sessions in turn, full handshakes | 1,085 / **1,120** | 989 / 1,018 | 681 / **709** | 677 / **700** | 446 / **475** |
| resumed | 1,116 / **1,161** | 1,032 / 1,052 | 701 / **736** | 695 / **731** | 473 / 484 |
| 16 at a time | 2,054 / 2,044 | 2,030 / 2,028 | 1,166 / **1,276** | 1,740 / 1,788 | 678 / **730** |
| with 8 servers | 1,080 / 1,076 | 994 / 999 | 681 / **719** | 675 / **699** | 460 / 473 |
| 1,000 open | – | 1,696 / 1,690 | 1,128 / **1,222** | 1,599 / **1,660** | 650 / **686** |
| 8 downloads, MB/s | **100** / 95 | 94 / 92 | 94 / **97** | 101 / **117** | **95** / 91 |
| trips beside a download | 14,772 / 14,443 | 11,834 / 12,100 | 5,251 / **7,452** | **8,832** / 7,651 | 5,194 / **6,474** |

| Go's server | ours (waits) | ours (async) | quinn, one thread | quinn, many threads | wtransport, one thread | webtransport-go |
|---|--:|--:|--:|--:|--:|--:|
| sessions in turn, full handshakes | **1,531** / 1,483 | 1,233 / **1,293** | 818 / **848** | 815 / **845** | 483 / 492 | 863 / **941** |
| resumed | 1,448 / **1,546** | 1,317 / **1,383** | 867 / **917** | 868 / **899** | 505 / 516 | 933 / **1,019** |
| 16 at a time | 4,022 / 3,952 | 3,835 / 3,858 | 1,165 / **1,300** | **3,971** / 2,032 | 729 / **774** | **2,994** / 2,767 |
| with 8 servers | **1,534** / 1,322 | 1,159 / 1,194 | 822 / **856** | 819 / **851** | 478 / 489 | 847 / **920** |
| 1,000 open | – | 5,549 / 5,669 | 1,175 / **1,347** | **3,804** / 1,841 | 679 / **728** | 3,530 / **3,763** |
| 8 downloads, MB/s | 137 / 138 | 134 / 135 | 142 / 143 | 136 / **141** | 142 / **147** | 130 / 129 |
| trips beside a download | 4,230 / 4,256 | 4,201 / 4,243 | 3,055 / **3,192** | **3,739** / 3,324 | 2,865 / **3,089** | **3,706** / 3,379 |

- **Handing on**: up to 7% more sessions in turn, and 4 to 13% less CPU, to one server; nothing with 16 at a time or 8 servers (1,322 against 1,534 there is one row of four, with the same CPU and as many sockets made: chance).
- **Sharing, to those on quinn and quic-go**: 2 to 9% more sessions in turn. On one thread also 8 to 15% more with many at a time, and up to 42% more trips beside a download. **On many threads one socket is a bottleneck** where the server isn't: half the sessions of an own one each, 16 at a time or 1,000 open.
- **Memory is the same either way**: with 1,000 open ours takes 160 to 167 MB, webtransport-go 98 and 112, those on quinn 1,240 to 1,280. What sharing saves is descriptors: 1 instead of 1,001.
- That's what sharing is worth to them: their own sockets aren't connected either, and quinn's come with an endpoint each. What it's worth to us only our own can show.

## 2026-12-28, 22:50: everyone, right after a restart (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5.3)

`./compare`, two rounds, the best told, versions as below. Before the restart the kernel had 69,800 records of closed UDP sockets, and after it as many as there were open ones. **So these replace the rates of everything below, which were that kernel's**: who has a socket that isn't connected gained most.
What UDP does by itself: 48,606 trips and 241,255 datagrams a second to a connected socket, 43,319 and 158,332 to one that isn't (24,868 before).

| Rate (CPU, µs) | ours (waits) | ours (async) | web-transport-quinn | wtransport | webtransport-go | Node | Chrome |
|---|--:|--:|--:|--:|--:|--:|--:|
| **Rust's server**: sessions, full handshakes | **979** (262) | 822 (423) | 638 (1,059) | 450 (1,552) | – | 680 (874) | 81 (3,263) |
| sessions, resumed | 947 (241) | **978** (307) | 700 (798) | 476 (1,376) | – | – | – |
| datagram trips | **35,476** (9.0) | 28,639 (14.9) | 24,298 (21.6) | 23,217 (22.9) | – | 16,742 (41.7) | 11,480 (94.9) |
| trips, a stream each | **24,830** (10.8) | 21,874 (17.5) | 20,714 (22.1) | 21,163 (22.1) | – | 7,606 (108) | 4,896 (218) |
| trips on one stream | **34,902** (8.7) | 28,677 (14.6) | 23,740 (21.9) | 23,351 (21.5) | – | 16,298 (41.9) | 12,961 (83.7) |
| 1 KB echoed, 100 streams at a time | **52,715** (8.9) | 40,736 (39.9) | 49,510 (16.9) | 48,610 (16.9) | – | 11,791 (93.4) | 10,761 (205) |
| download, MB/s | **267** (1.5) | 245 (3.0) | **267** (3.3) | 245 (3.7) | – | 104 (10.4) | 187 (7.9) |
| on 100 streams | **251** (1.7) | 218 (7.2) | 234 (3.7) | 227 (3.8) | – | 102 (10.6) | 189 (12.1) |
| upload, MB/s | **392** (2.6) | 355 (3.1) | 204 (5.0) | 206 (4.9) | – | 71 (14.9) | 251 (6.4) |
| on 100 streams | 361 (2.8) | **381** (2.9) | 179 (5.7) | 174 (5.8) | – | 70 (15.5) | 237 (6.9) |
| datagrams received | **199,492** (2.2) | 184,872 (4.2) | 168,027 (5.4) | 181,131 (5.5) | – | 70,817 (16.5) | 136,704 (20.1) |
| datagrams sent | **310,790** (3.1) | 284,489 (3.6) | 156,712 (6.2) | 150,471 (6.5) | – | 30,479 (25.9) | 25,834 (47.5) |
| **Go's server**: sessions, full handshakes | **1,593** (228) | 1,198 (322) | 834 (878) | 490 (1,397) | 924 (924) | 943 (735) | 89 (3,122) |
| sessions, resumed | **1,601** (171) | 1,369 (258) | 892 (838) | 513 (1,276) | 1,002 (888) | – | – |
| datagram trips | **23,341** (12.6) | 19,626 (20.9) | 17,172 (28.4) | 16,446 (30.2) | 15,517 (53.9) | 12,219 (54.3) | 10,791 (94.6) |
| trips, a stream each | **16,089** (17.8) | 14,471 (26.1) | 12,408 (43.0) | 12,464 (42.6) | 10,126 (97.5) | 6,906 (120) | 4,415 (263) |
| trips on one stream | **25,441** (10.8) | 20,810 (18.5) | 18,195 (25.2) | 18,073 (25.4) | 18,509 (36.3) | 13,692 (47.5) | 11,536 (91.4) |
| 1 KB echoed, 100 streams at a time | **87,908** (8.2) | 46,495 (34.6) | 77,711 (11.4) | 75,857 (11.5) | 59,147 (49.9) | 11,384 (97.1) | 10,116 (222) |
| download, MB/s | **172** (2.8) | 170 (5.1) | 164 (5.9) | 159 (6.0) | 143 (17.8) | 99 (11.0) | 145 (12.2) |
| on 100 streams | **178** (2.9) | 171 (10.6) | 161 (5.9) | 168 (11.8) | 142 (18.6) | 97 (11.2) | 146 (19.2) |
| upload, MB/s | **260** (3.0) | 259 (3.8) | 165 (6.2) | 163 (6.3) | 119 (20.6) | 63 (16.9) | 207 (7.2) |
| on 100 streams | **271** (3.1) | 251 (4.6) | 162 (6.3) | 165 (6.2) | 122 (20.4) | 61 (17.7) | 202 (8.2) |
| datagrams received | **133,035** (3.9) | 129,479 (7.0) | 119,614 (7.8) | 123,203 (7.8) | 102,475 (25.1) | 68,340 (16.9) | 102,169 (21.4) |
| datagrams sent | **182,744** (4.8) | 179,694 (5.2) | 111,026 (8.9) | 115,270 (8.6) | 85,169 (29.3) | 27,998 (29.2) | 23,960 (53.7) |

- **One of our two clients is first in every row**, level with web-transport-quinn on one row (a download on one stream from Rust's server). The leads are small where the server or the kernel is what's waited for (downloads, 100 streams at once: up to 1.1 times), and 1.2 to 2 times in trips, sessions, uploads, and datagrams sent. The blocking one takes the least CPU in all.
- **Behind**: the client for tasks with 100 streams at once (40,736 and 46,495 echoes a second against 49,510 and 77,711; 35 to 40 µs of CPU each against 11 to 17, webtransport-go's 50), and in downloads on 100 streams (twice quinn's CPU). Uploads on 100 streams take our clients 21 to 27 MB of memory against 5.
- **"Ten to twenty times the rate for downloads, by the connected socket" was the old kernel**: it's 1.0 to 1.2 times.

## 2026-12-28, 22:00: sessions with full handshakes and with resumed ones, and a socket kept for the next (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 6)

`./compare --rounds 3 setup setup-resumed`, 200 sessions in turn; of a library's two runtimes the faster. **Until today `setup` wasn't the same for all**: the clients in Rust and Go shook hands in full, and ours resumed, swurl's default, which the README said nobody did. So ours had less to do in every table below, before its socket was kept too.
Now there's a scenario for each, and every client counts its full handshakes: 220 of 220 in the one, 1 of 220 in the other, for everybody.

| Sessions/s (CPU, µs) | Rust's server, full | resumed | Go's server, full | resumed |
|---|--:|--:|--:|--:|
| ours (waits) | **124** (939) | **390** (269) | 131 (909) | 699 (189) |
| ours (async) | 118 (1,437) | 334 (408) | 148 (1,023) | **828** (285) |
| web-transport-quinn | 103 (2,150) | 101 (2,384) | 140 (2,771) | 139 (2,785) |
| wtransport | 123 (2,305) | 124 (2,585) | 180 (1,711) | 175 (1,794) |
| webtransport-go | – | – | **215** (1,247) | 245 (1,077) |

- **With full handshakes ours is level with the clients on quinn at Rust's server, and behind webtransport-go at Go's** (0.7 times). It takes the least CPU of all.
- **With resumed ones ours makes 3.1 times as many as the next, and 3.4 times with Go's server.** Between runs that moved a lot: 390 to 700 at Rust's server. Before a socket was kept it was at 119 to 122, and 125 to 156, resuming too: the gain is the socket's, not the resumption's, which gives nobody else more than a seventh.
- **What's kept, and by whom:** the others have one socket for all of their connections, as QUIC allows; it isn't connected, which macOS sends from slowly ("What the system does to it" in `README.md`). Ours is connected, and was a new one each time. It goes to the next connection only where TLS sessions are resumed,
  since either lets a server tell that two connections are one client's.
- **All rates are low on this evening, and it was the kernel: see 22:50, above.** a trip between sockets that aren't connected took 230 µs (4,250 to 4,660 a second), 100 when the README was written. The kernel had 69,800 records of UDP sockets that nobody had open (`sysctl net.inet.udp.pcbcount`; `netstat` showed 50). That the one is from the other is likely, but wasn't shown,
  nor who left them: not these clients, nor the tests of Bytes, swurl, and swerf. On the 27th web-transport-quinn made 368 and 440, webtransport-go 619. To be measured again after a restart.

## 2026-12-28: with Rust 1.101 and current packages (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4.6)

`./compare` again, versions as below but for Rust 1.101.0 (1.100.1), tokio 1.55.1, and quic-go 0.67.0. **No place changes**: one of our two clients has the best rate in every row but sessions, and the least CPU in all. 263 of 357 figures (rates, CPU, instructions) are within 12%.

- **The clients on quinn** show 13 to 21% fewer instructions where packets are small (a datagram there and back 166 K -> 138 K). It isn't the compiler or their packages: the programs of the 27th, run today in turn with the new ones, need 137 K too.
  What differed on that evening wasn't looked into.
- **By the clock most rows move by up to 20% between two such runs**, and those of whoever sends through a socket that isn't connected by more, up and down (webtransport-go's CPU for downloads +59%, wtransport's twice as much with a fifth fewer instructions,
  as it is on efficiency cores).
- The best of ours: downloads 343 MB/s for tasks (301), 32 B there and back 13,128 a second (14,123).

## 2026-12-27, 16:40: ours after its memory was cut (the same machine)

Our client before (`5d5003c`) and after, one run each against web-transport-quinn's server, three rounds, the best told. The blocking client: download on one stream 348 -> 345 MB/s, on 100 streams 311 -> 335, 1 KB echoed on 100 streams at a time 22,170 -> 22,774 a second,
datagrams received 239,005 -> 234,275 a second, a trip on one stream 78.5 -> 69.0 µs, uploads 34 -> 33 to 35 MB/s: the same within what runs differ by. An idle session takes 104 KB instead of 280 (`swurl/RESULTS.md`).

Until it was found, acknowledging every finished stream at once cost 20% of the rate with 100 streams at a time, and four to five times the `sendto` calls. Now it's done only where something is owed and the path's least round trip is 2 ms or more.

## 2026-12-27: everyone, for the first time (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3)

web-transport-quinn 0.15.1 (rind) and wtransport 0.7.2 (ring) on quinn, the faster of tokio's runtimes told; webtransport-go 0.14.0, go1.27.5; @fails-components/webtransport 1.6.14 on Node 26.15.1; Chrome 159. Two rounds, the best told; nothing else of ours running.
What UDP does here by itself, trips and datagrams of 1,452 B a second: 46,795 and 308,634 to a socket that's connected to its sender, 8,972 and 24,868 to one that isn't.

### What it says

- **The blocking client is the cheapest in every row**: a trip costs it 9 to 12 µs of CPU against 22 to 33 for Rust's clients, 1 KB received 1.1 µs against 10.6, 1 KB sent 2.0 against 8.6, a datagram received 1.8 against 15 and sent 3.0 against 12.
- **Trips and transfers run at 1.7 to 22 times the rate of the clients on quinn, quic-go, and quiche**, and that's mostly the connected socket (above): downloads run at 319 MB/s, Chrome's, whose socket is connected too, at 215, and those of the others, whose sockets aren't, at 13 to 16. Compare the CPU instead.
- **It loses no datagram**, in or out. Of the others some lose up to 19% with the server in Rust, and Node's package loses most of those it sends.
- **The client for tasks** costs 1.0 to 5 times as much as the blocking one, by the work: a hop between threads for each trip, a visit to the session's lock for each operation.

### What we lose, and why

- **Sessions a second**: 213 against web-transport-quinn's 368, and 285 against webtransport-go's 619 with a server in Go. The blocking client uses less CPU for one than they do (771 against 935 µs, 630 against 953) and a quarter of the instructions; the time is spent
  waiting. What for wasn't traced. One difference: each of our sessions makes, connects, and closes a UDP socket of its own, where web-transport-quinn keeps one for all; everything after the handshake gains from the connected socket. A client that opens many sessions to one server could share a connection; none does here.
- **A session for tasks costs more CPU than web-transport-quinn's**, 1,022 against 935 µs: the handshake has a thread of its own.
- **100 streams at once with tasks**: 36 µs of CPU a stream against 29 for Rust's clients, with 40% fewer instructions and 2.7 times the rate. The tasks wait for one lock, and wake each other more often, the faster it goes. The blocking client needs 9.4.
- **Uploads on 100 streams take 23 to 29 MB of memory**, against 9 to 10. (Traced and fixed on 2026-12-31: fragmentation, by rings that grew; 11 MB now.) Not traced then: at most 4 MB of data wait at first, so most of it must be the streams' rings, whose memory grows with what was in them once.
- By the clock everybody sends at 14 to 35 MB/s: the servers' sockets aren't connected.

What only our own other half has spoken: draft 17's settings (nobody else has them yet), so that's untested for interoperability. Older drafts are what these servers and Chrome speak.

### Against web-transport-quinn 0.15.1

#### A session, each on a connection of its own

| Client | Sessions/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 213 | 4,068 | 6,415 | 771 | 1,908,261 | 2,161,140 | 3.02 | 0.24 |
| ours (async) | 174 | 5,507 | 8,458 | 1,022 | 2,183,991 | 2,646,307 | 3.22 | 0.25 |
| web-transport-quinn (current) | 368 | 2,584 | 3,279 | 935 | 7,763,246 | 2,895,509 | 45.9 | 0.31 |
| wtransport (multi) | 279 | 3,215 | 9,011 | 1,571 | 16,080,350 | 4,891,346 | 41.8 | 0.28 |
| fails-components (Node) | 144 | 7,961 | 9,571 | 1,663 | 5,481,117 | 4,561,261 | 42.2 | 0.20 |
| Chrome 159 | 59.2 | 17,100 | 25,740 | 4,652 | 15,653,735 | 10,457,843 | 239 | 0.10 |

#### A datagram of 32 B there and back

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 14,123 | 68.0 | 89.5 | 9.73 | 55,028 | 29,708 | 2.61 | 0.16 |
| ours (async) | 10,177 | 91.7 | 142 | 18.2 | 87,002 | 54,838 | 2.64 | 0.16 |
| web-transport-quinn (multi) | 4,350 | 184 | 814 | 26.8 | 166,266 | 80,782 | 4.44 | 0.08 |
| wtransport (multi) | 4,401 | 176 | 707 | 32.9 | 198,732 | 98,986 | 4.45 | 0.07 |
| fails-components (Node) | 4,407 | 197 | 802 | 52.7 | 276,091 | 156,500 | 31.8 | 0.06 |
| Chrome 159 | 8,073 | 120 | 170 | 76.8 | 408,813 | 229,541 | 248 | 0.08 |

#### 32 B there and back on a stream of its own

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 10,531 | 92.4 | 138 | 11.5 | 59,113 | 34,519 | 2.64 | 0.24 |
| ours (async) | 10,693 | 85.9 | 158 | 19.1 | 97,702 | 57,203 | 2.75 | 0.22 |
| web-transport-quinn (multi) | 4,674 | 196 | 723 | 26.8 | 171,807 | 82,957 | 4.56 | 0.10 |
| wtransport (multi) | 4,856 | 189 | 326 | 26.6 | 174,411 | 82,329 | 4.44 | 0.12 |
| fails-components (Node) | 1,969 | 484 | 704 | 143 | 843,223 | 444,983 | 76.1 | 0.09 |
| Chrome 159 | 3,601 | 265 | 360 | 206 | 1,215,185 | 621,616 | 299 | 0.13 |

#### 32 B there and back on one stream

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 12,484 | 75.1 | 106 | 9.01 | 53,918 | 27,292 | 2.63 | 0.19 |
| ours (async) | 9,888 | 93.3 | 145 | 17.0 | 85,542 | 51,269 | 2.69 | 0.18 |
| web-transport-quinn (multi) | 4,312 | 188 | 703 | 28.1 | 166,554 | 85,859 | 4.53 | 0.07 |
| wtransport (current) | 5,529 | 176 | 218 | 22.3 | 165,631 | 69,118 | 4.03 | 0.08 |
| fails-components (Node) | 4,853 | 198 | 248 | 47.1 | 274,521 | 145,128 | 31.4 | 0.07 |
| Chrome 159 | 8,072 | 120 | 160 | 67.9 | 358,703 | 203,844 | 249 | 0.08 |

#### 1 KB echoed on a stream of its own, 100 at a time

| Client | Streams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 22,238 | 9.37 | 44,233 | 26,840 | 4.31 | 1.03 |
| ours (async) | 18,080 | 36.1 | 104,803 | 94,713 | 5.17 | 0.83 |
| web-transport-quinn (multi) | 6,794 | 29.5 | 173,961 | 90,312 | 5.03 | 0.19 |
| wtransport (multi) | 6,666 | 29.1 | 179,052 | 89,362 | 4.92 | 0.19 |
| fails-components (Node) | 2,835 | 118 | 783,790 | 360,326 | 124 | 0.15 |
| Chrome 159 | 6,913 | 163 | 1,056,358 | 500,366 | 329 | 0.32 |

#### Download on one stream

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 319 | 1.13 | 7,693 | 3,437 | 3.33 | 0.98 |
| ours (async) | 301 | 1.88 | 10,364 | 5,703 | 3.14 | 1.03 |
| web-transport-quinn (current) | 14.5 | 10.6 | 65,013 | 32,077 | 22.5 | 0.09 |
| wtransport (current) | 14.7 | 10.7 | 68,486 | 32,757 | 25.1 | 0.09 |
| fails-components (Node) | 15.8 | 16.6 | 124,298 | 51,127 | 35.3 | 0.06 |
| Chrome 159 | 215 | 3.92 | 26,779 | 11,883 | 300 | 0.35 |

#### Download on 100 streams

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 302 | 1.14 | 9,218 | 3,461 | 3.91 | 1.00 |
| ours (async) | 239 | 5.48 | 23,391 | 16,489 | 6.30 | 1.02 |
| web-transport-quinn (current) | 14.5 | 10.9 | 65,787 | 33,110 | 25.4 | 0.10 |
| wtransport (current) | 14.5 | 10.9 | 67,546 | 33,312 | 24.8 | 0.09 |
| fails-components (Node) | 15.6 | 17.5 | 122,913 | 53,025 | 38.7 | 0.07 |
| Chrome 159 | 188 | 8.01 | 57,321 | 24,380 | 327 | 0.36 |

#### Upload on one stream

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 34.5 | 2.01 | 16,724 | 6,257 | 5.41 | 0.18 |
| ours (async) | 34.8 | 2.07 | 17,083 | 6,409 | 5.89 | 0.17 |
| web-transport-quinn (current) | 20.0 | 8.59 | 62,668 | 26,450 | 8.89 | 0.12 |
| wtransport (multi) | 20.1 | 8.70 | 63,008 | 26,669 | 8.88 | 0.13 |
| fails-components (Node) | 16.8 | 14.9 | 104,389 | 45,784 | 33.0 | 0.12 |
| Chrome 159 | 28.8 | 10.8 | 66,663 | 32,144 | 239 | 0.18 |

#### Upload on 100 streams

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 33.1 | 2.38 | 17,893 | 7,229 | 23.0 | 0.24 |
| ours (async) | 33.4 | 3.33 | 20,541 | 9,773 | 26.6 | 0.24 |
| web-transport-quinn (multi) | 18.9 | 8.96 | 62,474 | 27,438 | 9.64 | 0.15 |
| wtransport (current) | 19.9 | 8.96 | 66,266 | 27,625 | 9.39 | 0.17 |
| fails-components (Node) | 15.6 | 16.2 | 109,139 | 49,966 | 56.5 | 0.12 |
| Chrome 159 | 28.3 | 11.3 | 67,659 | 33,155 | 273 | 0.19 |

#### Datagrams of 1,000 B received

| Client | Datagrams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Lost | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 208,838 | 1.81 | 9,956 | 5,474 | 2.98 | 0.0% | 1.04 |
| ours (async) | 211,159 | 2.62 | 14,561 | 7,985 | 3.33 | 0.0% | 1.01 |
| web-transport-quinn (current) | 10,441 | 15.1 | 90,210 | 45,556 | 4.31 | 18.6% | 0.09 |
| wtransport (current) | 9,849 | 17.5 | 113,653 | 53,583 | 4.36 | 12.1% | 0.08 |
| fails-components (Node) | 11,146 | 24.7 | 180,493 | 74,324 | 65.2 | 6.6% | 0.07 |
| Chrome 159 | 146,841 | 15.8 | 104,864 | 47,711 | 318 | 0.4% | 0.38 |

#### Datagrams of 1,000 B sent, as the server got them

| Client | Datagrams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Lost | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 24,278 | 2.97 | 23,849 | 9,041 | 5.03 | 0.0% | 0.18 |
| ours (async) | 23,915 | 3.39 | 25,446 | 10,267 | 4.78 | 0.0% | 0.19 |
| web-transport-quinn (multi) | 14,413 | 12.7 | 87,152 | 38,914 | 10.8 | 19.1% | 0.12 |
| wtransport (current) | 14,226 | 11.7 | 83,514 | 35,897 | 9.66 | 12.4% | 0.12 |
| fails-components (Node) | 11,540 | 38.8 | 282,500 | 117,642 | 31.7 | 78.2% | 0.10 |
| Chrome 159 | 22,734 | 44.5 | 249,055 | 132,201 | 276 | 0.0% | 0.17 |

### Against webtransport-go 0.14.0

#### A session, each on a connection of its own

| Client | Sessions/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 285 | 3,116 | 4,998 | 630 | 1,752,826 | 1,785,260 | 3.14 | 0.24 |
| ours (async) | 274 | 3,459 | 5,399 | 849 | 2,023,669 | 2,255,680 | 3.23 | 0.32 |
| web-transport-quinn (multi) | 440 | 2,128 | 3,944 | 1,182 | 7,852,543 | 3,586,785 | 123 | 0.60 |
| wtransport (current) | 308 | 2,712 | 6,882 | 1,371 | 14,846,826 | 4,290,509 | 45.8 | 0.36 |
| webtransport-go | 619 | 1,484 | 4,340 | 953 | 7,686,110 | 2,872,335 | 11.2 | 0.32 |
| fails-components (Node) | 140 | 2,550 | 48,305 | 1,113 | 4,373,682 | 3,243,947 | 41.4 | 0.24 |
| Chrome 159 | 54.2 | 17,895 | 32,080 | 4,560 | 15,410,663 | 10,465,672 | 239 | 0.13 |

#### A datagram of 32 B there and back

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 9,408 | 105 | 144 | 16.4 | 67,347 | 50,696 | 2.64 | 0.38 |
| ours (async) | 8,942 | 107 | 172 | 24.8 | 100,207 | 75,400 | 2.64 | 0.36 |
| web-transport-quinn (multi) | 4,197 | 256 | 729 | 29.8 | 188,579 | 92,224 | 4.53 | 0.14 |
| wtransport (multi) | 4,078 | 255 | 1,167 | 36.0 | 221,522 | 110,718 | 4.45 | 0.15 |
| webtransport-go | 3,763 | 280 | 706 | 52.1 | 272,921 | 157,463 | 9.98 | 0.17 |
| fails-components (Node) | 3,852 | 284 | 350 | 61.3 | 325,277 | 184,953 | 31.1 | 0.12 |
| Chrome 159 | 6,957 | 140 | 240 | 87.7 | 431,017 | 263,378 | 248 | 0.17 |

#### 32 B there and back on a stream of its own

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 8,309 | 118 | 193 | 20.3 | 88,264 | 62,080 | 2.66 | 0.46 |
| ours (async) | 5,918 | 161 | 321 | 34.3 | 145,098 | 101,877 | 2.70 | 0.50 |
| web-transport-quinn (current) | 3,079 | 321 | 368 | 45.1 | 259,677 | 138,528 | 4.20 | 0.20 |
| wtransport (current) | 2,973 | 325 | 443 | 46.7 | 261,554 | 142,326 | 4.16 | 0.21 |
| webtransport-go | 3,307 | 296 | 370 | 79.0 | 379,107 | 238,871 | 10.5 | 0.23 |
| fails-components (Node) | 2,174 | 443 | 560 | 139 | 863,336 | 435,208 | 75.0 | 0.17 |
| Chrome 159 | 3,356 | 295 | 405 | 248 | 1,321,132 | 748,926 | 299 | 0.32 |

#### 32 B there and back on one stream

| Client | Trips/s | p50, µs | p99, µs | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 8,540 | 116 | 212 | 12.4 | 56,043 | 37,745 | 2.64 | 0.35 |
| ours (async) | 9,627 | 99.5 | 160 | 19.9 | 88,878 | 59,607 | 2.70 | 0.32 |
| web-transport-quinn (multi) | 5,137 | 194 | 238 | 25.3 | 171,285 | 77,852 | 4.50 | 0.15 |
| wtransport (current) | 4,240 | 178 | 887 | 26.5 | 165,229 | 78,958 | 4.08 | 0.13 |
| webtransport-go | 5,193 | 184 | 245 | 33.3 | 187,255 | 101,224 | 7.89 | 0.17 |
| fails-components (Node) | 4,273 | 220 | 380 | 52.0 | 275,779 | 159,261 | 31.4 | 0.12 |
| Chrome 159 | 7,570 | 130 | 175 | 72.7 | 369,189 | 217,418 | 250 | 0.14 |

#### 1 KB echoed on a stream of its own, 100 at a time

| Client | Streams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 22,931 | 7.70 | 42,713 | 22,272 | 4.70 | 1.71 |
| ours (async) | 17,542 | 37.8 | 118,462 | 110,309 | 5.20 | 1.37 |
| web-transport-quinn (multi) | 4,638 | 40.9 | 227,319 | 124,790 | 5.17 | 0.35 |
| wtransport (multi) | 4,685 | 40.2 | 228,624 | 122,671 | 5.00 | 0.35 |
| webtransport-go | 4,357 | 78.9 | 328,911 | 236,217 | 11.9 | 0.40 |
| fails-components (Node) | 2,945 | 122 | 776,558 | 373,758 | 107 | 0.37 |
| Chrome 159 | 6,804 | 172 | 1,069,852 | 524,141 | 330 | 0.75 |

#### Download on one stream

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 230 | 1.71 | 9,483 | 5,175 | 3.14 | 1.71 |
| ours (async) | 231 | 2.65 | 11,817 | 8,052 | 3.33 | 1.74 |
| web-transport-quinn (current) | 13.5 | 11.9 | 70,307 | 36,634 | 4.45 | 0.16 |
| wtransport (current) | 13.3 | 12.1 | 71,521 | 37,239 | 4.42 | 0.16 |
| webtransport-go | 12.5 | 18.8 | 93,301 | 56,285 | 10.7 | 0.19 |
| fails-components (Node) | 14.6 | 18.9 | 134,281 | 57,617 | 34.5 | 0.13 |
| Chrome 159 | 163 | 7.40 | 39,087 | 22,413 | 304 | 0.70 |

#### Download on 100 streams

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 206 | 2.00 | 11,068 | 6,091 | 4.20 | 1.75 |
| ours (async) | 190 | 8.05 | 28,908 | 24,249 | 5.28 | 1.78 |
| web-transport-quinn (multi) | 13.5 | 12.7 | 74,410 | 39,009 | 5.20 | 0.17 |
| wtransport (current) | 13.3 | 11.5 | 70,311 | 35,298 | 4.59 | 0.17 |
| webtransport-go | 12.9 | 18.1 | 93,171 | 53,977 | 19.4 | 0.20 |
| fails-components (Node) | 14.7 | 19.7 | 133,838 | 60,094 | 38.0 | 0.14 |
| Chrome 159 | 158 | 16.2 | 96,570 | 48,874 | 328 | 0.72 |

#### Upload on one stream

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 31.9 | 2.37 | 17,659 | 7,296 | 5.73 | 0.46 |
| ours (async) | 32.1 | 2.55 | 18,628 | 7,758 | 5.89 | 0.45 |
| web-transport-quinn (current) | 17.2 | 9.82 | 66,598 | 30,209 | 7.67 | 0.26 |
| wtransport (current) | 17.7 | 9.38 | 68,718 | 28,943 | 7.45 | 0.30 |
| webtransport-go | 16.3 | 15.6 | 77,326 | 46,826 | 10.5 | 0.29 |
| fails-components (Node) | 14.5 | 17.7 | 113,227 | 54,284 | 33.0 | 0.27 |
| Chrome 159 | 27.8 | 12.2 | 69,565 | 35,333 | 238 | 0.47 |

#### Upload on 100 streams

| Client | MB/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Server, cores |
|---|--:|--:|--:|--:|--:|--:|
| ours (waits) | 33.1 | 2.66 | 18,855 | 8,098 | 29.4 | 0.51 |
| ours (async) | 32.7 | 3.64 | 21,709 | 10,988 | 24.6 | 0.53 |
| web-transport-quinn (current) | 17.8 | 10.1 | 69,263 | 31,013 | 9.55 | 0.28 |
| wtransport (multi) | 17.8 | 10.2 | 68,374 | 31,175 | 9.30 | 0.30 |
| webtransport-go | 16.4 | 15.3 | 77,886 | 45,925 | 11.8 | 0.28 |
| fails-components (Node) | 14.4 | 18.2 | 116,937 | 55,794 | 57.5 | 0.29 |
| Chrome 159 | 27.6 | 12.0 | 71,210 | 35,585 | 275 | 0.46 |

#### Datagrams of 1,000 B received

| Client | Datagrams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Lost | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 170,070 | 2.20 | 11,265 | 6,656 | 3.06 | 0.0% | 1.99 |
| ours (async) | 164,949 | 3.96 | 18,028 | 12,012 | 3.38 | 0.0% | 1.94 |
| web-transport-quinn (current) | 9,576 | 16.1 | 93,497 | 49,534 | 4.36 | 0.0% | 0.18 |
| wtransport (current) | 9,315 | 18.3 | 109,730 | 56,306 | 4.38 | 0.0% | 0.19 |
| webtransport-go | 8,997 | 28.4 | 137,267 | 84,247 | 12.1 | 0.0% | 0.22 |
| fails-components (Node) | 10,740 | 28.3 | 190,839 | 86,740 | 72.5 | 0.0% | 0.16 |
| Chrome 159 | 111,095 | 18.3 | 109,737 | 55,234 | 319 | 0.0% | 0.80 |

#### Datagrams of 1,000 B sent, as the server got them

| Client | Datagrams/s | CPU, µs | Instructions | Cycles | Peak memory, MB | Lost | Server, cores |
|---|--:|--:|--:|--:|--:|--:|--:|
| ours (waits) | 22,484 | 3.48 | 24,779 | 10,601 | 4.56 | 0.0% | 0.59 |
| ours (async) | 22,960 | 3.85 | 26,496 | 11,609 | 4.66 | 0.0% | 0.54 |
| web-transport-quinn (current) | 12,362 | 13.6 | 92,626 | 41,866 | 9.80 | 15.6% | 0.29 |
| wtransport (current) | 13,100 | 12.7 | 90,028 | 39,116 | 9.61 | 12.9% | 0.27 |
| webtransport-go | 11,783 | 23.4 | 119,618 | 70,097 | 12.4 | 0.0% | 0.29 |
| fails-components (Node) | 11,041 | 42.2 | 290,849 | 129,123 | 32.2 | 78.9% | 0.25 |
| Chrome 159 | 22,132 | 49.5 | 253,966 | 148,050 | 277 | 0.0% | 0.56 |
