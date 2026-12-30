public import Bytes
import BytesMacros

// MARK: - AppleSingle's and AppleDouble's records

/// The header AppleSingle (magic 0x00051600) and AppleDouble (0x00051607) files start with, versions 1 (A/UX, 1987)
/// and 2 (1990); its entry table (``AppleSingleEntry``) follows.
///
///     magic | version (0x00010000, 0x00020000) | 16 bytes (version 1: the home file system's name) | entry count
///
/// ```swift
/// var reader = AlignedBytesReader(file)
/// let header = try reader.read(AppleSingleHeader.self)        // throws for another magic or version
/// for _ in 0..<header.entryCount {
///     let entry = try reader.read(AppleSingleEntry.self)
///     …
/// }
/// ```
///
/// ``hasMagic(_:)`` tells either format from others by its first four bytes.
@BinaryRecord(.bigEndian)
public struct AppleSingleHeader: Sendable, Hashable {
    /// AppleSingle (the file and its forks) or AppleDouble (the attributes of a file stored beside it).
    public enum Kind: Int, Sendable, Hashable {
        case single
        case double
    }

    /// The format's version.
    public enum Version: UInt32, Sendable, Hashable {
        case one = 0x0001_0000
        case two = 0x0002_0000
    }

    /// Which format: its magic number.
    @Magic(Byte4.self, oneOf: 0x0005_1600, 0x0005_1607) public var kind: Kind
    /// Its version: another throws `BytesError.invalidValue`.
    @Field(Byte4.self) public var version: Version
    /// Version 1's home file system's name; version 2's zeros. Ignored, as Apple's tools ignore it.
    public var filler: Padding<16>
    /// The entries in the table after the header.
    @Field(Byte2.self) public var entryCount: Int
}

/// An entry of an AppleSingle or AppleDouble file's table: what it holds and where (from the file's start).
///
///     ID | offset | length (32 bits each, big-endian)
@BinaryRecord(.bigEndian)
public struct AppleSingleEntry: Sendable, Hashable {
    /// What the entry holds: ``dataFork``, ``resourceFork``, ``finderInfo``, …; others are skipped.
    @Field(Byte4.self) public var id: UInt32
    /// Where it starts, from the file's start.
    @Field(Byte4.self) public var offset: Int
    /// Its length in bytes.
    @Field(Byte4.self) public var length: Int

    /// The data fork (AppleSingle).
    public static let dataFork: UInt32 = 1
    /// The resource fork.
    public static let resourceFork: UInt32 = 2
    /// The file's name (Mac Roman).
    public static let realName: UInt32 = 3
    /// Version 1's file info: created, modified, backed up (seconds since 1904, local time), …
    public static let fileInfo: UInt32 = 7
    /// Version 2's dates: created, modified, backed up, accessed (signed seconds since 2000-01-01 UTC).
    public static let fileDates: UInt32 = 8
    /// The Finder info: 32 bytes (`copyfile`'s AppleDouble goes on with the extended attributes).
    public static let finderInfo: UInt32 = 9

    /// The entry's range in its file, if it lies within `byteCount` bytes.
    @inlinable
    public func range(within byteCount: Int) -> Range<Int>? {
        guard offset <= byteCount, length <= byteCount - offset else { return nil }
        return offset..<(offset + length)
    }
}

/// The header of the extended attributes `copyfile` writes after an AppleDouble file's Finder info.
///
///     "ATTR" | debug tag | total size | data start | data length | 12 reserved bytes | flags (16) | count (16)
@BinaryRecord(.bigEndian)
struct AppleDoubleAttributeHeader {
    @Magic(ascii: "ATTR") var magic: Magic
    @Field(Byte4.self) var debugTag: UInt32
    @Field(Byte4.self) var totalSize: UInt32
    @Field(Byte4.self) var dataStart: UInt32
    @Field(Byte4.self) var dataLength: UInt32
    var reserved: Padding<12>
    @Field(Byte2.self) var flags: UInt16
    @Field(Byte2.self) var count: Int
}

/// One attribute's entry after ``AppleDoubleAttributeHeader``, its name after it.
///
///     value offset (32, from the file's start) | value length | flags (16) | name length (8, the NUL included)
@BinaryRecord(.bigEndian)
struct AppleDoubleAttributeEntry {
    @Field(Byte4.self) var offset: Int
    @Field(Byte4.self) var length: Int
    @Field(Byte2.self) var flags: UInt16
    @Field(Byte.self) var nameLength: Int
}

// MARK: - Merging AppleDouble files

/// What an AppleDouble file (`._NAME`, or `__MACOSX/…/._NAME`) carries for the file or directory `NAME`: extended
/// attributes, Finder info, a resource fork, and an ACL, in the forms the ``Planner`` attaches to an entry.
///
/// `ditto -c -k` (the Finder's Compress, too) writes one for every item that has any of these: beside the item, or
/// under `__MACOSX` with `--sequesterRsrc`; `ditto -c` (cpio) and macOS's `tar` write them too. Archive Utility,
/// `ditto -x`, and macOS's `unzip` merge them back instead of extracting them as files; so do NativeZip and the
/// streaming formats' walkers (in Disk so they share it).
///
/// The layout (big-endian), as `copyfile` writes it: ``AppleSingleHeader`` (version 2), its ``AppleSingleEntry``
/// table (9: Finder info, 2: resource fork), then in the Finder info entry:
///
///     Finder info: 32 bytes | 2 bytes of padding | then, when the entry is longer, the attribute header:
///         "ATTR" | debug tag | total size | data start | data length | 12 reserved bytes | flags (16) | count (16)
///         per attribute: value offset (32, from the file's start) | value length | flags (16) | name length (8) |
///                        the name and its NUL, padded so the next attribute starts on a multiple of 4
public struct AppleDouble: Sendable {
    /// The item's extended attributes: the file's own, `com.apple.FinderInfo` when it isn't all zeros, and
    /// `com.apple.ResourceFork`.
    public var attributes = ExtendedAttributeBlob()
    /// The ACL (`com.apple.acl.text`, as an Apple Archive `ACL` blob), or empty.
    public var accessControlList: [UInt8] = []

    public static let magic: UInt32 = 0x0005_1607

    public var isEmpty: Bool { attributes.bytes.isEmpty && accessControlList.isEmpty }

    /// Whether `bytes` start with the magic: an AppleDouble file's, which a walker gathers rather than writing as a file
    /// (`false` for fewer than 4 bytes). ``AppleSingleHeader/hasMagic(_:)`` takes AppleSingle's too.
    @inlinable
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        bytes.hasPrefix(Byte4(magic, .bigEndian))
    }

    /// Parses an AppleDouble file's bytes; `nil` if they aren't one (then it's extracted as the file it is).
    ///
    /// - Parameters:
    ///   - bytes: The whole file.
    ///   - skippingQuarantine: Leave a `com.apple.quarantine` attribute out (the extraction sets its own).
    ///   - keepsResourceFork: The item is a file, which can have a resource fork. For a directory or a symbolic link the
    ///     fork is left out (a directory can't have one: setting it fails with `EPERM`; `ditto` warns and goes on,
    ///     Archive Utility refuses the archive).
    public init?(_ bytes: RawSpan, skippingQuarantine: Bool, keepsResourceFork: Bool) {
        guard read(bytes, skippingQuarantine: skippingQuarantine, keepsResourceFork: keepsResourceFork) else { return nil }
    }

    /// Nothing yet: for ``read(_:skippingQuarantine:keepsResourceFork:)``.
    public init() {}

    /// Parses an AppleDouble file's bytes in place of what this held, in the same memory: for many files, one after another.
    ///
    /// - Returns: `false` if they aren't one, as ``init(_:skippingQuarantine:keepsResourceFork:)``'s `nil` (what this holds then is of no use).
    public mutating func read(_ bytes: RawSpan, skippingQuarantine: Bool, keepsResourceFork: Bool) -> Bool {
        attributes.removeAll(keepingCapacity: true)
        accessControlList = []
        var reader = AlignedBytesReader(bytes)
        guard let header = try? reader.read(AppleSingleHeader.self), header.kind == .double, header.version == .two else { return false }
        for _ in 0..<header.entryCount {
            // An entry reaching past the file's end: not an AppleDouble file this can merge.
            guard let entry = try? reader.read(AppleSingleEntry.self), let range = entry.range(within: bytes.byteCount) else { return false }
            switch entry.id {
            case AppleSingleEntry.finderInfo:
                guard range.count >= 32 else { continue }
                let finderInfo = bytes.extracting(range.lowerBound..<(range.lowerBound + 32))
                if !Self.isZero(finderInfo) { attributes.append(name: "com.apple.FinderInfo", value: finderInfo) }
                guard !readAttributes(bytes, header: range.lowerBound + 34, skippingQuarantine: skippingQuarantine) else { continue }
                return false
            case AppleSingleEntry.resourceFork:
                if !range.isEmpty, keepsResourceFork { attributes.append(name: "com.apple.ResourceFork", value: bytes.extracting(range)) }
            default:
                continue
            }
        }
        return true
    }

    private static func isASCII(_ bytes: RawSpan) -> Bool {
        for index in 0..<bytes.byteCount where bytes.byte(at: index) >= 0x80 {
            return false
        }
        return true
    }

    /// Whether every byte of `bytes` is 0.
    private static func isZero(_ bytes: RawSpan) -> Bool {
        for index in 0..<bytes.byteCount where bytes.byte(at: index) != 0 {
            return false
        }
        return true
    }

    /// Reads the attribute header at `header` (from the file's start), if there is one.
    ///
    /// - Returns: `false` for a header whose attributes don't fit in the file.
    private mutating func readAttributes(_ bytes: RawSpan, header: Int, skippingQuarantine: Bool) -> Bool {
        // No header (a Finder info entry of just 32 bytes, or other data after it): nothing more.
        guard header <= bytes.byteCount else { return true }
        var reader = AlignedBytesReader(bytes.extracting(droppingFirst: header))
        guard let attributeHeader = try? reader.read(AppleDoubleAttributeHeader.self) else { return true }
        for index in 0..<attributeHeader.count {
            // Each entry starts on a multiple of 4 from the file's start (the padding past the last one may be missing).
            if index > 0 { guard (try? reader.skip(toMultipleOf: 4, relativeTo: -header)) != nil else { return false } }
            guard let entry = try? reader.read(AppleDoubleAttributeEntry.self), entry.nameLength > 0,
                  let stored = try? reader.read(byteCount: entry.nameLength), let range = entry.range(within: bytes.byteCount)
            else { return false }
            // The name's length counts its NUL.
            let name = stored.byte(at: stored.byteCount - 1) == 0 ? stored.extracting(droppingLast: 1) : stored
            // Provenance is the system's (it names the app that made the file here), never restored; the quarantine
            // is the extraction's when it sets one. Compared as bytes: no string for what's left out (macOS `tar` writes
            // provenance for every item).
            if name.bytesEqual(("com.apple.provenance" as StaticString).bytes)
                || (skippingQuarantine && name.bytesEqual(("com.apple.quarantine" as StaticString).bytes)) { continue }
            let value = bytes.extracting(range)
            if name.bytesEqual(("com.apple.acl.text" as StaticString).bytes) {
                // Without its trailing NUL.
                let text = !value.isEmpty && value.byte(at: value.byteCount - 1) == 0 ? value.extracting(droppingLast: 1) : value
                if let blob = AccessControlListBlob(text: text) { accessControlList = blob.bytes }
            } else if Self.isASCII(name) {
                attributes.append(name: name, value: value)
            } else {
                // (What isn't UTF-8 is repaired: no file system takes it.)
                attributes.append(name: String(decoding: name, as: UTF8.self), value: value)
            }
        }
        return true
    }

    /// The path of the item an entry named `path` would describe, if the name is an AppleDouble file's: `a/._b` and
    /// `__MACOSX/a/._b` both name `a/b`.
    /// By bytes (``target(ofBytes:)``), not characters: a combining mark after `._` belongs to the name.
    public static func target(of path: String) -> String? {
        var path = path
        return path.withUTF8 { utf8 in
            // Unsafe (the span and the slices decoded below): the string's UTF-8 bytes. Safe: its own, valid inside
            // `withUTF8`; the ranges are within them (`target(ofBytes:)`'s).
            let bytes = UnsafeRawBufferPointer(utf8)
            guard let (parent, name) = unsafe target(ofBytes: RawSpan(_unsafeBytes: bytes)) else { return nil }
            let leaf = unsafe String(decoding: utf8[name], as: UTF8.self)
            return parent.isEmpty ? leaf : unsafe String(decoding: utf8[parent], as: UTF8.self) + "/" + leaf
        }
    }

    /// ``target(of:)`` on a path's bytes, without making a string: the target's parent (empty for the top level) and
    /// name, as ranges of `path`; the target is `parent + "/" + name`, or `name` alone. `nil` if the name isn't an
    /// AppleDouble file's.
    public static func target(ofBytes path: RawSpan) -> (parent: Range<Int>, name: Range<Int>)? {
        let count = path.byteCount
        // Unsafe (each load below): a byte (or 8) of `path`. Safe: every offset is checked within `count` first.
        var slash = -1
        for index in stride(from: count - 1, through: 0, by: -1) where unsafe path.unsafeLoad(fromByteOffset: index, as: UInt8.self) == 0x2F {
            slash = index
            break
        }
        let leaf = slash + 1
        guard count - leaf > 2, unsafe path.unsafeLoad(fromByteOffset: leaf, as: UInt8.self) == 0x2E,
              unsafe path.unsafeLoad(fromByteOffset: leaf + 1, as: UInt8.self) == 0x5F else { return nil }
        var parent = 0..<max(0, slash)
        // `__MACOSX` (its 8 bytes, little-endian) alone, or as the first component: dropped.
        let sequester: UInt64 = 0x5853_4F43_414D_5F5F
        if parent.count >= 8, unsafe UInt64(littleEndian: path.unsafeLoadUnaligned(fromByteOffset: 0, as: UInt64.self)) == sequester {
            if parent.count == 8 {
                parent = 0..<0
            } else if unsafe path.unsafeLoad(fromByteOffset: 8, as: UInt8.self) == 0x2F {
                parent = 9..<parent.upperBound
            }
        }
        return (parent, leaf + 2..<count)
    }

    /// Whether `path` is the `__MACOSX` directory or one beneath it.
    public static func isSequesterDirectory(_ path: String) -> Bool {
        path == "__MACOSX/" || path == "__MACOSX" || path.hasPrefix("__MACOSX/")
    }
}

extension AppleDoubleAttributeEntry {
    /// The value's range in the file, if it lies within `byteCount` bytes.
    func range(within byteCount: Int) -> Range<Int>? {
        guard offset <= byteCount, length <= byteCount - offset else { return nil }
        return offset..<(offset + length)
    }
}
