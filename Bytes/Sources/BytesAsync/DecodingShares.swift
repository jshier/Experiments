internal import Synchronization

/// What an extraction or a check still has to decode, from which a large item's share of the machine follows.
///
/// Items are decoded beside each other already, which costs less CPU time than several tasks for one: that's for what would leave cores idle, the last large item or the
/// only one. Of `n` bytes that aren't decoded yet, those of items begun already included, an item of `s` gets `s / n` of the cores: the last one gets them all, one of many
/// alike gets one, and items begun together get what there is, but for each part rounded up to whole cores.
///
/// ```swift
/// shares.add(work)                                                  // Every item, before the first is begun.
/// var part = shares.begin(work, on: resources, atMost: nil)         // A large one.
/// if part.lanes > 1 { … } else { … }                                // Decoded, with `part.add(count)` as its bytes come.
/// ```
///
/// Bytes that are only copied (stored entries) aren't work: don't add them.
public final class DecodingShares: Sendable {
    /// Below this an item isn't worth several tasks (a few milliseconds of one's time): count it as a small one (``begin(_:batched:)``).
    public static let leastByteCount: UInt64 = 4 << 20

    /// The bytes that nobody has decoded, about: small items are taken off some at a time, large ones as they're decoded.
    private let left = Atomic<UInt64>(0)

    public init() {}

    /// Counts an item's decoded bytes as work to do.
    public func add(_ work: UInt64) { change { $0.addingReportingOverflow(work).overflow ? .max : $0 + work } }

    /// Takes back what won't be decoded.
    public func remove(_ work: UInt64) { change { $0 - min($0, work) } }

    /// (Sizes are what archives say, and their sum may be more than there is. What's taken off without having been added stops at nothing left: beyond it no item would get
    /// more than one task any more.)
    private func change(_ next: (UInt64) -> UInt64) {
        var current = left.load(ordering: .relaxed)
        while true {
            let (exchanged, original) = left.weakCompareExchange(expected: current, desired: next(current), ordering: .relaxed)
            if exchanged { return }
            current = original
        }
    }

    /// Counts a small item as done: in `batch`, the worker's own, until it's worth a write that every core's cache sees.
    @inline(__always)
    public func begin(_ work: UInt64, batched batch: inout UInt64) {
        batch &+= work
        guard batch >= 1 << 20 else { return }
        remove(batch)
        batch = 0
    }

    /// Begins a large item.
    ///
    /// - Parameters:
    ///   - system: The machine to share.
    ///   - limit: The most tasks for all of the work, if someone has set it.
    /// - Returns: Its part, with one task for it below two and a half cores' share, as two take half as much CPU time again to save a quarter of the time.
    public func begin(_ work: UInt64, on system: SystemResources, atMost limit: Int?) -> Part {
        let before = left.load(ordering: .relaxed)
        let capacity = min(system.capacity, limit.map { Double(max(1, $0)) } ?? .infinity)
        let share = capacity * Double(work) / Double(max(before, work, 1))
        return Part(of: self, work, lanes: share < 2.5 ? 1 : min(system.cores(matching: share), limit ?? .max))
    }

    /// A large item's part of what's left: taken off as it's decoded, and the rest when this goes, however the item ends.
    public struct Part: ~Copyable, Sendable {
        /// The tasks that should decode the item.
        public let lanes: Int
        private let shares: DecodingShares
        private var left: UInt64
        /// Decoded, but not taken off yet.
        private var decoded: UInt64 = 0

        fileprivate init(of shares: DecodingShares, _ work: UInt64, lanes: Int) {
            (self.shares, left, self.lanes) = (shares, work, lanes)
        }

        /// Counts bytes as decoded: a megabyte at a time, as every core sees the write.
        public mutating func add(_ byteCount: Int) {
            decoded &+= UInt64(byteCount)
            guard decoded >= 1 << 20 else { return }
            // (More than it said: that's the item's failure, elsewhere.)
            let taken = min(decoded, left)
            shares.remove(taken)
            left -= taken
            decoded = 0
        }

        deinit { shares.remove(left) }
    }
}
