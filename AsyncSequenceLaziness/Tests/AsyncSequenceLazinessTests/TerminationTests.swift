import AsyncSequenceLaziness
import Synchronization
import Testing

/// What a source's producer side is told when the consumer stops, and when: the time limit only catches a hang.
@Suite(.timeLimit(.minutes(1)))
struct TerminationTests {
    /// Without `.lazy`: a custom iterator's release and Combine's cancellation come as `first(where:)` returns; an
    /// `AsyncStream` terminates only once neither it nor an iterator of it is left (a held one keeps taking `yield`s);
    /// an unfolding stream hears nothing; a cancelled consumer ends every source at once. With `.lazy`: every source
    /// that offers it is told before the consumer's call returns.
    @Test(arguments: TerminationScenario.all)
    func signals(_ scenario: TerminationScenario) async throws {
        let outcome = try await scenario.run()
        #expect(outcome == scenario.expected)
    }

    /// `.lazy`'s last `next()` takes the next buffered element: a held stream gives another consumer only what's left
    /// after it, then ends.
    @Test
    func lazyTakesOneBufferedElement() async {
        let (stream, continuation) = AsyncStream.makeStream(of: Item.self)
        for index in 0..<Elements.finiteCount { continuation.yield(Elements.matchAtThird.item(at: index)) }
        let first = await stream.lazy.compactMap(\.property).first(where: { _ in true })
        var rest: [Int?] = []
        for await item in stream { rest.append(item.property) }
        #expect(first == 2)
        #expect(rest == [4])
    }

    /// On an unfolding stream, `.lazy`'s last `next()` calls `onCancel` and not the producing closure.
    @Test
    func lazyDoesNotProduceAgainWhenUnfolding() async {
        let produced = Mutex(0)
        let cancelled = Mutex(0)
        let stream = AsyncStream(
            unfolding: {
                let index = produced.withLock { count in
                    defer { count += 1 }
                    return count
                }
                return Elements.matchAtThird.item(at: index)
            },
            onCancel: { cancelled.withLock { $0 += 1 } }
        )
        let first = await stream.lazy.compactMap(\.property).first(where: { _ in true })
        #expect(first == 2)
        #expect(produced.withLock(\.self) == 3)
        #expect(cancelled.withLock(\.self) == 1)
    }

    /// Copies of one `.lazy` iterator share the source's iterator, so using two at once traps instead of racing.
    @Test
    func overlappingCopiesTrap() async {
        await #expect(processExitsWith: .failure) {
            await nextOnTwoCopies()
        }
    }
}

/// A source whose iterator suspends in every `next()` and never traps on its own (an `AsyncStream` would: "more than
/// one task").
private struct Ticks: AsyncSequence, Sendable {
    struct Iterator: AsyncIteratorProtocol, Sendable {
        mutating func next() async -> Int? {
            await Task.yield()
            return 1
        }
    }

    func makeAsyncIterator() -> Iterator {
        Iterator()
    }
}

/// Two copies of one `.lazy` iterator on the main actor, each in a `next()` that suspends: the second call traps.
@MainActor
private func nextOnTwoCopies() async {
    let first = Ticks().lazy.makeAsyncIterator()
    let second = first
    let other = Task { @MainActor in
        var copy = first
        _ = await copy.next()
    }
    await Task.yield()
    var copy = second
    _ = await copy.next()
    await other.value
}
