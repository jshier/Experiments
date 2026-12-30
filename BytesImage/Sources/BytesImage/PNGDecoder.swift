//
//  PNGDecoder.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

public import Bytes
import BytesCompression

/// Decodes PNG images, one after the other, into the caller's memory.
///
/// ```swift
/// var decoder = PNGDecoder()
/// let info = try PNGInfo(file)
/// var pixels = [UInt8](repeating: 0, count: try info.byteCount(as: .rgba8))
/// var span = pixels.mutableSpan
/// var bytes = span.mutableBytes
/// try decoder.decode(file, as: .rgba8, into: &bytes)
/// ```
///
/// All types, depths, and interlacing of the format, to any ``PixelFormat``. A decoder keeps its buffers for the next image: only one
/// that needs larger ones than all before it allocates. ``releaseMemory()`` gives them back.
///
/// ## How it works
///
/// The image's data is inflated in steps into a buffer that stays in the cache, with the last 32 KB before it for the matches to come.
/// Rows are unfiltered from there in groups of 16 (`RowGroups`), into rows of their own, converted from those into the caller's, and
/// forgotten.
///
/// ## Colors
///
/// Decoding into a ``ColorSpace`` converts what the file says its colors are (``PNGInfo/colorSpace(of:)``) to it, relative to white, before alpha is multiplied and before 16 bits are cut to 8. A
/// palette's colors are converted instead of its pixels. Nothing is done where both spaces come to the same: an sRGB image in sRGB costs what it costs without a space. The tables for a pair of spaces
/// are kept for the images after.
///
/// ## Several threads
///
/// With more than one lane, images with enough data are inflated on several threads (`ParallelInflater`), while one at a time unfilters and converts what's
/// inflated: about three times as fast on eight cores for photos, for a third to a half more work. Buffers of 4 MB come with it, two more of them than lanes, of which only
/// what's used takes memory, and a copy of the compressed data if it's in several chunks. Small images are decoded on the calling thread as ever. Whatever is wrong with a file, it's decoded again on one thread, which says what it is.
///
/// ## Damaged and hostile files
///
/// Sizes are checked against the limits before anything is allocated, and with one lane memory follows the length of a row, not the image's size;
/// nothing is allocated for a file too short to have even one row. A file that ends early gives the rows it has and then
/// ``BytesError/insufficientData``; ``decodedRowCount`` says how many are there. (With several lanes the rows after those may have been written to.) So does one with a damaged chunk among several, up to
/// that; a file's only chunk of data is checked before it's decoded, and data that can't be decompressed may cost the rows of up to
/// 192 KB before the damage.
public struct PNGDecoder: ~Copyable {
    /// The most pixels an image may have.
    public let maximumPixelCount: Int
    /// The most bytes a row may have in the file, unpacked.
    public let maximumRowByteCount: Int
    /// Whether checksums are checked: the chunks' CRCs, and the Adler-32 of the image's data.
    public let verifiesChecksums: Bool
    /// How many threads decode an image together, at most.
    public let lanes: Int

    /// How many of the last image's rows are in the output: all of them, unless its decoding threw. (For an interlaced image 0
    /// until all are.)
    public private(set) var decodedRowCount = 0

    /// Of how many pieces the last image's data was put together: 1 if it was decoded in one go, without other threads.
    public internal(set) var pieceCount = 1

    private var inflater: DeflateDecoder
    /// For profiles, if ``inflater`` checks zlib's checksums.
    private var rawInflater: DeflateDecoder?
    var parallelInflater: ParallelInflater?
    /// The unfiltered rows, the converter's, and its table; inflated data; compressed data.
    private var rows: RawStorage?
    var inflated: RawStorage?
    var staged: RawStorage?
    /// The last conversion of colors, and the last image's profile: what it was compressed, what it is, and which number it has.
    private var colors: ColorConversion?
    private var compressedProfile: [UInt8] = []
    private var profile: RawStorage?
    private var profileModel: ColorModel?
    private var profileNumber = 0

    /// Creates a decoder. It allocates its buffers when it decodes the first image.
    ///
    /// - Parameters:
    ///   - maximumPixelCount: The most pixels an image may have: 2^28 unless said otherwise.
    ///   - maximumRowByteCount: The most bytes a row may have in the file, unpacked: 64 MB unless said otherwise. The decoder needs up to
    ///     about 50 times a row, for conversions up to 25 bytes for each of its pixels, and for a quarter turn as much as 32 rows of output.
    ///   - verifiesChecksums: Whether to check the file's checksums, which takes about 3% of the time.
    ///   - lanes: How many threads may decode an image together, the calling one among them: as many as the machine has performance cores, at most.
    public init(maximumPixelCount: Int = 1 << 28, maximumRowByteCount: Int = 1 << 26, verifiesChecksums: Bool = true, lanes: Int = 1) {
        precondition(maximumPixelCount >= 0 && maximumRowByteCount >= 0 && lanes > 0, "A negative limit, or nobody to do it")
        self.maximumPixelCount = maximumPixelCount
        self.maximumRowByteCount = maximumRowByteCount
        self.verifiesChecksums = verifiesChecksums
        self.lanes = lanes
        inflater = DeflateDecoder(format: verifiesChecksums ? .zlib : .raw)
    }

    /// Frees the buffers. The next image allocates them again.
    public mutating func releaseMemory() {
        rows = nil
        inflated = nil
        staged = nil
        parallelInflater = nil
        (colors, profile, profileModel) = (nil, nil, nil)
        compressedProfile = []
    }

    /// Decodes a file's image.
    ///
    /// ```swift
    /// // Upright, in sRGB, as an app shows it.
    /// let orientation = info.orientation(of: file)
    /// let row = info.rowByteCount(as: .premultipliedBGRA8, orientation: orientation)
    /// try decoder.decode(file, as: .premultipliedBGRA8, in: .sRGB, orientation: orientation, into: &bytes)
    /// ```
    ///
    /// - Parameters:
    ///   - file: The whole file.
    ///   - format: How to write pixels.
    ///   - space: The color space to write them in; `nil` for the file's own, whatever that is. Its chunks aren't looked at then.
    ///   - orientation: How the file's pixels are to be turned and mirrored on their way, usually ``PNGInfo/orientation(of:)``. A quarter turn makes rows of ``PNGInfo/height`` pixels.
    ///   - output: Where to: the first row at its start.
    ///   - rowByteCount: From a row to the next, if they're padded. The bytes between rows aren't touched, and the last row needs none.
    /// - Returns: What the file says of its image, with ``PNGInfo/warnings`` for what was wrong but could be decoded.
    /// - Throws: As ``PNGInfo/init(_:verifiesChecksums:)``; ``BytesError/limitExceeded`` for an image over a limit;
    ///   ``BytesError/insufficientCapacity`` if `output` or `rowByteCount` is too small; ``BytesError/insufficientData`` if the data ends
    ///   before the last row; ``BytesError/invalidValue`` for data that can't be decompressed, or a filter that doesn't exist;
    ///   ``BytesError/checksumMismatch``; ``BytesError/unsupported`` for ``PixelFormat/gray8`` of an image with color, for ``PixelFormat/native`` in a color space or of pixels below 8 bits that are to be
    ///   turned, for colors of high dynamic range in a format that can't have them (all but ``PixelFormat/rgba16Float``, and ``PixelFormat/rgba16`` in PQ or HLG), and for a space that images can't be converted to: of a
    ///   table of colors, of narrow range, or of grays for an image with color.
    @discardableResult
    public mutating func decode(
        _ file: RawSpan, as format: PixelFormat = .rgba8, in space: ColorSpace? = nil, orientation: Orientation = .up, into output: inout MutableRawSpan,
        rowByteCount: Int? = nil
    ) throws(BytesError) -> PNGInfo {
        try decode(file, as: format, in: space, orientation: orientation, into: &output, rowByteCount: rowByteCount, stopping: nil)
    }

    /// Decodes as ``decode(_:as:in:orientation:into:rowByteCount:)`` does, until a signal says to stop: then it throws ``BytesError/insufficientData``.
    package mutating func decode(
        _ file: RawSpan, as format: PixelFormat, in space: ColorSpace?, orientation: Orientation, into output: inout MutableRawSpan, rowByteCount: Int?,
        stopping signal: StopSignal?
    ) throws(BytesError) -> PNGInfo {
        (decodedRowCount, pieceCount) = (0, 1)
        var info = try PNGInfo(file, verifiesChecksums: verifiesChecksums)
        // Both have 31 bits: no overflow.
        guard info.width &* info.height <= maximumPixelCount else { throw .limitExceeded }
        let sourceRowByteCount = PNGInfo.packedByteCount(info.width, info.bitsPerPixel)
        guard sourceRowByteCount <= maximumRowByteCount else { throw .limitExceeded }
        guard format != .native || space == nil && (orientation == .up || info.bitsPerPixel >= 8) else { throw .unsupported }
        let used = info.rowByteCount(as: format, orientation: orientation)
        let stride = rowByteCount ?? used
        let (before, overflow) = stride.multipliedReportingOverflow(by: info.size(orientation).height &- 1)
        guard stride >= used, !overflow, output.byteCount >= used, output.byteCount &- used >= before else { throw .insufficientCapacity }

        let pixelByteCount = max(info.bitsPerPixel &>> 3, 1)
        let groupCount = RowGroups.rowCount(pixelByteCount: pixelByteCount)
        // DEFLATE makes at most 1,032 bytes of one. (The narrowest row that holds a pixel, in an interlaced image.)
        let leastRowByteCount = info.isInterlaced ? PNGInfo.packedByteCount((info.width &+ 7) &>> 3, info.bitsPerPixel) : sourceRowByteCount
        guard (file.byteCount &- info.imageDataStart) &* 1032 > leastRowByteCount else { throw .insufficientData }
        // Unsafe: loops with addresses in the conversion's storage and the profile's. Safe: both are kept here until the image is decoded, and the profile has room after it.
        let kernels = if let space { try unsafe prepareColors(&info, file, format, space) } else { nil as (ColorKernels.Place, Bool)? }
        let layout = Layout(info, sourceRowByteCount, groupCount: info.height < RowGroups.leastCount ? info.height : groupCount, format, hasColors: kernels != nil, orientation)
        let rows = Self.storage(&rows, layout.byteCount)
        // Unsafe: an address in the storage. Safe: the layout has room for the conversion's tables there, aligned for them; nobody else has it.
        let table = unsafe rows.pointer(0).assumingMemoryBound(to: UInt32.self)
        let conversion = try unsafe PixelConversion(info, file, to: format, table: table, colors: kernels)

        let total = RowSink.byteCount(info)
        let groupByteCount = layout.groupCount &* (sourceRowByteCount &+ 1)
        try output.withUnsafeMutableBytes { bytes throws(BytesError) in
            // Unsafe: the output's address. Safe: it has room for every row (checked above), and nobody else uses it during this call.
            let target = unsafe bytes.baseAddress.unsafelyUnwrapped
            if lanes > 1 {
                var sink = unsafe RowSink(info, layout, rows, conversion, table, format, to: target, stride: stride, orientation: orientation)
                if inflateTogether(file, info, total: total, groupByteCount: groupByteCount, &sink, stopping: signal) {
                    decodedRowCount = info.height
                    return
                }
                if let signal, signal.isStopped { throw .insufficientData }
            }
            // (From the start, if that came to nothing.)
            var sink = unsafe RowSink(info, layout, rows, conversion, table, format, to: target, stride: stride, orientation: orientation)
            defer {
                sink.finish()
                decodedRowCount = sink.completeRowCount
            }
            var source = Source(file, firstChunk: info.imageDataStart, total: total, groupByteCount: groupByteCount, verifiesChecksums: verifiesChecksums)
            source.inflated = Self.storage(&inflated, source.capacity &+ groupByteCount &+ 2 &* RowGroups.slack)
            try source.begin(&staged)
            inflater.reset()
            while !sink.isComplete {
                if let signal, signal.isStopped { throw .insufficientData }
                let (wanted, step) = (sink.wantedRowCount, sink.step)
                try source.fill(wanted &* step, &inflater)
                let count = min(wanted, source.available / step)
                if count > 0 {
                    // Unsafe: an address in the storage. Safe: `count` rows are inflated, and after what's inflated there's room for a group and the slack.
                    try unsafe sink.take(source.storage.pointer(source.start), count)
                    source.start &+= count &* step
                }
                guard count == wanted else { throw source.failure ?? .insufficientData }
            }
            try source.finish(&inflater, &info.warnings)
        }
        return info
    }

    // MARK: Colors

    /// Has ``colors`` convert from the image's space to another.
    ///
    /// Unsafe: what's returned is valid as long as ``colors`` and ``profile`` are what they are now.
    ///
    /// - Returns: The loops that do, and whether they take words; `nil` if there's nothing to convert.
    @unsafe
    private mutating func prepareColors(
        _ info: inout PNGInfo, _ file: RawSpan, _ format: PixelFormat, _ space: ColorSpace
    ) throws(BytesError) -> (kernels: ColorKernels.Place, needsWords: Bool)? {
        let output: ColorConversion.Output = switch format {
        case .native: throw .unsupported
        case .rgba8, .bgra8, .premultipliedRGBA8, .premultipliedBGRA8, .rgb8, .gray8: .bytes
        case .rgba16: .words
        case .rgba16Float: .halves
        }
        var read: ColorModel?
        if info.profile != nil, info.codingIndependentCodePoints.flatMap({ ColorModel(codePoints: $0) }) == nil { read = try? readProfile(info, file) }
        var (model, _, hasDamagedChunk) = info.colorModel(of: file) { () throws(BytesError) in
            guard let read else { throw .invalidValue }
            return read
        }
        if hasDamagedChunk { info.warnings.insert(.damagedAncillaryChunk) }
        // A space of grays takes an image of grays, whatever says what they are.
        if space.isGray, info.colorType == .gray || info.colorType == .grayAlpha { model.isGray = true }
        let key = ColorConversion.Key(
            source: model, profile: model.hasTable ? profileNumber : 0, target: space, isDeep: info.bitDepth == 16, output: output,
            isBlueFirst: format == .bgra8 || format == .premultipliedBGRA8
        )
        if colors?.key != key {
            let last = colors?.takeStorage()
            colors = nil
            colors = if let profile { try ColorConversion(key, profile.bytes(0..<profile.byteCount), reusing: last) } else { try ColorConversion(key, RawSpan(), reusing: last) }
        }
        guard let colors, !colors.isSame else { return nil }
        return (unsafe colors.kernels(profile.map { UnsafeRawPointer(unsafe $0.pointer(0)) }), colors.needsWords)
    }

    /// The file's profile, into ``profile``: from the last image's if it's the same.
    private mutating func readProfile(_ info: PNGInfo, _ file: RawSpan) throws(BytesError) -> ColorModel {
        guard let place = PNGInfo.compressedProfile(info.profile, of: file) else { throw .invalidValue }
        let compressed = file.extracting(place)
        if let profileModel, compressed.byteCount == compressedProfile.count, Self.areEqual(compressed, compressedProfile.span.bytes) { return profileModel }
        profileModel = nil
        profileNumber &+= 1
        if verifiesChecksums { rawInflater = rawInflater.take() ?? DeflateDecoder(format: .raw) }
        let (storage, byteCount) = try verifiesChecksums
            ? PNGInfo.inflateProfile(compressed, &rawInflater!, into: &profile) : PNGInfo.inflateProfile(compressed, &inflater, into: &profile)
        let model = try ColorModel(profile: storage.bytes(0..<byteCount))
        // (Kept memory: only a larger one than all before allocates.)
        compressedProfile.removeAll(keepingCapacity: true)
        compressed.withUnsafeBytes { unsafe compressedProfile.append(contentsOf: $0) }
        profileModel = model
        return model
    }

    private static func areEqual(_ first: RawSpan, _ second: RawSpan) -> Bool {
        first.withUnsafeBytes { one in second.withUnsafeBytes { two in unsafe one.elementsEqual(two) } }
    }

    // MARK: Memory

    /// Where things are in ``rows``: tables of 256 pixels, the rows that the conversion needs, the group's after the one above it, and the band that's turned.
    struct Layout {
        /// Rows of the image that become columns together: as many pixels of an output row are written at once.
        static var bandRowCount: Int { 32 }

        let indexes: Int
        let pixels: Int
        let line: Int
        let stride: Int
        let firstRow: Int
        let byteCount: Int
        let groupCount: Int
        let band: Int
        let bandStride: Int

        init(_ info: PNGInfo, _ rowByteCount: Int, groupCount: Int, _ format: PixelFormat, hasColors: Bool, _ orientation: Orientation) {
            self.groupCount = groupCount
            let width = info.width
            func rounded(_ count: Int) -> Int { (count &+ 63) & ~63 }
            indexes = PixelConversion.tableByteCount(format, hasColors: hasColors) &+ 64
            pixels = indexes &+ (PixelConversion.needsIndexes(info, format) ? rounded(width &+ 128) : 0)
            line = pixels &+ rounded(width &* PixelConversion.pixelByteCount(format, hasColors: hasColors) &+ 128)
            firstRow = line &+ (info.isInterlaced || orientation != .up ? rounded(info.rowByteCount(as: format) &+ 128) : 0) &+ RowGroups.lead
            // Rows a multiple of 4 KB apart would all be in the same few places of the cache.
            var stride = rounded(rowByteCount &+ RowGroups.lead &+ RowGroups.slack)
            if (stride &+ 256) & 4095 < 512 { stride &+= 512 }
            self.stride = stride
            band = firstRow &+ stride &* (groupCount &+ 1)
            bandStride = orientation.isQuarterTurn && !info.isInterlaced ? rounded(info.rowByteCount(as: format) &+ 128) &+ 64 : 0
            // (A low image's rows can be long: it has no more memory for them than it has rows.)
            byteCount = band &+ bandStride &* min(Self.bandRowCount, info.height)
        }

        /// Row 0 is the one above the group's first.
        func row(_ index: Int) -> Int { firstRow &+ index &* stride }
    }

    /// The storage, with at least `byteCount` bytes.
    static func storage(_ storage: inout RawStorage?, _ byteCount: Int) -> RawStorage {
        if let storage, storage.byteCount >= byteCount { return storage }
        storage = nil
        let new = RawStorage(byteCount: byteCount, alignment: 64)
        storage = new
        return new
    }
}

// MARK: - Interlacing

/// One of Adam7's passes: every `dx`th pixel from `x` of every `dy`th row from `y`. An image that isn't interlaced is one pass.
struct Pass {
    var x = 0, y = 0, dx = 1, dy = 1
    var width = 0, height = 0

    /// An image's passes; those it doesn't have are empty.
    static func all(of info: PNGInfo) -> InlineArray<7, Pass> {
        var passes = InlineArray<7, Pass>(repeating: Pass())
        guard info.isInterlaced else {
            passes[0] = Pass(width: info.width, height: info.height)
            return passes
        }
        let origins: InlineArray<7, SIMD4<UInt8>> = [[0, 0, 8, 8], [4, 0, 8, 8], [0, 4, 4, 8], [2, 0, 4, 4], [0, 2, 2, 4], [1, 0, 2, 2], [0, 1, 1, 2]]
        for index in 0..<7 {
            let (x, y) = (Int(origins[index][0]), Int(origins[index][1]))
            let (dx, dy) = (Int(origins[index][2]), Int(origins[index][3]))
            passes[index] = Pass(x: x, y: y, dx: dx, dy: dy, width: (info.width &- x &+ dx &- 1) / dx, height: (info.height &- y &+ dy &- 1) / dy)
        }
        return passes
    }

    /// Puts a row of the pass where its pixels belong.
    ///
    /// Unsafe: addresses without bounds. `line` has the pass's row, `target` the image's.
    func scatter(_ line: UnsafeRawPointer, to target: UnsafeMutableRawPointer, bitsPerPixel: Int) {
        // Unsafe and safe as said above, all of it.
        switch bitsPerPixel {
        case 8: unsafe scatter(line, to: target, UInt8.self)
        case 16: unsafe scatter(line, to: target, UInt16.self)
        case 32: unsafe scatter(line, to: target, UInt32.self)
        case 64: unsafe scatter(line, to: target, UInt64.self)
        case 24: unsafe scatter(line, to: target, UInt16.self, UInt8.self)
        case 48: unsafe scatter(line, to: target, UInt32.self, UInt16.self)
        default:
            // Less than a byte: the first pixel is in the highest bits.
            let mask = UInt8(truncatingIfNeeded: 1 &<< bitsPerPixel &- 1)
            for pixel in 0..<width {
                let from = pixel &* bitsPerPixel
                let to = (x &+ pixel &* dx) &* bitsPerPixel
                let value = unsafe line.load(fromByteOffset: from &>> 3, as: UInt8.self) &>> UInt8(truncatingIfNeeded: 8 &- bitsPerPixel &- from & 7) & mask
                let shift = UInt8(truncatingIfNeeded: 8 &- bitsPerPixel &- to & 7)
                let old = unsafe target.load(fromByteOffset: to &>> 3, as: UInt8.self)
                unsafe target.storeBytes(of: old & ~(mask &<< shift) | value &<< shift, toByteOffset: to &>> 3, as: UInt8.self)
            }
        }
    }

    @inline(__always)
    private func scatter<T: BitwiseCopyable>(_ line: UnsafeRawPointer, to target: UnsafeMutableRawPointer, _: T.Type) {
        let size = MemoryLayout<T>.size
        for pixel in 0..<width {
            // Unsafe and safe as above.
            unsafe target.storeBytes(of: line.loadUnaligned(fromByteOffset: pixel &* size, as: T.self), toByteOffset: (x &+ pixel &* dx) &* size, as: T.self)
        }
    }

    /// Pixels of an odd size, in two parts: nothing after them may be written.
    @inline(__always)
    private func scatter<First: BitwiseCopyable, Second: BitwiseCopyable>(
        _ line: UnsafeRawPointer, to target: UnsafeMutableRawPointer, _: First.Type, _: Second.Type
    ) {
        let (first, size) = (MemoryLayout<First>.size, MemoryLayout<First>.size &+ MemoryLayout<Second>.size)
        for pixel in 0..<width {
            let from = pixel &* size
            let to = (x &+ pixel &* dx) &* size
            // Unsafe and safe as above.
            unsafe target.storeBytes(of: line.loadUnaligned(fromByteOffset: from, as: First.self), toByteOffset: to, as: First.self)
            unsafe target.storeBytes(of: line.loadUnaligned(fromByteOffset: from &+ first, as: Second.self), toByteOffset: to &+ first, as: Second.self)
        }
    }
}
