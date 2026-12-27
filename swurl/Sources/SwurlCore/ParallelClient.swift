internal import Bytes
internal import BytesSockets
internal import Darwin
internal import HTTP2
internal import HTTP3
internal import HTTPBytes

/// Makes many transfers side by side (`-Z`): several requests on an HTTP/2 or HTTP/3 connection, a connection for each otherwise.
///
/// One thread moves everything, waiting for all sockets at once. Connections are made by helpers (``ConnectionMaker``); redirects, cookies, heads, and what may be asked again are ``Client``'s.
/// For one thread at a time.
///
/// What a turn brings is used first; then transfers that ended make room for others, whose requests leave together.
public final class ParallelClient {
    let client: Client
    let limits: ParallelLimits
    var queue: EventQueue
    private let maker: ConnectionMaker
    private var supply: any ParallelSupply!

    /// Started and not over.
    private(set) var running: [ParallelTransfer] = []
    /// Those that need a connection, or a place on one.
    private var unplaced: [ParallelTransfer] = []
    /// Those a full host keeps waiting (`--parallel-max-host`).
    private var waitingForHost: [ParallelTransfer] = []
    /// To be made again, and when.
    private var later: [(time: UInt64, transfer: ParallelTransfer)] = []
    /// Those whose request has ended, one way or the other.
    private var ended: [ParallelTransfer] = []
    /// The two lists' other halves, gone through while more are added.
    private var placing: [ParallelTransfer] = [], settling: [ParallelTransfer] = []
    /// Transfers started by the last ``run(_:)``, tries counted one by one.
    public private(set) var startedCount = 0
    /// The one that's started when there's room.
    private var upcoming: ParallelTransfer?
    private var isStopped = false
    private var nextTick: UInt64 = 0
    /// Whether any has a time limit, which is looked at after every turn.
    private var hasDeadlines = false
    /// Whether any is held to a speed, or to a least one.
    private(set) var hasPacing = false
    /// Those waiting for a server's 100 (Continue).
    private var expectingCount = 0

    private var connections: [ParallelConnection] = []
    /// Those over QUIC, which have timers.
    private var quicConnections: [ParallelConnection] = []
    /// Those over TLS that wait for a batch, until their ``ParallelConnection/burstTime``.
    private var gatheringConnections: [ParallelConnection] = []
    /// Those of many streams that have received something in this turn: whether more is waited for is decided once the next requests are out.
    private var undecidedConnections: [ParallelConnection] = []
    /// Counts the loop's turns.
    private var turnNumber = 0
    /// By descriptor.
    private var connectionsByDescriptor: [ParallelConnection?] = []
    private var jobs: [ConnectionMaker.Job] = []
    /// Where nobody waits for a connection to share: the server speaks HTTP/1.1, or can't be reached.
    private var unsharedRoutes: [Route] = []
    /// Connections with something to send at the turn's end.
    private var senders: [ParallelConnection] = []
    /// Transfers that were given something from the receive buffer.
    var touched: [ParallelTransfer] = []
    /// Bodies whose source is waited for.
    private var sources: [(descriptor: Int32, body: OutgoingBody)] = []

    /// Steps of an upload before the others have theirs.
    static let sendsPerTurn = 8
    private static let tickInterval: UInt64 = 500_000_000

    /// - Parameter client: Its cookies are read and kept; its connections aren't used.
    /// - Returns: `nil` when the process has no descriptor left.
    public init?(_ client: Client, _ limits: ParallelLimits) {
        guard let queue = EventQueue() else { return nil }
        self.client = client
        self.limits = limits
        maker = ConnectionMaker(waking: queue.waker, client.sessions)
        self.queue = queue
    }

    deinit { maker.close() }

    // MARK: The loop

    /// Makes every transfer `supply` has. Connections are kept for the next call.
    public func run(_ supply: any ParallelSupply) {
        self.supply = supply
        isStopped = false
        startedCount = 0
        nextTick = 0
        defer {
            self.supply = nil
            undecidedConnections.removeAll()
        }
        prepareNext()
        while true {
            fill()
            guard !isStopped else { return }
            if ended.isEmpty {
                if running.isEmpty, later.isEmpty { return }
                turn()
                guard !isStopped else { return }
            } else { settle() }
            if limits.ticks, now() >= nextTick {
                nextTick = now() &+ Self.tickInterval
                supply.tick(ParallelProgress(transfers: running + later.map(\.transfer), runningCount: running.count, startedCount: startedCount))
            }
        }
    }

    /// Starts what there's room for, finds connections, and sends what's to be sent.
    private func fill() {
        if !later.isEmpty {
            let time = now()
            while running.count < limits.maximumCount, let index = later.firstIndex(where: { $0.time <= time }) { start(later.remove(at: index).transfer) }
        }
        while running.count < limits.maximumCount, let transfer = upcoming {
            upcoming = nil
            start(transfer)
            // (Before anything is sent, as curl: a command line that can't go on ends here.)
            prepareNext()
            guard !isStopped else { return }
        }
        if !waitingForHost.isEmpty { swap(&waitingForHost, &unplaced) }
        while !unplaced.isEmpty {
            // (Placing one may add to them.)
            swap(&unplaced, &placing)
            for transfer in placing { place(transfer) }
            placing.removeAll(keepingCapacity: true)
        }
        // (QUIC always has something to say, if only that something came: it says it along with the requests that follow those that ended.)
        if !quicConnections.isEmpty, !ended.isEmpty { return }
        while let connection = senders.popLast() {
            connection.isWaitingToSend = false
            if !connection.isLost { send(on: connection) }
        }
    }

    private func prepareNext() {
        switch supply.nextTransfer() {
        case let .transfer(transfer): upcoming = transfer
        case .none: upcoming = nil
        case .stop: stop { transfer in self.supply.didAbandon(transfer) }
        }
    }

    private func start(_ transfer: ParallelTransfer) {
        startedCount &+= 1
        transfer.index = running.count
        running.append(transfer)
        do throws(TransferError) { try transfer.start() } catch { return end(transfer, .failed(.transfer(error))) }
        if !transfer.course.deadline.isNone { hasDeadlines = true }
        if transfer.pacing != nil { hasPacing = true }
        unplaced.append(transfer)
    }

    /// Waits for something to happen, and sees to it.
    private func turn() {
        turnNumber &+= 1
        if !undecidedConnections.isEmpty {
            for connection in undecidedConnections { gatherResponses(on: connection) }
            undecidedConnections.removeAll(keepingCapacity: true)
        }
        var deadline = limits.ticks ? Deadline(time: nextTick) : .none
        for (time, _) in later where running.count < limits.maximumCount { deadline = deadline.earlier(Deadline(time: time)) }
        if hasPacing {
            // (A second at most: that's how often a speed is looked at.)
            deadline = deadline.earlier(Deadline(after: 1_000_000_000, from: now()))
            for transfer in running where transfer.connection != nil { if let time = transfer.resumeTime { deadline = deadline.earlier(Deadline(time: time)) } }
        }
        for connection in quicConnections { deadline = deadline.earlier(Deadline(time: connection.wakeTime)) }
        for connection in gatheringConnections { deadline = deadline.earlier(Deadline(time: connection.burstTime)) }
        if hasDeadlines || expectingCount > 0 {
            // (Those whose connection is being made hear from there.)
            for transfer in running where transfer.job == nil {
                deadline = deadline.earlier(transfer.course.deadline)
                if case let .awaitingContinue(time) = transfer.sending { deadline = deadline.earlier(Deadline(time: time)) }
            }
        }
        let count = queue.wait(until: deadline)
        var isWoken = false
        for index in 0..<count {
            switch queue.event(at: index) {
            case .woken: isWoken = true
            case let .readable(descriptor):
                if let connection = connection(descriptor) {
                    if connection.lowWaterMark > 1, connection.burstTime != .max {
                        connection.didWait(wasFull: true)
                        connection.answeredTurn = turnNumber
                    }
                    receive(on: connection)
                } else { didBecomeReadable(source: descriptor) }
            case let .writable(descriptor): if let connection = connection(descriptor) { continueSending(on: connection) }
            case .signal, nil: break
            }
        }
        if !quicConnections.isEmpty {
            let time = now()
            // (Those that have just received something have seen to it.)
            for connection in quicConnections where !connection.isWaitingToSend && connection.wakeTime <= time { receiveHTTP3(on: connection, isReadable: false) }
        }
        if !gatheringConnections.isEmpty { endGatherings() }
        // New connections last: one of theirs may have the descriptor of one closed above, which events may still have named.
        if isWoken { for job in maker.takeMade() { finish(job) } }
        if hasDeadlines || expectingCount > 0 { checkTimes() }
        if hasPacing { checkSpeeds() }
    }

    /// Has a transfer do nothing for as long as it's been too fast.
    func pace(_ transfer: ParallelTransfer, on connection: ParallelConnection) {
        guard let pacing = transfer.pacing, transfer.outcome == nil, transfer.resumeTime == nil else { return }
        let time = now(), delay = pacing.delay(downloaded: transfer.info.downloaded, uploaded: transfer.info.uploaded, now: time)
        guard delay > 0 else { return }
        transfer.resumeTime = time &+ delay
        // (Its stream is left alone, and the others on the connection go on.)
        guard connection.connection.http3 == nil else { return }
        transfer.wasReading = connection.isReadingWatched
        connection.isPaused = true
        watchReading(connection, false)
        watchWriting(connection, false)
    }

    private func checkSpeeds() {
        let time = now()
        // (Without a connection there's no speed to look at, as in curl.)
        for transfer in running where transfer.pacing != nil && transfer.outcome == nil && transfer.connection != nil {
            if transfer.pacing!.isTooSlow(byteCount: transfer.info.downloaded &+ transfer.info.uploaded, now: time) {
                end(transfer, .failed(.transfer(transfer.pacing!.slownessError)))
                continue
            }
            guard let resumeTime = transfer.resumeTime, time >= resumeTime else { continue }
            transfer.resumeTime = nil
            guard let connection = transfer.connection else { continue }
            guard connection.connection.http3 == nil else {
                resumeHTTP3(transfer, on: connection)
                continue
            }
            connection.isPaused = false
            if transfer.wasReading { watchReading(connection, true) }
            if transfer.wasReading, connection.connection.hasUnreadSecurely { receive(on: connection) }
            guard transfer.body != nil, transfer.outcome == nil else { continue }
            if connection.connection.http2 != nil { sendSoon(connection) } else { sendBody(of: transfer, on: connection) }
        }
    }

    private func checkTimes() {
        let time = now()
        for transfer in running where transfer.outcome == nil {
            if time >= transfer.course.deadline.time {
                if transfer.job != nil { continue }
                transfer.dequeue(from: &unplaced, &waitingForHost, jobs, quicConnections)
                end(transfer, .failed(transfer.connection == nil
                        ? .transfer(TransferError(.timedOut, "Connection timed out after \((time &- transfer.info.started) / 1_000_000) milliseconds"))
                        : .socket(.timedOut)))
            } else if case let .awaitingContinue(limit) = transfer.sending, time >= limit, let connection = transfer.connection {
                setSending(transfer, .body)
                sendBody(of: transfer, on: connection)
            }
        }
    }

    func setSending(_ transfer: ParallelTransfer, _ sending: ParallelTransfer.Sending) {
        if case .awaitingContinue = transfer.sending { expectingCount &-= 1 }
        if case .awaitingContinue = sending { expectingCount &+= 1 }
        transfer.sending = sending
    }

    // MARK: Ends

    /// Notes how a transfer's request ended; ``settle()`` does the rest once the turn's events are used.
    func end(_ transfer: ParallelTransfer, _ outcome: ParallelTransfer.Outcome) {
        guard transfer.outcome == nil else { return }
        transfer.job = nil
        transfer.outcome = outcome
        ended.append(transfer)
    }

    /// Sees to the transfers whose request has ended: another follows, or they're over.
    private func settle() {
        while !ended.isEmpty, !isStopped {
            swap(&ended, &settling)
            for transfer in settling where !isStopped { settle(transfer) }
            settling.removeAll(keepingCapacity: true)
        }
    }

    private func settle(_ transfer: ParallelTransfer) {
        guard let outcome = transfer.outcome else { return }
        transfer.outcome = nil
        let connection = transfer.connection, hasBody = transfer.body != nil
        transfer.dropBodyKeepingOrder(on: connection)
        setSending(transfer, .done)
        do throws(TransferError) {
            switch outcome {
            case let .failed(failure):
                // A server that takes only so many requests on a connection refuses the streams after them, which says nothing against those: they aren't counted.
                // (A connection's first is, and so are those refused by one that goes on: there's an end to it.)
                let isCounted = transfer.isFirstStream || connection?.connection.isSpent != true, resends = transfer.resends
                leave(transfer, connection, keeps: false, isWhole: false)
                // (Cookies that came before the failure are kept all the same.)
                if transfer.reader.finalStatus > 0 { storeCookies(of: transfer) }
                try client.resend(after: failure, transfer.course.options, transfer.course.writer, on: transfer.use, consumedStream: transfer.consumedStream, &transfer.resends,
                                  transfer.reader, transfer.info)
                if case .unprocessed = failure, !isCounted { transfer.resends = resends }
                transfer.restartPacing()
                unplaced.append(transfer)
                return
            case .refusedExpectation:
                connection?.hasAnswered = true
                transfer.info.ended = now()
                storeCookies(of: transfer)
                leave(transfer, connection, keeps: transfer.reader.isPersistent && connection.map { !$0.connection.isSpent } ?? false)
                transfer.course.writer.omitsExpect = true
                transfer.restartPacing()
                unplaced.append(transfer)
                return
            case .complete: break
            }
            transfer.info.ended = now()
            connection?.hasAnswered = true
            storeCookies(of: transfer)
            let keeps = transfer.reader.isPersistent && connection.map { !$0.connection.isSpent } ?? false
            if transfer.reader.isTooEarly {
                // RFC 8470 §5.2: 425, the same again after the handshake.
                leave(transfer, connection, keeps: keeps)
                transfer.restartPacing()
                unplaced.append(transfer)
                return
            }
            transfer.target.didFinish(transfer.info, keepsConnection: keeps)
            leave(transfer, connection, keeps: keeps, isWhole: !hasBody)
            if try transfer.course.follow(transfer.reader.location, consumedStream: transfer.consumedStream, handler: &transfer.target, info: &transfer.info) {
                transfer.beginHop()
                unplaced.append(transfer)
                return
            }
            finish(transfer, nil)
        } catch { finish(transfer, error) }
    }

    private func storeCookies(of transfer: ParallelTransfer) {
        guard client.jar != nil, !transfer.reader.cookies.isEmpty else { return }
        client.storeCookies(transfer.reader.cookies, from: transfer.course.current, transfer.course.options, transfer.course.writer.trust)
    }

    /// Takes a transfer from its connection, which goes on, waits for another, or is closed.
    ///
    /// - Parameter isWhole: Whether the request is all out, and its response there.
    private func leave(_ transfer: ParallelTransfer, _ connection: ParallelConnection?, keeps: Bool, isWhole: Bool = true) {
        transfer.connection = nil
        guard let connection else { return }
        if let http3 = connection.connection.http3 {
            leaveHTTP3Stream(of: transfer, on: connection, isWhole: isWhole)
            if connection.isIdle, http3.connection.isClosingOrFailed { close(connection) }
        } else if let http2 = connection.connection.http2 {
            // (Nothing to do for a stream that's over.)
            if !connection.isLost, transfer.stream != .connection {
                http2.connection.cancel(transfer.stream, transfer.reader.isDone ? .noError : .cancel)
                sendSoon(connection)
            }
            connection.remove(transfer)
            transfer.stream = .connection
            // One that takes no more goes with its last stream.
            if connection.isIdle, http2.connection.isClosingOrFailed { close(connection) }
            // (It may have been too fast, and kept the others from reading.)
            watchReading(connection, true)
            if !connection.isLost, connection.connection.hasUnreadSecurely { receive(on: connection) }
        } else {
            connection.remove(transfer)
            if !keeps { close(connection) }
        }
        if connection.isIdle, !connection.isLost, connection.connection.http3 == nil { connection.connection.finishReceiving() }
        closeIdleConnections()
    }

    /// The transfer is over.
    private func finish(_ transfer: ParallelTransfer, _ failure: TransferError?) {
        let last = running.removeLast()
        if last !== transfer {
            running[transfer.index] = last
            last.index = transfer.index
        }
        transfer.index = -1
        if transfer.info.ended == 0 || failure != nil { transfer.info.ended = now() }
        switch supply.didEnd(transfer, failure: failure) {
        case .done: break
        case let .again(delay):
            transfer.info.retryCount &+= 1
            later.append((now() &+ delay, transfer))
        case .stop:
            stop { transfer in
                _ = self.supply.didEnd(transfer, failure: TransferError(.abortedByCallback, "Transfer aborted due to critical error in another transfer"))
            }
        }
    }

    /// Gives up every transfer that's left (`--fail-early`).
    ///
    /// - Parameter end: Tells the supply of one that was under way.
    private func stop(_ end: (ParallelTransfer) -> Void) {
        isStopped = true
        let transfers = running.sorted { $0.info.started < $1.info.started }
        let waiting = later.map(\.transfer) + (upcoming.map { [$0] } ?? [])
        upcoming = nil
        (running, unplaced, waitingForHost, later, ended, senders, sources) = ([], [], [], [], [], [], [])
        for job in jobs { job.waiting = [] }
        for connection in quicConnections { connection.waiting = [] }
        for transfer in transfers {
            transfer.dropBody()
            transfer.connection = nil
            transfer.job = nil
            transfer.info.ended = now()
            end(transfer)
        }
        for transfer in waiting { supply.didAbandon(transfer) }
        for connection in connections { close(connection) }
    }

    // MARK: Places

    /// Finds a connection for a transfer's next request, or has one made, by curl's rules.
    private func place(_ transfer: ParallelTransfer) {
        guard transfer.outcome == nil else { return }
        // Direct ones, nearly all, need no route made to find their connection.
        let route = transfer.course.isDirect ? nil : transfer.course.route
        /// One whose server allows no more streams just now.
        var full: ParallelConnection?
        for connection in connections where connection.hasRoom && (!transfer.course.isAlone || connection.isIdle) || connection.connection.http3 != nil {
            guard transfer.course.isServed(by: connection.connection.route, route) else { continue }
            if let http3 = connection.connection.http3 {
                // (One that has waited may be over.)
                if connection.isIdle, connection.servedCount > 0, !http3.session.isUpToDate { receiveHTTP3(on: connection) }
                if !connection.hasRoom {
                    if connection.awaitsStreams { full = full ?? connection }
                    continue
                }
            } else if connection.connection.http2 == nil, connection.servedCount > 0, !connection.connection.isQuiet {
                close(connection)
                continue
            }
            return begin(transfer, on: connection)
        }
        if let full, !limits.connectsImmediately {
            full.waiting.append(transfer)
            // (Which sees to how long.)
            sendSoon(full)
            return
        }
        connect(transfer, route ?? transfer.course.route)
    }

    /// Has a connection made, or waits for one: another's that may be shared, or, with as many as a host may have, any.
    private func connect(_ transfer: ParallelTransfer, _ route: Route) {
        if transfer.course.mayBeShared, !limits.connectsImmediately, !unsharedRoutes.contains(route), let job = jobs.first(where: { $0.route == route }) {
            job.waiting.append(transfer)
            return
        }
        if limits.maximumConnectionsPerHost > 0 {
            let count = connections.count { $0.connection.route.hasSameEnd(as: route) } + jobs.count { $0.securing == nil && $0.route.hasSameEnd(as: route) }
            // (An idle one it couldn't use, made with other options, makes room.)
            if count == limits.maximumConnectionsPerHost, let idle = connections.first(where: { $0.isIdle && $0.connection.route.hasSameEnd(as: route) }) {
                close(idle)
            } else if count >= limits.maximumConnectionsPerHost {
                waitingForHost.append(transfer)
                return
            }
        }
        start(ConnectionMaker.Job(transfer, route))
    }

    func start(_ job: ConnectionMaker.Job) {
        job.owner.job = job
        jobs.append(job)
        maker.make(job)
    }

    func place(again transfers: [ParallelTransfer]) {
        for transfer in transfers where transfer.outcome == nil { unplaced.append(transfer) }
    }

    /// A helper is done.
    private func finish(_ job: ConnectionMaker.Job) {
        guard let index = jobs.firstIndex(where: { $0 === job }) else { return }
        jobs.remove(at: index)
        let owner = job.owner
        // (Given up meanwhile, or begun again, the owner has no part in it any more.)
        let isOwned = owner.job === job
        if isOwned {
            owner.job = nil
            owner.info = job.info
            job.record.replay(to: &owner.target)
        }
        if let connection = job.securing { return didSecure(job, connection, isOwned: isOwned) }
        switch job.result {
        // (A handshake that waits for a request, and there's none any more.)
        case let .success(made) where made.isDeferred && !isOwned: break
        case let .success(made):
            let connection = ParallelConnection(made)
            connections.append(connection)
            let slot = Int(made.descriptor)
            if slot >= connectionsByDescriptor.count { connectionsByDescriptor += Array(repeating: nil, count: slot + 1 - connectionsByDescriptor.count) }
            connectionsByDescriptor[slot] = connection
            connection.isReadingWatched = true
            queue.watchReading(made.descriptor, true)
            if made.http3 != nil {
                quicConnections.append(connection)
                sendSoon(connection)
            }
            if !made.isMultiplexed { if !unsharedRoutes.contains(job.route) { unsharedRoutes.append(job.route) } } else { unsharedRoutes.removeAll { $0 == job.route } }
            if isOwned { begin(owner, on: connection) }
            if connection.isSecuring {
                // (Those that may share it wait on.)
                let waiting = made.isMultiplexed ? job.waiting : []
                if !waiting.isEmpty { job.waiting = [] }
                secureEarly(owner, on: connection, waiting: waiting)
            }
        case let .failure(error):
            if !job.waiting.isEmpty, !unsharedRoutes.contains(job.route) { unsharedRoutes.append(job.route) }
            if isOwned { end(owner, .failed(.transfer(error))) }
            if error.code == .timedOut { endLate(job) }
        }
        place(again: job.waiting)
    }

    /// Ends those that waited for a connection that took too long to be made, if their time to connect went by as well; the others don't wait for each other again.
    func endLate(_ job: ConnectionMaker.Job) {
        if !job.waiting.isEmpty, !unsharedRoutes.contains(job.route) { unsharedRoutes.append(job.route) }
        let time = now()
        for transfer in job.waiting {
            let limit = transfer.course.options.connection.connectTimeout
            guard limit > 0, time &- transfer.info.requestStarted >= limit else { continue }
            end(transfer, .failed(.transfer(TransferError(.timedOut, "Connection timed out after \((time &- transfer.info.started) / 1_000_000) milliseconds"))))
        }
    }

    private func begin(_ transfer: ParallelTransfer, on connection: ParallelConnection) {
        transfer.use = connection.hasAnswered ? .kept : connection.servedCount > 0 ? .shared : .new
        let isReused = transfer.use != .new
        connection.servedCount &+= 1
        if isReused || transfer.info.connected == 0 {
            transfer.info.resolved = now()
            transfer.info.connected = transfer.info.resolved
            Client.describeEnds(of: connection.connection, transfer.course.options, &transfer.info)
            transfer.target.didConnect(transfer.info, isReused: true)
        }
        transfer.connection = connection
        transfer.isBodyUnwanted = false
        if connection.lowWaterMark > 1, !connection.isBatchingResponses, connection.connection.tls != nil { stopGathering(on: connection) }
        // (An answer that was complete before its request was has nothing more read after it.)
        watchReading(connection, !connection.isSecuring)
        let framing: RequestFraming
        do throws(TransferError) {
            framing = try transfer.course.prepareRequest(on: connection.connection, isReused: isReused, client, &transfer.reader, handler: &transfer.target, info: &transfer.info)
        } catch {
            transfer.connection = nil
            connection.servedCount &-= 1
            return end(transfer, .failed(.transfer(error)))
        }
        if connection.connection.http3 != nil {
            openHTTP3Stream(for: transfer, framing, on: connection)
        } else if connection.connection.http2 != nil {
            openStream(for: transfer, framing, on: connection)
        } else {
            connection.transfer = transfer
            // (The head goes with the handshake: `secureEarly`.)
            guard !connection.isSecuring else { return transfer.info.expectedUpload = 0 }
            sendRequest(of: transfer, framing, on: connection)
        }
        if transfer.course.writer.authentication != nil { client.clearHead(on: connection.connection) }
        // (A server may have spoken first, and the socket have nothing more to tell.)
        if connection.connection.tunnel != nil, !connection.isLost, connection.connection.hasUnreadSecurely { receive(on: connection) }
    }

    // MARK: Connections

    private func connection(_ descriptor: Int32) -> ParallelConnection? {
        Int(descriptor) < connectionsByDescriptor.count ? connectionsByDescriptor[Int(descriptor)] : nil
    }

    func close(_ connection: ParallelConnection) {
        connection.isLost = true
        // (A new connection may have its descriptor before the next wait.)
        queue.forget(connection.connection.descriptor)
        connectionsByDescriptor[Int(connection.connection.descriptor)] = nil
        connections.removeAll { $0 === connection }
        gatheringConnections.removeAll { $0 === connection }
        guard connection.connection.http3 != nil else { return }
        quicConnections.removeAll { $0 === connection }
        releaseWaiting(for: connection)
    }

    /// Finds places for those that waited for the connection's server to allow more streams.
    func releaseWaiting(for connection: ParallelConnection) {
        unplaced += connection.waiting
        connection.waiting = []
    }

    /// At most as many wait as transfers may run, and a few for those that go from server to server: every other one is an open descriptor for
    /// nothing.
    private func closeIdleConnections() {
        let limit = Swift.max(limits.maximumCount, 5)
        guard connections.count > limit else { return }
        while connections.count(where: { $0.isIdle }) > limit, let oldest = connections.first(where: { $0.isIdle }) { close(oldest) }
    }

    /// The connection is over, with everything on it.
    ///
    /// - Parameter failure: What that means to a transfer.
    func lose(_ connection: ParallelConnection, _ failure: (ParallelTransfer) -> Client.ExchangeFailure) {
        guard !connection.isLost else { return }
        let transfers = connection.transfers
        close(connection)
        for transfer in transfers { end(transfer, .failed(failure(transfer))) }
    }

    func watchWriting(_ connection: ParallelConnection, _ isWanted: Bool) {
        var isWatched = isWanted
        if connection.connection.tunnel != nil {
            connection.awaitsWindow = isWanted && connection.connection.isWaitingForWindow
            if connection.awaitsWindow {
                // The socket has room all the time: it's what comes that tells.
                isWatched = connection.connection.isProxyWaiting
                watchReading(connection, true)
            }
        }
        guard connection.isWritingWatched != isWatched, !connection.isLost else { return }
        connection.isWritingWatched = isWatched
        queue.watchWriting(connection.connection.descriptor, isWatched)
    }

    func watchReading(_ connection: ParallelConnection, _ isWatched: Bool) {
        guard connection.isReadingWatched != isWatched, !connection.isLost else { return }
        connection.isReadingWatched = isWatched
        // (Watched anew, any byte counts.)
        connection.lowWaterMark = 1
        queue.watchReading(connection.connection.descriptor, isWatched)
    }

    // MARK: Batches

    /// While a server sends much over TLS, has the loop told of a batch rather than of each segment, for a moment at most (``ReceiveBatching``).
    private func gather(on connection: ParallelConnection) {
        let socket = connection.connection
        guard !connection.isLost, socket.tls != nil, socket.http3 == nil else { return }
        // (Such a wait for small responses is left as it is until ``gatherResponses(on:)``.)
        let isUndecided = socket.http2 != nil && connection.streamCount >= Self.manyResponses
        if isUndecided { undecidedConnections.append(connection) }
        func stop() { if !isUndecided || !connection.isBatchingResponses { stopGathering(on: connection) } }
        guard connection.isReadingWatched, !connection.isWaitingToSend, connection.bodies.isEmpty, connection.framedBody == nil else { return stop() }
        var expected = 0, assumedRate = 0
        if socket.http2 == nil {
            if let transfer = connection.transfer { (expected, assumedRate) = (Self.stillExpected(transfer), transfer.course.options.assumedReceiveRate) }
        } else if connection.streamCount > 0 {
            for transfer in running where transfer.connection === connection {
                expected &+= Self.stillExpected(transfer)
                assumedRate = transfer.course.options.assumedReceiveRate
            }
        }
        let mark = socket.receiveMark(expecting: expected, assumedRate: assumedRate)
        guard mark > 1 else { return stop() }
        if connection.burstTime == .max { gatheringConnections.append(connection) }
        connection.burstTime = now() &+ ReceiveBatching.longestWait
        connection.isBatchingResponses = false
        setMark(mark, on: connection)
    }

    /// Streams of which a connection must have this many for its small responses to be waited for together.
    private static let manyResponses = 8

    /// Where a server answers many small requests, each response would wake the loop, which sends one request in its place: has it told of a few at once, for a
    /// fifth of a millisecond at most.
    private func gatherResponses(on connection: ParallelConnection) {
        // (A body whose length is known is waited for already.)
        guard !connection.isLost, connection.lowWaterMark == 1 || connection.isBatchingResponses, let tls = connection.connection.tls else { return }
        guard connection.streamCount >= Self.manyResponses, connection.isReadingWatched, !connection.isWaitingToSend, !connection.isWritingWatched, connection.bodies.isEmpty,
              connection.framedBody == nil, !hasPacing, expectingCount == 0, connection.connection.mayBatch else { return stopGathering(on: connection) }
        let mark = connection.responseMark(received: tls.receivedByteCount, now: now())
        guard mark > 1 else { return stopGathering(on: connection) }
        if connection.burstTime == .max { gatheringConnections.append(connection) }
        connection.burstTime = now() &+ connection.responseBatching.longestWait
        connection.isBatchingResponses = true
        setMark(mark, on: connection)
    }

    private static func stillExpected(_ transfer: ParallelTransfer) -> Int {
        transfer.outcome == nil && transfer.pacing == nil && transfer.body == nil ? transfer.info.stillExpected : 0
    }

    private func setMark(_ mark: Int, on connection: ParallelConnection) {
        guard mark != connection.lowWaterMark, connection.isReadingWatched, !connection.isLost else { return }
        connection.lowWaterMark = mark
        queue.watchReading(connection.connection.descriptor, atLeast: mark)
    }

    private func stopGathering(on connection: ParallelConnection) {
        setMark(1, on: connection)
        guard connection.burstTime != .max else { return }
        connection.burstTime = .max
        connection.isBatchingResponses = false
        gatheringConnections.removeAll { $0 === connection }
    }

    /// Those that have waited long enough hear of whatever is there with the next wait.
    private func endGatherings() {
        let time = now()
        // (One that has just had what it waited for is late only because that took a while to use. Whether it waits again is decided at the next turn's start.)
        for connection in gatheringConnections where connection.burstTime <= time && connection.answeredTurn != turnNumber {
            // (At 1 it stopped waiting before that: it was told to read nothing for a while.)
            if connection.lowWaterMark > 1 { connection.didWait(wasFull: false) }
            stopGathering(on: connection)
        }
    }

    /// Has the connection's own messages and requests sent at the turn's end, together.
    func sendSoon(_ connection: ParallelConnection) {
        guard !connection.isWaitingToSend, !connection.isLost, !connection.isSecuring else { return }
        connection.isWaitingToSend = true
        senders.append(connection)
    }

    func receive(on connection: ParallelConnection) {
        guard connection.connection.http3 == nil else { return receiveHTTP3(on: connection) }
        if connection.awaitsWindow {
            connection.connection.receiveWindow()
            resumeSending(on: connection)
            // (A response that's all there: nothing more is read but for the window.)
            if let transfer = connection.transfer, transfer.reader.isDone { return watchReading(connection, connection.awaitsWindow) }
            guard !connection.isLost, connection.isReadingWatched, connection.connection.hasUnreadSecurely else { return }
        }
        // Again only for what TLS holds already (a buffer at most): the socket says itself when there's more in it, once the others had their turn.
        repeat {
            guard connection.connection.http2 == nil ? receiveResponse(on: connection) : receiveStreams(on: connection) else { break }
        } while !connection.isLost && connection.isReadingWatched && connection.connection.hasUnreadSecurely
        gather(on: connection)
        // (The window may have come along with the answer.)
        resumeSending(on: connection)
    }

    /// Goes on with what waited for a proxy's window, if it's open.
    private func resumeSending(on connection: ParallelConnection) {
        guard connection.awaitsWindow, !connection.isLost, !connection.connection.isWaitingForWindow else { return }
        connection.awaitsWindow = false
        continueSending(on: connection)
    }

    /// Sends what waits on a connection of many streams.
    private func send(on connection: ParallelConnection) {
        if connection.connection.http3 != nil { sendHTTP3(on: connection) } else { sendStreams(on: connection) }
    }

    private func continueSending(on connection: ParallelConnection) {
        if connection.connection.isMultiplexed { return send(on: connection) }
        guard let transfer = connection.transfer, transfer.outcome == nil else { return watchWriting(connection, false) }
        sendBody(of: transfer, on: connection)
    }

    // MARK: Bodies' sources

    /// Whether a body's source can be read now; if not, it's waited for.
    func isSourceReady(_ body: OutgoingBody) -> Bool {
        if body.isSourceReady {
            body.isSourceReady = false
            return true
        }
        guard !body.isSourceWatched else { return false }
        let descriptor = body.upload.sourceDescriptor
        if waitUntilReady(descriptor, for: Int16(POLLIN), Deadline(time: 0)) != 0 { return true }
        watchSource(of: body)
        return false
    }

    /// Reads the body's next bytes into its window, which is empty.
    ///
    /// - Returns: `false` when its source is waited for.
    func readWindow(of body: OutgoingBody) throws(SocketFailure) -> Bool {
        if try body.upload.fill(&body.window, isReady: &body.isSourceReady, isRead: &body.isRead) { return true }
        guard isSourceReady(body) else { return false }
        body.isSourceReady = true
        if try body.upload.fill(&body.window, isReady: &body.isSourceReady, isRead: &body.isRead) { return true }
        watchSource(of: body)
        return false
    }

    func watchSource(of body: OutgoingBody) {
        guard !body.isSourceWatched else { return }
        body.isSourceWatched = true
        sources.append((body.upload.sourceDescriptor, body))
        queue.watchReadingOnce(body.upload.sourceDescriptor)
    }

    private func didBecomeReadable(source descriptor: Int32) {
        // (Out of the list first: sending may have it watched again.)
        let ready = sources.filter { $0.descriptor == descriptor }
        sources.removeAll { $0.descriptor == descriptor }
        for (_, body) in ready {
            body.isSourceReady = true
            body.isSourceWatched = false
            guard let transfer = body.transfer, let connection = transfer.connection, transfer.outcome == nil else { continue }
            if connection.connection.isMultiplexed { sendSoon(connection) } else { sendBody(of: transfer, on: connection) }
        }
    }
}

extension ParallelTransfer {
    /// Takes it from the lists of those that wait for a connection, or for a stream on one.
    fileprivate func dequeue(
        from unplaced: inout [ParallelTransfer], _ waitingForHost: inout [ParallelTransfer], _ jobs: [ConnectionMaker.Job], _ quicConnections: [ParallelConnection]
    ) {
        guard connection == nil else { return }
        unplaced.removeAll { $0 === self }
        waitingForHost.removeAll { $0 === self }
        for job in jobs { job.waiting.removeAll { $0 === self } }
        for connection in quicConnections { connection.waiting.removeAll { $0 === self } }
    }

    /// As `dropBody()`, out of the connection's queue too.
    func dropBodyKeepingOrder(on connection: ParallelConnection?) {
        guard let body else { return }
        connection?.bodies.removeAll { $0 === body }
        dropBody()
    }
}
