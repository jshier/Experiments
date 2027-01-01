# swing: results

`mise run bench` checks the gates. How it's built: [ARCHITECTURE.md](ARCHITECTURE.md).

## 2027-01-01: launching (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5)

A launch is mostly dyld looking up the symbols a program imports (`../LESSONS.md`, "What a launch costs, symbol by symbol"). `mise run build` is `Tools/build-cli` now, which links with optimization across the whole program, and the argument parser neither reflects nor decodes unless a package asks for it (`DynamicParsing` and `Codable`, `../NativeArchives/ARCHITECTURE.md`). 61 starts in turns by `posix_spawn`, without a shell; the least, and in brackets the median. Both programs stripped and signed with the hardened runtime.

| | 1.0.0 | now | |
|---|--:|--:|--:|
| `-c 1 127.0.0.1`: M instructions | 27.2 | **20.0** | −27% |
| … ms | 2.64 (2.87) | **1.92** (2.10) | −27% |
| `--version`: M instructions | 25.5 | **18.4** | −28% |
| … ms | 2.43 (2.59) | **1.68** (1.80) | −31% |
| Symbols looked up | 880 | **455** | |
| Size, MB | 1.15 | **0.73** | |

What each step gave, measured earlier that day at a higher load, `--version`:

| | M instructions | Symbols |
|---|--:|--:|
| Before | 25.5 | 877 |
| No copy of Swift 5.6's concurrency fixes | 25.2 | 868 |
| The parser without `Decodable` and reflection | 22.3 | 630 |
| The parser without an `OptionSet` and a `Collection` of its own | 21.4 | 541 |
| Link-time optimization with conditional records | 20.1 | 437 |
| No conformance looked up | 18.8 | 437 |
| Five overlays not loaded | 18.3 | 437 |

The 18 symbols more are `SocketReadiness.executor`'s (BytesSockets), which came after. 225 command lines give the same output and exit codes as 1.0.0. Left: 3 M for libSystem's symbols, 4 for the Swift ones that the code uses. `/sbin/ping` takes 8.8 M and 1.4 ms: its
symbols were looked up when macOS was built.

## 2026-12-31: against `/sbin/ping` on the M3 Ultra (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2 to 3)

`Tools/compare-runs`, interleaved, the fewest of 15 rounds (one packet) and of 7 (1,001), two passes; what the kernel does for the process is included.

| | ping | swing |
|---|--:|--:|
| `-c 1 127.0.0.1`: wall time | **0.006 s** | 0.008 s |
| … instructions, cycles | **23.7 M, 8.5 M** | 42.2 M, 14.5 M |
| … peak memory | **1.6 MiB** | 2.0 MiB |
| `-q -c 1001 -i 0.002`: CPU time | 0.07, 0.06 s | 0.05, 0.07 s |
| … instructions, cycles | **106 M**, 138 and 128 M | 128 M, 124 and 145 M |
| the same over IPv6 (`ping6`): instructions, cycles | **108 M**, 138 and 126 M | 127 M, 136 and 134 M |

A launch costs swing 19 M instructions and 2 ms more (the Swift runtime and the argument parser), and that's nearly the whole difference with a thousand packets too: in cycles neither is ahead in both passes.

## 2026-12-25: against `/sbin/ping`

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4. Instructions as `time -l` counts them (the kernel's for the process included), medians of nine runs, with other work on the machine: counts, not times.

| | ping | swing |
|---|--:|--:|
| Launch, one packet, end (`-c 1 127.0.0.1`) | **10.7 M** | 42.4 M |
| Peak memory of that | **1.2 MB** | 2.2 MB |
| The program | 269 KB | 2.2 MB |
| Each packet more (`-i 0.002 -c 1001`) | 86.8 K | 86.5 K |
| … with `-q` | **76.3 K** | 78.9 K |
| … with `-q -s 8184` | 104.7 K | **85.8 K** |

- **A packet costs the same**, and nearly all of it is the kernel's: of 86,500 instructions swing's own are 4,000 (`Benchmarks`), and none is a malloc. System calls (`Tools/syscalls`, 201 packets): 201 `sendmsg`, 201 `recvmsg`, 202 `write`, 406 `kevent`; ping
  201, 201, 203, and 401 `select`. A large packet is cheaper because its checksum is made once and what comes back is compared 16 bytes at a time.
- **Launching costs four times as much, and that's having the argument parser, more than using it**: the same program without it (a scratch copy that reads `--count` and `--interval` by hand) took 18.1 M instructions, 820 KB, and no Foundation. Of the 43 M, parsing the
  command line is about 5.3 M, loading Foundation, which only the parser needs, about 12 M, and linking the parser about 10 M. So a faster way of parsing (`@DirectParsing`, which does nothing in this Mac's stand-in for the parser's `unwrap` branch) can save a part of the
  5.3 M; the rest goes only with Foundation out of the parser (done the next day: below). An empty Swift program takes 10.3 M: ping's 10.7 M can only be neared, not beaten.

## 2026-12-26: without Foundation

(Later that day `@DirectParsing` took another 3 to 4 M off a launch, 5.5 M off swerf's, and 11 M off swurl's: `../Unwrap/RESULTS.md`, "`@DirectParsing` written again".)

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1, Swift 6.4.4. The parser no longer brings Foundation (`../NativeArchives/ARCHITECTURE.md`, "The argument-parser branch"). `Tools/compare-runs`, 25 interleaved rounds with other work on the machine, the fewest of each, built with `mise run build`'s flags:

| M instructions | before | after |
|---|--:|--:|
| `swing -c 1 127.0.0.1` | 54.3 | **43.1** |
| `swing --version`, `--help` | 53.2 | **41.9** |
| `swurl --version` | 66.6 | **55.7** |
| `swurl --help` | 122 | **111** |
| `swerf --version` | 58.5 | **47.3** |

Libraries loaded by swing: 12, not 17. 50 command lines (help, versions, wrong options and values, completions) print the same to the byte. Its size grows by 14 KB, the help dump's writer.

**An output that doesn't block** (another program may have set a shared one so) now waits when it's full: 1,500 replies and the statistics arrive where 1,110 replies did, and do with `/sbin/ping`.

## 2026-12-29: IPv6

**Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 48.80** (other builds were running: counts, not times). `Tools/compare-runs`, interleaved, the fewest of 9 rounds (one packet) and of 5 (1,001), 56 bytes of data, built with `mise run build`'s flags but not stripped:

| M instructions | swing before, IPv4 | swing, IPv4 | swing, `::1` | `ping6 -s 56`, `::1` |
|---|--:|--:|--:|--:|
| Launch, one packet, end | 40.5 | 40.7 | 40.4 | **21.0** |
| `-i 0.002 -c 1001` | 146 | 146 | 142 | **127** |
| Each packet more, of these | 0.105 | 0.105 | **0.102** | 0.106 |

In memory (`Benchmarks`, 1,000 packets, old and new built the same day), K instructions, no mallocs in any row:

| | IPv4 before | IPv4 | IPv6 |
|---|--:|--:|--:|
| 56 bytes | 4,000 | 4,092 | 4,088 |
| 1,400 bytes | 4,829 | 4,923 | 4,911 |
| Flood | 1,581 | 1,613 | |

- **An IPv4 packet costs about 90 instructions more of swing's own** (2%, within the gates' 5%, which stay as they were), of the 105,000 with the kernel's: its sender is now an address of either family. (It was 180 until the reading of an answer was inlined into its only caller.)
- The program grows by 44 KB.
- **Not run**: anything beyond this machine (`SWING_NETWORK=1` has tests for it: a router's "Time to live exceeded", everybody on the network, a name that has only IPv6 addresses), and anything as root.

## Gates

`Benchmarks/Thresholds`, for 1,000 packets, each sent and answered in memory: 0 mallocs; 4.0 M instructions for 56 bytes, 4.8 M for 1,400, 1.6 M for a flood; for IPv6 4.1 M and 4.9 M.

## Checked by hand, 2026-12-25

- **40,000 made-up packets** through ping's `pr_pack` (compiled from Apple's `ping.c`) and swing: half of them answers, half ICMP errors; cut, changed, with random IP options; with and without root's `-v`. What differs is what `ARCHITECTURE.md` lists: about 1,400 packets where ping prints
  memory that isn't the packet's, and 109 short ones with only the time's bytes changed.
- SIGINT with standard error full, and with standard output full (the second one ends it); more than 1,023 descriptors open.
- **Not run: anything as root.** The raw socket, `-f`, `-l`, intervals under 2 ms, and root's `-v` and `-D` follow ping's source, and what they send and print is tested without a socket.
