internal import Bytes
internal import BytesSockets
internal import BytesSocketsAsync
internal import BytesWaiting
internal import HTTPBytes
internal import Synchronization

/// What the tasks of an ``AsyncClient`` leave for its thread, in the order they leave it.
///
/// The thread is woken by the first of several, while the lock is held: that's what has its queue still be there. Tasks that run on it (``AsyncClient/executor``) leave theirs without.
final class AsyncClientMailbox: TaskExecutor, Sendable {
    enum Command {
        case start(AsyncRequest)
        /// Its reader has taken what there was, and it was held back.
        case goOn(AsyncRequest)
        /// Its task was cancelled. (It may come before what starts it.)
        case cancel(AsyncRequest)
        /// One like it will come: a connection for that is made.
        case prepare(AsyncRequest)
        /// Something to do on the client's thread with what it makes its requests with; `nil` if it's over.
        case visit(@Sendable (Client?) -> Void)
        /// The client is gone.
        case stop

        /// It won't be done. (Without the lock.)
        func refuse(_ failure: TransferError) {
            switch self {
            case let .start(request): if let task = request.refuse(failure) { task.resume() }
            case let .visit(body): body(nil)
            case .goOn, .cancel, .prepare, .stop: break
            }
        }
    }

    private struct State {
        var commands: [Command] = []
        /// The thread's; `nil` until there is one.
        var waker: EventQueue.Waker?
        /// Why nothing is taken any more.
        var failure: TransferError?
    }

    private let state = Mutex(State())

    /// What tasks do on the client's thread.
    private let jobs = LoopJobs()

    func enqueue(_ job: consuming ExecutorJob) { jobs.leave(UnownedJob(job)) }

    /// Has the tasks on the client's thread go on, those that were woken among them. For that thread, before it waits.
    ///
    /// - Returns: Whether there's something to take, or more for them to do.
    func runJobs() -> Bool {
        // Unsafe: a reference that isn't counted. Safe: the client's thread, which calls this, keeps the mailbox.
        let hasJobs = unsafe jobs.run(on: asUnownedTaskExecutor())
        return state.withLock { hasJobs || !$0.commands.isEmpty }
    }

    /// Leaves a command, or, once nothing is taken any more, has whoever waits for it hear so.
    func leave(_ command: Command) {
        let failure = state.withLock { state in
            if state.failure == nil {
                state.commands.append(command)
                if state.commands.count == 1, !jobs.isOnThread { state.waker?.wake() }
            }
            return state.failure
        }
        if let failure { command.refuse(failure) }
    }

    /// The thread is there.
    func open(waking waker: EventQueue.Waker) {
        state.withLock { state in
            state.waker = waker
            if !state.commands.isEmpty { waker.wake() }
        }
        jobs.open(waking: waker.wake)
    }

    /// Exchanges what has been left for `taken`, which is empty: its memory is used next.
    func take(_ taken: inout [Command]) {
        state.withLock { swap(&$0.commands, &taken) }
    }

    /// Takes nothing any more, and has everything that's left fail. Before the thread's queue goes.
    func close(_ failure: TransferError) {
        var left: [Command] = []
        state.withLock { state in
            state.failure = failure
            state.waker = nil
            swap(&state.commands, &left)
        }
        for command in left { command.refuse(failure) }
        jobs.close()
    }
}

/// A task that waits, to be resumed once.
typealias WaitingTask = Continuation<Void, Never>

/// A request to an ``AsyncClient``: what its task and the client's thread share, and where the response goes.
final class AsyncRequest: @unchecked Sendable {
    let url: HTTPURL, options: TransferOptions
    /// When it was made, from which on its time counts: it may have to wait for its turn.
    let created = now()
    var deadline: Deadline { .limit(options.connection.transferTimeout, from: created) }
    /// Whether its body comes as it's read (ResponseBody.swift), not in one piece.
    private let isStreamed: Bool

    /// What both use.
    private struct Shared: ~Copyable {
        var task: WaitingTask?
        var isOver = false, failure: TransferError?
        /// The response, once it's whole; a streamed one's head, once it's there.
        var response: Response?
        /// Of a streamed one, once it's over.
        var finalMetrics: TransferMetrics?
        /// Of a streamed body, what nobody has read, as it was sent.
        var bytes = ByteBuffer(capacity: 0)
        /// Whether there was enough of that to have its server wait.
        var isHeldBack = false
        var isBeingRead = false, hasBeenCancelled = false
        /// Nobody will read the rest: ``ResponseBody/cancel()``.
        var isDropped = false
        /// Its reader was told that there's nothing more.
        var isAtEnd = false
    }

    private let shared = Mutex(Shared())

    // (`@unchecked`: these are only used by the client's thread.)
    /// While it's under way, or next, and who makes it.
    var transfer: ParallelTransfer?
    var loop: AsyncClientLoop?
    /// Whether it's one of the loop's that are held back.
    var isPaused = false
    private var gatherer = ResponseGatherer()
    /// Whether a streamed one's head is there, which its task isn't given yet.
    private var hasNewHead = false
    let progress: TransferProgress?

    init(_ url: HTTPURL, _ options: TransferOptions, isStreamed: Bool = false, progress: TransferProgress? = nil) {
        self.url = url
        self.options = options
        self.isStreamed = isStreamed
        self.progress = progress
    }

    // MARK: The task's

    private enum Awaited { case response, bytes }

    /// Has the client's thread make the request, and waits for its end, or a streamed one's head. (When the task is cancelled that's soon, but not before the thread has
    /// seen to it.)
    func response(by mailbox: AsyncClientMailbox) async throws(TransferError) -> Response {
        // (Cancelled before it began.)
        guard !Task.isCancelled else {
            SuppliedBody.end(of: options.request)
            throw TransferError.cancelled.sent(false)
        }
        await wait(for: .response, mailbox, starts: true)
        let (response, failure) = shared.withLock { ($0.response, $0.failure) }
        guard let response else { throw failure ?? .emptyReply }
        return response
    }

    /// Cancelled, it still waits: for the client's thread to end the request.
    private func wait(for awaited: Awaited, _ mailbox: AsyncClientMailbox, starts: Bool = false) async {
        await withTaskCancellationHandler {
            if starts { mailbox.leave(.start(self)) }
            await BytesWaiting.wait(in: shared) { state, task -> Void? in
                if state.isOver || (awaited == .bytes ? !state.bytes.isEmpty : state.response != nil) { return () }
                state.task = task.take()
                return nil
            }
        } onCancel: { abandon(mailbox) }
    }

    /// Nobody wants it any more.
    func abandon(_ mailbox: AsyncClientMailbox) {
        let isOver = shared.withLock { state in
            state.hasBeenCancelled = true
            return state.isOver
        }
        if !isOver { mailbox.leave(.cancel(self)) }
    }

    // MARK: The reader's

    func beginReading() throws(TransferError) {
        let (isOnly, isDropped) = shared.withLock { state in
            defer { if !state.isDropped { state.isBeingRead = true } }
            return (!state.isBeingRead, state.isDropped)
        }
        if isDropped { throw .cancelled }
        guard isOnly else { throw TransferError(.badArgument, "A response's body has one reader at a time, and another task is reading it") }
    }

    /// Nobody wants the rest, and the request ends. Who's reading now hears so, and who'd read later; of a body that was read to its end there's nothing to drop.
    func drop(_ mailbox: AsyncClientMailbox) {
        let isOver = shared.withLock { state in
            if state.isAtEnd { return true }
            (state.isDropped, state.hasBeenCancelled) = (true, true)
            state.bytes = ByteBuffer(capacity: 0)
            return state.isOver
        }
        if !isOver { mailbox.leave(.cancel(self)) }
    }

    func endReading() { shared.withLock { $0.isBeingRead = false } }
    /// The reader has all of it, and was told so: nothing's left that could be dropped.
    func didReachEnd() { shared.withLock { $0.isAtEnd = true } }

    /// Exchanges what has come of the body, once there's something, for `buffer`, which is empty.
    ///
    /// - Returns: `false` once there's nothing more.
    func takeBytes(_ buffer: inout ByteBuffer, _ mailbox: AsyncClientMailbox) async throws(TransferError) -> Bool {
        while true {
            let (wasHeldBack, isOver, failure) = shared.withLock { state -> (Bool, Bool, TransferError?) in
                if state.isDropped { return (false, true, .cancelled) }
                if !state.bytes.isEmpty { swap(&state.bytes, &buffer) }
                defer { state.isHeldBack = false }
                return (state.isHeldBack, state.isOver, state.failure)
            }
            if wasHeldBack, !isOver { mailbox.leave(.goOn(self)) }
            if !buffer.isEmpty { return true }
            if let failure { throw failure }
            if isOver { return false }
            await wait(for: .bytes, mailbox)
        }
    }

    /// Whether all of it was taken, and nothing went wrong.
    var isTaken: Bool { shared.withLock { $0.isOver && $0.bytes.isEmpty && $0.failure == nil && !$0.isDropped } }

    /// The codings its body has, if they're the reader's to undo: the client's thread leaves them.
    var contentEncoding: [UInt8] {
        guard options.keepsContentCoding, let fields = shared.withLock({ $0.response?.fields }) else { return [] }
        var list: [UInt8] = [], index = fields.firstIndex(of: .contentEncoding)
        while let next = index {
            let value = fields.field(at: next).value
            if !value.equalsIgnoringASCIICase("none") {
                if !list.isEmpty { list.append(UInt8(ascii: ",")) }
                list.append(copying: value)
            }
            index = fields.firstIndex(of: .contentEncoding, from: next + 1)
        }
        return list
    }

    // MARK: The client's thread's

    /// Whether nobody wants it any more, or it's over before its turn.
    var isGivenUp: Bool { shared.withLock { $0.hasBeenCancelled || $0.isOver } }

    /// A streamed one's, once it's over.
    var metrics: TransferMetrics? { shared.withLock { $0.finalMetrics } }

    /// Gives the task a streamed one's head. Not when that comes: what its transfer notes is being written then.
    func giveHead() {
        guard hasNewHead, let transfer else { return }
        hasNewHead = false
        guard let response = gatherer.takeResponse(from: transfer.course.current, transfer.info, isOver: false) else { return }
        give { $0.response = response }
    }

    /// Whatever became of it is known.
    ///
    /// - Returns: The task to be woken, by now or a little later.
    func end(_ failure: TransferError?, _ response: Response? = nil) -> WaitingTask? {
        shared.withLock { state in
            // (Cancelled when it was over, it stays what it was.)
            guard !state.isOver else { return nil }
            (state.isOver, state.failure) = (true, failure)
            if let response { state.response = response }
            return state.task.take()
        }
    }

    /// No transfer will be made of it: whoever makes its body hears so here.
    func refuse(_ failure: TransferError?) -> WaitingTask? {
        if !shared.withLock({ $0.isOver }) { SuppliedBody.end(of: options.request) }
        return end(failure?.sent(false))
    }

    /// Its transfer is over, or won't be made.
    func didEnd(_ failure: TransferError?) -> WaitingTask? {
        guard let transfer else { return refuse(failure) }
        var failure = failure?.sent(transfer.info.mayHaveArrived)
        // (Who writes its body is often cancelled along with who waits for the answer, and heard first: it's one and the same end.)
        if let cause = failure?.underlying, cause is CancellationError, failure!.code != .cancelled {
            failure!.code = .cancelled
            failure!.message = TransferError.cancelled.message
        }
        giveHead()
        progress?.update(transfer.info)
        var response: Response?
        if isStreamed {
            let metrics = TransferMetrics(transfer.info, isOver: true)
            shared.withLock { $0.finalMetrics = metrics }
        } else if failure == nil {
            response = gatherer.takeResponse(from: transfer.course.current, transfer.info)
        }
        (self.transfer, loop) = (nil, nil)
        return end(failure, response)
    }

    /// A streamed one's head is there, or more of its body.
    private func give(_ change: (inout Shared) -> Void) {
        let task = shared.withLock { state in
            change(&state)
            return state.task.take()
        }
        if let task = consume task { loop!.wake(task) }
    }
}

extension AsyncRequest: ResponseHandler {
    func receiveField(_ field: HTTPFieldView) { gatherer.receiveField(field) }

    func receiveHead(_ head: ResponseHead, bytes: RawSpan) throws(TransferError) -> BodyDisposition {
        guard isStreamed else { return try gatherer.receiveHead(head, bytes: bytes) }
        // (No room is made for its body.)
        var expected = head
        expected.contentLength = nil
        let disposition = try gatherer.receiveHead(expected, bytes: bytes)
        guard gatherer.hasHead else { return disposition }
        try loop!.checkPausedCount()
        hasNewHead = true
        loop!.willGiveHead(self)
        return disposition
    }

    func receiveBody(_ bytes: RawSpan) throws(TransferError) {
        guard isStreamed else { return try gatherer.receiveBody(bytes) }
        var isEnough = false
        give { state in
            if state.bytes.availableCapacity < bytes.byteCount {
                state.bytes.reserveCapacity(max(state.bytes.unreadByteCount + bytes.byteCount, 2 * state.bytes.capacity))
            }
            state.bytes.append(copying: bytes)
            isEnough = state.bytes.unreadByteCount >= loop!.enoughByteCount
            if isEnough { state.isHeldBack = true }
        }
        if isEnough { loop!.pause(self) }
    }
}

extension AsyncRequest: TransferObserver {
    func willSend(_ head: RawSpan) { gatherer.willSend(head) }
}

extension AsyncRequest: ParallelHandler {}
