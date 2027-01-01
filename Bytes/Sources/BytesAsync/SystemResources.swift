#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

#if !canImport(Darwin)
/// The C library's, declared here because glibc's header shows it only with `_GNU_SOURCE`, which its module lacks.
@_extern(c, "sched_getaffinity")
private func schedulerAffinity(_ process: Int32, _ size: Int, _ set: UnsafeMutablePointer<UInt64>) -> Int32
#endif

/// What a machine has to decode and write with: its cores by kind, its memory, and, when known, how fast the volume
/// written to takes data. An app or a tool passes one down (``current``, or one it describes), and each format asks it
/// for the workers and memory it can use.
///
/// It says what the machine *is*, never how busy it is: two calls on one machine get the same answer.
/// The measurements behind its rules: `NativeArchives/RESULTS.md`, "The sweeps behind the rules".
public struct SystemResources: Sendable, Hashable {
    /// Cores of one kind (`hw.perflevelN`).
    public struct CoreLevel: Sendable, Hashable {
        /// What the cores are for.
        public enum Kind: Sendable, Hashable {
            /// The fastest cores ("Super" on an M5, "Performance" on an M1–M4), or cores further down that aren't
            /// efficiency cores (an M5 Pro's or Max's 10–12 "Performance" cores).
            case performance
            case efficiency
        }

        public var kind: Kind
        /// How many there are, at least 1.
        public let count: Int
        /// Cores sharing an L2 cache, or `nil` where the system doesn't say. ``current`` asks for the fastest level's only.
        public var clusterCores: Int?
        /// One core's speed as a fraction of the fastest level's, over 0 and at most 1.
        public let speed: Double

        /// - Parameter speed: `nil` takes the kind's: 1 for performance cores, 0.4 for efficiency ones.
        public init(_ kind: Kind, count: Int, clusterCores: Int? = nil, speed: Double? = nil) {
            precondition(count > 0, "a level of no cores")
            let speed = speed ?? (kind == .efficiency ? Self.efficiencySpeed : 1)
            precondition(speed > 0 && speed <= 1, "a speed is a fraction of the fastest level's")
            self.kind = kind
            self.count = count
            self.clusterCores = clusterCores
            self.speed = speed
        }

        /// An efficiency core's speed: on an M3 Ultra its 8 add what 3.1 (LZMA) to 3.5 (RAR5) performance cores do; on an M1 Max its 2 what 1 does (LZMA2).
        static let efficiencySpeed = 0.4
        /// A performance core's below the fastest level (an M5 Pro's or Max's). Assumed, not measured.
        static let secondPerformanceSpeed = 0.7
    }

    /// The volume written to.
    public struct Storage: Sendable, Hashable {
        /// Bytes a second it takes in large writes, however many are made at once.
        public var writeRate: Double

        public init(writeRate: Double) {
            precondition(writeRate > 0, "a volume that takes no writes")
            self.writeRate = writeRate
        }
    }

    /// The cores, the fastest level first; never empty.
    public let coreLevels: [CoreLevel]
    /// Physical memory, in bytes.
    public var memory: Int
    /// The volume written to, or `nil` when its speed isn't known (taken to keep up with a core).
    public var storage: Storage?

    public init(coreLevels: [CoreLevel], memory: Int, storage: Storage? = nil) {
        precondition(!coreLevels.isEmpty, "a system without cores")
        precondition(memory > 0, "a system without memory")
        self.coreLevels = coreLevels
        self.memory = memory
        self.storage = storage
    }

    /// Every core.
    public var cores: Int {
        coreLevels.reduce(0) { $0 + $1.count }
    }

    /// The cores that aren't efficiency cores (every core, where they all are).
    public var performanceCores: Int {
        let count = coreLevels.reduce(0) { $0 + ($1.kind == .performance ? $1.count : 0) }
        return count > 0 ? count : cores
    }

    /// The fastest cores sharing an L2 cache, or `nil` where the system doesn't say.
    public var clusterCores: Int? { coreLevels[0].clusterCores }

    /// The fewest cores, fastest first, that together do the work of `count` of the fastest: at least 1, and every core
    /// where they don't add up to it.
    public func cores(matching count: Double) -> Int {
        var left = count, taken = 0
        for level in coreLevels {
            let needed = (left / level.speed).rounded(.up)
            // Not `<=`: a NaN or an infinity takes every core.
            guard needed <= Double(level.count) else {
                left -= Double(level.count) * level.speed
                taken += level.count
                continue
            }
            return max(1, taken + Int(max(0, needed)))
        }
        return taken
    }

    /// This machine, read once: without ``storage``, which depends on where a client writes.
    public static let current = SystemResources(coreLevels: currentLevels(), memory: currentMemory())
}

// MARK: - Reading this machine

extension SystemResources {
    #if canImport(Darwin)
    private static func currentLevels() -> [CoreLevel] {
        // Every process that decodes reads this once: no strings made, one allocation (the array), and only the names
        // that decide something (the first level is the fastest cores, whatever they're called).
        var levels: [CoreLevel] = []
        levels.reserveCapacity(levelNames.count)
        for index in 0..<min(max(0, integer("hw.nperflevels") ?? 0), levelNames.count) {
            let names = levelNames[index]
            // A virtual machine may name a level and give it no cores.
            guard let count = integer(names.cores), count > 0 else { continue }
            // Two calls into the kernel for each name: only the first level's cluster is ever used.
            let isFirst = levels.isEmpty
            let kind: CoreLevel.Kind = !isFirst && isEfficiency(names.name) ? .efficiency : .performance
            levels.append(level(kind, count: count, clusterCores: isFirst ? integer(names.clusterCores) : nil, isFirst: isFirst))
        }
        if levels.isEmpty { levels.append(CoreLevel(.performance, count: max(1, integer("hw.physicalcpu") ?? 1))) }
        return levels
    }

    /// The levels' names in `sysctl`: Macs have two (2026), and room for two more.
    private static var levelNames: InlineArray<4, (cores: StaticString, clusterCores: StaticString, name: StaticString)> {
        [
            ("hw.perflevel0.physicalcpu", "hw.perflevel0.cpusperl2", "hw.perflevel0.name"),
            ("hw.perflevel1.physicalcpu", "hw.perflevel1.cpusperl2", "hw.perflevel1.name"),
            ("hw.perflevel2.physicalcpu", "hw.perflevel2.cpusperl2", "hw.perflevel2.name"),
            ("hw.perflevel3.physicalcpu", "hw.perflevel3.cpusperl2", "hw.perflevel3.name"),
        ]
    }

    private static func currentMemory() -> Int {
        // By its fixed identifier: one call where a name takes two.
        var identifier: (Int32, Int32) = (CTL_HW, HW_MEMSIZE)
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        // Unsafe: `sysctl` reads two integers and writes through pointers to `value` and `size`. Safe: locals that outlive
        // the call; `size` is `value`'s, so at most 8 bytes are written.
        let read = withUnsafeMutablePointer(to: &identifier) { pointer in
            unsafe pointer.withMemoryRebound(to: Int32.self, capacity: 2) { unsafe sysctl($0, 2, &value, &size, nil, 0) == 0 }
        }
        return read && value > 0 ? Int(clamping: value) : 8 << 30
    }

    /// The integer `name` holds, 4 bytes or 8.
    private static func integer(_ name: StaticString) -> Int? {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        // Unsafe: `sysctlbyname` reads the name and writes through pointers to `value` and `size`. Safe: a literal's
        // bytes, NUL-terminated, and locals that outlive the call; `size` is `value`'s, so at most 8 bytes are written
        // (4 leave the upper half 0: little-endian, counts aren't negative).
        guard unsafe sysctlbyname(UnsafeRawPointer(name.utf8Start).assumingMemoryBound(to: CChar.self), &value, &size, nil, 0) == 0 else { return nil }
        return Int(clamping: value)
    }

    /// Whether the system calls a level "Efficiency", not "Super" or "Performance": `name` is the setting's.
    private static func isEfficiency(_ name: StaticString) -> Bool {
        var bytes: InlineArray<64, UInt8> = .init(repeating: 0)
        var span = bytes.mutableSpan
        // Unsafe: `sysctlbyname` reads the setting's name and writes the level's into `bytes` and its length into
        // `size`. Safe: a literal's bytes, NUL-terminated; at most `size` bytes, the array's count, are written, during
        // the call.
        let read = span.withUnsafeMutableBytes { buffer in
            var size = buffer.count
            return unsafe sysctlbyname(UnsafeRawPointer(name.utf8Start).assumingMemoryBound(to: CChar.self), buffer.baseAddress, &size, nil, 0) == 0
        }
        // The names differ in their first letter.
        return read && bytes[0] == UInt8(ascii: "E")
    }
    #else
    /// Linux: the CPUs this process may run on (`sched_getaffinity`: a container's or `taskset`'s share), one level.
    private static func currentLevels() -> [CoreLevel] {
        // `cpu_set_t`: a bit a CPU, 1,024 of them. A machine with more fails, and is asked for its CPUs online.
        var set = [UInt64](repeating: 0, count: 16)
        // Unsafe: `sched_getaffinity` writes the set. Safe: at most the size passed, the array's, during the call.
        let read = unsafe schedulerAffinity(0, set.count * MemoryLayout<UInt64>.size, &set) == 0
        let count = read ? set.reduce(0) { $0 + $1.nonzeroBitCount } : 0
        return [CoreLevel(.performance, count: count > 0 ? count : max(1, Int(sysconf(Int32(_SC_NPROCESSORS_ONLN)))))]
    }

    private static func currentMemory() -> Int {
        let pages = Int(sysconf(Int32(_SC_PHYS_PAGES))), size = Int(sysconf(Int32(_SC_PAGESIZE)))
        return pages > 0 && size > 0 ? pages * size : 8 << 30
    }
    #endif

    /// A level as the system describes it: performance cores past the first level are slower than its.
    private static func level(_ kind: CoreLevel.Kind, count: Int, clusterCores: Int?, isFirst: Bool) -> CoreLevel {
        let speed: Double? = isFirst ? 1 : kind == .performance ? CoreLevel.secondPerformanceSpeed : nil
        return CoreLevel(kind, count: count, clusterCores: clusterCores.flatMap { $0 > 0 ? $0 : nil }, speed: speed)
    }
}
