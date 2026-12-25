/// The Internet's checksum (RFC 1071): what IPv4, ICMP, UDP, and TCP headers carry. The complement of the sum of 16-bit big-endian words, with its carries added
/// back in; a last odd byte counts as a word whose other half is zero.
///
/// ```swift
/// var checksum = InternetChecksum()
/// checksum.update(header)
/// checksum.update(payload)
/// message.storeBytes(of: checksum.value.bigEndian, toByteOffset: 2, as: UInt16.self)
/// ```
///
/// The bytes of a message that has its checksum in place sum up to 0: `InternetChecksum.checksum(message) == 0`.
///
/// Adding is all there is to it, so pieces can come in any order, as long as each begins at an even offset. For messages of which most stays the same, sum up that part
/// once, and go on from a copy for each message:
///
/// ```swift
/// var same = InternetChecksum()
/// same.update(payload)
/// …
/// var checksum = same
/// checksum.update(changedHeader)
/// ```
public struct InternetChecksum: RunningChecksum {
    public static var initialValue: UInt16 { 0xFFFF }

    /// The sum, in this machine's byte order: swapping the bytes of every word swaps those of the sum (RFC 1071 §2B). Below 2^32 after every update.
    private var sum: UInt64
    /// Whether an odd number of bytes was added: the next ones are the other halves of their words.
    private var isOdd = false

    /// - Parameter value: The checksum of an even number of earlier bytes.
    public init(continuing value: UInt16) { sum = UInt64((~value).bigEndian) }

    public var value: UInt16 { ~Self.folded(sum).bigEndian }

    public mutating func update(_ bytes: RawSpan) {
        let own = Self.folded(Self.sum(bytes))
        sum = UInt64(Self.folded(sum)) &+ UInt64(isOdd ? own.byteSwapped : own)
        if bytes.byteCount & 1 != 0 { isOdd.toggle() }
    }

    /// The checksum of `bytes` following an even number of bytes whose checksum is `value`.
    public static func checksum(_ bytes: RawSpan, continuing value: UInt16) -> UInt16 {
        var checksum = Self(continuing: value)
        checksum.update(bytes)
        return checksum.value
    }

    /// 32-bit words into 64-bit sums, which 16 GB of ones don't fill.
    private static func sum(_ bytes: RawSpan) -> UInt64 {
        var sum: UInt64 = 0, offset = 0
        let count = bytes.byteCount
        // Unsafe: loads at offsets that aren't checked. Safe: each ends within the `count` bytes there are.
        while offset &+ 4 <= count {
            sum &+= unsafe UInt64(bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt32.self))
            offset &+= 4
        }
        if offset &+ 2 <= count {
            sum &+= unsafe UInt64(bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt16.self))
            offset &+= 2
        }
        if offset < count { sum &+= unsafe UInt64((UInt16(bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt8.self)) << 8).bigEndian) }
        return sum
    }

    /// The sum with its carries added back in, in 16 bits.
    @inline(__always)
    private static func folded(_ sum: UInt64) -> UInt16 {
        // (2^16 is 1 here: the four halves are added, and twice what that carries.)
        var rest = (sum & 0xFFFF_FFFF) &+ (sum >> 32)
        rest = (rest & 0xFFFF) &+ (rest >> 16 & 0xFFFF) &+ (rest >> 32)
        rest = (rest & 0xFFFF) &+ (rest >> 16)
        return UInt16(truncatingIfNeeded: (rest & 0xFFFF) &+ (rest >> 16))
    }
}
