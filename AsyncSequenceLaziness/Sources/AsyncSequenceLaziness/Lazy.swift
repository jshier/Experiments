// `.lazy`: a sequence that ends its source when its consumer stops early.
//
// Dropping an iterator is all `first(where:)`, `break`, or any early exit does, and not every source takes that as an
// end: an `AsyncStream` terminates only once neither the stream nor any iterator of it is left, and an
// `AsyncStream(unfolding:)` never calls its `onCancel` (Combine's `values` does cancel its subscription; RESULTS.md,
// part 2). What the standard library's streams do take as an end is a `next()` in a cancelled task. So when this
// sequence's iterator is released before its source ended, it calls the source's `next()` once more, in a task cancelled
// before the call and started with `Task.immediate`, which runs it on the releasing thread until it first suspends: a
// stream's cancellation handler (`onTermination`, `onCancel`) runs there, before the consumer's call returns.
//
// That last `next()` runs in another task than the consumer's, so it's offered only where that is safe: on sources
// whose iterator is `Sendable`, and on `AsyncStream` and `AsyncThrowingStream`, whose iterators touch only their
// lock-protected storage and the `@Sendable` closures they were given. (An iterator sharing non-`Sendable` state with
// its consumer would race with it: a review's probe showed lost updates and a ThreadSanitizer report.)
//
// The costs:
// - That last `next()` takes an element if one is buffered, and a stream ends for every consumer, not only this one.
// - It runs inline on the releasing thread until it suspends: a source that blocks there blocks the consumer, and a
//   release made under a lock runs the source's cancellation handlers under that lock.
// - A source that ignores cancellation keeps that task waiting until it produces an element or ends.
// - It acts on release only: a consumer that keeps its iterator keeps its source.
// - Copies of one iterator share one position; using two at once traps.

public extension AsyncSequence where AsyncIterator: Sendable {
    /// This sequence, ending its source when the consumer stops early: one more `next()`, in a cancelled task.
    var lazy: TerminatingAsyncSequence<Self> {
        TerminatingAsyncSequence(base: self)
    }
}

public extension AsyncStream {
    /// This stream, terminated when the consumer stops early (`onTermination(.cancelled)`, or `onCancel` when unfolding),
    /// before the consumer's call returns, whoever else holds the stream.
    var lazy: TerminatingAsyncSequence<Self> {
        TerminatingAsyncSequence(base: self)
    }
}

public extension AsyncThrowingStream {
    /// This stream, terminated when the consumer stops early (`onTermination(.cancelled)`), before the consumer's call
    /// returns, whoever else holds the stream.
    var lazy: TerminatingAsyncSequence<Self> {
        TerminatingAsyncSequence(base: self)
    }
}

/// An `AsyncSequence` that ends its source when its consumer stops early: see `lazy`.
public struct TerminatingAsyncSequence<Base: AsyncSequence>: AsyncSequence {
    public typealias Element = Base.Element
    public typealias Failure = Base.Failure

    let base: Base

    /// Only through `lazy`, whose constraints make the last `next()` in another task safe.
    init(base: Base) {
        self.base = base
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(owner: Owner(base.makeAsyncIterator()))
    }

    public struct Iterator: AsyncIteratorProtocol {
        let owner: Owner

        public mutating func next(isolation actor: isolated any Actor?) async throws(Failure) -> Element? {
            try await owner.next(isolation: actor)
        }

        public mutating func next() async throws(Failure) -> Element? {
            try await next(isolation: #isolation)
        }
    }

    /// The source's iterator, shared by the copies of one `Iterator`, ended when the last copy goes away.
    final class Owner {
        /// `nil` once the source ended or threw.
        var iterator: Base.AsyncIterator?
        /// Whether a `next()` is running: copies of one iterator can't be used at once.
        var isNexting = false

        init(_ iterator: Base.AsyncIterator) {
            self.iterator = iterator
        }

        func next(isolation actor: isolated any Actor?) async throws(Failure) -> Element? {
            precondition(!isNexting, "copies of one `lazy` iterator used at once")
            guard iterator != nil else { return nil }
            isNexting = true
            defer { isNexting = false }
            do throws(Failure) {
                let element = try await iterator!.next(isolation: actor)
                if element == nil { iterator = nil }
                return element
            } catch {
                iterator = nil
                throw error
            }
        }

        deinit {
            guard let iterator else { return }
            // Safe: the owner is being destroyed, so nothing else reaches this iterator, and `lazy` exists only where
            // its `next()` may run in another task (a `Sendable` iterator, or a standard library stream's).
            nonisolated(unsafe) var last = iterator
            // A plain closure, so the task's isolated closure needn't capture the iterator's (non-`Sendable`) metatype.
            // Safe: only the task below calls it, once.
            nonisolated(unsafe) let finish: () async -> Void = { _ = try? await last.next(isolation: nil) }
            Task.immediate {
                withUnsafeCurrentTask { task in
                    // Safe: the current task, inside its own body.
                    unsafe task?.cancel()
                }
                await finish()
            }
        }
    }
}

extension TerminatingAsyncSequence: Sendable where Base: Sendable {}
