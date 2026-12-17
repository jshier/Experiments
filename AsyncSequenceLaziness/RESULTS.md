# AsyncSequenceLaziness: what `compactMap(\.property).first(where:)` pulls, and what its source is told

2026-12-17, Xcode 27.3 (27C47, Swift 6.4.4), macOS 27.3 (26C62) on an M3 Ultra (Mac15,14). Standalone package: Swift 6
mode, `NonisolatedNonsendingByDefault`, no default actor isolation, no dependencies beyond the SDK.

```sh
swift test                      # the checks
swift run laziness              # parts 1 and 2's tables, tab-separated; exit 1 if any scenario differs
swift run -c release laziness   # the same in release (identical on 2026-12-17)
```

## The question

Anecdotes say `await sequence.compactMap(\.property).first(where: { _ in true })` doesn't stop at the first match. The
standard library's code says it should (Xcode 27.3's `_Concurrency.swiftinterface`, both `@inlinable`):

- `first(where:)` is `_first`: `for try await element in self { if try await predicate(element) { return element } }`.
  It returns from inside the loop, so it never calls `next()` again.
- `AsyncCompactMapSequence.Iterator.next()` and `next(isolation:)` loop on `baseIterator.next()` until the transform
  gives a non-`nil` value, and return it.

## 1. The chain stops at the first match, whatever the source (2026-12-17)

### Setup

Every source produces `Item`s (`struct Item { var property: Int? }`) and sits behind `Probe`, a transparent
`AsyncSequence` that passes every call and result through. It records each item the source gives, the source's end,
and the release of its iterator (a token's `deinit`). The chain under test is exactly the anecdote's:
`Probe(base:).compactMap(\.property).first(where: { _ in true })`.

- **Elements**: `matchAtThird` gives `nil`, `nil`, then each position's own number (2, 3, 4, …), so a value shows
  which element it came from. `noMatch` gives only `nil`s.
- **Tail**: what the source does after its first 5 items. It `finishes`, `neverFinishes` (produces nothing more and
  never ends), or is `endless` (keeps producing forever).

| Source | What |
|---|---|
| `custom` | A custom `AsyncSequence` whose iterator returns without suspending |
| `customSuspending` | The same, with `await Task.yield()` before every result |
| `stdlibMap` | The standard library's `map` over `custom` |
| `unfolding` | `AsyncStream(unfolding:)` |
| `streamPrebuffered` | `AsyncStream.makeStream()`, every item yielded before the consumer starts |
| `streamProducer` | `AsyncStream.makeStream()`, a producer task yielding while the consumer runs (`Task.yield()` between items) |
| `throwingStreamProducer` | The same with `AsyncThrowingStream` |
| `publisherValues` | Combine's `.values` over `[Item].publisher` (`.append(Empty(completeImmediately: false))` to never finish; `(0...).lazy.map(…).publisher` for endless) |
| `pipeLines` | Foundation's `FileHandle.bytes.lines` over a `Pipe`, written up front, its write end closed or left open; lines mapped to items |

`streamPrebuffered` and `pipeLines` can't be endless, since everything is written before the consumer starts. Without
a match, only sources that finish are run: a source that never ends would keep the consumer waiting, which is a
separate question.

### Results

All 34 scenarios gave one of two traces, in debug and release:

| Elements | Tail | Value | Pulls | Trace at return |
|---|---|---|---|---|
| `matchAtThird` | `finishes`, `neverFinishes`, `endless` | 2 | 3 | `nil nil 2 released` |
| `noMatch` | `finishes` | `nil` | 6 | `nil nil nil nil nil end released` |

Every source gave the same trace for each row. The `matchAtThird` rows cover all 9 sources with every tail each can
have (25 scenarios), and the `noMatch` row covers all 9 sources (9 scenarios).

- **It stops at the first match.** The source was asked for exactly the three items up to and including the first
  non-`nil` one, never the fourth. This held for every source, including ones that never end and ones that produce
  forever.
- **The iterator chain is gone before the `await` returns.** `released` is recorded before `first(where:)` returns,
  so nothing is left that could ask the source for more.
- **The source's own behavior doesn't matter to the consumer.** Whether it suspends, buffers, pulls, pushes from
  another task, goes through Combine's demand, or reads from a pipe, the consumer saw the same trace.
- **The probe can tell the difference.** With the predicate changed to `{ $0 > 2 }`, all 25 match scenarios failed,
  showing the extra pull and the value 3. The no-match ones didn't change.

So when the anecdotes say it "doesn't stop", they can't mean this chain pulls too far or keeps waiting after a match
has arrived. What's left to check is the producer side and the delivery: whether `onTermination` runs (it depends on
whether anything else still references the stream), producers that keep running, the buffering policy dropping items
before the consumer starts waiting, another consumer taking the item, and an executor that is busy when the result
arrives.

## 2. What the source is told when the consumer stops, and `.lazy` (2026-12-17)

### Setup

`TerminationScenario` covers five sources. Each never ends on its own (`neverFinishes`), so any end the producer side
sees is a termination signal. Each source is set up so that signal can be observed:

| Source | Producer-side signal recorded |
|---|---|
| `custom` | Its iterator's `deinit` (`iterator released`), which the sequence's author controls |
| `unfolding` | `AsyncStream(unfolding:onCancel:)`'s `onCancel` |
| `stream`, `throwingStream` | `onTermination`, and what one more `yield` returns once the chain is released |
| `publisherValues` | `handleEvents(receiveCancel:)` on the publisher under `.values` |

The other dimensions:

- **Holding**: `chainOnly` (the source is a temporary inside the chain's expression) or `heldElsewhere` (a local
  holds it too and is released last).
- **Ending**:
  - `firstMatch`: `first(where:)` returns at the third element.
  - `loopBreakOnMainActor`: `for try await value in chain { found = value; break }` in a `@MainActor` function.
  - `cancelledWhileWaiting`: only `nil`s, and the consumer's task is cancelled once it has pulled five, as it asks for
    or waits for a sixth. Every source checks cancellation as `next()` starts, so both give the same result.
- **Modifier**: `plain`, or the source's `.lazy` (below) under the probe. Combine's `.values` has no `.lazy`.

Signals are taken at three moments. `at return` is right after the consumer's call returns, with the chain value
still alive. `chain released` is after the chain value is gone. `all released` is after the `heldElsewhere` local is
gone too.

### Without `.lazy`

All 30 plain scenarios matched `TerminationScenario.expected`, in debug and release. `firstMatch` and
`loopBreakOnMainActor` gave the same rows.

| Source | Stopped at a match, chain only | Stopped at a match, held elsewhere | Cancelled while waiting |
|---|---|---|---|
| `custom` | at return | at return | at return |
| `unfolding` | **never** | **never** | at return (`onCancel`) |
| `stream`, `throwingStream` | once the chain value is released; then `yield` → `terminated` | **only once the last copy is released**; until then `yield` → `enqueued` | at return; `yield` → `terminated` |
| `publisherValues` | at return (`receiveCancel`) | at return | at return |

- **Returning isn't terminating, for `AsyncStream`.** Releasing one iterator does nothing to the stream.
  `onTermination(.cancelled)` comes from the `deinit` of the stream's `_Context`. The stream value and every one of
  its iterators hold that object, so the `deinit` runs only once all of them are gone. If a property, a local, or
  another consumer still holds the stream, the producer is never told. Its `yield`s
  keep returning `enqueued` into a buffer nobody reads, and a producer task that checks them keeps running. This is
  the "doesn't stop" of the anecdotes.
- **`AsyncStream(unfolding:)` never hears about an early exit.** `onCancel` runs only on task cancellation. Since the
  stream is pulled, nothing more is produced either, but whatever its closure holds lives as long as the stream.
- **Combine's `.values` cancels its subscription when its iterator is released**, whoever holds the publisher.
- **Cancelling the consumer's task tells every source at once**, held or not. A cancelled `next()` runs the source's
  cancellation handler (`AsyncStream` terminates its storage; `AsyncPublisher` cancels its subscription), and
  cancellation reaches the custom source's wait, which ends it.
- **`first(where:)` behaves as `@concurrent`.** In the Swift 6.4 SDK it's a plain `async` function in a module built
  without `NonisolatedNonsendingByDefault`. It runs off the caller's actor, so a chain that isn't
  `Sendable` can't be sent to it and then used again ("sending 'chain' risks causing data races"). That's why `Probe`
  and `.lazy` are conditionally `Sendable`, as the standard library's `compactMap` already is. The iterator is
  released inside `first(where:)`, on the generic executor. With `for await` it's released on the consumer's own
  actor.

### `.lazy`: ending the source when the consumer stops early

`AsyncSequence` has no public way to say "stop". What the standard library's streams do take as an end is a `next()`
call in a cancelled task: it runs their cancellation handler (`onTermination`, or `onCancel` when unfolding).
`.lazy` (`Sources/AsyncSequenceLaziness/Lazy.swift`, `TerminatingAsyncSequence`) uses that:

- Its iterator owns the source's iterator in a class, so all copies of one iterator share it.
- When the last copy goes away before the source ended, the class's `deinit` starts a `Task.immediate`. The task
  cancels itself and calls the source's `next()` once.
- `Task.immediate` runs on the releasing thread until the task first suspends, and the streams' cancellation handlers
  run synchronously. So the source is told inside the `deinit`, before the consumer's call returns.
- A source that ended or threw needs nothing, and gets nothing.

**Where it's offered.** That last `next()` runs in another task than the consumer's. The first version offered `.lazy`
on every `AsyncSequence`, and the review below found that unsound. Now it's offered only where running `next()` in
another task is safe:

- On any sequence whose iterator is `Sendable`.
- On `AsyncStream` and `AsyncThrowingStream`. Their iterators aren't `Sendable`, but their last `next()` touches only
  the lock-protected storage and the `@Sendable` closures they were given.
- Not on Combine's `.values`: its iterator isn't `Sendable`, and it already cancels on release.

The probe sits above `.lazy`, so it measures the public API as offered.

All 24 `.lazy` scenarios had the source's signal **at return**. That covers every source, holding, and ending,
including a held `AsyncStream` (`yield` → `terminated`), `unfolding` (`onCancel`), and the main-actor `break`. The
trace is the plain one: `nil nil 2 released`.

What it costs:

- **One more `next()`, and the element it takes.** Two tests measure this:
  - `lazyTakesOneBufferedElement`: of a held stream's five buffered items, a second consumer then got only `[4]`.
    Element 3 went to the extra `next()` and was discarded, and the stream ended.
  - `lazyDoesNotProduceAgainWhenUnfolding`: the producing closure ran 3 times, not 4, and `onCancel` ran once.
    Unfolding's cancellation handler takes the closure before it can run.
- **A stream ends for every consumer**, not only this one.
- **It runs inline on the releasing thread** until it suspends. In the review's probe, a `Sendable` source that blocks
  for 0.5 s per element made a main-actor `break` take 0.505 s instead of 0.0001 s. A release made while holding a lock
  also runs the source's cancellation handlers under that lock.
- **A source that ignores cancellation** keeps that task waiting until it produces an element or ends.
- **It acts only on release.** A consumer that keeps its iterator keeps the source.
- **Copies of one iterator share one position.** Using two copies at once traps (`overlappingCopiesTrap`, an exit
  test), where it would otherwise race on the source's iterator.
- `Task.immediate` needs macOS 26 / iOS 26 or later.

**`Task.immediate` is what makes it synchronous.** With a plain `Task` in the `deinit`, 8 to 11 of the 24 `.lazy`
rows failed, depending on the run. The main-actor `break` rows failed most often: the `Task` hadn't run by the last
snapshot, so there was no signal anywhere, `yield` → `enqueued`, and the custom iterator hadn't even been released.
With `Task.immediate`, all 24 passed in every run. The review's probe also found the source told synchronously from
every releasing context it tried: the main actor, a default actor, an actor on a `DispatchSerialQueue`, a
`@concurrent` function, a task executor preference, and a plain thread with no task. In the SDK, `Task.immediate`
starts synchronously whenever its closure is nonisolated, as it is in a nonisolated `deinit`.

### Review (2026-12-17)

An adversarial review (a separate agent, read-only, probes in `~/Scratch/async-laziness-review.noindex`) found:

- **Real: `.lazy`'s last `next()` raced with the consumer.** A sequence whose iterator shares a non-`Sendable` class
  with its consumer was used in a main-actor `for await … .lazy { break }`, followed by 200k increments on the main
  actor. The iterator's last `next()` suspended, then ran its own increments on a GCD thread. ThreadSanitizer reported
  "Swift access race … `SharedSeq.Iterator.next()` by thread T1 / previous write … by main thread". The review's runs
  also lost updates (counts 567667 and 565029 of 600000). It compiled with no warning: the `nonisolated(unsafe)`
  claimed "nothing else reaches this iterator", true of the iterator but not of the state it shares. **Fixed** by
  offering `.lazy` only where that last call is safe (above). The racing probe now fails to compile:
  "type 'SharedSeq.Iterator' does not conform to the 'Sendable' protocol".
- **Real: copies of one iterator used at once didn't trap.** Two main-actor tasks on copies over a suspending source
  gave `0, 1` silently. Exclusivity on the class property isn't checked across tasks. **Fixed** with a precondition.
  The probe now traps, and `overlappingCopiesTrap` fails without the precondition.
- **Cost left out: the inline run** (0.505 s above). **Documented.** It's what finishing synchronously means.
- **Wrong claims, corrected:**
  - Part 2's scenario count: 30 plain and 30 lazy, not 60 plain.
  - What keeps `_Context` alive: the stream and its iterators, not the stream alone.
  - `first(where:)` behaves as `@concurrent` but isn't spelled that way.
  - `.lazy`'s doc said "every source" takes a cancelled `next()` as an end; the custom source just returns an element.
- **Not reproduced:** `Task.immediate` failing to start synchronously in some context (above).
- **Harness:** no measurement flaws found.
  - The temporaries from `make()` are destroyed before the next statement, a guarantee rather than an optimizer
    accident.
  - `held` is released only at `held = nil`.
  - `Trace.waitForEvents` handles cancellation before or after the waiter is registered.
  - `SentAcross` is sound as used.

The name `.lazy` follows the request. It describes the chain's laziness rather than the termination, so a name such
as `terminatingSourceOnRelease` would say more.
