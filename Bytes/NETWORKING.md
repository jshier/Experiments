# Fast networking in Swift: sockets, TLS, and QUIC on Bytes

Network code is fast when it asks the kernel for little, wakes up seldom, and touches each byte once. This page explains how
the networking built on Bytes does that on macOS: the sockets, waiting, and batching at the bottom, TLS and QUIC as state
machines that never touch a socket, and the few lines of driver between them. Each technique comes with what it measured.

**What is described here.** Three modules of Bytes, our Swift package for binary data: **BytesSockets** (kqueue, datagrams in
batches, addresses, lookups), **BytesTLS** (a TLS 1.3 and 1.2 client), and **BytesQUIC** (a QUIC client), the last two on the
cryptography of BytesCrypto. And four programs that use them or their neighbors: swurl, a curl in Swift; swerf, an iperf3 in
Swift; swing, macOS' ping in Swift; and SocketStream, an experiment with MQTT over async sockets.

**How to read it.** §1 has the map and the results, §2 where the time goes. §3 to §6 are the parts every program shares: protocols
without I/O, waiting, receiving, and sending. §7 is datagrams, §8 TLS, §9 QUIC, §10 threads. §11 is setting a
connection up, §12 the programs' measurements, §13 what sockets and peers do that you wouldn't expect. HTTP itself is in
[HTTPBytes](../HTTPBytes/WRITEUP.md), which follows a request through these layers. The ciphers are in
[Fast, Safe Cryptography in Swift](CRYPTO-OPTIMIZATION.md).

**The machines.** Most numbers are from an Apple M1 Max (8 performance and 2 efficiency cores), macOS 27.3, Swift 6.4.4; those from
an M3 Ultra say so. Nearly all are over the loopback interface, which has no wire: it shows what software costs, not what a
network allows. "Processor time" is what the programs themselves are charged; the kernel's own thread for incoming packets isn't in it.
<!-- src: swerf/RESULTS.md, swing/RESULTS.md, swurl/RESULTS.md, SocketStream/RESULTS.md, HTTPBytes/WRITEUP.md -->

## Contents

- [1. At a glance](#1-at-a-glance)
- [2. Where the time goes](#2-where-the-time-goes)
- [3. Protocols without I/O](#3-protocols-without-io)
- [4. Waiting](#4-waiting)
- [5. Receiving a stream](#5-receiving-a-stream)
- [6. Sending a stream](#6-sending-a-stream)
- [7. Datagrams, many at a time](#7-datagrams-many-at-a-time)
- [8. TLS over a stream](#8-tls-over-a-stream)
- [9. QUIC](#9-quic)
- [10. Threads, and async](#10-threads-and-async)
- [11. Setting up a connection](#11-setting-up-a-connection)
- [12. What the programs measure](#12-what-the-programs-measure)
- [13. What sockets and peers do](#13-what-sockets-and-peers-do)
- [14. How it is tested](#14-how-it-is-tested)
- [15. Limits and open ends](#15-limits-and-open-ends)
- [16. Further reading](#16-further-reading)

## 1. At a glance

### 1.1 The layers

| Layer | Module | What it knows | What it doesn't |
|---|---|---|---|
| Program | swurl, swerf, swing | what to transfer, files, output | how bytes are framed |
| HTTP | HTTPBytes | requests, responses, streams, compression of fields | sockets, clocks, encryption |
| Security and transport | BytesTLS, BytesQUIC | handshakes, records, packets, loss, congestion | sockets; QUIC is told the time |
| Cryptography | BytesCrypto | AEADs, key exchange, signatures | what they protect |
| Kernel's door | BytesSockets | system calls, waiting, batches, addresses | any protocol |

The two layers in the middle do no I/O. A program's driver receives bytes, gives them to a protocol, and sends what the
protocol has to say. That driver is where performance is won, because it alone decides how often the kernel is asked and how much
moves each time.

<!-- viz: net-path -->
**The way of a received byte, by protocol**

| | Buffers it is in, in order | Copies in the program |
|---|---|---|
| HTTP/1.1 | receive buffer → `write` | none |
| HTTP/1.1 or HTTP/2 over TLS | ciphertext buffer → (decrypted into) receive buffer → `write` | none besides decryption |
| HTTP/3 | datagram slot (decrypted in place) → stream's ring → `write` | one |
<!-- /viz -->
<!-- src: swurl/ARCHITECTURE.md "Nothing is copied between recv and write"; SecureConnection.swift openRecords; BytesQUIC StreamRing -->

### 1.2 The results in brief

Against iperf3 3.22.2 over loopback on an M1 Max, both ends the same program, medians of five one-second rounds:

<!-- viz: net-swerf -->
| Test | iperf3, Gbit/s | swerf, Gbit/s | iperf3, ms of processor for a GB | swerf |
|---|--:|--:|--:|--:|
| TCP, one stream | 62.8 | **68.0** | 163 | **96** |
| TCP, 4 streams | 28.3 | **71.0** | 588 | **152** |
| TCP, both directions | 34.1 | **61.3** | 381 | **104** |
| UDP, as fast as it goes | 12.2, 62.9% lost | **46.5**, none lost | 836 | **219** |
| UDP, 1,400 bytes each | 3.48 | **4.70** | 3,034 | **1,916** |
<!-- /viz -->
<!-- src: swerf/RESULTS.md "2026-12-25: against iperf3 3.22.2, over loopback" -->

And the same techniques in swurl, on its own earlier versions:

- waiting for a batch before each receive took a 1 GB download over TLS from 1,510 to 671 million cycles;
- moving datagrams in batches took a 100 MB download over HTTP/3 from 45,773 receive calls to 2,260;
- one thread for many transfers takes about a third of libcurl's processor time for small requests.

[HTTPBytes](../HTTPBytes/WRITEUP.md#in-a-real-client-swurl) has those tables.

## 2. Where the time goes

A transfer costs four things, and which one dominates decides what is worth doing.

- **System calls.** Each crosses into the kernel, takes the socket's lock, and comes back. For a large TCP receive the kernel's copy is
  most of it, so larger calls help up to the point where the data no longer fits in cache. For datagrams the call itself is
  most of it.
- **Wake-ups.** A thread that waits has to be scheduled again when data comes. It costs the whole machine more than the
  thread: on TCP every small read also sends an acknowledgement, which wakes the sender's side.
- **Memory.** The first touch of a byte that isn't in cache is expensive. Later touches are cheap if they come soon. So reusing one small
  buffer beats having a large one.
- **The work proper**: decryption, checksums, parsing. AES-GCM runs at several GB/s on one core, so with TLS it is comparable with
  the kernel's part.

Once the obvious was done, the kernel's share was what remained: `sendto` was 40% of an HTTP/2 upload, and `recvfrom` 53% of a
download before receives were batched. Parsing HTTP doesn't show in either.
<!-- src: HTTPBytes/WRITEUP.md "What's left is the kernel's" -->

**Measure the processor, not only the clock.** On loopback both ends and the kernel share the machine, so a faster client may only make
the server the bottleneck. Processor time, instructions, and system calls say what the program costs. They also say what it costs on
a network slower than itself, where the wall clock says nothing.

## 3. Protocols without I/O

BytesTLS, BytesQUIC, and HTTPBytes never see a socket. They are values with methods that take received bytes and methods that
produce bytes to send:

```swift
// TLS: records in, plaintext out, straight into the caller's room
let progress = try tls.receive(encrypted.unread, into: &room)

// QUIC: a datagram in; it is decrypted where it is
quic.receive(&datagram, now: now())
```

This has practical consequences:

- **One handshake serves TCP and QUIC.** The TLS 1.3 handshake is the same code; only what carries its messages differs.
- **The driver chooses the buffers.** Records are opened from the receive buffer into the caller's output, and sealed from the
  caller's bytes into the send buffer. A library that owned its socket would have buffers of its own in between.
- **Blocking, polling, and async programs use the same protocol code.** swurl's blocking client and its loop for a hundred transfers share
  the HTTP/2 state and the response reader.
- **Tests need no network** (§14).
- **Nothing is allocated for a message.** After the handshake a TLS connection allocates nothing. For QUIC packets it's the same.
  Zero is a limit that the builds are checked against, not an average.

In Swift the connections are `~Copyable` structs. There is exactly one owner, no reference counts on the way to the state, and no
exclusivity checks inside.

One trap comes with large structs. Swift 6.4 can call a nonmutating method on one that is stored in a class by first copying all of it to the
stack. A QUIC connection is 7 KB, and each question such as "anything to send?" cost a 7 KB `memcpy`, 30% of a profile. A
member that makes the type address-only (`StaysInPlace` in Bytes) stopped it: 1,000 small requests went from 148 to 93 million
instructions.
<!-- src: HTTPBytes/WRITEUP.md "HTTP/3, one at a time and many", "No copy to ask a question" -->

## 4. Waiting

### 4.1 `EventQueue`: kqueue with its changes saved up

`kevent` takes a list of changes ("watch this socket for writing") and returns a list of events. Many programs call it once for each
change. `EventQueue` collects them and hands them over with the next wait, so changing what is watched costs no system call.

```swift
guard var queue = EventQueue() else { … }
queue.watchReading(socket, true)
for index in 0..<queue.wait(until: deadline) {
    switch queue.event(at: index) { … }
}
```

Another thread can end the wait with a `Waker`, which is a user event in the same queue. It is registered when the queue is
made. In the first version it was registered with the first wait, and a wake that came earlier was lost.

Deadlines are absolute times on a clock that doesn't jump (`CLOCK_UPTIME_RAW`). A loop that waits five times for one answer passes the same
deadline five times, and has nothing to subtract.
<!-- src: Bytes/Sources/BytesSockets/EventQueue.swift, Deadline.swift, Clock.swift -->

### 4.2 Waiting for enough, not for any

A fast sender's bytes arrive in pieces of about 20 KB. A program that wakes for each spends its time waking. kqueue has a
**low-water mark** for this: `NOTE_LOWAT` with a byte count, and the event comes only once that many bytes are there.

```swift
queue.watchReading(socket, atLeast: 64 << 10)
```

The question is what to ask for. Too little gains nothing. Too much, near what the socket can hold, stops the sender. And at the
end of a message the bytes never come. `ReceiveBatching` answers it with time in place of size:

1. **Measure the rate**: bytes since the last receive over the time since, smoothed 3 to 1.
2. **Ask for what comes in a millisecond** at that rate, rounded down to a power of two, between 8 and 192 KB. Under 8 KB it asks
   for any byte: a link slower than about 8 MB/s is served as if there were no batching.
3. **Never ask for more than is sure to come**: the rest of a body of known length.
4. **Wait 2 ms at most.** A wrong guess costs that and hangs nothing.
5. **Learn the ceiling.** It starts at 64 KB, doubles after eight full waits, and halves after one that ran out. What `SO_RCVBUF` reports
   isn't what the socket will take: one that reported 408,300 bytes stopped its sender at 131,072.

<!-- viz: net-lowat -->
| Rate | Comes in 1 ms | Asked for | Receives a second, at one for each 20 KB | With the mark |
|---|--:|--:|--:|--:|
| 3 MB/s | 3 KB | any byte | 150 | 150 |
| 12 MB/s | 12 KB | 8 KB | 600 | 600 |
| 40 MB/s | 39 KB | 32 KB | 2,000 | 1,000 |
| 110 MB/s | 107 KB | 64 KB | 5,500 | 1,375 |
| 1,200 MB/s | 1,172 KB | 192 KB | 60,000 | 6,000 |

A model of the rule, not a measurement: it assumes that data comes evenly in pieces of 20 KB.
<!-- /viz -->
<!-- src: Bytes/Sources/BytesSockets/ReceiveBatching.swift; the table is computed from its rule -->

What it measured, for a second's worth of bytes over HTTP/2 through a relay that paces them (M1 Max, millions of the client's cycles):

| Speed | Before | After | Context switches |
|---|--:|--:|--:|
| 3 MB/s | 86 | 84 | 2,080 → 2,080 |
| 12 MB/s | 159 | **108** | 8,304 → 3,867 |
| 110 MB/s | 315 | **129** | 10,908 → 5 |
| 1,200 MB/s | 2,880 | **810** | 57,415 → 6 |
<!-- src: swurl/RESULTS.md "On links slower than loopback"; HTTPBytes/WRITEUP.md "TLS downloads in batches" -->

It pays where something is done with the bytes anyway. For HTTP without TLS, where the receive is nearly all the work, larger ones
cost the caches more, about 10%, so swurl doesn't batch there.

**Why not `SO_RCVLOWAT`?** It is the portable form of the mark. It has no time limit, and it stays on the socket for every wait after.

### 4.3 A single wait without a queue

A program with one socket and no loop has no use for an `EventQueue`. `SocketGathering` is a small queue for one wait: a one-shot
event with a mark and a limit in nanoseconds. `poll` has neither a mark nor any time under a millisecond.

## 5. Receiving a stream

**Receive into memory that is already in cache.** swerf's receiver only counts, so it reads into the same 64 KB again and again. One
`readv` names that buffer eight times: 512 KB a call, and nothing but those 64 KB is ever written. A program that keeps the
bytes can't go that far, but the rule still holds: a buffer that is emptied and refilled beats one that grows.

**Parse where the bytes landed.** swurl's `ResponseReader` parses heads and frames bodies in the receive buffer and hands slices of
it to the output, which writes them with one `writev`. There is no copy between `recv` and `write`. That is safe under one rule: **the
output is flushed before the buffer is received into, grown, or left**, on error paths too. An early version flushed on
some paths only, and showed another response's bytes.

**Gather small pieces.** A response in tiny chunks would be a `writev` with hundreds of entries, and the system takes only so many. Pieces
under 512 bytes are copied together first. A small copy is cheaper than another entry.

**Grow only for those who need it.** swurl's buffers go from 64 to 256 KB for a download over 1 MB, and back when the connection is idle.
A connection may be kept for long, and memory held by idle ones adds up.
<!-- src: swerf/ARCHITECTURE.md "Moving bytes with little work"; swurl/ARCHITECTURE.md; ReceiveBatching.swift -->

## 6. Sending a stream

**One piece, many times.** swerf sends test data, and all of it may be the same. It has one piece of 32 KB, which stays in the first-level
cache, and names it 32 times in a `writev` of 1 MB. The kernel copies 1 MB from 32 KB of cache. A second of it takes 14,826 `writev` calls
and 6,848 `kevent`s; iperf3 makes 57,303 `write` calls.

**Files without passing through the program.** Without TLS, a file is sent by `sendfile`, with the length left as its limit. (A
limit of 0 means "to the file's end", which can move while it's sent.)

**Two parts in one call.** A header and a body that are in different places go out in one `sendmsg`, neither copied to the other.

**With TLS, batches of records.** An upload seals 128 KB of records at a time, and up to 512 KB once the socket has taken a full batch whole. What the
socket took only part of goes out before more is sealed, so nothing has to be moved, and a slow server doesn't make the
client encrypt far ahead.

**Leave the kernel's buffers alone.** Setting `SO_SNDBUF` turns the system's own tuning off. A C program tried 90 combinations of
call size, buffer options, and blocking: medians from 17 to 24 ms for 100 MB, and nothing to gain over the default.
<!-- src: swerf/RESULTS.md, ARCHITECTURE.md; HTTPBytes/WRITEUP.md "Making uploads and downloads cheaper" -->

## 7. Datagrams, many at a time

With datagrams the number of system calls is what counts. A 100 MB download in 1,452-byte datagrams is about 70 thousand of
them, and one call for each is most of what QUIC costs.

Linux has `recvmmsg`, `sendmmsg`, and segmentation offload. macOS has no public equivalent, but its kernel has `recvmsg_x` and `sendmsg_x`,
which take an array of messages. They are declared in the kernel's private headers, so `DatagramBatch` looks them up by name at run time.
Where they're missing, or the kernel refuses them, it moves datagrams one at a time, with the same interface.

```swift
var batch = DatagramBatch(capacity: 4, maximumCapacity: 64, slotByteCount: 1500)
let count = batch.receive(from: socket)     // one system call, up to `capacity` datagrams
```

Some details that turned out to matter:

- **The batch grows by itself.** It starts with room for a few and quadruples when one comes back full. An exchange of three packets
  never pays for 64 slots.
- **Slots keep their contents.** A sender whose payload doesn't change fills every slot once (`fillSlots`) and rewrites only headers.
- **Each datagram has its own time of arrival**, from the kernel. A program that waits for many would otherwise measure its own
  waiting as jitter.
- **It knows when it has emptied the socket** (`isDrained`), which saves the call that would only say "nothing more".
- **More isn't better for ever.** Cycles for a GB sent as 1,400-byte datagrams were 5.48, 5.50, and 5.70 billion at 64 KB, 256 KB, and 1 MB
  a batch: the kernel's work for each datagram is nearly all there is. With 16,332-byte ones it was 0.63, 0.51, and 0.51. So the batch is 256 KB.

swerf's sender makes 8,604 `sendmsg_x` calls in a second where iperf3 makes 244,906 `write` calls. Its receiver, which takes them as fast as they come,
loses none; iperf3's lost 62.9% of the same datagrams on the same machine.
<!-- src: Bytes/Sources/BytesSockets/DatagramBatch.swift; swerf/RESULTS.md, both 2026-12-25 sections; slotByteCount etc. as in init -->

## 8. TLS over a stream

TLS cuts a stream into records of up to 16 KB, each encrypted and authenticated by itself. `TLSClientConnection` adds nothing to
that but the state:

- **Records are opened from the ciphertext buffer straight into the plaintext one**, and sealed the same way in the other direction. Decryption writes
  its output anyway, so writing it where it's wanted makes that the only pass over the data.
- **In memory, a connection costs what its records cost.** Receiving 4 MB takes 525 µs and sending it 609 µs on an M3 Ultra, 11
  million instructions each, the same as calling the record layer by itself. Zero allocations.
- **The first request leaves with the handshake's last message**, in one `send`.
- **Short records have a path of their own.** A small request is a record of tens of bytes, where set-up outweighs encryption. Sealing 40 bytes with AES-128
  went from 52.6 to 42.4 ns when they are copied first and sealed in place.
- **What carries no data is counted.** Empty records, key updates, and warnings cost the receiver work and the sender little, so a peer that sends only
  those is cut off.

AES-GCM seals a 16 KB record in 1.68 µs on an M1 Max, where BoringSSL's assembly takes 2.38.
[Fast, Safe Cryptography in Swift](CRYPTO-OPTIMIZATION.md) explains how.
<!-- src: HTTPBytes/WRITEUP.md "Making uploads and downloads cheaper", "Less work for a small request"; Bytes/Benchmarks/RESULTS.md TLS client rows (M3 Ultra) -->

**Keys don't stay behind.** A handshake leaves copies of its secrets on the stack, made by the compiler. They're cleared after every step, which
made a TLS 1.3 handshake 3.2% more instructions, and the transfer of data costs the same as before.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-24: keys cleared" -->

## 9. QUIC

QUIC does over UDP what TCP and TLS do together: streams, encryption, loss, and congestion control, in the program and not in the
kernel. So the program pays for each packet, and the way to be fast is to make packets few and each one cheap.

### 9.1 The data's path

A datagram is decrypted where it was received. Its stream data is copied once, into the stream's **ring**, a buffer whose size is a power
of two, and HTTP/3 reads it from there. The copy is needed because packets arrive out of order and a slot is reused by the next batch. We tried
decrypting straight into the ring, and it wasn't better.

Data to send is copied once too, and stays in the ring until it's acknowledged, since it may have to be sent again. The packet's record says
"bytes 4,000 to 5,300 of stream 4", never the bytes, and so a lost range goes out again in whatever packets fit it then.

In memory, with 1,452-byte datagrams, one core of an M3 Ultra receives 5.4 GB/s and sends 3.4 GB/s with AES-128-GCM. (Measured before the
faster AES-GCM.) Packets allocate nothing.
<!-- src: HTTPBytes/WRITEUP.md "QUIC, as far as HTTP/3 needs it"; BytesQUIC StreamBuffers.swift -->

### 9.2 Fewer acknowledgements

By default a receiver acknowledges every second packet: for a fast download, tens of thousands of packets that carry nothing else. BytesQUIC counts how many arrive
in a round trip and acknowledges after an eighth of them, between every 2nd and every 64th. Reordered packets, gaps, and the end of a stream are still
acknowledged at once, because the sender needs to know.

The same number sets how long to sleep. While a body streams, the socket wakes the program once about as many bytes are there as one
acknowledgement covers (§4.2), or when an acknowledgement is due. For 160 downloads of 500 KB, that took `kevent` calls from 14,089
to 1,207.

### 9.3 Larger packets

A packet may be as large as the path allows, and the path doesn't say. `PathSize` finds out: it sends probes of 1,350, 1,452, 4,096 bytes and more, up to
the largest that the socket takes, and keeps a size once a probe is acknowledged. A lost probe isn't taken for congestion. When packets of the size in
use keep vanishing it goes back to 1,200. Only a sender with 32 KB or more to send probes at all. On the internet it is worth 1,452 bytes; on loopback, 20 MB
go in about 2,360 sends where it took 18,401.

### 9.4 Sending no faster than the path

Congestion control is CUBIC, and slow start ends by HyStart++, which leaves it when delays grow and doesn't wait for a loss. Packets are
**paced**: spread over the round trip at 1.25 times the rate, in bursts of ten datagrams or 2 ms' worth, so that a router's queue
doesn't overflow at the start of each one. Under a 2 ms round trip there's no pacing, because timers are coarser than the gaps.

On paths with delay this decides uploads. 20 MB at 500 Mbit/s with 50 ms each way take swurl 3.7 s and curl 12.4 s. With 0.5% random
loss and more, our runs don't separate the two.
<!-- src: HTTPBytes/WRITEUP.md "HTTP/3 over a network with delay and loss" -->

### 9.5 The driver

swurl's driver for one QUIC connection is a loop of three steps: send all that the connection has to say, wait, receive a batch.

```text
step:
  while quic has datagrams → fill the batch, sendmsg_x
  if a burst is worth waiting for → wait for it with a mark (NOTE_LOWAT)
  recvmsg_x → each datagram to quic.receive, decrypted in its slot
  nothing there → poll until QUIC's next timer
```

It waits for a burst only if the last receive emptied the socket and no pause was just seen; otherwise there's something to do already. When
the system has no room for a datagram (`ENOBUFS`), the driver treats it as lost on the network, which QUIC repairs by itself.
<!-- src: swurl/Sources/SwurlCore/QUICSession.swift -->

## 10. Threads, and async

### 10.1 One thread for many streams

It seems natural to give each stream a thread. On one interface it's slower: the threads fight over the interface's lock. In an early version of swerf four
streams with a thread each moved 30 Gbit/s, and one thread for all four 51. iperf3 has a thread a stream, and goes from 62.8 Gbit/s
with one to 28.3 with four; swerf goes from 68.0 to 71.0.

swerf has one thread that talks (control connection, timers, reports) and one worker for each direction. They share counters that only the
worker writes, and a `Waker`.

**Turns.** One thread with many streams must not stay with one of them. A stream that is never full would starve the others. So each stream moves at
most so much in a turn, and while any can go on, `kevent` is still asked in every round, without waiting, about those that were full. In
the first version it wasn't, and with 8 streams, one had 5 MB where the others had 870. Now they have 692 to 702 MB each, for the same total.

### 10.2 Many transfers, one loop

swurl with `-Z` runs a hundred transfers on one thread and one kqueue, each as a small state machine. Only setting up a connection can block (name
lookup, certificates), so helper threads do that and wake the loop. Against a thread for each transfer, 2,000 small requests took 14 ms of
processor time and not 37. For large bodies the threads win on the clock, because one thread decrypts everything: 58 ms against 39 for 160 × 500 KB.

### 10.3 Swift concurrency

None of these programs uses tasks for its transfers. A transfer alone waits for one thing at a time, which is what a blocking call does, and a
suspension would add a hop to another thread and back.

SocketStream looks at the other side, with a toolchain from a pull request that lets an executor own its thread and its kqueue. A suspended read then
resumes on the thread it left, with no hop, and async code comes close to the socket's own limit: on an M1 Max one connection carries 9.0 GB/s of
packets of 16 KB, parsed and checked, where writing and reading raw buffers gives 11.6.
[Fast Swift for Binary Data](OPTIMIZATION.md#2-socketstream-what-the-pr-toolchains-io-interfaces-made-possible) describes it in full.
<!-- src: SocketStream/RESULTS.md, M1 Max: 16 KB 9,047 MB/s, raw 11,567; swurl loop against threads: HTTPBytes/WRITEUP.md "Many transfers at once" -->

## 11. Setting up a connection

- **Names are looked up on a thread that can be left behind.** `getaddrinfo` can't be cancelled and may take half a minute. Whoever asked stops
  waiting at the deadline, and the thread ends by itself.
- **Addresses race** ([RFC 8305](https://www.rfc-editor.org/rfc/rfc8305)): IPv6 and IPv4 in turn, a new attempt shortly after the last one if it hasn't answered. The losers are
  closed at once. A socket that is ready and that nobody takes would wake every later `poll`.
- **QUIC and TCP race too**, since some networks drop UDP. QUIC starts first and TCP a moment later. TCP is used if it connects before any server has answered over QUIC.
- **After the race the socket blocks again**, unless there's a deadline, so that a response costs no `poll`.
- **A kept connection is looked at before it's used again**: one `recv` with `MSG_PEEK`, which should find nothing. A byte there would be taken for the next
  answer.
- **Sessions are resumed.** A TLS ticket from an earlier connection saves the certificate and its check, and with early data also a round trip.
<!-- src: swurl/Sources/SwurlCore/ConnectionRace.swift; BytesSockets/NameLookup.swift; swurl/ARCHITECTURE.md; HTTPBytes/WRITEUP.md "Racing QUIC and TCP", "Resumed TLS sessions and early data" -->

## 12. What the programs measure

### 12.1 swerf against iperf3

M1 Max, loopback, client and server of the same program, medians of five rounds of a second in turns, iperf3 3.22.2. Milliseconds are
processor time of both ends for each GB received.

| Case | iperf3, Gbit/s | swerf, Gbit/s | iperf3, ms/GB | swerf, ms/GB |
|---|--:|--:|--:|--:|
| TCP | 62.8 | **68.0** | 163 | **96** |
| TCP, the server sends (`-R`) | 64.0 | **67.5** | 159 | **93** |
| 4 streams | 28.3 | **71.0** | 588 | **152** |
| 8 streams | 26.7 | **68.3** | 616 | **159** |
| Both directions | 34.1 | **61.3** | 381 | **104** |
| `sendfile` (`-Z`) | 51.8 | **60.6** | 224 | **176** |
| 1 KB a call | 7.2 | **8.2** | 1,726 | **1,092** |
| TCP at 1 Gbit/s | 1.00 | 1.00 | 1,295 | 1,328 |
| UDP, unlimited | 12.2 (62.9% lost) | **46.5** (0% lost) | 836 | **219** |
| UDP, 1,400 bytes | 3.48 | **4.70** | 3,034 | **1,916** |
| UDP, 1,400 bytes, 4 streams | 3.26 (45.4% lost) | **4.31** (0% lost) | 12,363 | **2,106** |
| UDP, 1,400 bytes at 1 Gbit/s | 1.00 | 1.00 | 5,400 | **2,637** |
<!-- src: swerf/RESULTS.md "2026-12-25: against iperf3 3.22.2, over loopback" -->

TCP at a fixed 1 Gbit/s is a tie: both send a block about every millisecond. And iperf3 wins where a call moves a single byte over two streams (18.4 against
11.8 Mbit/s), since a stream's own thread has nothing to switch between. swerf's allocations don't grow with what is sent: 11 for a TCP sender and
15 for a receiver, 9 and 18 for UDP.

These figures predate the change that lets streams take turns (§10.1). A later run found that turns cost nothing: with 8 streams, 52.5 Gbit/s before and 54.7 after,
in a run of its own whose figures don't compare with the table's.

### 12.2 swurl

The comparison with curl, libcurl, URLSession, and AsyncHTTPClient, in processor time, instructions, and wall time, is in
[HTTPBytes](../HTTPBytes/WRITEUP.md#in-one-process-against-libcurl-urlsession-and-asynchttpclient).

### 12.3 swing against ping

Each packet costs 86.5 thousand instructions, and ping's 86.8 thousand. Nearly all are the kernel's: swing's own part is 4,000, without an
allocation. Packets of 8 KB are cheaper than ping's (85.8 against 104.7 thousand), because the checksum of the constant part is computed once and answers are compared
16 bytes at a time. Starting costs four times ping's 10.7 million instructions, for the argument parser and Foundation. It's a good picture of how little room is
left once a program does one system call for each packet and nothing else.
<!-- src: swing/RESULTS.md -->

### 12.4 The ceiling

It helps to know what the kernel can do before asking what a program loses. A C program that only writes and reads on loopback TCP reached 7.0 GB/s with one pair of threads
on an M3 Ultra, and *less* with more: 5.3 with two, 3.1 with sixteen. A local socket pair (`AF_UNIX`) gave 29.5 GB/s with one pair and 47.0 with eight. So on that machine more
loopback connections don't carry more, whatever the program does.
<!-- src: SocketStream/RESULTS.md, the ceiling probe (M3 Ultra) -->

## 13. What sockets and peers do

Each of these cost us a bug or a wrong measurement.

**Sockets**

- A low-water mark near the socket's capacity never fires: the sender has stopped. Ask for a quarter of a fixed buffer at most.
- `poll` says that a named pipe can be written to when the write would block. Neither `kevent` nor `poll` hears what's written to a named pipe while they wait; `select` does.
- `setsockopt` with a Swift `Int` passes 8 bytes, and the option wants 4. `SocketOptions` takes an `Int32` and nothing else.
- A connection that was reset before `accept` returns a socket that refuses every option. That isn't an error of the server's.
- `sendfile`, `writev`, and `sendmsg` may stop anywhere, also after a signal. Each caller goes on from the count, not from the call.
- What a process is charged isn't what the machine did. On loopback a thread in the kernel moves the packets, and neither program's time includes it.

**Peers**

- Numbers in packets are bounded before they're added to anything. Two streams of datagrams numbered near 2⁶³ stopped a server.
- What a peer says must not decide how long to wait. Each wait has the program's own deadline, and a repeated packet doesn't renew it.
- A server that acknowledges packets it never received makes a client send too fast. BytesQUIC leaves a packet number out now and then, and an acknowledgement of it ends the connection.
- Limits are counted in work, not bytes: records without data, header frames without an end, retries, nonces called stale.
- Sizes, nesting, and counts are limited before anything is allocated. [Vectorized JSON in Swift](JSON.md) shows that for messages.
<!-- src: LESSONS.md 2026-12-24 and 2026-12-25; swerf/ARCHITECTURE.md "What the other end says is untrusted"; swurl/ARCHITECTURE.md -->

## 14. How it is tested

- **Protocols in memory.** Input is cut at every byte, packets are lost, repeated, and reordered by a script, and time is a number that the test advances. No
  test waits for a real clock.
- **Hostile peers**, written for the purpose, frame by frame.
- **Against the real program.** swerf and iperf3 talk to each other in both roles; swing's output is compared with ping's line by line; swurl and curl
  run about a thousand command lines against one scripted server.
- **Against other implementations**: nginx, Caddy, OpenSSL, and servers on the internet.
- **Counts as limits.** Allocations and instructions are recorded, and a change that raises them fails.
- **Fuzzing once under AddressSanitizer.** Millions of mutated QUIC packets had passed over an 8 MB over-read, because the bytes it read were mapped.
<!-- src: HTTPBytes/WRITEUP.md "The client connections, QUIC, and swurl"; swerf, swing ARCHITECTURE.md -->

## 15. Limits and open ends

- **macOS only, for the fast paths.** BytesSockets is written for kqueue and macOS' batch calls. Linux has better calls for datagrams (`UDP_SEGMENT`, `UDP_GRO`, `io_uring`), and
  nothing here uses them.
- **The batch calls are private.** Apple's own networking uses them, but they could change; then datagrams go one at a time.
- **Clients only** for TLS and QUIC.
- **QUIC lacks** connection migration, ECN, and any congestion control but CUBIC, which much random loss slows down.
- **No M3 Ultra run of the current code**, and no run between two machines: everything above is loopback or a relay on one machine. Real network cards have costs of their own, and offloads
  that loopback lacks.
- **The connection loop decrypts on one thread.** For many large downloads at once, handing records to other cores would help the clock.

## 16. Further reading

- [HTTPBytes](../HTTPBytes/WRITEUP.md): HTTP on top of all this, and swurl's measurements.
- [Vectorized JSON in Swift](JSON.md): the messages that swerf's two ends exchange.
- [Fast Swift for Binary Data](OPTIMIZATION.md): buffers, spans, and async pipelines.
- [Fast, Safe Cryptography in Swift](CRYPTO-OPTIMIZATION.md): records and handshakes from the inside.
- [RFC 9000](https://www.rfc-editor.org/rfc/rfc9000), [9001](https://www.rfc-editor.org/rfc/rfc9001), and [9002](https://www.rfc-editor.org/rfc/rfc9002): QUIC, its use of TLS, and loss
  recovery. [RFC 8899](https://www.rfc-editor.org/rfc/rfc8899): finding the packet size. [RFC 9406](https://www.rfc-editor.org/rfc/rfc9406): HyStart++. [RFC 9438](https://www.rfc-editor.org/rfc/rfc9438): CUBIC.
- [RFC 8446](https://www.rfc-editor.org/rfc/rfc8446): TLS 1.3.
