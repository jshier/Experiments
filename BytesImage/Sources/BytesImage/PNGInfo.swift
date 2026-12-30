//
//  PNGInfo.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

public import Bytes

/// What a PNG file says of its image before the pixels: size, kind, palette, color, density.
///
/// ```swift
/// let info = try PNGInfo(file)
/// var pixels = [UInt8](repeating: 0, count: try info.byteCount(as: .rgba8))
/// ```
///
/// Making one reads the chunks before the image's data and allocates nothing. Chunks that can be long are ranges of the file.
public struct PNGInfo: Hashable, Sendable {
    /// What a pixel is made of.
    public enum ColorType: UInt8, Hashable, Sendable, CaseIterable {
        case gray = 0
        case rgb = 2
        case palette = 3
        case grayAlpha = 4
        case rgba = 6

        /// Samples of a pixel in the file.
        public var channelCount: Int {
            switch self {
            case .gray, .palette: 1
            case .grayAlpha: 2
            case .rgb: 3
            case .rgba: 4
            }
        }
    }

    /// Something wrong with a file whose image can be decoded all the same.
    public struct Warnings: OptionSet, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        /// A chunk that isn't needed for the pixels has a wrong checksum, contents that can't be right, or no place in this kind of
        /// image (a palette with grays), or it's the second of its type. It's ignored: `tRNS` too, so the image is opaque.
        public static let damagedAncillaryChunk = Self(rawValue: 1)
        /// The compressed data goes on after the image's last row. The rest isn't decompressed, and the checksum after it not checked.
        public static let excessImageData = Self(rawValue: 2)
        /// The compressed data ends after the last row, but before its checksum.
        public static let missingChecksum = Self(rawValue: 4)
    }

    /// Pixels in a row, at least 1.
    public let width: Int
    /// Rows, at least 1.
    public let height: Int
    /// Bits of a sample: 1, 2, 4, 8, or 16.
    public let bitDepth: Int
    public let colorType: ColorType
    /// Whether the image is stored in Adam7's seven passes.
    public let isInterlaced: Bool

    /// Where the palette is in the file: 3 bytes for each color.
    public private(set) var palette: Range<Int>?
    /// Where `tRNS` is in the file: an alpha for each of the palette's first colors, or the one transparent color.
    public private(set) var transparency: Range<Int>?
    /// Where the ICC profile's chunk (`iCCP`) is in the file: its name, 0, 0, and the profile compressed with zlib.
    public private(set) var profile: Range<Int>?
    /// Where Exif data is in the file, if it's before the image's data.
    public private(set) var exif: Range<Int>?
    /// The rendering intent of an sRGB image (`sRGB`), 0 through 3.
    public private(set) var sRGBIntent: UInt8?
    /// The image's gamma times 100,000 (`gAMA`).
    public private(set) var gamma: UInt32?
    /// White, red, green, and blue as chromaticities x and y, times 100,000 (`cHRM`).
    public private(set) var chromaticities: SIMD8<UInt32>?
    /// `cICP`: color primaries, transfer function, matrix, and full range, numbered as in H.273.
    public private(set) var codingIndependentCodePoints: SIMD4<UInt8>?
    /// `pHYs`: pixels per unit across and down.
    public private(set) var density: SIMD2<UInt32>?
    /// Whether ``density``'s unit is the meter; otherwise only its aspect ratio means something.
    public private(set) var densityIsPerMeter = false
    /// How many frames an animated PNG has (`acTL`). The decoder decodes the image that viewers without animation show.
    public private(set) var frameCount: Int?
    public package(set) var warnings: Warnings = []

    /// Where the first `IDAT` chunk begins (its length).
    package private(set) var imageDataStart = 0

    /// Bits of a pixel in the file.
    public var bitsPerPixel: Int { bitDepth &* colorType.channelCount }

    /// Whether any pixel may be other than opaque.
    public var hasTransparency: Bool { colorType == .rgba || colorType == .grayAlpha || transparency != nil }

    /// Bytes of a row without padding.
    public func rowByteCount(as format: PixelFormat) -> Int {
        guard let bytes = format.bytesPerPixel else { return Self.packedByteCount(width, bitsPerPixel) }
        // A width has 31 bits: no overflow.
        return width &* bytes
    }

    /// Bytes of a row without padding when the image is upright: a quarter turn makes rows of the file's columns.
    public func rowByteCount(as format: PixelFormat, orientation: Orientation) -> Int {
        guard orientation.isQuarterTurn else { return rowByteCount(as: format) }
        return format.bytesPerPixel.map { height &* $0 } ?? Self.packedByteCount(height, bitsPerPixel)
    }

    /// Bytes of the image without padding between its rows.
    ///
    /// - Throws: ``BytesError/limitExceeded`` if it doesn't fit an `Int`.
    public func byteCount(as format: PixelFormat) throws(BytesError) -> Int {
        let (count, overflow) = rowByteCount(as: format).multipliedReportingOverflow(by: height)
        guard !overflow else { throw .limitExceeded }
        return count
    }

    /// Bytes of `width` pixels packed. Both are small enough: 31 bits, and at most 64.
    static func packedByteCount(_ width: Int, _ bitsPerPixel: Int) -> Int { (width &* bitsPerPixel &+ 7) &>> 3 }

    /// Reads a file's chunks up to its image data.
    ///
    /// - Parameters:
    ///   - file: The file, from its first byte.
    ///   - verifiesChecksums: Whether to check the chunks' CRCs.
    /// - Throws: ``BytesError/invalidValue`` for what isn't a PNG, or isn't a valid one; ``BytesError/checksumMismatch`` for a wrong
    ///   checksum of a chunk that's needed; ``BytesError/insufficientData`` for a file that ends before its image data
    ///   (one that ends in it has an info, and the decoder gives the rows there are);
    ///   ``BytesError/unsupported`` for a critical chunk nobody has defined, and Apple's own variant of the format (`CgBI`).
    public init(_ file: RawSpan, verifiesChecksums: Bool = true) throws(BytesError) {
        guard file.byteCount >= 8 else { throw .insufficientData }
        guard try PNGChunk.word(file, at: 0) == 0x8950_4E47, try PNGChunk.word(file, at: 4) == 0x0D0A_1A0A else { throw .invalidValue }
        let header = try PNGChunk(file, at: 8)
        guard header.type != .appleVariant else { throw .unsupported }
        guard header.type == .header, header.contents.count == 13 else { throw .invalidValue }
        if verifiesChecksums, try !header.isIntact(in: file) { throw .checksumMismatch }
        let at = header.contents.lowerBound
        let width = try PNGChunk.word(file, at: at)
        let height = try PNGChunk.word(file, at: at &+ 4)
        guard width > 0, height > 0, width <= UInt32(Int32.max), height <= UInt32(Int32.max) else { throw .invalidValue }
        self.width = Int(width)
        self.height = Int(height)
        let depth = try PNGChunk.byte(file, at: at &+ 8)
        guard let colorType = try ColorType(rawValue: PNGChunk.byte(file, at: at &+ 9)) else { throw .invalidValue }
        let isDepthValid = switch colorType {
        case .gray: depth == 1 || depth == 2 || depth == 4 || depth == 8 || depth == 16
        case .palette: depth == 1 || depth == 2 || depth == 4 || depth == 8
        case .rgb, .grayAlpha, .rgba: depth == 8 || depth == 16
        }
        guard isDepthValid else { throw .invalidValue }
        bitDepth = Int(depth)
        self.colorType = colorType
        // Compression and filtering have one method each; interlacing has none or Adam7.
        guard try PNGChunk.byte(file, at: at &+ 10) == 0, try PNGChunk.byte(file, at: at &+ 11) == 0 else { throw .invalidValue }
        switch try PNGChunk.byte(file, at: at &+ 12) {
        case 0: isInterlaced = false
        case 1: isInterlaced = true
        default: throw .invalidValue
        }

        var position = header.end
        while true {
            // The image's data may be cut off: the decoder's to tell.
            if try PNGChunk.word(file, at: position &+ 4) == PNGChunk.Kind.imageData.rawValue { break }
            let chunk = try PNGChunk(file, at: position)
            let isIntact = verifiesChecksums ? try chunk.isIntact(in: file) : true
            if chunk.type.isCritical {
                guard isIntact else { throw .checksumMismatch }
                guard chunk.type == .palette else {
                    // An end without an image, a second header; else something new.
                    throw chunk.type == .end || chunk.type == .header ? .invalidValue : .unsupported
                }
                let isValid = palette == nil && chunk.contents.count % 3 == 0 && !chunk.contents.isEmpty && chunk.contents.count <= 768
                    && colorType != .gray && colorType != .grayAlpha
                // Only where the pixels are its colors is it needed; elsewhere libpng goes on too.
                guard isValid || colorType != .palette else { throw .invalidValue }
                if isValid { palette = chunk.contents } else { warnings.insert(.damagedAncillaryChunk) }
            } else {
                let isRead = isIntact ? try read(chunk, of: file) : false
                if !isRead { warnings.insert(.damagedAncillaryChunk) }
            }
            position = chunk.end
        }
        guard colorType != .palette || palette != nil else { throw .invalidValue }
        imageDataStart = position
    }

    /// Takes in a chunk that isn't critical.
    ///
    /// - Returns: `false` if its contents can't be right, or it's the second of its type: the first one counts, as in libpng.
    private mutating func read(_ chunk: PNGChunk, of file: RawSpan) throws(BytesError) -> Bool {
        let at = chunk.contents.lowerBound
        let count = chunk.contents.count
        switch chunk.type {
        case .transparency:
            let isValid = switch colorType {
            case .gray: count == 2
            case .rgb: count == 6
            // It comes after the palette, and has no more entries.
            case .palette: palette.map { count > 0 && count <= $0.count / 3 } ?? false
            case .grayAlpha, .rgba: false
            }
            guard isValid, transparency == nil else { return false }
            transparency = chunk.contents
        case .profile:
            guard count > 2, profile == nil else { return false }
            profile = chunk.contents
        case .exif:
            guard exif == nil else { return false }
            exif = chunk.contents
        case .sRGB:
            guard count == 1, sRGBIntent == nil, try PNGChunk.byte(file, at: at) <= 3 else { return false }
            sRGBIntent = try PNGChunk.byte(file, at: at)
        case .gamma:
            guard count == 4, gamma == nil, try PNGChunk.word(file, at: at) > 0 else { return false }
            gamma = try PNGChunk.word(file, at: at)
        case .chromaticities:
            guard count == 32, chromaticities == nil else { return false }
            var values = SIMD8<UInt32>.zero
            for index in 0..<8 { values[index] = try PNGChunk.word(file, at: at &+ index &* 4) }
            chromaticities = values
        case .codePoints:
            guard count == 4, codingIndependentCodePoints == nil else { return false }
            codingIndependentCodePoints = try SIMD4(
                PNGChunk.byte(file, at: at), PNGChunk.byte(file, at: at &+ 1), PNGChunk.byte(file, at: at &+ 2), PNGChunk.byte(file, at: at &+ 3)
            )
        case .density:
            guard count == 9, density == nil else { return false }
            density = try SIMD2(PNGChunk.word(file, at: at), PNGChunk.word(file, at: at &+ 4))
            densityIsPerMeter = try PNGChunk.byte(file, at: at &+ 8) == 1
        case .animation:
            guard count == 8, frameCount == nil else { return false }
            frameCount = try Int(PNGChunk.word(file, at: at))
        default:
            break
        }
        return true
    }
}

/// A chunk of a PNG file: its type and where its contents are.
///
/// Chunks refer to places all over the file (the palette and `tRNS` are read when the pixels' format is known, checksums before
/// contents): so these are reads at positions, each checked, rather than a `BytesReader`'s, which goes on from where it is.
struct PNGChunk {
    /// Four letters. A capital first letter says that the image can't be decoded without knowing the chunk.
    struct Kind: Equatable {
        let rawValue: UInt32

        var isCritical: Bool { rawValue & 0x2000_0000 == 0 }

        static let header = Self(rawValue: 0x4948_4452) // IHDR
        static let palette = Self(rawValue: 0x504C_5445) // PLTE
        static let imageData = Self(rawValue: 0x4944_4154) // IDAT
        static let end = Self(rawValue: 0x4945_4E44) // IEND
        static let transparency = Self(rawValue: 0x7452_4E53) // tRNS
        static let profile = Self(rawValue: 0x6943_4350) // iCCP
        static let exif = Self(rawValue: 0x6558_4966) // eXIf
        static let sRGB = Self(rawValue: 0x7352_4742) // sRGB
        static let gamma = Self(rawValue: 0x6741_4D41) // gAMA
        static let chromaticities = Self(rawValue: 0x6348_524D) // cHRM
        static let codePoints = Self(rawValue: 0x6349_4350) // cICP
        static let density = Self(rawValue: 0x7048_5973) // pHYs
        static let animation = Self(rawValue: 0x6163_544C) // acTL
        static let appleVariant = Self(rawValue: 0x4367_4249) // CgBI
    }

    let type: Kind
    let contents: Range<Int>

    /// The place after the chunk's checksum.
    var end: Int { contents.upperBound &+ 4 }

    /// The chunk that begins at `position`, all of it in the file.
    ///
    /// - Throws: ``BytesError/insufficientData`` if it isn't; ``BytesError/invalidValue`` for a length over 2^31 - 1.
    init(_ file: RawSpan, at position: Int) throws(BytesError) {
        let length = try Self.word(file, at: position)
        guard length <= UInt32(Int32.max) else { throw .invalidValue }
        type = try Kind(rawValue: Self.word(file, at: position &+ 4))
        let start = position &+ 8
        guard file.byteCount &- start >= Int(length) &+ 4 else { throw .insufficientData }
        contents = start..<(start &+ Int(length))
    }

    /// A chunk of the image's data at `position`, as much as the file has of it, and whether that's all.
    ///
    /// - Throws: ``BytesError/insufficientData`` if not even its length and type are there; ``BytesError/invalidValue`` as above.
    static func imageData(_ file: RawSpan, at position: Int) throws(BytesError) -> (chunk: Self, isWhole: Bool) {
        let length = try word(file, at: position)
        guard length <= UInt32(Int32.max) else { throw .invalidValue }
        let type = try Kind(rawValue: word(file, at: position &+ 4))
        let start = position &+ 8
        let count = min(Int(length), file.byteCount &- start)
        return (Self(type: type, contents: start..<(start &+ count)), file.byteCount &- start >= Int(length) &+ 4)
    }

    private init(type: Kind, contents: Range<Int>) {
        self.type = type
        self.contents = contents
    }

    /// Whether the chunk's checksum, of its type and contents, is right.
    func isIntact(in file: RawSpan) throws(BytesError) -> Bool {
        try CRC32.checksum(file.extracting((contents.lowerBound &- 4)..<contents.upperBound)) == Self.word(file, at: contents.upperBound)
    }

    /// Four bytes, the first one highest.
    static func word(_ file: RawSpan, at position: Int) throws(BytesError) -> UInt32 {
        guard position >= 0, file.byteCount &- position >= 4 else { throw .insufficientData }
        // Unsafe: an unchecked load. Safe: all four bytes are in the file (checked above).
        return unsafe UInt32(bigEndian: file.unsafeLoadUnaligned(fromUncheckedByteOffset: position, as: UInt32.self))
    }

    static func byte(_ file: RawSpan, at position: Int) throws(BytesError) -> UInt8 {
        guard position >= 0, position < file.byteCount else { throw .insufficientData }
        // Unsafe: an unchecked load. Safe: the byte is in the file (checked above).
        return unsafe file.unsafeLoad(fromUncheckedByteOffset: position, as: UInt8.self)
    }
}
