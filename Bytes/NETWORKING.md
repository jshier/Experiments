# Fast networking in Swift: sockets, TLS, and QUIC on Bytes

Network code is fast when it asks the kernel for little, wakes up seldom, and touches each byte once. This page explains how
the networking built on Bytes does that on macOS: the sockets, waiting, and batching at the bottom, TLS and QUIC as state
machines that never touch a socket, and the few lines of driver between them. Each technique comes with what it measured.

**What is described here.** Three modules of Bytes, our Swift package for binary data: **BytesSockets** (kqueue, datagrams in
batches, addresses, lookups), **BytesTLS** (a TLS 1.3 and 1.2 client), and **BytesQUIC** (a QUIC client), the last two on the
cryptography of BytesCrypto. And four programs that use them or their neighbors: swurl, a curl in Swift; swerf, an iperf3 in
Swift; swing, macOS' ping in Swift; and SocketStream, an experiment with MQTT over async sockets.

**How to read it.** §1 has the map and the results, §2 where the time goes and what Swift adds to a system call. §2.3 explains every system call
that the rest mentions, with how Swift makes it. §3 to §6 are the parts every program shares: protocols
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

Once the obvious was done, the kernel's share was what remained: `sendto`, the call that sends, was 40% of an HTTP/2 upload, and `recvfrom`, the one that receives, 53% of a
download before receives were batched. Parsing HTTP doesn't show in either.
<!-- src: HTTPBytes/WRITEUP.md "What's left is the kernel's" -->

**Measure the processor, not only the clock.** On loopback both ends and the kernel share the machine, so a faster client may only make
the server the bottleneck. Processor time, instructions, and system calls say what the program costs. They also say what it costs on
a network slower than itself, where the wall clock says nothing.

### 2.1 What Swift adds to a system call

Nothing that shows, if the wrapper is written for that. Swift calls C functions directly, and C structures such as `kevent`, `iovec`, and `msghdr` have the
same layout in both languages, so there's nothing to convert. What can cost something is the Swift around the call. BytesSockets keeps each of these away from it:

| What could cost | What is done instead |
|---|---|
| A closure for a buffer's address, allocated or called through a pointer | Closures that don't escape, so they live on the stack. The generic functions that take them can be compiled into the module that calls them |
| A class with a reference count around each descriptor | `~Copyable` structs: one owner, and a `deinit` that closes the descriptor |
| An array of `iovec` or `msghdr` made for each call | Made once and kept with the buffers, or a tuple or `InlineArray` in place |
| An error thrown for "nothing there yet" | The call's own count comes back, and `errno` is looked at only when it's negative. What does throw has a typed error, which needs no box, and at most four words, which fit in registers. A fifth word had made every function on the way move the error through memory, thrown or not: 1% more instructions to read a response |
| Copying bytes to hand them on | Spans: an address and a length that the compiler won't let outlive the buffer |
| Looking for the time | `now()` reads the clock without a system call |

This is the whole of swurl's receive, for any buffer:

```swift
static func receive(from descriptor: Int32, into buffer: inout ByteBuffer, _ flags: Int32) -> Int {
    var result = 0
    buffer.withFreeCapacity { span, written in
        // Unsafe: `recv` writes at most the span's size into it. Safe: that's the size it's given.
        result = span.withUnsafeMutableBytes { unsafe recv(descriptor, $0.baseAddress!, $0.count, flags) }
        written = Swift.max(result, 0)
    }
    return result
}
```

The kernel writes straight into the free end of the buffer. The buffer learns how many bytes are new, and nothing is copied or allocated.

**Unsafe code stays at the call.** The kernel takes addresses, so somebody has to pass them. BytesSockets does it in the line that makes the call. With
Swift's strict memory safety each such line says `unsafe`, and a comment beside it says why it's sound: usually that the count passed is the
span's own. Callers see spans, counts, and descriptors.

**The compiler checks what C programs get wrong.** `unread`, the bytes waiting in a buffer, is a span that borrows the buffer. While it's in use, code that would receive into the buffer, grow it, or
let it go doesn't compile. This costs nothing when the program runs. It's what makes parsing in the receive buffer (§5.2) practical, because otherwise a
careful programmer makes a copy. One place needs a rule in its stead: output that is gathered and written later keeps addresses past the borrow.

**Some calls aren't in Swift's view of the system.** `recvmsg_x` and `sendmsg_x` are in no public header, so they're looked up by name once, and each batch
keeps their addresses. `FIONBIO` is a C macro that Swift doesn't import. Its value is written out, which makes a socket non-blocking in one `ioctl`
where `fcntl` needs two calls, one to read the flags and one to write them.

How little is left can be counted. A packet that swing sends and gets back takes 86.5 thousand instructions, and all of swing's own code is 4 thousand of them.
<!-- src: Bytes/Sources/BytesSockets/*.swift; swurl/Sources/SwurlCore/Connection.swift (receive(from:into:_:), sendPlainly); SocketOptions.setNonblocking; DatagramBatch.systemCall and init; Bytes/Sources/Bytes/Buffers.swift; swing/RESULTS.md (86,500 and 4,000); swurl TransferError.swift, LESSONS.md "A socket for the next connection" -->

### 2.2 What a system call is, seen from Swift

A program can't touch the network itself. It asks the kernel, and a **system call** is how: the program puts a few numbers and addresses into registers and executes one special instruction.
The processor goes on in the kernel, which checks what it was given, does the work or puts the thread to sleep until it can, and comes back with one number.

In Swift this looks like any other function. `import Darwin` brings in the C library's declarations, and `recv(descriptor, address, count, flags)` compiles to a direct call of the C function, which makes the system call.
All of them share four habits, and the code around each call follows from those:

- **A socket or file is a number**, its *descriptor*: an index into a table that the kernel keeps for the program. It's an `Int32` in Swift, and it means nothing by itself. Once closed, the number may go to the next thing that is opened. That is why one
  `~Copyable` value owns each one, and why closed ones need the care of §4.1.
- **The answer is a count, or -1.** The reason for a -1 is in `errno`, which the next call that fails overwrites. So it's read at once, before anything else is called, and saved if something has to be closed first.
- **Memory is passed as an address and a size, and only for the call.** The kernel copies what it needs before it returns, and keeps no address. So a buffer only has to stay where it is until then, which is what a closure
  such as `withUnsafeBytes` promises. The size comes from the same span as the address.
- **A call that has nothing to do yet blocks**: the thread sleeps until there is something. A socket can be made *non-blocking*. Then the call fails at once with `EAGAIN`, which means "not now" and isn't an error. The flag `MSG_DONTWAIT` asks for that in
  one receive or send only.

So nearly every use of a call has three outcomes besides success, and one `switch` for them:

```swift
if count >= 0 { return count }
switch errno {
case EINTR: continue                 // a signal came first: ask again
case EAGAIN: …                       // nothing there, or no room: wait, then ask again
case let error: throw .system(error) // the real thing, as a typed error
}
```

**The names in a profile differ a little.** `recv` and `send` are C functions over the system calls `recvfrom` and `sendto`, which can also name an address. Tools that count system calls show those names, and so do the figures here that come from them.

### 2.3 The calls used here, one by one

Each is explained once here. The later sections use the names alone.

**Making a connection**

| Call | What it does | How Swift makes it |
|---|---|---|
| `getaddrinfo` | Finds a name's addresses. A library function, not a system call: it asks the system's resolver and blocks until that answers | On a thread that can be left behind. When it's done, the thread closes its end of a pipe, which wakes whoever waits. The C list is copied into `SocketAddress` values and freed (§11) |
| `socket` | Makes a socket and returns its descriptor: `SOCK_STREAM` for TCP, `SOCK_DGRAM` for UDP | Through `Descriptors.openSocket`, which also marks it to be closed in programs that this one starts (`FD_CLOEXEC`). The descriptor goes into the value that will close it |
| `setsockopt`, `getsockopt` | Set and read one option of a socket: a level, a name, and a value by address and size | Through `SocketOptions`, which takes an `Int32` for the options that are a C `int`, and the value's own size for all others (§13) |
| `ioctl`, `fcntl` | Change how a descriptor behaves. Here, whether its calls block, and whether a started program gets it | One `ioctl` with `FIONBIO` (§2.1). One `fcntl` with `F_SETFD` for each new socket, accepted socket, or pipe's end, since macOS has no flag for it in `socket` or `accept`. A child process that had the socket too would keep the connection open after it's closed here |
| `connect` | TCP: starts the handshake and blocks until it's over. On a non-blocking socket it returns `EINPROGRESS`, and the socket becomes writable when it's over. UDP: sends nothing, and only fixes the other end, so that sends need no address and only its datagrams arrive | `SocketAddress` holds a `sockaddr_storage`, which has room for any kind of address, and lends it as the `sockaddr` that C wants. How a non-blocking one ended is asked with the option `SO_ERROR` |
| `bind`, `listen`, `accept` | A server's side: take a port, let connections queue up there, and take the next one as a new descriptor | swerf's server. The listening socket is watched like any other |
| `shutdown` | Says that nothing more will be sent, while receiving goes on | swerf, at the end of a stream |
| `close` | Gives the descriptor back, and with the last one the socket | In a `deinit`, so it can't be forgotten or done twice. A `deinit` can't report a failure. For a file, where a failure means lost data, swurl closes by hand and looks at the result |

**Waiting**

| Call | What it does | How Swift makes it |
|---|---|---|
| `kqueue` | Makes a queue of events, itself a descriptor | Once, by `EventQueue` or `SocketGathering` |
| `kevent` | Changes what the queue watches, waits, and returns what happened, all in one call | With two arrays that are kept: changes in, events out (§4.1). `NOTE_LOWAT` in a change means "only from so many bytes on" (§4.2) |
| `poll` | Waits for any of a few descriptors that are listed anew in each call. Its time limit is in whole milliseconds | For a few sockets: one as a local value, two as a tuple on the stack, the attempts of a race as an array. `waitUntilReady` turns a deadline into the time that's left, rounded up so that it never wakes early, and asks again after a signal |
| `select` | The oldest of the three: a set of bits, one for each descriptor below 1,024 | In `waitUntilReadable`, for waits where a named pipe may be among them: the others don't hear what's written to one while they wait (§13) |

**Receiving**

| Call | What it does | How Swift makes it |
|---|---|---|
| `recv` | Copies what has arrived into one buffer, up to its size, and blocks if there's nothing. For TCP, 0 means that the other end has finished; for UDP, one call is one datagram | Into the free end of a `ByteBuffer` (§2.1). With `MSG_PEEK` it looks without taking anything, which shows whether an idle connection is still silent (§11) |
| `readv` | The same into a list of buffers, filled one after the other | swerf: a list made once, which names the same 64 KB eight times (§5.2) |
| `recvmsg` | One datagram, and what the kernel knows about it: who sent it, when it came | `DatagramReceiver`, for swing: a `msghdr` on the stack that points at memory made once |
| `recvmsg_x` | Many datagrams, one for each message in an array | `DatagramBatch` (§7) |

**Sending and writing**

| Call | What it does | How Swift makes it |
|---|---|---|
| `send` | Copies one buffer into the socket's own and returns how many bytes it took. If there's no room, a blocking socket waits for it, and a non-blocking one takes a part or fails with `EAGAIN`. Success means that the kernel has the bytes, not that they have arrived | From a span, with `MSG_NOSIGNAL` (§6.2) |
| `sendmsg`, `writev` | The same for a list of pieces. `writev` takes the list alone and works on files too; `sendmsg` wraps it in a `msghdr` and takes flags | The list is a tuple, an `InlineArray`, or memory made once, never a new array (§5.2, §6.1) |
| `write` | One buffer to any descriptor: a file, a pipe, a terminal, a socket | swurl's output uses it when there's only one piece |
| `sendfile` | Sends part of a file over a socket. The kernel reads the file itself, and nothing passes through the program | The length goes in and comes back in the same variable, passed with `&`. What was sent is there even if the call failed, so it's looked at before `errno` |
| `sendmsg_x` | Many datagrams in one call | `DatagramBatch` (§7) |

**Memory**

| Call | What it does | How Swift makes it |
|---|---|---|
| `mmap` | Gives the process new pages, zeroed, each made when it's first touched | `ByteBuffer`, for more than 256 KB, without a file behind it (§5.4) |
| `munmap` | Gives them back to the kernel at once | When that buffer goes |

**A list of pieces is plain memory.** An `iovec` is an address and a length, 16 bytes. This is the list for a request's head and body, and there's nothing in it for Swift to allocate or free:

```swift
var vectors = (
    unsafe iovec(iov_base: UnsafeMutableRawPointer(mutating: head.baseAddress), iov_len: head.count),
    unsafe iovec(iov_base: UnsafeMutableRawPointer(mutating: body.baseAddress), iov_len: body.count)
)
// … a msghdr that points at the two, then
return unsafe sendmsg(descriptor, &message, MSG_NOSIGNAL)
```

`UnsafeMutableRawPointer(mutating:)` is there because C has one `iovec` for reading and writing. `sendmsg` only reads.

**Two that look like system calls and aren't.** `now()` calls `clock_gettime_nsec_np`, which works the time out from the processor's own counter without entering the kernel. That is why code here may ask for it often. And `dlsym`, which finds `recvmsg_x` and `sendmsg_x` by name,
is a lookup in the libraries that are already loaded. It returns an address, which is cast to a Swift function type with C's calling convention, and from then on a call through it costs what any call through a pointer costs.
<!-- src: Bytes/Sources/BytesSockets (NameLookup, BlockingCall, SocketAddress, SocketOptions, EventQueue, ReceiveBatching, Deadline, DatagramReceiver, DatagramBatch, Clock); swurl Connection.swift (receive(until:), sendPlainly, sendFile, isQuiet, open, finishConnecting), ConnectionRace.swift, SwurlCommand/Output.swift (flush, succeed); swerf Server.swift, Sockets.swift, SendBytes.swift, ReceiveBytes.swift; manual pages recv(2), sendfile(2), connect(2), close(2); swurl/RESULTS.md for recvfrom and sendto as traced names -->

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

A **kqueue** is a list that the kernel keeps for a program: what it wants to hear about. One call, `kevent`, does everything with it. It takes a list of changes ("watch this socket for
writing"), waits, and writes the events that happened into memory the program gives it. Many programs call it once for each change, and once more to wait.

`EventQueue` is a `~Copyable` struct around that call. Asking to watch something only appends a change to an array. The array goes along with the next wait, so changing what is watched costs no system
call of its own.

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

**Two arrays, used again and again.** The changes are an array that is emptied after each wait but keeps its memory. The events are an array of 64, made with the queue. A `kevent` structure is 32
bytes, so that's 2 KB. After the first few turns, waiting allocates nothing. If more than 64 things have happened, the rest come with the next wait.

**An event is an enum, made when it's asked for.** `event(at:)` reads one kernel structure and returns `.readable(descriptor)` or one of the others, a small value without
a reference. The caller finds its own state by the descriptor. In swurl that's an array with the descriptor as the index: no search, no hashing, and no address of a Swift object
left with the kernel, which would have to be kept alive for it.

**Events say how things are, not what changed.** A socket that still has bytes is reported by every wait. So a loop may take only a part and go on to the next socket, and will hear of the first one again.
With kqueue's other mode, `EV_CLEAR`, it would have to empty each socket or remember that it didn't. Only wake-ups use that mode, since they have nothing that could be read.

**Once means once.** Room for writing is nearly always there, and a loop that watched for it all the time would never sleep. So it's asked for only when a socket was full, and as a one-shot: the kernel
forgets it with the event, and no change is needed to take it back.

**Another thread can end the wait** with a `Waker`, a small value that holds only the queue's descriptor. It triggers a user event in the same queue, and several wakes before a wait count as one. The event is registered when the queue is made. In
the first version it was registered with the first wait, and a wake that came earlier was lost.

**Closing needs care.** The kernel forgets a closed descriptor by itself, but a saved change still names its number, and the next socket opened may get the same one. `forget` takes such changes back.

**Errors come as events.** If a change can't be made, the kernel says so in the list of events, and the others are made all the same. For a socket that can't be watched for reading, `event(at:)` says that it's readable:
the read then fails with the real reason, in the place where read errors are handled anyway.

**Deadlines are absolute times** on a clock that doesn't jump (`CLOCK_UPTIME_RAW`). A loop that waits five times for one answer passes the same
deadline five times, and has nothing to subtract.
<!-- src: Bytes/Sources/BytesSockets/EventQueue.swift, Deadline.swift, Clock.swift; Bytes/Tests/BytesSocketsTests/EventQueueTests.swift; swurl/Sources/SwurlCore/ParallelClient.swift (connectionsByDescriptor, close) -->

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

**Small answers can be gathered too**, though nobody knows how long they'll be. With eight or more requests open on one HTTP/2 connection, swurl's loop
asks for the mean size of the answers so far, times half of the open requests, and waits 0.2 ms at most. Without that, each answer wakes the loop to send one
request in its place. 10,000 answers of 13 bytes, 50 at once, went from 627 to 399 million cycles (M1 Max). After a wait that ran out, the next receives
go without one, twice as many after each failure: from a server a millisecond away, answers come in clumps, and their rate promises more than arrives.
<!-- src: swurl/RESULTS.md "2026-12-26: many small responses at once"; ParallelClient.gatherResponses; HTTPBytes/WRITEUP.md "Many small responses, gathered" -->

**Why not `SO_RCVLOWAT`?** It is the portable form of the mark, a socket option set with `setsockopt`. It has no time limit, and it stays on the socket for every wait after.

### 4.3 A single wait without a queue

A program with one socket and no loop has no use for an `EventQueue`. `SocketGathering` is a small queue for one wait: a one-shot
event with a mark and a limit in nanoseconds. `poll`, the simpler call for waiting (§2.3), has neither a mark nor any time under a millisecond.

### 4.4 One turn of a loop

swurl's loop for many transfers shows how the pieces fit together. Each turn does the same things in the same order:

1. **Send** what the last turn left to send: new requests, acknowledgements, and window updates of one connection go together.
2. **Find the nearest deadline** among time limits, retries, QUIC's timers, and batches being waited for.
3. **Wait once.** The changes saved since the last turn go along.
4. **Use the events**: receive where there are bytes, go on sending where there's room.
5. **See to the timers** that have run out, and to batches that didn't come in time. A connection that has just received its batch in this turn isn't late, however long the work took.
6. **Take over new connections**, made by helper threads. This comes last, because a new socket may have the number of one that was closed earlier in the turn, and events of the old one may still be in the list.

Three habits keep the number of calls down. A connection remembers what it's watched for, so asking for the same again saves no change. Low-water marks are powers of two, so that a rate that wobbles doesn't
change them each time. And after a receive the loop doesn't try again to see whether there's more: the queue will say so, after the other connections have had their turn.
<!-- src: swurl/Sources/SwurlCore/ParallelClient.swift (fill, turn, watchReading, setMark, endGatherings, receive(on:)); ReceiveBatching.mark's rounding -->

## 5. Receiving a stream

### 5.1 `ByteBuffer`: filled at the end, emptied from the front

A stream has no borders. A receive may end in the middle of a header, a TLS record, or a number, and the rest comes with the next. So received bytes need a place where a
part can stay until it's whole. `ByteBuffer` is that place: one allocation, with the unread bytes somewhere in it.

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

- **It starts again at the front whenever it's empty.** That is the usual case for a reader that keeps up, and it moves nothing. It also means that the same memory is used again,
  which is still in cache.
- **Otherwise it moves only what is unread, and only when it must**: before a fill that would find less than half of the buffer free. Then the receive is a large one again. For ciphertext, what is moved is usually the beginning of one record.
- **Its memory isn't cleared first.** `[UInt8](repeating: 0, count: n)` writes every byte before the kernel writes it again. A `ByteBuffer` leaves its room uninitialized, and hands it out as an output span that counts what was written. So nobody
  can read a byte that nobody wrote.
- **It grows only when told to**, by a new allocation and one copy of what's unread. A borrowed span can't be left pointing at the old memory (§2.1).
- **It's `~Copyable`.** An array passed around may be copied when it's written to while somebody else has it too. This can't.
<!-- src: Bytes/Sources/Bytes/Buffers.swift (ByteBuffer: init, fill, compact, consume, reserveCapacity, unread); BytesTLS record limits: 16,384 + 5 + 1 + 16 = 16,406 -->

### 5.2 From the socket to the output

**Parse where the bytes landed.** swurl's `ResponseReader` parses heads and frames bodies in the receive buffer and hands slices of
it to the output, which writes them with one `writev`. There is no copy between `recv` and `write`. That is safe under one rule: **the
output is flushed before the buffer is received into, grown, or left**, on error paths too. An early version flushed on
some paths only, and showed another response's bytes.

**Gather small pieces.** A response in tiny chunks would be a `writev` with hundreds of entries, and swurl's list has 64. Pieces
under 512 bytes are copied together first, into a buffer of 16 KB that is made when the first one comes. A small copy is cheaper than another entry. A slice that begins where the last one ended only
makes that entry longer. The list is an `InlineArray` inside the output itself, so it's never allocated.

**With TLS there are two buffers.** `recv` fills one with ciphertext, and records are opened from it straight into the other. One receive may bring many records, and each is decrypted
to the place where the parser wants it.

**Don't ask twice.** A receive that got less than there was room for has emptied the socket, or nearly. A second one that only says "nothing more" is a wasted call,
so the wait comes next.

**If nobody keeps the bytes, use less memory still.** swerf's receiver only counts, so it reads into the same 64 KB again and again. One
`readv` names that buffer eight times: 512 KB a call, and nothing but those 64 KB is ever written.
<!-- src: swurl/ARCHITECTURE.md; swurl/Sources/SwurlCommand/Output.swift (collect, vectorCapacity 64, smallByteCount 512, smallCapacity 16 KB); SecureConnection.openRecords; swerf/Sources/SwerfCore/ReceiveBytes.swift -->

### 5.3 How large, and for how long

A larger buffer makes fewer calls, until it's too large for the cache. These are the sizes that were kept:

| Buffer | At first | Grows to | When |
|---|--:|--:|---|
| swurl: received, without TLS | 16 KB | 256 KB | a receive has filled it and the response goes on |
| swurl: received, with TLS | 64 KB | 256 KB | more than 1 MB is known to come |
| swurl: ciphertext received | 64 KB | 256 KB | the same |
| swurl: records to send | 66 KB | 132, then 528 KB | for an upload, once the socket has taken a full batch whole |
| swurl: a file being uploaded over HTTP/2 or HTTP/3 | none | 256 KB | the first read |
| QUIC: one stream, each way | none | 1 KB, 4 KB, 16 KB, then doubling | as data needs it, up to the stream's limit |
| QUIC: datagrams received | 8 slots | 64 slots | a batch came back full |
| swerf: received | 64 KB | never | |
| swerf: sent | 32 KB | never | |

- **Small responses never pay for large ones.** 16 KB holds a small response, head and body, in one receive.
- **64 KB of ciphertext is a measured choice.** With 32 KB a large download took 4 to 8% more processor time on an M1 Max, and more than 64 KB gained nothing. That was
  with a receive for whatever had come. Now that receives wait for a batch (§4.2), large downloads get 256 KB.
- **With TLS, where there are two of them, large buffers are given back** when a connection becomes idle. It may be kept for long, and memory held by idle ones adds up.
- **QUIC streams hand their memory on.** A stream that ends leaves its rings to a pool, as long as they're no larger than 256 KB each and 4 MB together, and the next stream
  takes one from there when its first bytes come. A hundred small requests need no new memory for the next hundred (§9.6).

**What this comes to.** Making a request and reading its answer on a kept connection over HTTP/1.1, with TLS or without, allocates nothing in swurl. Nor does downloading 100 MB. Over HTTP/2 it's one allocation a request, over HTTP/3 four. A swerf
receiver makes 15 for a whole test, whether 64 MB come or 1 GB. These numbers are limits: a build that allocates more fails its check. (For swurl the limits cover HTTP/1.1 without TLS; the others were counted.)
[HTTPBytes](../HTTPBytes/WRITEUP.md#in-one-process-against-libcurl-urlsession-and-asynchttpclient) has the same counts for other clients.
<!-- src: swurl/Sources/SwurlCore/Connection.swift (initialCapacity), SecureConnection.swift (encryptedCapacity and its comment, outgoingCapacity, uploadCapacity, largestUploadCapacity, growBatch), ReceiveBatching.swift (largeCapacity, finishReceiving), Client.swift (largeBufferByteCount, prepareToReceiveMore), UploadWindow.swift; BytesQUIC StreamBuffers.swift, Streams.swift (keep, maximumSpareByteCount); QUICSession.swift; swurl/RESULTS.md "2026-12-23: in one process" mallocs; swurl/Benchmarks/Thresholds, swerf/Benchmarks/Thresholds -->

### 5.4 Memory that goes back

A server or a client with a thousand connections mostly has a thousand that are silent. What each of those keeps matters more than any copy. These figures are the process's footprint on an M1 Max.

**Only touched pages count, and each counts whole.** Memory that was asked for and never written costs nothing. A buffer with 20 bytes in it costs a page, 16 KB on Apple silicon. A connection with TLS had 400 KB of buffers and cost 80 KB. So for small messages the size of the buffers hardly matters. What matters is how many separate ones a message passes through.

**Freed memory often stays with the process.** `free` gives a block back to `malloc`, and on macOS `malloc` keeps it for later, large ones too. 300 clients that had each received one message of 1 MB held 1 MB each for good, though every buffer had been freed. Asking `malloc` to let go, with `malloc_zone_pressure_relief`, changed nothing.

So above 256 KB a `ByteBuffer` doesn't use `malloc`:

- It takes its pages from the kernel with `mmap`, and `munmap` gives them back. After such a message a client on the loop now holds 4 KB, not 1,054.
- To grow, it first asks for the pages right after its own. If they're free, nothing is copied. Growing from 64 KB to 1 MB takes a third fewer cycles that way.
- The price is a page fault for each page the first time it's touched, 45 µs for each megabyte. Grown to 1 MB and dropped over and over, such a buffer takes 1.8 times the cycles it took with `malloc`, and 2.8 times if it's copied to grow. So a large buffer that a loop needs again and again is kept, not made anew.
- 256 KB and less stay with `malloc`. Those are the buffers that sockets are read into, made often and used again.
- Tools that count `malloc` no longer see the large ones. A benchmark of what a WebSocket connection holds after a message of 1 MB now says 0 bytes, whatever it holds. The process's footprint does include them.

Linux has the same problem in another form. glibc maps large blocks itself at first. Once one is freed, it raises its limit for mapping to that block's size, up to 32 MB, and takes the next ones from its heap. Memory freed there stays below anything that's still in use. After 256 buffers of 1 MB were freed, 175 MB stayed with the process. With pages of their own, 2 MB did.

Growing is easier there. `mremap` moves the pages to other addresses if those after them are taken, so nothing is ever copied. In a Linux container on a Mac, growing to 8 MB took 1.5 ms, and 14.2 with `malloc`.

**Giving back early lowers the peak.** Buffers for the handshake were first freed five seconds after it. That saved nothing: by then every connection had made its own. Freed when the handshake ends, they serve the next one, and that step alone took each of 300 idle connections from 49 KB to 17.

**Buffers are lent.** One thread serves one connection at a time, so swurl's WebSocket loop lends a connection the buffers for TLS when it has something to read or send. They stay there until another connection needs them, and what still has bytes in it stays longer. The part that seals records had 49 KB of its own for bytes that wait. It makes them only when something has to wait, and a write that goes straight to the output never does. What a connection needed for a large message goes after five seconds without another.

Compression has the same arrangement. A coder and a decoder for DEFLATE take 66 KB together. Connections that don't keep their history between messages share a few.

**Lending has a price too.** In its first form the loop took the buffers back after every turn, and with 64 messages in flight each message took 12 to 14% more instructions than before. With TLS a turn took 10% more. The checks for allocations and memory passed all the same. Only running the old program against the new one showed it. Two changes were made:

- The last connection keeps the buffers until it's another's turn. One that's heard again and again then gives and takes nothing.
- A connection's place in memory is looked up once a turn. A message looks at its connection a dozen times, and finding it by its index each time cost as much as what was looked for. The places never move, so one lookup is enough.

With both changes, a message with 64 in flight takes what it took before the memory work: 1,083 instructions and not 1,088 for a client, 1,247 and not 1,242 with TLS. A request over TLS on a kept connection still takes about 1,000 more, of 70,000 to 111,000, without a difference in time. WebTransport moves as much as before.

**What only the handshake needs goes with it.** Keys on their way, the transcript, and the messages of a handshake used to be fields of the connection, so their room stayed for as long as the connection did. They're now in a block of memory of their own, which is freed when the handshake ends. The state of a TLS connection went from 7.8 KB to 1.9, and that of a QUIC connection from 24.8 to 10.6.

A handshake has several ends, and only success and failure gave the memory back at first. One that was closed or cut off, or ended by an alert, kept 8 KB. Every way out frees it now, and each has its own test.

Two things made the code slower at first, and were changed:

- Properties that pass a call on to the block, with `_read` and `_modify`, allocate memory for themselves wherever the compiler doesn't inline them. A TLS 1.2 handshake went from 24 allocations to 30. What changes often is now reached through the block directly.
- What is asked for every packet stays in the connection: the deadlines, the counts, and whether there are keys. With those for sending in the block, a megabyte sent took 0.5% more instructions.

**A buffer without memory needs care.** `recv` into no room returns 0, which also means that the other end has finished. Doubling a capacity of 0 gives 0. So the room is made inside the call that uses it, and no caller has to remember. Positions have to go with the memory. A batch of datagrams kept its own from when it had eight slots, got two the next time, and wrote past the end.

**Looking must not take memory.** After five silent seconds a QUIC connection gives up its buffers for datagrams. The next look for something to send took them again, and that set the timer anew, for a time already past. Each silent connection used a whole core.
No test had been silent for five seconds, and none has to be: with the time set to 0, a test checks that a turn leaves nothing to come back for.

**Empty buffers don't mean that nothing is owed.** A message has ten minutes to become whole, and the loop looked for peers with bytes waiting. A message whose first frame is empty leaves none, so it was never timed, though it could hold a decoder that was lent to it. Now the parser is asked whether a message is under way.

**All connections together have a budget.** Limits for each connection don't bound a thousand of them. The WebSocket loops of a process share a budget, a sixteenth of the machine's memory unless the program says otherwise. Peers that hold more than 64 KB are counted. What counts for a large buffer is the pages that were ever filled, not its capacity, which follows the length that a frame announces. Otherwise a few bytes could claim megabytes and get honest peers closed. Nor is it the bytes unread now: a buffer lent on to the next peer still has the pages its last user filled. Over the budget, those that hold the most are closed first. With several loops, only one that holds more than
its share does so, among its own peers. An earlier rule let whichever loop noticed first do it, and a loop with little lost its peers for another's.

**What it comes to.** KB for each of 300 connections (100 for WebTransport), before and after all of this. Idle ones have echoed one message of 100 bytes. Then each echoes 1 MB.

| Connection | Idle, before | Idle, now | After 1 MB, before | After 1 MB, now |
|---|--:|--:|--:|--:|
| Server on the loop | 4.5 | **1.4** | 15.9 | **7.0** |
| Client on the loop | 6.1 | **3.4** | 1,054 | **4.2** |
| Client on the loop, TLS | 68.8 | **9.9** | 1,292 | **80** |
| Blocking client | 20.6 | 20.2 | 2,102 | 2,101 |
| Blocking client, TLS | 81.3 | **58.9** | 192 | 172 |
| Client for tasks | 21.2 | 20.9 | 2,109 | 3.2 held |
| Client for tasks, TLS | 82.1 | **59.6** | 598 | 7.5 held |
| WebTransport | 280 | **104** | | |

"Held" is what `malloc` has in use for the program six seconds later. The process's footprint is larger, because `malloc` keeps pages that were freed. A buffer of more than 256 KB isn't in the count, since `malloc` doesn't know of it, so these two figures alone don't show that such buffers went back. A server's connection that compresses without history takes 2.1 KB idle and 8.9 after 1 MB.

The blocking client gained least, and without TLS almost nothing. It has nobody to lend its buffers to, and its code runs only when it's called, so it can't notice that it has been silent for five seconds.

These sizes are limits too, like allocations: a program measures each kind of connection against a list, and the numbers in the list may only go down.
<!-- src: LESSONS.md "What a connection costs in memory, and hangs under load"; Bytes/Sources/Bytes/BufferMemory.swift (largestBlock, map, extend); WebSocketLoop.swift (spares, takeMemory/giveMemory, restingTime); WebSocketClient.swift rest(at:); BytesSockets DatagramBatch.swift makeRoom; WebSocketBudget; swurl/ARCHITECTURE.md "Memory is there while bytes are"; swurl/footprint.tsv; swurl/RESULTS.md "what a connection costs in memory"; HeapBlock.swift, SpareBuffers.swift, WebSocketDeflateCoders.swift; Bytes/Benchmarks/RESULTS.md "memory of connections, packed records, and what a handshake needs" -->

## 6. Sending a stream

### 6.1 Many pieces, one call

What a program has to send is seldom in one place: a header here, a body there. Joining them would be a copy, and sending them apart would be two calls and maybe two packets. `sendmsg`
and `writev` take a list of pieces instead, and the kernel gathers them.

**Two parts in one call.** swurl's request head and body go out in one `sendmsg`. The list of two is a tuple on the stack, made from the two spans, and gone after the call. If the socket takes only a part, the next call
starts from the count: spans without their first bytes, and nothing moved.

**One piece, many times.** swerf sends test data, and all of it may be the same. It has one piece of 32 KB, which stays in the first-level
cache, and names it 32 times in a `writev` of 1 MB. The kernel copies 1 MB from 32 KB of cache. The list of 32 is made once, and only the last entry is shortened when a call is smaller. A second of it takes 14,826 `writev` calls
and 6,848 `kevent`s; iperf3 makes 57,303 `write` calls.

**Files without passing through the program.** Without TLS, a file is sent by `sendfile`, with the length left as its limit. (A
limit of 0 means "to the file's end", which can move while it's sent.)

**Memory that's lent.** Over HTTP/2 and HTTP/3 a body has to be cut into frames. If it's in memory already, the window that the frames are cut from only refers to it, and there is no copy before
encryption. A file is read into that window 256 KB at a time.

### 6.2 When the socket is full

A send that can't take everything returns how much it took, or `EAGAIN` for nothing. Then the loop does three things: it notes how far it got, asks for one event when there's room (`watchWritingOnce`),
and goes on with other connections. The request travels with the next wait, and nothing is tried again before the event.

**A stream that never fills its socket must not have the loop to itself.** §10.1 has the turns that see to that.

**`SIGPIPE` is turned off in the call.** Writing to a connection that the other end has closed would end the program. `send` and `sendmsg` have a flag against it (`MSG_NOSIGNAL`), which saves the
system call that would set the option. Only `sendfile` needs the option, and so only uploads set it.

A server that uses the option (`SO_NOSIGPIPE`) should set it on the listener, whose connections then have it from the start, as swerf's do. Set after `accept`, it fails with `EINVAL` if the client has reset the
connection by then, and the next write ends the program.
<!-- src: LESSONS.md "When a test hangs now and then" (2026-12-28); swerf/Sources/SwerfCore/Sockets.swift listen -->

### 6.3 With TLS: batches of records

Records are sealed from the caller's bytes straight into the send buffer. An upload seals 128 KB of them at a time, and up to 512 KB once the socket has taken a full batch whole. On an M1 Max, 20 MB took 4.9 ms of
processor time in batches of 128 KB, and 4.7 in batches of 512 KB or 1 MB.

**What the socket took only part of goes out before more is sealed.** The buffer then empties completely and starts again at its front, so nothing has to be moved. And a slow server doesn't make the
client encrypt far ahead.

**Small things wait for each other.** Over HTTP/2, frames of several streams are sealed into the same buffer and leave in one `send`, when there's no room for another full record or nothing
more to say.

### 6.4 The kernel's own buffers

**Leave them alone.** Setting `SO_SNDBUF` turns the system's own tuning off. A C program tried 90 combinations of
call size, buffer options, and blocking: medians from 17 to 24 ms for 100 MB, and nothing to gain over the default.

For datagrams it's the other way round. UDP itself doesn't slow a sender down, so what doesn't fit is lost. swurl asks for 4 MB of room to receive QUIC, a round trip's worth of a fast transfer.
<!-- src: swerf/RESULTS.md, ARCHITECTURE.md, SendBytes.swift; swurl Connection.swift (sendPlainly, prepareToUpload), SecureConnection.swift (sealGathered, pushSealed, isPartlySent, uploadCapacity's comment), UploadWindow.swift, QUICSession.swift (socketBufferByteCount); HTTPBytes/WRITEUP.md "Making uploads and downloads cheaper" -->

## 7. Datagrams, many at a time

With datagrams the number of system calls is what counts. A 100 MB download in 1,452-byte datagrams is about 70 thousand of
them, and one call for each is most of what QUIC costs.

Linux has `recvmmsg`, `sendmmsg`, and segmentation offload. macOS has no public equivalent, but its kernel has `recvmsg_x` and `sendmsg_x`,
which take an array of the `msghdr`s that `recvmsg` and `sendmsg` take one of (§2.3), each with room for the size of its datagram. They are declared in the kernel's private headers, so `DatagramBatch` looks them up by name at run time.
Where they're missing, or the kernel refuses them, it moves datagrams one at a time, with the same interface.

```swift
var batch = DatagramBatch(capacity: 4, maximumCapacity: 64, slotByteCount: 1500)
let count = batch.receive(from: socket)     // one system call, up to `capacity` datagrams
```

Some details that turned out to matter:

- **The batch grows by itself.** It starts with room for a few and quadruples when one comes back full. An exchange of three packets
  never pays for 64 slots.
- **Its memory is laid out once.** A batch is three allocations: the slots, one after the other in one block; an array of the kernel's headers; and an array of `iovec`, each pointing at its slot. All pointers are set when the batch is made. A send
  changes only the lengths of the slots it fills, and after a receive the headers say how long each datagram is. (Arrival times add a fourth allocation.) The 64 slots of 2 KB that swurl grows to for QUIC on a real network are 128 KB.
- **A slot is lent, not given.** `takeFirst` hands its closure a mutable span of the slot, just as long as the datagram, and QUIC decrypts in it. `append` lends a free slot, and QUIC writes its packet there. Neither side allocates or copies a datagram to pass it on.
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
in a round trip and acknowledges after an eighth of them, between every 2nd and every 64th. Reordered packets and gaps are still
acknowledged at once, because the sender needs to know. So is the end of a stream, unless the path is short.

The same number sets how long to sleep. While a body streams, the socket wakes the program once about as many bytes are there as one
acknowledgement covers (§4.2), or when an acknowledgement is due. For 160 downloads of 500 KB, that took `kevent` calls from 14,089
to 1,207.

**An early acknowledgement takes everything else along.** A program that has read a stream to its end may not come back for a while, and without an acknowledgement the server sends the end again. So the WebTransport client
acknowledged every finished stream at once. With 100 streams at a time that made 28,000 `sendto` calls instead of 5,200, and cost a fifth of the rate. Each send took the few bytes that were waiting, which would have
left together a little later. Now it sends only if an acknowledgement is owed, and only if a round trip takes 2 ms or more. On a shorter path the next thing sent comes soon and brings it along. The path is judged by its
*least* round trip, because with much data on its way the average is long on loopback too.

### 9.3 Larger packets

A packet may be as large as the path allows, and the path doesn't say. `PathSize` finds out: it sends probes of 1,350, 1,452, 4,096 bytes and more, up to
the largest that the socket takes, and keeps a size once a probe is acknowledged. A lost probe isn't taken for congestion. When packets of the size in
use keep vanishing it goes back to 1,200. Only a sender with 32 KB or more to send probes at all. On the internet it is worth 1,452 bytes; on loopback, 20 MB
go in about 2,360 sends where it took 18,401.

### 9.4 Sending no faster than the path

Congestion control is CUBIC, and slow start ends by HyStart++, which leaves it when delays grow and doesn't wait for a loss. Packets are
**paced**: spread over the round trip at 1.25 times the rate, in bursts of ten datagrams or 2 ms' worth, so that a router's queue
doesn't overflow at the start of each one. Under a 2 ms round trip there's no pacing, because timers are coarser than the gaps.

**One acknowledgement shouldn't release one packet.** When the window is full, each acknowledgement opens it by a packet or two. If those leave at once, they're acknowledged alone too, and it stays that way for the rest of the transfer: a system call and a wake-up for every packet or two.
With a pacer, each packet had a timer as well. 64 MB took 39,561 system calls. Two rules now keep packets together:

- With a full window, stream data waits until an eighth of the window is open, or eight datagrams if that's less. More acknowledgements are sure to come, because most of the window is on its way.
  Urgent streams don't wait, nor does a last piece smaller than a packet.
- Once the pacer's allowance is used up, it stays closed until there's half a millisecond's worth again, or half a burst if that's less.

With these rules and what follows here, uploads over WebTransport went from 5.4 µs of processor time a KB to between 2.0 and 2.2, and with 100 streams from 10.9 to between 2.4 and 3.6, on an M1 Max. For the client that uses tasks, the first rule alone did nothing. The rules cost small transfers 1 to 4% more instructions.

The same goes for the program above. A writer whose stream is full is told when there's room, and that has to be enough room to be worth waking up for. One path told it at every acknowledgement, 38,192 times for 40 MB, for a packet's worth each. Now it's 561.

**All streams share one limit on what's kept to be sent.** What a program writes stays in memory until the server has acknowledged it. The connection keeps 4 MB of that for all its streams at first. The limit doubles, up to 64 MB, when a round trip ends with everything sent, because then the network took more than the
program could hand over. On paths under 2 ms it stays as it is. Streams that wait for room are told each time an eighth of the limit has come free. Every stream may keep 16 KB whatever the others have, so a small message never waits for large ones.

**Handshake data doesn't wait for the window.** A client may send data right after its last handshake message, but the server can't read it before it has that message. If the message was lost and the data filled the window, the server acknowledged nothing, and the message waited for room that only an
acknowledgement could make. After 40 seconds the connection timed out.
<!-- src: LESSONS.md "One session for many tasks, and QUIC in bursts" (also "What the window holds back", "Who's told that there's room"); BytesQUIC Recovery.swift updateHold (burstDatagramCount), Congestion.swift Pacer (isResting, restingTime, worthwhile), Sending.swift wantsToSend, Streams.swift wakeStarved; Bytes/Benchmarks/RESULTS.md "QUIC's sending in bursts" -->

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

The wait with a mark is a `kevent`, because `poll` can't count bytes. The other wait has nothing to count, and is a `poll`.

It waits for a burst only if the last receive emptied the socket and no pause was just seen; otherwise there's something to do already. When
the system has no room for a datagram (`ENOBUFS`), the driver treats it as lost on the network, which QUIC repairs by itself.
<!-- src: swurl/Sources/SwurlCore/QUICSession.swift -->

### 9.6 A stream for each message

HTTP/3 opens a stream for each request, and a program that uses WebTransport may open one for each message. So a connection may open thousands of streams that
carry a hundred bytes each, and then opening, finding, and ending a stream is the work, not its data. Three things keep that small:

- **Finding a stream is one lookup.** Frames name a stream by its ID. `StreamIndex` is a hash table from IDs to places in the array of streams. It's open addressing: an entry whose
  place is taken goes in the next free one, and the table is never more than half full. The stream used last is tried before that. A stream keeps its place while it's open, and leaves it to a later one.
- **Only streams with something to send are looked at.** Their places are in queues: one for data, one for data that the connection's flow control is holding back, and one for
  the small control frames. A stream is in each at most once. One that still has data when a packet is full goes to the back, so all get their turn. Before, each packet
  went through every open stream.
- **Memory comes with the first bytes, and small.** A stream has no ring until it has data. The first is 1 KB, where it used to be 16, and it comes from the pool of §5.

**A server can't make the lookups slow.** It chooses the IDs of the streams it opens, and could pick ones that all belong in the same place of the table, so that each lookup goes through all of them. With a multiplier it knew,
adding 200,000 such IDs wasn't done after 100 seconds, in a debug build. So 47 bits of the multiplier are random, and new for each connection. Then it takes 0.3 seconds. The figures below include it.

The queues, the tables, and the pool are `UniqueArray`s, not `Array`s. An `Array` can share its storage with a copy of itself, so each change first checks whether it does.
A `UniqueArray` can't be copied, and there's nothing to check. Here that is up to about 400 instructions a message. With `Array`s the two rows of ten or eleven at a time took 2,679 K and 2,912 K. Also, a new stream, 323 bytes, is now stored first and changed in its place. Changing it before storing it had copied it twice.

One thousand streams of 90 bytes, AES-128-GCM, in memory on an M1 Max:

| | Instructions before | Now |
|---|--:|--:|
| Received, eleven at a time | 2,308 K | 2,179 K |
| Received, all open at once | 7,503 K | 2,039 K |
| Sent, ten at a time | 2,478 K | 2,474 K |
| Sent, all open at once | 4,593 K | 2,062 K |

A message now costs about the same however many streams are open, and with only ten at a time no more than it did.
Opening a thousand each way at once made 744 allocations, and now makes none. One large transfer costs what it did, or 1% less. The machine was busy, so there are no times.
<!-- src: Bytes/Benchmarks/RESULTS.md "2026-12-27: a stream a message, datagrams, reliable resets"; BytesQUIC StreamTable.swift (StreamIndex, RingPool), Streams.swift (streamIndex, addStream, queueData, queueBlocked, queueControl), Sending.swift writeStreams, StreamBuffers.swift capacity(for:), Ring.swift -->

### 9.7 Messages that may be lost

Some data is worthless when it's late: a position in a game, a moment of sound. For that QUIC has **datagram** frames ([RFC 9221](https://www.rfc-editor.org/rfc/rfc9221)), which arrive whole or not at all,
in any order, and are never sent again. They are encrypted and count against the congestion window like everything else, but they belong to no stream. (UDP's packets are called datagrams too. A QUIC datagram
is a message inside one.)

```swift
// Copied into the connection's queue; .tooLarge or .unavailable otherwise
if connection.sendDatagram(position) == .queued { … }

// Lent where it lies, then dropped
while let count = connection.readDatagram({ update(from: $0); return $0.byteCount }) { … }
```

- **One buffer each way.** It's 256 KB unless configured otherwise, made when the first datagram comes, and used round and round. After that a datagram allocates nothing.
- **When it's full, the oldest go.** New data is worth more here. What was dropped is counted, so a program can tell.
- **They share packets with streams.** Small ones go many to a packet, and when streams have data as well, the two take turns at beginning a packet. Neither can shut the other out.
- **A large one gets a packet of its own.** With an acknowledgement in front, a datagram that fills a packet doesn't fit. If every packet that's sent answers one that came, there's always an acknowledgement in front, and the datagram never went. Now an acknowledgement that
  isn't due yet waits for another packet, and after one that is due the next packet belongs to the datagram.
- **Old ones can expire.** With `maximumDatagramAge` set, datagrams that waited longer than that are dropped instead of sent.
- **The largest one depends on the path.** A datagram is never split, so it has to fit a packet, and that size changes (§9.3). The program asks for `maximumDatagramPayload` when it needs it.

Ten thousand of 100 bytes, eleven to a packet, are received in 9,359 K instructions and sent in 7,781 K, on the same M1 Max.

**A reset that still delivers.** Resetting a stream normally drops whatever hasn't arrived. That's a problem if its first bytes say what the stream is for. With `reset(_:code:delivering:)`
the first bytes still arrive, and are sent again if they're lost, and only the rest is given up. It's an extension that is still a draft (RESET_STREAM_AT), so both sides must offer it. Without that, it's a plain reset.

Datagrams and these resets are off unless a program asks for them. swurl's downloads don't, since HTTP/3 needs neither. Its WebTransport client asks for both.
<!-- src: Bytes/Benchmarks/RESULTS.md, same section; BytesQUIC Datagrams.swift (DatagramQueue, writeDatagramsAndStreams), Streams.swift reset(_:code:delivering:), QUICClientConnection.swift QUICConfiguration (maximumDatagramFrameByteCount, reliableResets) -->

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

**Thousands of connections that are mostly silent** need something else: little memory for each. swurl's loop for WebSockets receives for all of them in one buffer of 256 KB. Messages are handed to the program where they lie in it, and the buffer
is empty again before the next connection's turn. Only a connection whose last frame isn't all there gets memory of its own, with room for exactly that frame, until the rest has come. Replies are queued, and each connection's go out in one
`send` at the end of its turn.

With 1,000 connections, an idle one takes 1.1 KB in the comparison with other servers. It took 3.5 before the changes of [§5.4](#54-memory-that-goes-back). Four Rust servers take 23 to 144, and uWebSockets, in C++, 0.2 to 0.3. In the first run of that comparison, a message of 16 bytes cost 7.2 µs of processor time and three calls when it comes alone (`kevent`, `recv`, `send`). A
server that doesn't look at what it sends back took 6.7. With 64 on their way at once it cost 139 ns and a twentieth of a call. That was on an M1 Max.
[HTTPBytes](../HTTPBytes/WRITEUP.md#over-sockets-in-swurl) compares it with seven others.
<!-- src: WebSocketComparison/RESULTS.md "Servers", "Idle"; swurl/Sources/SwurlCore/WebSockets/WebSocketLoop.swift (hear, keep, flushWaiting, WebSocketLoopOptions.receiveByteCount) -->

### 10.3 Swift concurrency

None of these programs uses tasks for its transfers. A transfer alone waits for one thing at a time, which is what a blocking call does, and a
suspension would add a hop to another thread and back.

A program that is written with tasks still wants to make requests. For that swurl's library has `AsyncClient`, which is the loop of §10.2 on a thread of its own. Between the tasks and the thread there's a mailbox: an array of commands behind a lock. Three things make it cheap and safe:

- **One wake-up for many commands.** Only a command that finds the mailbox empty wakes the thread, with one `kevent` that triggers its `EVFILT_USER` event. The thread takes all commands at once by exchanging the array for its own empty one.
- **The wake-up is sent while the lock is held.** The thread's queue is a descriptor, a number that the system gives out again once it's closed. The thread closes the mailbox under the same lock before its queue goes, so nobody can wake a stranger's file.
- **Tasks are resumed last, and together.** Whoever has an answer is noted, and resumed when the thread has nothing left to do and is about to wait.

A body is passed on without a copy between the two sides: the thread fills a buffer, and the reader exchanges its empty one for it. If the reader is slow, the thread stops reading that socket, or doesn't open that stream's window, once 256 KB lie unread (a quarter of the limit, which can be set).

The two wake-ups, of the thread and then of the task, are what a request from a task costs beside one by blocking calls: about 15 µs of processor time over HTTP/1.1 and HTTP/2 on an M1 Max, for requests one after another. With 100 at once over HTTP/2 the client for tasks is cheaper than 100 blocking ones with a connection each, 32 ms for 2,000 requests against 37.
[HTTPBytes](../HTTPBytes/WRITEUP.md#requests-from-tasks) describes the client itself, and compares it with others.
<!-- src: swurl/RESULTS.md "2026-12-28: AsyncClient, HTTP for tasks"; swurl AsyncClient.swift (AsyncClientLoop), AsyncClientMailbox.swift; swurl/ARCHITECTURE.md "AsyncClient is that loop on a thread of its own"; BytesSockets EventQueue.swift Waker -->

SocketStream looks at the other side, with a toolchain from a pull request that lets an executor own its thread and its kqueue. A suspended read then
resumes on the thread it left, with no hop, and async code comes close to the socket's own limit: on an M1 Max one connection carries 9.0 GB/s of
packets of 16 KB, parsed and checked, where writing and reading raw buffers gives 11.6.
[Fast Swift for Binary Data](OPTIMIZATION.md#2-socketstream-what-the-pr-toolchains-io-interfaces-made-possible) describes it in full.
<!-- src: SocketStream/RESULTS.md, M1 Max: 16 KB 9,047 MB/s, raw 11,567; swurl loop against threads: HTTPBytes/WRITEUP.md "Many transfers at once" -->

### 10.4 Many tasks, one connection

WebSockets and WebTransport are different from a download: a program keeps one open, and any number of its tasks may send and receive on it at once. swurl's library has `AsyncWebSocket` and `AsyncWebTransport` for that, on Xcode's own toolchain. No task blocks a thread
while it waits, and the work is done by whoever is there already.

**One thread waits for all sockets.** `SocketReadiness`, in BytesSockets, has one kqueue and one thread for the whole process. Each socket is added once, with `EV_CLEAR`, so an arrival is told once and nothing has to be asked for again. A task that finds nothing to read leaves its
continuation in a list, and the thread resumes it when something comes. Deadlines and QUIC's timers are the timeout of the same `kevent`.

**Only the sockets whose time has come are looked at.** The thread used to look at every socket whenever one timer ran out. QUIC sets timers all the time, so many sessions paid for each other. Now `DueTimes` keeps the times in a heap, the earliest first. Each socket has at most one entry, and an array indexed by
descriptor says where it is, so a time is brought forward or removed in place and nothing stale is left behind. Everything that's due is taken out before any of it is acted on, so a time set meanwhile waits for the next turn. In a trial of a heap on an M1 Max, 1,000 WebTransport sessions in use took 60% fewer instructions
and 18% fewer cycles, and 400 took 41% and 12% fewer. With 100 there was no difference.
<!-- src: BytesSockets DueTimes.swift, SocketReadiness.swift (look, expire); Writeups/Network-Survey-2026-12-28.md P2 (a probe's heap, before the final form) -->

**Whoever sends, sends.** A task takes the connection's lock, writes its frame or packet, makes the system call, and returns. There's no hop to another thread. In WebTransport, sends within 25 µs of each other are gathered: the first leaves at once, and the next go together in the shared thread's turn.

**The thread that sees an arrival does the work**, if the lock is free. For WebTransport it receives, decrypts, and wakes only the tasks that the data is for. Before, it woke a task of the session to do that, which was one hop more. A message there and back went from 22 to 17 µs of
processor time. If the lock is taken, the thread doesn't wait, as other sockets need it. It leaves a flag, and whoever has the lock looks at the flag after letting go. When much comes, the session's own task takes over, so that many sessions can use many cores.

**An event that comes once has to be waited for by a count.** The obvious way is to look for room, find none, and sleep until there is some. That can hang. Between the look and the sleep the event comes, another task uses up the room, and nobody will tell of it again.
Looking once more before sleeping doesn't help, because the room is gone again by then.

```text
with the lock:   try; if in vain, note turnCount
before sleeping, with the lock:   turnCount changed? → try again
                                  the same?          → into the list, sleep
each event:      turnCount += 1, wake those in the list
```

So the question isn't "is there room?" but "has anything happened since I looked?". Tests with one task never showed the difference. With 100 tasks it hung within seconds.

**What a task causes itself, no socket tells of.** One task resets a stream while another waits on it, and nothing arrives that would wake the second. Such cases are easy to forget one by one, so one place looks for them all: letting go of the lock asks whether the call has
left news for somebody, and if so takes a turn.

**A look without the lock has to be repeated with it.** Before the shared thread takes a turn, it looks whether the session's own task has taken over, and then tries the lock. Between the two the task could be called. The late turn then took the call back, and the session never heard anything again.
No test had met this. With pauses of up to 1 ms put in at the two places, three of four runs did, within minutes. With a second look under the lock, none of four did.

**A lock that many want is made cheaper by taking it less often.** With 100 streams at once, spinning for the lock made things worse, from 36 to 47 µs of processor time a stream. Moving the system calls out of it gained nothing. Fewer visits for each operation did, from 38 to 31 µs: a stream
remembers in atomics whether it's finished and whether all that came was read, and asks for the lock only when that isn't enough. Tasks are resumed after the lock is let go, since the first thing they do is take it.

**What tasks still cost.** Against swurl's own blocking client, the one for tasks takes 1.0 to 5 times the processor time: nearly the same for an upload on one stream, about twice for a message there and back, and most with 100 streams at once, where all wait for the lock.
Both are compared with five other clients in [HTTPBytes](../HTTPBytes/WRITEUP.md#against-other-webtransport-clients).

These figures are WebTransport's, on an M1 Max. Each before and after belong together; the pairs aren't to be compared with each other.
<!-- src: LESSONS.md "One session for many tasks, and QUIC in bursts"; swurl/ARCHITECTURE.md "WebSockets and WebTransport"; Bytes/Sources/BytesSockets/SocketReadiness.swift; swurl/Sources/SwurlCore/WebTransport/AsyncWebTransport.swift (Core, turn, takeTurns, unlock, flushSoon, park, Stream.isDrained); swurl/Sources/SwurlCore/WebSockets/AsyncWebSocket.swift -->

## 11. Setting up a connection

- **Names are looked up on a thread that can be left behind.** `getaddrinfo` can't be cancelled and may take half a minute. Whoever asked stops
  waiting at the deadline, and the thread ends by itself.
- **Addresses race** ([RFC 8305](https://www.rfc-editor.org/rfc/rfc8305)): IPv6 and IPv4 in turn, a new attempt shortly after the last one if it hasn't answered. The losers are
  closed at once. A socket that is ready and that nobody takes would wake every later `poll`.
- **QUIC and TCP race too**, since some networks drop UDP. QUIC starts first and TCP a moment later. TCP is used if it connects before any server has answered over QUIC.
- **After the race the socket blocks again**, unless there's a deadline, so that a response costs no `poll`: `recv` itself sleeps until something comes. While they race, the sockets don't block, and one `poll` waits for all of them to become writable.
- **For tasks, a WebSocket or WebTransport connection is made on a thread of its own, and cancelling ends it.** The thread uses the same calls as the blocking client, and they wait, which a task's thread shouldn't. A cancelled task goes on at once. The thread has to be told, because it may be asleep in the kernel. While addresses are tried, its `poll` also watches a pipe,
  and closing the pipe's other end wakes it. The thread makes that pipe only when it first polls. If the task was cancelled just before, the pipe is made already closed, or the news would be lost and the thread would wait for ever. Once a connection is chosen, `shutdown` on its socket ends whatever call waits for it. Only a name being looked up can't be cut short. A connection that `AsyncClient` makes for a request (§10.3) is given up in the same way, once no other request waits for it.
- **A kept connection is looked at before it's used again**: one `recv` with `MSG_PEEK`, which should find nothing. A byte there would be taken for the next
  answer.
- **A QUIC connection that ended well leaves its UDP socket to the next one.** Making, connecting, and closing a socket takes most of a short connection's time. swurl keeps up to four for five seconds, each for the same server, address, and TLS settings, and only
  where sessions are resumed anyway: by the port, a server can tell that two connections come from the same client. The old connection must have finished its handshake, had no error, and sent its goodbye. One `recv` with `MSG_DONTWAIT` must then find the socket empty, since a datagram there may mean that the server hasn't noticed the end. swurl's connection ID is empty, so only the two addresses and ports say which
  connection a datagram belongs to. A late one from the old connection does no harm, because it doesn't open with the new keys.
  Over loopback, resumed WebTransport sessions one after another went from about 120 a second to between 390 and 700 with a server in Rust, and the client's CPU time for one from about 980 µs to between 222 and 269 (blocking client, M1 Max). New sockets were unusually slow on that Mac (§13), so elsewhere the gain should be smaller.
- **A kept socket gets 150 ms to be answered**, or twice the earlier connection's round trip if that's longer. The server, or something on the way, may still take its port for the old connection. Without an answer by then, or after an error, the same address is tried on a new socket beside the kept one, and TCP's turn comes only after that. Early data always goes from a new socket.
  A socket that an `EventQueue` has watched isn't kept: only closing it ends the queue's interest, and its events would wake the loop for the next owner.
- **Sessions are resumed.** A TLS ticket from an earlier connection saves the certificate and its check, and with early data also a round trip. The server shows no certificate then, so swurl checks the first connection's chain again before it offers the ticket, by the time, roots, and revocation lists as they are now. A `Client` keeps its own tickets. WebSockets and WebTransport sessions share the process's, so the second connection to a server is a resumed one there too: over `wss` it takes 16 to 39% of the instructions (M1 Max).
- **A chain of certificates is checked once.** Where a server gives no tickets, swurl remembers for five minutes that a chain was good: for the same host, with every byte the same. 500 connections one after another took 798 million instructions, not 1,070 (M1 Max).
  That the server has the certificate's private key is checked every time.
<!-- src: swurl/RESULTS.md "2026-12-28: A socket kept for the next connection"; WebTransportComparison/RESULTS.md "2026-12-28, 22:00"; swurl/Sources/SwurlCore/ConnectionRace.swift; KeptSockets.swift, ProtocolRace.swift (keptSocketPatience), QUICSession.swift (leavesSocket); BytesSockets/NameLookup.swift; swurl/Sources/SwurlCore/WebSockets/ThreadedHandshake.swift; swurl/ARCHITECTURE.md; HTTPBytes/WRITEUP.md "Racing QUIC and TCP", "Resumed TLS sessions and early data" -->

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
[HTTPBytes](../HTTPBytes/WRITEUP.md#in-one-process-against-libcurl-urlsession-and-asynchttpclient). So is one [with Rust's clients](../HTTPBytes/WRITEUP.md#against-rusts-clients): over HTTP/3, swurl needs between a seventh and three quarters
of the instructions of hyperium's `h3`.

### 12.3 swing against ping

Each packet costs 86.5 thousand instructions, and ping's 86.8 thousand. Nearly all are the kernel's: swing's own part is 4,000, without an
allocation. Packets of 8 KB are cheaper than ping's (85.8 against 104.7 thousand), because the checksum of the constant part is computed once and answers are compared
16 bytes at a time. Starting cost four times ping's 10.7 million instructions, for the argument parser and the Foundation it loaded. The parser is now built without Foundation:
in a later run of its own, on an M1 Max, one ping of the loopback address went from 54.3 to 43.1 million, about 12 million of them for starting the process that runs it. Then the parser learned to define only the options on the command line:
counted for the process alone, the same ping went from 31.0 to 27.8 million.

The packets are a good picture of how little room is
left once a program does one system call for each packet and nothing else.
<!-- src: swing/RESULTS.md; Unwrap/RESULTS.md, "@DirectParsing written again" -->

### 12.4 The ceiling

It helps to know what the kernel can do before asking what a program loses. A C program that only writes and reads on loopback TCP reached 7.0 GB/s with one pair of threads
on an M3 Ultra, and *less* with more: 5.3 with two, 3.1 with sixteen. A local socket pair (`AF_UNIX`) gave 29.5 GB/s with one pair and 47.0 with eight. So on that machine more
loopback connections don't carry more, whatever the program does.
<!-- src: SocketStream/RESULTS.md, the ceiling probe (M3 Ultra) -->

## 13. What sockets and peers do

Each of these cost us a bug or a wrong measurement.

**Sockets**

- A low-water mark near the socket's capacity never fires: the sender has stopped. Ask for a quarter of a fixed buffer at most.
- A deadline that is looked at after the work it was for has often passed. swurl's loop first used what a wait had brought, and then counted that wait as expired. So it stopped gathering on a busy machine, where that helps most. Every test passed; counting real and false expiries showed it.
- `poll` says that a named pipe can be written to when the write would block. Neither `kevent` nor `poll` hears what's written to a named pipe while they wait; `select` does.
- A program's output may not block, because another program that shares it set it so. Then a `write` to a full pipe fails instead of waiting, and the output has to be waited for: of 1,500 replies, swing printed 1,110 before it did that.
- `setsockopt` with a Swift `Int` passes 8 bytes, and the option wants 4. `SocketOptions` takes an `Int32` and nothing else.
- If a connection was reset before the server took it, `accept` returns a socket that refuses every option. That isn't an error of the server's.
- A TCP port that's bound but not listened on doesn't refuse a connection. macOS drops what comes for it, without a word, and the client waits. Whoever wants to test a refusal needs a port that nobody has.
- `sendfile`, `writev`, and `sendmsg` may stop anywhere, also after a signal. Each caller goes on from the count, not from the call.
- A UDP socket that isn't connected gets its datagrams far more slowly on loopback: about 25,000 of 1,452 bytes a second on an M1 Max, and 309,000 if it's connected to the sender. `connect` itself takes 32 µs when calls follow each other, and 345 when they're far apart.
  So a client gains from a connected socket of its own for each session, once data moves. The price is making, connecting, and closing it: 1.6, 1.7, and 1.0 ms for a session in a trace, which slows the calls down too. swurl therefore hands the socket to the next connection to the same server (§11).
- UDP sockets can get slow for every program at once. On one M1 Max `sysctl net.inet.udp.pcbcount` said that the kernel had 69,800 of them, and `netstat` showed 50. Connecting a new one, sending, and closing it took 1.7 to 2.8 ms, and all WebTransport clients that had been measured the day before opened far fewer sessions. That the one caused the other is likely but not proven, and what left the records there
  wasn't found. It's a number to look at before comparing sockets' speeds with another day's.
- A UDP socket that was shut down gives no error to who reads it: `recvmsg_x` returns 0 datagrams, at once and for ever, and `poll` says that it's readable. So 0 without an error is the end. Before swurl took it for that, a cancelled connection used a whole core for 30 seconds.
- When the kernel's memory for networking runs out, it ends sockets of its own accord. We saw it with test suites running side by side, each with hundreds of bodies that nobody read. Every call on such a socket fails with `ENOTCONN`, on a UDP socket too, and `poll` says for ever that it's readable.
  A loop that takes any error for "nothing there" then never rests. swurl goes on waiting only after the few errors that pass, such as `EAGAIN`, and any other ends the connection.
- "Nothing left to send" has to be asked of every layer that can hold bytes. The last TLS record of a batch hadn't fitted and stayed with the code that seals records. The connection looked only at its own queue, found it empty, and the record waited until something else was sent.
- A send that fails doesn't end the receiving. What has come already can still be read, and the reason why the server closed is often in it. The end is told once nothing is left to read.
- What a process is charged isn't what the machine did. On loopback a thread in the kernel moves the packets, and neither program's time includes it.

**Peers**

- With TCP the kernel acknowledges for a program that's busy. With QUIC in the process nobody does, unless the program calls it. A task took a message from a WebSocket over HTTP/3 and went off to work with it, and the server heard nothing for 15 seconds.
  Now the shared thread (§10.4) looks 10 ms after a message was taken, and never while nothing comes. A client by calls that wait answers only while it's called.
- Numbers in packets are bounded before they're added to anything. Two streams of datagrams numbered near 2⁶³ stopped a server.
- What a peer says must not decide how long to wait. Each wait has the program's own deadline, and a repeated packet doesn't renew it.
- A server that acknowledges packets it never received makes a client send too fast. BytesQUIC leaves a packet number out now and then, and an acknowledgement of it ends the connection.
- Limits are counted in work, not bytes: records without data, header frames without an end, retries, nonces called stale.
- Sizes, nesting, and counts are limited before anything is allocated. [Vectorized JSON in Swift](JSON.md) shows that for messages.
<!-- src: LESSONS.md 2026-12-24, 2026-12-25, 2026-12-27 ("One session for many tasks", its last three), and 2026-12-28 ("When a test hangs now and then": SO_ISDEFUNCT); QUICSession.swift receiveDatagrams, ParallelExchange.swift isFull; swurl/ARCHITECTURE.md "WebSockets and WebTransport" (lookLater, giveUpSending); WebTransportComparison/RESULTS.md (the UDP ceiling, "What we lose, and why"); swerf/ARCHITECTURE.md "What the other end says is untrusted"; swurl/ARCHITECTURE.md -->

## 14. How it is tested

- **Protocols in memory.** Input is cut at every byte, packets are lost, repeated, and reordered by a script, and time is a number that the test advances. No
  test waits for a real clock.
- **Whole connections at random.** Windows, sizes, resets, priorities, and early data are drawn from a seed, on a network that loses, delays, reorders, and doubles packets. Everything written has to arrive, the connection may neither stall nor spin, and its counts are
  counted again after every step.
- **Hostile peers**, written for the purpose, frame by frame.
- **Test servers as strict as the rules.** Ours acknowledged data that a real server couldn't have read yet, since the client's last handshake message was missing, and didn't count the bytes of a stream that was reset. Each hid a fault in the client.
- **Against the real program.** swerf and iperf3 talk to each other in both roles; swing's output is compared with ping's line by line; swurl and curl
  run about a thousand command lines against one scripted server.
- **Against other implementations**: nginx, Caddy, OpenSSL, and servers on the internet.
- **A test that hangs one time in eight is a finding.** Three faults showed only as tests that failed now and then on a busy machine. The tests are run 40 times, eight at once, and whoever waits says what for, but only after a few seconds: printing at once hid the fault.
- **Counts as limits.** Allocations and instructions are recorded, and a change that raises them fails.
- **Fuzzing once under AddressSanitizer.** Millions of mutated QUIC packets had passed over an 8 MB over-read, because the bytes it read were mapped.
<!-- src: HTTPBytes/WRITEUP.md "The client connections, QUIC, and swurl"; swerf, swing ARCHITECTURE.md; BytesQUICTests SendingSimulationTests.swift; LESSONS.md "One session for many tasks" -->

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
  recovery. [RFC 8899](https://www.rfc-editor.org/rfc/rfc8899): finding the packet size. [RFC 9406](https://www.rfc-editor.org/rfc/rfc9406): HyStart++. [RFC 9438](https://www.rfc-editor.org/rfc/rfc9438): CUBIC. [RFC 9221](https://www.rfc-editor.org/rfc/rfc9221): datagrams in QUIC.
- [RFC 8446](https://www.rfc-editor.org/rfc/rfc8446): TLS 1.3.
