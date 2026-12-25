# swerf: results

`./compare` makes the first table (`mise run compare`), `mise run bench` checks the gates. How it's built: [ARCHITECTURE.md](ARCHITECTURE.md).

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
