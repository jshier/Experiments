import Bytes
import BytesCompression
import Testing

/// Frames' headers read without decoding (RFC 8878, lz4's frame format), and nothing said of what isn't one.
struct FrameHeadersTests {
    @Test func zstandard() {
        func read(_ bytes: [UInt8]) -> FrameHeaders.Zstandard? { FrameHeaders.zstandard(bytes.span.bytes) }
        // A window descriptor: 2^(10 + 11), and 2^(10 + 17) as `zstd --long=27` writes it.
        #expect(read([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x58, 0xAC]) == .frame(windowSize: 2 << 20))
        #expect(read([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x88]) == .frame(windowSize: 128 << 20))
        // One segment: its content size, a byte.
        #expect(read([0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x05]) == .frame(windowSize: 5))
        #expect(read([0x5A, 0x2A, 0x4D, 0x18, 4, 0, 0, 0]) == .skippable(byteCount: 12))
        #expect(read([0x5A, 0x2A, 0x4D, 0x18, 0xFF, 0xFF, 0xFF, 0xFF]) == .skippable(byteCount: 8 + 0xFFFF_FFFF))
        for bytes in [[], [0x28], [0x28, 0xB5, 0x2F, 0xFD], [0x28, 0xB5, 0x2F, 0xFD, 0x00], [1, 2, 3, 4, 5, 6]] as [[UInt8]] { #expect(read(bytes) == nil) }
    }

    @Test func lz4() {
        // 7-Zip-zstd's: 4 MiB, linked 64 KiB blocks, content checksum.
        let header: [UInt8] = [0x04, 0x22, 0x4D, 0x18, 0x4C, 0x40, 0, 0, 0x40, 0, 0, 0, 0, 0, 0xCB]
        #expect(FrameHeaders.lz4ContentSize(header.span.bytes) == 4 << 20)
        #expect(FrameHeaders.lz4ContentSize(header.span.bytes.extracting(0..<14)) == nil)
        var damaged = header
        damaged[8] = 0x41
        #expect(FrameHeaders.lz4ContentSize(damaged.span.bytes) == nil)
        #expect(FrameHeaders.lz4ContentSize(RawSpan()) == nil)
        #expect(FrameHeaders.maximumByteCount == 19)
    }
}
