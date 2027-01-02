internal import HTTPBytes

// Connections that no request has asked for: one that will soon be wanted (``AsyncClient/prepareConnection(to:_:)``), or one in place of another that may be dead (ParallelSilence.swift).
// The job that makes one has a stand-in for its owner, which only says how it's to be made: nobody ends with it.

extension ParallelClient {
    /// Has a connection made that a request to `url` would take, unless there's one, or there's no room: neither for one more to its host, nor among those being made.
    func prepareConnection(to url: HTTPURL, _ options: TransferOptions) {
        guard let nobody = nobody(for: url, options) else { return }
        let route = nobody.course.route
        guard hasHelper, !jobs.contains(where: { !$0.isUnwanted && $0.route == route && options.connection.terms.areMet(by: $0.options.connection.terms) }) else { return }
        // (Over HTTP/1.1 a connection that's in use is no use to another request.)
        guard !connections.contains(where: { $0.hasRoom && nobody.course.isServed(by: $0.connection, route) }), limits.maximumConnectionsPerHost == 0 || connectionCount(to: route) < limits.maximumConnectionsPerHost else { return }
        startJob(for: nobody)
    }

    /// Has one made whatever there is.
    func connectForNobody(to url: HTTPURL, _ options: TransferOptions, within patience: Duration) {
        var options = options
        options.connection.connectTimeout = options.connection.connectTimeout.map { Swift.min($0, patience) } ?? patience
        guard let nobody = nobody(for: url, options) else { return }
        startJob(for: nobody)
    }

    /// Who asks for nothing; `nil` for a URL that nothing can be asked of, as its requests hear.
    private func nobody(for url: HTTPURL, _ options: TransferOptions) -> ParallelTransfer? {
        var options = options
        (options.request.kind, options.request.customMethod, options.request.body) = (.get, nil, .none)
        // (There's no request that could go along, and the handshake would wait for one.)
        options.sendsEarlyData = false
        options.connection.transferTimeout = nil
        let nobody = ParallelTransfer(url, options, handler: Nobody())
        do { try nobody.start() } catch { return nil }
        return nobody
    }

    private func startJob(for nobody: ParallelTransfer) {
        let job = ConnectionMaker.Job(nobody, nobody.course.route, connectionNumber: client.takeConnectionNumber())
        job.isForNobody = true
        start(job)
    }

    private final class Nobody: ParallelHandler {
        func receiveBody(_: RawSpan) throws(TransferError) {}
    }
}
