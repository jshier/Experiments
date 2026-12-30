//
//  PNGEncoderTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import BytesImageTestSupport
import BytesTesting
import BytesTestSupport
import Foundation
import ImageIO
import Testing

/// Pixels in a layout, made by a rule, and the same as a PNG has them, by the definition.
struct SourceImage {
    /// What there is in an image, for all that a compressor may find.
    enum Content: CaseIterable { case noise, smooth, flat, drawing, opaqueGrays, shallow, fewColors }

    let layout: PixelLayout
    let width: Int
    let height: Int
    let rowByteCount: Int
    /// The rows, with something between them.
    private(set) var bytes: [UInt8]
    /// Red, green, blue, and alpha (or gray, and alpha) of each pixel, not multiplied, the high byte of 16 bits first.
    private(set) var plain: [UInt8] = []

    init(_ layout: PixelLayout, _ content: Content, width: Int, height: Int, padding: Int = 0, filler: UInt8 = 0xA5, seed: UInt64 = 1) {
        var generator = SplitMix64(seed: seed)
        (self.layout, self.width, self.height) = (layout, width, height)
        rowByteCount = width * layout.bytesPerPixel + padding
        bytes = [UInt8](repeating: filler, count: rowByteCount * (height - 1) + width * layout.bytesPerPixel)
        plain.reserveCapacity(width * height * layout.bytesPerPixel)
        let channels = layout.channels.count, colors = channels - (layout.channels.hasAlpha ? 1 : 0)
        let isDeep = layout.depth == .sixteen, highest = isDeep ? 65535 : 255
        let few = (0..<200).map { _ in (0..<4).map { _ in Int(generator.next(upperBound: UInt64(highest + 1))) } }
        for y in 0..<height {
            for x in 0..<width {
                var samples = (0..<channels).map { channel -> Int in
                    let random = Int(generator.next(upperBound: UInt64(highest + 1)))
                    switch content {
                    case .noise: return random
                    case .smooth: return min(highest, (x * (channel + 1) + y * 2) * highest / 1500 + random % 5)
                    case .flat: return channel == 3 ? highest : 90 + channel
                    case .drawing: return (x / 37 + y / 11) % 3 == 0 ? random : (x / 50 * 40 + channel * 7) % (highest + 1)
                    case .opaqueGrays: return channel >= colors ? highest : (x * y + x) % (highest + 1)
                    case .shallow: return random & 255 * highest / 255
                    case .fewColors: return few[(x / 3 + y * 5) % few.count][channel]
                    }
                }
                if layout.isPremultiplied {
                    // A color of a pixel's alpha at most, but for a few that nothing could have made.
                    let alpha = samples[channels - 1]
                    if content == .fewColors || generator.next(upperBound: UInt64(50)) != 0 { for channel in 0..<colors { samples[channel] = (samples[channel] * alpha + highest / 2) / highest } }
                }
                let start = y * rowByteCount + x * layout.bytesPerPixel
                for channel in 0..<channels {
                    let place = layout.channels == .bgra && channel < 3 ? 2 - channel : channel
                    if isDeep {
                        withUnsafeBytes(of: UInt16(samples[channel])) { (bytes[start + place * 2], bytes[start + place * 2 + 1]) = ($0[0], $0[1]) }
                    } else {
                        bytes[start + place] = UInt8(samples[channel])
                    }
                }
                if layout.isPremultiplied {
                    let alpha = samples[channels - 1]
                    for channel in 0..<colors { samples[channel] = alpha == 0 ? 0 : min(highest, (samples[channel] * highest * 2 + alpha) / (alpha * 2)) }
                }
                for sample in samples { plain += isDeep ? [UInt8(sample >> 8), UInt8(sample & 255)] : [UInt8(sample)] }
            }
        }
    }

    func encoded(with encoder: inout PNGEncoder, in space: ColorSpace? = nil) throws(BytesError) -> [UInt8] {
        let most = encoder.maximumByteCount(width: width, height: height, as: layout) ?? 0
        return try encoded(with: &encoder, in: space, room: most + 4096)
    }

    func encoded(with encoder: inout PNGEncoder, in space: ColorSpace? = nil, room: Int) throws(BytesError) -> [UInt8] {
        var file = [UInt8](repeating: 0, count: room)
        var result: Result<Int, BytesError> = .success(0)
        file.withUnsafeMutableBytes { buffer in
            var output = OutputRawSpan(buffer: buffer, initializedCount: 0)
            do throws(BytesError) {
                try encoder.encode(bytes.span.bytes, width: width, height: height, as: layout, in: space, rowByteCount: rowByteCount, into: &output)
                result = .success(output.byteCount)
            } catch {
                result = .failure(error)
            }
            _ = output.finalize(for: buffer)
        }
        return try Array(file.prefix(result.get()))
    }
}

/// A file's chunks, each checked: its size, its checksum, and that there's nothing between them.
struct Chunks {
    private(set) var all: [(type: String, contents: ArraySlice<UInt8>)] = []

    init(_ file: [UInt8]) throws {
        try #require(Array(file.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        func word(_ at: Int) -> Int { file[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) } }
        var position = 8
        while position < file.count {
            try #require(position + 12 <= file.count)
            let end = position + 8 + word(position)
            try #require(end + 4 <= file.count)
            #expect(CRC32.checksum(file.span.bytes.extracting((position + 4)..<end)) == UInt32(word(end)))
            all.append((String(decoding: file[(position + 4)..<(position + 8)], as: UTF8.self), file[(position + 8)..<end]))
            position = end + 4
        }
        #expect(all.first?.type == "IHDR" && all.last?.type == "IEND" && all.last?.contents.isEmpty == true)
    }

    var types: [String] { all.map(\.type) }
    subscript(_ type: String) -> [UInt8]? { all.first { $0.type == type }.map { Array($0.contents) } }
}

struct PNGEncoderTests {
    static let layouts = PixelLayout.Channels.allCases.flatMap { channels in
        PixelLayout.Depth.allCases.flatMap { depth in (channels.hasAlpha ? [false, true] : [false]).map { PixelLayout(channels, depth: depth, isPremultiplied: $0) } }
    }

    static let settings: [PNGEncoder.Compression] = [.fastest, .fast] + (1...9).map { .level($0) }

    /// Encodes, and compares what this library's decoder makes of the file, as the file has it, or as red, green, blue, and alpha if its type may be another.
    static func check(_ image: SourceImage, with encoder: inout PNGEncoder, in space: ColorSpace? = nil, _ decoder: inout PNGDecoder) throws -> [UInt8] {
        let file = try image.encoded(with: &encoder, in: space)
        _ = try Chunks(file)
        if encoder.reductions.isEmpty {
            let (pixels, info) = try decoded(file, as: .native, with: &decoder)
            #expect(info.width == image.width && info.height == image.height && info.bitDepth == image.layout.depth.rawValue && info.warnings.isEmpty)
            #expect(pixels == image.plain, "\(image.layout), \(image.width) x \(image.height), \(encoder.compression)")
        } else {
            let (pixels, info) = try decoded(file, as: .rgba16, with: &decoder)
            #expect(info.warnings.isEmpty)
            #expect(pixels == wide(image), "\(image.layout), \(image.width) x \(image.height), \(encoder.compression)")
        }
        return file
    }

    /// An image's pixels as red, green, blue, and alpha of 16 bits, in this machine's byte order.
    private static func wide(_ image: SourceImage) -> [UInt8] {
        let isDeep = image.layout.depth == .sixteen, channels = image.layout.channels.count
        var result: [UInt8] = []
        result.reserveCapacity(image.width * image.height * 8)
        for pixel in 0..<(image.width * image.height) {
            let samples = (0..<channels).map { channel -> UInt16 in
                let place = pixel * channels + channel
                return isDeep ? UInt16(image.plain[place * 2]) << 8 | UInt16(image.plain[place * 2 + 1]) : UInt16(image.plain[place]) * 257
            }
            let colors = switch image.layout.channels {
            case .gray: [samples[0], samples[0], samples[0], 65535]
            case .grayAlpha: [samples[0], samples[0], samples[0], samples[1]]
            case .rgb: samples + [65535]
            case .rgba, .bgra: samples
            }
            for color in colors { withUnsafeBytes(of: color) { result += $0 } }
        }
        return result
    }

    // MARK: The same pixels

    /// Sizes around a register's and a pixel's, rows alone, and columns.
    @Test(arguments: layouts) func roundTrips(_ layout: PixelLayout) throws {
        var decoder = PNGDecoder()
        for compression in [.fastest, .fast, .level(1), .level(6)] as [PNGEncoder.Compression] {
            var encoder = PNGEncoder(compression)
            for (index, (width, height)) in [(1, 1), (1, 40), (40, 1), (2, 3), (3, 5), (5, 2), (7, 7), (15, 4), (16, 4), (17, 4), (33, 9), (100, 21)].enumerated() {
                let content = SourceImage.Content.allCases[index % SourceImage.Content.allCases.count]
                let image = SourceImage(layout, content, width: width, height: height, padding: index % 4 * 5, seed: UInt64(index))
                _ = try Self.check(image, with: &encoder, &decoder)
            }
        }
    }

    @Test(arguments: SourceImage.Content.allCases) func everySettingAndContent(_ content: SourceImage.Content) throws {
        var decoder = PNGDecoder()
        for layout in [.rgba8, .rgb8, .gray8, .rgba16] as [PixelLayout] {
            let image = SourceImage(layout, content, width: 301, height: 90, padding: 3)
            for compression in Self.settings {
                var encoder = PNGEncoder(compression)
                _ = try Self.check(image, with: &encoder, &decoder)
            }
        }
    }

    /// All filters are used, and each comes back: rows made for each of them.
    @Test func everyFilter() throws {
        var pixels: [UInt8] = [], generator = SplitMix64(seed: 5)
        let width = 120
        var above = [UInt8](repeating: 0, count: width)
        for y in 0..<100 {
            var row = [UInt8](repeating: 0, count: width)
            for x in 0..<width {
                let left = x > 0 ? Int(row[x - 1]) : 0, up = Int(above[x]), corner = x > 0 ? Int(above[x - 1]) : 0
                // Every other row is noise, and the one after it what a filter makes of that, nearly.
                let base = switch y % 2 == 0 ? 5 : y / 2 % 5 {
                case 0: x % 2 * 3
                case 1: left
                case 2: up
                case 3: (left + up) / 2
                case 4: abs(up - corner) <= abs(left - corner) && abs(up - corner) <= abs(left + up - 2 * corner) ? left : abs(left - corner) <= abs(left + up - 2 * corner) ? up : corner
                default: Int(generator.next(upperBound: UInt64(256)))
                }
                row[x] = UInt8(truncatingIfNeeded: base + Int(generator.next(upperBound: UInt64(3))))
            }
            pixels += row
            above = row
        }
        var encoder = PNGEncoder(.fast), file = ByteBuffer(capacity: 0)
        try encoder.encode(pixels.span.bytes, width: width, height: 100, as: .gray8, appendingTo: &file)
        let bytes = file.unread.withUnsafeBytes { Array($0) }
        var decoder = PNGDecoder()
        #expect(try decoded(bytes, as: .native, with: &decoder).pixels == pixels)
        let stream = try #require(try Chunks(bytes)["IDAT"])
        let rows = TestImage.inflated(stream, byteCount: (width + 1) * 100)
        let filters = stride(from: 0, to: rows.count, by: width + 1).map { rows[$0] }
        #expect(Set(filters) == [0, 1, 2, 3, 4], "\(filters)")
    }

    /// Files that decode right can still be large: that runs are found, only sizes tell.
    @Test func findsRuns() throws {
        for layout in [.gray8, .rgb8, .rgba8, .rgba16] as [PixelLayout] {
            let flat = SourceImage(layout, .flat, width: 400, height: 300)
            for compression in Self.settings {
                var encoder = PNGEncoder(compression)
                // (258 bytes take 2 bits at best, and a byte alone 1.)
                #expect(try flat.encoded(with: &encoder).count < flat.plain.count / 200 + 700, "\(layout), \(compression)")
            }
        }
    }

    /// Premultiplied colors of every kind there can be: each divided by the definition.
    @Test func dividesByAlpha() throws {
        var pixels: [UInt8] = [], expected: [UInt8] = []
        for alpha in 0..<256 {
            for color in 0..<256 {
                pixels += [UInt8(color), UInt8(255 - color), UInt8(min(color, alpha)), UInt8(alpha)]
                expected += [color, 255 - color, min(color, alpha)].map { alpha == 0 ? 0 : UInt8(min(255, ($0 * 510 + alpha) / (2 * alpha))) } + [UInt8(alpha)]
            }
        }
        var encoder = PNGEncoder(.fastest), decoder = PNGDecoder(), file = ByteBuffer(capacity: 0)
        try encoder.encode(pixels.span.bytes, width: 256, height: 256, as: .premultipliedRGBA8, appendingTo: &file)
        #expect(try decoded(file.unread.withUnsafeBytes { Array($0) }, as: .rgba8, with: &decoder).pixels == expected)
    }

    /// What ImageIO makes of the files.
    @Test(arguments: [PixelLayout.gray8, .rgb8, .rgba8, .bgra8, .premultipliedBGRA8, .rgba16, PixelLayout(.gray, depth: .sixteen), PixelLayout(.rgb, depth: .sixteen)])
    func asImageIOReadsThem(_ layout: PixelLayout) throws {
        for (compression, content) in [(.fastest, .drawing), (.fast, .smooth), (.level(6), .noise), (.fast, .flat)] as [(PNGEncoder.Compression, SourceImage.Content)] {
            // (More than one chunk of data.)
            var encoder = PNGEncoder(compression, bandByteCount: 64 << 10)
            let image = SourceImage(layout, content, width: 211, height: 203)
            let file = try image.encoded(with: &encoder)
            let source = try #require(CGImageSourceCreateWithData(Data(file) as CFData, nil))
            let read = try #require(CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary))
            #expect(CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete)
            #expect(read.width == image.width && read.height == image.height)
            let data = try #require(read.dataProvider?.data as Data?)
            let size = read.bitsPerPixel / 8, isDeep = layout.depth == .sixteen
            let isSwapped = isDeep && read.byteOrderInfo == .order16Little
            let plainSize = layout.bytesPerPixel
            try #require(size >= plainSize && [.last, .none, .noneSkipLast].contains(read.alphaInfo))
            var differing = 0
            for y in 0..<image.height {
                for x in 0..<image.width {
                    for byte in 0..<plainSize where data[y * read.bytesPerRow + x * size + (isSwapped ? byte ^ 1 : byte)] != image.plain[(y * image.width + x) * plainSize + byte] { differing += 1 }
                }
            }
            #expect(differing == 0)
        }
    }

    // MARK: Lanes

    /// The same file from any number of threads, all of which are there.
    @Test(arguments: [PNGEncoder.Compression.fastest, .fast, .level(1), .level(6)]) func lanesMakeTheSame(_ compression: PNGEncoder.Compression) throws {
        let queues = (0..<6).map { DispatchQueue(label: "Lane \($0)") }
        var decoder = PNGDecoder()
        for (layout, content) in [(.rgba8, .drawing), (.premultipliedBGRA8, .smooth), (.rgb8, .noise)] as [(PixelLayout, SourceImage.Content)] {
            let image = SourceImage(layout, content, width: 200, height: 420, padding: 12)
            var alone = PNGEncoder(compression, bandByteCount: 64 << 10)
            let expected = try Self.check(image, with: &alone, &decoder)
            #expect(try Chunks(expected).types.count { $0 == "IDAT" } == (image.height - 1) / (65536 / (image.width * (layout == .rgb8 ? 3 : 4) + 1)) + 1)
            for lanes in [2, 3, 6] {
                var encoder = PNGEncoder(compression, lanes: lanes, bandByteCount: 64 << 10)
                encoder.runsLanes = { count, lane in
                    withoutActuallyEscaping(lane) { lane in
                        let group = DispatchGroup()
                        for index in 0..<count { queues[index].async(group: group) { lane(index) } }
                        group.wait()
                    }
                }
                for _ in 0..<2 { #expect(try image.encoded(with: &encoder) == expected, "\(lanes) lanes") }
            }
            // By Dispatch.
            var encoder = PNGEncoder(compression, lanes: 3, bandByteCount: 64 << 10)
            #expect(try image.encoded(with: &encoder) == expected)
        }
    }

    /// An error of who gets the pieces ends it, with several lanes too, and the encoder goes on with the next image.
    @Test(arguments: [1, 4]) func stopsWhenPiecesAreRefused(lanes: Int) throws {
        let image = SourceImage(.rgba8, .noise, width: 300, height: 600)
        var encoder = PNGEncoder(.fast, lanes: lanes, bandByteCount: 64 << 10), decoder = PNGDecoder()
        for allowed in 0..<14 {
            var count = 0
            #expect(throws: BytesError.trailingData) {
                try encoder.encode(image.bytes.span.bytes, width: 300, height: 600) { _ throws(BytesError) in
                    guard count < allowed else { throw .trailingData }
                    count += 1
                }
            }
            #expect(count == allowed)
        }
        _ = try Self.check(image, with: &encoder, &decoder)
    }

    // MARK: Reductions

    static let reduced: [(PixelLayout, SourceImage.Content, PNGEncoder.Reductions, PNGInfo.ColorType, Int)] = [
        (PixelLayout.rgba8, SourceImage.Content.opaqueGrays, PNGEncoder.Reductions.all, PNGInfo.ColorType.gray, 8),
        (.rgba8, .opaqueGrays, .opaqueAlpha, .rgb, 8), (.bgra8, .opaqueGrays, .gray, .grayAlpha, 8), (.premultipliedBGRA8, .opaqueGrays, .all, .gray, 8),
        (.rgb8, .opaqueGrays, .all, .gray, 8), (.rgb8, .noise, .all, .rgb, 8), (.rgba8, .noise, .all, .rgba, 8), (.rgba8, .flat, .all, .palette, 1),
        (.rgba8, .fewColors, .all, .palette, 8), (.bgra8, .fewColors, .all, .palette, 8), (.rgb8, .fewColors, .all, .palette, 8), (.premultipliedBGRA8, .fewColors, .all, .palette, 8),
        (.rgba8, .fewColors, [.opaqueAlpha, .gray], .rgba, 8), (.rgba16, .shallow, .all, .rgba, 8), (.rgba16, .noise, .all, .rgba, 16), (.rgba16, .opaqueGrays, .all, .gray, 16),
        (PixelLayout(.gray, depth: .sixteen), .shallow, .all, .gray, 8), (PixelLayout(.grayAlpha, depth: .sixteen), .shallow, .all, .grayAlpha, 8),
        (PixelLayout(.rgb, depth: .sixteen), .shallow, .depth, .rgb, 8), (PixelLayout(.bgra, depth: .sixteen, isPremultiplied: true), .shallow, .all, .rgba, 16),
        (PixelLayout(.grayAlpha), .opaqueGrays, .all, .gray, 8),
    ]

    @Test(arguments: reduced)
    func leavesOutWhatIsntUsed(_ layout: PixelLayout, _ content: SourceImage.Content, _ reductions: PNGEncoder.Reductions, _ type: PNGInfo.ColorType, _ depth: Int) throws {
        var decoder = PNGDecoder()
        for compression in [.fastest, .level(6)] as [PNGEncoder.Compression] {
            var encoder = PNGEncoder(compression, reductions: reductions)
            let file = try Self.check(SourceImage(layout, content, width: 131, height: 77, padding: 7), with: &encoder, &decoder)
            let info = try PNGInfo(file.span.bytes)
            #expect(info.colorType == type && info.bitDepth == depth, "\(info.colorType), \(info.bitDepth)")
        }
    }

    /// Grays that need fewer bits than 8 have fewer, whichever the image has. Those given as grays never get a palette, which can't be read as grays.
    @Test(arguments: [PixelLayout.gray8, PixelLayout(.grayAlpha), .rgb8, .bgra8, .premultipliedRGBA8]) func graysOfFewBits(_ layout: PixelLayout) throws {
        let (width, height) = (61, 40), isGiven = layout.channels.count < 3
        var decoder = PNGDecoder()
        for (grays, depth, isPalette) in [([0, 255], 1, false), ([255], 1, false), ([0, 85, 170, 255], 2, false), ([0, 17, 34, 238], 4, false), ([3, 4], 1, true), ([0, 100, 255], 2, true)] as [([UInt8], Int, Bool)] {
            let pixels = (0..<(width * height)).flatMap { pixel -> [UInt8] in
                let gray = grays[(pixel * pixel / 7) % grays.count]
                return (0..<layout.channels.count).map { layout.channels.hasAlpha && $0 == layout.channels.count - 1 ? 255 : gray }
            }
            for compression in [.fastest, .level(6)] as [PNGEncoder.Compression] {
                var encoder = PNGEncoder(compression, reductions: .all), file = ByteBuffer(capacity: 0)
                try encoder.encode(pixels.span.bytes, width: width, height: height, as: layout, appendingTo: &file)
                let bytes = file.unread.withUnsafeBytes { Array($0) }
                let info = try PNGInfo(bytes.span.bytes)
                let expected: (PNGInfo.ColorType, Int) = compression == .fastest || isGiven && isPalette ? (.gray, 8) : (isPalette ? .palette : .gray, depth)
                #expect((info.colorType, info.bitDepth) == expected, "\(grays), \(compression)")
                let wide = stride(from: 0, to: pixels.count, by: layout.channels.count).flatMap { place -> [UInt8] in [pixels[place], pixels[place], pixels[place], 255] }
                #expect(try decoded(bytes, as: .rgba8, with: &decoder).pixels == wide)
                if !isPalette || isGiven { #expect(try decoded(bytes, as: .gray8, with: &decoder).pixels.count == width * height) }
            }
        }
    }

    /// Colors chosen to be looked for in one place would make each pixel a search through all of them: there's no palette for more than a few.
    @Test func colorsInEachOthersWay() throws {
        // The hash is a product: its inverse finds what lands where.
        var inverse: UInt32 = 1
        for _ in 0..<5 { inverse = inverse &* (2 &- 0x9E37_79B1 &* inverse) }
        for (count, type) in [(30, PNGInfo.ColorType.palette), (200, .rgba)] {
            let colors = (0..<UInt32(count)).map { ((7 << 22) + $0) &* inverse }
            #expect(Set(colors).count == count)
            let pixels = (0..<4000).flatMap { pixel in (0..<4).map { UInt8(truncatingIfNeeded: colors[pixel % count] >> (8 * $0)) } }
            var encoder = PNGEncoder(.fastest, reductions: .palette), decoder = PNGDecoder(), file = ByteBuffer(capacity: 0)
            try encoder.encode(pixels.span.bytes, width: 40, height: 100, as: .rgba8, appendingTo: &file)
            let bytes = file.unread.withUnsafeBytes { Array($0) }
            #expect(try PNGInfo(bytes.span.bytes).colorType == type)
            #expect(try decoded(bytes, as: .rgba8, with: &decoder).pixels == pixels)
        }
    }

    /// One pixel that isn't as the others counts, wherever it is.
    @Test func onePixelDecides() throws {
        let width = 37, height = 5
        var encoder = PNGEncoder(.fastest, reductions: [.opaqueAlpha, .gray, .depth])
        func type(_ pixels: [UInt8], _ layout: PixelLayout) throws -> (PNGInfo.ColorType, Int) {
            var file = ByteBuffer(capacity: 0)
            try encoder.encode(pixels.span.bytes, width: width, height: height, as: layout, appendingTo: &file)
            let info = try PNGInfo(file.unread)
            return (info.colorType, info.bitDepth)
        }
        for pixel in 0..<(width * height) {
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            pixels[pixel * 4 + 3] = 254
            #expect(try type(pixels, .rgba8) == (.grayAlpha, 8))
            pixels[pixel * 4 + 3] = 255
            pixels[pixel * 4 + pixel % 3] = 254
            #expect(try type(pixels, .rgba8) == (.rgb, 8))
            var deep = [UInt8](repeating: 255, count: width * height * 6)
            #expect(try type(deep, PixelLayout(.rgb, depth: .sixteen)) == (.gray, 8))
            for channel in 0..<3 { deep[pixel * 6 + channel * 2] = 254 }
            #expect(try type(deep, PixelLayout(.rgb, depth: .sixteen)) == (.gray, 16))
        }
    }

    @Test(arguments: [1, 2, 3, 4, 5, 16, 17, 255, 256, 257]) func palettes(colors: Int) throws {
        // Every third color isn't opaque.
        let width = 61, height = 40
        var pixels: [UInt8] = []
        for pixel in 0..<(width * height) {
            let color = pixel % colors
            pixels += [UInt8(color & 255), UInt8(color >> 8), 7, color % 3 == 1 ? 100 : 255]
        }
        var encoder = PNGEncoder(.level(6), reductions: .palette), decoder = PNGDecoder(), file = ByteBuffer(capacity: 0)
        try encoder.encode(pixels.span.bytes, width: width, height: height, as: .rgba8, appendingTo: &file)
        let bytes = file.unread.withUnsafeBytes { Array($0) }
        let info = try PNGInfo(bytes.span.bytes)
        #expect(info.colorType == (colors > 256 ? .rgba : .palette))
        #expect(info.bitDepth == (colors <= 2 ? 1 : colors <= 4 ? 2 : colors <= 16 ? 4 : 8))
        if colors <= 256 { #expect(info.palette?.count == colors * 3 && info.transparency?.count ?? 0 == (0..<colors).count { $0 % 3 == 1 }) }
        #expect(try decoded(bytes, as: .rgba8, with: &decoder).pixels == pixels)
    }

    // MARK: Colors

    @Test func writesColorSpaces() throws {
        let image = SourceImage(.rgba8, .opaqueGrays, width: 40, height: 40)
        let table = try ColorSpace(primaries: .adobeRGB, transfer: .table([0, 9000, 30000, 65535]))
        let gamma = try ColorSpace(primaries: .adobeRGB, transfer: #require(.gamma(2.2)))
        for (space, chunk) in [(.sRGB, "sRGB"), (.displayP3, "cICP"), (.bt2020PQ, "cICP"), (gamma, "iCCP"), (table, "iCCP")] as [(ColorSpace, String)] {
            for reductions in [[], [.opaqueAlpha, .gray]] as [PNGEncoder.Reductions] {
                var encoder = PNGEncoder(.fast, reductions: reductions), decoder = PNGDecoder()
                // (Twice: the second one has the profile's chunk already.)
                for _ in 0..<2 {
                    let file = try Self.check(image, with: &encoder, in: space, &decoder)
                    #expect(try Chunks(file).types.prefix(2) == ["IHDR", chunk])
                    let info = try PNGInfo(file.span.bytes)
                    let read = info.colorSpace(of: file.span.bytes)
                    #expect(!read.hasDamagedChunk && info.warnings.isEmpty)
                    #expect(try PNGColorChunk(read.space) == PNGColorChunk(space))
                    // Grays can't have a profile for colors.
                    #expect(info.colorType == (reductions.isEmpty ? .rgba : chunk == "iCCP" ? .rgb : .gray))
                }
            }
        }
        var encoder = PNGEncoder(.fast)
        #expect(try Chunks(image.encoded(with: &encoder)).types == ["IHDR", "IDAT", "IEND"])
        #expect(throws: BytesError.unsupported) { try SourceImage(.gray8, .noise, width: 4, height: 4).encoded(with: &encoder, in: gamma) }
    }

    // MARK: Memory

    /// A layout is changed after it was made: nothing is premultiplied without alpha, so that nothing is divided by the next pixel, or by what's after the last.
    @Test func layoutsWithoutAlphaArentPremultiplied() throws {
        for channels in [PixelLayout.Channels.gray, .rgb] {
            for depth in PixelLayout.Depth.allCases {
                var layout = PixelLayout(.rgba, depth: depth, isPremultiplied: true)
                layout.channels = channels
                #expect(layout == PixelLayout(channels, depth: depth))
                layout.isPremultiplied = true
                #expect(layout == PixelLayout(channels, depth: depth) && !layout.isPremultiplied)
                var decoder = PNGDecoder(), encoder = PNGEncoder(.fastest)
                _ = try Self.check(SourceImage(layout, .noise, width: 100, height: 3), with: &encoder, &decoder)
            }
        }
        var layout = PixelLayout.rgba8
        layout.isPremultiplied = true
        #expect(layout == .premultipliedRGBA8)
    }

    /// Whoever says stop isn't kept waiting by bands of fewer rows than there are between two looks, nor by the passes before the first band.
    @Test(arguments: [1, 3]) func stopsWithinABand(lanes: Int) {
        // Rows of more than a band each.
        let (width, height) = (20000, 8)
        let pixels = [UInt8](repeating: 9, count: width * height * 4)
        let none: PNGEncoder.Reductions = []
        for (reductions, checks) in [(none, 2), (none, height), (.all, 0), (.all, 1), (.all, 3)] as [(PNGEncoder.Reductions, Int)] {
            var encoder = PNGEncoder(.fast, reductions: reductions, lanes: lanes, bandByteCount: 64 << 10), file = ByteBuffer(capacity: 0)
            #expect(throws: BytesError.insufficientData, "\(reductions), \(checks)") {
                try encoder.encode(pixels.span.bytes, width: width, height: height, as: .rgba8, in: nil, rowByteCount: nil, appendingTo: &file, stopping: StopSignal(afterChecks: checks))
            }
        }
    }

    /// Rows that end where memory does: what's after a row is neither read nor written to the file.
    @Test(arguments: layouts) func readsNothingBeyondItsRows(_ layout: PixelLayout) throws {
        let region = GuardedRegion()
        for (width, height) in [(1, 3), (5, 3), (16, 2), (33, 7)] {
            let image = SourceImage(layout, .opaqueGrays, width: width, height: height, padding: 9)
            let other = SourceImage(layout, .opaqueGrays, width: width, height: height, padding: 9, filler: 0x17)
            for reductions in [[], .all] as [PNGEncoder.Reductions] {
                for compression in [.fastest, .fast, .level(1)] as [PNGEncoder.Compression] {
                    var encoder = PNGEncoder(compression, reductions: reductions)
                    let file = try image.encoded(with: &encoder)
                    #expect(try other.encoded(with: &encoder) == file)
                    for atEnd in [false, true] {
                        let memory = region.buffer(image.bytes.count, atEnd: atEnd)
                        memory.copyBytes(from: image.bytes)
                        let bytes = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(memory))
                        var guarded = ByteBuffer(capacity: 0)
                        try encoder.encode(bytes, width: width, height: height, as: layout, rowByteCount: image.rowByteCount, appendingTo: &guarded)
                        #expect(guarded.unread.withUnsafeBytes { Array($0) } == file)
                    }
                }
            }
        }
    }

    @Test(arguments: [1, 3]) func roomForAllButOneByte(lanes: Int) throws {
        for compression in [.fastest, .level(6)] as [PNGEncoder.Compression] {
            var encoder = PNGEncoder(compression, lanes: lanes, bandByteCount: 64 << 10)
            for image in [SourceImage(.rgba8, .smooth, width: 9, height: 7), SourceImage(.rgba8, .drawing, width: 300, height: 250)] {
                let file = try image.encoded(with: &encoder)
                #expect(try image.encoded(with: &encoder, room: file.count) == file)
                for room in [0, 1, 7, 32, 33, 60, file.count - 13, file.count - 12, file.count - 1] {
                    #expect(throws: BytesError.insufficientCapacity) { try image.encoded(with: &encoder, room: room) }
                }
            }
        }
    }

    /// Noise can't be compressed: it's never more than what's promised.
    @Test func noiseFits() throws {
        for (width, height) in [(1, 1), (3, 1), (70000, 3), (300, 700), (1, 5000)] {
            let image = SourceImage(.rgba8, .noise, width: width, height: height)
            for compression in [.fastest, .fast, .level(1), .level(9)] as [PNGEncoder.Compression] {
                var encoder = PNGEncoder(compression, bandByteCount: 64 << 10)
                let bound = encoder.maximumByteCount(width: width, height: height, as: .rgba8)
                let most = try #require(bound)
                #expect(try image.encoded(with: &encoder, room: most).count <= most)
            }
        }
    }

    @Test func refusesWhatCantBe() {
        var encoder = PNGEncoder(), file = ByteBuffer(capacity: 0)
        let pixels = [UInt8](repeating: 0, count: 4096)
        for (width, height, row, error) in [
            (0, 1, nil, .invalidValue), (1, 0, nil, .invalidValue), (-1, 1, nil, .invalidValue), (1, -1, nil, .invalidValue), (1 << 31, 1, nil, .invalidValue), (1, 1 << 31, nil, .invalidValue),
            (.max, .max, nil, .invalidValue), (10, 10, 39, .invalidValue), (10, 10, -1, .invalidValue), (1 << 28, 1, nil, .limitExceeded), (1 << 27, 1, nil, .insufficientData),
            (32, 33, nil, .insufficientData), (32, 32, 129, .insufficientData), (1, (1 << 31) - 1, .max, .insufficientData), (1, (1 << 31) - 1, 1 << 40, .insufficientData),
        ] as [(Int, Int, Int?, BytesError)] {
            #expect(throws: error, "\(width) x \(height)") { try encoder.encode(pixels.span.bytes, width: width, height: height, rowByteCount: row, appendingTo: &file) }
        }
        #expect(file.unread.byteCount == 0)
        let bounds = (encoder.maximumByteCount(width: 0, height: 1, as: .rgba8), encoder.maximumByteCount(width: 1 << 31, height: 1, as: .rgba8))
        #expect(bounds == (nil, nil))
        #expect(throws: Never.self) { try encoder.encode(pixels.span.bytes, width: 32, height: 32, appendingTo: &file) }
    }

    @Test func releasesMemory() throws {
        var encoder = PNGEncoder(.level(3), reductions: .all, lanes: 2), decoder = PNGDecoder()
        let image = SourceImage(.rgba8, .fewColors, width: 90, height: 90)
        let first = try Self.check(image, with: &encoder, &decoder)
        encoder.releaseMemory()
        #expect(try Self.check(image, with: &encoder, &decoder) == first)
    }
}

/// Many sizes, bands, and lanes.
@Suite(.bulk)
struct PNGEncoderBulkTests {
    @Test(arguments: PNGEncoderTests.layouts) func everything(_ layout: PixelLayout) throws {
        var decoder = PNGDecoder(), seed: UInt64 = 0
        for compression in PNGEncoderTests.settings {
            for reductions in [[], .all] as [PNGEncoder.Reductions] {
                var encoder = PNGEncoder(compression, reductions: reductions), parallel = PNGEncoder(compression, reductions: reductions, lanes: 5, bandByteCount: 64 << 10)
                for content in SourceImage.Content.allCases {
                    for width in Array(1...34) + [255, 1021] {
                        seed += 1
                        _ = try PNGEncoderTests.check(SourceImage(layout, content, width: width, height: 1 + Int(seed % 23), padding: Int(seed % 9), seed: seed), with: &encoder, &decoder)
                    }
                    _ = try PNGEncoderTests.check(SourceImage(layout, content, width: 333, height: 401, seed: seed), with: &parallel, &decoder)
                }
            }
        }
    }
}
