import Benchmark
import Bytes
import BytesTestSupport

/// CRC-32 implementations, and `forEach` with and without a byte order.
func registerCRCBenchmarks() {
    // 256 KB (in cache) of pseudo-random bytes, and its first 64. Made by setup.
    let large = Lazy { randomBuffer(byteCount: 256 << 10) }
    let small = Lazy { Array(large.value[..<64]) }
    let repeats = 128 // 32 MB per iteration for the large input, as for the small one below.
    // The checksum `checksum(_:)` returns, on every build, for each input.
    let reference = { (bytes: [UInt8]) in CRC32.tableChecksum(bytes.span.bytes) }

    // The portable path (other CPUs), measured here. See RESULTS.md for the variants it was chosen from.
    register("CRC-32 tables, 256 KB", large, check: { $1 == reference($0) }) { large in
        var value: UInt32 = 0
        for _ in 0..<repeats {
            value = CRC32.tableChecksum(large.span.bytes)
            blackHole(value)
        }
        return value
    }
    register("CRC-32 tables, 64 B", small, check: { $1 == reference($0) }) { small in
        var value: UInt32 = 0
        for _ in 0..<(repeats << 12) {
            value = CRC32.tableChecksum(small.span.bytes)
            blackHole(value)
        }
        return value
    }
    // The public API: the hardware instructions on Apple silicon, the tables in portable builds. (Named "CRC-32
    // hardware, 256 KB" until 2026-11-19.)
    register("CRC-32 checksum(_:), 256 KB", large, check: { $1 == reference($0) }) { large in
        var value: UInt32 = 0
        for _ in 0..<repeats {
            value = CRC32.checksum(large.span.bytes)
            blackHole(value)
        }
        return value
    }
    // Inputs under the 256-byte fold threshold: a small file's or a header's CRC (2026-12-20). 512 Ki checksums per
    // iteration, as for the 64-byte table row.
    for byteCount in [64, 96, 128, 200, 255] {
        let input = Lazy { Array(large.value[..<byteCount]) }
        register("CRC-32 checksum(_:), \(byteCount) B", input, check: { $1 == reference($0) }) { input in
            var value: UInt32 = 0
            for _ in 0..<(repeats << 12) {
                value = CRC32.checksum(input.span.bytes)
                blackHole(value)
            }
            return value
        }
    }

    // CRC-16/ARC (LHA's and StuffIt's, 2026-12-22): folded from 64 bytes, tables below and in portable builds. The reference
    // is the definition, a bit at a time.
    let crc16Reference = { (bytes: [UInt8]) in
        bytes.reduce(UInt16(0)) { crc, byte in (0..<8).reduce(crc ^ UInt16(byte)) { crc, _ in crc & 1 == 1 ? crc >> 1 ^ 0xA001 : crc >> 1 } }
    }
    for (label, byteCount, count) in [("64 B", 64, repeats << 12), ("1 KB", 1 << 10, repeats << 8), ("256 KB", 256 << 10, repeats)] {
        let input = Lazy { Array(large.value[..<byteCount]) }
        register("CRC-16/ARC checksum(_:), \(label)", input, check: { $1 == crc16Reference($0) }) { input in
            var value: UInt16 = 0
            for _ in 0..<count {
                value = CRC16ARC.checksum(input.span)
                blackHole(value)
            }
            return value
        }
    }

    // Adler-32 (2026-12-21, SE-0525's checked block views): 16 and 64 bytes, where a view's setup would show, 512 Ki
    // checksums per iteration; 1 MB, 32 per iteration. BytesCompression's "Adler-32" rows compare it with zlib.
    let megabyte = Lazy { randomBuffer(byteCount: 1 << 20) }
    let adlerReference = { (bytes: [UInt8]) -> UInt32 in // The definition, a byte at a time.
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in bytes {
            a = (a &+ UInt32(byte)) % 65521
            b = (b &+ a) % 65521
        }
        return b &<< 16 | a
    }
    for byteCount in [16, 64] {
        let input = Lazy { Array(large.value[..<byteCount]) }
        register("Adler-32 checksum(_:), \(byteCount) B", input, check: { $1 == adlerReference($0) }) { input in
            var value: UInt32 = 0
            for _ in 0..<(repeats << 12) {
                value = Adler32.checksum(input.span.bytes)
                blackHole(value)
            }
            return value
        }
    }
    register("Adler-32 checksum(_:), 1 MB", megabyte, check: { $1 == adlerReference($0) }) { megabyte in
        var value: UInt32 = 0
        for _ in 0..<32 {
            value = Adler32.checksum(megabyte.span.bytes)
            blackHole(value)
        }
        return value
    }

    // `forEach(T.self, order)` against `forEach(T.self)` converting in the body: the same loop? Byte3 and Byte6, whose
    // conversions aren't one instruction (Byte2, Byte4, and Byte8 compiled to the same loop both ways: retired
    // 2026-11-19).
    let data = Lazy { [UInt8](repeating: 0x5A, count: 4 << 20) }
    func sum<T: ByteGroup>(_: T.Type, _ data: [UInt8], ordered: Bool) -> UInt64 {
        var reader = BytesReader(data.span)
        var sum: UInt64 = 0
        if ordered {
            reader.forEach(T.self, .bigEndian) { sum &+= UInt64(truncatingIfNeeded: $0) }
        } else {
            reader.forEach(T.self) { sum &+= UInt64(truncatingIfNeeded: $0.bigEndian) }
        }
        return sum
    }
    func registerOrderPair<T: ByteGroup>(_: T.Type, _ name: String) {
        let same = { (data: [UInt8], value: UInt64) in value == sum(T.self, data, ordered: false) }
        register("forEach(\(name).self) { $0.bigEndian }, 4 MB", data, check: same) { sum(T.self, $0, ordered: false) }
        register("forEach(\(name).self, .bigEndian), 4 MB", data, check: same) { sum(T.self, $0, ordered: true) }
    }
    registerOrderPair(Byte3.self, "Byte3")
    registerOrderPair(Byte6.self, "Byte6")
}
