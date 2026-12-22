import BytesReferenceCodecs

/// Writes cabinets for the tests, from the Cabinet SDK's "Microsoft Cabinet File Format": single ones and sets, with
/// every field the readers must cope with the caller's to choose (gcab writes only plain MSZIP and stored cabinets).
public struct TestCabinet: Sendable {
    public struct Block: Sendable {
        public var packed: [UInt8]
        public var count: Int

        public init(_ packed: [UInt8], count: Int) {
            self.packed = packed
            self.count = count
        }
    }

    public struct Folder: Sendable {
        /// `CFFOLDER.typeCompress`.
        public var type: Int
        public var blocks: [Block]

        public init(type: Int, blocks: [Block]) {
            self.type = type
            self.blocks = blocks
        }

        public init(type: Int, frames: [LZXTestStream.Frame]) {
            self.init(type: type, blocks: frames.map { Block($0.packed, count: $0.count) })
        }

        public static func stored(_ data: [UInt8]) -> Folder {
            Folder(type: 0, blocks: pieces(data).map { Block(Array($0), count: $0.count) })
        }

        /// zlib's raw DEFLATE of each 32 KiB, with the 32 KiB before as its dictionary (or of each of `sizes`, then 32 KiB).
        public static func msZip(_ data: [UInt8], level: Int32 = 6, sizes: [Int] = []) -> Folder {
            var start = 0
            return Folder(type: 1, blocks: LZXTestStream.frameEnds(data.count, sizes).map { end in
                let end = min(end, data.count)
                defer { start = end }
                let packed = deflate(Array(data[start..<end]), dictionary: Array(data[max(0, start - 32768)..<start]), level: level)
                return Block(Array("CK".utf8) + packed, count: end - start)
            })
        }

        public static func quantum(_ data: [UInt8], windowBits: Int) -> Folder {
            Folder(type: 2 | 7 << 4 | windowBits << 8, frames: QuantumTestStream.encode(data, windowBits: windowBits))
        }

        public static func lzx(
            _ data: [UInt8], windowBits: Int, translationSize: Int? = nil, blockSize: Int = 60000,
            kinds: [LZXTestStream.BlockKind] = [.verbatim, .aligned]
        ) -> Folder {
            var stream = LZXTestStream(windowBits: windowBits, translationSize: translationSize)
            stream.encode(
                translationSize.map { LZXTestStream.translated(data, size: $0) } ?? data, windowBits: windowBits, blockSize: blockSize, kinds: kinds
            )
            return Folder(type: 3 | windowBits << 8, frames: stream.finish())
        }

        static func pieces(_ data: [UInt8]) -> [ArraySlice<UInt8>] {
            stride(from: 0, to: data.count, by: 32768).map { data[$0..<min($0 + 32768, data.count)] }
        }

        static func deflate(_ data: [UInt8], dictionary: [UInt8], level: Int32) -> [UInt8] {
            var stream = z_stream()
            precondition(deflateInit2_(&stream, level, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
            defer { deflateEnd(&stream) }
            var input = data, dictionary = dictionary
            var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(data.count))) + 64)
            let count = dictionary.withUnsafeMutableBufferPointer { dictionary in
                input.withUnsafeMutableBufferPointer { input in
                    output.withUnsafeMutableBufferPointer { output in
                        if !dictionary.isEmpty {
                            precondition(deflateSetDictionary(&stream, dictionary.baseAddress, uInt(dictionary.count)) == Z_OK)
                        }
                        stream.next_in = input.baseAddress
                        stream.avail_in = uInt(input.count)
                        stream.next_out = output.baseAddress
                        stream.avail_out = uInt(output.count)
                        precondition(CZlib.deflate(&stream, Z_FINISH) == Z_STREAM_END)
                        return Int(stream.total_out)
                    }
                }
            }
            return Array(output[..<count])
        }
    }

    public struct File: Sendable {
        public var name: [UInt8]
        public var folder: Int
        public var offset: Int
        public var size: Int
        /// 2020-06-15 12:34:56 as DOS fields.
        public var date = 40 << 9 | 6 << 5 | 15
        public var time = 12 << 11 | 34 << 5 | 28
        public var attributes = 0x20
        /// `CFFILE.iFolder`, instead of what ``folder`` and the set give.
        public var folderField: Int?

        public init(_ name: String, folder: Int = 0, offset: Int = 0, size: Int, attributes: Int = 0x20) {
            self.init(bytes: Array(name.utf8), folder: folder, offset: offset, size: size, attributes: attributes)
        }

        public init(bytes: [UInt8], folder: Int = 0, offset: Int = 0, size: Int, attributes: Int = 0x20) {
            name = bytes
            self.folder = folder
            self.offset = offset
            self.size = size
            self.attributes = attributes
        }
    }

    /// How data blocks' checksums are written: over the header with its reserved bytes (as 7-Zip and libarchive check them)
    /// or without them (as cabextract does), wrong, or zero (none).
    public enum Checksums: Sendable { case standard, withoutReserved, wrong, none }

    /// A place to end one cabinet of a set and go on in the next: before byte `byte` of a block's packed data.
    public struct Cut: Sendable {
        public var folder: Int, block: Int, byte: Int
        public init(folder: Int = 0, block: Int, byte: Int = 0) {
            self.folder = folder
            self.block = block
            self.byte = byte
        }
    }

    public var folders: [Folder]
    public var files: [File]
    public var checksums = Checksums.standard
    /// Reserved bytes: the header's, and the sizes of each folder's and data block's.
    public var headerReserve: [UInt8] = []
    public var folderReserve = 0
    public var dataReserve = 0
    public var setID = 0x1234
    /// Bytes after the cabinet (a signature).
    public var trailer: [UInt8] = []

    public init(folders: [Folder], files: [File]) {
        self.folders = folders
        self.files = files
    }

    /// One folder of `data` as `folder` packs it, its files end to end.
    public init(_ folder: Folder, files: [(name: String, size: Int)]) {
        var offset = 0
        self.init(folders: [folder], files: files.map { file in
            defer { offset += file.size }
            return File(file.name, offset: offset, size: file.size)
        })
    }

    static func little(_ value: Int, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    /// The SDK's `CSUMCompute`.
    public static func checksum(_ bytes: [UInt8], seed: UInt32 = 0) -> UInt32 {
        var sum = seed
        let whole = bytes.count / 4 * 4
        for at in stride(from: 0, to: whole, by: 4) {
            for byte in 0..<4 {
                sum ^= UInt32(bytes[at + byte]) << UInt32(8 * byte)
            }
        }
        // The last bytes, the first of them highest.
        return sum ^ bytes[whole...].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    /// The cabinet.
    public func bytes() -> [UInt8] {
        set(cuts: [], names: ["single.cab"])[0]
    }

    /// The set of cabinets `cuts` divides it into, each naming its neighbours by `names`.
    public func set(cuts: [Cut], names: [String]) -> [[UInt8]] {
        precondition(names.count == cuts.count + 1)
        struct Piece { var block: Int, bytes: Range<Int>, isLast: Bool }
        func isBefore(_ folder: Int, _ block: Int, _ cut: Cut) -> Bool { (folder, block) < (cut.folder, cut.block) }
        return names.indices.map { part in
            let from = part > 0 ? cuts[part - 1] : nil, to = part < cuts.count ? cuts[part] : nil
            // The folders with data here, and their blocks or parts of blocks.
            var present: [(folder: Int, pieces: [Piece])] = []
            for (index, folder) in folders.enumerated() {
                var pieces: [Piece] = []
                for (block, content) in folder.blocks.enumerated() {
                    var range = 0..<content.packed.count, isLast = true
                    if let from {
                        if isBefore(index, block, from) { continue }
                        if (index, block) == (from.folder, from.block) { range = from.byte..<range.upperBound }
                    }
                    if let to {
                        if (index, block) == (to.folder, to.block), to.byte > 0 {
                            range = range.lowerBound..<to.byte
                            isLast = false
                        } else if !isBefore(index, block, to) { break }
                    }
                    pieces.append(Piece(block: block, bytes: range, isLast: isLast))
                }
                if !pieces.isEmpty || folder.blocks.isEmpty && part == 0 { present.append((index, pieces)) }
            }
            // The files with data here (empty ones in the part where they'd start).
            var listed: [(file: File, field: Int)] = []
            for file in files {
                guard let place = present.firstIndex(where: { $0.folder == file.folder }) else { continue }
                let blocks = folders[file.folder].blocks, pieces = present[place].pieces
                var starts = [0]
                for block in blocks {
                    starts.append(starts.last! + block.count)
                }
                let end = max(file.offset + file.size, file.offset + 1)
                let first = blocks.indices.first { starts[$0 + 1] > file.offset } ?? max(blocks.count - 1, 0)
                let last = blocks.indices.last { starts[$0] < end } ?? first
                guard pieces.isEmpty || pieces.contains(where: { $0.block >= first && $0.block <= last }) else { continue }
                let startsBefore = pieces.first.map { first < $0.block || first == $0.block && $0.bytes.lowerBound > 0 } ?? false
                let endsAfter = pieces.last.map { last > $0.block || last == $0.block && !$0.isLast } ?? false
                let field = startsBefore ? (endsAfter ? 0xFFFF : 0xFFFD) : endsAfter ? 0xFFFE : place
                listed.append((file, file.folderField ?? field))
            }

            let reserves = !headerReserve.isEmpty || folderReserve > 0 || dataReserve > 0
            var header: [UInt8] = []
            header += Self.little((part > 0 ? 1 : 0) | (to != nil ? 2 : 0) | (reserves ? 4 : 0), 2)
            header += Self.little(setID, 2) + Self.little(part, 2)
            if reserves { header += Self.little(headerReserve.count, 2) + [UInt8(folderReserve), UInt8(dataReserve)] + headerReserve }
            if part > 0 { header += Array(names[part - 1].utf8) + [0] + Array("Disk \(part)".utf8) + [0] }
            if to != nil { header += Array(names[part + 1].utf8) + [0] + Array("Disk \(part + 2)".utf8) + [0] }
            var entries: [UInt8] = []
            for (file, field) in listed {
                entries += Self.little(file.size, 4) + Self.little(file.offset, 4) + Self.little(field, 2)
                entries += Self.little(file.date, 2) + Self.little(file.time, 2) + Self.little(file.attributes, 2) + file.name + [0]
            }
            let filesAt = 30 + header.count + present.count * (8 + folderReserve)
            var table: [UInt8] = [], data: [UInt8] = []
            for (index, pieces) in present {
                table += Self.little(filesAt + entries.count + data.count, 4) + Self.little(pieces.count, 2)
                table += Self.little(folders[index].type, 2) + [UInt8](repeating: 0xF0, count: folderReserve)
                for piece in pieces {
                    let block = folders[index].blocks[piece.block], packed = Array(block.packed[piece.bytes])
                    let sizes = Self.little(packed.count, 2) + Self.little(piece.isLast ? block.count : 0, 2)
                    let reserved = (0..<dataReserve).map { UInt8(truncatingIfNeeded: 0xA1 + $0) }
                    let sum = Self.checksum(packed)
                    let checksum: UInt32 = switch checksums {
                    case .standard: Self.checksum(sizes + reserved, seed: sum)
                    case .withoutReserved: Self.checksum(sizes, seed: sum)
                    case .wrong: Self.checksum(sizes + reserved, seed: sum) ^ 0x100
                    case .none: 0
                    }
                    data += Self.little(Int(checksum), 4) + sizes + reserved + packed
                }
            }
            var result = Array("MSCF".utf8) + Self.little(0, 4) + Self.little(filesAt + entries.count + data.count, 4) + Self.little(0, 4)
            result += Self.little(filesAt, 4) + Self.little(0, 4) + [3, 1] + Self.little(present.count, 2) + Self.little(listed.count, 2)
            return result + header + table + entries + data + trailer
        }
    }
}

public extension TestCabinet {
    /// The folders of the cabinet in `bytes`, their data blocks unchecked: for the codecs' tests and benchmarks on real ones
    /// (NativeCab has the reader proper).
    static func folders(of bytes: [UInt8]) -> [Folder] {
        func field(_ at: Int, _ count: Int) -> Int { (0..<count).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } }
        var at = 36, folderReserve = 0, dataReserve = 0
        if field(30, 2) & 4 != 0 {
            folderReserve = field(38, 1)
            dataReserve = field(39, 1)
            at = 40 + field(36, 2)
        }
        return (0..<field(26, 2)).map { index in
            let record = at + index * (8 + folderReserve)
            var next = field(record, 4)
            return Folder(type: field(record + 6, 2), blocks: (0..<field(record + 4, 2)).map { _ in
                let start = next + 8 + dataReserve
                next = start + field(next + 4, 2)
                return Block(Array(bytes[start..<next]), count: field(start - dataReserve - 2, 2))
            })
        }
    }
}
