//
//  ParallelTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import BytesImageTestSupport
import BytesTesting
import BytesTestSupport
import Testing

/// Decoding on several threads against decoding on one, which the other tests compare with the specification.
struct ParallelTests {
    /// An image's rows, enough for several threads: random filters, and bytes that compress to about two thirds.
    private static func rows(_ image: TestImage, isInterlaced: Bool = false) -> [UInt8] {
        var generator = SplitMix64(seed: UInt64(image.width * 31 + image.height))
        let passes = isInterlaced ? [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)] : [(0, 0, 1, 1)]
        // Eight bytes of 5 bits each, and some of them again.
        let noise = (0..<8192).map { _ in generator.next() & 0x1F1F_1F1F_1F1F_1F1F }.withUnsafeBytes { Array($0) }
        var rows: [UInt8] = []
        for (x, y, dx, dy) in passes where image.width > x {
            let byteCount = ((image.width - x + dx - 1) / dx * image.channels * image.depth + 7) / 8
            for _ in 0..<((image.height - y + dy - 1) / dy) {
                rows.append(UInt8(generator.next() % 5))
                let end = rows.count + byteCount
                while rows.count < end {
                    let word = Int(truncatingIfNeeded: generator.next() >> 1)
                    let count = min(end - rows.count, 24 + word & 63)
                    let start = word >> 8 % (rows.count + 1)
                    if word & 128 == 0, start + count <= rows.count {
                        rows.append(contentsOf: rows[max(start, rows.count - 30000 + start % 1000)...].prefix(count))
                    } else {
                        rows.append(contentsOf: noise[(word >> 8 % 60000)...].prefix(count))
                    }
                }
            }
        }
        return rows
    }

    private static func image(_ width: Int, _ height: Int, _ colorType: Int, _ depth: Int) -> TestImage {
        var generator = SplitMix64(seed: 1)
        var image = TestImage(width: 1, height: 1, colorType: colorType, depth: depth, using: &generator)
        (image.width, image.height) = (width, height)
        return image
    }

    private static func file(
        _ width: Int, _ height: Int, _ colorType: Int, _ depth: Int, isInterlaced: Bool = false, chunkSizes: [Int] = [], level: Int = 1
    ) -> [UInt8] {
        let image = image(width, height, colorType, depth)
        let data = TestImage.compressed(rows(image, isInterlaced: isInterlaced), level: level)
        return image.file(isInterlaced: isInterlaced, chunkSizes: chunkSizes, imageData: data)
    }

    // (Made once: that takes longer than decoding them.)
    private static let files: [(file: [UInt8], format: PixelFormat)] = [
        (file(700, 600, 2, 8), .rgba8),
        (file(500, 701, 6, 8, isInterlaced: true), .bgra8),
        (file(700, 900, 0, 16, chunkSizes: [Int](repeating: 8192, count: 200)), .native),
        (file(3001, 3999, 0, 1, isInterlaced: true), .native),
        (file(20000, 21, 2, 8, chunkSizes: [1, 0, 1, 5]), .native),
        (file(5, 60000, 6, 8), .rgb8),
        (file(900, 1501, 3, 8, level: 6), .rgba8),
    ]

    /// Files with one thing wrong each, and what they were made of.
    private static let (whole, damagedFiles): ([UInt8], [[UInt8]]) = {
        let image = Self.image(700, 600, 2, 8)
        let rows = Self.rows(image)
        let data = TestImage.compressed(rows)
        func rowsChanged(_ change: (inout [UInt8]) -> Void) -> [UInt8] {
            var rows = rows
            change(&rows)
            return image.file(imageData: TestImage.compressed(rows))
        }
        func dataChanged(_ change: (inout [UInt8]) -> Void) -> [UInt8] {
            var data = data
            change(&data)
            return image.file(imageData: data)
        }
        let whole = image.file(chunkSizes: [Int](repeating: 50000, count: 100), imageData: data)
        var files = [
            rowsChanged { $0[2101 * 400] = 5 }, // A filter that doesn't exist.
            rowsChanged { $0.removeLast(5000) }, // Rows missing.
            rowsChanged { $0 += [1, 2, 3] }, // More than the image.
            dataChanged { $0[$0.count - 1] ^= 1 }, // Adler-32.
            dataChanged { $0.removeLast(3) },
            dataChanged { $0 += [0, 0, 0] },
            dataChanged { $0[1] ^= 1 }, // zlib's header.
            dataChanged { data in for index in 0..<8 { data[data.count / 2 + index] ^= 0x55 } },
            Array(whole.prefix(whole.count * 3 / 4)),
        ]
        for place in [33 + 4 * 50012 + 1000, 33 + 50012 * 2 + 5, 33 + 50012 * 3 + 2] {
            // A chunk's data, type, and length.
            files.append(whole)
            files[files.count - 1][place] ^= 1
        }
        return (whole, files)
    }()

    /// What a decoder does with a file.
    private struct Outcome: Equatable {
        var error: BytesError?
        var rows = 0
        var pixels: [UInt8] = []
        var warnings: PNGInfo.Warnings = []
    }

    private static func outcome(_ file: [UInt8], as format: PixelFormat, with decoder: inout PNGDecoder) -> Outcome {
        var result = Outcome()
        do throws(BytesError) {
            let decoded = try decoded(file, as: format, with: &decoder, padding: 7)
            (result.pixels, result.warnings) = (decoded.pixels, decoded.info.warnings)
        } catch {
            result.error = error
        }
        result.rows = decoder.decodedRowCount
        return result
    }

    /// The same decoder again and again, on images of every shape.
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: [2, 8]) func sameAsOneThread(lanes: Int) {
        var alone = PNGDecoder()
        var together = PNGDecoder(lanes: lanes)
        for (index, (file, format)) in Self.files.enumerated() {
            let expected = Self.outcome(file, as: format, with: &alone)
            #expect(expected.error == nil && alone.pieceCount == 1)
            #expect(Self.outcome(file, as: format, with: &together) == expected, "file \(index)")
            #expect(together.pieceCount > 1, "file \(index), \(file.count) bytes: only one thread's work")
        }
        together.releaseMemory()
        let expected = Self.outcome(Self.files[0].file, as: .native, with: &alone)
        #expect(Self.outcome(Self.files[0].file, as: .native, with: &together) == expected)
    }

    /// Told to stop, wherever it is, it has no image; and the next one is as ever.
    @Test(.ownThreads(timeLimit: .minutes(2))) func stops() {
        var decoder = PNGDecoder(lanes: 4)
        var pixels = [UInt8](repeating: 0, count: 700 * 600 * 4)
        let expected = Self.outcome(Self.whole, as: .rgba8, with: &decoder)
        for count in [0, 1, 5, 9, 10, 11, 12, 20, 40] {
            var span = pixels.mutableSpan
            var bytes = span.mutableBytes
            #expect(throws: BytesError.insufficientData, "after \(count) checks") {
                _ = try decoder.decode(Self.whole.span.bytes, as: .rgba8, in: nil, orientation: .up, into: &bytes, rowByteCount: nil, stopping: StopSignal(afterChecks: count))
            }
            #expect(decoder.decodedRowCount == 0)
            #expect(Self.outcome(Self.whole, as: .rgba8, with: &decoder) == expected)
        }
    }

    /// Small images are none of the other threads' business.
    @Test func smallImagesAlone() {
        var decoder = PNGDecoder(lanes: 8)
        #expect(Self.outcome(Self.file(100, 100, 6, 8), as: .native, with: &decoder).error == nil)
        #expect(decoder.pieceCount == 1)
    }

    /// Whatever is wrong with a file, the error, the rows, and the warnings are those of one thread, and so are the rows' pixels.
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: [true, false]) func damage(verifies: Bool) {
        let whole = Self.whole
        var alone = PNGDecoder(verifiesChecksums: verifies)
        var together = PNGDecoder(verifiesChecksums: verifies, lanes: 4)
        for (index, file) in Self.damagedFiles.enumerated() {
            let expected = Self.outcome(file, as: .rgba8, with: &alone)
            #expect(Self.outcome(file, as: .rgba8, with: &together) == expected, "file \(index)")
        }
        // Afterwards it's as good as new.
        #expect(Self.outcome(whole, as: .rgba8, with: &together) == Self.outcome(whole, as: .rgba8, with: &alone))
        #expect(together.pieceCount > 1)
    }
}
