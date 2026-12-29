# WebTransportComparison

This repository's WebTransport client against others', on two servers, so that nobody has their own library at both ends. Which speaks what is in [PEERS.md](PEERS.md).

```sh
./compare --quick                                # everything once with a tenth of the work: two minutes
./compare                                        # everything, two rounds
./compare --rounds 5 --server go --clients 'ours|Chrome' download streams
./build                                          # what compare builds first: ours rust go probe node, any of them alone
.build/rust/release/wt-paths --url https://127.0.0.1:PORT   # whether a server's paths do what's written here
```

Needs `cargo`, `go`, `node`, `jq`, `gtimeout` (coreutils), and Google Chrome (or `CHROME=PROGRAM`). All versions are pinned (`Rust/Cargo.lock`, `Go/go.sum`, `Node/package-lock.json`); what's built goes to `.build`.

**Ours** (`Ours/`) is SwurlCore's `WebTransportClient`, whose calls wait on the thread they're made on, or with `--runtime async` its `AsyncWebTransport`, for tasks. `OURS=PROGRAM` takes another build of it.

## Clients

    PROGRAM SCENARIO --url https://127.0.0.1:PORT [--count N] [--size B] [--parallel P] [--certificate-hash HEX]

Without a hash the Rust and Go clients trust anything; the JavaScript ones need it. The Rust ones also take `--runtime current|multi`: `compare` runs both and tells the faster. `echo` says whether a peer works at all.
Each warms up on the session that's then measured, with a tenth of the work (an eighth for transfers), and prints one line, tab-separated:

    name, scenario, operations, seconds, CPU seconds, instructions, cycles, peak footprint in bytes, p50 and p99 in µs, lost

`-` is for what a scenario hasn't got. CPU, instructions, and cycles are `proc_pid_rusage`'s for the measured part, of the client's process; for Chrome, of all its processes. Operations are bytes for transfers; `compare` tells them per KB.

| Scenario | |
|---|---|
| `setup` | sessions one after another, each on a new connection, from the start to the answer to CONNECT; full handshakes, no resumption (Chrome does as it likes). The clients in Rust and Go have one socket for all; ours takes a new one for each unless it resumes |
| `setup-resumed` | the same with TLS sessions kept and resumed, each library's own way of keeping them; no early data. Ours, which does this by default, then leaves its socket to the next connection too. `compare` tells how many handshakes were full after all |
| `datagram-trip`, `stream-trip`, `message-trip` | 32 B to `/echo` and back, one after another: a datagram (sent again after 100 ms, and counted as lost), a new two-way stream each, one stream |
| `streams` | 1 KB echoed on a new stream each, 100 at a time |
| `download`, `upload` | `--count` bytes in all from `/source` or to `/sink`, over `--parallel` streams |
| `datagrams-in`, `datagrams-out` | 1,000 B each; those that came, until the last of them |

Rust is built with fat LTO, one codegen unit, and `target-cpu=native`, with quinn's `sendmsg_x` batches (`fast-apple-datapath`), and without mimalloc, as neither library has benchmarks that ask for it.
web-transport-quinn has its default cryptography (rind), wtransport its own (ring).

**Sending datagrams**, each waits only as its library lets it: web-transport-quinn `send_datagram_wait`; wtransport has only a call that drops the oldest, so quinn's waiting one under it, with the prefix written by hand;
webtransport-go blocks while 32 wait; Chrome's `write()` is awaited, with `outgoingMaxAge` of 10 s. Node's package never waits nor tells: the event loop gets a turn after each datagram, and quiche still drops most.

## Servers

    wt-server PORT CERTIFICATE        wt-server-go [--log] PORT CERTIFICATE

| Path | |
|---|---|
| `/echo` | datagrams; two-way streams, ended when the client ends; one-way streams on new ones |
| `/source`, `/sink` | a two-way stream says how many bytes it wants (8 bytes, big-endian) and ends; every stream is read to its end, and two-way ones are told the count |
| `/datagram-source`, `/datagram-sink` | count and size, 8 bytes each, then the datagrams and the stream's end; the count so far for a stream that's ended at once |
| `/close`, `/refuse` | closed at once with 4242 "goodbye"; 404 |
| `/reset` | 5 bytes echoed, 50 ms (a reset takes back what wasn't read), then reset with 7 and stopped with 9 |

Both: windows of 32 MB a stream and 64 MB a connection, 10,000 streams of each kind, UDP buffers of 7 MB (the system allows 8). The Rust one also has 16 MB for received datagrams and 1 MB for those to send;
quic-go's queues are fixed at 128 and 32 datagrams. The clients in Rust and Go have the same settings. A client starts with a server of its own.

## What the system does to it

On macOS 27.3.1 a datagram gets to a UDP socket that isn't connected to its sender several times slower than to one that is, whatever the buffers (`C/udp-ceiling.c`, which `compare` runs first):
on an M1 Max about 24,000 a second against 250,000, and a trip of 100 µs against 18. Both servers and all clients but Chrome have sockets that aren't connected, so
**their wall times are mostly the kernel's: compare CPU, instructions, and cycles**. A client that connects its socket, as Chrome does, downloads ten times faster; uploads and trips
still wait for the server's socket. "Server, cores" is the server's CPU time by the wall's over the client's whole run, its start and warm-up included.
