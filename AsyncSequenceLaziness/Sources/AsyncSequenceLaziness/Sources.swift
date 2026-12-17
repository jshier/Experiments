import Combine
import Foundation
import Synchronization

/// The kinds of `AsyncSequence` under the chain.
public enum Source: String, Sendable, CaseIterable {
    /// A custom `AsyncSequence` whose iterator returns without suspending.
    case custom
    /// A custom `AsyncSequence` whose iterator suspends (`Task.yield()`) before every result.
    case customSuspending
    /// The standard library's `map` over `custom`.
    case stdlibMap
    /// `AsyncStream(unfolding:)`: pulled, one call per `next()`.
    case unfolding
    /// `AsyncStream.makeStream()`, every item yielded before the consumer starts.
    case streamPrebuffered
    /// `AsyncStream.makeStream()`, items yielded by a producer task while the consumer runs.
    case streamProducer
    /// `AsyncThrowingStream.makeStream()`, items yielded by a producer task while the consumer runs.
    case throwingStreamProducer
    /// Combine's `Publisher.values` over a sequence publisher (`AsyncPublisher`, demand of one per `next()`).
    case publisherValues
    /// Foundation's `FileHandle.bytes.lines` over a pipe, each line mapped to an item.
    case pipeLines

    /// The tails this source can have: a prebuffered stream or a pipe written up front can't be endless.
    public var tails: [Tail] {
        switch self {
        case .streamPrebuffered, .pipeLines: [.finishes, .neverFinishes]
        default: Tail.allCases
        }
    }
}

/// A custom `AsyncSequence` following a script.
struct Scripted: AsyncSequence, Sendable {
    typealias Element = Item
    typealias Failure = Never

    let script: Script
    let suspends: Bool
    /// Where its iterators record `iterator released`, if anywhere.
    var signals: Signals?

    func makeAsyncIterator() -> Iterator {
        Iterator(script: script, suspends: suspends, token: signals.map { SignalToken($0, "iterator released") })
    }

    struct Iterator: AsyncIteratorProtocol {
        typealias Failure = Never

        let script: Script
        let suspends: Bool
        let token: SignalToken?
        var index = 0

        mutating func next() async -> Item? {
            if suspends { await Task.yield() }
            defer { index += 1 }
            return await script.element(at: index)
        }
    }
}

/// The next index of a pulled stream's producing closure.
final class Counter: Sendable {
    private let value = Mutex(0)

    func next() -> Int {
        value.withLock { value in
            defer { value += 1 }
            return value
        }
    }
}

extension Script {
    /// Yields this script's items to a stream as a producer task: until the stream stops taking them or the task is
    /// cancelled when endless, else the finite items and then the tail.
    func produce(yield: (Item) -> Bool, finish: () -> Void) async {
        var index = 0
        while tail == .endless || index < Elements.finiteCount {
            guard !Task.isCancelled, yield(elements.item(at: index)) else { break }
            index += 1
            await Task.yield()
        }
        if tail == .neverFinishes { await suspendUntilCancelled() }
        finish()
    }

    /// The lines a pipe carries: an item's `property`, or `nil`.
    var pipeText: String {
        finiteItems.map { $0.property.map(String.init) ?? "nil" }.joined(separator: "\n") + "\n"
    }
}
