# Which UDP socket a QUIC connection uses: a choice, and comparisons that show what it's worth (planned 2026-12-28)

Status: **all built (2026-12-28, 23:50): own, handed on, shared per server, and shared by all**, the last two at the user's word ("build all of the socket handling approaches in Swift and compare"), though step 0 had left them out. As built: `swurl/ARCHITECTURE.md`; what each is worth: `WebTransportComparison/RESULTS.md`, 23:45; `own` stays the default.
What left the 69,800 records is known now, too: refused IPv6 sockets, from our tests (`LESSONS.md`, "One socket for many connections"). What follows is the plan as it was.

## What step 0 found, and what's built now

A clean kernel: 47 UDP records, as many as sockets. Records of closed sockets stay for a few seconds and go.

| | 22:00, 69,800 stale records | 22:30, after the restart |
|---|--:|--:|
| socket + connect + close | 1.6 + 1.7 + 1.0 ms (traced) | 1.6 + 4.1 + 2.1 µs (13 µs to connect beside 5,000 open ones) |
| trips a second, connected / unconnected | 44,000 to 53,000 / 4,250 to 4,660 | 50,000 to 61,000 / 40,000 to 46,000 |
| datagrams of 1,452 B a second, connected / unconnected | – | 238,000 to 294,000 / 154,000 to 179,000 |
| sessions a second, full handshakes, Rust's server | ours 124, quinn 103 | ours 1,029, quinn 683 |
| the same, Go's server | ours 131, webtransport-go 215 | ours 1,473, webtransport-go 939 |

- **Handing a socket on is worth 2 to 5% in sessions a second** (one program both ways, 6 rounds, resumed: Rust's server 1,071 to 1,097, Go's 1,461 to 1,540), and 4 to 12% of the CPU. It was three times as many in the bad state.
- **Nobody of ours leaves records**: every client, server, the test suites of swurl, swerf, and Bytes' network modules, `footprint`, and seven ways to leave a socket (unread, shut down, refused, watched, 4 MB unread, killed): all gone seconds later. What did it in seven days is still unknown.
- **An unconnected socket is 20 to 25% slower for a trip and 1.5 times for a flood**, not five to ten times.

So, by the table in step 0:

1. **The default is `own`.** (First it was to be handed on whenever making a socket took longer than 0.5 ms. The review: that time also counts when the thread was interrupted, and a connection that took a kept socket has none to go by.)
2. **The setting has `own` and `handedOn`** (step 1), and no `automatic` until there's something to choose. `shared` isn't built yet: a socket costs 8 µs, which it can't save much of.
3. **What sharing is worth is measured first with those who can do both**: quinn, wtransport, and webtransport-go get `--sockets shared|own` in the scenarios of step 4. Their own sockets aren't connected either, and quinn's come with an endpoint, a task, and a receive buffer each, so it's what sharing is
   worth *to them*. If it wins somewhere by more than 10%, or in descriptors and memory with 1,000 open, that's shown to the user, who decides on steps 2 and 3.
4. `Tools/machine` tells the records and warns, `compare` writes them down: so that this isn't measured again unnoticed.

From the review (22:45), besides: early data stays on new sockets (nothing would try again if a kept one got no answer); `EventQueue.release` takes the two filters back by a call each (the first error ends a call); `handedOn` by name waives only that sessions are shared, nothing else; a connection of `ParallelClient` that failed
leaves no socket; `server-gone` is left out (a connected socket learns of it only by sending, and the others' are never connected); every row says how many sockets were made and how many handshakes were full; the way is in the client's name, or `compare` would merge them.

A QUIC connection can have a socket of its own, take over the one of a connection that has ended, or share one with others at the same time. swurl does the first or the second, by rules nobody can change
(`SocketStore`, `KeptSockets.swift`). The goal: one setting chooses, for everything in swurl that speaks QUIC; the default is what measures best; and the comparisons have cases where each way wins and loses.

## What we know, and what we don't

- 2026-12-28, 22:00 (`WebTransportComparison/RESULTS.md`): with full handshakes 124 and 131 sessions a second on new sockets; resumed, with the socket handed on, 390 and 699. Without handing on, resumed: 119 to 156. So it was the socket.
- **The kernel was in a bad state**: 69,852 UDP records (`net.inet.udp.pcbcount`) with some 50 sockets open. A socket cost 4.3 ms to make, connect, and close, and a trip between unconnected sockets 230 µs.
- **Two beliefs may be that state's doing, and no more**, and both decide what's the best way:
  1. "Making a socket is most of a short session." On a clean kernel handing one on may hardly matter.
  2. "Datagrams get to an unconnected socket several times slower" (24,000 a second against 250,000; `WebTransportComparison/README.md`). That was measured on the 27th, when the records may have been there already. If it's false, one socket for all is much better than it looks.
- Read in the sources: quinn's `Endpoint` has one unconnected socket for all its connections; quinn-udp has a path for `sendmsg_x`. quic-go's `Transport` does the same, with connection IDs of its default length; a connection dialled with a socket made for it may have none.
- Our client's connection ID is always empty (`QUICClientConnection.init`), so the two addresses alone say whose a datagram is: **two of our connections can't share a socket now**. RETIRE_CONNECTION_ID from a server is an error for the same reason.

## The ways

| | Socket | Client's connection ID | Good at | Bad at |
|---|---|---|---|---|
| `own` | new, connected | empty | long transfers, many cores, nothing links two connections | short connections, thousands at once (a descriptor and a buffer each) |
| `handedOn` | an ended connection's, connected | empty | short ones in turn to few servers | short ones at the same time, many servers, a first packet nobody answers (150 ms) |
| `shared(.server)` | one to each server, connected | 8 bytes | short ones at the same time to one server, many open | one thread's work and one buffer for all; a neighbour's load |
| `shared(.all)` | one per address family, unconnected | 8 bytes | many servers, fewest descriptors | macOS' unconnected path (to be measured again), no refusal by ICMP: a server that's gone shows only by time |

"One for many" is two ways, because on macOS being connected may matter more than sharing. A shared socket stays for five seconds after its last connection, so `shared(.server)` does all that `handedOn` does, for 8 bytes more in each packet that
comes and a lookup. If it's as fast in turn, `handedOn` has no reason to stay; the measurements decide, not this table.

## The setting

```swift
/// How a connection over QUIC comes by its UDP socket.
public enum DatagramSocketUse: Sendable, Equatable {
    /// What's best by our measurements, within what keeps connections apart (below).
    case automatic
    case own
    case handedOn
    case shared(Scope)
    public enum Scope: Sendable { case server, all }
}
```

- `ConnectionOptions.datagramSockets = .automatic`, beside `trafficClass` and `localEnd`. So `Client`, `AsyncClient`, `-Z`, WebSockets over HTTP/3, `WebTransportClient`, and `AsyncWebTransport` all have it from `TransferOptions.connection`, without a setting each.
- The sockets are the `ConnectionContext`'s, as now: contexts never have one in common. How many are kept and for how long: `ConnectionContext.socketLimits` (4 and 5 s now).
- **Privacy**: a port in common tells a server, and the network, that two connections are one client's. `automatic` has them in common only where TLS sessions are, as today. A way that's asked for by name is used without resumption too, which the documentation says; that's also what lets the comparison
  measure the socket and the handshake apart. Never in common, whatever is asked: connections with a client certificate or a proxy's credentials, with a chosen local end, with another traffic class; then it's `own`.
- swurl's command: no new option, as curl has none. `SWURL_SOCKETS=own|handed-on|shared|shared-all`, read by the comparison's and benchmarks' programs only, not by the command.
- `TransferInfo.socketUse` (and the WebTransport clients'): what the connection got, so that every comparison can prove it.

## Steps

### 0. Measure on a clean kernel (first thing after the restart; ~20 min)

1. `sysctl net.inet.udp.pcbcount; netstat -an -p udp | wc -l` before anything else, then `Tools/job start` a line of both each minute, with the programs that run.
2. `WebTransportComparison/.build/bin/udp-ceiling`, three times: connected, unconnected. Add to it: `socket` + `connect` + `close`, `socket` + `bind` + `close`, and a trip while 0, 1,000, and 10,000 other sockets are open.
3. `./compare --no-build --rounds 3 setup setup-resumed`: the baseline for everything here.
4. **Who leaves the records**: the count before and after each of: every client and server of the comparison, the test suites of Bytes, swurl, swerf, swing, `footprint`, a browser. (It grew by 52 in the evening's last hours while thousands of sockets were made, so it isn't one for each.) If it's a program of ours: a bug to
   fix first. If it's the system or another program: say so to the user.
5. `Tools/machine` tells both numbers, and warns when the records are over 1,000 and ten times the sockets; `compare` writes them into its heading.

**What it decides:**

| If | Then |
|---|---|
| an `own` session is within 5% of a handed-on one | `automatic` is `own`; `handedOn` stays only if a scenario below shows more than 10% for it |
| an unconnected trip is within 20% of a connected one | `shared(.server)` is dropped: `shared` has no scope |
| it's still several times slower | both scopes, and `automatic` never chooses `.all` |

### 1. The choice between what there is (`own`, `handedOn`), and clients that can be told (~30 min)

- `ConnectionOptions.datagramSockets`, `TransferInfo.socketUse`; `ConnectionContext.socketKeeper` asks the setting instead of `route.sharesSockets` alone.
- `EventQueue.release(_:)`: takes a descriptor's filters back at once (`EV_DELETE`; `forget` only drops changes that weren't told yet). Then `-Z` and `AsyncClient` can hand theirs on, which they can't now.
- Early data may use a kept socket when the setting names it.
- Tests: each value gives what it says, by port (`OpenSockets`, `KeptSocketTests`); a secret, a proxy, or a local end always gives `own`; the queue has forgotten a released descriptor.

### 2. Connection IDs for the client (Bytes, `BytesQUIC`; ~40 min)

- `QUICConfiguration.connectionIDByteCount`, 0 by default, 8 for shared sockets; random.
- Receiving: a short header's number is behind the ID, a long one's destination must be ours, Version Negotiation and Retry name it, `initial_source_connection_id` says it. No other IDs are given out: then RETIRE_CONNECTION_ID stays a protocol violation (it can only name the ID it came to, RFC 9000 19.16).
- With an ID of 0 bytes the code of the receive path mustn't get slower: BytesQUIC's thresholds and gates as they are.
- `QUICPacket.destination(of:idByteCount:)`: whose a datagram is, without opening it. A stateless reset has a random one: `isStatelessReset` is asked of every connection to that address, only for datagrams nobody has.
- Tests in `BytesQUICTests` with `ScriptedQUICServer` (which takes the client's ID from its Initial): both lengths through every existing scenario; fuzzed and cut datagrams; one connection's datagram given to another.

### 3. A shared socket (`SwurlCore/SharedSocket.swift`; ~90 min)

- `QUICSession` gets its datagrams from a `DatagramPath`: `.own(descriptor)`, or `.shared(SharedSocket, id)`. The own path's calls and instructions stay as they are.
- `SharedSocket`: the descriptor, a table from ID to connection, one receiving `DatagramBatch` for all, and the time it was last used.
- **Who reads** (the hard part):
  - *Loops* (`ParallelClient`, so `-Z` and `AsyncClient`; sessions of `AsyncWebTransport`, watched by one shared thread): who's woken takes the batch and gives each datagram to its connection where it lies, no copy. `connectionsByDescriptor` becomes one entry with several connections for such a socket.
  - *Threads that wait* (`WebTransportClient`, `Client`, and every handshake, `connectHTTP3`): one of them reads for all. A datagram of another's is copied to its queue, and it's woken; when the reader has what it wanted, it wakes one who still waits to go on in its place. Those who wait do so in `poll`, on a pipe lent by the
    `SharedSocket` (made once for each thread waiting at the same time, not for each connection), beside what they already wait for (upload sources, `abort`). A condition variable wouldn't do: `poll` can't wait for one.
  - The queue of a connection that nobody reads is bounded (256 KB, then the datagram is dropped, as the kernel's buffer does): QUIC sends it again.
- `DatagramBatch`: with names, for `.all`: `send` to an address, `receive` telling it. (`sendmsg_x` with names on an unconnected socket: a probe first; else `sendto` one at a time, and that's a cost to show.) A datagram from an address that isn't its connection's server is dropped.
- An error of a connected shared socket (`ECONNREFUSED`) is told to all of its connections. Cancelling one mustn't `shutdown` the socket: it wakes its waiter instead (`HandshakeAbort`).
- `finish()` of one connection leaves the socket to the others; the last one starts the five seconds.
- Tests: two and 64 connections at once on one socket, blocking, tasks, loops, and mixed; cancelling one of two; a neighbour that doesn't read; the reader leaves while others wait (every order, by hooks, no sleeps); a refused socket; descriptors after the end (`OpenSockets`); Thread Sanitizer over the suite.

### 4. Comparisons that show the differences (~45 min; can go beside step 3)

`WebTransportComparison`: each client takes `--sockets`, and tells what it did: sockets it opened, full handshakes. `./compare --sockets` runs this table for ours in all four ways and the others in those they have.

| Client | own | handed on | shared |
|---|---|---|---|
| ours, blocking and tasks | yes | yes | both scopes |
| quinn, wtransport | an endpoint for each session | – | one endpoint (as today) |
| webtransport-go | a `quic.Transport` for each | – | one (as today) |

| Scenario | What it does | Expected to be best, and worst |
|---|---|---|
| `setup`, `setup-resumed` (there) | sessions in turn, one server | handed on, shared; own |
| `setup-parallel` | 16 at a time, 400 in all | shared; handed on (only four are kept) |
| `setup-servers` | in turn over 8 servers (new: both servers take several ports) | shared by all; handed on, own |
| `open-many` | 1,000 open at once, a datagram on each, then all closed: rate, footprint, descriptors, the kernel's records | shared; own |
| `download-sessions` | 256 MB over 8 sessions at once | own; shared (one buffer, one reader) |
| `trip-beside-load` | datagrams there and back on one session while another downloads: p50, p99 | own; shared |
| `server-gone` | the server is killed: time until the client knows | connected ones at once; shared by all only by its timeout |
| `download`, `datagram-trip` (there) | one long session | own, handed on, `shared(.server)` alike; `shared(.all)` shows what being unconnected costs |

- Each of the ways has to win one and lose one, or the table says why it's there at all.
- Same rules as for `setup`: everyone in turn, a server for each run, the order turned round every other round, the kernel's records before and after in the heading. Rows are 200 to 400 sessions; the whole of `--sockets` stays under five minutes a server, or gets fewer rounds.
- **HTTP/3**: `swurl/Benchmarks`' "HTTP/3 GET 13 B, new connections" in turn and 16 at once in each way, against nginx, beside curl and Rust's `h3`; `footprint` gets a row for WebTransport on a shared socket.

### 5. The default, and the records (~30 min)

- `automatic` by step 0's table and step 4's numbers, on this Mac; the same comparison on the M3 Ultra before it's called settled.
- Remove what lost: `handedOn` if `shared(.server)` is as fast in turn; a scope that never wins.
- `swurl/ARCHITECTURE.md` (sockets), `RESULTS.md` of both, `WebTransportComparison/README.md` (its paragraph on unconnected sockets, by step 0), `LESSONS.md`.

## Where else it applies

| | |
|---|---|
| swurl over HTTP/3 (`Client`, `-Z`, `AsyncClient`), WebSockets over HTTP/3, DNS over HTTP/3 where a name service is asked by it | the same setting, by steps 1 and 3 |
| Another WebTransport session on a connection that's there | Better than any socket: no handshake at all. Not in this plan: our client allows one session a connection, and a server must allow more. Worth its own plan |
| TCP (HTTP/1.1, HTTP/2, WebSockets, MQTT) | A socket is its connection: keeping the connection is the counterpart, and `Client` does |
| swerf (`-u`) | iperf3's protocol has a socket for each stream |
| swing | has one socket already |

## Gates

- An `own` connection: no more instructions, allocations, or memory than now (`footprint`, `footprint --work`, thresholds of Bytes and swurl).
- A shared one: no allocation for each datagram, and at most 3% more instructions than `own` in `download`.
- `Tools/check` for Bytes, HTTPBytes, swurl; no warnings; no records left in the kernel by our tests (step 0's count).

## Risks

- **Step 3 is most of the work and the risk**, and step 0 may show that it isn't needed: if new sockets are cheap on a clean kernel, steps 1 and 4 with `own` and `handedOn` may be all. Then I'd ask before building it.
- One reader for all is new concurrency: it gets a review of its own, besides the plan's.
- Load balancers that choose by addresses send all of a shared socket's connections to one place; servers that don't look at our IDs would mix them up (none known; the peers in `PEERS.md` and nginx are tried).
