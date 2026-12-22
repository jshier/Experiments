public import BytesAsync
import Synchronization

/// How fast a container takes large writes, from those extractions make anyway: bytes over the time at least one was in
/// flight (summed a call at a time, five files written at once on a disk doing 8 GB/s read as 1.6). Kept by the
/// container's ``VolumeSlots``, so it lasts as long as the process.
///
/// Every write of ``smallestWrite`` or more counts, whole files and pieces alike: with the whole files left out, their
/// time beside the pieces' made a disk doing 6–14 GB/s read as 2–4.
///
/// A rate comes from every ``window`` bytes: smaller ones mostly measure the page cache (a new disk image took 256 MiB at
/// 2.85 GB/s, 1 GiB at 1.73). The better of the last two stands: one can read low beside many small files' creation,
/// and a rate too low costs the next extraction time where one too high costs it only processor. Times are monotonic
/// nanoseconds, never decreasing from one call to the next (the pool reads the clock under its lock).
package struct WriteRateMeter: Sendable {
    /// The bytes a rate is taken over, 1 GiB.
    package static let defaultWindow = 1 << 30
    /// The smallest write counted: the calls around smaller ones outweigh their bytes.
    package static let smallestWrite = 1 << 20

    private let window: Int
    /// The last two windows' rates.
    private var latest: Double?
    private var previous: Double?
    private var inFlight = 0
    /// When the running stretch of writes began (with ``inFlight`` over 0), and the ended ones' time.
    private var began = 0
    private var busy = 0
    private var bytes = 0

    package init(window: Int = defaultWindow) {
        self.window = window
    }

    /// The better of the last two windows' rates, in bytes a second, or `nil` before the first ends.
    package var rate: Double? {
        latest.map { max($0, previous ?? 0) }
    }

    /// A write began at `now`.
    package mutating func begin(at now: Int) {
        if inFlight == 0 { began = now }
        inFlight += 1
    }

    /// A write that began ended at `now`, having written `count` bytes (0: it failed).
    package mutating func end(_ count: Int, at now: Int) {
        inFlight -= 1
        bytes += count
        let elapsed = busy + (now - began)
        if bytes >= window, elapsed > 0 {
            (previous, latest) = (latest, Double(bytes) / (Double(elapsed) / 1e9))
            (bytes, busy, began) = (0, 0, now)
        } else if inFlight == 0 {
            busy = elapsed
        }
    }
}

package extension VolumeSlots {
    /// What's known of the container's speed: the rate of its last GiBs of large writes, or `nil` before the first.
    var storage: SystemResources.Storage? {
        writeRate.withLock { $0.rate }.map { SystemResources.Storage(writeRate: $0) }
    }
}

public extension Destination {
    /// What this process's extractions have found of its volume's speed (``VolumeSlots/storage``).
    var storage: SystemResources.Storage? { VolumeSlots.shared(for: root).storage }
}

extension FileIO {
    /// ``writeFully(_:_:count:at:path:)``, timed for `slots`' container (`nil`: a file written outside an extraction)
    /// when it's large enough to say how fast that is.
    static func writeMeasured(
        _ descriptor: Int32, _ bytes: UnsafeRawPointer, count: Int, at offset: Int, path: PathRef, slots: VolumeSlots?
    ) throws(DiskError) {
        guard let slots, count >= WriteRateMeter.smallestWrite else {
            // Unsafe: the bytes to `writeFully`. Safe: the caller's `count` readable bytes, read during the call.
            return try unsafe writeFully(descriptor, bytes, count: count, at: offset, path: path)
        }
        slots.writeRate.withLock { $0.begin(at: MonotonicClock.now) }
        var written = 0
        defer { slots.writeRate.withLock { $0.end(written, at: MonotonicClock.now) } }
        // Unsafe: the bytes to `writeFully`. Safe: as above.
        try unsafe writeFully(descriptor, bytes, count: count, at: offset, path: path)
        written = count
    }
}
