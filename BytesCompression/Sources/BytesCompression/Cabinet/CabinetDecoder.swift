public import Bytes

/// How a cabinet's folder is compressed (`CFFOLDER.typeCompress`).
///
/// ``init(typeCompress:)`` reads the field.
public enum CabinetMethod: Equatable, Sendable {
    /// As it is.
    case stored
    /// DEFLATE a block at a time, each block's history the ones before it ("MSZIP").
    case msZip
    /// Quantum with a window of `1 << windowBits` bytes, 10 through 21.
    case quantum(windowBits: Int)
    /// LZX with a window of `1 << windowBits` bytes, 15 through 21.
    case lzx(windowBits: Int)

    /// About the memory a decoder of the method takes (for memory budgets).
    public var decoderMemory: Int {
        switch self {
        case .stored: 0
        case .msZip: 256 << 10
        case let .quantum(windowBits), let .lzx(windowBits): FrameWindow.byteCount(windowSize: 1 << windowBits) + (96 << 10)
        }
    }
}

/// A decoder for the data blocks of cabinets' folders: MSZIP, LZX, and Quantum (and stored ones).
///
/// Start each folder with ``reset(_:)``, then give its data blocks (`CFDATA`), whole and in order, to
/// ``decompress(_:byteCount:into:)``.
///
/// ```swift
/// var decoder = CabinetDecoder()
/// try decoder.reset(CabinetMethod(typeCompress: folder.typeCompress))
/// for block in blocks {
///     try decoder.decompress(block.packed, byteCount: block.byteCount, into: &output)
/// }
/// ```
///
/// **There is no streaming form** (`decompress(_:into:)` with a `TransformProgress`), unlike the module's other decoders: a cabinet
/// frames its data in blocks of at most ``maximumPackedSize`` bytes, the methods need to be told where a block ends, and
/// every caller has the whole block at hand (a split one is joined first). So no loop here has a state for input that stops
/// mid-symbol.
///
/// Each method's decoder is made on its first folder and kept; after that decoding allocates nothing, but for a larger window.
@safe
public struct CabinetDecoder: ~Copyable, @unchecked Sendable {
    /// The most bytes a block decodes to; every block but a folder's last decodes to this many.
    public static var maximumBlockSize: Int { 32768 }
    /// The most packed bytes a block holds.
    public static var maximumPackedSize: Int { LZXDecoder.maximumPackedSize }

    /// The largest window ``reset(_:)`` accepts.
    public let maximumWindowSize: Int
    private var method: CabinetMethod?
    private var lzx: LZXDecoder?
    private var quantum: QuantumDecoder?
    private var msZip: MSZipDecoder?

    /// Creates a decoder; it allocates nothing until a folder needs it.
    ///
    /// - Parameter maximumWindowSize: The largest window it accepts (2 MiB is the formats').
    /// - Precondition: `maximumWindowSize` isn't negative.
    public init(maximumWindowSize: Int = 1 << 21) {
        precondition(maximumWindowSize >= 0, "A negative window size")
        self.maximumWindowSize = maximumWindowSize
    }

    /// Starts a folder compressed with `method`.
    ///
    /// - Throws: ``BytesError/limitExceeded`` for a window past ``maximumWindowSize``, ``BytesError/invalidValue`` for one the
    ///   method doesn't have.
    public mutating func reset(_ method: CabinetMethod) throws(BytesError) {
        self.method = nil
        switch method {
        case .stored: break
        case .msZip:
            if msZip == nil { msZip = MSZipDecoder() }
            msZip!.reset()
        case let .quantum(windowBits):
            if quantum == nil { quantum = QuantumDecoder(maximumWindowSize: maximumWindowSize) }
            try quantum!.reset(windowBits: windowBits)
        case let .lzx(windowBits):
            if lzx == nil { lzx = LZXDecoder(maximumWindowSize: maximumWindowSize) }
            try lzx!.reset(LZXParameters(windowBits: windowBits))
        }
        self.method = method
    }

    /// Starts a folder with the last one's method, allocating nothing.
    ///
    /// - Throws: ``BytesError/invalidValue`` before the first ``reset(_:)`` and after ``releaseMemory()``.
    public mutating func reset() throws(BytesError) {
        guard let method else { throw .invalidValue }
        try reset(method)
    }

    /// Frees the decoders. Decoding then throws ``BytesError/invalidValue`` until ``reset(_:)``.
    public mutating func releaseMemory() {
        method = nil
        lzx = nil
        quantum = nil
        msZip = nil
    }

    /// Decodes the folder's next block.
    ///
    /// - Parameters:
    ///   - block: All of the block's packed bytes.
    ///   - byteCount: What it decodes to, as its header says.
    ///   - output: Receives exactly `byteCount` bytes (none if it throws).
    /// - Throws: ``BytesError/invalidValue`` for damaged data (and before ``reset(_:)``), ``BytesError/insufficientData`` for a
    ///   block that ends too soon, ``BytesError/mismatch`` for one that doesn't decode to `byteCount`,
    ///   ``BytesError/insufficientCapacity`` if `output` hasn't the room. A folder can't go on after an error.
    public mutating func decompress(_ block: RawSpan, byteCount: Int, into output: inout OutputRawSpan) throws(BytesError) {
        switch method {
        case .lzx: try lzx!.decompress(block, byteCount: byteCount, into: &output)
        case .msZip: try msZip!.decompress(block, byteCount: byteCount, into: &output)
        case .quantum: try quantum!.decompress(block, byteCount: byteCount, into: &output)
        case .stored:
            guard block.byteCount == byteCount else { throw .mismatch }
            guard output.freeCapacity >= byteCount else { throw .insufficientCapacity }
            output.append(copying: block)
        case nil: throw .invalidValue
        }
    }
}

/// MSZIP: each block `CK` and a DEFLATE stream of its own, whose matches reach into the blocks before it.
///
/// The one DEFLATE decoder, over a window of its own: the last 32 KiB, then room for several blocks, so the history moves once
/// in a few blocks and callers can give any output.
private struct MSZipDecoder: ~Copyable {
    static var historySize: Int { 32768 }
    /// Blocks decoded between moves of the history.
    static var blocks: Int { 4 }
    /// Room past a block, so the fast loop decodes all of it.
    static var slack: Int { 512 }

    private var deflate = DeflateDecoder(format: .raw)
    private let window = CodecWorkspace(byteCount: historySize + blocks * 32768 + slack)
    /// The end of what's decoded in the window.
    private var end = 0
    private var failure: BytesError?

    init() {}

    mutating func reset() {
        end = 0
        failure = nil
    }

    mutating func decompress(_ block: RawSpan, byteCount: Int, into output: inout OutputRawSpan) throws(BytesError) {
        if let failure { throw failure }
        guard output.freeCapacity >= byteCount else { throw .insufficientCapacity }
        do throws(BytesError) {
            guard byteCount >= 0, byteCount <= CabinetDecoder.maximumBlockSize else { throw .invalidValue }
            guard block.byteCount >= 2 else { throw .insufficientData }
            guard block.hasPrefix(Byte2(ascii: "CK")) else { throw .invalidValue }
            if end &+ byteCount &+ Self.slack > window.byteCount {
                // Unsafe: the history to the window's start. Safe: both within it; it's full only past its first 32 KiB.
                unsafe window.base.copyMemory(from: window.pointer(end &- Self.historySize), byteCount: Self.historySize)
                end = Self.historySize
            }
            let history = min(end, Self.historySize)
            // Unsafe: the history and the room after it as a span. Safe: within the window, which this decoder owns alone.
            var room = unsafe MutableRawSpan(_unsafeStart: window.pointer(end &- history), byteCount: history &+ byteCount &+ Self.slack)
            deflate.reset()
            let progress = try deflate.decompress(block.extracting(droppingFirst: 2), into: &room, historyCount: history)
            switch progress.status {
            case .finished: break
            case .needsInput: throw .insufficientData
            default: throw .mismatch
            }
            guard progress.produced == byteCount else { throw .mismatch }
        } catch {
            failure = error
            throw error
        }
        // Unsafe: the block's bytes. Safe: just decoded there.
        output.append(copying: unsafe RawSpan(_unsafeStart: window.pointer(end), byteCount: byteCount))
        end &+= byteCount
    }
}
