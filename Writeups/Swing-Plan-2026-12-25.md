# Plan: swing, ping in Swift (2026-12-25)

A replacement for macOS' `/sbin/ping`: its options, output, messages, and exit codes, IPv4 only as it is (`ping6` is another program). The reference is the installed one (the public
source nearest to it is 741.100.2's `ping.c`, read as data in `~/Scratch/swing.noindex/upstream`), and where source and program differ the program is right: this one has no IPsec (`-P` is taken and ignored).

ping has no throughput to win. What there is to win: what it costs to start, what a packet costs while it sits there for days, and what goes wrong in ping itself (below).

## What it does, exactly

- **Sockets**: `SOCK_DGRAM`/`IPPROTO_ICMP` without privileges, `SOCK_RAW` for root. `-f`, `-l`, and `-i` under 2 ms are root's (exit 77).
- **Options** as `getopt_long` reads them: letters joined and permuted with operands, four long names (`--apple-connect`, `--apple-time`, `--apple-print-id`, `--apple-print-request`) by any unique beginning. Each
  option is checked when it's reached, so the first wrong one on the line is the one told of; the checks that need all of them come after, in ping's order, some only after the host has been looked up.
  Numbers are C's `strtoul(…, 0)` and `strtod`, hexadecimal and octal included, negative ones wrapped as C wraps them.
- **Exit codes**: 0 with a reply, 2 without, 64 usage, 68 no such host, 71 system, 77 not permitted, 1 for the few errors that ping gives no name.
- **A packet**: type 8, code 0, checksum, id = process id & 0xFFFF in the machine's byte order, sequence number big-endian; the first 8 bytes of data are the time (seconds and microseconds, 4 bytes each, big-endian) if there's room; then 8, 9, 10, … or `-p`'s pattern.
- **Timing**: the next packet goes when the interval since the last one is over, whatever was received meanwhile; after the last, twice the longest round trip (at least a second), or `-W`'s time (10 s) if nothing ever came.
  "Request timeout for icmp_seq N" as ping counts it: one for each new maximum of unanswered packets, seen when the next is sent.
- **Replies**: id must match; duplicates by a 1,024-entry table; `ttl`, time, `tc`, `(DUP!)` unless multicast or broadcast; lengths and data compared with what was sent, differences shown as ping shows them; IP options printed.
- **ICMP errors** about our packets, with the header dump; `-v` for root shows all; `-Q` none.
- **The end**: `-c`, `-o`, `-t` (`SIGALRM`, set when the option is read, so it kills a lookup that takes too long, as ping's does), SIGINT, SIGQUIT; SIGINFO's line on stderr; the statistics.
- **Host names**: `gethostbyname2`'s canonical name is what's shown (`ping www.apple.com` says `PING e6858.dsce9.akamaiedge.net`), so that call is made, not `getaddrinfo`; `inet_aton`'s short and hexadecimal addresses are taken as they are.

## What it does better, deliberately

Each goes into `ARCHITECTURE.md`.

1. **Round trips by a clock that can't be set.** ping subtracts wall-clock times, one of which comes back from the network. An NTP step in between gives a wrong or negative time, and a reply with a forged time in it can make ping wait for ever at the
   end (`2 * tmax`). swing keeps when each of the last 1,024 packets left in memory (`mach_absolute_time`) and has the kernel stamp arrivals on the same clock (`SO_TIMESTAMP_MONOTONIC`, already in BytesSockets). The packet's own time is
   written all the same, for whoever looks at captures, and used only when a reply is older than the table.
2. **stddev of one or of equal times is 0.000**, not `nan` (ping takes the square root of a rounding error: seen here in most runs of `-c 1`). Sums are integers in nanoseconds (128 bits for the squares).
3. **A name being looked up in reverse doesn't stop it**: lookups for ICMP errors run beside the loop's thread, and SIGINT ends the wait. ping sits in `gethostbyaddr`, and exits on the second SIGINT.
4. **Bounds**: ping reads the inner header of an ICMP error, and IP options, without looking whether they're there. swing checks, and prints what is.
5. Text from the network (names) is cleaned as ping cleans it.

## Cost

Measured now for ping, then for swing: instructions, page faults, and memory of `-c 1 127.0.0.1`; system calls, wake-ups, and instructions a packet from a run of 1,000 at `-i 0.002`; idle CPU for a minute.

- Launch: no Foundation, no C++; as few libraries as swurl's build (`-internalize-at-link`, `-dead_strip_dylibs`). (The house rule is swift-argument-parser for whatever has options, so launch pays for it: what it costs is measured and reported.)
- A packet: `sendto`, `kevent` twice (its reply, then the interval), `recvmsg`, `write`, and nothing else; no allocation (gated).
- **The checksum is the payload's once, plus 16 bytes a packet**: only the sequence number and the time change. A sweep or a 65,507-byte flood costs nothing for its size here. The sum itself is vectorized.
- Received data is compared with what was sent 16 bytes and more at a time.

## Shared code

| Piece | From | For |
|---|---|---|
| `EventQueue` (signals, waits), `Deadline`, `now()`, `MachTicks`, threads | BytesSockets, as it is | loop |
| Something that takes as long as it likes, left behind when something else is ready first | swerf's `SignalWatch.perform`, `NameLookup`'s thread: made one, in BytesSockets | reverse lookups |
| `getopt_long`'s reading of a command line | swerf's `Arguments`: its reading made general in a new small module (`BytesCommandLine`), with the option table and what's done with each left to the client | swerf, swing |
| `InternetChecksum`: RFC 1071, over spans, going on from a sum that stays the same | new in Bytes (a `RunningChecksum`) | swing |
| Numbers with fixed decimals from integers (`12345` ns → `0.012`) | new in Bytes' `ASCIIText` | swing's lines, without floating point |
| One datagram with its sender, arrival time, and traffic class | next to `DatagramBatch`, with a real walk over control messages | swing |

swing itself:

- `SwingCore`, no I/O: `EchoPacket` (building, and updating), `Reply` (parsing IPv4 and ICMP with `@BinaryRecord`), `Statistics`, `Session` (the state machine: given the time, a packet, or a signal, says what to send, print, and when to call again), `Report` (text into one reused buffer).
- `SwingCommand`: `Options`, `Socket`, `Names`, the loop, exit codes. `swing`: the executable.

`Session` without I/O is what makes flood, preload, raw sockets' headers, clock steps, duplicates, and lost packets testable without root and without waiting.

## Tests

- Beside `/sbin/ping` (`Parity`): some 80 command lines that fail, text and exit code; runs over loopback (every option allowed without root, sweeps, patterns, sizes, `-o`, `-q`, `-c`, time stamps, connected sockets, `127.0.0.2` which never answers), lines compared with numbers replaced.
- `Report` against ping's own `pr_pack`, built from its source in scratch with random packets, options, truncations: once, by hand (the source isn't checked in); its findings become fixed cases.
- `Session` with an invented clock: intervals, timeouts, the end, duplicates past 1,024 and past 65,536, sweeps, flood, preload.
- `InternetChecksum`: against a byte-at-a-time one, every length to 200, every alignment, large sizes at the carry's limit, updates against sums made anew.
- No sleeps: loopback runs use `-i 0.002` and counts.
- Not tested here: root's paths against the kernel (no `sudo`): raw sockets, `-f`, `-l`, `-i` under 2 ms. Said so in the record.

## Order

1. The shared pieces, each with its tests: checksum, fixed decimals, command line (swerf switched over, its 200 command lines the check), left-behind work, single datagrams.
2. `SwingCore`; `SwingCommand`; parity.
3. Cost: measure, gate (`Benchmarks` package: mallocs a packet; codegen gate for the checksum).
4. Adversarial review of the result; documents; registry rows.

## The plan's review, and what changed (each finding came with a probe)

1. **Whose time**: the table of sent packets keeps the whole count, when it left, and the 8 bytes written. The clock's round trip is used only if sequence number and echoed bytes are those, and the arrival isn't before the departure; otherwise the
   packet's own time is printed, as ping does, but it **never sets how long to wait at the end** (a forged one made ping wait 6.35 s). Cases: never sent, number of the future, another ping's id.
2. **Reverse lookups block, as ping's do**, but a signal ends the wait (`SignalWatch.perform`, moved to BytesSockets). No queue of pending reports. Names already looked up are kept, so an unreachable host asks once, not with every packet.
3. **Signals**: `EventQueue.watchSignal` registers at once (one that came between `SIG_IGN` and the first wait was lost). swing installs an empty handler rather than `SIG_IGN`, so that a write that blocks for ever is interrupted. Taken over where ping does: after
   the lookup and the `PING` line; SIGALRM only with `-t`; the inherited mask is cleared.
4. **Launch**: no goal of twice ping's instructions (10.4–10.8 M; an empty Swift program has 11 M).
5. Two waits a packet, not one.
6. **The end**: a sweep doesn't wait for late replies; twice the longest round trip is in whole seconds, at least 1; `-W`: later replies aren't printed but counted, `, N packets out of wait time`; `-f` sends after every packet or 10 ms; a timeout's number is the last
   but one packet's.
7. **Times need 16 bytes of data** to be shown (8 to be written). Deliberate: with 8–15 the time's bytes aren't compared (ping compares them with the newest packet's), and an average is over the replies that had a time (ping divides by all of a sweep's).
8. Percentages round as `printf` does, checked against it.
9. **Numbers** as C has them: not-a-number and infinities as intervals; sizes cut to 32 bits; `-t 5x` taken; a negative `-s` is refused by the kernel, after its `PING` line. Deliberately other: `-p ""` (ping crashes) is an invalid pattern, `-h 4294967296` (0: never ends) is
   an invalid increment.
10. **Output**: each group of lines is written at once, wherever it goes (ping's sits in a buffer on a pipe until the first reply). The bell is written in its place. A closed reader ends it (SIGPIPE, or EPIPE where that's ignored).
11. `-D`, `-z`, `-M` work, or fail, without root: they're in the parity tests.
12. The command line's reader has to count operands, stop at `--`, and mind `POSIXLY_CORRECT`.
13. swerf goes into the main tree first.
14. The installed program also checks `-G` (`sweep max size too large`). The options without a header: `SO_RECV_ANYIF` 0x1104, `SO_TRAFFIC_CLASS` 0x1086, `SO_RECV_TRAFFIC_CLASS` 0x1087, `IP_NO_IFT_CELLULAR` 6969.
15. The header dump's `Len` is byte-swapped and its flags are always 0 in ping: kept as they are, as cases. `-q` doesn't silence ICMP errors. Arguments are read as bytes. Unprivileged packets hold 8,184 bytes at most.

## Outcome (2026-12-25)

Done as planned (`../swing/ARCHITECTURE.md`, `../swing/RESULTS.md`), and merged after swerf. Some 110 command lines give ping's text, errors, and exit codes, with those that need the network. A packet costs what ping's costs (86.5 K instructions, no mallocs), a large one less; launching costs
42.4 M against 10.7 M, of which the argument parser is 24 M. Not done: anything as root.

A review of the finished tool confirmed seven findings with probes, all fixed: a forged answer that crashed a sweep; SIGINT without effect while standard error is full, and during `-l`; a crash when more than 1,023 descriptors were open; `-q-`; a test that could hang; and a file that the
formatter had broken.
