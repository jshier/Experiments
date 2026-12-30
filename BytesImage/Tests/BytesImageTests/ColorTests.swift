//
//  ColorTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import BytesImageTestSupport
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// Decodes a file in a space, all of it with one decoder.
func converted(
    _ file: [UInt8], as format: PixelFormat, in space: ColorSpace?, orientation: Orientation = .up, with decoder: inout PNGDecoder
) throws(BytesError) -> (pixels: [UInt8], info: PNGInfo) {
    let info = try PNGInfo(file.span.bytes)
    let row = info.rowByteCount(as: format, orientation: orientation)
    let guarded = 40
    let count = row * info.size(orientation).height
    var memory = [UInt8](repeating: 0xA5, count: count + 2 * guarded)
    var result: PNGInfo
    do {
        var span = memory.mutableSpan
        var bytes = span.mutableBytes
        var room = bytes._mutatingExtracting(guarded..<(guarded + count))
        result = try decoder.decode(file.span.bytes, as: format, in: space, orientation: orientation, into: &room)
    }
    #expect(memory.prefix(guarded).allSatisfy { $0 == 0xA5 } && memory.suffix(guarded).allSatisfy { $0 == 0xA5 }, "Written outside of the output")
    result.warnings.formUnion(info.warnings)
    return (Array(memory[guarded..<(guarded + count)]), result)
}

/// Colors by the textbook, in `Double`, sharing no code with the library.
enum Reference {
    static func light(_ x: Double) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
    static func sample(_ y: Double) -> Double {
        let y = min(max(y, 0), 1)
        return y <= 0.0031308 ? y * 12.92 : 1.055 * pow(y, 1 / 2.4) - 0.055
    }

    /// Display P3's light as sRGB's (CSS Color 4 has the same numbers).
    static let p3ToSRGB = [
        [1.2249401762805598, -0.22494017628055996, 0], [-0.042056954709688163, 1.0420569547096881, 0], [-0.019637554590334432, -0.078636045550631889, 1.0982736001409663],
    ]
    static let bt2020ToSRGB = [
        [1.6604910021084345, -0.58764113878854951, -0.072849863319884883], [-0.12455047452159074, 1.1328998971259603, -0.0083494226043694768],
        [-0.018150763354905303, -0.10057889800800739, 1.1187296613629127],
    ]
    static func multiply(_ matrix: [[Double]], _ color: [Double]) -> [Double] { matrix.map { $0[0] * color[0] + $0[1] * color[1] + $0[2] * color[2] } }
    static func p3InSRGB(_ color: [Double]) -> [Double] { multiply(p3ToSRGB, color.map(light)).map(sample) }
}

/// Noise of a type, with a `cICP` chunk or another.
private func image(_ colorType: Int, _ depth: Int, width: Int = 67, height: Int = 41, seed: UInt64 = 5) -> TestImage {
    var generator = SplitMix64(seed: seed)
    return TestImage(width: width, height: height, colorType: colorType, depth: depth, using: &generator)
}

private let displayP3: (String, [UInt8]) = ("cICP", [12, 13, 0, 1])

private func halves(_ bytes: [UInt8]) -> [Double] { bytes.chunked(2).map { Double(Float16(bitPattern: UInt16($0[0]) | UInt16($0[1]) << 8)) } }

struct ColorConversionTests {
    /// Every type and depth, P3 to sRGB, against the formulas: a rounding's difference at most, alpha as it is, and transparent colors told by the file's.
    @Test(arguments: kinds.indices)
    func everyTypeAgainstTheFormulas(kind: Int) throws {
        var image = image(kinds[kind].colorType, kinds[kind].depth, seed: UInt64(kind))
        if image.colorType == 0 || image.colorType == 2 { image.transparency = Array(image.samples.prefix(image.channels)) }
        if image.colorType == 3 { image.transparency = [0, 100, 200].prefix(image.palette.count).map(\.self) }
        let file = image.file(extra: []).inserting(displayP3)
        let source = image.rgba16.chunked(8).map { pixel in pixel.chunked(2).map { Double(UInt16($0[0]) | UInt16($0[1]) << 8) / 65535 } }
        let expected = source.map { Reference.p3InSRGB(Array($0.prefix(3))) + [$0[3]] }
        let light = source.map { Reference.multiply(Reference.p3ToSRGB, $0.prefix(3).map(Reference.light)) + [$0[3]] }
        var decoder = PNGDecoder()
        for format in PixelFormat.allCases where format != .native && (format != .gray8 || image.colorType % 4 == 0) {
            let pixels = try converted(file, as: format, in: .sRGB, with: &decoder).pixels
            switch format {
            case .rgba16:
                for (index, bytes) in pixels.chunked(2).enumerated() {
                    let value = Double(UInt16(bytes[0]) | UInt16(bytes[1]) << 8)
                    #expect(abs(value - expected[index / 4][index % 4] * 65535) < 1.6, "\(format) at \(index)")
                }
            case .rgba16Float:
                for (index, value) in halves(pixels).enumerated() { #expect(abs(value - light[index / 4][index % 4]) < 6e-4, "\(format) at \(index)") }
            default:
                let count = format.bytesPerPixel ?? 0
                for (index, pixel) in pixels.chunked(count).enumerated() {
                    var color = expected[index].map { $0 * 255 }
                    // (16 bits lose the lower 8 of alpha, as without a space.)
                    color[3] = Double(Int(source[index][3] * 65535 + 0.5) >> 8)
                    if format == .premultipliedRGBA8 || format == .premultipliedBGRA8 { for lane in 0..<3 { color[lane] = color[lane].rounded() * color[3] / 255 } }
                    if format == .bgra8 || format == .premultipliedBGRA8 { color.swapAt(0, 2) }
                    for lane in 0..<count { #expect(abs(Double(pixel[lane]) - color[lane]) < (lane == 3 ? 0.01 : 1.6), "\(format) at \(index)") }
                }
            }
        }
    }

    /// All grays stay grays, whatever the space's color.
    @Test func graysStayGray() throws {
        let gray = TestImage(width: 256, height: 1, colorType: 2, depth: 8, samples: (0..<256).flatMap { [UInt16($0), UInt16($0), UInt16($0)] })
        var decoder = PNGDecoder()
        for points in [[12, 13, 0, 1], [9, 1, 0, 1], [1, 4, 0, 1], [5, 8, 0, 1], [11, 5, 0, 1]] as [[UInt8]] {
            let pixels = try converted(gray.file().inserting(("cICP", points)), as: .rgb8, in: .sRGB, with: &decoder).pixels.chunked(3)
            #expect(pixels.allSatisfy { $0[0] == $0[1] && $0[1] == $0[2] }, "\(points)")
            #expect(pixels.first == [0, 0, 0] && pixels.last == [255, 255, 255])
        }
    }

    /// The same space, or one that comes to the same: the pixels as without a space, in every format that can have them.
    @Test func theSameSpaceChangesNothing() throws {
        var decoder = PNGDecoder()
        for (chunk, space) in try [
            (displayP3, .displayP3), (("sRGB", [0]), .sRGB), (("cICP", [1, 13, 0, 1]), .sRGB), (("cICP", [9, 16, 0, 1]), .bt2020PQ), (("cICP", [9, 18, 0, 1]), .bt2020HLG),
            (("iCCP", TestImage.profileChunk(ICCProfile(.displayP3).bytes)), .displayP3), (("tEXt", [65, 0]), .sRGB),
        ] as [((String, [UInt8]), ColorSpace)] {
            for (colorType, depth) in [(2, 8), (6, 8), (6, 16), (3, 8), (0, 8)] {
                let file = image(colorType, depth).file().inserting(chunk)
                for format in [PixelFormat.rgba8, .premultipliedBGRA8, .rgba16] {
                    let plain = try converted(file, as: format, in: nil, with: &decoder).pixels
                    #expect(try converted(file, as: format, in: space, with: &decoder).pixels == plain, "\(chunk.0) \(colorType) \(depth) \(format)")
                }
            }
        }
    }

    /// Light brighter than white goes nowhere but into floats, or into PQ and HLG in 16 bits.
    @Test func highDynamicRangeNeedsRoom() throws {
        var decoder = PNGDecoder()
        let file = image(2, 16).file().inserting(("cICP", [9, 16, 0, 1]))
        for format in PixelFormat.allCases where format != .rgba16Float && format != .native {
            #expect(throws: BytesError.unsupported) { _ = try converted(file, as: format, in: .displayP3, with: &decoder) }
        }
        #expect(throws: BytesError.unsupported) { _ = try converted(file, as: .native, in: .sRGB, with: &decoder) }
        _ = try converted(file, as: .rgba16Float, in: .displayP3, with: &decoder)
        // There and back.
        let hlg = try converted(file, as: .rgba16, in: .bt2020HLG, with: &decoder)
        #expect(hlg.pixels.count == 67 * 41 * 8)
        // A decoder that failed goes on.
        #expect(throws: BytesError.unsupported) { _ = try converted(file, as: .rgba8, in: .sRGB, with: &decoder) }
        _ = try converted(image(2, 8).file().inserting(displayP3), as: .rgba8, in: .sRGB, with: &decoder)
    }

    /// PQ and HLG to light, by their standards' formulas: 203 nits are 1.
    @Test func brightLightByTheFormulas() throws {
        let values = [[0.0, 0, 0], [0.25, 0.5, 0.75], [0.5806, 0.5806, 0.5806], [1, 0.2, 0.1], [0.1, 0.9, 0.4], [1, 1, 1], [0.75, 0.75, 0.75]]
        let test = TestImage(width: values.count, height: 1, colorType: 2, depth: 16, samples: values.flatMap { $0.map { UInt16($0 * 65535) } })
        func pq(_ x: Double) -> Double {
            let power = pow(x, 1 / 78.84375)
            return pow(max(power - 0.8359375, 0) / (18.8515625 - 18.6875 * power), 1 / 0.1593017578125) * 10000 / 203
        }
        func scene(_ x: Double) -> Double { x <= 0.5 ? x * x / 3 : (exp((x - 0.55991073) / 0.17883277) + 0.28466892) / 12 }
        var decoder = PNGDecoder()
        for isPQ in [true, false] {
            let pixels = try halves(converted(test.file().inserting(("cICP", [9, isPQ ? 16 : 18, 0, 1])), as: .rgba16Float, in: .linearBT2020, with: &decoder).pixels)
            let inSRGB = try halves(converted(test.file().inserting(("cICP", [9, isPQ ? 16 : 18, 0, 1])), as: .rgba16Float, in: .sRGB, with: &decoder).pixels)
            for (index, value) in values.enumerated() {
                var light = value.map { isPQ ? pq($0) : scene($0) }
                if !isPQ {
                    let y = 0.2627 * light[0] + 0.6780 * light[1] + 0.0593 * light[2]
                    light = light.map { $0 * pow(max(y, 1e-9), 0.2) * 1000 / 203 }
                }
                let other = Reference.multiply(Reference.bt2020ToSRGB, light)
                for lane in 0..<3 {
                    #expect(abs(pixels[index * 4 + lane] - light[lane]) <= max(light.max()!, 1) * 2e-3, "\(isPQ ? "PQ" : "HLG") \(value)")
                    #expect(abs(inSRGB[index * 4 + lane] - other[lane]) <= max(light.max()!, 1) * 3e-3, "\(isPQ ? "PQ" : "HLG") \(value) in sRGB")
                }
            }
        }
    }

    /// PQ to HLG and back in 16 bits, for light that HLG has.
    @Test func betweenPQAndHLG() throws {
        var generator = SplitMix64(seed: 9)
        let samples = (0..<300).map { _ in UInt16.random(in: 0...45000, using: &generator) }
        let test = TestImage(width: 100, height: 1, colorType: 2, depth: 16, samples: samples)
        var decoder = PNGDecoder()
        let hlg = try converted(test.file().inserting(("cICP", [9, 16, 0, 1])), as: .rgba16, in: .bt2020HLG, with: &decoder).pixels
        let words = hlg.chunked(2).enumerated().filter { $0.offset % 4 < 3 }.map { UInt16($0.element[0]) | UInt16($0.element[1]) << 8 }
        let again = TestImage(width: 100, height: 1, colorType: 2, depth: 16, samples: words)
        let pq = try converted(again.file().inserting(("cICP", [9, 18, 0, 1])), as: .rgba16, in: .bt2020PQ, with: &decoder).pixels
        for (index, bytes) in pq.chunked(2).enumerated() where index % 4 < 3 {
            #expect(abs(Int(UInt16(bytes[0]) | UInt16(bytes[1]) << 8) - Int(samples[index / 4 * 3 + index % 4])) <= 40, "\(index)")
        }
    }

    /// 16 to 235 of 255 are black to white; light goes on beyond.
    @Test func narrowRange() throws {
        var decoder = PNGDecoder()
        let test = TestImage(width: 4, height: 1, colorType: 2, depth: 8, samples: [16, 16, 16, 235, 235, 235, 0, 0, 0, 255, 255, 255])
        let file = test.file().inserting(("cICP", [1, 13, 0, 0]))
        let pixels = try converted(file, as: .rgb8, in: .sRGB, with: &decoder).pixels
        #expect(pixels == [0, 0, 0, 255, 255, 255, 0, 0, 0, 255, 255, 255])
        let light = try halves(converted(file, as: .rgba16Float, in: .sRGB, with: &decoder).pixels)
        #expect(light[8] < 0 && light[12] > 1.1)
        let deep = TestImage(width: 2, height: 1, colorType: 2, depth: 16, samples: [4096, 4096, 4096, 60160, 60160, 60160])
        #expect(try converted(deep.file().inserting(("cICP", [1, 13, 0, 0])), as: .rgb8, in: .sRGB, with: &decoder).pixels == [0, 0, 0, 255, 255, 255])
    }

    /// Floats are light whatever the space's curve is: 1 is white in HLG's as in PQ's and linear ones.
    @Test func whiteIsOneInFloats() throws {
        var decoder = PNGDecoder()
        let test = TestImage(width: 3, height: 1, colorType: 2, depth: 16, samples: [0, 0, 0, 30000, 30000, 30000, 65535, 65535, 65535])
        let expected = [0, Reference.light(30000 / 65535.0), 1]
        for space in [ColorSpace.linearBT2020, .bt2020PQ, .bt2020HLG] {
            let light = try halves(converted(test.file(), as: .rgba16Float, in: space, with: &decoder).pixels)
            for index in 0..<12 where index % 4 < 3 { #expect(abs(light[index] - expected[index / 4]) < 1e-3, "\(index)") }
        }
        // HLG itself, brightest: 1,000 nits.
        let bright = try halves(converted(test.file().inserting(("cICP", [9, 18, 0, 1])), as: .rgba16Float, in: .bt2020HLG, with: &decoder).pixels)
        #expect(abs(bright[8] - 1000 / 203.0) < 0.01)
    }

    /// Black is 0 in 16 bits, however steeply a curve starts there.
    @Test func blackStaysBlack() throws {
        var decoder = PNGDecoder()
        for depth in [8, 16] {
            let test = TestImage(width: 1, height: 1, colorType: 2, depth: depth, samples: [0, 0, 0])
            for space in try [
                .adobeRGB, .bt2020PQ, .bt2020HLG, .displayP3, .bt2020, ColorSpace(primaries: .sRGB, transfer: #require(.gamma(2.6))),
                ColorSpace(primaries: .sRGB, transfer: #require(.gamma(2.8))),
            ] as [ColorSpace] {
                #expect(try converted(test.file(), as: .rgba16, in: space, with: &decoder).pixels == [0, 0, 0, 0, 0, 0, 255, 255], "\(depth)")
            }
        }
    }

    /// Curves whose straight part goes on beyond white, or ends before black.
    @Test func targetsWithStraightPartsBeyondTheEnds() throws {
        var decoder = PNGDecoder()
        let test = TestImage(width: 3, height: 1, colorType: 2, depth: 16, samples: [0, 0, 0, 20000, 20000, 20000, 65535, 65535, 65535])
        func words(_ curve: ColorSpace.ParametricCurve?) throws -> [Int] {
            let space = try ColorSpace(primaries: .sRGB, transfer: .parametric(#require(curve)))
            return try converted(test.file(), as: .rgba16, in: space, with: &decoder).pixels.chunked(2).enumerated().filter { $0.offset % 4 == 0 }.map { Int(UInt16($0.element[0]) | UInt16($0.element[1]) << 8) }
        }
        // Light is half the sample all the way: twice as much is needed, and white is the most there is.
        let half = try words(.init(g: 1, c: 0.5, d: 1.5))
        #expect(half[0] == 0 && half[2] == 65535)
        #expect(abs(Double(half[1]) - Reference.light(20000 / 65535.0) * 2 * 65535) < 3)
        // Black gives light here already: the darkest sample is as near as it gets.
        #expect(try words(.init(g: 1, b: 0.5, c: 1, d: -0.1))[0] == 0)
    }

    /// Light of a narrow range goes on to 1.28, times what a target's matrix makes of it: a trap where it didn't fit in 32 bits.
    @Test func brightNarrowLightWithASteepMatrix() throws {
        var decoder = PNGDecoder()
        let test = TestImage(width: 256, height: 1, colorType: 2, depth: 8, samples: (0..<256).flatMap { [UInt16($0), UInt16(255 - $0), UInt16($0)] })
        // Red is `most` times each of sRGB's channels, green and blue are two of them: the primaries are what gives that.
        let sRGB = [[0.4361, 0.2225, 0.0139], [0.3851, 0.7169, 0.0971], [0.1431, 0.0606, 0.7139]]
        func color(_ red: Double, _ green: Double, _ blue: Double) -> [Double] { (0..<3).map { sRGB[0][$0] * red + sRGB[1][$0] * green + sRGB[2][$0] * blue } }
        for most in [20, 29.5, 30.5, 35, 39.5, 41] as [Double] {
            let profile = TestProfile.matrix([color(0, 0, 1 / most), color(1, 0, -1), color(0, 1, -1)], [TestProfile.curve([])])
            let space = try ColorSpace(ICCProfile(profile.bytes.span.bytes))
            for transfer in [1, 4, 5, 8] as [UInt8] {
                let file = test.file().inserting(("cICP", [1, transfer, 0, 0]))
                let pixels = try converted(file, as: .rgb8, in: space, with: &decoder).pixels
                // The same as by floats.
                let light = try halves(converted(file, as: .rgba16Float, in: space, with: &decoder).pixels)
                for (index, pixel) in pixels.chunked(3).enumerated() {
                    for lane in 0..<3 { #expect(abs(Double(pixel[lane]) - min(max(light[index * 4 + lane], 0), 1) * 255) < 3.5, "\(most) \(transfer) \(index)") }
                }
            }
        }
    }

    /// Images of grays go into a space of grays, whatever says what their grays are.
    @Test func graysIntoGrays() throws {
        var profile = TestProfile()
        (profile.space, profile.tags) = ("GRAY", [("kTRC", TestProfile.curve([UInt16(1.8 * 256)]))])
        let space = try ColorSpace(ICCProfile(profile.bytes.span.bytes))
        let test = TestImage(width: 256, height: 1, colorType: 0, depth: 8, samples: (0..<256).map { UInt16($0) })
        var decoder = PNGDecoder()
        for (chunk, light) in [
            (("tEXt", [65, 0]), Reference.light), (("gAMA", TestProfile.big(50000, 4)), { $0 * $0 }), (("cICP", [12, 13, 0, 1]), Reference.light),
        ] as [((String, [UInt8]), (Double) -> Double)] {
            for (format, count) in [(PixelFormat.gray8, 1), (.rgba8, 4)] {
                let pixels = try converted(test.file().inserting(chunk), as: format, in: space, with: &decoder).pixels
                for index in 0..<256 { #expect(abs(Double(pixels[index * count]) - pow(light(Double(index) / 255), 1 / Double(1.8.rounded256)) * 255) < 1.1, "\(chunk.0) \(index)") }
            }
        }
        #expect(throws: BytesError.unsupported) { _ = try converted(image(2, 8).file(), as: .rgba8, in: space, with: &decoder) }
    }

    /// A gray profile over Lab has lightness, not light: by its table, its power, and as a target.
    @Test func grayProfilesOfLightness() throws {
        func light(_ lightness: Double) -> Double { lightness <= 0.08 ? lightness * 100 * 27 / 24389 : pow((lightness * 100 + 16) / 116, 3) }
        let test = TestImage(width: 256, height: 1, colorType: 0, depth: 8, samples: (0..<256).map { UInt16($0) })
        var decoder = PNGDecoder()
        for (curve, lightness) in [
            (TestProfile.curve([]), { $0 }), (TestProfile.curve([0, 65535]), { $0 }), (TestProfile.curve([512]), { $0 * $0 }), (TestProfile.parametric(0, [2]), { $0 * $0 }),
        ] as [([UInt8], (Double) -> Double)] {
            var profile = TestProfile()
            (profile.space, profile.connection, profile.tags) = ("GRAY", "Lab ", [("wtpt", TestProfile.xyz(0.9642, 1, 0.8249)), ("kTRC", curve)])
            let file = test.file().inserting(("iCCP", TestImage.profileChunk(profile.bytes)))
            let pixels = try converted(file, as: .rgba8, in: .sRGB, with: &decoder).pixels
            for index in 0..<256 { #expect(abs(Double(pixels[index * 4]) - Reference.sample(light(lightness(Double(index) / 255))) * 255) < 1.1, "\(index)") }
            // And back.
            let space = try ColorSpace(ICCProfile(profile.bytes.span.bytes))
            let back = try converted(test.file(), as: .rgba16, in: space, with: &decoder).pixels
            for index in 16..<256 {
                let sample = Double(UInt16(back[index * 8]) | UInt16(back[index * 8 + 1]) << 8) / 65535
                #expect(abs(light(lightness(sample)) - Reference.light(Double(index) / 255)) < 1e-4, "\(index)")
            }
        }
    }

    /// The same with threads, interlaced, and after images of other spaces with the same decoder.
    @Test func inAnyWayTheSame() throws {
        var one = PNGDecoder()
        let image = image(6, 8, width: 700, height: 300)
        let file = image.file(level: 0).inserting(displayP3)
        let expected = try converted(file, as: .premultipliedRGBA8, in: .sRGB, with: &one).pixels
        var several = PNGDecoder(lanes: 4)
        #expect(try converted(file, as: .premultipliedRGBA8, in: .sRGB, with: &several).pixels == expected)
        #expect(try converted(image.file(isInterlaced: true).inserting(displayP3), as: .premultipliedRGBA8, in: .sRGB, with: &one).pixels == expected)
        _ = try converted(file, as: .rgba8, in: .bt2020, with: &one)
        #expect(try converted(file, as: .premultipliedRGBA8, in: .sRGB, with: &one).pixels == expected)
        one.releaseMemory()
        #expect(try converted(file, as: .premultipliedRGBA8, in: .sRGB, with: &one).pixels == expected)
    }

    /// Two profiles in turn, of the same length, whose tables differ: nothing of one is used for the other.
    @Test func profilesInTurn() throws {
        func file(_ power: Double) -> [UInt8] {
            let entries = (0..<256).map { UInt16((pow(Double($0) / 255, power) * 65535).rounded()) }
            let profile = TestProfile.matrix([[0.4361, 0.2225, 0.0139], [0.3851, 0.7169, 0.0971], [0.1431, 0.0606, 0.7139]], [TestProfile.curve(entries)])
            return image(2, 8).file().inserting(("iCCP", TestImage.profileChunk(profile.bytes)))
        }
        let files = [file(1.8), file(2.6)]
        let alone = try files.map { file in
            var decoder = PNGDecoder()
            return try converted(file, as: .rgba8, in: .sRGB, with: &decoder).pixels
        }
        #expect(alone[0] != alone[1])
        var decoder = PNGDecoder(verifiesChecksums: false)
        for round in 0..<4 { #expect(try converted(files[round % 2], as: .rgba8, in: .sRGB, with: &decoder).pixels == alone[round % 2]) }
    }
}

private extension Double {
    /// As a profile has it: in 256ths.
    var rounded256: Double { (self * 256).rounded(.down) / 256 }
}

extension [UInt8] {
    /// A PNG with a chunk after its header.
    func inserting(_ chunk: (String, [UInt8])) -> [UInt8] { Array(prefix(33)) + TestImage.chunk(chunk.0, chunk.1) + dropFirst(33) }
}

struct ColorChunkTests {
    private func described(_ chunks: [(String, [UInt8])], colorType: Int = 2) throws -> PNGInfo.ColorDescription {
        let file = chunks.reversed().reduce(image(colorType, 8, width: 3, height: 3).file()) { $0.inserting($1) }
        return try PNGInfo(file.span.bytes).colorSpace(of: file.span.bytes)
    }

    private func words(_ values: [Int]) -> [UInt8] { values.flatMap { TestProfile.big($0, 4) } }
    private var chromaticities: [UInt8] { words([31270, 32900, 68000, 32000, 26500, 69000, 15000, 6000]) }

    @Test func precedence() throws {
        let profile = try ICCProfile(.adobeRGB).bytes
        let all: [(String, [UInt8])] = [
            ("gAMA", words([100_000])), ("cHRM", chromaticities), ("sRGB", [1]), ("iCCP", TestImage.profileChunk(profile)), ("cICP", [9, 16, 0, 1]),
        ]
        #expect(try described(all).origin == .codePoints)
        #expect(try described(all).space == .bt2020PQ)
        #expect(try described(Array(all.prefix(4))).origin == .profile)
        #expect(try described(Array(all.prefix(4))).space == ColorSpace(ICCProfile(.adobeRGB)))
        #expect(try described(Array(all.prefix(3))).origin == .sRGB)
        let gamma = try described(Array(all.prefix(2)))
        #expect(gamma.origin == .gamma)
        #expect(gamma.space == .linearDisplayP3)
        #expect(try described([]).origin == .assumed)
        #expect(try described([]).space == .sRGB)
        #expect(try described([("cHRM", chromaticities)]).space == .displayP3)
        #expect(try described([("gAMA", words([45455]))]).origin == .gamma)
    }

    @Test func whatIsPassedOver() throws {
        // Unspecified points: the next chunk, without damage. A matrix PNG doesn't have: damage.
        for (points, isDamage) in [([2, 2, 0, 1], false), ([1, 13, 1, 1], true), ([1, 13, 0, 2], true), ([99, 13, 0, 1], false)] as [([UInt8], Bool)] {
            let result = try described([("cICP", points), ("sRGB", [0])])
            #expect(result.origin == .sRGB)
            #expect(result.hasDamagedChunk == isDamage, "\(points)")
        }
        // Gray and RGB profiles are for images of their kind.
        var gray = TestProfile()
        (gray.space, gray.tags) = ("GRAY", [("wtpt", TestProfile.xyz(0.9642, 1, 0.8249)), ("kTRC", TestProfile.curve([UInt16(1.8 * 256)]))])
        #expect(try described([("iCCP", TestImage.profileChunk(gray.bytes))], colorType: 0).origin == .profile)
        for (profile, colorType) in try [(gray.bytes, 2), (gray.bytes, 3), (ICCProfile(.sRGB).bytes, 0), (ICCProfile(.sRGB).bytes, 4)] {
            let result = try described([("iCCP", TestImage.profileChunk(profile))], colorType: colorType == 3 ? 6 : colorType)
            #expect(result.origin == .assumed && result.hasDamagedChunk)
        }
        // Powers and places that make no sense.
        for chunks in [
            [("gAMA", words([1]))], [("cHRM", words([31270, 0, 68000, 32000, 26500, 69000, 15000, 6000]))], [("cHRM", words([31270, 32900, 10000, 10000, 20000, 20000, 30000, 30000]))],
            [("cHRM", words([Int(UInt32.max), Int(UInt32.max), 68000, 32000, 26500, 69000, 15000, 6000]))], [("cHRM", words(Array(repeating: 0, count: 8)))],
        ] as [[(String, [UInt8])]] {
            let result = try described(chunks)
            #expect(result.origin == .assumed && result.hasDamagedChunk && result.space == .sRGB, "\(chunks)")
        }
    }

    /// What an encoder writes for a space is that space to the reader.
    @Test func chunksForEncoders() throws {
        #expect(try PNGColorChunk(.sRGB) == .sRGB)
        #expect(try PNGColorChunk(.displayP3) == .cICP([12, 13, 0, 1]))
        #expect(try PNGColorChunk(.bt2020HLG) == .cICP([9, 18, 0, 1]))
        let own = try ColorSpace(primaries: .adobeRGB, transfer: .table([0, 9000, 30000, 65535]))
        for space in try [.sRGB, .displayP3, .linearSRGB, .bt2020PQ, .adobeRGB, own, ColorSpace(ICCProfile(.adobeRGB))] {
            let chunk: (String, [UInt8]) = switch try PNGColorChunk(space) {
            case .sRGB: ("sRGB", [1])
            case let .cICP(points): ("cICP", [points.x, points.y, points.z, points.w])
            case let .iCCP(profile): ("iCCP", TestImage.profileChunk(profile))
            }
            let result = try described([chunk])
            #expect(!result.hasDamagedChunk && result.origin != .assumed)
            // (A profile's numbers are rounded: the same in 8 bits is what counts.)
            var decoder = PNGDecoder()
            let image = image(6, 8)
            guard !space.isHighDynamicRange else { continue }
            #expect(try converted(image.file().inserting(chunk), as: .rgba8, in: space, with: &decoder).pixels == image.rgba8, "\(chunk.0)")
        }
        #expect(throws: BytesError.unsupported) { try PNGColorChunk(.adobeRGB, isGray: true) }
        #expect(try PNGColorChunk(.linearSRGB, isGray: true) == .cICP([1, 8, 0, 1]))
    }

    /// Curves with numbers that a profile can't have, 16 bits before the point and 16 after it.
    @Test func numbersThatNoProfileHas() throws {
        for curve in [ColorSpace.ParametricCurve(g: 1e-6), .init(g: 1, c: 90000, d: 0.5)] {
            let space = try ColorSpace(primaries: .sRGB, transfer: .parametric(#require(curve)))
            #expect(throws: BytesError.unsupported) { _ = try ICCProfile(space) }
        }
    }

    /// The decoder goes on without a damaged profile, and says so.
    @Test func damagedProfileIsAWarning() throws {
        var decoder = PNGDecoder()
        let image = image(6, 8)
        var profile = try ICCProfile(.displayP3).bytes
        profile[36] = 0
        for contents in try [TestImage.profileChunk(profile), [65, 0, 0, 1, 2, 3, 4], [65, 0, 1, 0x78, 0x9C], Array(repeating: 65, count: 100), Array(TestImage.profileChunk(ICCProfile(.displayP3).bytes).prefix(200))] {
            let result = try converted(image.file().inserting(("iCCP", contents)), as: .rgba8, in: .sRGB, with: &decoder)
            #expect(result.info.warnings == .damagedAncillaryChunk)
            #expect(result.pixels == image.rgba8)
            // Nobody asked: nobody looks.
            #expect(try converted(image.file().inserting(("iCCP", contents)), as: .rgba8, in: nil, with: &decoder).info.warnings.isEmpty)
        }
    }

    /// Two megabytes of zeros in two kilobytes, a size that isn't there, and one beyond the limit.
    @Test func profilesThatInflate() throws {
        var bomb = TestProfile.big(2_000_000, 4) + [UInt8](repeating: 0, count: 1_999_996)
        #expect(try described([("iCCP", TestImage.profileChunk(bomb))]).hasDamagedChunk)
        bomb.replaceSubrange(0..<4, with: TestProfile.big(17 << 20, 4))
        let file = image(2, 8).file().inserting(("iCCP", TestImage.profileChunk(bomb)))
        let info = try PNGInfo(file.span.bytes)
        #expect(throws: BytesError.limitExceeded) { try info.profileContents(of: file.span.bytes) }
        bomb.replaceSubrange(0..<4, with: TestProfile.big(3_000_000, 4))
        let short = image(2, 8).file().inserting(("iCCP", TestImage.profileChunk(bomb)))
        #expect(throws: BytesError.insufficientData) { try PNGInfo(short.span.bytes).profileContents(of: short.span.bytes) }
        // Damage after all that the profile says it has: the same whatever the decoder has had before, a large profile among it.
        let own = try ICCProfile(.displayP3).bytes
        var filler = SplitMix64(seed: 3)
        // A stored block of 9,000 bytes, and one of a type that isn't.
        let block = own + (own.count..<9000).map { _ in UInt8.random(in: 0...255, using: &filler) }
        let sizes = [UInt8(9000 & 255), UInt8(9000 >> 8), UInt8(~9000 & 255), UInt8(~9000 >> 8 & 255)]
        let damaged = image(2, 8).file().inserting(("iCCP", [65, 0, 0, 0x78, 0x01, 0] + sizes + block + [7, 0, 0, 0, 0, 0, 0, 0]))
        var fresh = PNGDecoder()
        let alone = try converted(damaged, as: .rgba8, in: .sRGB, with: &fresh)
        #expect(alone.info.warnings.isEmpty)
        var used = PNGDecoder()
        let noise = (0..<20000).map { _ in UInt16.random(in: 0...65535, using: &filler) }
        let long = TestProfile.matrix([[0.4361, 0.2225, 0.0139], [0.3851, 0.7169, 0.0971], [0.1431, 0.0606, 0.7139]], [TestProfile.curve(noise)]).bytes
        _ = try converted(image(2, 8).file().inserting(("iCCP", TestImage.profileChunk(long))), as: .rgba8, in: .sRGB, with: &used)
        let after = try converted(damaged, as: .rgba8, in: .sRGB, with: &used)
        #expect(after.pixels == alone.pixels && after.info.warnings.isEmpty)
        // One of more than the first 8 KB.
        let entries = (0..<4096).map { UInt16($0 * 65535 / 4095) }
        let large = TestProfile.matrix([[0.4361, 0.2225, 0.0139], [0.3851, 0.7169, 0.0971], [0.1431, 0.0606, 0.7139]], (0..<3).map { _ in TestProfile.curve(entries) }).bytes
        let whole = image(2, 8).file().inserting(("iCCP", TestImage.profileChunk(large)))
        #expect(try PNGInfo(whole.span.bytes).profileContents(of: whole.span.bytes) == large)
        #expect(try described([("iCCP", TestImage.profileChunk(large))]).origin == .profile)
    }
}
