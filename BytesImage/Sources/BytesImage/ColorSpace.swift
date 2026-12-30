//
//  ColorSpace.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif
public import Bytes

/// What an image's numbers mean: which light a pixel's samples stand for.
///
/// ```swift
/// let info = try PNGInfo(file)
/// let space = info.colorSpace(of: file).space          // what the file says
/// try decoder.decode(file, as: .rgba8, in: .displayP3, into: &bytes)
/// ```
///
/// Most are three primaries, a white, and a curve (``init(primaries:transfer:)``); an ``ICCProfile`` may have a table of colors instead.
/// Colors go from one space to another relative to white: each space's white is the other's, as ICC's relative colorimetric intent
/// has it, and what's outside the other's range is cut off at its edge, a channel at a time.
///
/// Light is counted in the white that text and paper have: 1.0 is 203 nits for the spaces of high dynamic range (``bt2020PQ``, ``bt2020HLG``),
/// as in ITU-R BT.2408 and Apple's extended ranges.
public struct ColorSpace: Hashable, Sendable {
    /// The colors a space is made of, as CIE 1931 chromaticities x and y.
    public struct Primaries: Hashable, Sendable {
        public var red: SIMD2<Double>
        public var green: SIMD2<Double>
        public var blue: SIMD2<Double>
        public var white: SIMD2<Double>

        public init(red: SIMD2<Double>, green: SIMD2<Double>, blue: SIMD2<Double>, white: SIMD2<Double>) {
            (self.red, self.green, self.blue, self.white) = (red, green, blue, white)
        }

        /// The daylight nearly all displays have as white.
        public static var d65: SIMD2<Double> { SIMD2(0.3127, 0.3290) }

        /// sRGB's and BT.709's.
        public static var sRGB: Self { Self(red: [0.64, 0.33], green: [0.30, 0.60], blue: [0.15, 0.06], white: d65) }
        /// DCI P3's with daylight as white, as in Display P3.
        public static var p3: Self { Self(red: [0.680, 0.320], green: [0.265, 0.690], blue: [0.150, 0.060], white: d65) }
        /// BT.2020's and BT.2100's.
        public static var bt2020: Self { Self(red: [0.708, 0.292], green: [0.170, 0.797], blue: [0.131, 0.046], white: d65) }
        /// Adobe RGB (1998)'s.
        public static var adobeRGB: Self { Self(red: [0.64, 0.33], green: [0.21, 0.71], blue: [0.15, 0.06], white: d65) }
    }

    /// Light from a sample `x`, both from 0 to 1: `(a × x + b)^g + e` from `d` on, and `c × x + f` below, ICC's most general curve.
    public struct ParametricCurve: Hashable, Sendable {
        public let g, a, b, c, d, e, f: Double

        /// - Returns: `nil` if it isn't a curve from 0...1 to light: numbers that aren't finite, a power that isn't positive (or is over 100), or a part that falls. (Where the parts meet, the
        ///   curve may be lower than just before: many profiles' are, by a little.)
        public init?(g: Double, a: Double = 1, b: Double = 0, c: Double = 0, d: Double = 0, e: Double = 0, f: Double = 0) {
            for value in [g, a, b, c, d, e, f] as InlineArray<7, Double> where !(abs(value) <= 1e5) { return nil }
            guard g > 0, g <= 100, a >= 0, c >= 0 else { return nil }
            (self.g, self.a, self.b, self.c, self.d, self.e, self.f) = (g, a, b, c, d, e, f)
        }

        fileprivate init(_ g: Double, _ a: Double = 1, _ b: Double = 0, _ c: Double = 0, _ d: Double = 0) {
            (self.g, self.a, self.b, self.c, self.d, e, f) = (g, a, b, c, d, 0, 0)
        }

        /// sRGB's.
        public static var sRGB: Self { Self(2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045) }
        /// BT.709's and BT.2020's, from the camera's curve.
        public static var bt709: Self { Self(1 / 0.45, 1 / 1.099, 0.099 / 1.099, 1 / 4.5, 0.081) }
        /// Light itself.
        public static var linear: Self { Self(1) }

        /// Light of a sample of at least 0; for one up to 1 it's at most 1.
        func light(_ x: Double) -> Double {
            let value = x >= d ? pow(max(a * x + b, 0), g) + e : c * x + f
            return value > 0 ? (x > 1 ? value : min(value, 1)) : 0
        }
    }

    /// How samples become light.
    public enum TransferFunction: Hashable, Sendable {
        case parametric(ParametricCurve)
        /// SMPTE ST 2084's, up to 10,000 nits.
        case pq
        /// ARIB STD-B67's, shown on a display of 1,000 nits: with its system gamma of 1.2.
        case hlg
        /// Light at evenly spaced samples from 0 to 1, times 65,535, and straight lines between them: two at least.
        case table([UInt16])

        public static var sRGB: Self { .parametric(.sRGB) }
        public static var linear: Self { .parametric(.linear) }
        /// A power: 2.2 for the many images of `gAMA` 45455.
        ///
        /// - Returns: `nil` for a power that isn't positive, or is over 100.
        public static func gamma(_ power: Double) -> Self? { ParametricCurve(g: power).map { .parametric($0) } }
    }

    /// The space's numbers. Its places are in ``bytes``.
    let model: ColorModel
    /// The profile it's from, or its curve's table. Empty for all others.
    let bytes: [UInt8]

    init(_ model: ColorModel, bytes: [UInt8] = []) {
        self.model = model
        self.bytes = bytes
    }

    /// A space of three primaries and a white, with the same curve for each.
    ///
    /// - Throws: ``BytesError/invalidValue`` for primaries on one line, or without light, and for a table of fewer than 2 or more than 65,536 entries.
    public init(primaries: Primaries, transfer: TransferFunction) throws(BytesError) {
        var bytes: [UInt8] = []
        let curve: ColorCurve
        switch transfer {
        case let .parametric(parameters): curve = .parametric(parameters)
        case .pq: curve = .pq
        case .hlg: curve = .hlg
        case let .table(entries):
            guard entries.count >= 2, entries.count <= 65536 else { throw .invalidValue }
            bytes.reserveCapacity(entries.count * 2)
            for entry in entries {
                bytes.append(UInt8(truncatingIfNeeded: entry &>> 8))
                bytes.append(UInt8(truncatingIfNeeded: entry))
            }
            curve = .table(offset: 0, count: entries.count, entryByteCount: 2)
        }
        guard let model = ColorModel(primaries, curve) else { throw .invalidValue }
        self.init(model, bytes: bytes)
    }

    /// A profile's space.
    public init(_ profile: ICCProfile) { self = profile.colorSpace }

    /// Of numbers known to be right.
    private init(_ primaries: Primaries, _ curve: ColorCurve) {
        guard let model = ColorModel(primaries, curve) else { preconditionFailure("Primaries on a line") }
        self.init(model)
    }

    /// The web's space, and that of images that don't say.
    public static var sRGB: Self { Self(.sRGB, .parametric(.sRGB)) }
    /// Apple's wide gamut: P3's primaries, sRGB's curve.
    public static var displayP3: Self { Self(.p3, .parametric(.sRGB)) }
    /// sRGB's primaries, and samples that are light.
    public static var linearSRGB: Self { Self(.sRGB, .parametric(.linear)) }
    /// P3's primaries, and samples that are light.
    public static var linearDisplayP3: Self { Self(.p3, .parametric(.linear)) }
    /// BT.2020's primaries, and samples that are light.
    public static var linearBT2020: Self { Self(.bt2020, .parametric(.linear)) }
    /// Adobe RGB (1998): its power is 563/256.
    public static var adobeRGB: Self { Self(.adobeRGB, .parametric(ParametricCurve(563.0 / 256))) }
    /// BT.2020 as video of standard range has it.
    public static var bt2020: Self { Self(.bt2020, .parametric(.bt709)) }
    /// BT.2100 with the PQ curve: HDR10's.
    public static var bt2020PQ: Self { Self(.bt2020, .pq) }
    /// BT.2100 with the HLG curve.
    public static var bt2020HLG: Self { Self(.bt2020, .hlg) }

    /// Whether it has light brighter than white: PQ's and HLG's. Only ``PixelFormat/rgba16Float`` (and PQ or HLG itself, in 16 bits) keeps that.
    public var isHighDynamicRange: Bool { model.isHighDynamicRange }

    /// Whether it's a space of grays, from a gray profile.
    public var isGray: Bool { model.isGray }
}

// MARK: - Code points

public extension ColorSpace {
    /// The space of H.273's code points, as `cICP` and ICC's `cicp` tag have them.
    ///
    /// - Parameter codePoints: Color primaries, transfer characteristics, matrix coefficients (0: PNG has no others), and whether samples use the full range (0 or 1).
    /// - Returns: `nil` for points that are reserved, unspecified, or that nobody uses for images.
    init?(codePoints: SIMD4<UInt8>) {
        guard let model = ColorModel(codePoints: codePoints) else { return nil }
        self.init(model)
    }

    /// The code points of this space, if it has any.
    var codePoints: SIMD4<UInt8>? {
        guard bytes.isEmpty else { return nil }
        // The ones that images are written with; numbers that several have (BT.709's curve has four) as their first.
        for primaries in [1, 12, 9, 5, 6, 4, 11, 8, 22] as InlineArray<9, UInt8> {
            for transfer in [13, 1, 16, 18, 8, 4, 5] as InlineArray<7, UInt8> {
                for range in [1, 0] as InlineArray<2, UInt8> {
                    let points = SIMD4(primaries, transfer, 0, range)
                    if ColorModel(codePoints: points) == model { return points }
                }
            }
        }
        return nil
    }
}

// MARK: - Model

/// A matrix of three columns: the XYZ of red, green, and blue, usually.
struct ColorMatrix: Hashable, Sendable {
    var red, green, blue: SIMD3<Double>

    static var identity: Self { Self(red: SIMD3(1, 0, 0), green: SIMD3(0, 1, 0), blue: SIMD3(0, 0, 1)) }

    @inline(__always)
    static func *(matrix: Self, vector: SIMD3<Double>) -> SIMD3<Double> {
        matrix.red * SIMD3(repeating: vector.x) + matrix.green * SIMD3(repeating: vector.y) + matrix.blue * SIMD3(repeating: vector.z)
    }

    static func *(first: Self, second: Self) -> Self { Self(red: first * second.red, green: first * second.green, blue: first * second.blue) }

    /// `nil` if it has none, or one of numbers so large that nothing is left of a color.
    var inverse: Self? {
        func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
            SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
        }
        let (x, y, z) = (cross(green, blue), cross(blue, red), cross(red, green))
        let determinant = (red * x).sum()
        guard abs(determinant) > 1e-6 else { return nil }
        let result = Self(
            red: SIMD3(x.x, y.x, z.x) / determinant, green: SIMD3(x.y, y.y, z.y) / determinant, blue: SIMD3(x.z, y.z, z.z) / determinant
        )
        return result.isReasonable ? result : nil
    }

    /// Finite, and no number over 10,000.
    var isReasonable: Bool {
        // (Written so that NaN fails.)
        for column in [red, green, blue] as InlineArray<3, SIMD3<Double>> {
            for lane in 0..<3 where !(abs(column[lane]) <= 1e4) { return false }
        }
        return true
    }
}

/// How one channel's samples become light.
enum ColorCurve: Hashable, Sendable {
    case parametric(ColorSpace.ParametricCurve)
    case pq
    /// Light of the scene, 0 to 1. What a display makes of it depends on all channels (``ColorModel/hlgGamma``).
    case hlg
    /// Entries of 1 or 2 bytes, the high one first, in the space's bytes: at least 2, all there.
    case table(offset: Int, count: Int, entryByteCount: Int)
    /// CIE's lightness L*, 1 for 100, instead of light: a gray profile's whose connection space is Lab. By a curve, or by a table as above with entries of 2 bytes.
    case lightness(ColorSpace.ParametricCurve)
    case lightnessTable(offset: Int, count: Int)

    /// The brightest there is: 1 but for PQ, whose light is counted in 203 nits.
    var highest: Double { self == .pq ? 10000 / 203 : 1 }

    /// Light of a sample. Narrow ranges go on below 0, where light is negative, and above 1, as far as the curve does.
    func light(_ sample: Double, _ bytes: RawSpan) -> Double {
        guard sample >= 0 else { return sample < 0 ? -light(-sample, bytes) : 0 }
        let x = min(sample, 1)
        switch self {
        case let .parametric(curve): return curve.light(sample)
        case .pq:
            let power = pow(x, 1 / 78.84375)
            return pow(max(power - 0.8359375, 0) / (18.8515625 - 18.6875 * power), 1 / 0.1593017578125) * highest
        case .hlg:
            let (a, b, c) = (0.17883277, 0.28466892, 0.55991073)
            return x <= 0.5 ? x * x / 3 : min((exp((x - c) / a) + b) / 12, 1)
        case let .table(offset, count, size):
            let place = x * Double(count - 1)
            let index = min(Int(place), count - 2)
            func entry(_ index: Int) -> Double {
                let at = offset + index * size
                guard let high = try? PNGChunk.byte(bytes, at: at) else { return 0 }
                guard size == 2 else { return Double(high) / 255 }
                guard let low = try? PNGChunk.byte(bytes, at: at + 1) else { return 0 }
                return Double(Int(high) << 8 | Int(low)) / 65535
            }
            let (low, high) = (entry(index), entry(index + 1))
            return low + (high - low) * (place - Double(index))
        case let .lightness(curve): return Self.light(ofLightness: curve.light(x))
        case let .lightnessTable(offset, count): return Self.light(ofLightness: Self.table(offset: offset, count: count, entryByteCount: 2).light(x, bytes))
        }
    }

    /// Light of a lightness from 0 to 1: a cube above 8% of it, and a line below.
    private static func light(ofLightness lightness: Double) -> Double {
        let base = (lightness * 100 + 16) / 116
        return lightness > 0.08 ? base * base * base : lightness * 2700 / 24389
    }

    /// The sample for some light: the other way round. A curve that's flat somewhere has several; it's their middle.
    func sample(_ light: Double, _ bytes: RawSpan) -> Double {
        let y = light > 0 ? min(light, highest) : 0
        switch self {
        case .pq:
            let power = pow(y / highest, 0.1593017578125)
            return pow((0.8359375 + 18.8515625 * power) / (1 + 18.6875 * power), 78.84375)
        case .hlg:
            let (a, b, c) = (0.17883277, 0.28466892, 0.55991073)
            return y <= 1 / 12.0 ? (3 * y).squareRoot() : a * log(12 * y - b) + c
        case let .parametric(curve) where curve.e == 0 && curve.f == 0 && curve.a > 0:
            let value = (pow(y, 1 / curve.g) - curve.b) / curve.a
            guard value < curve.d else { return min(max(value, 0), 1) }
            // (The straight part may end beyond white, or before black.)
            return min(max(min(curve.c > 0 ? y / curve.c : value, curve.d), 0), 1)
        default:
            // Halving, from below and from above.
            func edge(_ isBelow: (Double) -> Bool) -> Double {
                var (low, high) = (0.0, 1.0)
                for _ in 0..<30 {
                    let middle = (low + high) / 2
                    if isBelow(self.light(middle, bytes)) { low = middle } else { high = middle }
                }
                return (low + high) / 2
            }
            return (edge { $0 < y } + edge { $0 <= y }) / 2
        }
    }
}

/// A space in numbers, without memory of its own: tables are places in the bytes that come with it.
struct ColorModel: Hashable, Sendable {
    /// From light to XYZ relative to white, which is D50's as in ICC's connection space.
    var matrix: ColorMatrix
    var red, green, blue: ColorCurve
    var isGray = false
    /// Whether samples have room below black and above white, as video's: 16 to 235 of 255.
    var isNarrowRange = false
    /// A profile's way through a table instead of curves and matrix.
    var lookup: ColorLookup?

    init(matrix: ColorMatrix, red: ColorCurve, green: ColorCurve, blue: ColorCurve) {
        (self.matrix, self.red, self.green, self.blue) = (matrix, red, green, blue)
    }

    static var sRGB: Self { ColorSpace.sRGB.model }

    /// White in the connection space.
    static var white: SIMD3<Double> { SIMD3(0.9642, 1, 0.8249) }

    var isHighDynamicRange: Bool { red == .pq || red == .hlg }
    /// Whether all channels have the same curve.
    var hasOneCurve: Bool { red == green && green == blue }

    /// - Returns: `nil` if no light can be made of the primaries.
    init?(_ primaries: ColorSpace.Primaries, _ curve: ColorCurve) {
        func light(_ xy: SIMD2<Double>) -> SIMD3<Double>? {
            // (Written so that NaN fails.)
            guard xy.x >= 0, xy.x <= 1, xy.y >= 0, xy.y <= 1 else { return nil }
            return SIMD3(xy.x, xy.y, 1 - xy.x - xy.y)
        }
        guard let red = light(primaries.red), let green = light(primaries.green), let blue = light(primaries.blue), let white = light(primaries.white).map({ $0 / $0.y }), white.max() <= 1e4
        else { return nil }
        let lights = ColorMatrix(red: red, green: green, blue: blue)
        guard let inverse = lights.inverse else { return nil }
        let amounts = inverse * white
        // A white outside of the triangle would need less than no light.
        guard amounts.x > 0, amounts.y > 0, amounts.z > 0 else { return nil }
        let whole = ColorMatrix(red: lights.red * amounts.x, green: lights.green * amounts.y, blue: lights.blue * amounts.z)
        guard let adapted = Self.adaptation(from: white).map({ $0 * whole }), adapted.inverse != nil else { return nil }
        self.init(matrix: adapted, red: curve, green: curve, blue: curve)
    }

    /// Bradford's adaptation, as ICC's profiles have it, from a white to D50.
    private static func adaptation(from white: SIMD3<Double>) -> ColorMatrix? {
        // (By initializers: array literals here are arrays on the heap.)
        let cones = ColorMatrix(red: SIMD3(0.8951, -0.7502, 0.0389), green: SIMD3(0.2664, 1.7135, -0.0685), blue: SIMD3(-0.1614, 0.0367, 1.0296))
        let (from, to) = (cones * white, cones * Self.white)
        guard from.x > 1e-4, from.y > 1e-4, from.z > 1e-4, let back = cones.inverse else { return nil }
        let scale = to / from
        let matrix = back * ColorMatrix(red: SIMD3(scale.x, 0, 0), green: SIMD3(0, scale.y, 0), blue: SIMD3(0, 0, scale.z)) * cones
        return matrix.isReasonable ? matrix : nil
    }

    init?(codePoints: SIMD4<UInt8>) {
        guard codePoints[2] == 0, codePoints[3] <= 1 else { return nil }
        let c: SIMD2<Double> = [0.310, 0.316]
        let primaries: ColorSpace.Primaries
        switch codePoints[0] {
        case 1: primaries = .sRGB
        case 4: primaries = .init(red: [0.67, 0.33], green: [0.21, 0.71], blue: [0.14, 0.08], white: c)
        case 5: primaries = .init(red: [0.64, 0.33], green: [0.29, 0.60], blue: [0.15, 0.06], white: ColorSpace.Primaries.d65)
        case 6, 7: primaries = .init(red: [0.630, 0.340], green: [0.310, 0.595], blue: [0.155, 0.070], white: ColorSpace.Primaries.d65)
        case 8: primaries = .init(red: [0.681, 0.319], green: [0.243, 0.692], blue: [0.145, 0.049], white: c)
        case 9: primaries = .bt2020
        case 11: primaries = .init(red: [0.680, 0.320], green: [0.265, 0.690], blue: [0.150, 0.060], white: [0.314, 0.351])
        case 12: primaries = .p3
        case 22: primaries = .init(red: [0.630, 0.340], green: [0.295, 0.605], blue: [0.155, 0.077], white: ColorSpace.Primaries.d65)
        default: return nil
        }
        let curve: ColorCurve
        switch codePoints[1] {
        case 1, 6, 14, 15: curve = .parametric(.bt709)
        case 4: curve = .parametric(ColorSpace.ParametricCurve(2.2))
        case 5: curve = .parametric(ColorSpace.ParametricCurve(2.8))
        case 8: curve = .parametric(.linear)
        case 13: curve = .parametric(.sRGB)
        case 16: curve = .pq
        case 18: curve = .hlg
        default: return nil
        }
        self.init(primaries, curve)
        isNarrowRange = codePoints[3] == 0
    }

    /// How much of each channel's light the eye sees: Y's row, for daylight as white, which all of HLG's spaces have.
    var luminance: SIMD3<Double> {
        let day = ColorSpace.Primaries.d65
        guard let back = Self.adaptation(from: SIMD3(day.x / day.y, 1, (1 - day.x - day.y) / day.y))?.inverse else { preconditionFailure("Daylight without light") }
        let own = back * matrix
        return SIMD3(own.red.y, own.green.y, own.blue.y)
    }

    /// The power of a scene's luminance that a display multiplies light by, less 1: BT.2100's system gamma for 1,000 nits.
    static var hlgGamma: Double { 0.2 }
    /// HLG's peak, in 203 nits.
    static var hlgPeak: Double { 1000.0 / 203 }

    /// The sample that's meant, 0 for black and 1 for white, by one as the file has it, 0 to 1 for all its bits.
    func meant(_ sample: Double, depth: Int) -> Double {
        guard isNarrowRange else { return sample }
        // 16 to 235 in 8 bits; with more bits those are followed by zeros.
        return depth == 16 ? (sample * 65535 - 4096) / 56064 : (sample * 255 - 16) / 219
    }

    /// Whether both come to the same numbers, as nearly as profiles write them (15 bits for a matrix, 16 for a curve).
    func isNearly(_ other: Self, _ bytes: RawSpan, _ otherBytes: RawSpan) -> Bool {
        guard lookup == nil, other.lookup == nil, isNarrowRange == other.isNarrowRange, isHighDynamicRange == other.isHighDynamicRange, isGray == other.isGray else { return false }
        if red == .hlg || other.red == .hlg || red == .pq || other.red == .pq {
            guard red == other.red else { return false }
        }
        for (one, two) in [(matrix.red, other.matrix.red), (matrix.green, other.matrix.green), (matrix.blue, other.matrix.blue)] as InlineArray<3, (SIMD3<Double>, SIMD3<Double>)> {
            for lane in 0..<3 where !(abs(one[lane] - two[lane]) < 3e-5) { return false }
        }
        for (one, two) in [(red, other.red), (green, other.green), (blue, other.blue)] as InlineArray<3, (ColorCurve, ColorCurve)> where one != two {
            for step in 0...64 {
                let x = Double(step) / 64
                guard abs(one.light(x, bytes) - two.light(x, otherBytes)) < 5e-5 else { return false }
            }
        }
        return true
    }
}
