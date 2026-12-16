#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

/// A point in time: seconds and nanoseconds since 1970-01-01 00:00:00 UTC, as file systems store it and archive formats
/// convert to. The instant the libraries pass around in place of Foundation's `Date`; ``UTCDateTime`` is its civil
/// reading, and ``TimeZoneRules`` its local one.
@frozen
public struct Timestamp: Sendable, Hashable, Comparable {
    /// Whole seconds since 1970-01-01 00:00:00 UTC, negative before (rounded down: a time before 1970 is its second
    /// before it, plus ``nanoseconds``).
    public var seconds: Int64
    /// Nanoseconds past ``seconds``, 0 through 999,999,999.
    public var nanoseconds: UInt32

    /// The time `seconds` and `nanoseconds` after 1970-01-01 00:00:00 UTC.
    ///
    /// - Parameters:
    ///   - seconds: Whole seconds since 1970, negative before.
    ///   - nanoseconds: Nanoseconds past them, below 1,000,000,000.
    @inlinable
    public init(seconds: Int64, nanoseconds: UInt32 = 0) {
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }

    /// The time `seconds` plus `nanoseconds` after 1970-01-01 00:00:00 UTC, with any nanoseconds (negative, or a second
    /// or more) carried into the seconds: for formats whose fraction isn't already below a second (RAR 4's extended
    /// times reach 1.68 s; a negative pax time's fraction counts back from its seconds). Never traps: the seconds
    /// saturate at `Int64`'s ends.
    ///
    /// ```swift
    /// Timestamp(seconds: 10, plusNanoseconds: 1_500_000_000)    // 11 s and 500,000,000 ns
    /// Timestamp(seconds: -10, plusNanoseconds: -250_000_000)    // -11 s and 750,000,000 ns: 10.25 s before 1970
    /// ```
    ///
    /// - Parameters:
    ///   - seconds: Whole seconds since 1970, negative before.
    ///   - nanoseconds: Nanoseconds to add, any count.
    @inlinable
    public init(seconds: Int64, plusNanoseconds nanoseconds: Int64) {
        var carry = nanoseconds / 1_000_000_000
        var rest = nanoseconds % 1_000_000_000
        if rest < 0 {
            rest &+= 1_000_000_000
            carry &-= 1
        }
        self.init(seconds: seconds.addingSaturating(carry), nanoseconds: UInt32(truncatingIfNeeded: rest))
    }

    @inlinable
    public static func <(a: Self, b: Self) -> Bool {
        (a.seconds, a.nanoseconds) < (b.seconds, b.nanoseconds)
    }

    /// The current time, from the system's real-time clock.
    public static var now: Timestamp {
        var time = timespec()
        // Unsafe: a pointer to a local for the call. Safe: `clock_gettime` writes one `timespec` there and keeps nothing.
        _ = unsafe clock_gettime(CLOCK_REALTIME, &time)
        return Timestamp(seconds: Int64(time.tv_sec), nanoseconds: UInt32(time.tv_nsec))
    }
}

public extension Timestamp {
    /// A Windows FILETIME (100-nanosecond ticks since 1601, unsigned: RAR's and 7z's times) as seconds and nanoseconds
    /// since 1970. Exact for every value: the arithmetic is unsigned on either side of the Unix epoch, a time before it
    /// is its seconds rounded down with the nanoseconds above them, and the seconds (at most 2^64 / 10^7) fit an
    /// `Int64`.
    ///
    /// - Parameter value: The FILETIME's 64 bits.
    @inlinable
    init(windowsFileTime value: UInt64) {
        let epoch: UInt64 = 116_444_736_000_000_000
        if value >= epoch {
            let ticks = value &- epoch
            self.init(seconds: Int64(ticks / 10_000_000), nanoseconds: UInt32(ticks % 10_000_000) &* 100)
        } else {
            let ticks = epoch &- value
            let seconds = (ticks &+ 9_999_999) / 10_000_000
            self.init(seconds: -Int64(seconds), nanoseconds: UInt32(seconds &* 10_000_000 &- ticks) &* 100)
        }
    }

    /// The instant a civil date and time in UTC names.
    ///
    /// - Parameter dateTime: The date and time (a leap second reads as the next day's first second).
    @inlinable
    init(_ dateTime: UTCDateTime) {
        self.init(seconds: dateTime.secondsSince1970)
    }
}

public extension UTCDateTime {
    /// The civil date and time of `timestamp`'s second, in UTC (the nanoseconds dropped).
    ///
    /// - Parameter timestamp: The instant.
    /// - Throws: `BytesError.invalidValue` if its year is outside ``minimumYear`` through ``maximumYear``.
    @inlinable
    init(_ timestamp: Timestamp) throws(BytesError) {
        try self.init(secondsSince1970: timestamp.seconds)
    }
}
