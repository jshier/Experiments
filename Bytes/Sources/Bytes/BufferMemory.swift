#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

#if canImport(Glibc) || canImport(Musl)
/// The C library's, declared here because its header shows it only with `_GNU_SOURCE`, which its module lacks. (C's has a fifth argument, only for a flag
/// that isn't given here.)
@_extern(c, "mremap")
private func remap(_ address: UnsafeMutableRawPointer, _ size: Int, _ newSize: Int, _ flags: Int32) -> UnsafeMutableRawPointer?
#endif

public extension ByteBuffer {
    /// The memory it really takes, in bytes: its ``capacity``, or, of a large buffer, whose pages come from the system one by one, those that were ever used
    /// (``usedCapacity``). For budgets.
    @inlinable
    var heldByteCount: Int { capacity > BufferMemory.largestBlock ? BufferMemory.pages(of: usedCapacity) : capacity }
}

/// Where a ``ByteBuffer``'s memory comes from and goes back to: malloc, or for a large one the system itself (where there's no `mmap`, malloc for all).
///
/// macOS' malloc keeps freed blocks for later ones, whatever their size: 256 blocks of 1 MB freed left the whole 256 MB in the process's footprint,
/// also after 6 seconds and `malloc_zone_pressure_relief` (2026-12-27). glibc maps the first large blocks itself, but once one is freed it takes those of its
/// size from the heap, where what's freed stays below anything still used: 175 MB of the same 256.
@usableFromInline
enum BufferMemory {
    /// The most bytes that are malloc's. Buffers of 256 KB are what sockets are read into: many, reused, and not worth system calls.
    @inlinable static var largestBlock: Int { 256 << 10 }

    /// Memory of `byteCount` bytes, more than 0, its contents undefined, aligned to 64 bytes.
    ///
    /// Unsafe: the caller gives it back, whole (its `count` says how), to ``deallocate(_:)``.
    @unsafe @inlinable
    static func allocate(_ byteCount: Int) -> UnsafeMutableRawBufferPointer {
        byteCount > largestBlock ? unsafe map(byteCount) : .allocate(byteCount: byteCount, alignment: 64)
    }

    /// How much of a large buffer's memory the system has given it, in bytes, when so much from its start was ever used: whole pages.
    @usableFromInline @inline(never)
    static func pages(of byteCount: Int) -> Int {
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        let page = Int(getpagesize())
        return (byteCount &+ page &- 1) & ~(page &- 1)
        #else
        return byteCount
        #endif
    }

    /// Gives back what ``allocate(_:)`` returned, or a buffer pointer to nothing.
    @unsafe @inlinable
    static func deallocate(_ memory: UnsafeMutableRawBufferPointer) {
        // The same test as `allocate`'s, on the same number.
        if memory.count > largestBlock { unsafe unmap(memory) } else { unsafe memory.deallocate() }
    }

    /// Out of line: a system call's cost hides the call's, and clients needn't see Darwin.
    @unsafe @usableFromInline @inline(never)
    static func map(_ byteCount: Int) -> UnsafeMutableRawBufferPointer {
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        // Unsafe: memory by its address. Safe: new pages of this call's own, whose size the kernel rounds up from `byteCount`; the caller sees only
        // what it asked for.
        guard let base = unsafe mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), unsafe !isFailure(base) else {
            fatalError("No memory for a buffer of \(byteCount) bytes")
        }
        return unsafe UnsafeMutableRawBufferPointer(start: base, count: byteCount)
        #else
        return .allocate(byteCount: byteCount, alignment: 64)
        #endif
    }

    /// Whether `mmap` or `mremap` said no: C's `MAP_FAILED`, a macro that musl's module doesn't have.
    private static func isFailure(_ mapped: UnsafeMutableRawPointer) -> Bool { UInt(bitPattern: mapped) == .max }

    /// Makes a large buffer longer: nothing is copied, and none of the pages it has are taken anew. On Darwin only where it is, if the addresses after it are
    /// free; Linux moves the pages to other addresses if they aren't.
    /// (On an M1 Max, growing from 64 KB to 1 MB takes a third fewer cycles so, 547 M for 2,000 against 836 M; to 8 MB too, where it works three times of four.)
    ///
    /// - Parameters:
    ///   - memory: More than ``largestBlock``, from ``allocate(_:)`` or this.
    ///   - byteCount: More than it has.
    /// - Returns: The same bytes and what was added, in place of `memory`, whose addresses are no longer its own; or `nil`, and `memory` is as it was.
    @unsafe @usableFromInline @inline(never)
    static func extend(_ memory: UnsafeMutableRawBufferPointer, to byteCount: Int) -> UnsafeMutableRawBufferPointer? {
        #if canImport(Darwin)
        let page = Int(getpagesize()), held = (memory.count &+ page &- 1) & ~(page &- 1)
        guard let base = memory.baseAddress else { return nil }
        if byteCount > held {
            // Unsafe: new pages by their address, just after the others if the kernel has room there (without `MAP_FIXED` it never takes used ones).
            // Safe: somewhere else, they're given back at once.
            let end = unsafe base + held, added = byteCount &- held
            guard let more = unsafe mmap(end, added, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), unsafe !isFailure(more) else { return nil }
            guard unsafe more == end else {
                unsafe munmap(more, added)
                return nil
            }
        }
        return unsafe UnsafeMutableRawBufferPointer(start: base, count: byteCount)
        #elseif canImport(Glibc) || canImport(Musl)
        let mayMove: Int32 = 1 // MREMAP_MAYMOVE
        // Unsafe: a mapping by its address and size, which may end up elsewhere. Safe: `map` or this made it with this size, and the caller has only what's
        // returned from here on.
        guard let base = memory.baseAddress, let longer = unsafe remap(base, memory.count, byteCount, mayMove), unsafe !isFailure(longer) else { return nil }
        return unsafe UnsafeMutableRawBufferPointer(start: longer, count: byteCount)
        #else
        return nil
        #endif
    }

    @unsafe @usableFromInline @inline(never)
    static func unmap(_ memory: UnsafeMutableRawBufferPointer) {
        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        // Unsafe: ends a mapping. Safe: `map` made it with this size, which the kernel rounds up the same way, and its owner is done with it.
        let result = unsafe munmap(memory.baseAddress, memory.count)
        precondition(result == 0, "Memory that wasn't mapped")
        #else
        unsafe memory.deallocate()
        #endif
    }
}
