# swerf: iperf3 in Swift

A client and server that speak iperf3's protocol and take its command line, faster than iperf3 and with less CPU. Reference: Homebrew's iperf3 3.22.2,
its source, and what it prints here. The probes behind the numbers are in `~/Scratch/swerf.noindex/probes`.

## What was measured first

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), while two agents were building: compare rows, don't quote them. Loopback, C programs, sender and
receiver as processes, interleaved rounds.

| TCP | Gbit/s, median | CPU, both ends, ms/GB |
|---|---:|---:|
| iperf3's pattern: 128 KB a call, one stream | 38.8 | 239 |
| 1 MB a call: 32 × 32 KB of one buffer; received into 8 × 64 KB of one buffer | 50.5 | 185 |
| The same, QoS user-interactive | 50.5 | 176 |
| 4 streams, a thread each at both ends (iperf3's design) | 29.5 | 539 |
| 4 streams, one thread at each end, `kevent` | 50.7 | 205 |
| 8 streams, a thread each / one thread | 32.2 / 54.8 | 422 / 207 |

| UDP, 1,400 bytes | Gbit/s | CPU, sender + receiver |
|---|---:|---:|
| one datagram a call, unlimited | 2.66 | 99% + 35% |
| batches of 16, unlimited | 3.54 | 100% + 33% |
| the same, the receiver waiting for 60 KB | 3.83 | 100% + 14% |
| one a call, at 1 Gbit/s | 1.00 | 54% + 21% |
| batches of 8, at 1 Gbit/s | 1.00 | 25% + 7% |
| batches of 16, the receiver waiting for 22 KB, at 1 Gbit/s | 1.00 | 23% + 4% |

- Nearly all of the time is the kernel's, so what counts is how it's called: large calls, few wake-ups, few threads.
- **More threads are slower**: streams on threads of their own fight over the loopback interface.
- `recvmsg_x` returns each datagram's arrival time (`SO_TIMESTAMP_MONOTONIC`), so jitter stays true however long a batch waits.
- No difference beyond noise: `sendfile`, other buffer sizes, `TCP_NODELAY`, `SO_RCVLOWAT`, `SO_SNDLOWAT`, `MSG_WAITALL`, `MSG_TRUNC`, IPv6.

## Where things go

| Piece | Module | From |
|---|---|---|
| `SocketAddress`, `EventQueue`, `DatagramBatch`, `Deadline`, `now()`, `ReceiveBatching`, waiting for a number of bytes, starting a thread | `BytesSockets`, new in Bytes | swurl's `SwurlCore`, which then uses them from there |
| `JSONValue`: a strict reader with a depth limit; a compact and an indented writer; members in order | `BytesJSON`, new in Bytes | new; replaces NativeAEA's reader, and swurl's string escaping |
| RSA encryption and decryption: OAEP (SHA-1, OpenSSL's default) and PKCS #1 v1.5 | BytesCrypto | new, on the RSA that's there |
| The protocol, streams, statistics; client and server | `SwerfCore` | new |
| Options, reports as text and JSON, messages, exit codes | `SwerfCommand` | new |

`swerf` is laid out as swurl is: `Package.swift` settings, a `Benchmarks` package, `mise.toml`, `compare`, `RESULTS.md`, `ARCHITECTURE.md`.

## The engine

**The main thread controls, workers move bytes.** The main thread waits on one `kqueue`: control connection, listeners, signals (`EVFILT_SIGNAL`), and the next
thing due (interval, end of the omitted part, end of the test, receive timeout). It's the only one that allocates, prints, or asks for `TCP_CONNECTION_INFO`.

**One worker for each direction**, whatever `-P` says; `--threads N` (swerf's own option) spreads streams over more. A worker has streams of one direction, and
one loop for each protocol and direction:

- *TCP sending*: `writev` of one 32 KB buffer, many times over. A single stream without a rate blocks in the call; otherwise sockets don't block, and the worker waits
  in `kevent` for room or for the next stream's time.
- *TCP receiving*: `readv` into 8 × 64 KB of one buffer: the kernel copies every byte out, as for iperf3. `kevent` only with several streams.
- *UDP sending*: `sendmsg_x`, each datagram a 16-byte header of its own and one shared payload. One clock reading a batch.
- *UDP receiving*: waits for what comes in a millisecond at the current rate (`ReceiveBatching`), at most a quarter of the socket's buffer, then `recvmsg_x`
  with arrival times. Loss, order, and jitter by iperf3's rules.

**Counters** are one cache line a stream, written by its worker alone (relaxed atomics) and read by the main thread. UDP's receive statistics (packets, errors, order, jitter) are
published once a batch. Nothing is allocated and no clock is asked by system call once a test runs.

**Call sizes follow the rate.** What a blocked call has sent isn't counted until it returns, so 1 MB calls on a slow link would make intervals lumpy. The size is what the
measured rate moves in 1 ms, from 128 KB up to 1 MB (not from how long the first calls take: they only fill the socket's buffer).

**`-l` is obeyed.** Given another length than the default 128 KB, each block is one call, since that's what's being measured. With 128 KB, blocks are gathered. Blocks are counted as bytes divided by
the length. The receiver always reads large.

**Pacing.** A stream has a time its next batch is due, from the bytes sent since the test began, as iperf3 averages. A batch is what's due in 100 µs, at least one datagram and at
most 64 KB (what Linux's GSO sends at once); `-b RATE/BURST` sends exactly that burst. Below about 110 Mbit/s of 1,400 bytes that's one datagram at a time, as iperf3.

**Stopping.** Every worker waits in a `kevent` that the main thread can end (`EVFILT_USER`): a socket is only given a blocking call once its rate is known to be high, and with `SO_SNDTIMEO`, which limits each wait
in a call and not the call. A receiver told to stop takes what's queued, up to a bound, publishes its counters, and ends; a client goes on receiving until the server asks for results. `shutdown` is the last resort, and joining
has a limit (`-F` may be a FIFO nobody reads); a descriptor stays open while its worker lives.

**`-n`, `-k`, `-F` end when they're done**, not with the interval as in iperf3. The end condition is the client's alone: its senders claim whole blocks from one budget, rounded up; a server's senders go on until they're told (a lost
datagram would otherwise leave the client waiting: iperf3's own bug). iperf3's server stops counting when it reads `TEST_END`, and counts whole blocks only, so the client first ends each sending TCP stream (`SHUT_WR`), waits until the
other end has it all (`SO_NWRITE` is 0; with a limit, and answering signals), takes the time, and then says so. The budget starts again when the omitted part ends.

**The omitted part** ends at a worker's next batch: the main thread raises a number, and the worker, seeing it, resets jitter and publishes what the counts were. Packets, errors, order, and jitter are published together, under a sequence
number, so that an interval's losses belong to its packets.

**`sendmsg_x`** says how many went, not why the rest didn't: numbers advance by that count, and the rest are stamped again. `ENOBUFS` waits a moment.

## The protocol, exactly

States, cookie, JSON messages with a 4-byte length, stream ids 1, 3, 4, …, order of streams with `--bidir` (server receives first), UDP's greeting with the legacy reply, 32- and 64-bit counters,
errors sent as `SERVER_ERROR` with two numbers: as in 3.22.2, checked against the real program in both roles. What comes from the other end is untrusted: sizes are bounded (parameters 8 KB as iperf3;
results 64 MB), numbers are range-checked as iperf3 checks them, JSON depth is limited, and a message that has begun must come whole in 10 s
(iperf3's `Nread`). Between messages the control connection may be silent for the whole test; each state has its own limit: `--rcv-timeout` where something is received, 30 s where iperf3 has none (streams being made, `IPERF_DONE`). What comes after
`IPERF_DONE` is ignored: iperf3's server often sends a stray error then.

A server handles one test at a time and refuses others (`ACCESS_DENIED`). A stream connection with the wrong cookie is refused and doesn't count as a stream.

## The command line

Every option this build of iperf3 has, with its short form, checks, order of checks, and messages (`swerf: parameter error - …`), exit codes, usage text. Options it doesn't have here (`-A`, `-C`, `-L`, `--sctp`,
`--snd-timeout`, `--cntl-ka`, `-m`) are refused as it refuses them. Parsed with swift-argument-parser after a pass like swurl's `Arguments` that makes getopt's spellings (joined values, joined flags, unique prefixes,
optional values) the parser's.

Reports are byte for byte iperf3's formats: text, `-J`, `--json-stream`, `--timestamps`, `--title`, `--logfile`, `--get-server-output`, `-V`, `-d`.

Deliberate differences, each to be listed in `ARCHITECTURE.md`: the name; `-n`/`-k`/`-F` ending at once; fewer threads; `--use-pkcs1-padding` still insecure, so decryption failures aren't distinguishable; the
jitter without the receiver's own delays (it's the kernel's arrival times), and
somewhat higher over a real link from datagrams sent in batches (`--batch 1` sends them singly, evenly spaced); the receiver's UDP buffer raised to 4 MB when `-w` isn't given (reported as `rcvbuf_actual`).

## Tests

- Messages, statistics (loss, order, jitter against a direct port of iperf3's arithmetic over random sequences), units, pacing with an invented clock, option checks: plain unit tests.
- Whole tests over loopback, swerf with swerf: every direction, protocol, end condition; servers that hang up, stall, lie about lengths, or send garbage at every state.
- With iperf3, in both roles: every combination above, ended by bytes rather than time so that they're short. Output compared line by line with numbers replaced; JSON compared by keys and types.
- Command-line errors compared with iperf3's: text and exit code.
- No sleeps; whole tests use `-n` or a time the test controls.

## Performance work, after it's correct

1. Time against iperf3, interleaved, quiet machine: TCP with 1, 2, 4, 8, 32 streams, `-R`, `--bidir`; UDP at 100 M, 1 G, 5 G, unlimited, at 1,400 and default lengths; each both as sender and receiver against iperf3 too.
   Goal: over 58 Gbit/s for one TCP stream, less CPU a gigabyte at both ends in every row.
2. `Tools/syscalls`: calls a gigabyte. `Tools/allocations`: none after the start. `Tools/counters`, `Tools/profile` for what's left in user space.
3. Worker count, buffer sizes, wait times, QoS: measured again in the real program.
4. Thresholds (mallocs, system calls, instructions) in `Benchmarks`, codegen gates for the header loops and payload fill.

## Order of work

1. The three shared pieces, each on its own: `BytesJSON`, RSA encryption, `BytesSockets` (after the helpers being merged now, which touch swurl).
2. `SwerfCore`: messages, statistics, options of a test; then workers; then client and server.
3. `SwerfCommand`; parity tests as each part lands.
4. Performance; review of the finished diff; documents.

## Review

A separate agent reviewed this plan with probes of the kernel and of iperf3's real server, and found eleven things; the text above has them. The one that mattered most: a client that ended at once lost what was still in the socket's
buffers (524,288 of 1,000,000 bytes counted). Also taken in: `-D` before any queue or thread is made; signals keep their default action until the event loop runs; `-w`, `-M`, and `-N` are set on the listener;
UDP's greeting is never sent twice; `-F` on a client sets the byte count, even with `-R`; JSON has a limit on values as well as on depth and size, and repairs text that isn't UTF-8; a failed authentication doesn't use up `-1`.

Asked for by the user during the work: `BytesJSON` parses with vector instructions (blocks classified into bit masks, as simdjson does).

## Outcome (2026-12-25)

Done (`../swerf/ARCHITECTURE.md`, `../swerf/RESULTS.md`): over loopback on an M1 Max 68.0 Gbit/s against iperf3's 62.8 with 96 ms of processor time for each GB against 163, UDP 46.5 against 12.2. `-b 1G` over TCP is a tie, and `-l 1 -P 2` is slower.
