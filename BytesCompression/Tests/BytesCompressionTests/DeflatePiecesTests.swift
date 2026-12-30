//
//  DeflatePiecesTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTestSupport
import Testing

struct DeflatePiecesTests {
    /// Text of few words, so that matches reach far back, with noise between.
    private static let data: [UInt8] = {
        var generator = SplitMix64(seed: 4)
        let words = (0..<300).map { _ in (0..<Int(generator.next(upperBound: UInt64(12)) + 2)).map { _ in UInt8(97 + generator.next(upperBound: UInt64(26))) } }
        var data: [UInt8] = []
        while data.count < 300_000 {
            data += words[Int(generator.next(upperBound: UInt64(300)))]
            if generator.next(upperBound: UInt64(40)) == 0 { data += (0..<20).map { _ in UInt8(truncatingIfNeeded: generator.next()) } }
        }
        return data
    }()

    private static func inflate(_ stream: [UInt8], byteCount: Int) throws -> [UInt8] {
        var decoder = DeflateDecoder(format: .raw)
        var output = [UInt8](repeating: 0, count: byteCount)
        let progress = try output.withOutputRawSpan { span throws(BytesError) in try decoder.decompress(stream.span.bytes, into: &span) }
        #expect(progress.status == .finished && progress.consumed == stream.count && progress.produced == byteCount)
        return output
    }

    /// Pieces made in any order are one stream, and those that know what's before them are smaller.
    @Test(arguments: [0, 1, 3, 6, 9]) func piecesAreAStream(level: Int) throws {
        var encoder = DeflatePieceEncoder(level: level)
        var sizes: [Int] = []
        for history in [0, 1000, 32768] {
            let bounds = [0, 1, 70_000, 70_000, 150_000, 299_990, Self.data.count]
            var pieces = [[UInt8]](repeating: [], count: bounds.count - 1)
            for index in pieces.indices.reversed() {
                let start = max(0, bounds[index] - history), buffer = Array(Self.data[start..<bounds[index + 1]])
                let most = DeflatePieceEncoder.maximumCompressedSize(forByteCount: bounds[index + 1] - bounds[index])
                var piece = [UInt8](repeating: 0, count: most)
                let count = try piece.withOutputRawSpan { span throws(BytesError) in
                    try encoder.compress(buffer.span.bytes, from: bounds[index] - start, isLast: index == pieces.count - 1, into: &span)
                    return span.byteCount
                }
                pieces[index] = Array(piece.prefix(count))
            }
            let stream = Array(pieces.joined())
            #expect(try Self.inflate(stream, byteCount: Self.data.count) == Self.data)
            sizes.append(stream.count)
        }
        if level > 0 { #expect(sizes[2] < sizes[0]) }
    }

    @Test func tooLittleRoom() {
        var encoder = DeflatePieceEncoder(level: 6)
        var output = [UInt8](repeating: 0, count: 100)
        #expect(throws: BytesError.insufficientCapacity) {
            try output.withOutputRawSpan { span throws(BytesError) in try encoder.compress(Self.data.span.bytes, from: 0, isLast: true, into: &span) }
        }
    }

    /// A block of literals written with a code's words is one that decodes, whatever the symbols and the longest code.
    @Test(arguments: [9, 10, 15]) func blockCodes(maximumLength: Int) throws {
        var generator = SplitMix64(seed: 6)
        for kinds in [1, 2, 3, 30, 256] {
            let bytes = (0..<5000).map { _ in UInt8(min(generator.next(upperBound: UInt64(kinds)), generator.next(upperBound: UInt64(kinds)))) }
            var counts = [UInt32](repeating: 0, count: 286), lengths = [UInt8](repeating: 0, count: 286), distances = [UInt8](repeating: 0, count: 30)
            for byte in bytes { counts[Int(byte)] += 1 }
            counts[256] = 1
            do {
                var span = lengths.mutableSpan
                DeflateBlockCode.codeLengths(counts.span, maximumLength: maximumLength, into: &span)
            }
            #expect(lengths.max()! <= maximumLength && zip(counts, lengths).allSatisfy { $0 == 0 || $1 > 0 })
            (distances[0], distances[1]) = (1, 1)
            let code = DeflateBlockCode(literalLengths: lengths.span, distanceLengths: distances.span)
            var stream = [UInt8](repeating: 0, count: 5000 * 2 + DeflateBlockCode.maximumHeaderByteCount + 64)
            let count: Int = {
                var span = stream.mutableSpan
                var writer = BitWriter(span.mutableBytes)
                code.writeHeader(isFinal: true, to: &writer)
                for byte in bytes {
                    writer.add(UInt64(code.literalCodewords[Int(byte)]), bitCount: Int(code.literalLengths[Int(byte)]))
                    writer.flush()
                }
                writer.add(UInt64(code.literalCodewords[256]), bitCount: Int(code.literalLengths[256]))
                writer.alignToByte()
                writer.flush()
                return writer.byteOffset
            }()
            #expect(try Self.inflate(Array(stream.prefix(count)), byteCount: bytes.count) == bytes)
        }
    }
}
