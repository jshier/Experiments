public import Bytes

/// An lzip (`.lz`) decoder that streams: `lzip`'s and `plzip`'s files, one member or several, in bounded memory.
///
/// ```swift
/// var decoder = LzipDecoder()
/// let progress = try decoder.decompress(compressed, into: &output)   // as much as fits; call again for more
/// decoder.reset()                                                     // the next file
/// ```
///
/// A member is a 6-byte header (`LZIP`, the version, the coded dictionary size), raw LZMA with lc 3, lp 0, pb 2 that
/// ends with its end marker, and a trailer (little-endian: the CRC-32 of the member's data, the data's size, and in
/// version 1 the member's size, header and trailer included: 20 bytes; version 0's, lzip 0.x's, is 12), all checked, as
/// `xz --format=lzip -d` checks them. Members follow one another; after the last, bytes that don't start `LZIP` end
/// the data and aren't consumed (`xz --format=lzip -d` ignores them, as `lzip --loose-trailing` does). Versions past 1
/// are ``BytesError/unsupported``.
///
/// The data decodes with ``LZMADecoder`` (its window, its loops, unchanged); the CRC-32 is computed over the output
/// as it's delivered, with Bytes' `CRC32` (folded with PMULL).
@safe
package struct LzipDecoder: ~Copyable {
    /// The default ``maximumDictionarySize``: as `LZMADecoder`'s (no lzip dictionary, at most 512 MiB, is refused).
    package static var defaultMaximumDictionarySize: Int { LZMADecoder.defaultMaximumDictionarySize }

    /// The header's bytes: `LZIP`, the version, the coded dictionary size.
    package static var headerSize: Int { 6 }
    /// A version 1 trailer's bytes: CRC-32, data size, member size (version 0's has no member size: 12).
    static var trailerSize: Int { 20 }
    /// `LZIP`, as a little-endian load reads it.
    static var magic: UInt32 { 0x5049_5A4C }

    /// The data's decoder (its window is shared with the other LZMA formats' by `Decompressor`).
    var lzma: LZMADecoder
    /// ``LZMADecoder/windowRoomLimit``.
    package var windowRoomLimit: Int {
        get { lzma.windowRoomLimit }
        set { lzma.windowRoomLimit = newValue }
    }

    /// The window's size in bytes, as ``XZDecoder/windowCapacity``.
    package var windowCapacity: Int { lzma.window.capacity }

    private var stage = Stage.header
    /// The member's version: 0 or 1 (its trailer's size).
    private var version: UInt8 = 1
    private var crc = CRC32()
    /// The member's decoded bytes so far.
    private var dataSize: UInt64 = 0
    /// For one member on its own (``reset(member:)``): what its trailer says it decodes to. `nil` for files.
    private var statedSize: Int?
    /// The member's bytes consumed so far (header, data, trailer).
    private var memberSize: UInt64 = 0
    private var failure: BytesError?

    private enum Stage {
        /// At a member's header: the first, or after `LZIP` was seen following a member.
        case header
        case data
        case trailer
        /// After a trailer: another member, or the end.
        case between
    }

    /// Creates a decoder; the first ``decompress(_:into:)`` starts a file.
    ///
    /// - Parameters:
    ///   - maximumDictionarySize: The most dictionary the window may keep (`LZMADecoder.maximumDictionarySize`).
    ///   - minimumWindowSize: As `LZMADecoder`'s.
    package init(maximumDictionarySize: Int = LzipDecoder.defaultMaximumDictionarySize, minimumWindowSize: Int = 0) {
        lzma = LZMADecoder(maximumDictionarySize: maximumDictionarySize, minimumWindowSize: minimumWindowSize)
    }

    /// Prepares to decode a new file, discarding output not yet delivered. Keeps the allocations.
    package mutating func reset() {
        stage = .header
        crc = CRC32()
        dataSize = 0
        memberSize = 0
        failure = nil
        statedSize = nil
        lzma.window.restart()
    }

    /// Prepares to decode one member of a file on its own, as ``LzipMemberIndex/locate(fileSize:maximumMembers:read:)`` located it, discarding output not yet delivered.
    ///
    /// Its window is no larger than what its trailer says it decodes to, and a member that decodes to more fails (``BytesError/mismatch``) once it has: the trailer's own check,
    /// at the member's end, would come after a window as large as the header's dictionary.
    package mutating func reset(member: LzipMemberLocation) {
        reset()
        statedSize = member.dataSize
    }

    /// Whether a member has ended with all its output delivered, and no other has started: the file may end here.
    package var isFinished: Bool { stage == .between }

    /// The most unconsumed input a call may need before it can make progress: 20 bytes, a trailer (and the most an LZMA
    /// symbol reads).
    package static var maximumUnitByteCount: Int { 20 }

    /// The dictionary size a header's byte codes: bits 4–0 the base-2 logarithm (12 to 29), less bits 7–5 sixteenths
    /// of it; `nil` outside lzip's 4 KiB to 512 MiB.
    static func dictionarySize(_ byte: UInt8) -> Int? {
        let exponent = Int(byte & 0x1F)
        guard (12...29).contains(exponent) else { return nil }
        let base = 1 &<< exponent
        let size = base &- (base &>> 4) &* Int(byte &>> 5)
        return size >= 1 << 12 ? size : nil
    }

    /// Decodes as much of `input` as it can, appending to `output`, continuing the current file.
    ///
    /// Input and output can be split anywhere: the decoder stops at a header, trailer, or LZMA symbol whose input isn't
    /// all there (at most ``maximumUnitByteCount`` bytes), so pass the rest again, followed by more.
    ///
    /// - Returns: What was consumed and produced, and why it returned: ``TransformStatus/finished`` after a member when
    ///   `input` doesn't continue with another (at least 4 bytes follow that aren't `LZIP`, or none or fewer than 4
    ///   do: call again with more to go on into a member that follows), with all output delivered;
    ///   ``TransformStatus/needsInput`` inside a member; ``TransformStatus/needsOutput`` when `output` is full.
    /// - Throws: ``BytesError/invalidValue`` for a missing magic, a dictionary size outside 4 KiB–512 MiB, or corrupt
    ///   data; ``BytesError/unsupported`` for a version past 1; ``BytesError/checksumMismatch`` for a CRC-32 that
    ///   doesn't match; ``BytesError/mismatch`` for a trailer's data or member size that doesn't; ``BytesError/limitExceeded``
    ///   for a dictionary over the limit once it's needed. After an error, every call throws it until the next reset.
    package mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        if let failure { throw failure }
        do throws(BytesError) {
            return try step(input, into: &output)
        } catch {
            failure = error
            throw error
        }
    }

    private mutating func step(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        var consumed = 0, produced = 0
        let count = input.byteCount
        while true {
            switch stage {
            case .header:
                guard count &- consumed >= Self.headerSize else {
                    return TransformProgress(consumed: consumed, produced: produced, status: .needsInput)
                }
                var header = LittleEndianBytesReader(input.extracting(consumed..<(consumed &+ Self.headerSize)))
                guard try header.read(UInt32.self) == Self.magic else { throw .invalidValue }
                version = try header.read(UInt8.self)
                guard version <= 1 else { throw .unsupported }
                guard let dictionary = try Self.dictionarySize(header.read(UInt8.self)) else { throw .invalidValue }
                // lc 3, lp 0, pb 2 (lzip's only properties), the dictionary in range: valid.
                let properties = try LZMAProperties(dictionarySize: dictionary)
                try lzma.reset(properties: properties, uncompressedSize: statedSize, endsWithMarker: statedSize != nil)
                consumed &+= Self.headerSize
                memberSize = UInt64(Self.headerSize)
                dataSize = 0
                crc = CRC32()
                stage = .data
            case .data:
                let start = output.byteCount
                let progress = try lzma.decompress(input.extracting(consumed..<count), into: &output)
                let delivered = output.bytes.extracting(start..<output.byteCount)
                crc.update(delivered)
                dataSize &+= UInt64(progress.produced)
                memberSize &+= UInt64(progress.consumed)
                consumed &+= progress.consumed
                produced &+= progress.produced
                guard progress.status == .finished else {
                    return TransformProgress(consumed: consumed, produced: produced, status: progress.status)
                }
                stage = .trailer
            case .trailer:
                let trailerSize = version == 0 ? 12 : Self.trailerSize
                guard count &- consumed >= trailerSize else {
                    return TransformProgress(consumed: consumed, produced: produced, status: .needsInput)
                }
                var trailer = LittleEndianBytesReader(input.extracting(consumed..<(consumed &+ trailerSize)))
                guard try trailer.read(UInt32.self) == crc.value else { throw .checksumMismatch }
                guard try trailer.read(UInt64.self) == dataSize else { throw .mismatch }
                memberSize &+= UInt64(trailerSize)
                if version > 0 {
                    guard try trailer.read(UInt64.self) == memberSize else { throw .mismatch }
                }
                consumed &+= trailerSize
                stage = .between
            case .between:
                // Another member only after `LZIP`: anything else (or too little to tell) ends the data, unconsumed.
                var next = LittleEndianBytesReader(input.extracting(consumed..<count))
                guard count &- consumed >= 4, try next.read(UInt32.self) == Self.magic else {
                    return TransformProgress(consumed: consumed, produced: produced, status: .finished)
                }
                stage = .header
            }
        }
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension LzipDecoder: @unchecked Sendable {}

extension LzipDecoder: ResettableByteTransform {
    package typealias Failure = BytesError

    /// Decodes as ``decompress(_:into:)`` does. At `.finish`, input that ends inside a member throws
    /// ``BytesError/insufficientData``; otherwise a member's end reads as ``TransformStatus/needsInput`` unless at
    /// least four bytes follow it that aren't `LZIP`: another member may follow.
    package mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        var progress = try decompress(input, into: &output)
        if flush == .finish {
            if progress.status == .needsInput { throw .insufficientData } // The input ended inside a member.
        } else if progress.status == .finished,
                  !DecompressionFormat.lzip.endIsFinal(unconsumed: input.byteCount &- progress.consumed, inputEnded: false) {
            progress.status = .needsInput
        }
        return progress
    }
}
