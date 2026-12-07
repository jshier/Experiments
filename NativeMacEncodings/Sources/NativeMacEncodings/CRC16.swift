import Bytes

/// CRC-16/XMODEM (polynomial 0x1021, initial value 0, high bit first, nothing reflected or XORed out): BinHex 4.0's
/// checks of its header and forks, and MacBinary II's of its header. BinHex specifies it as the CRC with two zero bytes
/// appended, which is the same value.
///
/// A `RunningChecksum`, so headers check with a reader's `expectChecksum(CRC16.self, since:equals:)` and forks a piece
/// at a time with ``update(_:)``.
///
/// Slicing by 8: eight 256-entry tables, each the CRC of a byte followed by 0–7 zero bytes, so 8 bytes take 8 loads
/// and XORs and no dependent chain between them but the last (about 1 byte a cycle on the M1 Max, against 3–4 cycles a
/// byte one at a time).
package struct CRC16: RunningChecksum {
    /// The checksum of everything added so far.
    package private(set) var value: UInt16

    /// The CRC of no bytes: 0.
    package static var initialValue: UInt16 { 0 }

    package init(continuing value: UInt16) {
        self.value = value
    }

    package mutating func update(_ bytes: RawSpan) {
        value = Self.checksum(bytes, continuing: value)
    }

    package static func checksum(_ bytes: RawSpan, continuing value: UInt16) -> UInt16 {
        tables.update(value, bytes)
    }

    /// The CRC of `first`'s bytes followed by `second`'s: `first` carried through `length` zero bytes (multiplied by
    /// x^(8·length) modulo the polynomial: no reflection or final XOR, so the zero bytes are all there is to add),
    /// plus `second`.
    package static func combine(_ first: UInt16, _ second: UInt16, secondLength length: Int) -> UInt16 {
        precondition(length >= 0, "A negative length")
        // x^(8·length) by squaring: `power` runs through x^8, x^16, x^32, …
        var result: UInt16 = 1
        var power: UInt16 = 0x0100 // x^8
        var remaining = UInt(length)
        while remaining != 0 {
            if remaining & 1 != 0 { result = multiply(result, power) }
            power = multiply(power, power)
            remaining >>= 1
        }
        return multiply(first, result) ^ second
    }

    /// `a·b` modulo x^16 + x^12 + x^5 + 1, bit by bit (only ``combine(_:_:secondLength:)``'s, a few per call).
    private static func multiply(_ a: UInt16, _ b: UInt16) -> UInt16 {
        var product: UInt16 = 0
        var multiplicand = a
        var bits = b
        while bits != 0 {
            if bits & 1 != 0 { product ^= multiplicand }
            // `multiplicand · x`, reduced.
            multiplicand = multiplicand & 0x8000 != 0 ? (multiplicand << 1) ^ 0x1021 : multiplicand << 1
            bits >>= 1
        }
        return product
    }

    /// The slicing tables: made once, at the first CRC (a lazily initialized global, read once a call: a header or a
    /// fork's piece, never a byte).
    private static let tables = Tables()

    /// The tables, 8 × 256 entries: table `k` at `k * 256`.
    private final class Tables: Sendable {
        private let storage = RawStorage(byteCount: 8 * 256 * 2, alignment: RawStorage.small)

        init() {
            // Unsafe (the stores below): the storage's bytes as `UInt16`s. Safe: 2,048 entries of 2 bytes, the
            // storage's 4,096 bytes, 2-byte aligned (16-byte alignment); written only here, before any read.
            let entries = unsafe storage.base.bindMemory(to: UInt16.self, capacity: 8 * 256)
            for byte in 0..<256 {
                var crc = UInt16(byte) << 8
                for _ in 0..<8 {
                    crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1
                }
                unsafe entries[byte] = crc
            }
            for table in 1..<8 {
                for byte in 0..<256 {
                    // One more zero byte after the last table's: shift it a byte and fold the byte shifted out.
                    let previous = unsafe entries[(table - 1) * 256 + byte]
                    unsafe entries[table * 256 + byte] = (previous << 8) ^ entries[Int(previous >> 8)]
                }
            }
        }

        /// `crc` updated with `bytes`.
        func update(_ crc: UInt16, _ bytes: RawSpan) -> UInt16 {
            // Unsafe: the tables as `UInt16`s, read below at indices under 2,048. Safe: `init` bound and wrote all of
            // them; the storage lives as long as `self`, which this call borrows.
            let table = unsafe UnsafePointer(storage.base.assumingMemoryBound(to: UInt16.self))
            var crc = crc
            let count = bytes.byteCount
            var offset = 0
            // Unsafe (the loops' loads): table entries at `k * 256 + byte`, `k` under 8 and `byte` under 256, and the
            // span's bytes at `offset + 7 < count` (and `offset < count` after). Safe: within the tables and the span.
            while offset &+ 8 <= count {
                let word = UInt64(bigEndian: unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt64.self))
                let high = UInt64(crc) << 48
                let mixed = word ^ high
                crc = unsafe table[7 &* 256 &+ Int(mixed >> 56)]
                    ^ table[6 &* 256 &+ Int((mixed >> 48) & 0xFF)]
                    ^ table[5 &* 256 &+ Int((mixed >> 40) & 0xFF)]
                    ^ table[4 &* 256 &+ Int((mixed >> 32) & 0xFF)]
                    ^ table[3 &* 256 &+ Int((mixed >> 24) & 0xFF)]
                    ^ table[2 &* 256 &+ Int((mixed >> 16) & 0xFF)]
                    ^ table[256 &+ Int((mixed >> 8) & 0xFF)]
                    ^ table[Int(mixed & 0xFF)]
                offset &+= 8
            }
            while offset < count {
                let byte = unsafe bytes.unsafeLoad(fromUncheckedByteOffset: offset, as: UInt8.self)
                crc = unsafe (crc << 8) ^ table[Int(UInt8(truncatingIfNeeded: crc >> 8) ^ byte)]
                offset &+= 1
            }
            return crc
        }
    }
}
