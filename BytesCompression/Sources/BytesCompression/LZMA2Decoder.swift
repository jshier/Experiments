public import Bytes

/// An LZMA stream's parameters: the literal context bits (lc), literal position bits (lp), position bits (pb),
/// and dictionary size.
///
/// ```swift
/// let properties = try LZMAProperties(byte: 0x5D, dictionarySize: 1 << 23)  // lc 3, lp 0, pb 2
/// ```
public struct LZMAProperties: Hashable, Sendable {
    /// lc, 0 to 8: how many high bits of the previous byte select the probabilities for a literal.
    package var literalContextBits: Int
    /// lp, 0 to 4: how many low bits of the position select the probabilities for a literal.
    package var literalPositionBits: Int
    /// pb, 0 to 4: how many low bits of the position select the other probabilities.
    package var positionBits: Int
    /// The farthest a match may reach back, in bytes.
    public var dictionarySize: Int

    /// Creates properties from their values.
    ///
    /// - Throws: ``BytesError/invalidValue`` if lc is above 8, lp or pb above 4, or the dictionary size is
    ///   negative.
    public init(
        literalContextBits: Int = 3, literalPositionBits: Int = 0, positionBits: Int = 2, dictionarySize: Int = 1 << 23
    ) throws(BytesError) {
        guard (0...8).contains(literalContextBits), (0...4).contains(literalPositionBits), (0...4).contains(positionBits),
              dictionarySize >= 0
        else { throw .invalidValue }
        self.literalContextBits = literalContextBits
        self.literalPositionBits = literalPositionBits
        self.positionBits = positionBits
        self.dictionarySize = dictionarySize
    }

    /// Creates properties from the byte that `.lzma` files, ZIP's method 14, and LZMA2 chunks store them in,
    /// `(pb * 5 + lp) * 9 + lc`.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a byte of 225 or more.
    public init(byte: UInt8, dictionarySize: Int) throws(BytesError) {
        guard byte < 9 * 5 * 5, dictionarySize >= 0 else { throw .invalidValue }
        let value = Int(byte)
        literalContextBits = value % 9
        literalPositionBits = value / 9 % 5
        positionBits = value / 45
        self.dictionarySize = dictionarySize
    }

    /// The properties byte, `(pb * 5 + lp) * 9 + lc`.
    public var byte: UInt8 { UInt8((positionBits * 5 + literalPositionBits) * 9 + literalContextBits) }

    /// Creates properties from an LZMA2 chunk's properties byte: as ``init(byte:dictionarySize:)``, with lc + lp at
    /// most 4, as LZMA2 requires.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a byte of 225 or more, or lc + lp above 4.
    init(lzma2Byte byte: UInt8, dictionarySize: Int) throws(BytesError) {
        try self.init(byte: byte, dictionarySize: dictionarySize)
        guard literalContextBits &+ literalPositionBits <= 4 else { throw .invalidValue }
    }

    /// The dictionary size an LZMA2 properties byte gives (an xz block's filter properties, 7z's LZMA2 coder property):
    /// `(2 | code & 1) << (code / 2 + 11)`, and 4 GiB − 1 for 40.
    ///
    /// ```swift
    /// try decompressor.reset(for: .lzma2(dictionarySize: LZMAProperties.lzma2DictionarySize(property)))
    /// ```
    ///
    /// - Throws: ``BytesError/unsupported`` for bits 6–7 set (reserved); ``BytesError/invalidValue`` for a size code
    ///   above 40.
    public static func lzma2DictionarySize(_ byte: UInt8) throws(BytesError) -> Int {
        try XZ.dictionarySize(Byte(byte))
    }
}

/// An LZMA2 chunk's header: its control byte, then the sizes (and properties) the control byte says follow. Raw
/// LZMA2 streams and `.xz` blocks (whole and streamed) read chunks through it.
///
/// The control byte: 0 ends the stream; 1 and 2 start an uncompressed chunk (1 resetting the dictionary), followed
/// by its size − 1 (u16 BE); 0x80 and above an LZMA chunk, whose bits 5–6 say what it resets and bits 0–4 are its
/// unpacked size's top bits, followed by the unpacked size's low 16 bits and the packed size − 1 (u16 BE each), and
/// the properties byte when it sets them.
struct LZMA2ChunkHeader {
    /// The control byte's fields.
    enum Control {
        static var isLZMA: BitFlag { BitFlag(bit: 7) }
        /// An LZMA chunk's resets: 0 nothing, 1 the state, 2 the state and new properties, 3 everything, the
        /// dictionary too.
        static var resets: BitField<Int> { BitField(bits: 5...6) }
        /// An LZMA chunk's unpacked size − 1, bits 16–20.
        static var unpackedHigh: BitField<Int> { BitField(bits: 0...4) }
    }

    let control: Byte
    /// The bytes it decodes to.
    let unpacked: Int
    /// Its data's bytes, after the header (`unpacked` for an uncompressed chunk).
    let packed: Int
    /// The header's size: 3, 5, or 6.
    let headerSize: Int
    /// The properties byte of an LZMA chunk that sets them (``setsProperties``); 0 otherwise.
    let propertiesByte: UInt8

    var isLZMA: Bool { control[Control.isLZMA] }
    /// Whether it resets the dictionary: an LZMA chunk resetting everything, or uncompressed chunk 1.
    var resetsDictionary: Bool { Self.resetsDictionary(control) }
    /// Whether an LZMA chunk sets new properties (and resets the state).
    var setsProperties: Bool { isLZMA && control[Control.resets] >= 2 }
    /// Whether an LZMA chunk resets the state.
    var resetsState: Bool { isLZMA && control[Control.resets] >= 1 }

    private static func resetsDictionary(_ control: Byte) -> Bool {
        control[Control.isLZMA] ? control[Control.resets] == 3 : control == 1
    }

    /// The header's size for a chunk starting with `control` (not 0, the end), checked against the stream's state.
    ///
    /// - Parameters:
    ///   - control: The control byte.
    ///   - needsDictionaryReset: Whether no chunk has reset the dictionary yet (the stream's or block's first).
    ///   - needsProperties: Whether no LZMA chunk has set properties since the last dictionary reset.
    /// - Returns: 3 for an uncompressed chunk, 5 for an LZMA chunk, 6 for one that sets properties.
    /// - Throws: ``BytesError/invalidValue`` for a control byte of 3 through 0x7F, a first chunk that doesn't reset
    ///   the dictionary, or an LZMA chunk needing properties that doesn't set them.
    static func headerSize(control: Byte, needsDictionaryReset: Bool, needsProperties: Bool) throws(BytesError) -> Int {
        let resets = resetsDictionary(control)
        guard resets || !needsDictionaryReset else { throw .invalidValue }
        guard control[Control.isLZMA] else {
            guard control <= 2 else { throw .invalidValue }
            return 3
        }
        let setsProperties = control[Control.resets] >= 2
        guard setsProperties || !(resets || needsProperties) else { throw .invalidValue }
        return setsProperties ? 6 : 5
    }

    /// Reads the header at the start of `bytes`, whose control byte ``headerSize(control:needsDictionaryReset:needsProperties:)``
    /// accepted.
    ///
    /// - Throws: ``BytesError/insufficientData`` if `bytes` end inside the header.
    init(_ bytes: RawSpan) throws(BytesError) {
        var reader = BigEndianBytesReader(bytes)
        control = try reader.read(Byte.self)
        if control[Control.isLZMA] {
            let setsProperties = control[Control.resets] >= 2
            let low = try Int(reader.read(UInt16.self))
            unpacked = (control[Control.unpackedHigh] &<< 16 | low) &+ 1
            packed = try Int(reader.read(UInt16.self)) &+ 1
            propertiesByte = setsProperties ? try reader.read(UInt8.self) : 0
            headerSize = setsProperties ? 6 : 5
        } else {
            unpacked = try Int(reader.read(UInt16.self)) &+ 1
            packed = unpacked
            propertiesByte = 0
            headerSize = 3
        }
    }

    /// The properties an LZMA chunk that sets them states.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a properties byte that isn't LZMA2's.
    func properties(dictionarySize: Int) throws(BytesError) -> LZMAProperties {
        try LZMAProperties(lzma2Byte: propertiesByte, dictionarySize: dictionarySize)
    }
}

/// An LZMA, LZMA2, and `.xz` decoder: `.xz` files, raw LZMA2 streams, and raw LZMA (`.lzma` files, ZIP's
/// method 14).
///
/// ```swift
/// var decoder = LZMA2Decoder()
/// let consumed = try decoder.decompressAll(compressed, into: &output)   // every stream, into `output`
/// ```
///
/// Each call decodes a whole stream into the caller's buffer, which is the dictionary: matches copy within it,
/// so any dictionary size works and nothing is allocated for it. The decoder's probability model is allocated
/// once, at creation (raw LZMA with more than 4 literal context and position bits together grows it once). Every
/// call starts a new stream: nothing carries over from earlier calls but that memory.
///
/// The decode loop is `LzmaDec.c`'s design in Swift, with the range decoder in registers: tree bits with
/// conditional selects, decisions with branches, a copy specialized for the default lc 3, lp 0, pb 2, input
/// read without checks while more than a symbol's worth remains, and matches copied 16 bytes at a time while
/// there's room; near the ends of a chunk's input and output, a careful copy of the loop checks every byte.
/// Malformed input throws; it never reads or writes outside the buffers. Single-threaded, it decodes `.xz`
/// files 1.1–1.3x as fast as Apple's Compression and 1.2–1.7x as fast as liblzma 5.8 on Apple silicon
/// (Benchmarks/RESULTS.md, 2026-11-18).
@safe
package struct LZMA2Decoder: ~Copyable {
    var workspace = LZMAWorkspace(count: LZMAProbabilities.count(lc: 4, lp: 0))
    /// Whether every stream of the last whole `.xz` file decoded (``decompressAll(_:into:)``) had a check of its data
    /// that was verified (CRC-32 or CRC-64): `false` if one's check was none or SHA-256 (read, not verified).
    package var xzDataVerified = false

    /// Creates a decoder, allocating its probability model.
    package init() {}

    // MARK: Raw LZMA2

    /// Decodes a raw LZMA2 stream, from its first chunk through its end marker (a 0 control byte), into
    /// `output`'s free capacity.
    ///
    /// - Parameters:
    ///   - input: The stream, at its start. Bytes after its end marker are left alone.
    ///   - dictionarySize: The dictionary size the stream was made with (an `.xz` file's filter properties
    ///     say): matches reaching farther are rejected.
    ///   - output: Where to append the decompressed bytes; it needs room for all of them.
    /// - Returns: The number of input bytes decoded, through the end marker.
    /// - Throws: ``BytesError/insufficientData`` if the input ends early; ``BytesError/insufficientCapacity`` if
    ///   the output doesn't fit; ``BytesError/invalidValue`` for corrupt data.
    package mutating func decompressAll(
        _ input: RawSpan, dictionarySize: Int, into output: inout OutputRawSpan
    ) throws(BytesError) -> Int {
        guard input.byteCount > 0 else { throw .insufficientData }
        return try output.withFreeCapacity { span, written throws(BytesError) -> Int in
            try span.withUnsafeMutableBytes { outputBuffer throws(BytesError) -> Int in
                // Unsafe: the output's base address (a placeholder for an empty output, never written).
                let result = try unsafe decodeLZMA2(
                    input,
                    output: (outputBuffer.baseAddress ?? UnsafeMutableRawPointer(bitPattern: 1)!).assumingMemoryBound(to: UInt8.self),
                    start: 0, capacity: outputBuffer.count, dictionarySize: dictionarySize
                )
                written = result.end
                return result.consumed
            }
        }
    }

    /// What a match may write past the bytes ``decompressStart(_:dictionarySize:count:into:)`` was asked for.
    package static var startSlack: Int { LZMALoop.outputMargin }

    /// Decodes the first bytes of a raw LZMA2 stream, from its first chunk (which must reset the dictionary) alone: `count` and up to ``startSlack`` more, or
    /// fewer where the chunk or `input` ends first. A chunk is otherwise decoded whole: 2 MiB, for its first few bytes.
    ///
    /// Nothing is checked beyond what's decoded.
    ///
    /// - Throws: ``BytesError/insufficientData`` for an input that ends in the chunk's header; ``BytesError/insufficientCapacity`` for an output without room for
    ///   `count` and ``startSlack`` bytes; ``BytesError/invalidValue`` for corrupt data.
    package mutating func decompressStart(_ input: RawSpan, dictionarySize: Int, count: Int, into output: inout OutputRawSpan) throws(BytesError) {
        guard input.byteCount > 0 else { throw .insufficientData }
        let control = Byte(input.byte(at: 0))
        guard control != 0 else { throw .invalidValue }
        _ = try LZMA2ChunkHeader.headerSize(control: control, needsDictionaryReset: true, needsProperties: true)
        let header = try LZMA2ChunkHeader(input)
        let data = input.extracting(header.headerSize..<min(input.byteCount, header.headerSize &+ header.packed))
        guard count >= 0, output.freeCapacity >= count, output.freeCapacity &- count >= Self.startSlack else { throw .insufficientCapacity }
        guard header.isLZMA else {
            output.append(copying: data.extracting(0..<min(count, data.byteCount)))
            return
        }
        guard data.byteCount >= 5 else { throw .insufficientData }
        let model = try LZMAModel(properties: header.properties(dictionarySize: dictionarySize))
        var registers = LZMARegisters()
        resetState(&registers, model)
        try output.withFreeCapacity { span, written throws(BytesError) in
            try span.withUnsafeMutableBytes { outputBuffer throws(BytesError) in
                try data.withUnsafeBytes { inputBuffer throws(BytesError) in
                    // Unsafe: the input's and output's base addresses, neither empty (checked above), and the range decoder's first five bytes (also). The loop
                    // checks every input byte against `end`, and every match against `limit`, which the output has room for.
                    let bytes = unsafe inputBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    guard unsafe bytes[0] == 0 else { throw .invalidValue }
                    let code = unsafe UInt32(bytes[1]) &<< 24 | UInt32(bytes[2]) &<< 16 | UInt32(bytes[3]) &<< 8 | UInt32(bytes[4])
                    let end = unsafe bytes + inputBuffer.count
                    var decoder = unsafe LZMARangeDecoder(range: 0xFFFF_FFFF, code: code, input: bytes + 5, end: end, probabilities: workspace.base, careful: true)
                    _ = try unsafe LZMALoop.careful(
                        &registers, &decoder, dictionary: outputBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        limit: min(header.unpacked, count &+ Self.startSlack), stop: min(header.unpacked, count), inputLimit: end, model: model, allowsEndMarker: false,
                        overrun: .invalidValue
                    )
                    // Past the input's end, the last symbol was made of nothing: one symbol, 273 bytes at most.
                    written = unsafe decoder.input > end ? max(0, registers.position &- Self.startSlack) : registers.position
                }
            }
        }
    }

    /// Decodes LZMA2 chunks from `input` into `output` from offset `start`.
    ///
    /// - Returns: The input consumed, through the end marker, and the output's new end.
    mutating func decodeLZMA2(
        _ input: RawSpan, output: UnsafeMutablePointer<UInt8>, start: Int, capacity: Int, dictionarySize: Int
    ) throws(BytesError) -> (consumed: Int, end: Int) {
        var registers = LZMARegisters()
        var model = LZMAModel(lc: 0, literalPositionMask: 0, positionMask: 0, dictionarySize: dictionarySize)
        var dictionaryStart = start
        var needsDictionaryReset = true
        var needsProperties = true
        var position = 0
        var end = start
        let count = input.byteCount

        // Chunk headers are checked loads; each chunk's data is passed on only after checking that the input holds
        // it, and its output that it fits.
        while true {
            guard position < count else { throw .insufficientData }
            let control = Byte(input.byte(at: position))
            if control == 0 {
                return (position &+ 1, end)
            }
            _ = try LZMA2ChunkHeader.headerSize(
                control: control, needsDictionaryReset: needsDictionaryReset, needsProperties: needsProperties
            )
            let header = try LZMA2ChunkHeader(input.extracting(droppingFirst: position))
            if header.resetsDictionary {
                needsProperties = true
                needsDictionaryReset = false
                dictionaryStart = end
                registers.position = 0
            }
            if header.isLZMA {
                let unpacked = header.unpacked
                let packed = header.packed
                if header.setsProperties {
                    model = try LZMAModel(properties: header.properties(dictionarySize: dictionarySize))
                    needsProperties = false
                    resetState(&registers, model)
                } else if header.resetsState {
                    resetState(&registers, model)
                }
                position &+= header.headerSize
                guard packed <= count &- position else { throw .insufficientData }
                guard unpacked <= capacity &- end else { throw .insufficientCapacity }
                try input.extracting(position..<(position &+ packed)).withUnsafeBytes { chunk throws(BytesError) in
                    // Unsafe: the chunk's base address (it isn't empty), and the dictionary's, whose room for
                    // `unpacked` more bytes was just checked.
                    try unsafe decodeChunk(
                        chunk.baseAddress!.assumingMemoryBound(to: UInt8.self), packed: packed, &registers, model: model,
                        dictionary: output + dictionaryStart, limit: registers.position &+ unpacked
                    )
                }
                position &+= packed
                end &+= unpacked
            } else {
                let size = header.unpacked
                position &+= header.headerSize
                guard size <= count &- position else { throw .insufficientData }
                guard size <= capacity &- end else { throw .insufficientCapacity }
                input.extracting(position..<(position &+ size)).withUnsafeBytes { chunk in
                    // Unsafe: a copy into the output, which has room for `size` more bytes (checked above).
                    unsafe UnsafeMutableRawPointer(output + end).copyMemory(from: chunk.baseAddress!, byteCount: size)
                }
                position &+= size
                end &+= size
                registers.position &+= size
            }
        }
    }

    /// Sets every probability to one half and the state and distances to their start.
    private func resetState(_ registers: inout LZMARegisters, _ model: LZMAModel) {
        // The workspace holds the probabilities for lc + lp <= 4 (LZMA2), and raw LZMA grows it first.
        LZMALoop.resetState(&registers, model, workspace: workspace)
    }

    /// Decodes one LZMA chunk of `packed` bytes into `dictionary` up to position `limit`: it must fill the
    /// chunk exactly, consume its input exactly, and leave the range decoder finished.
    private func decodeChunk(
        _ input: UnsafePointer<UInt8>, packed: Int, _ registers: inout LZMARegisters, model: LZMAModel,
        dictionary: UnsafeMutablePointer<UInt8>, limit: Int
    ) throws(BytesError) {
        // Unsafe and safe as `LZMALoop.decodeChunk`: the caller checked the input and output.
        try unsafe LZMALoop.decodeChunk(
            input, packed: packed, &registers, model: model, dictionary: dictionary, limit: limit, probabilities: workspace.base
        )
    }

    // MARK: Raw LZMA

    /// Decodes a raw LZMA (LZMA1) stream into `output`'s free capacity: the data of a `.lzma` file after its
    /// 13-byte header, or of a ZIP method-14 entry after its 9-byte one (`Decompressor` decodes them whole through
    /// this).
    ///
    /// - Parameters:
    ///   - input: The stream, starting with the range decoder's first byte. Bytes after its end are left alone.
    ///   - properties: lc, lp, pb, and the dictionary size, from the container.
    ///   - output: Where to append the decompressed bytes; it needs room for all of them.
    ///   - decodedSize: The decompressed size, if the container states it; the stream may then end with an end
    ///     marker or without one. With `nil`, it must end with an end marker.
    ///   - endsWithMarker: The stream ends with an end marker though `decodedSize` is stated (as `LZMADecoder`'s): it
    ///     decodes to the marker, and more than `decodedSize` bytes is ``BytesError/mismatch``.
    /// - Returns: The number of input bytes decoded.
    /// - Throws: ``BytesError/insufficientData`` if the input ends early; ``BytesError/insufficientCapacity`` if
    ///   the output doesn't fit; ``BytesError/mismatch`` for more than `decodedSize` bytes from a stream that
    ///   `endsWithMarker` (when they're within the output's room); ``BytesError/invalidValue`` for corrupt data, or an
    ///   end marker before `decodedSize` bytes (without `endsWithMarker`).
    package mutating func decompressAll(
        _ input: RawSpan, properties: LZMAProperties, into output: inout OutputRawSpan, decodedSize: Int? = nil,
        endsWithMarker: Bool = false
    ) throws(BytesError) -> Int {
        if let decodedSize, decodedSize < 0 { throw .invalidValue }
        let uncompressedSize = endsWithMarker ? nil : decodedSize
        let markerSize = endsWithMarker ? decodedSize : nil
        guard input.byteCount >= 5 else { throw .insufficientData }
        if let uncompressedSize {
            guard uncompressedSize <= output.freeCapacity else { throw .insufficientCapacity }
        }
        let model = LZMAModel(properties: properties)
        workspace.reserve(LZMAProbabilities.count(lc: properties.literalContextBits, lp: properties.literalPositionBits))
        return try output.withFreeCapacity { span, written throws(BytesError) -> Int in
            try span.withUnsafeMutableBytes { outputBuffer throws(BytesError) -> Int in
                try input.withUnsafeBytes { inputBuffer throws(BytesError) -> Int in
                    // Unsafe: base addresses of the buffers (a placeholder for an empty output, never written).
                    let result = try unsafe decodeLZMA(
                        inputBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self), count: inputBuffer.count,
                        output: (outputBuffer.baseAddress ?? UnsafeMutableRawPointer(bitPattern: 1)!).assumingMemoryBound(to: UInt8.self),
                        capacity: outputBuffer.count, model: model, uncompressedSize: uncompressedSize,
                        markerSize: markerSize
                    )
                    written = result.end
                    return result.consumed
                }
            }
        }
    }

    private func decodeLZMA(
        _ input: UnsafePointer<UInt8>, count: Int, output: UnsafeMutablePointer<UInt8>, capacity: Int, model: LZMAModel,
        uncompressedSize: Int?, markerSize: Int?
    ) throws(BytesError) -> (consumed: Int, end: Int) {
        var registers = LZMARegisters()
        resetState(&registers, model)
        // Unsafe: the first five bytes (the caller checked there are five), and the input's end.
        guard unsafe input[0] == 0 else { throw .invalidValue }
        let code = unsafe UInt32(input[1]) &<< 24 | UInt32(input[2]) &<< 16 | UInt32(input[3]) &<< 8 | UInt32(input[4])
        var decoder = unsafe LZMARangeDecoder(
            range: 0xFFFF_FFFF, code: code, input: input + 5, end: input + count, probabilities: workspace.base, careful: true
        )
        // Without an exact size, the output's room or a marker-ended stream's size ends it, whichever is first: past the
        // room, the output is too small; past the size, the stream is larger than its container states.
        let atMaximum = markerSize.map { $0 <= capacity } ?? false
        let full: BytesError = atMaximum ? .mismatch : .insufficientCapacity
        let limit = uncompressedSize ?? min(capacity, markerSize ?? capacity)
        let endMarker = try unsafe LZMALoop.decode(
            &registers, &decoder, dictionary: output, limit: limit, model: model, allowsEndMarker: true,
            overrun: uncompressedSize == nil ? full : .invalidValue
        )
        if unsafe decoder.input > decoder.end { throw .insufficientData }
        if !endMarker {
            guard registers.position == limit else { throw .insufficientData }
            if uncompressedSize == nil {
                // The output is full (or at the maximum): the end marker must be next, or the stream needs more room
                // (or more than it's allowed).
                do throws(BytesError) {
                    try LZMALoop.decodeEndMarker(&registers, &decoder, model: model)
                } catch {
                    throw unsafe decoder.input > decoder.end ? .insufficientData : full
                }
                if unsafe decoder.input > decoder.end { throw .insufficientData }
            } else if decoder.code != 0 {
                // The size is reached; the range decoder isn't finished, so an end marker must follow.
                try LZMALoop.decodeEndMarker(&registers, &decoder, model: model)
                if unsafe decoder.input > decoder.end { throw .insufficientData }
            }
        } else if let uncompressedSize, registers.position != uncompressedSize {
            throw .invalidValue
        }
        guard decoder.code == 0 else { throw .invalidValue }
        return unsafe (decoder.input - input, registers.position)
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension LZMA2Decoder: @unchecked Sendable {}

/// The decoder's probability model, allocated once, growing only for raw LZMA's larger literal contexts.
///
/// A ``StrideTable`` of groups of eight probabilities (16 bytes, a `SIMD8<UInt16>`; every model's count is a multiple
/// of 8, `LZMAProbabilities.count`), aligned by construction. A reset (every stream's start, every LZMA2 state reset)
/// stores a group at a time: 1,004 16-byte stores for lc 3 where filling `UInt16`s one at a time took 8,032
/// (RESULTS.md, 2026-11-23, stage 3); a new or grown model is filled the same way. The decoder reads and adapts single
/// probabilities through ``base``.
@safe @usableFromInline // Exported for clients' destroys, as `ZstdWorkspace`.
struct LZMAWorkspace: ~Copyable {
    /// The unit of the workspace's size, alignment, and resets.
    typealias Group = SIMD8<UInt16>

    private var table: StrideTable<Group>

    /// A workspace for at least `count` probabilities, each at its initial value.
    init(count: Int) {
        table = StrideTable(uninitializedGroups: StrideTable<Group>.groups(count))
        resetAll()
    }

    /// The probabilities.
    var base: UnsafeMutablePointer<UInt16> {
        // Unsafe: the table's entries. Safe: valid while the workspace lives and isn't grown (`reserve`), which no
        // caller does while it holds the pointer.
        unsafe table.base
    }

    /// Makes room for at least `count` probabilities, each at its initial value if it grows.
    mutating func reserve(_ count: Int) {
        let groups = StrideTable<Group>.groups(count)
        guard groups > table.groupCount else { return }
        table.reserve(groups: groups)
        resetAll()
    }

    /// Sets the first `count` probabilities (in whole groups) to one half, and the normalization threshold the
    /// decoder keeps in the padding before the literals (`LZMAProbabilities.topSlot`).
    ///
    /// - Precondition: The workspace holds `count` probabilities (``reserve(_:)``).
    func reset(_ count: Int) {
        table.fill(LZMAProbabilities.initial, groups: StrideTable<Group>.groups(count))
        // Unsafe: one store. Safe: the top slot is below every model's count, so within the groups just stored.
        unsafe base[LZMAProbabilities.topSlot] = LZMAProbabilities.topValue
    }

    /// Sets every probability the workspace holds to its initial value (a new or grown table's memory isn't).
    private func resetAll() {
        reset(table.count)
    }
}
