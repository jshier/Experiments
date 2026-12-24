internal import Bytes
internal import BytesTLS
internal import Darwin
internal import HTTPBytes

/// What several threads make TLS connections with: the roots they check certificates by, and the client's own certificate.
final class SharedTrust: @unchecked Sendable {
    // (`@unchecked`: what changes is only used with the lock.)
    private var roots = TrustedRoots()
    private var identity: (from: ClientCertificate, loaded: TLSClientIdentity)?
    private let lock = ThreadLock()

    /// (Only reading the roots has the others wait. A check takes a millisecond, and may be macOS's, which asks another process.)
    func verify(_ chain: [[UInt8]], status: [UInt8]?, host: [UInt8], _ options: TLSOptions) throws(Connection.CertificateRefusal) {
        try TrustedRoots.verify(chain, status: status, host: host.span.bytes, options, by: verifier(for: options))
    }

    private func verifier(for options: TLSOptions) throws(Connection.CertificateRefusal) -> CertificateVerifier {
        lock.lock()
        defer { lock.unlock() }
        return try roots.verifier(for: options)
    }

    /// (Read once: a key's password can take a tenth of a second to try.)
    func identity(_ certificate: ClientCertificate) throws(TransferError) -> TLSClientIdentity {
        lock.lock()
        defer { lock.unlock() }
        if let identity, identity.from == certificate { return identity.loaded }
        let loaded = try certificate.load()
        identity = (certificate, loaded)
        return loaded
    }
}

/// A lock threads share: libSystem's smallest, which the program imports anyway (each function more to bind costs every launch some 39,000 instructions,
/// a `pthread` mutex and condition eight of them, and `Synchronization` a library).
@safe
final class ThreadLock: @unchecked Sendable {
    // Unsafe: C's structure, which must stay where it is. Safe: allocated here and freed at the end, when no thread can hold it.
    private let state = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)

    init() { unsafe state.initialize(to: os_unfair_lock_s()) }
    deinit { unsafe state.deallocate() }

    func lock() { unsafe os_unfair_lock_lock(state) }
    func unlock() { unsafe os_unfair_lock_unlock(state) }
}

/// Makes a ``ParallelClient``'s connections, on threads of its own: resolving, racing addresses, handshakes, and tunnels are ``Client``'s, which waits for
/// each step.
final class ConnectionMaker: @unchecked Sendable {
    /// A connection to make, and what came of it.
    ///
    /// It belongs to one side at a time: to the loop until it's asked for, to a helper until it's in the mailbox, then to the loop again.
    final class Job: @unchecked Sendable {
        let url: HTTPURL, options: TransferOptions, deadline: Deadline, route: Route
        /// The transfer it's made for: what happens goes into its account.
        let owner: ParallelTransfer
        var info: TransferInfo
        /// What the owner's handler is to be told.
        var record = ConnectionRecord()
        var result = Result<Connection, TransferError>.failure(TransferError(.failedInitialization, ""))
        /// Whether the owner's request may go along with the handshake (ParallelEarlyData.swift); and, once it's to, the connection it's on, its head over
        /// HTTP/1.1, and what became of it.
        let maySendEarly: Bool, retryDeadline: Deadline
        var securing: ParallelConnection?, head: [UInt8] = []
        var isEarlyDataAccepted = false, earlyFailure: Client.ExchangeFailure?
        /// Transfers that wait for it, hoping to share it.
        var waiting: [ParallelTransfer] = []

        init(_ owner: ParallelTransfer, _ route: Route) {
            self.owner = owner
            self.route = route
            url = owner.course.current
            options = owner.course.options
            deadline = owner.course.deadline
            info = owner.info
            maySendEarly = owner.maySendEarly
            retryDeadline = owner.retryDeadline
        }
    }

    // (`@unchecked`: what changes is only used with the lock.)
    private let lock = ThreadLock()
    private var queue: [Job] = [], made: [Job] = []
    /// Threads that will look at the queue again before they end.
    private var threadCount = 0
    private var isClosed = false
    private let waker: EventQueue.Waker
    private let trust = SharedTrust(), sessions: SessionStore

    init(waking waker: EventQueue.Waker, _ sessions: SessionStore) {
        self.waker = waker
        self.sessions = sessions
    }

    func make(_ job: Job) {
        lock.lock()
        queue.append(job)
        threadCount += 1
        lock.unlock()
        guard !startThread() else { return }
        // No thread to be had: one of the others does it later, or, without any, this one now.
        lock.lock()
        threadCount -= 1
        let isAlone = threadCount == 0
        if isAlone { queue.removeAll { $0 === job } }
        lock.unlock()
        if isAlone { finish(job, Client()) }
    }

    /// The jobs done since the last time.
    func takeMade() -> [Job] {
        lock.lock()
        defer { lock.unlock() }
        guard !made.isEmpty else { return [] }
        defer { made = [] }
        return made
    }

    /// Has the threads end, each once it's done with what it's doing.
    func close() {
        lock.lock()
        isClosed = true
        queue = []
        lock.unlock()
    }

    /// (Half a megabyte of stack: enough for a handshake in a debug build too.)
    private func startThread() -> Bool {
        var thread: pthread_t?
        // Unsafe: a retained reference handed to the thread. Safe: it takes the reference back exactly once, or this does when there's no thread.
        let context = unsafe Unmanaged.passRetained(self)
        let isStarted = unsafe pthread_create(&thread, nil, { context in
            unsafe Unmanaged<ConnectionMaker>.fromOpaque(context).takeRetainedValue().work()
            return nil
        }, context.toOpaque()) == 0
        if !isStarted { unsafe context.release() }
        // Unsafe: C's pointer to the thread. Safe: detached once, and not used after.
        if let thread = unsafe thread { unsafe pthread_detach(thread) }
        return isStarted
    }

    /// A helper thread's life: the jobs there are.
    private func work() {
        let client = Client()
        while true {
            lock.lock()
            guard !queue.isEmpty else {
                threadCount -= 1
                lock.unlock()
                return
            }
            let job = queue.removeFirst()
            lock.unlock()
            finish(job, client)
        }
    }

    private func finish(_ job: Job, _ client: Client) {
        client.sharedTrust = trust
        client.sessions = sessions
        if let securing = job.securing { client.secureEarly(job, securing.connection) } else {
            client.maySendEarly = job.maySendEarly
            client.retryDeadline = job.retryDeadline
            do throws(TransferError) {
                let connection = try client.makeConnection(to: job.url, job.options, deadline: job.deadline, handler: &job.record, info: &job.info)
                connection.makeNonblocking()
                job.result = .success(connection)
            } catch { job.result = .failure(error) }
        }
        lock.lock()
        // (Closed, there's nobody to wake, and the queue may be gone.)
        let isWanted = !isClosed
        if isWanted {
            made.append(job)
            waker.wake()
        }
        lock.unlock()
    }
}

/// What happened while a connection was made, to be told to a handler on its own thread.
struct ConnectionRecord: ResponseHandler, TransferObserver {
    private enum Event {
        case willConnect([UInt8], UInt16)
        case didConnect(TransferInfo)
        case willSend([UInt8])
        case didOpenTunnel([UInt8])
        case didSecure(String)
    }

    private var events: [Event] = []

    func replay(to observer: inout some TransferObserver & ~Copyable) {
        for event in events {
            switch event {
            case let .willConnect(host, port): observer.willConnect(to: host.span.bytes, port: port)
            case let .didConnect(info): observer.didConnect(info, isReused: false)
            case let .willSend(head): observer.willSend(head.span.bytes)
            case let .didOpenTunnel(head): observer.didOpenTunnel(head.span.bytes)
            case let .didSecure(summary): observer.didSecure(summary)
            }
        }
    }

    mutating func willConnect(to host: RawSpan, port: UInt16) { events.append(.willConnect([UInt8](copying: host), port)) }
    mutating func didConnect(_ info: TransferInfo, isReused _: Bool) { events.append(.didConnect(info)) }
    mutating func willSend(_ head: RawSpan) { events.append(.willSend([UInt8](copying: head))) }
    mutating func didOpenTunnel(_ head: RawSpan) { events.append(.didOpenTunnel([UInt8](copying: head))) }
    mutating func didSecure(_ summary: String) { events.append(.didSecure(summary)) }

    // No response comes while a connection is made.
    mutating func receiveField(_: HTTPFieldView) {}
    mutating func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .discard }
    mutating func receiveBody(_: RawSpan) throws(TransferError) {}
    mutating func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
    mutating func flush() throws(TransferError) {}
}
