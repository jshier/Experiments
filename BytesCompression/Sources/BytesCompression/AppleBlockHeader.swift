internal import Bytes

/// The start of a block in Apple's framed streams, LZFSE's (`bvx2`, `bvx1`, `bvxn`, `bvx-`, `bvx$`) and Compression's
/// LZ4 (`bv41`, `bv4-`, `bv4$`): its kind and sizes, read from its magic and fixed fields.
///
/// Every reader of these streams goes through it: the whole-buffer decoders (``LZFSEDecoder``, ``LZ4Decoder``), the
/// streaming one (`AppleFrameStream`), and the size estimate (`LZ4Decoder.framedSize`). Each applies its own limits
/// to the sizes; an LZFSE block's frequency tables and states are read by `LZFSEBlockHeader`.
///
/// The fixed fields, little-endian after the 4-byte magic: an end block has none; a stored block its size (u32); an
/// LZ4 or LZVN block its decoded and encoded sizes (u32 each); `bvx1` its decoded size, then (at 20 and 24) the
/// literal and LMD payloads' sizes, in a 772-byte header; `bvx2` its decoded size, then three words of packed fields
/// (``V2``), the third's low 32 bits the header's size, at least 32 (the fixed part) and at most 772 (360 frequencies
/// of at most 14 bits each fit in 630 bytes after it).
struct AppleBlockHeader {
    /// Which magics a stream has.
    enum Family {
        /// `bvx` blocks, `.lzfse`.
        case lzfse
        /// `bv4` blocks, Compression's `COMPRESSION_LZ4`.
        case lz4
    }

    enum Kind: Equatable {
        case end, stored, lz4, lzvn, lzfseV1, lzfseV2

        /// The bytes ``AppleBlockHeader/init(_:kind:)`` reads: the magic and the fixed fields.
        var fixedSize: Int {
            switch self {
            case .end: 4
            case .stored: 8
            case .lz4, .lzvn: 12
            case .lzfseV2: 32
            case .lzfseV1: 772
            }
        }
    }

    /// `bvx2`'s packed fields: three little-endian words, at offsets 8, 16, and 24.
    enum V2 {
        // The first word.
        static var literalCount: BitField<Int> { BitField(bits: 0...19) }
        static var literalPayloadSize: BitField<Int> { BitField(bits: 20...39) }
        static var matchCount: BitField<Int> { BitField(bits: 40...59) }
        /// 7 minus the literal stream's padding bits.
        static var literalBits: BitField<Int> { BitField(bits: 60...62) }
        // The second word.
        /// The four literal states, 10 bits each.
        static func literalState(_ index: Int) -> BitField<Int> { BitField(offset: 10 &* index, width: 10) }
        static var lmdPayloadSize: BitField<Int> { BitField(bits: 40...59) }
        /// 7 minus the LMD stream's padding bits.
        static var lmdBits: BitField<Int> { BitField(bits: 60...62) }
        // The third word.
        static var headerSize: BitField<Int> { BitField(bits: 0...31) }
        static var lState: BitField<Int> { BitField(bits: 32...41) }
        static var mState: BitField<Int> { BitField(bits: 42...51) }
        static var dState: BitField<Int> { BitField(bits: 52...61) }
    }

    let kind: Kind
    /// The bytes the block decodes to (0 for the end block).
    let decodedSize: Int
    /// The header's size: ``Kind/fixedSize``, or `bvx2`'s stated size.
    let headerSize: Int
    /// The block's whole size in the input: its header, then an LZ4 or LZVN block's encoded bytes, a stored block's
    /// bytes, or an LZFSE block's two payloads.
    let size: Int

    /// The bytes after the header.
    var payloadSize: Int { size &- headerSize }

    /// The block a magic (read little-endian) starts in `family`'s streams.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a magic that isn't one of the family's.
    static func kind(_ magic: UInt32, _ family: Family) throws(BytesError) -> Kind {
        switch family {
        case .lzfse:
            switch magic {
            case LZFSEDecoder.Magic.end: .end
            case LZFSEDecoder.Magic.stored: .stored
            case LZFSEDecoder.Magic.lzvn: .lzvn
            case LZFSEDecoder.Magic.lzfseV1: .lzfseV1
            case LZFSEDecoder.Magic.lzfseV2: .lzfseV2
            default: throw .invalidValue
            }
        case .lz4:
            switch magic {
            case LZ4Decoder.Magic.end: .end
            case LZ4Decoder.Magic.stored: .stored
            case LZ4Decoder.Magic.compressed: .lz4
            default: throw .invalidValue
            }
        }
    }

    /// Reads the header at the start of `bytes`: its magic, then its fixed fields.
    ///
    /// - Throws: ``BytesError/insufficientData`` if `bytes` end first; ``BytesError/invalidValue`` for a magic that
    ///   isn't one of `family`'s, or a `bvx2` header size out of range.
    init(_ bytes: RawSpan, family: Family) throws(BytesError) {
        var reader = LittleEndianBytesReader(bytes)
        try self.init(bytes, kind: Self.kind(reader.read(UInt32.self), family))
    }

    /// Reads the fixed fields of a `kind` block's header at the start of `bytes` (its magic included).
    ///
    /// - Throws: ``BytesError/insufficientData`` if `bytes` hold fewer than ``Kind/fixedSize`` bytes;
    ///   ``BytesError/invalidValue`` for a `bvx2` header size out of range.
    init(_ bytes: RawSpan, kind: Kind) throws(BytesError) {
        guard bytes.byteCount >= kind.fixedSize else { throw .insufficientData }
        var reader = try LittleEndianBytesReader(bytes, atByteOffset: 4)
        self.kind = kind
        switch kind {
        case .end:
            decodedSize = 0
            headerSize = 4
            size = 4
        case .stored:
            decodedSize = try Int(reader.read(UInt32.self))
            headerSize = 8
            size = 8 &+ decodedSize
        case .lz4, .lzvn:
            decodedSize = try Int(reader.read(UInt32.self))
            headerSize = 12
            size = try 12 &+ Int(reader.read(UInt32.self))
        case .lzfseV1:
            decodedSize = try Int(reader.read(UInt32.self))
            try reader.skip(byteCount: 12) // The payloads' total at 8, the literal and match counts at 12 and 16.
            let literalPayload = try Int(reader.read(UInt32.self))
            let lmdPayload = try Int(reader.read(UInt32.self))
            headerSize = 772
            size = 772 &+ literalPayload &+ lmdPayload
        case .lzfseV2:
            decodedSize = try Int(reader.read(UInt32.self))
            let v0 = try reader.read(UInt64.self)
            let v1 = try reader.read(UInt64.self)
            let v2 = try reader.read(UInt64.self)
            headerSize = v2[V2.headerSize]
            guard headerSize >= 32, headerSize <= 772 else { throw .invalidValue }
            size = headerSize &+ v0[V2.literalPayloadSize] &+ v1[V2.lmdPayloadSize]
        }
    }
}
