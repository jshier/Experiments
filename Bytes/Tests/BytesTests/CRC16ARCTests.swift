import Bytes
import BytesTestSupport
import Testing

@Suite struct CRC16ARCTests {
    /// The CRC one bit at a time, straight from the definition.
    static func reference(_ bytes: [UInt8], from crc: UInt16 = 0) -> UInt16 {
        var state = crc
        for byte in bytes {
            state ^= UInt16(byte)
            for _ in 0..<8 {
                state = state & 1 == 1 ? state >> 1 ^ 0xA001 : state >> 1
            }
        }
        return state
    }

    @Test func checkValues() {
        #expect(CRC16ARC.checksum(Array("123456789".utf8).span.bytes) == 0xBB3D) // The catalogue's check.
        #expect(CRC16ARC.checksum([UInt8]().span.bytes) == 0)
    }

    @Test func tableMatchesDefinition() {
        #expect(CRC16ARC.table.count == 256)
        for byte in 0...255 {
            #expect(CRC16ARC.table[byte] == Self.reference([UInt8(byte)]), "entry \(byte)")
        }
    }

    /// Every length to 300 against the reference, and split updates (seed 0xC16A_0001) equal one checksum.
    @Test func matchesReferenceInPieces() {
        var rng = SplitMix64(seed: 0xC16A_0001)
        let data = rng.bytes(300)
        for count in 0...data.count {
            let slice = Array(data[0..<count])
            #expect(CRC16ARC.checksum(slice.span) == Self.reference(slice), "\(count) bytes")
        }
        var crc = CRC16ARC()
        var start = 0
        while start < data.count {
            let end = min(data.count, start + Int(rng.next() % 40))
            crc.update(Array(data[start..<end]).span)
            start = end
        }
        #expect(crc.value == Self.reference(data))
        #expect(CRC16ARC.checksum(Array(data[150...]).span, continuing: Self.reference(Array(data[..<150])))
            == Self.reference(data))
    }
}
