internal import Bytes
internal import Darwin

/// Waits for a socket to have so many bytes, for a short time at most. (`poll` has no low-water mark and no time shorter than a millisecond, and
/// `SO_RCVLOWAT` stays on the socket for every wait after.)
public struct SocketGathering: ~Copyable {
    private var queue: Int32 = -1

    public init() {}

    deinit { if queue >= 0 { close(queue) } }

    /// - Returns: Whether that many came, or the other end has finished.
    @discardableResult
    public mutating func wait(_ descriptor: Int32, atLeast byteCount: Int, nanoseconds: UInt64) -> Bool {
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
public struct ReceiveBatching {
    /// Less than this isn't waited for, nor more than that (unless ``init(smallest:largest:longestWait:)`` says so).
    public static let smallest = 8 << 10, largest = 192 << 10
    public static let longestWait: UInt64 = 2_000_000
    /// This one's.
    public let smallest: Int, largest: Int, longestWait: UInt64
    /// What must be known to come for the larger buffer.
    public static let largeDownloadByteCount = 1 << 20
    public static let largeCapacity = 256 << 10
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

    /// - Parameters:
    ///   - smallest: The least worth waiting for.
    ///   - largest: The most to wait for.
    ///   - longestWait: How long whoever asks waits at most, in nanoseconds. What comes in half of it is worth waiting for.
    public init(smallest: Int = Self.smallest, largest: Int = Self.largest, longestWait: UInt64 = Self.longestWait) {
        self.smallest = smallest
        self.largest = largest
        self.longestWait = longestWait
    }

    /// - Parameters:
    ///   - expected: How many bytes are sure to come.
    ///   - total: How many have, ever.
    ///   - assumedRate: Bytes in a millisecond, where more than what's measured.
    /// - Returns: How many to wait for, or 1 for any.
    public mutating func mark(expecting expected: Int, total: Int, now: UInt64, assumedRate: Int = 0) -> Int {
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
        // (The default's half is the millisecond that the rate is for.)
        let worth = min(max(rate, assumedRate) &* Int(longestWait / 2000) / 1000, limit, expected)
        guard worth >= smallest else { return 1 }
        // (Few different ones: `-Z` tells the kernel each time it changes.)
        return worth >= largest ? largest : 1 << (Int.bitWidth &- 1 &- worth.leadingZeroBitCount)
    }

    /// After a wait for `mark` bytes.
    public mutating func didWait(for mark: Int, wasFull: Bool) {
        guard wasFull else {
            limit = max(mark / 2, smallest)
            fullCount = 0
            skipsNext = true
            return
        }
        fullCount &+= 1
        guard fullCount >= 8, mark >= limit else { return }
        fullCount = 0
        limit = min(limit &* 2, largest)
    }
}
