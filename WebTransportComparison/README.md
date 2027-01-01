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

**Ours** (`Ours/`) is SwurlCore's `WebTransportClient`, whose calls wait on the thread they're made on, or its `AsyncWebTransport`, for tasks: with `--runtime async` on the threads that tasks have without asking, with `--runtime one-thread` on the one that waits for the sockets (`AsyncWebTransport.executor`), as the Rust clients' on `current`. `OURS=PROGRAM` takes another build of it.

## Clients

    PROGRAM SCENARIO --url https://127.0.0.1:PORT [--count N] [--size B] [--parallel P] [--certificate-hash HEX]

Without a hash the Rust and Go clients trust anything; the JavaScript ones need it. The Rust ones also take `--runtime current|multi`: `compare` runs both and tells the faster. `echo` says whether a peer works at all.
Each warms up on the session that's then measured, with a tenth of the work (an eighth for transfers), and prints one line, tab-separated:

    name, scenario, operations, seconds, CPU seconds, instructions, cycles, peak footprint in bytes, p50 and p99 in µs, lost

`-` is for what a scenario hasn't got. CPU, instructions, and cycles are `proc_pid_rusage`'s for the measured part, of the client's process; for Chrome, of all its processes. Operations are bytes for transfers; `compare` tells them per KB.

| Scenario | |
|---|---|
| `setup` | sessions one after another, each on a new connection, from the start to the answer to CONNECT; full handshakes, no resumption (Chrome does as it likes). The clients in Rust and Go have one socket for all; ours takes a new one for each |
| `setup-resumed` | the same with TLS sessions kept and resumed, each library's own way of keeping them; no early data. `compare` tells how many handshakes were full after all |
| `datagram-trip`, `stream-trip`, `message-trip` | 32 B to `/echo` and back, one after another: a datagram (sent again after 100 ms, and counted as lost), a new two-way stream each, one stream |
| `streams` | 1 KB echoed on a new stream each, 100 at a time |
| `download`, `upload` | `--count` bytes in all from `/source` or to `/sink`, over `--parallel` streams |
| `datagrams-in`, `datagrams-out` | 1,000 B each; those that came, until the last of them |

`compare --sockets` has other scenarios, and runs everybody in each way they have to come by UDP sockets (`--sockets`): **own**, a new one for each connection, closed with it; **shared**, one that all have at the same time (the clients in Rust and Go; their default); **handed on**, that of a connection that has ended (ours). Ours shares in two ways: one socket with each server, connected (**shared**), or one with all, which isn't (**shared by all**). `--clients '^ours'` compares the four in one program.
Only ours connects its sockets, in all ways but the last. The others' own come with all that their library has for a socket: quinn's with an endpoint, its task, and its receive buffer. The Rust ones close theirs some time after the session, when quinn is done with it.

| Scenario | What it's there to show |
|---|---|
| `setup`, `setup-resumed` | sessions in turn: what a socket costs each |
| `setup-parallel` | the same, 16 at a time: whoever hands on has fewer to hand on, and whoever shares has everything come through one |
| `setup-servers` | in turn with 8 servers (`--servers`), full handshakes: a kept socket is of use only to the same server, and a shared one to all |
| `open-many` | 1,000 sessions that stay open, 16 being made at a time, a datagram there and back on each: memory and descriptors. Not our client that waits: it would need a thread for each |
| `download-sessions` | 8 sessions download at once: one socket's buffer and lock, or eight |
| `trip-beside-load` | a datagram there and back, while another session downloads: whether it waits behind the other's data |

Handshakes are full in all but `setup-resumed`. A server that goes away isn't among them: a connected socket hears of it, but only once it sends, and the others' aren't connected in either way.

Rust is built with fat LTO, one codegen unit, and `target-cpu=native`, with quinn's `sendmsg_x` batches (`fast-apple-datapath`), and without mimalloc, as neither library has benchmarks that ask for it.
web-transport-quinn has its default cryptography (rind), wtransport its own (ring).

**Sending datagrams**, each waits only as its library lets it: web-transport-quinn `send_datagram_wait`; wtransport has only a call that drops the oldest, so quinn's waiting one under it, with the prefix written by hand;
webtransport-go blocks while 32 wait; Chrome's `write()` is awaited, with `outgoingMaxAge` of 10 s. Node's package never waits nor tells: the event loop gets a turn after each datagram, and quiche still drops most.

## Servers

    wt-server PORT CERTIFICATE [SERVERS]        wt-server-go [--log] PORT CERTIFICATE [SERVERS]

With a number of servers, that many in one process, at the port and those after it.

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

On macOS 27.3.1 a UDP socket that isn't connected to its sender is slower than one that is, whatever the buffers (`C/udp-ceiling.c`, which `compare` runs first): on an M1 Max some 43,000 trips a second against 49,000 to 54,000, and 158,000 datagrams of 1,452 B against 241,000.
Both servers and all clients but ours and Chrome have sockets that aren't connected. So wall times are partly the kernel's: look at CPU, instructions, and cycles too.

**Look at the UDP records before believing a rate** (`compare` tells them first and last; `Tools/machine`): until 2026-12-28 this said "several times slower", from a kernel that had 69,800 records of closed sockets after a week. A restart cured it; what had left them isn't known.
 "Server, cores" is the server's CPU time by the wall's over the client's whole run, its start and warm-up included.
