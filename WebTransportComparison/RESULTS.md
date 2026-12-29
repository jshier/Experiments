# Results

`./compare`; what's measured, by whom, and what the system does to it: `README.md`. CPU, instructions, and cycles are the client's, for one unit of work: a session, a trip, a stream, a KB, a datagram.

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
- **All rates are low on this evening**: a trip between sockets that aren't connected took 230 µs (4,250 to 4,660 a second), 100 when the README was written. The kernel had 69,800 records of UDP sockets that nobody had open (`sysctl net.inet.udp.pcbcount`; `netstat` showed 50). That the one is from the other is likely, but wasn't shown,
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
- **Uploads on 100 streams take 23 to 29 MB of memory**, against 9 to 10. Not traced: at most 4 MB of data wait at first, so most of it must be the streams' rings, whose memory grows with what was in them once.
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
