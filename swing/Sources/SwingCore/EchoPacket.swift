internal import Bytes

/// The ICMP message that's sent again and again: each time only its number and its time are new, and so is what it costs, whatever its size.
public struct EchoPacket {
    /// ICMP's header.
    static let headerByteCount = 8
    /// The time at the start of the data: seconds and microseconds.
    static let stampByteCount = 8

    /// The header, the request's own fields, and as much data as is ever sent.
    private var bytes: [UInt8]
    /// Where the data begins.
    let dataOffset: Int
    /// The message's bytes now; negative or short of a header for sizes that make no sense.
    private(set) var byteCount: Int
    /// The checksum of what stays the same.
    private var payloadChecksum = InternetChecksum.initialValue
    /// Whether there's a checksum to make: ICMPv6's is the system's to make, because it counts the addresses too.
    private let hasChecksum: Bool

    /// - Parameters:
    ///   - isIPv4: Whether it's ICMP's, or an ICMPv6 echo request.
    ///   - identifier: As it's in the packet, its first byte the lower.
    ///   - capacity: The most data there will be.
    init(_ request: PingSettings.Request, isIPv4: Bool, identifier: UInt16, pattern: [UInt8]?, byteCount: Int, capacity: Int) {
        dataOffset = Self.headerByteCount + request.fieldByteCount
        bytes = [UInt8](repeating: 0, count: dataOffset + max(capacity, 0) + Self.stampByteCount)
        self.byteCount = 0
        hasChecksum = isIPv4
        bytes[0] = isIPv4 ? request.rawValue : ControlMessage6.request
        (bytes[4], bytes[5]) = (UInt8(truncatingIfNeeded: identifier), UInt8(truncatingIfNeeded: identifier >> 8))
        for index in Self.stampByteCount..<max(capacity, Self.stampByteCount) {
            bytes[dataOffset + index] = pattern.map { $0[(index - Self.stampByteCount) % $0.count] } ?? UInt8(truncatingIfNeeded: index)
        }
        setByteCount(byteCount)
    }

    /// Sets how much data is sent.
    mutating func setByteCount(_ count: Int) {
        byteCount = dataOffset + count
        guard hasChecksum, byteCount > changingByteCount else { return }
        payloadChecksum = InternetChecksum.checksum(bytes.span.bytes.extracting(changingByteCount..<byteCount))
    }

    /// The header, the fields, and the time: an even number.
    private var changingByteCount: Int { dataOffset + Self.stampByteCount }

    /// Whether the data has room for the time.
    var hasStamp: Bool { byteCount >= changingByteCount }

    /// Writes the next message's number and time.
    ///
    /// - Returns: The time as it's in the data, or 0.
    mutating func prepare(number: Int, time: WallTime, isTimestamp: Bool) -> UInt64 {
        (bytes[2], bytes[3]) = (0, 0)
        (bytes[6], bytes[7]) = (UInt8(truncatingIfNeeded: number >> 8), UInt8(truncatingIfNeeded: number))
        if isTimestamp { set(time.millisecondsOfDay, at: Self.headerByteCount) }
        if hasStamp {
            set(UInt32(truncatingIfNeeded: time.seconds), at: dataOffset)
            set(UInt32(truncatingIfNeeded: time.microseconds), at: dataOffset + 4)
        }
        guard byteCount >= Self.headerByteCount else { return 0 }
        if hasChecksum {
            let checksum = InternetChecksum.checksum(bytes.span.bytes.extracting(..<min(byteCount, changingByteCount)), continuing: hasStamp ? payloadChecksum : InternetChecksum.initialValue)
            (bytes[2], bytes[3]) = (UInt8(truncatingIfNeeded: checksum >> 8), UInt8(truncatingIfNeeded: checksum))
        }
        return hasStamp ? message.integer(at: dataOffset, byteCount: 8, .bigEndian) : 0
    }

    @inline(__always)
    private mutating func set(_ value: UInt32, at offset: Int) {
        for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
    }

    /// The message.
    public var message: RawSpan {
        @_lifetime(borrow self) borrowing get { bytes.span.bytes.extracting(..<max(byteCount, 0)) }
    }

    /// The first `count` bytes there are from the request's fields on, sent or not yet.
    func bytesAfterHeader(_ count: Int) -> ArraySlice<UInt8> { bytes[Self.headerByteCount..<min(Self.headerByteCount + max(count, 0), bytes.count)] }

    /// Where `data`, received, isn't what was sent; `nil` if it is.
    ///
    /// - Parameter count: How much was sent.
    func firstDifference(in data: RawSpan, of count: Int) -> Int? {
        // (A number that nobody sent can belong to a size that a sweep never gets to.)
        let end = min(count, data.byteCount, bytes.count - dataOffset)
        // The time isn't compared. (Where there was no room for it, there were zeros.)
        let start = count >= Self.stampByteCount ? Self.stampByteCount : 0
        guard start < end else { return nil }
        let own = bytes.span.bytes.extracting(dataOffset..<(dataOffset + end))
        if start == 0 {
            for index in 0..<end where data.byte(at: index) != 0 { return index }
            return nil
        }
        if own.extracting(start...).bytesEqual(data.extracting(start..<end)) { return nil }
        return (start..<end).first { own.byte(at: $0) != data.byte(at: $0) }
    }
}

/// The time of day, as `gettimeofday` has it.
public struct WallTime: Sendable {
    public var seconds: Int, microseconds: Int

    public init(seconds: Int, microseconds: Int) {
        self.seconds = seconds
        self.microseconds = microseconds
    }

    /// ICMP's own time: milliseconds since midnight, UTC.
    var millisecondsOfDay: UInt32 { UInt32(truncatingIfNeeded: seconds % 86400 * 1000 + microseconds / 1000) }
}
