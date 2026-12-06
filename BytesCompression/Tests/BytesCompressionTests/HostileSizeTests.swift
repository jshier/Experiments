import Bytes
import BytesCompression
import BytesCompressionAsync
import Testing

/// Streams whose sizes are forged: a corrupt block that would write past its maximum, a content size the input can't
/// expand to, an index whose sizes add up past `Int.max`. Each is refused (corrupt, or input that ended),
/// with nothing written past what a valid stream could write (review 2026-12-05).
@Suite struct HostileSizeTests {
    // MARK: Zstandard

    /// A 37-byte frame: a 16-byte raw block, then a 9-byte compressed block claiming 98,047 sequences, every field
    /// RLE-coded (literal length 0, a repeat offset, match length code 52: 65 K+ bytes each). A block's output is at
    /// most 128 KiB; these sequences would write 6.4 GB.
    static let runawayBlock: [UInt8] = [
        0x28, 0xB5, 0x2F, 0xFD, // magic
        0x00, // descriptor: no single segment, no checksum, no content size
        0x50, // window: log 20
        0x80, 0x00, 0x00, // raw block, 16 bytes, not last
        1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
        0x4D, 0x00, 0x00, // compressed block, 9 bytes, last
        0x00, // literals: raw, 0 bytes
        0xFF, 0xFF, 0xFF, // 98,047 sequences
        0x54, // modes: RLE, RLE, RLE
        0x00, 0x00, 0x34, // literal length code 0, offset code 0, match length code 52
        0x01, // the bitstream: an end marker only
    ]

    /// One-shot decoding into a large buffer: corrupt, and nothing written past the block's maximum and the wild
    /// copies' overrun (it wrote the whole buffer).
    @Test func zstdRunawayBlockStopsAtTheBlockMaximum() {
        let capacity = 4 << 20
        var output = [UInt8](repeating: 0, count: capacity)
        var decoder = ZstdDecoder()
        var failure: BytesError?
        output.withUnsafeMutableBytes { raw in
            // Unsafe: a span over the array's own bytes, finalized before the closure returns.
            var span = unsafe OutputRawSpan(buffer: raw, initializedCount: 0)
            do throws(BytesError) {
                _ = try decoder.decompressAll(Self.runawayBlock.span.bytes, into: &span)
            } catch {
                failure = error
            }
            _ = unsafe span.finalize(for: raw)
        }
        #expect(failure == .invalidValue)
        let reach = 16 + (128 << 10) + 32
        #expect(output[reach...].allSatisfy { $0 == 0 })
    }

    /// `Decompressor` reports it as corrupt, not as past its limit after growing its buffer to it.
    @Test func zstdRunawayBlockIsCorruptForDecompressor() throws {
        var decompressor = try Decompressor(for: .zstd())
        #expect(throws: BytesError.invalidValue) { _ = try decompressor.decompressAll(Self.runawayBlock.span.bytes, maximumSize: 64 << 20) }
    }

    /// A frame claiming 2^40 bytes of content, with one empty raw block: more than 18 bytes can expand to: input that
    /// ended (a cut frame looks the same), not a call for more room.
    @Test func zstdImpossibleContentSizeIsShortInput() throws {
        let claim: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD, 0xC0, 0x50]
            + (0..<8).map { UInt8(truncatingIfNeeded: (1 << 40) >> (8 * $0)) } + [0x01, 0x00, 0x00]
        var decompressor = try Decompressor(for: .zstd())
        #expect(throws: BytesError.insufficientData) { _ = try decompressor.decompressAll(claim.span.bytes, maximumSize: 64 << 20) }
        var decoder = ZstdDecoder()
        var output = [UInt8](repeating: 0, count: 1 << 16)
        #expect(throws: BytesError.insufficientData) {
            _ = try output.withOutputRawSpan { span throws(BytesError) in try decoder.decompressAll(claim.span.bytes, into: &span) }
        }
    }

    // MARK: xz

    static func crc(_ bytes: [UInt8]) -> [UInt8] {
        let value = CRC32.checksum(bytes.span.bytes)
        return (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    static func varint(_ value: UInt64) -> [UInt8] {
        var value = value
        var bytes: [UInt8] = []
        repeat {
            bytes.append(UInt8(value & 0x7F) | (value > 0x7F ? 0x80 : 0))
            value >>= 7
        } while value != 0
        return bytes
    }

    /// A `.xz` stream of `blocks` one-byte blocks (check: none) whose index claims each decodes to `claimed` bytes;
    /// every CRC right.
    static func forgedXZ(blocks: Int, claimed: UInt64) -> [UInt8] {
        let flags: [UInt8] = [0, 0]
        var file: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00] + flags + crc(flags)
        // Block header: its size (12 / 4 - 1), flags, LZMA2's ID, properties size, dictionary byte, padding, CRC.
        let fields: [UInt8] = [2, 0x00, 0x21, 0x01, 0x00, 0, 0, 0]
        let header = fields + crc(fields)
        // LZMA2: an uncompressed chunk with a dictionary reset, 1 byte, then the end marker.
        let data: [UInt8] = [0x01, 0x00, 0x00, 0x41, 0x00]
        let unpadded = header.count + data.count
        for _ in 0..<blocks {
            file += header + data + [UInt8](repeating: 0, count: (4 - unpadded % 4) % 4)
        }
        var index: [UInt8] = [0x00] + varint(UInt64(blocks))
        for _ in 0..<blocks {
            index += varint(UInt64(unpadded)) + varint(claimed)
        }
        index += [UInt8](repeating: 0, count: (4 - index.count % 4) % 4)
        index += crc(index)
        file += index
        let backward = UInt32(index.count / 4 - 1)
        let footerFields: [UInt8] = (0..<4).map { UInt8(truncatingIfNeeded: backward >> (8 * $0)) } + flags
        return file + crc(footerFields) + footerFields + [0x59, 0x5A]
    }

    /// Sizes that add up past `Int.max`, in one stream (five records at `Int.max / 4`) and across streams (four
    /// streams of two records at `Int.max / 8`): no parallel plan, and no trap (the plan's sum trapped).
    @Test(arguments: [1, 5])
    func xzIndexSizesPastIntMax(streams: Int) throws {
        let stream = streams == 1
            ? Self.forgedXZ(blocks: 5, claimed: UInt64(Int.max / 4))
            : Array([[UInt8]](repeating: Self.forgedXZ(blocks: 2, claimed: UInt64(Int.max / 8)), count: streams).joined())
        #expect(ParallelStreamSourceTests.parallel(stream, .xz()) == nil)
        var decompressor = try Decompressor(for: .xz())
        #expect(throws: BytesError.self) { _ = try decompressor.decompressAll(stream.span.bytes, maximumSize: 1 << 20) }
    }
}
