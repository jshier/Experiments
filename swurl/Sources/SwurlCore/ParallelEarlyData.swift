internal import Bytes
internal import BytesCrypto
internal import Darwin

// `--tls-earlydata` with `-Z`. A helper gets the connection as far as the handshake; the loop writes the request, for which it needs to know what's spoken there; and the
// helper sees to the handshake with the request along, which is ``Client``'s work and waits. Until it's done the connection is the helper's: nothing in the loop touches it.

extension Client {
    /// The handshake that waited for a job's request, and the request, whole. For a helper's thread.
    func secureEarly(_ job: ConnectionMaker.Job, _ connection: Connection) {
        reader.expectations.dropsTooEarly = false
        // (With credentials, perhaps.)
        defer { secureZero(&job.head) }
        do throws(ExchangeFailure) {
            if let http3 = connection.http3 {
                try secureDeferredHTTP3(http3, connection, job.options, deadline: job.deadline, handler: &job.record, info: &job.info)
            } else if let http2 = connection.http2 {
                try secureDeferredHTTP2(http2, connection, job.options, deadline: job.deadline, handler: &job.record, info: &job.info)
            } else if try !secureDeferred(connection, sending: job.head.span.bytes, job.options, deadline: job.deadline, handler: &job.record, info: &job.info) {
                do { try connection.send(job.head.span.bytes, RawSpan(), until: job.deadline) } catch { throw .socket(error) }
            }
            job.isEarlyDataAccepted = reader.expectations.dropsTooEarly
        } catch { job.earlyFailure = error }
    }
}

extension ParallelClient {
    /// Hands a connection back to the helpers with the request that's just been opened on it.
    func secureEarly(_ transfer: ParallelTransfer, on connection: ParallelConnection, waiting: [ParallelTransfer]) {
        // (Opening it may have failed.)
        guard transfer.outcome == nil else {
            close(connection)
            return place(again: waiting)
        }
        // (Nothing that ends the transfer meanwhile may look for its stream.)
        transfer.connection = nil
        let job = ConnectionMaker.Job(transfer, connection.connection.route)
        job.securing = connection
        if !connection.connection.isMultiplexed { swap(&job.head, &client.head) }
        job.waiting = waiting
        start(job)
    }

    /// The helper is done with that.
    ///
    /// - Parameter isOwned: Whether the transfer still waits for it.
    func didSecure(_ job: ConnectionMaker.Job, _ connection: ParallelConnection, isOwned: Bool) {
        let transfer = job.owner, socket = connection.connection
        connection.isSecuring = false
        if case .socket(.timedOut) = job.earlyFailure { endLate(job) }
        place(again: job.waiting)
        // (Everything may have been given up.)
        guard !connection.isLost else { return }
        guard isOwned, job.earlyFailure == nil else {
            if job.earlyFailure != nil { socket.socketKeeper = nil }
            close(connection)
            if isOwned, let failure = job.earlyFailure {
                transfer.retryDeadline = socket.setupDeadline
                end(transfer, .failed(failure))
            }
            return
        }
        transfer.connection = connection
        transfer.reader.expectations.dropsTooEarly = job.isEarlyDataAccepted
        if let silence = limits.silence { didConnect(to: socket.route, true, silence) }
        watchReading(connection, true)
        if socket.isMultiplexed { sendSoon(connection) } else { didSend(transfer) }
        // The answer may have come with the handshake's end, and then nothing in the socket tells of it.
        if socket.http3 != nil || socket.hasEarlyAnswer || socket.hasUnreadSecurely { receive(on: connection) }
    }
}
