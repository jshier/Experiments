//
//  PNGEncoder.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

public import Bytes
import BytesCompression

/// Encodes images as PNG files, one after the other.
///
/// ```swift
/// var encoder = PNGEncoder(.level(6))
/// var file = ByteBuffer(capacity: 1 << 20)
/// try encoder.encode(pixels, width: 640, height: 480, as: .rgba8, in: .displayP3, appendingTo: &file)
/// ```
///
/// Any ``PixelLayout`` goes in; out comes an image of the same type and depth, not interlaced, with the chunk that says which ``ColorSpace`` its colors are of. An encoder keeps its memory for the
/// next image: only one that needs more than all before it allocates. ``releaseMemory()`` gives it back.
///
/// ## Speed and size
///
/// - ``Compression/fastest``: one filter for all rows, and a Huffman code with runs: one to four gigabytes of pixels a second on one core of an M1 Max.
/// - ``Compression/fast``: the same, with the best of five filters for each row.
/// - ``Compression/level(_:)``: the best filters, and DEFLATE's levels 1 to 9.
///
/// ``Reductions`` leave out what an image doesn't use, such as alpha that's opaque everywhere: smaller files, sometimes by much, for a pass over the pixels first.
///
/// ## Several threads
///
/// An image is encoded in bands of rows, each a chunk of its own (``bandByteCount``). With more than one lane several threads read, filter, and compress a band each, nobody waits for all others, and
/// the file is the same, byte for byte, as with one. A band's 32 KB before are filtered once more for its matches.
public struct PNGEncoder: ~Copyable {
    /// How much work goes into a smaller file.
    public enum Compression: Hashable, Sendable {
        /// Paeth's filter for all rows, runs, and a Huffman code from a sample of the image.
        case fastest
        /// As ``fastest``, with the filter for each row that leaves the least.
        case fast
        /// DEFLATE's levels, 1 through 9, with the filter for each row that leaves the least. Lower and higher ones run as the nearest.
        case level(Int)
    }

    /// What a file may leave out if the image doesn't use it. Its pixels stay the same.
    public struct Reductions: OptionSet, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        /// No alpha for images that are opaque everywhere.
        public static let opaqueAlpha = Self(rawValue: 1)
        /// Grays for images whose colors are all grays. Not with a color space that needs an ICC profile, as one for colors can't be with an image of grays.
        public static let gray = Self(rawValue: 2)
        /// 8 bits for samples of 16 that are the same in 8, and from ``Compression/level(_:)`` 1 on 1, 2, or 4 for grays of 8 that are the same in those.
        public static let depth = Self(rawValue: 4)
        /// A palette for images of 8 bits with at most 256 colors. Those given as grays get none.
        public static let palette = Self(rawValue: 8)
        public static let all: Self = [.opaqueAlpha, .gray, .depth, .palette]
    }

    public let compression: Compression
    public let reductions: Reductions
    /// How many threads encode an image together, at most.
    public let lanes: Int
    /// About how many bytes of filtered rows make a band. The file depends on it, and not on ``lanes``.
    public let bandByteCount: Int

    let work: BandWork
    /// For tests: runs the lanes, on threads that are sure to be there, instead of Dispatch, which may have none to spare.
    package var runsLanes: ((_ count: Int, _ lane: @Sendable (Int) -> Void) -> Void)? {
        get { work.runsLanes }
        set { work.runsLanes = newValue }
    }

    /// The start of the file, up to its data.
    private var head: [UInt8] = []
    private var colors: RawStorage?
    /// The last color space, and what says so in a file: some spaces need a profile, which allocates.
    private var lastSpace: (space: ColorSpace, isGray: Bool, chunk: PNGColorChunk)?
    /// The last profile, and its chunk.
    private var lastProfile: [UInt8] = []
    private var lastProfileChunk: [UInt8] = []

    /// Creates an encoder. It allocates its buffers when it encodes the first image: about twice a band's size for each lane, and as much for each band that waits for its turn.
    ///
    /// - Parameters:
    ///   - compression: How much work goes into a smaller file.
    ///   - reductions: What may be left out. None unless said otherwise.
    ///   - lanes: How many threads may encode an image together, the calling one among them: as many as the machine has performance cores, at most.
    ///   - bandByteCount: From 64 KB to 64 MB: smaller bands let more threads work on a small image, and larger ones compress a little better.
    public init(_ compression: Compression = .level(6), reductions: Reductions = [], lanes: Int = 1, bandByteCount: Int = 256 << 10) {
        precondition(lanes > 0 && bandByteCount >= 64 << 10 && bandByteCount <= 64 << 20, "Nobody to do it, or a band of a size that can't be")
        self.compression = if case let .level(level) = compression { .level(min(max(level, 1), 9)) } else { compression }
        self.reductions = reductions
        self.lanes = lanes
        self.bandByteCount = bandByteCount
        work = BandWork(lanes: lanes)
    }

    /// Frees the buffers. The next image allocates them again.
    public mutating func releaseMemory() {
        work.releaseMemory()
        (head, colors, lastSpace, lastProfile, lastProfileChunk) = ([], nil, nil, [], [])
    }

    /// The most bytes a file can have, whatever the pixels are: with that much room nothing is ever too small. It doesn't count an ICC profile.
    ///
    /// - Returns: `nil` for sizes that no file, or no memory, can have.
    public func maximumByteCount(width: Int, height: Int, as layout: PixelLayout) -> Int? {
        guard width > 0, height > 0, width <= Int(Int32.max), height <= Int(Int32.max), width &* layout.bytesPerPixel < Self.mostRowByteCount else { return nil }
        let step = width &* layout.bytesPerPixel &+ 1
        let (byteCount, overflow) = step.multipliedReportingOverflow(by: height)
        guard !overflow, byteCount < 1 << 56 else { return nil }
        let bands = (height &- 1) / Self.rowsPerBand(bandByteCount, step) &+ 1
        // The signature and the chunks before and after the data: at most a palette of 256 colors with alpha.
        return byteCount &+ byteCount / 800 &+ bands &* (64 &+ BandWork.frameByteCount) &+ 1200
    }

    /// Rows of as many bytes are refused.
    private static var mostRowByteCount: Int { 1 << 30 }

    static func rowsPerBand(_ bandByteCount: Int, _ step: Int) -> Int { max(1, bandByteCount / step) }

    // MARK: Encoding

    /// Encodes an image into memory that's there.
    ///
    /// - Parameters:
    ///   - pixels: The rows from the first on. What's between them and after the last isn't read.
    ///   - width: Pixels in a row, 1 to 2^31 - 1.
    ///   - height: Rows, 1 to 2^31 - 1.
    ///   - layout: How the pixels are in memory.
    ///   - space: What the colors mean: the file says so with `sRGB`, `cICP`, or `iCCP`. `nil`, and it says nothing.
    ///   - rowByteCount: From a row to the next, if they're padded.
    ///   - output: Where to append the file: ``maximumByteCount(width:height:as:)`` of room is always enough.
    /// - Throws: ``BytesError/insufficientCapacity`` if the file doesn't fit (`output` has a part of it then); ``BytesError/insufficientData`` if `pixels` ends before the last row does;
    ///   ``BytesError/invalidValue`` for a size out of range, or rows that are longer than from one to the next; ``BytesError/limitExceeded`` for rows of more than 1 GB; ``BytesError/unsupported`` for a
    ///   space that can't be written, or not with such an image: of grays with colors, or an ICC profile for colors with grays. Nothing is written after an error but the first.
    public mutating func encode(
        _ pixels: RawSpan, width: Int, height: Int, as layout: PixelLayout = .rgba8, in space: ColorSpace? = nil, rowByteCount: Int? = nil,
        into output: inout OutputRawSpan
    ) throws(BytesError) {
        try encode(pixels, width: width, height: height, as: layout, in: space, rowByteCount: rowByteCount, stopping: nil) { piece throws(BytesError) in
            guard piece.byteCount <= output.freeCapacity else { throw .insufficientCapacity }
            output.append(copying: piece)
        }
    }

    /// Encodes an image at the end of a buffer, which grows as it has to.
    ///
    /// Parameters and errors as ``encode(_:width:height:as:in:rowByteCount:into:)``, but there's always room.
    ///
    /// - Throws: ``BytesError/insufficientData``, ``BytesError/invalidValue``, ``BytesError/limitExceeded``, ``BytesError/unsupported``.
    public mutating func encode(
        _ pixels: RawSpan, width: Int, height: Int, as layout: PixelLayout = .rgba8, in space: ColorSpace? = nil, rowByteCount: Int? = nil,
        appendingTo buffer: inout ByteBuffer
    ) throws(BytesError) {
        try encode(pixels, width: width, height: height, as: layout, in: space, rowByteCount: rowByteCount, appendingTo: &buffer, stopping: nil)
    }

    package mutating func encode(
        _ pixels: RawSpan, width: Int, height: Int, as layout: PixelLayout, in space: ColorSpace?, rowByteCount: Int?, appendingTo buffer: inout ByteBuffer,
        stopping signal: StopSignal?
    ) throws(BytesError) {
        try encode(pixels, width: width, height: height, as: layout, in: space, rowByteCount: rowByteCount, stopping: signal) { piece throws(BytesError) in
            if piece.byteCount > buffer.availableCapacity {
                buffer.reserveCapacity(max(buffer.capacity &* 2, buffer.unread.byteCount &+ piece.byteCount))
            }
            buffer.append(copying: piece)
        }
    }

    /// Encodes an image in pieces, for files and sockets: about as many as bands, none longer than ``bandByteCount`` or a row by much, in order.
    ///
    /// Parameters and errors as ``encode(_:width:height:as:in:rowByteCount:into:)``.
    ///
    /// - Parameter write: Gets each piece, which is gone after the call. With several lanes any of their threads calls it, one at a time. What it throws ends the encoding.
    /// - Throws: ``BytesError/insufficientData``, ``BytesError/invalidValue``, ``BytesError/limitExceeded``, ``BytesError/unsupported``, and what `write` throws.
    public mutating func encode(
        _ pixels: RawSpan, width: Int, height: Int, as layout: PixelLayout = .rgba8, in space: ColorSpace? = nil, rowByteCount: Int? = nil,
        _ write: (RawSpan) throws(BytesError) -> Void
    ) throws(BytesError) {
        try encode(pixels, width: width, height: height, as: layout, in: space, rowByteCount: rowByteCount, stopping: nil, write)
    }

    /// Encodes until a signal says to stop: then it throws ``BytesError/insufficientData``.
    private mutating func encode(
        _ pixels: RawSpan, width: Int, height: Int, as layout: PixelLayout, in space: ColorSpace?, rowByteCount: Int?, stopping signal: StopSignal?,
        _ write: (RawSpan) throws(BytesError) -> Void
    ) throws(BytesError) {
        guard width > 0, height > 0, width <= Int(Int32.max), height <= Int(Int32.max) else { throw .invalidValue }
        let used = width &* layout.bytesPerPixel
        let stride = rowByteCount ?? used
        guard stride >= used else { throw .invalidValue }
        guard used < Self.mostRowByteCount else { throw .limitExceeded }
        let (before, overflow) = stride.multipliedReportingOverflow(by: height &- 1)
        guard !overflow, pixels.byteCount >= used, pixels.byteCount &- used >= before else { throw .insufficientData }

        let isGray = layout.channels.count < 3
        var colorChunk: PNGColorChunk?
        if let space {
            if lastSpace == nil || lastSpace?.space != space || lastSpace?.isGray != isGray { lastSpace = try (space, isGray, PNGColorChunk(space, isGray: isGray)) }
            colorChunk = lastSpace?.chunk
        }
        var wanted = reductions
        if case .iCCP = colorChunk { wanted.remove(.gray) }

        // Unsafe: the rows' address, and the palette's. Safe: `pixels` has all rows (checked above), and is borrowed for all of this call; the storage is kept as long.
        try pixels.withUnsafeBytes { bytes throws(BytesError) in
            let source = unsafe bytes.baseAddress.unsafelyUnwrapped
            var layout = layout
            var reduction = Reduction(layout)
            var palette: UnsafeMutableRawPointer?
            if !wanted.isEmpty {
                try unsafe reduction.find(wanted, source, width: width, height: height, stride: stride, layout: layout, stopping: signal)
                if reduction.isOpaque { layout.isPremultiplied = false }
                if !wanted.isDisjoint(with: [.palette, .depth]) {
                    unsafe palette = PNGDecoder.storage(&colors, Reduction.storageByteCount).pointer(0)
                    try unsafe reduction.findColors(
                        wanted, source, width: width, height: height, stride: stride, layout: layout, compression: compression, storage: palette.unsafelyUnwrapped, stopping: signal
                    )
                }
            }
            unsafe makeHead(width: width, height: height, reduction, palette, colorChunk)
            try write(head.span.bytes)
            let job = unsafe BandWork.Job(
                source: source, stride: stride, height: height, reader: RowReader(layout, width: width, to: reduction.type, depth: reduction.depth),
                colors: palette, compression: compression, isLookup: reduction.type == .palette || reduction.depth < 8, bandByteCount: bandByteCount, signal: signal
            )
            try unsafe work.run(job, write)
            // `IEND`: nothing in it, and always the same.
            let end: InlineArray<12, UInt8> = [0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
            try write(end.span.bytes)
        }
    }

    // MARK: Chunks before the data

    /// Makes ``head``: the signature, `IHDR`, the color space, and the palette.
    @unsafe
    private mutating func makeHead(width: Int, height: Int, _ reduction: Reduction, _ palette: UnsafeMutableRawPointer?, _ colorChunk: PNGColorChunk?) {
        head.removeAll(keepingCapacity: true)
        func append(_ word: Int, to bytes: inout [UInt8]) {
            for shift in [24, 16, 8, 0] as InlineArray<4, Int> { bytes.append(UInt8(truncatingIfNeeded: word &>> shift)) }
        }
        func appendChunk(_ type: Int, byteCount: Int, to bytes: inout [UInt8], _ contents: (inout [UInt8]) -> Void) {
            append(byteCount, to: &bytes)
            let start = bytes.count
            append(type, to: &bytes)
            contents(&bytes)
            append(Int(CRC32.checksum(bytes.span.bytes.extracting(start...))), to: &bytes)
        }
        append(0x8950_4E47, to: &head)
        append(0x0D0A_1A0A, to: &head)
        appendChunk(0x4948_4452, byteCount: 13, to: &head) { bytes in // IHDR
            append(width, to: &bytes)
            append(height, to: &bytes)
            bytes.append(UInt8(reduction.depth))
            bytes.append(reduction.type.rawValue)
            for _ in 0..<3 { bytes.append(0) }
        }
        switch colorChunk {
        case nil: break
        case .sRGB: appendChunk(0x7352_4742, byteCount: 1, to: &head) { $0.append(0) } // sRGB, perceptual
        case let .cICP(points): appendChunk(0x6349_4350, byteCount: 4, to: &head) { bytes in for index in 0..<4 { bytes.append(points[index]) } }
        case let .iCCP(profile):
            if lastProfileChunk.isEmpty || lastProfile != profile {
                let compressed = Self.compressed(profile)
                lastProfile = profile
                lastProfileChunk.removeAll(keepingCapacity: true)
                appendChunk(0x6943_4350, byteCount: 5 &+ compressed.count, to: &lastProfileChunk) { bytes in // iCCP: a name, its end, and the method
                    for byte in [0x49, 0x43, 0x43, 0, 0] as InlineArray<5, UInt8> { bytes.append(byte) }
                    bytes.append(contentsOf: compressed)
                }
            }
            head.append(contentsOf: lastProfileChunk)
        }
        guard reduction.type == .palette, let palette = unsafe palette else { return }
        // Unsafe: the palette by its address. Safe: `findColors` put `colorCount` colors of 4 bytes there.
        let colors = unsafe UnsafeRawBufferPointer(start: palette + Reduction.plainOffset, count: reduction.colorCount &* 4)
        appendChunk(0x504C_5445, byteCount: reduction.colorCount &* 3, to: &head) { bytes in // PLTE
            for color in 0..<reduction.colorCount { for channel in 0..<3 { unsafe bytes.append(colors[color &* 4 &+ channel]) } }
        }
        var transparentCount = 0
        while transparentCount < reduction.colorCount, unsafe colors[transparentCount &* 4 &+ 3] != 255 { transparentCount &+= 1 }
        guard transparentCount > 0 else { return }
        appendChunk(0x7452_4E53, byteCount: transparentCount, to: &head) { bytes in // tRNS
            for color in 0..<transparentCount { unsafe bytes.append(colors[color &* 4 &+ 3]) }
        }
    }

    private static func compressed(_ profile: [UInt8]) -> [UInt8] {
        var encoder = DeflateEncoder(format: .zlib, level: 9)
        let most = DeflateEncoder.maximumCompressedSize(forByteCount: profile.count, format: .zlib)
        return [UInt8](capacity: most) { (output: inout OutputSpan<UInt8>) in
            var bytes = [UInt8](repeating: 0, count: most)
            let count = bytes.withUnsafeMutableBytes { buffer in
                // Unsafe: an output span over the array. Safe: it's all of it, and gone when this returns.
                var raw = unsafe OutputRawSpan(buffer: buffer, initializedCount: 0)
                // (There's room for the most it can be.)
                try! encoder.compressAll(profile.span.bytes, into: &raw)
                return unsafe raw.finalize(for: buffer)
            }
            for byte in bytes.prefix(count) { output.append(byte) }
        }
    }
}
