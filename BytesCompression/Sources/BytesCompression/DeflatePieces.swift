//
//  DeflatePieces.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

public import Bytes

/// Compresses parts of one DEFLATE stream apart from each other, each knowing the 32 KB before it: for who makes a stream's data on several threads, and has
/// each compress what it made.
///
/// ```swift
/// var encoder = DeflatePieceEncoder(level: 6)
/// // `buffer` has up to 32 KB of what comes before the piece, then the piece.
/// try encoder.compress(buffer, from: historyCount, isLast: false, into: &output)
/// ```
///
/// Pieces one after the other are the stream (raw DEFLATE, without a container's header and checksum). All but the last end at a byte, with an empty stored block. What a
/// piece becomes depends on it and its history alone, so it doesn't matter who makes which. ``ParallelDeflateEncoder`` does the same for data that's there already.
@safe
public struct DeflatePieceEncoder: ~Copyable {
    /// The level, 0 through 9, as ``DeflateEncoder``'s.
    public let level: Int
    private var compressor: DeflateCompressor
    private var isUsed = false

    /// Creates an encoder with its tables and buffers: about 1.5 MB, most of it untouched until it's needed. It allocates nothing after that.
    ///
    /// - Parameter level: 0 (stored) through 9, and higher ones run as 9. Negative levels trap.
    public init(level: Int) {
        precondition(level >= 0, "DEFLATE levels are 0 through 9")
        self.level = min(level, 9)
        compressor = DeflateCompressor(level: self.level)
        // (Pieces are an image's rows: BytesImage's.)
        compressor.isPixels = true
    }

    /// The most bytes a piece can become.
    public static func maximumCompressedSize(forByteCount byteCount: Int) -> Int { DeflateEncoder.maximumCompressedSize(forByteCount: byteCount, format: .raw) }

    /// Compresses a piece.
    ///
    /// - Parameters:
    ///   - buffer: What comes before the piece, of which matches use the last 32 KB, and the piece.
    ///   - start: Where the piece begins.
    ///   - isLast: Whether the stream ends with it.
    ///   - output: Where to append it: room for ``maximumCompressedSize(forByteCount:)`` is always enough.
    /// - Throws: ``BytesError/insufficientCapacity`` if it doesn't fit. `output` has a part of it then.
    public mutating func compress(_ buffer: RawSpan, from start: Int, isLast: Bool, into output: inout OutputRawSpan) throws(BytesError) {
        precondition(start >= 0 && start <= buffer.byteCount, "A piece outside its buffer")
        // (A new one has nothing to forget.)
        if isUsed { compressor.reset() }
        isUsed = true
        let end = buffer.byteCount
        if start > 0 { compressor.prime(buffer, from: max(0, start &- Deflate.windowSize), to: start) }
        var position = start
        if start == end, isLast { compressor.writeEmptyFinalBlock() }
        while position < end {
            position = compressor.compressBlock(buffer, from: position, limit: end, dataEnd: end, isFinal: isLast)
            if position < end { try deliver(into: &output) }
        }
        if isLast { compressor.alignOutput() } else { compressor.writeSyncMarker() }
        try deliver(into: &output)
    }

    private mutating func deliver(into output: inout OutputRawSpan) throws(BytesError) {
        let count = compressor.stagedBytes.byteCount
        guard count <= output.freeCapacity else { throw .insufficientCapacity }
        output.append(copying: compressor.stagedBytes)
        compressor.consumeStaged(count)
    }
}

/// The codes of a DEFLATE block (RFC 1951, 3.2.7), for encoders that find matches in a way of their own: lengths of codes from how often symbols occur, codewords from lengths, and
/// the block's header.
public struct DeflateBlockCode: Sendable {
    /// Literals, the end of the block (256), and match lengths (257 to 285).
    public static var literalLengthCount: Int { 286 }
    public static var distanceCount: Int { 30 }

    /// The codewords, the first bit lowest, as ``BitWriter`` takes them.
    public private(set) var literalCodewords = InlineArray<286, UInt32>(repeating: 0)
    public private(set) var distanceCodewords = InlineArray<30, UInt32>(repeating: 0)
    /// The lengths of the literals' and match lengths' codes.
    public private(set) var literalLengths = InlineArray<286, UInt8>(repeating: 0)
    private let header: DynamicHeader

    /// The most bytes a header takes, with the block's first 3 bits.
    public static var maximumHeaderByteCount: Int { 320 }

    /// The best lengths of codes for symbols, none longer than `maximumLength`: 0 for symbols that don't occur, and two codes at least.
    ///
    /// - Parameters:
    ///   - frequencies: How often each symbol occurs, below 2^22: 704 symbols at most.
    ///   - maximumLength: 1 through 15, enough for all symbols that occur.
    ///   - lengths: Receives the lengths: as many as symbols.
    public static func codeLengths(_ frequencies: Span<UInt32>, maximumLength: Int, into lengths: inout MutableSpan<UInt8>) {
        var codewords = InlineArray<704, UInt32>(repeating: 0)
        var span = codewords.mutableSpan
        HuffmanCodeBuilder.build(frequencies: frequencies, maximumLength: maximumLength, lengths: &lengths, codewords: &span)
    }

    /// Makes the codewords and the header.
    ///
    /// - Parameters:
    ///   - literalLengths: The lengths of the codes of ``literalLengthCount`` symbols, 15 at most: a complete code, with the end of the block.
    ///   - distanceLengths: Those of ``distanceCount`` symbols: a complete code.
    public init(literalLengths: Span<UInt8>, distanceLengths: Span<UInt8>) {
        precondition(literalLengths.count == Self.literalLengthCount && distanceLengths.count == Self.distanceCount, "Lengths of another alphabet")
        header = DynamicHeader(literalLengths: literalLengths, distanceLengths: distanceLengths)
        for symbol in 0..<Self.literalLengthCount { self.literalLengths[symbol] = literalLengths[symbol] }
        var literals = literalCodewords.mutableSpan
        HuffmanCodeBuilder.canonicalCodewords(literalLengths, &literals)
        var distances = distanceCodewords.mutableSpan
        HuffmanCodeBuilder.canonicalCodewords(distanceLengths, &distances)
    }

    /// Writes the block's start: whether it's the last, its type, and the codes.
    ///
    /// - Precondition: `writer` has room for ``maximumHeaderByteCount`` and `BitWriter.slack` bytes, and fewer than 8 bits pending.
    public func writeHeader(isFinal: Bool, to writer: inout BitWriter) {
        writer.add(isFinal ? 0b101 : 0b100, bitCount: 3)
        writer.flush()
        header.write(to: &writer)
    }
}
