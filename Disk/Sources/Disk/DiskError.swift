#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What failed writing a tree to disk. Every Disk call throws this (typed throws); its strings are made only when
/// something fails.
public enum DiskError: Error, Sendable, Equatable, CustomStringConvertible {
    /// A path that could lead out of the destination, or that isn't one canonical relative path: absolute, an empty,
    /// `.`, or `..` component, a NUL byte, or `PATH_MAX` bytes or more.
    case unsafePath(String)
    /// The kernel refused to resolve the path within the destination: a symbolic link in it (`ELOOP` from
    /// `O_NOFOLLOW_ANY`), or a way out of it (`ENOTCAPABLE` from `O_RESOLVE_BENEATH`). Nothing was made.
    case escapesDestination(String)
    /// Something is already at the path and the policy is ``ExistingItemPolicy/fail``, or it can't be replaced (a
    /// directory where a file goes).
    case exists(String)
    /// A component of the path exists and isn't a directory (a file or a symbolic link where a directory goes).
    case notADirectory(String)
    /// An entry the options refuse: a device without ``DestinationOptions/allowsDevices``, a symbolic link pointing out
    /// of the destination with ``SymbolicLinkPolicy/withinDestination``.
    case refused(String)
    /// Malformed metadata: an extended-attribute or ACL blob, a file's contents longer or shorter than its size.
    case invalidMetadata(String)
    /// A system call failed: the operation, the entry's path, and the error.
    case system(String, path: String, Errno)
    /// A read reached the end of the file (``InputFile``) before the bytes it asked for: the file is shorter than its
    /// format says, or shrank. The path.
    case endOfFile(String)
    /// A file read whole (``InputFile/contents(of:maximumCount:)``) is longer than the most the caller accepts.
    case tooLarge(String, limit: Int)
    /// The extraction already stopped on another entry's failure: what a planner call throws then. The extraction's
    /// error (``ExtractionError``) is that failure, a source's own included.
    case stopped
    /// The task was cancelled.
    case cancelled
    /// A source deferred the file (``ContentSource/write(_:to:)`` threw it): it needs memory it couldn't take while
    /// other files were written. Disk removes what was written of it, records no failure, and keeps the job (parked) for
    /// the planner to queue again with new contents (``Planner/requeueDeferred(_:)``). A file the plan doesn't queue
    /// again fails with it.
    case deferred

    /// Whether the volume ran out of room (`ENOSPC`, or `EDQUOT`: the user's quota), for a message that says so rather
    /// than the call that noticed. exFAT and FAT answer `EINVAL` instead when full; Disk reports that as `ENOSPC` where
    /// the volume's free space shows it (``VolumeSpace``).
    public var isVolumeFull: Bool {
        if case let .system(_, _, code) = self { return code == .noSpace || code == .diskQuotaExceeded }
        return false
    }

    /// ``description`` as a sentence: its first letter capitalized and a period at the end, for formats whose errors'
    /// descriptions are sentences.
    public var sentence: String {
        let text = description
        return "\(text.prefix(1).uppercased())\(text.dropFirst())."
    }

    public var description: String {
        switch self {
        case let .unsafePath(path): "unsafe path: \(path)"
        case let .escapesDestination(path): "path leads out of the destination: \(path)"
        case let .exists(path): "already exists: \(path)"
        case let .notADirectory(path): "not a directory: \(path)"
        case let .refused(what): "refused: \(what)"
        case let .invalidMetadata(what): "invalid metadata: \(what)"
        case let .system(operation, path, errno): "\(operation) \(path): \(errno)"
        case let .endOfFile(path): "the file ends before the bytes read: \(path)"
        case let .tooLarge(path, limit): "larger than \(limit) bytes: \(path)"
        case .stopped: "stopped by another entry's failure"
        case .cancelled: "cancelled"
        case .deferred: "deferred, and not written again"
        }
    }

    /// The error for `operation` failing on `path` with `code`: links in the path and escapes get their own cases, so
    /// callers can tell an attack from a failure.
    static func system(_ operation: String, path: String, code: Int32) -> DiskError {
        switch code {
        case ELOOP, ENOTCAPABLE: .escapesDestination(path)
        case EEXIST: .exists(path)
        case ENOTDIR: .notADirectory(path)
        default: .system(operation, path: path, Errno(rawValue: code))
        }
    }
}

/// exFAT and FAT answer `EINVAL` where other volumes answer `ENOSPC` (measured on `hdiutil` images: a 256 KB exFAT
/// volume refused the next write with 32 KiB still shown free, an 8 MB one answered `ENOSPC`), and `EINVAL` also means
/// a name they can't hold. So on those volumes only, a write's `EINVAL` is a full volume when the free bytes are below
/// what the call needed, and a create's when the name is valid UTF-8 and less than a cluster is free. No other code, and
/// no other volume, is changed. Only failures get here.
package enum VolumeSpace {
    /// `code`, or `ENOSPC` for exFAT's or FAT's `EINVAL` from a write of `needed` bytes the volume hasn't room for.
    static func code(_ code: Int32, descriptor: Int32, needed: Int) -> Int32 {
        guard code == EINVAL else { return code }
        return Self.code(code, space: fatSpace(descriptor), needed: needed)
    }

    /// `code`, or `ENOSPC` for an `EINVAL` from a write of `needed` bytes on an exFAT or FAT volume with `space`
    /// (``fatSpace(type:blocks:available:blockSize:)``).
    package static func code(_ code: Int32, space: (free: Int, cluster: Int)?, needed: Int) -> Int32 {
        guard code == EINVAL, let space else { return code }
        return space.free < needed ? ENOSPC : code
    }

    /// `code`, or `ENOSPC` for exFAT's or FAT's `EINVAL` from creating `name` (a valid UTF-8 name) in `directory` with
    /// less than a cluster free.
    static func code(_ code: Int32, directory: Int32, name: UnsafePointer<CChar>) -> Int32 {
        // Unsafe: `name` to `String(validatingCString:)`. Safe: the caller's NUL-terminated name, read during the call.
        guard code == EINVAL, unsafe String(validatingCString: name) != nil, let space = fatSpace(directory) else { return code }
        return space.free < space.cluster ? ENOSPC : code
    }

    /// The free bytes and the cluster size of the volume holding `descriptor`, if it's exFAT or FAT.
    private static func fatSpace(_ descriptor: Int32) -> (free: Int, cluster: Int)? {
        #if !canImport(Darwin)
        return nil // Linux's vfat and exFAT answer `ENOSPC` themselves.
        #else
        var info = statfs()
        // Unsafe: `fstatfs` writes `info`. Safe: a local `statfs`.
        guard unsafe fstatfs(descriptor, &info) == 0 else { return nil }
        // Unsafe: the name's bytes, a fixed array of `CChar`. Safe: read inside the closure, up to its NUL.
        let type = withUnsafeBytes(of: info.f_fstypename) { unsafe String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return fatSpace(type: type, blocks: info.f_blocks, available: info.f_bavail, blockSize: Int(info.f_bsize))
        #endif
    }

    /// The free bytes and the cluster size of a volume of `type` (`statfs`'s name), if it's exFAT or FAT, from its size
    /// and available count in blocks of `blockSize` bytes. A count beyond the volume's size is none: an overfilled exFAT
    /// volume answers `f_bavail` 0xFFFFFFFD (measured on a 256 KB image: its count gone below 0).
    package static func fatSpace(type: String, blocks: UInt64, available: UInt64, blockSize: Int) -> (free: Int, cluster: Int)? {
        guard type == "exfat" || type == "msdos" else { return nil }
        let free = available > blocks ? 0 : Int(available) &* blockSize
        return (free, blockSize)
    }
}
