import Bytes
import BytesCompression
import Disk

/// Reads one folder at a time from its start: its data blocks found, checked, and joined where two cabinets hold a block's
/// parts, then decoded.
///
/// Its decoder and buffers are kept from folder to folder; reading allocates nothing after the first.
struct FolderReader: ~Copyable {
    let storage: CabinetStorage
    private var decoder = CabinetDecoder()
    private var folder = 0
    /// The next block: its run, its number there, and where it is.
    private var run = 0
    private var block = 0
    private var offset = 0
    /// A block shorter than 32 KiB came in an LZX or Quantum folder, which must be its last: their streams are cut every 32 KiB of output,
    /// and no tool decodes past a shorter piece. (Stored and MSZIP folders go on, as the other tools read them.)
    private var isOver = false
    /// A block without a checksum was read, since the folder's start.
    private(set) var readUnchecked = false
    /// A block's parts from several cabinets, made for the first one.
    private var joined: RawStorage?
    private var joinedCount = 0
    /// A block decoded for less room than it takes, and what's been given of it.
    private var spare: RawStorage?
    private var spareRange = 0..<0
    /// A folder decodes faster than a cold cabinet's pages come one fault at a time.
    private var readAhead: MappedFile.ReadAhead

    /// - Parameter readsWhole: This reader and those beside it read every folder between them.
    init(_ storage: CabinetStorage, readsWhole: Bool = false) {
        readAhead = MappedFile.ReadAhead(readsWhole: readsWhole)
        self.storage = storage
    }

    /// Goes to the start of folder `index`, whose method is known (``CabinetStorage/failure(of:)``).
    mutating func start(_ index: Int) throws(CabinetError) {
        folder = index
        run = 0
        block = 0
        offset = storage.folders[index].runs.first?.offset ?? 0
        readUnchecked = false
        isOver = false
        spareRange = 0..<0
        try rethrowing(as: { CabinetError.decoding($0, "") }) { () throws(BytesError) in
            try decoder.reset(CabinetMethod(typeCompress: storage.folders[index].typeCompress))
        }
    }

    /// Fills `output` with the folder's next bytes. When it throws, the bytes before the damage are there.
    mutating func read(into output: inout OutputRawSpan) throws(CabinetError) {
        while output.freeCapacity > 0 {
            if !spareRange.isEmpty {
                let count = min(spareRange.count, output.freeCapacity)
                output.append(copying: spare!.bytes(spareRange.lowerBound..<(spareRange.lowerBound + count)))
                spareRange = (spareRange.lowerBound + count)..<spareRange.upperBound
                continue
            }
            try decodeBlock(into: &output)
        }
    }

    /// Decodes the next block: into `output`, or, when it has less room than a block may take, into ``spare``.
    private mutating func decodeBlock(into output: inout OutputRawSpan) throws(CabinetError) {
        guard !isOver else { throw .invalidHeader("data block") }
        var fragments = 0
        while true {
            // A run that's used up goes on in the next cabinet.
            while run < storage.folders[folder].runs.count, block == storage.folders[folder].runs[run].blockCount {
                if run + 1 < storage.folders[folder].runs.count, hasBlock(at: offset, in: storage.cabinets[storage.folders[folder].runs[run].cabinet]) {
                    throw .invalidHeader("block count")
                }
                run += 1
                block = 0
                if run < storage.folders[folder].runs.count { offset = storage.folders[folder].runs[run].offset }
            }
            guard run < storage.folders[folder].runs.count else {
                throw storage.folders[folder].endFailure ?? .truncated("")
            }
            let cabinet = storage.cabinets[storage.folders[folder].runs[run].cabinet]
            let bytes = cabinet.bytes
            guard offset <= bytes.byteCount, let header = try? bytes.read(DataRecord.self, at: offset) else { throw .truncated("") }
            // The run's blocks are to be read, each rarely larger than what it decodes to.
            let left = (storage.folders[folder].runs[run].blockCount - block) * CabinetDecoder.maximumBlockSize
            readAhead.advance(cabinet.file, from: cabinet.range.lowerBound + offset, to: cabinet.range.lowerBound + min(bytes.byteCount, offset + left))
            let start = offset + DataRecord.byteCount + cabinet.reserves.data
            guard header.packedCount <= CabinetDecoder.maximumPackedSize, header.count <= CabinetDecoder.maximumBlockSize else {
                throw .invalidHeader("data block")
            }
            guard start + header.packedCount <= bytes.byteCount else { throw .truncated("") }
            let packed = bytes.extracting(start..<(start + header.packedCount))
            guard CabinetChecksum.matches(header.checksum, header: bytes.extracting((offset + 4)..<start), packed: packed) else {
                throw .checksumMismatch("")
            }
            if header.checksum == 0 { readUnchecked = true }
            offset = start + header.packedCount
            block += 1
            // A size of 0: only a part, the rest in the next cabinet.
            if header.count == 0 || fragments > 0 {
                let joined = joined ?? RawStorage(byteCount: CabinetDecoder.maximumPackedSize, alignment: RawStorage.small)
                self.joined = joined
                if fragments == 0 { joinedCount = 0 }
                fragments += 1
                let end = joinedCount + packed.byteCount
                guard end <= CabinetDecoder.maximumPackedSize else { throw .invalidHeader("data block") }
                // Unsafe: writes the storage. Safe: this reader's alone, within it, and no span of it is out.
                unsafe joined.withOutputRawSpan(overwriting: joinedCount..<end) { $0.append(copying: packed) }
                joinedCount = end
                if header.count == 0 {
                    guard block == storage.folders[folder].runs[run].blockCount else { throw .invalidHeader("data block") }
                    continue
                }
                try decode(joined.bytes(0..<end), header.count, into: &output)
            } else {
                try decode(packed, header.count, into: &output)
            }
            isOver = header.count < CabinetDecoder.maximumBlockSize && storage.folders[folder].typeCompress & 0xF > 1
            return
        }
    }

    /// Whether another data block is at `offset`, where a folder that goes on in the next cabinet ends: one its count leaves out, whose
    /// bytes would be missing from the middle of the folder.
    private func hasBlock(at offset: Int, in cabinet: Cabinet) -> Bool {
        let bytes = cabinet.bytes
        guard offset <= bytes.byteCount, let header = try? bytes.read(DataRecord.self, at: offset) else { return false }
        let start = offset + DataRecord.byteCount + cabinet.reserves.data, end = start + header.packedCount
        guard header.packedCount > 0, header.packedCount <= CabinetDecoder.maximumPackedSize, header.count <= CabinetDecoder.maximumBlockSize,
              end <= bytes.byteCount else { return false }
        // Without a checksum, a block that ends where the cabinet says it does.
        if header.checksum == 0 { return end == cabinet.header.cabinetSize }
        return CabinetChecksum.matches(header.checksum, header: bytes.extracting((offset + 4)..<start), packed: bytes.extracting(start..<end))
    }

    private mutating func decode(_ packed: RawSpan, _ count: Int, into output: inout OutputRawSpan) throws(CabinetError) {
        do throws(BytesError) {
            if output.freeCapacity >= count { return try decoder.decompress(packed, byteCount: count, into: &output) }
            let spare = spare ?? RawStorage(byteCount: CabinetDecoder.maximumBlockSize, alignment: RawStorage.small)
            self.spare = spare
            // Unsafe: writes the storage. Safe: this reader's alone, and no span of it is out.
            try unsafe spare.withOutputRawSpan(overwriting: 0..<count) { (room: inout OutputRawSpan) throws(BytesError) in
                try decoder.decompress(packed, byteCount: count, into: &room)
            }
            spareRange = 0..<count
        } catch {
            throw .decoding(error, "")
        }
    }
}
