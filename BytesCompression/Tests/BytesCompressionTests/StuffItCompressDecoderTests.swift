import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import StuffItTestArchives
import Testing

/// Decodes `stream` with `decoder` (reset by the caller), `chunk` more bytes of input at a time (after those it kept
/// back) and `room` bytes of output at a time, the last input with `.finish` when `finishes`; without it the stream must
/// end itself (its end code or stated size), and needing input after all of it throws `.insufficientData`.
func stuffItClassicDecode<Decoder: ByteTransform & ~Copyable>(
    _ stream: [UInt8], chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true, with decoder: inout Decoder
) throws(BytesError) -> [UInt8] where Decoder.Failure == BytesError {
    var out: [UInt8] = []
    var offset = 0
    var end = 0
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: room, alignment: 16)
    defer { buffer.deallocate() }
    while true {
        end += min(chunk, stream.count - end)
        var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
        let flush: TransformFlush = finishes && end == stream.count ? .finish : .none
        let progress = try stream.span.bytes.extracting(offset..<end).withUnsafeBytes { input throws(BytesError) in
            try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: flush)
        }
        let count = span.finalize(for: buffer)
        out += buffer[..<count]
        offset += progress.consumed
        if progress.status == .finished { return out }
        if progress.status == .needsInput && end == stream.count { throw .insufficientData }
        // The progress rule: given input or room, a call consumes or produces, or needs input, keeping back less than a
        // unit.
        #expect(progress.consumed > 0 || count > 0 || (progress.status == .needsInput && end - offset < Decoder.maximumUnitByteCount))
    }
}

/// Random streams (0–400 bytes, some biased to zeros or ones) for decoders' hostile-input tests: decoding each, whole
/// and a byte at a time, with a stated size, ends or throws `BytesError`, never hangs or crashes.
func stuffItRandomStreams(seed: UInt64, count: Int = 300) -> [[UInt8]] {
    var rng = SplitMix64(seed: seed)
    return (0..<count).map { index in
        let length = Int(rng.next() % 400)
        return (0..<length).map { _ in
            let byte = UInt8(truncatingIfNeeded: rng.next())
            return index % 3 == 0 ? byte & 0x0F : index % 3 == 1 ? byte | 0xF0 : byte
        }
    }
}

/// Decodes every random stream with `decoder` (reset by `reset` with a size of 5,000), whole and in single bytes.
func stuffItCheckRandomStreams<Decoder: ByteTransform & ~Copyable>(
    seed: UInt64, with decoder: inout Decoder, reset: (inout Decoder, Int) -> Void
) where Decoder.Failure == BytesError {
    for stream in stuffItRandomStreams(seed: seed) {
        for chunk in [Int.max, 1] {
            reset(&decoder, 5000)
            if let decoded = try? stuffItClassicDecode(stream, chunk: chunk, room: 333, with: &decoder) {
                #expect(decoded.count <= 5000)
            }
        }
    }
}

/// The stuffit-samples set's classic archives (plain or in MacBinary) and their forks by method.
enum StuffItClassicCorpus {
    static let directory = TestData.directory(set: "stuffit-samples")

    static var available: Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: "StuffIt-Go").path(percentEncoded: false))
    }

    typealias Fork = (name: String, fork: StuffItTestFork, packed: [UInt8])

    /// Forks no reader decodes: encrypted without the method's 0x80 (StuffIt 1's "new DES", methods 19 and 24), and one
    /// whose CRC `unar` fails too.
    static let unreadable: Set<String> = [
        "StuffIt-Go/v1-lzm-newde-password123.sit rsrc", "StuffIt-Go/v1-lzm-newde-password123.sit data", "StuffIt-Go/v1-huffman.sit rsrc",
    ]

    /// Every unencrypted fork with `method` (the low 4 bits) in `paths`, or in every file of the set.
    static func forks(method: Int, in paths: [String]? = nil) throws -> [Fork] {
        let files = try paths ?? FileManager.default.subpathsOfDirectory(atPath: directory.path(percentEncoded: false)).sorted()
        var forks: [Fork] = []
        for path in files {
            guard let data = FileManager.default.contents(atPath: directory.appending(path: path).path(percentEncoded: false)) else { continue }
            let bytes = [UInt8](data)
            for fork in StuffItTestFork.classicForks(inFile: bytes) ?? [] where fork.method == method && !fork.encrypted {
                let name = "\(path) \(fork.fork)"
                if !unreadable.contains(name) { forks.append((name, fork, Array(bytes[fork.range]))) }
            }
        }
        return forks
    }

    /// Decodes each fork with `decoder` (`reset` starting each) and checks its size and CRC-16/ARC.
    static func check<Decoder: ByteTransform & ~Copyable>(
        _ forks: [Fork], chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true, with decoder: inout Decoder,
        reset: (inout Decoder, StuffItTestFork) -> Void
    ) where Decoder.Failure == BytesError {
        for (name, fork, packed) in forks {
            reset(&decoder, fork)
            do {
                let decoded = try stuffItClassicDecode(packed, chunk: chunk, room: room, finishes: finishes, with: &decoder)
                #expect(decoded.count == fork.size, "\(name): \(decoded.count) bytes, not \(fork.size)")
                #expect(CRC16ARC.checksum(decoded.span) == fork.crc, "\(name): CRC")
            } catch {
                Issue.record("\(name): \(error)")
            }
        }
    }
}

/// Method 2 (Compress): `LZWDecoder` without a header, 14 bits, block mode.
@Suite struct StuffItCompressDecoderTests {
    static func reset(_ decoder: inout LZWDecoder, _ fork: StuffItTestFork) {
        decoder.reset(maximumBits: 14, blockMode: true, decodedSize: fork.size)
    }

    /// A `.Z` stream's codes, its 3-byte header dropped: a headerless stream with its parameters.
    static let sample: (stream: [UInt8], data: [UInt8]) = {
        var rng = SplitMix64(seed: 0x5172_0002)
        var data: [UInt8] = []
        while data.count < 60000 {
            let run = Int(rng.next() % 40) + 1
            let byte = UInt8(truncatingIfNeeded: rng.next() % 6 + 0x61)
            data += [UInt8](repeating: byte, count: run % 7 + 1)
            if rng.next() % 4 == 0 { data += Array("stuffit".utf8) }
        }
        return (lzwCompress(data, maximumBits: 14), data)
    }()

    @Test func headerless() throws {
        var decoder = LZWDecoder()
        for (chunk, room) in [(Int.max, 1 << 16), (1, 7), (7, 1000), (1000, 1)] {
            // Without a size, the input's end ends it (`.finish`); with one, the size does.
            decoder.reset(maximumBits: 14, blockMode: true)
            #expect(try stuffItClassicDecode(Self.sample.stream, chunk: chunk, room: room, with: &decoder) == Self.sample.data)
            decoder.reset(maximumBits: 14, blockMode: true, decodedSize: Self.sample.data.count)
            #expect(try stuffItClassicDecode(Self.sample.stream, chunk: chunk, room: room, with: &decoder) == Self.sample.data)
            decoder.reset()
            #expect(try stuffItClassicDecode(Self.sample.stream, chunk: chunk, room: room, finishes: false, with: &decoder) == Self.sample.data)
        }
    }

    /// An empty stream is an empty fork.
    @Test func empty() throws {
        var decoder = LZWDecoder()
        decoder.reset(maximumBits: 14, blockMode: true)
        #expect(try stuffItClassicDecode([], with: &decoder) == [])
        decoder.reset(maximumBits: 14, blockMode: true, decodedSize: 0)
        #expect(try stuffItClassicDecode([], finishes: false, with: &decoder) == [])
    }

    /// Cut anywhere, the stream decodes a prefix of the data without a size (LZW can't tell a cut from an end), and is
    /// cut short with one; a code past the table throws.
    @Test func truncatedAndMalformed() throws {
        var decoder = LZWDecoder()
        for cut in stride(from: 0, to: 3000, by: 7) {
            decoder.reset(maximumBits: 14, blockMode: true)
            let decoded = try stuffItClassicDecode(Array(Self.sample.stream[..<cut]), with: &decoder)
            #expect(Self.sample.data.starts(with: decoded))
            decoder.reset(maximumBits: 14, blockMode: true, decodedSize: Self.sample.data.count)
            #expect(throws: BytesError.insufficientData) { _ = try stuffItClassicDecode(Array(Self.sample.stream[..<cut]), with: &decoder) }
            decoder.reset()
            #expect(throws: BytesError.insufficientData) {
                _ = try stuffItClassicDecode(Array(Self.sample.stream[..<cut]), chunk: 5, finishes: false, with: &decoder)
            }
        }
        // The first code 300 (9 bits, low first): not a byte.
        decoder.reset(maximumBits: 14, blockMode: true)
        #expect(throws: BytesError.invalidValue) { _ = try stuffItClassicDecode([0x2C, 0x01], with: &decoder) }
    }

    @Test(.timeLimit(.minutes(1))) func randomInput() {
        var decoder = LZWDecoder()
        stuffItCheckRandomStreams(seed: 0x5113_0102, with: &decoder) { $0.reset(maximumBits: 14, blockMode: true, decodedSize: $1) }
    }

    @Test(.enabled(if: StuffItClassicCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func samples() throws {
        let forks = try StuffItClassicCorpus.forks(method: 2, in: ["StuffIt-Go/v1-lzw-fast.sit"])
        #expect(!forks.isEmpty)
        var decoder = LZWDecoder()
        StuffItClassicCorpus.check(forks, with: &decoder, reset: Self.reset)
        StuffItClassicCorpus.check(forks, chunk: 7, room: 1000, finishes: false, with: &decoder, reset: Self.reset)
    }
}

@Suite(.bulk) struct StuffItCompressBulkTests {
    /// Every method-2 fork of every classic archive in the set, plain or in MacBinary, whole and in odd pieces.
    @Test(.enabled(if: StuffItClassicCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func allForks() throws {
        let forks = try StuffItClassicCorpus.forks(method: 2)
        #expect(forks.count >= 80)
        var decoder = LZWDecoder()
        StuffItClassicCorpus.check(forks, with: &decoder, reset: StuffItCompressDecoderTests.reset)
        StuffItClassicCorpus.check(forks, chunk: 997, room: 4093, with: &decoder, reset: StuffItCompressDecoderTests.reset)
    }
}

/// compress(1)'s LZW in block mode, without a header: codes low bit first, widening when the next entry needs it, the
/// rest of an 8-code group padding at each widening (as compress writes), no clears.
func lzwCompress(_ data: [UInt8], maximumBits: Int) -> [UInt8] {
    var table: [[UInt8]: Int] = [:]
    var next = 257
    var bits = 9
    var out: [UInt8] = []
    var accumulator = 0
    var count = 0
    var groupCodes = 0
    func emit(_ code: Int) {
        accumulator |= code << count
        count += bits
        while count >= 8 {
            out.append(UInt8(truncatingIfNeeded: accumulator))
            accumulator >>= 8
            count -= 8
        }
        groupCodes += 1
    }
    var current: [UInt8] = []
    for byte in data {
        let extended = current + [byte]
        if current.isEmpty || table[extended] != nil {
            current = extended
            continue
        }
        emit(current.count == 1 ? Int(current[0]) : table[current]!)
        if next < 1 << maximumBits {
            table[extended] = next
            next += 1
            if next > (1 << bits) && bits < maximumBits {
                // Pad the group: compress writes whole groups of `bits` bytes.
                while groupCodes % 8 != 0 { emit(0) }
                groupCodes = 0
                bits += 1
            }
        }
        current = [byte]
    }
    if !current.isEmpty { emit(current.count == 1 ? Int(current[0]) : table[current]!) }
    if count > 0 { out.append(UInt8(truncatingIfNeeded: accumulator)) }
    return out
}
