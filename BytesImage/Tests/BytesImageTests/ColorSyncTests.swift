//
//  ColorSyncTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

#if canImport(ColorSync)
import Bytes
import BytesImage
import BytesImageTestSupport
import BytesTestSupport

// (Its constants are variables to Swift.)
@preconcurrency import ColorSync
import CoreGraphics
import Foundation
import Testing

/// The library's colors against the system's, on the system's own profiles and on ones made here.
struct ColorSyncTests {
    /// Pixels of a profile's space in another by ColorSync itself, relative to white. (CoreGraphics' and vImage's shortcuts are up to 8 steps off in dark colors.)
    private static func bySystem(_ image: TestImage, _ profile: [UInt8], in target: CFString) throws -> [UInt8]? {
        let source = try #require(ColorSyncProfileCreate(Data(profile) as CFData, nil)?.takeRetainedValue(), "The system doesn't take the profile")
        let known = try #require(ColorSyncProfileCreateWithName(target)?.takeRetainedValue())
        func step(_ profile: ColorSyncProfile, _ tag: CFString) -> [String: Any] {
            [
                kColorSyncProfile.takeUnretainedValue() as String: profile, kColorSyncTransformTag.takeUnretainedValue() as String: tag,
                kColorSyncRenderingIntent.takeUnretainedValue() as String: kColorSyncRenderingIntentRelative.takeUnretainedValue(),
            ]
        }
        let steps = [step(source, kColorSyncTransformDeviceToPCS.takeUnretainedValue()), step(known, kColorSyncTransformPCSToDevice.takeUnretainedValue())]
        guard let transform = ColorSyncTransformCreate(steps as CFArray, nil)?.takeRetainedValue() else { return nil }
        // (All of it as RGBA: grays three times.)
        let pixels = image.depth == 16 ? image.rgba16 : image.rgba8
        let input = image.channels == 1 ? pixels.chunked(image.depth / 2).flatMap { $0.prefix(image.depth / 8) } : pixels
        let (count, bytes) = (image.width * image.height, image.depth / 8)
        var output = [UInt8](repeating: 0, count: count * 4)
        let alpha = (image.channels == 1 ? kColorSyncAlphaNone : kColorSyncAlphaLast).rawValue
        let isDone = output.withUnsafeMutableBytes { target in
            input.withUnsafeBytes { source in
                ColorSyncTransformConvert(
                    transform, image.width, image.height, target.baseAddress!, kColorSync8BitInteger, ColorSyncDataLayout(kColorSyncAlphaLast.rawValue), image.width * 4,
                    source.baseAddress!, image.depth == 16 ? kColorSync16BitInteger : kColorSync8BitInteger, ColorSyncDataLayout(alpha) | ColorSyncDataLayout(image.depth == 16 ? kColorSyncByteOrder16Little : 0),
                    image.width * bytes * (image.channels == 1 ? 1 : 4), nil
                )
            }
        }
        #expect(isDone)
        return output
    }

    /// All corners and edges, and noise: colors of every kind.
    private static func colors(depth: Int, channels: Int) -> TestImage {
        var generator = SplitMix64(seed: 77)
        let most = depth == 16 ? 65535 : 255
        var samples: [UInt16] = []
        for index in 0..<4096 { for lane in 0..<3 { samples.append(UInt16((index >> (lane * 4) & 15) * most / 15)) } }
        for value in 0..<256 { for lane in 0..<4 { for place in 0..<3 { samples.append(lane == 3 || lane == place ? UInt16(value * most / 255) : 0) } } }
        while samples.count < 96 * 60 * 3 { samples.append(UInt16.random(in: 0...UInt16(most), using: &generator)) }
        if channels == 1 { return TestImage(width: 256, height: 2, colorType: 0, depth: depth, samples: (0..<512).map { UInt16($0 % 256 * most / 255) }) }
        return TestImage(width: 96, height: 60, colorType: 2, depth: depth, samples: samples)
    }

    /// The largest difference of a channel from the system's, and from the profile's formulas in `Double` if it has them.
    private static func difference(
        _ profile: [UInt8], depth: Int, isGray: Bool = false, in space: ColorSpace, _ target: CFString, _ name: String
    ) throws -> (system: Int?, exact: Int?) {
        let known = try [UInt8](Data(contentsOf: URL(filePath: folder + name)))
        let image = colors(depth: depth, channels: isGray ? 1 : 3)
        let file = image.file().inserting(("iCCP", TestImage.profileChunk(profile)))
        var decoder = PNGDecoder()
        let result = try converted(file, as: .rgba8, in: ColorSpace(ICCProfile(known.span.bytes)), with: &decoder)
        #expect(try converted(file, as: .rgba8, in: space, with: &decoder).pixels.elementsEqual(result.pixels) { abs(Int($0) - Int($1)) <= 2 })
        #expect(result.info.warnings.isEmpty)
        func most(_ expected: [UInt8]) -> Int { zip(result.pixels, expected).enumerated().map { $0.offset % 4 < 3 ? abs(Int($0.element.0) - Int($0.element.1)) : 0 }.max() ?? 0 }
        let exact = try ExactProfile(profile).map { source in
            let target = try #require(ExactProfile(known))
            return most(source.converted(image, to: target))
        }
        return try (bySystem(image, profile, in: target).map(most), exact)
    }

    private static var targets: [(ColorSpace, CFString, String)] { [
        (.sRGB, kColorSyncSRGBProfile.takeUnretainedValue(), "sRGB Profile.icc"), (.displayP3, kColorSyncDisplayP3Profile.takeUnretainedValue(), "Display P3.icc"), (.adobeRGB, kColorSyncAdobeRGB1998Profile.takeUnretainedValue(), "AdobeRGB1998.icc"),
    ] }

    private static let folder = "/System/Library/ColorSync/Profiles/"
    static let systemProfiles = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".icc") }.sorted()

    @Test(arguments: systemProfiles)
    func systemProfile(name: String) throws {
        let bytes = try [UInt8](Data(contentsOf: URL(filePath: Self.folder + name)))
        let kind = String(decoding: bytes[16..<20], as: UTF8.self)
        guard kind == "RGB " || kind == "GRAY" else {
            #expect(throws: BytesError.unsupported) { try ICCProfile(bytes.span.bytes) }
            return
        }
        for depth in [8, 16] {
            for (space, target, file) in Self.targets {
                let (system, exact) = try Self.difference(bytes, depth: depth, isGray: kind == "GRAY", in: space, target, file)
                #expect(try #require(exact) <= 1, "\(name) of \(depth) bits in \(target)")
                // (BT.709's and BT.2020's curves aren't the profiles' to ColorSync, and powers start as lines.)
                if !["ITU-709.icc", "ITU-2020.icc", "DCI(P3) RGB.icc", "Generic RGB Profile.icc"].contains(name) { #expect(try #require(system) <= 2, "\(name) of \(depth) bits in \(target) by ColorSync") }
            }
        }
    }

    private static let colorants = [[0.4361, 0.2225, 0.0139], [0.3851, 0.7169, 0.0971], [0.1431, 0.0606, 0.7139]]
    private static let power = (0..<1024).map { UInt16((pow(Double($0) / 1023, 1.9) * 65535).rounded()) }

    /// Every type of curve, tables of colors in every encoding.
    static let made: [(name: String, profile: [UInt8])] = {
        func curves(_ name: String, _ curves: [UInt8]..., major: UInt8 = 4) -> (String, [UInt8]) {
            var profile = TestProfile.matrix(colorants, curves)
            profile.major = major
            return (name, profile.bytes)
        }
        func lookup(_ name: String, _ tag: [UInt8], connection: String = "XYZ ", major: UInt8 = 4, tagName: String = "A2B0") -> (String, [UInt8]) {
            var profile = TestProfile()
            (profile.kind, profile.connection, profile.major, profile.tags) = ("scnr", connection, major, [("wtpt", TestProfile.xyz(0.9642, 1, 0.8249)), (tagName, tag)])
            return (name, profile.bytes)
        }
        /// A color of a plain space in XYZ, as profiles write it: 1 is 32,768 of 65,535.
        func xyz(_ r: Double, _ g: Double, _ b: Double) -> [Double] { (0..<3).map { (colorants[0][$0] * r + colorants[1][$0] * g + colorants[2][$0] * b) * 32768 / 65535 } }
        func lab(_ r: Double, _ g: Double, _ b: Double) -> [Double] {
            let color = zip(xyz(r, g, b), [0.9642, 1, 0.8249]).map { $0 * 65535 / 32768 / $1 }.map { $0 > 216.0 / 24389 ? cbrt($0) : (24389.0 / 27 * $0 + 16) / 116 }
            return [(116 * color[1] - 16) / 100, (500 * (color[0] - color[1]) + 128) / 255, (200 * (color[1] - color[2]) + 128) / 255]
        }
        let straight = [0.0, 1]
        let straightBytes = (0..<256).map { Double($0) / 255 }
        let bent = (0..<256).map { pow(Double($0) / 255, 2.2) }
        // (Tables of nearly straight lines: how a program goes between their points then matters little.)
        func curvedLab(_ r: Double, _ g: Double, _ b: Double) -> [Double] { lab(pow(r, 2.4), pow(g, 2.4), pow(b, 2.4)) }
        let identity = TestProfile.curve([])
        let more = [1.0, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0]
        return [
            curves("curv, none", TestProfile.curve([])), curves("curv, a power", TestProfile.curve([UInt16(1.8 * 256)]), major: 2),
            curves("curv, a table", TestProfile.curve(power), major: 2),
            curves("curv, three", TestProfile.curve(power), TestProfile.curve([500]), TestProfile.curve(power.map { $0 / 2 })),
            curves("para 0", TestProfile.parametric(0, [2.2])), curves("para 1", TestProfile.parametric(1, [2.4, 1 / 1.055, 0.055 / 1.055])),
            curves("para 2", TestProfile.parametric(2, [2, 0.9, 0.05, 0.02])), curves("para 3", TestProfile.parametric(3, [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045])),
            curves("para 4", TestProfile.parametric(4, [2.2, 0.9, 0.1, 0.2, 0.05, 0, 0.0043])),
            lookup("mft1, Lab", TestProfile.table(isWide: false, points: 33, input: straightBytes, output: straightBytes, color: curvedLab), connection: "Lab ", major: 2),
            lookup("mft2, Lab", TestProfile.table(isWide: true, points: 33, input: straight, output: [0, 65280.0 / 65535], color: curvedLab), connection: "Lab ", major: 2),
            lookup("mft2, XYZ", TestProfile.table(isWide: true, points: 9, input: bent, output: straight, color: xyz), major: 2),
            lookup("mft2, A2B1", TestProfile.table(isWide: true, points: 9, input: bent, output: straight, color: xyz), tagName: "A2B1"),
            lookup("mAB, Lab", TestProfile.stages(first: identity, points: 33, color: curvedLab, middle: nil, matrix: [], last: identity), connection: "Lab "),
            lookup("mAB, XYZ, all", TestProfile.stages(first: TestProfile.curve([563]), points: 5, color: { [$0, $1, $2] }, middle: TestProfile.curve([]),
                                                       matrix: (0..<9).map { colorants[$0 % 3][$0 / 3] * 32768 / 65535 } + [0, 0, 0], last: identity)),
            lookup("mAB, no table", TestProfile.stages(first: nil, points: 0, color: { [$0, $1, $2] }, middle: TestProfile.curve([563]),
                                                       matrix: (0..<9).map { colorants[$0 % 3][$0 / 3] * 32768 / 65535 } + [0, 0, 0], last: identity)),
            lookup("mAB, curves", TestProfile.stages(first: nil, points: 0, color: { [$0, $1, $2] }, middle: nil, matrix: more, last: TestProfile.curve([400])), connection: "XYZ "),
        ]
    }()

    @Test(arguments: made.indices)
    func madeProfile(index: Int) throws {
        let (name, profile) = Self.made[index]
        for depth in [8, 16] {
            for (space, target, file) in Self.targets {
                let (system, exact) = try Self.difference(profile, depth: depth, in: space, target, file)
                if let exact { #expect(exact <= 1, "\(name) of \(depth) bits in \(target)") }
                // (Lab is up to 24 steps off in ColorSync, whole points of the table too; it asks for A2B0.)
                if name.contains("Lab") || name == "mft2, A2B1" || (name == "curv, a power" && file.hasPrefix("Adobe")) { continue }
                #expect(try #require(system) <= (name == "mft2, XYZ" ? 3 : 2), "\(name) of \(depth) bits in \(target) by ColorSync")
            }
        }
    }

    /// What the library writes for a space is what the system reads.
    @Test func writtenProfiles() throws {
        for (space, name) in [
            (.sRGB, CGColorSpace.sRGB), (.displayP3, CGColorSpace.displayP3), (.adobeRGB, CGColorSpace.adobeRGB1998), (.bt2020, CGColorSpace.itur_2020), (.linearSRGB, CGColorSpace.linearSRGB),
        ] as [(ColorSpace, CFString)] {
            let profile = try ICCProfile(space)
            let own = try #require(CGColorSpace(iccData: Data(profile.bytes) as CFData)), known = try #require(CGColorSpace(name: name))
            for color in [[1.0, 0, 0], [0, 1, 0], [0, 0, 1], [0.5, 0.25, 0.75], [1, 1, 1]] {
                let components = color.map { CGFloat($0) } + [1]
                func light(_ space: CGColorSpace) throws -> [CGFloat] {
                    let target = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
                    return try #require(CGColor(colorSpace: space, components: components)?.converted(to: target, intent: .relativeColorimetric, options: nil)?.components)
                }
                for (one, two) in try zip(light(own), light(known)) { #expect(abs(one - two) < 1e-3, "\(name) \(color)") }
            }
        }
    }

    /// PQ's light as CoreGraphics has it, and HLG's grays. (For colors of HLG the system takes the mean of luminance and the largest channel for the display's gamma, BT.2100 luminance alone.)
    @Test func brightLight() throws {
        let target = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        var decoder = PNGDecoder()
        for (points, name, colors) in [
            ([9, 16, 0, 1], CGColorSpace.itur_2100_PQ, [[0.5, 0.5, 0.5], [0.6, 0.3, 0.5], [0.1, 0.7, 0.2], [0.75, 0.75, 0.75]]),
            ([9, 18, 0, 1], CGColorSpace.itur_2100_HLG, [[0.5, 0.5, 0.5], [0.75, 0.75, 0.75], [1, 1, 1], [0.1, 0.1, 0.1]]),
        ] as [([UInt8], CFString, [[Double]])] {
            let samples = colors.flatMap { $0.map { UInt16(($0 * 65535).rounded()) } }
            let file = TestImage(width: colors.count, height: 1, colorType: 2, depth: 16, samples: samples).file().inserting(("cICP", points))
            let pixels = try converted(file, as: .rgba16Float, in: .sRGB, with: &decoder).pixels.chunked(2).map { Double(Float16(bitPattern: UInt16($0[0]) | UInt16($0[1]) << 8)) }
            for (index, color) in colors.enumerated() {
                let space = try #require(CGColorSpace(name: name))
                let source = try #require(CGColor(colorSpace: space, components: color.map { CGFloat($0) } + [1]))
                let light = try #require(source.converted(to: target, intent: .relativeColorimetric, options: nil)?.components)
                for lane in 0..<3 { #expect(abs(pixels[index * 4 + lane] - Double(light[lane])) <= max(Double(light.max()!), 0.1) * 4e-3, "\(name) \(color)") }
            }
        }
    }
}

/// A profile of a matrix or of grays by the letter, in `Double`, sharing no code with the library.
private struct ExactProfile {
    private var columns: [[Double]] = []
    private var curves: [(Double) -> Double] = []

    /// - Returns: `nil` for a profile without those.
    init?(_ profile: [UInt8]) {
        func word(_ at: Int) -> Int { profile[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) } }
        func short(_ at: Int) -> Int { Int(profile[at]) << 8 | Int(profile[at + 1]) }
        func fixed(_ at: Int) -> Double { Double(Int32(truncatingIfNeeded: word(at))) / 65536 }
        func tag(_ name: String) -> Int? { (0..<word(128)).first { Array(profile[(132 + $0 * 12)..<(136 + $0 * 12)]) == Array(name.utf8) }.map { word(136 + $0 * 12) } }
        func curve(_ at: Int) -> (Double) -> Double {
            if profile[at] == UInt8(ascii: "p") {
                let counts = [1, 3, 4, 5, 7], kind = short(at + 8)
                let p = (0..<counts[kind]).map { fixed(at + 12 + $0 * 4) } + [0, 0, 0, 0, 0, 0]
                return { x in
                    switch kind {
                    case 0: pow(x, p[0])
                    case 1: x >= -p[2] / p[1] ? pow(p[1] * x + p[2], p[0]) : 0
                    case 2: x >= -p[2] / p[1] ? pow(p[1] * x + p[2], p[0]) + p[3] : p[3]
                    case 3: x >= p[4] ? pow(p[1] * x + p[2], p[0]) : p[3] * x
                    default: x >= p[4] ? pow(p[1] * x + p[2], p[0]) + p[5] : p[3] * x + p[6]
                    }
                }
            }
            let count = word(at + 8)
            guard count > 0 else { return { $0 } }
            guard count > 1 else { return { [power = Double(short(at + 12)) / 256] in pow($0, power) } }
            let entries = (0..<count).map { Double(short(at + 12 + $0 * 2)) / 65535 }
            return { x in
                let place = x * Double(count - 1), index = min(Int(place), count - 2)
                return entries[index] + (entries[index + 1] - entries[index]) * (place - Double(index))
            }
        }
        if let gray = tag("kTRC") {
            curves = [curve(gray)]
            return
        }
        guard let places = ["rXYZ", "gXYZ", "bXYZ"].map(tag) as? [Int], let lines = ["rTRC", "gTRC", "bTRC"].map(tag) as? [Int] else { return nil }
        columns = places.map { at in (0..<3).map { fixed(at + 8 + $0 * 4) } }
        curves = lines.map(curve)
    }

    private func light(_ color: [Double]) -> [Double] {
        let light = zip(color, curves + curves + curves).map { min(max($1($0), 0), 1) }
        return (0..<3).map { row in (0..<3).reduce(0) { $0 + columns[$1][row] * light[$1] } }
    }

    /// From which light on a sample is the next one.
    private func edges(_ channel: Int) -> [Double] {
        (0..<255).map { curves[channel]((Double($0) + 0.5) / 255) }
    }

    private func sample(_ light: Double, _ edges: [Double]) -> UInt8 {
        var (low, high) = (0, 255)
        while low < high {
            let middle = (low + high) / 2
            if light >= edges[middle] { low = middle + 1 } else { high = middle }
        }
        return UInt8(low)
    }

    func converted(_ image: TestImage, to target: Self) -> [UInt8] {
        let most = image.depth == 16 ? 65535.0 : 255
        let c = target.columns
        let edges = target.curves.indices.map(target.edges)
        // Cramer's rule.
        func determinant(_ a: [Double], _ b: [Double], _ c: [Double]) -> Double {
            a[0] * (b[1] * c[2] - b[2] * c[1]) - b[0] * (a[1] * c[2] - a[2] * c[1]) + c[0] * (a[1] * b[2] - a[2] * b[1])
        }
        let whole = determinant(c[0], c[1], c[2])
        return image.samples.chunked(image.channels).flatMap { pixel -> [UInt8] in
            let color = pixel.map { Double($0) / most }
            if color.count == 1 {
                let gray = target.sample(curves[0](color[0]), edges[0])
                return [gray, gray, gray, 255]
            }
            let xyz = light(color)
            let own = [determinant(xyz, c[1], c[2]), determinant(c[0], xyz, c[2]), determinant(c[0], c[1], xyz)].map { $0 / whole }
            return (0..<3).map { target.sample(own[$0], edges[$0]) } + [255]
        }
    }
}
#endif
