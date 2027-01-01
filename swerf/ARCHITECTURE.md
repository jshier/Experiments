# swerf's design

Decisions and their reasons. Numbers: `RESULTS.md`. The reference is iperf3 3.22.2.

## Where things are

| Piece | Module |
|---|---|
| Sockets: `EventQueue` (kqueue), `DatagramBatch` (`sendmsg_x`, `recvmsg_x`, arrival times), `SocketAddress`, `NameLookup`, threads, clocks, `ReceiveBatching` | Bytes: BytesSockets, which swurl uses too |
| JSON read and written | Bytes: BytesJSON |
| RSA encryption, SHA-256, PEM, for `--rsa-public-key-path` and the rest | Bytes: BytesCrypto |
| The control connection, a test's settings, streams, workers, statistics, client, server | `SwerfCore` |
| Options, reports, messages, exit codes | `SwerfCommand` |

## Two kinds of threads

**The main thread talks, workers move bytes.** The main thread has the control connection, the timers, signals, and reports. Each direction has one worker for all its
streams (`--threads N` for more). They share a `TransferControl` (stop, restart, what's still to send or receive) and a `StreamCounters` for each stream, which only the worker writes.

- **One worker, not one for each stream as iperf3 has**: threads that send over the same interface fight over its lock. Four streams with a thread each moved 30 Gbit/s, one thread 51.
- **Sockets don't block, and one `kevent` waits for all.** So a wait can be ended from the main thread (`Waker`), and nothing has to be killed.
- **What's known of a stream's datagrams is published together**, with a version before and after it, so that an interval's losses belong to its packets.
- **Workers start when the test does.** Their descriptors stay open until they've ended. One that can't end (a disk that hangs) keeps its test and its descriptors for good, rather than write into somebody else's.

## Moving bytes with little work

- **Sending: one 32 KB piece, 32 times in a `writev` of 1 MB.** The piece stays in the first-level cache; the kernel copies it as it would iperf3's 128 KB. That's only where nobody gave `-l`: a size that was asked for is a call's size.
- **Receiving: into the same 64 KB, eight times in each `readv`**, for as long as there's something.
- **A receiver waits for enough to be worth waking for** (`GatheredReceiving`): `NOTE_LOWAT` at what comes in half a millisecond at the stream's rate, at most 1 MB, and served after a millisecond whatever has come.
  A wake-up costs the whole machine more than the receiver: every small read sends an acknowledgement, which wakes the sender's side. A stream whose buffer has a size somebody chose, or datagrams, waits for a quarter
  of it at most, since what doesn't fit is lost.
- **Datagrams go in batches** of up to 64 a call and 64 KB, or 256 KB without a rate (`TransferPlan.unpacedBatchByteCount`): 64 of 1,400 bytes, 16 of 16,332. They come up to 512 KB at a time, with the kernel's arrival time on
  each, so that waiting for many doesn't change what jitter says.
- **Streams take turns**: while one can go on, `kevent` is still asked in every round, without waiting, for those that were full (or whose pipe was empty) and aren't any more. Without that a stream that was full once got nothing
  until all were: of 16 streams, 8 had 1 MB where the others had 724.
- **A worker allocates only when it starts**: gated by `Benchmarks`, where 1 GB costs as many mallocs as 64 MB.
- **`-Z` is `sendfile`** from a file without a name; `-F` is `sendfile` too, unless it's a pipe.
- **What makes no difference** over loopback, tried in C before this was written: `sendfile`, other buffer sizes, `TCP_NODELAY`, `SO_RCVLOWAT`, `SO_SNDLOWAT`, `MSG_WAITALL`, `MSG_TRUNC`, IPv6. Streams on threads of their own are slower, as they fight over the interface: 4 streams 29.5 Gbit/s so, 50.7 on one
  thread at each end (M1 Max, a busy machine: compare them with each other only).
- **Pacing counts from the test's beginning**: what should have gone by now, less what has. A late wake-up is made up for, and errors don't add up. (The workers' quality of service, user-interactive, has their timers kept.)

## The end of a test

iperf3's server stops counting when it hears of the end, and drops what it hasn't read. So:

- With a time, the client stops its senders and says so.
- With `-n`, `-k`, `-F`: when everything's sent, each stream is shut (`SHUT_WR`), the client waits until the other system has it all (`SO_NWRITE`), then up to 100 ms more for its program to read it, since nothing tells when it has. Only then it says so.
- swerf's own server takes what has come before it counts.
- **A server that sends keeps to `-n` and `-k` too**, over TCP: so many whole blocks for all streams together, as iperf3's (whose `-P 4` sends a few more, since each thread looks for itself). Then its worker ends, but its streams stay open: iperf3's client reads a
  stream that has ended over and over, and goes on until it's killed. When the test is over is the client's to say. With `-O` (the two ends leave the omitted part at different moments) and for datagrams (which get lost) the client could wait for
  what never comes, so there the server goes on until it's told.
- A client that receives has reached `-n` with the last byte asked for, which can be in the middle of the last block. It's done as well when a receiving stream has broken, or all of them have ended (a server's file that's shorter): nothing more would come. Then there are
  results, and an error (`Test.shortfall`: "unable to read from stream socket", or that it closed unexpectedly) with exit code 1. A test by time goes on, with `-F` too.
- The receive timeout is for streams that something can still come from: one direction can be over long before the other. Once this end has nothing left to send it counts again, or somebody who ended their stream and says nothing would keep a server.

A signal is the end too, and the report comes after it. A write to a pipe that nobody reads blocks, whatever `poll` says of it (it says there's room when there isn't enough),
and `O_NONBLOCK` would be for everybody who has the same terminal. So `Output` has `SIGALRM` interrupt it ten times a second while it writes to anything but a file, and looks for a signal then (in a watch of its own, whose events are never taken): after
one, whoever reads has a second to take something, and what isn't taken then is dropped.

## What the other end says is untrusted

Sizes are bounded (parameters 8 KB, results 64 MB), JSON has limits on depth and number of values, numbers are kept where sums can't overflow (a datagram's too: one past 2^54 isn't counted), and **a state is accepted only after the one before it**: a server that said `TEST_START` before
there were streams crashed the first version. A message that has begun must come whole in 10 s. A server gives a client that failed one second to read why, answers signals meanwhile, and goes on.

A stream that breaks is a warning; the test goes on for its time with the others, as iperf3's does. For datagrams that's `ECONNREFUSED` as well: the other end greeted the stream from the socket that's gone now.

## Not as iperf3

Found by running both over the same command lines; everything else is meant to be the same, byte for byte apart from numbers.

| | iperf3 | swerf |
|---|---|---|
| Name and version | `iperf 3.22.2` | `swerf 1.0.0 (iperf 3.22.2)` in reports, `swerf 1.0.0 (1) iperf 3.22.2` from `--version`, "swerf Done.", `swerf: error - …` |
| Threads | one a stream | one a direction; `--threads N` |
| `-n`, `-k`, `-F` | the end found at the next timer, up to a second late | at once, and 100 ms for the reader; rates are those of the bytes |
| Datagrams | one a call | up to 64 a call; `--batch N`, 1 for evenly spaced ones |
| Jitter | from when the program read the datagram | from when it came to the kernel |
| UDP receive buffer without `-w` | the system's 768 KB | 4 MB, said in `rcvbuf_actual` |
| `sndbuf_actual`, `rcvbuf_actual` | read before connecting | read when connected |
| `snd_wnd` | 0 on macOS | what the system says |
| Listening | a new listener for each test | one that stays, except where a test's `-w`, `-M`, or `-N` needs its own |
| Addresses | the first that a name has | each until one answers |
| IPv4 clients of an IPv6 server | `::ffff:127.0.0.1` | `127.0.0.1` |
| After `-O` | goes on with what was left of `-n` and `-k` | begins them again |
| A wrong password | the server dies on some | refused; with `--use-pkcs1-padding` a broken token looks like a wrong password |
| JSON `start` | keys in the order things happened | in one order |
| Output | flushed with `--forceflush` | at every report |

iperf3's options that this Mac's build refuses (`-A`, `-C`, `-L`, `--sctp`, …) are refused in the same words.
