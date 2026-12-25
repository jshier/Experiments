internal import Bytes
internal import BytesSockets

extension TransferInfo {
    /// How much of the response's body is sure to come: a body that doesn't say how long it is may be any, once much of it has come. None where a request's
    /// body is still going out: what comes may be what allows more of it.
    var stillExpected: Int {
        guard uploaded == expectedUpload, downloaded > 0 else { return 0 }
        guard expectedDownload < 0 else { return Swift.max(expectedDownload &- downloaded, 0) }
        return downloaded >= ReceiveBatching.largeDownloadByteCount ? 1 << 30 : 0
    }
}

extension Connection {
    /// Whether receives may wait for more than there is: the socket's bytes are this connection's own TLS, and none wait here already.
    private var mayBatch: Bool { proxyTLS == nil && tunnel == nil && !hasEarlyAnswer && !hasWholeRecord }

    /// How many bytes the next receive should wait for, when `expected` more are sure to come; 1 for any.
    func receiveMark(expecting expected: Int, assumedRate: Int) -> Int {
        guard expected >= ReceiveBatching.smallest, let tls, mayBatch else { return 1 }
        if expected >= ReceiveBatching.largeDownloadByteCount, tls.encrypted.capacity < ReceiveBatching.largeCapacity {
            tls.encrypted.reserveCapacity(ReceiveBatching.largeCapacity)
            received.reserveCapacity(ReceiveBatching.largeCapacity)
        }
        return tls.batching.mark(expecting: expected &- tls.encrypted.unreadByteCount, total: tls.receivedByteCount, now: now(), assumedRate: assumedRate)
    }

    /// Waits until a batch has come, or a moment, for whoever has only this connection.
    func gather(expecting expected: Int, assumedRate: Int, until deadline: Deadline) {
        let mark = receiveMark(expecting: expected, assumedRate: assumedRate)
        guard mark > 1, let tls else { return }
        if !deadline.isNone, deadline.time <= now() &+ ReceiveBatching.longestWait { return }
        tls.batching.didWait(for: mark, wasFull: tls.gathering.wait(descriptor, atLeast: mark, nanoseconds: ReceiveBatching.longestWait))
    }

    /// Lets go of a download's room: a connection may be kept for long.
    func finishReceiving() {
        guard let tls, tls.encrypted.capacity >= ReceiveBatching.largeCapacity, tls.encrypted.isEmpty, received.isEmpty else { return }
        tls.encrypted = ByteBuffer(capacity: Self.encryptedCapacity)
        received = ByteBuffer(capacity: Self.encryptedCapacity)
    }
}
