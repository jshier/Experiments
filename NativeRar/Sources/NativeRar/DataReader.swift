internal import Bytes
internal import BytesCompression
internal import BytesCrypto
internal import Disk

/// A running checksum of an entry's data: its BLAKE2sp hash when it has one (unrar checks that instead of the CRC-32),
/// else its CRC-32, else nothing.
struct DataChecksum {
    private var crc = CRC32()
    private var blake: BLAKE2sp?
    private let expectedCRC: UInt32?
    private let expectedHash: [UInt8]?

    init(_ catalog: Catalog, _ index: Int) {
        (expectedCRC, expectedHash) = catalog.checksum(catalog.records[index])
        if expectedHash != nil { blake = BLAKE2sp() }
    }

    /// Whether there's anything to check.
    var isChecked: Bool { expectedHash != nil || expectedCRC != nil }

    mutating func update(_ bytes: RawSpan) {
        if expectedCRC != nil {
            crc.update(bytes)
        } else if expectedHash != nil {
            blake!.update(bytes)
        }
    }

    /// Throws if the data doesn't match (the entry's name is filled in by the caller).
    mutating func check() throws(RarError) {
        if let expectedCRC, crc.value != expectedCRC { throw .crcMismatch("", expected: expectedCRC, actual: crc.value) }
        if let expectedHash {
            let digest = blake!.finalize()
            for index in 0..<32 where digest[index] != expectedHash[index] {
                throw .hashMismatch("")
            }
        }
    }
}

/// Reads entries' data in archive order: a stored file's packed bytes, or what the RAR5 decoder makes of them (a solid
/// stream's files in turn, its window carried across them). Input is the mapped volumes, read in place; a split file's
/// parts are checked against their recorded packed checksums as they're passed.
///
/// A file's data is what unrar writes of it (`Unpack::UnpWriteData`): the decoder's output up to the declared size,
/// anything past it (the rest of a filtered block, which the decoder writes whole) dropped and not checksummed. The
/// decoder is still run to the file's end (it stops at the first write point past the size), so a solid stream's next
/// file continues where unrar's would.
///
/// One per worker, reused for every entry it reads: the decoder's memory is made once.
struct DataReader: ~Copyable {
    let archive: ArchiveStorage
    private var decoder = RAR5Decoder()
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
    /// Calls in a row that moved nothing: the decoder needs input it won't get.
    private var stalls = 0
    private var finished = true
    /// The entry's bytes produced so far (given to the caller).
    private(set) var produced = 0
    /// Pieces before this have been checked.
    private var checkedThrough = 0
    /// Room for output that's dropped (past a file's size, or a file drained).
    private var scratch: RawStorage?
    /// The volume and the offset in it that read-ahead has asked for up to.
    private var aheadVolume = -1
    private var aheadEnd = 0

    /// How far ahead of the reader its volume's pages are asked for: a cold archive's pages arrive while the decoder
    /// works instead of each stalling it on a fault (a solid stream decoded on one thread: 1.6 s → 1.05 s cold).
    static let readAhead = 32 << 20
    /// Pieces left shorter than this aren't read ahead: a small file's few pages cost less than the call.
    static let readAheadMinimum = 1 << 20

    /// Counts what the decoder produces, for tests.
    let probe: ExtractionProbe?

    init(archive: ArchiveStorage, probe: ExtractionProbe? = nil) {
        self.archive = archive
        self.probe = probe
    }

    /// Starts `index`'s data. A compressed entry continues the decoder's stream when `continuing` (a solid stream's
    /// file after its first); otherwise the decoder starts afresh.
    mutating func start(_ index: Int, continuing: Bool) throws(RarError) {
        let data = archive.catalog.data(index)
        entry = index
        produced = 0
        stalls = 0
        piece = data.pieces.lowerBound
        pieceEnd = data.pieces.upperBound
        offset = 0
        checkedThrough = data.pieces.lowerBound
        stored = data.isStored
        finished = false
        let size = archive.catalog.size(index).map { Int(clamping: $0) }
        if stored {
            left = size ?? data.packedSize
            if data.pieces.isEmpty { left = 0 }
            if left == 0 { finished = true }
            return
        }
        left = size ?? .max
        do throws(BytesError) {
            try decoder.start(dictionarySize: data.dictionarySize, extendedDistances: data.extendedDistances, solid: continuing, unpackedSize: size)
        } catch {
            finished = true
            // A dictionary over 64 GiB, or a solid file's larger than its stream's window.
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
    /// a file decoded past its size).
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
        let savedLeft = left
        left = .max
        defer { left = savedLeft }
        while !finished {
            // Unsafe: an output span over the reader's own scratch. Safe: only this reader uses it; what's written there
            // is dropped.
            try unsafe room.withOutputRawSpan(overwriting: 0..<room.byteCount) { output throws(RarError) in
                while output.freeCapacity > 0, !finished {
                    try readDecoded(into: &output)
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
            readAhead(volume: Int(archive.catalog.pieces[piece].volume), from: start, to: range.upperBound)
            archive.withBytes(volume: Int(archive.catalog.pieces[piece].volume), start..<(start + count)) { bytes in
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

    /// Decodes into `output` until it's full or the file is done; what's past the file's size is taken back out.
    private mutating func readDecoded(into output: inout OutputRawSpan) throws(RarError) {
        while output.freeCapacity > 0, !decoder.isFinished {
            let before = output.byteCount
            let consumed: Int
            let moved: Int
            if piece < pieceEnd {
                let current = archive.catalog.pieces[piece]
                if offset == current.range.count, piece + 1 < pieceEnd {
                    try checkPieces(through: piece)
                    piece += 1
                    offset = 0
                    continue
                }
                let start = current.range.lowerBound + offset
                let ended = piece + 1 == pieceEnd
                readAhead(volume: Int(current.volume), from: start, to: current.range.upperBound)
                do throws(BytesError) {
                    consumed = try archive.withBytes(volume: Int(current.volume), start..<current.range.upperBound) { bytes throws(BytesError) in
                        try decoder.decode(bytes, inputEnded: ended, into: &output)
                    }
                } catch {
                    finished = true
                    throw .decoding(error, "")
                }
            } else {
                // No packed data at all (a header without a data area): the decoder is told the input ended, and
                // finishes the file (empty) as unrar does.
                do throws(BytesError) {
                    consumed = try decoder.decode(RawSpan(), inputEnded: true, into: &output)
                } catch {
                    finished = true
                    throw .decoding(error, "")
                }
            }
            offset += consumed
            moved = output.byteCount - before
            probe?.decoded(moved)
            // Past the size: dropped (unrar writes a file up to its size).
            if moved > left {
                output.removeLast(moved - left)
                left = 0
            } else if left != .max {
                left -= moved
            }
            stalls = consumed == 0 && moved == 0 ? stalls + 1 : 0
            if stalls >= 3 {
                finished = true
                throw .decoding(.insufficientData, "")
            }
            if left == 0, !decoder.isFinished { break }
        }
        if decoder.isFinished {
            finished = true
            try checkPieces(through: pieceEnd - 1)
        }
    }

    /// Keeps ``readAhead`` bytes of `volume` asked for ahead of `start`, within the piece (which ends at `end`): asked
    /// again once the reader is within half a window of where the last ask ended.
    private mutating func readAhead(volume: Int, from start: Int, to end: Int) {
        let from: Int
        if volume == aheadVolume, start < aheadEnd {
            guard aheadEnd - start < Self.readAhead / 2 else { return }
            from = aheadEnd
        } else {
            guard end - start >= Self.readAheadMinimum else { return }
            from = start
        }
        let to = min(end, start + Self.readAhead)
        guard to > from else { return }
        archive.willNeed(volume: volume, from..<to)
        aheadVolume = volume
        aheadEnd = to
    }

    /// Checks every piece up to `last` whose checksum hasn't been: each part of a split file but the last.
    private mutating func checkPieces(through last: Int) throws(RarError) {
        let catalog = archive.catalog
        var index = checkedThrough
        while index <= last, index < pieceEnd - 1 {
            let piece = catalog.pieces[index]
            index += 1
            guard piece.check >= 0 else { continue }
            let check = catalog.checks[Int(piece.check)]
            let matches = archive.withBytes(volume: Int(piece.volume), piece.range) { bytes -> Bool in
                switch check {
                case let .crc(expected): return CRC32.checksum(bytes) == expected
                case let .blake2sp(expected):
                    let digest = BLAKE2sp.hash(bytes)
                    for byte in 0..<32 where digest[byte] != expected[byte] {
                        return false
                    }
                    return true
                }
            }
            guard matches else {
                finished = true
                throw .packedChecksumMismatch("", volume: archive.volumePaths[Int(piece.volume)].string)
            }
        }
        checkedThrough = max(checkedThrough, last + 1)
    }
}
