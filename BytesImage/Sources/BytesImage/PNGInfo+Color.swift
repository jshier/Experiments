//
//  PNGInfo+Color.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

public import Bytes
import BytesCompression

public extension PNGInfo {
    /// Which space an image's colors are of, and how that's known.
    struct ColorDescription: Hashable, Sendable {
        /// What says so, in the order in which they count.
        public enum Origin: Hashable, Sendable, CaseIterable {
            /// `cICP`.
            case codePoints
            /// `iCCP`.
            case profile
            /// The chunk of that name.
            case sRGB
            /// `gAMA`, `cHRM`, or both. What's missing is sRGB's.
            case gamma
            /// Nothing: it's taken for sRGB.
            case assumed
        }

        public let space: ColorSpace
        public let origin: Origin
        /// Whether a chunk that counts for more was passed over: it's damaged, or not for this kind of image (such as a profile for RGB with an image of grays).
        public let hasDamagedChunk: Bool
    }

    /// The space of the image's colors, by the first of `cICP`, `iCCP`, `sRGB`, and `gAMA` with `cHRM` that says so and can be right; sRGB if none does.
    ///
    /// ```swift
    /// let colors = info.colorSpace(of: file)
    /// if colors.space.isHighDynamicRange { … }
    /// ```
    ///
    /// Code points that are reserved or unspecified are passed over without being damage.
    ///
    /// - Parameter file: The file this was read from.
    func colorSpace(of file: RawSpan) -> ColorDescription {
        var contents: [UInt8] = []
        let (model, origin, hasDamagedChunk) = colorModel(of: file) { () throws(BytesError) in
            // (Two statements: with the array inside the other call Swift 6.4.4 makes code that LLVM refuses.)
            contents = try profileContents(of: file)
            return try ColorModel(profile: contents.span.bytes)
        }
        return ColorDescription(space: ColorSpace(model, bytes: origin == .profile ? contents : []), origin: origin, hasDamagedChunk: hasDamagedChunk)
    }

    /// The image's ICC profile, decompressed.
    ///
    /// - Parameter file: The file this was read from.
    /// - Throws: ``BytesError/invalidValue`` if there's none, or one that can't be decompressed; ``BytesError/insufficientData`` for one that's cut off; ``BytesError/limitExceeded`` for one
    ///   of more than ``ICCProfile/maximumByteCount``.
    func profileContents(of file: RawSpan) throws(BytesError) -> [UInt8] {
        guard let place = Self.compressedProfile(profile, of: file) else { throw .invalidValue }
        var storage: RawStorage?
        var inflater = DeflateDecoder(format: .raw)
        let (contents, count) = try Self.inflateProfile(file.extracting(place), &inflater, into: &storage)
        return contents.bytes(0..<count).withUnsafeBytes { unsafe [UInt8]($0) }
    }
}

extension PNGInfo {
    /// The space in numbers, as ``colorSpace(of:)`` has it.
    ///
    /// - Parameter readProfile: Reads the file's profile.
    func colorModel(
        of file: RawSpan, _ readProfile: () throws(BytesError) -> ColorModel
    ) -> (model: ColorModel, origin: ColorDescription.Origin, hasDamagedChunk: Bool) {
        var isDamaged = false
        if let points = codingIndependentCodePoints {
            if let model = ColorModel(codePoints: points) { return (model, .codePoints, false) }
            // PNG has RGB only.
            if points[2] != 0 || points[3] > 1 { isDamaged = true }
        }
        if profile != nil {
            let hasGrays = colorType == .gray || colorType == .grayAlpha
            if let model = try? readProfile(), model.isGray == hasGrays { return (model, .profile, isDamaged) }
            isDamaged = true
        }
        if sRGBIntent != nil { return (.sRGB, .sRGB, isDamaged) }
        guard gamma != nil || chromaticities != nil else { return (.sRGB, .assumed, isDamaged) }
        var primaries = ColorSpace.Primaries.sRGB
        if let places = chromaticities {
            func place(_ index: Int) -> SIMD2<Double> { SIMD2(Double(places[index]), Double(places[index + 1])) / 100_000 }
            primaries = ColorSpace.Primaries(red: place(2), green: place(4), blue: place(6), white: place(0))
        }
        var curve = ColorCurve.parametric(.sRGB)
        if let gamma {
            // (Not 0: that's checked where it's read. Powers beyond 100 are nobody's.)
            guard let power = ColorSpace.ParametricCurve(g: 100_000 / Double(gamma)) else { return (.sRGB, .assumed, true) }
            curve = .parametric(power)
        }
        guard let model = ColorModel(primaries, curve) else { return (.sRGB, .assumed, true) }
        return (model, .gamma, isDamaged)
    }

    /// Where a profile's DEFLATE data is, in its chunk: after its name of up to 79 bytes, 0, the method (0), and zlib's two bytes.
    static func compressedProfile(_ chunk: Range<Int>?, of file: RawSpan) -> Range<Int>? {
        guard let chunk, chunk.upperBound <= file.byteCount else { return nil }
        var position = chunk.lowerBound
        while position < chunk.upperBound, position &- chunk.lowerBound < 80, let byte = try? PNGChunk.byte(file, at: position) {
            position &+= 1
            guard byte == 0 else { continue }
            guard position &- chunk.lowerBound > 1, chunk.upperBound &- position >= 3, let method = try? PNGChunk.byte(file, at: position), method == 0,
                  let first = try? PNGChunk.byte(file, at: position &+ 1), let second = try? PNGChunk.byte(file, at: position &+ 2),
                  // As for the image's data: DEFLATE, a window of at most 32 KB, the check bits, no preset dictionary.
                  first & 15 == 8, first >> 4 <= 7, (Int(first) << 8 | Int(second)) % 31 == 0, second & 0x20 == 0
            else { return nil }
            return (position &+ 3)..<chunk.upperBound
        }
        return nil
    }

    /// Decompresses a profile, as much of it as it says it has: with 16 bytes after that to read.
    ///
    /// - Parameters:
    ///   - inflater: One for raw DEFLATE.
    ///   - storage: Memory of the last, used again if it's enough.
    /// - Returns: The memory, and the profile's size.
    static func inflateProfile(
        _ compressed: RawSpan, _ inflater: inout DeflateDecoder, into storage: inout RawStorage?
    ) throws(BytesError) -> (storage: RawStorage, byteCount: Int) {
        let slack = 16
        // (No more than asked for, though the memory may have room: what comes after a profile may be damaged.)
        func inflate(_ room: RawStorage, _ count: Int, _ inflater: inout DeflateDecoder) throws(BytesError) -> Int {
            inflater.reset()
            // Unsafe: the storage's bytes to write. Safe: they're the caller's alone, and nobody reads them meanwhile.
            return try unsafe room.withMutableBytes(0..<count) { buffer throws(BytesError) in
                try inflater.decompress(compressed, into: &buffer, historyCount: 0).produced
            }
        }
        // Most are smaller than this. For the others this says how large they are.
        let most = 8192 &- slack
        let first = PNGDecoder.storage(&storage, 8192)
        let made = try inflate(first, most, &inflater)
        guard made >= 128 else { throw .insufficientData }
        let byteCount = try Int(PNGChunk.word(first.bytes(0..<4), at: 0))
        guard byteCount <= ICCProfile.maximumByteCount else { throw .limitExceeded }
        // DEFLATE makes at most 1,032 bytes of one: no memory for more than there can be.
        guard byteCount >= 132, byteCount <= compressed.byteCount &* 1032 else { throw .insufficientData }
        if byteCount <= made { return (first, byteCount) }
        guard byteCount > most else { throw .insufficientData }
        let whole = PNGDecoder.storage(&storage, byteCount &+ slack)
        guard try inflate(whole, byteCount, &inflater) >= byteCount else { throw .insufficientData }
        return (whole, byteCount)
    }
}
