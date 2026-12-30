//
//  DamageTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import BytesImageTestSupport
import BytesTestSupport
import Testing

/// What's left of damaged files, and that decoders stay inside their memory.
struct DamageTests {
    private static func image(_ width: Int, _ height: Int, _ colorType: Int = 6, _ depth: Int = 8, seed: UInt64 = 11) -> TestImage {
        var generator = SplitMix64(seed: seed)
        return TestImage(width: width, height: height, colorType: colorType, depth: depth, using: &generator)
    }

    /// Decodes with a new decoder; the error, the rows that are out, and the pixels.
    private func attempt(_ file: [UInt8], byteCount: Int, verifies: Bool = true) -> (error: BytesError?, rows: Int, pixels: [UInt8]) {
        var decoder = PNGDecoder(verifiesChecksums: verifies)
        var pixels = [UInt8](repeating: 0, count: byteCount)
        do throws(BytesError) {
            var span = pixels.mutableSpan
            var bytes = span.mutableBytes
            try decoder.decode(file.span.bytes, as: .native, into: &bytes)
            return (nil, decoder.decodedRowCount, pixels)
        } catch {
            return (error, decoder.decodedRowCount, pixels)
        }
    }

    /// A file that ends anywhere in its image data gives every row whose data it has, in one chunk or many.
    @Test(arguments: [[], [Int](repeating: 8192, count: 100)])
    func everyRowBeforeACut(chunkSizes: [Int]) {
        let image = Self.image(300, 400)
        let stream = TestImage.compressed(image.filtered { UInt8($0 % 5) }, level: 6)
        let file = image.file(chunkSizes: chunkSizes, imageData: stream)
        let start = 33
        let row = 1200
        for part in stride(from: 1, to: 20, by: 4) {
            let cut = start + (file.count - 24 - start) * part / 20
            // The data's bytes among the chunks' lengths, types, and checksums.
            let whole = chunkSizes.isEmpty ? 0 : (cut - start) / (8192 + 12)
            let rest = cut - start - whole * (8192 + 12)
            let count = whole * 8192 + max(0, min(rest - 8, chunkSizes.isEmpty ? .max : 8192))
            let expected = TestImage.inflatedCount(stream.prefix(count), atMost: (row + 1) * 400) / (row + 1)
            for verifies in [true, false] {
                let result = attempt(Array(file.prefix(cut)), byteCount: row * 400, verifies: verifies)
                #expect(result.error == .insufficientData)
                #expect(result.rows == expected, "cut at \(cut) of \(file.count)")
                #expect(result.pixels.prefix(result.rows * row) == image.native.prefix(result.rows * row))
            }
        }
    }

    /// A damaged chunk among several costs the rows from there on.
    @Test func rowsBeforeADamagedChunk() {
        let image = Self.image(90, 200)
        let stream = TestImage.compressed(image.filtered { UInt8($0 % 5) }, level: 6)
        let row = 360
        for chunk in [1, 4, 9] {
            var file = image.file(chunkSizes: [Int](repeating: 3000, count: 100), imageData: stream)
            file[33 + chunk * 3012 + 500] ^= 1
            let result = attempt(file, byteCount: row * 200)
            #expect(result.error == .checksumMismatch)
            #expect(result.rows == TestImage.inflatedCount(stream.prefix(chunk * 3000), atMost: (row + 1) * 200) / (row + 1))
            #expect(result.pixels.prefix(result.rows * row) == image.native.prefix(result.rows * row))
        }
    }

    /// A few bytes that claim rows of many: refused before memory is allocated for one.
    @Test(arguments: [(1 << 28, 1, 0, 1), (1 << 24, 1, 6, 8), (1 << 20, 16, 6, 8)])
    func rowsTheDataCannotHave(width: Int, height: Int, colorType: Int, depth: Int) {
        let word = { (value: Int) in (0..<4).map { UInt8(value >> (24 - $0 * 8) & 255) } }
        let file = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + TestImage.chunk("IHDR", word(width) + word(height) + [UInt8(depth), UInt8(colorType), 0, 0, 0])
            + TestImage.chunk("IDAT", TestImage.compressed([0, 0])) + TestImage.chunk("IEND", [])
        let result = attempt(file, byteCount: (width * depth * (colorType == 6 ? 4 : 1) + 7) / 8 * height)
        #expect(result.error == .insufficientData && result.rows == 0)
    }

    /// Images of one to five rows, whose decoders have room for no more, and highly compressed ones (a few bytes for many).
    @Test func lowImages() throws {
        for height in 1...5 {
            for (colorType, depth) in [(6, 8), (0, 1), (2, 16), (0, 8)] {
                for filter in UInt8(0)...4 {
                    let image = Self.image(500, height, colorType, depth)
                    for isInterlaced in [false, true] {
                        var decoder = PNGDecoder()
                        #expect(try decoded(image.file(isInterlaced: isInterlaced) { _ in filter }, as: .rgba8, with: &decoder).pixels == image.rgba8)
                    }
                }
            }
        }
        var blank = Self.image(20_000, 3)
        blank.samples = [UInt16](repeating: 0, count: blank.samples.count)
        var decoder = PNGDecoder()
        #expect(try decoded(blank.file(level: 9) { _ in 0 }, as: .native, with: &decoder).pixels == blank.native)
    }

    /// Passes without a pixel have no rows, and so don't hide data that's too much.
    @Test func excessDataInANarrowInterlacedImage() throws {
        for width in 1...9 {
            let image = Self.image(width, 100, 0, 8)
            let filtered = image.filtered(isInterlaced: true) { UInt8($0 % 5) }
            for (extra, warnings) in [(0, PNGInfo.Warnings()), (1, .excessImageData), (50, .excessImageData)] {
                let file = image.file(isInterlaced: true, imageData: TestImage.compressed(filtered + [UInt8](repeating: 0, count: extra)))
                var decoder = PNGDecoder()
                let result = try decoded(file, as: .native, with: &decoder)
                #expect(result.pixels == image.native)
                #expect(result.info.warnings == warnings, "\(width) wide, \(extra) more")
            }
        }
    }

    /// The first `tRNS` counts, and a palette in an image that has no use for it doesn't matter: as in libpng.
    @Test func chunksThatDoNotBelong() throws {
        var image = Self.image(9, 9, 2, 8)
        image.transparency = Array(image.samples.prefix(3))
        var decoder = PNGDecoder()
        let twice = try decoded(image.file(extra: [("tRNS", [0, 1, 0, 2, 0, 3])]), as: .rgba8, with: &decoder)
        #expect(twice.pixels == image.rgba8)
        #expect(twice.info.warnings == .damagedAncillaryChunk)

        for (colorType, palette) in [(0, [1, 2, 3]), (2, [1, 2, 3, 4])] as [(Int, [UInt8])] {
            var image = Self.image(9, 9, colorType, 8)
            image.transparency = []
            let result = try decoded(image.file(extra: [("PLTE", palette)]), as: .rgba8, with: &decoder)
            #expect(result.pixels == image.rgba8)
            #expect(result.info.warnings == .damagedAncillaryChunk)
        }
    }

    /// Bits of `tRNS` beyond the image's depth mean nothing.
    @Test func transparencyWithBitsAboveTheDepth() throws {
        for (colorType, depth) in [(0, 4), (0, 8), (2, 8)] {
            var image = Self.image(20, 20, colorType, depth)
            let key = Array(image.samples.prefix(image.channels))
            image.transparency = key
            let expected = image.rgba8
            image.transparency = key.map { $0 | 0xF000 }
            var decoder = PNGDecoder()
            #expect(try decoded(image.file(), as: .rgba8, with: &decoder).pixels == expected)
        }
    }

    /// The zlib header is checked the same with and without checksums.
    @Test func zlibHeaders() {
        let image = Self.image(9, 9)
        for (header, error) in [([0x88, 0x1C], .invalidValue), ([0x78, 0x02], .invalidValue), ([0x79, 0x9C], .invalidValue), ([0x78, 0x20], .unsupported)] as [([UInt8], BytesError)] {
            let stream = header + TestImage.compressed(image.filtered { _ in 0 }).dropFirst(2)
            for verifies in [true, false] {
                #expect(attempt(image.file(imageData: stream), byteCount: 9 * 36, verifies: verifies).error == error, "\(header), \(verifies)")
            }
        }
    }

    /// Files and pixels against pages that can't be touched: a read or write a byte outside of either crashes.
    @Test func nothingOutsideFileAndOutput() throws {
        let (input, output) = (GuardedRegion(), GuardedRegion())
        for (colorType, depth) in kinds {
            for width in [1, 2, 3, 5, 15, 16, 17, 31, 33] {
                let image = Self.image(width, 19, colorType, depth)
                for (format, isInterlaced) in [(PixelFormat.native, false), (.rgba8, false), (.rgb8, true), (.rgba16, false), (.native, true)] {
                    let file = image.file(isInterlaced: isInterlaced)
                    let count = try PNGInfo(file.span.bytes).byteCount(as: format)
                    for atEnd in [true, false] {
                        let source = input.buffer(file.count, atEnd: atEnd)
                        source.copyBytes(from: file)
                        let target = output.buffer(count, atEnd: atEnd)
                        var decoder = PNGDecoder()
                        var bytes = MutableRawSpan(_unsafeBytes: target)
                        try decoder.decode(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(source)), as: format, into: &bytes)
                    }
                }
            }
        }
    }
}
