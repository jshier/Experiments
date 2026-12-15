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

    package init() {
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
                fork, of: path, input.extracting(..<packedCount), plainCount: plainCount, cipher: &cipher, crc: &crc, produced: &produced, body
            )
        } else if fork.method == .stored {
            guard fork.packedSize == fork.size else { throw .invalidHeader("sizes of stored '\(path)'") }
            var start = 0
            while start < fork.size {
                let piece = input.extracting(start..<min(fork.size, start + Self.pieceSize))
                crc.update(piece)
                try await body(piece)
                start += piece.byteCount
            }
            produced = fork.size
        } else {
            guard let format = DecompressionFormat.stuffIt(method: fork.method.number, decodedSize: fork.size) else {
                throw .unsupportedMethod(fork.method, path)
            }
            try rethrowing(as: { StuffItError.decoding($0, path) }) { () throws(BytesError) in try decompressor.reset(for: format) }
            var consumed = 0
            while true {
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
                if count > 0 {
                    // Unsafe: a view of the bytes just decoded. Safe: `count` bytes initialized; the view ends with the call.
                    let piece = unsafe buffer.bytes.extracting(..<count)
                    crc.update(piece)
                    try await body(piece)
                    produced += count
                }
                switch progress.status {
                case .finished: break
                case .needsOutput: continue
                case .needsInput: throw .truncated("the data of '\(path)'")
                }
                break
            }
        }
        guard produced == fork.size else { throw .decoding(.mismatch, path) }
        // Arsenic's stream checks its own CRC-32 (`.checksumMismatch`); its header's CRC-16 isn't one (XADMaster checks none).
        guard fork.method == .arsenic || crc.value == fork.crc else {
            throw .crcMismatch(path, expected: UInt32(fork.crc), actual: UInt32(crc.value))
        }
    }

    /// An encrypted fork: `input` deciphered a piece at a time into `plain` (the first `plainCount` bytes are the fork's
    /// compressed or stored bytes, the rest padding), then decoded or handed on. Bytes a decoder leaves unconsumed move
    /// to the front of `plain` before more are deciphered after them.
    nonisolated(nonsending) mutating func decodeEnciphered(
        _ fork: StuffItFork, of path: String, _ input: RawSpan, plainCount: Int, cipher: inout ForkCipher, crc: inout CRC16ARC,
        produced: inout Int, _ body: (RawSpan) async throws(StuffItError) -> Void
    ) async throws(StuffItError) {
        // Unsafe: the buffer's memory. Safe: freed once, in `deinit`; used only within this call.
        if unsafe plain == nil { unsafe plain = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.pieceSize, alignment: 16) }
        let plain = unsafe plain!
        let packedCount = input.byteCount, block = cipher.blockSize
        var held = 0, deciphered = 0
        /// Deciphers up to `room` more bytes after the `held` ones (whole blocks but at the end).
        func topUp(_ cipher: inout ForkCipher) {
            var take = min(plain.count - held, packedCount - deciphered)
            if deciphered + take < packedCount { take -= take % block }
            guard take > 0 else { return }
            let target = unsafe Self.region(plain, held..<(held + take))
            // Unsafe: the cipher's bytes copied into the buffer, deciphered there. Safe: `take` bytes fit past `held`.
            input.extracting(deciphered..<(deciphered + take)).withUnsafeBytes { unsafe target.copyMemory(from: $0) }
            unsafe cipher.apply(target)
            deciphered += take
            held += take
        }
        if fork.method == .stored {
            guard plainCount == fork.size else { throw .invalidHeader("sizes of stored '\(path)'") }
            while deciphered < packedCount {
                held = 0
                topUp(&cipher)
                let valid = Self.plainCount(held: held, deciphered: deciphered, plainCount: plainCount)
                // Only padding (a piece ending inside it: padding is 0–255, unchecked, as in XADMaster).
                guard valid > 0 else { continue }
                // Unsafe: a view of the bytes just deciphered. Safe: `valid` bytes initialized; the view ends with the call.
                let piece = unsafe plain.bytes.extracting(..<valid)
                crc.update(piece)
                try await body(piece)
                produced += valid
            }
            return
        }
        guard let format = DecompressionFormat.stuffIt(method: fork.method.number, decodedSize: fork.size) else {
            throw .unsupportedMethod(fork.method, path)
        }
        try rethrowing(as: { StuffItError.decoding($0, path) }) { () throws(BytesError) in try decompressor.reset(for: format) }
        while true {
            topUp(&cipher)
            let valid = Self.plainCount(held: held, deciphered: deciphered, plainCount: plainCount)
            let ends = deciphered == packedCount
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
                unsafe plain.baseAddress!.copyMemory(from: plain.baseAddress! + progress.consumed, byteCount: held - progress.consumed)
                held -= progress.consumed
            }
            if count > 0 {
                // Unsafe: a view of the bytes just decoded. Safe: `count` bytes initialized; the view ends with the call.
                let piece = unsafe buffer.bytes.extracting(..<count)
                crc.update(piece)
                try await body(piece)
                produced += count
            }
            switch progress.status {
            case .finished: return
            case .needsOutput: continue
            case .needsInput: guard !ends else { throw .truncated("the data of '\(path)'") }
            }
        }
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
        var cursor = BlockCursor()
        cursor.advance(0, in: blocks)
        // The coding's parameters, before its bytes.
        var parameters = InlineArray<3, UInt8>(repeating: 0)
        for index in 0..<Self.prefixCount(of: fork.method) {
            guard cursor.index < blocks.count else { throw .truncated("the data of '\(path)'") }
            parameters[index] = try rethrowing(as: { _ in StuffItError.truncated("the data of '\(path)'") }) { () throws(BytesError) in
                var reader = try AlignedBytesReader(bytes, atByteOffset: blocks[cursor.index].lowerBound + cursor.offset)
                return try reader.read(UInt8.self)
            }
            cursor.advance(1, in: blocks)
        }
        if fork.method == .deflateX, parameters[0] != 15 { throw .unsupportedMethod(fork.method, path) }
        if format == nil {
            // RC4 over the stored bytes (StuffIt X's "obscured": a one-byte key), from the stream's first byte.
            var rc4 = fork.method == .obscured ? RC4(key: [parameters[2]].span) : nil
            while position < stopsAt, cursor.index < blocks.count {
                let block = blocks[cursor.index]
                let from = block.lowerBound + cursor.offset
                var piece = bytes.extracting(from..<min(block.upperBound, from + Self.pieceSize, from + stopsAt - position))
                let count = piece.byteCount
                if rc4 != nil {
                    // Unsafe: the stored bytes copied into the buffer, deciphered there. Safe: at most `pieceSize` bytes,
                    // the buffer's size; the view of it ends with this iteration.
                    piece.withUnsafeBytes { unsafe buffer.copyMemory(from: $0) }
                    unsafe rc4!.apply(Self.region(buffer, 0..<count))
                    piece = unsafe buffer.bytes.extracting(..<count)
                }
                if checks { crc.update(piece) }
                let wanted = Self.overlap(start..<end, pieceAt: position, count: count)
                if !wanted.isEmpty { try await body(piece.extracting(wanted)) }
                position += count
                cursor.advance(count, in: blocks)
            }
            guard position == stopsAt else { throw .truncated("the data of '\(path)'") }
        } else if let format {
            // A unit a decoder left unfinished at a block's end goes on in the next block: those bytes and the next
            // block's first are given again from `carry` (rare: blocks are large and most decoders stage their input).
            var straddle = 0
            var finished = false
            // The last bytes decoded, in the buffer, and where they start in the stream.
            var last = 0..<0
            var lastStart = 0
            let file = ObjectIdentifier(archive.file)
            if let resume, resume.file == file, resume.stream == fork.stream, start >= resume.position - resume.leftover.count {
                position = resume.position
                crc = resume.crc
                cursor = resume.cursor
                straddle = resume.straddle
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
            decoding: while position < stopsAt, !finished {
                // Unsafe: an output span over the buffer. Safe: the buffer outlives it; it's finalized before the piece is read.
                var output = unsafe OutputRawSpan(buffer: buffer, initializedCount: 0)
                let progress: TransformProgress
                let inputCount: Int
                do throws(BytesError) {
                    if straddle > 0 {
                        staged.removeAll(keepingCapacity: true)
                        var reach = cursor
                        while reach.index < blocks.count, staged.count < straddle + 65536 {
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
                cursor.advance(progress.consumed, in: blocks)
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
                switch progress.status {
                case .finished:
                    finished = true
                    break decoding
                case .needsOutput: straddle = 0
                case .needsInput:
                    // `.finish` never asks for more; the bytes left over are a unit going on in the next block.
                    let left = inputCount - progress.consumed
                    guard left > 0 || count > 0 || progress.consumed > 0 else { throw .truncated("the data of '\(path)'") }
                    straddle = left
                }
            }
            guard position >= stopsAt else { throw .truncated("the data of '\(path)'") }
            if checks, position != stopsAt { throw .decoding(.mismatch, path) }
            if checks, let expected = stream.crc, crc.value != expected {
                throw .crcMismatch(path, expected: expected, actual: crc.value)
            }
            // The bytes decoded past this fork, for the next.
            let kept = (last.lowerBound + max(0, min(last.count, end - lastStart)))..<last.upperBound
            self.resume = Resume(
                file: file, stream: fork.stream, position: position, crc: crc, cursor: cursor, straddle: straddle, finished: finished,
                leftover: kept
            )
            return
        }
        if checks, let expected = stream.crc, crc.value != expected {
            throw .crcMismatch(path, expected: expected, actual: crc.value)
        }
    }

    /// The part of a piece of `count` bytes at `position` in the stream that falls in `wanted`, in the piece's offsets.
    @inline(__always)
    static func overlap(_ wanted: Range<Int>, pieceAt position: Int, count: Int) -> Range<Int> {
        let lower = max(wanted.lowerBound, position), upper = min(wanted.upperBound, position + count)
        return lower < upper ? (lower - position)..<(upper - position) : 0..<0
    }
}
