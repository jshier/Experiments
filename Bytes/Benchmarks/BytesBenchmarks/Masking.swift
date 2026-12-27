import Bytes
import BytesTestSupport

// A repeating 4-byte key XORed over bytes, as WebSocket masks payloads (`xor(repeating:)`, `xorFindingASCII(repeating:)`, `update(copying:xoringRepeating:)`): 256 KB in
// pieces of one size, each one byte further into a vector than the last.

/// Key bytes below 0x80: text stays ASCII, masked or not, so that each run in place is as the first.
private let maskingKey: UInt32 = 0x3D21_7A37

final class MaskingFixture: @unchecked Sendable {
    let source = [UInt8](repeating: 0x61, count: 512 << 10)
    var target = [UInt8](repeating: 0x61, count: 512 << 10)
}

let masking = Lazy { MaskingFixture() }

extension MaskingFixture {
    func xor(pieces byteCount: Int) -> Bool { Self.xor(&target, pieces: byteCount) }
    func xorFindingASCII(pieces byteCount: Int) -> Bool { Self.xorFindingASCII(&target, pieces: byteCount) }
    func copy(pieces byteCount: Int) -> Bool { Self.copy(source, to: &target, pieces: byteCount) }

    // (Static, on arrays held `inout`: a span of a class's property ends with its access.)

    @inline(never)
    static func xor(_ target: inout [UInt8], pieces byteCount: Int) -> Bool {
        var span = target.mutableSpan
        var bytes = span.mutableBytes
        for index in 0..<(256 << 10) / byteCount {
            let start = index &* (byteCount &+ 1)
            var piece = bytes._mutatingExtracting(start..<start &+ byteCount)
            piece.xor(repeating: maskingKey)
        }
        return true
    }

    @inline(never)
    static func xorFindingASCII(_ target: inout [UInt8], pieces byteCount: Int) -> Bool {
        var span = target.mutableSpan
        var bytes = span.mutableBytes
        var isASCII = true
        for index in 0..<(256 << 10) / byteCount {
            let start = index &* (byteCount &+ 1)
            var piece = bytes._mutatingExtracting(start..<start &+ byteCount)
            isASCII = piece.xorFindingASCII(repeating: maskingKey) && isASCII
        }
        return isASCII
    }

    @inline(never)
    static func copy(_ source: [UInt8], to target: inout [UInt8], pieces byteCount: Int) -> Bool {
        var span = target.mutableSpan
        var bytes = span.mutableBytes
        let source = source.span.bytes
        for index in 0..<(256 << 10) / byteCount {
            let start = index &* (byteCount &+ 1), from = index &* byteCount
            var piece = bytes._mutatingExtracting(start..<start &+ byteCount)
            piece.update(copying: source.extracting(from..<from &+ byteCount), xoringRepeating: maskingKey)
        }
        return true
    }
}

private let maskingSizes = [("16 B", 16), ("125 B", 125), ("1 KB", 1 << 10), ("64 KB", 64 << 10)]

func registerMaskingBenchmarks() {
    for (size, byteCount) in maskingSizes {
        register("Masking: 256 KB in \(size), in place", masking, check: { $1 }) { $0.xor(pieces: byteCount) }
        register("Masking: 256 KB in \(size), in place, finding ASCII", masking, check: { $1 }) { $0.xorFindingASCII(pieces: byteCount) }
        register("Masking: 256 KB in \(size), copied", masking, check: { $1 }) { $0.copy(pieces: byteCount) }
    }
}

/// The same for the allocation gates.
func maskingWorkloads() -> [(name: String, run: () -> Void)] {
    maskingSizes.map { size, byteCount in
        ("Masking: 256 KB in \(size)", {
            let fixture = masking.value
            precondition(fixture.xor(pieces: byteCount) && fixture.xorFindingASCII(pieces: byteCount) && fixture.copy(pieces: byteCount))
        })
    }
}
