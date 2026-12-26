import Bytes
import BytesTestSupport
import Native7z
import Testing

/// A filter started in the middle of its data, where it says it can, gives what it gives from the start.
struct FreshStartTests {
    static let kinds: [Filter.Kind] = [.x86, .arm, .armThumb, .arm64, .ppc, .sparc, .ia64, .riscv, .swap2, .swap4]

    /// Bytes of the converters' instructions, close together.
    static func bytes(_ count: Int, _ random: inout SplitMix64) -> [UInt8] {
        let special: [UInt8] = [0xE8, 0xE9, 0x00, 0xFF, 0xEB, 0xF0, 0xF8, 0x94, 0x90, 0x48, 0x01, 0x40, 0x7F, 0xEF, 0x97, 0x17, 0xE7, 0x80, 0x10, 0x13]
        return (0..<count).map { _ in
            let value = random.next()
            return value & 3 == 0 ? UInt8(truncatingIfNeeded: value >> 40) : special[Int(value >> 32) % special.count]
        }
    }

    /// All of `bytes` converted, `position` bytes into the data.
    static func converted(_ bytes: ArraySlice<UInt8>, _ kind: Filter.Kind, at position: Int, startOffset: UInt32) -> [UInt8] {
        var result = Array(bytes)
        var filter = Filter(kind: kind, startOffset: startOffset)
        filter.advance(by: position)
        result.withUnsafeMutableBytes { buffer in
            var span = MutableRawSpan(_unsafeBytes: buffer)
            _ = filter.process(&span)
        }
        return result
    }

    @Test(arguments: kinds) func startsInTheMiddle(kind: Filter.Kind) throws {
        #expect(kind.canStartAfresh)
        var random = SplitMix64(seed: 0xF1)
        var found = 0
        for round in 0..<400 {
            let bytes = Self.bytes(600, &random)
            let offset = kind == .x86 ? UInt32(truncatingIfNeeded: random.next()) : UInt32(round % 3) * 16
            let whole = Self.converted(bytes[...], kind, at: 0, startOffset: offset)
            let from = Int(random.next() % 500)
            guard let lead = kind.alignedStart(from: from) ?? kind.freshStart(in: bytes.span.bytes.extracting(from..<600), at: from) else { continue }
            found += 1
            let cut = from + lead
            let halves = Self.converted(bytes[..<cut], kind, at: 0, startOffset: offset) + Self.converted(bytes[cut...], kind, at: cut, startOffset: offset)
            try #require(halves == whole, "round \(round), cut at \(cut)")
        }
        #expect(found > 200)
    }

    /// Delta by its definition, at every distance, in pieces of every size around a vector's and the distance's: each byte is the sum with the one `distance` before.
    @Test func deltaIsItsDefinition() {
        var random = SplitMix64(seed: 0xDE)
        for distance in 1...256 {
            let encoded = Self.bytes(1_200, &random)
            var expected = encoded
            for index in distance..<1_200 { expected[index] &+= expected[index - distance] }
            #expect(Self.converted(encoded[...], .delta(distance: distance), at: 0, startOffset: 0) == expected, "\(distance)")
            for size in [1, 15, 16, 17, 33, distance - 1, distance, distance + 1, distance + 16] where size > 0 {
                var pieces = encoded, filter = Filter(kind: .delta(distance: distance), startOffset: 0)
                pieces.withUnsafeMutableBytes { buffer in
                    var start = 0
                    while start < buffer.count {
                        let end = min(buffer.count, start + size)
                        var span = MutableRawSpan(_unsafeBytes: UnsafeMutableRawBufferPointer(rebasing: buffer[start..<end]))
                        #expect(filter.process(&span) == end - start)
                        start = end
                    }
                }
                #expect(pieces == expected, "\(distance), in pieces of \(size)")
            }
        }
    }
}
