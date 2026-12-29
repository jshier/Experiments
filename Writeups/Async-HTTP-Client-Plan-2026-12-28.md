# Design: an HTTP client for tasks, and bodies made on the way (E3, E4; 2026-12-28)

Group 4 of `Network-Improvements-Plan-2026-12-28.md`. In SwurlCore, for programs that link it and for its benchmarks: the command doesn't use it. Small on purpose: no request types beside `TransferOptions`, no middleware, no retry rules of its own.

## What it's made of

One `ParallelClient` on one thread, as `-Z` has it, and a mailbox. Everything `Client` knows (proxies, redirects, cookies, authentication, HTTP/3 beside TCP, sessions) comes with it. Tasks never touch a socket: they leave something in the mailbox, wake the loop, and wait for a continuation.

```swift
public final class AsyncClient: Sendable {
    public init(context: ConnectionContext = ConnectionContext(), limits: AsyncClientLimits = AsyncClientLimits())
    /// The whole response, its body at most so many bytes long (`maximumBodyByteCount`).
    public func response(to url: HTTPURL, _ options: TransferOptions = .init(), atMost: Int = 16 << 20) async throws(TransferError) -> Response
    /// The head as soon as it's there; the body as it's read.
    public func open(_ url: HTTPURL, _ options: TransferOptions = .init()) async throws(TransferError) -> StreamingResponse
}
public struct StreamingResponse { status, version, fields; let body: ResponseBody }
public struct ResponseBody: AsyncSequence, Sendable {   // elements: [UInt8], whatever has come since the last
    /// Without an array for each: gives what has come in exchange for `buffer`, whose memory is used for what comes next. `false` at the end.
    public func read(into buffer: inout ByteBuffer) async throws(TransferError) -> Bool
}
```

`Response` is E1's. A `ResponseBody` has one reader; a second one is a precondition's failure. One that's dropped unread ends its transfer.

## Holding a server back

What a slow reader makes us hold is what its server may send unasked, so the bound is a window, `AsyncClientLimits.bodyBufferSize`, 1 MB. **The loop keeps encoded bytes; `ResponseBody` decodes in its reader's task**, 256 KB at a time: zstd makes 128 KB of 4 bytes, so a receive decoded at once could be 8 GB, and would hold up everybody. Wire bytes are what's counted, everywhere (`--tr-encoding` is refused here).

- **HTTP/2**: a connection option, `opensWindowsOnArrival = false`: SETTINGS say the smaller window from the start, and every ordinary stream's opens on `didConsume(_:on:)` with its own window's size (today it assumes a tunnel's). What's given to no reader (a followed redirect's body, a 401's) the loop consumes as it comes. `didConsume` is called after the event loop, not from the handler, which runs while the connection is borrowed; a *read* ends in `sendSoon`. The connection's own window opens as data arrives, as now.
- **HTTP/3**: the bytes stay in QUIC's ring until there's a reader. `streamReceiveWindow` 1 MB, and a connection window of **2 × (100 + 1)** times that: credit is renewed only once half of it is used, so 101 would stand still. A pause can hold one window in the buffer and one in the ring: `read`'s `limit` stops at the first. `awaitBurst` and `stillExpected` leave paused streams out; `settleBeforeLoss` gives a paused one that's complete the rest of its bytes.
- **HTTP/1.1**: the socket isn't read: a flag of its own that `watchReading` and `receive` ask (`isPaused` stops sending too, and three places switch reading on again without asking). Going on calls `receive` where `hasUnreadSecurely`. One receive (256 KB at most) is what's over the bound.

A failure comes after the bytes that came before it, on every protocol (but a reset HTTP/3 stream loses what QUIC still had). A time limit goes on during a pause. Throughput: 1 MB a round trip is 50 MB/s at 20 ms; a program that wants more sets it.

## The loop

`ParallelNext.wait`: nothing now, maybe later. `run(_:)` then doesn't return when nothing's under way: it waits for the queue. `-Z` never says it, so for it nothing changes but one comparison. When woken, `turn()` asks the supply (`ParallelSupply.didWake()`, new, empty by default) and then `prepareNext()` if there was none.

The mailbox: a lock around an array of commands, swapped out whole. The waker is called only when it was empty, and **under the lock**, which also has `isClosed`, set by the loop before its queue goes: a bare descriptor may be another's by then. Commands: *start*, *cancel*, *read* (a reader took the buffer: go on), *supply* (a body source has more), *stop*.

Each request has a small shared state under a lock of its own: `idle`, `waiting(continuation)`, `done(result)`, and `isCancelled`, which stays. Whoever ends it takes the continuation out, so it's resumed once. Continuations are resumed after the locks are let go: collected in a turn, resumed at its end. *start* carries the URL, options, and this state (all `Sendable`); **the loop makes the `ParallelTransfer`**, the `Client`, and the `ParallelClient` on its own thread. A transfer is for one request: commands name it by a number that's never used twice.

## Cancelling

By `withTaskCancellationHandler`, whose handler can run before the operation: it sets `isCancelled`, then leaves *cancel*. The loop looks at `isCancelled` when it takes *start*, and **`settle` before anything that goes on** (a resend, a redirect, a 401, 417, 425), so a cancel that finds its transfer ended isn't lost. The task hears `.cancelled` (a new `TransferError` code) when the loop has seen to it.

| Where | What happens |
|---|---|
| *start* not seen yet, or `upcoming` | never started; answered directly (it isn't in `running`, so not through `end`) |
| `unplaced`, `waitingForHost`, a QUIC connection's `waiting` | taken out of the list, ended |
| its connection is being made | ended; if nobody else wants the connection, the attempt is **aborted** (as `HandshakeAbort` does for WebSockets), and gives its host's place back at once: a server that says nothing would hold it for five minutes |
| early data with a helper | ended; the helper's connection is closed when it's done. The request may still reach the server after `await` returned: documented |
| under way on HTTP/2, HTTP/3 | the stream is reset; the others go on |
| under way on HTTP/1.1 | the connection is closed |
| ended, `settle` not reached | complete: the result is there. Anything that would go on: cancelled |
| over | nothing: its number is gone |

Cancelling a `read` ends the transfer (unlike `AsyncWebSocket.receive`): documented.

## The end

The thread holds the loop's state, not the `AsyncClient`. `deinit` leaves *stop* and wakes; the thread ends the transfers left, closes, and goes. No join. `ResponseBody` holds the client (else `AsyncClient().open(url)` would stop under its reader), through a class whose `deinit` ends an unread transfer. A command after `isClosed` is answered with a failure by whoever leaves it. `init` can't fail: without a descriptor or thread every request fails with that error. No `shutdown()` yet: tests have a hook.

## Limits

`AsyncClientLimits`:

- `maximumCount` 1,000 under way; `maximumConnectionsPerHost` 8. **A transfer that's paused, or waits for its body's source, counts for neither**, nor does its HTTP/1.1 connection: they'd keep the one they wait for from starting. On HTTP/3 a request doesn't wait for a stream when all those open are paused: it gets a new connection.
- `maximumPausedCount` 256: the bound of what's held together. One more fails its `open` with an error that says so, rather than waiting for something nobody can see.
- `maximumConnecting` 32: connections being made at once, over all hosts (each has a thread).
- `maximumIdleCount` 64, and an age of 90 s: `ParallelClient` keeps as many as `maximumCount`, made for one command.

For a client that lives long, in `ParallelClient` itself (`-Z` gains too): `waitingForHost` is placed again only when that host has a place, not every turn (1,000 requests on 8 connections would be placed about 60,000 times); `unsharedRoutes` is bounded; `hasDeadlines` falls back when no transfer has one.

## Bodies made on the way (E4), after the mailbox works

```swift
public protocol BodySource: AnyObject, Sendable {
    /// Some of the body's next bytes. Called by the thread that moves the transfer, never by two at once; must not wait.
    func read(into bytes: inout OutputRawSpan) throws(BodySourceFailure) -> BodySourceState   // .more, .notYet, .end
    /// Goes back to the start, for a redirect or another try; `false` if it can't.
    func rewind() -> Bool
    /// Called once, before the first read: whoever said `.notYet` calls it when there's more.
    /// `false` when it's another request's already: options are values, and may be used twice.
    func attach(_ wake: BodyWaker) -> Bool
    /// Nobody will read any more, whatever became of the request: said once, after the last call of the others.
    func didEnd()
}
case source(any BodySource, byteCount: Int?)
```

- A blocking `Client` that's told `.notYet` waits on the same waker (a semaphore), up to the transfer's deadline. `ParallelClient` leaves the body in `sources` without a descriptor, and *supply* puts it back.
- `.more` without bytes is a failure (it would spin the one thread); `.notYet` and `.end` may come with some.
- `byteCount` known: fewer or more is an error (`.sendError`). It's never offered more room than what's left, and **the last bytes are held back until it has said `.end`**: once they're out, the server has a whole request.
- Failing: HTTP/1.1 closes the connection (a chunked body gets no last chunk), HTTP/2 and HTTP/3 reset. Never a body that looks whole.
- The source's own error arrives with the caller: `TransferError.underlying`, not an `errno`.
- "Can be sent again" is asked (`rewind()`), where today `byteCount == nil` stands for no, in all five places: resend, redirect, 401 and 407, 417 (which asked nothing until this review: fixed on its own, B8), 425. Only if something was read.
- `sources` are known by body, not by descriptor, and leave the list in `dropBody`.
- No `Expect` for a source of unknown size unless it's asked for: a second's wait before every upload.
- `BodyWaker` can outlive everything: it goes through the mailbox and its `isClosed`.
- From tasks: `AsyncBody(byteCount:)`, a source with a bounded buffer: `write(_:) async throws` (which throws once `didEnd` was said: a 413 before the body is out), `finish()`, `fail(_:)`. An `AsyncSequence` is written to it in a loop by the caller.

## Order, tests, gates

0. `ParallelClient` for a long life (Limits), and a 417's head marked `isFollowed` (else `open` hears of two).
1. HTTP/2's windows on `didConsume` for ordinary streams (HTTPBytes) and the QUIC windows passed through. Test: a stream that isn't read stops at its window and the next one doesn't, on HTTP/3 with 40 MB read before 99 others pause; a redirect and a 401 with bodies of 3 MB.
2. `.wait`, `didWake`, the mailbox, `response(to:)`, cancelling. Tests: every row of the table above, made to happen with a `package` hook and a scripted server; dropped clients; `stop` against a start.
3. `open`, `ResponseBody`. Tests: 60 unread bodies and a 61st that's read, on each protocol; memory held stays under the bound; a reader that comes back.
4. `BodySource`, `AsyncBody`. Tests: too few, too many, a failure in the middle (the server mustn't see a whole body), a redirect that rewinds and one that can't.
5. Benchmarks: 13 B one at a time and 100 at once on HTTP/1.1, 2 and 3, 100 MB down and up, beside AsyncHTTPClient's rows.

Gates: `-Z`'s rows within 0.5% in instructions; 1,000 small requests from tasks at less CPU than AsyncHTTPClient; no allocation for a chunk read with `read(into:)`; a task switch or two a request, not more.

## What the review changed

Everything in bold, and the cancelled-before-started case, the wire-byte counting, `didEnd`, the limits that would have blocked themselves, and what a client that lives long needs. Report and probes: `~/Scratch/net-1228.noindex/design-review/`.

## How it came out

All five steps are built (`swurl/RESULTS.md`, 2026-12-28; `swurl/ARCHITECTURE.md`). Gates: 27 ms of CPU for 1,000 small requests to AsyncHTTPClient's 66 (POSIX) and 111; no allocation for a piece read with `read(into:)`; about one task switch a request. **`-Z` missed its gate a little**: +0.7%, +0.6%, and +1.1% in instructions over HTTP/1.1, 2, and 3, cycles −1.3% to +0.8%.

The review of the code found six defects, five of them real and fixed, four with a test that hangs without its fix: a body's source that was never told of a request that ended before it had a transfer; idle connections that didn't make room when there were more of them than allowed; a body asked to start over though nothing was taken of it; an idle QUIC connection counted as one where everybody is held back; requests that waited for a stream beside held-back ones for ever. The sixth, that a second gzip member was lost, wasn't so. (The one about idle QUIC connections has no test of its own.)
