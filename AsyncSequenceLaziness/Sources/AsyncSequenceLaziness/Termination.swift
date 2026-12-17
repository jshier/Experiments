import Combine
import Synchronization

/// What a source's producer side was told, in order.
public final class Signals: Sendable {
    private let recorded = Mutex<[String]>([])

    public init() {}

    func record(_ signal: String) {
        recorded.withLock { $0.append(signal) }
    }

    public var all: [String] {
        recorded.withLock(\.self)
    }
}

/// Records `name` when the iterator holding it goes away: a custom source's own signal.
final class SignalToken: Sendable {
    let signals: Signals
    let name: String

    init(_ signals: Signals, _ name: String) {
        self.signals = signals
        self.name = name
    }

    deinit {
        signals.record(name)
    }
}

/// Sources whose producer side can learn the consumer is gone, and how.
public enum TerminationSource: String, Sendable, CaseIterable {
    /// A custom `AsyncSequence`: its iterator's `deinit` (`iterator released`), which its author controls.
    case custom
    /// `AsyncStream(unfolding:onCancel:)`: `onCancel`.
    case unfolding
    /// `AsyncStream`: `onTermination`, and what `yield` returns.
    case stream
    /// `AsyncThrowingStream`: `onTermination`, and what `yield` returns.
    case throwingStream
    /// Combine's `values`: the subscription's cancellation (`handleEvents(receiveCancel:)`).
    case publisherValues
}

/// Who references the source besides the chain.
public enum Holding: String, Sendable, CaseIterable {
    /// Nobody: the source is a temporary inside the chain's expression.
    case chainOnly
    /// A local that outlives the chain, released last.
    case heldElsewhere
}

/// How the consumer stops.
public enum Ending: String, Sendable, CaseIterable {
    /// `first(where:)` returns the third element (`matchAtThird`).
    case firstMatch
    /// `for await value in chain { …; break }` on the main actor, at the third element: the iterator is released on the
    /// main thread instead of inside `first(where:)`, which is `@concurrent`.
    case loopBreakOnMainActor
    /// No match (`noMatch`): the consumer's task is cancelled once it has pulled five, as it asks for or waits for a
    /// sixth (every source checks cancellation as `next()` starts, so both give the same).
    case cancelledWhileWaiting
}

/// What the probe wraps.
public enum Modifier: String, Sendable, CaseIterable {
    /// The source itself.
    case plain
    /// `source.lazy` (ends the source when its iterator is released early), on the sources that offer it: Combine's
    /// `values` doesn't (its iterator isn't `Sendable`) and needn't (it cancels on release).
    case lazy
}

/// What the producer side was told, and when.
public struct TerminationOutcome: Sendable, Equatable {
    /// What `first(where:)` returned.
    public var value: Int?
    /// What the probe saw by the time the chain was released (above `.lazy`, so not `.lazy`'s last `next()`).
    public var events: [Event]
    /// Signals by the time `first(where:)` returned, with the chain still alive.
    public var atReturn: [String]
    /// Signals once the chain was released.
    public var chainReleased: [String]
    /// Signals once every other reference was released too.
    public var allReleased: [String]
    /// What a producer's `yield` returned once the chain was released, for the streams.
    public var yieldAfter: String?

    public init(
        value: Int?,
        events: [Event],
        atReturn: [String],
        chainReleased: [String],
        allReleased: [String],
        yieldAfter: String?
    ) {
        self.value = value
        self.events = events
        self.atReturn = atReturn
        self.chainReleased = chainReleased
        self.allReleased = allReleased
        self.yieldAfter = yieldAfter
    }
}

/// One source, who else holds it, how the consumer stops, and whether `.lazy` sits under the chain.
public struct TerminationScenario: Sendable, CustomStringConvertible {
    public var source: TerminationSource
    public var holding: Holding
    public var ending: Ending
    public var modifier: Modifier

    public static let all: [TerminationScenario] = Modifier.allCases.flatMap { modifier in
        TerminationSource.allCases.filter { modifier == .plain || $0 != .publisherValues }.flatMap { source in
            Ending.allCases.flatMap { ending in
                Holding.allCases.map {
                    TerminationScenario(source: source, holding: $0, ending: ending, modifier: modifier)
                }
            }
        }
    }

    public var description: String {
        "\(source.rawValue) \(holding.rawValue) \(ending.rawValue) \(modifier.rawValue)"
    }

    /// Whether the consumer stops at a match, rather than being cancelled.
    var findsMatch: Bool {
        ending != .cancelledWhileWaiting
    }

    /// The source's script: three items to a match, or only `nil`s; never ending on its own either way.
    var script: Script {
        Script(elements: findsMatch ? .matchAtThird : .noMatch, tail: .neverFinishes)
    }

    /// What 2026-12-17's runs found (RESULTS.md, part 2).
    public var expected: TerminationOutcome {
        let signal = switch source {
        case .custom: "iterator released"
        case .unfolding: "onCancel"
        case .stream, .throwingStream: "onTermination(cancelled)"
        case .publisherValues: "receiveCancel"
        }
        let isStream = source == .stream || source == .throwingStream
        let events: [Event] = findsMatch
            ? [.pulled(nil), .pulled(nil), .pulled(2), .released]
            : Array(repeating: .pulled(nil), count: Elements.finiteCount) + [.ended, .released]
        let told = [signal]
        let (atReturn, chainReleased, allReleased): ([String], [String], [String]) =
            if modifier == .lazy || !findsMatch || source == .custom || source == .publisherValues {
                (told, told, told)
            } else if source == .unfolding {
                ([], [], [])
            } else if holding == .chainOnly {
                ([], told, told)
            } else {
                ([], [], told)
            }
        return TerminationOutcome(
            value: findsMatch ? 2 : nil,
            events: events,
            atReturn: atReturn,
            chainReleased: chainReleased,
            allReleased: allReleased,
            yieldAfter: isStream ? (chainReleased.isEmpty ? "enqueued" : "terminated") : nil
        )
    }

    public func run() async throws -> TerminationOutcome {
        let signals = Signals()
        let script = script
        switch source {
        case .custom:
            return try await run(signals: signals, yield: nil, lazy: { $0.lazy }) {
                Scripted(script: script, suspends: false, signals: signals)
            }
        case .unfolding:
            return try await run(signals: signals, yield: nil, lazy: { $0.lazy }) {
                let counter = Counter()
                return AsyncStream(
                    unfolding: { await script.element(at: counter.next()) },
                    onCancel: { signals.record("onCancel") }
                )
            }
        case .stream:
            let continuation = Mutex<AsyncStream<Item>.Continuation?>(nil)
            return try await run(
                signals: signals,
                yield: { continuation.withLock { $0.map { describe($0.yield(Item(property: 99))) } } },
                lazy: { $0.lazy }
            ) {
                AsyncStream(Item.self) { stream in
                    stream.onTermination = { signals.record("onTermination(\($0))") }
                    for item in script.finiteItems { stream.yield(item) }
                    continuation.withLock { $0 = stream }
                }
            }
        case .throwingStream:
            let continuation = Mutex<AsyncThrowingStream<Item, any Error>.Continuation?>(nil)
            return try await run(
                signals: signals,
                yield: { continuation.withLock { $0.map { describe($0.yield(Item(property: 99))) } } },
                lazy: { $0.lazy }
            ) {
                AsyncThrowingStream(Item.self) { stream in
                    stream.onTermination = { termination in
                        switch termination {
                        case .cancelled: signals.record("onTermination(cancelled)")
                        case let .finished(error): signals.record("onTermination(finished, \(error.map { "\($0)" } ?? "nil"))")
                        @unknown default: signals.record("onTermination(unknown)")
                        }
                    }
                    for item in script.finiteItems { stream.yield(item) }
                    continuation.withLock { $0 = stream }
                }
            }
        case .publisherValues:
            precondition(modifier == .plain, "Combine's values has no .lazy")
            return try await measure(signals: signals, yield: nil) {
                SentAcross(base: script.finiteItems.publisher
                    .append(Empty(completeImmediately: false))
                    .handleEvents(receiveCancel: { signals.record("receiveCancel") })
                    .values)
            }
        }
    }

    /// Measures over `make`'s source, or over its `.lazy` form (`lazy` picks the source type's own overload).
    private func run<Source: AsyncSequence & Sendable, Lazy: AsyncSequence & Sendable>(
        signals: Signals,
        yield: (() -> String?)?,
        lazy: @escaping @Sendable (Source) -> Lazy,
        make: @escaping @Sendable () -> Source
    ) async throws -> TerminationOutcome where Source.Element == Item, Lazy.Element == Item {
        switch modifier {
        case .plain: try await measure(signals: signals, yield: yield, make: make)
        case .lazy: try await measure(signals: signals, yield: yield) { lazy(make()) }
        }
    }

    /// Runs the chain over a source from `make`, held or not, ended as the scenario says, and takes the signals at each
    /// moment.
    private func measure<Source: AsyncSequence & Sendable>(
        signals: Signals,
        yield: (() -> String?)?,
        make: @escaping @Sendable () -> Source
    ) async throws -> TerminationOutcome where Source.Element == Item {
        let trace = Trace()
        var held = holding == .heldElsewhere ? make() : nil
        let value: Int?
        let atReturn: [String]
        switch ending {
        case .firstMatch, .loopBreakOnMainActor:
            if let held {
                (value, atReturn) = try await consume(held, trace: trace, signals: signals)
            } else {
                (value, atReturn) = try await consume(make(), trace: trace, signals: signals)
            }
        case .cancelledWhileWaiting:
            let consumer = Task { [held] in
                if let held {
                    try await consume(held, trace: trace, signals: signals)
                } else {
                    try await consume(make(), trace: trace, signals: signals)
                }
            }
            await trace.waitForEvents(Elements.finiteCount)
            consumer.cancel()
            (value, atReturn) = try await consumer.value
        }
        let chainReleased = signals.all
        let events = trace.events
        let yieldAfter = yield?()
        held = nil
        return TerminationOutcome(
            value: value,
            events: events,
            atReturn: atReturn,
            chainReleased: chainReleased,
            allReleased: signals.all,
            yieldAfter: yieldAfter
        )
    }

    /// The chain under test over `source` (the source itself, or its `.lazy` form), behind a probe.
    private func consume<Source: AsyncSequence & Sendable>(
        _ source: Source,
        trace: Trace,
        signals: Signals
    ) async throws -> (Int?, [String]) where Source.Element == Item {
        try await consume(chain: Probe(base: source, trace: trace).compactMap(\.property), signals: signals)
    }

    /// The first value of `chain`, and the signals as the consumer's call returns, the chain still alive.
    private func consume<Chain: AsyncSequence & Sendable>(
        chain: Chain,
        signals: Signals
    ) async throws -> (Int?, [String]) where Chain.Element == Int {
        let result: (Int?, [String])
        if ending == .loopBreakOnMainActor {
            result = try await firstByBreaking(chain, signals: signals)
        } else {
            let value: Int? = try await chain.first(where: { _ in true })
            result = (value, signals.all)
        }
        withExtendedLifetime(chain) {}
        return result
    }
}

/// The first value of `chain` by a loop that breaks, on the main actor, and the signals once the loop is done.
@MainActor
private func firstByBreaking<Chain: AsyncSequence & Sendable>(
    _ chain: Chain,
    signals: Signals
) async throws -> (Int?, [String]) where Chain.Element == Int {
    var found: Int?
    for try await value in chain {
        found = value
        break
    }
    return (found, signals.all)
}

/// A transparent wrapper letting a non-`Sendable` source (Combine's `AsyncPublisher`) reach the consumer's task.
///
/// Safe here: one task iterates it; another only keeps a copy alive (`heldElsewhere`) and never calls it.
struct SentAcross<Base: AsyncSequence>: AsyncSequence, @unchecked Sendable {
    typealias Element = Base.Element
    typealias Failure = Base.Failure

    let base: Base

    func makeAsyncIterator() -> Base.AsyncIterator {
        base.makeAsyncIterator()
    }
}

private func describe<T>(_ result: AsyncStream<T>.Continuation.YieldResult) -> String {
    switch result {
    case .enqueued: "enqueued"
    case .dropped: "dropped"
    case .terminated: "terminated"
    @unknown default: "unknown"
    }
}

private func describe<T>(_ result: AsyncThrowingStream<T, any Error>.Continuation.YieldResult) -> String {
    switch result {
    case .enqueued: "enqueued"
    case .dropped: "dropped"
    case .terminated: "terminated"
    @unknown default: "unknown"
    }
}
