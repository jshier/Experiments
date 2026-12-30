internal import BytesQUIC
internal import BytesSockets
internal import Darwin
internal import HTTP2
internal import HTTPBytes

// Connections that die without a word: the phone changed networks, a router forgot them, the server lost its power. What's sent there is asked of nobody, and the system finds out
// after minutes. ``SilenceWatch`` says when to doubt one; here is what's done about it, for a client that wants that (``ParallelLimits/silence``; a command does as curl).
//
// In doubt a connection gets no more requests and doesn't count for its host's limit, and another is made, which belongs to no request: that it can't be made ends none. Once one is
// there, requests go to it that may be made twice, for the old one may arrive yet. The others stay: until the connection speaks, which makes it as good as any, or has been in doubt
// for too long. They fail then, and aren't made again.

extension ParallelClient {
    /// A place whose last connection for nobody couldn't be made: when it's tried again, and how long the pause after that is.
    struct ConnectingPause {
        let route: Route
        var end: UInt64, length: UInt64
    }

    /// A request goes out on a connection: its answer is awaited from now on.
    @inline(never) func watchSilence(of connection: ParallelConnection, _ limits: SilenceWatch.Limits) {
        let time = now()
        if connection.isIdle || connection.silence == nil {
            // (The last answer is there, so its request has arrived.)
            connection.silence = SilenceWatch(limits, canPing: connection.connection.isMultiplexed, at: time)
            connection.silence!.willSend(acknowledged: connection.connection.sentByteCount)
            connection.hasHeard = false
        } else {
            connection.silence!.didSend(at: time)
        }
        silenceTime = Swift.min(silenceTime, time &+ limits.shortestInterval)
    }

    /// The server of a connection in doubt has said something.
    @inline(never) func endDoubt(of connection: ParallelConnection) {
        connection.silence?.didHear(at: now())
        didRecover(connection)
    }

    /// A connection is as good as any again: requests that wait for another in its place, which may never be there, look for theirs anew.
    private func didRecover(_ connection: ParallelConnection) {
        didFreePlace(on: connection)
        for job in jobs where job.isForNobody && !job.waiting.isEmpty && job.route.hasSameEnd(as: connection.connection.route) {
            place(again: job.waiting)
            job.waiting = []
        }
    }

    /// Looks at the connections that something is awaited on, once it's time for one.
    @inline(never) func lookAtSilence(_ limits: SilenceWatch.Limits) {
        let time = now()
        guard time >= silenceTime else { return }
        silenceTime = .max
        // (Some may be closed meanwhile.)
        for connection in connections where !connection.isLost && !connection.isIdle {
            // (A helper sees to a handshake's time; and if its readers are what a connection waits for, nothing says how the server is.)
            if connection.isSecuring || isAllHeldBack(connection) {
                if connection.isInDoubt { endDoubt(of: connection) } else { connection.silence?.didHear(at: time) }
                silenceTime = Swift.min(silenceTime, time &+ limits.pingDelay)
                continue
            }
            if connection.hasHeard {
                connection.hasHeard = false
                connection.silence?.didHear(at: time)
            }
            silenceTime = Swift.min(silenceTime, look(at: connection, time))
        }
        for connection in connections where connection.isInDoubt && !connection.isLost { silenceTime = Swift.min(silenceTime, replace(connection, time, limits)) }
        if !connections.contains(where: \.isInDoubt) { connectingPauses.removeAll() }
    }

    /// - Returns: When to look again.
    private func look(at connection: ParallelConnection, _ time: UInt64) -> UInt64 {
        while true {
            switch connection.silence?.next(at: time) {
            case nil: return .max
            case let .wait(until): return until
            case .look:
                let path = limits.silence?.pathLookup?(connection.connection.descriptor) ?? path(of: connection.connection)
                let isDone = connection.transfer?.body == nil && connection.bodies.isEmpty && connection.framedBody == nil && !connection.isWritingWatched
                guard connection.silence!.didLook(at: time, path, isDone: isDone) else { continue }
                guard connection.isInDoubt else {
                    didRecover(connection)
                    continue
                }
                for transfer in connection.transfers { transfer.wasDoubted = true }
                // (Its socket isn't one for the next connection.)
                connection.connection.socketKeeper = nil
                connection.connection.http3?.session.line?.doubt()
                releaseWaiting(for: connection)
            case .ping:
                if let http3 = connection.connection.http3 { http3.session.quic.ping() } else { connection.connection.http2?.connection.ping() }
                connection.silence!.didPing(at: time)
                sendSoon(connection)
            case .giveUp:
                lose(connection) { _ in .transfer(TransferError(.timedOut, "The connection went silent: nothing sent on it has arrived for a while")) }
                return .max
            }
        }
    }

    /// Whether what a connection was given has arrived.
    private func path(of connection: Connection) -> SilenceWatch.Path {
        if let quic = connection.http3?.session {
            return quic.quic.awaitsAcknowledgement ? .unanswered(count: quic.quic.unansweredProbeCount, roundTrip: quic.roundTrip) : .acknowledged
        }
        // (A Unix socket, for one, has nothing to say, nor any network to lose.)
        guard let state = TransmissionState(of: connection.descriptor), state.isUnderWay else { return .acknowledged }
        return .underWay(acknowledged: connection.sentByteCount &- state.unacknowledgedByteCount, repeats: state.retransmissionCount,
                         roundTrip: state.roundTrip &+ 4 &* state.roundTripVariation)
    }

    // MARK: Another in its place

    /// Whether a request can go elsewhere: it may be made twice, and has no answer yet.
    private func mayMove(_ transfer: ParallelTransfer) -> Bool {
        transfer.outcome == nil && !transfer.isCancelled && !transfer.reader.hasBegun && transfer.resends < Client.maximumResendCount
            && Client.isSafe(transfer.course.options.request, transfer.course.writer.kind)
    }

    /// Has another connection made for the requests on one that's in doubt, if there are any that could go there, and none is being made.
    ///
    /// - Returns: When to see to it again.
    private func replace(_ connection: ParallelConnection, _ time: UInt64, _ limits: SilenceWatch.Limits) -> UInt64 {
        guard let transfer = connection.transfers.first(where: mayMove) else { return .max }
        let route = transfer.course.route
        guard !jobs.contains(where: { $0.securing == nil && !$0.isUnwanted && $0.route.hasSameEnd(as: route) }) else { return .max }
        let index = connectingPauses.firstIndex { $0.route.hasSameEnd(as: route) }
        if let index, connectingPauses[index].end > time { return connectingPauses[index].end }
        connectForNobody(to: transfer.course.current, transfer.course.options, within: limits.longestConnecting)
        return .max
    }

    /// A connection has been made, or not: those that waited for it on another that's in doubt go there, or wait for the next try.
    @inline(never) func didConnect(to route: Route, _ isConnected: Bool, _ limits: SilenceWatch.Limits) {
        let doubted = connections.filter { $0.isInDoubt && !$0.isLost && $0.connection.route.hasSameEnd(as: route) }
        guard !doubted.isEmpty else { return }
        let index = connectingPauses.firstIndex { $0.route.hasSameEnd(as: route) }
        guard isConnected else {
            let time = now(), length = index.map { connectingPauses[$0].length } ?? limits.shortestPause
            let pause = ConnectingPause(route: route, end: time &+ length, length: Swift.min(2 &* length, limits.longestPause))
            if let index { connectingPauses[index] = pause } else { connectingPauses.append(pause) }
            silenceTime = Swift.min(silenceTime, pause.end)
            return
        }
        if let index { connectingPauses.remove(at: index) }
        for connection in doubted {
            // (It may have spoken since the last look.)
            for transfer in connection.transfers where !connection.isLost && connection.isInDoubt && mayMove(transfer) {
                transfer.resends &+= 1
                endSending(transfer)
                leave(transfer, connection, keeps: false, isWhole: false)
                transfer.restartPacing()
                place(again: [transfer])
            }
        }
    }
}
