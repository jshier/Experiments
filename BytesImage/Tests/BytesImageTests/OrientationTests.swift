//
//  OrientationTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import BytesImageTestSupport
import BytesTestSupport
import Testing

struct OrientationTests {
    /// Pixels turned one at a time: for each of the output's, the file's that belongs there.
    private static func turned(_ pixels: [UInt8], _ width: Int, _ height: Int, _ size: Int, _ orientation: Orientation) -> [UInt8] {
        let (columns, rows) = orientation.isQuarterTurn ? (height, width) : (width, height)
        var result: [UInt8] = []
        result.reserveCapacity(pixels.count)
        for y in 0..<rows {
            for x in 0..<columns {
                let (fromX, fromY) =
                    switch orientation {
                    case .up: (x, y)
                    case .upMirrored: (width - 1 - x, y)
                    case .down: (width - 1 - x, height - 1 - y)
                    case .downMirrored: (x, height - 1 - y)
                    case .leftMirrored: (y, x)
                    case .right: (y, height - 1 - x)
                    case .rightMirrored: (width - 1 - y, height - 1 - x)
                    case .left: (width - 1 - y, x)
                    }
                let at = (fromY * width + fromX) * size
                result += pixels[at..<(at + size)]
            }
        }
        return result
    }

    private static func image(_ width: Int, _ height: Int, _ colorType: Int = 6, _ depth: Int = 8) -> TestImage {
        var generator = SplitMix64(seed: UInt64(width * 1000 + height))
        return TestImage(width: width, height: height, colorType: colorType, depth: depth, using: &generator)
    }

    /// Every orientation of every type and format, at sizes around a band's 32 rows and its blocks of 4, interlaced too.
    @Test(arguments: Orientation.allCases)
    func everyFormat(orientation: Orientation) throws {
        var decoder = PNGDecoder()
        for (index, (width, height)) in [(1, 1), (5, 3), (4, 33), (33, 4), (37, 70)].enumerated() {
            for (kind, (colorType, depth)) in kinds.enumerated() where width == 37 || kind % 5 == index {
                let image = Self.image(width, height, colorType, depth)
                for isInterlaced in [false, true] {
                    let file = image.file(isInterlaced: isInterlaced)
                    for format in PixelFormat.allCases where (format != .gray8 || colorType % 4 == 0) && (format != .native || depth >= 8) {
                        let plain = try converted(file, as: format, in: nil, with: &decoder)
                        let size = plain.pixels.count / (width * height)
                        let result = try converted(file, as: format, in: nil, orientation: orientation, with: &decoder)
                        #expect(result.pixels == Self.turned(plain.pixels, width, height, size, orientation), "\(width)×\(height) \(colorType) \(depth) \(format) \(isInterlaced)")
                    }
                }
            }
        }
    }

    /// With colors and in several threads the same as turned afterwards.
    @Test func withColorsAndThreads() throws {
        let image = Self.image(401, 500)
        let file = image.file(level: 0).inserting(("cICP", [12, 13, 0, 1]))
        var decoder = PNGDecoder()
        var several = PNGDecoder(lanes: 4)
        let plain = try converted(file, as: .premultipliedBGRA8, in: .sRGB, with: &decoder).pixels
        for orientation in Orientation.allCases {
            let expected = Self.turned(plain, 401, 500, 4, orientation)
            #expect(try converted(file, as: .premultipliedBGRA8, in: .sRGB, orientation: orientation, with: &decoder).pixels == expected, "\(orientation)")
            #expect(try converted(file, as: .premultipliedBGRA8, in: .sRGB, orientation: orientation, with: &several).pixels == expected, "\(orientation), in threads")
        }
        #expect(several.pieceCount > 1)
    }

    /// What's between rows stays; and a row that's too short or an output too small is none.
    @Test func padding() throws {
        let image = Self.image(13, 45)
        let file = image.file()
        var decoder = PNGDecoder()
        for orientation in Orientation.allCases {
            let expected = Self.turned(image.rgba8, 13, 45, 4, orientation)
            let (width, height) = orientation.isQuarterTurn ? (45, 13) : (13, 45)
            let (row, stride) = (width * 4, width * 4 + 12)
            var memory = [UInt8](repeating: 0xA5, count: stride * (height - 1) + row)
            func decode(_ count: Int, _ stride: Int) throws {
                var span = memory.mutableSpan
                var bytes = span.mutableBytes
                var room = bytes._mutatingExtracting(0..<count)
                try decoder.decode(file.span.bytes, as: .rgba8, orientation: orientation, into: &room, rowByteCount: stride)
            }
            try decode(memory.count, stride)
            for y in 0..<height {
                #expect(memory[(y * stride)..<(y * stride + row)].elementsEqual(expected[(y * row)..<((y + 1) * row)]), "\(orientation) row \(y)")
                if y < height - 1 { #expect(memory[(y * stride + row)..<((y + 1) * stride)].allSatisfy { $0 == 0xA5 }) }
            }
            #expect(throws: BytesError.insufficientCapacity) { try decode(memory.count - 1, stride) }
            #expect(throws: BytesError.insufficientCapacity) { try decode(memory.count, row - 1) }
        }
        #expect(throws: BytesError.unsupported) { _ = try converted(Self.image(9, 9, 0, 4).file(), as: .native, in: nil, orientation: .down, with: &decoder) }
    }

    /// A file cut short: the rows the decoder says it has are where they belong.
    @Test func damagedFiles() {
        let image = Self.image(50, 200)
        let file = image.file(level: 0)
        var decoder = PNGDecoder(verifiesChecksums: false)
        for orientation in Orientation.allCases {
            let expected = Self.turned(image.rgba8, 50, 200, 4, orientation)
            var counts: Set<Int> = []
            for cut in stride(from: 100, to: file.count - 60, by: 3301) {
                var memory = [UInt8](repeating: 0, count: expected.count)
                do {
                    var span = memory.mutableSpan
                    var bytes = span.mutableBytes
                    #expect(throws: BytesError.insufficientData) {
                        try decoder.decode(Array(file.prefix(cut)).span.bytes, as: .rgba8, orientation: orientation, into: &bytes)
                    }
                }
                let count = decoder.decodedRowCount
                counts.insert(count)
                // Which of the output's places the file's rows from 0 to `count` have.
                let marks = Self.turned((0..<(50 * 200)).map { $0 / 50 < count ? 1 : 0 }, 50, 200, 1, orientation)
                #expect(marks.indices.allSatisfy { marks[$0] == 0 || memory[($0 * 4)..<($0 * 4 + 4)] == expected[($0 * 4)..<($0 * 4 + 4)] }, "\(orientation), \(count) rows")
            }
            #expect(counts.count > 5)
        }
    }

    private static func orientation(_ exif: [UInt8]) throws -> Orientation {
        let file = image(2, 2).file().inserting(("eXIf", exif))
        return try PNGInfo(file.span.bytes).orientation(of: file.span.bytes)
    }

    @Test func fromExif() throws {
        for isLittle in [false, true] {
            for orientation in Orientation.allCases { #expect(try Self.orientation(TestImage.exif(Int(orientation.rawValue), isLittle: isLittle)) == orientation) }
            for value in [0, 9, 255, 256, 262, 65535] { #expect(try Self.orientation(TestImage.exif(value, isLittle: isLittle)) == .up) }
            // Cut anywhere, or any byte another: `up`, or one of the eight, without a crash.
            let whole = TestImage.exif(6, isLittle: isLittle)
            for count in 0..<whole.count - 6 { #expect(try Self.orientation(Array(whole.prefix(count))) == .up, "\(count) bytes") }
            for index in whole.indices { for value in [0, 1, 0x7F, 0x80, 0xFF] as [UInt8] {
                var other = whole
                other[index] = value
                _ = try Self.orientation(other)
            } }
        }
        #expect(try Self.orientation([]) == .up)
        let none = Self.image(2, 2).file()
        #expect(try PNGInfo(none.span.bytes).orientation(of: none.span.bytes) == .up)
        // Another file's place for it.
        let file = Self.image(2, 2).file().inserting(("eXIf", TestImage.exif(6)))
        #expect(try PNGInfo(file.span.bytes).orientation(of: [UInt8](repeating: 0, count: 10).span.bytes) == .up)
        let info = try PNGInfo(file.span.bytes)
        #expect(info.size(.up) == (2, 2) && info.rowByteCount(as: .rgba16Float, orientation: .left) == 16)
    }
}
