import Bytes
import BytesCompression
import Disk

/// Decodes forks a piece at a time into a buffer it owns, checking each one's size and CRC-16: one per worker, reused
/// for every fork (the decoder's memory and the buffer are made once). Safe to use: the buffer is its own, freed once, and
/// reached only through spans that end within `decode`.
@safe package struct ForkReader: ~Copyable {
    /// Each piece handed on: 1 MiB, as Disk's writers stage.
    static let pieceSize = 1 << 20

    var decompressor = Decompressor()
    let buffer: UnsafeMutableRawBufferPointer
    /// A StuffIt X unit going on across blocks: its bytes, then the next block's first (``decodeX(_:of:in:_:)``).
    var carry: [UInt8] = []
    /// Deciphered compressed bytes (encrypted forks), made for the first.
    var plain: UnsafeMutableRawBufferPointer?
    /// Where the last StuffIt X fork left its stream, if it was decoded, so a later fork of the stream goes on from
    /// there rather than decoding the stream again (a solid stream's forks one after another: linear, not quadratic).
    var resume: Resume?

    /// A compressed StuffIt X stream partly decoded: the decompressor's state, and the bytes past the last fork's end
    /// still in `buffer`.
    struct Resume {
        /// The archive's file and the stream.
        let file: ObjectIdentifier
        let stream: Int32
        /// Stream bytes decoded, and their CRC-32 (from the stream's first byte).
        var position: Int
        var crc: CRC32
        var cursor: BlockCursor
        /// A unit going on into the next block (``decodeX(_:of:in:_:)``'s `straddle`).
        var straddle: Int
        /// The decoder returned `.finished`.
        var finished: Bool
        /// The decoded bytes not yet handed on: `buffer[leftover]`, the stream's bytes before `position`.
        var leftover: Range<Int>
    }

    /// Keeps the fork's bytes asked for ahead of the decoder.
    var readAhead: MappedFile.ReadAhead

    /// - Parameter readsWhole: This reader and those beside it read every fork between them (small ones are read ahead too).
    package init(readsWhole: Bool = false) {
        readAhead = MappedFile.ReadAhead(readsWhole: readsWhole)
        // Unsafe: the buffer's memory. Safe: freed once, in `deinit`; used only through `output` spans below.
        unsafe buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.pieceSize, alignment: 16)
    }

    deinit {
        // Unsafe: frees the buffers. Safe: allocated here, no span over them outlives a `decode` call.
        unsafe buffer.deallocate()
        unsafe plain?.deallocate()
    }

    /// Decodes `fork` from the archive's bytes, handing `body` each piece in order, then checks the size and CRC.
    ///
    /// - Parameters:
    ///   - fork: The fork.
    ///   - path: The entry's path, for errors.
    ///   - archive: The archive.
    ///   - body: Takes each piece (at most ``pieceSize`` bytes).
    /// - Throws: ``StuffItError/encrypted(_:)``, ``StuffItError/unsupportedMethod(_:_:)``, ``StuffItError/truncated(_:)``
    ///   for compressed bytes past the archive's end or a stream ending early, ``StuffItError/decoding(_:_:)``,
    ///   ``StuffItError/crcMismatch(_:expected:actual:)``; what `body` throws.
    nonisolated(nonsending) mutating func decode(
        _ fork: StuffItFork, of path: String, in archive: StuffItArchive, password: [UInt8]? = nil,
        _ body: (RawSpan) async throws(StuffItError) -> Void
    ) async throws(StuffItError) {
        if fork.stream >= 0 {
            if fork.isEncrypted { throw .encrypted(path) }
            return try await decodeX(fork, of: path, in: archive, body)
        }
        // Any other use of the decompressor or the buffer ends a stream's resumption (`decodeX` takes it itself: no copy
        // in this frame).
        resume = nil
        let file = archive.file
        // The archive's end, not the mapping's: a wrapper's bytes after it (MacBinary's resource fork) aren't the fork's.
        guard fork.offset + fork.packedSize <= archive.range.upperBound else { throw .truncated("the data of '\(path)'") }
        let input = file.bytes.extracting(fork.offset..<(fork.offset + fork.packedSize))
        var crc = CRC16ARC()
        var produced = 0
        if fork.isEncrypted {
            var cipher = try archive.cipher(for: fork, password: password, path: path)
            // Classic: the key after the compressed bytes, whole 8-byte blocks, the last one padded.
            var packedCount = fork.packedSize, plainCount = fork.packedSize
            if archive.format == .classic {
                packedCount -= 16
                plainCount = packedCount - fork.padding
                guard packedCount % 8 == 0, plainCount >= 0 else { throw .invalidHeader("encryption of '\(path)'") }
            }
            try await decodeEnciphered(
                fork, of: path, file: file, input.extracting(..<packedCount), plainCount: plainCount, cipher: &cipher, crc: &crc, produced: &produced, body
            )
        } else if fork.method == .stored {
            guard fork.packedSize == fork.size else { throw .invalidHeader("sizes of stored '\(path)'") }
            var start = 0
            while start < fork.size {
                readAhead.advance(file, from: fork.offset + start, to: fork.offset + fork.size)
                let piece = input.extracting(start..<min(fork.size, start + Self.pieceSize))
                crc.update(piece)
                try await body(piece)
                start += piece.byteCount
            }
            produced = fork.size
        } else {
            guard let format = fork.decompression else {
                throw .unsupportedMethod(fork.method, path)
            }
            try rethrowing(as: { StuffItError.decoding($0, path) }) { () throws(BytesError) in try decompressor.reset(for: format) }
            var consumed = 0
            while true {
                readAhead.advance(file, from: fork.offset + consumed, to: fork.offset + fork.packedSize)
                let step = try decodeStep(input, consumed: &consumed, path: path)
                if step.count > 0 {
                    // Unsafe: a view of the bytes just decoded. Safe: `count` bytes initialized; the view ends with the call.
                    let piece = unsafe buffer.bytes.extracting(..<step.count)
                    crc.update(piece)
                    try await body(piece)
                    produced += step.count
                }
                if step.ends { break }
            }
        }
        guard produced == fork.size else { throw .decoding(.mismatch, path) }
        // Arsenic's stream checks its own CRC-32 (`.checksumMismatch`); its header's CRC-16 isn't one (XADMaster checks none).
        guard fork.method == .arsenic || crc.value == fork.crc else {
            throw .crcMismatch(path, expected: UInt32(fork.crc), actual: UInt32(crc.value))
        }
    }

    /// Decodes a Compact Pro file's forks from the archive's bytes, the resource fork first, handing `body` each piece in order, then checks
    /// the one CRC-32 the two have.
    ///
    /// - Parameters:
    ///   - resourceFork: Its resource fork, if it has one.
    ///   - dataFork: Its data fork.
    ///   - body: Takes each piece (at most ``pieceSize`` bytes) and which fork it's of.
    /// - Throws: As ``decode(_:of:in:password:_:)``, naming no entry.
    nonisolated(nonsending) mutating func decodeFile(
        resourceFork: StuffItFork?, dataFork: StuffItFork?, in archive: StuffItArchive,
        _ body: (StuffItFork.Kind, RawSpan) async throws(StuffItError) -> Void
    ) async throws(StuffItError) {
        resume = nil
        let file = archive.file
        var crc = CRC32()
        var kind = StuffItFork.Kind.resource
        while true {
            if let fork = kind == .resource ? resourceFork : dataFork {
                if fork.isEncrypted { throw .encrypted("") }
                if fork.isElsewhere { throw .otherVolume("") }
                var pass = try startPass(fork, in: archive)
                let input = file.bytes.extracting(fork.offset..<(fork.offset + fork.packedSize))
                while let count = try step(&pass, fork, input, of: file) {
                    // Unsafe: a view of the bytes just decoded. Safe: `count` bytes initialized; the view ends with the call.
                    let piece = unsafe buffer.bytes.extracting(..<count)
                    crc.update(piece)
                    try await body(kind, piece)
                }
            }
            if kind == .data { break }
            kind = .data
        }
        guard let expected = (dataFork ?? resourceFork)?.fileCRC, crc.value != expected else { return }
        throw Self.mismatch(resourceFork: resourceFork, dataFork: dataFork, expected: expected, actual: crc.value)
    }

    /// The error of a Compact Pro file whose CRC doesn't match: which of two forks is damaged can't be told.
    static func mismatch(resourceFork: StuffItFork?, dataFork: StuffItFork?, expected: UInt32, actual: UInt32) -> StuffItError {
        resourceFork != nil && (dataFork?.size ?? 0) > 0
            ? .sharedCRCMismatch("", expected: expected, actual: actual) : .crcMismatch("", expected: expected, actual: actual)
    }

    /// The CRC-32 of a Compact Pro fork's bytes, decoded for nothing else.
    mutating func checksum(of fork: StuffItFork, in archive: StuffItArchive) throws(StuffItError) -> UInt32 {
        if fork.isElsewhere { throw .otherVolume("") }
        let file = archive.file
        var crc = CRC32()
        var pass = try startPass(fork, in: archive)
        let input = file.bytes.extracting(fork.offset..<(fork.offset + fork.packedSize))
        while let count = try step(&pass, fork, input, of: file) {
            if Task.isCancelled { throw .cancelled }
            // Unsafe: a view of the bytes just decoded. Safe: `count` bytes initialized; the view ends with the call.
            crc.update(unsafe buffer.bytes.extracting(..<count))
        }
        return crc.value
    }

    /// Where the decoding of a Compact Pro fork is.
    struct Pass {
        var consumed = 0
        var hasEnded = false
    }

    /// Starts a Compact Pro fork's decoder.
    mutating func startPass(_ fork: StuffItFork, in archive: StuffItArchive) throws(StuffItError) -> Pass {
        guard fork.offset + fork.packedSize <= archive.range.upperBound else { throw .truncated("the data of ''") }
        guard let format = fork.decompression else { throw .unsupportedMethod(fork.method, "") }
        try rethrowing(as: { StuffItError.decoding($0, "") }) { () throws(BytesError) in try decompressor.reset(for: format) }
        return Pass()
    }

    /// Decodes more of a Compact Pro fork into ``buffer``: how much, or `nil` at its end. (Its size is its decoder's to check.)
    @inline(always)
    mutating func step(_ pass: inout Pass, _ fork: StuffItFork, _ input: RawSpan, of file: MappedFile) throws(StuffItError) -> Int? {
        while !pass.hasEnded {
            readAhead.advance(file, from: fork.offset + pass.consumed, to: fork.offset + fork.packedSize)
            let step = try decodeStep(input, consumed: &pass.consumed, path: "")
            pass.hasEnded = step.ends
            if step.count > 0 { return step.count }
        }
        return nil
    }

    /// An encrypted fork: `input` deciphered a piece at a time into `plain` (the first `plainCount` bytes are the fork's
    /// compressed or stored bytes, the rest padding), then decoded or handed on. Bytes a decoder leaves unconsumed move
    /// to the front of `plain` before more are deciphered after them.
    nonisolated(nonsending) mutating func decodeEnciphered(
        _ fork: StuffItFork, of path: String, file: MappedFile, _ input: RawSpan, plainCount: Int, cipher: inout ForkCipher,
        crc: inout CRC16ARC, produced: inout Int, _ body: (RawSpan) async throws(StuffItError) -> Void
    ) async throws(StuffItError) {
        // Unsafe: the reader's buffer for deciphered bytes. Safe: it outlives this call (freed in `deinit`); reached only
        // through the steps and the views below.
        let plain = unsafe plainBuffer()
        var state = Deciphering()
        if fork.method == .stored {
            guard plainCount == fork.size else { throw .invalidHeader("sizes of stored '\(path)'") }
            // Unsafe: the step deciphers into `plain`. Safe: it writes only within `plain` (`region` checks), past `held`.
            while let valid = unsafe Self.decipherStep(input, plainCount: plainCount, into: plain, state: &state, cipher: &cipher) {
                readAhead.advance(file, from: fork.offset + state.deciphered, to: fork.offset + input.byteCount)
                // Unsafe: a view of the bytes just deciphered. Safe: `valid` bytes initialized; the view ends with the call.
                let piece = unsafe plain.bytes.extracting(..<valid)
                crc.update(piece)
                try await body(piece)
                produced += valid
            }
            return
        }
        guard let format = fork.decompression else {
            throw .unsupportedMethod(fork.method, path)
        }
        try rethrowing(as: { StuffItError.decoding($0, path) }) { () throws(BytesError) in try decompressor.reset(for: format) }
        while true {
            readAhead.advance(file, from: fork.offset + state.deciphered, to: fork.offset + input.byteCount)
            // Unsafe: the step deciphers into `plain` and moves its unconsumed bytes. Safe: within `plain` (`region` checks;
            // the move is `held - consumed` bytes, consumed ≤ valid ≤ held).
            let step = try unsafe decipheredStep(input, plainCount: plainCount, plain: plain, state: &state, cipher: &cipher, path: path)
            if step.count > 0 {
                // Unsafe: a view of the bytes just decoded. Safe: `count` bytes initialized; the view ends with the call.
                let piece = unsafe buffer.bytes.extracting(..<step.count)
                crc.update(piece)
                try await body(piece)
                produced += step.count
            }
            if step.ends { return }
        }
    }

    // MARK: Steps

    // One buffer of a fork's decoding at a time, shared by the async readers above (extraction, `verify`,
    // `contents(of:fork:)`) and the synchronous contents read (`Contents.swift`): each caller hands on the bytes and
    // loops. Inlined, so a caller's loop is the one it had.

    /// What a step decoded into ``buffer`` (its first `count` bytes), and whether the fork or stream ended.
    struct Step {
        var count: Int
        var ends: Bool
    }

    /// One call of the decompressor on a compressed fork's bytes from `consumed` (all of them, ending there).
    ///
    /// - Throws: ``StuffItError/truncated(_:)``, ``StuffItError/decoding(_:_:)`` (Arsenic's own checksum failing:
    ///   `.decoding(.checksumMismatch, path)`).
    @inline(always)
    mutating func decodeStep(_ input: RawSpan, consumed: inout Int, path: String) throws(StuffItError) -> Step {
        // Unsafe: an output span over the buffer. Safe: the buffer outlives it; it's finalized before the piece is read.
        var output = unsafe OutputRawSpan(buffer: buffer, initializedCount: 0)
        let progress: TransformProgress
        do throws(BytesError) {
            progress = try decompressor.transform(input.extracting(consumed...), into: &output, flush: .finish)
        } catch {
            throw error == .insufficientData ? .truncated("the data of '\(path)'") : .decoding(error, path)
        }
        // Unsafe: ends the span's use of the buffer. Safe: the span was made over it above.
        let count = unsafe output.finalize(for: buffer)
        consumed += progress.consumed
        switch progress.status {
        case .finished: return Step(count: count, ends: true)
        case .needsOutput: return Step(count: count, ends: false)
        // Defensive: under `.finish` a decoder's contract is to throw `.insufficientData`, never to ask for more.
        case .needsInput: throw .truncated("the data of '\(path)'")
        }
    }

    /// The buffer for deciphered compressed bytes (encrypted forks), made for the first.
    mutating func plainBuffer() -> UnsafeMutableRawBufferPointer {
        // Unsafe: the buffer's memory. Safe: freed once, in `deinit`; used only within a fork's read.
        if unsafe plain == nil { unsafe plain = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.pieceSize, alignment: 16) }
        return unsafe plain!
    }

    /// Where an encrypted fork's deciphering is: bytes deciphered, and those held at the plain buffer's front.
    struct Deciphering {
        var held = 0
        var deciphered = 0
    }

    /// Deciphers more of `input` after the `held` bytes at the front of `plain` (whole blocks but at the end).
    @inline(always)
    static func topUp(_ input: RawSpan, into plain: UnsafeMutableRawBufferPointer, state: inout Deciphering, cipher: inout ForkCipher) {
        let packedCount = input.byteCount
        var take = min(plain.count - state.held, packedCount - state.deciphered)
        if state.deciphered + take < packedCount { take -= take % cipher.blockSize }
        guard take > 0 else { return }
        // Unsafe: a part of the buffer. Safe: `region` checks it lies within `plain` in every build.
        let target = unsafe Self.region(plain, state.held..<(state.held + take))
        // Unsafe: the cipher's bytes copied into the buffer, deciphered there. Safe: `take` bytes fit past `held`.
        input.extracting(state.deciphered..<(state.deciphered + take)).withUnsafeBytes { unsafe target.copyMemory(from: $0) }
        unsafe cipher.apply(target)
        state.deciphered += take
        state.held += take
    }

    /// An encrypted stored fork's next deciphered bytes at the front of `plain`: how many are the fork's, or `nil` at
    /// its end. A piece holding only padding (one ending inside it: padding is 0–255, unchecked, as in XADMaster) is
    /// passed over.
    @inline(always)
    static func decipherStep(
        _ input: RawSpan, plainCount: Int, into plain: UnsafeMutableRawBufferPointer, state: inout Deciphering, cipher: inout ForkCipher
    ) -> Int? {
        while state.deciphered < input.byteCount {
            state.held = 0
            // Unsafe: deciphers into `plain`. Safe: past `held` (0 here), within `plain` (`region` checks).
            unsafe topUp(input, into: plain, state: &state, cipher: &cipher)
            let valid = Self.plainCount(held: state.held, deciphered: state.deciphered, plainCount: plainCount)
            if valid > 0 { return valid }
        }
        return nil
    }

    /// One call of the decompressor on an encrypted compressed fork: more of `input` deciphered into `plain`, decoded
    /// from there (bytes the decoder leaves, and any padding after them, move to the front first).
    ///
    /// - Throws: As ``decodeStep(_:consumed:path:)``.
    @inline(always)
    mutating func decipheredStep(
        _ input: RawSpan, plainCount: Int, plain: UnsafeMutableRawBufferPointer, state: inout Deciphering, cipher: inout ForkCipher, path: String
    ) throws(StuffItError) -> Step {
        // Unsafe: deciphers into `plain`. Safe: past the `held` bytes, within `plain` (`region` checks).
        unsafe Self.topUp(input, into: plain, state: &state, cipher: &cipher)
        let valid = Self.plainCount(held: state.held, deciphered: state.deciphered, plainCount: plainCount)
        let ends = state.deciphered == input.byteCount
        // Unsafe: an output span over the buffer. Safe: the buffer outlives it; it's finalized before the piece is read.
        var output = unsafe OutputRawSpan(buffer: buffer, initializedCount: 0)
        let progress: TransformProgress
        do throws(BytesError) {
            // Unsafe: the deciphered bytes. Safe: `valid` bytes initialized; the view ends with the call.
            let given = unsafe plain.bytes.extracting(..<valid)
            progress = try decompressor.transform(given, into: &output, flush: ends ? .finish : .none)
        } catch {
            throw error == .insufficientData ? .truncated("the data of '\(path)'") : .decoding(error, path)
        }
        // Unsafe: ends the span's use of the buffer. Safe: the span was made over it above.
        let count = unsafe output.finalize(for: buffer)
        // What's left (and any padding after it) to the front.
        if progress.consumed > 0 {
            // Unsafe: moves the unconsumed bytes within the buffer. Safe: both ranges within `held`.
            unsafe plain.baseAddress!.copyMemory(from: plain.baseAddress! + progress.consumed, byteCount: state.held - progress.consumed)
            state.held -= progress.consumed
        }
        switch progress.status {
        case .finished: return Step(count: count, ends: true)
        case .needsOutput: return Step(count: count, ends: false)
        case .needsInput:
            // Defensive past the end (`.finish`): a decoder throws `.insufficientData` there rather than asking for more.
            guard !ends else { throw .truncated("the data of '\(path)'") }
            return Step(count: count, ends: false)
        }
    }

    /// An "obscured" StuffIt X stream's RC4, keyed by its one-byte key (the third parameter byte); `nil` for other
    /// methods. The key is an inline array's: no allocation per fork.
    static func obscuredCipher(method: StuffItMethod, parameters: InlineArray<3, UInt8>) -> RC4? {
        guard method == .obscured else { return nil }
        let key = InlineArray<1, UInt8>(repeating: parameters[2])
        return RC4(key: key.span)
    }

    /// A StuffIt X stream's coding parameters (the bytes before its coded ones) and where its coded bytes start.
    ///
    /// - Throws: ``StuffItError/truncated(_:)``; ``StuffItError/unsupportedMethod(_:_:)`` for a Deflate window other
    ///   than 15.
    @inline(always)
    static func streamStart(
        of stream: StuffItX.Stream, method: StuffItMethod, in bytes: RawSpan, path: String
    ) throws(StuffItError) -> (parameters: InlineArray<3, UInt8>, cursor: BlockCursor) {
        let blocks = stream.blocks
        var cursor = BlockCursor()
        cursor.advance(0, in: blocks)
        var parameters = InlineArray<3, UInt8>(repeating: 0)
        for index in 0..<Self.prefixCount(of: method) {
            guard cursor.index < blocks.count else { throw .truncated("the data of '\(path)'") }
            parameters[index] = try rethrowing(as: { _ in StuffItError.truncated("the data of '\(path)'") }) { () throws(BytesError) in
                var reader = try AlignedBytesReader(bytes, atByteOffset: blocks[cursor.index].lowerBound + cursor.offset)
                return try reader.read(UInt8.self)
            }
            cursor.advance(1, in: blocks)
        }
        if method == .deflateX, parameters[0] != 15 { throw .unsupportedMethod(method, path) }
        return (parameters, cursor)
    }

    /// Where a compressed StuffIt X stream's decoding is in its blocks: the cursor, and a unit a decoder left
    /// unfinished at a block's end (`straddle` bytes, given again from `carry` with the next block's first: rare,
    /// blocks are large and most decoders stage their input).
    struct StreamPosition {
        var cursor: BlockCursor
        var straddle = 0
    }

    /// One call of the decompressor on a compressed StuffIt X stream; `staged` is the carry's storage (``carry``,
    /// moved out while it's input).
    ///
    /// - Throws: ``StuffItError/truncated(_:)``, ``StuffItError/decoding(_:_:)``.
    @inline(always)
    mutating func streamStep(
        _ bytes: RawSpan, blocks: [Range<Int>], at position: inout StreamPosition, staged: inout [UInt8], path: String
    ) throws(StuffItError) -> Step {
        // Unsafe: an output span over the buffer. Safe: the buffer outlives it; it's finalized before the piece is read.
        var output = unsafe OutputRawSpan(buffer: buffer, initializedCount: 0)
        let progress: TransformProgress
        let inputCount: Int
        let cursor = position.cursor
        do throws(BytesError) {
            if position.straddle > 0 {
                staged.removeAll(keepingCapacity: true)
                var reach = cursor
                while reach.index < blocks.count, staged.count < position.straddle + 65536 {
                    let block = blocks[reach.index]
                    let piece = bytes.extracting((block.lowerBound + reach.offset)..<block.upperBound)
                    // Unsafe: the bytes copied. Safe: read during the call.
                    piece.withUnsafeBytes { unsafe staged.append(contentsOf: $0) }
                    reach.advance(piece.byteCount, in: blocks)
                }
                inputCount = staged.count
                let ends = reach.index >= blocks.count
                progress = try decompressor.transform(staged.span.bytes, into: &output, flush: ends ? .finish : .none)
            } else if cursor.index < blocks.count {
                let block = blocks[cursor.index]
                let input = bytes.extracting((block.lowerBound + cursor.offset)..<block.upperBound)
                inputCount = input.byteCount
                progress = try decompressor.transform(input, into: &output, flush: cursor.index == blocks.count - 1 ? .finish : .none)
            } else {
                inputCount = 0
                progress = try decompressor.transform(bytes.extracting(0..<0), into: &output, flush: .finish)
            }
        } catch {
            throw error == .insufficientData ? .truncated("the data of '\(path)'") : .decoding(error, path)
        }
        // Unsafe: ends the span's use of the buffer. Safe: the span was made over it above.
        let count = unsafe output.finalize(for: buffer)
        position.cursor.advance(progress.consumed, in: blocks)
        switch progress.status {
        case .finished: return Step(count: count, ends: true)
        case .needsOutput: position.straddle = 0
        case .needsInput:
            // `.finish` never asks for more (a decoder throws `.insufficientData` instead: the throw below is defensive); the
            // bytes left over are a unit going on in the next block.
            let left = inputCount - progress.consumed
            guard left > 0 || count > 0 || progress.consumed > 0 else { throw .truncated("the data of '\(path)'") }
            position.straddle = left
        }
        return Step(count: count, ends: false)
    }

    /// A stored StuffIt X stream's next piece, at most `limit` bytes and ``pieceSize``, within one block: where it
    /// starts in the mapping and its size, `nil` past the last block. With `rc4` (an "obscured" stream), the piece is
    /// copied into ``buffer`` and deciphered there: its bytes are the buffer's first `count`.
    @inline(always)
    mutating func storedStreamStep(_ bytes: RawSpan, blocks: [Range<Int>], cursor: inout BlockCursor, limit: Int, rc4: inout RC4?) -> (
        start: Int, count: Int
    )? {
        guard cursor.index < blocks.count else { return nil }
        let block = blocks[cursor.index]
        let from = block.lowerBound + cursor.offset
        let piece = bytes.extracting(from..<min(block.upperBound, from + Self.pieceSize, from + limit))
        let count = piece.byteCount
        if rc4 != nil {
            // Unsafe: the stored bytes copied into the buffer, deciphered there. Safe: at most `pieceSize` bytes, the
            // buffer's size.
            piece.withUnsafeBytes { unsafe buffer.copyMemory(from: $0) }
            unsafe rc4!.apply(Self.region(buffer, 0..<count))
        }
        cursor.advance(count, in: blocks)
        return (from, count)
    }

    /// `range` of one of the reader's buffers, checked in every build (a buffer pointer's slice is checked only in debug
    /// builds); the reading views are spans' `extracting`, checked the same way.
    @inline(__always)
    static func region(_ buffer: UnsafeMutableRawBufferPointer, _ range: Range<Int>) -> UnsafeMutableRawBufferPointer {
        precondition(range.lowerBound >= 0 && range.upperBound <= buffer.count, "A region past the reader's buffer")
        // Unsafe: a part of the buffer, rebased. Safe: inside it (checked above).
        return unsafe UnsafeMutableRawBufferPointer(rebasing: buffer[range])
    }

    /// How many of the `held` bytes at the buffer's front are the fork's, not padding: they're the stream's bytes
    /// `deciphered - held ..< deciphered`, and the fork's end at `plainCount`. Never negative: a piece can end inside
    /// the padding (more than a block of it), and the next then holds none of the fork's bytes.
    static func plainCount(held: Int, deciphered: Int, plainCount: Int) -> Int {
        max(0, min(deciphered, plainCount) - (deciphered - held))
    }

    /// The decoder a StuffIt X stream needs, or `nil` for a stored one.
    ///
    /// - Throws: ``StuffItError/unsupportedMethod(_:_:)`` for a method or preprocessing without a decoder (a
    ///   preprocessed stream names its filter, ``StuffItMethod/preprocessing(_:)``).
    static func format(of stream: StuffItX.Stream, method: StuffItMethod, path: String) throws(StuffItError) -> DecompressionFormat? {
        guard stream.preprocessing < 0 else { throw .unsupportedMethod(.preprocessing(stream.preprocessing), path) }
        switch method {
        case .storedX, .obscured: return nil
        case .deflateX: return .stuffIt(.deflate)
        default:
            guard let coding = StuffItX.coding(of: method) else { throw .unsupportedMethod(method, path) }
            return .stuffIt(coding, decodedSize: stream.size)
        }
    }

    /// The bytes a StuffIt X stream's coding reads before its coded bytes (XADMaster's `HandleForElement`): Deflate's
    /// window size (15, the only one written), RC4's 2 bytes and key. Brimstone's and Darkhorse's are their decoders'.
    static func prefixCount(of method: StuffItMethod) -> Int {
        switch method {
        case .deflateX: 1
        case .obscured: 3
        default: 0
        }
    }

    /// Where a stream's next byte is: block `index`, `offset` bytes in (past the last block: the end).
    struct BlockCursor {
        var index = 0
        var offset = 0

        /// Moves `count` bytes on, past empty and finished blocks.
        mutating func advance(_ count: Int, in blocks: [Range<Int>]) {
            var left = count
            while index < blocks.count {
                let take = min(left, blocks[index].count - offset)
                offset += take
                left -= take
                guard offset == blocks[index].count else { break }
                index += 1
                offset = 0
            }
        }
    }

    /// A StuffIt X fork: its stream decoded from the start (or, compressed, from where `resume` left it when that's at
    /// or before the fork), the bytes before the fork dropped, the fork's handed on; a fork reaching the stream's end
    /// checks the stream's CRC-32 (a fork before the end, as unar reads it, isn't checked).
    nonisolated(nonsending) mutating func decodeX(
        _ fork: StuffItFork, of path: String, in archive: StuffItArchive, _ body: (RawSpan) async throws(StuffItError) -> Void
    ) async throws(StuffItError) {
        // Taken: any failure below leaves none; success sets it again.
        let resume = resume
        self.resume = nil
        let stream = archive.streams[Int(fork.stream)]
        let format = try Self.format(of: stream, method: fork.method, path: path)
        let start = fork.offset, end = fork.offset + fork.size
        // The CRC covers the stream: checked when this fork ends it, from its first byte.
        let checks = end == stream.size && stream.crc != nil
        let stopsAt = checks ? stream.size : end
        var crc = CRC32()
        var position = 0
        let bytes = archive.file.bytes
        let blocks = stream.blocks
        // The coding's parameters, before its bytes.
        let (parameters, startCursor) = try Self.streamStart(of: stream, method: fork.method, in: bytes, path: path)
        var cursor = startCursor
        if format == nil {
            // RC4 over the stored bytes (StuffIt X's "obscured": a one-byte key), from the stream's first byte.
            var rc4 = Self.obscuredCipher(method: fork.method, parameters: parameters)
            readOn(archive.file, blocks: blocks, at: cursor)
            while position < stopsAt, let from = storedStreamStep(bytes, blocks: blocks, cursor: &cursor, limit: stopsAt - position, rc4: &rc4) {
                readOn(archive.file, blocks: blocks, at: cursor)
                let count = from.count
                // Unsafe: the bytes the step deciphered into the buffer. Safe: `count` bytes initialized; the view ends
                // with this iteration.
                let piece = rc4 == nil ? bytes.extracting(from.start..<(from.start + count)) : unsafe buffer.bytes.extracting(..<count)
                if checks { crc.update(piece) }
                let wanted = Self.overlap(start..<end, pieceAt: position, count: count)
                if !wanted.isEmpty { try await body(piece.extracting(wanted)) }
                position += count
            }
            guard position == stopsAt else { throw .truncated("the data of '\(path)'") }
        } else if let format {
            var at = StreamPosition(cursor: cursor)
            var finished = false
            // The last bytes decoded, in the buffer, and where they start in the stream.
            var last = 0..<0
            var lastStart = 0
            let file = ObjectIdentifier(archive.file)
            if let resume, resume.file == file, resume.stream == fork.stream, start >= resume.position - resume.leftover.count {
                position = resume.position
                crc = resume.crc
                at = StreamPosition(cursor: resume.cursor, straddle: resume.straddle)
                finished = resume.finished
                last = resume.leftover
                lastStart = position - last.count
                // Unsafe: a view of bytes decoded for the last fork. Safe: initialized then, untouched since (any other use
                // of the buffer clears `resume`); the view ends with the call.
                let piece = unsafe buffer.bytes.extracting(last)
                let wanted = Self.overlap(start..<end, pieceAt: lastStart, count: piece.byteCount)
                if !wanted.isEmpty { try await body(piece.extracting(wanted)) }
            } else {
                try rethrowing(as: { StuffItError.decoding($0, path) }) { () throws(BytesError) in try decompressor.reset(for: format) }
            }
            // The carry's storage, moved here while it's input (a span of `self.carry` couldn't outlive its access).
            var staged: [UInt8] = []
            defer { swap(&staged, &carry) }
            swap(&staged, &carry)
            while position < stopsAt, !finished {
                readOn(archive.file, blocks: blocks, at: at.cursor)
                let step = try streamStep(bytes, blocks: blocks, at: &at, staged: &staged, path: path)
                let count = step.count
                if count > 0 {
                    // Unsafe: a view of the bytes just decoded. Safe: `count` bytes initialized; the view ends with the call.
                    let piece = unsafe buffer.bytes.extracting(..<count)
                    // The CRC over every byte of the stream (bytes past its size are a mismatch, below), so a later fork
                    // can go on with it.
                    if stream.crc != nil { crc.update(piece.extracting(..<max(0, min(count, stream.size - position)))) }
                    let wanted = Self.overlap(start..<end, pieceAt: position, count: count)
                    if !wanted.isEmpty { try await body(piece.extracting(wanted)) }
                    last = 0..<count
                    lastStart = position
                    position += count
                }
                finished = step.ends
            }
            guard position >= stopsAt else { throw .truncated("the data of '\(path)'") }
            if checks, position != stopsAt { throw .decoding(.mismatch, path) }
            if checks, let expected = stream.crc, crc.value != expected {
                throw .crcMismatch(path, expected: expected, actual: crc.value)
            }
            // The bytes decoded past this fork, for the next.
            let kept = (last.lowerBound + max(0, min(last.count, end - lastStart)))..<last.upperBound
            self.resume = Resume(
                file: file, stream: fork.stream, position: position, crc: crc, cursor: at.cursor, straddle: at.straddle, finished: finished,
                leftover: kept
            )
            return
        }
        if checks, let expected = stream.crc, crc.value != expected {
            throw .crcMismatch(path, expected: expected, actual: crc.value)
        }
    }

    /// Asks for a StuffIt X stream's bytes ahead of `cursor`: its blocks, which follow one another in the file, to the last.
    @inline(__always)
    mutating func readOn(_ file: MappedFile, blocks: [Range<Int>], at cursor: BlockCursor) {
        guard cursor.index < blocks.count else { return }
        let position = blocks[cursor.index].lowerBound + cursor.offset
        readAhead.advance(file, from: position, to: max(position, blocks[blocks.count - 1].upperBound))
    }

    /// The part of a piece of `count` bytes at `position` in the stream that falls in `wanted`, in the piece's offsets.
    @inline(__always)
    static func overlap(_ wanted: Range<Int>, pieceAt position: Int, count: Int) -> Range<Int> {
        let lower = max(wanted.lowerBound, position), upper = min(wanted.upperBound, position + count)
        return lower < upper ? (lower - position)..<(upper - position) : 0..<0
    }
}
