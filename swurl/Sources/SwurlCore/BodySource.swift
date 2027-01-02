internal import Bytes
internal import BytesSockets
internal import Darwin
internal import HTTPBytes
internal import Synchronization

/// A request's body that's made on the way: ``RequestBody/source(_:byteCount:)``. Bytes from tasks are an ``AsyncBody``'s.
///
/// It's one request's, with whatever that leads to: redirects, and other tries. Its functions are called by the thread that moves the transfer, one at a time.
public protocol BodySource: AnyObject, Sendable {
    /// Gives some of the body's next bytes. It must not wait: without any, it says ``BodySourceState/notYet``, and wakes the request later.
    ///
    /// - Parameter bytes: Room for them: never more than what's left of a body whose size is known. When that has all come there's no room at all, and
    ///   whether that's its end is still asked: the last bytes wait for the answer, since the server has a whole request with them.
    /// - Throws: Why there's no more. The request fails with that (``TransferError/underlying``), and the server never sees a body that looks whole.
    func read(into bytes: inout OutputRawSpan) throws(BodySourceFailure) -> BodySourceState
    /// Goes back to the start: the request is made again, or another after a redirect. Only asked when something was read.
    ///
    /// - Returns: `false` if it can't, which is the request's end.
    func rewind() -> Bool
    /// Says whom to wake after ``BodySourceState/notYet``. Called once, before anything else.
    ///
    /// - Returns: `false` when it's another request's already: options are values, and may be used twice.
    func attach(_ wake: BodyWaker) -> Bool
    /// Nobody will read any more, whatever became of the request. Called once, after everything else.
    func didEnd()
}

/// What a ``BodySource`` has after what it just gave.
public enum BodySourceState: Sendable {
    /// More, at once. (Not without having given anything.)
    case more
    /// More, but not now: ``BodyWaker/wake()`` says when. (It may be asked before that, too.)
    case notYet
    /// Nothing: that was all of the body.
    case end
}

/// Why a ``BodySource`` can't go on.
public struct BodySourceFailure: Error {
    /// The source's own reason, which the request fails with.
    public var underlying: any Error

    public init(_ underlying: any Error) { self.underlying = underlying }
}

/// Has a request ask its body's source again. It can be called on any thread, at any time, and does nothing once the request is over.
public final class BodyWaker: Sendable {
    private let wakes: BodyWakes?
    /// Whether it's on its way already. (Changed with the lock of `wakes` only.)
    fileprivate let isWoken = Atomic(false)

    init(_ wakes: BodyWakes?) { self.wakes = wakes }

    /// Nobody's: for a source without a request.
    package static var unheard: BodyWaker { BodyWaker(nil) }

    public func wake() { wakes?.add(self) }
}

/// The bodies that have more, on their way from whoever makes them to the thread that sends them. It outlives that thread's queue, which nobody touches once
/// it's closed.
final class BodyWakes: Sendable {
    private let state = Mutex<(woken: [BodyWaker], isClosed: Bool)>(([], false))
    private let waker: EventQueue.Waker

    init(waking waker: EventQueue.Waker) { self.waker = waker }

    fileprivate func add(_ body: BodyWaker) {
        state.withLock { state in
            guard !state.isClosed, !body.isWoken.exchange(true, ordering: .relaxed) else { return }
            state.woken.append(body)
            // (With the lock: the queue is there until ``close()`` has it.)
            waker.wake()
        }
    }

    /// Those that were woken since the last time.
    func take() -> [BodyWaker] {
        state.withLock { state in
            guard !state.woken.isEmpty else { return [] }
            for body in state.woken { body.isWoken.store(false, ordering: .relaxed) }
            defer { state.woken = [] }
            return state.woken
        }
    }

    /// Before the queue goes.
    func close() { state.withLock { $0 = ([], true) } }
}

/// A ``BodySource`` as one transfer uses it, over all of its requests: what it promises is checked here.
final class SuppliedBody {
    private let source: any BodySource
    private let byteCount: Int?
    /// What wakes the transfer for it, once it's the transfer's.
    private(set) var waker: BodyWaker?
    private var isEnded = false
    /// What was read since the start.
    private var readByteCount = 0
    private var hasRead = false
    /// All of it was read, and handed on.
    var isAtEnd: Bool { hasEnded && last.isEmpty }
    /// Bytes that may be the last, until it's known whether they are; and whether that's known, so that they may go.
    private var last = ByteBuffer(capacity: 0), mayGo = false
    /// It has said that there's no more.
    private var hasEnded = false
    /// A blocking client's, which waits for it and the socket at once.
    private var ownWait: Wait?

    /// A queue only this body wakes.
    private final class Wait {
        var queue: EventQueue
        let wakes: BodyWakes

        init?() {
            guard let queue = EventQueue(eventCapacity: 1) else { return nil }
            wakes = BodyWakes(waking: queue.waker)
            self.queue = queue
        }

        deinit { wakes.close() }
    }

    init(_ source: any BodySource, byteCount: Int?) {
        self.source = source
        self.byteCount = byteCount
    }

    deinit { end() }

    // MARK: Whose it is

    /// Tells the source of a request that ended before anything was made of it.
    static func end(of request: borrowing RequestOptions) {
        if case let .source(source, byteCount) = request.body { SuppliedBody(source, byteCount: byteCount).end() }
    }

    /// Before the transfer's first request.
    ///
    /// - Parameter wakes: Whom it wakes; `nil` for whoever waits for ``descriptor``.
    func attach(to wakes: BodyWakes?) throws(TransferError) {
        guard waker == nil else { return }
        if wakes == nil {
            ownWait = Wait()
            if ownWait == nil { throw .unwatchable(errno) }
        }
        let waker = BodyWaker(wakes ?? ownWait!.wakes)
        guard source.attach(waker) else {
            // (It isn't told of the end of a request that never had it.)
            isEnded = true
            throw TransferError(.sendError, "The request's body is another request's")
        }
        self.waker = waker
    }

    /// Lets go of the source: nothing is read any more.
    func end() {
        guard !isEnded else { return }
        isEnded = true
        // (One that no request came to be made for is told so, too, unless it's another's.)
        guard waker != nil || source.attach(.unheard) else { return }
        source.didEnd()
    }

    /// After what was sent of it: lets go of the source, too, if the answer is one that asks for nothing again. (Whoever writes the body hears so before the
    /// answer has been read.)
    ///
    /// - Parameter authenticates: Whether the request was made in somebody's name, who may have to be asked for once more.
    func didStop(answeredWith status: Int, _ options: borrowing TransferOptions, authenticates: Bool) {
        guard status >= 200 else { return }
        let mayBeAskedFor = switch status {
        case 300..<400: options.redirects.follows
        case 401, 407: authenticates
        default: status == 417 || status == 425
        }
        if !mayBeAskedFor { end() }
    }

    /// Has it start over, if anything was read.
    ///
    /// - Returns: Whether it's all there again.
    func rewind() -> Bool {
        guard !isEnded else { return false }
        guard hasRead else { return true }
        guard source.rewind() else { return false }
        (readByteCount, hasRead, hasEnded, mayGo) = (0, false, false, false)
        last.removeAll()
        return true
    }

    // MARK: Reading

    /// Readable once it was woken, for a client that waits for it alone; -1 for another.
    var descriptor: Int32 { ownWait?.queue.pollDescriptor ?? -1 }

    /// Gives the body's next bytes to `room`, which isn't empty.
    ///
    /// Of a size that's known, the last are held back until the source has said that they are: once they're out, the server has a whole request.
    func read(into room: inout OutputRawSpan) throws(SocketFailure) -> Upload.Taken {
        guard !isAtEnd else { return .end }
        guard !mayGo else { return handOver(to: &room) }
        guard !isEnded else { throw .transfer(TransferError(.readError, "The request's body is over")) }
        // (Before it's asked: what wakes from now on is news.)
        if let ownWait {
            _ = ownWait.queue.wait(until: Deadline(time: 0))
            _ = ownWait.wakes.take()
        }
        guard let byteCount else {
            let before = room.byteCount, state = try ask(&room), count = room.byteCount &- before
            readByteCount &+= count
            if case .end = state { hasEnded = true }
            if count > 0 { return .bytes }
            switch state {
            case .more: throw .transfer(Self.stuck)
            case .notYet: return .waits
            case .end: return .end
            }
        }
        let left = byteCount &- readByteCount
        if left > room.freeCapacity {
            let before = room.byteCount, state = try ask(&room), count = room.byteCount &- before
            readByteCount &+= count
            if case .end = state { throw .transfer(tooFew) }
            if count > 0 { return .bytes }
            if case .more = state { throw .transfer(Self.stuck) }
            return .waits
        }
        // What's left would fit: these may be the last.
        if left > 0 {
            last.reserveCapacity(left)
            var state = BodySourceState.more
            let count = try last.withFreeCapacity(byteCount: left) { free, written throws(SocketFailure) -> Int in
                try free.withOutputRawSpan { output throws(SocketFailure) in
                    state = try ask(&output)
                    written = output.byteCount
                    return output.byteCount
                }
            }
            readByteCount &+= count
            if count < left {
                if case .end = state { throw .transfer(tooFew) }
                if count > 0 { return handOver(to: &room) }
                if case .more = state { throw .transfer(Self.stuck) }
                return .waits
            }
            if case .end = state { return finish(into: &room) }
            if case .notYet = state { return .waits }
        }
        var none = OutputRawSpan()
        switch try ask(&none) {
        case .end: return finish(into: &room)
        case .notYet: return .waits
        case .more: throw .transfer(TransferError(.sendError, "The request's body has more than the \(byteCount) bytes it was to have"))
        }
    }

    private func ask(_ room: inout OutputRawSpan) throws(SocketFailure) -> BodySourceState {
        let before = room.byteCount
        do throws(BodySourceFailure) {
            let state = try source.read(into: &room)
            // (One that gave nothing yet needn't start over.)
            if room.byteCount > before { hasRead = true } else if case .end = state { hasRead = true }
            return state
        } catch {
            hasRead = true
            var failure = TransferError.unreadable()
            failure.underlying = error.underlying
            throw .transfer(failure)
        }
    }

    private func finish(into room: inout OutputRawSpan) -> Upload.Taken {
        hasEnded = true
        return last.isEmpty ? .end : handOver(to: &room)
    }

    private func handOver(to room: inout OutputRawSpan) -> Upload.Taken {
        let count = min(room.freeCapacity, last.unreadByteCount)
        room.append(copying: last.unread.extracting(first: count))
        last.consume(count)
        mayGo = !last.isEmpty
        return .bytes
    }

    private var tooFew: TransferError {
        TransferError(.sendError, "The request's body ended after \(readByteCount) of \(byteCount ?? 0) bytes")
    }

    private static var stuck: TransferError { TransferError(.sendError, "The request's body has more, and gave nothing") }
}
