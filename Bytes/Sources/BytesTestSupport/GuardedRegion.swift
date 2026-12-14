#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

/// Three pages, the outer two inaccessible: a buffer placed flush against either guard page faults on any read or
/// write outside its bytes. That catches over-reads too, which a guard band of bytes in an array, compared after
/// the call, can't (review 2026-12-05).
@safe
public final class GuardedRegion {
    /// The page size: the most a buffer can take. (Apple silicon's 16 KiB; Linux arm64's 4 KiB or 64 KiB.)
    public let page = sysconf(Int32(_SC_PAGESIZE))
    let base: UnsafeMutableRawPointer

    /// Maps the three pages.
    public init() {
        // Unsafe: mapping three pages, and the mapping's address. Safe: an anonymous mapping, non-nil when not
        // MAP_FAILED, owned by the region.
        let mapped = unsafe mmap(nil, 3 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        precondition(unsafe mapped != MAP_FAILED, "mmap failed")
        unsafe base = mapped!
        // Unsafe: protecting the outer pages. Safe: both are within the mapping.
        precondition(
            unsafe mprotect(base, page, PROT_NONE) == 0 && mprotect(base + 2 * page, page, PROT_NONE) == 0,
            "mprotect failed"
        )
    }

    deinit {
        // Unsafe: unmapping. Safe: the mapping made in `init`, used by nothing after the region.
        unsafe munmap(base, 3 * page)
    }

    /// `count` (at most a page) bytes of the middle page, ending at its end or starting at its start.
    ///
    /// - Parameters:
    ///   - count: The buffer's size, 0 through ``page``.
    ///   - atEnd: Whether the buffer ends at the middle page's end (else it starts at its start).
    /// - Returns: The buffer, valid for as long as the region.
    public func buffer(_ count: Int, atEnd: Bool) -> UnsafeMutableRawBufferPointer {
        precondition(count >= 0 && count <= page, "A buffer of 0 through a page")
        // Unsafe: a buffer within the middle page. Safe: `count` is at most a page.
        return unsafe UnsafeMutableRawBufferPointer(start: atEnd ? base + 2 * page - count : base + page, count: count)
    }
}
