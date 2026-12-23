import Bytes

// The Apple Archive stream inside the container (libAppleArchive's `aa` format, magic `AA01`; older archives
// use `YAA1`). Entries follow one another with no index:
//
//     "AA01" | header size u16 (whole header, magic included) | fields... | blobs...
//
// A field is a 3-letter key and a 1-character subtype that gives its value's size:
//
//     '*'                  flag, no value
//     '1' '2' '4' '8'      unsigned integer of that many bytes
//     'P'                  string: u16 size, bytes (no terminator)
//     'T'                  timespec: u64 seconds, u32 nanoseconds;  'S': u64 seconds
//     'F' 'G' 'H' 'I' 'J'  hash: CRC-32 (4), SHA-1 (20), SHA-256 (32), SHA-384 (48), SHA-512 (64)
//     'A' 'B' 'C'          blob of u16, u32, u64 size: the bytes follow the header, in field order
//
// Xcode's entries are `TYP1 PAT_P UID1 GID1 MOD2` (directories), plus `DATA|DATB FLG1 AFT1` for files and `LNKP`
// for links. `AFT` (not in Apple's headers) is the file's on-disk compression, a `decmpfs` type: 13 (LZBITMAP
// in the `decmpfs` attribute) or 14 (LZBITMAP chunks in the resource fork); `FLG` then has `UF_COMPRESSED`.

/// An entry's type: the `TYP` field, an ASCII letter.
public enum AAEntryType: UInt8, Sendable {
    case regularFile = 0x46 // "F"
    case directory = 0x44 // "D"
    case symbolicLink = 0x4C // "L"
    case fifo = 0x50 // "P"
    case characterDevice = 0x43 // "C"
    case blockDevice = 0x42 // "B"
    case socket = 0x53 // "S"
    case whiteout = 0x57 // "W"
    case door = 0x52 // "R"
    case port = 0x54 // "T"
    case metadata = 0x4D // "M"
}

/// A byte range inside a header, as offsets from its start.
public struct AAHeaderRange: Sendable, Equatable {
    public var offset: Int
    public var count: Int

    public init(offset: Int, count: Int) {
        self.offset = offset
        self.count = count
    }

    /// Whether the range holds no bytes.
    public var isEmpty: Bool {
        count == 0
    }
}

/// One entry's header, parsed. Strings are ranges of the header's bytes, so parsing allocates nothing.
public struct AAEntryHeader: Sendable, Equatable {
    /// The header's size, magic included.
    public var byteCount = 0
    public var type: AAEntryType?
    /// A sparse file in a tar: `data`'s count is its size, holes included, and ``blobByteCount`` the bytes stored for it. Not
    /// an Apple Archive field.
    public var isSparse = false
    public var path: AAHeaderRange?
    public var linkTarget: AAHeaderRange?
    public var uid: UInt32?
    public var gid: UInt32?
    /// Permissions: the low 12 bits of `st_mode`.
    public var mode: UInt16?
    /// `st_flags`.
    public var flags: UInt32?
    /// The on-disk compression to use: a `decmpfs` type (13, 14).
    public var diskCompression: UInt32?
    public var modificationTime: Timestamp?
    public var creationTime: Timestamp?
    /// Hard link, clone, and identical-data cluster ids.
    public var hardLinkCluster: UInt64?
    public var cloneCluster: UInt64?
    /// Another name for the entry at this path (a range of the header's bytes, as `path` is): a tar archive's hard
    /// link, which names an earlier entry rather than a cluster. Not an Apple Archive field.
    public var hardLinkTarget: AAHeaderRange?
    /// The file's contents: offset from the end of the header (after earlier blobs) and size.
    public var data: AAHeaderRange?
    /// Extended attributes (`XAT`): offset from the end of the header and size.
    public var extendedAttributes: AAHeaderRange?
    /// The access control list (`ACL`): offset from the end of the header and size.
    public var accessControlList: AAHeaderRange?
    /// A device's `st_rdev` (`DEV`), for character and block devices.
    public var device: UInt64?
    /// Every blob's bytes, together: what follows the header before the next entry.
    public var blobByteCount = 0
    /// Whether the file may go on past ``data``, its size known only at its end: a package's file over 8 GB, in members of 1 GiB
    /// (``StreamFormat/segmentedCpio(memberSize:)``). Not an Apple Archive field.
    public var mayContinue = false

    public init() {}

    /// The bytes the archive stores of the file: its size, or a sparse one's without its holes.
    var storedDataByteCount: Int { isSparse ? blobByteCount : data?.count ?? 0 }

    public static func ==(a: Self, b: Self) -> Bool {
        a.byteCount == b.byteCount && a.type == b.type && a.path == b.path && a.linkTarget == b.linkTarget
            && a.uid == b.uid && a.gid == b.gid && a.mode == b.mode && a.flags == b.flags
            && a.diskCompression == b.diskCompression && a.modificationTime == b.modificationTime
            && a.hardLinkCluster == b.hardLinkCluster && a.cloneCluster == b.cloneCluster
            && a.data?.offset == b.data?.offset && a.data?.count == b.data?.count
            && a.extendedAttributes?.offset == b.extendedAttributes?.offset
            && a.extendedAttributes?.count == b.extendedAttributes?.count
            && a.accessControlList?.offset == b.accessControlList?.offset
            && a.accessControlList?.count == b.accessControlList?.count && a.device == b.device
            && a.blobByteCount == b.blobByteCount && a.mayContinue == b.mayContinue && a.isSparse == b.isSparse
    }
}

public enum AppleArchive {
    /// The smallest header: magic and size.
    public static var minimumHeaderByteCount: Int { 6 }

    /// The room before each decoded block for a header that starts in the block before, which the walkers copy there to
    /// make it contiguous (BytesCompressionAsync's carry region, `BlockBufferPool.carry`): a header is at most 65,535
    /// bytes (its size is 16 bits), and so are a cpio entry's header, name, and link target here
    /// (``CpioWalker/maximumHeaderAndName``). Sources nothing walks (decryption to a file) need none.
    public static var headerCarryCapacity: Int { 65_536 }

    /// Whether `bytes` start a plain Apple Archive stream (`AA01` or `YAA1`): `false` for fewer than 4 bytes.
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        EntryPrefix.hasMagic(bytes)
    }

    /// The size of the header starting at `bytes`, from its first 6 bytes.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` if the magic isn't `AA01` or `YAA1`, or the size is under 6.
    @inline(__always)
    public static func headerByteCount(_ bytes: RawSpan) throws(AEAError) -> Int {
        var reader = AlignedBytesReader(bytes)
        // A typed region, the checks outside it: an untyped `do` boxes every error it rethrows.
        let prefix = try rethrowing(as: { AEAError.invalidArchive($0 == .mismatch ? "no entry magic" : "truncated header") }) {
            () throws(BytesError) in try reader.read(EntryPrefix.self)
        }
        guard prefix.size >= minimumHeaderByteCount else { throw .invalidArchive("header size \(prefix.size)") }
        return prefix.size
    }

    /// Parses one entry's header.
    ///
    /// - Parameters:
    ///   - header: Exactly the header's bytes (``headerByteCount(_:)`` of them).
    ///   - maximumMetadataByteCount: The most its extended attributes (`XAT`) and ACL (`ACL`) blobs may take together.
    /// - Throws: ``AEAError/invalidArchive(_:)`` for an unknown subtype, a field running past the header, a repeated
    ///   `DAT`, blobs over `maximumMetadataByteCount`, or a time with a billion nanoseconds or more.
    public static func parseHeader(_ header: RawSpan, maximumMetadataByteCount: Int = .max) throws(AEAError) -> AAEntryHeader {
        var entry = AAEntryHeader()
        entry.byteCount = header.byteCount
        var reader = AlignedBytesReader(header)
        // The fields' reads throw `BytesError` (a field running past the header); what they hold that's wrong comes back
        // as a value. Both typed: an untyped `do` boxes every error it rethrows.
        let problem = try rethrowing(as: { fieldPastEnd(reader.located($0).byteOffset) }) { () throws(BytesError) in
            try parseFields(&reader, &entry, maximumMetadataByteCount)
        }
        if let problem { throw problem }
        return entry
    }

    /// A field running past its header's end, the read that failed at `offset` in the header (its key, or the part of
    /// its value that's cut short). Out of line: the message is built only on this path.
    @inline(never)
    private static func fieldPastEnd(_ offset: Int) -> AEAError {
        .invalidArchive("a field runs past its header (at byte \(offset))")
    }

    /// The fields after the magic and size, into `entry`.
    ///
    /// - Returns: What's wrong with a field's value, or `nil`.
    /// - Throws: `BytesError` when a field runs past the header.
    @inline(__always)
    private static func parseFields(
        _ reader: inout AlignedBytesReader, _ entry: inout AAEntryHeader, _ maximumMetadataByteCount: Int
    ) throws(BytesError) -> AEAError? {
        try reader.skip(byteCount: minimumHeaderByteCount)
        while reader.remainingByteCount > 0 {
            let field = try reader.read(Byte4.self, .bigEndian)
            // The common fields by their whole 4 bytes, key and subtype.
            switch field {
            case Byte4(ascii: "TYP1").bigEndian:
                let raw = try reader.read(UInt8.self)
                guard let type = AAEntryType(rawValue: raw) else { return .invalidArchive("entry type \(raw)") }
                entry.type = type
            case Byte4(ascii: "PATP").bigEndian:
                entry.path = try string(&reader)
            case Byte4(ascii: "UID1").bigEndian:
                entry.uid = try reader.read(UInt32.self, as: Byte.self)
            case Byte4(ascii: "GID1").bigEndian:
                entry.gid = try reader.read(UInt32.self, as: Byte.self)
            case Byte4(ascii: "MOD2").bigEndian:
                entry.mode = try reader.read(Byte2.self, .littleEndian)
            case Byte4(ascii: "FLG1").bigEndian:
                entry.flags = try reader.read(UInt32.self, as: Byte.self)
            case Byte4(ascii: "AFT1").bigEndian:
                entry.diskCompression = try reader.read(UInt32.self, as: Byte.self)
            case Byte4(ascii: "LNKP").bigEndian:
                entry.linkTarget = try string(&reader)
            case Byte4(ascii: "DATA").bigEndian:
                if let problem = try addData(&entry, count: Int(reader.read(Byte2.self, .littleEndian))) { return problem }
            case Byte4(ascii: "DATB").bigEndian:
                if let problem = try addData(&entry, count: Int(reader.read(Byte4.self, .littleEndian))) { return problem }
            default:
                if let problem = try parseField(field, &reader, &entry, maximumMetadataByteCount) { return problem }
            }
        }
        return nil
    }

    @inline(__always)
    private static func string(_ reader: inout AlignedBytesReader) throws(BytesError) -> AAHeaderRange {
        let count = try Int(reader.read(Byte2.self, .littleEndian))
        let offset = reader.byteOffset
        try reader.skip(byteCount: count)
        return AAHeaderRange(offset: offset, count: count)
    }

    /// Records the contents' blob, or what's wrong: a second one.
    @inline(__always)
    private static func addData(_ entry: inout AAEntryHeader, count: Int) -> AEAError? {
        guard entry.data == nil else { return .invalidArchive("two DAT fields") }
        entry.data = AAHeaderRange(offset: entry.blobByteCount, count: count)
        return addBlob(&entry, count: count)
    }

    /// Adds a blob's size to the header's total, which stays below 2^62 as each blob's size does (so a position in the
    /// stream plus the total can't overflow either), or what's wrong: blobs larger than that together.
    @inline(__always)
    private static func addBlob(_ entry: inout AAEntryHeader, count: Int) -> AEAError? {
        // `blobByteCount` is below 2^62 and `count` is non-negative: the subtraction can't overflow.
        guard count < (1 << 62) - entry.blobByteCount else { return .invalidArchive("blob sizes") }
        entry.blobByteCount &+= count
        return nil
    }

    /// A field's 3-letter key, for errors.
    private static func keyName(_ key: UInt32) -> String {
        String(decoding: [UInt8(truncatingIfNeeded: key >> 16), UInt8(truncatingIfNeeded: key >> 8), UInt8(truncatingIfNeeded: key)], as: UTF8.self)
    }

    /// Any other field, by its subtype: the values Xcode's archives don't use, or other widths.
    ///
    /// - Returns: What's wrong with the field's value, or `nil`.
    /// - Throws: `BytesError` when it runs past the header.
    @inline(never)
    private static func parseField(
        _ field: UInt32, _ reader: inout AlignedBytesReader, _ entry: inout AAEntryHeader, _ maximumMetadataByteCount: Int
    ) throws(BytesError) -> AEAError? {
        let key = field >> 8
        let subtype = UInt8(truncatingIfNeeded: field)
        func keyIs(_ name: Byte4) -> Bool { key == name.bigEndian >> 8 }
        switch subtype {
        case 0x2A: // "*": a flag
            break
        case 0x31, 0x32, 0x34, 0x38: // "1" "2" "4" "8"
            let value = try reader.read(UInt64.self, byteCount: Int(subtype &- 0x30), .littleEndian)
            if keyIs("TYP*") {
                guard let type = AAEntryType(rawValue: UInt8(truncatingIfNeeded: value)) else {
                    return .invalidArchive("entry type \(value)")
                }
                entry.type = type
            } else if keyIs("UID*") {
                entry.uid = UInt32(truncatingIfNeeded: value)
            } else if keyIs("GID*") {
                entry.gid = UInt32(truncatingIfNeeded: value)
            } else if keyIs("MOD*") {
                entry.mode = UInt16(truncatingIfNeeded: value)
            } else if keyIs("FLG*") {
                entry.flags = UInt32(truncatingIfNeeded: value)
            } else if keyIs("AFT*") {
                entry.diskCompression = UInt32(truncatingIfNeeded: value)
            } else if keyIs("HLC*") {
                entry.hardLinkCluster = value
            } else if keyIs("CLC*") {
                entry.cloneCluster = value
            } else if keyIs("DEV*") {
                entry.device = value
            }
        case 0x50: // "P": a string
            let range = try string(&reader)
            if keyIs("PAT*") { entry.path = range } else if keyIs("LNK*") { entry.linkTarget = range }
        case 0x54, 0x53: // "T": seconds and nanoseconds; "S": seconds
            let seconds = try Int64(bitPattern: reader.read(Byte8.self, .littleEndian))
            let nanoseconds = subtype == 0x54 ? try reader.read(Byte4.self, .littleEndian) : 0
            // A `timespec`'s nanoseconds are below a second (`setattrlist` refuses the rest with `EINVAL`, after the
            // entry is made: review 2026-11-23, minor).
            guard nanoseconds < 1_000_000_000 else { return .invalidArchive("\(keyName(key)) nanoseconds \(nanoseconds)") }
            if keyIs("MTM*") {
                entry.modificationTime = Timestamp(seconds: seconds, nanoseconds: nanoseconds)
            } else if keyIs("CTM*") {
                entry.creationTime = Timestamp(seconds: seconds, nanoseconds: nanoseconds)
            }
        case 0x46: try reader.skip(byteCount: 4) // "F": CRC-32
        case 0x47: try reader.skip(byteCount: 20) // "G": SHA-1
        case 0x48: try reader.skip(byteCount: 32) // "H": SHA-256
        case 0x49: try reader.skip(byteCount: 48) // "I": SHA-384
        case 0x4A: try reader.skip(byteCount: 64) // "J": SHA-512
        case 0x41, 0x42, 0x43: // "A" "B" "C": blobs of 16-, 32-, 64-bit size
            let count: Int
            switch subtype {
            case 0x41: count = try Int(reader.read(Byte2.self, .littleEndian))
            case 0x42: count = try Int(reader.read(Byte4.self, .littleEndian))
            default:
                let wide = try reader.read(Byte8.self, .littleEndian)
                guard wide < 1 << 62 else { return .invalidArchive("blob size") }
                count = Int(wide)
            }
            if keyIs("DAT*") {
                return addData(&entry, count: count)
            }
            let isAttributes = keyIs(Byte4(ascii: "XAT*"))
            if isAttributes || keyIs(Byte4(ascii: "ACL*")) {
                if isAttributes {
                    entry.extendedAttributes = AAHeaderRange(offset: entry.blobByteCount, count: count)
                } else {
                    entry.accessControlList = AAHeaderRange(offset: entry.blobByteCount, count: count)
                }
                // What an extraction holds until the entry ends (the last of each kind: the walker passes on only those),
                // refused before any of it is read (review 2026-11-23 §1.7). Each is below 2^62: the sum can't overflow.
                let metadata = (entry.extendedAttributes?.count ?? 0) + (entry.accessControlList?.count ?? 0)
                guard metadata <= maximumMetadataByteCount else {
                    return .invalidArchive("extended attributes and ACL of \(metadata) bytes, over the limit of \(maximumMetadataByteCount)")
                }
            }
            return addBlob(&entry, count: count)
        default:
            return .invalidArchive("field subtype \(subtype)")
        }
        return nil
    }
}
