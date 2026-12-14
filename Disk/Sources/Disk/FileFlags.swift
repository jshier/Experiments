#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// BSD file flags (`chflags(2)`'s `UF_` and `SF_` bits), with Darwin's values on every platform: archives store them
/// so, and tests and tools name them without the platform's constants.
///
/// Darwin stores them. Linux has none Disk sets (extractions count them as
/// ``VolumeShortfalls/itemsWithoutFlags``), so there ``isSupported`` is `false`, reads find none, and setting any
/// throws `Errno.notSupported` (setting none succeeds).
public struct FileFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// `UF_NODUMP`: not to be dumped.
    public static let noDump = FileFlags(rawValue: 0x1)
    /// `UF_IMMUTABLE`: may not be changed.
    public static let immutable = FileFlags(rawValue: 0x2)
    /// `UF_APPEND`: may only be appended to.
    public static let appendOnly = FileFlags(rawValue: 0x4)
    /// `UF_OPAQUE`: a directory opaque in union mounts.
    public static let opaque = FileFlags(rawValue: 0x8)
    /// `UF_COMPRESSED`: APFS/HFS+ compressed (`decmpfs`).
    public static let compressed = FileFlags(rawValue: 0x20)
    /// `UF_TRACKED`: renames and deletions are reported (document IDs).
    public static let tracked = FileFlags(rawValue: 0x40)
    /// `UF_DATAVAULT`: entitlement required to read and write.
    public static let dataVault = FileFlags(rawValue: 0x80)
    /// `UF_HIDDEN`: hidden from the Finder.
    public static let hidden = FileFlags(rawValue: 0x8000)
    /// `SF_ARCHIVED`: archived (superuser only).
    public static let systemArchived = FileFlags(rawValue: 0x1_0000)
    /// `SF_IMMUTABLE`: may not be changed (superuser only).
    public static let systemImmutable = FileFlags(rawValue: 0x2_0000)
    /// `SF_APPEND`: may only be appended to (superuser only).
    public static let systemAppendOnly = FileFlags(rawValue: 0x4_0000)
    /// `SF_RESTRICTED`: entitlement required for writing (System Integrity Protection).
    public static let systemRestricted = FileFlags(rawValue: 0x8_0000)
    /// `SF_NOUNLINK`: may not be removed or renamed.
    public static let systemNoUnlink = FileFlags(rawValue: 0x10_0000)

    /// Whether this platform's items carry flags Disk reads and sets.
    #if canImport(Darwin)
    public static let isSupported = true
    #else
    public static let isSupported = false
    #endif

    /// An item's flags (`lstat`'s `st_flags`), not following a symbolic link.
    ///
    /// - Parameter path: The item.
    /// - Returns: Its flags; `nil` if it can't be read, or the platform has none.
    public static func ofItem(at path: String) -> FileFlags? {
        #if canImport(Darwin)
        var info = stat()
        // Unsafe: the path as a C string and `info`, valid for the call.
        guard unsafe lstat(path, &info) == 0 else { return nil }
        return FileFlags(rawValue: info.st_flags)
        #else
        return nil
        #endif
    }

    /// Sets an item's flags (`lchflags`), not following a symbolic link: exactly these, others cleared.
    ///
    /// - Parameters:
    ///   - flags: The flags.
    ///   - path: The item.
    /// - Throws: `lchflags`'s `Errno`; `Errno.notSupported` where the platform has none (unless `flags` is empty,
    ///   where only a missing item fails, with `lstat`'s `Errno`).
    public static func set(_ flags: FileFlags, onItemAt path: String) throws(Errno) {
        #if canImport(Darwin)
        // Unsafe: the path as a C string, valid for the call.
        if unsafe lchflags(path, flags.rawValue) != 0 { throw Errno(rawValue: errno) }
        #else
        if !flags.isEmpty { throw .notSupported }
        // As Darwin's `lchflags` would, a missing item fails: a wrong path in a test isn't hidden.
        var info = stat()
        // Unsafe: the path as a C string and `info`, valid for the call.
        if unsafe lstat(path, &info) != 0 { throw Errno(rawValue: errno) }
        #endif
    }
}
