internal import Bytes
internal import BytesCrypto
internal import BytesSockets
internal import BytesTLS
internal import Darwin
internal import HTTPBytes
internal import Synchronization

/// Makes a ``ParallelClient``'s connections, on threads of its own: resolving, racing addresses, handshakes, and tunnels are ``Client``'s, which waits for
/// each step.
final class ConnectionMaker: Sendable {
    /// A connection to make, and what came of it.
    ///
    /// It belongs to one side at a time (hence `@unchecked`): to the loop until it's asked for, to a helper until it's in the mailbox, then to the loop again.
    final class Job: @unchecked Sendable {
        let url: HTTPURL, options: TransferOptions, hop: Hop, deadline: Deadline, route: Route
        /// The transfer it's made for: what happens goes into its account.
        let owner: ParallelTransfer
        var info: TransferInfo
        /// What the owner's handler is to be told.
        var record = ConnectionRecord()
        var result = Result<Connection, TransferError>.failure(TransferError(.failedInitialization, ""))
        /// Whether the owner's request may go along with the handshake (ParallelEarlyData.swift); and, once it's to, the connection it's on, its head over
        /// HTTP/1.1, and what became of it.
        let maySendEarly: Bool, retryDeadline: Deadline
        /// Which of the client's connections it is.
        let connectionNumber: Int
        var securing: ParallelConnection?, head: [UInt8] = []
        /// What ends its making, where that's to be possible; and whether nobody waits for it any more.
        var abort: HandshakeAbort?, isUnwanted = false
        var isEarlyDataAccepted = false, earlyFailure: Client.ExchangeFailure?
        /// Whether its owner is none of the client's, and only says how it's to be made.
        var isForNobody = false
        /// Transfers that wait for it, hoping to share it.
        var waiting: [ParallelTransfer] = []

        init(_ owner: ParallelTransfer, _ route: Route, connectionNumber: Int = 0) {
            self.connectionNumber = connectionNumber
            self.owner = owner
            self.route = route
            url = owner.course.current
            options = owner.course.options
            hop = Hop(copying: owner.course.hop)
            deadline = owner.course.deadline
            info = owner.info
            maySendEarly = owner.maySendEarly
            retryDeadline = owner.retryDeadline
        }
    }

    private struct State: Sendable {
        var queue: [Job] = [], made: [Job] = []
        /// Threads that will look at the queue again before they end.
        var threadCount = 0
        var isClosed = false
    }

    private let state = Mutex(State())
    private let waker: EventQueue.Waker
    private let context: ConnectionContext
    /// The client's own certificate, for all helpers, where `context` keeps none.
    private let identities: IdentityTable?
    /// Who's asked for names over HTTPS, if anyone is: one for all helpers.
    private let names: SecureNameService
    /// ``ParallelLimits/bodyWindow``.
    private let bodyWindow: Int

    init(waking waker: EventQueue.Waker, _ context: ConnectionContext, bodyWindow: Int) {
        self.bodyWindow = bodyWindow
        self.waker = waker
        self.context = context
        identities = context.keepsSecrets ? nil : IdentityTable()
        names = SecureNameService(context)
    }

    func make(_ job: Job) {
        state.withLock { state in
            state.queue.append(job)
            state.threadCount += 1
        }
        guard !startThread() else { return }
        // No thread to be had: one of the others does it later, or, without any, this one now.
        let isAlone = state.withLock { state in
            state.threadCount -= 1
            if state.threadCount == 0 { state.queue.removeAll { $0 === job } }
            return state.threadCount == 0
        }
        if isAlone { finish(job, makeClient()) }
    }

    /// The jobs done since the last time.
    func takeMade() -> [Job] {
        state.withLock { state in
            guard !state.made.isEmpty else { return [] }
            defer { state.made = [] }
            return state.made
        }
    }

    /// Has the threads end, each once it's done with what it's doing.
    func close() {
        state.withLock { ($0.isClosed, $0.queue) = (true, []) }
        // (Those who wait for a name keep this, and so does the service's thread.)
        names.close()
    }

    /// (Half a megabyte of stack: enough for a handshake in a debug build too. As urgent as the client's own thread, which waits for it.)
    private func startThread() -> Bool { startDetachedThread(quality: QOS_CLASS_USER_INITIATED) { [self] in work() } }

    /// A helper thread's life: the jobs there are.
    private func work() {
        let client = makeClient()
        func next() -> Job? {
            state.withLock { state in
                guard !state.queue.isEmpty else {
                    state.threadCount -= 1
                    return nil
                }
                return state.queue.removeFirst()
            }
        }
        while let job = next() { finish(job, client) }
    }

    private func makeClient() -> Client {
        let client = Client(context: context)
        client.bodyWindow = bodyWindow
        if let identities { client.ownIdentities = identities }
        client.names = names
        return client
    }

    private func finish(_ job: Job, _ client: Client) {
        if let securing = job.securing { client.secureEarly(job, securing.connection) } else {
            client.maySendEarly = job.maySendEarly
            client.retryDeadline = job.retryDeadline
            client.connectionCount = job.connectionNumber
            client.abort = job.abort
            defer {
                client.abort = nil
                job.abort?.end()
            }
            do throws(TransferError) {
                let connection = try client.makeConnection(to: job.url, job.options, job.hop, deadline: job.deadline, handler: &job.record, info: &job.info)
                connection.makeNonblocking()
                job.result = .success(connection)
            } catch { job.result = .failure(error) }
        }
        state.withLock { state in
            // (Closed, there's nobody to wake, and the queue may be gone.)
            guard !state.isClosed else { return }
            state.made.append(job)
            waker.wake()
        }
    }
}

/// What happened while a connection was made, to be told to a handler on its own thread.
struct ConnectionRecord: ResponseHandler, TransferObserver {
    private enum Event {
        case willConnect([UInt8], UInt16)
        case didConnect(TransferInfo)
        /// (A `CONNECT`, with the proxy's credentials.)
        case willSend(SecretBytes)
        case didOpenTunnel([UInt8])
        case didSecure(String)
        case didReceiveCertificates(ServerCertificates)
    }

    private var events: [Event] = []

    func replay(to observer: inout some TransferObserver & ~Copyable) {
        for event in events {
            switch event {
            case let .willConnect(host, port): observer.willConnect(to: host.span.bytes, port: port)
            case let .didConnect(info): observer.didConnect(info, isReused: false)
            case let .willSend(head): head.withBytes { observer.willSend($0) }
            case let .didOpenTunnel(head): observer.didOpenTunnel(head.span.bytes)
            case let .didSecure(summary): observer.didSecure(summary)
            case let .didReceiveCertificates(certificates): observer.didReceiveCertificates(certificates)
            }
        }
    }

    mutating func willConnect(to host: RawSpan, port: UInt16) { events.append(.willConnect([UInt8](copying: host), port)) }
    mutating func didConnect(_ info: TransferInfo, isReused _: Bool) { events.append(.didConnect(info)) }
    mutating func willSend(_ head: RawSpan) { events.append(.willSend(SecretBytes(copying: head))) }
    mutating func didOpenTunnel(_ head: RawSpan) { events.append(.didOpenTunnel([UInt8](copying: head))) }
    mutating func didSecure(_ summary: String) { events.append(.didSecure(summary)) }
    mutating func didReceiveCertificates(_ certificates: ServerCertificates) { events.append(.didReceiveCertificates(certificates)) }

    // No response comes while a connection is made.
    mutating func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .discard }
    mutating func receiveBody(_: RawSpan) throws(TransferError) {}
}
