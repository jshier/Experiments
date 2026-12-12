#if canImport(Darwin)
internal import Darwin
#endif

/// Memory allocated once and freed when the last copy goes: scratch for a worker, read buffers, a pool's storage. For
/// buffers that outlive a call and are shared by reference (what a span can't be), each used by one task at a time or
/// in disjoint ranges. Copies share the memory (a copy is a retain).
///
/// One allocation: the bytes are the tail of the object that owns them (a `ManagedBuffer`), so a storage costs one
/// malloc, not two. A page-aligned storage (above ``residentFloor``) allocates a page more, to align within it, and
/// that first page, holding only the object's header (its reference count), stays resident: 16 KiB per large buffer.
/// A small storage's reference count shares a cache line with its first 112 bytes, written by every copy made or
/// dropped (a copy per lookup, not per byte).
///
/// Large buffers used at varying sizes can keep only a floor resident between uses: ``giveBack(_:)`` after a use,
/// ``reuse(_:)`` before the next (32 read buffers of 16 MiB used mostly for small blocks: 170–230 MB less footprint,
/// no system time; NativeAEA/RESULTS.md, 2026-11-19).
///
/// ```swift
/// let scratch = RawStorage(byteCount: 16 << 20)
/// scratch.reuse(count)
/// // Unsafe: `count` bytes of the storage, which `scratch` keeps alive.
/// let read = unsafe pread(descriptor, scratch.base, count, offset)
/// scratch.giveBack(count)
/// ```
///
/// Unsafe to use, by design: ``base`` is a pointer, valid while a copy of the storage lives, and nothing here
/// synchronizes its users (hence `@unchecked Sendable`: the storage is immutable; who writes which bytes is its owner's
/// rule).
@frozen @safe
public struct RawStorage: @unchecked Sendable {
    /// The object whose tail is the memory. Not `Sendable` (a `ManagedBuffer`), and never used but to keep the memory
    /// alive: its header is empty, and nothing reads its elements as elements. Its elements' 16-byte alignment makes
    /// the tail start 16-byte aligned.
    @export(implementation) let owner: ManagedBuffer<Void, SIMD16<UInt8>>
    /// The start of the memory: valid while a copy of the storage lives.
    public let base: UnsafeMutableRawPointer
    /// Its size in bytes (at least 1).
    public let byteCount: Int

    /// The page size large buffers are aligned to: Apple silicon's 16 KiB (a multiple of 4 KiB pages elsewhere).
    public static var pageSize: Int { 16_384 }

    /// The alignment for small buffers (paths, tables, headers): malloc's own 16 bytes, so they come from its small
    /// blocks with no padding and no page of their own.
    public static var small: Int { 16 }

    /// What ``giveBack(_:)`` leaves resident: pages past it are given back. Measured on Xcode's archives: 2 MiB took
    /// extraction's peak footprint from 1,398 to 1,228 MB (xip) and 1,597 to 1,363 MB (`.aea`) with system time
    /// unchanged; 0 and 1 MiB saved 15–35 MB more and cost 0.1 s of system time; 4 and 8 MiB saved less.
    public static var residentFloor: Int { 2 << 20 }

    /// Allocates `byteCount` bytes (at least 1), uninitialized, in one allocation with the object that owns them.
    ///
    /// - Parameters:
    ///   - byteCount: The bytes to allocate; 0 allocates 1.
    ///   - alignment: A power of two. By default ``pageSize`` above ``residentFloor`` (the buffers whose pages
    ///     ``giveBack(_:)`` can return: one page more is allocated, to align within it) and ``small`` up to it (no
    ///     padding). Any alignment above ``small`` costs up to `alignment - 16` bytes more.
    @inlinable
    public init(byteCount: Int, alignment: Int? = nil) {
        let byteCount = max(byteCount, 1)
        let alignment = alignment ?? (byteCount > Self.residentFloor ? Self.pageSize : Self.small)
        precondition(alignment > 0 && alignment & (alignment &- 1) == 0, "A storage's alignment is a power of two")
        // The tail starts 16-byte aligned: a larger alignment rounds up within padding allocated for it.
        let padding = alignment > Self.small ? alignment &- Self.small : 0
        let owner = ManagedBuffer<Void, SIMD16<UInt8>>.create(minimumCapacity: (byteCount + padding + 15) / 16) { _ in }
        // Unsafe: the tail's address, kept past the closure. Safe: the tail lives as long as `owner`, which every copy
        // of this storage holds; its elements are never initialized or read as elements (raw bytes only).
        let tail = unsafe owner.withUnsafeMutablePointerToElements { UnsafeMutableRawPointer($0) }
        // The bytes to the next multiple of `alignment`: 0 through `padding` (the tail is 16-byte aligned).
        let skip = (0 &- Int(bitPattern: tail)) & (alignment &- 1)
        self.owner = owner
        // Unsafe: pointer arithmetic. Safe: `skip` is at most `padding`, so `byteCount` bytes from there are within the
        // tail.
        unsafe base = tail + skip
        self.byteCount = byteCount
    }

    /// A pointer `offset` bytes in.
    ///
    /// - Precondition: `offset` is within the storage: 0 through ``byteCount`` (the end).
    @inlinable @inline(__always)
    public func pointer(_ offset: Int) -> UnsafeMutableRawPointer {
        precondition(UInt(bitPattern: offset) <= UInt(bitPattern: byteCount), "An offset outside a storage")
        // Unsafe: pointer arithmetic. Safe: within the allocation (checked above); no access here.
        return unsafe base + offset
    }

    /// The bytes in `range`, to read. Nothing synchronizes them: their owner's rule says no one writes them while the
    /// span lives.
    ///
    /// The span borrows the storage it's read through: from a stored property, copy the storage to a local first
    /// (`let storage = self.storage`), or the span can't outlive the property's access.
    ///
    /// - Precondition: `range` is within the storage.
    @inlinable @inline(__always) @_lifetime(borrow self)
    public func bytes(_ range: Range<Int>) -> RawSpan {
        checkRange(range)
        // Unsafe (the next two): a span over the allocation, its lifetime set by hand to a borrow of this storage.
        // Safe: within it (checked above), in memory freed only when the owner object's last reference (held by this
        // storage and its copies) goes, which the borrow outlasts.
        let span = unsafe RawSpan(_unsafeStart: base + range.lowerBound, byteCount: range.count)
        return unsafe _overrideLifetime(span, borrowing: self)
    }

    /// Calls `body` with the bytes in `range` to read and write in place.
    ///
    /// Unsafe: the storage is shared by reference, so nothing stops another span over these bytes (from ``bytes(_:)``,
    /// or another task's call) while `body` writes them. The caller's rule makes the bytes its own for the call.
    ///
    /// - Precondition: `range` is within the storage.
    @unsafe @export(implementation) @inline(__always)
    public func withMutableBytes<R: ~Copyable, E: Error>(
        _ range: Range<Int>, _ body: (inout MutableRawSpan) throws(E) -> R
    ) throws(E) -> R {
        checkRange(range)
        // Unsafe: a mutable span over the allocation. Safe: within it (checked above); exclusive by the caller's rule;
        // it ends with `body`.
        var span = unsafe MutableRawSpan(_unsafeStart: base + range.lowerBound, byteCount: range.count)
        return try body(&span)
    }

    /// Calls `body` with an empty output span over the bytes in `range`: what it appends overwrites them (it reads
    /// the span's `byteCount` for how many).
    ///
    /// Unsafe as ``withMutableBytes(_:_:)``: the caller's rule makes the bytes its own for the call.
    ///
    /// - Precondition: `range` is within the storage, and `body` leaves the output span it was given in place.
    @unsafe @export(implementation) @inline(__always)
    public func withOutputRawSpan<R: ~Copyable, E: Error>(
        overwriting range: Range<Int>, _ body: (inout OutputRawSpan) throws(E) -> R
    ) throws(E) -> R {
        checkRange(range)
        // Unsafe: an output span over the allocation. Safe: within it (checked above); exclusive by the caller's rule;
        // `finalize` checks `body` left it in place.
        let region = unsafe UnsafeMutableRawBufferPointer(start: base + range.lowerBound, count: range.count)
        var output = unsafe OutputRawSpan(buffer: region, initializedCount: 0)
        do throws(E) {
            let result = try body(&output)
            _ = unsafe output.finalize(for: region)
            return result
        } catch {
            _ = unsafe output.finalize(for: region)
            throw error
        }
    }

    @inlinable @inline(__always)
    func checkRange(_ range: Range<Int>) {
        precondition(range.lowerBound >= 0 && range.upperBound <= byteCount, "A range outside a storage")
    }

    /// Before writing `count` bytes from the start: takes back the pages past ``residentFloor`` that
    /// ``giveBack(_:)`` gave away (their contents are undefined: the kernel may have taken them). Nothing to do, and
    /// no call, for `count` up to the floor.
    ///
    /// - Precondition: The storage is page-aligned (the default).
    @inlinable @inline(__always)
    public func reuse(_ count: Int) {
        guard count > Self.residentFloor else { return }
        advise(count, reuse: true)
    }

    /// After using `count` bytes from the start: gives back the pages past ``residentFloor`` (the process's footprint
    /// drops at once; the kernel takes them only when it needs memory). Call ``reuse(_:)`` before writing them again.
    ///
    /// - Precondition: The storage is page-aligned (the default).
    @inlinable @inline(__always)
    public func giveBack(_ count: Int) {
        guard count > Self.residentFloor else { return }
        advise(count, reuse: false)
    }

    @usableFromInline
    func advise(_ count: Int, reuse: Bool) {
        #if canImport(Darwin)
        let page = Self.pageSize
        let end = min(byteCount, (count + page - 1) & ~(page - 1))
        guard end > Self.residentFloor else { return }
        // Unsafe: `madvise` on a raw range. Safe: within the allocation, from a page boundary (the base is
        // page-aligned and the floor a multiple of the page size); the advice changes no contents a user relies on
        // (pages past the floor are scratch between `giveBack` and `reuse`).
        _ = unsafe madvise(base + Self.residentFloor, end - Self.residentFloor, reuse ? MADV_FREE_REUSE : MADV_FREE_REUSABLE)
        #endif
    }
}
