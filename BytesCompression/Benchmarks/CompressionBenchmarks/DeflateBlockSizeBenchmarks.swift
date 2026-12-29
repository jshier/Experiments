import Benchmark
import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTestSupport

// Small blocks in a long stream, where a table made for a large block is lost work: what a server sends that flushes after
// each event or line (1 MB of JSON-like records, zlib's level 6, Z_SYNC_FLUSH every 256 B, 1 KB, 4 KB, and 16 KB), and what
// a hostile one can send: nothing but dynamic blocks of one byte each, 13 bytes of header for every byte.

/// `count` dynamic blocks, each the letter `a` and the end of the block: two codes of one bit.
private func minimalBlocks(_ count: Int) -> [UInt8] {
    var bytes: [UInt8] = []
    var buffer: UInt64 = 0
    var bits = 0
    func put(_ value: Int, _ width: Int) {
        buffer |= UInt64(value) << UInt64(bits)
        bits += width
        while bits >= 8 {
            bytes.append(UInt8(truncatingIfNeeded: buffer))
            buffer >>= 8
            bits -= 8
        }
    }
    for index in 0..<count {
        // Final or not, dynamic, 257 literals and lengths, 1 distance, 18 code lengths: of 18 (many zeros) in 1 bit, of 0 and 1 in 2.
        for (value, width) in [(index == count - 1 ? 1 : 0, 1), (2, 2), (0, 5), (0, 5), (14, 4)] {
            put(value, width)
        }
        for symbol in [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1] {
            put(symbol == 18 ? 1 : symbol < 2 ? 2 : 0, 3)
        }
        // 97 unused, `a`, 158 unused, the end, no distance; then `a` and the end.
        for (value, width) in [(0, 1), (86, 7), (3, 2), (0, 1), (127, 7), (0, 1), (9, 7), (3, 2), (1, 2), (0, 1), (1, 1)] {
            put(value, width)
        }
    }
    put(0, 7)
    return bytes
}

/// Decodes a whole message in one call.
@inline(__always)
private func decodeMessage(_ decoder: inout DeflateMessageDecoder, _ input: [UInt8], into output: inout [UInt8]) -> Int {
    output.withOutputRawSpan { span in
        let progress = try! decoder.decompress(input.span.bytes, into: &span, flush: .finish)
        precondition(progress.status == .finished)
        return span.byteCount
    }
}

func registerDeflateBlockSizeBenchmarks() {
    func add(_ name: String, configuration: Benchmark.Configuration, _ make: @escaping @Sendable () -> (original: [UInt8], compressed: [UInt8])) {
        let fixture = Lazy {
            let (original, compressed) = make()
            return DecodeFixture(original: original, compressed: compressed, outputCount: original.count + 512, decoder: DeflateDecoder(format: .raw))
        }
        let messages = Lazy {
            let (original, compressed) = make()
            let decoder = DeflateMessageDecoder(keepsHistory: false)
            // (RFC 7692, 7.2.3.4: a byte follows a final block.)
            return DecodeFixture(original: original, compressed: compressed + [0], outputCount: original.count + 512, decoder: decoder)
        }
        let libdeflate = Lazy { LibDeflate(format: .raw) }
        register("Inflate \(name): Bytes", configuration: configuration, fixture, check: { $0.decodedAll($1) }) { f in
            decodeAll(&f.decoder, f.compressed, into: &f.output)
        }
        register("Inflate \(name): Bytes, as a message", configuration: configuration, messages, check: { $0.decodedAll($1) }) { f in
            decodeMessage(&f.decoder, f.compressed, into: &f.output)
        }
        register("Inflate \(name): libdeflate", configuration: configuration, fixture, check: { $0.decodedAll($1) }) { f in
            libdeflate.value.decompress(f.compressed, into: &f.output)
        }
    }
    for size in [256, 1 << 10, 4 << 10, 16 << 10] {
        add("flushed every \(MessageInputs.label(size))", configuration: Fixtures.configuration(forByteCount: 1 << 20)) {
            let bytes = MessageInputs.json(size: 1 << 20, count: 1)[0]
            return (bytes, Zlib.compress(bytes, windowBits: -15, level: 6, flushingEvery: size, flushes: [Zlib.syncFlush]))
        }
    }
    add("minimal dynamic blocks x1000", configuration: Fixtures.defaultConfiguration) {
        ([UInt8](repeating: 97, count: 1000), minimalBlocks(1000))
    }
}
