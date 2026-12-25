internal import Darwin

/// The time, in nanoseconds that count only while the machine is awake: `CLOCK_UPTIME_RAW`, read without a system call.
@inline(__always)
public func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// Turns `mach_absolute_time`'s ticks, which the kernel stamps datagrams with, into ``now()``'s nanoseconds.
///
/// A tick is 125/3 ns on Apple silicon.
public struct MachTicks: Sendable {
    private let numerator: UInt64, denominator: UInt64

    public init() {
        var info = mach_timebase_info()
        // Unsafe: fills the structure. Safe: it's one of its own type. (It can't fail.)
        _ = unsafe mach_timebase_info(&info)
        (numerator, denominator) = (UInt64(max(info.numer, 1)), UInt64(max(info.denom, 1)))
    }

    /// `ticks` in nanoseconds.
    public func nanoseconds(_ ticks: UInt64) -> UInt64 {
        let (high, low) = ticks.multipliedFullWidth(by: numerator)
        // (Past 584 years it's wrong, not an error.)
        return denominator.dividingFullWidth((high % denominator, low)).quotient
    }
}
