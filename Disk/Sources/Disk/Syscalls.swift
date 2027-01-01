#if DISK_SYSCALL_COUNTING
import BytesAsync
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if DEBUG
import Synchronization
#endif

/// The file system calls Disk makes, each through a wrapper here, so the `SyscallCounting` trait can count them.
///
/// package-benchmark's `.syscalls` metric on macOS is the process's total (`proc_pidinfo`'s Unix and Mach calls,
/// every thread, the runtime's waits and the allocator's too), so it can't say what one entry costs. These counters
/// are exactly Disk's calls, by kind. Without the trait (the default) the wrappers are the calls themselves: nothing is
/// compiled in.
public enum SyscallKind: Int, CaseIterable, Sendable {
    case openat, close, pwrite, mkdirat, fsetxattr, fsetattrlist, setattrlistat, fchflags
    case symlinkat, linkat, unlinkat, mkfifoat, mknodat, fstatat, fstat, fgetxattr, fremovexattr, setxattr, aclSet
    case renameat, pread, read, fcopyfile, ftruncate, punchHole, pwritev, other
}

#if DISK_SYSCALL_COUNTING
/// One atomic counter per kind of call, in one allocation.
enum SyscallCounters {
    static let shared = RelaxedCounters(count: SyscallKind.allCases.count)
}
#endif

@inline(__always)
func countSyscall(_ kind: SyscallKind) {
    MainThreadCalls.note(kind)
    #if DISK_SYSCALL_COUNTING
    SyscallCounters.shared.add(at: kind.rawValue)
    #endif
}

/// Counts a call (with the trait) and says whether to fail it instead (`errno` set): `false` always outside debug
/// builds, where it compiles to nothing.
@inline(__always)
func enterSyscall(_ kind: SyscallKind) -> Bool {
    countSyscall(kind)
    #if DEBUG
    if let faults = SyscallFaults.current {
        if let call = faults.cancelAtCall, faults.calls.add(1, ordering: .relaxed).newValue == call {
            faults.canceller.withLock { $0 }?()
        }
        if let code = faults.failures[kind], faults.fails(kind) {
            faults.failed.add(1, ordering: .relaxed)
            errno = code
            return true
        }
    }
    #endif
    return false
}

#if DEBUG
/// Debug builds only: failures injected into Disk's calls, for the task that sets them and the tasks it starts (an
/// extraction's writers), and the descriptors those tasks opened and closed, in order. Tests reach the paths a real
/// volume rarely takes (a quarantine refused, a full disk) and check that every descriptor is closed exactly once.
///
/// ```swift
/// let faults = SyscallFaults(failing: [.fsetxattr: ENOTSUP])
/// try await faults.run { … }
/// #expect(faults.doubleCloses.isEmpty && faults.leftOpen.isEmpty)
/// ```
///
/// Public (in debug builds only) so the clients' tests (NativeZip, NativeAEA, NativeArchives) inject faults and
/// cancellations into the Disk calls their extractions make.
public final class SyscallFaults: Sendable {
    /// The calls to fail, with the `errno` each sets.
    public let failures: [SyscallKind: Int32]
    /// The calls of each kind in ``failures`` that succeed before its failures start (none: every call fails).
    public let passes: [SyscallKind: Int]
    /// The call (counting from 1, every kind together) at which ``onCancel(_:)``'s closure runs: a cancellation at
    /// every point an extraction makes a call, swept by a test.
    public let cancelAtCall: Int?
    /// Opens (`true`) and closes, in order.
    private let events = Mutex<[(open: Bool, descriptor: Int32)]>([])
    let failed = Atomic<Int>(0)
    let calls = Atomic<Int>(0)
    let canceller = Mutex<(@Sendable () -> Void)?>(nil)
    /// Calls made so far of each kind that has ``passes``.
    private let passed = Mutex<[SyscallKind: Int]>([:])

    /// Calls failed so far (a test that injects a failure checks the code reached the call).
    public var injected: Int { failed.load(ordering: .relaxed) }

    /// Calls made so far, every kind together (counted only with ``cancelAtCall``).
    public var callCount: Int { calls.load(ordering: .relaxed) }

    @TaskLocal static var current: SyscallFaults?

    public init(failing failures: [SyscallKind: Int32] = [:], after passes: [SyscallKind: Int] = [:], cancelAtCall: Int? = nil) {
        self.failures = failures
        self.passes = passes
        self.cancelAtCall = cancelAtCall
    }

    /// Whether a call of `kind` (one in ``failures``) fails: past its ``passes``.
    func fails(_ kind: SyscallKind) -> Bool {
        guard let passes = passes[kind] else { return true }
        return passed.withLock { counts in
            counts[kind, default: 0] += 1
            return counts[kind]! > passes
        }
    }

    /// What runs at ``cancelAtCall``: the test cancels its extraction's task.
    public func onCancel(_ body: @escaping @Sendable () -> Void) {
        canceller.withLock { $0 = body }
    }

    /// Descriptors opened (`openat`, `fcntl(F_DUPFD)`), in order.
    public var opened: [Int32] { events.withLock { $0.filter(\.open).map(\.descriptor) } }
    /// Descriptors closed, in order.
    public var closed: [Int32] { events.withLock { $0.filter { !$0.open }.map(\.descriptor) } }

    /// Descriptors closed when not open (twice, or never opened in this scope): each a close that could have hit
    /// another thread's file.
    public var doubleCloses: [Int32] { walk().doubleCloses }
    /// Descriptors opened in this scope and still open.
    public var leftOpen: [Int32] { walk().open.sorted() }
    /// The most descriptors opened in this scope that were open at once.
    public var mostOpen: Int { walk().most }

    private func walk() -> (open: Set<Int32>, doubleCloses: [Int32], most: Int) {
        var open = Set<Int32>(), doubleCloses: [Int32] = [], most = 0
        for event in events.withLock({ $0 }) {
            if event.open {
                open.insert(event.descriptor)
                most = max(most, open.count)
            } else if open.remove(event.descriptor) == nil {
                doubleCloses.append(event.descriptor)
            }
        }
        return (open, doubleCloses, most)
    }

    /// Runs `body` with these faults.
    @discardableResult
    public func run<R>(_ body: () throws -> R) rethrows -> R {
        try Self.$current.withValue(self) { try body() }
    }

    /// Runs `body` with these faults.
    @discardableResult
    public func run<R>(_ body: () async throws -> R) async rethrows -> R {
        try await Self.$current.withValue(self) { try await body() }
    }

    static func recordOpen(_ descriptor: Int32) {
        if descriptor >= 0, let faults = current { faults.events.withLock { $0.append((true, descriptor)) } }
    }

    static func recordClose(_ descriptor: Int32) {
        if let faults = current { faults.events.withLock { $0.append((false, descriptor)) } }
    }
}
#endif

/// The counts, for the benchmarks' custom metric.
public enum SyscallCounter {
    /// Whether this build counts (the `SyscallCounting` trait).
    public static var isEnabled: Bool {
        #if DISK_SYSCALL_COUNTING
        true
        #else
        false
        #endif
    }

    /// Calls made so far, all kinds together (0 without the trait).
    public static var total: Int {
        #if DISK_SYSCALL_COUNTING
        (0..<SyscallCounters.shared.count).reduce(0) { $0 + SyscallCounters.shared.value(at: $1) }
        #else
        0
        #endif
    }
}

#if canImport(Darwin)
/// The wrapped calls. Each takes C strings and buffers the caller keeps valid for the call. Unsafe throughout: each
/// passes the caller's pointers on to the call, which reads or writes them only during it. (Linux's, with the same
/// signatures: `SyscallsLinux.swift`.)
enum Sys {
    @inline(__always)
    static func openat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t = 0) -> Int32 {
        if enterSyscall(.openat) { return -1 }
        // Unsafe: `path` to `openat`. Safe: the caller's NUL-terminated string, read only during the call.
        let descriptor = unsafe Darwin.openat(directory, path, flags, mode)
        #if DEBUG
        SyscallFaults.recordOpen(descriptor)
        #endif
        return descriptor
    }

    @inline(__always)
    static func close(_ descriptor: Int32) {
        countSyscall(.close)
        #if DEBUG
        SyscallFaults.recordClose(descriptor)
        #endif
        _ = Darwin.close(descriptor)
    }

    /// `close`, with its error: 0, or the `errno` it set (for a file just written, a failed close can be the only sign
    /// that data didn't reach the disk). The descriptor is released either way.
    @inline(__always)
    static func closeChecked(_ descriptor: Int32) -> Int32 {
        countSyscall(.close)
        #if DEBUG
        SyscallFaults.recordClose(descriptor)
        #endif
        return Darwin.close(descriptor) == 0 ? 0 : errno
    }

    @inline(__always)
    static func pwrite(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int, _ offset: Int) -> Int {
        if enterSyscall(.pwrite) { return -1 }
        // Unsafe: `bytes` to `pwrite`. Safe: the caller's `count` readable bytes, read only during the call.
        return unsafe Darwin.pwrite(descriptor, bytes, count, off_t(offset))
    }

    /// Writes the `count` buffers one after another at `offset`: the bytes written, or -1.
    @inline(__always)
    static func pwritev(_ descriptor: Int32, _ buffers: UnsafePointer<iovec>, _ count: Int, _ offset: Int) -> Int {
        if enterSyscall(.pwritev) { return -1 }
        // Unsafe: `buffers` to `pwritev`. Safe: the caller's `count` buffers, each readable bytes, read only during the call.
        return unsafe Darwin.pwritev(descriptor, buffers, Int32(count), off_t(offset))
    }

    @inline(__always)
    static func pread(_ descriptor: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int, _ offset: Int) -> Int {
        if enterSyscall(.pread) { return -1 }
        // Unsafe: `bytes` to `pread`. Safe: the caller's `count` writable bytes, written only during the call.
        return unsafe Darwin.pread(descriptor, bytes, count, off_t(offset))
    }

    @inline(__always)
    static func read(_ descriptor: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Int {
        if enterSyscall(.read) { return -1 }
        // Unsafe: `bytes` to `read`. Safe: the caller's `count` writable bytes, written only during the call.
        return unsafe Darwin.read(descriptor, bytes, count)
    }

    @inline(__always)
    static func mkdirat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ mode: mode_t) -> Int32 {
        if enterSyscall(.mkdirat) { return -1 }
        // Unsafe: `path` to `mkdirat`. Safe: the caller's NUL-terminated string, read only during the call.
        return unsafe Darwin.mkdirat(directory, path, mode)
    }

    @inline(__always)
    static func setxattr(_ path: UnsafePointer<CChar>, _ name: UnsafePointer<CChar>, _ value: UnsafeRawPointer?, _ count: Int, _ options: Int32) -> Int32 {
        if enterSyscall(.setxattr) { return -1 }
        // Unsafe: `path`, `name`, and `value` to `setxattr`. Safe: the caller's NUL-terminated strings and `count` readable
        // bytes (or `nil` with 0), read only during the call.
        return unsafe Darwin.setxattr(path, name, value, count, 0, options)
    }

    @inline(__always)
    static func fsetxattr(_ descriptor: Int32, _ name: UnsafePointer<CChar>, _ value: UnsafeRawPointer?, _ count: Int, _ position: Int, _ options: Int32 = 0) -> Int32 {
        if enterSyscall(.fsetxattr) { return -1 }
        // The position is 32-bit: one past it fails rather than wrapping onto the fork's start.
        guard let position = UInt32(exactly: position) else {
            errno = EFBIG
            return -1
        }
        // Unsafe: `name` and `value` to `fsetxattr`. Safe: the caller's NUL-terminated name and `count` readable bytes
        // (or `nil` with 0), read only during the call.
        return unsafe Darwin.fsetxattr(descriptor, name, value, count, position, options)
    }

    @inline(__always)
    static func fsetattrlist(_ descriptor: Int32, _ list: UnsafeMutablePointer<attrlist>, _ values: UnsafeMutableRawPointer, _ count: Int) -> Int32 {
        if enterSyscall(.fsetattrlist) { return -1 }
        // Unsafe: `list` and `values` to `fsetattrlist`. Safe: the caller's attribute list and `count` bytes of values,
        // read only during the call.
        return unsafe Darwin.fsetattrlist(descriptor, list, values, count, 0)
    }

    @inline(__always)
    static func setattrlistat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ list: UnsafeMutablePointer<attrlist>, _ values: UnsafeMutableRawPointer, _ count: Int, _ options: UInt32) -> Int32 {
        if enterSyscall(.setattrlistat) { return -1 }
        // Unsafe: `path`, `list`, and `values` to `setattrlistat`. Safe: the caller's NUL-terminated string, attribute
        // list, and `count` bytes of values, read only during the call.
        return unsafe Darwin.setattrlistat(directory, path, list, values, count, options)
    }

    @inline(__always)
    static func fchflags(_ descriptor: Int32, _ flags: UInt32) -> Int32 {
        if enterSyscall(.fchflags) { return -1 }
        return Darwin.fchflags(descriptor, flags)
    }

    @inline(__always)
    static func symlinkat(_ target: UnsafePointer<CChar>, _ directory: Int32, _ name: UnsafePointer<CChar>) -> Int32 {
        if enterSyscall(.symlinkat) { return -1 }
        // Unsafe: `target` and `name` to `symlinkat`. Safe: the caller's NUL-terminated strings, read only during the
        // call.
        return unsafe Darwin.symlinkat(target, directory, name)
    }

    @inline(__always)
    static func linkat(_ fromDirectory: Int32, _ from: UnsafePointer<CChar>, _ toDirectory: Int32, _ to: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
        if enterSyscall(.linkat) { return -1 }
        // Unsafe: `from` and `to` to `linkat`. Safe: the caller's NUL-terminated strings, read only during the call.
        return unsafe Darwin.linkat(fromDirectory, from, toDirectory, to, flags)
    }

    @inline(__always)
    static func unlinkat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
        if enterSyscall(.unlinkat) { return -1 }
        // Unsafe: `path` to `unlinkat`. Safe: the caller's NUL-terminated string, read only during the call.
        return unsafe Darwin.unlinkat(directory, path, flags)
    }

    @inline(__always)
    static func mkfifoat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ mode: mode_t) -> Int32 {
        if enterSyscall(.mkfifoat) { return -1 }
        // Unsafe: `path` to `mkfifoat`. Safe: the caller's NUL-terminated string, read only during the call.
        return unsafe Darwin.mkfifoat(directory, path, mode)
    }

    @inline(__always)
    static func mknodat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ mode: mode_t, _ device: dev_t) -> Int32 {
        if enterSyscall(.mknodat) { return -1 }
        // Unsafe: `path` to `mknodat`. Safe: the caller's NUL-terminated string, read only during the call.
        return unsafe Darwin.mknodat(directory, path, mode, device)
    }

    @inline(__always)
    static func fstatat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ info: inout stat, _ flags: Int32) -> Int32 {
        if enterSyscall(.fstatat) { return -1 }
        // Unsafe: `path` and a pointer to `info` to `fstatat`. Safe: the caller's NUL-terminated string, read during
        // the call, which writes one `stat` into the caller's `inout` one.
        return unsafe Darwin.fstatat(directory, path, &info, flags)
    }

    @inline(__always)
    static func ftruncate(_ descriptor: Int32, _ size: Int) -> Int32 {
        if enterSyscall(.ftruncate) { return -1 }
        return Darwin.ftruncate(descriptor, off_t(size))
    }

    /// Leaves the whole blocks of `hole`, never written, without storage (`F_PUNCHHOLE`): once the bytes behind it are
    /// written, or the file's size is set past it. Nothing where that's not needed: a hole with no whole block, or a
    /// `blockSize` of 0 (``holeBlockSize(_:)``). (APFS keeps one of 16 MiB or more by itself, but for up to 12 KiB beside
    /// each piece: punched whole, for no more than a small one takes.) A hole that can't be punched takes space, and reads
    /// the same.
    static func punchHole(_ descriptor: Int32, _ hole: Range<Int>, blockSize: Int) {
        guard blockSize > 0, hole.count >= blockSize else { return }
        let mask = blockSize - 1
        // (Rounding up can't overflow: a block fits after the start.)
        let start = (hole.lowerBound + mask) & ~mask, end = hole.upperBound & ~mask
        guard start < end, !enterSyscall(.punchHole) else { return }
        var range = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(start), fp_length: off_t(end - start))
        // Unsafe: a pointer to `range` to `fcntl`. Safe: a local, read during the call.
        _ = unsafe Darwin.fcntl(descriptor, F_PUNCHHOLE, &range)
    }

    /// The bytes free on the volume holding `descriptor`: 0 where that can't be asked.
    static func freeByteCount(_ descriptor: Int32) -> Int {
        if enterSyscall(.other) { return 0 }
        var info = statfs()
        // Unsafe: a pointer to `info` to `fstatfs`. Safe: the call writes one `statfs` into the local.
        guard unsafe Darwin.fstatfs(descriptor, &info) == 0 else { return 0 }
        let (bytes, overflowed) = info.f_bavail.multipliedReportingOverflow(by: UInt64(info.f_bsize))
        return overflowed ? .max : Int(clamping: bytes)
    }

    /// The block size holes are punched in on the volume holding `descriptor`, or 0 where punching does nothing: APFS
    /// alone gives storage to the holes files are written with, when it flushes them.
    static func holeBlockSize(_ descriptor: Int32) -> Int {
        if enterSyscall(.other) { return 0 }
        var info = statfs()
        // Unsafe: a pointer to `info` to `fstatfs`. Safe: the call writes one `statfs` into the local.
        guard unsafe Darwin.fstatfs(descriptor, &info) == 0 else { return 0 }
        // Unsafe: the name's bytes, read inside the closure. Safe: the local's own.
        let isAPFS = withUnsafeBytes(of: info.f_fstypename) { unsafe $0.starts(with: "apfs\0".utf8) }
        let size = Int(info.f_bsize)
        return isAPFS && size > 0 && size & (size - 1) == 0 ? size : 0
    }

    /// Whether a write past a file's end on the volume holding `descriptor` leaves what's between to be read as zeros, and doesn't write them (as exFAT and FAT do, and
    /// who knows what a server does).
    static func leavesGaps(_ descriptor: Int32) -> Bool {
        if enterSyscall(.other) { return false }
        var info = statfs()
        // Unsafe: a pointer to `info` to `fstatfs`. Safe: the call writes one `statfs` into the local.
        guard unsafe Darwin.fstatfs(descriptor, &info) == 0 else { return false }
        // Unsafe: the name's bytes, read inside the closure. Safe: the local's own.
        return withUnsafeBytes(of: info.f_fstypename) { unsafe $0.starts(with: "apfs\0".utf8) || $0.starts(with: "hfs\0".utf8) }
    }

    @inline(__always)
    static func fstat(_ descriptor: Int32, _ info: inout stat) -> Int32 {
        if enterSyscall(.fstat) { return -1 }
        // Unsafe: a pointer to `info` to `fstat`. Safe: the call writes one `stat` into the caller's `inout` one.
        return unsafe Darwin.fstat(descriptor, &info)
    }

    @inline(__always)
    static func fgetxattr(_ descriptor: Int32, _ name: UnsafePointer<CChar>, _ value: UnsafeMutableRawPointer?, _ count: Int, _ position: Int, _ options: Int32 = 0) -> Int {
        if enterSyscall(.fgetxattr) { return -1 }
        guard let position = UInt32(exactly: position) else {
            errno = EFBIG
            return -1
        }
        // Unsafe: `name` and `value` to `fgetxattr`. Safe: the caller's NUL-terminated name, and `count` writable bytes
        // (or `nil` with 0, to ask the size), used only during the call.
        return unsafe Darwin.fgetxattr(descriptor, name, value, count, position, options)
    }

    @inline(__always)
    static func fremovexattr(_ descriptor: Int32, _ name: UnsafePointer<CChar>) -> Int32 {
        if enterSyscall(.fremovexattr) { return -1 }
        // Unsafe: `name` to `fremovexattr`. Safe: the caller's NUL-terminated string, read only during the call.
        return unsafe Darwin.fremovexattr(descriptor, name, 0)
    }

    @inline(__always)
    static func aclSet(_ descriptor: Int32, _ acl: acl_t) -> Int32 {
        if enterSyscall(.aclSet) { return -1 }
        // Unsafe: `acl` to `acl_set_fd_np`. Safe: the caller's live ACL (not yet `acl_free`d), read only during the
        // call.
        return unsafe acl_set_fd_np(descriptor, acl, ACL_TYPE_EXTENDED)
    }

    /// The name a directory lists for the item found through `name`: another where the volume takes names in several
    /// spellings for one. `nil` if that can't be read.
    static func listedName(of name: [UInt8], in directory: Int32) -> String? {
        if enterSyscall(.other) { return nil }
        var list = attrlist(bitmapcount: UInt16(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: attrgroup_t(ATTR_CMN_NAME), volattr: 0, dirattr: 0, fileattr: 0, forkattr: 0)
        // The whole's length, the name's place from its own field on, and up to 255 characters of UTF-8 with a NUL.
        return withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 4) { room in
            // Unsafe: the name's C string, `list`, and the room to `getattrlistat`, which fills no more than its size. Safe:
            // `CString.with`'s NUL-terminated copy, a local, and the closure's memory, each valid for the call.
            let result = unsafe CString.with(name.span.bytes) { unsafe getattrlistat(directory, $0, &list, room.baseAddress!, room.count, UInt(FSOPT_NOFOLLOW)) }
            guard result == 0 else { return nil }
            // Unsafe: reads the fields. Safe: the first 12 bytes are there; the name's bytes are checked to be in the room.
            let (whole, offset, count) = unsafe (room.load(as: UInt32.self), room.load(fromByteOffset: 4, as: Int32.self), room.load(fromByteOffset: 8, as: UInt32.self))
            let start = 4 + Int(offset)
            guard whole >= 12, offset >= 8, count > 0, start + Int(count) <= min(Int(whole), room.count) else { return nil }
            return unsafe String(decoding: room[start..<(start + Int(count) - 1)], as: UTF8.self)
        }
    }

    @inline(__always)
    static func renameatx(_ fromDirectory: Int32, _ from: UnsafePointer<CChar>, _ toDirectory: Int32, _ to: UnsafePointer<CChar>, _ flags: UInt32) -> Int32 {
        if enterSyscall(.renameat) { return -1 }
        // Unsafe: `from` and `to` to `renameatx_np`. Safe: the caller's NUL-terminated strings, read only during the
        // call.
        return unsafe renameatx_np(fromDirectory, from, toDirectory, to, flags)
    }

    /// `fcopyfile`: a file's data and extended attributes into another open file (the copy a refused hard link
    /// becomes).
    @inline(__always)
    static func fcopyfile(_ source: Int32, _ target: Int32, _ flags: Int32) -> Int32 {
        if enterSyscall(.fcopyfile) { return -1 }
        return Darwin.fcopyfile(source, target, nil, copyfile_flags_t(flags))
    }

    /// What a volume can hold (`ATTR_VOL_CAPABILITIES`): the formats' bits and the interfaces' bits; and how it gives space to files.
    struct VolumeCapabilities {
        var format: UInt32
        var interfaces: UInt32
        var blocks: VolumeBlocks
    }

    /// The destination volume's capabilities (one `fgetattrlist`), or `nil` if the call fails.
    static func volumeCapabilities(_ descriptor: Int32) -> VolumeCapabilities? {
        if enterSyscall(.other) { return nil }
        return readVolumeCapabilities(descriptor)
    }

    /// ``volumeCapabilities(_:)``'s call, uncounted and never failed on purpose: for ``VolumeTraits``, which tests use.
    static func readVolumeCapabilities(_ descriptor: Int32) -> VolumeCapabilities? {
        // Unsafe: the list and the reply, to `fgetattrlist`. Safe: `askVolumeCapabilities`'s locals, valid for the
        // call, which writes at most `size` bytes.
        unsafe askVolumeCapabilities { unsafe Darwin.fgetattrlist(descriptor, $0, $1, $2, 0) }
    }

    /// `readVolumeCapabilities(_:)` for the volume holding `path` (followed if a symbolic link), with `getattrlist`:
    /// no descriptor, so no read permission needed.
    static func readVolumeCapabilities(atPath path: UnsafePointer<CChar>) -> VolumeCapabilities? {
        // Unsafe: the caller's C string, the list, and the reply, to `getattrlist`. Safe: valid for the call, which
        // writes at most `size` bytes.
        unsafe askVolumeCapabilities { unsafe Darwin.getattrlist(path, $0, $1, $2, 0) }
    }

    /// Asks `call` (an `attrlist` call given the list, the reply's buffer, and its size) for the volume's capabilities.
    private static func askVolumeCapabilities(
        _ call: (UnsafeMutableRawPointer, UnsafeMutableRawPointer, Int) -> Int32
    ) -> VolumeCapabilities? {
        struct Reply {
            // In the attributes' bits' order, as the call packs them.
            var length: UInt32 = 0
            var signature: UInt32 = 0
            var smallestAllocation: Int64 = 0
            var capabilities = vol_capabilities_attr_t()
        }
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_SIGNATURE) | attrgroup_t(ATTR_VOL_MINALLOCATION) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        var reply = Reply()
        // Unsafe: pointers to the two locals, valid inside the closures, where `call` is made; the size passed is the
        // reply's, and the call writes at most that (the length and the attributes asked for).
        let result = withUnsafeMutableBytes(of: &list) { list in
            withUnsafeMutableBytes(of: &reply) { unsafe call(list.baseAddress!, $0.baseAddress!, $0.count) }
        }
        guard result == 0 else { return nil }
        let format = reply.capabilities.capabilities.0 & reply.capabilities.valid.0
        let interfaces = reply.capabilities.capabilities.1 & reply.capabilities.valid.1
        // HFS+ (and its case-sensitive form) keeps attributes in a tree of their own.
        let isHFS = reply.signature == 0x482B || reply.signature == 0x4858
        return VolumeCapabilities(
            format: format, interfaces: interfaces, blocks: VolumeBlocks(blockSize: Int(clamping: reply.smallestAllocation), attributesTakeBlocks: !isHFS)
        )
    }

    /// `fcntl(F_DUPFD_CLOEXEC)`: a second descriptor for the same open file.
    @inline(__always)
    static func duplicate(_ descriptor: Int32) -> Int32 {
        if enterSyscall(.other) { return -1 }
        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        #if DEBUG
        SyscallFaults.recordOpen(duplicate)
        #endif
        return duplicate
    }

    /// `closedir`, which closes the descriptor `fdopendir` took (`descriptor`, recorded as closed in debug builds).
    @inline(__always)
    static func closedir(_ stream: DirectoryStream, descriptor: Int32) {
        countSyscall(.close)
        #if DEBUG
        SyscallFaults.recordClose(descriptor)
        #endif
        // Unsafe: `closedir` on the caller's stream. Safe: the caller's open stream, closed once here and not used after.
        _ = unsafe Darwin.closedir(stream)
    }

    @inline(__always)
    static func countOther() {
        countSyscall(.other)
    }

    /// `fchmodat`: the mode of `path` in `directory` (with `AT_SYMLINK_NOFOLLOW_ANY` and `AT_RESOLVE_BENEATH` as the
    /// flags ask; not counted, as before it was wrapped).
    @inline(__always)
    static func fchmodat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ mode: mode_t, _ flags: Int32) -> Int32 {
        // Unsafe: `path` to `fchmodat`. Safe: the caller's NUL-terminated string, read only during the call.
        unsafe Darwin.fchmodat(directory, path, mode, flags)
    }

    /// `readlinkat`: the target of the link at `path` in `directory`, at most `count` bytes into `buffer` (not counted).
    @inline(__always)
    static func readlinkat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ buffer: UnsafeMutablePointer<CChar>, _ count: Int) -> Int {
        // Unsafe: `path` and `buffer` to `readlinkat`. Safe: the caller's NUL-terminated string and `count` writable
        // bytes, used only during the call.
        unsafe Darwin.readlinkat(directory, path, buffer, count)
    }
}

/// A directory stream, as `opendir`/`fdopendir` return it (Linux's: `SyscallsLinux.swift`).
typealias DirectoryStream = UnsafeMutablePointer<DIR>
#endif
