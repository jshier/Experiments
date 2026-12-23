internal import Bytes

/// A StuffIt fork's or stream's compression, as ``DecompressionFormat/stuffIt(_:decodedSize:)`` names it.
public enum StuffItCoding: Sendable, Hashable {
    /// Method 2: compress(1)'s LZW without its header (14-bit codes, block mode).
    case compress
    /// Method 3: a Huffman tree, then the bytes' codes.
    case huffman
    /// Method 6: Fixed Huffman (PackBits, then a fixed Huffman code given to the bytes by frequency).
    case fixedHuffman
    /// Method 5: LZAH (LHarc's `lh1`: LZSS with adaptive Huffman codes).
    case lzah
    /// Method 8: MW (Miller–Wegman LZW).
    case mw
    /// Method 13: LZ77 with Huffman codes, the classic archives' default.
    case method13
    /// Method 15: Arsenic (BWT with an arithmetic coder), StuffIt 5's default.
    case arsenic
    /// StuffIt X's compression 3: DEFLATE with a 6-bit HDIST, raw (the window byte before it is the container's to read).
    case deflate
    /// StuffIt X's compression 0: Brimstone (PPMd variant G; its two parameter bytes are the stream's first, read by the
    /// decoder). Its model's memory is limited by ``Decompressor/maximumDictionarySize``.
    case brimstone
    /// StuffIt X's compression 1: Cyanide (BWT with a carry-less range coder). A data element's stream: its blocks'
    /// contents concatenated, without their P2 sizes.
    case cyanide
    /// StuffIt X's compression 2: Darkhorse (LZSS with a range coder; its window's exponent is the stream's first
    /// byte, read by the decoder). A data element's stream, as Cyanide's. Its window is limited by
    /// ``Decompressor/maximumDictionarySize``.
    case darkhorse
    /// StuffIt X's compression 6: Iron (BWT or ST4 with a range coder and adaptive bit weights). A data element's
    /// stream, as Cyanide's.
    case iron
    /// Compact Pro's, whose archives NativeStuffIt reads with StuffIt's (``CompactProDecoder``): LZ77 with Huffman codes, then
    /// runs, or runs alone. They need the fork's size, which is exact: past it they throw ``BytesError/mismatch``.
    case compactPro(CompactProDecoder.Coding)

    /// The coding of classic and StuffIt 5 method `method` (a classic header's low four bits), `nil` for stored (0)
    /// and methods without a decoder here.
    public init?(method: UInt8) {
        switch method {
        case 2: self = .compress
        case 3: self = .huffman
        case 5: self = .lzah
        case 6: self = .fixedHuffman
        case 8: self = .mw
        case 13: self = .method13
        case 15: self = .arsenic
        default: return nil
        }
    }

    /// The most input a decoder may leave unconsumed without progress.
    var maximumUnitByteCount: Int {
        switch self {
        case .compress: LZWDecoder.maximumUnitByteCount
        case .huffman: StuffItHuffmanDecoder.maximumUnitByteCount
        case .lzah: LZHUFDecoder.maximumUnitByteCount
        case .fixedHuffman: StuffItFixedHuffmanDecoder.maximumUnitByteCount
        case .mw: StuffItMWDecoder.maximumUnitByteCount
        case .method13: StuffIt13Decoder.maximumUnitByteCount
        case .arsenic: StuffItArsenicDecoder.maximumUnitByteCount
        case .deflate: DeflateDecoder.maximumUnitByteCount
        case .brimstone: StuffItBrimstoneDecoder.maximumUnitByteCount
        case .cyanide: StuffItCyanideDecoder.maximumUnitByteCount
        case .darkhorse: StuffItDarkhorseDecoder.maximumUnitByteCount
        case .iron: StuffItIronDecoder.maximumUnitByteCount
        case .compactPro: CompactProDecoder.maximumUnitByteCount
        }
    }
}

/// ``Decompressor``'s StuffIt decoders: each made on its coding's first stream, then kept and reset.
struct StuffItDecoders: ~Copyable {
    var coding = StuffItCoding.method13
    var compress: LZWDecoder?
    var huffman: StuffItHuffmanDecoder?
    var lzah: LZHUFDecoder?
    var fixedHuffman: StuffItFixedHuffmanDecoder?
    var mw: StuffItMWDecoder?
    var method13: StuffIt13Decoder?
    var arsenic: StuffItArsenicDecoder?
    var deflate: DeflateDecoder?
    var brimstone: StuffItBrimstoneDecoder?
    var cyanide: StuffItCyanideDecoder?
    var darkhorse: StuffItDarkhorseDecoder?
    var iron: StuffItIronDecoder?
    var compactPro: CompactProDecoder?
    /// The block sorters' block limit (Arsenic's largest is 2^24 bytes, 5 bytes of memory each; Cyanide's and Iron's
    /// are taken up to the same).
    let maximumBlockSize: Int
    /// Brimstone's model limit.
    let maximumModelSize: Int

    init(maximumMemory: Int) {
        maximumBlockSize = min(maximumMemory, 1 << 24)
        maximumModelSize = maximumMemory
    }

    /// Starts a stream of `coding`; with `decodedSize`, it ends there (XADMaster's behavior; ``DecompressionFormat/stuffIt(_:decodedSize:)``).
    mutating func reset(_ coding: StuffItCoding, decodedSize: Int?) {
        self.coding = coding
        // The decoders taking a size need one: without it, the input's end ends the stream.
        let size = decodedSize ?? .max
        switch coding {
        case .compress:
            if compress == nil { compress = LZWDecoder() }
            compress!.reset(maximumBits: 14, blockMode: true, decodedSize: decodedSize)
        case .huffman:
            if huffman == nil { huffman = StuffItHuffmanDecoder() }
            huffman!.reset(decodedSize: size)
        case .lzah:
            if lzah == nil { lzah = LZHUFDecoder() }
            lzah!.reset(decodedSize: size)
        case .fixedHuffman:
            if fixedHuffman == nil { fixedHuffman = StuffItFixedHuffmanDecoder() }
            fixedHuffman!.reset(decodedSize: size)
        case .mw:
            if mw == nil { mw = StuffItMWDecoder() }
            mw!.reset(decodedSize: size)
        case .method13:
            if method13 == nil { method13 = StuffIt13Decoder() }
            method13!.reset(decodedSize: decodedSize)
        case .arsenic:
            if arsenic == nil { arsenic = StuffItArsenicDecoder(maximumBlockSize: maximumBlockSize) }
            arsenic!.reset(decodedSize: decodedSize)
        case .deflate:
            if deflate == nil { deflate = DeflateDecoder(variant: .stuffItX) } else { deflate!.reset() }
        case .brimstone:
            if brimstone == nil { brimstone = StuffItBrimstoneDecoder(maximumMemory: maximumModelSize) }
            brimstone!.reset(decodedSize: decodedSize)
        case .cyanide:
            if cyanide == nil { cyanide = StuffItCyanideDecoder(maximumBlockSize: maximumBlockSize) }
            cyanide!.reset(decodedSize: decodedSize)
        case .darkhorse:
            if darkhorse == nil { darkhorse = StuffItDarkhorseDecoder(maximumWindowSize: maximumModelSize) }
            darkhorse!.reset(decodedSize: decodedSize)
        case .iron:
            if iron == nil { iron = StuffItIronDecoder(maximumBlockSize: maximumBlockSize) }
            iron!.reset(decodedSize: decodedSize)
        case let .compactPro(coding):
            if compactPro == nil { compactPro = CompactProDecoder() }
            compactPro!.reset(coding, decodedSize: size)
        }
    }

    var isFinished: Bool {
        // Borrowed with `switch` (`x!.property` would consume the optional).
        switch coding {
        case .compress: switch compress { case let .some(d): d.isFinished; case .none: false }
        case .huffman: switch huffman { case let .some(d): d.isFinished; case .none: false }
        case .lzah: switch lzah { case let .some(d): d.isFinished; case .none: false }
        case .fixedHuffman: switch fixedHuffman { case let .some(d): d.isFinished; case .none: false }
        case .mw: switch mw { case let .some(d): d.isFinished; case .none: false }
        case .method13: switch method13 { case let .some(d): d.isFinished; case .none: false }
        case .arsenic: switch arsenic { case let .some(d): d.isFinished; case .none: false }
        case .deflate: switch deflate { case let .some(d): d.isFinished; case .none: false }
        case .brimstone: switch brimstone { case let .some(d): d.isFinished; case .none: false }
        case .cyanide: switch cyanide { case let .some(d): d.isFinished; case .none: false }
        case .darkhorse: switch darkhorse { case let .some(d): d.isFinished; case .none: false }
        case .iron: switch iron { case let .some(d): d.isFinished; case .none: false }
        case .compactPro: switch compactPro { case let .some(d): d.isFinished; case .none: false }
        }
    }

    mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        switch coding {
        case .compress: try compress!.decompress(input, into: &output)
        case .huffman: try huffman!.decompress(input, into: &output)
        case .lzah: try lzah!.decompress(input, into: &output)
        case .fixedHuffman: try fixedHuffman!.decompress(input, into: &output)
        case .mw: try mw!.decompress(input, into: &output)
        case .method13: try method13!.decompress(input, into: &output)
        case .arsenic: try arsenic!.decompress(input, into: &output)
        case .deflate: try deflate!.decompress(input, into: &output)
        case .brimstone: try brimstone!.decompress(input, into: &output)
        case .cyanide: try cyanide!.decompress(input, into: &output)
        case .darkhorse: try darkhorse!.decompress(input, into: &output)
        case .iron: try iron!.decompress(input, into: &output)
        case .compactPro: try compactPro!.decompress(input, into: &output)
        }
    }

    mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        switch coding {
        case .compress: try compress!.transform(input, into: &output, flush: flush)
        case .huffman: try huffman!.transform(input, into: &output, flush: flush)
        case .lzah: try lzah!.transform(input, into: &output, flush: flush)
        case .fixedHuffman: try fixedHuffman!.transform(input, into: &output, flush: flush)
        case .mw: try mw!.transform(input, into: &output, flush: flush)
        case .method13: try method13!.transform(input, into: &output, flush: flush)
        case .arsenic: try arsenic!.transform(input, into: &output, flush: flush)
        case .deflate: try deflate!.transform(input, into: &output, flush: flush)
        case .brimstone: try brimstone!.transform(input, into: &output, flush: flush)
        case .cyanide: try cyanide!.transform(input, into: &output, flush: flush)
        case .darkhorse: try darkhorse!.transform(input, into: &output, flush: flush)
        case .iron: try iron!.transform(input, into: &output, flush: flush)
        case .compactPro: try compactPro!.transform(input, into: &output, flush: flush)
        }
    }
}
