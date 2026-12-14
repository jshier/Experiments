import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTesting
import BytesTestSupport
import CLZMA
import Testing

/// The headers and trailers read with Bytes' readers: xz's stream and block headers, index, and footer, and LZMA2's
/// chunk headers; gzip's header; Zstandard's frame and block headers and checksum; Apple's block headers (LZFSE, LZ4);
/// the LZ4 frame's descriptor; bzip2's stream header. Every cut of a valid stream reads as truncated (whole, and
/// streamed with the end given), never as corrupt; every split of it into two calls decodes. The fast set cuts and
/// splits around the headers and trailers (and every 37th byte between); the bulk set does every byte.
@Suite struct HeaderCutTests {
    enum Kind: String, CaseIterable, CustomTestStringConvertible {
        case gzipFields, xzBlocks, xzSHA256, zstdFrames, lzfse, appleLZ4, lz4Frame, bzip2
        var testDescription: String { rawValue }

        /// Every kind whose sample can be made here: Apple's frames only where Compression is (every kind on macOS).
        static let available = allCases.filter { AppleCompression.isAvailable || ($0 != .lzfse && $0 != .appleLZ4) }

        /// The format, a stream of it, what it decodes to, and the cuts that end a valid stream (between frames).
        func sample() throws -> (format: DecompressionFormat, stream: [UInt8], decoded: [UInt8], whole: Set<Int>) {
            let text = SampleBytes.text(3_000, seed: 51)
            switch self {
            case .gzipFields:
                return try (.deflate(.gzip), HeaderCutTests.gzip(text, HeaderCutTests.fullHeader), text, [])
            case .xzBlocks:
                return (.xz(), xzCompressBlocks(text, preset: 1, blockSize: 1_000, check: LZMA_CHECK_CRC32), text, [])
            case .xzSHA256:
                return (.xz(), xzCompress(text, preset: 6, check: LZMA_CHECK_SHA256), text, [])
            case .zstdFrames:
                // A skippable frame, a frame with a checksum, and one without.
                let skippable: [UInt8] = [0x5A, 0x2A, 0x4D, 0x18, 3, 0, 0, 0, 7, 8, 9]
                let checked = try HeaderCutTests.zstd(text, checksum: true)
                let plain = try HeaderCutTests.zstd(text, checksum: false)
                let whole: Set = [skippable.count, skippable.count + checked.count]
                return (.zstd(), skippable + checked + plain, text + text, whole)
            case .lzfse: return (.lzfse, appleEncode(text, .lzfse), text, [])
            case .appleLZ4: return (.lz4(framed: true), appleEncode(text, .lz4), text, [])
            case .lz4Frame:
                // Without the tool, an empty skippable frame.
                guard ReferenceTools.lz4 != nil else { return (.lz4Frame, [0x50, 0x2A, 0x4D, 0x18, 0, 0, 0, 0], [], []) }
                return try (.lz4Frame, ReferenceTools.lz4Frame(text, ["-B4", "-BD", "-BX", "--content-size"]), text, [])
            case .bzip2: return (.bzip2, bzip2Compress(text, level: 1), text, [])
            }
        }
    }

    /// Every field gzip's header has.
    static let fullHeader = GzipHeader(
        name: Array("notes.txt".utf8), comment: Array("a comment".utf8), modificationTime: 1_700_000_000, operatingSystem: 3,
        isText: true, extraField: [0x41, 0x70, 2, 0, 1, 2], hasHeaderCRC: true
    )

    static func gzip(_ data: [UInt8], _ header: GzipHeader) throws -> [UInt8] {
        var encoder = DeflateEncoder(gzipHeader: header, level: 6)
        var output = [UInt8](repeating: 0, count: encoder.maximumCompressedSize(forByteCount: data.count))
        let count = try output.withOutputRawSpan { span throws(BytesError) -> Int in
            try encoder.compressAll(data.span.bytes, into: &span)
            return span.byteCount
        }
        return Array(output.prefix(count))
    }

    static func zstd(_ data: [UInt8], checksum: Bool) throws -> [UInt8] {
        var encoder = ZstdEncoder(level: 3, checksum: checksum)
        var output = [UInt8](repeating: 0, count: ZstdEncoder.maximumCompressedSize(forByteCount: data.count))
        let count = try output.withOutputRawSpan { span throws(BytesError) -> Int in
            try encoder.compressAll(data.span.bytes, into: &span)
            return span.byteCount
        }
        return Array(output.prefix(count))
    }

    /// The fast set's positions: the first and last 80 bytes, and every 37th between.
    static func positions(_ count: Int, every: Bool) -> [Int] {
        if every { return Array(1..<count) }
        return (1..<count).filter { $0 < 80 || $0 > count - 80 || $0 % 37 == 0 }
    }

    /// Decodes `stream` in two calls, split at `split`, through `Decompressor.transform`.
    static func split(_ stream: [UInt8], _ format: DecompressionFormat, at split: Int) throws(BytesError) -> [UInt8] {
        var decompressor = try Decompressor(for: format)
        var room = [UInt8](repeating: 0, count: 64 << 10)
        var output: [UInt8] = []
        var consumed = 0
        for (end, flush) in [(split, TransformFlush.none), (stream.count, .finish)] {
            while true {
                let progress = try room.withOutputRawSpan { span throws(BytesError) -> TransformProgress in
                    try decompressor.transform(stream.span.bytes.extracting(consumed..<end), into: &span, flush: flush)
                }
                output += room.prefix(progress.produced)
                consumed += progress.consumed
                if progress.status == .needsOutput { continue }
                if progress.status == .finished { return output }
                break
            }
        }
        throw .insufficientData // `.finish` never asks for more.
    }

    /// Every cut reads as truncated, whole and streamed; every split decodes.
    static func checkCutsAndSplits(_ kind: Kind, every: Bool) throws {
        let (format, stream, decoded, whole) = try kind.sample()
        #expect(StreamingUnitTests.decodeAll(stream, format) == nil)
        for cut in positions(stream.count, every: every) {
            let prefix = Array(stream.prefix(cut))
            let expected: BytesError? = whole.contains(cut) ? nil : .insufficientData
            #expect(StreamingUnitTests.decodeAll(prefix, format) == expected, "\(kind): cut at \(cut) of \(stream.count)")
            let streamed = StreamingUnitTests.trickle(prefix, format, step: cut)
            #expect(streamed.error == expected, "\(kind): streamed, cut at \(cut) of \(stream.count)")
            #expect(decoded.starts(with: streamed.output), "\(kind): streamed, cut at \(cut)")
            #expect(try split(stream, format, at: cut) == decoded, "\(kind): split at \(cut) of \(stream.count)")
        }
    }

    @Test(arguments: Kind.available)
    func cutsAndSplits(_ kind: Kind) throws {
        try Self.checkCutsAndSplits(kind, every: false)
    }

    /// A byte at a time: each header arrives in pieces.
    @Test(arguments: Kind.available)
    func trickled(_ kind: Kind) throws {
        let (format, stream, decoded, _) = try kind.sample()
        let result = StreamingUnitTests.trickle(stream, format)
        #expect(result.error == nil)
        #expect(result.output == decoded)
    }

    /// Damage to xz's stream header, first block header, or footer reads as damage (or an unsupported field), never as
    /// truncation; damage to the index throws too (`mismatch` for records that disagree with the blocks; a changed
    /// indicator or a number's continuation bit can read as more to come), the same whole and streamed.
    @Test func damagedXZHeadersAndIndex() throws {
        let (format, stream, _, _) = try Kind.xzBlocks.sample()
        let headers = Array(0..<24) + Array((stream.count - 12)..<stream.count)
        let index = Array((stream.count - 64)..<(stream.count - 12))
        let damage: Set<BytesError> = [.invalidValue, .checksumMismatch, .unsupported]
        for position in headers + index {
            for bit in [0, 7] {
                var damaged = stream
                damaged[position] ^= UInt8(1 << bit)
                let whole = try #require(StreamingUnitTests.decodeAll(damaged, format), "byte \(position) bit \(bit)")
                let streamed = try #require(StreamingUnitTests.trickle(damaged, format, step: 7).error, "byte \(position) bit \(bit)")
                #expect(whole == streamed, "byte \(position) bit \(bit)")
                if headers.contains(position) {
                    #expect(damage.contains(whole), "byte \(position) bit \(bit): \(whole)")
                }
            }
        }
    }

    // MARK: gzip's header

    /// The header's bytes, as the encoder writes them.
    static func headerBytes(_ header: GzipHeader) throws -> [UInt8] {
        try Array(gzip([], header).prefix(header.encodedByteCount))
    }

    @Test func gzipHeaderParses() throws {
        let bytes = try Self.headerBytes(Self.fullHeader)
        let (header, count) = try GzipHeader.parse(bytes.span.bytes)
        #expect(header == Self.fullHeader)
        #expect(count == bytes.count)
        // Every cut is too short.
        for cut in 0..<bytes.count {
            let part = Array(bytes.prefix(cut))
            #expect(throws: BytesError.insufficientData, "cut at \(cut)") { _ = try GzipHeader.parse(part.span.bytes) }
        }
        // The default header: the fixed 10 bytes only.
        let plain = try Self.headerBytes(GzipHeader())
        #expect(plain.count == 10)
        #expect(try GzipHeader.parse(plain.span.bytes) == (GzipHeader(), 10))
    }

    /// A wrong magic byte reads as another format, as soon as it's there; reserved flags as unsupported, as soon as the
    /// flags are there (truncated or not); a header CRC that doesn't match as a mismatch.
    @Test func gzipHeaderRefusals() throws {
        let bytes = try Self.headerBytes(Self.fullHeader)
        for index in 0..<3 {
            var damaged = bytes
            damaged[index] ^= 0x10
            for cut in (index + 1)...damaged.count {
                let part = Array(damaged.prefix(cut))
                #expect(throws: BytesError.invalidValue, "byte \(index), cut at \(cut)") { _ = try GzipHeader.parse(part.span.bytes) }
                #expect(StreamingUnitTests.trickle(part, .deflate(.gzip), step: cut).error == .invalidValue)
            }
        }
        for bit in 5...7 {
            var damaged = bytes
            damaged[3] |= UInt8(1 << bit)
            for cut in 4...damaged.count {
                let part = Array(damaged.prefix(cut))
                #expect(throws: BytesError.unsupported, "bit \(bit), cut at \(cut)") { _ = try GzipHeader.parse(part.span.bytes) }
                #expect(StreamingUnitTests.trickle(part, .deflate(.gzip), step: cut).error == .unsupported)
            }
        }
        for offset in [1, 2] {
            var damaged = bytes
            damaged[bytes.count - offset] ^= 1
            #expect(throws: BytesError.checksumMismatch) { _ = try GzipHeader.parse(damaged.span.bytes) }
            let stream = try Self.gzip([1, 2, 3], Self.fullHeader)
            var damagedStream = stream
            damagedStream[bytes.count - offset] ^= 1
            #expect(StreamingUnitTests.decodeAll(damagedStream, .deflate(.gzip)) == .checksumMismatch)
            #expect(StreamingUnitTests.trickle(damagedStream, .deflate(.gzip)).error == .checksumMismatch)
        }
    }

    // MARK: Zstandard

    /// A wrong first byte is refused from the first byte on, either magic's; a skippable frame's low nibble is free.
    @Test func zstdMagicPrefixes() throws {
        let frame = try Self.zstd([1, 2, 3], checksum: true)
        for cut in 1...4 {
            #expect(StreamingUnitTests.trickle(Array(frame.prefix(cut)), .zstd(), step: cut).error == .insufficientData)
            var damaged = frame
            damaged[cut - 1] ^= 0x40
            #expect(StreamingUnitTests.trickle(Array(damaged.prefix(cut)), .zstd(), step: cut).error == .invalidValue, "byte \(cut - 1)")
            #expect(StreamingUnitTests.trickle(damaged, .zstd(), step: 1).error == .invalidValue, "byte \(cut - 1), trickled")
        }
        for nibble: UInt8 in [0, 7, 15] {
            let skippable: [UInt8] = [0x50 | nibble, 0x2A, 0x4D, 0x18, 1, 0, 0, 0, 9]
            #expect(StreamingUnitTests.trickle(skippable + frame, .zstd()).output == [1, 2, 3])
        }
    }
}

/// Every cut and split, and every byte of the trickled streams.
@Suite(.bulk) struct HeaderCutBulkTests {
    @Test(arguments: HeaderCutTests.Kind.available)
    func everyCutAndSplit(_ kind: HeaderCutTests.Kind) throws {
        try HeaderCutTests.checkCutsAndSplits(kind, every: true)
    }
}
