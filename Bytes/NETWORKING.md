# Fast Networking in Swift

Network code is fast when it asks the kernel for little, wakes up seldom, and touches each byte once. This page starts
with what a socket is and how a Mac tells a program that data has come. Then it shows how the networking in Bytes uses
that: waiting for enough, moving datagrams in batches, and keeping TLS and QUIC apart from the sockets that carry them.
Each technique comes with what it measured.

**What is described here.** Three modules of Bytes, our Swift package for binary data: **BytesSockets** (kqueue,
datagrams in batches, addresses, lookups), **BytesTLS** (a TLS 1.3 and 1.2 client), and **BytesQUIC** (a QUIC client),
the last two on the cryptography of BytesCrypto. And four programs that use them or their neighbors: swurl, a curl in
Swift; swerf, an iperf3 in Swift (iperf3 measures how fast a network is); swing, macOS' ping in Swift; and SocketStream,
an experiment with async sockets that carries MQTT, a protocol for small messages.

**How to read it.** §1 has the map and the results. §2 says what a transfer costs, and what a system call is. §3
explains sockets from the start and §4 how to wait for them, down to what the kernel does when a packet comes: whoever
has used `URLSession` and nothing below it should read these two in order. §5 and §6 are receiving and sending, §7
datagrams, §8 TLS, §9 QUIC, §10 threads and tasks. §11 is setting a connection up, §12 the programs' measurements, and
§13 what sockets and peers do that you wouldn't expect. New terms are in **bold** where they're explained, and the
[glossary](#glossary) has them all. HTTP itself is in [Fast HTTP Networking in Swift](../HTTPBytes/WRITEUP.md), which
follows a request through these layers. The ciphers are in [Fast, Safe Cryptography in Swift](CRYPTO-OPTIMIZATION.md).

**The machines.** Numbers are from an Apple M3 Ultra (24 performance and 8 efficiency cores, 256 GB), macOS 27.3.1,
Swift 6.4.4, unless they say that they're from an Apple M1 Max (8 performance and 2 efficiency cores). The two aren't to
be compared with each other. Nearly all are over the loopback interface, which connects a machine with itself and has no
wire: it shows what software costs, not what a network allows. "Processor time" is what the programs themselves are
charged; the kernel's own thread for incoming packets isn't in it.
<!-- src: swerf/RESULTS.md, swing/RESULTS.md, swurl/RESULTS.md, SocketStream/RESULTS.md, WebSocketComparison/RESULTS.md, WebTransportComparison/RESULTS.md, Tools/probes/results/M3-Ultra-2026-12-30 (machine.tsv) -->

## Contents

- [1. At a glance](#1-at-a-glance)
- [2. Where the time goes](#2-where-the-time-goes)
- [3. Sockets, from the start](#3-sockets-from-the-start)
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
- [Glossary](#glossary)
- [Further reading](#further-reading)

## 1. At a glance

### 1.1 The layers

A download passes through five layers between the program and the kernel. Each knows one thing and is kept from knowing
the others, which is what the last column is for:

| Layer | Module | What it knows | What it doesn't |
|---|---|---|---|
| Program | swurl, swerf, swing | what to transfer, files, output | how bytes are framed |
| HTTP | HTTPBytes | requests, responses, streams, compression of fields | sockets, clocks, encryption |
| Security and transport | BytesTLS, BytesQUIC | handshakes, records, packets, loss, congestion | sockets; QUIC is told the time |
| Cryptography | BytesCrypto | encryption with authentication, key exchange, signatures | what they protect |
| Kernel's door | BytesSockets | system calls, waiting, batches, addresses | any protocol |

The two layers in the middle do no I/O. A program's **driver** is the loop that receives bytes, gives them to a
protocol, and sends what the protocol has to say. That driver is where performance is won, because it alone decides how
often the kernel is asked and how much moves each time.

The next figure follows one piece of a response's body from the socket to a file, and counts its copies:

<!-- viz: net-path -->
**The way of a received byte, by protocol**

| | Buffers it is in, in order | Copies in the program |
|---|---|---|
| HTTP/1.1 | receive buffer → `write` | none |
| HTTP/1.1 or HTTP/2 over TLS | ciphertext buffer → (decrypted into) receive buffer → `write` | none besides decryption |
| HTTP/3 | datagram slot (decrypted in place) → stream's ring → `write` | one |
<!-- /viz -->
<!-- src: swurl/ARCHITECTURE.md "Nothing is copied between recv and write"; SecureConnection.swift openRecords; BytesQUIC StreamRing -->

Only HTTP/3 copies in the program, because its packets may come in any order (§9.1).

### 1.2 The results in brief

Against iperf3 3.22.2 over loopback on an M3 Ultra, both ends the same program. The rates are medians of five rounds of
a second each, and processor time is that of both ends for each GB received, in milliseconds. Look at the last two
columns first: the rate of one stream is mostly the kernel's, and the processor time is what the program adds or saves.

<!-- viz: net-swerf -->
| Test | iperf3, Gbit/s | swerf, Gbit/s | iperf3, ms of processor for a GB | swerf |
|---|--:|--:|--:|--:|
| TCP, one stream | 61.2 | **62.6** | 140 | **77** |
| TCP, the server sends | 58.4 | **62.2** | 150 | **74** |
| TCP, 4 streams | 31.9 | **67.7** | 454 | **155** |
| TCP, 8 streams | 31.6 | **64.8** | 446 | **167** |
| TCP, both directions | 38.5 | **60.0** | 365 | **84** |
| A file, by `sendfile` | 53.2 | **66.3** | 224 | **146** |
| TCP, 1 KB a call | 9.75 | **10.35** | 1,411 | **868** |
| UDP, as fast as it goes | 13.8, 49% lost | **32.3**, none lost | 796 | **290** |
| UDP, 1,400 bytes each | 2.62 | **3.30** | 4,207 | **2,599** |
| UDP, 1,400 bytes each, 4 streams | **3.45**, 51% lost | 3.23, none lost | 11,590 | **2,671** |
<!-- /viz -->
<!-- src: swerf/RESULTS.md "2026-12-31: against iperf3 3.22.2 on the M3 Ultra", first pass's rates, CPU the mean of both passes -->

One stream gains little in rate and nearly half in processor time. With several streams the rate doubles, because swerf
serves them all from one thread (§10.1). Where iperf3 is ahead, in the last row, half of what it sent never arrived.

The same techniques carry the other programs, on the same machine:

- **Waiting for a batch before each receive** (§4.8): swurl takes 0.17 s of processor time to download 1 GB over TLS
  1.3, curl 0.49 s, and wget 0.53 s.
- **Datagrams in batches** (§7): 1 GB over HTTP/3 takes swurl 0.28 s, and curl 0.81 s.
- **One thread for many transfers** (§10.2): 2,000 small responses over HTTP/2, 100 at a time, take swurl's library 13
  ms of processor time, and libcurl 34 ms.
- **Few wake-ups for small messages** (§10.2): an echo server answers 16 bytes over a WebSocket for 6.4 µs, as against
  6.0 µs for uWebSockets, the fastest server we know, in C++.
<!-- src: swurl/RESULTS.md "2026-12-31: against everybody again, on the M3 Ultra", whole programs: TLS 1.3, 1 GB to /dev/null (0.17; brew's curl 0.49; wget 0.53), HTTP/3 1 GB to /dev/null (0.28; 0.81); in one process: HTTP/2 GET 13 B, 100 at a time ×2000 (13.2; brew's libcurl 33.8). WebSocketComparison/RESULTS.md "Servers, 2026-12-31", 16 B one at a time (6,374 ns; 6,034 ns) -->

[Fast HTTP Networking in Swift](../HTTPBytes/WRITEUP.md#15-measurements) has the full tables for swurl, and compares it
with eight other clients.

### 1.3 Protocols without I/O

BytesTLS, BytesQUIC, and HTTPBytes never see a socket. They are values with methods that take received bytes and methods
that produce bytes to send:

```swift
// TLS: records in, plaintext out, straight into the caller's room
let progress = try tls.receive(encrypted.unread, into: &room)

// QUIC: a datagram in; it is decrypted where it is
quic.receive(&datagram, now: now())
```

A **record** is the piece that TLS encrypts as a unit, and a **datagram** is a packet with a beginning and an end, which
is what UDP carries. Keeping the socket out of these types has practical consequences:

- **One handshake serves TCP and QUIC.** The TLS 1.3 handshake is the same code; only what carries its messages differs.
- **The driver chooses the buffers.** Records are opened from the receive buffer into the caller's output, and sealed
  from the caller's bytes into the send buffer. A library that owned its socket would have buffers of its own in
  between.
- **Blocking, polling, and async programs use the same protocol code.** swurl's blocking client and its loop for a
  hundred transfers share the HTTP/2 state and the response reader.
- **Tests need no network** (§14).
- **Nothing is allocated for a message.** After the handshake a TLS connection allocates nothing. For QUIC packets it's
  the same. Zero is a limit that the builds are checked against, not an average.

In Swift the connections are `~Copyable` structs: values that can be moved and lent, but not copied. So there is exactly
one owner, no reference counts on the way to the state, and no exclusivity checks inside.

One trap comes with large structs. Swift 6.4 can call a nonmutating method on one that is stored in a class by first
copying all of it to the stack. A QUIC connection is 7 KB, and each question such as "anything to send?" cost a 7 KB
`memcpy`, 30% of a profile. A member that makes the type address-only, which means that the compiler may use it only
where it lies (`StaysInPlace` in Bytes), stopped it: 1,000 small requests went from 148 to 93 million instructions on an
M1 Max.
<!-- src: HTTPBytes/WRITEUP.md "HTTP/3, one at a time and many", "No copy to ask a question"; LESSONS.md "Every TLS method, QUIC in batches, and many transfers on one thread (2026-12-24, M1 Max)" -->

## 2. Where the time goes

### 2.1 Four costs

A transfer costs four things, and which one dominates decides what is worth doing.

- **System calls.** Each crosses into the kernel, takes the socket's lock, and comes back. For a large TCP receive the
  kernel's copy is most of it, so larger calls help up to the point where the data no longer fits in cache.
- **Wake-ups.** A thread that waits has to be scheduled again when data comes. It costs the whole machine more than the
  thread: on TCP every small read also sends an acknowledgement, which wakes the sender's side.
- **Memory.** The first touch of a byte that isn't in cache is expensive. Later touches are cheap if they come soon. So
  reusing one small buffer beats having a large one.
- **The work proper**: decryption, checksums, parsing. AES-GCM runs at several GB/s on one core, so with TLS it is
  comparable with the kernel's part.

These are some of the kernel's own prices on an M3 Ultra, each measured by a C program that does nothing else. A core
does about four thousand cycles in a microsecond, so the right column is the one to hold in mind when a loop asks the
kernel a question for every packet:

| Call | Time |
|---|--:|
| Enter the kernel and come back (`getppid`) | 72 ns |
| `recv` with `MSG_DONTWAIT`, and nothing there | 188 ns |
| `kevent`, and a socket is ready | 189 ns |
| `poll`, and a socket is ready | 386 ns |
| `setsockopt`, one option | 208 ns |
| Receive a datagram of 1,200 bytes that's there | 542 ns |
| Send a datagram of 1,200 bytes | 4,553 ns |
| Wake another thread and be woken by it | 3,488 ns |
| Connect a TCP socket over loopback and accept it | 39,781 ns |

<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/sys-calls.tsv (getppid; recv: nothing there; kevent: a socket is ready; poll: a socket is ready; setsockopt SO_RCVBUF; udp: recv, send connected; thread: wake another, be woken; tcp: connect + accept), summary.tsv (clock 3.92 GHz); what each row does: Tools/probes/sys.c -->

Entering the kernel is the smallest item in the list. What costs is the work behind the door (a packet sent is 4.6 µs)
and going to sleep: two wake-ups, one there and one back, cost what 18 questions would have. That's why the sections
that follow are about waiting less often and moving more each time, and not about saving a call here and there.

Once the obvious was done, the kernel's share was what remained. In profiles of swurl on an M1 Max, `sendto`, the call
that sends, was 40% of an HTTP/2 upload, and `recvfrom`, the one that receives, 53% of a download before receives were
batched. Parsing HTTP doesn't show in either.
<!-- src: HTTPBytes/WRITEUP.md "What's left is the kernel's"; 3,488 / 189 = 18.5 -->

**Measure the processor, not only the clock.** On loopback both ends and the kernel share the machine, so a faster
client may only make the server the bottleneck. Processor time, instructions, and system calls say what the program
costs. They also say what it costs on a network slower than itself, where the wall clock says nothing.

### 2.2 What a system call is, seen from Swift

A program can't touch the network itself. It asks the kernel, and a **system call** is how: the program puts a few
numbers and addresses into registers and executes one special instruction. The processor goes on in the kernel, which
checks what it was given, does the work or puts the thread to sleep until it can, and comes back with one number.

In Swift this looks like any other function. `import Darwin` brings in the C library's declarations, and
`recv(descriptor, address, count, flags)` compiles to a direct call of the C function, which makes the system call. All
of them share four habits, and the code around each call follows from those:

- **A socket or file is a number**, its **descriptor**: an index into a table that the kernel keeps for the program.
  It's an `Int32` in Swift, and it means nothing by itself. Once closed, the number may go to the next thing that is
  opened. That is why one `~Copyable` value owns each one, and why closed ones need the care of §4.6.
- **The answer is a count, or -1.** The reason for a -1 is in `errno`, which the next call that fails overwrites. So
  it's read at once, before anything else is called, and saved if something has to be closed first.
- **Memory is passed as an address and a size, and only for the call.** The kernel copies what it needs before it
  returns, and keeps no address. So a buffer only has to stay where it is until then, which is what a closure such as
  `withUnsafeBytes` promises. The size comes from the same span as the address.
- **A call that has nothing to do yet blocks**: the thread sleeps until there is something. A socket can be made
  **non-blocking**. Then the call fails at once with `EAGAIN`, which means "not now" and isn't an error. The flag
  `MSG_DONTWAIT` asks for that in one receive or send only.

So nearly every use of a call has three outcomes besides success, and one `switch` for them:

```swift
if count >= 0 { return count }
switch errno {
case EINTR: continue                 // a signal came first: ask again
case EAGAIN: …                       // nothing there, or no room: wait, then ask again
case let error: throw .system(error) // the real thing, as a typed error
}
```

**The names in a profile differ a little.** `recv` and `send` are C functions over the system calls `recvfrom` and
`sendto`, which can also name an address. Tools that count system calls show those names, and so do the figures here
that come from them.

### 2.3 What Swift adds to a system call

Nothing that shows, if the wrapper is written for that. Swift calls C functions directly, and C structures such as
`kevent`, `iovec`, and `msghdr` (§3.4) have the same layout in both languages, so there's nothing to convert. What can
cost something is the Swift around the call. BytesSockets keeps each of these away from it:

| What could cost | What is done instead |
|---|---|
| A closure for a buffer's address, allocated or called through a pointer | Closures that don't escape, so they live on the stack. The generic functions that take them can be compiled into the module that calls them |
| A class with a reference count around each descriptor | `~Copyable` structs: one owner, and a `deinit` that closes the descriptor |
| An array of `iovec` or `msghdr` made for each call | Made once and kept with the buffers, or a tuple or `InlineArray` in place |
| An error thrown for "nothing there yet" | The call's own count comes back, and `errno` is looked at only when it's negative. What does throw has a typed error, which needs no box, and at most four words, which fit in registers. A fifth word made every function on the way move the error through memory, thrown or not: 1% more instructions to read a response |
| Copying bytes to hand them on | Spans: an address and a length that the compiler won't let outlive the buffer |
| Looking for the time | `now()` reads the clock without a system call, in 9 ns |

This is the whole of a receive, for any buffer:

```swift
mutating func receive(from descriptor: Int32, atMost byteCount: Int? = nil, _ flags: Int32 = 0) -> Int {
    var result = 0
    withFreeCapacity(byteCount: byteCount) { span, written in
        // Unsafe: `recv` writes at most the span's size into it. Safe: that's the size it's given.
        result = span.withUnsafeMutableBytes { unsafe recv(descriptor, $0.baseAddress!, $0.count, flags) }
        written = Swift.max(result, 0)
    }
    return result
}
```

The kernel writes straight into the free end of the buffer. The buffer learns how many bytes are new, and nothing is
copied or allocated.

**Unsafe code stays at the call.** The kernel takes addresses, so somebody has to pass them. BytesSockets does it in the
line that makes the call. With Swift's strict memory safety each such line says `unsafe`, and a comment beside it says
why it's sound: usually that the count passed is the span's own. Callers see spans, counts, and descriptors.

**The compiler checks what C programs get wrong.** `unread`, the bytes waiting in a buffer, is a span that borrows the
buffer. While it's in use, code that would receive into the buffer, grow it, or let it go doesn't compile. This costs
nothing when the program runs. It's what makes parsing in the receive buffer (§5.2) practical, because otherwise a
careful programmer makes a copy. One place needs a rule in its stead: output that is gathered and written later keeps
addresses past the borrow.

**Some calls aren't in Swift's view of the system.** `recvmsg_x` and `sendmsg_x` (§3.5) are in no public header, so
they're looked up by name once. `FIONBIO` is a C macro that Swift doesn't import. Its value is written out, which makes
a socket non-blocking in one `ioctl` where `fcntl` needs two calls, one to read the flags and one to write them.

How little is left can be counted. A thousand pings that swing sends and gets back in memory, without the kernel, take
4.0 million instructions: 4,000 each, and no allocation. With the kernel's part, sending one over loopback and reading
its answer takes some twenty times that (§12.3).
<!-- src: Bytes/Sources/BytesSockets/*.swift (SocketCalls.swift receive(from:atMost:_:), SocketOptions.setNonblocking, DatagramBatch.systemCall); Bytes/Sources/Bytes/Buffers.swift; clock 8.7 ns: Tools/probes/results/M3-Ultra-2026-12-30/sys-calls.tsv; swing/RESULTS.md "Gates" (4.0 M for 1,000 packets, 0 mallocs) and 2026-12-31 (128 M for 1,001 packets, 42.2 M for one: 86 K each more); LESSONS.md "A socket for the next connection" -->

## 3. Sockets, from the start

`URLSession` takes a request and gives back a response. Between the two it looks up a name, opens a connection,
encrypts, speaks HTTP, and waits, and it shows none of that. This part goes down to where the bytes enter and leave a
program. It starts with the APIs that macOS has at each level, then takes the lowest one apart.

### 3.1 The APIs, from the top down

macOS has seven ways to reach a network. They differ in what you hold (a request, a connection, a number), in who waits,
and in which **network stack** they use, the code that turns bytes into TCP segments or UDP datagrams and back. The
kernel has one, and programs reach it through **BSD sockets**, the interface that Unix has had since the 1980s. Apple's
Network framework has a second one, which runs in the program's own process (the "user-space networking" of Apple's
talks) and shares packets with the kernel instead of calling it for each.

In the table, look at the third column. Everything that says "the kernel's" is a layer over the calls that §3.3 to §3.6
explain.

| API | You hold | Network stack | Who waits | What it gives |
|---|---|---|---|---|
| `URLSession` | a request or a task | Network framework's | the system; you get an `await` or a callback | HTTP/1.1 to HTTP/3, TLS, cookies, caches, proxies, credentials, downloads that go on without the app |
| Network framework: `NWConnection`, and `NetworkConnection` in Swift since macOS 26 | a connection | its own, in the process | the system; callbacks on a Dispatch queue, or `await` | TCP, UDP, TLS, and QUIC; names, races between addresses, changes of network, proxies |
| `CFStream`, `NSStream`, `CFSocket` | a stream with a delegate or callback | the kernel's, for `CFSocket` | a run loop | the older APIs; Apple has marked the first two to be deprecated |
| SwiftNIO | a channel, with handlers in a pipeline | the kernel's, or Network framework's with another package | its event loop, a thread with a kqueue | the same code on Linux, and protocol libraries for servers |
| `DispatchIO` | a channel on a descriptor | the kernel's | Dispatch; it reads and writes for you and hands over its own buffers | pieces of a file or stream, as blocks |
| Dispatch sources | a descriptor and a handler | the kernel's | Dispatch, with a kqueue of its own | "this can be read", on a queue |
| BSD sockets | a descriptor | the kernel's | your thread, in whatever call you choose | bytes, and all the decisions |

<!-- src: Apple TN3151 "Choosing the right networking API" (https://developer.apple.com/documentation/technotes/tn3151-choosing-the-right-networking-api; CFSocketStream "marked as to-be-deprecated in 2021", NSStream "on the same deprecation path", CFSocket "the same limitations as BSD Sockets"); WWDC18 session 715 (https://developer.apple.com/videos/play/wwdc2018/715/: "URLSession is built on top of something we call Network.framework", "the same high-performance user-space networking stack used by URLSession", a memory-mapped region for packets); WWDC25 session 250 (https://developer.apple.com/videos/play/wwdc2025/250/: NetworkConnection new in macOS 26, async send and receive); SwiftNIO README (https://github.com/apple/swift-nio: selector kqueue or epoll, a thread for each SelectableEventLoop) and swift-nio-transport-services README (https://github.com/apple/swift-nio-transport-services: Network.framework and Dispatch); libdispatch src/event/event.c (_dispatch_source_type_read: EVFILT_READ) and src/io.c (dispatch_source_create of DISPATCH_SOURCE_TYPE_READ, O_NONBLOCK, posix_memalign, read) -->

Apple's own advice is clear: `URLSession` for HTTP, and Network framework for anything else, with BSD sockets for code
that has to run elsewhere or needs what the framework lacks.
([TN3151](https://developer.apple.com/documentation/technotes/tn3151-choosing-the-right-networking-api) goes through the
cases.) For an app that is right. The framework follows a laptop from one network to another, asks the system's proxies,
and its stack saves copies and trips into the kernel. In a demonstration at WWDC 2018 it received video over UDP with
30% less overhead than sockets.
<!-- src: TN3151 ("Foundation's URL loading system", "Network framework is by far the best choice. BSD Sockets is an acceptable choice if you have compatibility constraints"); WWDC18 session 715, the UDP video demo ("it's 30 percent less overhead that we're viewing on the receiver side only") -->

Our programs use BSD sockets all the same, for these reasons:

- **The caller decides when the kernel is asked, and for how much.** Most of what this page measures comes from that: a
  wait that ends only when 64 KB are there, eight pieces of memory in one receive, 64 datagrams in one call. Above the
  sockets these decisions are made for you.
- **Bytes land where they're used.** The kernel writes into the memory that the parser or the cipher reads. An API that
  hands over buffers of its own adds a copy, or a reference count for each.
- **The protocols are ours.** TLS and QUIC run in Bytes, so there's nothing left for the framework to do but carry
  bytes.
- **Each thing can be measured.** A system call shows in a trace, with its arguments and its time.

What a whole client costs can be compared. For one message of 16 bytes there and back over a WebSocket, swurl's blocking
client takes 6.4 µs of processor time and two system calls, libcurl 7.8 µs and four, SwiftNIO 9.6 µs and three, and
`URLSession` 58 µs and 22. That isn't the price of the APIs alone, since each of these does other things too. But it
shows what there is to gain for a program that lives from small messages.
<!-- src: WebSocketComparison/RESULTS.md "Clients, 2026-12-31", 16 B one at a time: swurl, blocking 6,383 ns, 2.00 calls; libcurl 7,820, 4.00; SwiftNIO 9,604, 3.00; URLSession 58,111, 22.5 -->

The price is everything in the last column of the table that we had to write or do without. swurl has a resolver, a race
between addresses, and connections that are kept (§11). It doesn't follow a change of network, and it asks only for the
proxies it's told of.

### 3.2 What a socket is in the kernel

A **socket** is one end of a conversation, and it lives in the kernel. What a program has is a descriptor, and four
things hang on it in a row:

1. The **descriptor** is an index into the process's table of open files.
2. The entry points at an **open file**, which counts who uses it. A copy of a descriptor, or a child process that
   inherited it, points at the same one. The socket goes when the last of them is closed.
3. The open file points at the **socket** proper: its type, its options, its state (connecting, connected, no more to
   come), and the last error.
4. The socket points at a **protocol control block**, which is TCP's or UDP's own: the two addresses and ports, and for
   TCP everything about what has been sent, acknowledged, and allowed.

The socket also has two buffers, and nearly everything a program notices of a network happens in them. What arrives goes
into the **receive buffer** and waits there until the program takes it. What the program sends goes into the **send
buffer** and stays until the other side has acknowledged it, since it may have to be sent again. These are the fields of
such a buffer that matter for what follows, by their names in Apple's published kernel source:

| Field | What it says | Who looks at it |
|---|---|---|
| `sb_cc` | how many bytes are in the buffer | every wait, to tell whether there's something to read |
| `sb_hiwat` | how many it may hold, the **high-water mark** | TCP, to tell the sender how much more may come |
| `sb_lowat` | how many make it worth waking somebody, the **low-water mark**: 1 for receiving, unless told otherwise | every wait |
| `sb_mb` | the bytes themselves, as a chain of the kernel's packet buffers (**mbufs**) | `recv`, which copies out of them |
| `sb_sel` | who wants to hear of changes, with a list of kqueues' entries | the code that wakes (§4.3) |

<!-- src: XNU, https://github.com/apple-oss-distributions/xnu (main, read 2026-12-31): bsd/sys/socketvar.h struct sockbuf (sb_cc, sb_hiwat, sb_lowat, sb_mb, sb_sel); bsd/kern/uipc_socket2.c soreserve (sb_lowat = 1 for so_rcv); `man 2 close` ("per-process object reference table", last reference) -->

**The receive buffer is TCP's brake.** With every acknowledgement TCP tells the other side how much room is left, the
**receive window**. A program that stops reading fills its buffer, the window closes, and the sender stops, without
anybody losing a byte. UDP has no such thing: a datagram that finds the buffer full is dropped.

**The kernel sizes the buffers by itself.** On this system a TCP socket starts with 128 KB each way, and the kernel lets
both grow up to 4 MB when it sees that a connection needs it. A UDP socket may hold 768 KB. `SO_RCVBUF` and `SO_SNDBUF`
fix a size by hand, which turns that off (§6.4).
<!-- src: sysctl on the M3 Ultra, macOS 27.3.1: net.inet.tcp.recvspace and sendspace 131072, autorcvbufmax and autosndbufmax 4194304, net.inet.udp.recvspace 786896; XNU bsd/netinet/tcp_input.c (tcp_do_autorcvbuf, SB_AUTOSIZE), bsd/netinet/udp_usrreq.c -->

(The kernel's source is public, and the names and steps here are from it. Apple publishes it some time after a release,
so a detail may differ from the system you run.)

### 3.3 The life of a TCP connection

**TCP** gives two programs a stream of bytes in each direction: in order, without gaps, and without borders. A server
waits for connections and a client makes one. This is the whole life of one, with the calls of both sides and what
travels between them:

| | Client | Server | On the way |
|---|---|---|---|
| 1 | | `socket`, `bind` to a port, `listen` | nothing |
| 2 | `socket`, `connect` | | SYN: "I'd like to talk, and I count from here" |
| 3 | (`connect` waits) | (the kernel answers by itself) | SYN-ACK, then the client's ACK |
| 4 | `connect` returns | `accept` returns a new socket | nothing |
| 5 | `send` | `recv` | segments of data, and acknowledgements back |
| 6 | `recv` | `send` | the same, the other way |
| 7 | `shutdown(SHUT_WR)` | `recv` returns 0 | FIN: "nothing more from me" |
| 8 | `recv` returns 0 | `close` | FIN from the server |
| 9 | `close` | | nothing |

<!-- src: man 2 socket, bind, listen, accept, connect, shutdown, recv, close on macOS 27.3 ("For TCP sockets, the return value 0 means the peer has closed its half side of the connection"); RFC 9293 https://www.rfc-editor.org/rfc/rfc9293 sections 3.5, 3.6 (handshake, half close) -->

Three things in it surprise whoever has only used `URLSession`.

**A listening socket never carries data.** It has two queues: connections whose handshake is under way, and those that
are ready. The kernel shakes hands on its own, while the program may be busy elsewhere. `accept` takes the next one
that's ready, and gives it a descriptor of its own. `listen` says how many may queue up, and macOS allows at most 128.
<!-- src: XNU bsd/kern/uipc_socket2.c, comment over soisconnecting (so_incomp, so_comp) and soisconnected; man 2 listen, BUGS ("The backlog is currently limited (silently) to 128"); sysctl kern.ipc.somaxconn 128 -->

**Sent isn't arrived.** `send` copies the bytes into the send buffer and returns. TCP cuts them into segments as large
as the path takes, sends as many as the window and the network allow, and keeps each until it's acknowledged. So the
success of a `send` only means that the kernel has the bytes. Whether the other program ever read them, only that
program can say.

**The two directions end apart.** `shutdown` with `SHUT_WR` sends the end of our direction, and we can go on receiving.
The other side's `recv` then returns 0, which is how a stream says that it's over. `close` ends both, and throws away
what wasn't read yet.

These are the calls that make and end a connection, and how each is made from Swift:

| Call | What it does | How Swift makes it |
|---|---|---|
| `getaddrinfo` | Finds a name's addresses. A library function, not a system call: it asks the system's resolver and blocks until that answers | On a thread that can be left behind. When it's done, the thread closes its end of a pipe, which wakes whoever waits. The C list is copied into `SocketAddress` values and freed (§11) |
| `socket` | Makes a socket and returns its descriptor: `SOCK_STREAM` for TCP, `SOCK_DGRAM` for UDP | Through `Descriptors.openSocket`, which also marks it to be closed in programs that this one starts (`FD_CLOEXEC`). The descriptor goes into the value that will close it |
| `setsockopt`, `getsockopt` | Set and read one option of a socket: a level, a name, and a value by address and size | Through `SocketOptions`, which takes an `Int32` for the options that are a C `int`, and the value's own size for all others (§13) |
| `ioctl`, `fcntl` | Change how a descriptor behaves. Here, whether its calls block, and whether a started program gets it | One `ioctl` with `FIONBIO` (§2.3). One `fcntl` with `F_SETFD` for each new socket, accepted socket, or pipe's end, since macOS has no flag for it in `socket` or `accept`. A child process that had the socket too would keep the connection open after it's closed here |
| `connect` | TCP: starts the handshake and blocks until it's over. On a non-blocking socket it returns `EINPROGRESS`, and the socket becomes writable when it's over. UDP: sends nothing, and only fixes the other end (§3.5) | `SocketAddress` holds a `sockaddr_storage`, which has room for any kind of address, and lends it as the `sockaddr` that C wants. How a non-blocking one ended is asked with the option `SO_ERROR` |
| `connectx` | macOS' own: `bind` and `connect` in one call, by a chosen interface if need be, and the first bytes along with it | Not used here. With the flag that says that the data may arrive twice without harm, it sends them in the first packet (**TCP fast open**), if the server takes part |
| `bind`, `listen`, `accept` | A server's side: take a port, let connections queue up there, and take the next one as a new descriptor | swerf's server, through `Descriptors.acceptSocket`. The listening socket is watched like any other (§4.4) |
| `shutdown` | Says that nothing more will be sent, while receiving goes on | swerf, at the end of a stream |
| `close` | Gives the descriptor back, and with the last one the socket | In a `deinit`, so it can't be forgotten or done twice. A `deinit` can't report a failure. For a file, where a failure means lost data, swurl closes by hand and looks at the result |

<!-- src: man 2 connectx (bind+connect, CONNECT_DATA_IDEMPOTENT, RFC 7413); Bytes/Sources/BytesSockets (NameLookup, BlockingCall, SocketAddress, SocketOptions, Descriptors); swurl ConnectionRace.swift, Connection.swift (open, finishConnecting), SwurlCommand/Output.swift (succeed); swerf/Sources/SwerfCore/Server.swift, Sockets.swift; man 2 connect, close -->

### 3.4 Receiving and sending, call by call

There are four ways to receive and five to send, and they differ in two questions only: does the data lie in one piece
or in several, and is there something to say or learn besides the bytes? A list of pieces is an array of **`iovec`**s,
each an address and a length. What goes beside the bytes (an address, flags, a time) is in a **`msghdr`**, which also
points at such a list.

| Call | What it does | How Swift makes it |
|---|---|---|
| `recv` (or `read`) | Copies what has arrived into one buffer, up to its size, and blocks if there's nothing. For TCP, 0 means that the other end has finished; for UDP, one call is one datagram | Into the free end of a `ByteBuffer` (§2.3). With `MSG_PEEK` it looks without taking anything, which shows whether an idle connection is still silent (§11) |
| `readv` | The same into a list of buffers, filled one after the other | swerf: a list made once, which names the same 64 KB eight times (§5.2) |
| `recvmsg` | One datagram, and what the kernel knows about it: who sent it, when it came | `DatagramReceiver`, for swing: a `msghdr` on the stack that points at memory made once |
| `recvmsg_x` | Many datagrams, one for each message in an array | `DatagramBatch` (§7) |
| `send` (or `write`) | Copies one buffer into the socket's own and returns how many bytes it took. If there's no room, a blocking socket waits for it, and a non-blocking one takes a part or fails with `EAGAIN` | From a span, with `MSG_NOSIGNAL` (§6.2) |
| `sendmsg`, `writev` | The same for a list of pieces. `writev` takes the list alone and works on files too; `sendmsg` wraps it in a `msghdr` and takes flags | The list is a tuple, an `InlineArray`, or memory made once, never a new array (§5.2, §6.1) |
| `sendfile` | Sends part of a file over a socket. The kernel reads the file itself, and nothing passes through the program | The length goes in and comes back in the same variable, passed with `&`. What was sent is there even if the call failed, so it's looked at before `errno` |
| `sendmsg_x` | Many datagrams in one call | `DatagramBatch` (§7) |

<!-- src: man 2 recv, send, writev, sendfile; Bytes/Sources/BytesSockets (SocketCalls, DatagramReceiver, DatagramBatch); swerf ReceiveBytes.swift, SendBytes.swift; swurl Connection.swift (sendPlainly, sendFile, isQuiet), SwurlCommand/Output.swift (flush) -->

**A receive gives what's there, not what was asked for.** With 100 bytes in the buffer, a `recv` with room for 64 KB
returns 100 at once. So the size of a receive is decided by when it's called, and a loop that's called for every packet
makes small receives, however large its buffer is. That one fact is behind most of §4.

**A list of pieces is plain memory.** An `iovec` is 16 bytes. This is the list for a request's head and body, and
there's nothing in it for Swift to allocate or free:

```swift
var vectors = (
    unsafe iovec(iov_base: UnsafeMutableRawPointer(mutating: head.baseAddress), iov_len: head.count),
    unsafe iovec(iov_base: UnsafeMutableRawPointer(mutating: body.baseAddress), iov_len: body.count)
)
// … a msghdr that points at the two, then
return unsafe sendmsg(descriptor, &message, flags)
```

`UnsafeMutableRawPointer(mutating:)` is there because C has one `iovec` for reading and writing. `sendmsg` only reads.
<!-- src: Bytes/Sources/BytesSockets/SocketCalls.swift send(_:_:to:_:) -->

Two more system calls belong to a transfer, though they know nothing of networks: `mmap` gives the process new pages,
zeroed, each made when it's first touched, and `munmap` gives them back to the kernel at once. `ByteBuffer` uses them
for more than 256 KB (§5.4).

**Two that look like system calls and aren't.** `now()` calls `clock_gettime_nsec_np`, which works the time out from the
processor's own counter without entering the kernel. That is why code here may ask for it often. And `dlsym`, which
finds `recvmsg_x` and `sendmsg_x` by name, is a lookup in the libraries that are already loaded. It returns an address,
which is cast to a Swift function type with C's calling convention, and from then on a call through it costs what any
call through a pointer costs.
<!-- src: Bytes/Sources/BytesSockets/Clock.swift, DatagramBatch.swift systemCall; Bytes/Sources/Bytes/BufferMemory.swift -->

### 3.5 Datagrams

**UDP** carries packets and promises nothing: a datagram arrives whole or not at all, and two may change places. There's
no handshake, so a UDP socket is ready as soon as it exists. `sendto` names the receiver with every datagram, and
`recvfrom` says who sent each. One such socket can talk to any number of others.

**A UDP socket can be connected too**, and then `connect` sends nothing. It fixes the other end, which changes three
things. A send needs no address, so the kernel looks up the route once and not for each packet. Only that peer's
datagrams are let in. And errors come back: if nobody listens at the other end, the next call fails with `ECONNREFUSED`,
where an unconnected socket hears nothing. Connecting pays for itself after two or three packets:

| UDP on an M3 Ultra, 1,200 bytes | Time |
|---|--:|
| Make a socket, connect it, and close it | 9.3 µs |
| Send on a connected socket (`send`) | 4.6 µs |
| Send on one that isn't (`sendto`) | 7.5 µs |
| Each datagram of a batch of 32, sent by `sendmsg_x` | 4.0 µs |
| Receive one (`recv`) | 0.54 µs |
| Each datagram of a batch of 32, received by `recvmsg_x` | 0.41 µs |

<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/sys-calls.tsv, summary.tsv ("a UDP socket: make, connect, close" 9.3 µs); man 2 connect (datagram sockets); connect 6.1 µs / (7.5 − 4.6) = 2.1 packets -->

**`recvmsg_x` and `sendmsg_x` take an array of messages**, each a `msghdr` with one more field for the size of its
datagram. They're declared in the kernel's private headers, with the note that they may change. §7 has how we use them,
and what happens where they're missing.
<!-- src: XNU bsd/sys/socket_private.h (struct msghdr_x, recvmsg_x, sendmsg_x: "NOTE: This a private system call, the API is subject to change") -->

### 3.6 When a call would wait

A `recv` on an empty buffer, a `send` into a full one, an `accept` without a caller, and a `connect` whose handshake is
under way have nothing to return yet. What happens then is the socket's choice:

- A **blocking** socket, which every new one is, puts the thread to sleep in the call. That's the cheapest wait there is
  for a thread that has nothing else to do: the call that waits is the call that gets the data.
- A **non-blocking** one fails at once, with `EAGAIN` for receiving and sending, and `EINPROGRESS` for connecting. The
  thread can go on to something else, and needs another way to hear when it's worth trying again. That is the subject of
  §4.

Non-blocking sends also take parts. With room for 20 KB and 64 KB to send, `send` returns 20,480, and the rest is the
caller's to keep and send later.

A connect under way is asked about in two steps. When the handshake is over, well or badly, the socket becomes writable.
Then the option `SO_ERROR` says which of the two it was.
<!-- src: man 2 recv, send ([EAGAIN]), man 2 connect, man 4 tcp "Non-blocking connect"; XNU bsd/kern/uipc_syscalls.c connectit (SS_NBIO and SS_ISCONNECTING: EINPROGRESS) -->

### 3.7 The options that matter

A socket has dozens of options, and most programs should leave nearly all alone. These are the ones that our programs
set, or that you'll meet in others' code. The last column says what we do with each, and it's often nothing:

| Option | What it changes | Here |
|---|---|---|
| `TCP_NODELAY` | By default TCP holds a small piece back while earlier data isn't acknowledged, to send it together with what follows (**Nagle's algorithm**). On, every piece leaves at once | On for uploads in more than one call, WebSockets, and swerf's control connection |
| `TCP_NOTSENT_LOWAT` | "There's room to send" is told only once less than so many bytes wait unsent, so that what's queued isn't old by the time it goes | Not set: our senders write what they have |
| `SO_RCVLOWAT` | The receive buffer's low-water mark (§3.2): blocking receives and all waits end only once so many bytes are there | Not set. `NOTE_LOWAT` does it for one wait (§4.8) |
| `SO_RCVBUF`, `SO_SNDBUF` | Fix a buffer's size, and turn the kernel's own sizing off | Only for QUIC's receiving, 4 MB (§6.4) |
| `SO_NOSIGPIPE` | Writing to a connection that's gone gives `EPIPE` instead of ending the process with a signal. Apple's own | Where `MSG_NOSIGNAL` can't be given with the call (§6.2) |
| `SO_REUSEADDR` | A server can take its port again at once, though connections of its last run are still winding down | swerf's server |
| `SO_REUSEPORT` | Several sockets may take one port. macOS documents it for multicast and broadcast, where each gets every datagram | Not used |
| `TCP_FASTOPEN` | Lets a server take data in a connection's first packet | Not used |
| `TCP_ENABLE_ECN` | Routers may mark a packet instead of dropping it (**explicit congestion notification**), and TCP slows down as if it had been lost | The system's default |
| `IP_DONTFRAG` | A datagram too large for the path is refused or dropped, not cut into pieces | On request, in swerf and swing, as iperf3 and ping have it |
| `IP_TOS`, `IPV6_TCLASS` | A byte in each packet's header that asks routers for a kind of service (**DSCP**), such as low delay | `SocketOptions.setTrafficClass`; names such as `AF11` or `EF` through `DifferentiatedServices` |

<!-- src: man 4 tcp, man 2 setsockopt, man 4 ip (macOS 27.3); SDK netinet/in.h IP_DONTFRAG, netinet/tcp.h; swurl Connection.swift prepareToUpload, WebSocketConnecting.swift, WebSocketLoop.swift, QUICSession.swift prepare; swerf ControlConnection.swift, Sockets.swift (listen, IP_DONTFRAG); swing EchoSocket.swift; BytesSockets SocketOptions.swift setTrafficClass, DifferentiatedServices.swift -->

### 3.8 What Linux has and macOS doesn't

Much of what's written about fast sockets is about Linux. Some of it has a counterpart on a Mac under another name, and
some has none:

| On Linux | What it does | On macOS |
|---|---|---|
| `epoll` | Waits for many sockets, with a list kept in the kernel | `kqueue`, which also takes its changes in the same call and waits for timers, signals, and processes |
| `io_uring` | The program writes requests into memory that it shares with the kernel, and reads results from there, with few system calls | Nothing for sockets. Network framework shares packets with the kernel in a similar way |
| `recvmmsg`, `sendmmsg` | Many datagrams in one call | `recvmsg_x`, `sendmsg_x`, private (§3.5) |
| `UDP_SEGMENT`, `UDP_GRO` | One large block that the kernel or the network card cuts into datagrams, and the reverse | Nothing that a program can use |
| `MSG_ZEROCOPY` | Sends from the program's own pages without copying them, and says later when they're free again. Worth it above about 10 KB | Nothing; for files there is `sendfile` |
| `SO_REUSEPORT` | Spreads new connections or datagrams over several sockets on one port, one for each thread | The option exists, but spreads nothing by its documentation. A server accepts in one thread and hands connections on |
| `SOCK_CLOEXEC`, `accept4` | A new descriptor that started programs don't get, in one call | A second call for each (§3.3) |

<!-- src: epoll(7), socket(7) SO_REUSEPORT, recvmmsg(2) (https://man7.org/linux/man-pages/, read in the man-pages repository https://github.com/mkerrisk/man-pages); io_uring(7) (https://github.com/axboe/liburing/blob/master/man/io_uring.7); https://docs.kernel.org/networking/msg_zerocopy.html ("generally only effective at writes over around 10 KB"); https://github.com/torvalds/linux/blob/master/include/uapi/linux/udp.h (UDP_SEGMENT, UDP_GRO); man 2 setsockopt (macOS) SO_REUSEPORT; BytesSockets Descriptors.swift, DatagramBatch.swift -->

## 4. Waiting

A program spends most of a transfer waiting, since a network is slow beside a processor. How it waits decides how often
it wakes, and each wake-up brings a round of system calls with it. This part begins with the ways a Mac has to wait and
takes the best of them, kqueue, apart: what the kernel keeps for it, and what happens from a packet's arrival to the
thread that runs again. §4.7 to §4.10 are what Bytes makes of it.

### 4.1 The ways to wait

With one socket and nothing else to do, a thread can wait in `recv` itself (§3.6). With two sockets it can't: while it
sleeps in one's `recv`, the other's bytes lie there. It could have a thread for each, which is how many servers began,
and a thousand connections are then a thousand threads. Or it asks the kernel about all of them at once. macOS has four
calls for that:

| Call | What it does | Here |
|---|---|---|
| `select` | The oldest: a set of bits, one for each descriptor below 1,024. The kernel looks at each, and the answer overwrites the question | In `waitUntilReadable`, for waits where a named pipe may be among them: the others don't hear what's written to one while they wait (§13) |
| `poll` | The same with an array of descriptors in place of bits, so their numbers don't matter. Its time limit is in whole milliseconds | For a few sockets: one as a local value, two as a tuple on the stack, the attempts of a race as an array. `waitUntilReady` turns a deadline into the time that's left, rounded up so that it never wakes early, and asks again after a signal |
| `kqueue`, `kevent` | The kernel keeps the list of what's watched. A call passes only what changes, and gets back only what happened | `EventQueue` and `SocketGathering`, for loops |
| Dispatch sources | A handler that runs on a queue when a descriptor is ready. Underneath is a kqueue that Dispatch's threads wait in | Not used: a handler for each event means a hop to another thread |

<!-- src: man 2 select (FD_SETSIZE), poll, kqueue; Bytes/Sources/BytesSockets/SocketOptions.swift, Deadline.swift pollTimeout, waitUntilReady/waitUntilReadable; libdispatch src/event/event_kevent.c (_dispatch_kq_poll: kevent_qos, kevent_id), src/event/event.c; LESSONS.md on named pipes -->

The difference between the first two and the third is who remembers. `select` and `poll` are told everything in every
call, and the kernel has to look at each socket: with 1,000 connections of which one has something to say, 999 are
looked at for nothing, each time. A kqueue is told once. After that, a call costs by what happened, not by what's
watched.

`kevent` has two siblings. `kevent64` has the same fields at 64 bits whatever the process is, and takes flags.
`kevent_qos` adds a priority for each event, and is what Dispatch uses; it has a manual page but isn't in the public
headers.

**Asking without waiting has a trap.** A `kevent` with a time limit of zero seems to be the way to ask whether something
is there. When nothing is, it takes 12.2 µs on an M3 Ultra, and `poll` takes 7.8. Apple's source shows why: a limit of
zero is a deadline like any other, so the thread gets ready to sleep, asks the scheduler, and is told that its time is
up. `kevent64` with the flag `KEVENT_FLAG_IMMEDIATE` returns before that, in 0.14 µs, and so does `recv` with
`MSG_DONTWAIT`, in 0.19. If something *is* ready they all take less than half a microsecond.
<!-- src: Tools/probes/results/M3-Ultra-2026-12-30/sys-calls.tsv (kevent: nothing ready 12,199; poll: nothing ready 7,771; kevent64: nothing ready, told not to wait 139; recv: nothing there 188; a socket is ready 189, 386); XNU bsd/kern/kern_event.c kevent_legacy_get_deadline, kqueue_scan (only KEVENT_FLAG_IMMEDIATE returns before assert_wait_deadline and thread_block); Tools/probes/README.md -->

### 4.2 kqueue: a list that the kernel keeps

`kqueue()` makes a queue and returns a descriptor for it. Everything else is one call, `kevent`, which takes three
things: a list of changes ("tell me when socket 5 can be read"), room for events, and a time limit. It makes the
changes, waits until something happens, writes what happened into the room, and returns how many events there are.

Changes and events have the same form, a structure of 32 bytes:

| Field | In a change | In an event |
|---|---|---|
| `ident` | what to watch: for a socket, its descriptor | the same |
| `filter` | what about it: `EVFILT_READ`, `EVFILT_WRITE`, and others for timers, signals, processes, and files | the same |
| `flags` | what to do: `EV_ADD`, `EV_DELETE`, and how often to tell (§4.5) | `EV_EOF` at the end of a stream, `EV_ERROR` if a change couldn't be made |
| `fflags` | details for the filter, such as `NOTE_LOWAT` | for sockets, the error that ended them |
| `data` | a number for the filter: with `NOTE_LOWAT`, how many bytes | how many bytes are there, or how much room |
| `udata` | anything; the kernel doesn't look at it | the same, unchanged |

<!-- src: man 2 kqueue (macOS 27.3), DESCRIPTION and the structure of struct kevent; XNU bsd/sys/event.h -->

For each pair of descriptor and filter the kernel makes a **knote**, its own record of what to watch. A second `EV_ADD`
for the same pair doesn't make another: it changes the one that's there. The knote is the link between a socket and a
queue, and so it hangs in two lists. One belongs to the socket's buffer: `EVFILT_READ` puts it on the receive buffer's
list, and `EVFILT_WRITE` on the send buffer's. The other belongs to the kqueue, and it's on that one only while it has
something to tell.
<!-- src: man 2 kqueue ("An (ident, filter, and optional udata value) tuple can only appear once in a given kqueue"); XNU bsd/kern/uipc_socket.c filt_sorattach (KNOTE_ATTACH(&so->so_rcv.sb_sel.si_note, kn), SB_KNOTE), filt_sowattach (so_snd); bsd/sys/event_private.h struct knote (kn_selnext: klist element; kn_tqe: linkage for tail queue) -->

### 4.3 From the wire to the woken thread

Here a thread waits for socket 5, and three packets of 1,448 bytes come. The figure shows the whole way, and the steps
below it say what the kernel does at each.

<!-- viz: net-arrival -->
**What happens between a packet's arrival and `kevent` returning**

| Step | Where | What happens |
|---|---|---|
| 1. Register and wait | thread → kqueue | `kevent` takes in a change: a knote for socket 5 is attached to its receive buffer's list. Its test is false, since the buffer is empty, and the thread goes to sleep in the kqueue |
| 2. Packets come | interface → TCP | A thread of the kernel takes three packets from the interface and hands them to IP, and then to TCP |
| 3. Into the buffer | TCP → receive buffer | TCP finds the socket by addresses and ports, checks the packets' order, and appends them: 4,344 bytes |
| 4. The list is walked | receive buffer → knote | The buffer has a knote on its list, and its filter is asked: 4,344 ≥ 1, so true |
| 5. Onto the queue | knote → kqueue | The knote goes on the kqueue's own list of what has something to tell |
| 6. The thread wakes | kqueue → thread | The filter is asked once more, the event is written, and `kevent` returns 1: socket 5, read, 4,344 bytes |
| 7. `recv` | receive buffer → thread | The bytes are copied to the program. The knote stays attached, and the next `kevent` finds its test false |
<!-- /viz -->

1. **The change goes in.** The kernel finds the socket behind the descriptor, makes the knote, hangs it on the receive
   buffer's list, and runs the filter once, in case something is there already. If not, the thread sleeps.
2. **A packet comes.** The network card puts it in memory and interrupts a core. Each interface has a thread in the
   kernel for its input, which takes all packets that have come by then and passes them up, through IP to TCP. On
   loopback it's the same thread and the same way, only without the card.
3. **TCP puts it in the buffer.** It finds the protocol control block by the two addresses and ports, checks the packet,
   and if it's the one that's next, appends it to the receive buffer's chain. The bytes aren't copied: the packet's own
   memory becomes a part of the chain.
4. **Whoever is interested is woken.** That may be a thread asleep in `recv`, one in `poll` or `select`, and every knote
   on the buffer's list. For a knote the kernel calls its filter. The read filter's test is short: are there at least as
   many bytes as the low-water mark, or is the stream over, or is there an error?
5. **A knote whose test is true goes on its kqueue's list**, unless it's there already. Only if that list was empty is
   the sleeping thread woken.
6. **The thread runs**, still in the kernel. It goes through the list, and asks each knote's filter again, because
   somebody may have taken the bytes in the meantime; a knote whose test is false now is dropped from the list without a
   word. For the others an event is written. Then `kevent` returns to the program.
7. **`recv` copies the bytes out.** The room that this makes is told to the sender as a larger window.

<!-- src: XNU (https://github.com/apple-oss-distributions/xnu, main, read 2026-12-31): bsd/kern/kern_event.c knote, knote_post, knote_activate, knote_enqueue (wake-up only if the queue was empty), kqfile_wakeup, kqueue_scan, kqueue_process, knote_process ("Validate that it is really still a triggered event"); bsd/kern/uipc_socket.c soo_kqfilter, filt_sorattach, filt_soread_common (sb_cc >= lowwat; SS_CANTRCVMORE; so_error); bsd/kern/uipc_socket2.c sbappendstream, sbcompress (small mbufs are copied together), sorwakeup, sowakeup (selwakeup, sbwakeup, KNOTE); bsd/netinet/tcp_input.c tcp_handle_wakeup, tcp_input; bsd/net/dlil_input.c dlil_input_thread_func, dlil_main_input_thread_func; bsd/netinet/tcp_usrreq.c tcp_usr_rcvd ("solely there to trigger window-updates"). MSS 1,448: 1,500 − 40 − 12 of options -->

(For step 3, very small packets are copied together, so that a byte in each doesn't tie up a whole packet's memory.)
UDP's way is the same from there on, with the sender's address kept beside each datagram.

Two things follow from this that the rest of the page uses.

**The filter looks at the buffer, not at the packet.** Ten packets that come before the thread has run are one event
with all their bytes. So a busy program gets fewer events by itself: the slower it is, the more each one brings.

**A higher mark saves steps 5 and 6.** With `NOTE_LOWAT` and 64 KB, steps 2 to 4 happen for every packet all the
same. But the test stays false until 64 KB are there, so nothing goes on the kqueue's list and no thread wakes. The
wake-up and the calls after it are what costs (§2.1), and that's what is saved.

### 4.4 What an event says

An event tells how things stand with a socket, in a way that saves the next question. What it means depends on the
socket:

| Watched | An event comes when | `data` is | At the end |
|---|---|---|---|
| A connected stream, `EVFILT_READ` | at least the mark's number of bytes are there | how many bytes there are | `EV_EOF` when nothing more will come; `fflags` has the error, or 0 for an orderly end |
| A listening socket, `EVFILT_READ` | a connection is ready to be accepted | how many connections wait | |
| A UDP socket, `EVFILT_READ` | a datagram is there, even an empty one | the bytes of all of them | an error, such as `ECONNREFUSED`, makes it readable too |
| A connected stream, `EVFILT_WRITE` | the send buffer has room for 2,048 bytes or the mark's number | how much room there is | `EV_EOF` when nothing can be sent any more |
| A socket whose connect is under way, `EVFILT_WRITE` | the handshake is over | how much room there is | `EV_EOF`, with the error in `fflags`, if it failed |

<!-- src: XNU bsd/kern/uipc_socket.c filt_soread_common (SO_ACCEPTCONN: so_comp, so_qlen; "0-sized packets need to wake up the kqueue"; EV_EOF, kn_fflags = so_error; "temporary udp error"), filt_sowrite_common (sbspace, socanwrite, sb_lowat); bsd/kern/uipc_socket2.c soreserve (so_snd.sb_lowat = MCLBYTES, 2,048), soisconnected, soisdisconnected; bsd/sys/socketvar.h so_qlen "number of unaccepted connections"; man 2 kqueue, EVFILT_READ and EVFILT_WRITE -->

- **`data` is the size of the next receive.** A loop can have room ready for all that's there. Ours don't, since their
  buffers are large enough anyway.
- **`EV_EOF` doesn't mean that the buffer is empty.** The end may have come right behind the last bytes, and both are
  told in one event. So a program reads until `recv` returns 0, and takes the flag as a hint at most.
- **A mark larger than the buffer doesn't hang**, because the kernel cuts it down to the high-water mark. But a mark
  *near* that size may: the sender stops when the window it was given is used up, and that can be less. §4.8 has a case.
- **Room to send is nearly always there.** A loop that watches every socket for writing wakes all the time, to hear what
  it knew. So writing is watched only when a send didn't fit.

### 4.5 Again, once, or only for news

What if the program takes only a part of what's there, and waits again? It may want to be told again at once, or only
when there's something new. Each knote can be registered for either, and the words for the two come from electronics:
**level-triggered**, for as long as something is so, and **edge-triggered**, when something changes.

| Flag | After an event was given | Told again |
|---|---|---|
| none: level-triggered | the knote goes back on the queue's list | by the next `kevent`, if the test is still true then |
| `EV_CLEAR`: edge-triggered | it stays off the list | when more arrives |
| `EV_ONESHOT` | it's deleted | never, until it's added again |
| `EV_DISPATCH` | it stays, but disabled | once `EV_ENABLE` turns it on |

<!-- src: man 2 kqueue, flags; XNU bsd/kern/kern_event.c knote_process ("One-shot: … drop it. Dispatch: … mark it disabled. Cleared: just leave it deactivated. Others: re-activate as there may be more events to handle"); bsd/sys/event.h -->

The figure plays one sequence of arrivals and reads to three registrations of the same socket. Watch the third step,
where the program leaves 12 KB in the buffer:

<!-- viz: net-trigger -->
**One socket, registered in three ways**

| What happens | In the buffer | Level-triggered | `EV_CLEAR` | `NOTE_LOWAT` with 32 KB |
|---|--:|---|---|---|
| Nothing yet | 0 | waits | waits | waits |
| 20 KB arrive | 20 KB | event, 20 KB | event, 20 KB | waits on |
| The program takes 8 KB and waits again | 12 KB | event at once, 12 KB | sleeps, with 12 KB there | waits on |
| 12 KB arrive | 24 KB | event, 24 KB | event, 24 KB | waits on |
| 12 KB arrive | 36 KB | event, 36 KB | event, 36 KB | event, 36 KB |
| The program takes everything and waits again | 0 | waits | waits | waits |
| The other side ends the stream | 0 | event, `EV_EOF` | event, `EV_EOF` | event, `EV_EOF` |

An example, not a measurement. The reads are the same for all three, so that the events can be compared.
<!-- /viz -->

With `EV_CLEAR` the rule is: read until `recv` has nothing more, or remember that you didn't. A program that forgets it
sleeps while its data lies in the buffer, and it works in every test where the other side sends something else. In
return, a busy loop isn't told again and again of what it knows. Level-triggered events are the other way round: nothing
can be forgotten, but whatever isn't wanted now has to be unregistered, or each wait returns at once.

One detail of `EV_CLEAR` differs from what the word suggests. The news isn't "the buffer was empty and isn't any more"
but "something was added": each arrival runs the filter, and the filter says yes for as long as the mark is reached.

`EV_DISPATCH` is for several threads that wait in one queue. Whoever gets the event has the socket to itself until it
enables it again. Dispatch registers its sources so. `EV_RECEIPT` is about changes, not events: it has the kernel answer
each change with an entry of its own, a success too.
<!-- src: XNU bsd/kern/uipc_socket2.c sowakeup (KNOTE for each append), kern_event.c knote_post; libdispatch src/event/event.c _dispatch_source_type_read (.dst_flags = EV_UDATA_SPECIFIC|EV_DISPATCH|EV_VANISHED); man 2 kqueue EV_RECEIPT -->

### 4.6 Timers, wake-ups, and what closing does

**A queue can wait for more than sockets**, in the same call. `EVFILT_SIGNAL` tells of signals, `EVFILT_PROC` of a
process that ends, `EVFILT_VNODE` of changes to a file, and two more matter for a network loop:

- **`EVFILT_TIMER`** tells when a time has passed, once or again and again. Its unit is the millisecond unless a flag
  says otherwise, and the system may delay it a little, to wake the machine less often. Our loops don't use it. They
  know their nearest deadline before they wait, and give it to `kevent` as the time limit, which needs no registration.
- **`EVFILT_USER`** tells when the program itself says so, by a `kevent` with the flag `NOTE_TRIGGER`. It's how a thread
  ends another's wait.

<!-- src: man 2 kqueue, EVFILT_SIGNAL, EVFILT_PROC, EVFILT_VNODE, EVFILT_TIMER ("The timer can be coalesced with other timers to save power"); XNU bsd/sys/event.h EVFILT_USER, NOTE_TRIGGER; kern_event.c filt_usertouch; Bytes/Sources/BytesSockets/EventQueue.swift -->

**Closing a descriptor takes its knotes away.** No call is needed, and no event tells of it. What's left is in the
program: events that the last `kevent` wrote and that haven't been looked at, and changes that haven't been passed yet.
Both name a number, and the next socket may get the same one. An event for the old socket is then taken for one of the
new. There are two ways out. One is an order: take new sockets in only after all events of a turn have been used. The
other is `udata`: a number that's never used twice goes in with the registration, comes back with each event, and is
compared with the one that the descriptor's owner has now.
<!-- src: man 2 kqueue ("Calling close() on a file descriptor will remove any kevents that reference the descriptor"); XNU kern_event.c knote_fdclose; swurl/Sources/SwurlCore/ParallelClient.swift turn; Bytes/Sources/BytesSockets/SocketReadiness.swift SocketPoller.run (udata against identifier) -->

**A socket may be in several queues**, with a knote in each, and an arrival tells all of them. And a queue is a
descriptor itself, which can be read when it has events. So one loop can watch another's queue, and `poll` can too.
<!-- src: man 2 kqueue; XNU kern_event.c kqueue_kqfilter, kqfile_wakeup ("wakeup other kqueues/select sets we're inside"); BytesSockets EventQueue.pollDescriptor, EventQueueTests.swift -->

### 4.7 `EventQueue`: kqueue with its changes saved up

`EventQueue` is a `~Copyable` struct around `kevent`. Many programs call it once for each change, and once more to wait.
Here, asking to watch something only appends a change to an array. The array goes along with the next wait, so changing
what is watched costs no system call of its own.

```swift
guard var queue = EventQueue() else { … }
queue.watchReading(socket, true)               // noted, not a call
queue.watchWritingOnce(other)                  // noted too
for index in 0..<queue.wait(until: deadline) { // one kevent: both changes in, events out
    switch queue.event(at: index) {
    case let .readable(descriptor): …
    case let .writable(descriptor): …
    case .signal, .woken, nil: …
    }
}
```

<!-- viz: net-queue -->
**Two turns of a loop with two sockets**

| Step | Saved changes | The kernel's list | `kevent` calls so far |
|---|---|---|--:|
| `watchReading(4, true)`, `watchReading(5, true)` | read 4, read 5 | wake-ups | 0 |
| `wait`: both changes go in, and 4 is readable | none | wake-ups, read 4, read 5 | 1 |
| 4's answer is taken; its next request fills the socket: `watchWritingOnce(4)` | write 4, once | wake-ups, read 4, read 5 | 1 |
| A large body is coming on 5: `watchReading(5, atLeast: 65536)` | write 4, once; read 5 from 64 KB | wake-ups, read 4, read 5 | 1 |
| `wait`: both changes go in, and 4 is writable | none | wake-ups, read 4, read 5 from 64 KB | 2 |

A call for each change would have made six: four changes and two waits.
<!-- /viz -->

**Two arrays, used again and again.** The changes are an array that is emptied after each wait but keeps its memory. The
events are an array of 64, made with the queue: at 32 bytes each, 2 KB. After the first few turns, waiting allocates
nothing. If more than 64 things have happened, the rest come with the next wait.

**An event is an enum, made when it's asked for.** `event(at:)` reads one kernel structure and returns
`.readable(descriptor)` or one of the others, a small value without a reference. The caller finds its own state by the
descriptor. In swurl that's an array with the descriptor as the index: no search, no hashing, and no address of a Swift
object left with the kernel, which would have to be kept alive for it.

**Sockets are level-triggered.** A loop may take only a part and go on to the next socket, and will hear of the first
one again. Only wake-ups use `EV_CLEAR`, since they have nothing that could be read. (The thread that waits for all
tasks' sockets, §10.4, does it the other way: with `EV_CLEAR`, each socket is registered once and never again.)

**Room for writing is asked for once.** It's wanted only when a socket was full, and as a one-shot: the kernel
forgets it with the event, and no change is needed to take it back.

**Another thread can end the wait** with a `Waker`, a small value that holds only the queue's descriptor. It triggers
the user event, and several wakes before a wait count as one. The event is registered when the queue is made, not with
the first wait: a wake that came before its registration would be lost.

**Closing needs care** for the reason that §4.6 gives. `forget` takes back changes that name a descriptor about to be
closed.

**Errors come as events.** If a change can't be made, the kernel says so in the list of events, and the others are made
all the same. For a socket that can't be watched for reading, `event(at:)` says that it's readable: the read then fails
with the real reason, in the place where read errors are handled anyway.

**Deadlines are absolute times** on a clock that doesn't jump (`CLOCK_UPTIME_RAW`). A loop that waits five times for one
answer passes the same deadline five times, and has nothing to subtract.
<!-- src: Bytes/Sources/BytesSockets/EventQueue.swift, Deadline.swift, Clock.swift; BytesSocketsAsync/SocketReadiness.swift; Bytes/Tests/BytesSocketsTests/EventQueueTests.swift; swurl/Sources/SwurlCore/ParallelClient.swift (connectionsByDescriptor, close) -->

### 4.8 Waiting for enough, not for any

A fast sender's bytes arrive in pieces of about 20 KB. A program that wakes for each spends its time waking. The
low-water mark is the way out: `NOTE_LOWAT` with a byte count, and the event comes only once that many bytes are there.

```swift
queue.watchReading(socket, atLeast: 64 << 10)
```

The question is what to ask for. Too little gains nothing. Too much, near what the socket can hold, stops the sender.
And at the end of a message the bytes never come. `ReceiveBatching` answers it with time in place of size:

1. **Measure the rate**: bytes since the last receive over the time since, smoothed 3 to 1.
2. **Ask for what comes in a millisecond** at that rate, rounded down to a power of two, between 8 and 192 KB. Under 8
   KB it asks for any byte: a link slower than about 8 MB/s is served as if there were no batching.
3. **Never ask for more than is sure to come**: the rest of a body of known length.
4. **Wait 2 ms at most.** A wrong guess costs that and hangs nothing.
5. **Learn the ceiling.** It starts at 64 KB, doubles after eight full waits, and halves after one that ran out. What
   `SO_RCVBUF` reports isn't what the socket will take: one that reported 408,300 bytes stopped its sender at 131,072.

The next figure computes the rule for any speed. What to look at is the last row of bars: how many times a second the
program is woken.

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

What it measured, for a second's worth of bytes over HTTP/2 through a relay that paces them (M1 Max, millions of the
client's cycles):

| Speed | Without | With the mark | Context switches |
|---|--:|--:|--:|
| 3 MB/s | 86 | 84 | 2,080 → 2,080 |
| 12 MB/s | 159 | **108** | 8,304 → 3,867 |
| 110 MB/s | 315 | **129** | 10,908 → 5 |
| 1,200 MB/s | 2,880 | **810** | 57,415 → 6 |
<!-- src: swurl/RESULTS.md "On links slower than loopback"; HTTPBytes/WRITEUP.md "TLS downloads in batches" -->

A slow link gains nothing and loses nothing. From 110 MB/s on, the program is hardly ever put to sleep and woken, and
needs well under half the cycles. On the same Mac, 1 GB over TLS on loopback went from 1,510 to 671 million cycles.
<!-- src: swurl/RESULTS.md "2026-12-24: TLS downloads in batches, and less work a request" (M1 Max) -->

It pays where something is done with the bytes anyway. For HTTP without TLS, where the receive is nearly all the work,
larger ones cost the caches more, about 10%, so swurl doesn't batch there.

**Small answers can be gathered too**, though nobody knows how long they'll be. With eight or more requests open on one
HTTP/2 connection, swurl's loop asks for the mean size of the answers so far, times half of the open requests, and waits
0.2 ms at most. Without that, each answer wakes the loop to send one request in its place. 10,000 answers of 13 bytes,
50 at once, take 241 million cycles on an M3 Ultra, and 428 million without the wait, and the clock says 170 ms in place
of 176. After a wait that ran out, the next receives go without one, twice as many after each failure: from a server a
millisecond away, answers come in clumps, and their rate promises more than arrives.
<!-- src: swurl/RESULTS.md "2026-12-30: the wait for small responses, on the M3 Ultra"; ParallelClient.gatherResponses; HTTPBytes/WRITEUP.md "Many small responses, gathered" -->

**Why not `SO_RCVLOWAT`?** It is the portable form of the mark, a socket option set with `setsockopt`. It has no time
limit, and it stays on the socket for every wait after.

### 4.9 A single wait without a queue

A program with one socket and no loop has no use for an `EventQueue`. `SocketGathering` is a small queue for one wait: a
one-shot event with a mark and a limit in nanoseconds. `poll`, the simpler call, has neither a mark nor any time under a
millisecond.

### 4.10 One turn of a loop

swurl's loop for many transfers shows how the pieces fit together. Each turn does the same things in the same order:

1. **Send** what the last turn left to send: new requests, acknowledgements, and window updates of one connection go
   together.
2. **Find the nearest deadline** among time limits, retries, QUIC's timers, and batches being waited for.
3. **Wait once.** The changes saved since the last turn go along.
4. **Use the events**: receive where there are bytes, go on sending where there's room.
5. **See to the timers** that have run out, and to batches that didn't come in time. A connection that has just received
   its batch in this turn isn't late, however long the work took.
6. **Take over new connections**, made by helper threads. This comes last, because a new socket may have the number of
   one that was closed earlier in the turn, and events of the old one may still be in the list (§4.6).

Three habits keep the number of calls down. A connection remembers what it's watched for, so asking for the same again
saves no change. Low-water marks are powers of two, so that a rate that wobbles doesn't change them each time. And after
a receive the loop doesn't try again to see whether there's more: the queue will say so, after the other connections
have had their turn.
<!-- src: swurl/Sources/SwurlCore/ParallelClient.swift (fill, turn, watchReading, setMark, endGatherings, receive(on:)); ReceiveBatching.mark's rounding -->

## 5. Receiving a stream

### 5.1 `ByteBuffer`: filled at the end, emptied from the front

A stream has no borders. A receive may end in the middle of a header, a TLS record, or a number, and the rest comes with
the next. So received bytes need a place where a part can stay until it's whole. `ByteBuffer` is that place: one
allocation, with the unread bytes somewhere in it. The figure follows one through two receives. Watch where the unread
bytes lie, and how seldom any of them move:

<!-- viz: net-buffer -->
**A 64 KB buffer for TLS records of 16 KB each** (with their headers and tags, 16,406 bytes)

| Step | Unread bytes | Free at the end | Bytes moved |
|---|---|--:|--:|
| Empty | none | 65,536 | 0 |
| A receive brings 40,000 | 0 to 40,000 | 25,536 | 0 |
| Two whole records are opened and consumed | 32,812 to 40,000 | 25,536 | 0 |
| The next fill finds less than half free, and moves what's unread to the front | 0 to 7,188 | 58,348 | 7,188 |
| It receives 42,030 | 0 to 49,218 | 16,318 | 0 |
| Three whole records are consumed: nothing is left, and it starts at the front again | none | 65,536 | 0 |

An example, not a measurement.
<!-- /viz -->

Five things about it matter for speed:

- **It starts again at the front whenever it's empty.** That is the usual case for a reader that keeps up, and it moves
  nothing. It also means that the same memory is used again, which is still in cache.
- **Otherwise it moves only what is unread, and only when it must**: before a fill that would find less than half of the
  buffer free. Then the receive is a large one again. For ciphertext, what is moved is usually the beginning of one
  record.
- **Its memory isn't cleared first.** `[UInt8](repeating: 0, count: n)` writes every byte before the kernel writes it
  again. A `ByteBuffer` leaves its room uninitialized, and hands it out as an output span that counts what was written.
  So nobody can read a byte that nobody wrote.
- **It grows only when told to**, by a new allocation and one copy of what's unread. A borrowed span can't be left
  pointing at the old memory (§2.3).
- **It's `~Copyable`.** An array passed around may be copied when it's written to while somebody else has it too. This
  can't.
<!-- src: Bytes/Sources/Bytes/Buffers.swift (ByteBuffer: init, fill, compact, consume, reserveCapacity, unread); BytesTLS record limits: 16,384 + 5 + 1 + 16 = 16,406 -->

### 5.2 From the socket to the output

**Parse where the bytes landed.** swurl's `ResponseReader` parses heads and frames bodies in the receive buffer and
hands slices of it to the output, which writes them with one `writev`. There is no copy between `recv` and `write`. That
is safe under one rule: **the output is flushed before the buffer is received into, grown, or left**, on error paths
too. Flushing on some paths only shows one response with another's bytes.

**Gather small pieces.** A response in tiny chunks would be a `writev` with hundreds of entries, and swurl's list has 64.
Pieces under 512 bytes are copied together first, into a buffer of 16 KB that is made when the first one comes. A small
copy is cheaper than another entry. A slice that begins where the last one ended only makes that entry longer. The list
is an `InlineArray` inside the output itself, so it's never allocated.

**With TLS there are two buffers.** `recv` fills one with ciphertext, and records are opened from it straight into the
other. One receive may bring many records, and each is decrypted to the place where the parser wants it.

**Don't ask twice.** A receive that got less than there was room for has emptied the socket, or nearly. A second one
that only says "nothing more" is a wasted call, so the wait comes next.

**If nobody keeps the bytes, use less memory still.** swerf's receiver only counts, so it reads into the same 64 KB
again and again. One `readv` names that buffer eight times: 512 KB a call, and nothing but those 64 KB is ever written.
<!-- src: swurl/ARCHITECTURE.md; swurl/Sources/SwurlCommand/Output.swift (collect, vectorCapacity 64, smallByteCount 512, smallCapacity 16 KB); SecureConnection.openRecords; swerf/Sources/SwerfCore/ReceiveBytes.swift -->

### 5.3 How large, and for how long

A larger buffer makes fewer calls, until it's too large for the cache. So buffers start small and grow when there's a
reason to. These are the sizes that were kept, and the last column says what the reason is:

| Buffer | At first | Grows to | When |
|---|--:|--:|---|
| swurl: received, without TLS | 16 KB | 256 KB | a receive has filled it and the response goes on |
| swurl: received, with TLS | 64 KB | 256 KB | more than 1 MB is known to come |
| swurl: ciphertext received | 64 KB | 256 KB | the same |
| swurl: records to send | 66 KB | 132, then 528 KB | for an upload, once the socket has taken a full batch whole |
| swurl: a file being uploaded over HTTP/2 or HTTP/3 | none | 256 KB | the first read |
| QUIC: one stream, received | none | 1 KB, 4 KB, 16 KB, then doubling | as data needs it, up to the stream's limit |
| QUIC: one stream, to be sent | none | 1 KB or 4 KB, then blocks of 16 KB | as data waits to be acknowledged |
| QUIC: datagrams received | 8 slots | 64 slots | a batch came back full |
| swerf: received | 64 KB | never | |
| swerf: sent | 32 KB | never | |

- **Small responses never pay for large ones.** 16 KB holds a small response, head and body, in one receive.
- **64 KB of ciphertext is a measured choice.** With 32 KB a large download took 4 to 8% more processor time on an M1
  Max, and more than 64 KB gained nothing, with a receive for whatever had come. Where receives wait for a batch (§4.8),
  large downloads get 256 KB.
- **With TLS, where there are two of them, large buffers are given back** when a connection becomes idle. It may be kept
  for long, and memory held by idle ones adds up.
- **QUIC streams hand their memory on.** A stream that ends leaves its memory to a pool, rings of up to 256 KB and
  blocks, 4 MB together, and the next stream takes from there when its first bytes come. A hundred small requests need
  no new memory for the next hundred (§9.6).

**What this comes to.** Making a request and reading its answer on a kept connection over HTTP/1.1, with TLS or without,
allocates nothing in swurl. Nor does downloading 100 MB. Over HTTP/2 it's one allocation a request, over HTTP/3 four. A
swerf receiver makes 15 for a whole test, whether 64 MB come or 1 GB. These numbers are limits: a build that allocates
more fails its check. (For swurl the limits cover HTTP/1.1 without TLS; the others were counted.) [Fast HTTP Networking
in Swift](../HTTPBytes/WRITEUP.md#106-allocations-counted) has the same counts for other clients.
<!-- src: swurl/Sources/SwurlCore/Connection.swift (initialCapacity), SecureConnection.swift (encryptedCapacity and its comment, outgoingCapacity, uploadCapacity, largestUploadCapacity, growBatch), ReceiveBatching.swift (largeCapacity, finishReceiving), Client.swift (largeBufferByteCount, prepareToReceiveMore), UploadWindow.swift; BytesQUIC StreamBuffers.swift, Streams.swift (keep, maximumSpareByteCount); QUICSession.swift; swurl/RESULTS.md "2026-12-23: in one process" mallocs; swurl/Benchmarks/Thresholds, swerf/Benchmarks/Thresholds -->

### 5.4 Memory that goes back

A server or a client with a thousand connections mostly has a thousand that are silent. What each of those keeps matters
more than any copy. A program's **footprint** is the memory that the system charges it for. The figures in this section
are footprints on an M1 Max.

**Only touched pages count, and each counts whole.** Memory that was asked for and never written costs nothing. A buffer
with 20 bytes in it costs a page, 16 KB on Apple silicon. A connection with TLS had 400 KB of buffers and cost 80 KB. So
for small messages the size of the buffers hardly matters. What matters is how many separate ones a message passes
through.

**Freed memory often stays with the process.** `free` gives a block back to `malloc`, and on macOS `malloc` keeps it for
later, large ones too. 300 clients that had each received one message of 1 MB held 1 MB each for good, though every
buffer had been freed. Asking `malloc` to let go, with `malloc_zone_pressure_relief`, changed nothing.

So above 256 KB a `ByteBuffer` doesn't use `malloc`:

- It takes its pages from the kernel with `mmap`, and `munmap` gives them back. After such a message a client on the
  loop holds 4 KB, where it held 1,054 with `malloc`.
- To grow, it first asks for the pages right after its own. If they're free, nothing is copied. Growing from 64 KB to 1
  MB takes a third fewer cycles that way.
- The price is a page fault for each page the first time it's touched, 45 µs for each megabyte. Grown to 1 MB and
  dropped over and over, such a buffer takes 1.8 times the cycles it took with `malloc`, and 2.8 times if it's copied to
  grow. So a large buffer that a loop needs again and again is kept, not made anew.
- 256 KB and less stay with `malloc`. Those are the buffers that sockets are read into, made often and used again.
- Tools that count `malloc` don't see the large ones. A benchmark of what a WebSocket connection holds after a message
  of 1 MB says 0 bytes, whatever it holds. The process's footprint does include them.

Linux has the same problem in another form. glibc maps large blocks itself at first. Once one is freed, it raises its
limit for mapping to that block's size, up to 32 MB, and takes the next ones from its heap. Memory freed there stays
below anything that's still in use. After 256 buffers of 1 MB were freed, 175 MB stayed with the process. With pages of
their own, 2 MB did.

Growing is easier there. `mremap` moves the pages to other addresses if those after them are taken, so nothing is ever
copied. In a Linux container on a Mac, growing to 8 MB took 1.5 ms, and 14.2 with `malloc`.

**Giving back early lowers the peak.** Freeing the handshake's buffers five seconds after it saves nothing: by then
every connection has made its own. Freed when the handshake ends, they serve the next one, and that alone took each of
300 idle connections from 49 KB to 17.

**Buffers are lent.** One thread serves one connection at a time, so swurl's WebSocket loop lends a connection the
buffers for TLS when it has something to read or send. They stay there until another connection needs them, and what
still has bytes in it stays longer. The part that seals records had 49 KB of its own for bytes that wait. It makes them
only when something has to wait, and a write that goes straight to the output never does. What a connection needed for a
large message goes after five seconds without another.

Compression has the same arrangement. A coder and a decoder for DEFLATE take 66 KB together. Connections that don't keep
their history between messages share a few.

**Lending has a price too.** When the loop took the buffers back after every turn, each message took 12 to 14% more
instructions with 64 messages in flight than without lending. With TLS a turn took 10% more. The checks for allocations
and memory passed all the same. Only running the old program against the new one showed it. Two rules take the price
away:

- The last connection keeps the buffers until it's another's turn. One that's heard again and again then gives and takes
  nothing.
- A connection's place in memory is looked up once a turn. A message looks at its connection a dozen times, and finding
  it by its index each time cost as much as what was looked for. The places never move, so one lookup is enough.

With both, a message with 64 in flight takes what it took without lending: 1,083 instructions and not 1,088 for a
client, 1,247 and not 1,242 with TLS. A request over TLS on a kept connection still takes about 1,000 more, of 70,000 to
111,000, without a difference in time. WebTransport moves as much as before.

**What only the handshake needs goes with it.** If keys on their way, the transcript, and the messages of a handshake
are fields of the connection, their room stays for as long as the connection does. So they're in a block of memory of
their own, which is freed when the handshake ends. The state of a TLS connection went from 7.8 KB to 1.9, and that of a
QUIC connection from 24.8 to 10.6.

A handshake has several ends, and success and failure are only two of them. One that was closed or cut off, or ended by
an alert, is easy to forget, and would keep 8 KB. Every way out frees the block, and each has its own test.

Two things about such a block can make the code slower:

- Properties that pass a call on to the block, with `_read` and `_modify`, allocate memory for themselves wherever the
  compiler doesn't inline them. A TLS 1.2 handshake went from 24 allocations to 30. So what changes often is reached
  through the block directly.
- What is asked for every packet stays in the connection: the deadlines, the counts, and whether there are keys. With
  those for sending in the block, a megabyte sent took 0.5% more instructions.

**A buffer without memory needs care.** `recv` into no room returns 0, which also means that the other end has finished.
Doubling a capacity of 0 gives 0. So the room is made inside the call that uses it, and no caller has to remember.
Positions have to go with the memory. A batch of datagrams that kept its own from when it had eight slots, and got two
the next time, wrote past the end.

**Looking must not take memory.** After five silent seconds a QUIC connection gives up its buffers for datagrams. If the
next look for something to send takes them again, that sets the timer anew, for a time already past, and each silent
connection uses a whole core. Ours did, and no test had been silent for five seconds. None has to be: with the time set
to 0, a test checks that a turn leaves nothing to come back for.

**Empty buffers don't mean that nothing is owed.** A message has ten minutes to become whole. A loop that looks for
peers with bytes waiting misses one whose first frame is empty, and never times it, though it may hold a decoder that
was lent to it. So the parser is asked whether a message is under way.

**All connections together have a budget.** Limits for each connection don't bound a thousand of them. The WebSocket
loops of a process share a budget, a sixteenth of the machine's memory unless the program says otherwise. Peers that
hold more than 64 KB are counted. What counts for a large buffer is the pages that were ever filled, not its capacity,
which follows the length that a frame announces. Otherwise a few bytes could claim megabytes and get honest peers
closed. Nor is it the bytes unread now: a buffer lent on to the next peer still has the pages its last user filled. Over
the budget, those that hold the most are closed first. With several loops, only one that holds more than its share does
so, among its own peers. An earlier rule let whichever loop noticed first do it, and a loop with little lost its peers
for another's.

**What it comes to.** KB for each of 300 connections (100 for WebTransport) on an M1 Max, without and with all of this.
Idle ones have echoed one message of 100 bytes. Then each echoes 1 MB. The third and the last column are the ones to
compare: what stays with a connection that is silent again after one large message.

| Connection | Idle, without | Idle, with | After 1 MB, without | After 1 MB, with |
|---|--:|--:|--:|--:|
| Server on the loop | 4.5 | **1.4** | 15.9 | **7.0** |
| Client on the loop | 6.1 | **3.4** | 1,054 | **4.2** |
| Client on the loop, TLS | 68.8 | **9.9** | 1,292 | **80** |
| Blocking client | 20.6 | 20.2 | 2,102 | 2,101 |
| Blocking client, TLS | 81.3 | **58.9** | 192 | 172 |
| Client for tasks | 21.2 | 20.9 | 2,109 | 3.2 held |
| Client for tasks, TLS | 82.1 | **59.6** | 598 | 7.5 held |
| WebTransport | 280 | **104** | | |

"Held" is what `malloc` has in use for the program six seconds later. The process's footprint is larger, because
`malloc` keeps pages that were freed. A buffer of more than 256 KB isn't in the count, since `malloc` doesn't know of
it, so these two figures alone don't show that such buffers went back. A server's connection that compresses without
history takes 2.1 KB idle and 8.9 after 1 MB.

The blocking client gained least, and without TLS almost nothing. It has nobody to lend its buffers to, and its code
runs only when it's called, so it can't notice that it has been silent for five seconds.

These sizes are limits too, like allocations: a program measures each kind of connection against a list, and the numbers
in the list may only go down.
<!-- src: LESSONS.md "What a connection costs in memory, and hangs under load"; Bytes/Sources/Bytes/BufferMemory.swift (largestBlock, map, extend); WebSocketLoop.swift (spares, takeMemory/giveMemory, restingTime); WebSocketClient.swift rest(at:); BytesSockets DatagramBatch.swift makeRoom; WebSocketBudget; swurl/ARCHITECTURE.md "Memory is there while bytes are"; swurl/footprint.tsv; swurl/RESULTS.md "what a connection costs in memory"; HeapBlock.swift, SpareBuffers.swift, WebSocketDeflateCoders.swift; Bytes/Benchmarks/RESULTS.md "memory of connections, packed records, and what a handshake needs" -->

## 6. Sending a stream

### 6.1 Many pieces, one call

What a program has to send is seldom in one place: a header here, a body there. Joining them would be a copy, and
sending them apart would be two calls and maybe two packets. `sendmsg` and `writev` take a list of pieces instead
(§3.4), and the kernel gathers them.

**Two parts in one call.** swurl's request head and body go out in one `sendmsg`. The list of two is a tuple on the
stack, made from the two spans, and gone after the call. If the socket takes only a part, the next call starts from the
count: spans without their first bytes, and nothing moved.

**One piece, many times.** swerf sends test data, and all of it may be the same. It has one piece of 32 KB, which stays
in the first-level cache, and names it 32 times in a `writev` of 1 MB. The kernel copies 1 MB from 32 KB of cache. The
list of 32 is made once, and only the last entry is shortened when a call is smaller. A second of it took 14,826
`writev` calls and 6,848 `kevent`s on an M1 Max, and iperf3 57,303 `write` calls.

**Files without passing through the program.** Without TLS, a file is sent by `sendfile`, with the length left as its
limit. (A limit of 0 means "to the file's end", which can move while it's sent.)

**Memory that's lent.** Over HTTP/2 and HTTP/3 a body has to be cut into frames. If it's in memory already, the window
that the frames are cut from only refers to it, and there is no copy before encryption. A file is read into that window
256 KB at a time.

### 6.2 When the socket is full

A send that can't take everything returns how much it took, or `EAGAIN` for nothing. Then the loop does three things: it
notes how far it got, asks for one event when there's room (`watchWritingOnce`), and goes on with other connections. The
request travels with the next wait, and nothing is tried again before the event.

**A stream that never fills its socket must not have the loop to itself.** §10.1 has the turns that see to that.

**`SIGPIPE` is turned off in the call.** Writing to a connection that the other end has closed would end the program.
`send` and `sendmsg` have a flag against it (`MSG_NOSIGNAL`), which saves the system call that would set the option.
`sendfile` and `sendmsg_x` need the option, so uploads and QUIC's sockets set it.

A server that uses the option (`SO_NOSIGPIPE`) should set it on the listener, whose connections then have it from the
start, as swerf's do. Set after `accept`, it fails with `EINVAL` if the client has reset the connection by then, and the
next write ends the program.
<!-- src: LESSONS.md "When a test hangs now and then" (2026-12-28); swerf/Sources/SwerfCore/Sockets.swift listen -->

### 6.3 With TLS: batches of records

Records are sealed from the caller's bytes straight into the send buffer. An upload seals 128 KB of them at a time, and
up to 512 KB once the socket has taken a full batch whole. On an M1 Max, 20 MB took 4.9 ms of processor time in batches
of 128 KB, and 4.7 in batches of 512 KB or 1 MB.

**What the socket took only part of goes out before more is sealed.** The buffer then empties completely and starts
again at its front, so nothing has to be moved. And a slow server doesn't make the client encrypt far ahead.

**Small things wait for each other.** Over HTTP/2, frames of several streams are sealed into the same buffer and leave
in one `send`, when there's no room for another full record or nothing more to say.

### 6.4 The kernel's own buffers

**Leave them alone.** Setting `SO_SNDBUF` turns the system's own sizing off (§3.2). A C program on an M1 Max tried 90
combinations of call size, buffer options, and blocking: medians from 17 to 24 ms for 100 MB, and nothing to gain over
the default.

For datagrams it's the other way round. UDP itself doesn't slow a sender down, so what doesn't fit is lost. swurl asks
for 4 MB of room to receive QUIC, a round trip's worth of a fast transfer.
<!-- src: swerf/RESULTS.md, ARCHITECTURE.md, SendBytes.swift; swurl Connection.swift (sendPlainly, prepareToUpload), SecureConnection.swift (sealGathered, pushSealed, isPartlySent, uploadCapacity's comment), UploadWindow.swift, QUICSession.swift (socketBufferByteCount); HTTPBytes/WRITEUP.md "Making uploads and downloads cheaper" -->

## 7. Datagrams, many at a time

A stream can be taken in pieces of any size. Datagrams can't: each is one packet, and a 100 MB download in 1,452-byte
datagrams is about 70 thousand of them. With a call and perhaps a wake-up for each, that is most of what a transfer over
QUIC costs.

`recvmsg_x` and `sendmsg_x` (§3.5) take many at once. They are declared only in the kernel's private headers, so
`DatagramBatch` looks them up by name at run time. Where they're missing, or the kernel refuses them, it moves datagrams
one at a time, with the same interface. On an M1 Max, 100 MB over HTTP/3 took 45,773 receive calls one at a time, and
2,260 in batches.

```swift
var batch = DatagramBatch(capacity: 4, maximumCapacity: 64, slotByteCount: 1500)
let count = batch.receive(from: socket)     // one system call, up to `capacity` datagrams
```

Some details that turned out to matter:

- **The batch grows by itself.** It starts with room for a few and quadruples when one comes back full. An exchange of
  three packets never pays for 64 slots.
- **Its memory is laid out once.** A batch is one allocation: an array of the kernel's headers, then an array of
  `iovec`, each pointing at its slot, then the slots. All pointers are set when the memory is made. A send changes only
  the lengths of the slots it fills, and after a receive the headers say how long each datagram is. The 64 slots of 2 KB
  that swurl grows to for QUIC on a real network are 128 KB.
- **A slot is lent, not given.** `takeFirst` hands its closure a mutable span of the slot, just as long as the datagram,
  and QUIC decrypts in it. `append` lends a free slot, and QUIC writes its packet there. Neither side allocates or
  copies a datagram to pass it on.
- **Slots keep their contents.** A sender whose payload doesn't change fills every slot once (`fillSlots`) and rewrites
  only headers.
- **Each datagram has its own time of arrival**, from the kernel. A program that waits for many would otherwise measure
  its own waiting as jitter.
- **It knows when it has emptied the socket** (`isDrained`), which saves the call that would only say "nothing more".
- **More isn't better for ever.** On an M3 Ultra, batches of 64 KB, 256 KB, and 1 MB, and of 16, 64, and 128 datagrams,
  all send datagrams of 1,400 bytes at 3.0 to 3.3 Gbit/s. Of 16,332 bytes, 256 KB and 64 datagrams give 32.5 to 33.0
  Gbit/s in every run, where the others go from 19.6 to 34.2. So the batch is 256 KB.
- **One thread at a time sends on a socket.** When eight threads called `sendmsg_x` on one connected socket of an M1
  Max, macOS said that it had sent 320,000 datagrams, and 49,664 arrived, without an error.

**Receiving gains more than sending.** A batch saves a sender the way into the kernel, but not the kernel's work for
each packet: of 4.6 µs for a datagram, 4.0 are left (§3.5). A receiver saves the wake-ups too. With datagrams of 1,400
bytes as fast as they go, swerf's receiving end takes 170 ms of processor time for a GB and iperf3's 1,147, where the
senders take 2,429 and 3,060. Datagrams of 16 KB show what that means for the data: iperf3's receiver lost 49% of them,
and swerf's none.
<!-- src: Bytes/Sources/BytesSockets/DatagramBatch.swift (layOut; send's note on threads); swerf/RESULTS.md "2026-12-30: UDP batches on the M3 Ultra", "2026-12-31: against iperf3 3.22.2 on the M3 Ultra" (UDP -l 1400 -b 0: client 3,060 → 2,429, server 1,147 → 170; UDP -b 0: 49% → 0%); swurl/RESULTS.md and LESSONS.md 2026-12-24, M1 Max (45,773 and 2,260 calls); LESSONS.md "One socket for many connections (2026-12-28)" (sendmsg_x from 8 threads) -->

## 8. TLS over a stream

**TLS** encrypts a stream. It cuts it into records of up to 16 KB, and each is encrypted by itself and carries a tag
that proves that nobody changed it. Before that, a **handshake** agrees on keys and checks who the server is. For a
program that owns its sockets, TLS is a step between the ciphertext that `recv` brings and the bytes it wants.
`TLSClientConnection` adds nothing to that step but the state:

- **Records are opened from the ciphertext buffer straight into the plaintext one**, and sealed the same way in the
  other direction. Decryption writes its output anyway, so writing it where it's wanted makes that the only pass over
  the data.
- **In memory, a connection costs what its records cost.** Receiving 4 MB takes 525 µs and sending it 609 µs on an M3
  Ultra, 11 million instructions each, the same as calling the record layer by itself. Zero allocations.
- **The first request leaves with the handshake's last message**, in one `send`.
- **Short records have a path of their own.** A small request is a record of tens of bytes, where set-up outweighs
  encryption. Sealing 40 bytes with AES-128 takes 42.4 ns on an M1 Max when they are copied first and sealed in place,
  and 52.6 when they're sealed from one buffer into another.
- **What carries no data is counted.** Empty records, key updates, and warnings cost the receiver work and the sender
  little, so a peer that sends only those is cut off.

The ciphers leave little to gain: on an M3 Ultra, AES-128-GCM takes 0.41 to 0.88 times the cycles of the fastest of six
other libraries, in all 14 sizes and directions measured. [Fast, Safe Cryptography in Swift](CRYPTO-OPTIMIZATION.md)
explains how.
<!-- src: HTTPBytes/WRITEUP.md "Making uploads and downloads cheaper", "Less work for a small request"; Bytes/Benchmarks/RESULTS.md TLS client rows (M3 Ultra, 2026-12-23), "2026-12-24: short TLS records" (M1 Max); CryptoComparison/RESULTS.md "2026-12-31, evening: every row on the final code", AES-128-GCM -->

**Keys don't stay behind.** A handshake leaves copies of its secrets on the stack, made by the compiler. They're cleared
after every step, which costs a TLS 1.3 handshake 3.2% more instructions (counted on an M1 Max), and the transfer of
data nothing.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-24: keys cleared" -->

## 9. QUIC

**QUIC** does over UDP what TCP and TLS do together: streams, encryption, repeating what was lost, and **congestion
control**, which finds out how fast the network between the two ends can take data and sends no faster. All of it is in
the program and not in the kernel. So the program pays for each packet, and the way to be fast is to make packets few
and each one cheap.

Three words come up again and again below. A **round trip** is the time from sending a packet to having its answer. The
**congestion window** is how many bytes may be on their way without an acknowledgement. And a connection carries many
**streams**, each in order by itself, so that a lost packet holds up only the streams it had data of.

### 9.1 The data's path

A datagram is decrypted where it was received. Its stream data is copied once, into the stream's **ring**, a buffer
whose size is a power of two, and HTTP/3 reads it from there. The copy is needed because packets arrive out of order and
a slot is reused by the next batch. We tried decrypting straight into the ring, and it wasn't better.

Data to send is copied once too, into [blocks of 16 KB](../HTTPBytes/WRITEUP.md#98-the-send-buffer-in-blocks) that all
streams take from one pool, and stays there until it's acknowledged, since it may have to be sent again. The packet's
record says "bytes 4,000 to 5,300 of stream 4", never the bytes, and so a lost range goes out again in whatever packets
fit it then.

In memory, with 1,452-byte datagrams, one core of an M3 Ultra receives 5.4 GB/s and sends 3.4 GB/s with AES-128-GCM.
(Measured before the faster AES-GCM.) Packets allocate nothing.
<!-- src: HTTPBytes/WRITEUP.md "QUIC, as far as HTTP/3 needs it"; BytesQUIC StreamBuffers.swift -->

### 9.2 Fewer acknowledgements

By default a receiver acknowledges every second packet: for a fast download, tens of thousands of packets that carry
nothing else, each with a system call of its own. BytesQUIC counts how many packets arrive in a round trip and
acknowledges after an eighth of them, between every 2nd and every 64th. [Fast HTTP Networking in
Swift](../HTTPBytes/WRITEUP.md#94-acknowledgements-and-why-fewer-are-better) says why that's enough, and when it has to
be sooner.

For the socket, the same number sets how long to sleep. While a body streams, the socket wakes the program once about as
many bytes are there as one acknowledgement covers (§4.8), or when an acknowledgement is due. For 160 downloads of 500
KB on an M1 Max, that took `kevent` calls from 14,089 to 1,207.
<!-- src: swurl/RESULTS.md "2026-12-24: HTTP/3, one request at a time and many" (M1 Max); BytesQUIC PacketSpace.swift -->

**An early acknowledgement takes everything else along.** A program that has read a stream to its end may not come back
for a while, and without an acknowledgement the server sends the end again. The obvious remedy is to acknowledge every
finished stream at once. With 100 streams at a time that made 28,000 `sendto` calls on an M1 Max instead of 5,200, and
cost a fifth of the rate. Each send took the few bytes that were waiting, which would have left together a little later.
So our WebTransport client sends one only if an acknowledgement is owed, and only if a round trip takes 2 ms or more. On
a shorter path the next thing sent comes soon and brings it along. The path is judged by its *least* round trip, because
with much data on its way the average is long on loopback too.
<!-- src: LESSONS.md "One session for many tasks, and QUIC in bursts" (M1 Max) -->

### 9.3 Larger packets

A packet may be as large as the path allows, and the path doesn't say. `PathSize` finds out with probes, packets of a
larger size that are allowed to get lost, once there are 32 KB or more to send. On the internet it's worth 1,452 bytes
in place of 1,200. On loopback, where the interface takes 9,216, 20 MB go in about 2,360 sends where they took 18,401.
([How it looks for the size](../HTTPBytes/WRITEUP.md#99-larger-packets).)
<!-- src: BytesQUIC PathSize.swift; Bytes/Benchmarks/RESULTS.md "2026-12-23: a QUIC v1 client transport" (M3 Ultra) -->

### 9.4 Sending no faster than the path

The congestion window says how much may be on its way, and [how it's found](../HTTPBytes/WRITEUP.md#96-how-fast-to-send)
is a subject of its own. What concerns the socket is what happens at its edge.

**One acknowledgement shouldn't release one packet.** When the window is full, each acknowledgement opens it by a packet
or two. If those leave at once, they're acknowledged alone too, and it stays that way for the rest of the transfer: a
system call and a wake-up for every packet or two. On long paths packets are also **paced**, spread over the round trip,
and a timer for each would do the same harm. 64 MB took 39,561 system calls on an M1 Max. Two rules keep packets
together:

- With a full window, stream data waits until an eighth of the window is open, or eight datagrams if that's less. More
  acknowledgements are sure to come, because most of the window is on its way. Urgent streams don't wait, nor does a
  last piece smaller than a packet.
- Once the pacer's allowance is used up, it stays closed until there's half a millisecond's worth again, or half a burst
  if that's less.

With these rules and what follows here, uploads over WebTransport went from 5.4 µs of processor time a KB to between 2.0
and 2.2, and with 100 streams from 10.9 to between 2.4 and 3.6, on an M1 Max. For the client that uses tasks, the first
rule alone did nothing. The rules cost small transfers 1 to 4% more instructions. On an M3 Ultra the same upload takes
3.0 µs a KB on one stream and 3.2 on 100, where the best of the clients in Rust takes 4.4 and 4.6.

**The same goes for the program above.** A writer whose stream is full is told when there's room, and that has to be
enough room to be worth waking up for. Told at every acknowledgement, a writer was woken 38,192 times for 40 MB, for a
packet's worth each. Told only when an eighth of the limit has come free, it's 561. That limit, on what all streams of a
connection keep unacknowledged, is 4 MB at first and up to 64 MB on a long path. Every stream may keep 16 KB whatever
the others have, so a small message never waits for large ones.
<!-- src: LESSONS.md "One session for many tasks, and QUIC in bursts" (also "What the window holds back", "Who's told that there's room"); BytesQUIC Recovery.swift updateHold (burstDatagramCount), Congestion.swift Pacer (isResting, restingTime, worthwhile), Sending.swift wantsToSend, Streams.swift wakeStarved; Bytes/Benchmarks/RESULTS.md "QUIC's sending in bursts"; WebTransportComparison/RESULTS.md "2026-12-31: everyone on the M3 Ultra", Upload on one stream (3.00; web-transport-quinn 4.36), on 100 streams (3.17; 4.55) -->

### 9.5 The driver

swurl's driver for one QUIC connection is a loop of three steps: send all that the connection has to say, wait, receive
a batch.

```text
step:
  while quic has datagrams → fill the batch, sendmsg_x
  if a burst is worth waiting for → wait for it with a mark (NOTE_LOWAT)
  recvmsg_x → each datagram to quic.receive, decrypted in its slot
  nothing there → poll until QUIC's next timer
```

The wait with a mark is a `kevent`, because `poll` can't count bytes. The other wait has nothing to count, and is a
`poll`.

It waits for a burst only if the last receive emptied the socket and no pause was just seen; otherwise there's something
to do already. When the system has no room for a datagram (`ENOBUFS`), the driver treats it as lost on the network,
which QUIC repairs by itself.
<!-- src: swurl/Sources/SwurlCore/QUICSession.swift -->

### 9.6 A stream for each message

HTTP/3 opens a stream for each request, and a program that uses WebTransport may open one for each message. So a
connection may open thousands of streams that carry a hundred bytes each, and then opening, finding, and ending a stream
is the work, not its data. A hash table finds a stream by its number, queues hold those that have something to send, and
a stream takes 1 KB of memory when its first bytes come. [Fast HTTP Networking in
Swift](../HTTPBytes/WRITEUP.md#97-streams) explains the three. In this table, compare the first two rows of the last
column, and the last two: the number of streams open at once makes no difference any more.

| 1,000 streams of 90 bytes, in memory, M1 Max | Instructions, going through all streams | With the three |
|---|--:|--:|
| Received, eleven at a time | 2,308 K | 2,179 K |
| Received, all open at once | 7,503 K | 2,039 K |
| Sent, ten at a time | 2,478 K | 2,474 K |
| Sent, all open at once | 4,593 K | 2,062 K |

One thing in it is Swift's. The queues, the tables, and the pool are `UniqueArray`s, not `Array`s. An `Array` can share
its storage with a copy of itself, so each change first checks whether it does. A `UniqueArray` can't be copied, and
there's nothing to check. Here that is up to about 400 instructions a message: with `Array`s the two rows of ten or
eleven at a time took 2,679 K and 2,912 K.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-27: a stream a message, datagrams, reliable resets" (M1 Max, AES-128-GCM); BytesQUIC StreamTable.swift (StreamIndex, RingPool), Streams.swift (streamIndex, addStream, queueData, queueBlocked, queueControl), Sending.swift writeStreams, StreamBuffers.swift capacity(for:), Ring.swift -->

### 9.7 Messages that may be lost

Some data is worthless when it's late: a position in a game, a moment of sound. For that QUIC has **datagram** frames
([RFC 9221](https://www.rfc-editor.org/rfc/rfc9221)), which arrive whole or not at all, in any order, and are never sent
again. (UDP's packets are called datagrams too. A QUIC datagram is a message inside one.)

```swift
// Copied into the connection's queue; .tooLarge or .unavailable otherwise
if connection.sendDatagram(position) == .queued { … }

// Lent where it lies, then dropped
while let count = connection.readDatagram({ update(from: $0); return $0.byteCount }) { … }
```

They're to QUIC what datagrams are to a socket, and the same choices come back:

- **One buffer each way**, 256 KB unless configured otherwise, made when the first datagram comes, and used round and
  round. After that a datagram allocates nothing.
- **When it's full, the oldest go.** A socket drops the newest, since it can't take what comes. Here new data is worth
  more. What was dropped is counted, so a program can tell.
- **A large one gets a packet of its own.** With an acknowledgement in front, a datagram that fills a packet doesn't
  fit. If every packet that's sent answers one that came, there's always an acknowledgement in front, and the datagram
  would never go. So an acknowledgement that isn't due yet waits for another packet, and after one that is due the next
  packet belongs to the datagram.
- **Old ones can expire.** With `maximumDatagramAge` set, datagrams that waited longer than that are dropped instead of
  sent.
- **The largest one depends on the path.** A datagram is never split, so it has to fit a packet, and that size changes
  (§9.3). The program asks for `maximumDatagramPayload` when it needs it.

Ten thousand of 100 bytes, eleven to a packet, are received in 9,359 K instructions and sent in 7,781 K, on an M1 Max.

**A reset that still delivers.** Resetting a stream normally drops whatever hasn't arrived. That's a problem if its
first bytes say what the stream is for. With `reset(_:code:delivering:)` the first bytes still arrive, and are sent
again if they're lost, and only the rest is given up. It's an extension that is still a draft (RESET_STREAM_AT), so both
sides must offer it. Without that, it's a plain reset.

Datagrams and these resets are off unless a program asks for them. swurl's downloads don't, since HTTP/3 needs neither.
Its WebTransport client asks for both.
<!-- src: Bytes/Benchmarks/RESULTS.md, same section; BytesQUIC Datagrams.swift (DatagramQueue, writeDatagramsAndStreams), Streams.swift reset(_:code:delivering:), QUICClientConnection.swift QUICConfiguration (maximumDatagramFrameByteCount, reliableResets) -->

## 10. Threads, and async

### 10.1 One thread for many streams

It seems natural to give each stream a thread. On one interface it's slower: the threads fight over the interface's
lock. iperf3 has a thread a stream, and goes from 61.2 Gbit/s with one stream to 31.9 with four. swerf serves all
streams from one thread, and goes from 62.6 to 67.7.
<!-- src: swerf/RESULTS.md "2026-12-31: against iperf3 3.22.2 on the M3 Ultra", TCP and -P 4, first pass -->

swerf has one thread that talks (control connection, timers, reports) and one worker for each direction. They share
counters that only the worker writes, and a `Waker`.

**Turns.** One thread with many streams must not stay with one of them. A stream that is never full would starve the
others. So each stream moves at most so much in a turn, and while any can go on, `kevent` is still asked in every round,
without waiting, about those that were full. Without that, one of 8 streams had 5 MB on an M1 Max where the others had 870.
With it they have 692 to 702 MB each, for the same total.
<!-- src: swerf/RESULTS.md "2026-12-25: after the review" (M1 Max) -->

### 10.2 Many transfers, one loop

swurl with `-Z` runs a hundred transfers on one thread and one kqueue, each as a small state machine. Only setting up a
connection can block (name lookup, certificates), so helper threads do that and wake the loop. On an M1 Max 2,000 small
requests took 14 ms of processor time so, and 37 with a thread for each transfer. For large bodies the threads win on
the clock, because one thread decrypts everything: 58 ms against 39 for 160 × 500 KB.

**Thousands of connections that are mostly silent** need something else: little memory for each. swurl's loop for
WebSockets receives for all of them in one buffer of 256 KB. Messages are handed to the program where they lie in it,
and the buffer is empty again before the next connection's turn. Only a connection whose last frame isn't all there gets
memory of its own, with room for exactly that frame, until the rest has come. Replies are queued, and each connection's
go out in one `send` at the end of its turn.

With 1,000 connections, an idle one takes 1.1 KB ([§5.4](#54-memory-that-goes-back) says how). Four Rust servers take 23
to 144 KB, and uWebSockets, in C++, 0.2. A message of 16 bytes costs 6.4 µs of processor time and three calls when it
comes alone (`kevent`, `recv`, `send`). A server that doesn't look at what it sends back takes 6.0, so nearly all of it
is the kernel's. With 64 on their way at once a message costs 124 ns and a twentieth of a call. [Fast HTTP Networking in
Swift](../HTTPBytes/WRITEUP.md#155-websocket) compares it with seven others.
<!-- src: WebSocketComparison/RESULTS.md "Servers, 2026-12-31" (6,374 and 6,030 ns, 3.00 calls; 64 in flight: 124 ns, 0.05), "Idle, 2026-12-31" (M3 Ultra); swurl/RESULTS.md "2026-12-24: many HTTP/2 transfers at once" (M1 Max); swurl/Sources/SwurlCore/WebSockets/WebSocketLoop.swift (hear, keep, flushWaiting, WebSocketLoopOptions.receiveByteCount) -->

### 10.3 Swift concurrency

A Swift **task** doesn't hold a thread while it waits: it's suspended, and a thread of a shared pool goes on with it
later. None of our programs uses tasks for its transfers. A transfer alone waits for one thing at a time, which is what
a blocking call does, and a suspension would add a **hop** to another thread and back.

A program that is written with tasks still wants to make requests. For that swurl's library has `AsyncClient`, which is
the loop of §10.2 on a thread of its own. Between the tasks and the thread there's a mailbox: an array of commands
behind a lock. Three things make it cheap and safe:

- **One wake-up for many commands.** Only a command that finds the mailbox empty wakes the thread, with one `kevent`
  that triggers its `EVFILT_USER` event. The thread takes all commands at once by exchanging the array for its own empty
  one.
- **The wake-up is sent while the lock is held.** The thread's queue is a descriptor, a number that the system gives out
  again once it's closed. The thread closes the mailbox under the same lock before its queue goes, so nobody can wake a
  stranger's file.
- **Tasks are resumed last, and together.** Whoever has an answer is noted, and resumed when the thread has nothing left
  to do and is about to wait.

A body is passed on without a copy between the two sides: the thread fills a buffer, and the reader exchanges its empty
one for it. If the reader is slow, the thread stops reading that socket, or doesn't open that stream's window, once 256
KB lie unread (a quarter of the limit, which can be set).

The two wake-ups, of the thread and then of the task, are what a request from a task costs beside one by blocking calls.
On an M3 Ultra, 1,000 small requests one after another take 22.4 ms of processor time from a task and 9.7 by blocking
calls over HTTP/1.1, and 25.8 and 12.4 over HTTP/2: 13 µs more for each. Over HTTP/1.1 that is still less than half of
what AsyncHTTPClient takes (52.2 ms) and about a ninth of `URLSession` (192 ms). [Fast HTTP Networking in
Swift](../HTTPBytes/WRITEUP.md#108-requests-from-tasks) describes the client itself, and compares it with others.
<!-- src: swurl/RESULTS.md "2026-12-31 …", In one process: HTTP/1.1 and HTTP/2 GET 13 B ×1000; "2026-12-28: AsyncClient, HTTP for tasks"; swurl AsyncClient.swift (AsyncClientLoop), AsyncClientMailbox.swift; swurl/ARCHITECTURE.md "AsyncClient is that loop on a thread of its own"; BytesSockets EventQueue.swift Waker -->

SocketStream looks at the other side, with a toolchain from a pull request that lets an executor own its thread and its
kqueue. A suspended read then resumes on the thread it left, with no hop, and async code reaches the socket's own limit:
on an M3 Ultra one connection carries 7.3 GB/s of packets of 16 KB, parsed and checked, where writing and reading raw
buffers gives 7.4 to 7.5. [Fast Swift for Binary
Data](OPTIMIZATION.md#2-socketstream-what-the-pr-toolchains-io-interfaces-made-possible) describes it in full.
<!-- src: SocketStream/RESULTS.md "Results" (baseline frames, M3 Ultra, 2026-11: 16 KB 7.3 GB/s, raw 7.4–7.5); swurl loop against threads: HTTPBytes/WRITEUP.md "Many transfers at once" -->

### 10.4 Many tasks, one connection

WebSockets and WebTransport are different from a download: a program keeps one open, and any number of its tasks may
send and receive on it at once. swurl's library has `AsyncWebSocket` and `AsyncWebTransport` for that, on Xcode's own
toolchain. No task blocks a thread while it waits, and the work is done by whoever is there already.

**One thread waits for all sockets.** `SocketReadiness`, in BytesSocketsAsync, has one kqueue and one thread for the whole
process. Each socket is added once, with `EV_CLEAR`, so an arrival is told once and nothing has to be asked for again. A
task that finds nothing to read leaves its continuation in a list, and the thread resumes it when something comes.
Deadlines and QUIC's timers are the timeout of the same `kevent`.

**Only the sockets whose time has come are looked at.** QUIC sets timers all the time, and if the thread looked at every
socket whenever one ran out, many sessions would pay for each other. `DueTimes` keeps the times in a heap, the earliest
first. Each socket has at most one entry, and an array indexed by descriptor says where it is, so a time is brought
forward or removed in place and nothing stale is left behind. Everything that's due is taken out before any of it is
acted on, so a time set meanwhile waits for the next turn. In a trial of a heap on an M1 Max, 1,000 WebTransport
sessions in use took 60% fewer instructions and 18% fewer cycles, and 400 took 41% and 12% fewer. With 100 there was no
difference.
<!-- src: BytesSocketsAsync DueTimes.swift, SocketReadiness.swift (look, expire); Writeups/Network-Survey-2026-12-28.md P2 (a probe's heap, before the final form) -->

**Whoever sends, sends.** A task takes the connection's lock, writes its frame or packet, makes the system call, and
returns. There's no hop to another thread. In WebTransport, sends within 25 µs of each other are gathered: the first
leaves at once, and the next go together in the shared thread's turn.

**The thread that sees an arrival does the work**, if the lock is free. For WebTransport it receives, decrypts, and
wakes only the tasks that the data is for. Waking a task of the session to do that would be one hop more: a message
there and back took 22 µs of processor time that way, and takes 17 this way. If the lock is taken, the thread doesn't
wait, as other sockets need it. It leaves a flag, and whoever has the lock looks at the flag after letting go. When much
comes, the session's own task takes over, so that many sessions can use many cores.

**An event that comes once has to be waited for by a count.** The obvious way is to look for room, find none, and sleep
until there is some. That can hang. Between the look and the sleep the event comes, another task uses up the room, and
nobody will tell of it again. Looking once more before sleeping doesn't help, because the room is gone again by then.

```text
with the lock:   try; if in vain, note turnCount
before sleeping, with the lock:   turnCount changed? → try again
                                  the same?          → into the list, sleep
each event:      turnCount += 1, wake those in the list
```

So the question isn't "is there room?" but "has anything happened since I looked?". Tests with one task never showed the
difference. With 100 tasks it hung within seconds.

**What a task causes itself, no socket tells of.** One task resets a stream while another waits on it, and nothing
arrives that would wake the second. Such cases are easy to forget one by one, so one place looks for them all: letting
go of the lock asks whether the call has left news for somebody, and if so takes a turn.

**A look without the lock has to be repeated with it.** Before the shared thread takes a turn, it looks whether the
session's own task has taken over, and then tries the lock. Between the two the task could be called. The late turn then
took the call back, and the session never heard anything again. No test had met this. With pauses of up to 1 ms put in
at the two places, three of four runs did, within minutes. With a second look under the lock, none of four did.

**A lock that many want is made cheaper by taking it less often.** With 100 streams at once, spinning for the lock made
things worse, from 36 to 47 µs of processor time a stream. Moving the system calls out of it gained nothing. Fewer
visits for each operation did, from 38 to 31 µs: a stream remembers in atomics whether it's finished and whether all
that came was read, and asks for the lock only when that isn't enough. Tasks are resumed after the lock is let go, since
the first thing they do is take it.

The figures so far in this section are WebTransport's, on an M1 Max. Each pair belongs together; the pairs aren't to be
compared with each other.

**What tasks still cost.** On an M3 Ultra, the client for tasks takes 1.2 to 4.1 times the processor time of swurl's own
blocking client, to a server in Rust. An upload costs least, 3.5 µs a KB and 3.0. A message of 32 bytes there and back
costs half as much again, 14.0 µs and 9.4. Most costs 1 KB echoed on a hundred streams at once, 40 µs and 10, since each
stream there wakes a task of its own. In that one it's also behind the fastest client in Rust, which takes 16. Both are
compared with five other clients in [Fast HTTP Networking in Swift](../HTTPBytes/WRITEUP.md#156-webtransport).
<!-- src: WebTransportComparison/RESULTS.md "2026-12-31: everyone on the M3 Ultra", Rust's server, CPU of ours (async) and ours (waits): upload on one stream 3.53/3.00, on 100 3.65/3.17 (1.15), 32 B on one stream 14.0/9.36, 1 KB on 100 streams 40.3/9.93 (4.06), wtransport 16.2; LESSONS.md "One session for many tasks, and QUIC in bursts" (M1 Max); swurl/ARCHITECTURE.md "WebSockets and WebTransport"; Bytes/Sources/BytesSockets/SocketReadiness.swift; swurl/Sources/SwurlCore/WebTransport/AsyncWebTransport.swift (Core, turn, takeTurns, unlock, flushSoon, park, Stream.isDrained); swurl/Sources/SwurlCore/WebSockets/AsyncWebSocket.swift -->

## 11. Setting up a connection

- **Names are looked up on a thread that can be left behind.** `getaddrinfo` can't be cancelled and may take half a
  minute. Whoever asked stops waiting at the deadline, and the thread ends by itself.
- **Addresses race** ([RFC 8305](https://www.rfc-editor.org/rfc/rfc8305)): IPv6 and IPv4 in turn, a new attempt shortly
  after the last one if it hasn't answered. The losers are closed at once. A socket that is ready and that nobody takes
  would wake every later `poll`.
- **QUIC and TCP race too**, since some networks drop UDP. QUIC starts first and TCP a moment later. TCP is used if it
  connects before any server has answered over QUIC.
- **After the race the socket blocks again**, unless there's a deadline, so that a response costs no `poll`: `recv`
  itself sleeps until something comes. While they race, the sockets don't block, and one `poll` waits for all of them to
  become writable.
- **For tasks, a WebSocket or WebTransport connection is made on a thread of its own, and cancelling ends it.** The
  thread uses the same calls as the blocking client, and they wait, which a task's thread shouldn't. A cancelled task
  goes on at once. The thread has to be told, because it may be asleep in the kernel. While addresses are tried, its
  `poll` also watches a pipe, and closing the pipe's other end wakes it. The thread makes that pipe only when it first
  polls. If the task was cancelled just before, the pipe is made already closed, or the news would be lost and the
  thread would wait for ever. Once a connection is chosen, `shutdown` on its socket ends whatever call waits for it.
  Only a name being looked up can't be cut short. A connection that `AsyncClient` makes for a request (§10.3) is given
  up in the same way, once no other request waits for it.
- **A kept connection is looked at before it's used again**: one `recv` with `MSG_PEEK`, which should find nothing. A
  byte there would be taken for the next answer.
- **A QUIC connection makes a UDP socket of its own.** That takes 9 µs, with connecting and closing it, where a whole
  session with its handshake takes 194 µs of processor time. So little is gained by handing a socket on, and there's a
  price: all connections then come from one port, by which anybody on the way can tell that they're one client's.
- **It can be told to hand its socket to the next connection** all the same, for many short sessions in turn. On an M1
  Max that made 2 to 4% more sessions a second. swurl then keeps up to four for five seconds, each for the same server,
  address, and TLS settings. The old connection must have finished its handshake, had no error, and sent its goodbye.
  One `recv` with `MSG_DONTWAIT` must then find the socket empty, since a datagram there may mean that the server hasn't
  noticed the end. swurl's connection ID is empty, so only the two addresses and ports say which connection a datagram
  belongs to. A late one from the old connection does no harm, because it doesn't open with the new keys.
- **A socket handed on gets 150 ms to be answered**, or twice the earlier connection's round trip if that's longer. The
  server, or something on the way, may still take its port for the old connection. Without an answer by then, or after
  an error, the same address is tried on a new socket beside the old one, and TCP's turn comes only after that. Early
  data always goes from a new socket. A socket that an `EventQueue` has watched isn't kept: only closing it ends the
  queue's interest, and its events would wake the loop for the next owner.
- **Sessions are resumed.** A TLS ticket from an earlier connection saves the certificate and its check, and with early
  data also a round trip. The server shows no certificate then, so swurl checks the first connection's chain again
  before it offers the ticket, by the time, roots, and revocation lists as they are now. A `Client` keeps its own
  tickets. WebSockets and WebTransport sessions share the process's, so the second connection to a server is a resumed
  one there too: over `wss` it takes 16 to 39% of the instructions (M1 Max). Of WebTransport sessions an M3 Ultra makes
  1,386 a second when they're resumed, for 174 µs of processor time each, and 1,321 with the full handshake, for 194.
- **A chain of certificates is checked once.** Where a server gives no tickets, swurl remembers for five minutes that a
  chain was good: for the same host, with every byte the same. 500 connections one after another took 798 million
  instructions that way on an M1 Max, and 1,070 without. That the server has the certificate's private key is checked
  every time.
<!-- src: swurl/RESULTS.md "2026-12-28: A socket of its own again, or handed on by name" (1,116 → 1,161, 1,085 → 1,120 sessions a second, M1 Max), "2026-12-28: A socket kept for the next connection"; swurl KeptSockets.swift DatagramSocketUse (.own is Resolver.swift's default); Tools/probes/results/M3-Ultra-2026-12-30/summary.tsv (9.3 µs); WebTransportComparison/RESULTS.md "2026-12-31" (ours (waits), full handshake 1,321/s and 194 µs, resumed 1,386/s and 174 µs); swurl/Sources/SwurlCore/ConnectionRace.swift; KeptSockets.swift, ProtocolRace.swift (keptSocketPatience), QUICSession.swift (leavesSocket); BytesSockets/NameLookup.swift; swurl/Sources/SwurlCore/WebSockets/ThreadedHandshake.swift; swurl/ARCHITECTURE.md; HTTPBytes/WRITEUP.md "Racing QUIC and TCP", "Resumed TLS sessions and early data" -->

## 12. What the programs measure

### 12.1 swerf against iperf3

M3 Ultra, loopback, client and server of the same program, two passes of five rounds of a second in turns, iperf3
3.22.2. The rates are both passes' medians, and milliseconds are processor time of both ends for each GB received, the
mean of both passes. §1.2 has the same runs as a figure; here are all rows, and the processor time by end. What to look
for is which end the time is saved at:

| Case | iperf3, Gbit/s | swerf, Gbit/s | Client, ms/GB: iperf3, swerf | Server, ms/GB: iperf3, swerf |
|---|--:|--:|--:|--:|
| TCP | 61.2, 60.5 | **62.6, 61.2** | 90, **40** | 50, **37** |
| TCP, the server sends (`-R`) | 58.4, 56.4 | **62.2, 60.4** | 57, **37** | 93, **38** |
| 4 streams | 31.9, 31.2 | **67.7, 65.1** | 220, **120** | 234, **35** |
| 8 streams | 31.6, 30.9 | **64.8, 63.1** | 218, **124** | 228, **43** |
| Both directions | 38.5, 36.5 | **60.0, 59.4** | 185, **42** | 180, **42** |
| `sendfile` (`-Z`) | 53.2, 53.0 | **66.3, 63.4** | 149, **109** | 75, **37** |
| 1 KB a call | 9.75, 9.50 | **10.35, 10.26** | 829, **767** | 582, **101** |
| TCP at 1 Gbit/s | 1.00, 1.00 | 1.00, 1.00 | 556, 479 | 358, 200 |
| UDP, unlimited | 13.8, 13.6 (49% lost) | **32.3, 32.0** (0% lost) | 584, **248** | 213, **42** |
| UDP, 1,400 bytes | 2.62, 2.59 | **3.30, 3.29** | 3,060, **2,429** | 1,147, **170** |
| UDP, 1,400 bytes, 4 streams | 3.45, 3.28 (51% lost) | 3.23, 3.25 (0% lost) | 9,344, **2,464** | 2,262, **209** |
| UDP, 1,400 bytes at 1 Gbit/s | 1.00, 1.00 | 1.00, 1.00 | 4,907, **2,798** | 1,716, **240** |
<!-- src: swerf/RESULTS.md "2026-12-31: against iperf3 3.22.2 on the M3 Ultra" -->

The receiving end gains most: 35 to 43 ms for a GB over TCP, whatever iperf3 needs, because it waits for a millisecond's
worth and reads it into memory that's in cache (§4.8, §5.2). With four streams of small datagrams the rates are a tie,
for a quarter of the processor time and without the loss.

TCP at a fixed 1 Gbit/s moves so little in a second that the clock's hundredths decide: swerf's two passes gave 559 and
799 ms for a GB, iperf3's 1,030 and 797. And iperf3 wins where a call moves a single byte over two streams (18.4 against
11.8 Mbit/s on an M1 Max), since a stream's own thread has nothing to switch between. swerf's allocations don't grow
with what is sent: 11 for a TCP sender and 15 for a receiver, 9 and 18 for UDP.
<!-- src: swerf/RESULTS.md, notes under the same table; "2026-12-25 …" (M1 Max: -l 1 -P 2; allocations: gates) -->

### 12.2 swurl

The comparison with curl, libcurl, URLSession, AsyncHTTPClient, and Rust's clients, in processor time, instructions, and
wall time, is in [Fast HTTP Networking in Swift](../HTTPBytes/WRITEUP.md#153-clients-in-one-process). In one line: on an
M3 Ultra swurl's blocking client needs the least processor time of ten clients, or within 2% of it, in 59 of 60 rows,
and the best of the others needs 1.5 times as much in the middle row.
<!-- src: swurl/RESULTS.md "2026-12-31 …", In one process, notes -->

### 12.3 swing against ping

A ping is the smallest transfer there is: one packet out, one back, and nothing to batch. So it shows what a program
can't save. M3 Ultra, over loopback, the fewest of 15 runs for one packet and of 7 for 1,001; what the kernel does for
the process is included:

| | ping | swing |
|---|--:|--:|
| One packet: wall time | **6 ms** | 8 ms |
| One packet: instructions, cycles | **23.7 M, 8.5 M** | 42.2 M, 14.5 M |
| 1,001 packets: instructions | **106 M** | 128 M |
| 1,001 packets: cycles, two passes | 138 M, 128 M | 124 M, 145 M |
| 1,001 packets over IPv6: instructions | **108 M** | 127 M |

Starting swing costs 19 million instructions and 2 ms more than ping, for the Swift runtime and the argument parser, and
that is nearly the whole difference with a thousand packets too. In cycles neither is ahead in both passes. swing's own
code is 4,000 instructions a packet, without an allocation; the rest is the kernel's. There's one case where it gains
something: packets of 8 KB took 85.8 thousand instructions each on an M1 Max, and ping's 104.7 thousand, because the
checksum of the constant part is computed once and answers are compared 16 bytes at a time.
<!-- src: swing/RESULTS.md "2026-12-31: against /sbin/ping on the M3 Ultra", "Gates", "2026-12-25 …" (M1 Max, -s 8184) -->

### 12.4 The ceiling

It helps to know what the kernel can do before asking what a program loses. A C program that only writes and reads on
loopback TCP reached 7.0 GB/s with one pair of threads on an M3 Ultra, and *less* with more: 5.3 with two, 3.1 with
sixteen. (Another one, run later, has 7.8 with one pair.) A local socket pair (`AF_UNIX`), which connects two programs
on one machine without any protocol between them, gave 29.5 GB/s with one pair and 47.0 with eight. So on that machine
more loopback connections don't carry more, whatever the program does, and swerf's 62.6 and 67.7 Gbit/s, which are 7.8
and 8.5 GB/s, are at that limit.
<!-- src: SocketStream/RESULTS.md, the ceiling probe (M3 Ultra, 2026-11); Tools/probes/results/M3-Ultra-2026-12-30/sys-loopback.tsv (tcp 7.815 GB/s); 62.6 and 67.7 Gbit/s / 8 = 7.8 and 8.5 -->

## 13. What sockets and peers do

The manual pages say what calls do. These are the things they leave out, and each cost us a bug or a wrong measurement.

**Sockets**

- A low-water mark near the socket's capacity may never be reached: the sender has stopped before (§4.4). Ask for a
  quarter of a fixed buffer at most.
- A deadline that is looked at after the work it was for has often passed. A loop that first uses what a wait has
  brought, and then looks whether that wait is over, counts it as expired. swurl's did, and so it stopped gathering on a
  busy machine, where that helps most. Every test passed; counting real and false expiries showed it.
- `poll` says that a named pipe can be written to when the write would block. Neither `kevent` nor `poll` hears what's
  written to a named pipe while they wait; `select` does.
- A program's output may not block, because another program that shares it set it so. Then a `write` to a full pipe
  fails instead of waiting, and the output has to be waited for: of 1,500 replies, swing printed 1,110 before it did
  that.
- `setsockopt` with a Swift `Int` passes 8 bytes, and the option wants 4. `SocketOptions` takes an `Int32` and nothing
  else.
- If a connection was reset before the server took it, `accept` returns a socket that refuses every option. That isn't
  an error of the server's.
- A TCP port that's bound but not listened on doesn't refuse a connection. macOS drops what comes for it, without a
  word, and the client waits. Whoever wants to test a refusal needs a port that nobody has.
- `sendfile`, `writev`, and `sendmsg` may stop anywhere, also after a signal. Each caller goes on from the count, not
  from the call.
- A UDP socket that isn't connected is slower both ways. On an M3 Ultra it received 178,000 datagrams of 1,452 bytes a
  second over loopback, and 231,000 when it was connected to the sender. Messages there and back went 33,000 times a
  second, and 41,000 connected.
- UDP sockets can get slow for every program at once. On one M1 Max `sysctl net.inet.udp.pcbcount` said that the kernel
  had 69,800 of them, and `netstat` showed 50. Making one, connecting it, and closing it took 4.3 ms, and 8 µs after a
  restart. The cause is a leak in the kernel: a UDP socket over IPv6 that's connected to a port where nobody listens,
  and is told so, is never freed, not even when its program ends. Every attempt at HTTP/3 with a `localhost` that
  listens only on 127.0.0.1 leaves one. It's a number to look at before comparing sockets' speeds with another day's,
  and the reason to have a test server listen at `::1` too.
- When a system call takes milliseconds that should take microseconds, find out why before building around it. We had
  built the handing on of sockets (§11) to save those 4.3 ms, and measured it as three times the sessions. After the
  restart it was 2 to 4%.
- A UDP socket that was shut down gives no error to who reads it: `recvmsg_x` returns 0 datagrams, at once and for ever,
  and `poll` says that it's readable. So 0 without an error is the end. A loop that doesn't take it for that asks again
  at once: a cancelled connection used a whole core for 30 seconds.
- When the kernel's memory for networking runs out, it ends sockets of its own accord. We saw it with test suites
  running side by side, each with hundreds of bodies that nobody read. Every call on such a socket fails with
  `ENOTCONN`, on a UDP socket too, and `poll` says for ever that it's readable. A loop that takes any error for "nothing
  there" then never rests. swurl goes on waiting only after the few errors that pass, such as `EAGAIN`, and any other
  ends the connection.
- "Nothing left to send" has to be asked of every layer that can hold bytes. The last TLS record of a batch hadn't
  fitted and stayed with the code that seals records. The connection looked only at its own queue, found it empty, and
  the record waited until something else was sent.
- A send that fails doesn't end the receiving. What has come already can still be read, and the reason why the server
  closed is often in it. The end is told once nothing is left to read.
- What a process is charged isn't what the machine did. On loopback a thread in the kernel moves the packets, and
  neither program's time includes it.

**Peers**

- With TCP the kernel acknowledges for a program that's busy. With QUIC in the process nobody does, unless the program
  calls it. A task took a message from a WebSocket over HTTP/3 and went off to work with it, and the server heard
  nothing for 15 seconds. So the shared thread (§10.4) looks 10 ms after a message was taken, and never while nothing
  comes. A client by calls that wait answers only while it's called.
- Numbers in packets are bounded before they're added to anything. Two streams of datagrams numbered near 2⁶³ stopped a
  server.
- What a peer says must not decide how long to wait. Each wait has the program's own deadline, and a repeated packet
  doesn't renew it.
- A server that acknowledges packets it never received makes a client send too fast. BytesQUIC leaves a packet number
  out now and then, and an acknowledgement of it ends the connection.
- Limits are counted in work, not bytes: records without data, header frames without an end, retries, nonces called
  stale.
- Sizes, nesting, and counts are limited before anything is allocated. [Vectorized JSON in Swift](JSON.md) shows that
  for messages.
<!-- src: LESSONS.md 2026-12-24, 2026-12-25, 2026-12-27 ("One session for many tasks", its last three), and 2026-12-28 ("When a test hangs now and then": SO_ISDEFUNCT); QUICSession.swift receiveDatagrams, ParallelExchange.swift isFull; swurl/ARCHITECTURE.md "WebSockets and WebTransport" (lookLater, giveUpSending); WebTransportComparison/RESULTS.md "2026-12-31" (what UDP does by itself: connected 231,426 datagrams and 41,494 trips a second, unconnected 177,691 and 33,058); LESSONS.md "A socket for the next connection (2026-12-28)", "One socket for many connections (2026-12-28)" (udp6_ctlinput); swurl/RESULTS.md "2026-12-28: A socket kept for the next connection" (4.3 ms, 8 µs); swerf/ARCHITECTURE.md "What the other end says is untrusted"; swurl/ARCHITECTURE.md -->

## 14. How it is tested

Network code meets conditions that no test machine has by itself: loss, delay, peers that stop in the middle or lie. So
most tests bring their own network.

- **Protocols in memory.** Input is cut at every byte, packets are lost, repeated, and reordered by a script, and time
  is a number that the test advances. No test waits for a real clock.
- **Whole connections at random.** Windows, sizes, resets, priorities, and early data are drawn from a seed, on a
  network that loses, delays, reorders, and doubles packets. Everything written has to arrive, the connection may
  neither stall nor spin, and its counts are counted again after every step.
- **Hostile peers**, written for the purpose, frame by frame.
- **Test servers as strict as the rules.** Ours acknowledged data that a real server couldn't have read yet, since the
  client's last handshake message was missing, and didn't count the bytes of a stream that was reset. Each hid a fault
  in the client.
- **Against the real program.** swerf and iperf3 talk to each other in both roles; swing's output is compared with
  ping's line by line; swurl and curl run about a thousand command lines against one scripted server.
- **Against other implementations**: nginx, Caddy, OpenSSL, and servers on the internet.
- **A test that hangs one time in eight is a finding.** Three faults showed only as tests that failed now and then on a
  busy machine. The tests are run 40 times, eight at once, and whoever waits says what for, but only after a few
  seconds: printing at once hid the fault.
- **Counts as limits.** Allocations and instructions are recorded, and a change that raises them fails.
- **Fuzzing once under AddressSanitizer.** Millions of mutated QUIC packets had passed over an 8 MB over-read, because
  the bytes it read were mapped.
<!-- src: HTTPBytes/WRITEUP.md "The client connections, QUIC, and swurl"; swerf, swing ARCHITECTURE.md; BytesQUICTests SendingSimulationTests.swift; LESSONS.md "One session for many tasks" -->

## 15. Limits and open ends

- **macOS only, for the fast paths.** BytesSockets is written for kqueue and macOS' batch calls. Linux has better calls
  for datagrams (`UDP_SEGMENT`, `UDP_GRO`, `io_uring`), and nothing here uses them.
- **The batch calls are private.** Apple's own networking uses them, but they could change; then datagrams go one at a
  time.
- **Nothing of what Network framework does for an app**: no change of network in the middle of a connection, no proxies
  asked from the system (§3.1).
- **Clients only** for TLS and QUIC.
- **QUIC lacks** connection migration, ECN, and any congestion control but CUBIC, which much random loss slows down.
- **No run between two machines**: everything above is loopback or a relay on one machine. Real network cards have costs
  of their own, and offloads that loopback lacks.
- **The connection loop decrypts on one thread.** For many large downloads at once, handing records to other cores would
  help the clock.

## Glossary

- **acknowledgement**: a receiver's word that bytes or packets have arrived; what isn't acknowledged is sent again.
- **BSD sockets**: the interface of system calls by which programs on Unix systems use the network.
- **congestion control**: finding out how fast a network can take data, and sending no faster.
- **congestion window**: how many bytes may be on their way without an acknowledgement.
- **CUBIC**: a rule for the congestion window's size, named after the curve by which it returns to the size where a
  packet was lost.
- **datagram**: a packet with a beginning and an end, which arrives whole or not at all; also a message of that kind
  inside QUIC.
- **descriptor**: the number by which a process names a socket, file, or queue that the kernel keeps for it.
- **driver**: the loop that moves bytes between a socket and a protocol that does no I/O.
- **DSCP**: the field of an IP header that asks routers for a kind of service, such as low delay.
- **`EAGAIN`**: the error of a non-blocking call that would have to wait; "not now".
- **edge-triggered**: told when something new happens (`EV_CLEAR`).
- **explicit congestion notification (ECN)**: routers mark packets when they're nearly full, and don't have to drop
  them.
- **filter**: the kernel's piece of code that decides whether a knote has something to tell.
- **handshake**: the exchange that begins a connection: TCP's agrees on numbers to count from, TLS's on keys.
- **high-water mark**: how many bytes a socket's buffer may hold.
- **hop**: a task's move from one thread to another.
- **`iovec`**: an address and a length; calls that take several pieces take an array of them.
- **knote**: the kernel's record that one kqueue watches one thing about one descriptor.
- **kqueue**: a list, kept in the kernel, of what a program wants to hear about, and the queue of what has happened.
- **level-triggered**: told for as long as something is so.
- **loopback**: the interface by which a machine talks to itself.
- **low-water mark**: how many bytes have to be there, or how much room, before anybody is woken.
- **mbuf**: the kernel's buffer for a packet or a part of one.
- **`msghdr`**: the structure that describes one message: its pieces, its address, and what goes beside it.
- **Nagle's algorithm**: TCP's holding back of small pieces while earlier data isn't acknowledged.
- **non-blocking**: of a socket whose calls fail with `EAGAIN` where they'd have to wait.
- **pacing**: sending packets evenly over a round trip and not in one burst.
- **protocol control block**: TCP's or UDP's own record of a socket: addresses, ports, and what was sent and
  acknowledged.
- **QUIC**: a protocol over UDP that does what TCP and TLS do together, with many streams in a connection.
- **receive buffer, send buffer**: where the kernel keeps what has come and wasn't read yet, and what was sent and isn't
  acknowledged yet.
- **receive window**: how much more a receiver has room for, as it tells the sender.
- **record**: the piece of up to 16 KB that TLS encrypts as a unit.
- **ring**: a buffer used round and round.
- **round trip**: the time from sending a packet to having its answer.
- **stream**: bytes in order without borders; TCP has one each way, QUIC many.
- **system call**: a program's request to the kernel.
- **TCP**: the protocol that carries a stream of bytes in order, and repeats what was lost.
- **TLS**: the protocol that encrypts a stream and proves who the server is.
- **UDP**: the protocol that carries datagrams and promises nothing.
- **wake-up**: making a sleeping thread run again, by the kernel or by another thread.

## Further reading

- Apple's [TN3151: Choosing the right networking
  API](https://developer.apple.com/documentation/technotes/tn3151-choosing-the-right-networking-api), and the talk that
  introduced [Network framework](https://developer.apple.com/videos/play/wwdc2018/715/) and its stack in the process.
- The manual pages on a Mac: `man 2 kqueue`, `man 2 recv`, `man 2 connectx`, `man 4 tcp`, `man 2 setsockopt`.
- [Apple's kernel source](https://github.com/apple-oss-distributions/xnu): `bsd/kern/kern_event.c` is kqueue,
  `uipc_socket.c` and `uipc_socket2.c` beside it are sockets and their buffers.
- [Fast HTTP Networking in Swift](../HTTPBytes/WRITEUP.md): HTTP on top of all this, and swurl's measurements.
- [Vectorized JSON in Swift](JSON.md): the messages that swerf's two ends exchange.
- [Fast Swift for Binary Data](OPTIMIZATION.md): buffers, spans, and async pipelines.
- [Fast, Safe Cryptography in Swift](CRYPTO-OPTIMIZATION.md): records and handshakes from the inside.
- [RFC 9000](https://www.rfc-editor.org/rfc/rfc9000), [9001](https://www.rfc-editor.org/rfc/rfc9001), and
  [9002](https://www.rfc-editor.org/rfc/rfc9002): QUIC, its use of TLS, and loss recovery. [RFC
  8899](https://www.rfc-editor.org/rfc/rfc8899): finding the packet size. [RFC
  9406](https://www.rfc-editor.org/rfc/rfc9406): HyStart++. [RFC 9438](https://www.rfc-editor.org/rfc/rfc9438): CUBIC.
  [RFC 9221](https://www.rfc-editor.org/rfc/rfc9221): datagrams in QUIC.
- [RFC 8446](https://www.rfc-editor.org/rfc/rfc8446): TLS 1.3.
