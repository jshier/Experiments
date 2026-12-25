internal import Bytes

/// The opcodes every x86 filter looks for, found 16 bytes at a time: calls and jumps with a 32-bit address (E8, E9), and with
/// them conditional jumps (0F 8x). RAR's and LZX's filters pass over the 4 address bytes after each (`forEach`); 7z's BCJ goes on
/// at the next byte or past the address as it decides (``next(in:from:limit:)``), and its BCJ2 copies up to each
/// (``nextBranch(in:after:)``). What becomes of an address is the format's.
public enum X86Calls {
    /// The position of the first E8 or E9 in `bytes[start..<limit]`, or `limit` if there's none (`start` if it's past `limit`).
    ///
    /// - Parameters:
    ///   - bytes: The code.
    ///   - start: Where to start looking.
    ///   - limit: Where to stop: only `bytes[start..<limit]` is read.
    /// - Precondition: `start` isn't negative, and `limit` is at most `bytes.byteCount`.
    public static func next(in bytes: RawSpan, from start: Int, limit: Int) -> Int {
        precondition(start >= 0 && limit <= bytes.byteCount, "a search outside the span")
        // Unsafe: loads that aren't checked. Safe: all within `start..<limit`, within the span (the precondition).
        return unsafe next(inUnchecked: bytes, from: start, limit: limit, jumps: true)
    }

    /// The offset of the first branch in `bytes`: an E8, an E9, or the 8x of a 0F 8x; the span's length if there's none.
    ///
    /// - Parameters:
    ///   - bytes: The code.
    ///   - previous: The byte before the span: after 0F, a first byte of 8x is a branch.
    public static func nextBranch(in bytes: RawSpan, after previous: UInt8) -> Int {
        let count = bytes.byteCount
        guard count > 0 else { return 0 }
        if isBranch(bytes.byte(at: 0), after: previous) { return 0 }
        var position = 1
        while position &+ 16 <= count {
            // Unsafe: 16-byte loads, unchecked. Safe: `1 <= position` and `position + 16 <= count`.
            let block = unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: position, as: SIMD16<UInt8>.self)
            let before = unsafe ByteLanes(bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: position &- 1, as: SIMD16<UInt8>.self))
            let conditional = before.matching(0x0F) & ByteLanes(block & SIMD16(repeating: 0xF0)).matching(0x80)
            if let lane = (opcodes(ByteLanes(block), jumps: true) | conditional).firstIndex { return position &+ lane }
            position &+= 16
        }
        while position < count {
            if isBranch(bytes.byte(at: position), after: bytes.byte(at: position &- 1)) { return position }
            position &+= 1
        }
        return count
    }

    @inline(__always)
    private static func isBranch(_ byte: UInt8, after previous: UInt8) -> Bool {
        byte & 0xFE == 0xE8 || previous == 0x0F && byte & 0xF0 == 0x80
    }

    /// The lanes that are E8 (or E9, with `jumps`: they differ in the lowest bit only, one comparison for both).
    @inline(__always)
    private static func opcodes(_ lanes: ByteLanes, jumps: Bool) -> ByteMatches {
        jumps ? ByteLanes(lanes.vector & SIMD16(repeating: 0xFE)).matching(0xE8) : lanes.matching(0xE8)
    }

    /// ``next(in:from:limit:)`` for E8 alone, or (`jumps`) E9 too.
    ///
    /// - Precondition: `start..<limit`, unless it's empty, is within `bytes`: not checked.
    @unsafe @inline(__always)
    private static func next(inUnchecked bytes: RawSpan, from start: Int, limit: Int, jumps: Bool) -> Int {
        var position = start
        while position &+ 16 <= limit {
            // Unsafe: a 16-byte load. Safe: `position + 16 <= limit`.
            let lanes = unsafe ByteLanes(bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: position, as: SIMD16<UInt8>.self))
            if let lane = opcodes(lanes, jumps: jumps).firstIndex { return position &+ lane }
            position &+= 16
        }
        while position < limit {
            // Unsafe: a byte load. Safe: `position < limit`.
            let byte = unsafe bytes.unsafeLoad(fromUncheckedByteOffset: position, as: UInt8.self)
            if byte == 0xE8 || jumps && byte == 0xE9 { break }
            position &+= 1
        }
        return position
    }

    /// Calls `body` with the position of each E8 (and E9, with `jumps`) in `data[0..<limit]`, in order, passing over the 4 bytes
    /// after each, which aren't looked at themselves. Reads only `data[0..<limit]`.
    ///
    /// - Precondition: `limit + 4` bytes are readable at `data`, so `body` can take the address at `position + 1`.
    @unsafe @inline(__always)
    static func forEach(in data: UnsafeMutableRawPointer, limit: Int, jumps: Bool, _ body: (_ position: Int) -> Void) {
        var position = 0
        while true {
            // Unsafe: a span of `data[0..<limit]` for one search, which reads nothing else. Safe: they're readable (this
            // function's precondition), and `body` writes them only between searches.
            position = unsafe next(inUnchecked: RawSpan(_unsafeStart: data, byteCount: max(limit, 0)), from: position, limit: limit, jumps: jumps)
            guard position < limit else { return }
            body(position)
            position &+= 5
        }
    }
}
