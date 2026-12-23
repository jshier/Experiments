/// When something must be done by, on ``now()``'s clock.
public struct Deadline: Sendable {
    /// The time, or `UInt64.max` for none.
    public var time: UInt64

    public static var none: Self { Self(time: .max) }

    public init(time: UInt64) { self.time = time }

    /// `nanoseconds` after `start`; 0 is none, as in curl's options.
    public init(after nanoseconds: UInt64, from start: UInt64) {
        let (sum, overflow) = start.addingReportingOverflow(nanoseconds)
        time = nanoseconds == 0 || overflow ? .max : sum
    }

    public var isNone: Bool { time == .max }

    public func earlier(_ other: Self) -> Self { Self(time: Swift.min(time, other.time)) }

    /// What `poll` takes: milliseconds left, rounded up so that it never returns early; -1 for no deadline, 0 when passed.
    package var pollTimeout: Int32 {
        guard !isNone else { return -1 }
        let current = now()
        guard current < time else { return 0 }
        return Int32(clamping: (time - current + 999_999) / 1_000_000)
    }
}
