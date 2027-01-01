internal import Bytes
internal import BytesSockets
internal import Darwin
public import HTTPBytes

/// HTTP requests from any number of tasks, over connections they share: HTTP/1.1, HTTP/2, and HTTP/3, as ``TransferOptions`` say.
///
/// ```swift
/// let client = AsyncClient()
/// let answer = try await client.response(to: url)
/// ```
///
/// One thread of its own sends and receives for all of them (``ParallelClient``); connections are made by others, which come and go. Cancelling a task ends its request: its
/// stream is reset, or its connection closed. A client that nobody has any more closes its connections, and its thread goes.
///
/// Options are the command's, HTTP/1.1 unless they say otherwise: over TLS ``TLSOptions/offersHTTP2`` has many requests share a connection.
///
/// **For an app and its backend** there's ``TransferOptions/api(http3:)``, and one client for as long as the app runs:
///
/// ```swift
/// let client = AsyncClient(), options = TransferOptions.api(http3: true)
/// client.prepareConnection(to: url, options)
/// let answer = try await client.response(to: url, options)
/// ```
///
/// What counts then is round trips, not the client's own work (about 30 µs of CPU a request, whatever the protocol). With 20 ms there and back, 20 requests at once took 24 ms on a connection that's
/// there over HTTP/2, 25 over HTTP/3, and 63 over HTTP/1.1 with 8 connections. A new client's first answer took 62 ms over TCP, 43 over QUIC. ``prepareConnection(to:_:)`` has that done before it's needed.
///
/// **A connection that has died without a word**, as when a phone or a laptop changes networks, isn't waited for: once what was sent has gone unacknowledged for half a second or more, sent again twice
/// in that time, new requests go to another connection, and so do those without an answer that may safely be made twice (GET and its like, without a body). The others stay, and fail after 15 s more
/// with ``TransferErrorCode/timedOut`` unless the server speaks after all. One that only takes its time is waited for: its system acknowledges what comes. (Over HTTP/3 its
/// program does that itself, so one that stalls altogether is doubted like one that's gone.) A request that does something, a POST, isn't made again once its connection was in doubt: it may have
/// arrived. On a connection that nobody had doubted, and that the server closes as it goes out, it is, as curl has it.
///
/// It keeps no cookies. What connections leave for later ones, TLS sessions among it, is its ``ConnectionContext``'s.
public final class AsyncClient: Sendable {
    let mailbox = AsyncClientMailbox()

    /// - Parameters:
    ///   - context: Its own, unless it's to share another's TLS sessions.
    ///   - limits: How much it does at a time, and keeps.
    public convenience init(context: ConnectionContext = ConnectionContext(), limits: AsyncClientLimits = AsyncClientLimits()) { self.init(context: context, limits: limits) {} }

    /// - Parameter didClose: The client's thread, once everything is closed; for a test that waits for it.
    package init(context: ConnectionContext, limits: AsyncClientLimits, didClose: @escaping @Sendable () -> Void) {
        let mailbox = mailbox, parallelLimits = limits.parallel, maximumPausedCount = limits.maximumPausedCount
        let isStarted = startDetachedThread(quality: QOS_CLASS_USER_INITIATED) {
            AsyncClientLoop.run(for: mailbox, context, parallelLimits, maximumPausedCount: maximumPausedCount)
            didClose()
        }
        // (Its requests say so: there's nobody to tell yet.)
        if !isStarted { mailbox.close(.noThread) }
    }

    deinit { mailbox.leave(.stop) }

    /// Runs tasks on the client's own thread, between what it does for them: a request then costs no thread's waking, which is half of a small one's CPU time.
    ///
    /// ```swift
    /// try await withTaskExecutorPreference(client.executor) {
    ///     for url in urls { try await store(client.response(to: url, options)) }
    /// }
    /// ```
    ///
    /// For tasks that do little beside their requests, any number of them. What they do holds up all that the client does, so anything that computes for more than some microseconds
    /// belongs elsewhere, and so does a call that blocks: one that waits for this very thread never ends. They go on after the client is gone, on the threads they'd have without this.
    public var executor: any TaskExecutor { mailbox }

    /// Requests `url`, and whatever it redirects to if `options` say so, and gives the last response whole.
    ///
    /// Any response with a head is one, whatever its status: 404 isn't an error here. One without (HTTP/0.9) always is.
    ///
    /// - Parameters:
    ///   - maximumBodyByteCount: The largest body that's taken, as it's sent and as it's decoded; ``TransferOptions/maximumBodyByteCount`` holds too if it's less.
    ///   - progress: Where to count how far it is, for who shows that.
    /// - Throws: ``TransferError``: ``TransferErrorCode/fileSizeExceeded`` for a larger body, never a part of one; ``TransferErrorCode/cancelled`` when the task is
    ///   cancelled before it has the response.
    public func response(
        to url: HTTPURL, _ options: TransferOptions = TransferOptions(), atMost maximumBodyByteCount: Int = 16 << 20, progress: TransferProgress? = nil
    ) async throws(TransferError) -> Response {
        precondition(maximumBodyByteCount >= 0, "A body can't have fewer than 0 bytes")
        // (The client is there until it's over, which `self` sees to.)
        return try await AsyncRequest(url, options.gathering(atMost: maximumBodyByteCount), progress: progress).response(by: mailbox)
    }

    /// Requests `url`, and whatever it redirects to if `options` say so, and gives the last response once its head is there: its body comes as it's read.
    ///
    /// ```swift
    /// let response = try await client.open(url)
    /// for try await piece in response.body { … }
    /// ```
    ///
    /// ``TransferOptions/maximumBodyByteCount`` holds for the body as it's sent, and as it's decoded. Compressed on its way (`TE`) it can't be asked for here.
    ///
    /// - Parameter progress: Where to count how far it is, for who shows that.
    /// - Throws: ``TransferError``; ``TransferErrorCode/cancelled`` when the task is cancelled before there's a head; ``TransferErrorCode/outOfMemory`` when
    ///   ``AsyncClientLimits/maximumPausedCount`` others wait for their readers.
    public func open(_ url: HTTPURL, _ options: TransferOptions = TransferOptions(), progress: TransferProgress? = nil) async throws(TransferError) -> StreamingResponse {
        guard !options.request.acceptsTransferCompression else {
            SuppliedBody.end(of: options.request)
            throw TransferError(.badArgument, "A body that's read as it comes can't have transfer codings")
        }
        let request = AsyncRequest(url, options.streaming, isStreamed: true, progress: progress), response = try await request.response(by: mailbox)
        return StreamingResponse(status: response.status, version: response.version, url: response.url, fields: response.fields, metrics: response.metrics,
                                 body: ResponseBody(request, of: self))
    }

    /// Has a connection made that nobody needs yet, for who knows that there will soon be something to ask: when the app comes to the front, or a screen opens. The first request
    /// then goes out at once, without the two or three round trips that a connection takes; one that comes before it's there waits for it.
    ///
    /// ```swift
    /// client.prepareConnection(to: url, options)
    /// ```
    ///
    /// A hint: it doesn't wait, and nothing says how it went. If the server can't be reached, the next request finds out for itself. Nothing is done if there's a connection that a request
    /// could take, or one on its way, nor if there's no room for one (``AsyncClientLimits/maximumConnectionsPerHost``, ``AsyncClientLimits/maximumConnecting``). It's kept as one that a
    /// request left: for ``AsyncClientLimits/maximumIdleAge``, or as long as its server likes (over HTTP/3 rarely more than 30 s).
    ///
    /// - Parameters:
    ///   - url: Anything on the server.
    ///   - options: Those of the requests to come: a connection made with others (another protocol, other certificates) isn't theirs. What they say of the request itself doesn't matter,
    ///     and early data is never sent.
    public func prepareConnection(to url: HTTPURL, _ options: TransferOptions = TransferOptions()) { mailbox.leave(.prepare(AsyncRequest(url, options))) }
}

private extension TransferOptions {
    /// For a response whose body is decoded by its reader.
    var streaming: Self {
        var options = self
        options.wantsHeadText = false
        options.acceptsHeadless = false
        options.keepsContentCoding = request.acceptsCompression && !keepsFraming
        return options
    }
}

/// How much an ``AsyncClient`` does at a time, and keeps.
public struct AsyncClientLimits: Sendable {
    /// Requests under way: one more waits for another's end. One whose body waits for its reader doesn't count: it may be the next one's that it reads first.
    public var maximumCount = 1000
    /// Connections to one host and port, without those of HTTP/1.1 whose body waits for its reader; 0 for any number. (One of HTTP/2 or HTTP/3 counts even when all of its bodies
    /// wait: with as many of those as there may be, the next request that needs a connection waits for a reader.)
    public var maximumConnectionsPerHost = 8
    /// Bodies that wait for their readers, each with a ``bodyBufferSize`` or so: with more than that ``AsyncClient/open(_:_:)`` fails.
    public var maximumPausedCount = 256
    /// Connections being made at once, over all hosts, each by a thread of its own; 0 for any number.
    public var maximumConnecting = 32
    /// Connections kept with nothing on them, and for how long.
    public var maximumIdleCount = 64
    public var maximumIdleAge = Duration.seconds(90)
    /// How much of a body its server may send ahead of its reader: from 64 KB on. (What's kept of one is that and half as much at most, or, for small sizes over HTTP/1.1, the 256 KB
    /// that one receive may bring; and over HTTP/3 twice that.)
    ///
    /// Over HTTP/2 and HTTP/3 the server of a body longer than that is soon allowed no more than its path has a use for, 256 KB at least: so a long one doesn't keep small answers on
    /// the same connection waiting (`ReceiveWindow`).
    public var bodyBufferSize = 1 << 20

    /// When connections are taken for dead that say nothing any more: their requests go to another, if they may be made twice.
    package var silence = SilenceWatch.Limits()

    public init() {}

    fileprivate var parallel: ParallelLimits {
        precondition(maximumCount > 0 && maximumConnectionsPerHost >= 0 && maximumConnecting >= 0 && maximumIdleCount >= 0, "A limit can't be negative, nor no requests be let through")
        precondition(maximumPausedCount > 0 && maximumIdleAge > .zero && bodyBufferSize >= 64 << 10, "Connections must be kept for a while, and bodies for 64 KB")
        var limits = ParallelLimits()
        limits.maximumCount = maximumCount
        limits.maximumConnectionsPerHost = maximumConnectionsPerHost
        limits.maximumConnecting = maximumConnecting
        limits.maximumIdleCount = maximumIdleCount
        let (seconds, rest) = maximumIdleAge.components
        limits.maximumIdleAge = seconds > 1 << 32 ? 1 << 62 : UInt64(seconds) * 1_000_000_000 + UInt64(rest / 1_000_000_000)
        limits.bodyWindow = bodyBufferSize
        limits.endsUnwantedConnecting = true
        limits.silence = silence
        return limits
    }
}

/// What an ``AsyncClient``'s thread does: it has its ``ParallelClient`` make the requests that come.
final class AsyncClientLoop: ParallelSupply {
    private let mailbox: AsyncClientMailbox
    private unowned let client: ParallelClient
    private var commands: [AsyncClientMailbox.Command] = []
    /// Those to be started, from the first that hasn't been.
    private var requests: [AsyncRequest] = [], startedCount = 0
    private var isStopped = false
    /// Tasks whose requests are over: they're woken once the loop has nothing left to do.
    private var woken: [WaitingTask] = []
    /// How much of a body nobody has read is enough to have its server wait.
    let enoughByteCount: Int
    /// Bodies whose servers wait, and how many may.
    private var pausedCount = 0
    private let maximumPausedCount: Int
    /// Those whose head came since the loop last waited, and those whose ``TransferProgress`` somebody looks at.
    private var newHeads: [AsyncRequest] = [], watched: [AsyncRequest] = []

    private init(_ mailbox: AsyncClientMailbox, _ client: ParallelClient, enoughByteCount: Int, maximumPausedCount: Int) {
        self.mailbox = mailbox
        self.client = client
        self.enoughByteCount = enoughByteCount
        self.maximumPausedCount = maximumPausedCount
    }

    /// Runs until the client is gone.
    static func run(for mailbox: AsyncClientMailbox, _ context: ConnectionContext, _ limits: ParallelLimits, maximumPausedCount: Int) {
        guard let client = ParallelClient(Client(context: context), limits) else { return mailbox.close(.unwatchable(errno)) }
        mailbox.open(waking: client.waker)
        let loop = AsyncClientLoop(mailbox, client, enoughByteCount: limits.bodyWindow / 4, maximumPausedCount: maximumPausedCount)
        client.run(loop)
        mailbox.close(.cancelled)
        loop.wakeTasks()
    }

    func nextTransfer() -> ParallelNext {
        if isStopped { return .stop }
        while startedCount < requests.count {
            let request = requests[startedCount]
            startedCount += 1
            // (Its end was seen to, or will be, when that was heard of.)
            guard !request.isCancelled else { continue }
            let transfer = ParallelTransfer(request.url, request.options, handler: request)
            (request.transfer, request.loop) = (transfer, self)
            if request.progress != nil { watched.append(request) }
            return .transfer(transfer)
        }
        requests.removeAll(keepingCapacity: requests.capacity <= 1000)
        startedCount = 0
        return .wait
    }

    func didWake() {
        mailbox.take(&commands)
        for command in commands {
            switch command {
            case let .start(request): requests.append(request)
            // (One that hasn't had its turn needn't wait for it.)
            case let .cancel(request): if request.transfer.map({ !client.cancel($0) }) ?? true { didEnd(request, .cancelled) }
            case let .goOn(request):
                guard let transfer = request.transfer else { break }
                unpause(request)
                client.goOn(with: transfer)
            case let .prepare(request): client.prepareConnection(to: request.url, request.options)
            case .stop: isStopped = true
            }
        }
        commands.removeAll(keepingCapacity: commands.capacity <= 1000)
    }

    func didEnd(_ transfer: ParallelTransfer, failure: TransferError?) -> ParallelVerdict {
        didEnd(Self.request(of: transfer), failure)
        return .done
    }

    func didAbandon(_ transfer: ParallelTransfer) { didEnd(Self.request(of: transfer), .cancelled) }

    func willWait() -> Bool {
        wakeTasks()
        return mailbox.runJobs()
    }

    private func wakeTasks() {
        if !newHeads.isEmpty {
            for request in newHeads { request.giveHead() }
            newHeads.removeAll(keepingCapacity: newHeads.capacity <= 1000)
        }
        for request in watched { request.progress!.update(request.transfer!.info) }
        guard !woken.isEmpty else { return }
        for task in woken { task.wake() }
        woken.removeAll(keepingCapacity: woken.capacity <= 1000)
    }

    private func didEnd(_ request: AsyncRequest, _ failure: TransferError?) {
        unpause(request)
        if request.progress != nil { watched.removeAll { $0 === request } }
        if let task = request.didEnd(failure) { wake(task) }
    }

    /// Once there's nothing left to do.
    func wake(_ task: WaitingTask) { woken.append(task) }

    // MARK: Bodies

    /// A streamed one's head is there: its task gets it once there's nothing left to do.
    func willGiveHead(_ request: AsyncRequest) { newHeads.append(request) }

    /// Has a request's server wait, for as long as nobody reads what there is.
    func pause(_ request: AsyncRequest) {
        request.transfer?.holdBack()
        guard !request.isPaused else { return }
        request.isPaused = true
        pausedCount += 1
    }

    private func unpause(_ request: AsyncRequest) {
        guard request.isPaused else { return }
        request.isPaused = false
        pausedCount -= 1
    }

    /// Whether there may be another body to wait for its reader.
    func checkPausedCount() throws(TransferError) {
        guard pausedCount < maximumPausedCount else {
            throw TransferError(.outOfMemory, "\(pausedCount) responses' bodies wait for their readers already (maximumPausedCount)")
        }
    }

    private static func request(of transfer: ParallelTransfer) -> AsyncRequest { transfer.handler as! AsyncRequest }
}
