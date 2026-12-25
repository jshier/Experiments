internal import Bytes
internal import BytesCompression
internal import BytesCrypto
internal import Disk
internal import Synchronization

/// A running checksum of an entry's data: its BLAKE2sp hash when it has one (unrar checks that instead of the CRC-32),
/// else its CRC-32, else nothing.
///
/// An encrypted entry whose record says so (`FHEXTRA_CRYPT_HASHMAC`) stores its checksum MAC'd with the hash key the
/// password derives: given the key, the checksum computed is converted the same way before it's compared (unrar's
/// `ConvertHashToMAC`). Nothing passes a key until decryption exists.
struct DataChecksum {
    /// What's computed, against what the record says.
    private enum Running {
        case none
        case crc(CRC32, expected: UInt32)
        case blake2sp(BLAKE2sp, expected: Digest32)
        /// RAR 1.4's checksum (unrar's `Checksum14`): each byte added, then the 16 bits rotated left by one.
        case rar14(UInt16, expected: UInt16)
    }

    private var running: Running
    /// The key the checksum is MAC'd with. Whoever has the checksum clears it with ``wipe()`` after its last use.
    private var hashKey: Digest32?

    private init(_ running: Running) { self.running = running }

    /// Nothing to check.
    static var none: DataChecksum { DataChecksum(.none) }

    /// Entry `index`'s checksum, MAC'd with `hashKey` when given (an encrypted entry's, its record saying so).
    init(_ catalog: Catalog, _ index: Int, hashKey: Digest32? = nil) {
        let record = catalog.records[index]
        if record.flags.contains(.rar14Checksum) {
            running = .rar14(0, expected: UInt16(truncatingIfNeeded: record.crc))
            return
        }
        switch catalog.checksum(catalog.records[index]) {
        case let (_, hash?): running = .blake2sp(BLAKE2sp(), expected: hash)
        case let (crc?, nil): running = .crc(CRC32(), expected: crc)
        case (nil, nil):
            running = .none
            return
        }
        self.hashKey = hashKey
    }

    /// Clears the key it has, if it has one: after its last use.
    mutating func wipe() {
        guard hashKey != nil else { return }
        secureZero(&hashKey)
        hashKey = nil
    }

    /// Whether there's anything to check.
    var isChecked: Bool {
        if case .none = running { return false }
        return true
    }

    mutating func update(_ bytes: RawSpan) {
        switch running {
        case .none:
            break
        case .crc(var crc, let expected):
            crc.update(bytes)
            running = .crc(crc, expected: expected)
        case .blake2sp(var hash, let expected):
            hash.update(bytes)
            running = .blake2sp(hash, expected: expected)
        case let .rar14(sum, expected):
            running = .rar14(Self.checksum14(sum, bytes), expected: expected)
        }
    }

    /// Whether `other` (the same kind of checksum, from the same start) covers the same bytes: its running value is
    /// this one's. For a file decoded again, compared with what was written (rare: a hash is finalized on copies).
    func matches(_ other: DataChecksum) -> Bool {
        switch (running, other.running) {
        case (.none, .none): true
        case let (.crc(a, _), .crc(b, _)): a.value == b.value
        case var (.blake2sp(a, _), .blake2sp(b, _)): Digest32(a.finalize()) == Digest32(b.finalize())
        case let (.rar14(a, _), .rar14(b, _)): a == b
        default: false
        }
    }

    /// Throws if the data, followed by what the decoder produced past the entry's size (`overrun`, which unrar writes
    /// and checksums), doesn't match (the entry's name is filled in by the caller).
    func check(overrun: borrowing Overrun = Overrun()) throws(RarError) {
        switch running {
        case .none:
            return
        case .crc(var crc, let expected):
            if overrun.count > 0 { crc.update(overrun.bytes.span.bytes) }
            var actual = crc.value
            if let hashKey { actual = Self.mac(crc: actual, key: hashKey) }
            if actual != expected { throw .crcMismatch("", expected: expected, actual: actual) }
        case .blake2sp(var hash, let expected):
            if overrun.count > 0 { hash.update(overrun.bytes.span.bytes) }
            var digest = Digest32(hash.finalize())
            if let hashKey { digest = Self.mac(digest, key: hashKey) }
            if digest != expected { throw .hashMismatch("") }
        case .rar14(var sum, let expected):
            if overrun.count > 0 { sum = Self.checksum14(sum, overrun.bytes.span.bytes) }
            if sum != expected { throw .crcMismatch("", expected: UInt32(expected), actual: UInt32(sum)) }
        }
    }

    /// unrar's `Checksum14` over `bytes`, continuing from `sum`.
    static func checksum14(_ sum: UInt16, _ bytes: RawSpan) -> UInt16 {
        var sum = sum
        for index in 0..<bytes.byteCount {
            sum = sum &+ UInt16(bytes.byte(at: index))
            sum = sum.rotatedLeft(by: 1)
        }
        return sum
    }

    /// A CRC-32 as an encrypted entry stores it: HMAC-SHA256 of its 4 little-endian bytes under the hash key, the MAC's
    /// 32 bytes folded into 4 by XOR (unrar's `ConvertHashToMAC`).
    static func mac(crc: UInt32, key: Digest32) -> UInt32 {
        var message = InlineArray<4, UInt8>(repeating: 0)
        for index in 0..<4 {
            message[index] = UInt8(truncatingIfNeeded: crc >> (index * 8))
        }
        let mac = hmac(message.span.bytes, key: key)
        var folded: UInt32 = 0
        for index in 0..<32 {
            folded ^= UInt32(mac.bytes[index]) << ((index & 3) * 8)
        }
        return folded
    }

    /// A BLAKE2sp hash as an encrypted entry stores it: HMAC-SHA256 of the hash under the hash key.
    static func mac(_ digest: Digest32, key: Digest32) -> Digest32 {
        hmac(digest.bytes.span.bytes, key: key)
    }

    private static func hmac(_ message: RawSpan, key: Digest32) -> Digest32 {
        var mac = InlineArray<32, UInt8>(repeating: 0)
        var span = mac.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        HMAC<SHA256>.authenticationCode(for: message, key: key.bytes.span.bytes, into: &bytes)
        return Digest32(mac)
    }
}

/// A running checksum of one part of a split file's packed data, against the one its volume recorded
/// (``Piece/Check``): computed as the part's bytes pass on their way to the decoder or the output, never read again.
///
/// The running states are fields updated in place, not an enum's payloads: BLAKE2sp's is 1.4 KB, which an enum would
/// copy out and back on every update.
struct PieceChecksum {
    private enum Expected {
        case none
        case crc(UInt32)
        case blake2sp(Digest32)
    }

    private var expected = Expected.none
    private var crc = CRC32()
    private var hash: BLAKE2sp?

    /// No checksum: updates do nothing, and it matches.
    static var none: Self { Self() }

    private init() {}

    init(_ check: Piece.Check) {
        switch check {
        case let .crc(value):
            expected = .crc(value)
        case let .blake2sp(digest):
            expected = .blake2sp(digest)
            hash = BLAKE2sp()
        }
    }

    /// Makes it no checksum, leaving the running states as they are (the next ``init(_:)`` resets them).
    mutating func clear() {
        expected = .none
    }

    /// Adds the part's next bytes.
    @inline(__always)
    mutating func update(_ bytes: RawSpan) {
        switch expected {
        case .none: return
        case .crc: crc.update(bytes)
        case .blake2sp: hash?.update(bytes)
        }
    }

    /// Whether the part's bytes, all given, match (`true` with no checksum).
    func matches() -> Bool {
        switch expected {
        case .none: true
        case let .crc(value): crc.value == value
        case let .blake2sp(digest): hash.map { hash in var hash = hash; return Digest32(hash.finalize()) == digest } ?? false
        }
    }
}

/// The parts whose packed bytes didn't match their volumes' checksums, as one verification's or extraction's readers
/// passed them: its warnings (``RarWarning``; unrar's `MergeArchive` reports them and reads on, the data's own checksum
/// deciding).
final class PackedChecksumLog: Sendable {
    private let mismatches = Mutex<[Mismatch]>([])

    private struct Mismatch: Comparable {
        let entry: Int
        let piece: Int

        static func <(a: Self, b: Self) -> Bool { (a.entry, a.piece) < (b.entry, b.piece) }
    }

    /// Notes that piece `piece` of entry `entry` didn't match.
    func record(entry: Int, piece: Int) {
        mismatches.withLock { $0.append(Mismatch(entry: entry, piece: piece)) }
    }

    /// The warnings, in archive order, each part once (a part read twice is noted twice).
    func warnings(_ archive: ArchiveStorage) -> [RarWarning] {
        let found = mismatches.withLock { $0 }
        guard !found.isEmpty else { return [] }
        var warnings: [RarWarning] = []
        var last: Mismatch?
        for mismatch in found.sorted() where mismatch != last {
            last = mismatch
            let entry = archive.catalog.entry(mismatch.entry)
            let volume = archive.volumes[Int(archive.catalog.pieces[mismatch.piece].volume)].path.string
            warnings.append(RarWarning(entry: entry, issue: .packedChecksumMismatch(entry.path, volume: volume)))
        }
        return warnings
    }
}

/// What the decoder produced for an entry past its size: the rest of a filtered block, which it writes whole, as unrar
/// does (`unpack50.cpp`'s `UnpWriteBuf` writes a filter's block whole; `rdwrfn.cpp`'s `UnpWrite` writes and hashes all
/// it's given). unrar's file is then longer than its header says, and its checksum covers the whole: an archive whose
/// header understates a file's size (damaged, or crafted) verifies, and `unrar p`/`x` give the longer data.
///
/// NativeRar's readers give what they check, so the checksum never vouches for bytes the caller doesn't get: every check
/// covers the overrun (``DataChecksum/check(overrun:)``), `contents(of:)` returns it after the size's bytes (as `unrar
/// p`), and extraction writes it after them once the checksum matches. Disk takes it for a file planned without a size
/// (one with no checksum, so unrar's file); it refuses it (`invalidMetadata`) for a checksummed file, held to its
/// header's size, which then fails instead of being written short (unrar writes it whole: the one divergence).
///
/// The bytes, at most ``maximumKept``.
struct Overrun: Sendable {
    var bytes: [UInt8] = []

    var count: Int { bytes.count }

    /// The most bytes kept. The decoder stops a file at its first write-out past the size, so its overrun is a
    /// write-out's filtered blocks at most (under 8 MiB, ``ExtractionLayout/overrunPerFile``): only an overrun the decoder
    /// can't produce reaches it.
    static let maximumKept = 16 << 20

    mutating func add(_ span: RawSpan) throws(RarError) {
        guard span.byteCount > 0 else { return }
        guard bytes.count + span.byteCount <= Self.maximumKept else {
            throw .unsupportedFeature("more than \(Self.maximumKept >> 20) MiB decoded past a file's size")
        }
        bytes.append(copying: span)
    }
}

/// Reads entries' data in archive order: a stored file's packed bytes, or what the RAR5 decoder makes of them (a solid
/// stream's files in turn, its window carried across them). Input is the mapped volumes, read in place. A split file's
/// parts are checked against their recorded packed checksums as they pass: a mismatch goes into the call's
/// ``PackedChecksumLog`` as a warning (``RarWarning``), the data's own checksum deciding.
///
/// ``read(into:)`` gives the decoder's output up to the declared size. What it produces past the size (the rest of a
/// filtered block, which it writes whole, as unrar does) goes into ``overrun`` instead, which the caller checks and gives
/// after the size's bytes (``Overrun``). The decoder is run to the file's end (it stops at the first write point past
/// the size), so a solid stream's next file continues where unrar's would.
///
/// Input goes to the decoder at most ``inputSlice`` at a time, so each call's work is bounded and a caller can check
/// for cancellation between them.
///
/// One per worker, reused for every entry it reads: the decoder's memory is made once (``releaseMemory()`` gives a large
/// window back).
struct DataReader: ~Copyable {
    let archive: ArchiveStorage
    private var decoder: RAR5Decoder
    /// RAR 1.5–4.x's decoder, made on the first such entry (a RAR5 archive never makes one).
    private var rar4: RAR4Decoder?
    /// The largest PPMd model the RAR 1.5–4.x decoder may make: what the stream's budget share paid for. A block asking
    /// for more (a stream switching to PPMd after an LZ start, or to a larger model) fails `limitExceeded`, and the
    /// stream is verified again with ``maximumPPMdModel`` after it (`RarVerifier`).
    private(set) var ppmdLimit = DataReader.maximumPPMdModel
    /// RAR4Decoder's own default limit: the most RAR 2.9 states (MaxMB 255, plus one).
    static let maximumPPMdModel = 257 << 20
    /// Whether the entry being read is decoded by ``rar4``.
    private var usesRAR4 = false
    /// The largest dictionary an entry may need (``rar4``'s limit when it's made).
    private let maximumDictionarySize: UInt64
    /// The entry being read.
    private var entry = -1
    private var stored = false
    /// The current piece's index in the catalog, the pieces' end, and the offset reached in the current one.
    private var piece = 0
    private var pieceEnd = 0
    private var offset = 0
    /// The bytes the entry may still give: its size less what's given (or all of its packed data for a stored file of
    /// unknown size; `Int.max` for a compressed one).
    private var left = 0
    private var finished = true
    /// What the decoder produced for the entry past its size: checked and given after the size's bytes (``Overrun``).
    private(set) var overrun = Overrun()
    /// The entry's bytes produced so far (given to the caller).
    private(set) var produced = 0
    /// The current piece's packed checksum, run over its bytes as they pass (`.none` without a log, or for a part with
    /// none).
    private var pieceCheck = PieceChecksum.none
    /// Where a part whose packed checksum doesn't match is noted (`nil`: they aren't checked).
    let packedChecks: PackedChecksumLog?
    /// Room for output that's dropped (past a file's size, or a file drained).
    private var scratch: RawStorage?
    /// Keeps the volume being read asked for ahead of the reader: a cold archive's pages arrive while the decoder works
    /// instead of each stalling it on a fault (a solid stream decoded on one thread: 1.6 s → 1.05 s cold).
    private var readAhead: MappedFile.ReadAhead

    /// The most input given to the decoder in one call: its work per call is bounded by this and the output's room.
    static let inputSlice = 4 << 20

    /// An encrypted entry's decryptor: its CBC chain continues across the entry's parts (volumes). Cleared by the next entry's
    /// start, or when the reader goes: neither this type nor one that holds it may have a `deinit` of its own (a debug build moves
    /// the value into it, and only the moved copy would be cleared).
    private var cipher = SecretCell<DataCipher?>(nil)
    /// Decrypted packed bytes (an encrypted entry's) not given on yet: `plainStart..<plainEnd` of `plain`, made once
    /// per reader on its first encrypted entry.
    private var plain: RawStorage?
    private var plainStart = 0
    private var plainEnd = 0
    /// Ciphertext past the last whole block decrypted: a part's length needn't be a multiple of 16, so up to 15 bytes
    /// wait for the next part's.
    private var carry = InlineArray<16, UInt8>(repeating: 0)
    private var carryCount = 0
    /// The decoder asked for more input with some of `plain` unconsumed: the next fill keeps it and appends.
    private var needsMoreInput = false
    /// The decrypted bytes kept at once: whole blocks, decrypted in place.
    static let plainSize = 1 << 18

    /// Counts what the decoder produces, for tests.
    let probe: ExtractionProbe?
    /// Whether the stream is being decoded again to where it was (`StreamWorkers.replay`): its bytes count apart.
    var replaying = false

    /// A reader of `archive`'s entries.
    ///
    /// - Parameters:
    ///   - maximumDictionarySize: The largest dictionary a file may need: one past it fails with
    ///     ``RarError/dictionaryTooLarge(_:_:)`` before its window is made (``RarExtractionOptions/maximumDictionarySize``,
    ///     4 GiB by default).
    ///   - probe: Counts what the decoder produces, for tests.
    ///   - packedChecks: Where parts whose packed checksums don't match are noted (`nil`: they aren't checked).
    ///   - readsWhole: This reader and those beside it read every entry between them (small ones are read ahead too).
    init(
        archive: ArchiveStorage, maximumDictionarySize: UInt64 = 4 << 30, probe: ExtractionProbe? = nil,
        packedChecks: PackedChecksumLog? = nil, readsWhole: Bool = false
    ) {
        readAhead = MappedFile.ReadAhead(readsWhole: readsWhole)
        self.archive = archive
        self.packedChecks = packedChecks
        self.probe = probe
        self.maximumDictionarySize = maximumDictionarySize
        // The decoder's own ceiling is 64 GiB (larger dictionaries are an unsupported method, found before decoding).
        decoder = RAR5Decoder(maximumDictionarySize: Int(min(maximumDictionarySize, UInt64(RAR5Parameters.maximumDictionarySize))))
    }

    /// Gives back the decoder's window, filter memory, and PPMd model (large ones go back to the system at once): after
    /// a stream with a large dictionary or model. The next entry must start a stream (not continue one).
    mutating func releaseMemory() {
        decoder.releaseMemory()
        rar4?.releaseMemory()
    }

    /// The entry's decoder (``rar4`` or the RAR5 one) decoding `input`.
    @inline(__always)
    private mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        if usesRAR4 { return try rar4!.transform(input, into: &output, flush: flush) }
        return try decoder.transform(input, into: &output, flush: flush)
    }

    /// A decoder's error as the entry's: ``RarError/decoding(_:_:)`` (`limitExceeded` there reads "needs more memory",
    /// never corrupt; a PPMd model past the decoder's limit is one).
    private func failure(_ error: BytesError) -> RarError {
        .decoding(error, "")
    }

    /// Starts `index`'s data. A compressed entry continues the decoder's stream when `continuing` (a solid stream's
    /// file after its first); otherwise the decoder starts afresh.
    ///
    /// - Throws: ``RarError/dictionaryTooLarge(_:_:)`` for a dictionary over the reader's limit;
    ///   ``RarError/decoding(_:_:)`` for a solid file's dictionary larger than its stream's window (`invalidValue`).
    mutating func start(_ index: Int, continuing: Bool) throws(RarError) {
        // The catalog read in place, never copied to a local: a copy retains its arrays, which every worker shares
        // (24 threads retaining the same buffers per file cost howfar's verification 60% more cycles).
        let data = archive.catalog.data(index)
        entry = index
        produced = 0
        piece = data.pieces.lowerBound
        pieceEnd = data.pieces.upperBound
        offset = 0
        enterPiece()
        stored = data.isStored
        finished = false
        overrun = Overrun()
        plainStart = 0
        plainEnd = 0
        carryCount = 0
        needsMoreInput = false
        // The last entry's keys.
        if cipher.value != nil { cipher.clear() }
        if data.isEncrypted {
            guard var decryption = archive.decryption(index) else {
                finished = true
                throw .passwordRequired("")
            }
            defer { secureZero(&decryption) }
            cipher.value = decryption.cipher
            if plain == nil { plain = RawStorage(byteCount: Self.plainSize) }
        }
        let size = archive.catalog.size(index).map { Int(clamping: $0) }
        if stored {
            left = size ?? data.packedSize
            if data.pieces.isEmpty { left = 0 }
            if left == 0 { finished = true }
            return
        }
        left = size ?? .max
        usesRAR4 = data.rar4Version != nil
        do throws(BytesError) {
            if let version = data.rar4Version {
                if rar4 == nil {
                    // RAR4's largest dictionary is 4 MiB. PPMd's model (up to 257 MiB, stated in a block, not in the
                    // header) is limited per stream: `ppmdLimit`, which a stream's start takes.
                    rar4 = RAR4Decoder(maximumDictionarySize: Int(min(maximumDictionarySize, 4 << 20)), maximumPPMdMemory: Self.maximumPPMdModel)
                }
                try rar4!.reset(
                    for: RAR4Parameters(version: version, dictionarySize: data.dictionarySize), solid: continuing, decodedSize: size,
                    maximumPPMdMemory: ppmdLimit
                )
            } else {
                let parameters = RAR5Parameters(dictionarySize: data.dictionarySize, algorithm: data.extendedDistances ? .rar7 : .rar5)
                try decoder.reset(for: parameters, solid: continuing, decodedSize: size)
            }
        } catch .limitExceeded {
            finished = true
            throw .dictionaryTooLarge("", UInt64(data.dictionarySize))
        } catch {
            finished = true
            // A solid file's dictionary larger than its stream's window, or a stream continued after the memory went.
            throw .decoding(error, "")
        }
    }

    /// Appends the entry's next bytes to `output`, as many as fit.
    ///
    /// - Returns: `false` once the entry has no more (nothing was appended).
    mutating func read(into output: inout OutputRawSpan) throws(RarError) -> Bool {
        if finished { return false }
        let before = output.byteCount
        if stored {
            try readStored(into: &output)
        } else if left == 0 {
            // The size is reached: the rest of the file's data is decoded and dropped.
            try drain()
        } else {
            try readDecoded(into: &output)
        }
        produced += output.byteCount - before
        return output.byteCount > before || !finished
    }

    /// Reads the rest of the entry, dropping it: a file whose place is full (a solid stream's file read past, the end of
    /// a file decoded past its size, which goes into ``overrun``).
    mutating func drain() throws(RarError) {
        if finished { return }
        if stored {
            left = 0
            finished = true
            return
        }
        let room = scratch ?? RawStorage(byteCount: 1 << 16)
        scratch = room
        while !finished {
            // Unsafe: an output span over the reader's own scratch. Safe: only this reader uses it; what's written there
            // is dropped.
            try unsafe room.withOutputRawSpan(overwriting: 0..<room.byteCount) { output throws(RarError) in
                while output.freeCapacity > 0, !finished {
                    try readDecoded(into: &output, stopsAtSize: false)
                }
            }
        }
    }

    /// Whether the entry started is stored and unencrypted: its bytes are its packed bytes, so ``skip(_:)`` can seek.
    var canSeek: Bool { stored && cipher.value == nil }

    /// Skips the next `count` bytes of a stored, unencrypted entry (``canSeek``) without reading them: a contents read's
    /// range from past the entry's start. Their packed checksums aren't run (a reader that skips has no log).
    mutating func skip(_ count: Int) {
        precondition(canSeek, "only a stored, unencrypted entry seeks")
        var count = min(count, left)
        while count > 0, piece < pieceEnd {
            let range = archive.catalog.pieces[piece].range
            if offset == range.count {
                guard piece + 1 < pieceEnd else { break }
                piece += 1
                offset = 0
                enterPiece()
                continue
            }
            let step = min(count, range.count - offset)
            offset += step
            left -= step
            produced += step
            count -= step
        }
        if left == 0 { finished = true }
    }

    private mutating func readStored(into output: inout OutputRawSpan) throws(RarError) {
        if cipher.value != nil {
            // Decrypted, and cut at the size (the padding to 16 bytes dropped).
            while left > 0, output.freeCapacity > 0 {
                if plainStart == plainEnd, !fillPlain() {
                    // The packed data is shorter than the size: the rest never comes.
                    left = 0
                    break
                }
                let count = min(left, output.freeCapacity, plainEnd - plainStart)
                output.append(copying: plain!.bytes(plainStart..<(plainStart + count)))
                plainStart += count
                left -= count
            }
            if left == 0 { finished = true }
            return
        }
        while left > 0, output.freeCapacity > 0 {
            let range = archive.catalog.pieces[piece].range
            if offset == range.count {
                guard piece + 1 < pieceEnd else {
                    // The packed data is shorter than the size: the rest never comes.
                    left = 0
                    break
                }
                piece += 1
                offset = 0
                enterPiece()
                continue
            }
            let count = min(left, output.freeCapacity, range.count - offset)
            let start = range.lowerBound + offset
            let volume = Int(archive.catalog.pieces[piece].volume)
            readAhead.advance(archive.files[volume], from: start, to: range.upperBound)
            archive.withBytes(volume: volume, start..<(start + count)) { bytes in
                output.append(copying: bytes)
                pieceCheck.update(bytes)
            }
            offset += count
            left -= count
            if offset == range.count { leavePiece() }
        }
        if left == 0 {
            finished = true
        }
    }

    /// Decodes into `output` until it's full or the file is done (or, `stopsAtSize`, its size is reached); what's past
    /// the file's size goes into ``overrun`` instead.
    private mutating func readDecoded(into output: inout OutputRawSpan, stopsAtSize: Bool = true) throws(RarError) {
        while output.freeCapacity > 0, !finished {
            let before = output.byteCount
            let progress: TransformProgress
            if cipher.value != nil {
                // Encrypted: the decoder reads decrypted bytes (whole blocks; what it leaves unconsumed stays for the
                // next fill), told the input ended once the ciphertext has.
                if plainStart == plainEnd || needsMoreInput { _ = fillPlain() }
                let flush: TransformFlush = cipherEnded ? .finish : .none
                let room = plain!
                do throws(BytesError) {
                    progress = try transform(room.bytes(plainStart..<plainEnd), into: &output, flush: flush)
                } catch {
                    finished = true
                    throw failure(error)
                }
                plainStart += progress.consumed
                needsMoreInput = progress.status == .needsInput
            } else if piece < pieceEnd {
                let current = archive.catalog.pieces[piece]
                if offset == current.range.count, piece + 1 < pieceEnd {
                    piece += 1
                    offset = 0
                    enterPiece()
                    continue
                }
                let volume = Int(current.volume)
                let start = current.range.lowerBound + offset
                // A slice at a time: the decoder's work per call is bounded by it, as by the output's room.
                let end = min(current.range.upperBound, start + Self.inputSlice)
                let flush: TransformFlush = piece + 1 == pieceEnd && end == current.range.upperBound ? .finish : .none
                readAhead.advance(archive.files[volume], from: start, to: current.range.upperBound)
                do throws(BytesError) {
                    progress = try archive.withBytes(volume: volume, start..<end) { bytes throws(BytesError) in
                        let progress = try transform(bytes, into: &output, flush: flush)
                        // The packed checksum over what the decoder took, while it's in the cache.
                        pieceCheck.update(bytes.extracting(first: progress.consumed))
                        return progress
                    }
                } catch {
                    finished = true
                    throw failure(error)
                }
                if offset + progress.consumed == current.range.count { leavePiece() }
            } else {
                // No packed data at all (a header without a data area): the decoder is told the input ended, and
                // finishes the file (empty) as unrar does.
                do throws(BytesError) {
                    progress = try transform(RawSpan(), into: &output, flush: .finish)
                } catch {
                    finished = true
                    throw failure(error)
                }
            }
            if cipher.value == nil { offset += progress.consumed }
            let moved = output.byteCount - before
            if replaying { probe?.replayed(moved) } else { probe?.decoded(moved) }
            if moved > left {
                // Past the size: held apart, for the caller to check and give after the size's bytes (unrar writes it).
                let extra = moved - left
                do throws(RarError) {
                    try overrun.add(output.bytes.extracting(last: extra))
                } catch {
                    finished = true
                    throw error
                }
                output.removeLast(extra)
                left = 0
            } else if left != .max {
                left -= moved
            }
            if progress.status == .finished {
                finished = true
                return
            }
            if stopsAtSize, left == 0 { return }
        }
    }

    /// Whether an encrypted entry's ciphertext has all been taken (what's carried, under a block, is the padding's
    /// remains of a damaged entry: dropped).
    private var cipherEnded: Bool {
        piece >= pieceEnd || (piece == pieceEnd - 1 && offset == archive.catalog.pieces[piece].range.count)
    }

    /// Decrypts the encrypted entry's next ciphertext into `plain`, after what's left there unconsumed (moved to its
    /// start): the carried partial block, then the parts' bytes (their packed checksums run as they're copied), as many
    /// whole blocks as fit, decrypted in place; the rest carried.
    ///
    /// - Returns: Whether any bytes were added.
    private mutating func fillPlain() -> Bool {
        let room = plain!
        let capacity = room.byteCount
        let kept = plainEnd - plainStart
        // Unsafe: the reader's own buffer, written only here and while nothing else reads it. Safe: in bounds (each
        // range is within `capacity`), and the spans end with the closures.
        if kept > 0, plainStart > 0 {
            unsafe room.withMutableBytes(0..<capacity) { bytes in bytes.copyBytes(within: plainStart..<plainEnd, toByteOffset: 0) }
        }
        plainStart = 0
        var filled = kept
        if carryCount > 0 {
            let count = carryCount
            // Unsafe: the reader's buffer, as above (the carried bytes go after what's kept).
            unsafe room.withMutableBytes(filled..<(filled + count)) { bytes in
                bytes.copyBytes(from: carry.span.bytes.extracting(first: count), toByteOffset: 0)
            }
            filled += count
            carryCount = 0
        }
        while filled < capacity, piece < pieceEnd {
            let current = archive.catalog.pieces[piece]
            if offset == current.range.count {
                guard piece + 1 < pieceEnd else { break }
                piece += 1
                offset = 0
                enterPiece()
                continue
            }
            let count = min(capacity - filled, current.range.count - offset)
            let start = current.range.lowerBound + offset
            let volume = Int(current.volume)
            readAhead.advance(archive.files[volume], from: start, to: current.range.upperBound)
            let at = filled
            archive.withBytes(volume: volume, start..<(start + count)) { bytes in
                // Unsafe: the reader's buffer, as above (the part's bytes copied in, within `capacity`).
                unsafe room.withMutableBytes(at..<(at + count)) { target in target.copyBytes(from: bytes, toByteOffset: 0) }
                pieceCheck.update(bytes)
            }
            offset += count
            filled += count
            if offset == current.range.count { leavePiece() }
        }
        let blockSize = cipher.value!.blockSize
        let whole = (filled - kept) / blockSize * blockSize
        if whole > 0 {
            // Unsafe: the reader's buffer, as above (whole blocks decrypted in place).
            unsafe room.withMutableBytes(kept..<(kept + whole)) { bytes in cipher.value!.decrypt(&bytes) }
        }
        let rest = filled - kept - whole
        if rest > 0 {
            let from = kept + whole
            for index in 0..<rest {
                carry[index] = room.bytes(from..<filled).byte(at: index)
            }
            carryCount = rest
        }
        plainEnd = kept + whole
        return whole > 0
    }

    /// Starts the current piece's packed checksum (when there's a log and the piece has one).
    /// Most pieces have none (every file's last): only the tag is cleared for them, not the whole state rewritten.
    private mutating func enterPiece() {
        // An entry going on in the next volume: what it starts with there, before this one's end is near.
        if piece + 1 < pieceEnd {
            let after = archive.catalog.pieces[piece + 1], file = archive.files[Int(after.volume)]
            _ = file.readAhead(at: after.range.lowerBound, within: readAhead.readsWhole ? 0..<file.count : after.range)
        }
        if packedChecks != nil, piece < pieceEnd, archive.catalog.pieces[piece].check >= 0 {
            pieceCheck = archive.pieceChecksum(piece)
        } else {
            pieceCheck.clear()
        }
    }

    /// The current piece's bytes have all passed: a mismatch with its packed checksum is noted.
    private mutating func leavePiece() {
        if let packedChecks, !pieceCheck.matches() { packedChecks.record(entry: entry, piece: piece) }
        pieceCheck.clear()
    }
}

extension ArchiveStorage {
    /// The PPMd model entry `index`'s data starts by asking for (`RAR4Decoder.ppmdMemory`: RAR 2.9's first block, read
    /// from its first packed bytes, decrypted when it's encrypted), or 0: an LZ start, another version, or an entry that
    /// can't be read (its own failure says why). What a stream's budget adds to its window.
    func ppmdModel(_ index: Int) -> Int {
        let data = catalog.data(index)
        guard let version = data.rar4Version, version >= 29, !data.isStored, let first = data.pieces.first else { return 0 }
        let piece = catalog.pieces[first]
        let volume = Int(piece.volume)
        guard data.isEncrypted else {
            guard piece.range.count >= 2 else { return 0 }
            return withBytes(volume: volume, piece.range.lowerBound..<(piece.range.lowerBound + 2)) { RAR4Decoder.ppmdMemory(firstPackedBytes: $0) } ?? 0
        }
        guard piece.range.count >= 16, encryptionFailure(index, named: "") == nil, var decryption = decryption(index) else { return 0 }
        defer { secureZero(&decryption) }
        var block = InlineArray<16, UInt8>(repeating: 0)
        withBytes(volume: volume, piece.range.lowerBound..<(piece.range.lowerBound + 16)) { bytes in
            for offset in 0..<16 {
                block[offset] = bytes.byte(at: offset)
            }
        }
        do {
            var span = block.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            decryption.cipher.decrypt(&raw)
        }
        return RAR4Decoder.ppmdMemory(firstPackedBytes: block.span.bytes) ?? 0
    }
}

extension DataReader {
    /// Limits the PPMd models of the streams started from here on to `bytes` (a stream's start takes it: the decoder
    /// is kept, and frees a kept model larger than this).
    mutating func limitPPMd(to bytes: Int) {
        ppmdLimit = bytes
    }

    /// The model the last PPMd block refused (`limitExceeded`) asked for, or 0.
    var requestedPPMdMemory: Int {
        switch rar4 {
        case let decoder?: decoder.requestedPPMdMemory
        case nil: 0
        }
    }
}

package extension RarTestEncryption {
    /// How many words of entry `index`'s round keys (AES) are in the memory of a reader that started it, and in the same memory once the
    /// reader is gone.
    static func keyWords(startingEntry index: Int, of archive: RarArchive) throws(RarError) -> (reading: Int, gone: Int) {
        // Unsafe: memory for one reader, made here. Safe: initialized next, deinitialized once, read as raw bytes within its size, and
        // freed after the last read.
        let memory = UnsafeMutablePointer<DataReader>.allocate(capacity: 1)
        defer { unsafe memory.deallocate() }
        let raw = unsafe UnsafeRawBufferPointer(start: memory, count: MemoryLayout<DataReader>.size)
        unsafe memory.initialize(to: DataReader(archive: archive.storage))
        do throws(RarError) {
            try unsafe memory.pointee.start(index, continuing: false)
        } catch {
            unsafe memory.deinitialize(count: 1)
            throw error
        }
        let keys = unsafe memory.pointee.roundKeyWords
        func count() -> Int {
            stride(from: 0, through: raw.count - 8, by: 8).count { unsafe keys.contains(raw.loadUnaligned(fromByteOffset: $0, as: UInt64.self)) }
        }
        let reading = count()
        unsafe memory.deinitialize(count: 1)
        return (reading, count())
    }
}

private extension DataReader {
    /// The words of the entry's AES round keys: only those, since what `DataCipher` has room for past them isn't written, and holds whatever was
    /// on the stack. Without the words that have a byte below 16: padding isn't written either, and beside a small number it could be one.
    var roundKeyWords: Set<UInt64> {
        guard case let .aes(decryptor)? = cipher.value else { return [] }
        return withUnsafeBytes(of: decryptor) { bytes in
            // Unsafe: the decryptor's bytes. Safe: each word is read within them (15 round keys of 16 bytes come first).
            let words = stride(from: 0, to: 15 * 16, by: 8).map { unsafe bytes.loadUnaligned(fromByteOffset: $0, as: UInt64.self) }
            return Set(words.filter { word in withUnsafeBytes(of: word) { unsafe !$0.contains { $0 < 16 } } })
        }
    }
}
