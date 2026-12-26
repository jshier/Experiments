# swing: results

`mise run bench` checks the gates. How it's built: [ARCHITECTURE.md](ARCHITECTURE.md).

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
  5.3 M; the rest goes only with Foundation out of the parser. An empty Swift program takes 10.3 M: ping's 10.7 M can only be neared, not beaten.

## Gates

`Benchmarks/Thresholds`, for 1,000 packets, each sent and answered in memory: 0 mallocs; 4.0 M instructions for 56 bytes, 4.8 M for 1,400, 1.6 M for a flood.

## Checked by hand, 2026-12-25

- **40,000 made-up packets** through ping's `pr_pack` (compiled from Apple's `ping.c`) and swing: half of them answers, half ICMP errors; cut, changed, with random IP options; with and without root's `-v`. What differs is what `ARCHITECTURE.md` lists: about 1,400 packets where ping prints
  memory that isn't the packet's, and 109 short ones with only the time's bytes changed.
- SIGINT with standard error full, and with standard output full (the second one ends it); more than 1,023 descriptors open.
- **Not run: anything as root.** The raw socket, `-f`, `-l`, intervals under 2 ms, and root's `-v` and `-D` follow ping's source, and what they send and print is tested without a socket.
