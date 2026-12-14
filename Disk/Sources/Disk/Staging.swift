#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Synchronization

/// Staging directories' names, their removal in the background, and the sweep of ones a process left behind.
///
/// A staging directory is `.NAME.partial-HOST.PID.START.RANDOM` beside where it will be published; set aside for
/// removal, `.NAME.discarded-HOST.PID.START.RANDOM`. `HOST` is this Mac's (the first three bytes of its hardware UUID,
/// `gethostuuid`), `PID` and `START` (microseconds since 1970, hex) the process's, so a sweep removes only what a
/// process of this Mac that has ended left: never another Mac's on a shared volume, never a live process's. `NAME` is
/// truncated (at a character boundary) so the whole fits every file system's name limit.
package enum StagingName {
    package static let partial = "partial"
    package static let discarded = "discarded"

    /// The bytes of `NAME` a name keeps. HFS+ limits a name to 255 UTF-16 units after decomposition, and a UTF-8 byte
    /// can become 1.5 units (`ǖ`: 2 bytes, 3 units decomposed), so 126 bytes (189 units at worst) plus the longest
    /// suffix (`.discarded-`, 6 hex digits, 10 digits, 16 hex digits, 6 hex digits, three dots: 54) and the leading dot
    /// fit 255 units, and 255 bytes elsewhere.
    static let maximumBaseByteCount = 126

    /// What's known of a process.
    package enum ProcessState: Equatable {
        /// Running, started at this time (microseconds since 1970).
        case running(start: UInt64)
        /// No such process.
        case gone
        /// The system didn't say: kept, as if running.
        case unknown
    }

    /// This process's marker: `HOST.PID.START`.
    package static let marker: String = {
        let pid = getpid()
        let start: UInt64 = if case let .running(start) = state(of: pid) { start } else { 0 }
        return "\(hostTag).\(pid).\(String(start, radix: 16))"
    }()

    #if !canImport(Darwin)
    /// Linux's tag: 24 bits of a hash of the machine (`/etc/machine-id`, stable across boots) and the process's PID
    /// namespace (its inode, unique among live namespaces: a container's PIDs are its own), in hex; `nil` if the
    /// namespace can't be read, and then nothing is swept. A process in another namespace or on another machine sharing
    /// the volume never matches (but for a 24-bit collision, as Darwin's three UUID bytes).
    package static let linuxHostTag: String? = {
        // `/proc` must be this PID namespace's (`unshare -p` without `--mount-proc` leaves the parent's, where
        // `/proc/PID` is another process): its `self` is this process's PID.
        guard let own = readSmallFile("/proc/self/stat"), let space = own.firstIndex(of: 0x20),
              Int32(String(decoding: own[..<space], as: UTF8.self)) == getpid()
        else { return nil }
        var namespace = stat()
        // Unsafe: `fstatat` writes through a pointer to `namespace`. Safe: a local `stat`. (The link followed: the
        // namespace's own inode.)
        guard unsafe fstatat(AT_FDCWD, "/proc/self/ns/pid", &namespace, 0) == 0 else { return nil }
        var bytes = readSmallFile("/etc/machine-id") ?? []
        var inode = UInt64(namespace.st_ino)
        for _ in 0..<8 {
            bytes.append(UInt8(truncatingIfNeeded: inode))
            inode >>= 8
        }
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        let tag = String((hash ^ hash >> 24 ^ hash >> 48) & 0xFF_FFFF, radix: 16)
        return String(repeating: "0", count: 6 - tag.count) + tag
    }()

    /// This machine's tag (``linuxHostTag``; `000000` if it can't be read).
    package static let hostTag: String = linuxHostTag ?? "000000"

    /// Process `pid`'s state, from `/proc/PID/stat`: its start time in clock ticks since boot (field 22, counted after
    /// the command's last `)`: a command may hold spaces and parentheses), which a reused PID doesn't repeat within a
    /// boot. A start of another boot can't be told from this boot's: such a PID is kept (the safe way to be wrong).
    package static func state(of pid: Int32) -> ProcessState {
        // No such file: no such process (`ESRCH`: one that ended while being read).
        guard let stat = readSmallFile("/proc/\(pid)/stat") else { return errno == ENOENT || errno == ESRCH ? .gone : .unknown }
        guard let close = stat.lastIndex(of: 0x29) else { return .unknown }
        let fields = stat[(close + 1)...].split(separator: 0x20)
        // Fields 3… follow the `)`: field 22 is the 20th.
        guard fields.count >= 20, let start = UInt64(String(decoding: fields[19], as: UTF8.self)) else { return .unknown }
        return .running(start: start)
    }
    #else
    /// This Mac's tag: its hardware UUID's first three bytes, in hex (`000000` if it can't be read).
    package static let hostTag: String = {
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var wait = timespec(tv_sec: 1, tv_nsec: 0)
        // Unsafe: `gethostuuid` writes 16 bytes through a pointer to `uuid` and reads `wait`. Safe: both locals of the
        // types it takes, valid for the call.
        guard unsafe gethostuuid(&uuid, &wait) == 0 else { return "000000" }
        return [uuid.0, uuid.1, uuid.2].map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }()

    /// Process `pid`'s state, by `sysctl(KERN_PROC_PID)`: any user's process (`proc_pidinfo` refuses others'), its start
    /// time to the microsecond.
    package static func state(of pid: Int32) -> ProcessState {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        // Unsafe (the next four): `kinfo_proc` holds pointers (kernel addresses, never dereferenced here). Safe: a zeroed
        // local the kernel fills; only its start time, a plain `timeval`, is read.
        var info = unsafe kinfo_proc()
        var size = unsafe MemoryLayout<kinfo_proc>.size
        // `sysctl` reads the 4-element `mib` and writes at most `size` bytes through a pointer to `info`: the array's
        // own storage, and a local `kinfo_proc` of that size.
        guard unsafe sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return .unknown }
        // A process that doesn't exist: the call succeeds and returns nothing.
        guard unsafe size >= MemoryLayout<kinfo_proc>.size else { return .gone }
        let time = unsafe info.kp_proc.p_un.__p_starttime
        return .running(start: UInt64(max(0, time.tv_sec)) * 1_000_000 + UInt64(max(0, time.tv_usec)))
    }
    #endif

    /// `.NAME.KIND-MARKER.RANDOM`, with `NAME` truncated to fit.
    package static func make(base: String, kind: String) -> [UInt8] {
        var bytes = Array(base.utf8)
        if bytes.count > maximumBaseByteCount {
            bytes.removeLast(bytes.count - maximumBaseByteCount)
            // A character cut short: the last lead byte and fewer continuation bytes than it calls for. Dropped.
            var continuations = 0
            while continuations < bytes.count, bytes[bytes.count - 1 - continuations] & 0xC0 == 0x80 {
                continuations += 1
            }
            let leadIndex = bytes.count - 1 - continuations
            if leadIndex >= 0 {
                let lead = bytes[leadIndex]
                let length = lead < 0x80 ? 1 : lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
                if continuations + 1 < length { bytes.removeLast(continuations + 1) }
            }
        }
        var generator = SystemRandomNumberGenerator()
        let random = String(generator.next() & 0xFF_FFFF, radix: 16)
        return [0x2E] + bytes + Array(".\(kind)-\(marker).\(random)".utf8)
    }

    /// The marker of a staging name (`HOST`, `PID`, `START`), or `nil` if `name` isn't one. The rightmost marker of
    /// either kind decides (an archive's own name may hold `.partial-`).
    package static func parse(_ name: [UInt8]) -> (host: String, pid: Int32, start: UInt64)? {
        guard name.first == 0x2E else { return nil }
        let markers = [partial, discarded].compactMap { kind -> (at: Int, count: Int)? in
            let needle = Array(".\(kind)-".utf8)
            return lastIndex(of: needle, in: name).map { ($0, needle.count) }
        }
        guard let found = markers.max(by: { $0.at < $1.at }) else { return nil }
        let fields = name[(found.at + found.count)...].split(separator: 0x2E, omittingEmptySubsequences: false)
        guard fields.count == 4, let pid = Int32(String(decoding: fields[1], as: UTF8.self)),
              let start = UInt64(String(decoding: fields[2], as: UTF8.self), radix: 16)
        else { return nil }
        return (String(decoding: fields[0], as: UTF8.self), pid, start)
    }

    /// Where `needle` last starts in `haystack`.
    private static func lastIndex(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard haystack.count >= needle.count else { return nil }
        var index = haystack.count - needle.count
        while index >= 0 {
            if haystack[index..<(index + needle.count)].elementsEqual(needle) { return index }
            index -= 1
        }
        return nil
    }
}

/// A tree set aside for removal (``Destination/discard()``, ``Destination/sweepAbandoned(in:)``), being removed on a
/// background queue: what's left is hidden (a dot name) and harmless meanwhile. Any number of tasks may ``wait()``.
///
/// The removal holds the directory's own descriptor from when it was set aside: it empties that directory, whatever has
/// been renamed since, and removes the name only if it's still that directory (another directory renamed there is left
/// alone).
public final class Removal: Sendable {
    private struct State {
        var finished = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    /// The queue removals run on, one at a time, at utility priority: blocking file system calls, kept off Swift
    /// concurrency's threads.
    private static let queue = DispatchQueue(label: "Disk.Removal", qos: .utility)

    /// Starts removing the directory open as `directory`, named `name` in the directory open as `parent`. Both
    /// descriptors are this removal's: closed when it's done.
    init(directory: Int32, name: [UInt8], in parent: Int32) {
        #if DEBUG
        // The faults' record of descriptors follows the removal onto its queue.
        let faults = SyscallFaults.current
        #endif
        Self.queue.async { [self] in
            #if DEBUG
            SyscallFaults.$current.withValue(faults) { Self.remove(directory, name, parent) }
            #else
            Self.remove(directory, name, parent)
            #endif
            let waiters = state.withLock { state in
                state.finished = true
                defer { state.waiters = [] }
                return state.waiters
            }
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    private static func remove(_ directory: Int32, _ name: [UInt8], _ parent: Int32) {
        TreeRemoval.remove(held: directory, name: name, in: parent)
        Sys.close(directory)
        Sys.close(parent)
    }

    /// Whether the tree is gone.
    public var isFinished: Bool { state.withLock { $0.finished } }

    /// Waits until the tree is gone, raising the removal queue to the waiting task's priority meanwhile.
    public func wait() async {
        guard !isFinished else { return }
        // Someone is waiting (a full volume's failure reported after its removal, a quit or an interrupt finishing the
        // removals): the queue's utility QoS, and the work queued ahead (a launch's sweep), would hold them up. A block at
        // the waiter's QoS with `.enforceQoS` raises the queue, the removal running included, until it has run (a
        // removal measured at thread priority 20 went to 31: Unwrap/RESULTS.md, 2026-12-11, "priority").
        let qos = DispatchQoS(qosClass: FileSystemLanes.currentQualityOfService, relativePriority: 0)
        // Above utility (by name: Linux's Dispatch keeps the classes' raw values internal).
        let aboveUtility = switch qos.qosClass {
        case .default, .userInitiated, .userInteractive: true
        default: false
        }
        if aboveUtility {
            Self.queue.async(qos: qos, flags: .enforceQoS) {}
        }
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { state in
                if state.finished { return true }
                state.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

public extension Destination {
    /// Removes, in the background, staging directories in `directory` that a process of this Mac left behind when it
    /// ended (a crash, a forced quit, a quit before a removal finished): names this file system and this Mac made
    /// (``Destination/staging(for:options:)``), whose process is gone or isn't the one that made them (a PID reused). Only
    /// on a local volume (another Mac's work in progress on a shared one is never touched), only directories, only this
    /// user's (checked on the directory opened without following links, the one removed). Call it before staging in a
    /// directory.
    ///
    /// - Returns: The removals started (for a test to wait on); errors reading the directory are ignored (nothing to
    ///   sweep).
    @discardableResult
    static func sweepAbandoned(in directory: FilePath) -> [Removal] {
        // Unsafe: `withPlatformString`'s C string to `openat`. Safe: NUL-terminated, valid inside the closure.
        let parent = unsafe directory.withPlatformString { unsafe Sys.openat(AT_FDCWD, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard parent >= 0 else { return [] }
        defer { Sys.close(parent) }
        #if !canImport(Darwin)
        // Linux: a local volume (one `VolumeKind` lists), and a namespace to tell this machine's processes by.
        let kind = VolumeKind(parent)
        guard kind == .local || kind == .fat, StagingName.linuxHostTag != nil else { return [] }
        #else
        var volume = statfs()
        // Unsafe: `fstatfs` writes through a pointer to `volume`. Safe: a local `statfs`.
        guard unsafe fstatfs(parent, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return [] }
        #endif
        var abandoned: [[UInt8]] = []
        let listing = Sys.duplicate(parent)
        guard listing >= 0 else { return [] }
        // Unsafe: `fdopendir` takes `listing` and returns a stream. Safe: checked for `nil`; closed once below.
        guard let stream = unsafe fdopendir(listing) else {
            Sys.close(listing)
            return []
        }
        // Unsafe: `readdir` on the open stream, returning an entry. Safe: the entry is the stream's, valid until the next
        // `readdir` or `closedir`, and used only in this iteration.
        while let entry = unsafe readdir(stream) {
            // Unsafe: a pointer to the entry's `d_name`. Safe: the entry is valid for this iteration; the pointer is used
            // only inside the closure, which copies the name.
            let name: [UInt8] = unsafe withUnsafePointer(to: entry.pointee.d_name) { tuple in
                // Unsafe: the tuple of `CChar`s as raw bytes. Safe: a homogeneous tuple is laid out as an array.
                let bytes = unsafe UnsafeRawPointer(tuple)
                // Unsafe: `strlen` and a buffer over the name. Safe: `d_name` is NUL-terminated within the record.
                return unsafe Array(UnsafeRawBufferPointer(start: bytes, count: strlen(bytes.assumingMemoryBound(to: CChar.self))))
            }
            guard let marker = StagingName.parse(name), marker.host == StagingName.hostTag else { continue }
            // Swept only when the maker is known to be gone: no such process, or one that started at another time (a
            // reused PID). A live maker (this process included) or an unknown state keeps it.
            switch StagingName.state(of: marker.pid) {
            case .gone: abandoned.append(name)
            case let .running(start) where start != marker.start: abandoned.append(name)
            case .running, .unknown: continue
            }
        }
        // Unsafe: `closedir` on the stream. Safe: open until now, closed once.
        unsafe Sys.closedir(stream, descriptor: listing)
        var removals: [Removal] = []
        for name in abandoned {
            // The directory itself, opened without following a link: what's checked is what's removed.
            // Unsafe: the name to `openat`. Safe: `CString.with`'s NUL-terminated copy, valid in the body.
            let held = unsafe CString.with(name.span.bytes) { unsafe Sys.openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard held >= 0 else { continue }
            var info = stat()
            guard Sys.fstat(held, &info) == 0, info.st_uid == geteuid() else {
                Sys.close(held)
                continue
            }
            let own = Sys.duplicate(parent)
            guard own >= 0 else {
                Sys.close(held)
                continue
            }
            removals.append(Removal(directory: held, name: name, in: own))
        }
        return removals
    }
}
