/// When something must be done by, on ``now()``'s clock.
public struct Deadline: Sendable {
    /// The time, or `UInt64.max` for none.
    public var time: UInt64

    public static var none: Self { Self(time: .max) }

    public init(time: UInt64) { self.time = time }

    /// `nanoseconds` after `start`: `start` itself for 0, and none for more than the clock can say.
    public init(after nanoseconds: UInt64, from start: UInt64) {
        let (sum, overflow) = start.addingReportingOverflow(nanoseconds)
        time = overflow ? .max : sum
    }

    /// So long from now: `.in(.seconds(5))`. No time, or less, has passed already.
    public static func `in`(_ duration: Duration) -> Self {
        Self(after: duration.wholeNanoseconds, from: now())
    }

    public var isNone: Bool { time == .max }

    public func earlier(_ other: Self) -> Self { Self(time: Swift.min(time, other.time)) }

    /// What `poll` takes: milliseconds left, rounded up so that it never returns early; -1 for no deadline, 0 when passed.
    public var pollTimeout: Int32 {
        guard !isNone else { return -1 }
        let current = now()
        guard current < time else { return 0 }
        return Int32(clamping: (time - current + 999_999) / 1_000_000)
    }
}

public extension Duration {
    /// What clocks count, 0 for less than nothing.
    var wholeNanoseconds: UInt64 { UInt64(clamping: attoseconds / 1_000_000_000) }
}
