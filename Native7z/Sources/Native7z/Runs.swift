internal import Bytes
internal import BytesCompression
internal import BytesCrypto
internal import Disk

// A folder cut into runs that are decoded apart from each other, each by a decoder of its own: LZMA2 at its dictionary resets, 7-Zip-zstd's Brotli and LZ4 at
// their chunks. Behind 7zAES too, whose blocks each need only the one before, and before a filter, where the filter can start afresh.

/// How a run of a folder's packed bytes is decoded apart from the rest.
enum RunFormat: Sendable, Hashable {
    /// Chunks from a dictionary reset on.
    case lzma2(dictionarySize: Int)
    /// 7-Zip-zstd's Brotli chunks.
    case brotli
    /// LZ4 frames.
    case lz4
}

/// The coders of a folder that can be cut into runs: a compressor over the folder's pack stream or 7zAES's output, and a filter or none.
struct RunChain: Sendable {
    /// 7zAES, by its properties' range in ``Database/properties``, and the pack stream, all of it.
    struct Cipher: Sendable {
        var properties: Range<Int>
        var stream: Range<Int>
    }

    var format: RunFormat
    var filter: Filter?
    var cipher: Cipher?
}

extension ExtractionLayout {
    /// A part of a folder's output decoded on its own.
    struct Run: Sendable {
        /// The folder's output it decodes.
        var output: Range<Int>
        /// Its packed bytes in the archive (7zAES's output is as long as its input: a place in one is the same in the other), for a decoder of its own;
        /// `nil`: the whole folder, through its coders.
        var packed: Range<Int>?
        /// What the compressor decodes before ``output``: the run before this one ends there.
        var lead = 0
        /// What ``packed`` decodes to: ``lead``, and the run's output less its ``tail``.
        var decodedCount = 0
        /// The end of ``output``, from the next run's first block, before the filter: that run's ``lead``.
        var tail: [UInt8] = []
    }

    /// A folder of one compressor (with 7zAES before it, a filter after it, or neither) over one pack stream, cut where decoding can start afresh into runs, each
    /// decodable on its own. `nil` for any other folder, or one that makes a single run. Extraction's segments and verification's items both.
    ///
    /// - Parameter minimumSegment: The least output of a run of blocks (the last may be shorter). For the formats other than LZMA2, no more than
    ///   ``chunkRunSize``: 7-Zip-zstd decodes each chunk on a thread.
    static func independentRuns(
        _ folder: Folder, in archive: ArchiveStorage, size: Int, minimumSegment: Int
    ) -> (chain: RunChain, runs: [Run])? {
        let database = archive.database
        var position = folder.mainCoder, filter: Filter?
        let last = database.coders[folder.coders.lowerBound + position]
        if Filter.isFilter(last.method) {
            guard let next = source(folder, database, of: position), let made = try? Filter(method: last.method, properties: database.properties[last.properties]),
                  made.kind.canStartAfresh else { return nil }
            (position, filter) = (next, made)
        }
        guard let (compressor, stream, packedSize, count) = compressor(folder, database, at: position), folder.coders.count == count + (filter == nil ? 0 : 1) else { return nil }
        // A filter puts out what it takes in: a header that says otherwise is for the folder's decoder to refuse.
        guard filter == nil || database.unpackSizes[folder.unpackSizes.lowerBound + position] == size else { return nil }
        var chain = compressor
        chain.filter = filter
        return runs(of: chain, stream, packedSize: packedSize, in: archive, size: size, minimumSegment: minimumSegment).map { (chain, $0) }
    }

    /// The runs of what `chain` decodes from the pack stream `packed`, `size` bytes; `nil` when it's one.
    private static func runs(of chain: RunChain, _ packed: Range<Int>, packedSize: Int, in archive: ArchiveStorage, size: Int, minimumSegment: Int) -> [Run]? {
        guard let cipher = chain.cipher else { return cut(PackedStream(archive.parts, packed), chain, in: archive, size: size, minimumSegment: minimumSegment) }
        guard let stream = PackedStream(archive, packed, count: packedSize, cipher: cipher) else { return nil }
        // The walk decrypts, on this stack.
        return erasingDeadStack { cut(stream, chain, in: archive, size: size, minimumSegment: minimumSegment) }
    }

    /// The coder whose output input `input` of coder `position` reads, both the folder's; `nil` for a pack stream.
    private static func source(_ folder: Folder, _ database: Database, of position: Int, input: Int = 0) -> Int? {
        let source = Int(database.inputSources[folder.inputSources.lowerBound + database.coders[folder.coders.lowerBound + position].firstInput + input])
        return source < 0 ? nil : source
    }

    /// The compressor at `position` of a folder, with 7zAES before it or not, over one of its pack streams; `nil` for any other coder.
    private static func compressor(_ folder: Folder, _ database: Database, at position: Int) -> (chain: RunChain, stream: Range<Int>, packedSize: Int, coders: Int)? {
        let coder = database.coders[folder.coders.lowerBound + position]
        let format: RunFormat
        switch coder.method {
        case Coder.Method.lzma2:
            guard let byte = database.properties[coder.properties].first else { return nil }
            format = .lzma2(dictionarySize: FolderDecoder.lzma2DictionarySize(byte))
        case Coder.Method.brotli: format = .brotli
        case Coder.Method.lz4: format = .lz4
        default: return nil
        }
        /// The pack stream coder `position` reads.
        func packStream(_ position: Int) -> Range<Int>? {
            let input = Int32(database.coders[folder.coders.lowerBound + position].firstInput)
            guard let packed = folder.packedInputs.firstIndex(where: { database.packedInputs[$0] == input }) else { return nil }
            let stream = folder.firstPackStream + (packed - folder.packedInputs.lowerBound)
            return database.packOffsets[stream]..<database.packOffsets[stream + 1]
        }
        guard let before = source(folder, database, of: position) else {
            guard let stream = packStream(position) else { return nil }
            return (RunChain(format: format, filter: nil, cipher: nil), stream, stream.count, 1)
        }
        let cipher = database.coders[folder.coders.lowerBound + before]
        guard cipher.method == Coder.Method.aes, let stream = packStream(before) else { return nil }
        return (
            RunChain(format: format, filter: nil, cipher: .init(properties: cipher.properties, stream: stream)), stream,
            database.unpackSizes[folder.unpackSizes.lowerBound + before], 2
        )
    }

    /// A folder whose last coder can't start in the middle (Delta, BCJ2) but whose compressor can: that coder's own, or BCJ2's main stream's.
    struct Staged {
        /// The compressor, by its place in the folder.
        var coder: Int
        var chain: RunChain
        var runs: [Run]
    }

    /// `folder`, whose output is needed up to `end`, as a ``Staged`` one; `nil` for others. Its runs are ``Stages/leastRun`` at least, whatever
    /// `minimumSegment` says.
    static func stagedRuns(_ folder: Folder, in archive: ArchiveStorage, end: Int, minimumSegment: Int) -> Staged? {
        let database = archive.database
        let last = database.coders[folder.coders.lowerBound + folder.mainCoder]
        guard last.method == Coder.Method.delta || last.method == Coder.Method.bcj2, let position = source(folder, database, of: folder.mainCoder),
              let (chain, stream, packedSize, _) = compressor(folder, database, at: position) else { return nil }
        let size = database.unpackSizes[folder.unpackSizes.lowerBound + position]
        guard let runs = runs(of: chain, stream, packedSize: packedSize, in: archive, size: size, minimumSegment: max(minimumSegment, Stages.leastRun)) else { return nil }
        // Neither coder reads more than it writes.
        return Staged(coder: position, chain: chain, runs: Array(runs.prefix { $0.output.lowerBound < max(end, 1) }))
    }

    /// ``runs(of:_:packedSize:in:size:minimumSegment:)`` once the pack stream can be read.
    private static func cut(_ stream: PackedStream, _ chain: RunChain, in archive: ArchiveStorage, size: Int, minimumSegment: Int) -> [Run]? {
        let blocks: [(start: Int, unpacked: Int)]?, least: Int
        switch chain.format {
        case .lzma2:
            blocks = stream.isEncrypted ? lzma2Blocks(stream, size: size) : lzma2Blocks(archive.parts, stream.range, size: size)
            least = minimumSegment
        case .brotli, .lz4:
            blocks = framedChunks(stream, size: size, isBrotli: chain.format == .brotli)
            least = min(minimumSegment, chunkRunSize)
        }
        guard let blocks else { return nil }
        return runs(blocks, of: chain, stream, in: archive, size: size, minimumSegment: least)
    }

    /// The least output of a run of Brotli or LZ4 chunks: less than the 3 MiB and 4 MiB 7-Zip-zstd cuts at its default
    /// levels, so only smaller ones are put together.
    static let chunkRunSize = 3 << 20

    /// How much of a block is looked through for a place where a filter can start afresh: code has one within a few bytes.
    static let leadLimit = 4096

    /// `blocks` (each decodable on its own, over `stream`) put together into runs of at least `minimumSegment` bytes
    /// of output (the last may be shorter); `nil` when that makes one.
    ///
    /// A run starts at a block. Its output starts there too, or before a filter where that one can start: what's before that is the
    /// ``Run/tail`` of the run before. Where it can't within ``leadLimit`` bytes, the runs stay one.
    private static func runs(
        _ blocks: [(start: Int, unpacked: Int)], of chain: RunChain, _ stream: PackedStream, in archive: ArchiveStorage, size: Int, minimumSegment: Int
    ) -> [Run]? {
        guard blocks.count >= 2 else { return nil }
        /// Where block `index` starts, or the end of them all.
        func start(_ index: Int) -> (packed: Int, unpacked: Int) {
            index < blocks.count ? (stream.range.lowerBound + blocks[index].start, blocks[index].unpacked) : (stream.range.lowerBound + stream.count, size)
        }
        var runs: [Run] = []
        runs.reserveCapacity(min(blocks.count, size / max(minimumSegment, 1) + 1))
        let finder = chain.filter.map { LeadFinder(chain: chain, filter: $0, stream: stream, archive: archive) }
        var from = start(0), lead: [UInt8] = []
        for next in 1...blocks.count {
            let end = start(next)
            guard end.unpacked - from.unpacked >= minimumSegment || next == blocks.count else { continue }
            var nextLead: [UInt8] = []
            if next < blocks.count, finder != nil {
                let after = start(next + 1)
                guard let found = finder!.lead(of: Run(output: end.unpacked..<after.unpacked, packed: end.packed..<after.packed, decodedCount: after.unpacked - end.unpacked)) else { continue }
                nextLead = found
            }
            runs.append(Run(
                output: (from.unpacked + lead.count)..<(end.unpacked + nextLead.count), packed: from.packed..<end.packed, lead: lead.count,
                decodedCount: end.unpacked - from.unpacked, tail: nextLead
            ))
            (from, lead) = (end, nextLead)
        }
        return runs.count > 1 ? runs : nil
    }

    /// Finds where in a block a filter can start afresh.
    private final class LeadFinder {
        private let filter: Filter
        /// The compressor alone.
        private let chain: RunChain
        private let stream: PackedStream
        private let decoder: RunDecoder
        private var starts = Decompressor()
        private let buffer = RawStorage(byteCount: ExtractionLayout.leadLimit + Decompressor.startSlack)

        init(chain: RunChain, filter: Filter, stream: PackedStream, archive: ArchiveStorage) {
            self.filter = filter
            self.stream = stream
            self.chain = RunChain(format: chain.format, filter: nil, cipher: chain.cipher)
            decoder = RunDecoder(archive: archive, readsWhole: false)
        }

        /// The bytes of `block` before that place; `nil` if there's none.
        func lead(of block: Run) -> [UInt8]? {
            let aligned = filter.kind.alignedStart(from: block.output.lowerBound)
            if aligned == 0 { return [] }
            // What's wrong with it is for its decoding to say.
            guard let count = try? start(of: block, count: min(block.output.count, aligned ?? ExtractionLayout.leadLimit)) else { return nil }
            let storage = buffer, bytes = storage.bytes(0..<count)
            // (Not `??`, whose closure can't take the span.)
            let found = aligned == nil ? filter.kind.freshStart(in: bytes, at: block.output.lowerBound) : aligned
            guard let found, found <= count, found < block.output.count else { return nil }
            var lead: [UInt8] = []
            lead.reserveCapacity(found)
            for index in 0..<found {
                lead.append(bytes.byte(at: index))
            }
            return lead
        }

        /// Decodes the first `count` bytes of `block` into the buffer, or fewer.
        private func start(of block: Run, count: Int) throws(SevenZipError) -> Int {
            // Unsafe: the buffer's bytes, written over. Safe: this finder is their only user, and no more than it holds.
            let format: DecompressionFormat? = switch chain.format {
            case let .lzma2(dictionarySize): .lzma2(dictionarySize: dictionarySize)
            case .brotli: .brotli
            case .lz4: nil
            }
            if let format, let packed = block.packed {
                let start = packed.lowerBound - stream.range.lowerBound + (chain.format == .brotli ? BrotliChunkHeader.byteCount : 0)
                // (With fewer decoded than asked for, the search is shorter.)
                let end = min(start + PackedStream.mostBytes, packed.upperBound - stream.range.lowerBound)
                return try rethrowing(as: { SevenZipError.decoding($0, "") }) { () throws(BytesError) in
                    try starts.reset(for: format)
                    return try stream.withBytes(start..<max(start, end)) { bytes throws(BytesError) in
                        try unsafe buffer.withOutputRawSpan(overwriting: 0..<buffer.byteCount) { output throws(BytesError) in
                            try starts.decompressStart(bytes, count: count, into: &output)
                            return min(count, output.byteCount)
                        }
                    }
                }
            }
            var beginning = block
            beginning.output = block.output.lowerBound..<(block.output.lowerBound + count)
            let stream = try decoder.start(chain, beginning)
            return try unsafe buffer.withOutputRawSpan(overwriting: 0..<count) { output throws(SevenZipError) in
                try stream.fill(&output)
                return output.byteCount
            }
        }
    }

    /// Where each chunk of 7-Zip-zstd's Brotli or LZ4 starts, packed and unpacked: `nil` when the stream isn't chunks from end
    /// to end, or their sizes don't make `size`.
    ///
    /// LZ4's frames state their sizes. Brotli's chunks state theirs in 64 KiB units, rounded up: exact for full chunks, so
    /// they're believed when every one but the last has the same, and the last's rounds to what it states.
    static func framedChunks(_ stream: PackedStream, size: Int, isBrotli: Bool) -> [(start: Int, unpacked: Int)]? {
        var chunks: [(start: Int, unpacked: Int)] = []
        var position = 0, unpacked = 0, unit = 0, last = 0
        // The sums stop at `size` and the stream's end: neither can overflow.
        while position < stream.count {
            let head = position..<min(stream.count, position + 12 + FrameHeaders.maximumByteCount)
            let chunk: (byteCount: Int, output: Int)? = stream.withBytes(head) { bytes in
                if isBrotli {
                    return BrotliChunkHeader(bytes).map { (BrotliChunkHeader.byteCount + $0.packedSize, $0.roundedSize) }
                }
                // A skippable frame holding the packed size of the frame after it.
                guard bytes.byteCount > 12, bytes.load(fromByteOffset: 0, as: UInt32.self).littleEndian == BrotliChunkHeader.magic,
                      bytes.load(fromByteOffset: 4, as: UInt32.self).littleEndian == 4,
                      let output = FrameHeaders.lz4ContentSize(bytes.extracting(droppingFirst: 12)) else { return nil }
                return (12 + Int(bytes.load(fromByteOffset: 8, as: UInt32.self).littleEndian), output)
            }
            guard let chunk, chunk.output > 0, chunk.byteCount <= stream.count - position else { return nil }
            // As many as the first says there are, if they're alike; no more than a page of them on its word.
            if chunks.isEmpty { chunks.reserveCapacity(min(size / chunk.output + 1, 1024)) }
            chunks.append((position, unpacked))
            position += chunk.byteCount
            if isBrotli {
                if chunks.count == 1 { unit = chunk.output }
                // A shorter one before the last: its size isn't known.
                guard chunks.count == 1 || last == unit else { return nil }
                last = chunk.output
                guard position < stream.count else { break }
            }
            guard chunk.output <= size - unpacked else { return nil }
            unpacked += chunk.output
        }
        if isBrotli {
            let rest = size - unpacked
            guard rest > 0, rest <= last, last - rest < 1 << 16 else { return nil }
        } else if unpacked != size {
            return nil
        }
        return chunks
    }

    /// The dictionary resets of a raw LZMA2 stream behind 7zAES: its chunks' headers decrypted one at a time.
    static func lzma2Blocks(_ stream: PackedStream, size: Int) -> [(start: Int, unpacked: Int)]? {
        var blocks: [(start: Int, unpacked: Int)] = []
        var position = 0, unpacked = 0
        stream.readAhead(walkedAhead)
        while position < stream.count {
            let header = position..<min(position + lzma2HeaderSize, stream.count)
            let scan = stream.withBytes(header) {
                lzma2Chunks($0, in: nil, isWhole: header.upperBound == stream.count, at: position, unpacked: &unpacked, into: &blocks)
            }
            guard let scan else { return nil }
            position += scan.scanned
            // (More than the folder has: garbage, from a wrong password, isn't followed to its end.)
            if scan.ended || unpacked > size { break }
        }
        guard unpacked == size, blocks.first?.start == 0 else { return nil }
        return blocks
    }

    /// The dictionary resets of a raw LZMA2 stream, `range` of the archive, of `size` bytes of output: where each block
    /// starts, packed and unpacked. `nil` if the stream can't be split there (it doesn't start with a reset, or doesn't
    /// add up).
    static func lzma2Blocks(_ archive: MappedParts, _ range: Range<Int>, size: Int) -> [(start: Int, unpacked: Int)]? {
        var blocks: [(start: Int, unpacked: Int)] = []
        var position = 0
        var unpacked = 0
        var scratch: RawStorage?
        // The bytes looked at: all of them, or a volume's, and the few around a volume's end that hold a chunk's header.
        var run = archive.run(at: range)
        while true {
            let part = run
            let isWhole = position + part.range.count == range.count
            guard let scan = lzma2Chunks(part.bytes, in: part, isWhole: isWhole, at: position, unpacked: &unpacked, into: &blocks) else { return nil }
            position += scan.scanned
            if scan.ended || position >= range.count { break }
            // The next chunk's header: in the next volume, or cut by this one's end.
            let here = range.lowerBound + position
            run = archive.run(at: here..<range.upperBound)
            guard run.range.count < Self.lzma2HeaderSize, run.range.count < range.count - position else { continue }
            let header = here..<min(here + Self.lzma2HeaderSize, range.upperBound)
            let cut = archive.withBytes(header, scratch: &scratch) {
                lzma2Chunks($0, in: nil, isWhole: header.upperBound == range.upperBound, at: position, unpacked: &unpacked, into: &blocks)
            }
            guard let cut else { return nil }
            position += cut.scanned
            if cut.ended || position >= range.count { break }
            run = archive.run(at: (range.lowerBound + position)..<range.upperBound)
        }
        guard unpacked == size, blocks.first?.start == 0 else { return nil }
        return blocks
    }

    /// How much of a stream the walk over its chunks reads ahead.
    static let walkedAhead = 256 << 20

    /// The most bytes an LZMA2 chunk's header takes.
    static let lzma2HeaderSize = 6

    /// Goes over the chunks whose headers are in `packed`, `start` bytes into the stream (its rest, when `isWhole`).
    ///
    /// `part` is where `packed` is mapped: asked for ahead of the walk, which a cold archive would stop at every chunk (a page
    /// fault each, one after another), and which the decoders then find there; the first ``walkedAhead`` bytes of it, so a huge
    /// stream isn't read whole before anything is decoded.
    ///
    /// - Returns: How far it got: the next chunk's header, which `packed` doesn't hold, or (`ended`) the stream's end
    ///   marker. `nil` for what isn't a chunk.
    private static func lzma2Chunks(
        _ packed: RawSpan, in part: MappedParts.Part?, isWhole: Bool, at start: Int, unpacked total: inout Int, into blocks: inout [(start: Int, unpacked: Int)]
    ) -> (scanned: Int, ended: Bool)? {
        var position = 0
        var unpacked = total
        defer { total = unpacked }
        let count = packed.byteCount
        let asked = part.map { $0.range.lowerBound..<($0.range.lowerBound + min(count, walkedAhead)) } ?? 0..<0
        var next = asked.isEmpty ? count : 0
        while position < count {
            if position >= next, let part {
                let place = part.range.lowerBound + position
                next = place < asked.upperBound ? part.file.readAhead(at: place, within: asked) - part.range.lowerBound : count
            }
            if !isWhole, count - position < Self.lzma2HeaderSize { break }
            let control = Int(packed.byte(at: position))
            if control == 0 { return (position, true) }
            let header: Int, unpackedSize: Int, packedSize: Int, resets: Bool
            if control >= 0x80 {
                header = control >= 0xC0 ? 6 : 5
                guard count - position >= header else { return nil }
                unpackedSize = ((control & 0x1F) << 16 | Int(UInt16(bigEndian: packed.load(fromByteOffset: position + 1, as: UInt16.self)))) + 1
                packedSize = Int(UInt16(bigEndian: packed.load(fromByteOffset: position + 3, as: UInt16.self))) + 1
                resets = control >= 0xE0
            } else {
                guard control <= 2, count - position >= 3 else { return nil }
                header = 3
                unpackedSize = Int(UInt16(bigEndian: packed.load(fromByteOffset: position + 1, as: UInt16.self))) + 1
                packedSize = unpackedSize
                resets = control == 1
            }
            if resets { blocks.append((start + position, unpacked)) }
            position += header + packedSize
            unpacked += unpackedSize
        }
        return (position, false)
    }
}

/// A pack stream as the walks over its headers read it: a few bytes at any place, decrypted where it's 7zAES's.
final class PackedStream {
    /// All of it, in the archive.
    let range: Range<Int>
    /// Its bytes once decrypted: fewer than the last block's end.
    let count: Int
    private let archive: MappedParts
    private var decryptor: AES.CBCDecryptor?
    private let iv: SIMD16<UInt8>
    private var scratch: RawStorage?
    private lazy var plaintext = RawStorage(byteCount: 64 << 10)
    /// The most bytes read at once: less than ``plaintext`` by the blocks at the ends. Past the codes a Brotli stream starts with.
    static let mostBytes = (64 << 10) - 32

    var isEncrypted: Bool { decryptor != nil }

    init(_ archive: MappedParts, _ range: Range<Int>) {
        self.archive = archive
        self.range = range
        count = range.count
        iv = .zero
    }

    /// `nil` without the password, or for parameters or sizes that aren't right: the folder's decoder says what's wrong.
    init?(_ archive: ArchiveStorage, _ range: Range<Int>, count: Int, cipher: RunChain.Cipher) {
        guard let password = archive.password, count >= 0, count <= range.count, (count + 15) & ~15 <= range.count,
              let properties = try? AESProperties(archive.database.properties[cipher.properties].span.bytes) else { return nil }
        self.archive = archive.parts
        self.range = range
        self.count = count
        iv = properties.iv
        decryptor = AES.CBCDecryptor(key: archive.keys.key(for: properties, password: password).span.bytes, iv: properties.iv)
    }

    deinit { decryptor?.wipe() }

    /// Asks for the first `count` bytes to be read from the disk.
    func readAhead(_ count: Int) {
        archive.readAhead(range.lowerBound, to: min(range.upperBound, range.lowerBound + count), from: range.lowerBound, readsWhole: false)
    }

    /// Calls `body` with the stream's bytes `place`, at most ``mostBytes`` of them.
    func withBytes<R, E: Error>(_ place: Range<Int>, _ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        guard decryptor != nil else { return try archive.withBytes((range.lowerBound + place.lowerBound)..<(range.lowerBound + place.upperBound), scratch: &scratch, body) }
        let first = place.lowerBound & ~15, end = (place.upperBound + 15) & ~15
        precondition(end - first <= plaintext.byteCount, "more of a pack stream than a header")
        decryptor!.reset(iv: first == 0 ? iv : Self.block(of: archive, at: range.lowerBound + first - 16, scratch: &scratch))
        // Unsafe: the buffer's bytes, written over. Safe: within it (checked), and this stream is their only user.
        archive.withBytes((range.lowerBound + first)..<(range.lowerBound + end), scratch: &scratch) { bytes in
            unsafe plaintext.withMutableBytes(0..<(end - first)) { decryptor!.decrypt(bytes, into: &$0) }
        }
        return try body(plaintext.bytes((place.lowerBound - first)..<(place.upperBound - first)))
    }

    /// The 16 bytes at `position` of the archive.
    static func block(of archive: MappedParts, at position: Int, scratch: inout RawStorage?) -> SIMD16<UInt8> {
        archive.withBytes(position..<(position + 16), scratch: &scratch) { $0.load(fromByteOffset: 0, as: SIMD16<UInt8>.self) }
    }
}

/// Decodes runs (``ExtractionLayout/Run``): one per worker, its coders made on the first run that needs each.
final class RunDecoder {
    private let archive: ArchiveStorage
    private let readsWhole: Bool
    private var decoder: DecoderStream?
    private var brotli: BrotliStream?
    private var filter: FilterStream?
    private var aes: AESStream?
    private var residue: KeyResidue?
    private var scratch: RawStorage?

    /// - Parameter readsWhole: As ``FolderDecoder``'s.
    init(archive: ArchiveStorage, readsWhole: Bool) {
        self.archive = archive
        self.readsWhole = readsWhole
    }

    /// Starts `run`, whose folder's coders are `chain`.
    func start(_ chain: RunChain, _ run: ExtractionLayout.Run) throws(SevenZipError) -> FolderStream {
        let packed = run.packed ?? 0..<0
        let stream: any ByteStream, input: StreamInput
        if chain.format == .brotli {
            let coder = brotli ?? BrotliStream()
            brotli = coder
            coder.reset(size: run.decodedCount)
            (stream, input) = (coder, coder.input)
        } else {
            let coder = decoder ?? DecoderStream()
            decoder = coder
            switch chain.format {
            case let .lzma2(dictionarySize):
                try coder.reset(format: .lzma2(dictionarySize: dictionarySize, sizeHint: min(run.decodedCount, run.lead + run.output.count)), size: run.decodedCount)
            case .lz4, .brotli: try coder.reset(format: .lz4Frame, size: run.decodedCount)
            }
            (stream, input) = (coder, coder.input)
        }
        if let cipher = chain.cipher {
            try input.reset(upstream: decrypted(packed, cipher))
        } else {
            input.reset(archive.parts, range: packed, readsWhole: readsWhole)
        }
        let raw = FolderStream(stream: stream, residue: chain.cipher == nil ? nil : residue)
        if run.lead > 0 { try skip(run.lead, of: raw) }
        guard var converter = chain.filter else { return raw }
        converter.advance(by: run.output.lowerBound)
        let coder = filter ?? FilterStream()
        filter = coder
        coder.reset(converter, size: run.output.count)
        coder.input.reset(upstream: stream, tail: run.tail)
        return FolderStream(stream: coder, residue: raw.residue)
    }

    /// 7zAES's output at `packed`: from the block it's in on, with the one before as the IV.
    private func decrypted(_ packed: Range<Int>, _ cipher: RunChain.Cipher) throws(SevenZipError) -> AESStream {
        guard let password = archive.password else { throw .passwordRequired("") }
        let residue = residue ?? KeyResidue()
        self.residue = residue
        let stream = aes ?? AESStream(residue: residue)
        aes = stream
        let offset = packed.lowerBound - cipher.stream.lowerBound, skipped = offset & 15, first = packed.lowerBound - skipped
        let properties = archive.database.properties[cipher.properties]
        if !stream.restart(properties: properties, size: packed.count + skipped) {
            let parameters = try AESProperties(properties.span.bytes)
            stream.reset(key: archive.keys.key(for: parameters, password: password), iv: parameters.iv, size: packed.count + skipped, properties: properties)
        }
        if offset >= 16 {
            var scratch: RawStorage?
            stream.chain(from: PackedStream.block(of: archive.parts, at: first - 16, scratch: &scratch))
        }
        // Whole blocks: the last one's end may be past what's needed of it.
        stream.input.reset(archive.parts, range: first..<min(cipher.stream.upperBound, first + (packed.upperBound - first + 15) & ~15), readsWhole: readsWhole)
        if skipped > 0 { try skip(skipped, of: FolderStream(stream: stream, residue: residue)) }
        return stream
    }

    /// Decodes `count` bytes, at most ``ExtractionLayout/leadLimit``, for nothing.
    private func skip(_ count: Int, of stream: FolderStream) throws(SevenZipError) {
        let storage = scratch ?? RawStorage(byteCount: ExtractionLayout.leadLimit)
        scratch = storage
        // Unsafe: the buffer's bytes, written over. Safe: this decoder is their only user, and no more than it holds.
        let decoded = try unsafe storage.withOutputRawSpan(overwriting: 0..<count) { output throws(SevenZipError) -> Int in
            try stream.fill(&output)
            return output.byteCount
        }
        guard decoded == count else { throw .decoding(.insufficientData, "") }
    }

    /// Frees the decoders' memory.
    func releaseMemory() {
        decoder?.releaseMemory()
        brotli?.releaseMemory()
    }
}
