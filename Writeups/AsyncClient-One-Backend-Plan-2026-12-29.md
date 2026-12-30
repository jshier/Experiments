# `AsyncClient` for an app and its backend: which sockets, which protocol, and what's missing

Status: planned, reviewed (15 findings), and built, 2026-12-29: items 1 to 6 (numbers in `swurl/RESULTS.md`, design in `swurl/ARCHITECTURE.md`; what differs from the plan is at the end). Asked for: "Explore the fastest socket configuration for the asyncclient, and which one would be best in real world usage, like an API client to a single backend. Plan, review, and implement."

## What was measured (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4; nginx; `swurl/choices`)

`choices` has the client ask for 2 KB of JSON: one after the other, 20 at once, from a client that's new, and so on, over the loopback interface or a relay with 20 ms (near) or 70 ms (far) there and back. Medians, ms:

| | HTTP/1.1, 2 connections | 8 connections | HTTP/2 | HTTP/3, own socket | handed on | one a server | one for all |
|---|--:|--:|--:|--:|--:|--:|--:|
| here, one after the other | 0.069 | 0.067 | 0.073 | 0.080 | 0.077 | 0.081 | 0.120 |
| CPU each, µs | 28 | 27 | 33 | 32 | 31 | 37 | 67 |
| here, 100 at a time, each | 0.046 | 0.028 | 0.022 | 0.020 | 0.020 | 0.020 | 0.021 |
| CPU each, µs | 27 | 26 | 16 | 15 | 16 | 17 | 20 |
| near, 20 at once, connected | 206 | 63 | 24 | 25 | 25 | 25 | 25 |
| near, new client, first answer | 62 | 62 | 62 | 43 | 43 | 43 | 43 |
| near, new client, 20 at once | 245 | 105 | 102 | 85 | 85 | 85 | 85 |
| far, new client, 20 at once | 851 | 357 | 353 | 286 | 286 | 286 | 286 |
| near, sessions known, early data | – | – | 41 | 22 | | | |

- **How the UDP socket is come by makes no difference to anybody who waits.** One backend is one QUIC connection: nothing is shared or handed on. A socket of its own is the cheapest; one for all costs up to twice the CPU (a datagram from a socket that isn't connected takes 7.6 µs instead of 3.6, and each goes by another thread). `.own` stays.
- **What counts is round trips**: one connection for everything (HTTP/2 or HTTP/3), a round trip less to connect with HTTP/3, another less with early data.
- A request on a kept connection takes the fewest system calls there can be (a wake, a send, two waits, a receive). Nothing to do there.
- **Early data does nothing for 20 at once** (84.4 ms with, 84.6 without): only the request that the connection was made for goes along; the other 19 wait for the handshake.
- **A connection that has died without a word is asked until QUIC's idle timeout (30 s), or over TCP for as long as the kernel tries.** Over HTTP/3 no answer in 20 s, and the next request goes to the same connection; URLSession 6.9 s. (Over TCP the relay still acknowledged what it swallowed, so that was a server that hangs, not
  a dead path: to be measured again.)
- **Where UDP is blocked, `preferred` costs 100 ms for every new connection** (166 ms instead of 64 until the first response, near): nothing remembers that it was. Where it isn't it saves the round trip: 45 ms.
- Bodies aren't compressed unless asked for (`acceptsCompression`), and HTTP/2 isn't offered: `TransferOptions` begin as curl's.

## What to do

1. **Silent connections**, for clients that say so (`ParallelLimits`; `AsyncClient` does; the command does as curl).
   - *In doubt* is a connection on which something is awaited, that has been silent, and on which, over a whole interval, nothing sent was acknowledged though something is under way, with two retransmissions or more. TCP (`TCP_CONNECTION_INFO`; Linux: `TCP_INFO`): acknowledged = written - `tcpi_snd_sbbytes`; under way: `tcpi_rto` isn't 0;
     `tcpi_txretransmitpackets`. (`snd_sbbytes` alone counts what was never sent: a slow upload would be doubted.) The interval: max(3 x (srtt + 4 x var), 500 ms) from the last progress; no call before that. QUIC: two timeouts in a row without an acknowledgement.
   - After a few seconds of silence with something awaited, HTTP/2 and QUIC are pinged, so that a path that died after the request was acknowledged is noticed too. HTTP/1.1 can only have shorter keepalives.
   - In doubt it gets no new requests, doesn't count against the connections for a host, and what waits for room on it is placed again. One replacement for a route at a time, with growing pauses, which belongs to no request: a failure of it ends none, and a request's own deadline goes on.
   - When the new one is there and the old one still silent, requests move that may be repeated (`Client.isSafe`, the rule for early data: the old one may arrive yet) and whose response hasn't begun; counted as resends. An HTTP/1.1 connection that one left is closed. The rest stay, with an end: `TCP_RXT_CONNDROPTIME`, for QUIC a limit of our own; they fail
     then, and aren't repeated. A connection that speaks is as good as ever.
2. **Idle age by a clock that goes on while the Mac sleeps** (`CLOCK_MONOTONIC_RAW`, as `SessionStore`'s), QUIC's idle deadline too: after a night, "idle for 10 s" is wrong.
3. **UDP that doesn't get through is remembered** (`ConnectionContext`, by host and port, 5 minutes): when TCP won and nothing was heard over QUIC. Until then TCP has no wait; QUIC that answers clears it.
4. **`AsyncClient.prepareConnection(to:_:)`**: makes a connection that nobody needs yet, for an app that knows that it will ask, with the options it will ask with. Does nothing if there's one. Never with early data.
5. **`TransferOptions.api(http3:)`**: what an app wants of its backend, ready made: HTTP/2 offered, compressed bodies accepted, no head text, limits for connecting and for silence. HTTP/3 for whoever's backend has it. Early data stays the caller's choice: it can be replayed.
6. **Documentation** at `datagramSockets`, `AsyncClient`: which to take, with these numbers.

Not done: **all waiting requests as early data**. It would save one round trip of the four that 20 responses take, for those who allow early data; for it, the code that has one early request at a time would need a result, a deadline, a cancellation, and a 425 for each of many, on a connection that another thread is working on. **A change of networks noticed at once** (the system's path
updates): the interval above is short enough to begin with.

## Tests and measuring

- A relay that goes silent, in process (`DatagramRelay`; for TCP the accepted socket is bound with `IP_BOUND_IF` to an interface that's down, `gif0`: its acknowledgements go nowhere), a clock that's set by the test for the interval: GET moves, POST doesn't, a slow server that acknowledges isn't doubted, an old one that speaks wins, the last one's connection is closed, cancelling meanwhile, streamed bodies, uploads, all three protocols.
- Thresholds, `footprint`, and the command's instructions as they are (0.5% at most); `choices` with `silent` and URLSession beside ours.
- Independent review of the code: it's concurrency and repeats requests.

## What differs from this plan

- **The end of what stays** is a timer of ours, 15 s in doubt, for all three protocols, not `TCP_RXT_CONNDROPTIME`.
- **Pings** come after 5 s of silence, 10 s after that, and 20 s after that, then no more: a long poll whose path dies later than that isn't noticed until its own limit.
- **HTTP/1.1** has no shorter keepalives: a path that dies once the request has been acknowledged isn't noticed there.
- **`prepareConnection` is a hint**: it doesn't wait, throw, or say how it went.
- **Blocked UDP** is judged only once TLS is up over TCP, so that a slower QUIC isn't taken for a blocked one, and not at all if it doesn't come up.
- **What may have been acted on isn't repeated** also when the doubted connection ends with a reset, where curl repeats a POST on a kept connection.
- **`api`'s least speed** counts of an upload what has arrived, for `AsyncClient` only.
- The code was reviewed independently, and its findings fixed (`swurl/RESULTS.md`).
- **`api`'s limit for silence** is a least speed, a byte a second over a minute, as `-Y` and `-y` have it.
- Not tried: an idle connection across a real sleep of the Mac. `TransmissionState` is Darwin's only, as `SwurlCore` is; Linux' `TCP_INFO` isn't read.
