//
//  ICCProfile.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

public import Bytes

/// An ICC profile of versions 2 and 4: what the numbers of an image, a camera, or a display mean.
///
/// ```swift
/// let profile = try ICCProfile(bytes)
/// let space = ColorSpace(profile)
/// ```
///
/// Read are profiles for RGB and gray: a matrix with curves (`curv`, `para`), tables of colors (`A2B1`, or else `A2B0`, of the types `mft1`, `mft2`, and `mAB`), which
/// count before a matrix, and the code points of PQ and HLG (`cicp`). Colors are relative to white, so `chad` and `wtpt` change nothing: colorants are adapted to D50 already.
public struct ICCProfile: Hashable, Sendable {
    /// The most bytes a profile may have: 16 MB. (The largest in use, for printers, have 2 to 4.)
    public static var maximumByteCount: Int { 16 << 20 }

    /// The profile's space.
    public let colorSpace: ColorSpace

    /// The profile as it was given.
    public var bytes: [UInt8] { colorSpace.bytes }

    /// Reads a profile. It's copied.
    ///
    /// - Throws: ``BytesError/insufficientData`` for one that's cut off; ``BytesError/limitExceeded`` for more than ``maximumByteCount``; ``BytesError/unsupported`` for
    ///   a kind that's no use for images' samples (CMYK, device links, version 5); ``BytesError/invalidValue`` for what isn't a profile, or whose numbers make no sense.
    public init(_ profile: RawSpan) throws(BytesError) {
        let model = try ColorModel(profile: profile)
        colorSpace = ColorSpace(model, bytes: profile.withUnsafeBytes { unsafe [UInt8]($0) })
    }

    /// A profile that says what a space is, for files that can only have that: about 500 bytes of version 4, or more for a curve that's a table.
    ///
    /// - Parameter space: The space. One that comes from a profile gives that.
    /// - Throws: ``BytesError/unsupported`` for what profiles can't have: a space of narrow range, and a curve of numbers from 32,768 on, or with a power below a 65,536th.
    public init(_ space: ColorSpace) throws(BytesError) {
        guard !space.model.isNarrowRange else { throw .unsupported }
        if case let .parametric(p) = space.model.red {
            for value in [p.a, p.b, p.c, p.d, p.e, p.f] as InlineArray<6, Double> where abs(value) >= 32767 { throw .unsupported }
            guard p.g >= 1 / 65536.0 else { throw .unsupported }
        }
        if space.isFromProfile {
            self = Self(from: space)
        } else {
            self = try Self(Self.written(space).span.bytes)
        }
    }

    private init(from space: ColorSpace) { colorSpace = space }

    // MARK: Writing

    private static func written(_ space: ColorSpace) -> [UInt8] {
        let model = space.model
        var tags: [(UInt32, [UInt8])] = []
        func text(_ string: StaticString) -> [UInt8] {
            // One record: American English, its length and place.
            var units: [UInt8] = []
            string.withUTF8Buffer { for index in $0.indices { units += unsafe [0, $0[index]] } }
            return word(.mluc) + word(0) + word(1) + word(12) + word(0x656E_5553) + word(UInt32(units.count)) + word(28) + units
        }
        func xyz(_ color: SIMD3<Double>) -> [UInt8] { word(.xyz) + word(0) + fixed(color.x) + fixed(color.y) + fixed(color.z) }
        tags.append((.description, text(model.isHighDynamicRange ? "HDR RGB" : "RGB")))
        tags.append((.copyright, text("No copyright, use freely")))
        tags.append((.whitePoint, xyz(ColorModel.white)))
        tags.append((.redColorant, xyz(model.matrix.red)))
        tags.append((.greenColorant, xyz(model.matrix.green)))
        tags.append((.blueColorant, xyz(model.matrix.blue)))
        let curve: [UInt8]
        switch model.red {
        case let .parametric(p):
            curve = word(.para) + word(0) + word(4 << 16) + fixed(p.g) + fixed(p.a) + fixed(p.b) + fixed(p.c) + fixed(p.d) + fixed(p.e) + fixed(p.f)
        case .table, .lightness, .lightnessTable:
            // (Lightness comes from profiles only, which are what they are.)
            curve = word(.curv) + word(0) + word(UInt32(space.bytes.count / 2)) + space.bytes
        case .pq, .hlg:
            // For readers that don't know the code points: the curve up to white.
            let entries = (0..<1024).map { index in UInt16((min(model.red.light(Double(index) / 1023, RawSpan()), 1) * 65535).rounded()) }
            curve = word(.curv) + word(0) + word(1024) + entries.flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] }
        }
        tags.append((.redCurve, curve))
        if let points = space.codePoints {
            tags.append((.codePoints, word(.codePoints) + word(0) + (0..<4).map { points[$0] }))
        }

        // Green and blue have red's curve: the same place.
        let count = tags.count + 2
        var directory = word(UInt32(count))
        var contents: [UInt8] = []
        let start = 128 + 4 + count * 12
        for (name, content) in tags {
            let place = word(UInt32(start + contents.count)) + word(UInt32(content.count))
            directory += word(name) + place
            if name == .redCurve { directory += word(.greenCurve) + place + word(.blueCurve) + place }
            contents += content + [UInt8](repeating: 0, count: -content.count & 3)
        }
        var header = word(UInt32(start + contents.count)) + word(0) + word(0x0440_0000) + word(.display) + word(.rgb) + word(.xyz)
        header += word(2026 << 16 | 1) + word(1 << 16) + word(0) + word(.signature)
        header += [UInt8](repeating: 0, count: 24) + word(1) + fixed(0.9642) + fixed(1) + fixed(0.8249)
        header += [UInt8](repeating: 0, count: 128 - header.count)
        return header + directory + contents
    }

    private static func word(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value &>> 24), UInt8(truncatingIfNeeded: value &>> 16), UInt8(truncatingIfNeeded: value &>> 8), UInt8(truncatingIfNeeded: value)]
    }

    /// 16 bits before the point and 16 after it.
    private static func fixed(_ value: Double) -> [UInt8] {
        // (Clamped: a conversion of more would trap.)
        word(UInt32(bitPattern: Int32((min(max(value, -32767), 32767) * 65536).rounded())))
    }
}

extension ColorSpace {
    /// Whether ``bytes`` are a profile, not a curve's table alone.
    var isFromProfile: Bool { bytes.count >= 132 && (try? PNGChunk.word(bytes.span.bytes, at: 36)) == .signature && (try? ColorModel(profile: bytes.span.bytes)) == model }
}

/// Four letters of the format.
private extension UInt32 {
    static let signature: Self = 0x6163_7370 // acsp
    static let rgb: Self = 0x5247_4220 // RGB
    static let gray: Self = 0x4752_4159 // GRAY
    static let xyz: Self = 0x5859_5A20 // XYZ
    static let lab: Self = 0x4C61_6220 // Lab
    static let display: Self = 0x6D6E_7472 // mntr
    static let input: Self = 0x7363_6E72 // scnr
    static let output: Self = 0x7072_7472 // prtr
    static let space: Self = 0x7370_6163 // spac
    static let description: Self = 0x6465_7363 // desc
    static let copyright: Self = 0x6370_7274 // cprt
    static let mluc: Self = 0x6D6C_7563
    static let whitePoint: Self = 0x7774_7074 // wtpt
    static let redColorant: Self = 0x7258_595A // rXYZ
    static let greenColorant: Self = 0x6758_595A // gXYZ
    static let blueColorant: Self = 0x6258_595A // bXYZ
    static let redCurve: Self = 0x7254_5243 // rTRC
    static let greenCurve: Self = 0x6754_5243 // gTRC
    static let blueCurve: Self = 0x6254_5243 // bTRC
    static let grayCurve: Self = 0x6B54_5243 // kTRC
    static let colorimetric: Self = 0x4132_4231 // A2B1
    static let perceptual: Self = 0x4132_4230 // A2B0
    static let codePoints: Self = 0x6369_6370 // cicp
    static let curv: Self = 0x6375_7276
    static let para: Self = 0x7061_7261
    static let mft1: Self = 0x6D66_7431
    static let mft2: Self = 0x6D66_7432
    static let mAB: Self = 0x6D41_4220
}

/// A way from samples to the connection space through a table of colors: curves for the samples, the table (or none), curves, a matrix, and curves again.
struct ColorLookup: Hashable, Sendable {
    struct Curves: Hashable, Sendable {
        var red, green, blue: ColorCurve
        static var none: Self { Self(red: .parametric(.linear), green: .parametric(.linear), blue: .parametric(.linear)) }
    }

    /// The table: for each red, for each green, for each blue three numbers of 1 or 2 bytes, all there.
    struct Grid: Hashable, Sendable {
        var offset: Int
        /// Points along each channel: 2 to 255.
        var red, green, blue: Int
        var entryByteCount: Int
    }

    enum Connection: Hashable, Sendable {
        case xyz, lab
        /// Lab in 16 bits as version 2 has it: 100 is 0xFF00, not 0xFFFF.
        case earlyLab
    }

    var first = Curves.none
    var grid: Grid?
    var middle = Curves.none
    var matrix = ColorMatrix.identity
    var offset = SIMD3<Double>.zero
    var last = Curves.none
    var connection: Connection
}

// MARK: - Reading

/// Places all over the profile, each checked as it's read, by the directory at its start: nothing here goes on from where it was.
extension ColorModel {
    /// Reads a profile. Every place that the model names is in it.
    init(profile: RawSpan) throws(BytesError) {
        guard profile.byteCount <= ICCProfile.maximumByteCount else { throw .limitExceeded }
        let byteCount = try Int(PNGChunk.word(profile, at: 0))
        guard try PNGChunk.word(profile, at: 36) == .signature, byteCount >= 132 else { throw .invalidValue }
        guard byteCount <= profile.byteCount else { throw .insufficientData }
        let bytes = profile.extracting(0..<byteCount)
        let version = try PNGChunk.byte(bytes, at: 8)
        guard version >= 1, version <= 4 else { throw .unsupported }
        let kind = try PNGChunk.word(bytes, at: 12)
        guard kind == .display || kind == .input || kind == .output || kind == .space else { throw .unsupported }
        let connection = try PNGChunk.word(bytes, at: 20)
        guard connection == .xyz || connection == .lab else { throw .invalidValue }

        switch try PNGChunk.word(bytes, at: 16) {
        case .gray:
            guard let place = try Self.tag(.grayCurve, in: bytes) else { throw .unsupported }
            var curve = try Self.curve(bytes, place).curve
            if connection == .lab {
                // Of Lab it's the first number.
                switch curve {
                case let .parametric(parameters): curve = .lightness(parameters)
                case let .table(offset, count, _): curve = .lightnessTable(offset: offset, count: count)
                case .pq, .hlg, .lightness, .lightnessTable: throw .invalidValue
                }
            }
            // Gray is white with less light: any matrix whose colors add up to white has that.
            var model = Self.sRGB
            (model.red, model.green, model.blue, model.isGray) = (curve, curve, curve, true)
            self = model
        case .rgb:
            if let place = try Self.tag(.codePoints, in: bytes), place.count >= 12, try PNGChunk.word(bytes, at: place.lowerBound) == .codePoints {
                let at = place.lowerBound + 8
                let points = try SIMD4(PNGChunk.byte(bytes, at: at), PNGChunk.byte(bytes, at: at + 1), PNGChunk.byte(bytes, at: at + 2), PNGChunk.byte(bytes, at: at + 3))
                // The profile's own curves are only as near as they can be to PQ and HLG. To others they are what was meant.
                if let model = Self(codePoints: points), model.isHighDynamicRange, !model.isNarrowRange {
                    self = model
                    return
                }
            }
            var table = try Self.tag(.colorimetric, in: bytes)
            if table == nil { table = try Self.tag(.perceptual, in: bytes) }
            if let place = table {
                var model = Self.sRGB
                model.lookup = try Self.lookup(bytes, place, connection)
                self = model
                return
            }
            guard connection == .xyz else { throw .unsupported }
            let matrix = try ColorMatrix(
                red: Self.color(bytes, .redColorant), green: Self.color(bytes, .greenColorant), blue: Self.color(bytes, .blueColorant)
            )
            // Reversed as a target it needs an inverse, and as a source one without is no space of colors.
            guard matrix.isReasonable, matrix.inverse != nil else { throw .invalidValue }
            func curve(_ name: UInt32) throws(BytesError) -> ColorCurve {
                guard let place = try Self.tag(name, in: bytes) else { throw .invalidValue }
                return try Self.curve(bytes, place).curve
            }
            try self.init(matrix: matrix, red: curve(.redCurve), green: curve(.greenCurve), blue: curve(.blueCurve))
        default:
            throw .unsupported
        }
    }

    /// Where a tag's contents are: the first of its name, all of it in the profile.
    private static func tag(_ name: UInt32, in bytes: RawSpan) throws(BytesError) -> Range<Int>? {
        let count = try min(Int(PNGChunk.word(bytes, at: 128)), (bytes.byteCount - 132) / 12)
        for index in 0..<count where try PNGChunk.word(bytes, at: 132 + index * 12) == name {
            let start = try Int(PNGChunk.word(bytes, at: 136 + index * 12))
            let length = try Int(PNGChunk.word(bytes, at: 140 + index * 12))
            guard start >= 128, start <= bytes.byteCount, length >= 8, length <= bytes.byteCount - start else { throw .invalidValue }
            return start..<(start + length)
        }
        return nil
    }

    /// 16 bits before the point and 16 after it.
    private static func fixed(_ bytes: RawSpan, at position: Int) throws(BytesError) -> Double {
        try Double(Int32(bitPattern: PNGChunk.word(bytes, at: position))) / 65536
    }

    private static func color(_ bytes: RawSpan, _ name: UInt32) throws(BytesError) -> SIMD3<Double> {
        guard let place = try tag(name, in: bytes), place.count >= 20, try PNGChunk.word(bytes, at: place.lowerBound) == .xyz else { throw .invalidValue }
        return try SIMD3(fixed(bytes, at: place.lowerBound + 8), fixed(bytes, at: place.lowerBound + 12), fixed(bytes, at: place.lowerBound + 16))
    }

    /// The curve at the start of a place, and where it ends.
    private static func curve(_ bytes: RawSpan, _ place: Range<Int>) throws(BytesError) -> (curve: ColorCurve, end: Int) {
        let at = place.lowerBound
        guard place.count >= 12 else { throw .invalidValue }
        switch try PNGChunk.word(bytes, at: at) {
        case .curv:
            let count = try Int(PNGChunk.word(bytes, at: at + 8))
            // (32 bits, twice: no overflow.)
            guard count * 2 <= place.count - 12 else { throw .invalidValue }
            let end = at + 12 + count * 2
            switch count {
            case 0: return (.parametric(.linear), end)
            case 1:
                let power = try Double(Int(PNGChunk.byte(bytes, at: at + 12)) << 8 | Int(PNGChunk.byte(bytes, at: at + 13))) / 256
                guard let curve = ColorSpace.ParametricCurve(g: power) else { throw .invalidValue }
                return (.parametric(curve), end)
            default: return (.table(offset: at + 12, count: count, entryByteCount: 2), end)
            }
        case .para:
            let kind = try Int(PNGChunk.word(bytes, at: at + 8) >> 16)
            guard kind <= 4 else { throw .invalidValue }
            let count = [1, 3, 4, 5, 7][kind]
            guard place.count >= 12 + count * 4 else { throw .invalidValue }
            func number(_ index: Int) throws(BytesError) -> Double { index < count ? try fixed(bytes, at: at + 12 + index * 4) : 0 }
            let (g, a, b) = try (number(0), kind == 0 ? 1 : number(1), number(2))
            let curve: ColorSpace.ParametricCurve?
            switch kind {
            case 0: curve = .init(g: g)
            case 1, 2:
                // Below the place where the power's base is 0 it stays at the constant.
                guard a > 0 else { throw .invalidValue }
                let constant = try number(3)
                curve = .init(g: g, a: a, b: b, c: 0, d: -b / a, e: constant, f: constant)
            case 3: curve = try .init(g: g, a: a, b: b, c: number(3), d: number(4))
            default: curve = try .init(g: g, a: a, b: b, c: number(3), d: number(4), e: number(5), f: number(6))
            }
            guard let curve else { throw .invalidValue }
            return (.parametric(curve), at + 12 + count * 4)
        default:
            throw .invalidValue
        }
    }

    /// Three curves, each after the other, at multiples of 4 bytes from the tag's start.
    private static func curves(_ bytes: RawSpan, _ place: Range<Int>, at offset: Int) throws(BytesError) -> ColorLookup.Curves {
        var position = offset
        func next() throws(BytesError) -> ColorCurve {
            guard position >= 32, position <= place.count else { throw .invalidValue }
            let (curve, end) = try Self.curve(bytes, (place.lowerBound + position)..<place.upperBound)
            position = (end - place.lowerBound + 3) & ~3
            return curve
        }
        return try ColorLookup.Curves(red: next(), green: next(), blue: next())
    }

    private static func lookup(_ bytes: RawSpan, _ place: Range<Int>, _ connection: UInt32) throws(BytesError) -> ColorLookup {
        guard place.count >= 32 else { throw .invalidValue }
        let at = place.lowerBound
        let kind = try PNGChunk.word(bytes, at: at)
        guard kind == .mft1 || kind == .mft2 || kind == .mAB else { throw .unsupported }
        guard try PNGChunk.byte(bytes, at: at + 8) == 3, try PNGChunk.byte(bytes, at: at + 9) == 3 else { throw .invalidValue }
        var result = ColorLookup(connection: connection == .xyz ? .xyz : kind == .mft2 ? .earlyLab : .lab)

        /// A table's points along each channel, whose bytes follow at `offset`.
        func grid(_ red: UInt8, _ green: UInt8, _ blue: UInt8, _ size: Int, at offset: Int) throws(BytesError) -> ColorLookup.Grid {
            guard red >= 2, green >= 2, blue >= 2 else { throw .invalidValue }
            let grid = ColorLookup.Grid(offset: at + offset, red: Int(red), green: Int(green), blue: Int(blue), entryByteCount: size)
            // (At most 2^24 times 6: no overflow.)
            guard offset >= 0, grid.byteCount <= place.count - offset else { throw .invalidValue }
            return grid
        }

        if kind == .mAB {
            func offset(_ index: Int) throws(BytesError) -> Int { try Int(PNGChunk.word(bytes, at: at + 12 + index * 4)) }
            let (last, matrix, middle, table, first) = try (offset(0), offset(1), offset(2), offset(3), offset(4))
            guard last != 0, (matrix != 0) == (middle != 0), (table != 0) == (first != 0) else { throw .invalidValue }
            result.last = try curves(bytes, place, at: last)
            if matrix != 0 {
                guard matrix <= place.count - 48 else { throw .invalidValue }
                result.middle = try curves(bytes, place, at: middle)
                func number(_ index: Int) throws(BytesError) -> Double { try fixed(bytes, at: at + matrix + index * 4) }
                result.matrix = try ColorMatrix(
                    red: SIMD3(number(0), number(3), number(6)), green: SIMD3(number(1), number(4), number(7)), blue: SIMD3(number(2), number(5), number(8))
                )
                result.offset = try SIMD3(number(9), number(10), number(11))
                guard result.matrix.isReasonable else { throw .invalidValue }
            }
            if table != 0 {
                guard table <= place.count - 20 else { throw .invalidValue }
                result.first = try curves(bytes, place, at: first)
                let size = try Int(PNGChunk.byte(bytes, at: at + table + 16))
                guard size == 1 || size == 2 else { throw .invalidValue }
                result.grid = try grid(
                    PNGChunk.byte(bytes, at: at + table), PNGChunk.byte(bytes, at: at + table + 1), PNGChunk.byte(bytes, at: at + table + 2), size, at: table + 20
                )
            }
            return result
        }

        // (Their matrix is only for samples that are XYZ.)
        let size = kind == .mft1 ? 1 : 2
        let points = try PNGChunk.byte(bytes, at: at + 10)
        func entries(_ position: Int) throws(BytesError) -> Int {
            guard size == 2 else { return 256 }
            let count = try Int(PNGChunk.word(bytes, at: at + 48) >> (position == 0 ? 16 : 0) & 0xFFFF)
            guard count >= 2, count <= 4096 else { throw .invalidValue }
            return count
        }
        let (inputs, outputs) = try (entries(0), entries(1))
        let start = size == 1 ? 48 : 52
        let gridStart = start + 3 * inputs * size
        let table = try grid(points, points, points, size, at: gridStart)
        result.grid = table
        let end = gridStart + table.byteCount
        guard 3 * outputs * size <= place.count - end else { throw .invalidValue }
        func threeTables(at offset: Int, _ count: Int) -> ColorLookup.Curves {
            func curve(_ index: Int) -> ColorCurve { .table(offset: at + offset + index * count * size, count: count, entryByteCount: size) }
            return ColorLookup.Curves(red: curve(0), green: curve(1), blue: curve(2))
        }
        result.first = threeTables(at: start, inputs)
        result.last = threeTables(at: end, outputs)
        return result
    }
}

extension ColorLookup.Grid {
    var byteCount: Int { red * green * blue * 3 * entryByteCount }
}
