internal import Bytes
internal import Darwin

/// Waits for a socket to have so many bytes, for a short time at most. (`poll` has no low-water mark and no time shorter than a millisecond, and
/// `SO_RCVLOWAT` stays on the socket for every wait after.)
struct SocketGathering: ~Copyable {
    private var queue: Int32 = -1

    deinit { if queue >= 0 { close(queue) } }

    /// - Returns: Whether that many came, or the other end has finished.
    @discardableResult
    mutating func wait(_ descriptor: Int32, atLeast byteCount: Int, nanoseconds: UInt64) -> Bool {
        if queue < 0 { queue = kqueue() }
        guard queue >= 0 else { return false }
        var event = unsafe kevent(ident: UInt(descriptor), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: UInt32(NOTE_LOWAT), data: byteCount, udata: nil)
        var timeout = timespec(tv_sec: Int(nanoseconds / 1_000_000_000), tv_nsec: Int(nanoseconds % 1_000_000_000)), ready = unsafe kevent()
        // Unsafe: `kevent` reads one event and the time, and writes one. Safe: it's told so.
        return unsafe kevent(queue, &event, 1, &ready, 1, &timeout) > 0
    }
}

/// How much of a TLS download is worth waiting for.
///
/// A fast server's bytes wake a client for every 20 KB or so, and each time costs it a receive and a wait. Records are opened anyway, so waiting until more
/// are there loses nothing, as QUIC does with its datagrams. (Without TLS a receive is nearly all there is to do, and larger ones cost the caches more: 10% worse.)
///
/// It's about time, not bytes: what comes in a millisecond at the rate things come at. A slower link than 8 MB/s has every receive as it was. **No wait is
/// longer than ``longestWait``**, twice that, so being wrong about what's still to come costs that, and hangs nothing.
package struct ReceiveBatching {
    /// Less than this isn't waited for, nor more than that.
    package static let smallest = 8 << 10, largest = 192 << 10
    package static let longestWait: UInt64 = 2_000_000
    /// What must be known to come for the larger buffer.
    static let largeDownloadByteCount = 1 << 20
    static let largeCapacity = 256 << 10
    /// After longer than this without a receive the rate is measured anew.
    private static let longestPause: UInt64 = 20_000_000

    private var time: UInt64 = 0, total = 0
    /// Bytes in a millisecond, smoothed.
    private var rate = 0
    /// The most asked for: more than the socket's buffer takes would never be there. It starts at what the smallest buffer holds, and doubles after a few waits
    /// that brought all of it.
    private var limit = 64 << 10, fullCount = 0
    /// After a wait that expired, whatever comes next.
    private var skipsNext = false

    package init() {}

    /// - Parameters:
    ///   - expected: How many bytes are sure to come.
    ///   - total: How many have, ever.
    ///   - assumedRate: Bytes in a millisecond, where more than what's measured.
    /// - Returns: How many to wait for, or 1 for any.
    package mutating func mark(expecting expected: Int, total: Int, now: UInt64, assumedRate: Int = 0) -> Int {
        let byteCount = total &- self.total, elapsed = now &- time
        (self.total, time) = (total, now)
        if elapsed > 0, elapsed < Self.longestPause {
            let current = Int((UInt64(clamping: byteCount) &* 1_000_000) / elapsed)
            rate = rate == 0 ? current : (rate &* 3 &+ current) / 4
        } else {
            rate = 0
        }
        guard !skipsNext else {
            skipsNext = false
            return 1
        }
        let worth = min(max(rate, assumedRate), limit, expected)
        guard worth >= Self.smallest else { return 1 }
        // (Few different ones: `-Z` tells the kernel each time it changes.)
        return worth >= Self.largest ? Self.largest : 1 << (Int.bitWidth &- 1 &- worth.leadingZeroBitCount)
    }

    /// After a wait for `mark` bytes.
    package mutating func didWait(for mark: Int, wasFull: Bool) {
        guard wasFull else {
            limit = max(mark / 2, Self.smallest)
            fullCount = 0
            skipsNext = true
            return
        }
        fullCount &+= 1
        guard fullCount >= 8, mark >= limit else { return }
        fullCount = 0
        limit = min(limit &* 2, Self.largest)
    }
}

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
