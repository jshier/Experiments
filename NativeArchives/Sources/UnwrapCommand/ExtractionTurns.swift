import NativeArchives
import Synchronization

/// Archives extracted together into one directory (`unwrap extract -d DIR A B C`): each starts once every archive
/// before it on the command line has said what it makes (its ``ExtractionFootprint``, read when it's opened), and those
/// it may meet have ended. Archives that can't meet run at once (as far as `ExpansionAdmission` lets them); those that
/// may meet run in the command line's order, so every result is the one running them in turn gives.
///
/// Each archive waits only on those before it: no cycle. One that fails before saying (it didn't open) made nothing
/// and meets nothing.
///
/// Meetings are found once per archive, as it says its footprint (``ExtractionFootprintIndex``: a cost in proportion to
/// its paths), and kept as each archive's set of earlier ones it waits for; an archive ending takes itself out of those
/// it holds back. So whether a waiter may start is two checks, however many archives there are.
final class ExtractionTurns: Sendable {
    private struct Waiter {
        let id: Int
        let index: Int
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct State {
        var declared: [Bool]
        var ended: [Bool]
        /// The first archive that hasn't said its footprint (or `declared.count`): those before it all have.
        var firstUndeclared = 0
        /// Per archive, the earlier ones it meets that haven't ended.
        var blockers: [Set<Int>]
        /// Per archive, the later ones it holds back.
        var holding: [[Int]]
        var index = ExtractionFootprintIndex()
        /// Archives that said no footprint (they meet everything).
        var unknown: [Int] = []
        var waiters: [Waiter] = []
        var nextID = 0
        /// Waits cancelled before they were queued.
        var cancelledEarly: Set<Int> = []

        init(count: Int) {
            declared = Array(repeating: false, count: count)
            ended = Array(repeating: false, count: count)
            blockers = Array(repeating: [], count: count)
            holding = Array(repeating: [], count: count)
        }

        mutating func advance() {
            while firstUndeclared < declared.count, declared[firstUndeclared] {
                firstUndeclared += 1
            }
        }

        /// `a` and `b` meet: the later waits for the earlier to end.
        mutating func relate(_ a: Int, _ b: Int) {
            guard a != b, !ended[a], !ended[b] else { return }
            let (earlier, later) = a < b ? (a, b) : (b, a)
            if blockers[later].insert(earlier).inserted { holding[earlier].append(later) }
        }
    }

    private let state: Mutex<State>

    init(count: Int) {
        state = Mutex(State(count: count))
    }

    /// An archive's place, for its body.
    struct Turn: Sendable {
        let index: Int
        let turns: ExtractionTurns

        /// Says what `archive` makes extracted with `options`, then waits until it may start. A directory that can't be
        /// read meets everything: extracting reports the damage as it would alone.
        ///
        /// - Throws: ``ArchiveError/cancelled`` when cancelled.
        func wait(for archive: Archive, options: ArchiveOptions) async throws(ArchiveError) {
            let footprint: ExtractionFootprint?
            do throws(ArchiveError) {
                footprint = try await ExtractionFootprint.of(archive, options: options)
            } catch {
                if error.isCancellation { throw error }
                footprint = nil
            }
            turns.declare(index, footprint)
            try await turns.waitForTurn(index)
        }
    }

    /// Records what archive `index` makes (only its first saying counts: a password asked for runs its body again).
    private func declare(_ index: Int, _ footprint: ExtractionFootprint?) {
        let resumed = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
            guard !state.declared[index] else { return [] }
            state.declared[index] = true
            if let footprint {
                for other in state.index.add(footprint, as: index) {
                    state.relate(index, other)
                }
                for other in state.unknown {
                    state.relate(index, other)
                }
            } else {
                // Meets every archive that has said, and (through `unknown`) every one that will.
                for other in state.declared.indices where state.declared[other] {
                    state.relate(index, other)
                }
                state.unknown.append(index)
            }
            state.advance()
            return Self.ready(&state)
        }
        for continuation in resumed {
            continuation.resume(returning: true)
        }
    }

    /// Archive `index` ended (extracted, failed, or never opened): those waiting on it may start.
    func end(_ index: Int) {
        let resumed = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
            state.ended[index] = true
            state.declared[index] = true
            for later in state.holding[index] {
                state.blockers[later].remove(index)
            }
            state.holding[index] = []
            state.advance()
            return Self.ready(&state)
        }
        for continuation in resumed {
            continuation.resume(returning: true)
        }
    }

    private func waitForTurn(_ index: Int) async throws(ArchiveError) {
        let id = state.withLock { state in
            defer { state.nextID += 1 }
            return state.nextID
        }
        let started = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let (resumed, cancelled) = state.withLock { state -> ([CheckedContinuation<Bool, Never>], Bool) in
                    if state.cancelledEarly.remove(id) != nil { return ([], true) }
                    state.waiters.append(Waiter(id: id, index: index, continuation: continuation))
                    return (Self.ready(&state), false)
                }
                if cancelled { continuation.resume(returning: false) }
                for continuation in resumed {
                    continuation.resume(returning: true)
                }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard let position = state.waiters.firstIndex(where: { $0.id == id }) else {
                    state.cancelledEarly.insert(id)
                    return nil
                }
                return state.waiters.remove(at: position)
            }
            waiter?.continuation.resume(returning: false)
        }
        guard started else { throw .cancelled }
    }

    /// The waiters that may start now, removed from the queue.
    private static func ready(_ state: inout State) -> [CheckedContinuation<Bool, Never>] {
        var resumed: [CheckedContinuation<Bool, Never>] = []
        var waiting: [Waiter] = []
        for waiter in state.waiters {
            if isReady(waiter.index, state) { resumed.append(waiter.continuation) } else { waiting.append(waiter) }
        }
        state.waiters = waiting
        return resumed
    }

    /// Every archive before `index` has said what it makes, and those it meets have ended.
    private static func isReady(_ index: Int, _ state: State) -> Bool {
        state.firstUndeclared > index && state.blockers[index].isEmpty
    }
}
