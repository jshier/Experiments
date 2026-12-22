internal import Bytes

/// The scan every x86 call filter makes (RAR's E8 and E8E9, LZX's): the opcode bytes, each with the 4 address bytes after
/// it, which aren't scanned themselves. What becomes of an address is the format's.
enum X86Calls {
    /// Calls `body` with the position of each 0xE8 (and 0xE9, with `jumps`) in `data[0..<limit]`, in order, passing over the
    /// 4 bytes after each. Found 16 at a time; reads only `data[0..<limit]`.
    ///
    /// - Precondition: `limit + 4` bytes are readable at `data`, so `body` can take the address at `position + 1`.
    @unsafe @inline(__always)
    static func forEach(in data: UnsafeMutableRawPointer, limit: Int, jumps: Bool, _ body: (_ position: Int) -> Void) {
        var position = 0
        while position < limit {
            if position &+ 16 <= limit {
                // Unsafe: a 16-byte load. Safe: `position + 16 <= limit`.
                let lanes = ByteLanes(unsafe data.loadUnaligned(fromByteOffset: position, as: SIMD16<UInt8>.self))
                let matches = jumps ? lanes.matching(0xE8) | lanes.matching(0xE9) : lanes.matching(0xE8)
                guard matches.any else {
                    position &+= 16
                    continue
                }
                position &+= matches.bitmask.trailingZeroBitCount
            } else {
                // Unsafe: a byte load. Safe: `position < limit`.
                let byte = unsafe data.load(fromByteOffset: position, as: UInt8.self)
                guard byte == 0xE8 || jumps && byte == 0xE9 else {
                    position &+= 1
                    continue
                }
            }
            body(position)
            position &+= 5
        }
    }
}
