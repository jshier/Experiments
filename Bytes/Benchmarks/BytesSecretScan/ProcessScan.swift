#if canImport(Darwin)
import Darwin
#endif

/// Words of secrets to look for, never in the clear in this process: each is stored XORed with a mask.
struct Needles {
    static let mask: UInt64 = 0x9E37_79B9_7F4A_7C15
    private(set) var names: [String] = []
    /// Masked words, sorted, and which name each is from.
    private var words: [(masked: UInt64, name: Int)] = []
    /// A bit for each value of a word's low 16 bits, masked: most of memory is passed over by it.
    private var filter = [Bool](repeating: false, count: 1 << 16)

    /// Adds a secret's bytes, already masked a word (little-endian) at a time. Words that could be anything (mostly zeros or ones, small
    /// numbers) are left out.
    mutating func add(_ name: String, masked bytes: [UInt8]) {
        let index = names.firstIndex(of: name) ?? names.count
        if index == names.count { names.append(name) }
        for start in stride(from: 0, through: bytes.count - 8, by: 8) {
            let masked = (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[start + $1]) << (8 * $1) }
            guard Self.isDistinct(masked ^ Self.mask), !words.contains(where: { $0.masked == masked }) else { continue }
            words.append((masked, index))
            filter[Int(masked & 0xFFFF)] = true
        }
        words.sort { $0.masked < $1.masked }
    }

    static func isDistinct(_ word: UInt64) -> Bool {
        var bytes = Set<UInt8>()
        for shift in 0..<8 {
            bytes.insert(UInt8(truncatingIfNeeded: word >> (8 * shift)))
        }
        return bytes.count >= 5 && word.leadingZeroBitCount < 24
    }

    /// The secret `masked` is a word of, if it is.
    @inline(__always) func find(_ masked: UInt64) -> Int? {
        guard filter[Int(masked & 0xFFFF)] else { return nil }
        var low = 0, high = words.count
        while low < high {
            let middle = (low + high) / 2
            if words[middle].masked < masked { low = middle + 1 } else { high = middle }
        }
        return low < words.count && words[low].masked == masked ? words[low].name : nil
    }
}

/// Where a word of a secret is.
struct Residue: Hashable {
    /// The stack is what the library's calls used of it; the caller's is the frame of what called them (``ProcessScan/markCaller()``), where values it was
    /// given were put, moved, and copied as the compiler liked: nothing in the library reaches those.
    enum Place: String { case stack, caller, heap, other }
    let name: Int
    let place: Place
}

#if canImport(Darwin)
public enum ProcessScan {
    /// Where the caller's frame ends. (Written on the operation's thread before it signals, read after.)
    private nonisolated(unsafe) static var callerEnd = UInt.max

    /// Called by what calls the library, once it has all its frame: stack from here up is its own.
    @inline(never) public static func markCaller() {
        var local: UInt8 = 0
        withUnsafeMutablePointer(to: &local) { callerEnd = min(callerEnd, UInt(bitPattern: $0)) }
    }

    /// Looks through all of this process's memory that's writable and resident, a byte at a time, for `needles`. What's found, by secret and
    /// place, with the addresses.
    static func run(_ needles: Needles) -> [Residue: [UInt]] {
        var found: [Residue: [UInt]] = [:]
        let page = UInt(getpagesize())
        var address: mach_vm_address_t = 0
        while true {
            var size: mach_vm_size_t = 0, depth: natural_t = 64
            var info = vm_region_submap_info_64()
            var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_64>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: Int32.self, capacity: Int(count)) { mach_vm_region_recurse(mach_task_self_, &address, &size, &depth, $0, &count) }
            }
            guard result == KERN_SUCCESS else { break }
            defer { address += size }
            guard info.protection & (VM_PROT_READ | VM_PROT_WRITE) == VM_PROT_READ | VM_PROT_WRITE else { continue }
            let tag = Int32(info.user_tag)
            let place: Residue.Place = tag == VM_MEMORY_STACK ? .stack : (1...12).contains(tag) || tag == VM_MEMORY_MALLOC_NANO ? .heap : .other
            var resident = [UInt8](repeating: 0, count: Int(UInt(size) / page))
            let known = resident.withUnsafeMutableBytes { bytes in
                mincore(UnsafeMutableRawPointer(bitPattern: UInt(address)), Int(size), bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            guard known == 0 else { continue }
            for index in resident.indices where resident[index] & UInt8(MINCORE_INCORE) != 0 {
                let start = UInt(address) + UInt(index) * page
                let base = UnsafeRawPointer(bitPattern: start)!
                // (A word over two pages is missed: secrets are more than a word.)
                for offset in 0...(Int(page) - 8) {
                    if let name = needles.find(base.loadUnaligned(fromByteOffset: offset, as: UInt64.self) ^ Needles.mask) {
                        found[Residue(name: name, place: place == .stack && start + UInt(offset) >= callerEnd ? .caller : place), default: []].append(start + UInt(offset))
                    }
                }
            }
        }
        return found
    }
}
#endif
