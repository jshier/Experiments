# swerf: results

`./compare` makes the first table (`mise run compare`), `mise run bench` checks the gates. How it's built: [ARCHITECTURE.md](ARCHITECTURE.md).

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
