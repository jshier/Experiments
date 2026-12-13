import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// lzip members built here: liblzma's raw LZMA (lc 3, lp 0, pb 2, with its end marker) between lzip's header and
/// trailer, so every field can be set; and the real tools' (`bsdtar --format raw --lzip`, `xz --format=lzip -d`).
enum Lzip {
    /// The dictionary size a header byte codes (as `xz`'s lzip decoder computes it).
    static func dictionarySize(_ byte: UInt8) -> Int {
        let exponent = Int(byte & 0x1F)
        return (1 << exponent) - (Int(byte >> 5) << (exponent - 4))
    }

    /// A member holding `data`: `version` 0 (a 12-byte trailer) or 1, the dictionary coded `dictionaryByte` (1 MiB).
    static func member(_ data: [UInt8], version: UInt8 = 1, dictionaryByte: UInt8 = 0x14, preset: UInt32 = 6) -> [UInt8] {
        let options = lzmaOptions(preset: preset, dictionary: UInt32(dictionarySize(dictionaryByte)), lc: 3, lp: 0, pb: 2)
        let lzma = lzma1Compress(data, options: options, marker: true)
        var member = Array("LZIP".utf8) + [version, dictionaryByte] + lzma
        member += littleEndian(UInt64(CRC32.checksum(data.span.bytes)), count: 4)
        member += littleEndian(UInt64(data.count), count: 8)
        if version > 0 { member += littleEndian(UInt64(member.count + 8), count: 8) }
        return member
    }

    static func littleEndian(_ value: UInt64, count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    static let bsdtar = ExternalTool.locate("bsdtar")
    static let xz = ExternalTool.locate("xz")

    /// `bsdtar --format raw --lzip` of `data` at `level`: one member. Through files: to standard output it pads with
    /// zeros to its block size.
    static func tool(_ data: [UInt8], level: Int) throws -> [UInt8] {
        let directory = try TemporaryDirectory(prefix: "Lzip")
        defer { directory.remove() }
        let input = directory.path("in.bin"), output = directory.path("out.lz")
        try Data(data).write(to: input)
        try ExternalTool.run(
            #require(bsdtar), ["--format", "raw", "--lzip", "--options", "lzip:compression-level=\(level)", "-cf", output.path, "in.bin"],
            in: directory.url
        )
        return try [UInt8](Data(contentsOf: output))
    }

    /// What `xz --format=lzip -d` makes of `stream`.
    static func xzDecode(_ stream: [UInt8]) throws -> [UInt8] {
        try ExternalTool.output(#require(xz), ["--format=lzip", "-d", "-c"], input: stream)
    }

    /// The whole stream through `Decompressor.transform` with `.finish`: the output, or the error.
    static func decode(_ stream: [UInt8]) -> Result<[UInt8], BytesError> {
        do throws(BytesError) {
            return try .success(StreamedDecoding.transformed(stream, .lzip, step: stream.count + 1, room: 1 << 20))
        } catch {
            return .failure(error)
        }
    }
}

/// lzip (`.lz`): members whole and in pieces, several in a row, both versions, what follows the last, the header's
/// and trailer's checks, every cut and every changed byte of a small file, and the window `Decompressor` shares with raw
/// LZMA and xz.
@Suite struct LzipDecoderTests {
    static let text = SampleBytes.text(100_000, seed: 31)
    static let mixed = StreamedSamples.mixed(80_000, seed: 32)

    /// One member, several, an empty one, version 0: every way a stream reaches the decoder.
    @Test func decodesEveryWay() throws {
        let one = Lzip.member(Self.text)
        try StreamedDecoding.checkAll(one, .lzip, expected: Self.text, "one member")
        let three = Lzip.member(Self.text) + Lzip.member([]) + Lzip.member(Self.mixed, preset: 1)
        try StreamedDecoding.checkAll(three, .lzip, expected: Self.text + Self.mixed, "three members")
        try StreamedDecoding.checkAll(Lzip.member([]), .lzip, expected: [], "empty")
        let old = Lzip.member(Self.mixed, version: 0) + Lzip.member(Self.text)
        try StreamedDecoding.checkAll(old, .lzip, expected: Self.mixed + Self.text, "version 0, then 1")
    }

    /// Input and output a byte at a time, and odd pieces.
    @Test func trickled() throws {
        let data = SampleBytes.text(5_000, seed: 33)
        let stream = Lzip.member(data) + Lzip.member(data, version: 0)
        #expect(try StreamedDecoding.transformed(stream, .lzip, step: 1, room: 1) == data + data)
        #expect(try StreamedDecoding.transformed(stream, .lzip, step: 7, room: 13) == data + data)
        #expect(try StreamedDecoding.staged(stream, .lzip, step: 3) == data + data)
    }

    /// What follows the last member: bytes that don't start `LZIP` (4 or more, or fewer at the end) end the data and
    /// are left, as `xz --format=lzip -d` leaves them (bsdtar's zero padding among them); `LZIP` starts a member,
    /// which a short header doesn't finish.
    @Test func whatFollowsTheLastMember() throws {
        let member = Lzip.member(Self.mixed)
        for trailing in [[0x55, 0x66, 0x77, 0x88, 0x99], Array("LZ".utf8), Array("LZI".utf8), [UInt8](repeating: 0, count: 10_240)] {
            #expect(try Lzip.decode(member + trailing).get() == Self.mixed, "\(trailing.prefix(5))")
            var chunks = ChunkedDecompressor()
            #expect(try StreamEndTests.decodeStaged(&chunks, member + trailing, .lzip, cuts: [member.count]) == Self.mixed)
            #expect(unsafe chunks.pendingInput.count == trailing.count)
        }
        for trailing in [Array("LZIP".utf8), Array("LZIP".utf8) + [1]] {
            #expect(throws: BytesError.insufficientData) { try Lzip.decode(member + trailing).get() }
        }
    }

    /// The header: versions past 1 are unsupported; dictionary sizes from 4 KiB to 512 MiB (a large one on a small
    /// member decodes, as raw LZMA's does: memory is touched only as the output reaches it), outside them invalid.
    @Test func header() throws {
        let data = SampleBytes.text(1_000, seed: 34)
        var member = Lzip.member(data)
        member[4] = 2
        #expect(throws: BytesError.unsupported) { try Lzip.decode(member).get() }
        for byte: UInt8 in [0x0C, 0x14, 0xF4, 0x1D] { // 4 KiB, 1 MiB, 1 MiB less 7/16, 512 MiB.
            member = Lzip.member(data)
            member[5] = byte
            #expect(try Lzip.decode(member).get() == data, "\(byte)")
        }
        for byte: UInt8 in [0x0B, 0x1E, 0x1F, 0x2C, 0xEC] { // 2 KiB, 1 GiB, 2 GiB, 4 KiB less 1/16, less 7/16.
            member = Lzip.member(data)
            member[5] = byte
            #expect(throws: BytesError.invalidValue, "\(byte)") { try Lzip.decode(member).get() }
        }
        // A dictionary over the decompressor's limit fails once the output needs it.
        let large = SampleBytes.random(600_000, seed: 35) // Past the 64 KiB limit and the window's 256 KiB of room.
        var limited = Decompressor(maximumDictionarySize: 64 << 10)
        try limited.reset(for: .lzip)
        var output = [UInt8](repeating: 0, count: large.count)
        #expect(throws: BytesError.limitExceeded) {
            try output.withOutputRawSpan { span throws(BytesError) in
                _ = try limited.transform(Lzip.member(large).span.bytes, into: &span, flush: .finish)
            }
        }
    }

    /// The trailer: its CRC-32, data size, and member size each checked.
    @Test func trailer() {
        let data = SampleBytes.text(1_000, seed: 36)
        let member = Lzip.member(data)
        let trailer = member.count - 20
        for (offset, error) in [(trailer, BytesError.checksumMismatch), (trailer + 4, .mismatch), (trailer + 12, .mismatch)] {
            var changed = member
            changed[offset] ^= 1
            #expect(throws: error, "\(offset - trailer)") { try Lzip.decode(changed).get() }
        }
        var old = Lzip.member(data, version: 0)
        old[old.count - 12] ^= 1
        #expect(throws: BytesError.checksumMismatch) { try Lzip.decode(old).get() }
    }

    /// Every prefix of two members: whole members (with up to 3 bytes of the next, too few to tell) decode, anything
    /// else is cut short.
    @Test func everyCut() throws {
        let first = SampleBytes.text(600, seed: 37), second = SampleBytes.mixed(400, seed: 38)
        let a = Lzip.member(first), b = Lzip.member(second)
        let stream = a + b
        for cut in 0...stream.count {
            let result = Lzip.decode(Array(stream[..<cut]))
            switch cut {
            case stream.count: #expect(try result.get() == first + second)
            case a.count..<(a.count + 4): #expect(try result.get() == first, "\(cut)")
            default: #expect(throws: BytesError.self, "\(cut)") { try result.get() }
            }
        }
    }

    /// Every byte of two members changed: each fails, or decodes what it held (the dictionary byte changed to another
    /// that's large enough), or decodes the first and leaves the rest as trailing bytes (as `xz` does): changed in the
    /// second member's magic, or the first's version changed to 0 (its trailer then read as 12 bytes, and the member
    /// size after them isn't `LZIP`).
    @Test func everyChangedByte() {
        let first = SampleBytes.text(300, seed: 39), second = SampleBytes.text(200, seed: 40)
        let a = Lzip.member(first), b = Lzip.member(second)
        let stream = a + b
        for index in stream.indices {
            for flip: UInt8 in [0x01, 0x5A] {
                var changed = stream
                changed[index] ^= flip
                guard case let .success(output) = Lzip.decode(changed) else { continue }
                let endsAfterFirst = (a.count..<(a.count + 4)).contains(index) || (index == 4 && flip == 0x01)
                #expect(output == first + second || (endsAfterFirst && output == first), "byte \(index) ^ \(flip)")
            }
        }
    }

    /// One `Decompressor` for raw LZMA, lzip, xz, and lzip again: the one window passes between them, and each stream
    /// decodes whole.
    @Test func sharesTheWindowWithLZMAAndXZ() throws {
        let lzmaProperties = try LZMAProperties(dictionarySize: 1 << 20)
        let raw = lzma1Compress(Self.mixed, options: lzmaOptions(preset: 6, dictionary: 1 << 20), marker: true)
        let streams: [(DecompressionFormat, [UInt8], [UInt8])] = [
            (.lzma(lzmaProperties), raw, Self.mixed), (.lzip, Lzip.member(Self.text), Self.text),
            (.xz(), xzCompress(Self.mixed, preset: 6), Self.mixed), (.lzip, Lzip.member(Self.mixed, preset: 1), Self.mixed),
        ]
        var decompressor = Decompressor()
        for (format, stream, expected) in streams {
            try decompressor.reset(for: format)
            var output = [UInt8](repeating: 0, count: expected.count + 64)
            let count = try output.withOutputRawSpan { span throws(BytesError) -> Int in
                _ = try decompressor.transform(stream.span.bytes, into: &span, flush: .finish)
                return span.byteCount
            }
            #expect(Array(output.prefix(count)) == expected, "\(format)")
        }
    }

    /// The real tools: bsdtar's members at two levels and of several sizes, alone and concatenated, decode to their
    /// data and to what `xz --format=lzip -d` makes of them.
    @Test(.enabled(if: Lzip.bsdtar != nil && Lzip.xz != nil, "bsdtar and xz"))
    func matchesTheTools() throws {
        var all: [UInt8] = [], allData: [UInt8] = []
        for (size, level) in [(0, 6), (1, 6), (1_000, 1), (300_000, 9)] {
            let data = SampleBytes.mixed(size, seed: UInt64(size))
            let stream = try Lzip.tool(data, level: level)
            #expect(try Lzip.decode(stream).get() == data, "\(size)")
            #expect(try Lzip.xzDecode(stream) == data, "\(size)")
            all += stream
            allData += data
        }
        #expect(try Lzip.decode(all).get() == allData)
        #expect(try Lzip.xzDecode(all) == allData)
    }
}
