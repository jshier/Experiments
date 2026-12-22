internal import Bytes

/// How an LHA file is compressed: the methods this module decodes. (`-lh0-`, `-lz4-`, and `-pm0-` are stored, and `-lhd-` is
/// a folder: they need no decoder.)
public enum LHACoding: Sendable, Hashable {
    /// `-lh1-`: LHarc's adaptive Huffman over 4 KiB (``LZHUFDecoder``).
    case lh1
    /// `-lh4-` and `-lh5-`: static Huffman over 4 or 8 KiB (``LHADecoder``).
    case lh5
    /// `-lh6-`: over 32 KiB.
    case lh6
    /// `-lh7-`: over 64 KiB.
    case lh7
    /// `-lhx-`: UNLHA32's, over 512 KiB.
    case lhx
    /// LHARK's `-lh7-`, which isn't everyone else's: its archives' headers tell them apart.
    case lhark
    /// `-lzs-`: LArc 1's (``LArcDecoder``).
    case lzs
    /// `-lz5-`: LArc 3's.
    case lz5

    /// The static Huffman decoder's parameters, for its methods.
    var parameters: LHADecoder.Parameters? {
        switch self {
        case .lh5: .lh5
        case .lh6: .lh6
        case .lh7: .lh7
        case .lhx: .lhx
        case .lhark: .lhark
        case .lh1, .lzs, .lz5: nil
        }
    }

    var maximumUnitByteCount: Int {
        switch self {
        case .lh1: LZHUFDecoder.maximumUnitByteCount
        case .lzs, .lz5: LArcDecoder.maximumUnitByteCount
        case .lh5, .lh6, .lh7, .lhx, .lhark: LHADecoder.maximumUnitByteCount
        }
    }

    /// The output a caller's buffer keeps for matches, where the decoder can use one of a chunk's size.
    var historySize: Int? {
        parameters.flatMap { $0.historySize <= ChunkedDecompressor.historyCapacity ? $0.historySize : nil }
    }
}

/// The decoders of LHA's methods, each made on its first stream and kept: ``Decompressor``'s.
struct LHADecoders: ~Copyable {
    var coding = LHACoding.lh5
    let maximumWindowSize: Int
    var lh1: LZHUFDecoder?
    var lh5: LHADecoder?
    var larc: LArcDecoder?

    init(maximumMemory: Int) {
        maximumWindowSize = maximumMemory
    }

    mutating func reset(_ coding: LHACoding, decodedSize: Int?) throws(BytesError) {
        self.coding = coding
        switch coding {
        case .lh1:
            // Padding after its last symbol can read as another: only a size says where it ends.
            guard let decodedSize else { throw .invalidValue }
            if lh1 == nil { lh1 = LZHUFDecoder() }
            lh1!.reset(decodedSize: decodedSize)
        case .lzs, .lz5:
            guard let decodedSize else { throw .invalidValue }
            if larc == nil { larc = LArcDecoder() }
            larc!.reset(coding == .lzs ? .lzs : .lz5, decodedSize: decodedSize)
        case .lh5, .lh6, .lh7, .lhx, .lhark:
            if lh5 == nil { lh5 = LHADecoder(maximumWindowSize: maximumWindowSize) }
            try lh5!.reset(coding.parameters!, decodedSize: decodedSize)
        }
    }

    var isFinished: Bool {
        // Borrowed with `switch` (`x!.property` would consume the optional).
        switch coding {
        case .lh1: switch lh1 { case let .some(d): d.isFinished; case .none: false }
        case .lzs, .lz5: switch larc { case let .some(d): d.isFinished; case .none: false }
        case .lh5, .lh6, .lh7, .lhx, .lhark: switch lh5 { case let .some(d): d.isFinished; case .none: false }
        }
    }

    mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        switch coding {
        case .lh1: try lh1!.decompress(input, into: &output)
        case .lzs, .lz5: try larc!.decompress(input, into: &output)
        case .lh5, .lh6, .lh7, .lhx, .lhark: try lh5!.decompress(input, into: &output)
        }
    }

    mutating func decompress(_ input: RawSpan, into buffer: inout MutableRawSpan, historyCount: Int) throws(BytesError) -> TransformProgress {
        switch coding {
        case .lh1, .lzs, .lz5: throw .unsupported
        case .lh5, .lh6, .lh7, .lhx, .lhark: try lh5!.decompress(input, into: &buffer, historyCount: historyCount)
        }
    }

    mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        switch coding {
        case .lh1: try lh1!.transform(input, into: &output, flush: flush)
        case .lzs, .lz5: try larc!.transform(input, into: &output, flush: flush)
        case .lh5, .lh6, .lh7, .lhx, .lhark: try lh5!.transform(input, into: &output, flush: flush)
        }
    }

    /// A whole stream, just reset, into `output`.
    mutating func decompressAll(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        switch coding {
        case .lh5, .lh6, .lh7, .lhx, .lhark:
            return try lh5!.decompressAll(input, into: &output)
        case .lh1, .lzs, .lz5:
            let progress = try transform(input, into: &output, flush: .finish)
            guard progress.status == .finished else { throw progress.status == .needsOutput ? .insufficientCapacity : .insufficientData }
            return progress.consumed
        }
    }
}
