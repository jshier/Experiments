# swerf: results

`./compare` makes the first table (`mise run compare`), `mise run bench` checks the gates. How it's built: [ARCHITECTURE.md](ARCHITECTURE.md).

## 2027-01-01: launching (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5)

A launch is mostly dyld looking up the symbols a program imports (`../LESSONS.md`, "What a launch costs, symbol by symbol"). `mise run build` is `Tools/build-cli` now, which links with optimization across the whole program, and the argument parser neither reflects nor decodes unless a package asks for it (`DynamicParsing` and `Codable`, `../NativeArchives/ARCHITECTURE.md`). 61 starts in turns by `posix_spawn`, without a shell; the least, and in brackets the median. Both programs stripped and signed with the hardened runtime.

| `--version` | 1.0.0 | now | |
|---|--:|--:|--:|
| M instructions | 31.0 | **21.6** | −30% |
| ms | 2.75 (3.02) | **1.88** (2.06) | −32% |
| Symbols looked up | 1,197 | **592** | |
| Size, MB | 2.48 | **1.40** | |

BytesJSON's `Encoder` and `Decoder`, which nothing here uses, were 160 of the symbols. 485 command lines give the same output and exit codes as 1.0.0.

## 2026-12-31: against iperf3 3.22.2 on the M3 Ultra (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3 to 4)

`./compare`, two passes of five rounds of a second each, over loopback, both ends the same program; medians. CPU time is what the system counts for each process, for each GB received, the mean of both passes. iperf3 before the arrow, swerf after it.

| Case | Gbit/s, first pass | second | Client, ms/GB | Server, ms/GB | Both, ms/GB | Lost |
|---|--:|--:|--:|--:|--:|--:|
| TCP | 61.23 → 62.64 | 60.49 → 61.18 | 90 → 40 | 50 → 37 | 140 → 77 |  |
| `-R` | 58.44 → 62.16 | 56.44 → 60.36 | 57 → 37 | 93 → 38 | 150 → 74 |  |
| `-P 4` | 31.87 → 67.68 | 31.18 → 65.09 | 220 → 120 | 234 → 35 | 454 → 155 |  |
| `-P 8` | 31.64 → 64.83 | 30.85 → 63.05 | 218 → 124 | 228 → 43 | 446 → 167 |  |
| `--bidir`, both ways together | 38.53 → 60.03 | 36.54 → 59.43 | 185 → 42 | 180 → 42 | 365 → 84 |  |
| `-Z` | 53.17 → 66.27 | 53.00 → 63.39 | 149 → 109 | 75 → 37 | 224 → 146 |  |
| `-l 1K` | 9.75 → 10.35 | 9.50 → 10.26 | 829 → 767 | 582 → 101 | 1,411 → 868 |  |
| `-b 1G` | 1.00 → 1.00 | 1.00 → 1.00 | 556 → 479 | 358 → 200 | 914 → 679 |  |
| UDP, `-b 0` | 13.80 → 32.27 | 13.57 → 31.95 | 584 → 248 | 213 → 42 | 796 → 290 | 49% → 0% |
| UDP, `-l 1400 -b 0` | 2.62 → 3.30 | 2.59 → 3.29 | 3,060 → 2,429 | 1,147 → 170 | 4,207 → 2,599 |  |
| UDP, `-l 1400 -b 0 -P 4` | 3.45 → 3.23 | 3.28 → 3.25 | 9,344 → 2,464 | 2,262 → 209 | 11,590 → 2,671 | 51% → 0% |
| UDP, `-l 1400 -b 1G` | 1.00 → 1.00 | 1.00 → 1.00 | 4,907 → 2,798 | 1,716 → 240 | 6,623 → 3,038 |  |

- **swerf is faster or level in every case, for less CPU time in all.** With four streams of small datagrams the rates are a tie (3.45 and 3.28 against 3.23 and 3.25 Gbit/s), but iperf3's server lost half of them, and it used four times the CPU.
- `-b 1G` moves so little in a second that `time`'s hundredths decide: swerf's two passes gave 559 and 799 ms/GB, iperf3's 1,030 and 797.
- Against the M1 Max (below): UDP is slower for both (a datagram costs more to send here), and TCP by 5 to 10% for swerf.
- The mixed pairs say which end a difference comes from; they're in the runs' output. iperf3's client is the slow one with several streams (`-P 8` to swerf's server: 220 ms/GB, swerf's client 122).
- **`compare` took any port at random, others' too**: with another program at 127.0.0.1 and the same port, a client gets that one, and says "received an unknown control message (ensure other side is iperf3 and not iperf)", whichever server it was meant for. It takes a port that nobody listens on now.

## 2026-12-30: UDP batches on the M3 Ultra (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 8)

A datagram costs more to send here than on the M1 Max (4,553 ns against 3,616; `Tools/probes/results/M3-Ultra-2026-12-30`), so the batch was measured again: 64, 256, and 1,024 KB, and 16, 64, and 128 datagrams, three runs each over loopback. Of 1,400
bytes all give 3.0 to 3.3 Gbit/s. Of 16,332 bytes the default (256 KB, 64 datagrams) gives 32.5 to 33.0 and is the only one that does every time; the others go from 19.6 to 34.2. It stays.

## 2026-12-25: after the review

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4, load 40–110 from other builds: counts, not times. Loopback; "before" is `786f71f`.

| What | Before | After | iperf3 3.22.2 |
|---|---|---|---|
| Two streams of datagrams numbered 2^63 − 1 | the server crashes (exit 133) | not counted, the test goes on | |
| `-t 1 -P 8`, MB each stream received | 5, then 7 × 870 | 692–702 | 816–916 |
| `-t 1 -P 16` | 37–578 | 374–387 | 390–450 |
| `-t 1 -P 8 -R` | 152–1,480 | 771–778 | 781–907 |
| `--bidir -k 400 -P 8 --threads 8`, client's blocks sent (four runs) | 400, 400, 408, 408 | 400 each time | |
| … server's blocks sent | 5,396–7,208 | 400 each time | |
| A client of `-u -R -b 0 -P 2` that vanishes: the server's processor time in the next 12 s | 5.9 s | 0.5 s, idle after 2 | |
| Output that nobody reads: `^C`, then `SIGTERM` | goes on after both | ends within 2 s of `^C` | |
| A client that ends its stream early and says nothing, `--rcv-timeout 1000`: when the server gives up | after 2 s | after 2 s | after 2 s |

**`-n` and `-k` where the server sends**, every pair of the two programs, `-R` and `--bidir`, `-P 1` and `4`, whole and broken numbers of blocks (30 combinations, each with a limit; none hung). swerf's server sends exactly the whole blocks asked for, with
either client: `-R -n 10000001 -l 3000` is 10,002,000 bytes, as from iperf3's server over one stream. Over four, iperf3's own server sends 3 or 4 blocks too many (10,011,000).

A receiving stream that breaks under `-n` (`-R -n 1000000 -P 2`) ends the test at once, with its results, "unable to read from stream socket", and exit code 1.

**Turns for every stream cost nothing**: the client's instructions before and after (`Tools/compare-runs`, lowest of 5) are 9.5 G and 9.7 G for `-n 20G`, 16.9 G and 16.6 G with `-P 8`, 11.4 G and 11.4 G for `-u -b 0 -l 1400 -n 1G -P 8`.

**The batch of an unpaced UDP sender** (`TransferPlan.unpacedBatchByteCount`) is 256 KB now, not 64. The client's cycles for each GB and the rate of `-u -b 0 -n 2G`, medians of three on the quiet machine, with as many datagrams a call as the size has room for:

| Datagrams | 64 KB | 256 KB | 1 MB |
|---|--:|--:|--:|
| 1,400 bytes | 5.48 G, 4.50 Gbit/s | 5.50 G, 4.50 | 5.70 G, 4.34 |
| 16,332 bytes | 0.63 G, 39.5 Gbit/s | 0.51 G, 47.9 | 0.51 G, 48.9 |

For small ones it makes no difference: the kernel's work for each datagram is nearly all there is (so `maximumBatch` stays at 64). Nothing was lost but 0.45% in one run at 64 KB.

**Before and after, whole** (`./compare --rounds 15`, quiet, 1 s each): `-P 8` 52.5 and 54.7 Gbit/s, 211 ms/GB both; `--bidir` 58.3 and 58.0 Gbit/s, 113 and 114 ms/GB. Even turns are free.

**Allocations**: 9 for a UDP sender, 11 and 15 over TCP, as before. The UDP receiver made its batch larger the first time one came full, which the scheduler decided: 22 or 26. It has all of its room from the start now: 18 always (the
thresholds are lowered to that), and as fast at 1, 5, and 45 Gbit/s.

## 2026-12-25: against iperf3 3.22.2, over loopback

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4. Client and server of the same program, five rounds of a second each in turns, medians; milliseconds of processor time for each GB received, as each program counts its own
(the loopback interface's work on the kernel's input thread is in neither). iperf3 in front, swerf after the arrow.

| Case | Gbit/s | Client, ms/GB | Server, ms/GB | Both, ms/GB |
|---|--:|--:|--:|--:|
| TCP | 62.8 → **68.0** | 109 → 54 | 54 → 41 | 163 → **96** |
| `-R` | 64.0 → **67.5** | 55 → 41 | 105 → 53 | 159 → **93** |
| `-P 4` | 28.3 → **71.0** | 311 → 112 | 282 → 40 | 588 → **152** |
| `-P 8` | 26.7 → **68.3** | 318 → 116 | 300 → 43 | 616 → **159** |
| `--bidir`, both ways together | 34.1 → **61.3** | 192 → 52 | 189 → 52 | 381 → **104** |
| `-Z` | 51.8 → **60.6** | 152 → 130 | 72 → 46 | 224 → **176** |
| `-l 1K` | 7.2 → **8.2** | 1,086 → 975 | 640 → 117 | 1,726 → **1,092** |
| `-b 1G` | 1.00 → 1.00 | 855 → 889 | 440 → 422 | 1,295 → 1,328 |
| UDP, `-b 0` | 12.2 → **46.5** (62.9% → 0% lost) | 633 → 171 | 202 → 47 | 836 → **219** |
| UDP, `-l 1400 -b 0` | 3.48 → **4.70** | 2,249 → 1,700 | 797 → 224 | 3,034 → **1,916** |
| UDP, `-l 1400 -b 0 -P 4` | 3.26 → **4.31** (45.4% → 0% lost) | 9,760 → 1,856 | 2,653 → 246 | 12,363 → **2,106** |
| UDP, `-l 1400 -b 1G` | 1.00 → 1.00 | 4,055 → 2,345 | 1,351 → 303 | 5,400 → **2,637** |

- The goal was 58 Gbit/s; swerf's best round was 72.
- `-b 1G` over TCP is a tie: the rows differ less than two runs of one program do. Both send a block of 128 KB about every millisecond, on cores that have clocked down.
- `-l 1 -P 2` is one that iperf3 wins (18.4 against 11.8 Mbit/s): a byte per call, where a stream's own thread for each direction only adds switches.

**System calls** of a client in that second (`Tools/syscalls --summary`): TCP, 14,826 `writev` and 6,848 `kevent` for iperf3's 57,303 `write`; UDP of 1,400 bytes, 8,604 `sendmsg_x` for 244,906 `write`.

**Allocations** (gated in `Benchmarks/Thresholds`) don't grow with what's sent: 11 for a TCP sender and 15 for a receiver, 9 and 22 for UDP, for 4 MB as for 1 GB.

### What made the difference

| Change | Gain |
|---|---|
| A receiver waits until a millisecond's worth is there (`NOTE_LOWAT`), not for any byte | Fewer calls, and fewer acknowledgements for the sender to handle |
| … a millisecond rather than 300 µs, builds in turns | `-P 4` 63.6 → 68.7 Gbit/s; `-b 1G` 1,452 → 1,342 ms/GB, UDP `-b 1G` 2,560 → 2,386 |
| Everything received goes to the same 64 KB, eight times in one `readv` | It stays in the cache: memory isn't written |
| One thread sends all streams, larger calls (`writev`) | `-P 4` is as fast as one stream; iperf3, with a thread for each, halves |
| UDP by `sendmsg_x` and `recvmsg_x`, headers rewritten in place | Dozens of datagrams a call |

Tried without a gain: turns of 2 and 4 MB for each stream (the same whole-machine cost).
