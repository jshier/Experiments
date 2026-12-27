internal import Bytes
import Synchronization

/// What parts of a work that run at once print, as if they ran in turn: the first unfinished part writes directly, and
/// what those behind it print, on both outputs, is kept in the order it came until every part before it has ended.
///
/// A part is a ``Place``, set as ``Console/place`` for its task and that task's children: everything they print through
/// ``Console`` goes there. Nothing is written under the lock: what was kept is written by whoever ended the part before,
/// and until that's done nobody writes directly.
package final class OrderedOutput: Sendable {
    /// Writes to one of the two outputs.
    package typealias Write = @Sendable (_ bytes: RawSpan, _ toError: Bool) -> Void

    /// A part's place.
    package struct Place: Sendable {
        let index: Int
        let output: OrderedOutput

        /// Writes `bytes`, now or in the part's turn.
        package func write(_ bytes: RawSpan, toError: Bool) {
            let isDirect = output.state.withLock { state in
                if state.writer == index { return true }
                state.parts[index].kept.append(Kept(bytes: [UInt8](copying: bytes), toError: toError))
                return false
            }
            if isDirect { output.write(bytes, toError) }
        }

        /// Waits until every part before this one has ended and what they printed is written. Not cancellable: the parts
        /// before it end when they're cancelled.
        package func waitForTurn() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let isDirect = output.state.withLock { state in
                    if state.writer == index { return true }
                    state.parts[index].waiter = continuation
                    return false
                }
                if isDirect { continuation.resume() }
            }
        }

        /// Forgets what the part printed and isn't written yet (it was interrupted: it found nothing).
        package func discard() {
            output.state.withLock { $0.parts[index].kept = [] }
        }

        /// The part ended, however: those behind it are written, up to the first unfinished one. Once, after its last write.
        package func end() {
            output.end(index)
        }
    }

    private struct Kept {
        let bytes: [UInt8]
        let toError: Bool
    }

    private struct Part {
        var kept: [Kept] = []
        var hasEnded = false
        /// The part's task in ``Place/waitForTurn()``.
        var waiter: CheckedContinuation<Void, Never>?
    }

    private struct State {
        var parts: [Part]
        /// The part that writes directly; `nil` while what the next ones kept is being written, and after the last.
        var writer: Int? = 0
    }

    private let state: Mutex<State>
    private let write: Write

    /// - Parameters:
    ///   - count: How many parts there are.
    ///   - write: Where they write (the process's outputs, but in tests).
    package init(count: Int, write: @escaping Write = { Console.write($0, toError: $1) }) {
        state = Mutex(State(parts: Array(repeating: Part(), count: count)))
        self.write = write
    }

    /// Part `index`'s place, from 0.
    package func place(_ index: Int) -> Place { Place(index: index, output: self) }

    private func end(_ index: Int) {
        let hadTurn = state.withLock { state in
            state.parts[index].hasEnded = true
            guard state.writer == index else { return false }
            state.writer = nil
            return true
        }
        guard hadTurn else { return }
        var next = index + 1
        while true {
            // What part `next` kept so far; empty when it now writes directly, `nil` when it has ended with nothing left.
            let (kept, waiter) = state.withLock { state -> ([Kept]?, CheckedContinuation<Void, Never>?) in
                guard next < state.parts.count else { return ([], nil) }
                let kept = state.parts[next].kept
                state.parts[next].kept = []
                if !kept.isEmpty { return (kept, nil) }
                if state.parts[next].hasEnded { return (nil, nil) }
                state.writer = next
                defer { state.parts[next].waiter = nil }
                return ([], state.parts[next].waiter)
            }
            waiter?.resume()
            guard let kept else {
                next += 1
                continue
            }
            if kept.isEmpty { return }
            for item in kept {
                write(item.bytes.span.bytes, item.toError)
            }
        }
    }
}
