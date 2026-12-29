internal import Darwin

/// The certificate chains one ``TrustedRoots/Judge`` found good a short while ago, and for which host: a server that's connected to again sends the same ones, and
/// their signatures are a good part of what a handshake costs.
///
/// A chain counts only if every byte of every certificate is the same, in the same order, for the same host, at a time each certificate in the path is valid, and
/// for ``lifetime`` at most. Whoever changes any of it has it checked anew. Threads may share one: what's here is only used with the lock, which nobody holds while a chain
/// is checked (two may check the same one side by side; both are right).
package final class AcceptedChains: @unchecked Sendable {
    private struct Entry {
        let host: [UInt8], chain: [[UInt8]]
        /// Wall time, as certificates have it.
        let validity: ClosedRange<Int>
        /// ``now`` when it was checked: setting the clock doesn't make it last longer.
        let checked: UInt64
    }

    /// So long a chain is good without another check: five minutes.
    package static let lifetime: UInt64 = 300_000_000_000
    /// The most remembered, the oldest going first, and the most bytes one may have.
    package static let capacity = 64, maximumByteCount = 64 << 10

    /// The time ``lifetime`` is measured by, which goes on while the Mac sleeps.
    static var now: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

    private let lock = ThreadLock()
    private var entries: [Entry] = []

    package init() {}

    /// Whether `chain` was found good for `host`, and still is.
    package func contains(_ chain: [[UInt8]], host: [UInt8], unixTime: Int, now: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.contains {
            now >= $0.checked && now - $0.checked < Self.lifetime && $0.validity.contains(unixTime) && $0.host == host && $0.chain == chain
        }
    }

    /// Remembers that `chain` was found good for `host`.
    package func insert(_ chain: [[UInt8]], host: [UInt8], validity: ClosedRange<Int>, now: UInt64) {
        guard chain.reduce(0, { $0 + $1.count }) <= Self.maximumByteCount else { return }
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.host == host && $0.chain == chain }
        if entries.count == Self.capacity { entries.removeFirst() }
        entries.append(Entry(host: host, chain: chain, validity: validity, checked: now))
    }
}
