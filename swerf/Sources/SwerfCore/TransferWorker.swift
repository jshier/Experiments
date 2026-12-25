package import BytesSockets
internal import Darwin
internal import Synchronization

/// A thread that sends, or receives, on some streams.
///
/// Sockets don't block, and one `kevent` waits for all of them: threads that share an interface fight over it (4 streams with a thread each move 30
/// Gbit/s over loopback, and with one thread 51), and a wait can be ended from the main thread, where a blocked call can't.
public final class TransferWorker: @unchecked Sendable {
    let plan: TransferPlan
    let streams: [TransferStream]
    let control: TransferControl
    /// Used by the worker's thread alone, once it runs (hence `@unchecked`).
    var queue: EventQueue
    private let sends: Bool
    private let waker: EventQueue.Waker
    /// A pipe whose writing end the thread closes as the last thing it does.
    private let endReader: Int32, endWriter: Int32

    public init?(_ streams: [TransferStream], sends: Bool, _ plan: TransferPlan, _ control: TransferControl) {
        guard let queue = EventQueue() else { return nil }
        var ends: (Int32, Int32) = (-1, -1)
        // Unsafe: `pipe` writes two descriptors. Safe: a pair of `Int32` is that array.
        guard withUnsafeMutableBytes(of: &ends, { unsafe pipe($0.baseAddress!.assumingMemoryBound(to: Int32.self)) }) == 0 else { return nil }
        (endReader, endWriter) = ends
        waker = queue.waker
        self.queue = queue
        self.streams = streams
        self.sends = sends
        self.plan = plan
        self.control = control
    }

    deinit { close(endReader) }

    /// Starts the thread.
    ///
    /// - Returns: Whether there is one.
    package func start() -> Bool {
        // The highest there is for a thread without a real-time contract: the performance cores, and timers that are kept.
        guard startDetachedThread(quality: QOS_CLASS_USER_INTERACTIVE, { [self] in
            run()
        }) else {
            close(endWriter)
            return false
        }
        return true
    }

    /// Has it end: at once when it sends, and when it receives after what's there already. ``TransferControl/stop()`` comes first.
    public func wake() { waker.wake() }

    /// Waits for its end.
    ///
    /// - Returns: `false` if it didn't come in time (a file that blocks): its descriptors must stay open then.
    package func join(until deadline: Deadline) -> Bool { waitUntilReady(endReader, for: Int16(POLLIN), deadline) != 0 }

    /// The thread's work, for a thread that's there already.
    public func run() {
        defer { close(endWriter) }
        for stream in streams { _ = fcntl(stream.descriptor, F_SETFL, fcntl(stream.descriptor, F_GETFL) | O_NONBLOCK) }
        switch (plan.isDatagrams, sends) {
        case (false, true): sendBytes()
        case (false, false): receiveBytes()
        case (true, true): sendDatagrams()
        case (true, false): receiveDatagrams()
        }
    }

    /// Which of the streams has a descriptor.
    @inline(__always)
    func index(of descriptor: Int32) -> Int? { streams.count == 1 ? 0 : streams.firstIndex { $0.descriptor == descriptor } }

    /// Whether an error is a moment's, or the other end's that a datagram may still reach.
    static func isPassing(_ error: Int32) -> Bool { error == EAGAIN || error == EINTR || error == ENOBUFS }
}

/// How a sending stream stands: what its worker keeps of it between turns.
struct SendingState {
    /// Everything sent.
    var byteCount = 0
    /// Of the blocks taken, what's still to send.
    var pending = 0
    /// When more may go; 0 for at once.
    var due: UInt64 = 0
    /// Whether the socket is full, and `kevent` will say when it isn't.
    var isBlocked = false
    var isFinished = false
    /// Whether the pipe that's sent has nothing now, and whether it was seen to have something.
    var awaitsFile = false, isReadable = false
    /// How far a file has been sent.
    var fileOffset: Int64 = 0
}
