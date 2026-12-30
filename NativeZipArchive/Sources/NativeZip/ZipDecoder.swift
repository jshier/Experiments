internal import Bytes
internal import BytesAsync
internal import BytesCompression
internal import BytesCrypto
import Disk
import Synchronization

/// Reusable decompression state: a decoder for every supported method plus output buffers.
///
/// Create one per worker and pass it to ``ZipArchive/contents(of:using:password:_:)-77zt7``. Every method decodes with
/// `BytesCompression`, in Swift: PKZIP 1's methods, DEFLATE and Deflate64, bzip2, LZMA, PPMd, xz, and Zstandard, a chunk at a time
/// by its `ChunkedDecompressor` (one `Decompressor` and two output buffers). Its buffers and each method's state are allocated
/// once (a method's on the first entry that needs it), so steady-state decoding performs no allocations. Encrypted
/// entries are decrypted in pieces into the chunked decompressor's staged input as it takes them: no entry is held
/// whole in memory. What's ZIP's stays here: the methods (``ZipArchive/Method``, mapped to BytesCompression's formats,
/// LZMA's 9-byte header and PPMd's 2-byte one included), decryption, the LZMA end marker's size limit, and the errors. It's `~Copyable`
/// because it uniquely owns its buffers.
@safe
public struct ZipDecoder: ~Copyable {
    /// The chunk pump: every method's decoder, two output buffers, and the staged input for encrypted entries (made on
    /// the first one, so decoders that never see one (a worker per core, verifying) don't allocate it). LZMA's and xz's
    /// window (one, shared) grows to the largest dictionary they've needed (no larger than an entry).
    private var chunks = ChunkedDecompressor()
    /// The current encrypted entry's decryption, and its payload (in the mapped file), which it reads.
    private var decryptor: PayloadDecryptor?
    private var payload = unsafe UnsafeRawBufferPointer(start: nil, count: 0)
    /// The current entry's payload when parts of a split archive cut it (``payload`` is then empty): it goes through the
    /// staged input as an encrypted one does, a part's bytes at a time. How far it's been taken, unless it's encrypted
    /// (``decryptor`` then knows); and room for a piece the cut goes through.
    private var cut: CutPayload?
    private var cutPosition = 0
    private var cutScratch: RawStorage?
    /// For an LZMA entry whose flags say it ends with an end marker: its recorded size (the decoder stops at the first
    /// byte past it with `mismatch`, which is reported as ``ZipError/sizeMismatch(_:expected:actual:)``). `nil`
    /// otherwise.
    private var lzmaMarkerSize: UInt64?
    /// The memory of the current entry's PPMd model if it's more than a decoder should keep: what decoding it takes from the extraction's budget
    /// where decoders run beside each other, and ``releaseModel()`` frees. 0 for every other entry.
    private(set) var modelMemory = 0
    /// Whether the entry is one of PKZIP 1's methods, whose chunks are looked at first (``checked(_:finished:into:name:)``), and
    /// what's needed to decode it again if it may have PKZIP 1.01's lengths.
    private var isPKZIP = false
    private var imploded: ImplodedEntry?
    /// The entry ``nextChunk(into:)`` hands out: its name (for errors), and whether it's a stored entry being decrypted.
    private var entryName = ZipEntry.Name("")
    private var decryptsStored = false
    /// Keeps the entry's payload asked for ahead of where it's read. The file is held only for a payload that has to ask
    /// again: a retain an entry is a count every worker writes.
    private var readAhead = MappedFile.ReadAhead()
    /// Where the payload ends in ``readAhead``'s file (or in the split archive); 0 when there's nothing more to ask for.
    private var payloadEnd = 0
    /// Whether this decoder and those beside it read every entry of the archive between them
    /// (`MappedFile.ReadAhead.readsWhole`).
    @usableFromInline var readsWhole = false
    /// The password of entries read without one given: what an extraction or a check keeps for all of its entries, cleared when the last
    /// who has it goes. (A `String` can't be.)
    var keptPassword: SecretBytes?
    /// The decoded bytes of entries begun with this that ``DecodingShares`` hasn't been told of.
    var begunWork: UInt64 = 0
    /// Whether it holds an entry's keys: only between an entry's start and its end (for tests).
    package var holdsKeys: Bool { decryptor != nil }

    /// Creates a decoder and allocates its buffers (about 2 MB; the second buffer's pages are touched only by
    /// pipelined extraction).
    public init() {}

    /// Inflates a complete raw-DEFLATE `payload`, calling `body` with each chunk of output.
    ///
    /// The chunks borrow the decoder's buffer and are valid only during each call to `body`.
    ///
    /// - Parameters:
    ///   - payload: The compressed stream.
    ///   - path: The entry's name, for errors.
    ///   - body: Called with each non-empty chunk, in order.
    /// - Throws: ``ZipError/decoding(_:_:)`` for invalid or truncated data; whatever `body` throws.
    mutating func inflate(_ payload: RawSpan, path: String, _ body: (RawSpan) throws(ZipError) -> Void) throws(ZipError) {
        try payload.withUnsafeBytes { input throws(ZipError) in
            try unsafe begin(input, method: ZipArchive.Method.deflated, size: nil, flags: 0, name: ZipEntry.Name(path))
            try run(name: ZipEntry.Name(path), body)
        }
    }

    /// Decompresses a bare `payload` with `method`'s decoder, calling `chunk` with each piece of output (at most
    /// about 1 MB), and checks that the output is `uncompressedSize` bytes: what reading an unencrypted entry does,
    /// without an archive or a CRC-32. For tests of each method's decoding, whatever decodes it.
    ///
    /// The pieces borrow the decoder's buffer and are valid only during each call to `chunk`.
    ///
    /// - Parameters:
    ///   - payload: The compressed stream, as a zip entry stores it (LZMA's with its 4-byte zip header and
    ///     properties).
    ///   - method: The zip method (``ZipArchive/Method``); not ``ZipArchive/Method/stored``.
    ///   - uncompressedSize: The entry's recorded size.
    ///   - hasEndMarker: For LZMA, general-purpose flag bit 1: the stream ends with an end marker.
    ///   - chunk: Called with each non-empty piece, in order.
    /// - Throws: ``ZipError/unsupportedMethod(_:_:)`` for a method (or LZMA properties) that can't be read;
    ///   ``ZipError/decoding(_:_:)`` for invalid or truncated data; ``ZipError/sizeMismatch(_:expected:actual:)`` for
    ///   output that isn't `uncompressedSize` bytes; whatever `chunk` throws.
    public mutating func decodePayload(
        _ payload: RawSpan, method: UInt16, uncompressedSize: UInt64, hasEndMarker: Bool = false,
        _ chunk: (RawSpan) throws(ZipError) -> Void
    ) throws(ZipError) {
        let path = "payload"
        var written: UInt64 = 0
        try payload.withUnsafeBytes { input throws(ZipError) in
            try unsafe begin(input, method: method, size: uncompressedSize, flags: hasEndMarker ? 1 << UInt16(ZipFlags.lzmaEndMarker.bit) : 0, name: ZipEntry.Name(path))
            try run(name: ZipEntry.Name(path)) { piece throws(ZipError) in
                written += UInt64(piece.byteCount)
                guard written <= uncompressedSize else {
                    throw .sizeMismatch(path, expected: uncompressedSize, actual: written)
                }
                try chunk(piece)
            }
        }
        guard written == uncompressedSize else { throw .sizeMismatch(path, expected: uncompressedSize, actual: written) }
    }

    /// Decrypts (if needed) and decompresses an entry's `payload`, calling `body` with each chunk of output.
    ///
    /// The chunks borrow the decoder's buffers and are valid only during each call to `body`. A stored entry
    /// arrives here only when it's encrypted: its plaintext is one chunk.
    ///
    /// - Parameters:
    ///   - file: The archive.
    ///   - range: The entry's payload in it, as stored.
    ///   - entry: The entry.
    ///   - password: The password for an encrypted entry.
    ///   - body: Called with each non-empty chunk, in order.
    /// - Throws: The errors of ``beginEntry(of:_:entry:password:)`` and ``nextChunk(into:)``; whatever `body` throws.
    @usableFromInline
    mutating func decode(
        of file: MappedFile, _ range: Range<Int>, entry: ZipEntry, password: String?, _ body: (RawSpan) throws(ZipError) -> Void
    ) throws(ZipError) {
        defer { endDecryption() }
        let input = try unsafe prepareInput(of: file, range, entry: entry, password: password)
        if entry.method == ZipArchive.Method.stored {
            if decryptor != nil {
                // Decrypted straight into the output buffer, a chunk at a time.
                while decryptor?.isFinished == false {
                    // Unsafe: a span over the decoder's buffer. Safe: as for decoded chunks, valid for the call.
                    let chunk = unsafe decryptStored(into: 0)
                    try body(unsafe RawSpan(_unsafeBytes: chunk.bytes))
                }
            } else if unsafe !input.isEmpty {
                // Unsafe: a span over the payload. Safe: it's in the mapping, which the caller's file keeps.
                try body(unsafe RawSpan(_unsafeBytes: input))
            }
            return
        }
        try unsafe begin(input, method: entry.method, size: entry.uncompressedSize, flags: entry.flags, name: entry.name)
        if entry.method <= ZipArchive.Method.imploded { try unsafe beginPKZIP(entry, input) }
        try run(name: entry.name, body)
    }

    /// Steps the current stream to its end, calling `body` with each chunk.
    private mutating func run(name: ZipEntry.Name, _ body: (RawSpan) throws(ZipError) -> Void) throws(ZipError) {
        while true {
            let (chunk, finished) = try unsafe step(into: 0, name: name)
            if unsafe !chunk.isEmpty { try body(unsafe chunk.bytes) }
            if finished { return }
        }
    }

    /// A chunk of decoder output handed to a concurrent consumer. Valid until that consumer asks for the next.
    /// `@unchecked Sendable`: a pointer into the decoder's buffer, handed to exactly one consumer task, and the
    /// buffer isn't written again until that consumer is done with it (``ChunkHandoff``'s protocol).
    @unsafe
    @usableFromInline
    struct Chunk: @unchecked Sendable {
        @usableFromInline let bytes: UnsafeRawBufferPointer
    }

    // MARK: Pulling chunks

    /// Starts decoding an entry for ``nextChunk(into:)``, which hands out its output a chunk at a time: for callers that
    /// write each chunk before asking for the next (an extraction's writers, which suspend in their writes), or that
    /// decode on one task and write on another (two buffers alternate: see ``nextChunk(into:)``). End with
    /// ``endEntry()``.
    ///
    /// - Parameters:
    ///   - file: The archive: it must stay mapped until ``endEntry()``.
    ///   - range: The entry's payload in it, as stored.
    ///   - entry: The entry: compressed, or stored and encrypted (unencrypted stored entries are their payload).
    ///   - password: The password for an encrypted entry.
    /// - Throws: ``ZipError/unsupportedMethod(_:_:)``; the errors of decryption (``ZipError/passwordRequired(_:)``,
    ///   ``ZipError/incorrectPassword(_:)``, ``ZipError/authenticationFailed(_:)``,
    ///   ``ZipError/unsupportedEncryption(_:)``, ``ZipError/truncated(_:)``); ``ZipError/decoding(_:_:)`` for a stream
    ///   whose header can't be read.
    @usableFromInline
    mutating func beginEntry(of file: MappedFile, _ range: Range<Int>, entry: ZipEntry, password: String?) throws(ZipError) {
        endEntry()
        do throws(ZipError) {
            let input = try unsafe prepareInput(of: file, range, entry: entry, password: password)
            entryName = entry.name
            if entry.method == ZipArchive.Method.stored {
                precondition(decryptor != nil, "an unencrypted stored entry is its payload")
                decryptsStored = true
                return
            }
            decryptsStored = false
            try unsafe begin(input, method: entry.method, size: entry.uncompressedSize, flags: entry.flags, name: entry.name)
            if entry.method <= ZipArchive.Method.imploded { try unsafe beginPKZIP(entry, input) }
        } catch {
            // What was set up before it failed, the keys among it: callers end only what began.
            endEntry()
            throw error
        }
    }

    /// ``beginEntry(of:_:entry:password:)`` for a payload that parts of a split archive cut: its parts' mappings are held until
    /// ``endEntry()``.
    @usableFromInline
    mutating func beginEntry(_ payload: CutPayload, entry: ZipEntry, password: String?) throws(ZipError) {
        endEntry()
        do throws(ZipError) {
            try prepareInput(payload, entry: entry, password: password)
            entryName = entry.name
            decryptsStored = entry.method == ZipArchive.Method.stored
            if decryptsStored {
                precondition(decryptor != nil, "an unencrypted stored entry is its payload")
                return
            }
            // Unsafe: no input is borrowed (an empty buffer): it's staged.
            try unsafe begin(
                UnsafeRawBufferPointer(start: nil, count: 0), method: entry.method, size: entry.uncompressedSize,
                flags: entry.flags, name: entry.name
            )
        } catch {
            endEntry()
            throw error
        }
    }

    /// The entry's next chunk of output, decoded (or decrypted) into buffer `index` (0 or 1), and whether it's the last.
    ///
    /// A chunk stays valid until the next call into the same buffer. Decoding into one buffer reads the other's last 32
    /// or 64 KB as history, so a consumer may read one buffer's chunk while the next is decoded into the other (both
    /// only read the first).
    ///
    /// - Throws: ``ZipError/decoding(_:_:)`` for invalid or truncated data (``ZipError/cancelled`` for a decoder that
    ///   was cancelled).
    @usableFromInline
    mutating func nextChunk(into index: Int) throws(ZipError) -> (chunk: Chunk, finished: Bool) {
        if decryptsStored {
            let chunk = unsafe decryptStored(into: index)
            return unsafe (chunk, decryptor?.isFinished ?? true)
        }
        let (output, finished) = try unsafe step(into: index, name: entryName)
        return unsafe (Chunk(bytes: output), finished)
    }

    /// Ends the entry ``beginEntry(of:_:entry:password:)`` started (its decryption): after its last chunk, or a failure.
    @usableFromInline
    mutating func endEntry() {
        endDecryption()
    }

    // MARK: Decryption

    /// Prepares the entry's input: for an unencrypted entry, `payload` itself. For an encrypted one, checks the
    /// password (and for AES the whole payload's authentication code), then sets up ``decryptor`` to decrypt in
    /// pieces into the chunked decompressor's staged input as it takes them, and returns an empty buffer.
    ///
    /// - Throws: ``ZipError/passwordRequired(_:)`` without a password; ``ZipError/incorrectPassword(_:)``
    ///   when its check fails; ``ZipError/authenticationFailed(_:)`` for an AES entry whose authentication
    ///   code doesn't match; ``ZipError/unsupportedEncryption(_:)``; ``ZipError/truncated(_:)``.
    private mutating func prepareInput(of file: MappedFile, _ range: Range<Int>, entry: ZipEntry, password: String?) throws(ZipError) -> UnsafeRawBufferPointer {
        // Unsafe: a pointer into the mapping, which the caller keeps until the entry's end.
        let payload = unsafe file.buffer(range)
        follow(file, range)
        guard let encryption = entry.encryption else { return unsafe payload }
        let source = file.bytes.extracting(range)
        let readsWhole = readsWhole
        let head = min(source.byteCount, Self.encryptionHeaderSize), tail = max(source.byteCount - WinZipAES.macSize, 0)
        decryptor = try Self.makeDecryptor(
            encryption, entry: entry, password: password, or: keptPassword, payloadSize: source.byteCount, head: source.extracting(0..<head),
            tail: source.extracting(tail..<source.byteCount)
        ) { ciphertext, mac in
            // All of it, before any is decrypted.
            file.forEachPiece(in: (range.lowerBound + ciphertext.lowerBound)..<(range.lowerBound + ciphertext.upperBound), readsWhole: readsWhole) {
                mac.update($0)
            }
        }
        unsafe self.payload = payload
        return unsafe UnsafeRawBufferPointer(start: nil, count: 0)
    }

    /// ``prepareInput(of:_:entry:password:)`` for a payload that parts of a split archive cut: staged, encrypted or not.
    private mutating func prepareInput(_ payload: CutPayload, entry: ZipEntry, password: String?) throws(ZipError) {
        if let encryption = entry.encryption {
            let count = payload.range.count
            let readsWhole = readsWhole
            // The ends copied: a few bytes, for calls that take both and read the middle between them.
            let head = payload.withBytes(0..<min(count, Self.encryptionHeaderSize), scratch: &cutScratch) { [UInt8](copying: $0) }
            let tail = payload.withBytes(max(count - WinZipAES.macSize, 0)..<count, scratch: &cutScratch) { [UInt8](copying: $0) }
            decryptor = try Self.makeDecryptor(
                encryption, entry: entry, password: password, or: keptPassword, payloadSize: count, head: head.span.bytes, tail: tail.span.bytes
            ) { ciphertext, mac in
                var position = payload.range.lowerBound + ciphertext.lowerBound
                let end = payload.range.lowerBound + ciphertext.upperBound
                while position < end {
                    let run = payload.parts.run(at: position..<end)
                    run.file.forEachPiece(in: run.range, readsWhole: readsWhole) { mac.update($0) }
                    position += run.range.count
                }
            }
        }
        cut = payload
        cutPosition = 0
        readAhead = MappedFile.ReadAhead(readsWhole: readsWhole)
        payloadEnd = payload.range.upperBound
    }

    /// Asks for the payload's first bytes, and goes on with ``readAhead`` if there are more than were asked for.
    private mutating func follow(_ file: MappedFile, _ range: Range<Int>) {
        let next = file.readAhead(at: range.lowerBound, within: readsWhole ? 0..<file.count : range)
        guard next < range.upperBound else { return }
        readAhead = MappedFile.ReadAhead(file, range, readsWhole: readsWhole)
        payloadEnd = range.upperBound
    }

    /// Asks for what comes after the `unread` last bytes of the payload start.
    @inline(__always)
    private mutating func readOn(unread: Int) {
        guard payloadEnd > 0 else { return }
        if let cut { readAhead.advance(cut.parts, from: payloadEnd - unread, to: payloadEnd) } else { readAhead.advance(to: payloadEnd - unread) }
    }

    /// The most bytes an encrypted payload starts with before its ciphertext: AES-256's salt and verifier.
    private static var encryptionHeaderSize: Int { WinZipAES.saltSize(bits: 256) + WinZipAES.verifierSize }

    /// An entry's decryption, its password checked (and for AES, the payload's authentication code).
    ///
    /// - Parameters:
    ///   - head: The payload's first ``encryptionHeaderSize`` bytes, or all of a shorter one's.
    ///   - tail: Its last ``WinZipAES/macSize`` bytes, or all of a shorter one's.
    ///   - authenticate: Runs the authentication over the payload's bytes in a range.
    @inline(__always)
    private static func makeDecryptor(
        _ encryption: ZipEncryption, entry: ZipEntry, password: String?, or kept: SecretBytes?, payloadSize: Int, head: RawSpan, tail: RawSpan,
        authenticate: (Range<Int>, inout HMAC<SHA1>) -> Void
    ) throws(ZipError) -> PayloadDecryptor {
        if case .unsupported = encryption { throw .unsupportedEncryption(entry.path) }
        guard password != nil || kept != nil else { throw .passwordRequired(entry.path) }
        switch encryption {
        case .traditional:
            let header = TraditionalCipher.headerSize
            guard head.byteCount >= header else { throw .truncated("encryption header for '\(entry.path)'") }
            var cipher = withPassword(password, or: kept) { TraditionalCipher(password: $0) }
            defer { secureZero(&cipher) }
            guard cipher.checkByte(head.extracting(0..<header)) == TraditionalCipher.checkByte(for: entry) else { throw .incorrectPassword(entry.path) }
            return PayloadDecryptor(cipher: .traditional(cipher), ciphertext: header..<payloadSize, position: header)
        case let .aes(bits, _):
            do throws(WinZipAES.Failure) {
                var (aes, counter, ciphertext) = try withPassword(password, or: kept) { password throws(WinZipAES.Failure) in
                    try WinZipAES.open(
                        payloadSize: payloadSize, head: head, tail: tail, bits: bits,
                        password: password, authenticate: authenticate
                    )
                }
                defer { secureZero(&aes) }
                return PayloadDecryptor(cipher: .aes(aes, counter), ciphertext: ciphertext, position: ciphertext.lowerBound)
            } catch {
                switch error {
                case .badPassword: throw .incorrectPassword(entry.path)
                case .authenticationFailed: throw .authenticationFailed(entry.path)
                case .truncated: throw .truncated("encryption header for '\(entry.path)'")
                }
            }
        case .unsupported:
            throw .unsupportedEncryption(entry.path)
        }
    }

    /// Calls `body` with the UTF-8 of the password given, or of the one kept: there's one or the other.
    @inline(__always)
    private static func withPassword<Result, Failure: Error>(
        _ password: String?, or kept: SecretBytes?, _ body: (RawSpan) throws(Failure) -> Result
    ) throws(Failure) -> Result {
        guard var password else { return try kept!.withBytes(body) }
        return try password.withUTF8 { utf8 throws(Failure) in
            // Unsafe: the password's UTF-8 as a span, valid inside `withUTF8`'s closure, which it doesn't outlive.
            try body(unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(utf8)))
        }
    }

    /// Decrypts the next chunk of a stored entry into buffer `index`.
    private mutating func decryptStored(into index: Int) -> Chunk {
        readOn(unread: payloadUnread)
        let output = unsafe chunks.chunkRoom(index)
        // Unsafe: spans over the payload (in the mapped archive, valid for the entry) and over this decoder's
        // buffer; neither outlives the call.
        var span = unsafe MutableRawSpan(_unsafeBytes: output)
        let count = if let cut {
            decryptor!.decryptNext(from: cut, into: &span, scratch: &cutScratch)
        } else {
            unsafe decryptor!.decryptNext(from: RawSpan(_unsafeBytes: payload), into: &span)
        }
        return unsafe Chunk(bytes: UnsafeRawBufferPointer(rebasing: output[..<count]))
    }

    /// The bytes of an encrypted or cut payload not yet taken (an AES one's code after them not counted).
    private var payloadUnread: Int {
        if let decryptor { return decryptor.ciphertext.upperBound - decryptor.position }
        return cut.map { $0.range.count - cutPosition } ?? 0
    }

    /// ``refillInput(name:)`` for a payload that parts of a split archive cut.
    private mutating func refillCutInput(_ cut: CutPayload, name: ZipEntry.Name) throws(ZipError) -> Int {
        guard decryptor.map({ !$0.isFinished }) ?? (cutPosition < cut.range.count) else {
            chunks.endInput()
            return 0
        }
        readOn(unread: payloadUnread)
        let from = cutPosition
        // Out of `self` for the closures: `chunks` is borrowed for the fill.
        var decryptor = decryptor
        defer { decryptor?.wipe() }
        var scratch = cutScratch
        let count = try rethrowing(as: { ZipError(decoding: $0, name.string) }) { () throws(BytesError) in
            try chunks.fillInput { span in
                if decryptor != nil { return decryptor!.decryptNext(from: cut, into: &span, scratch: &scratch) }
                // As much as there's room for, from as many parts as it takes.
                var filled = 0
                while filled < span.byteCount, from + filled < cut.range.count {
                    let start = cut.range.lowerBound + from + filled
                    let run = cut.parts.run(at: start..<min(start + span.byteCount - filled, cut.range.upperBound))
                    span.copyBytes(from: run.bytes, toByteOffset: filled)
                    filled += run.range.count
                }
                return filled
            }
        }
        self.decryptor = decryptor
        cutScratch = scratch
        cutPosition += count
        return count
    }

    /// Decrypts the next piece of ciphertext into the chunked decompressor's staged input.
    ///
    /// - Returns: The number of bytes decrypted: 0 for an unencrypted entry (its whole payload is the input), or once
    ///   all the ciphertext has been (the staged input has then ended: the stream must finish with what's staged).
    /// - Throws: ``ZipError/decoding(_:_:)`` when the staged input is full (the decoder holds more than it takes).
    private mutating func refillInput(name: ZipEntry.Name) throws(ZipError) -> Int {
        if let cut { return try refillCutInput(cut, name: name) }
        guard var decryptor, !decryptor.isFinished else {
            if decryptor != nil { chunks.endInput() }
            return 0
        }
        defer { decryptor.wipe() }
        readOn(unread: decryptor.ciphertext.upperBound - decryptor.position)
        // Unsafe: a span over the payload, in the mapped archive and valid for the entry.
        let source = unsafe RawSpan(_unsafeBytes: payload)
        let count = try rethrowing(as: { ZipError(decoding: $0, name.string) }) { () throws(BytesError) in
            try chunks.fillInput { span in decryptor.decryptNext(from: source, into: &span) }
        }
        self.decryptor = decryptor
        return count
    }

    /// Forgets the entry's decryption.
    private mutating func endDecryption() {
        if payloadEnd > 0 {
            readAhead.reset()
            payloadEnd = 0
        }
        decryptor?.wipe()
        decryptor = nil
        cut = nil
        unsafe payload = UnsafeRawBufferPointer(start: nil, count: 0)
    }

    // MARK: Stepping

    /// Starts decoding an entry's `input` (empty for an encrypted entry: its input is decrypted into the staged input)
    /// with `method`'s decoder.
    ///
    /// - Parameters:
    ///   - size: The entry's recorded size; `nil` for a bare stream of unknown size (``inflate(_:path:_:)``).
    ///   - flags: The general-purpose bit flags: LZMA's end marker (bit 1), Implode's window and literal code (1 and 2).
    ///
    /// - Throws: ``ZipError/unsupportedMethod(_:_:)``; ``ZipError/decoding(_:_:)`` when the decoder can't start.
    private mutating func begin(
        _ input: UnsafeRawBufferPointer, method: UInt16, size: UInt64?, flags: UInt16, name: ZipEntry.Name
    ) throws(ZipError) {
        lzmaMarkerSize = nil
        modelMemory = 0
        isPKZIP = false
        if decryptor != nil || cut != nil { chunks.stageInput() } else { unsafe chunks.borrowInput(input) }
        let format: DecompressionFormat
        if method == ZipArchive.Method.lzma {
            format = try lzmaFormat(size: size, endMarker: flags[ZipFlags.lzmaEndMarker], name: name)
        } else if method == ZipArchive.Method.ppmd {
            format = try ppmdFormat(size: size, name: name)
        } else {
            // Zip method 95 stores a whole `.xz` stream; the recorded size keeps a small entry's window small.
            guard let mapped = DecompressionFormat(zipMethod: method, uncompressedSize: size.flatMap { Int(exactly: $0) }, flags: flags) else {
                throw .unsupportedMethod(method, name.string)
            }
            format = mapped
        }
        // A small unencrypted entry decodes in one call into the output buffer (no window); a wrong size in the header
        // makes it throw, as corrupt data.
        try rethrowing(as: { ZipError(decoding: $0, name.string) }) { () throws(BytesError) in
            try chunks.start(format, decodedSize: size.flatMap { Int(exactly: $0) })
        }
    }

    /// Reads an LZMA entry's zip header (BytesCompression's `LZMAProperties(zipHeader:)`: APPNOTE 5.8.8) and returns
    /// the format of the raw stream after it.
    ///
    /// With the end-marker flag, `size` is the decoder's maximum: the stream must end with a marker, at or before it;
    /// without it, the stream ends at `size`, with a marker or without one.
    ///
    /// - Throws: ``ZipError/unsupportedMethod(_:_:)`` for a header or properties this decoder can't read;
    ///   ``ZipError/truncated(_:)`` for a payload too short to hold them; ``ZipError/decoding(_:_:)``
    ///   (`invalidValue`) for an entry of no size, or one larger than memory can hold.
    private mutating func lzmaFormat(size: UInt64?, endMarker: Bool, name: ZipEntry.Name) throws(ZipError) -> DecompressionFormat {
        let headerSize = LZMAProperties.zipHeaderSize
        // An encrypted entry's header is in its first decrypted bytes.
        while unsafe chunks.pendingInput.count < headerSize, try refillInput(name: name) > 0 {}
        // Unsafe: the pending input, read before it's consumed or refilled (see `ChunkedDecompressor.pendingInput`).
        let header = unsafe RawSpan(_unsafeBytes: chunks.pendingInput)
        guard header.byteCount >= headerSize else { throw .truncated("LZMA header for '\(name.string)'") }
        let properties = try rethrowing(as: { _ in ZipError.unsupportedMethod(ZipArchive.Method.lzma, name.string) }) {
            () throws(BytesError) in try LZMAProperties(zipHeader: header)
        }
        chunks.consumeInput(headerSize)
        guard let size, let count = Int(exactly: size) else { throw .decoding(.invalidValue, name.string) }
        if endMarker { lzmaMarkerSize = size }
        return .zipLZMA(properties, uncompressedSize: count, hasEndMarker: endMarker)
    }

    /// The largest PPMd model a decoder keeps for its next entry: 7-Zip's for a file of up to 256 KB.
    private static var keptModelMemory: Int { 4 << 20 }

    /// Reads a PPMd entry's header (BytesCompression's `PPMdZipParameters(zipHeader:)`) and returns the format of the stream after it.
    ///
    /// The stream ends at `size`; the end marker after it isn't read.
    ///
    /// - Throws: ``ZipError/unsupportedData(_:)`` for a model that's frozen when it's full; ``ZipError/truncated(_:)`` for a payload too short to hold the header;
    ///   ``ZipError/decoding(_:_:)`` (`invalidValue`) for a header no program writes, or an entry of no size, or one larger than memory can hold.
    private mutating func ppmdFormat(size: UInt64?, name: ZipEntry.Name) throws(ZipError) -> DecompressionFormat {
        let headerSize = PPMdZipParameters.zipHeaderSize
        while unsafe chunks.pendingInput.count < headerSize, try refillInput(name: name) > 0 {}
        // Unsafe: the pending input, read before it's consumed or refilled (see `ChunkedDecompressor.pendingInput`).
        let header = unsafe RawSpan(_unsafeBytes: chunks.pendingInput)
        guard header.byteCount >= headerSize else { throw .truncated("PPMd header for '\(name.string)'") }
        let parameters = try rethrowing(as: { ZipError(decoding: $0, name.string) }) { () throws(BytesError) in try PPMdZipParameters(zipHeader: header) }
        chunks.consumeInput(headerSize)
        guard let size, let count = Int(exactly: size) else { throw .decoding(.invalidValue, name.string) }
        if parameters.memorySize > Self.keptModelMemory { modelMemory = parameters.memorySize }
        return .ppmdZip(parameters, decodedSize: count)
    }

    /// Frees the entry's model, with every other method's state: the next entry makes its own again. (The chunk buffers stay.)
    mutating func releaseModel() {
        modelMemory = 0
        chunks.releaseMemory()
    }

    /// Decodes the next chunk into buffer `index` (0 or 1), decrypting more input whenever the decoder runs out.
    ///
    /// - Parameters:
    ///   - index: Which of the two buffers to decode into.
    ///   - name: The entry's name, for errors.
    /// - Returns: The chunk (excluding history) and whether the stream ended.
    /// - Throws: ``ZipError/decoding(_:_:)`` with the decoder's error for invalid or truncated data
    ///   (``ZipError/cancelled`` for a cancelled one); ``ZipError/sizeMismatch(_:expected:actual:)`` for an LZMA stream
    ///   with an end marker that runs past the entry's size.
    private mutating func step(into index: Int, name: ZipEntry.Name) throws(ZipError) -> (chunk: UnsafeRawBufferPointer, finished: Bool) {
        // A payload read in place (the others ask as they're staged).
        if payloadEnd > 0, cut == nil, decryptor == nil {
            // Unsafe: the pending input's size only.
            let unread = unsafe chunks.pendingInput.count
            readAhead.advance(to: payloadEnd - unread)
        }
        while true {
            let next: ChunkedDecompressor.Step
            do throws(BytesError) {
                // Unsafe: a chunk is a pointer into the decompressor's buffer, valid until the next call into it.
                unsafe next = try chunks.nextChunk(into: index)
            } catch {
                if error == .mismatch, let lzmaMarkerSize {
                    // An LZMA stream ending with an end marker ran past the entry's size: the decoder stopped at the
                    // first byte past it.
                    throw .sizeMismatch(name.string, expected: lzmaMarkerSize, actual: lzmaMarkerSize &+ 1)
                }
                if isPKZIP, let entry = imploded, let chunk = unsafe decodeOtherLengths(of: entry, into: index) {
                    return unsafe (chunk, true)
                }
                throw ZipError(decoding: error, name.string)
            }
            switch unsafe next {
            case let .chunk(chunk, finished):
                if unlikely(isPKZIP) { return try unsafe (checked(chunk, finished: finished, into: index, name: name), finished) }
                return unsafe (chunk, finished)
            case .needsInput:
                // Decrypt more; when there's none, the input has ended, and the next step finishes the stream or
                // throws that it was cut short.
                _ = try refillInput(name: name)
            }
        }
    }
}

// MARK: - PKZIP 1's methods

/// An Implode entry whose shortest match depends on the program that wrote it: one whose window and literal code flags differ, read
/// in one call.
@safe
private struct ImplodedEntry {
    /// Its payload, in the mapped file, which it's read from until the entry ends.
    let payload: UnsafeRawBufferPointer
    let coding: PKZIPCoding
    let size: Int
    let crc32: UInt32
}

extension ZipDecoder {
    /// What an entry of methods 1 through 6, just started from `payload`, needs that the others don't.
    ///
    /// PKZIP 1.01 and 1.02 took an Implode entry's shortest match from its window's flag, not its literal code's, and nothing in the
    /// archive says so. Decoded in one call, an entry is there whole before any of it is handed out: if it fails, or its CRC-32 isn't
    /// the entry's, it's decoded the other way, which is taken only if the CRC-32 then is. An entry decoded in pieces (over 1 MiB,
    /// encrypted, or cut by a split archive) is read as the format has it.
    @inline(never)
    private mutating func beginPKZIP(_ entry: ZipEntry, _ payload: UnsafeRawBufferPointer) throws(ZipError) {
        isPKZIP = true
        imploded = nil
        guard decryptor == nil, cut == nil, entry.uncompressedSize <= UInt64(chunks.chunkSize) else { return }
        let flags = entry.flags
        // Unsafe: the payload's size, and where it is. Safe: read only until the entry ends, which its mapping outlives.
        if payload.count > 2 &* chunks.chunkSize {
            // Much more than it says it decodes to (Shrink's control codes decode to nothing): in calls that return, not in one.
            let format = DecompressionFormat(zipMethod: entry.method, uncompressedSize: Int(entry.uncompressedSize), flags: flags)!
            try rethrowing(as: { ZipError(decoding: $0, entry.path) }) { () throws(BytesError) in try chunks.start(format, decodedSize: nil) }
        } else if entry.method == ZipArchive.Method.imploded, flags >> 1 & 1 != flags >> 2 & 1, entry.checksCRC {
            let coding = PKZIPCoding.implode(has8KWindow: flags & 2 != 0, hasLiteralTree: flags & 4 != 0)
            unsafe imploded = ImplodedEntry(payload: payload, coding: coding, size: Int(entry.uncompressedSize), crc32: entry.crc32)
        }
    }

    /// A chunk of an entry of methods 1 through 6, or, if it's all of an Implode entry and only the other lengths give its CRC-32,
    /// theirs.
    @inline(never)
    private mutating func checked(
        _ chunk: UnsafeRawBufferPointer, finished: Bool, into index: Int, name: ZipEntry.Name
    ) throws(ZipError) -> UnsafeRawBufferPointer {
        // A long stretch of input that decoded to nothing: a chance to stop.
        if unsafe chunk.isEmpty, !finished, Task.isCancelled { throw .cancelled }
        // Unsafe: a span over the decoder's buffer, and chunks of it. Safe: read before the next decoding call.
        guard let entry = imploded, unsafe Self.crc32(0, RawSpan(_unsafeBytes: chunk)) != UInt(entry.crc32) else { return unsafe chunk }
        if let other = unsafe decodeOtherLengths(of: entry, into: index) { return unsafe other }
        // Neither is: the format's own again, for the caller to refuse.
        return try unsafe rethrowing(as: { ZipError(decoding: $0, name.string) }) { () throws(BytesError) in try unsafe decodeWhole(entry, as: entry.coding, into: index) }
    }

    /// `entry` decoded with PKZIP 1.01's lengths; `nil` if that fails or its CRC-32 isn't the entry's.
    @inline(never)
    private mutating func decodeOtherLengths(of entry: ImplodedEntry, into index: Int) -> UnsafeRawBufferPointer? {
        guard case let .implode(has8KWindow, hasLiteralTree, _) = entry.coding else { return nil }
        let coding = PKZIPCoding.implode(has8KWindow: has8KWindow, hasLiteralTree: hasLiteralTree, hasPKZIP101Lengths: true)
        // Unsafe and safe as `checked`.
        guard let chunk = try? unsafe decodeWhole(entry, as: coding, into: index), unsafe Self.crc32(0, RawSpan(_unsafeBytes: chunk)) == UInt(entry.crc32) else { return nil }
        return unsafe chunk
    }

    private mutating func decodeWhole(_ entry: ImplodedEntry, as coding: PKZIPCoding, into index: Int) throws(BytesError) -> UnsafeRawBufferPointer {
        // Unsafe: the payload, in the mapping, and a chunk in the decompressor's buffer. Safe: the mapping is kept until the entry's
        // end; the chunk is read before the next call.
        unsafe chunks.borrowInput(entry.payload)
        try unsafe chunks.start(.pkzip(coding, decodedSize: entry.size), decodedSize: entry.size)
        guard case let .chunk(chunk, _) = try unsafe chunks.nextChunk(into: index) else { throw .insufficientData }
        return unsafe chunk
    }
}

/// A rendezvous between a decoder making chunks and the one task consuming them, in order (BytesAsync's
/// `AsyncHandoff`): the decoder's `send` returns once the consumer has finished the previous chunk and taken the new
/// one, so two decoder buffers can alternate. Nothing is allocated per chunk.
typealias ChunkHandoff = AsyncHandoff<ZipDecoder.Chunk>

// MARK: - Benchmarking hooks

/// NativeZip's DEFLATE decoding on its own, exposed only so benchmarks and tests can time and check it.
public enum DeflateBackends {
    /// Inflates a raw-DEFLATE `payload` with `decoder`, without verifying a size or CRC-32.
    ///
    /// - Parameters:
    ///   - payload: The compressed stream.
    ///   - decoder: The decoder to use.
    ///   - discarding: If `true`, the output is dropped, for timing decoding alone.
    /// - Returns: The output, or an empty array if `discarding`.
    /// - Throws: ``ZipError/decoding(_:_:)`` for invalid or truncated data.
    public static func inflate(_ payload: RawSpan, using decoder: inout ZipDecoder, discarding: Bool = false) throws(ZipError) -> [UInt8] {
        var output: [UInt8] = []
        try decoder.inflate(payload, path: "payload") { chunk in
            if !discarding { output.append(copying: chunk) }
        }
        return output
    }
}

extension ZipDecoder {
    /// `crc` (a CRC-32) updated with `bytes`, by `Bytes`' `CRC32`. Static so it can run inside `decode`'s
    /// callbacks, which can't access the decoder. Not inlinable: `Bytes` is an internal import.
    ///
    /// - Parameters:
    ///   - crc: The CRC-32 so far (0 to start).
    ///   - bytes: The next data.
    /// - Returns: The updated CRC-32, in the low 32 bits.
    @usableFromInline
    static func crc32(_ crc: UInt, _ bytes: RawSpan) -> UInt {
        UInt(CRC32.checksum(bytes, continuing: UInt32(truncatingIfNeeded: crc)))
    }

    /// The CRC-32 of a stored entry's bytes, `range` of `file`, asked for ahead as they're read.
    ///
    /// Static, given what it needs of a decoder: as a method, its callers moved the whole decoder (7 KB) for each stored entry.
    @usableFromInline
    static func checksum(of range: Range<Int>, in file: MappedFile, readsWhole: Bool, continuing crc: UInt = 0) -> UInt {
        var crc = crc
        file.forEachPiece(in: range, readsWhole: readsWhole) { crc = crc32(crc, $0) }
        return crc
    }
}
