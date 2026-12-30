import Bytes
import BytesImage
import BytesImageTestSupport
import BytesTestSupport
import FuzzCore

/// PNG beyond the pixels as they are: in a color space and upright, with any profile there can be, and written.
enum PNGColorTargets {
    static let targets: [FuzzTarget] = [colors, profiles, encoder]

    private static let spaces: [ColorSpace] = [.sRGB, .displayP3, .linearSRGB, .bt2020, .bt2020PQ, .bt2020HLG]

    // MARK: Colors

    /// A file's pixels in a space, upright, against the same pixels turned one by one; a decoder used before against a new one.
    private static let colors: FuzzTarget = {
        var target = FuzzTarget("png-colors", seeds: {
            var random = SplitMix64(seed: 11)
            var seeds: [[UInt8]] = []
            let curves = [TestProfile.parametric(3, [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045])]
            let profile = TestProfile.matrix([[0.4361, 0.2225, 0.0139], [0.3851, 0.7169, 0.0971], [0.1431, 0.0606, 0.7139]], curves).bytes
            let chunks: [(String, [UInt8])] = [
                ("cICP", [9, 16, 0, 1]), ("cICP", [9, 18, 0, 1]), ("cICP", [12, 13, 0, 1]), ("cICP", [1, 1, 0, 0]), ("gAMA", TestProfile.big(100_000, 4)), ("gAMA", TestProfile.big(45455, 4)), ("sRGB", [0]),
                ("cHRM", [31270, 32900, 68000, 32000, 26500, 69000, 15000, 6000].flatMap { TestProfile.big($0, 4) }), ("iCCP", TestImage.profileChunk(profile)), ("eXIf", TestImage.exif(6)),
            ]
            for (index, chunk) in chunks.enumerated() {
                for (color, depth) in [(0, 8), (2, 8), (3, 4), (4, 16), (6, 8), (6, 16)] {
                    let image = TestImage(width: 11 + index, height: 7, colorType: color, depth: depth, using: &random)
                    seeds.append(image.file(isInterlaced: index % 3 == 0, extra: [chunk]))
                }
            }
            return seeds
        }) { _ in
            var used = PNGDecoder(maximumPixelCount: 1 << 16, maximumRowByteCount: 1 << 18), several = PNGDecoder(maximumPixelCount: 1 << 16, maximumRowByteCount: 1 << 18, lanes: 2)
            return { file in
                guard let info = try? PNGInfo(file), info.width * info.height <= 1 << 16 else { return .fine(outputByteCount: 0) }
                let choice = file.byteCount
                let formats = PixelFormat.allCases.filter { $0 != .native }
                let format = formats[choice % formats.count], space = spaces[choice / 7 % spaces.count], orientation = Orientation.allCases[choice / 3 % 8]
                let upright = decode(&used, info, file, format, space, .up), turned = decode(&used, info, file, format, space, orientation)
                var new = PNGDecoder(maximumPixelCount: 1 << 16, maximumRowByteCount: 1 << 18)
                if let wrong = CodecBody.difference(turned, decode(&new, info, file, format, space, orientation), "a decoder used before, a new one") { return .wrong(wrong) }
                if let wrong = CodecBody.difference(turned, decode(&several, info, file, format, space, orientation), "one lane, several") { return .wrong(wrong) }
                var expected = upright
                if case let .bytes(pixels) = upright { expected = .bytes(turn(pixels, info.width, info.height, orientation)) }
                if let wrong = CodecBody.difference(expected, turned, "turned here, turned by the decoder") { return .wrong(wrong) }
                return .fine(outputByteCount: info.width * info.height * 40)
            }
        }
        target.maximumInputByteCount = 8 << 10
        target.dictionary = ["IHDR", "PLTE", "IDAT", "tRNS", "gAMA", "cICP", "iCCP", "sRGB", "eXIf", "cHRM", "acsp", "para", "curv", "rXYZ", "rTRC"].map { Array($0.utf8) }
        target.repair = Repairs.png
        return target
    }()

    private static func decode(_ decoder: inout PNGDecoder, _ info: PNGInfo, _ file: RawSpan, _ format: PixelFormat, _ space: ColorSpace?, _ orientation: Orientation) -> Decoded {
        let row = info.rowByteCount(as: format, orientation: orientation)
        return CodecBody.withRoom(row * info.size(orientation).height, filler: 0xA5) { room in
            // All of it: a decoder that leaves some of it out gives other bytes than one that doesn't.
            room.initializeMemory(as: UInt8.self, repeating: 0xA5)
            var span = MutableRawSpan(_unsafeBytes: room)
            do throws(BytesError) { try decoder.decode(file, as: format, in: space, orientation: orientation, into: &span) } catch { return .failed(error) }
            return .bytes(Array(room))
        }
    }

    /// Each pixel to its place, by the definition.
    private static func turn(_ pixels: [UInt8], _ width: Int, _ height: Int, _ orientation: Orientation) -> [UInt8] {
        let size = pixels.count / (width * height)
        let columns = orientation.isQuarterTurn ? height : width
        var turned = [UInt8](repeating: 0, count: pixels.count)
        for y in 0..<height {
            for x in 0..<width {
                let (column, row) = switch orientation {
                case .up: (x, y)
                case .upMirrored: (width - 1 - x, y)
                case .down: (width - 1 - x, height - 1 - y)
                case .downMirrored: (x, height - 1 - y)
                case .leftMirrored: (y, x)
                case .right: (height - 1 - y, x)
                case .rightMirrored: (height - 1 - y, width - 1 - x)
                case .left: (y, width - 1 - x)
                }
                for byte in 0..<size { turned[(row * columns + column) * size + byte] = pixels[(y * width + x) * size + byte] }
            }
        }
        return turned
    }

    // MARK: Profiles

    /// A profile, as an image's and as the space that's wanted. The input is the profile itself.
    private static let profiles: FuzzTarget = {
        var target = FuzzTarget("icc-profile", seeds: {
            let columns = [[0.4361, 0.2225, 0.0139], [0.3851, 0.7169, 0.0971], [0.1431, 0.0606, 0.7139]]
            let ramp = (0..<16).map { Double($0) / 15 }
            var gray = TestProfile()
            gray.space = "GRAY"
            gray.tags = [("wtpt", TestProfile.xyz(0.9642, 1, 0.8249)), ("kTRC", TestProfile.curve([563]))]
            var seeds = [
                TestProfile.matrix(columns, [TestProfile.curve([])]), TestProfile.matrix(columns, [TestProfile.curve([563])]), TestProfile.matrix(columns, [TestProfile.curve((0..<64).map { UInt16($0 * $0 * 16) })]),
                TestProfile.matrix(columns, [TestProfile.parametric(0, [2.2])]), TestProfile.matrix(columns, [TestProfile.parametric(4, [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045, 0, 0])]), gray,
            ]
            gray.connection = "Lab "
            seeds.append(gray)
            for isWide in [false, true] {
                for connection in ["XYZ ", "Lab "] {
                    var table = TestProfile()
                    table.connection = connection
                    table.tags = [("wtpt", TestProfile.xyz(0.9642, 1, 0.8249)), ("A2B0", TestProfile.table(isWide: isWide, points: 3, input: ramp, output: ramp) { [$0 * 0.5, $1 * 0.5, $2 * 0.4] })]
                    seeds.append(table)
                }
            }
            return seeds.map(\.bytes)
        }) { _ in
            var random = SplitMix64(seed: 12)
            let images = [(0, 8), (2, 8), (6, 16)].map { TestImage(width: 19, height: 5, colorType: $0, depth: $1, using: &random) }
            let plain = images.map { $0.file() }
            var used = PNGDecoder()
            return { profile in
                let space: ColorSpace? = (try? ICCProfile(profile)).map(ColorSpace.init)
                let bytes = profile.withUnsafeBytes { Array($0) }
                var total = 0
                for (image, plain) in zip(images, plain) {
                    // The image's own: a profile that can't be read is passed over.
                    let file = image.file(extra: [("iCCP", TestImage.profileChunk(bytes))])
                    guard let info = try? PNGInfo(file.span.bytes) else { return .wrong("an image can't be read for its profile") }
                    for format in [PixelFormat.rgba8, .rgba16, .rgba16Float] {
                        var new = PNGDecoder()
                        let once = decode(&used, info, file.span.bytes, format, .displayP3, .up)
                        if let wrong = CodecBody.difference(once, decode(&new, info, file.span.bytes, format, .displayP3, .up), "from the profile: a decoder used before, a new one") { return .wrong(wrong) }
                        guard let space else { continue }
                        let into = decode(&used, info, plain.span.bytes, format, space, .up)
                        if let wrong = CodecBody.difference(into, decode(&new, info, plain.span.bytes, format, space, .up), "to the profile: a decoder used before, a new one") { return .wrong(wrong) }
                        total += 4000
                    }
                }
                return .fine(outputByteCount: total)
            }
        }
        target.maximumInputByteCount = 8 << 10
        target.dictionary = ["acsp", "para", "curv", "XYZ ", "Lab ", "RGB ", "GRAY", "mft1", "mft2", "mAB ", "A2B0", "A2B1", "wtpt", "chad", "rXYZ", "gXYZ", "bXYZ", "rTRC", "gTRC", "bTRC", "kTRC"].map { Array($0.utf8) }
            + [[0, 0, 0, 0], [0x7F, 0xFF, 0xFF, 0xFF], [0x80, 0, 0, 0], [0xFF, 0xFF, 0xFF, 0xFF], [0, 1, 0, 0]]
        return target
    }()

    // MARK: Writing

    /// Pixels to a file and back, however it's made. Eight bytes say how, the rest are the pixels.
    private static let encoder: FuzzTarget = {
        var target = FuzzTarget("png-encode", seeds: {
            var random = SplitMix64(seed: 13)
            var seeds: [[UInt8]] = []
            for layout in 0..<UInt8(layouts.count) {
                for kind in 0..<4 {
                    let pixels: [UInt8] = (0..<3000).map { index in
                        switch kind {
                        case 0: UInt8.random(in: 0...255, using: &random)
                        case 1: UInt8(index / 16 % 5 * 51)
                        case 2: UInt8(index % 4 == 3 ? 255 : index / 4 & 0xFF)
                        default: index % 97 < 3 ? 7 : 0
                        }
                    }
                    seeds.append([UInt8(kind * 3 + Int(layout)) % 11, layout, UInt8(kind * 5 + 3), 40, UInt8(kind), 0, layout, UInt8(kind)] + pixels)
                }
            }
            return seeds
        }) { _ in
            var decoder = PNGDecoder()
            // One of each kind, used again and again.
            var encoders: [Int: EncoderBox] = [:]
            return { input in
                guard input.byteCount > 8 else { return .fine(outputByteCount: 0) }
                let choices = (0..<8).map { Int(input.unsafeLoad(fromByteOffset: $0, as: UInt8.self)) }
                let compression: PNGEncoder.Compression = switch choices[0] % 11 {
                case 0: .fastest
                case 1: .fast
                case let level: .level(level - 1)
                }
                let layout = layouts[choices[1] % layouts.count]
                let reductions = PNGEncoder.Reductions(rawValue: UInt8(choices[2] & 15)), lanes = 1 + choices[2] >> 4 % 3, band = [64 << 10, 70001, 100_000, 256 << 10][choices[4] % 4]
                let used = (choices[3] + 1) * layout.bytesPerPixel, stride = used + [0, 0, 3, 16][choices[5] % 4]
                // Most images are small. One in eight has the same pixels again and again, for more than one band.
                var bytes = input.extracting(droppingFirst: 8).withUnsafeBytes { Array($0) }
                let isLarge = choices[7] % 8 == 0
                if isLarge {
                    let some = bytes
                    bytes.reserveCapacity(250_000 + some.count)
                    while bytes.count < 250_000 { bytes += some }
                }
                let pixels = bytes.span.bytes
                guard pixels.byteCount >= used else { return .fine(outputByteCount: 0) }
                let width = choices[3] + 1, height = min((pixels.byteCount - used) / stride + 1, isLarge ? 4000 : 400)
                let isGray = layout.channels.count < 3
                let space: ColorSpace? = choices[6] % 4 == 0 && !isGray ? spaces[choices[6] / 4 % spaces.count] : nil
                let count = stride * (height - 1) + used
                // Exactly the pixels, so that a read after the last row's end is one after malloc's.
                return CodecBody.withCopy(pixels.extracting(0..<count)) { pixels in
                    let key = (choices[0] % 11) << 16 | choices[2] % 48 << 8 | choices[4] % 4
                    let encoder = encoders[key] ?? EncoderBox(PNGEncoder(compression, reductions: reductions, lanes: lanes, bandByteCount: band))
                    encoders[key] = encoders.count < 40 ? encoder : nil
                    guard let most = encoder.encoder.maximumByteCount(width: width, height: height, as: layout) else { return .wrong("no maximum for \(width) by \(height)") }
                    let made = CodecBody.whole(capacity: most, filler: 0x5A) { output throws(BytesError) in
                        try encoder.encoder.encode(pixels, width: width, height: height, as: layout, in: space, rowByteCount: stride, into: &output)
                    }
                    var plain = PNGEncoder(.fastest)
                    let other = CodecBody.whole(capacity: plain.maximumByteCount(width: width, height: height, as: layout)!, filler: 0xA5) { output throws(BytesError) in
                        try plain.encode(pixels, width: width, height: height, as: layout, rowByteCount: stride, into: &output)
                    }
                    guard case let .bytes(file) = made, case let .bytes(simple) = other else { return .wrong("not written: \(made == other)") }
                    guard let info = try? PNGInfo(file.span.bytes), info.warnings.isEmpty, info.width == width, info.height == height else { return .wrong("the file can't be read") }
                    guard let simpleInfo = try? PNGInfo(simple.span.bytes) else { return .wrong("the plain file can't be read") }
                    let back = decode(&decoder, info, file.span.bytes, .rgba16, nil, .up)
                    if case .failed = back { return .wrong("the file can't be decoded") }
                    if let wrong = CodecBody.difference(back, decode(&decoder, simpleInfo, simple.span.bytes, .rgba16, nil, .up), "\(compression), .fastest") { return .wrong(wrong) }
                    // And what it is, where the pixels are as a decoder writes them.
                    if let format = [PixelLayout.rgba8: PixelFormat.rgba8, .bgra8: .bgra8, .rgb8: .rgb8, .gray8: .gray8][layout], !reductions.contains(.gray) || layout != .gray8,
                       case let .bytes(decoded) = decode(&decoder, info, file.span.bytes, format, nil, .up) {
                        for y in 0..<height {
                            let row = pixels.extracting(y * stride..<y * stride + used).withUnsafeBytes { Array($0) }
                            if row != Array(decoded[y * used..<(y + 1) * used]) { return .wrong("other pixels than were given") }
                        }
                    }
                    return .fine(outputByteCount: width * height * 40)
                }
            }
        }
        target.maximumInputByteCount = 16 << 10
        target.isParallel = true
        return target
    }()

    private static let layouts: [PixelLayout] = PixelLayout.Channels.allCases.flatMap { channels in
        [PixelLayout(channels), PixelLayout(channels, depth: .sixteen)] + (channels.hasAlpha ? [PixelLayout(channels, isPremultiplied: true), PixelLayout(channels, depth: .sixteen, isPremultiplied: true)] : [])
    }

    /// An encoder in a dictionary.
    private final class EncoderBox {
        var encoder: PNGEncoder
        init(_ encoder: consuming PNGEncoder) { self.encoder = encoder }
    }
}
