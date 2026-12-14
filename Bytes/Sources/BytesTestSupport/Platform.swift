#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

// What tests and benchmarks ask of the platform they run on, with one answer per platform here, so callers write no
// `#if`: whether Apple's frameworks are there to compare with, the process's memory, and the machine's cores.

/// Whether this is an Apple platform, with Apple's frameworks (Compression, CryptoKit, CommonCrypto, Security,
/// AppleArchive) and tools (`aa`, `ditto`, `hdiutil`) to compare against. Tests gate on BytesTesting's
/// `.appleReference(…)` trait; benchmarks register those rows only where it's `true`.
#if canImport(Darwin)
public let hasAppleFrameworks = true
#else
public let hasAppleFrameworks = false
#endif

/// The process's memory, for tests that check what a structure holds or gives back.
///
/// The two platforms count different things, so a bound in a test is the platform's own measure and says which it
/// means: Darwin's physical footprint (what Activity Monitor shows: dirty and compressed pages, file-backed pages
/// excluded) and Linux's anonymous resident pages (`RssAnon`: swapped-out pages excluded).
public enum ProcessMemory {
    /// The process's memory in use now, in bytes: `ri_phys_footprint` from `proc_pid_rusage` (Darwin), `RssAnon` from
    /// `/proc/self/status` (Linux). Traps if it can't be read.
    public static var physicalFootprint: Int {
        #if canImport(Darwin)
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            // Unsafe: `proc_pid_rusage` writes a `rusage_info_v4` into `info`, which is one.
            unsafe pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { unsafe proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        precondition(result == 0, "proc_pid_rusage")
        return Int(info.ri_phys_footprint)
        #else
        guard let kilobytes = statusField("RssAnon:") else { preconditionFailure("/proc/self/status has no RssAnon") }
        return kilobytes * 1024
        #endif
    }

    /// The pages held now (resident or swapped out) by anonymous mappings of at least `minimumSize` bytes that aren't
    /// malloc's: where codecs map large windows themselves, apart from the heap's small blocks and files' mappings.
    ///
    /// Darwin counts regions with no tag (malloc's are tagged) and no pager (files have one). Linux counts mappings
    /// with no path in `/proc/self/smaps`, malloc's large blocks among them (glibc maps blocks of 128 KiB or more
    /// itself), so on Linux a large heap block counts too.
    ///
    /// - Parameter minimumSize: The smallest mapping that counts.
    /// - Returns: The bytes.
    public static func residentBytes(inAnonymousMappingsOfAtLeast minimumSize: Int) -> Int {
        #if canImport(Darwin)
        var address: mach_vm_address_t = 0
        var total = 0
        while true {
            var size: mach_vm_size_t = 0
            var depth: natural_t = 0
            var info = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size)
            // Unsafe: the region query writes `info` through a rebound pointer. Safe: `count` is `info`'s size in the
            // words the call takes, and `info` outlives the call.
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                unsafe pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    unsafe mach_vm_region_recurse(mach_task_self_, &address, &size, &depth, $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { break }
            if info.is_submap == 0, info.user_tag == 0, info.external_pager == 0, size >= UInt64(minimumSize) {
                total += Int(info.pages_resident + info.pages_swapped_out) * Int(getpagesize())
            }
            address += size
        }
        return total
        #else
        guard let maps = try? String(contentsOfFile: "/proc/self/smaps", encoding: .utf8) else { return 0 }
        var total = 0
        var counting = false
        for line in maps.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let first = fields.first else { continue }
            if first.contains("-"), !first.hasSuffix(":") {
                // A mapping's header: `start-end perms offset dev inode [path]`.
                let bounds = first.split(separator: "-").compactMap { UInt64($0, radix: 16) }
                let size = bounds.count == 2 ? bounds[1] &- bounds[0] : 0
                counting = fields.count == 5 && size >= UInt64(minimumSize)
            } else if counting, first == "Rss:" || first == "Swap:", fields.count >= 2, let kilobytes = Int(fields[1]) {
                total += kilobytes * 1024
            }
        }
        return total
        #endif
    }

    #if !canImport(Darwin)
    /// A `/proc/self/status` field's number (`RssAnon:\t    1234 kB` gives 1234: the kernel puts a tab after the colon
    /// and pads the number to 8 columns).
    private static func statusField(_ name: String) -> Int? {
        statusValue(name).flatMap { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).first }.flatMap { Int($0) }
    }
    #endif
}

#if !canImport(Darwin)
/// A `/proc/self/status` field's text after its name.
private func statusValue(_ name: String) -> Substring? {
    guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else { return nil }
    return status.split(separator: "\n").first { $0.hasPrefix(name) }?.dropFirst(name.count)
}
#endif

/// The machine's cores, for benchmarks' worker counts and labels.
public enum Machine {
    /// Every core, efficiency cores included: `hw.physicalcpu` (Darwin: physical cores); on Linux the logical CPUs
    /// this process may run on (`Cpus_allowed` in `/proc/self/status`: its affinity and cpuset, as Disk's worker
    /// counts see them), else the online processors.
    public static var cores: Int {
        #if canImport(Darwin)
        sysctlCount("hw.physicalcpu") ?? onlineProcessors
        #else
        allowedProcessors ?? onlineProcessors
        #endif
    }

    /// The performance cores: `hw.perflevel0.physicalcpu` on Apple silicon (its performance cluster), else every core
    /// (``cores``: Linux reports no core types this way).
    public static var performanceCores: Int {
        #if canImport(Darwin)
        sysctlCount("hw.perflevel0.physicalcpu") ?? cores
        #else
        cores
        #endif
    }

    private static var onlineProcessors: Int { max(1, Int(sysconf(Int32(_SC_NPROCESSORS_ONLN)))) }

    #if !canImport(Darwin)
    /// The bits set in `Cpus_allowed:` (hex words separated by commas, `ff,ffffffff`); `nil` if it can't be read.
    private static var allowedProcessors: Int? {
        guard let mask = statusValue("Cpus_allowed:") else { return nil }
        var count = 0
        for character in mask where !character.isWhitespace && character != "," {
            guard let digit = character.hexDigitValue else { return nil }
            count += digit.nonzeroBitCount
        }
        return count > 0 ? count : nil
    }
    #endif

    #if canImport(Darwin)
    private static func sysctlCount(_ name: String) -> Int? {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        // Unsafe: `sysctlbyname` writes an `Int32` into `count`, `size` bytes, which it is.
        guard unsafe sysctlbyname(name, &count, &size, nil, 0) == 0, count > 0 else { return nil }
        return Int(count)
    }
    #endif
}
