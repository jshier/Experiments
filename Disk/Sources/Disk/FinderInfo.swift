import Bytes
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A file's Finder information as the `com.apple.FinderInfo` extended attribute holds it: 32 bytes, the classic `FInfo`
/// (type, creator, flags, location, folder) then `FXInfo` (icon, script, extended flags, comment, put-away folder),
/// big-endian.
///
/// The `FXInfo` half is kept as stored (``extendedInfo``): the formats and Apple's tools agree on its bytes, not on
/// its fields' names.
public struct FinderInfo: Sendable, Hashable {
    /// The file type (`TEXT`, `APPL`): bytes 0–3.
    public var type: FourCharacterCode
    /// The creator (`ttxt`, `MSWD`): bytes 4–7.
    public var creator: FourCharacterCode
    /// The Finder flags (`kIsInvisible` 0x4000, `kHasCustomIcon` 0x0400, …): bytes 8–9.
    public var flags: UInt16
    /// The icon's place in its window, vertical then horizontal, and the window's (folder's) ID: bytes 10–15.
    public var vertical: UInt16
    public var horizontal: UInt16
    public var folder: UInt16
    /// `FXInfo`, bytes 16–31: byte 8 of it (24 of the whole) the extended flags MacBinary III stores, 9 the script.
    public var extendedInfo: InlineArray<16, UInt8>

    /// Finder information from its fields.
    public init(
        type: FourCharacterCode, creator: FourCharacterCode, flags: UInt16, vertical: UInt16 = 0, horizontal: UInt16 = 0, folder: UInt16 = 0,
        extendedInfo: InlineArray<16, UInt8> = InlineArray(repeating: 0)
    ) {
        self.type = type
        self.creator = creator
        self.flags = flags
        self.vertical = vertical
        self.horizontal = horizontal
        self.folder = folder
        self.extendedInfo = extendedInfo
    }

    /// All zeros: no type, creator, or flags.
    public init() {
        self.init(type: FourCharacterCode(rawValue: 0), creator: FourCharacterCode(rawValue: 0), flags: 0)
    }

    /// The first 32 bytes of `stored` (zeros past its end).
    public init(_ stored: RawSpan) {
        var bytes = InlineArray<32, UInt8>(repeating: 0)
        for index in 0..<min(32, stored.byteCount) {
            bytes[index] = stored.load(fromByteOffset: index, as: UInt8.self)
        }
        var extended = InlineArray<16, UInt8>(repeating: 0)
        for index in 0..<16 {
            extended[index] = bytes[16 + index]
        }
        self.init(
            type: FourCharacterCode(rawValue: Self.load(bytes, at: 0, count: 4)), creator: FourCharacterCode(rawValue: Self.load(bytes, at: 4, count: 4)), flags: UInt16(Self.load(bytes, at: 8, count: 2)),
            vertical: UInt16(Self.load(bytes, at: 10, count: 2)), horizontal: UInt16(Self.load(bytes, at: 12, count: 2)), folder: UInt16(Self.load(bytes, at: 14, count: 2)), extendedInfo: extended
        )
    }

    /// The 32 bytes.
    public var bytes: InlineArray<32, UInt8> {
        var bytes = InlineArray<32, UInt8>(repeating: 0)
        Self.store(type.rawValue, at: 0, count: 4, in: &bytes)
        Self.store(creator.rawValue, at: 4, count: 4, in: &bytes)
        Self.store(UInt32(flags), at: 8, count: 2, in: &bytes)
        Self.store(UInt32(vertical), at: 10, count: 2, in: &bytes)
        Self.store(UInt32(horizontal), at: 12, count: 2, in: &bytes)
        Self.store(UInt32(folder), at: 14, count: 2, in: &bytes)
        for index in 0..<16 {
            bytes[16 + index] = extendedInfo[index]
        }
        return bytes
    }

    /// `count` bytes of `bytes` at `offset`, big-endian.
    private static func load(_ bytes: InlineArray<32, UInt8>, at offset: Int, count: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<count {
            value = value << 8 | UInt32(bytes[offset + index])
        }
        return value
    }

    /// `value`'s low `count` bytes into `bytes` at `offset`, big-endian.
    private static func store(_ value: UInt32, at offset: Int, count: Int, in bytes: inout InlineArray<32, UInt8>) {
        for index in 0..<count {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> UInt32(8 * (count - 1 - index)))
        }
    }

    public static func ==(lhs: FinderInfo, rhs: FinderInfo) -> Bool {
        lhs.type == rhs.type && lhs.creator == rhs.creator && lhs.flags == rhs.flags && lhs.vertical == rhs.vertical
            && lhs.horizontal == rhs.horizontal && lhs.folder == rhs.folder
            && lhs.extendedInfo.span.bytes.bytesEqual(rhs.extendedInfo.span.bytes)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(type)
        hasher.combine(creator)
        hasher.combine(flags)
        hasher.combine(vertical)
        hasher.combine(horizontal)
        hasher.combine(folder)
        for index in 0..<16 {
            hasher.combine(extendedInfo[index])
        }
    }

    /// Whether every byte is 0 (then no attribute is written).
    public var isZero: Bool {
        var any = UInt32(flags | vertical | horizontal | folder) | type.rawValue | creator.rawValue
        for index in 0..<16 {
            any |= UInt32(extendedInfo[index])
        }
        return any == 0
    }
}

/// A classic Mac OS four-character code (`OSType`): a file type or creator.
public struct FourCharacterCode: RawRepresentable, Sendable, Hashable, CustomStringConvertible {
    /// The code, big-endian (`TEXT` is 0x5445_5854).
    public var rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// The four characters (Mac Roman; printable ASCII as it is, others as `\u{…}` escapes of their byte).
    public var description: String {
        var text = ""
        for shift in stride(from: 24, through: 0, by: -8) {
            let byte = UInt8(truncatingIfNeeded: rawValue >> UInt32(shift))
            text += byte >= 0x20 && byte < 0x7F ? String(UnicodeScalar(byte)) : "\\u{\(String(byte, radix: 16))}"
        }
        return text
    }
}

/// Dates in the classic Mac formats' units.
public extension Timestamp {
    /// Seconds from 1904-01-01 to 1970-01-01.
    static var macEpochOffset: Int64 { 2_082_844_800 }
    /// Seconds from 1970-01-01 to 2000-01-01 (AppleSingle version 2's epoch).
    static var appleSingleEpochOffset: Int64 { 946_684_800 }

    /// A classic Mac OS date: seconds since 1904-01-01 00:00 in the local time zone (MacBinary's, AppleSingle version
    /// 1's, StuffIt's; Apple's `macbinary` and unar read them as local time), with the zone's offset at that date
    /// (daylight saving included). 0 is no date: `nil`.
    init?(macLocal seconds: UInt32) {
        guard seconds != 0 else { return nil }
        // The local wall-clock time, then the zone's offset at that moment (`mktime` with daylight saving unknown).
        var wall = time_t(Int64(seconds) - Self.macEpochOffset)
        // Unsafe (the next three): `tm` holds a pointer (its zone's name). Safe: zeroed here, then filled by `gmtime_r`
        // with a static string or `nil`; only its integer fields are read or set.
        var fields = unsafe tm()
        // Unsafe (both calls): pointers to locals, for the calls. Safe: each writes or reads one `tm`/`time_t` it's
        // given, during the call.
        guard unsafe gmtime_r(&wall, &fields) != nil else { return nil }
        unsafe fields.tm_isdst = -1
        let utc = unsafe mktime(&fields)
        self.init(seconds: Int64(utc == -1 ? wall : utc))
    }

    /// AppleSingle version 2's date: signed seconds since 2000-01-01 00:00 UTC; 0x8000_0000 is no date: `nil`.
    init?(appleSingle value: UInt32) {
        guard value != 0x8000_0000 else { return nil }
        self.init(seconds: Int64(Int32(bitPattern: value)) + Self.appleSingleEpochOffset)
    }
}
