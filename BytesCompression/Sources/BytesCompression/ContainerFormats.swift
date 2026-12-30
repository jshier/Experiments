public import Bytes

// Each container's name for a compression, mapped to the one run-time identity, `DecompressionFormat` (decoding) or
// `CompressionFormat` (encoding). The containers keep their own identifiers (ZIP's method numbers, an Apple Encrypted
// Archive's compression letter, a `decmpfs` type); what each means to a codec is decided here, once. ARCHITECTURE.md
// §1 has the table.

/// The compression an Apple Archive's `pbz` stream or an Apple Encrypted Archive's segments use: one ASCII letter
/// (the `pbz` header's fourth byte, AEA's root header's compression byte), the same letters in both.
///
/// ```swift
/// let compression = AppleArchiveCompression(rawValue: header.compression)   // "e": LZFSE
/// let format = compression.flatMap(DecompressionFormat.init(aeaSegment:))
/// ```
public enum AppleArchiveCompression: UInt8, Sendable {
    /// `-`: stored; every block is its raw bytes.
    case none = 0x2D
    /// `4`: LZ4 (raw blocks in AEA segments, Compression's `bv41` frames in `pbz4` blocks).
    case lz4 = 0x34
    /// `b`: Apple's LZBITMAP.
    case lzbitmap = 0x62
    /// `e`: Apple's LZFSE (`aa archive`'s default).
    case lzfse = 0x65
    /// `f`: Apple's LZVN.
    case lzvn = 0x66
    /// `m`: Apple's LZRAVEN (macOS 27's `aea encrypt -a lzraven`).
    case lzraven = 0x6D
    /// `x`: LZMA, as an `.xz` stream per block (a `.xip`'s pbzx).
    case lzma = 0x78
    /// `z`: zlib (RFC 1950).
    case zlib = 0x7A
}

public extension DecompressionFormat {
    /// The format of an Apple Encrypted Archive's segments compressed with `compression`: LZ4 as raw blocks, LZMA as an
    /// `.xz` stream, zlib with its wrapper; `nil` for ``AppleArchiveCompression/none`` (segments are stored).
    init?(aeaSegment compression: AppleArchiveCompression) {
        self.init(compression, framedLZ4: false)
    }

    /// The format of a `pbz` stream's blocks compressed with `compression`: as AEA segments, but LZ4 as Compression's
    /// `bv41` frames; `nil` for ``AppleArchiveCompression/none``.
    init?(pbzBlock compression: AppleArchiveCompression) {
        self.init(compression, framedLZ4: true)
    }

    private init?(_ compression: AppleArchiveCompression, framedLZ4: Bool) {
        switch compression {
        case .none: return nil
        case .zlib: self = .deflate(.zlib)
        case .lzma: self = .xz()
        case .lzfse: self = .lzfse
        case .lzvn: self = .lzvn
        case .lz4: self = .lz4(framed: framedLZ4)
        case .lzbitmap: self = .lzbitmap
        case .lzraven: self = .lzraven
        }
    }

    /// The format of a ZIP entry's payload compressed with `method` (APPNOTE 4.4.5): 1 through 6 PKZIP 1's Shrink,
    /// Reduce, and Implode, 8 DEFLATE, 9 Deflate64, 12 bzip2, 93 Zstandard, 95 xz. `nil` for any other: stored (0),
    /// methods without a decoder here, and the two whose parameters are in the payload's first bytes: LZMA (14:
    /// ``LZMAProperties/init(zipHeader:)``, then ``zipLZMA(_:uncompressedSize:hasEndMarker:)``) and PPMd (98:
    /// ``PPMdZipParameters/init(zipHeader:)``, then ``ppmdZip(_:decodedSize:)``).
    ///
    /// - Parameters:
    ///   - uncompressedSize: The entry's recorded size, if it fits an `Int`: an xz entry's window is no larger, and methods 1
    ///     through 6 can't be decoded without it.
    ///   - flags: The entry's general-purpose bit flags: bits 1 and 2 are Implode's window and literal code.
    @inlinable @inline(__always)
    init?(zipMethod method: UInt16, uncompressedSize: Int?, flags: UInt16 = 0) {
        // Nearly every entry's, where it's asked: no call.
        if method == 8 {
            self = .deflate(.raw)
        } else {
            self.init(rarerZIPMethod: method, uncompressedSize: uncompressedSize, flags: flags)
        }
    }

    /// ``init(zipMethod:uncompressedSize:flags:)`` for the methods but DEFLATE.
    @usableFromInline
    internal init?(rarerZIPMethod method: UInt16, uncompressedSize: Int?, flags: UInt16) {
        switch method {
        // (A list: matching a range calls into the standard library.)
        case 1, 2, 3, 4, 5, 6: self = .pkzip(PKZIPCoding(zipMethod: method, flags: flags)!, decodedSize: uncompressedSize)
        case 9: self = .deflate64
        case 12: self = .bzip2
        case 93: self = .zstd(sizeHint: uncompressedSize)
        case 95: self = .xz(sizeHint: uncompressedSize)
        default: return nil
        }
    }

    /// The format of a StuffIt fork compressed with `method` (the low four bits of a classic entry header's method byte,
    /// or a StuffIt 5 fork's method): ``StuffItCoding/init(method:)``. `nil` for stored (0) and methods without a
    /// decoder here.
    ///
    /// - Parameter decodedSize: The fork's stated size.
    static func stuffIt(method: UInt8, decodedSize: Int?) -> DecompressionFormat? {
        StuffItCoding(method: method).map { .stuffIt($0, decodedSize: decodedSize) }
    }

    /// The raw LZMA stream after a ZIP method-14 entry's header (``LZMAProperties/init(zipHeader:)``).
    ///
    /// - Parameters:
    ///   - properties: The header's properties.
    ///   - uncompressedSize: The entry's recorded size.
    ///   - hasEndMarker: General-purpose flag bit 1: the stream ends with an end marker. It's then required, and a
    ///     stream decoding past the size throws ``BytesError/mismatch``; without it, the stream ends at
    ///     `uncompressedSize`, with a marker or without one.
    static func zipLZMA(_ properties: LZMAProperties, uncompressedSize: Int, hasEndMarker: Bool) -> DecompressionFormat {
        .lzma(properties, uncompressedSize: uncompressedSize, endsWithMarker: hasEndMarker)
    }
}

public extension DecompressionFormat {
    /// The fewest leading bytes ``init(detecting:)`` decides from: with this many (or the whole input, if shorter),
    /// `nil` means not recognized; with fewer of a stream still to come, it may mean "wait for more" (an xz magic is 6
    /// bytes).
    static var detectionByteCount: Int { 6 }

    /// The format of a stream recognized by its first bytes: gzip (`1F 8B 08`), compress's LZW (`1F 9D` and a code
    /// width of 9 through 16), Zstandard (a frame's magic `28 B5 2F FD`), the LZ4 frame format (`04 22 4D 18`, or the
    /// legacy frame's `02 21 4C 18`), xz (`FD 37 7A 58 5A 00`), lzip (`LZIP`), bzip2 (`BZh` and a block size digit), Apple's LZFSE
    /// (`bvx2`, `bvx1`, `bvx-`, `bvxn`, `bvx$`), Compression's framed LZ4 (`bv41`, `bv4-`, `bv4$`), LZBITMAP (`ZBM` and
    /// its variant byte), LZRAVEN (its magic), and zlib (RFC 1950's header test: method 8, a window of at most 32 KiB,
    /// the check bits; a preset dictionary is still zlib, which its decoder refuses as ``BytesError/unsupported``).
    ///
    /// ```swift
    /// guard let format = DecompressionFormat(detecting: file.extracting(first: DecompressionFormat.detectionByteCount)) else {
    ///     return  // not a single compressed stream this can name
    /// }
    /// ```
    ///
    /// Skippable frames (`5x 2A 4D 18` and a size), which Zstandard and the LZ4 frame format share, are skipped when the
    /// bytes reach past them, and the frame after decides; otherwise (or after only skippable frames) they're read as
    /// Zstandard's.
    ///
    /// Formats with limits get their defaults (`.zstd()`, `.xz()`): set them from what the caller knows. Not
    /// recognized, so `nil`: formats with no magic (raw DEFLATE, Deflate64, Brotli, raw LZMA, raw LZ4 blocks, LZVN),
    /// Zstandard's legacy frames, and `.lzma` files. zlib's two bytes are tested last; random bytes pass it about once in
    /// 1,000 tries (no other format here starts with bytes that do).
    ///
    /// - Parameter bytes: The stream's first bytes: ``detectionByteCount`` of them decide.
    init?(detecting bytes: RawSpan) {
        let count = bytes.byteCount
        guard count >= 2 else { return nil }
        let first = bytes.byte(at: 0)
        let second = bytes.byte(at: 1)
        if Self.starts(bytes, with: GzipFixedHeader.magic) {
            self = .deflate(.gzip)
            return
        }
        if count >= 3, first == 0x1F, second == 0x9D, (9...16).contains(bytes.byte(at: 2) & 0x1F) {
            self = .lzw
            return
        }
        if count >= 4 {
            let magic = UInt32(littleEndian: bytes.load(fromByteOffset: 0, as: UInt32.self))
            switch magic {
            case Zstd.magic:
                self = .zstd()
                return
            case LZ4FrameDecoder.magic, LZ4FrameDecoder.legacyMagic:
                self = .lz4Frame
                return
            case LzipDecoder.magic:
                self = .lzip
                return
            case _ where magic & 0xFFFF_FFF0 == Zstd.skippableMagic:
                self = Self.afterSkippableFrames(bytes)
                return
            case LZFSEDecoder.Magic.lzfseV2, LZFSEDecoder.Magic.lzfseV1, LZFSEDecoder.Magic.stored, LZFSEDecoder.Magic.lzvn,
                 LZFSEDecoder.Magic.end:
                self = .lzfse
                return
            case LZ4Decoder.Magic.compressed, LZ4Decoder.Magic.stored, LZ4Decoder.Magic.end:
                self = .lz4(framed: true)
                return
            case LZRAVENDecoder.magic:
                self = .lzraven
                return
            case _ where magic & 0x00FF_FFFF == 0x68_5A42: // "BZh", then the block size: '1' through '9'.
                let level = magic &>> 24
                if level >= 0x31, level <= 0x39 {
                    self = .bzip2
                    return
                }
            // LZBITMAP's magic is read big-endian.
            case _ where (try? LZBitmapFormat.variant(magic.byteSwapped)) != nil:
                self = .lzbitmap
                return
            default:
                break
            }
        }
        if Self.starts(bytes, with: XZ.headerMagic) {
            self = .xz()
            return
        }
        if ZlibHeader.isDeflate(UInt16(first) &<< 8 | UInt16(second)) {
            self = .deflate(.zlib)
            return
        }
        return nil
    }

    /// Whether `bytes` starts with `magic`, all of it.
    private static func starts<T: ByteGroup>(_ bytes: RawSpan, with magic: T) -> Bool {
        var reader = LittleEndianBytesReader(bytes)
        return (try? reader.expect(magic)) != nil
    }

    /// The format of a stream that starts with a skippable frame: the LZ4 frame format if the first frame past the
    /// skippable ones within `bytes` is one of its, Zstandard otherwise.
    private static func afterSkippableFrames(_ bytes: RawSpan) -> Self {
        let count = bytes.byteCount
        var position = 0
        // Each skippable frame is a magic, a 4-byte size, and that many bytes; sizes are 32-bit, so the sum stays far
        // from overflowing an `Int`.
        while count &- position >= 8 {
            let magic = UInt32(littleEndian: bytes.load(fromByteOffset: position, as: UInt32.self))
            guard magic & 0xFFFF_FFF0 == Zstd.skippableMagic else {
                return magic == LZ4FrameDecoder.magic || magic == LZ4FrameDecoder.legacyMagic ? .lz4Frame : .zstd()
            }
            position &+= 8 &+ Int(UInt32(littleEndian: bytes.load(fromByteOffset: position &+ 4, as: UInt32.self)))
        }
        if count &- position >= 4 {
            let magic = UInt32(littleEndian: bytes.load(fromByteOffset: position, as: UInt32.self))
            if magic == LZ4FrameDecoder.magic || magic == LZ4FrameDecoder.legacyMagic { return .lz4Frame }
        }
        return .zstd()
    }
}

public extension DeflateFormat {
    /// The container of a stream that comes as zlib or as raw DEFLATE, decided by its first two bytes: HTTP's `deflate`
    /// content coding is zlib (RFC 9110 §8.4.1.2), but some servers send raw DEFLATE under the name, and browsers accept
    /// both. ``zlib`` when the bytes are a zlib header for DEFLATE (RFC 1950 §2.2: method 8, a window of at most 32 KiB,
    /// and the check bits making them a multiple of 31), ``raw`` otherwise. (A raw stream's first byte has method 8's
    /// bits only for a first block that's stored, not final, with a padding bit set: encoders write zeros there.)
    ///
    /// ```swift
    /// guard let container = DeflateFormat(zlibOrRaw: body) else { return }   // one byte so far: wait for more
    /// try decompressor.reset(for: .deflate(container))
    /// ```
    ///
    /// - Parameter firstBytes: The stream's first bytes, two or more.
    /// - Returns: `nil` for fewer than two bytes: decide when more arrive.
    init?(zlibOrRaw firstBytes: RawSpan) {
        guard firstBytes.byteCount >= 2 else { return nil }
        let cmf = UInt16(firstBytes.byte(at: 0)), flg = UInt16(firstBytes.byte(at: 1))
        self = ZlibHeader.isDeflate(cmf &<< 8 | flg) ? .zlib : .raw
    }
}

public extension LZMAProperties {
    /// The size of a ZIP method-14 entry's header, before the raw LZMA stream: 9 bytes.
    static var zipHeaderSize: Int { 9 }

    /// Reads a ZIP method-14 entry's header (APPNOTE 5.8.8): a 2-byte LZMA SDK version, the properties' size (5) as 2
    /// bytes, then the properties: the lc/lp/pb byte and the dictionary size (4 bytes, little-endian).
    ///
    /// - Parameter header: At least ``zipHeaderSize`` bytes: the payload's first.
    /// - Throws: ``BytesError/insufficientData`` for fewer bytes; ``BytesError/invalidValue`` for a properties size
    ///   other than 5 or an invalid properties byte.
    init(zipHeader header: RawSpan) throws(BytesError) {
        guard header.byteCount >= Self.zipHeaderSize else { throw .insufficientData }
        let propertiesSize = UInt16(littleEndian: header.load(fromByteOffset: 2, as: UInt16.self))
        let dictionarySize = UInt32(littleEndian: header.load(fromByteOffset: 5, as: UInt32.self))
        guard propertiesSize == 5 else { throw .invalidValue }
        try self.init(byte: header.byte(at: 4), dictionarySize: Int(dictionarySize))
    }

    /// The size of an `.lzma` file's header (LZMA_Alone, lzma-utils' and the LZMA SDK's format), before the raw LZMA
    /// stream: 13 bytes.
    static var aloneHeaderSize: Int { 13 }

    /// Reads an `.lzma` file's header (LZMA_Alone): the lc/lp/pb byte, the dictionary size (4 bytes, little-endian),
    /// and the decoded size (8 bytes, little-endian; all ones when unknown, the stream then ending with its marker).
    ///
    /// ```swift
    /// let (properties, size) = try LZMAProperties.alone(file)
    /// try decompressor.reset(for: .lzma(properties, uncompressedSize: size.flatMap { Int(exactly: $0) }))
    /// ```
    ///
    /// - Parameter header: At least ``aloneHeaderSize`` bytes: the file's first.
    /// - Returns: The properties, and the decoded size (`nil` when unknown).
    /// - Throws: ``BytesError/insufficientData`` for fewer bytes; ``BytesError/invalidValue`` for an invalid
    ///   properties byte.
    static func alone(_ header: RawSpan) throws(BytesError) -> (properties: LZMAProperties, decodedSize: UInt64?) {
        guard header.byteCount >= aloneHeaderSize else { throw .insufficientData }
        let properties = try LZMAProperties(sevenZipProperties: header)
        let decodedSize = try header.read(Byte8.self, .littleEndian, at: 5)
        return (properties, decodedSize == .max ? nil : decodedSize)
    }

    /// Reads LZMA's 5 property bytes as 7z's LZMA coder and `.lzma` files store them: the lc/lp/pb byte, then the
    /// dictionary size (4 bytes, little-endian).
    ///
    /// ```swift
    /// let properties = try LZMAProperties(sevenZipProperties: coder.properties)
    /// ```
    ///
    /// - Parameter properties: At least 5 bytes: the properties' first (any after them are ignored).
    /// - Throws: ``BytesError/insufficientData`` for fewer bytes; ``BytesError/invalidValue`` for an invalid
    ///   properties byte.
    init(sevenZipProperties properties: RawSpan) throws(BytesError) {
        guard properties.byteCount >= 5 else { throw .insufficientData }
        let dictionarySize = try properties.read(Byte4.self, .littleEndian, at: 1)
        try self.init(byte: properties.byte(at: 0), dictionarySize: Int(dictionarySize))
    }
}

/// What a RAR5 file header's compression information says about decoding its data: the dictionary (the window its
/// stream needs) and the algorithm. One per file; a solid stream's later files may state a smaller dictionary.
///
/// ```swift
/// let parameters = try RAR5Parameters(compressionInfo: header.compressionInfo)
/// try decoder.reset(for: parameters, solid: header.isSolid, decodedSize: header.size)
/// ```
public struct RAR5Parameters: Hashable, Sendable {
    /// The compression algorithm: how many distance codes the tables have.
    public enum Algorithm: Hashable, Sendable {
        /// Algorithm 0 (RAR 5.0–6.x), or algorithm 1 with the RAR 5 compatibility flag: 64 distance codes.
        case rar5
        /// Algorithm 1 (RAR 7): 80 distance codes, for dictionaries past 4 GiB.
        case rar7
    }

    /// The dictionary size in bytes (unrar's `WinSize`).
    public var dictionarySize: Int
    public var algorithm: Algorithm

    /// Parameters from their values.
    ///
    /// - Parameters:
    ///   - dictionarySize: The dictionary size in bytes.
    ///   - algorithm: The compression algorithm.
    @inlinable
    public init(dictionarySize: Int, algorithm: Algorithm = .rar5) {
        self.dictionarySize = dictionarySize
        self.algorithm = algorithm
    }

    /// The largest dictionary RAR states that a decoder can use: 64 GiB (unrar's `UNPACK_MAX_DICT`).
    public static var maximumDictionarySize: Int { 1 << 36 }

    /// Reads a file header's compression information (a vint; RAR 5.0 technote): the algorithm version (bits 0-5), the
    /// dictionary's power of two over 128 KiB (bits 10-14, to 15 for version 0) and for version 1 its 32nds more (bits
    /// 15-19), and bit 20, version 1 data RAR 5 can read. Solid (bit 6) and the method (bits 7-9) are the archive
    /// layer's.
    ///
    /// - Parameter info: The header's compression information.
    /// - Throws: ``BytesError/unsupported`` for an algorithm version past 1, or a dictionary past
    ///   ``maximumDictionarySize``.
    @inlinable
    public init(compressionInfo info: UInt64) throws(BytesError) {
        let version = info & 0x3F
        guard version <= 1 else { throw .unsupported }
        let size = Self.dictionarySize(compressionInfo: info)
        guard size <= UInt64(Self.maximumDictionarySize) else { throw .unsupported }
        self.init(dictionarySize: Int(size), algorithm: version == 1 && info & 0x10_0000 == 0 ? .rar7 : .rar5)
    }

    /// The dictionary size compression information states, whatever its version (for a message naming a dictionary too
    /// large to use).
    ///
    /// - Parameter info: The header's compression information.
    /// - Returns: The dictionary size in bytes: up to 2^48 for version 1's largest.
    @inlinable
    public static func dictionarySize(compressionInfo info: UInt64) -> UInt64 {
        let version = info & 0x3F
        var size: UInt64 = 0x20000 << ((info >> 10) & (version == 0 ? 0x0F : 0x1F))
        if version == 1 { size += size / 32 * ((info >> 15) & 0x1F) }
        return size
    }
}

// MARK: Cabinets

public extension CabinetMethod {
    /// Reads a folder's `CFFOLDER.typeCompress`: the method in bits 0–3, Quantum's level in 4–7 (not needed to decode), and the
    /// window's power of two in 8–12.
    ///
    /// - Parameter typeCompress: The field.
    /// - Throws: ``BytesError/unsupported`` for a method other than the four; ``BytesError/invalidValue`` for a window
    ///   the method doesn't have.
    init(typeCompress: UInt16) throws(BytesError) {
        let windowBits = Int(typeCompress >> 8 & 0x1F)
        switch typeCompress & 0xF {
        case 0: self = .stored
        case 1: self = .msZip
        case 2:
            guard windowBits >= 10, windowBits <= 21 else { throw .invalidValue }
            self = .quantum(windowBits: windowBits)
        case 3:
            guard windowBits >= 15, windowBits <= 21 else { throw .invalidValue }
            self = .lzx(windowBits: windowBits)
        default: throw .unsupported
        }
    }
}
