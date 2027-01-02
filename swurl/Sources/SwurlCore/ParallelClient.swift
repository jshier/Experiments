internal import Bytes
internal import BytesQUIC
internal import BytesSockets
internal import Darwin
internal import HTTP2
internal import HTTP3
internal import HTTPBytes

/// Makes many transfers side by side (`-Z`): several requests on an HTTP/2 or HTTP/3 connection, a connection for each otherwise.
///
/// One thread moves everything, waiting for all sockets at once. Connections are made by helpers (`ConnectionMaker`); redirects, cookies, heads, and what may be asked again are ``Client``'s.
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
    /// Those a full host keeps waiting (`--parallel-max-host`), or the limit on connections being made: those alike together, in the order they came.
    private var waitingForHost: [WaitingGroup] = []
    /// Whether one of those has a place to look at.
    private var hasNewPlaces = false
    /// How often a connection was looked for: for tests.
    package private(set) var placingCount = 0
    /// To be made again, and when.
    private var later: [(time: UInt64, transfer: ParallelTransfer)] = []
    /// Those whose request has ended, one way or the other.
    private var ended: [ParallelTransfer] = []
    /// Whether only some of those were seen to, and what follows them is to be sent before the others.
    private var settlesInGroups = false
    /// How many requests are worth a datagram or two, and the call that sends them.
    private static let groupCount = 25
    /// The two lists' other halves, gone through while more are added.
    private var placing: [ParallelTransfer] = [], settling: [ParallelTransfer] = []
    /// Transfers started by the last ``run(_:)``, tries counted one by one.
    public private(set) var startedCount = 0
    /// The one that's started when there's room.
    private(set) var upcoming: ParallelTransfer?
    private var isStopped = false
    private var nextTick: UInt64 = 0
    /// Whether any has a time limit, which is looked at after every turn.
    package private(set) var hasDeadlines = false
    /// Those made for nobody in this turn: who waits for one is yet to be placed, so they aren't closed for being idle.
    private var newConnections: [ParallelConnection] = []
    /// Whether any is held to a speed, which is looked at in every turn.
    package private(set) var hasPacing = false
    /// When those are looked at that mustn't be too slow; `.max` without any.
    private var slownessTime = UInt64.max
    /// Those waiting for a server's 100 (Continue).
    private var expectingCount = 0

    private(set) var connections: [ParallelConnection] = []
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
    private(set) var jobs: [ConnectionMaker.Job] = []
    package var connectingCount: Int { jobs.count }
    /// Where nobody waits for a connection to share: the server speaks HTTP/1.1, or can't be reached. (The last so many: at another the first is waited for again.)
    private var unsharedRoutes: [Route] = []
    package var unsharedRouteCount: Int { unsharedRoutes.count }
    /// Whether the supply said there may be a transfer later (``ParallelNext/wait``).
    private var isWaitingForSupply = false
    /// Whether the last turn didn't look at the sockets.
    private var hasPassedOver = false
    /// Connections with something to send at the turn's end.
    private var senders: [ParallelConnection] = []
    /// Transfers that were given something from the receive buffer.
    var touched: [ParallelTransfer] = []
    /// Transfers that were held back, and aren't any more.
    private var released: [ParallelTransfer] = [], releasing: [ParallelTransfer] = []
    /// Bodies whose source is waited for.
    private let sources = WatchedBodies()
    /// Those of their sources that said that they have more, once there's one that may.
    private var wakes: BodyWakes?

    /// When a connection is to be looked at for its silence, and after which pause another is made in place of one that's in doubt (ParallelSilence.swift).
    var silenceTime = UInt64.max, connectingPauses: [ConnectingPause] = []

    /// Steps of an upload before the others have theirs.
    static let sendsPerTurn = 8
    private static let tickInterval: UInt64 = 500_000_000
    /// What the time is, for how long a connection has been idle: it goes on while the machine sleeps, after which most of them are gone.
    private let clock: () -> UInt64

    /// - Parameter client: Its cookies are read and kept; its connections aren't used.
    /// - Returns: `nil` when the process has no descriptor left.
    public convenience init?(_ client: Client, _ limits: ParallelLimits) { self.init(client, limits) { SessionStore.time } }

    /// - Parameter clock: What the time is, for a test that sets it.
    package init?(_ client: Client, _ limits: ParallelLimits, clock: @escaping () -> UInt64) {
        guard let queue = EventQueue() else { return nil }
        self.client = client
        self.limits = limits
        self.clock = clock
        maker = ConnectionMaker(waking: queue.waker, client.context, bodyWindow: limits.bodyWindow)
        self.queue = queue
    }

    deinit {
        // (A line has the queue woken, which is closed now.)
        for connection in quicConnections { connection.connection.line?.waitInThread() }
        // (A handshake may take minutes, and its thread and socket with it. A command's can't be ended, and go with the process.)
        for job in jobs { job.abort?.abort() }
        wakes?.close()
        maker.close()
    }

    /// What has the loop's wait end, and its supply asked (``ParallelSupply/didWake()``). Not to be used once the client is gone.
    var waker: EventQueue.Waker { queue.waker }

    // MARK: The loop

    // (What a command never needs, or rarely, is kept out of line: inlined into the turns, it cost each request over HTTP/3 some 500 instructions.)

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
                if running.isEmpty, later.isEmpty, !isWaitingForSupply { return }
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
        if limits.bodyWindow > 0, !released.isEmpty { goOnWithReleased() }
        if !later.isEmpty {
            let time = now()
            while running.count < limits.maximumCount, let index = later.firstIndex(where: { $0.time <= time }) { start(later.remove(at: index).transfer) }
        }
        while running.count < limits.maximumCount || limits.bodyWindow > 0 && startsBesideHeldBack, let transfer = upcoming {
            upcoming = nil
            start(transfer)
            // (Before anything is sent, as curl: a command line that can't go on ends here.)
            prepareNext()
            guard !isStopped else { return }
        }
        if limits.maximumIdleAge > 0 { closeOldConnections() }
        // (Placing one may add to either.)
        while hasNewPlaces || !unplaced.isEmpty {
            if hasNewPlaces { placeWaiting() }
            swap(&unplaced, &placing)
            placingCount &+= placing.count
            for transfer in placing { if let obstacle = place(transfer) { wait(transfer, for: obstacle) } }
            placing.removeAll(keepingCapacity: true)
        }
        // (Those they were made for have had the choice.)
        if !newConnections.isEmpty {
            newConnections.removeAll(keepingCapacity: true)
            closeIdleConnections()
        }
        // (QUIC always has something to say, if only that something came: it says it along with the requests that follow those that ended.)
        if !quicConnections.isEmpty, !ended.isEmpty, !settlesInGroups { return }
        while let connection = senders.popLast() {
            connection.isWaitingToSend = false
            if !connection.isLost { send(on: connection) }
        }
    }

    /// Whether there's room for one more but for those that are held back: they may stay for long, and wait for one that comes later.
    @inline(never) private var startsBesideHeldBack: Bool { upcoming != nil && running.count(where: { !$0.isHeldBack }) < limits.maximumCount }

    private func prepareNext() {
        switch supply.nextTransfer() {
        case let .transfer(transfer): upcoming = transfer
        case .none: upcoming = nil
        case .wait:
            upcoming = nil
            isWaitingForSupply = true
        case .stop: stop { transfer in self.supply.didAbandon(transfer) }
        }
    }

    private func start(_ transfer: ParallelTransfer) {
        startedCount &+= 1
        transfer.index = running.count
        running.append(transfer)
        do throws(TransferError) {
            try transfer.start()
            if let supplied = transfer.course.writer.supplied {
                wakes = wakes ?? BodyWakes(waking: queue.waker)
                try supplied.attach(to: wakes)
            }
        } catch { return end(transfer, .failed(.transfer(error))) }
        if !transfer.course.deadline.isNone { hasDeadlines = true }
        if transfer.pacing != nil {
            if transfer.isPaced { hasPacing = true }
            if transfer.course.options.pacing.endsSlowOnes { slownessTime = Swift.min(slownessTime, now() &+ 1_000_000_000) }
        }
        unplaced.append(transfer)
    }

    /// Waits for something to happen, and sees to it.
    private func turn() {
        // (Before all that depends on what's under way: tasks on this thread leave their next requests here. Those need no look at the sockets before they're made; but every other time
        // there's one, whatever they leave.)
        // (From here to the wait nothing may resume a task, or let go of what's a task's: what that leaves is looked for here, and wakes nobody.)
        var isWoken = limits.bodyWindow > 0 && supply.willWait()
        if isWoken, !hasPassedOver {
            hasPassedOver = true
            return askSupply()
        }
        hasPassedOver = false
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
            hasPacing = false
            for transfer in running where transfer.course.options.pacing.holdsBack {
                hasPacing = true
                if transfer.connection != nil, let time = transfer.resumeTime { deadline = deadline.earlier(Deadline(time: time)) }
            }
        }
        if slownessTime != .max { deadline = deadline.earlier(Deadline(time: slownessTime)) }
        if limits.maximumIdleAge > 0 { deadline = deadline.earlier(idleDeadline) }
        for connection in quicConnections { deadline = deadline.earlier(Deadline(time: connection.wakeTime)) }
        if limits.silence != nil { deadline = deadline.earlier(Deadline(time: silenceTime)) }
        for connection in gatheringConnections { deadline = deadline.earlier(Deadline(time: connection.burstTime)) }
        if hasDeadlines || expectingCount > 0 {
            hasDeadlines = false
            for transfer in running {
                if !transfer.course.deadline.isNone { hasDeadlines = true }
                // (Those whose connection is being made hear from there.)
                guard transfer.job == nil else { continue }
                deadline = deadline.earlier(transfer.course.deadline)
                if case let .awaitingContinue(time) = transfer.sending { deadline = deadline.earlier(Deadline(time: time)) }
            }
        }
        if limits.bodyWindow > 0 || limits.hasSupplyTimes { deadline = deadline.earlier(Deadline(time: released.isEmpty ? supply.wakeTime : 0)) }
        if isWoken { deadline = Deadline(time: 0) }
        let count = queue.wait(until: deadline)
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
            // (A line tells once that there's something, until all is taken: that's never passed over.)
            for connection in quicConnections {
                let hasNews = connection.isReadingWatched && connection.connection.line?.hasNews ?? false
                if hasNews || !connection.isWaitingToSend && connection.wakeTime <= time { receiveHTTP3(on: connection, isReadable: hasNews) }
            }
        }
        if !gatheringConnections.isEmpty { endGatherings() }
        // New connections last: one of theirs may have the descriptor of one closed above, which events may still have named.
        if isWoken {
            for job in maker.takeMade() { finish(job) }
            askSupply()
            guard !isStopped else { return }
            if let wakes { didWake(wakes.take()) }
        }
        if limits.bodyWindow > 0 || limits.hasSupplyTimes, supply.wakeTime != .max, supply.wakeTime <= now() { supply.isTime() }
        if hasDeadlines || expectingCount > 0 { checkTimes() }
        if hasPacing { checkSpeeds() }
        if slownessTime != .max { checkSlowness() }
        if let silence = limits.silence, silenceTime != .max { lookAtSilence(silence) }
    }

    /// The supply may have something new, and did have nothing if it was asked for the next.
    private func askSupply() {
        supply.didWake()
        if isWaitingForSupply {
            isWaitingForSupply = false
            prepareNext()
        }
    }

    /// Something came from a connection's server.
    func didHear(on connection: ParallelConnection) {
        connection.hasHeard = true
        // (None may be looked at any more: whoever was asked for a sign as often as is allowed, and has everything, isn't. But now there's something new to go by, and what
        // this end answers may never arrive. Over HTTP/1.1 it answers nothing.)
        if silenceTime == .max, let silence = limits.silence, connection.connection.isMultiplexed { silenceTime = now() &+ silence.shortestInterval }
        if connection.isInDoubt { endDoubt(of: connection) }
    }

    /// Has a transfer do nothing for as long as it's been too fast.
    func pace(_ transfer: ParallelTransfer, on connection: ParallelConnection) {
        guard let pacing = transfer.pacing, pacing.options.holdsBack, transfer.outcome == nil, transfer.resumeTime == nil else { return }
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

    /// Ends what ``ParallelTransfer/holdBack()`` began: its handler is done with all it was given. (At the loop's next step, so that a handler may say it of another.)
    package func goOn(with transfer: ParallelTransfer) {
        precondition(limits.bodyWindow > 0, "nothing is held back without a window for it")
        guard transfer.isHeldBack else { return }
        transfer.isHeldBack = false
        // (The server was kept waiting: that wasn't slowness of its own.)
        if transfer.pacing != nil { transfer.pacing!.leaveOut(now() &- transfer.heldSince) }
        released.append(transfer)
    }

    /// (Without a window for it, nothing is, and a command's transfers aren't looked at for it.)
    func isHeldBack(_ transfer: ParallelTransfer?) -> Bool { limits.bodyWindow > 0 && transfer?.isHeldBack == true }

    /// Whether nothing on a connection ends unless somebody reads.
    @inline(never) func isAllHeldBack(_ connection: ParallelConnection) -> Bool { limits.bodyWindow > 0 && !connection.isIdle && !connection.hasOneNotHeldBack }

    /// Notes that a connection's transfer is held back now: its host may have another, over HTTP/1.1, and over HTTP/3, with all of them held back, those that waited for a stream.
    @inline(never) func didHoldBack(on connection: ParallelConnection) {
        if connection.connection.http3 == nil { return didFreePlace(on: connection) }
        if !connection.waiting.isEmpty, isAllHeldBack(connection) { releaseWaiting(for: connection) }
    }

    /// (Those that are released meanwhile have their turn after the others.)
    private func goOnWithReleased() {
        // (Two arrays in turn: a body that's read fast is held back and released for every piece of it.)
        swap(&released, &releasing)
        defer { releasing.removeAll(keepingCapacity: true) }
        for transfer in releasing where !transfer.isHeldBack && transfer.outcome == nil {
            guard let connection = transfer.connection, !connection.isLost else { continue }
            if connection.connection.http3 != nil {
                resumeHTTP3(transfer, on: connection)
            } else if let http2 = connection.connection.http2 {
                tellConsumed(transfer, http2)
                if http2.connection.hasOutput { sendSoon(connection) }
            } else if connection.isPaused {
                transfer.wasReading = !transfer.reader.isDone
            } else if !transfer.reader.isDone, !connection.isSecuring {
                watchReading(connection, true)
                // (What TLS holds already wakes nobody: its goodbye, which came with the last bytes of a body without a length, from a server that leaves the
                // connection open. No whole record: ``Connection/received`` has room for all the ciphertext there may be.)
                if connection.connection.hasUnreadSecurely { receive(on: connection) }
            }
        }
    }

    /// Ends those that have been too slow. All of them are looked at for it, so that's once a second: that's how often a speed is taken, too.
    @inline(never) private func checkSlowness() {
        let time = now()
        guard time >= slownessTime else { return }
        slownessTime = .max
        for transfer in running where transfer.course.options.pacing.endsSlowOnes && transfer.outcome == nil {
            slownessTime = time &+ 1_000_000_000
            // (Without a connection there's no speed to look at, as in curl.)
            guard transfer.connection != nil, !transfer.isHeldBack, transfer.pacing != nil else { continue }
            if transfer.pacing!.isTooSlow(byteCount: transfer.info.downloaded &+ uploadedByteCount(of: transfer), now: time) { end(transfer, .failed(.transfer(transfer.pacing!.slownessError))) }
        }
    }

    /// How much of its request has gone out, for its speed. As curl counts, that's what was handed on, to the system or to QUIC, which may hold a small upload whole and take minutes over it.
    /// So for a client that watches what arrives, it's what has.
    private func uploadedByteCount(of transfer: ParallelTransfer) -> Int {
        guard limits.silence != nil, let connection = transfer.connection else { return transfer.info.uploaded }
        if let http3 = connection.connection.http3 { return transfer.pacing!.arrival.didArrive(transfer.quicStream.flatMap { http3.session.quic.acknowledgedByteCount(of: $0) }) }
        let sent = connection.connection.sentByteCount, unacknowledged = TransmissionState(of: connection.connection.descriptor)?.unacknowledgedByteCount ?? 0
        return transfer.pacing!.arrival.didArrive(sent &- unacknowledged, of: sent, uploaded: transfer.info.uploaded,
                                                  isAllGone: connection.connection.isMultiplexed && !connection.unsaid.contains { $0 === transfer })
    }

    private func checkSpeeds() {
        let time = now()
        for transfer in running where transfer.isPaced && transfer.outcome == nil && transfer.connection != nil {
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
                dequeue(transfer)
                end(transfer, .failed(transfer.connection == nil
                        ? .transfer(.connectionTimedOut(since: transfer.info.started, at: time))
                        : .socket(.timedOut)))
                if limits.endsUnwantedConnecting { abortUnwantedJobs() }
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
    ///
    /// With HTTP/3 a group at a time, and the requests that follow it leave before the next: all of them together would have the server wait for us, and then us for the server
    /// (100 at a time over the loopback interface: a quarter less time at the median, whether 4 or 25 at once; RESULTS.md, 2026-12-28).
    private func settle() {
        settlesInGroups = !quicConnections.isEmpty && ended.count >= 2 * Self.groupCount
        if settlesInGroups {
            settling.append(contentsOf: ended[..<Self.groupCount])
            ended.removeSubrange(..<Self.groupCount)
            for transfer in settling where !isStopped { settle(transfer) }
            return settling.removeAll(keepingCapacity: true)
        }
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
        endSending(transfer)
        do throws(TransferError) {
            switch outcome {
            case let .failed(failure):
                // A server that takes only so many requests on a connection refuses the streams after them, which says nothing against those: they aren't counted.
                // (A connection's first is, and so are those refused by one that goes on: there's an end to it.)
                let isCounted = transfer.isFirstStream || connection?.connection.isSpent != true, resends = transfer.resends
                if case .unprocessed = failure { transfer.info.wasLeftUndone() }
                leave(transfer, connection, keeps: false, isWhole: false)
                // (Cookies that came before the failure are kept all the same.)
                if transfer.reader.finalStatus > 0 { storeCookies(of: transfer) }
                // (One that was silent may have been given the request, and only its answer be lost: not every request is made again then, as it is for curl on a kept connection.)
                let use = transfer.use == .kept && transfer.wasDoubted ? .shared : transfer.use
                try client.resend(after: failure, transfer.course.options, transfer.course.writer, on: use, consumedStream: transfer.consumedStream, &transfer.resends,
                                  transfer.reader, transfer.info)
                if case .unprocessed = failure, !isCounted { transfer.resends = resends }
                transfer.restartPacing()
                return try repeatOrFollow(transfer)
            case .refusedExpectation:
                connection?.hasAnswered = true
                transfer.info.ended = now()
                storeCookies(of: transfer)
                leave(transfer, connection, keeps: transfer.reader.isPersistent && connection.map { !$0.connection.isSpent } ?? false)
                try transfer.course.writer.checkBodyIsWhole(consumedStream: transfer.consumedStream)
                transfer.course.writer.omitsExpect = true
                transfer.restartPacing()
                return try repeatOrFollow(transfer)
            case .complete: break
            }
            transfer.info.ended = now()
            connection?.hasAnswered = true
            storeCookies(of: transfer)
            let keeps = transfer.reader.isPersistent && connection.map { !$0.connection.isSpent } ?? false
            if transfer.reader.isTooEarly {
                // RFC 8470 §5.2: 425, the same again after the handshake.
                leave(transfer, connection, keeps: keeps)
                try transfer.course.writer.checkBodyIsWhole(consumedStream: transfer.consumedStream)
                transfer.restartPacing()
                return try repeatOrFollow(transfer)
            }
            transfer.target.didFinish(transfer.info, keepsConnection: keeps)
            leave(transfer, connection, keeps: keeps, isWhole: !hasBody)
            if try transfer.course.follow(transfer.reader.location, consumedStream: transfer.consumedStream, handler: &transfer.target, info: &transfer.info) {
                transfer.beginHop()
                return try repeatOrFollow(transfer)
            }
            finish(transfer, nil)
        } catch { finish(transfer, error) }
    }

    /// Has a transfer's next request made, unless it was cancelled during the last one's response.
    @inline(never) private func repeatOrFollow(_ transfer: ParallelTransfer) throws(TransferError) {
        guard !transfer.isCancelled else { throw .cancelled }
        unplaced.append(transfer)
    }

    /// Ends a transfer nobody wants any more, wherever it is: its stream is reset, or its connection closed, and one that's being made for it alone isn't made any further.
    /// A response that's all there stands, but nothing follows it. Not for a handler, nor while the supply is asked for the next: for ``ParallelSupply/didWake()``.
    ///
    /// - Returns: `false` if it hasn't started: the supply doesn't hear of it any more.
    func cancel(_ transfer: ParallelTransfer) -> Bool {
        guard transfer !== upcoming else {
            prepareNext()
            return false
        }
        transfer.isCancelled = true
        guard transfer.index >= 0, transfer.outcome == nil else { return true }
        dequeue(transfer)
        end(transfer, .failed(.transfer(.cancelled)))
        abortUnwantedJobs()
        return true
    }

    /// Connections being made for transfers that are over, and for nobody else, aren't made any further.
    private func abortUnwantedJobs() {
        for job in jobs where job.abort != nil && !job.isUnwanted && !job.isForNobody && job.waiting.isEmpty && job.owner.job !== job {
            job.isUnwanted = true
            job.abort!.abort()
            // (Its host has a place more at once; the thread is one of those that make connections until it's done.)
            didFreePlace(at: job.route)
        }
    }

    /// Once for each response: by its end somebody may have taken them out of the jar again, or another answer have set others.
    func storeCookies(of transfer: ParallelTransfer) {
        guard client.jar != nil, !transfer.reader.cookies.isEmpty else { return }
        defer { transfer.reader.cookies.removeAll(keepingCapacity: true) }
        client.storeCookies(transfer.reader.cookies, from: transfer.course.current, transfer.course.options, transfer.course.hop, transfer.course.writer.trust)
    }

    /// Ends a transfer's sending, wherever it is: before it leaves its connection, whatever comes then.
    func endSending(_ transfer: ParallelTransfer) {
        transfer.dropBodyKeepingOrder(on: transfer.connection)
        setSending(transfer, .done)
    }

    /// Takes a transfer from its connection, which goes on, waits for another, or is closed.
    ///
    /// - Parameter isWhole: Whether the request is all out, and its response there.
    /// - Precondition: Its sending was ended (``endSending(_:)``): whatever is left of it isn't the next connection's.
    func leave(_ transfer: ParallelTransfer, _ connection: ParallelConnection?, keeps: Bool, isWhole: Bool = true) {
        assert(transfer.body == nil, "it still sends")
        transfer.connection = nil
        guard let connection else { return }
        if let http3 = connection.connection.http3 {
            leaveHTTP3Stream(of: transfer, on: connection, isWhole: isWhole)
            if connection.isIdle, http3.connection.isClosingOrFailed {
                connection.connection.socketKeeper = nil
                close(connection)
            }
            // (It was perhaps the last that would have made room without a reader.)
            if !connection.waiting.isEmpty, isAllHeldBack(connection) { releaseWaiting(for: connection) }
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
        if connection.isIdle, !connection.isLost {
            if connection.connection.http3 == nil { connection.connection.finishReceiving() }
            if limits.countsIdleTime { connection.idleSince = clock() }
        }
        // (Nobody is on it any more who would hear that it's dead.)
        if connection.isInDoubt, connection.isIdle, !connection.isLost { close(connection) }
        didFreePlace(on: connection)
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
        case .done: transfer.course.writer.supplied?.end()
        case let .again(delay):
            transfer.info.retryCount &+= 1
            later.append((now() &+ delay, transfer))
        case .stop:
            transfer.course.writer.supplied?.end()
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
        (running, unplaced, waitingForHost, later, ended, senders, released) = ([], [], [], [], [], [], [])
        for job in jobs { job.waiting = [] }
        for connection in quicConnections { connection.waiting = [] }
        for transfer in transfers {
            transfer.dropBody()
            transfer.connection = nil
            transfer.job = nil
            transfer.info.ended = now()
            end(transfer)
            transfer.course.writer.supplied?.end()
        }
        for transfer in waiting {
            supply.didAbandon(transfer)
            transfer.course.writer.supplied?.end()
        }
        for connection in connections { close(connection) }
    }

    // MARK: Places

    /// Why a transfer has no connection yet, nor waits for a certain one.
    private enum Obstacle {
        /// Its host has as many as it may.
        case fullHost
        /// As many are being made as may be.
        case fullHelpers
    }

    /// Transfers that wait for a place, and have the same way to one: when the first finds none, neither do the others.
    private struct WaitingGroup {
        let route: Route, terms: ConnectionOptions.Terms, isAlone: Bool, mayBeShared: Bool
        var transfers: [ParallelTransfer]
        /// Whether it waits for fewer connections to be made, not only for its host.
        var awaitsHelpers: Bool
        /// Whether something has changed at its host since it was looked at.
        var hasNewPlace = false
    }

    /// Takes a transfer from the lists of those that wait for a connection, or for a stream on one.
    private func dequeue(_ transfer: ParallelTransfer) {
        guard transfer.connection == nil else { return }
        unplaced.removeAll { $0 === transfer }
        for index in waitingForHost.indices.reversed() {
            waitingForHost[index].transfers.removeAll { $0 === transfer }
            if waitingForHost[index].transfers.isEmpty { waitingForHost.remove(at: index) }
        }
        for job in jobs { job.waiting.removeAll { $0 === transfer } }
        for connection in quicConnections { connection.waiting.removeAll { $0 === transfer } }
    }

    /// Notes that a connection to where this leads has gone, or has room for more. (Every way to a place comes by here: nobody looks for one otherwise.)
    private func didFreePlace(at route: Route) {
        guard !waitingForHost.isEmpty else { return }
        for index in waitingForHost.indices where waitingForHost[index].route.hasSameEnd(as: route) {
            waitingForHost[index].hasNewPlace = true
            hasNewPlaces = true
        }
    }

    /// (Not the route from the callers: having one in hand counts each of its arrays. And without a limit nobody ever waits for one.)
    func didFreePlace(on connection: ParallelConnection) {
        if limits.maximumConnectionsPerHost > 0 || limits.maximumConnecting > 0, !waitingForHost.isEmpty { didFreePlace(at: connection.connection.route) }
    }

    var hasHelper: Bool { limits.maximumConnecting == 0 || jobs.count < limits.maximumConnecting }

    /// Finds places for those that waited, as far as there are any.
    private func placeWaiting() {
        hasNewPlaces = false
        var index = 0
        while index < waitingForHost.count {
            guard waitingForHost[index].hasNewPlace || waitingForHost[index].awaitsHelpers && hasHelper else {
                index += 1
                continue
            }
            waitingForHost[index].hasNewPlace = false
            var count = 0
            while count < waitingForHost[index].transfers.count {
                placingCount &+= 1
                if let obstacle = place(waitingForHost[index].transfers[count]) {
                    waitingForHost[index].awaitsHelpers = obstacle == .fullHelpers
                    break
                }
                count += 1
            }
            waitingForHost[index].transfers.removeFirst(count)
            if waitingForHost[index].transfers.isEmpty { waitingForHost.remove(at: index) } else { index += 1 }
        }
    }

    private func wait(_ transfer: ParallelTransfer, for obstacle: Obstacle) {
        let route = transfer.course.route, isAlone = transfer.course.isAlone, mayBeShared = transfer.course.mayBeShared, terms = transfer.course.options.connection.terms
        if let index = waitingForHost.firstIndex(where: { $0.isAlone == isAlone && $0.mayBeShared == mayBeShared && $0.terms == terms && $0.route == route }) {
            waitingForHost[index].transfers.append(transfer)
        } else {
            waitingForHost.append(WaitingGroup(route: route, terms: terms, isAlone: isAlone, mayBeShared: mayBeShared, transfers: [transfer], awaitsHelpers: obstacle == .fullHelpers))
        }
    }

    /// Finds a connection for a transfer's next request, or has one made, by curl's rules.
    ///
    /// - Returns: What's in its way, or `nil` when it's been seen to.
    private func place(_ transfer: ParallelTransfer) -> Obstacle? {
        guard transfer.outcome == nil else { return nil }
        // Direct ones, nearly all, need no route made to find their connection.
        let route = transfer.course.hop.isDirect ? nil : transfer.course.route
        /// One whose server allows no more streams just now.
        var full: ParallelConnection?
        for connection in connections where connection.hasRoom && (!transfer.course.isAlone || connection.isIdle) || connection.connection.http3 != nil {
            guard transfer.course.isServed(by: connection.connection, route) else { continue }
            if let http3 = connection.connection.http3 {
                // (One that has waited may be over.)
                if connection.isIdle, connection.servedCount > 0, !http3.session.isUpToDate { receiveHTTP3(on: connection) }
                if !connection.hasRoom {
                    if connection.awaitsStreams, !isAllHeldBack(connection) { full = full ?? connection }
                    continue
                }
            } else if connection.connection.http2 == nil, connection.servedCount > 0, !connection.connection.isQuiet {
                close(connection)
                continue
            }
            begin(transfer, on: connection)
            return nil
        }
        if let full, !limits.connectsImmediately {
            full.waiting.append(transfer)
            // (Which sees to how long.)
            sendSoon(full)
            return nil
        }
        return connect(transfer, route ?? transfer.course.route)
    }

    /// Has a connection made, or waits for one: another's that may be shared, or, with as many as a host may have, any.
    private func connect(_ transfer: ParallelTransfer, _ route: Route) -> Obstacle? {
        let mayShare = transfer.course.mayBeShared && !unsharedRoutes.contains(route), terms = transfer.course.options.connection.terms
        // (One that's made for nobody is anybody's: the first who comes has it for sure, whatever the protocol.)
        if !limits.connectsImmediately, let job = jobs.first(where: { !$0.isUnwanted && (mayShare || $0.isForNobody && $0.waiting.isEmpty) && $0.route == route && terms.areMet(by: $0.options.connection.terms) }) {
            job.waiting.append(transfer)
            return nil
        }
        // (First: nothing is closed to make room for one that can't be made yet.)
        guard hasHelper else { return .fullHelpers }
        if limits.maximumConnectionsPerHost > 0 {
            var count = connectionCount(to: route)
            // (Idle ones it couldn't use, made with other options, make room: more than one, if some were held back and didn't count.)
            while count >= limits.maximumConnectionsPerHost, let idle = connections.first(where: { $0.isIdle && $0.connection.route.hasSameEnd(as: route) }) {
                close(idle)
                count -= 1
            }
            if count >= limits.maximumConnectionsPerHost { return .fullHost }
        }
        start(ConnectionMaker.Job(transfer, route, connectionNumber: client.takeConnectionNumber()))
        return nil
    }

    /// How many a host has, by what's allowed (``ParallelLimits/maximumConnectionsPerHost``).
    func connectionCount(to route: Route) -> Int {
        // (Nor those a transfer has for itself while it's held back, or that may be dead.)
        connections.count { !$0.isInDoubt && !isHeldBack($0.transfer) && $0.connection.route.hasSameEnd(as: route) }
            + jobs.count { $0.securing == nil && !$0.isUnwanted && $0.route.hasSameEnd(as: route) }
    }

    func start(_ job: ConnectionMaker.Job) {
        // (Nobody would undo that, once the client has gone.)
        if !job.isForNobody { job.owner.job = job }
        if limits.endsUnwantedConnecting, job.securing == nil { job.abort = HandshakeAbort() }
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
        defer {
            didFreePlace(at: job.route)
            if limits.maximumConnecting > 0, !waitingForHost.isEmpty { hasNewPlaces = true }
        }
        // (Made or not, its socket has been shut down.)
        if job.isUnwanted { return }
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
            if let line = made.line, !watch(line) {
                if isOwned { end(owner, .failed(.transfer(.unwatchable(errno)))) }
                break
            }
            if limits.countsIdleTime { connection.idleSince = clock() }
            connections.append(connection)
            connection.isReadingWatched = true
            if made.line == nil {
                let slot = Int(made.descriptor)
                if slot >= connectionsByDescriptor.count { connectionsByDescriptor += Array(repeating: nil, count: slot + 1 - connectionsByDescriptor.count) }
                connectionsByDescriptor[slot] = connection
                queue.watchReading(made.descriptor, true)
            }
            if made.http3 != nil {
                quicConnections.append(connection)
                sendSoon(connection)
            }
            if made.isMultiplexed { unsharedRoutes.removeAll { $0 == job.route } } else { noteUnshared(job.route) }
            // (First: it's the owner's, and those that come from others find it taken.)
            if isOwned { begin(owner, on: connection) } else { newConnections.append(connection) }
            if let silence = limits.silence, !connection.isSecuring { didConnect(to: job.route, true, silence) }
            if connection.isSecuring {
                // (Those that may share it wait on.)
                let waiting = made.isMultiplexed ? job.waiting : []
                if !waiting.isEmpty { job.waiting = [] }
                secureEarly(owner, on: connection, waiting: waiting)
            }
        case let .failure(error):
            if !job.waiting.isEmpty { noteUnshared(job.route) }
            if isOwned { end(owner, .failed(.transfer(error))) }
            if error.code == .timedOut { endLate(job) }
            if let silence = limits.silence { didConnect(to: job.route, false, silence) }
        }
        place(again: job.waiting)
    }

    /// Ends those that waited for a connection that took too long to be made, if their time to connect went by as well; the others don't wait for each other again.
    func endLate(_ job: ConnectionMaker.Job) {
        if !job.waiting.isEmpty { noteUnshared(job.route) }
        let time = now()
        for transfer in job.waiting {
            guard time >= Deadline.limit(transfer.course.options.connection.connectTimeout, from: transfer.info.requestStarted).time else { continue }
            end(transfer, .failed(.transfer(.connectionTimedOut(since: transfer.info.started, at: time))))
        }
    }

    private func noteUnshared(_ route: Route) {
        guard !unsharedRoutes.contains(route) else { return }
        if unsharedRoutes.count >= limits.maximumUnsharedRouteCount { unsharedRoutes.removeFirst() }
        unsharedRoutes.append(route)
    }

    private func begin(_ transfer: ParallelTransfer, on connection: ParallelConnection) {
        transfer.use = connection.hasAnswered ? .kept : connection.servedCount > 0 ? .shared : .new
        let isReused = transfer.use != .new
        transfer.wasDoubted = false
        if let silence = limits.silence { watchSilence(of: connection, silence) }
        connection.servedCount &+= 1
        // (Its own is the one its job noted. Another may be unused too: prepared, or made for a request that has gone. An earlier hop's number isn't this one's.)
        let isItsOwn = !isReused && transfer.info.connected != 0 && transfer.info.connectionNumber == connection.connection.number
        transfer.info.isConnectionReused = !isItsOwn
        if !isItsOwn {
            transfer.info.resolved = now()
            transfer.info.connected = transfer.info.resolved
            Client.describeEnds(of: connection.connection, transfer.course.options, transfer.course.hop, &transfer.info)
            transfer.target.didConnect(transfer.info, isReused: true)
        }
        transfer.connection = connection
        transfer.isBodyUnwanted = false
        if limits.bodyWindow > 0 { (transfer.isHeldBack, transfer.untoldByteCount) = (false, 0) }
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
        if transfer.course.writer.hasCredentials { client.clearHead(on: connection.connection) }
        // (A server may have spoken first, and the socket have nothing more to tell.)
        if connection.connection.tunnel != nil, !connection.isLost, connection.connection.hasUnreadSecurely { receive(on: connection) }
    }

    // MARK: Connections

    private func connection(_ descriptor: Int32) -> ParallelConnection? {
        Int(descriptor) < connectionsByDescriptor.count ? connectionsByDescriptor[Int(descriptor)] : nil
    }

    func close(_ connection: ParallelConnection) {
        connection.isLost = true
        if let line = connection.connection.line { line.waitInThread() } else {
            // (A new connection may have its descriptor before the next wait.)
            queue.forget(connection.connection.descriptor)
            // (Closing ends what's watched, but whoever has this one next keeps it open.)
            if connection.connection.socketKeeper != nil { queue.release(connection.connection.descriptor) }
            connectionsByDescriptor[Int(connection.connection.descriptor)] = nil
        }
        connections.removeAll { $0 === connection }
        gatheringConnections.removeAll { $0 === connection }
        didFreePlace(on: connection)
        guard connection.connection.http3 != nil else { return }
        quicConnections.removeAll { $0 === connection }
        releaseWaiting(for: connection)
    }

    /// Finds places for those that waited for the connection's server to allow more streams.
    func releaseWaiting(for connection: ParallelConnection) {
        unplaced += connection.waiting
        connection.waiting = []
        didFreePlace(on: connection)
    }

    /// At most as many wait as transfers may run, and a few for those that go from server to server, unless a limit says otherwise: every other one is an open
    /// descriptor for nothing. The one that has waited longest goes, where that's known.
    private func closeIdleConnections() {
        let limit = limits.maximumIdleCount ?? Swift.max(limits.maximumCount, 5)
        guard connections.count > limit else { return }
        while connections.count(where: { $0.isIdle }) > limit,
              let oldest = connections.lazy.filter({ connection in connection.isIdle && !self.newConnections.contains { $0 === connection } }).min(by: { $0.idleSince < $1.idleSince }) { close(oldest) }
    }

    /// Closes those that have been idle for too long.
    private func closeOldConnections() {
        let time = clock()
        for connection in connections where connection.isIdle {
            // (QUIC's own clock stands still while the machine sleeps; its server's doesn't.)
            let age = Swift.min(limits.maximumIdleAge, connection.connection.http3?.session.quic.idleTimeout ?? .max)
            if time >= connection.idleSince &+ age { close(connection) }
        }
    }

    /// When the next one will have been.
    private var idleDeadline: Deadline {
        guard let since = connections.lazy.filter(\.isIdle).map(\.idleSince).min() else { return .none }
        let end = since &+ limits.maximumIdleAge, time = clock()
        return Deadline(after: end > time ? end &- time : 0, from: now())
    }

    /// The connection is over, with everything on it.
    ///
    /// - Parameter failure: What that means to a transfer.
    func lose(_ connection: ParallelConnection, _ failure: (ParallelTransfer) -> Client.ExchangeFailure) {
        guard !connection.isLost else { return }
        let transfers = connection.transfers
        connection.connection.socketKeeper = nil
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
            } else if isHeldBack(connection.transfer) {
                watchReading(connection, false)
            }
        }
        guard connection.isWritingWatched != isWatched, !connection.isLost else { return }
        connection.isWritingWatched = isWatched
        // (One of many tries again in a while: ``QUICSession/nextTime(keepsAlive:)``.)
        guard connection.connection.line == nil else { return }
        queue.watchWriting(connection.connection.descriptor, isWatched)
    }

    func watchReading(_ connection: ParallelConnection, _ isWanted: Bool) {
        // (Without streams, one that's held back leaves its bytes where they are; but a proxy's window comes by the same way.)
        let isWatched = isWanted && (!isHeldBack(connection.transfer) || connection.awaitsWindow)
        guard connection.isReadingWatched != isWatched, !connection.isLost else { return }
        connection.isReadingWatched = isWatched
        // (Watched anew, any byte counts.)
        connection.lowWaterMark = 1
        if let line = connection.connection.line {
            // (A helper's thread waits for it itself. If it can't be watched again, its times still come.)
            if isWatched { _ = watch(line) } else { line.waitInThread() }
            return
        }
        queue.watchReading(connection.connection.descriptor, isWatched)
    }

    /// Has the loop woken when something comes on a line.
    private func watch(_ line: SocketLine) -> Bool {
        line.wait { [waker] in waker.wake() }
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
            if let transfer = connection.transfer { (expected, assumedRate) = (stillExpected(transfer), transfer.course.options.assumedReceiveRate) }
        } else if connection.streamCount > 0 {
            for transfer in running where transfer.connection === connection {
                expected &+= stillExpected(transfer)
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

    private func stillExpected(_ transfer: ParallelTransfer) -> Int {
        transfer.outcome == nil && !transfer.isPaced && transfer.body == nil && !isHeldBack(transfer) ? transfer.info.stillExpected : 0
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
        if isHeldBack(connection.transfer) { return watchReading(connection, connection.awaitsWindow) }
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
        // (It has just said that it has nothing.)
        guard body.upload.supplied == nil else {
            watchSource(of: body)
            return false
        }
        if waitUntilReady(body.upload.descriptorToWaitFor(), for: Int16(POLLIN), Deadline(time: 0)) != 0 { return true }
        watchSource(of: body)
        return false
    }

    /// Reads the body's next bytes into its window, which is empty.
    ///
    /// - Returns: `false` when its source is waited for.
    func readWindow(of body: OutgoingBody) throws(SocketFailure) -> Bool {
        guard !body.isSourceWatched else { return false }
        if try body.upload.fill(&body.window, isReady: &body.isSourceReady, isRead: &body.isRead) { return true }
        guard isSourceReady(body) else { return false }
        body.isSourceReady = true
        if try body.upload.fill(&body.window, isReady: &body.isSourceReady, isRead: &body.isRead) { return true }
        watchSource(of: body)
        return false
    }

    func watchSource(of body: OutgoingBody) {
        guard !body.isSourceWatched else { return }
        guard body.upload.supplied == nil else { return sources.add(body, -1) }
        let descriptor = body.upload.descriptorToWaitFor()
        sources.add(body, descriptor)
        queue.watchReadingOnce(descriptor)
    }

    private func didBecomeReadable(source descriptor: Int32) {
        let ready = sources.take { watched, _ in watched == descriptor }
        for body in ready { body.isSourceReady = true }
        supply(ready)
    }

    private func didWake(_ wakers: [BodyWaker]) {
        guard !wakers.isEmpty else { return }
        let woken = Set(wakers.map(ObjectIdentifier.init))
        supply(sources.take { _, body in body.upload.supplied?.waker.map { woken.contains(ObjectIdentifier($0)) } ?? false })
    }

    /// Goes on with bodies that have more. (They aren't waited for any more: sending may have them watched again.)
    private func supply(_ bodies: [OutgoingBody]) {
        for body in bodies {
            guard let transfer = body.transfer, let connection = transfer.connection, transfer.outcome == nil else { continue }
            if connection.connection.isMultiplexed { sendSoon(connection) } else { sendBody(of: transfer, on: connection) }
        }
    }
}

extension ParallelTransfer {
    /// As `dropBody()`, out of the connection's queue too.
    func dropBodyKeepingOrder(on connection: ParallelConnection?) {
        guard let body else { return }
        connection?.bodies.removeAll { $0 === body }
        dropBody()
    }
}
