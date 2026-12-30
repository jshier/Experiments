//
//  PNGTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import BytesImageTestSupport
import BytesTesting
import BytesTestSupport
import Testing

/// The types and depths there are.
let kinds: [(colorType: Int, depth: Int)] = [
    (0, 1), (0, 2), (0, 4), (0, 8), (0, 16), (2, 8), (2, 16), (3, 1), (3, 2), (3, 4), (3, 8), (4, 8), (4, 16), (6, 8), (6, 16),
]

/// Decodes a file into memory with bytes before, after, and between the rows that have to stay as they are.
func decoded(
    _ file: [UInt8], as format: PixelFormat, with decoder: inout PNGDecoder, padding: Int = 0
) throws(BytesError) -> (pixels: [UInt8], info: PNGInfo) {
    let info = try PNGInfo(file.span.bytes)
    let row = info.rowByteCount(as: format)
    let stride = row + padding
    let guarded = 40
    let filler: UInt8 = 0xA5
    var memory = [UInt8](repeating: filler, count: guarded + stride * (info.height - 1) + row + guarded)
    var result: PNGInfo
    do {
        var span = memory.mutableSpan
        var bytes = span.mutableBytes
        var room = bytes._mutatingExtracting(guarded..<(bytes.byteCount - guarded))
        result = try decoder.decode(file.span.bytes, as: format, into: &room, rowByteCount: stride)
    }
    var pixels: [UInt8] = []
    pixels.reserveCapacity(row * info.height)
    #expect(memory.prefix(guarded).allSatisfy { $0 == filler }, "Written before the output")
    #expect(memory.suffix(guarded).allSatisfy { $0 == filler }, "Written after the output")
    for y in 0..<info.height {
        let start = guarded + y * stride
        pixels += memory[start..<(start + row)]
        if y < info.height - 1, padding > 0 {
            #expect(memory[(start + row)..<(start + stride)].allSatisfy { $0 == filler }, "Written between rows")
        }
    }
    result.warnings.formUnion(info.warnings)
    return (pixels, result)
}

extension Array {
    /// Its parts of `count` bytes.
    func chunked(_ count: Int) -> [[Element]] { stride(from: 0, to: self.count, by: count).map { Array(self[$0..<Swift.min($0 + count, self.count)]) } }
}

/// What each format makes of an image, from its 8-bit and 16-bit colors.
func expected(_ image: TestImage, as format: PixelFormat) -> [UInt8] {
    func pixels(_ convert: ([UInt8]) -> [UInt8]) -> [UInt8] {
        let bytes = image.rgba8
        return stride(from: 0, to: bytes.count, by: 4).flatMap { convert(Array(bytes[$0..<($0 + 4)])) }
    }
    func premultiplied(_ pixel: [UInt8]) -> [UInt8] {
        // Rounded to the nearest; no product is halfway between two, 255 being odd.
        pixel.prefix(3).map { UInt8((Int($0) * Int(pixel[3]) * 2 + 255) / 510) } + [pixel[3]]
    }
    return switch format {
    case .native: image.native
    case .rgba8: image.rgba8
    case .rgba16: image.rgba16
    case .bgra8: pixels { [$0[2], $0[1], $0[0], $0[3]] }
    case .premultipliedRGBA8: pixels(premultiplied)
    case .premultipliedBGRA8: pixels { let color = premultiplied($0); return [color[2], color[1], color[0], color[3]] }
    case .rgb8: pixels { Array($0.prefix(3)) }
    case .gray8: pixels { [$0[0]] }
    case .rgba16Float:
        image.rgba16.chunked(2).flatMap { bytes in
            let half = Float16(Float(UInt16(bytes[0]) | UInt16(bytes[1]) << 8) / 65535).bitPattern
            return [UInt8(half & 255), UInt8(half >> 8)]
        }
    }
}

/// Writes images of a type and depth in the sizes asked for and compares each with every format's pixels.
func compare(
    _ kind: (colorType: Int, depth: Int), widths: some Sequence<Int>, heights: [Int], isInterlaced: Bool = false, formats: [PixelFormat] = PixelFormat.allCases,
    seed: UInt64
) throws {
    var generator = SplitMix64(seed: seed)
    var decoder = PNGDecoder()
    for width in widths {
        for height in heights {
            var image = TestImage(width: width, height: height, colorType: kind.colorType, depth: kind.depth, using: &generator)
            // Every other one with a transparent color, one of its own; or alphas for part of the palette.
            if (width + height) % 2 == 0 {
                switch kind.colorType {
                case 0, 2: image.transparency = Array(image.samples.prefix(image.channels))
                case 3: image.transparency = (0...(image.palette.count / 2)).map { _ in UInt16.random(in: 0...255, using: &generator) }
                default: break
                }
            }
            // All mixtures of filters, runs of one, and few of the slow ones.
            let style = Int.random(in: 0..<6, using: &generator)
            let filters = (0..<(height * 2 + 16)).map { row -> UInt8 in
                switch style {
                case 0: UInt8(row / 20 % 5)
                case 1: 4
                case 2: 3
                case 3: row % 17 == 5 ? 4 : UInt8(row % 3)
                default: UInt8.random(in: 0...4, using: &generator)
                }
            }
            let sizes = (0..<Int.random(in: 0..<4, using: &generator)).map { _ in Int.random(in: 0..<40, using: &generator) }
            let file = image.file(isInterlaced: isInterlaced, chunkSizes: sizes) { filters[$0] }
            for format in formats where format != .gray8 || kind.colorType == 0 || kind.colorType == 4 {
                let result = try decoded(file, as: format, with: &decoder, padding: width % 3 * 5)
                #expect(result.info.warnings.isEmpty)
                #expect(decoder.decodedRowCount == height)
                let expected = expected(image, as: format)
                if result.pixels != expected {
                    let at = zip(result.pixels, expected).enumerated().first { $1.0 != $1.1 }?.offset ?? -1
                    Issue.record("\(kind) \(width)×\(height) as \(format), filters \(filters.prefix(height)): differs at byte \(at)")
                    return
                }
            }
        }
    }
}

struct PNGFormatTests {
    @Test(arguments: kinds.indices)
    func everyTypeToEveryFormat(kind: Int) throws {
        try compare(kinds[kind], widths: [1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 19, 33, 65], heights: [1, 2, 15, 16, 17, 35], seed: UInt64(kind))
    }

    @Test(arguments: kinds.indices)
    func interlacedOnes(kind: Int) throws {
        try compare(kinds[kind], widths: 1...9, heights: [1, 2, 3, 4, 5, 6, 7, 8, 9], isInterlaced: true, formats: [.native, .rgba8], seed: UInt64(kind) + 100)
        try compare(kinds[kind], widths: [33, 70], heights: [40], isInterlaced: true, seed: UInt64(kind) + 200)
    }

    /// More than the decoder's buffer, so that it moves on several times, with groups of rows across the steps.
    @Test(arguments: [(6, 8, 700), (0, 1, 9001)])
    func largerThanTheBuffer(colorType: Int, depth: Int, width: Int) throws {
        try compare((colorType, depth), widths: [width], heights: [100], formats: [.native], seed: UInt64(width))
    }

    @Test(.bulk, arguments: [(6, 8, 700), (2, 8, 1000), (6, 16, 401), (0, 8, 3001), (2, 16, 1024), (0, 1, 9001), (3, 2, 5003), (3, 4, 2999), (0, 4, 4096)])
    func largerThanTheBufferOfEveryKind(colorType: Int, depth: Int, width: Int) throws {
        for seed in 0..<4 {
            try compare((colorType, depth), widths: [width], heights: [70], formats: [.native, .rgba8], seed: UInt64(width + seed))
        }
        try compare((colorType, depth), widths: [width], heights: [230], formats: [.native], seed: UInt64(width))
    }

    @Test func grayOfColorsIsUnsupported() {
        var generator = SplitMix64(seed: 1)
        let file = TestImage(width: 3, height: 3, colorType: 2, depth: 8, using: &generator).file()
        var decoder = PNGDecoder()
        #expect(throws: BytesError.unsupported) { _ = try decoded(file, as: .gray8, with: &decoder) }
    }
}

@Suite(.bulk)
struct PNGFormatBulkTests {
    @Test(arguments: kinds.indices)
    func everyWidth(kind: Int) throws {
        try compare(kinds[kind], widths: 1...140, heights: [1, 3, 8, 9, 16, 31, 33, 50], seed: UInt64(kind) + 1000)
    }

    @Test(arguments: kinds.indices)
    func everySizeInterlaced(kind: Int) throws {
        try compare(kinds[kind], widths: 1...40, heights: Array(1...40), isInterlaced: true, formats: [.native, .rgba8], seed: UInt64(kind) + 2000)
    }
}

struct PNGFileTests {
    private static func image(_ width: Int = 21, _ height: Int = 37, _ colorType: Int = 6, _ depth: Int = 8, seed: UInt64 = 7) -> TestImage {
        var generator = SplitMix64(seed: seed)
        return TestImage(width: width, height: height, colorType: colorType, depth: depth, using: &generator)
    }

    private func error(_ file: [UInt8], as format: PixelFormat = .native) -> BytesError? {
        var decoder = PNGDecoder()
        do throws(BytesError) {
            _ = try decoded(file, as: format, with: &decoder)
            return nil
        } catch {
            return error
        }
    }

    @Test func dataInManyChunks() throws {
        let image = Self.image()
        let whole = image.file()
        var decoder = PNGDecoder()
        for sizes in [[0], [1], [0, 0, 1, 0, 1], Array(repeating: 1, count: 300), Array(repeating: 13, count: 100), [100, 0, 1, 500]] {
            let result = try decoded(image.file(chunkSizes: sizes), as: .native, with: &decoder)
            #expect(result.pixels == image.native, "\(sizes)")
        }
        #expect(try decoded(whole, as: .native, with: &decoder).pixels == image.native)
    }

    /// Cut anywhere, a file fails, after the rows it has.
    @Test func cutAtEveryByte() throws {
        let image = Self.image(9, 40)
        let file = image.file(chunkSizes: [50, 200], level: 6)
        let row = 36
        var decoder = PNGDecoder()
        let ends = file.count - 12 // Without IEND it's whole.
        for count in 0..<file.count {
            let part = Array(file.prefix(count))
            var pixels = [UInt8](repeating: 0, count: row * 40)
            var failure: BytesError?
            do throws(BytesError) {
                var span = pixels.mutableSpan
                var bytes = span.mutableBytes
                try decoder.decode(part.span.bytes, as: .native, into: &bytes)
            } catch {
                failure = error
            }
            #expect((failure == nil) == (count >= ends), "\(count) of \(file.count): \(String(describing: failure))")
            if let failure { #expect(failure == .insufficientData, "\(count)") }
            let done = decoder.decodedRowCount * row
            #expect(pixels.prefix(done) == image.native.prefix(done), "\(count)")
        }
    }

    /// A stream that ends early in a file that's otherwise right: every whole row comes out.
    @Test func shortData() {
        let image = Self.image(9, 40)
        let filtered = image.filtered { _ in 4 }
        var decoder = PNGDecoder()
        for rows in [0, 1, 15, 16, 17, 39] {
            let file = image.file(imageData: TestImage.compressed(Array(filtered.prefix(rows * 37 + 20))))
            var pixels = [UInt8](repeating: 0, count: 36 * 40)
            #expect(throws: BytesError.insufficientData) {
                var span = pixels.mutableSpan
                var bytes = span.mutableBytes
                try decoder.decode(file.span.bytes, as: .native, into: &bytes)
            }
            #expect(decoder.decodedRowCount == rows)
            #expect(pixels.prefix(rows * 36) == image.native.prefix(rows * 36))
        }
    }

    @Test func dataBeyondTheImage() throws {
        let image = Self.image()
        let filtered = image.filtered { UInt8($0 % 5) }
        var decoder = PNGDecoder()
        for count in [1, 100, 511, 512, 513, 5000, 1_000_000] {
            let file = image.file(imageData: TestImage.compressed(filtered + [UInt8](repeating: 0, count: count)))
            let result = try decoded(file, as: .native, with: &decoder)
            #expect(result.pixels == image.native, "\(count)")
            #expect(result.info.warnings == .excessImageData, "\(count)")
        }
        // After the stream's end but in the chunk: ignored, as the specification says.
        let trailing = image.file(imageData: TestImage.compressed(filtered) + [1, 2, 3])
        #expect(try decoded(trailing, as: .native, with: &decoder).info.warnings == [])
    }

    @Test func checksums() throws {
        let image = Self.image()
        let filtered = image.filtered { UInt8($0 % 5) }
        let data = TestImage.compressed(filtered)
        var wrong = data
        wrong[wrong.count - 1] ^= 1
        #expect(error(image.file(imageData: wrong)) == .checksumMismatch)
        let cut = image.file(imageData: Array(data.dropLast(2)))
        var decoder = PNGDecoder()
        #expect(try decoded(cut, as: .native, with: &decoder).info.warnings == .missingChecksum)
        // Without verifying, both are fine.
        var trusting = PNGDecoder(verifiesChecksums: false)
        #expect(try decoded(image.file(imageData: wrong), as: .native, with: &trusting).pixels == image.native)
        #expect(try decoded(image.file(chunkSizes: [1, 1, 5, 30]), as: .native, with: &trusting).pixels == image.native)
        // Any chunk's own checksum: the header's, and the data's in one piece and in several.
        for sizes in [[], [20]] {
            let file = image.file(chunkSizes: sizes)
            for at in [29, file.count - 13] {
                var damaged = file
                damaged[at] ^= 0x10
                #expect(error(damaged) == .checksumMismatch, "\(at)")
            }
        }
    }

    @Test func headers() {
        let image = Self.image()
        func file(_ header: [UInt8]) -> [UInt8] {
            Array(image.file().prefix(8)) + TestImage.chunk("IHDR", header) + image.file().dropFirst(33)
        }
        let good: [UInt8] = [0, 0, 0, 21, 0, 0, 0, 37, 8, 6, 0, 0, 0]
        #expect(error(file(good)) == nil)
        for (at, value) in [(3, 0), (7, 0), (0, 0x80), (4, 0x80), (8, 7), (8, 4), (8, 0), (9, 1), (9, 5), (9, 7), (10, 1), (11, 1), (12, 2)] {
            var header = good
            header[at] = UInt8(value)
            #expect(error(file(header)) == .invalidValue, "\(at)")
        }
        #expect(error([]) == .insufficientData)
        #expect(error([UInt8](repeating: 0, count: 100)) == .invalidValue)
        #expect(error(Array(image.file().prefix(8)) + TestImage.chunk("CgBI", [0, 0, 0, 0])) == .unsupported)
        #expect(error(image.file(extra: [("NEWS", [1])])) == .unsupported)
        #expect(error(image.file(extra: [("IEND", [])])) == .invalidValue)
        #expect(error(image.file(extra: [("neWs", [1])])) == nil)
        // A palette image without one.
        #expect(error(file([0, 0, 0, 21, 0, 0, 0, 37, 8, 3, 0, 0, 0])) == .invalidValue)
        // A filter that doesn't exist, alone and among a group's.
        for row in [0, 20] {
            var filtered = image.filtered { _ in 4 }
            filtered[row * 85] = 5
            #expect(error(image.file(imageData: TestImage.compressed(filtered))) == .invalidValue)
        }
    }

    /// Sizes that a small file can claim fail before memory is allocated for them, or stay within the row's.
    @Test func claimedSizes() {
        let image = Self.image()
        func file(_ width: Int, _ height: Int) -> [UInt8] {
            var claiming = image
            claiming.palette = []
            var bytes = claiming.file()
            let header = (0..<4).map { UInt8(width >> (24 - $0 * 8) & 255) } + (0..<4).map { UInt8(height >> (24 - $0 * 8) & 255) } + [8, 6, 0, 0, 0]
            bytes.replaceSubrange(8..<33, with: TestImage.chunk("IHDR", header))
            return bytes
        }
        var pixels = [UInt8](repeating: 0, count: 100)
        for (width, height, expected) in [
            (0x7FFF_FFFF, 0x7FFF_FFFF, BytesError.limitExceeded), (1 << 28, 1, .limitExceeded), (1, 1 << 29, .limitExceeded),
            (100, 100, .insufficientCapacity),
        ] {
            var decoder = PNGDecoder()
            let file = file(width, height)
            #expect(throws: expected) {
                var span = pixels.mutableSpan
                var bytes = span.mutableBytes
                try decoder.decode(file.span.bytes, as: .native, into: &bytes)
            }
        }
        var small = PNGDecoder(maximumPixelCount: 21 * 37 - 1)
        #expect(throws: BytesError.limitExceeded) { _ = try decoded(image.file(), as: .native, with: &small) }
        var narrow = PNGDecoder(maximumRowByteCount: 83)
        #expect(throws: BytesError.limitExceeded) { _ = try decoded(image.file(), as: .native, with: &narrow) }
        var enough = PNGDecoder(maximumPixelCount: 21 * 37, maximumRowByteCount: 84)
        #expect(throws: Never.self) { _ = try decoded(image.file(), as: .native, with: &enough) }
    }

    @Test func paletteIndexesBeyondThePalette() throws {
        var image = Self.image(40, 20, 3, 8)
        image.palette = Array(image.palette.prefix(10))
        image.transparency = [0, 100]
        var decoder = PNGDecoder()
        #expect(try decoded(image.file(), as: .rgba8, with: &decoder).pixels == image.rgba8)
        #expect(image.rgba8.contains { $0 != 0 })
    }

    @Test func whatTheFileSays() throws {
        var image = Self.image(5, 4, 3, 4)
        image.transparency = [1, 2]
        let file = image.file(extra: [
            ("gAMA", [0, 0, 0xB1, 0x8F]), ("sRGB", [1]), ("pHYs", [0, 0, 0x0B, 0x13, 0, 0, 0x0B, 0x13, 1]), ("cICP", [9, 16, 0, 1]),
            ("iCCP", Array("name".utf8) + [0, 0, 1, 2, 3]), ("eXIf", [1, 2, 3, 4]), ("acTL", [0, 0, 0, 3, 0, 0, 0, 0]),
        ])
        let info = try PNGInfo(file.span.bytes)
        #expect((info.width, info.height, info.bitDepth) == (5, 4, 4))
        #expect(info.colorType == .palette && !info.isInterlaced && info.hasTransparency)
        #expect(info.palette?.count == 48 && info.transparency?.count == 2)
        #expect(info.gamma == 45455 && info.sRGBIntent == 1 && info.density == [2835, 2835] && info.densityIsPerMeter)
        #expect(info.codingIndependentCodePoints == [9, 16, 0, 1] && info.frameCount == 3)
        #expect(info.exif.map { Array(file[$0]) } == [1, 2, 3, 4])
        #expect(info.profile.map { Array(file[$0].prefix(4)) } == Array("name".utf8))
        #expect(try info.byteCount(as: .native) == 12 && info.byteCount(as: .rgba16) == 160)
        #expect(info.warnings.isEmpty)
    }

    /// A damaged `tRNS` is as none; a damaged comment only a warning.
    @Test func damagedAncillaryChunks() throws {
        var image = Self.image(5, 4, 2, 8)
        image.transparency = Array(image.samples.prefix(3))
        var file = image.file()
        let at = try #require(PNGInfo(file.span.bytes).transparency).lowerBound
        file[at + 1] ^= 1
        image.transparency = []
        var decoder = PNGDecoder()
        let result = try decoded(file, as: .rgba8, with: &decoder)
        #expect(result.pixels == image.rgba8)
        #expect(result.info.warnings == .damagedAncillaryChunk)
    }

    /// Any byte changed: an error or an image, and nothing written outside.
    @Test func everyByteChanged() throws {
        let image = Self.image(13, 19, 2, 8)
        let file = image.file(chunkSizes: [40, 100], level: 6)
        var generator = SplitMix64(seed: 3)
        var decoder = PNGDecoder(verifiesChecksums: false)
        for at in 33..<file.count {
            var damaged = file
            damaged[at] ^= UInt8.random(in: 1...255, using: &generator)
            _ = try? decoded(damaged, as: .rgba8, with: &decoder, padding: 7)
            _ = try? decoded(damaged, as: .native, with: &decoder)
        }
        // And it's as good as new after all that.
        #expect(try decoded(file, as: .rgba8, with: &decoder).pixels == image.rgba8)
    }
}

struct PaethTests {
    /// Against the definition, for all lefts and aboves and some corners; the bulk set has all.
    @Test func predictor() {
        check(corners: [0, 1, 2, 50, 127, 128, 200, 254, 255])
    }

    @Test(.bulk) func predictorOfEverything() {
        check(corners: Array(0...255))
    }

    private func check(corners: [Int]) {
        for corner in corners {
            for above in 0..<256 {
                for first in stride(from: 0, to: 256, by: 16) {
                    var left = SIMD16<UInt8>()
                    var expected = SIMD16<UInt8>()
                    for lane in 0..<16 {
                        let value = first + lane
                        left[lane] = UInt8(value)
                        let estimate = value + above - corner
                        let (a, b, c) = (abs(estimate - value), abs(estimate - above), abs(estimate - corner))
                        expected[lane] = UInt8(a <= b && a <= c ? value : b <= c ? above : corner)
                    }
                    let result = RowGroups.paeth(ByteLanes(left), ByteLanes(SIMD16(repeating: UInt8(above))), ByteLanes(SIMD16(repeating: UInt8(corner))))
                    guard result.vector == expected else {
                        Issue.record("\(left), \(above), \(corner)")
                        return
                    }
                }
            }
        }
    }
}
