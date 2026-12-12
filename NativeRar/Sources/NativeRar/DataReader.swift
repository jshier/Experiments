internal import Bytes
internal import BytesCompression
internal import BytesCrypto
internal import Disk

/// A running checksum of an entry's data: its BLAKE2sp hash when it has one (unrar checks that instead of the CRC-32),
/// else its CRC-32, else nothing.
///
/// An encrypted entry whose record says so (`FHEXTRA_CRYPT_HASHMAC`) stores its checksum MAC'd with the hash key the
/// password derives: given the key, the checksum computed is converted the same way before it's compared (unrar's
/// `ConvertHashToMAC`). Nothing passes a key until decryption exists.
enum DataChecksum {
    case none
    case crc(CRC32, expected: UInt32, hashKey: Digest32?)
    case blake2sp(BLAKE2sp, expected: Digest32, hashKey: Digest32?)

    /// Entry `index`'s checksum, MAC'd with `hashKey` when given (an encrypted entry's, its record saying so).
    init(_ catalog: Catalog, _ index: Int, hashKey: Digest32? = nil) {
        switch catalog.checksum(catalog.records[index]) {
        case let (_, hash?): self = .blake2sp(BLAKE2sp(), expected: hash, hashKey: hashKey)
        case let (crc?, nil): self = .crc(CRC32(), expected: crc, hashKey: hashKey)
        case (nil, nil): self = .none
        }
    }

    /// Whether there's anything to check.
    var isChecked: Bool {
        if case .none = self { return false }
        return true
    }

    mutating func update(_ bytes: RawSpan) {
        switch self {
        case .none:
            break
        case .crc(var crc, let expected, let key):
            crc.update(bytes)
            self = .crc(crc, expected: expected, hashKey: key)
        case .blake2sp(var hash, let expected, let key):
            hash.update(bytes)
            self = .blake2sp(hash, expected: expected, hashKey: key)
        }
    }

    /// Throws if the data, followed by what the decoder produced past the entry's size (`overrun`, which unrar writes
    /// and checksums), doesn't match (the entry's name is filled in by the caller).
    func check(overrun: borrowing Overrun = Overrun()) throws(RarError) {
        switch self {
        case .none:
            return
        case .crc(var crc, let expected, let key):
            if overrun.count > 0 { crc.update(overrun.bytes.span.bytes) }
            var actual = crc.value
            if let key { actual = Self.mac(crc: actual, key: key) }
            if actual != expected { throw .crcMismatch("", expected: expected, actual: actual) }
        case .blake2sp(var hash, let expected, let key):
            if overrun.count > 0 { hash.update(overrun.bytes.span.bytes) }
            var digest = Digest32(hash.finalize())
            if let key { digest = Self.mac(digest, key: key) }
            if digest != expected { throw .hashMismatch("") }
        }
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
/// stream's files in turn, its window carried across them). Input is the mapped volumes, read in place; a split file's
/// parts are checked against their recorded packed checksums as they're passed.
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
    /// Pieces before this have been checked.
    private var checkedThrough = 0
    /// Room for output that's dropped (past a file's size, or a file drained).
    private var scratch: RawStorage?
    /// Keeps the volume being read asked for ahead of the reader: a cold archive's pages arrive while the decoder works
    /// instead of each stalling it on a fault (a solid stream decoded on one thread: 1.6 s → 1.05 s cold). Disk's
    /// defaults: 32 MiB ahead, pieces under 1 MiB not at all (a small file's few pages cost less than the call).
    private var readAhead = MappedFile.ReadAhead()

    /// The most input given to the decoder in one call: its work per call is bounded by this and the output's room.
    static let inputSlice = 4 << 20

    /// Counts what the decoder produces, for tests.
    let probe: ExtractionProbe?

    /// A reader of `archive`'s entries.
    ///
    /// - Parameters:
    ///   - maximumDictionarySize: The largest dictionary a file may need: one past it fails with
    ///     ``RarError/dictionaryTooLarge(_:_:)`` before its window is made (``RarExtractionOptions/maximumDictionarySize``,
    ///     4 GiB by default).
    ///   - probe: Counts what the decoder produces, for tests.
    init(archive: ArchiveStorage, maximumDictionarySize: UInt64 = 4 << 30, probe: ExtractionProbe? = nil) {
        self.archive = archive
        self.probe = probe
        // The decoder's own ceiling is 64 GiB (larger dictionaries are an unsupported method, found before decoding).
        decoder = RAR5Decoder(maximumDictionarySize: Int(min(maximumDictionarySize, UInt64(RAR5Parameters.maximumDictionarySize))))
    }

    /// Gives back the decoder's window and filter memory (a large window goes back to the system at once): after a
    /// stream with a large dictionary. The next entry must start a stream (not continue one).
    mutating func releaseMemory() {
        decoder.releaseMemory()
    }

    /// Starts `index`'s data. A compressed entry continues the decoder's stream when `continuing` (a solid stream's
    /// file after its first); otherwise the decoder starts afresh.
    ///
    /// - Throws: ``RarError/dictionaryTooLarge(_:_:)`` for a dictionary over the reader's limit;
    ///   ``RarError/decoding(_:_:)`` for a solid file's dictionary larger than its stream's window (`invalidValue`).
    mutating func start(_ index: Int, continuing: Bool) throws(RarError) {
        let catalog = archive.catalog
        let data = catalog.data(index)
        entry = index
        produced = 0
        piece = data.pieces.lowerBound
        pieceEnd = data.pieces.upperBound
        offset = 0
        checkedThrough = data.pieces.lowerBound
        stored = data.isStored
        finished = false
        overrun = Overrun()
        let size = catalog.size(index).map { Int(clamping: $0) }
        if stored {
            left = size ?? data.packedSize
            if data.pieces.isEmpty { left = 0 }
            if left == 0 { finished = true }
            return
        }
        left = size ?? .max
        do throws(BytesError) {
            let parameters = RAR5Parameters(dictionarySize: data.dictionarySize, algorithm: data.extendedDistances ? .rar7 : .rar5)
            try decoder.reset(for: parameters, solid: continuing, decodedSize: size)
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
            try checkPieces(through: pieceEnd - 1)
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

    private mutating func readStored(into output: inout OutputRawSpan) throws(RarError) {
        while left > 0, output.freeCapacity > 0 {
            let range = archive.catalog.pieces[piece].range
            if offset == range.count {
                guard piece + 1 < pieceEnd else {
                    // The packed data is shorter than the size: the rest never comes.
                    left = 0
                    break
                }
                try checkPieces(through: piece)
                piece += 1
                offset = 0
                continue
            }
            let count = min(left, output.freeCapacity, range.count - offset)
            let start = range.lowerBound + offset
            let volume = Int(archive.catalog.pieces[piece].volume)
            readAhead.advance(archive.volumes[volume].file, from: start, to: range.upperBound)
            archive.withBytes(volume: volume, start..<(start + count)) { bytes in
                output.append(copying: bytes)
            }
            offset += count
            left -= count
        }
        if left == 0 {
            finished = true
            try checkPieces(through: pieceEnd - 1)
        }
    }

    /// Decodes into `output` until it's full or the file is done (or, `stopsAtSize`, its size is reached); what's past
    /// the file's size goes into ``overrun`` instead.
    private mutating func readDecoded(into output: inout OutputRawSpan, stopsAtSize: Bool = true) throws(RarError) {
        while output.freeCapacity > 0, !finished {
            let before = output.byteCount
            let progress: TransformProgress
            if piece < pieceEnd {
                let current = archive.catalog.pieces[piece]
                if offset == current.range.count, piece + 1 < pieceEnd {
                    try checkPieces(through: piece)
                    piece += 1
                    offset = 0
                    continue
                }
                let volume = Int(current.volume)
                let start = current.range.lowerBound + offset
                // A slice at a time: the decoder's work per call is bounded by it, as by the output's room.
                let end = min(current.range.upperBound, start + Self.inputSlice)
                let flush: TransformFlush = piece + 1 == pieceEnd && end == current.range.upperBound ? .finish : .none
                readAhead.advance(archive.volumes[volume].file, from: start, to: current.range.upperBound)
                do throws(BytesError) {
                    progress = try archive.withBytes(volume: volume, start..<end) { bytes throws(BytesError) in
                        try decoder.transform(bytes, into: &output, flush: flush)
                    }
                } catch {
                    finished = true
                    throw .decoding(error, "")
                }
            } else {
                // No packed data at all (a header without a data area): the decoder is told the input ended, and
                // finishes the file (empty) as unrar does.
                do throws(BytesError) {
                    progress = try decoder.transform(RawSpan(), into: &output, flush: .finish)
                } catch {
                    finished = true
                    throw .decoding(error, "")
                }
            }
            offset += progress.consumed
            let moved = output.byteCount - before
            probe?.decoded(moved)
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
                try checkPieces(through: pieceEnd - 1)
                return
            }
            if stopsAtSize, left == 0 { return }
        }
    }

    /// Checks every piece up to `last` whose checksum hasn't been: each part of a split file but the last.
    private mutating func checkPieces(through last: Int) throws(RarError) {
        var index = checkedThrough
        while index <= last, index < pieceEnd - 1 {
            guard archive.pieceMatches(index) else {
                finished = true
                throw .packedChecksumMismatch("", volume: archive.volumes[Int(archive.catalog.pieces[index].volume)].path.string)
            }
            index += 1
        }
        checkedThrough = max(checkedThrough, last + 1)
    }
}
