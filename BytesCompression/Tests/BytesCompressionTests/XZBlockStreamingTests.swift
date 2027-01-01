import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import CLZMA
import Testing

/// One block of an `.xz` file decoded on its own through `XZDecoder`'s window (`reset(block:)`), as `UnorderedStreamSource`'s workers do: the same bytes and the same
/// errors as `LZMA2Decoder.decodeXZBlock`, which decodes it whole into its place.
@Suite struct XZBlockStreamingTests {
    static let checks: [lzma_check] = [LZMA_CHECK_NONE, LZMA_CHECK_CRC32, LZMA_CHECK_CRC64, LZMA_CHECK_SHA256]

    /// The blocks of `file`, each with its bytes.
    static func blocks(_ file: [UInt8]) throws -> [(location: XZBlockLocation, bytes: [UInt8])] {
        let located = XZBlockIndex.locate(fileSize: file.count) { offset, count, buffer in
            buffer = Array(file[offset..<(offset + count)])
            return true
        }
        return try #require(located).map { ($0, Array(file[$0.offset..<($0.offset + $0.storedSize)])) }
    }

    /// `bytes` decoded whole, as `block`.
    static func whole(_ bytes: [UInt8], as block: XZBlockLocation) -> Result<[UInt8], BytesError> {
        var decoder = LZMA2Decoder()
        var output = [UInt8](repeating: 0, count: block.uncompressedSize)
        do throws(BytesError) {
            var span = output.mutableBytes
            try span.withUnsafeMutableBytes { buffer throws(BytesError) in
                try decoder.decodeXZBlock(bytes.span.bytes, unpaddedSize: block.unpaddedSize, check: block.check, into: buffer)
            }
            return .success(output)
        } catch {
            return .failure(error)
        }
    }

    /// `bytes` decoded through the window, as `block`.
    static func streamed(_ bytes: [UInt8], as block: XZBlockLocation, outputChunk: Int = 65_536, split: [Int]? = nil, _ decoder: inout XZDecoder) -> Result<[UInt8], BytesError> {
        decoder.reset(block: block)
        return streamDecode(bytes, outputChunk: outputChunk, split: split) { input, output throws(BytesError) in try decoder.decompress(input, into: &output) }
            .flatMap { $0.consumed == bytes.count ? .success($0.output) : .failure(.mismatch) }
    }

    /// Every check, input given a byte at a time and in other pieces, output taken a byte at a time and in others, one decoder for every block.
    @Test(arguments: checks) func everySplit(check: lzma_check) throws {
        let text = SampleBytes.mixed(30_000, seed: 5)
        var decoder = XZDecoder()
        for (index, block) in try Self.blocks(xzCompressBlocks(text, preset: 1, blockSize: 11_000, check: check)).enumerated() {
            let expected = Array(text[(index * 11_000)..<min(text.count, (index + 1) * 11_000)])
            #expect(Self.whole(block.bytes, as: block.location) == .success(expected))
            for split in [nil, [1], [3, 1_000], [5_000]] as [[Int]?] {
                for chunk in [1, 333, 11_000, 65_536] {
                    #expect(Self.streamed(block.bytes, as: block.location, outputChunk: chunk, split: split, &decoder) == .success(expected), "\(split ?? []), \(chunk)")
                }
            }
            // The same block again, by `reset()`, and its end is final.
            decoder.reset()
            var output = [UInt8](repeating: 0, count: expected.count + 1)
            let progress = try output.withOutputRawSpan { span throws(BytesError) in
                try decoder.transform((block.bytes + [0, 1, 2, 3]).span.bytes, into: &span, flush: .none)
            }
            #expect(progress == TransformProgress(consumed: block.bytes.count, produced: expected.count, status: .finished))
            #expect(output.dropLast() == expected[...] && decoder.isFinished)
        }
    }

    /// Blocks of sizes around a small dictionary's and around its window's, with and without more room: what a window smaller than its block slides over is still found, and no
    /// window is larger than its block, or than its dictionary and room.
    @Test func sizesAroundTheWindow() throws {
        let dictionary = 64 << 10
        // Repeats at distances near the dictionary's size, across every slide.
        let large = SampleBytes.periodic(5 << 20, period: dictionary - 1, seed: 7)
        let minimum = dictionary + (2 << 20) + 64
        for size in [1, dictionary - 1, dictionary, dictionary + 1, minimum - 1, minimum, minimum + 1, 2 * minimum, large.count] {
            let data = Array(large[..<size])
            let block = try #require(Self.blocks(xzCompress(data, options: lzmaOptions(preset: 0, dictionary: UInt32(dictionary)))).first)
            for room in [0, 4 << 20] {
                var decoder = XZDecoder()
                decoder.windowRoomLimit = room
                #expect(Self.streamed(block.bytes, as: block.location, outputChunk: 1 << 20, split: [200_000], &decoder) == .success(data), "\(size), room \(room)")
                #expect(decoder.windowCapacity <= min(size + 63, minimum), "\(size), room \(room)")
            }
            let header = block.bytes.span.bytes
            // (Data that doesn't compress is stored, its dictionary sometimes the smallest.)
            #expect([4_096, dictionary].contains(XZDecoder.dictionarySize(ofBlock: header)))
        }
        #expect(XZDecoder.dictionarySize(ofBlock: RawSpan()) == nil)
    }

    /// Damaged at every byte, cut at every byte, and with an index that's wrong about it: the error decoding it whole has (and nothing where a changed byte isn't checked).
    @Test(arguments: checks) func sameErrors(check: lzma_check) throws {
        let text = SampleBytes.text(1_500, seed: 9) + SampleBytes.random(300)
        // Sizes in its header, and none (`xzCompress`).
        for file in [xzCompressBlocks(text, preset: 1, blockSize: 4_096, check: check), xzCompress(text, preset: 1, check: check)] {
            let (location, bytes) = try #require(Self.blocks(file).first)
            var decoder = XZDecoder()
            func agree(_ bytes: [UInt8], _ location: XZBlockLocation, _ name: String) {
                let whole = Self.whole(bytes, as: location), streamed = Self.streamed(bytes, as: location, &decoder)
                #expect(whole == streamed, "\(name): \(whole.error.map { "\($0)" } ?? "none"), \(streamed.error.map { "\($0)" } ?? "none")")
            }
            for index in bytes.indices {
                for change: UInt8 in [0x01, 0x80, 0xFF] {
                    var damaged = bytes
                    damaged[index] ^= change
                    agree(damaged, location, "byte \(index) ^ \(change)")
                }
                agree(Array(bytes[..<index]), location, "cut at \(index)")
            }
            for (name, change) in [
                ("4 stored bytes more", { $0.unpaddedSize += 4 }), ("1 fewer", { $0.unpaddedSize -= 1 }), ("1 byte more", { $0.uncompressedSize += 1 }),
                ("1 fewer", { $0.uncompressedSize -= 1 }), ("none", { $0.uncompressedSize = 0 }),
            ] as [(String, (inout XZBlockLocation) -> Void)] {
                var wrong = location
                change(&wrong)
                agree(bytes, wrong, name)
            }
        }
        // The index where a block was to be.
        var decoder = XZDecoder()
        let nothing = XZBlockLocation(offset: 0, unpaddedSize: 8, uncompressedSize: 0, check: .none)
        #expect(Self.streamed([0, 0, 0, 0, 0, 0, 0, 0], as: nothing, &decoder) == .failure(.mismatch))
        #expect(Self.whole([0, 0, 0, 0, 0, 0, 0, 0], as: nothing) == .failure(.mismatch))
    }

    /// A decoder goes from blocks to files and raw LZMA2 and back.
    @Test func afterOtherStreams() throws {
        let text = SampleBytes.mixed(20_000, seed: 6)
        let file = xzCompressBlocks(text, preset: 1, blockSize: 8_000, check: LZMA_CHECK_CRC64)
        let raw = lzmaRawCompress(text, filter: LZMAFilterID.lzma2, options: lzmaOptions(preset: 1))
        var decoder = XZDecoder()
        for _ in 0..<2 {
            for (index, block) in try Self.blocks(file).enumerated() {
                #expect(Self.streamed(block.bytes, as: block.location, &decoder) == .success(Array(text[(index * 8_000)..<min(text.count, (index + 1) * 8_000)])))
            }
            decoder.reset(sizeHint: text.count)
            #expect(streamXZ(file, outputChunk: 4_096, decoder: &decoder) == .success(text))
            decoder.reset(rawDictionarySize: 1 << 20, sizeHint: nil)
            #expect(streamXZ(raw, outputChunk: 4_096, decoder: &decoder) == .success(text))
        }
    }
}

private extension Result {
    var error: Failure? { if case let .failure(error) = self { error } else { nil } }
}
