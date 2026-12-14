#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// An item's extended attributes, read and written directly (not through an extraction): what the formats read from
/// a file (a resource fork, a quarantine), and what tests set up and check. A symbolic link at the path is the item
/// itself, never followed, unless a reader is asked to follow it.
///
/// Darwin stores them. On Linux, Disk writes none (extractions count them as
/// ``VolumeShortfalls/itemsWithoutExtendedAttributes``), and these calls do the same: ``isSupported`` is `false`,
/// reads find nothing, and writes throw `Errno.notSupported`.
public enum ExtendedAttributes {
    /// Whether this platform's items carry extended attributes Disk reads and writes.
    #if canImport(Darwin)
    public static let isSupported = true
    #else
    public static let isSupported = false
    #endif

    /// The names of the item's attributes, in the order the file system lists them.
    ///
    /// - Parameter path: The item.
    /// - Returns: The names; empty if it has none, can't be read, or the platform has none.
    public static func names(ofItemAt path: String) -> [String] {
        #if canImport(Darwin)
        // Unsafe: the path as a C string and the buffer, valid for the call; `nil`'s 0 bytes ask only the length.
        let names = unsafe readGrowing { unsafe listxattr(path, $0, $1, XATTR_NOFOLLOW) } ?? []
        return names.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        #else
        return []
        #endif
    }

    /// One attribute's value.
    ///
    /// - Parameters:
    ///   - name: The attribute.
    ///   - path: The item.
    ///   - followingSymbolicLink: Whether a symbolic link at `path` is followed to its target (by default the link's
    ///     own attributes are read).
    ///   - showingCompression: Whether to read `com.apple.decmpfs` and a compressed file's resource fork, which Darwin
    ///     hides otherwise (`XATTR_SHOWCOMPRESSION`).
    ///   - maximumCount: The largest value read: a larger one reads as `nil`, before anything is allocated for it.
    /// - Returns: The value, or `nil` if the item doesn't have it, it's larger than `maximumCount`, or the platform has
    ///   none.
    public static func value(
        _ name: String, ofItemAt path: FilePath, followingSymbolicLink: Bool = false, showingCompression: Bool = false,
        maximumCount: Int = .max
    ) -> [UInt8]? {
        #if canImport(Darwin)
        let options = (followingSymbolicLink ? 0 : XATTR_NOFOLLOW) | (showingCompression ? XATTR_SHOWCOMPRESSION : 0)
        // Unsafe: the path's C string, valid for the closure, where the calls are.
        return unsafe path.withPlatformString { path in
            // Unsafe: C strings and the buffer, valid for the call; `nil`'s 0 bytes ask only the length.
            unsafe readGrowing(maximumCount: maximumCount) { unsafe getxattr(path, name, $0, $1, 0, options) }
        }
        #else
        return nil
        #endif
    }

    /// One attribute's value.
    ///
    /// - Parameters:
    ///   - name: The attribute.
    ///   - path: The item.
    ///   - followingSymbolicLink: Whether a symbolic link at `path` is followed to its target (by default the link's
    ///     own attributes are read).
    ///   - showingCompression: Whether to read `com.apple.decmpfs` and a compressed file's resource fork, which Darwin
    ///     hides otherwise (`XATTR_SHOWCOMPRESSION`).
    ///   - maximumCount: The largest value read: a larger one reads as `nil`, before anything is allocated for it.
    /// - Returns: The value, or `nil` if the item doesn't have it, it's larger than `maximumCount`, or the platform has
    ///   none.
    public static func value(
        _ name: String, ofItemAt path: String, followingSymbolicLink: Bool = false, showingCompression: Bool = false,
        maximumCount: Int = .max
    ) -> [UInt8]? {
        value(
            name, ofItemAt: FilePath(path), followingSymbolicLink: followingSymbolicLink,
            showingCompression: showingCompression, maximumCount: maximumCount
        )
    }

    /// One attribute's value, of an open item.
    ///
    /// - Parameters:
    ///   - name: The attribute.
    ///   - descriptor: The open item.
    /// - Returns: The value, or `nil` if the item doesn't have it (or the platform has none).
    public static func value(_ name: String, of descriptor: Int32) -> [UInt8]? {
        #if canImport(Darwin)
        // Unsafe: the name as a C string and the buffer, valid for the call; `nil`'s 0 bytes ask only the length.
        unsafe readGrowing { unsafe fgetxattr(descriptor, name, $0, $1, 0, 0) }
        #else
        nil
        #endif
    }

    /// Sets one attribute, replacing a value it has.
    ///
    /// - Parameters:
    ///   - name: The attribute.
    ///   - value: Its value.
    ///   - path: The item.
    /// - Throws: `setxattr`'s `Errno`; `Errno.notSupported` where the platform has none.
    public static func set(_ name: String, to value: [UInt8], onItemAt path: String) throws(Errno) {
        #if canImport(Darwin)
        // Unsafe: C strings and the value's bytes, valid for the call.
        let result = value.withUnsafeBytes { unsafe setxattr(path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        if result != 0 { throw Errno(rawValue: errno) }
        #else
        throw .notSupported
        #endif
    }

    /// Sets one attribute of an open item, replacing a value it has.
    ///
    /// - Parameters:
    ///   - name: The attribute.
    ///   - value: Its value.
    ///   - descriptor: The open item.
    /// - Throws: `fsetxattr`'s `Errno`; `Errno.notSupported` where the platform has none.
    public static func set(_ name: String, to value: [UInt8], on descriptor: Int32) throws(Errno) {
        #if canImport(Darwin)
        // Unsafe: the name as a C string and the value's bytes, valid for the call.
        let result = value.withUnsafeBytes { unsafe fsetxattr(descriptor, name, $0.baseAddress, $0.count, 0, 0) }
        if result != 0 { throw Errno(rawValue: errno) }
        #else
        throw .notSupported
        #endif
    }

    /// Removes one attribute.
    ///
    /// - Parameters:
    ///   - name: The attribute.
    ///   - path: The item.
    /// - Throws: `removexattr`'s `Errno` (`ENOATTR` if the item hasn't it); `Errno.notSupported` where the platform
    ///   has none.
    public static func remove(_ name: String, fromItemAt path: String) throws(Errno) {
        #if canImport(Darwin)
        // Unsafe: C strings, valid for the call.
        if unsafe removexattr(path, name, XATTR_NOFOLLOW) != 0 { throw Errno(rawValue: errno) }
        #else
        throw .notSupported
        #endif
    }

    #if canImport(Darwin)
    /// A size-then-read call's bytes: `call(nil, 0)` gives the length, `call(buffer, count)` reads. An attribute that
    /// grows between the two (`ERANGE`) is asked again, a few times.
    ///
    /// - Returns: The bytes, or `nil` if a call fails, or the length is over `maximumCount`.
    private static func readGrowing(
        maximumCount: Int = .max, _ call: (UnsafeMutableRawPointer?, Int) -> Int
    ) -> [UInt8]? {
        for _ in 0..<4 {
            let size = call(nil, 0)
            guard size >= 0, size <= maximumCount else { return nil }
            var bytes = [UInt8](repeating: 0, count: size)
            // Unsafe: the array's buffer, valid inside the closure, where `call` reads at most its `count` bytes.
            let read = bytes.withUnsafeMutableBytes { unsafe call($0.baseAddress, $0.count) }
            if read >= 0 {
                bytes.removeLast(size - min(size, read))
                return bytes
            }
            guard errno == ERANGE else { return nil }
        }
        return nil
    }
    #endif
}
