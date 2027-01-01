internal import Bytes
internal import BytesSockets
internal import HTTPBytes

/// What the tasks of an ``AsyncClient`` leave for its thread, in the order they leave it.
///
/// The thread is woken by the first of several, while the lock is held: that's what has its queue still be there. Tasks that run on it (``AsyncClient/executor``) leave theirs without.
final class AsyncClientMailbox: TaskExecutor, @unchecked Sendable {
    enum Command {
        case start(AsyncRequest)
        /// Its reader has taken what there was, and it was held back.
        case goOn(AsyncRequest)
        /// Its task was cancelled. (It may come before what starts it.)
        case cancel(AsyncRequest)
        /// One like it will come: a connection for that is made.
        case prepare(AsyncRequest)
        /// The client is gone.
        case stop
    }

    // (`@unchecked`: what changes is only used with the lock.)
    private let lock = ThreadLock()
    private var commands: [Command] = []
    /// The thread's; `nil` until there is one.
    private var waker: EventQueue.Waker?
    /// Why nothing is taken any more.
    private var failure: TransferError?

    /// What tasks do on the client's thread.
    private let jobs = LoopJobs()

    func enqueue(_ job: consuming ExecutorJob) { jobs.leave(UnownedJob(job)) }

    /// Has the tasks on the client's thread go on, those that were woken among them. For that thread, before it waits.
    ///
    /// - Returns: Whether there's something to take, or more for them to do.
    func runJobs() -> Bool {
        // Unsafe: a reference that isn't counted. Safe: the client's thread, which calls this, keeps the mailbox.
        let hasJobs = unsafe jobs.run(on: asUnownedTaskExecutor())
        lock.lock()
        defer { lock.unlock() }
        return hasJobs || !commands.isEmpty
    }

    /// Leaves a command, or, once nothing is taken any more, has a request that was to start fail.
    func leave(_ command: Command) {
        lock.lock()
        let failure = failure
        if failure == nil {
            commands.append(command)
            if commands.count == 1, !jobs.isOnThread { waker?.wake() }
        }
        lock.unlock()
        guard let failure, case let .start(request) = command else { return }
        request.refuse(failure)?.wake()
    }

    /// The thread is there.
    func open(waking waker: EventQueue.Waker) {
        lock.lock()
        self.waker = waker
        if !commands.isEmpty { waker.wake() }
        lock.unlock()
        jobs.open(waking: waker.wake)
    }

    /// Exchanges what has been left for `taken`, which is empty: its memory is used next.
    func take(_ taken: inout [Command]) {
        lock.lock()
        swap(&commands, &taken)
        lock.unlock()
    }

    /// Takes nothing any more, and has everything that's left fail. Before the thread's queue goes.
    func close(_ failure: TransferError) {
        var left: [Command] = []
        lock.lock()
        self.failure = failure
        waker = nil
        swap(&commands, &left)
        lock.unlock()
        for case let .start(request) in left { request.refuse(failure)?.wake() }
        jobs.close()
    }
}

/// A task that waits.
@safe struct WaitingTask: Sendable {
    // Unsafe: it must be resumed, and only once. Safe: it's in one place at a time, and whoever takes it from there wakes it.
    private let continuation: UnsafeContinuation<Void, Never>

    init(_ continuation: UnsafeContinuation<Void, Never>) { unsafe self.continuation = continuation }
    func wake() { unsafe continuation.resume() }
}

/// A request to an ``AsyncClient``: what its task and the client's thread share, and where the response goes.
final class AsyncRequest: @unchecked Sendable {
    let url: HTTPURL, options: TransferOptions
    /// Whether its body comes as it's read (ResponseBody.swift), not in one piece.
    private let isStreamed: Bool

    // (`@unchecked`: these are only used with the lock…)
    private let lock = ThreadLock()
    private var task: WaitingTask?
    private var isOver = false, failure: TransferError?
    /// The response, once it's whole; a streamed one's head, once it's there.
    private var response: Response?
    /// Of a streamed one, once it's over.
    private var finalMetrics: TransferMetrics?
    /// Of a streamed body, what nobody has read, as it was sent.
    private var bytes = ByteBuffer(capacity: 0)
    /// Whether there was enough of that to have its server wait.
    private var isHeldBack = false
    private var isBeingRead = false, hasBeenCancelled = false

    // (… and these only by the client's thread.)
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

    private func withLock<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: The task's

    private enum Awaited { case response, bytes }

    /// Has the client's thread make the request, and waits for its end, or a streamed one's head. (When the task is cancelled that's soon, but not before the thread has
    /// seen to it.)
    func response(by mailbox: AsyncClientMailbox) async throws(TransferError) -> Response {
        // (Cancelled before it began.)
        guard !Task.isCancelled else {
            SuppliedBody.end(of: options.request)
            throw .cancelled
        }
        await wait(for: .response, mailbox, starts: true)
        let (response, failure) = withLock { (response, failure) }
        guard let response else { throw failure ?? .emptyReply }
        return response
    }

    /// Cancelled, it still waits: for the client's thread to end the request.
    private func wait(for awaited: Awaited, _ mailbox: AsyncClientMailbox, starts: Bool = false) async {
        await withTaskCancellationHandler {
            if starts { mailbox.leave(.start(self)) }
            // Unsafe: it must be resumed, once. Safe: it's kept in one place, and taken from there to be woken, or it's woken here.
            await unsafe withUnsafeContinuation { continuation in
                let task = unsafe WaitingTask(continuation)
                let isThere = withLock {
                    let isThere = isOver || (awaited == .bytes ? !bytes.isEmpty : response != nil)
                    if !isThere { self.task = task }
                    return isThere
                }
                if isThere { task.wake() }
            }
        } onCancel: { abandon(mailbox) }
    }

    /// Nobody wants it any more.
    func abandon(_ mailbox: AsyncClientMailbox) {
        let isOver = withLock {
            hasBeenCancelled = true
            return isOver
        }
        if !isOver { mailbox.leave(.cancel(self)) }
    }

    // MARK: The reader's

    func beginReading() {
        withLock {
            precondition(!isBeingRead, "A response's body has one reader at a time")
            isBeingRead = true
        }
    }

    func endReading() { withLock { isBeingRead = false } }

    /// Exchanges what has come of the body, once there's something, for `buffer`, which is empty.
    ///
    /// - Returns: `false` once there's nothing more.
    func takeBytes(_ buffer: inout ByteBuffer, _ mailbox: AsyncClientMailbox) async throws(TransferError) -> Bool {
        while true {
            let (wasHeldBack, isOver, failure) = withLock {
                if !bytes.isEmpty { swap(&bytes, &buffer) }
                defer { isHeldBack = false }
                return (isHeldBack, isOver, failure)
            }
            if wasHeldBack, !isOver { mailbox.leave(.goOn(self)) }
            if !buffer.isEmpty { return true }
            if let failure { throw failure }
            if isOver { return false }
            await wait(for: .bytes, mailbox)
        }
    }

    /// The codings its body has, if they're the reader's to undo: the client's thread leaves them.
    var contentEncoding: [UInt8] {
        guard options.keepsContentCoding, let fields = withLock({ response?.fields }) else { return [] }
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

    var isCancelled: Bool { withLock { hasBeenCancelled } }

    /// A streamed one's, once it's over.
    var metrics: TransferMetrics? { withLock { finalMetrics } }

    /// Gives the task a streamed one's head. Not when that comes: what its transfer notes is being written then.
    func giveHead() {
        guard hasNewHead, let transfer else { return }
        hasNewHead = false
        guard let response = gatherer.takeResponse(from: transfer.course.current, transfer.info, isOver: false) else { return }
        give { self.response = response }
    }

    /// Whatever became of it is known.
    ///
    /// - Returns: The task to be woken, by now or a little later.
    func end(_ failure: TransferError?, _ response: Response? = nil) -> WaitingTask? {
        withLock {
            // (Cancelled when it was over, it stays what it was.)
            guard !isOver else { return nil }
            (isOver, self.failure) = (true, failure)
            if let response { self.response = response }
            defer { task = nil }
            return task
        }
    }

    /// No transfer will be made of it: whoever makes its body hears so here.
    func refuse(_ failure: TransferError?) -> WaitingTask? {
        if !withLock({ isOver }) { SuppliedBody.end(of: options.request) }
        return end(failure)
    }

    /// Its transfer is over, or won't be made.
    func didEnd(_ failure: TransferError?) -> WaitingTask? {
        guard let transfer else { return refuse(failure) }
        giveHead()
        progress?.update(transfer.info)
        var response: Response?
        if isStreamed {
            let metrics = TransferMetrics(transfer.info, isOver: true)
            withLock { finalMetrics = metrics }
        } else if failure == nil {
            response = gatherer.takeResponse(from: transfer.course.current, transfer.info)
        }
        (self.transfer, loop) = (nil, nil)
        return end(failure, response)
    }

    /// A streamed one's head is there, or more of its body.
    private func give(_ change: () -> Void) {
        let task = withLock {
            change()
            defer { self.task = nil }
            return self.task
        }
        if let task { loop!.wake(task) }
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
        give {
            if self.bytes.availableCapacity < bytes.byteCount {
                self.bytes.reserveCapacity(max(self.bytes.unreadByteCount + bytes.byteCount, 2 * self.bytes.capacity))
            }
            self.bytes.append(copying: bytes)
            isEnough = self.bytes.unreadByteCount >= loop!.enoughByteCount
            if isEnough { isHeldBack = true }
        }
        if isEnough { loop!.pause(self) }
    }
}

extension AsyncRequest: TransferObserver {
    func willSend(_ head: RawSpan) { gatherer.willSend(head) }
}

extension AsyncRequest: ParallelHandler {}
