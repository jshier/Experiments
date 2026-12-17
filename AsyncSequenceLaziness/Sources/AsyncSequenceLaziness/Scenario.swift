import Combine
import Foundation

/// What `compactMap(\.property).first(where: { _ in true })` returned, and what the probe under it saw by then.
public struct Outcome: Sendable, Equatable, CustomStringConvertible {
    public var value: Int?
    public var events: [Event]

    public init(value: Int?, events: [Event]) {
        self.value = value
        self.events = events
    }

    /// Items and ends the chain asked the source for.
    public var pulls: Int {
        events.count { $0 != .released }
    }

    public var description: String {
        "\(value.map(String.init) ?? "nil") after \(events.map(\.description).joined(separator: " "))"
    }
}

/// One source, its items, and its tail.
public struct Scenario: Sendable, CustomStringConvertible {
    public var source: Source
    public var elements: Elements
    public var tail: Tail

    /// Every source with every tail it can have for `matchAtThird`, and ending for `noMatch` (without a match, a source
    /// that doesn't end keeps the consumer waiting: another experiment).
    public static let all: [Scenario] = Source.allCases.flatMap { source in
        source.tails.map { Scenario(source: source, elements: .matchAtThird, tail: $0) }
            + [Scenario(source: source, elements: .noMatch, tail: .finishes)]
    }

    public var description: String {
        "\(source.rawValue) \(elements.rawValue) \(tail.rawValue)"
    }

    /// What every source should give: the first match after pulling exactly up to it, the iterator released by the
    /// time the call returns; without a match, `nil` after the source's end.
    public var expected: Outcome {
        switch elements {
        case .matchAtThird:
            Outcome(value: 2, events: [.pulled(nil), .pulled(nil), .pulled(2), .released])
        case .noMatch:
            Outcome(
                value: nil,
                events: Array(repeating: .pulled(nil), count: Elements.finiteCount) + [.ended, .released]
            )
        }
    }

    /// Builds the source, runs the chain over it, and stops whatever the source left running.
    public func run() async throws -> Outcome {
        let script = Script(elements: elements, tail: tail)
        switch source {
        case .custom:
            return try await measure(Scripted(script: script, suspends: false))
        case .customSuspending:
            return try await measure(Scripted(script: script, suspends: true))
        case .stdlibMap:
            return try await measure(Scripted(script: script, suspends: false).map(\.self))
        case .unfolding:
            let counter = Counter()
            return try await measure(AsyncStream(unfolding: { await script.element(at: counter.next()) }))
        case .streamPrebuffered:
            let (stream, continuation) = AsyncStream.makeStream(of: Item.self)
            for item in script.finiteItems { continuation.yield(item) }
            if tail == .finishes { continuation.finish() }
            defer { continuation.finish() }
            return try await measure(stream)
        case .streamProducer:
            let (stream, continuation) = AsyncStream.makeStream(of: Item.self)
            let producer = Task {
                await script.produce(
                    yield: { if case .enqueued = continuation.yield($0) { true } else { false } },
                    finish: { continuation.finish() }
                )
            }
            return try await measure(stream, stopping: producer)
        case .throwingStreamProducer:
            let (stream, continuation) = AsyncThrowingStream.makeStream(of: Item.self)
            let producer = Task {
                await script.produce(
                    yield: { if case .enqueued = continuation.yield($0) { true } else { false } },
                    finish: { continuation.finish() }
                )
            }
            return try await measure(stream, stopping: producer)
        case .publisherValues:
            switch tail {
            case .finishes:
                return try await measure(script.finiteItems.publisher.values)
            case .neverFinishes:
                return try await measure(script.finiteItems.publisher.append(Empty(completeImmediately: false)).values)
            case .endless:
                return try await measure((0...).lazy.map { [elements] in elements.item(at: $0) }.publisher.values)
            }
        case .pipeLines:
            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: Data(script.pipeText.utf8))
            if tail == .finishes { try pipe.fileHandleForWriting.close() }
            defer {
                try? pipe.fileHandleForWriting.close()
                try? pipe.fileHandleForReading.close()
            }
            return try await measure(pipe.fileHandleForReading.bytes.lines.map { Item(property: Int($0)) })
        }
    }
}

/// The chain under test, over `base` behind a probe.
func measure<Base: AsyncSequence>(_ base: sending Base) async throws -> Outcome where Base.Element == Item {
    let trace = Trace()
    let value: Int? = try await Probe(base: base, trace: trace).compactMap(\.property).first(where: { _ in true })
    return Outcome(value: value, events: trace.events)
}

/// The chain under test over a stream fed by `producer`, which is cancelled and awaited afterwards.
func measure<Base: AsyncSequence>(
    _ base: sending Base,
    stopping producer: Task<Void, Never>
) async throws -> Outcome where Base.Element == Item {
    do {
        let outcome = try await measure(base)
        producer.cancel()
        await producer.value
        return outcome
    } catch {
        producer.cancel()
        await producer.value
        throw error
    }
}
