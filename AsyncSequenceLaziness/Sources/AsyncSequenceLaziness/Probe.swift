import Synchronization

/// What the probe saw, in order.
public enum Event: Sendable, Equatable, CustomStringConvertible {
    /// The source gave an item with this `property`.
    case pulled(Int?)
    /// The source ended (its `next()` returned `nil`).
    case ended
    /// The probe's iterator, and so the source's, was released.
    case released

    public var description: String {
        switch self {
        case let .pulled(property): property.map(String.init) ?? "nil"
        case .ended: "end"
        case .released: "released"
        }
    }
}

/// The events of one run, recorded from whichever thread the consumer's task runs on.
public final class Trace: Sendable {
    private struct State {
        var events: [Event] = []
        var waiters: [(id: Int, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var nextWaiter = 0
    }

    private let state = Mutex(State())

    public init() {}

    func record(_ event: Event) {
        let ready = state.withLock { state in
            state.events.append(event)
            let count = state.events.count
            let ready = state.waiters.filter { $0.count <= count }
            state.waiters.removeAll { $0.count <= count }
            return ready.map(\.continuation)
        }
        for continuation in ready { continuation.resume() }
    }

    public var events: [Event] {
        state.withLock(\.events)
    }

    /// Returns once `count` events were recorded, or when the waiting task is cancelled.
    func waitForEvents(_ count: Int) async {
        let id = state.withLock { state in
            defer { state.nextWaiter += 1 }
            return state.nextWaiter
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waits = state.withLock { state in
                    guard state.events.count < count, !Task.isCancelled else { return false }
                    state.waiters.append((id, count, continuation))
                    return true
                }
                if !waits { continuation.resume() }
            }
        } onCancel: {
            let waiting = state.withLock { state in
                let waiting = state.waiters.first { $0.id == id }?.continuation
                state.waiters.removeAll { $0.id == id }
                return waiting
            }
            waiting?.resume()
        }
    }
}

/// Records `.released` when the iterator holding it goes away.
final class ReleaseToken: Sendable {
    let trace: Trace

    init(_ trace: Trace) {
        self.trace = trace
    }

    deinit {
        trace.record(.released)
    }
}

extension Probe: Sendable where Base: Sendable {}

/// A transparent wrapper between a source and the chain under test: it passes every call and result through, recording
/// what the source gave and when its iterator was released.
struct Probe<Base: AsyncSequence>: AsyncSequence where Base.Element == Item {
    typealias Element = Item
    typealias Failure = Base.Failure

    let base: Base
    let trace: Trace

    func makeAsyncIterator() -> Iterator {
        Iterator(base: base.makeAsyncIterator(), token: ReleaseToken(trace))
    }

    struct Iterator: AsyncIteratorProtocol {
        var base: Base.AsyncIterator
        let token: ReleaseToken

        mutating func next(isolation actor: isolated any Actor?) async throws(Failure) -> Item? {
            let item = try await base.next(isolation: actor)
            token.trace.record(item.map { .pulled($0.property) } ?? .ended)
            return item
        }

        mutating func next() async throws(Failure) -> Item? {
            try await next(isolation: #isolation)
        }
    }
}
