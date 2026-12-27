// `ExtendedAttributeBlob`'s reading API throws `BytesError`.
public import Bytes
import BytesMacros
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// User and group lookups for ACL qualifiers: an explicit submodule.
#if canImport(Darwin)
import Darwin.membership
#endif

// `Timestamp` is Bytes': the instant every format converts to.
extension Timestamp {
    /// A `stat` time.
    init(_ time: timespec) {
        self.init(seconds: Int64(time.tv_sec), nanoseconds: UInt32(time.tv_nsec))
    }
}

/// An entry's times. Those left `nil` are left as the file system sets them (the time of extraction).
public struct EntryTimes: Sendable, Hashable {
    public var modification: Timestamp?
    public var creation: Timestamp?
    public var access: Timestamp?

    public init(modification: Timestamp? = nil, creation: Timestamp? = nil, access: Timestamp? = nil) {
        self.modification = modification
        self.creation = creation
        self.access = access
    }

    public var isEmpty: Bool { modification == nil && creation == nil && access == nil }
}

/// A user and group ID.
public struct Owner: Sendable, Hashable {
    public var user: UInt32
    public var group: UInt32

    public init(user: UInt32, group: UInt32) {
        self.user = user
        self.group = group
    }
}

/// What an entry carries besides its contents: permissions, owner, times, and BSD flags. Extended attributes and ACLs
/// are added to an entry separately (``Planner/addExtendedAttributes(_:to:)``), since archives carry them as blobs.
///
/// How each is applied is up to the ``DestinationOptions``: special bits, the umask, and owners are applied only as
/// they allow.
public struct EntryMetadata: Sendable, Hashable {
    /// Permission bits, setuid, setgid, and sticky (`0o7777`); `nil` for the default (0644 for files, 0755 for
    /// directories and symbolic links, before the umask).
    public var mode: UInt16?
    /// The owner, restored only with ``DestinationOptions/restoresOwnership`` and only by root.
    public var owner: Owner?
    public var times: EntryTimes
    /// BSD flags (`chflags`): `UF_HIDDEN`, `UF_IMMUTABLE`, … `UF_COMPRESSED` is ignored (Disk sets it when it writes a
    /// file compressed); `SF_` flags need root and are dropped otherwise.
    public var flags: UInt32

    public init(mode: UInt16? = nil, owner: Owner? = nil, times: EntryTimes = EntryTimes(), flags: UInt32 = 0) {
        self.mode = mode
        self.owner = owner
        self.times = times
        self.flags = flags
    }
}

// MARK: - Applying metadata in one call

#if canImport(Darwin)
/// The attributes `fsetattrlist` sets in one call: creation, modification, and access times, owner, group, mode, and
/// flags, packed in their bits' order (`ATTR_CMN_CRTIME` … `ATTR_CMN_FLAGS`).
///
/// One call replaces `fchown`, `fchmod`, `fchflags`, and `fsetattrlist` (times), and keeps their order right
/// (measured, Disk/RESULTS.md): setting `UF_COMPRESSED` with `fchflags` sets the modification time to now, and
/// `UF_IMMUTABLE` would stop later calls, but in one `fsetattrlist` the times given stick, whatever the flags.
struct AttributeList {
    var list = attrlist()
    /// Room for three `timespec`s, two IDs, the mode, and the flags.
    var values = InlineArray<64, UInt8>(repeating: 0)
    var count = 0

    init() {
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    }

    var isEmpty: Bool { list.commonattr == 0 }

    private mutating func append<T: BitwiseCopyable>(_ value: T) {
        var span = values.mutableSpan
        // Unsafe: stores `value` at offset `count` of the values' raw buffer (unchecked in release). Safe: the only
        // caller, `init(times:owner:mode:flags:)`, appends at most 3 × 16 + 4 × 4 = 64 bytes in total, the array's
        // size, so `count + size(T) <= 64`; the buffer is valid inside `withUnsafeMutableBytes`.
        span.withUnsafeMutableBytes { unsafe $0.storeBytes(of: value, toByteOffset: count, as: T.self) }
        count += MemoryLayout<T>.size
    }

    private static func timespec(_ time: Timestamp) -> Darwin.timespec {
        Darwin.timespec(tv_sec: Int(time.seconds), tv_nsec: Int(time.nanoseconds))
    }

    /// The attributes for `times`, `owner`, `mode` and `flags` (each `nil` to leave alone), in bit order.
    init(times: EntryTimes, owner: Owner?, mode: mode_t?, flags: UInt32?) {
        self.init()
        if let creation = times.creation {
            list.commonattr |= attrgroup_t(ATTR_CMN_CRTIME)
            append(Self.timespec(creation))
        }
        if let modification = times.modification {
            list.commonattr |= attrgroup_t(ATTR_CMN_MODTIME)
            append(Self.timespec(modification))
        }
        if let access = times.access {
            list.commonattr |= attrgroup_t(ATTR_CMN_ACCTIME)
            append(Self.timespec(access))
        }
        if let owner {
            list.commonattr |= attrgroup_t(ATTR_CMN_OWNERID) | attrgroup_t(ATTR_CMN_GRPID)
            append(owner.user)
            append(owner.group)
        }
        if let mode {
            list.commonattr |= attrgroup_t(ATTR_CMN_ACCESSMASK)
            append(UInt32(mode))
        }
        if let flags {
            list.commonattr |= attrgroup_t(ATTR_CMN_FLAGS)
            append(flags)
        }
    }

    /// The flags it sets, if any: the last value (`ATTR_CMN_FLAGS` is the last bit).
    var flags: UInt32? {
        guard list.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 else { return nil }
        // Unsafe: an unchecked, unaligned `UInt32` load at `count - 4`. Safe: with the flags bit set, `append` packed
        // the flags last, as 4 bytes ending at `count` (at most 64, the array's size).
        return unsafe values.span.bytes.unsafeLoadUnaligned(fromByteOffset: count - 4, as: UInt32.self)
    }

    /// Replaces the flags it sets (there must be some), or drops them for `nil`.
    mutating func replaceFlags(with flags: UInt32?) {
        precondition(self.flags != nil, "no flags to replace")
        count -= 4
        list.commonattr &= ~attrgroup_t(ATTR_CMN_FLAGS)
        if let flags {
            list.commonattr |= attrgroup_t(ATTR_CMN_FLAGS)
            append(flags)
        }
    }

    /// Sets them on an open file or directory.
    ///
    /// Flags alone go through `fchflags`, which costs the kernel 62,000 instructions less than `fsetattrlist` with
    /// only `ATTR_CMN_FLAGS` (a C probe: 747,000 against 809,000 per inline-compressed file; NativeAEA/RESULTS.md,
    /// 2026-11-20). `fchflags(UF_COMPRESSED)` sets the modification time to now, which matters only when times are
    /// set too: then everything goes in the one `fsetattrlist`, which keeps the times given (Disk/RESULTS.md).
    mutating func apply(_ descriptor: Int32) -> Int32 {
        if isEmpty { return 0 }
        if list.commonattr == attrgroup_t(ATTR_CMN_FLAGS) {
            // Unsafe: an unchecked, unaligned `UInt32` load from the values' start. Safe: the array is 64 bytes, and
            // the only value is the flags: its first 4 bytes, a `UInt32` stored by `append`.
            return Sys.fchflags(descriptor, unsafe values.span.bytes.unsafeLoadUnaligned(as: UInt32.self))
        }
        let count = count
        var span = values.mutableSpan
        // Unsafe: pointers to the list and to the values, to `fsetattrlist`. Safe: both are this value's own (`self`
        // is `mutating`: exclusive), valid inside `withUnsafeMutableBytes`; the 64-byte buffer is never `nil`, and
        // `count`, the bytes `append` packed, is at most 64; the call only reads them.
        return span.withUnsafeMutableBytes { values in
            unsafe Sys.fsetattrlist(descriptor, &list, values.baseAddress!, count)
        }
    }

    /// Sets them on `name` in `directory` (one component, or a path resolved without following links), on a symbolic
    /// link itself; `options` adds to `FSOPT_NOFOLLOW | FSOPT_NOFOLLOW_ANY` (`FSOPT_RESOLVE_BENEATH`).
    mutating func apply(_ directory: Int32, _ name: UnsafePointer<CChar>, options: UInt32 = 0) -> Int32 {
        if isEmpty { return 0 }
        let count = count
        var span = values.mutableSpan
        // Unsafe: `name` and pointers to the list and to the values, to `setattrlistat`. Safe: `name` is the caller's
        // NUL-terminated string, valid for this call; the list and the 64-byte buffer (never `nil`) are this value's
        // own, valid inside `withUnsafeMutableBytes`, `count` at most 64; the call only reads them.
        return span.withUnsafeMutableBytes { values in
            unsafe Sys.setattrlistat(directory, name, &list, values.baseAddress!, count, UInt32(FSOPT_NOFOLLOW | FSOPT_NOFOLLOW_ANY) | options)
        }
    }
}
#else
/// Linux's: what Darwin's `fsetattrlist` sets in one call, set by `Sys.setAttributes` in three on one inode (owner,
/// mode, times). Linux has no creation time (dropped) and none of Darwin's flags: any flags but `UF_COMPRESSED` (which
/// Linux never sets: no volume compresses) fail `ENOTSUP` before any call, so ``Destination``'s retry drops them and
/// counts `withoutFlags`.
struct AttributeList {
    var modification: timespec?
    var access: timespec?
    var owner: Owner?
    var mode: mode_t?
    private(set) var flags: UInt32?

    init() {}

    var isEmpty: Bool { modification == nil && access == nil && owner == nil && mode == nil && flags == nil }

    private static func timespec(_ time: Timestamp) -> Glibc.timespec {
        Glibc.timespec(tv_sec: Int(time.seconds), tv_nsec: Int(time.nanoseconds))
    }

    /// The attributes for `times`, `owner`, `mode` and `flags` (each `nil` to leave alone; a creation time dropped).
    init(times: EntryTimes, owner: Owner?, mode: mode_t?, flags: UInt32?) {
        modification = times.modification.map(Self.timespec)
        access = times.access.map(Self.timespec)
        self.owner = owner
        self.mode = mode
        let flags = flags.map { $0 & ~UInt32(UF_COMPRESSED) }
        self.flags = flags == 0 ? nil : flags
    }

    /// Replaces the flags it sets (there must be some), or drops them for `nil`.
    mutating func replaceFlags(with flags: UInt32?) {
        precondition(self.flags != nil, "no flags to replace")
        let flags = flags.map { $0 & ~UInt32(UF_COMPRESSED) }
        self.flags = flags == 0 ? nil : flags
    }

    /// Sets them on an open file or directory.
    mutating func apply(_ descriptor: Int32) -> Int32 {
        if isEmpty { return 0 }
        if flags != nil {
            errno = ENOTSUP
            return -1
        }
        return unsafe Sys.setAttributes(
            descriptor, nil, beneath: false, owner: owner.map { ($0.user, $0.group) }, mode: mode, modification: modification, access: access
        )
    }

    /// Sets them on `name` in `directory` (a path resolved without following links, beneath `directory` if `options`
    /// has `FSOPT_RESOLVE_BENEATH`), on a symbolic link itself (its mode left: Linux links have none).
    mutating func apply(_ directory: Int32, _ name: UnsafePointer<CChar>, options: UInt32 = 0) -> Int32 {
        if isEmpty { return 0 }
        if flags != nil {
            errno = ENOTSUP
            return -1
        }
        // Unsafe: `name` to `setAttributes`. Safe: the caller's NUL-terminated string, valid for the call.
        return unsafe Sys.setAttributes(
            directory, name, beneath: options & UInt32(FSOPT_RESOLVE_BENEATH) != 0,
            owner: owner.map { ($0.user, $0.group) }, mode: mode, modification: modification, access: access
        )
    }
}
#endif

// MARK: - Extended attributes and ACLs

/// Extended attributes as Apple Archive's `XAT` blob holds them, the form Disk takes them in: for each, a 32-bit
/// little-endian size (of the whole entry, itself included), the name, a NUL, and the value (the rest of the entry).
///
/// ```swift
/// var attributes = ExtendedAttributeBlob()
/// attributes.append(FinderInfo(type: type, creator: creator, flags: 0))
/// try planner.addExtendedAttributes(attributes.bytes.span.bytes, to: token)
///
/// try ExtendedAttributeBlob.forEach(in: blob) { (name, value) throws(BytesError) in … }
/// ```
public struct ExtendedAttributeBlob: Sendable {
    /// The most bytes of attributes a file's writer sets (``Planner/file(_:size:contents:metadata:storage:attachments:extendedAttributes:hardLinked:resourceForkSize:tag:)``):
    /// more are set after the writers, as ``Planner/addExtendedAttributes(_:to:)``'s.
    public static var maximumWriterByteCount: Int { 64 << 10 }

    /// The encoded attributes.
    public private(set) var bytes: [UInt8] = []

    public init() {}

    /// Appends one attribute.
    public mutating func append(name: String, value: RawSpan) {
        let size = 4 + name.utf8.count + 1 + value.byteCount
        reserve(size)
        bytes.append(UInt32(size), as: Byte4.self, .littleEndian)
        bytes.append(contentsOf: name.utf8)
        bytes.append(0)
        bytes.append(copying: value)
    }

    /// Appends one attribute, its name given as bytes (without a NUL: no String to make), its room reserved at once.
    public mutating func append(name: RawSpan, value: RawSpan) {
        let size = 4 + name.byteCount + 1 + value.byteCount
        reserve(size)
        bytes.append(UInt32(size), as: Byte4.self, .littleEndian)
        bytes.append(copying: name)
        bytes.append(0)
        bytes.append(copying: value)
    }

    /// Appends `com.apple.FinderInfo`: Finder information as its 32 bytes. (All zeros is no information:
    /// ``FinderInfo/isZero``.)
    public mutating func append(_ finderInfo: FinderInfo) {
        let bytes = finderInfo.bytes
        append(name: Self.finderInfoName.bytes, value: bytes.span.bytes)
    }

    private static let finderInfoName: StaticString = "com.apple.FinderInfo"

    /// Room for `size` more bytes, grown at most once per attribute (geometrically: an exact reservation per append would
    /// copy the whole blob each time).
    private mutating func reserve(_ size: Int) {
        if bytes.capacity - bytes.count < size { bytes.reserveCapacity(max(bytes.count + size, 2 * bytes.capacity)) }
    }

    /// Removes every attribute, keeping the buffer's capacity if `keepingCapacity` (a blob reused from entry to entry).
    public mutating func removeAll(keepingCapacity: Bool = false) {
        bytes.removeAll(keepingCapacity: keepingCapacity)
    }

    /// Whether there are no attributes.
    public var isEmpty: Bool { bytes.isEmpty }

    /// Calls `body` with each attribute's name and value, in order.
    ///
    /// - Parameter body: Called with the name's bytes (without its NUL) and the value's.
    /// - Throws: What `body` throws (``bytes`` is always well formed).
    @inlinable
    public func forEach(_ body: (_ name: RawSpan, _ value: RawSpan) throws(BytesError) -> Void) throws(BytesError) {
        try Self.forEach(in: bytes.span.bytes, body)
    }

    /// Whether an attribute is named `name`.
    @inlinable
    public func contains(name: String) -> Bool {
        Self.contains(name: name, in: bytes.span.bytes)
    }

    /// Calls `body` with each attribute of `blob`, an `XAT` blob (an archive's, or ``bytes``), in order.
    ///
    /// ```swift
    /// try ExtendedAttributeBlob.forEach(in: blob) { (name, value) throws(BytesError) in
    ///     if name.bytesEqual(("com.apple.ResourceFork" as StaticString).bytes) { … }
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - blob: The attributes.
    ///   - body: Called with each name's bytes (without its NUL) and the value's.
    /// - Throws: ``BytesError/insufficientData`` for an attribute that isn't all there or a name with no NUL;
    ///   ``BytesError/invalidValue`` for a size under 4; ``BytesError/trailingData`` for 1–3 bytes after the last;
    ///   what `body` throws. The attributes before the one that fails have been passed to `body`.
    @inlinable
    public static func forEach(in blob: RawSpan, _ body: (_ name: RawSpan, _ value: RawSpan) throws(BytesError) -> Void) throws(BytesError) {
        var reader = AlignedBytesReader(blob)
        try reader.forEachRecord(prefixedBy: Byte4.self, .littleEndian, includingPrefix: true) { entry throws(BytesError) in
            let name = try entry.read(bytesTerminatedBy: 0)
            try body(name, entry.readRemainingBytes())
        }
        try reader.expectEnd()
    }

    /// Whether `blob`, an `XAT` blob, has an attribute named `name` before anything malformed.
    ///
    /// - Parameters:
    ///   - name: The attribute's name.
    ///   - blob: The attributes.
    /// - Returns: `true` if an attribute before any malformed one is named `name`.
    @inlinable
    public static func contains(name: String, in blob: RawSpan) -> Bool {
        var name = name
        return name.withUTF8 { utf8 in
            // Unsafe: the name's UTF-8 as a span. Safe: `withUTF8`'s buffer, valid inside this closure, which the
            // span (used only in it) doesn't outlive.
            let target = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(utf8))
            var found = false
            // The walk stops at a match (a thrown `.mismatch`) or at what's malformed: either way, `found` says.
            try? forEach(in: blob) { candidate, _ throws(BytesError) in
                guard candidate.bytesEqual(target) else { return }
                found = true
                throw .mismatch
            }
            return found
        }
    }
}

/// An ACL as Apple Archive's `ACL` blob holds it (the form Disk takes them in, see ``Planner/addAccessControlList(_:to:)``),
/// made from the text form (`acl_to_text`'s: `!#acl 1`, then a line per entry) that AppleDouble files carry as the
/// `com.apple.acl.text` attribute.
public struct AccessControlListBlob: Sendable {
    /// The encoded entries.
    public private(set) var bytes: [UInt8] = []

    /// Parses `text` (`acl_from_text`); `nil` if it isn't an ACL's text, or has no entries.
    public init?(text: RawSpan) {
        #if !canImport(Darwin)
        return nil // Linux: no extended ACLs to parse into (Darwin's `acl_from_text`).
        #else
        // Unsafe: `CString.with` hands the body a pointer. Safe: its NUL-terminated copy of the text's bytes, valid
        // inside the body, which keeps nothing.
        let parsed: [UInt8]? = unsafe CString.with(text) { string -> [UInt8]? in
            // Unsafe: `acl_from_text` reads `string` and returns a new ACL. Safe: NUL-terminated (above); the ACL is
            // checked for `nil`, owned here, and freed once by the `defer`.
            guard let acl = unsafe acl_from_text(string) else { return nil }
            // Unsafe: frees the ACL. Safe: the one just made, after the last use of it and of its entries.
            defer { unsafe acl_free(UnsafeMutableRawPointer(acl)) }
            var result: [UInt8] = []
            var entry: acl_entry_t?
            var which = ACL_FIRST_ENTRY.rawValue
            // Unsafe: `acl_get_entry` with the live ACL and a pointer to `entry`, then reads it. Safe: the entry, when
            // the call succeeds, is the ACL's, valid while it lives (this closure), used only in this iteration.
            while unsafe acl_get_entry(acl, which, &entry) == 0, let current = unsafe entry {
                which = ACL_NEXT_ENTRY.rawValue
                var tag = ACL_UNDEFINED_TAG
                var mask: acl_permset_mask_t = 0
                var flagSet: acl_flagset_t?
                // Unsafe (the next three): the live entry to `acl_get_tag_type`, `acl_get_permset_mask_np`, and
                // `acl_get_flagset_np`, each with a pointer to a local it fills. Safe: an entry of the live ACL.
                guard unsafe acl_get_tag_type(current, &tag) == 0, unsafe acl_get_permset_mask_np(current, &mask) == 0,
                      unsafe acl_get_flagset_np(UnsafeMutableRawPointer(current), &flagSet) == 0, let flagSet = unsafe flagSet,
                      tag == ACL_EXTENDED_ALLOW || tag == ACL_EXTENDED_DENY
                else { return nil }
                var flags: UInt64 = 0
                for flag in [ACL_ENTRY_INHERITED, ACL_ENTRY_FILE_INHERIT, ACL_ENTRY_DIRECTORY_INHERIT, ACL_ENTRY_LIMIT_INHERIT, ACL_ENTRY_ONLY_INHERIT] {
                    // Unsafe: `acl_get_flag_np` on the entry's flag set. Safe: part of the live entry.
                    if unsafe acl_get_flag_np(flagSet, flag) == 1 { flags |= UInt64(flag.rawValue) }
                }
                // Unsafe: `acl_get_qualifier` returns a new copy of the entry's UUID. Safe: checked for `nil`, read
                // as the 16 bytes of a `guid_t` by `uuid_unparse_upper`, and freed once, below.
                guard let qualifier = unsafe acl_get_qualifier(current) else { return nil }
                var uuidText = [CChar](repeating: 0, count: 37)
                // Unsafe: the UUID's 16 bytes to `uuid_unparse_upper`, which writes 37 bytes of text. Safe: the
                // qualifier is a `guid_t` (16 bytes); the array has 37.
                unsafe uuid_unparse_upper(qualifier.assumingMemoryBound(to: UInt8.self), &uuidText)
                // Unsafe: frees the qualifier. Safe: `acl_get_qualifier`'s copy, freed once, not used after.
                unsafe acl_free(qualifier)
                let fixed = AccessControlEntryFields(type: tag == ACL_EXTENDED_ALLOW ? .allow : .deny, flags: flags, permissions: UInt64(mask), qualifierType: .uuid)
                result.append(UInt32(4 + AccessControlEntryFields.byteCount + 36), as: Byte4.self, .littleEndian)
                // Can't throw: room for exactly the record.
                try? result.append(alignedByteCapacity: AccessControlEntryFields.byteCount) { writer throws(BytesError) in try writer.write(fixed) }
                result.append(contentsOf: uuidText.prefix(36).map { UInt8(bitPattern: $0) })
            }
            return result
        }
        guard let parsed, !parsed.isEmpty else { return nil }
        bytes = parsed
        #endif
    }
}

/// An ACL blob entry's fixed fields, after its 32-bit size (which counts itself, these 18 bytes, and the qualifier
/// after them, the rest of the entry).
@BinaryRecord(.littleEndian)
struct AccessControlEntryFields {
    /// Allow or deny.
    enum Kind: UInt8 {
        case allow = 0x41 // "A"
        case deny = 0x44 // "D"
    }

    /// How the qualifier names who the entry is for.
    enum QualifierKind: UInt8 {
        case userName = 0x55 // "U"
        case groupName = 0x47 // "G"
        case uuid = 0x49 // "I"
        case sid = 0x53 // "S"
    }

    @Field(Byte.self) var type: Kind
    /// `acl_flag_t` bits.
    @Field(Byte8.self) var flags: UInt64
    /// `acl_perm_t` bits.
    @Field(Byte8.self) var permissions: UInt64
    @Field(Byte.self) var qualifierType: QualifierKind
}

enum EntryAttributes {
    static let quarantine = "com.apple.quarantine"

    /// Whether an `XAT` blob sets `com.apple.ResourceFork`: on an APFS-compressed file, setting it makes the kernel
    /// decompress the file first (its data stays; `UF_COMPRESSED` goes), as AppleDouble from a ZIP, cpio, or tar
    /// carries for a file with a resource fork.
    static func setsResourceFork(_ blob: RawSpan) -> Bool {
        ExtendedAttributeBlob.contains(name: Decmpfs.resourceFork, in: blob)
    }

    /// Sets every attribute of an `XAT` blob on an open file, but one with an empty name (bsdtar passes over them too),
    /// `com.apple.decmpfs` (how the volume stores the file, not the archive's to say: set on a file Disk compressed, it
    /// replaced its contents), the archive's own quarantine when the extraction sets one (the extraction's wins: the
    /// archive's could say a user approved it), and, with `skippingResourceFork`, `com.apple.ResourceFork` (the file's
    /// source wrote its own).
    ///
    /// A resource fork the volume can't hold (``Destination/refusesResourceFork(_:size:)``: exFAT's and FAT's smallest,
    /// a volume without extended attributes) is counted in `destination`'s ``VolumeShortfalls/filesWithoutResourceForks``,
    /// not thrown.
    ///
    /// - Returns: Whether a resource fork was passed over (`skippingResourceFork`).
    @discardableResult
    static func applyExtendedAttributes(
        _ descriptor: Int32, _ blob: RawSpan, path: PathRef, skippingQuarantine: Bool, skippingResourceFork: Bool = false, destination: Destination
    ) throws(DiskError) -> Bool {
        var skippedFork = false
        #if !canImport(Darwin)
        // Linux holds none of Darwin's attributes (`Sys.fsetxattr` refuses with `ENOTSUP`): the item is kept without
        // them, counted once.
        var refused = false
        defer { if refused { destination.countShortfall(.withoutExtendedAttributes) } }
        #endif
        var reader = AlignedBytesReader(blob)
        // What stopped the walk when it wasn't an entry's size: a name with no NUL, or `fsetxattr`'s error.
        var failure: DiskError?
        do throws(BytesError) {
            try reader.forEachRecord(prefixedBy: Byte4.self, .littleEndian, includingPrefix: true) { record throws(BytesError) in
                // The name runs to a NUL inside the entry, the value is the rest.
                let entry = record.readRemainingBytes()
                var fields = AlignedBytesReader(entry)
                guard let nameCount = try? fields.read(bytesTerminatedBy: 0).byteCount else {
                    failure = .invalidMetadata("extended attribute name, \(path.string)")
                    throw .invalidValue
                }
                if nameCount == 0 { return }
                // The entry's bytes, used within the call.
                let result: Int32 = entry.withUnsafeBytes { bytes in
                    // The entry holds at least the name's NUL, so it has an address.
                    guard let name = bytes.baseAddress else { return -2 }
                    // Unsafe: the name's bytes, compared. Safe: `nameCount` bytes before the NUL, within the entry.
                    if skippingQuarantine, unsafe UnsafeRawBufferPointer(rebasing: bytes[0..<nameCount]).elementsEqual(quarantine.utf8) { return 0 }
                    // Unsafe: the name's bytes, compared. Safe: as above.
                    if unsafe UnsafeRawBufferPointer(rebasing: bytes[0..<nameCount]).elementsEqual(Decmpfs.attribute.utf8) { return 0 }
                    // Unsafe: the name's bytes, compared. Safe: as above.
                    let isFork = unsafe UnsafeRawBufferPointer(rebasing: bytes[0..<nameCount]).elementsEqual(Decmpfs.resourceFork.utf8)
                    if isFork, skippingResourceFork {
                        skippedFork = true
                        return 0
                    }
                    // Unsafe: a pointer past the NUL. Safe: the NUL is at `nameCount < bytes.count`, so this is within
                    // the entry or one past its end (then the value is empty, and nothing is read).
                    let value = unsafe name + nameCount + 1
                    // Unsafe: the name as a C string and the value's bytes to `fsetxattr`. Safe: the name ends at the
                    // NUL found above; the value is the `bytes.count - nameCount - 1` bytes after it, the rest of the
                    // entry; both valid inside this closure, read only during the call.
                    let valueCount = bytes.count - nameCount - 1
                    if unsafe Sys.fsetxattr(descriptor, name.assumingMemoryBound(to: CChar.self), value, valueCount, 0) == 0 { return 0 }
                    let code = errno
                    // A fork the volume can't hold: the file is kept without it, counted.
                    if isFork, Destination.refusesResourceFork(code, size: valueCount) {
                        destination.resourceForkRefused()
                        return 0
                    }
                    #if !canImport(Darwin)
                    if Destination.isUnsupported(code) {
                        refused = true
                        return 0
                    }
                    #endif
                    return code
                }
                guard result != 0 else { return }
                failure = result == -2 ? .invalidMetadata("extended attribute name, \(path.string)") : .system("setxattr", path: path, code: result)
                throw .invalidValue
            }
            // 1–3 bytes after the last entry: too few for a size.
            try reader.expectEnd()
        } catch {
            throw failure ?? .invalidMetadata("extended attribute size, \(path.string)")
        }
        return skippedFork
    }

    #if canImport(Darwin)
    /// Sets an open file's ACL from an Apple Archive `ACL` blob: entries of a 32-bit size (22 + the qualifier's), type
    /// (`A` allow, `D` deny), 64-bit flags and permissions (`acl_flag_t` and `acl_perm_t` bits), the qualifier's type
    /// (`U` user name, `G` group name, `I` UUID, `S` SID), and the qualifier. The `acl_*` functions allocate: only
    /// entries with an ACL get here.
    static func applyAccessControlList(_ descriptor: Int32, _ blob: RawSpan, path: PathRef) throws(DiskError) {
        // The first pass counts the entries, checking each one's size and fixed fields (their type and qualifier type
        // known), so the second, which makes the ACL, doesn't fail on the blob's shape.
        var count = 0
        var entries = AlignedBytesReader(blob)
        do throws(BytesError) {
            try entries.forEachRecord(prefixedBy: Byte4.self, .littleEndian, includingPrefix: true) { entry throws(BytesError) in
                _ = try entry.read(AccessControlEntryFields.self)
                count += 1
            }
            try entries.expectEnd()
        } catch {
            // A kind outside the record's enums is `invalidValue`; anything else is the entries' sizes.
            throw .invalidMetadata("ACL entry \(error == .invalidValue ? "type" : "size"), \(path.string)")
        }
        // Unsafe: `acl_init` returns a pointer to a new ACL. Safe: checked for `nil` next; owned here, and freed
        // exactly once, by the `defer` below, on every way out.
        var acl: acl_t? = unsafe acl_init(Int32(count))
        // Unsafe: reads the pointer. Safe: only its value, compared with `nil`.
        guard unsafe acl != nil else { throw .system("acl_init", path: path, code: errno) }
        // Unsafe: frees the ACL. Safe: the one made above (or where `acl_create_entry` moved it: it updates
        // `acl`), freed once, after the last use of it and of its entries.
        defer { unsafe acl_free(UnsafeMutableRawPointer(acl)) }
        entries = AlignedBytesReader(blob)
        while !entries.isAtEnd {
            // The first pass checked every entry, so these reads don't fail.
            guard var fields = try? entries.read(sectionPrefixedBy: Byte4.self, .littleEndian, includingPrefix: true),
                  let fixed = try? fields.read(AccessControlEntryFields.self)
            else { throw .invalidMetadata("ACL entry, \(path.string)") }
            let qualifier = fields.readRemainingBytes()

            var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            // Unsafe: `CString.with` hands the body a pointer. Safe: `name` is its NUL-terminated copy of the
            // qualifier (the rest of the entry), valid inside the body.
            let resolved = unsafe CString.with(qualifier) { name -> Int32 in
                withUnsafeMutableBytes(of: &uuid) { raw in
                    // Unsafe: the UUID's raw bytes as `UInt8`s. Safe: `uuid_t` is 16 `UInt8`s (so not `nil`),
                    // exclusively borrowed inside `withUnsafeMutableBytes`, which each call below returns within.
                    let bytes = unsafe raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    switch fixed.qualifierType {
                    // Unsafe (the next two): `name`, its `strlen`, and the UUID's bytes to
                    // `mbr_identifier_to_uuid`. Safe: `name` is NUL-terminated (above), read for that length;
                    // the call writes the 16 bytes of a UUID at `bytes`.
                    case .userName: return unsafe mbr_identifier_to_uuid(ID_TYPE_USERNAME, name, strlen(name), bytes)
                    case .groupName: return unsafe mbr_identifier_to_uuid(ID_TYPE_GROUPNAME, name, strlen(name), bytes)
                    // Unsafe: `name` and the UUID's bytes to `uuid_parse`. Safe: NUL-terminated; it writes 16 bytes.
                    case .uuid: return unsafe uuid_parse(name, bytes) == 0 ? 0 : EINVAL
                    case .sid:
                        var sid = nt_sid_t()
                        // Unsafe: `name` and a pointer to `sid` to `mbr_string_to_sid`. Safe: NUL-terminated; it
                        // fills one `nt_sid_t`, a local.
                        let parsed = unsafe mbr_string_to_sid(name, &sid)
                        // Unsafe: a pointer to `sid` and the UUID's bytes to `mbr_sid_to_uuid`. Safe: it reads the
                        // local `nt_sid_t` just filled and writes the 16 bytes of a UUID.
                        return parsed == 0 ? unsafe mbr_sid_to_uuid(&sid, bytes) : parsed
                    }
                }
            }
            guard resolved == 0 else { throw .invalidMetadata("ACL qualifier, \(path.string)") }
            var entry: acl_entry_t?
            // Unsafe: `acl_create_entry` with pointers to `acl` and `entry`, then reads `entry`. Safe: `acl` is the
            // live ACL (the call may move it, and updates `acl`); `entry`, when it succeeds, is an entry of it,
            // valid while the ACL lives (to the end of this closure), and used only in this iteration.
            guard unsafe acl_create_entry(&acl, &entry) == 0, let entry = unsafe entry else { throw .system("acl_create_entry", path: path, code: errno) }
            let tag = fixed.type == .allow ? ACL_EXTENDED_ALLOW : ACL_EXTENDED_DENY
            // Unsafe (both): `entry` to `acl_set_tag_type` and, with a pointer to `uuid`, to `acl_set_qualifier`.
            // Safe: an entry of the live ACL; the qualifier call copies the 16 bytes of the local `uuid`.
            guard unsafe acl_set_tag_type(entry, tag) == 0, unsafe acl_set_qualifier(entry, &uuid) == 0 else {
                throw .system("acl_set_qualifier", path: path, code: errno)
            }
            var permissionSet: acl_permset_t?
            // Unsafe: `acl_get_permset` with `entry` and a pointer to `permissionSet`, then reads it. Safe: an
            // entry of the live ACL; the set, when the call succeeds, is part of that entry, valid as long.
            guard unsafe acl_get_permset(entry, &permissionSet) == 0, let permissionSet = unsafe permissionSet else { throw .system("acl_get_permset", path: path, code: errno) }
            // Unsafe: `acl_clear_perms` on the set. Safe: the live entry's permission set, just fetched.
            unsafe acl_clear_perms(permissionSet)
            var bits = fixed.permissions
            while bits != 0 {
                let bit = bits & (~bits &+ 1)
                bits &= bits - 1
                // Unsafe: `acl_add_perm` on the set. Safe: the live entry's permission set; a bit it doesn't
                // know is refused by the call (an error, thrown).
                guard unsafe acl_add_perm(permissionSet, acl_perm_t(UInt32(truncatingIfNeeded: bit))) == 0 else {
                    throw .invalidMetadata("ACL permission \(bit), \(path.string)")
                }
            }
            // Unsafe: `acl_set_permset` with `entry` and its set. Safe: both the live ACL's, as above.
            guard unsafe acl_set_permset(entry, permissionSet) == 0 else { throw .system("acl_set_permset", path: path, code: errno) }
            var flagSet: acl_flagset_t?
            // Unsafe: `acl_get_flagset_np` with `entry` (as the raw pointer it takes) and a pointer to `flagSet`,
            // then reads it. Safe: an entry of the live ACL, one of the objects the call accepts; the set, when
            // it succeeds, is part of that entry, valid as long.
            guard unsafe acl_get_flagset_np(UnsafeMutableRawPointer(entry), &flagSet) == 0, let flagSet = unsafe flagSet else {
                throw .system("acl_get_flagset_np", path: path, code: errno)
            }
            // Unsafe: `acl_clear_flags_np` on the set. Safe: the live entry's flag set, just fetched.
            unsafe acl_clear_flags_np(flagSet)
            bits = fixed.flags
            while bits != 0 {
                let bit = bits & (~bits &+ 1)
                bits &= bits - 1
                // Unsafe: `acl_add_flag_np` on the set. Safe: the live entry's flag set; a bit it doesn't know is
                // refused by the call (an error, thrown).
                guard unsafe acl_add_flag_np(flagSet, acl_flag_t(UInt32(truncatingIfNeeded: bit))) == 0 else {
                    throw .invalidMetadata("ACL flag \(bit), \(path.string)")
                }
            }
            // Unsafe: `acl_set_flagset_np` with `entry` and its set. Safe: both the live ACL's, as above.
            guard unsafe acl_set_flagset_np(UnsafeMutableRawPointer(entry), flagSet) == 0 else {
                throw .system("acl_set_flagset_np", path: path, code: errno)
            }
        }
        // Unsafe: the ACL to `acl_set_fd_np`. Safe: not `nil` (checked after `acl_init`, and `acl_create_entry`
        // keeps it so), still live: the `defer` frees it only after this.
        if unsafe Sys.aclSet(descriptor, acl!) != 0 { throw .system("acl_set_fd", path: path, code: errno) }
    }
    #endif
}

// MARK: - Quarantine

/// The `com.apple.quarantine` attribute extracted items get, so Gatekeeper treats them as it treats the archive they
/// came from (as Archive Utility and `aa extract` do).
public struct Quarantine: Sendable, Hashable {
    /// The attribute's value.
    public let value: [UInt8]

    /// A quarantine attribute with this value.
    public init(value: [UInt8]) {
        self.value = value
    }

    /// The quarantine attribute of the file at `path` (the archive), or `nil` if it has none.
    /// (At most 1,024 bytes, as the system writes them; none on Linux, which has no quarantine: ``ExtendedAttributes``.)
    public init?(copyingFrom path: FilePath) {
        guard let value = ExtendedAttributes.value(
            EntryAttributes.quarantine, ofItemAt: path, followingSymbolicLink: true, maximumCount: 1024
        ), !value.isEmpty else { return nil }
        self.value = value
    }

    /// The strictest quarantine of the files at `paths` (an archive's parts), or `nil` when none has one: what they make
    /// is no better known than the least known of them. One the user hasn't approved goes before one they have, then the
    /// first. One call a file.
    public init?(strictestOf paths: [FilePath]) {
        var strictest: Quarantine?
        for path in paths {
            guard let quarantine = Quarantine(copyingFrom: path) else { continue }
            guard let current = strictest else {
                strictest = quarantine
                continue
            }
            if current.isApproved, !quarantine.isApproved { strictest = quarantine }
        }
        guard let strictest else { return nil }
        self = strictest
    }

    /// Whether the user has already agreed to open the item: `QTN_FLAG_USER_APPROVED` (0x40) in the value's flags, its
    /// first field (`0083;…`), in hex. A value without them isn't approved.
    var isApproved: Bool {
        let flags = value.prefix { $0 != UInt8(ascii: ";") }
        guard let bits = UInt32(String(decoding: flags, as: UTF8.self), radix: 16) else { return false }
        return bits & 0x40 != 0
    }

    /// Sets it on an open item.
    ///
    /// - Returns: `nil`, or the `errno` of a failure (the destination decides what a failure means:
    ///   `Destination.quarantine(_:path:)`).
    func apply(_ descriptor: Int32) -> Int32? {
        // Unsafe: the value's buffer to `fsetxattr`. Safe: the array's own `count` bytes (or `nil` and 0), valid inside
        // `withUnsafeBytes`, read only during the call; the name is a string constant's C string.
        let result = value.withUnsafeBytes { unsafe Sys.fsetxattr(descriptor, EntryAttributes.quarantine, $0.baseAddress, $0.count, 0) }
        return result == 0 ? nil : errno
    }

    /// Sets it on the item at `path` (NUL-terminated), following no symbolic link in it, the last component's included
    /// (`XATTR_NOFOLLOW_ANY`).
    ///
    /// - Returns: `nil`, or the `errno` of a failure.
    func apply(path: UnsafePointer<CChar>) -> Int32? {
        // Unsafe: `path` and the value's buffer to `setxattr`. Safe: the caller's NUL-terminated path, and the array's own
        // `count` bytes (or `nil` and 0), valid inside `withUnsafeBytes`, read only during the call; the name is a string
        // constant's C string.
        let result = value.withUnsafeBytes { unsafe Sys.setxattr(path, EntryAttributes.quarantine, $0.baseAddress, $0.count, XATTR_NOFOLLOW_ANY) }
        return result == 0 ? nil : errno
    }
}

/// NUL-terminated copies of byte runs, on the stack up to 1,024 bytes with the NUL (`withTemporaryAllocation`'s limit):
/// every `EntryPath` (under `PATH_MAX`, 1,024, bytes) fits; a longer run (a symbolic link's target) is copied to the
/// heap.
enum CString {
    /// Calls `body` with a NUL-terminated copy of `count` bytes at `bytes`.
    @inline(__always)
    static func with<R, E: Error>(_ bytes: UnsafeRawPointer, count: Int, _ body: (UnsafePointer<CChar>) throws(E) -> R) throws(E) -> R {
        // Unsafe: the caller's bytes as a span, and `body` (it takes a pointer) passed on. Safe: the caller keeps
        // `count` readable bytes at `bytes` for the call (the contract); `body` is called as the caller's would be.
        try unsafe with(RawSpan(_unsafeStart: bytes, byteCount: count), body)
    }

    /// Calls `body` with a NUL-terminated copy of a span's bytes.
    @inline(__always)
    static func with<R, E: Error>(_ span: RawSpan, _ body: (UnsafePointer<CChar>) throws(E) -> R) throws(E) -> R {
        // The span's bytes, then the NUL: checked appends into exactly that room.
        try withTemporaryAllocation(byteCount: span.byteCount + 1, alignment: 1) { (string: inout OutputRawSpan) throws(E) -> R in
            string.append(copying: span)
            string.append(0, as: UInt8.self)
            return try string.bytes.withUnsafeBytes { bytes throws(E) -> R in
                // Unsafe: the copy as a C string to `body`. Safe: NUL-terminated just above (at least that byte, so an
                // address), bytes `CChar`-compatible, valid until this closure returns, which `body` (non-escaping)
                // does first.
                try unsafe body(bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
        }
    }
}
