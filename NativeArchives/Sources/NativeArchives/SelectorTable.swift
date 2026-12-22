import Bytes
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Exact selectors' names in one byte arena, found through an open-addressing table built once: a name costs one CRC-32
/// (the CRC32 instructions, 8 bytes each) and, where the hash matches, a length check and a `memcmp`, however many
/// selectors there are (`--paths-from` of 150 K paths). A Swift `Dictionary` of names hashes each with SipHash: about
/// 880 instructions for a 112-byte name, against about 60 here (`RESULTS.md`).
///
/// Unchecked `Sendable`: the memory is written only by `init` and never after; it's freed in `deinit`.
@safe
final class SelectorTable: @unchecked Sendable {
    /// A name's bytes in ``bytes`` and the selector it maps to.
    struct Key {
        var offset: Int
        var count: Int
        var selector: Int
    }

    /// The table's memory, as `find` reads it.
    @safe
    struct Storage {
        /// 0 for an empty slot, else a key's hash (the high 32 bits) and its index in `keys` plus one (the low 32).
        let slots: UnsafeMutablePointer<UInt64>
        let slotMask: Int
        /// `64 - log2(slot count)`: a hash's slot is the top bits of its multiplicative spread.
        let slotShift: UInt64
        let keys: UnsafeMutablePointer<Key>
        let bytes: UnsafeMutableRawPointer

        @inline(__always)
        func slot(of hash: UInt32) -> Int {
            Int(truncatingIfNeeded: (UInt64(hash) &* 0x9E37_79B9_7F4A_7C15) >> slotShift)
        }

        @inline(__always)
        func find(_ buffer: UnsafeRawBufferPointer, hash: UInt32) -> Int? {
            var slot = slot(of: hash)
            while true {
                // Unsafe: slots within the table (masked), and the keys and bytes the slots name.
                let entry = unsafe slots[slot]
                if entry == 0 { return nil }
                if UInt32(truncatingIfNeeded: entry >> 32) == hash {
                    let key = unsafe keys[Int(truncatingIfNeeded: entry & 0xFFFF_FFFF) &- 1]
                    if key.count == buffer.count,
                       unsafe key.count == 0 || memcmp(bytes + key.offset, buffer.baseAddress!, key.count) == 0 {
                        return key.selector
                    }
                }
                slot = (slot &+ 1) & slotMask
            }
        }
    }

    private let storage: Storage
    /// The distinct names held.
    let count: Int
    /// Bit `n` set where some name is `n` bytes long (names of 1,023 bytes or more share bit 1,023): ancestors of a
    /// length no name has aren't looked up.
    private let lengths: InlineArray<16, UInt64>

    /// The names `names` mapped to `selectors` (one each); a name given twice keeps its first selector.
    init(_ names: [ArchivePath], selectors: [Int]) {
        precondition(names.count == selectors.count && names.count < Int(UInt32.max))
        var slotCount = 16
        while slotCount < names.count * 2 {
            slotCount <<= 1
        }
        let byteCount = names.reduce(0) { $0 + $1.count }
        // Unsafe: memory owned by the table, initialized here (the slots wholly, keys and bytes as far as used), freed
        // in `deinit`.
        let storage = unsafe Storage(
            slots: .allocate(capacity: slotCount), slotMask: slotCount - 1, slotShift: UInt64(64 - slotCount.trailingZeroBitCount),
            keys: .allocate(capacity: Swift.max(1, names.count)), bytes: .allocate(byteCount: Swift.max(1, byteCount), alignment: 16)
        )
        unsafe storage.slots.initialize(repeating: 0, count: slotCount)
        var lengths = InlineArray<16, UInt64>(repeating: 0)
        var used = 0
        var offset = 0
        for (name, selector) in zip(names, selectors) {
            let buffer = unsafe name.buffer
            let hash = unsafe Self.hash(buffer)
            if unsafe storage.find(buffer, hash: hash) != nil { continue }
            if buffer.count > 0 {
                // Unsafe: `buffer.count` bytes at `offset`, within `byteCount` (the sum of every name's).
                unsafe (storage.bytes + offset).copyMemory(from: buffer.baseAddress!, byteCount: buffer.count)
            }
            // Unsafe: key `used`, fewer than `names.count`; slots masked within the table, which is at most half full.
            unsafe (storage.keys + used).initialize(to: Key(offset: offset, count: buffer.count, selector: selector))
            var slot = storage.slot(of: hash)
            while unsafe storage.slots[slot] != 0 {
                slot = (slot + 1) & storage.slotMask
            }
            unsafe storage.slots[slot] = UInt64(hash) << 32 | UInt64(used + 1)
            let length = Swift.min(buffer.count, 1023)
            lengths[length >> 6] |= 1 << UInt64(length & 63)
            offset += buffer.count
            used += 1
        }
        self.storage = storage
        self.lengths = lengths
        count = used
    }

    deinit {
        unsafe storage.slots.deallocate()
        unsafe storage.keys.deallocate()
        unsafe storage.bytes.deallocate()
    }

    /// The hash names are found by: their CRC-32 (``CRC32``'s value).
    @inline(__always)
    static func hash(_ buffer: UnsafeRawBufferPointer) -> UInt32 {
        // Unsafe: the name's bytes, read within the call.
        unsafe ~register(~0, buffer.baseAddress, from: 0, to: buffer.count)
    }

    /// The hash of `buffer` following bytes whose hash is `hash`: a prefix's hash, continued.
    @inline(__always)
    static func hash(_ buffer: UnsafeRawBufferPointer, continuing hash: UInt32) -> UInt32 {
        // Unsafe: the bytes, read within the call.
        unsafe ~register(~hash, buffer.baseAddress, from: 0, to: buffer.count)
    }

    /// The unconditioned CRC-32 register `state` (a hash's complement) continued over bytes `start..<end` of `base`,
    /// inline (Bytes' `CRC32.updateRegister(_:bytes:)`: two `crc32x` per 16 bytes, then 8, 4, 2, 1). Names are short
    /// (112 bytes on average), and the subtree walk continues a name's CRC at each held prefix length;
    /// `CRC32.checksum` is a call each (its folding path chosen at Bytes' build time), about 25 instructions before its
    /// first byte.
    @inline(__always)
    static func register(_ state: UInt32, _ base: UnsafeRawPointer?, from start: Int, to end: Int) -> UInt32 {
        guard end > start, let base = unsafe base else { return state }
        // Unsafe: the caller's bytes `start..<end`, read within the call.
        return unsafe CRC32.updateRegister(state, bytes: RawSpan(_unsafeStart: base + start, byteCount: end &- start))
    }

    /// Whether some name is `count` bytes long.
    @inline(__always)
    func mayHold(count: Int) -> Bool {
        let length = Swift.min(count, 1023)
        return lengths[length >> 6] & (1 << UInt64(length & 63)) != 0
    }

    /// The selector of the name equal to `buffer`'s bytes, whose hash (``hash(_:)``) is `hash`; or `nil`.
    @inline(__always)
    func find(_ buffer: UnsafeRawBufferPointer, hash: UInt32) -> Int? {
        unsafe storage.find(buffer, hash: hash)
    }
}
