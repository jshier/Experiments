#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import CDiskLinux
#endif

/// The process's heap in use, for tests that measure what a structure holds (the difference across making it, the
/// fewest of a few tries: other threads' allocations only add).
public enum HeapUsage {
    /// The bytes malloc has handed out and not had back: every zone's `size_in_use` (Darwin), glibc's arenas and
    /// separately mapped blocks (Linux).
    public static var bytesInUse: Int {
        #if canImport(Darwin)
        var statistics = malloc_statistics_t()
        // Unsafe: fills a local struct. Safe: `statistics` is valid for the call, which only writes it.
        unsafe malloc_zone_statistics(nil, &statistics)
        return statistics.size_in_use
        #else
        return disk_heap_bytes_in_use()
        #endif
    }
}
