/// The largest datagram the path carries, found by trying (RFC 9000, 14.3; RFC 8899): a probe of a larger size, one at a
/// time, and the size goes up when one is acknowledged. Three lost probes, and that size isn't tried again.
///
/// When datagrams over 1200 bytes start to vanish, as they do when a route changes, the size goes back to 1200, which every
/// path QUIC works on carries, and only sizes below the one that failed are tried from there.
package struct PathSize: Equatable, Sendable {
    /// What every path carries.
    package static var base: Int { QUICPacket.minimumInitialDatagram }
    /// What an Ethernet frame of 1500 bytes leaves after IPv6's and UDP's headers.
    package static var ethernet: Int { 1452 }
    package static var maximumAttempts: Int { 3 }
    /// The losses in a row, with nothing over 1200 bytes arriving in between, that say the path got smaller.
    package static var maximumVanished: Int { 3 }

    /// The size in use.
    package private(set) var current = base
    /// The largest allowed: the caller's limit, or the peer's.
    package private(set) var maximum = base
    /// Sizes from here on don't work.
    private var ceiling = Int.max
    /// The size a probe tries next, or is trying.
    package private(set) var target: Int?
    private var attempts = 0
    package private(set) var isProbing = false
    private var vanished = 0

    package init() {}

    /// Starts the search, up to `maximum`.
    package mutating func start(maximum: Int) {
        self.maximum = maximum
        chooseTarget()
    }

    private mutating func chooseTarget() {
        (attempts, isProbing) = (0, false)
        /// 1350 bytes pass most tunnels; the larger ones are for jumbo frames and the loopback interface.
        let sizes: InlineArray<8, Int> = [1350, Self.ethernet, 4096, 8192, 16384, 32768, 49152, maximum]
        var best: Int?
        for index in 0..<8 {
            let size = sizes[index]
            guard size > current, size < ceiling, size <= maximum else { continue }
            // Ethernet's first, which nearly all paths carry; below it only when that fails, above it a step at a time.
            guard let known = best else { best = size; continue }
            if known <= Self.ethernet ? size > known && size <= Self.ethernet : size < known { best = size }
        }
        target = best
    }

    /// The probe is on its way.
    package mutating func didSendProbe() { isProbing = true }

    package mutating func probeArrived(size: Int) {
        guard size > current, size < ceiling else { return }
        current = size
        vanished = 0
        chooseTarget()
    }

    package mutating func probeWasLost(size: Int) {
        guard size == target else { return }
        isProbing = false
        attempts += 1
        guard attempts >= Self.maximumAttempts else { return }
        ceiling = size
        chooseTarget()
    }

    /// A datagram over 1200 bytes, not a probe, arrived.
    package mutating func largeDatagramArrived() { vanished = 0 }

    /// Datagrams over 1200 bytes were lost; returns whether the size went back for it.
    package mutating func largeDatagramsWereLost() -> Bool {
        guard current > Self.base else { return false }
        vanished += 1
        guard vanished >= Self.maximumVanished else { return false }
        (ceiling, current, vanished) = (current, Self.base, 0)
        chooseTarget()
        return true
    }
}
