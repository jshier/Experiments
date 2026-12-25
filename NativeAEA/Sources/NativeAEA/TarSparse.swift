import Bytes
import Disk

// Sparse files in a tar: only the bytes between a file's holes are stored, one after another, and a map says where each
// piece goes. The forms read (GNU tar's manual, "Storing Sparse Files", and tar(5)):
//
// - GNU's type `S`: four pieces in the header (24 bytes each at 386, an offset and a count as 12-byte numbers), a flag at
//   482 that blocks of 21 more follow (each with its own flag at 504), the file's size at 483. The entry's size is its
//   pieces' bytes, without those blocks.
// - pax 0.0: `GNU.sparse.size`, then `GNU.sparse.offset` and `GNU.sparse.numbytes` for each piece.
// - pax 0.1: `GNU.sparse.size`, the pieces in one `GNU.sparse.map` (`offset,count,…`), the name in `GNU.sparse.name` (the
//   header's own says the entry is sparse, for readers that don't know).
// - pax 1.0 (what macOS's `tar` writes): `GNU.sparse.major`, `.minor`, `.name`, `.realsize`; the map starts the entry's
//   data: the pieces' count, then each one's offset and count, decimal, a line each, padded to a block.
//
// Writers end the map with an empty piece at the file's size, or one before it.
//
// A map that's wrong is its entry's problem: the entry's stored size is known, so the walk goes on past it.

/// A sparse entry being read: its map, and how much of its body has gone by.
struct TarSparse {
    enum Phase {
        /// GNU's blocks of more pieces.
        case blocks
        /// pax 1.0's map.
        case map
        /// The pieces' bytes.
        case data
    }

    /// The most pieces read: 32 MiB of map (a file of 256 GiB, half holes, in 64 KiB pieces).
    static let maximumPieceCount = 1 << 21
    /// Pieces reserved before they're read, whatever count the archive claims.
    private static let reservedPieceCount = 1 << 12

    /// pax records for the next entry say it's sparse.
    var isPending = false
    /// `GNU.sparse.major` and `.minor`: 1.0, or 0 for the older forms (which don't say).
    private var major = 0
    private var minor = 0
    /// The file's size, holes included.
    private(set) var size: Int?
    /// `GNU.sparse.name`, if there's one (its buffer reused, as the map's is).
    private(set) var name: [UInt8] = []
    private(set) var hasName = false
    /// The map, read a number at a time in any form.
    private(set) var map = SparseMap()

    private(set) var phase = Phase.data
    /// pax 1.0's map: numbers left (-1: the count is next), the number being read and its digits, the bytes so far.
    private var numbersLeft = -1
    private var number = 0
    private var digits = 0
    private var mapByteCount = 0

    /// The stored bytes given to the sink.
    var storedOffset = 0
    /// What's wrong with the entry's records or its map, the first thing: its bytes are passed over then.
    var problem: AEAError?

    /// Whether pax's records are 1.0's, whose map starts the data.
    var hasMapInData: Bool { major == 1 }

    private static func invalid(_ problem: String) -> AEAError { .invalidArchive("a sparse file \(problem)") }

    /// After an entry: nothing pending, a large map's memory given back.
    mutating func reset() {
        var fresh = TarSparse()
        swap(&fresh, &self)
        // The buffers, emptied, from the entry's state (which goes: no copy).
        swap(&map, &fresh.map)
        map.removeAll()
        swap(&name, &fresh.name)
        name.removeAll(keepingCapacity: true)
    }

    private mutating func append(_ value: Int) throws(AEAError) {
        guard map.numbers.count < 2 * Self.maximumPieceCount else { throw .unsupportedArchive("a sparse file of more than \(Self.maximumPieceCount) pieces") }
        map.append(value)
    }

    // MARK: pax

    /// A decimal number of up to 63 bits.
    private static func decimal(_ digits: ArraySlice<UInt8>) throws(AEAError) -> Int {
        var value = 0
        guard !digits.isEmpty else { throw invalid("whose map has an empty number") }
        for digit in digits {
            value = try appending(digit, to: value)
        }
        return value
    }

    @inline(__always)
    private static func appending(_ character: UInt8, to value: Int) throws(AEAError) -> Int {
        guard let digit = character.asciiDigitValue else { throw invalid("whose map isn't numbers") }
        let (tens, overflowed) = value.multipliedReportingOverflow(by: 10)
        let (sum, overflowedToo) = tens.addingReportingOverflow(Int(digit))
        guard !overflowed, !overflowedToo else { throw invalid("with a number past 63 bits") }
        return sum
    }

    /// A pax record whose key is `GNU.sparse.` and `key`.
    mutating func apply(key: ArraySlice<UInt8>, value: ArraySlice<UInt8>) {
        isPending = true
        do throws(AEAError) {
            try read(key: key, value: value)
        } catch {
            if problem == nil { problem = error }
        }
    }

    private mutating func read(key: ArraySlice<UInt8>, value: ArraySlice<UInt8>) throws(AEAError) {
        func isKey(_ name: StaticString) -> Bool { key.span.bytes.bytesEqual(name.bytes) }
        if isKey("size") || isKey("realsize") {
            size = try Self.decimal(value)
        } else if isKey("name") {
            name.removeAll(keepingCapacity: true)
            name.append(contentsOf: value)
            hasName = true
        } else if isKey("offset") {
            guard map.numbers.count % 2 == 0 else { throw Self.invalid("with a piece's offset and no count") }
            try append(Self.decimal(value))
        } else if isKey("numbytes") {
            guard map.numbers.count % 2 == 1 else { throw Self.invalid("with a piece's count and no offset") }
            try append(Self.decimal(value))
        } else if isKey("map") {
            map.removeAll()
            guard !value.isEmpty else { return }
            var start = value.startIndex
            while let comma = value[start...].firstIndex(of: 0x2C) {
                try append(Self.decimal(value[start..<comma]))
                start = comma + 1
            }
            try append(Self.decimal(value[start...]))
        } else if isKey("major") {
            major = try Self.decimal(value)
        } else if isKey("minor") {
            minor = try Self.decimal(value)
        }
        // (`numblocks` says what the map does.)
    }

    /// Starts reading pax 1.0's map, or takes the older forms' as they are.
    ///
    /// - Parameter stored: The entry's bytes in the archive.
    mutating func beginPAX(stored: Int) throws(AEAError) {
        guard problem == nil else { return }
        guard (major == 1 || major == 0) && minor <= (major == 1 ? 0 : 1) else {
            throw .unsupportedArchive("sparse files in a tar of a newer form (GNU.sparse \(major).\(minor))")
        }
        guard size != nil else { throw Self.invalid("without its size") }
        guard hasMapInData else { return try complete(stored: stored) }
        map.removeAll()
        phase = .map
    }

    /// Reads pax 1.0's map from the entry's data.
    ///
    /// - Parameters:
    ///   - bytes: The entry's next bytes.
    ///   - stored: The entry's bytes in the archive, the map's included.
    /// - Returns: How many of the bytes were the map's; once it ends, ``phase`` is `data`.
    mutating func readMap(_ bytes: RawSpan, stored: Int) throws(AEAError) -> Int {
        var index = 0
        while numbersLeft != 0 {
            guard index < bytes.byteCount else {
                mapByteCount += index
                return index
            }
            let byte = bytes.byte(at: index)
            index += 1
            if byte != 0x0A {
                number = try Self.appending(byte, to: number)
                digits += 1
                continue
            }
            guard digits > 0 else { throw Self.invalid("whose map has an empty number") }
            if numbersLeft < 0 {
                // A piece takes four bytes of map at least.
                guard number <= stored / 4 else { throw Self.invalid("whose map is longer than its entry") }
                guard number <= Self.maximumPieceCount else { throw .unsupportedArchive("a sparse file of more than \(Self.maximumPieceCount) pieces") }
                numbersLeft = 2 * number
                map.reservePieces(min(number, Self.reservedPieceCount))
            } else {
                map.append(number)
                numbersLeft -= 1
            }
            number = 0
            digits = 0
        }
        // The rest of its last block.
        let left = min(-(mapByteCount + index) & (Tar.blockSize - 1), bytes.byteCount - index)
        index += left
        mapByteCount += index
        if mapByteCount & (Tar.blockSize - 1) == 0 { try complete(stored: stored - mapByteCount) }
        return index
    }

    // MARK: GNU

    /// After the last block, whatever was in them.
    mutating func endBlocks() { phase = .data }

    /// Reads a type `S` header's pieces and size.
    ///
    /// - Parameters:
    ///   - header: The header's 512 bytes.
    ///   - stored: The entry's bytes in the archive.
    mutating func beginGNU(_ header: RawSpan, stored: Int) throws(AEAError) {
        map.removeAll()
        // (First: they're passed over whatever is wrong with the rest.)
        if header.byte(at: 482) != 0 { phase = .blocks }
        size = try Tar.number(header.extracting(483..<495))
        try readPieces(header.extracting(386..<482))
        if phase != .blocks { try complete(stored: stored) }
    }

    /// Reads a block of more pieces.
    ///
    /// - Returns: Whether another follows; if not, ``phase`` is `data`, or there's a ``problem``.
    mutating func readBlock(_ block: RawSpan, stored: Int) -> Bool {
        let isLast = block.byte(at: 504) == 0
        if problem == nil {
            do throws(AEAError) {
                try readPieces(block.extracting(0..<504))
                if isLast { try complete(stored: stored) }
            } catch {
                problem = error
            }
        }
        return !isLast
    }

    /// Reads pieces of 24 bytes, to the first with no offset (a NUL).
    private mutating func readPieces(_ fields: RawSpan) throws(AEAError) {
        for start in stride(from: 0, to: fields.byteCount, by: 24) {
            guard fields.byte(at: start) != 0 else { return }
            try append(Tar.number(fields.extracting(start..<(start + 12))))
            try append(Tar.number(fields.extracting((start + 12)..<(start + 24))))
        }
    }

    /// Ends the map: checked against the file's size and the bytes stored.
    private mutating func complete(stored: Int) throws(AEAError) {
        guard let size, map.end(at: size) else { throw Self.invalid("whose pieces are out of order, overlap, or are past its end") }
        guard map.storedByteCount == stored else { throw Self.invalid("whose pieces hold \(map.storedByteCount) bytes, of \(stored) stored") }
        phase = .data
    }
}

extension TarWalker {
    /// An entry's header as the walk gives it to the sink: its attributes and ACL, the buffer it was in, and where it starts
    /// in the stream (with the records before it, for an entry that can't be read without them).
    typealias Made = (entry: AAEntryHeader, attributes: [UInt8], accessControlList: [UInt8], buffer: Int, start: Int)

    /// A sparse file's header read: its map is taken from it, or comes first in the body.
    ///
    /// - Parameters:
    ///   - made: The entry, with its stored size.
    ///   - block: The header's 512 bytes.
    /// - Returns: The body's size: the entry's, or a first block of GNU's map.
    mutating func beginSparse(_ made: consuming Made, block: RawSpan, isGNU: Bool) -> Int {
        let stored = made.entry.blobByteCount
        do throws(AEAError) {
            if isGNU { try sparse.beginGNU(block, stored: stored) } else { try sparse.beginPAX(stored: stored) }
        } catch {
            sparse.problem = error
        }
        made.entry.isSparse = true
        made.entry.data = AAHeaderRange(offset: 0, count: sparse.size ?? 0)
        guard sparse.phase != .data || sparse.problem != nil else {
            emitted = made
            return stored
        }
        held = made
        return sparse.phase == .blocks ? Tar.blockSize : stored
    }

    /// The next bytes of a sparse file's body: the rest of its map, then its pieces'.
    ///
    /// - Parameters:
    ///   - bytes: The bytes, `offset` bytes into buffer `buffer`.
    ///   - position: Where they are in the stream.
    ///   - bodyEnd: Where the body ends, as far as it's known.
    /// - Returns: Where the body ends: later, after a block of GNU's map.
    nonisolated(nonsending) mutating func sparseBody<Sink: ArchiveSink & ~Copyable>(
        _ bytes: RawSpan, offset: Int, position: Int, bodyEnd: Int, buffer: Int, segment: Int, into sink: inout Sink
    ) async throws(AEAError) -> Int {
        var taken = 0, bodyEnd = bodyEnd
        if sparse.phase != .data {
            guard let stored = held?.entry.blobByteCount else { return bodyEnd }
            if sparse.phase == .blocks {
                // One block at a time: the body's end is this one's, until its flag says what follows.
                gathered.append(copying: bytes)
                guard gathered.count == Tar.blockSize else { return bodyEnd }
                if sparse.readBlock(gathered.span.bytes, stored: stored) {
                    bodyEnd += Tar.blockSize
                } else {
                    bodyEnd += stored
                    sparse.endBlocks()
                }
                gathered.removeAll(keepingCapacity: true)
                taken = bytes.byteCount
            } else if sparse.problem == nil {
                do throws(AEAError) {
                    taken = try sparse.readMap(bytes, stored: stored)
                } catch {
                    sparse.problem = error
                }
            }
            // One whose map is wrong stays held: said once its bytes have gone by (``endHeld(into:)``).
            guard sparse.phase == .data, sparse.problem == nil, var made = held.take() else { return bodyEnd }
            // Known only now: the data's place, and its size without the map.
            made.entry.byteCount = position + taken - made.start
            made.entry.blobByteCount = bodyEnd - (position + taken)
            sink.entryStarts(at: made.start)
            try await give(made, into: &sink)
            entryOpen = true
        }
        if taken < bytes.byteCount, sparse.problem == nil {
            let count = bytes.byteCount - taken
            try await sink.sparseData(
                bytes.extracting(taken..<bytes.byteCount), offset: offset + taken, storedOffset: sparse.storedOffset, buffer: buffer, segment: segment
            )
            sparse.storedOffset += count
        }
        return bodyEnd
    }

    /// The end of a sparse file the sink hasn't been given, since its map is wrong: given now, with what's wrong.
    nonisolated(nonsending) mutating func endHeld<Sink: ArchiveSink & ~Copyable>(into sink: inout Sink) async throws(AEAError) {
        guard let made = held.take() else { return }
        let problem = sparse.problem ?? .invalidArchive("a sparse file whose map is longer than its entry")
        sparse.reset()
        let bytes = entryBytes
        sink.entryStarts(at: made.start)
        try await sink.damagedEntry(made.entry, header: bytes.span.bytes, buffer: made.buffer, problem)
        try await sink.endEntry()
    }
}
