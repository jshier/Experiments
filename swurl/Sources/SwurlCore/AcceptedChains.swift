package import BytesTLS
internal import Darwin
internal import Synchronization

/// The certificate chains one ``TrustedRoots/Judge`` found good a short while ago, and for which host: a server that's connected to again sends the same ones, and
/// their signatures are a good part of what a handshake costs.
///
/// A chain counts only if every byte of every certificate is the same, in the same order, for the same host, at a time each certificate in the path is valid, and
/// for ``lifetime`` at most. Whoever changes any of it has it checked anew. Threads may share one: what's here is only used with the lock, which nobody holds while a chain
/// is checked (two may check the same one side by side; both are right).
package final class AcceptedChains: Sendable {
    private struct Entry: Sendable {
        let host: [UInt8], chain: [[UInt8]]
        /// Wall time, as certificates have it.
        let validity: ClosedRange<Int>
        /// The way to the trusted one: numbers, beside `chain` itself and the store it was found with, neither of them a copy. (`nil` only in tests.)
        let path: VerifiedChain?
        /// ``now`` when it was checked: setting the clock doesn't make it last longer.
        let checked: UInt64
    }

    /// So long a chain is good without another check: five minutes.
    package static let lifetime: UInt64 = 300_000_000_000
    /// The most remembered, the oldest going first, and the most bytes one may have.
    package static let capacity = 64, maximumByteCount = 64 << 10

    /// The time ``lifetime`` is measured by, which goes on while the Mac sleeps.
    static var now: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

    private let entries = Mutex<[Entry]>([])

    package init() {}

    /// A chain that was found good, and still is.
    package struct Finding {
        /// By which path.
        package let path: VerifiedChain?
    }

    /// What's known of `chain` for `host`: `nil` if it has to be checked.
    package func finding(_ chain: [[UInt8]], host: [UInt8], unixTime: Int, now: UInt64) -> Finding? {
        entries.withLock { entries in
            entries.first { now >= $0.checked && now - $0.checked < Self.lifetime && $0.validity.contains(unixTime) && $0.host == host && $0.chain == chain }.map { Finding(path: $0.path) }
        }
    }

    /// Whether `chain` was found good for `host`, and still is.
    package func contains(_ chain: [[UInt8]], host: [UInt8], unixTime: Int, now: UInt64) -> Bool { finding(chain, host: host, unixTime: unixTime, now: now) != nil }

    /// Remembers that `chain` was found good for `host`.
    package func insert(_ chain: [[UInt8]], host: [UInt8], validity: ClosedRange<Int>, path: VerifiedChain? = nil, now: UInt64) {
        guard chain.reduce(0, { $0 + $1.count }) <= Self.maximumByteCount else { return }
        entries.withLock { entries in
            entries.removeAll { $0.host == host && $0.chain == chain }
            if entries.count == Self.capacity { entries.removeFirst() }
            entries.append(Entry(host: host, chain: chain, validity: validity, path: path, checked: now))
        }
    }
}
