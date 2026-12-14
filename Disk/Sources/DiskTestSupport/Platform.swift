#if canImport(Darwin)
public import Darwin
#elseif canImport(Glibc)
public import Glibc
#endif
import Disk
import Foundation

// What a test can set up and check on this platform's files, with one answer per platform here, so tests write no
// `#if`: DiskTesting's `.needs(…)` trait skips a test visibly where a capability is missing.

/// Something about files a test may need that not every platform has.
public enum TestCapability: String, Sendable, CaseIterable, CustomStringConvertible {
    /// Extended attributes, which Disk writes only on Darwin (``ExtendedAttributes``).
    case extendedAttributes = "extended attributes"
    /// BSD file flags (``FileFlags``): Darwin only.
    case fileFlags = "file flags"
    /// Items' creation (birth) times, read and set: Darwin only (Linux's `statx` reads them on some file systems, and
    /// nothing sets them).
    case creationTimes = "creation times"
    /// Access control lists (`acl_get_link_np`, Darwin's extended ACLs): Darwin only.
    case accessControlLists = "access control lists"
    /// APFS/HFS+ compression (`decmpfs`): Darwin only.
    case fileCompression = "file compression"
    /// Disk images of other file systems, attached for a test (``TestVolume``, `hdiutil`): Darwin only.
    case diskImages = "disk images"
    /// Case-insensitive names on the temporary directory's volume (APFS as Macs format it): what tests of name
    /// collisions in one directory need. Linux's usual volumes are case-sensitive.
    case caseInsensitiveTemporaryDirectory = "a case-insensitive temporary directory"

    /// Whether this platform has it.
    public var isAvailable: Bool {
        switch self {
        case .extendedAttributes: ExtendedAttributes.isSupported
        case .fileFlags: FileFlags.isSupported
        case .diskImages: TestVolume.isSupported
        case .caseInsensitiveTemporaryDirectory:
            VolumeTraits(at: FileManager.default.temporaryDirectory.path(percentEncoded: false)).isCaseSensitive == false
        case .creationTimes, .accessControlLists, .fileCompression:
            #if canImport(Darwin)
            true
            #else
            false
            #endif
        }
    }

    public var description: String { rawValue }
}

/// A test setup or check this platform can't do (``TestCapability``).
public struct Unsupported: Error, CustomStringConvertible {
    /// What's missing.
    public let capability: TestCapability

    public init(_ capability: TestCapability) {
        self.capability = capability
    }

    public var description: String { "this platform has no \(capability)" }
}

/// An item's creation (birth) time, not following a symbolic link.
///
/// - Parameter path: The item.
/// - Returns: `st_birthtimespec` (Darwin); `nil` if it can't be read, or on Linux (``TestCapability/creationTimes``).
public func creationTime(ofItemAt path: String) -> TreeItem.Time? {
    #if canImport(Darwin)
    var info = stat()
    // Unsafe: the path as a C string and `info`, valid for the call.
    guard unsafe lstat(path, &info) == 0 else { return nil }
    return TreeItem.Time(seconds: info.st_birthtimespec.tv_sec, nanoseconds: info.st_birthtimespec.tv_nsec)
    #else
    return nil
    #endif
}

/// The path of the file an open descriptor refers to: `fcntl(F_GETPATH)` (Darwin), the `/proc/self/fd` link (Linux).
///
/// A file removed while open keeps the path it had on both: Darwin gives it as it was, Linux's link appends
/// " (deleted)", which this drops when the link's whole text isn't an existing item (a name can end so).
///
/// - Parameter descriptor: The open descriptor.
/// - Returns: The path, or `nil` if it can't be read (a socket, a pipe, a `memfd`, a descriptor that isn't open).
public func path(ofDescriptor descriptor: Int32) -> String? {
    #if canImport(Darwin)
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    // Unsafe: `F_GETPATH` writes a C string of at most `MAXPATHLEN` bytes, the buffer's size.
    let result = buffer.withUnsafeMutableBytes { unsafe fcntl(descriptor, F_GETPATH, $0.baseAddress!) }
    guard result == 0 else { return nil }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    #else
    guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(descriptor)"),
          target.hasPrefix("/") else { return nil }
    let deleted = " (deleted)"
    if target.hasSuffix(deleted), !FileManager.default.fileExists(atPath: target) {
        return String(target.dropLast(deleted.count))
    }
    return target
    #endif
}

/// `stat`'s fields that the platforms name differently, under one name each, for tests on both.
public extension stat {
    /// The modification time: Darwin's `st_mtimespec`, Linux's `st_mtim`.
    var modificationTimespec: timespec {
        #if canImport(Darwin)
        st_mtimespec
        #else
        st_mtim
        #endif
    }

    /// The access time: Darwin's `st_atimespec`, Linux's `st_atim`.
    var accessTimespec: timespec {
        #if canImport(Darwin)
        st_atimespec
        #else
        st_atim
        #endif
    }

    /// The creation (birth) time: Darwin's `st_birthtimespec`; zero on Linux, whose `stat` has none
    /// (``TestCapability/creationTimes``: tests reading it carry `.needs(.creationTimes)`).
    var creationTimespec: timespec {
        #if canImport(Darwin)
        st_birthtimespec
        #else
        timespec()
        #endif
    }

    /// The modification time as ``TreeItem/Time``.
    var modificationTime: TreeItem.Time {
        TreeItem.Time(seconds: modificationTimespec.tv_sec, nanoseconds: modificationTimespec.tv_nsec)
    }

    /// `st_flags` (Darwin, as ``FileFlags``'s raw value); 0 on Linux, which has none (``TestCapability/fileFlags``).
    var fileFlags: UInt32 {
        #if canImport(Darwin)
        st_flags
        #else
        0
        #endif
    }
}
