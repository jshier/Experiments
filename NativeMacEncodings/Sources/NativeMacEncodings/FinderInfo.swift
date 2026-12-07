import Bytes
import BytesMacros
import Darwin
import Disk

/// A file's Finder information as the `com.apple.FinderInfo` extended attribute holds it: 32 bytes, the classic `FInfo`
/// (type, creator, flags, location, folder) then `FXInfo` (icon, script, extended flags, comment, put-away folder),
/// big-endian.
///
/// The `FXInfo` half is kept as stored (``extendedInfo``): the formats and Apple's tools agree on its bytes, not on
/// its fields' names.
@BinaryRecord(.bigEndian)
public struct FinderInfo: Sendable, Hashable {
    /// The file type (`TEXT`, `APPL`): bytes 0–3.
    @Field(Byte4.self) public var type: FourCharacterCode
    /// The creator (`ttxt`, `MSWD`): bytes 4–7.
    @Field(Byte4.self) public var creator: FourCharacterCode
    /// The Finder flags (`kIsInvisible` 0x4000, `kHasCustomIcon` 0x0400, …): bytes 8–9.
    @Field(Byte2.self) public var flags: UInt16
    /// The icon's place in its window, vertical then horizontal, and the window's (folder's) ID: bytes 10–15.
    @Field(Byte2.self) public var vertical: UInt16
    @Field(Byte2.self) public var horizontal: UInt16
    @Field(Byte2.self) public var folder: UInt16
    /// `FXInfo`, bytes 16–31: byte 8 of it (24 of the whole) the extended flags MacBinary III stores, 9 the script.
    @Field(Byte.self, count: 16) public var extendedInfo: InlineArray<16, UInt8>

    /// All zeros: no type, creator, or flags.
    public init() {
        self.init(
            type: FourCharacterCode(rawValue: 0), creator: FourCharacterCode(rawValue: 0), flags: 0, vertical: 0, horizontal: 0, folder: 0,
            extendedInfo: InlineArray(repeating: 0)
        )
    }

    /// The first 32 bytes of `stored` (zeros past its end).
    init(_ stored: RawSpan) {
        var bytes = InlineArray<32, UInt8>(repeating: 0)
        for index in 0..<min(32, stored.byteCount) {
            bytes[index] = stored.load(fromByteOffset: index, as: UInt8.self)
        }
        var reader = AlignedBytesReader(bytes.span.bytes)
        // Can't fail: 32 bytes, and every field takes any value.
        self = (try? reader.read(FinderInfo.self)) ?? FinderInfo()
    }

    /// The 32 bytes.
    public var bytes: InlineArray<32, UInt8> {
        var bytes = InlineArray<32, UInt8>(repeating: 0)
        var output = bytes.mutableSpan
        var writer = AlignedBytesWriter(&output)
        // Can't fail: the record's 32 bytes, into 32.
        try? writer.write(self)
        return bytes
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

    /// The Finder flags Apple's `binhex` and `applesingle` keep when they decode (Archive Utility runs them): the label
    /// color, `kIsShared`, `kHasCustomIcon`, `kIsStationery`, `kHasBundle`, `kIsAlias`. `kIsOnDesk`, `kHasBeenInited`,
    /// `kNameLocked`, `kIsInvisible`, and the reserved bits are cleared (measured bit by bit, macOS 27.2).
    static let keptFlags: UInt16 = 0xAC4E
    /// The Finder flags Apple's `macbinary` keeps: the whole low byte (`kIsOnDesk`, the color, `kIsShared`, …), bit 9,
    /// `kHasCustomIcon`, `kIsStationery`, `kIsInvisible`; `kHasBeenInited`, `kNameLocked`, `kHasBundle`, and `kIsAlias`
    /// are cleared (measured bit by bit).
    static let macBinaryKeptFlags: UInt16 = 0x4EFF
    /// The extended flags byte (`FXInfo` offset 8) keeps only 0x04 in both tools.
    static let keptExtendedFlags: UInt8 = 0x04

    /// The bytes as the `FInfo` and `FXInfo` records Apple's tools write from AppleSingle's Finder info entry: flags
    /// masked, `FXInfo`'s extended flags masked and its comment ID cleared, the rest as stored.
    mutating func maskForAppleSingle() {
        flags &= Self.keptFlags
        extendedInfo[8] &= Self.keptExtendedFlags
        extendedInfo[12] = 0
        extendedInfo[13] = 0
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

/// Dates in the formats' units.
enum MacDates {
    /// Seconds from 1904-01-01 to 1970-01-01.
    static let macEpochOffset: Int64 = 2_082_844_800
    /// Seconds from 1970-01-01 to 2000-01-01 (AppleSingle version 2's epoch).
    static let appleSingleEpochOffset: Int64 = 946_684_800

    /// A classic Mac OS date: seconds since 1904-01-01 00:00 in the local time zone (MacBinary's and AppleSingle
    /// version 1's; Apple's `macbinary` and unar read them as local time). 0 is no date.
    static func local(_ seconds: UInt32) -> Timestamp? {
        guard seconds != 0 else { return nil }
        // The local wall-clock time, then the zone's offset at that moment (`mktime` with daylight saving unknown).
        var wall = time_t(Int64(seconds) - macEpochOffset)
        // Unsafe (the next three): `tm` holds a pointer (its zone's name). Safe: zeroed here, then filled by `gmtime_r`
        // with a static string or `nil`; only its integer fields are read or set.
        var fields = unsafe tm()
        // Unsafe (both calls): pointers to locals, for the calls. Safe: each writes or reads one `tm`/`time_t` it's
        // given, during the call.
        guard unsafe gmtime_r(&wall, &fields) != nil else { return nil }
        unsafe fields.tm_isdst = -1
        let utc = unsafe mktime(&fields)
        return Timestamp(seconds: Int64(utc == -1 ? wall : utc))
    }

    /// AppleSingle version 2's date: signed seconds since 2000-01-01 00:00 UTC; 0x8000_0000 is no date.
    static func appleSingle(_ value: UInt32) -> Timestamp? {
        guard value != 0x8000_0000 else { return nil }
        return Timestamp(seconds: Int64(Int32(bitPattern: value)) + appleSingleEpochOffset)
    }
}
