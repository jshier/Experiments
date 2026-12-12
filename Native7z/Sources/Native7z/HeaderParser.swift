// `package`: ``SevenZipNumber`` is an `IntegerEncoding`, which the tests' header builders write with.
package import Bytes
internal import BytesMacros
internal import Disk

/// 7z's property IDs (DOC/7zFormat.txt).
enum PropertyID {
    static let end: UInt64 = 0x00
    static let header: UInt64 = 0x01
    static let archiveProperties: UInt64 = 0x02
    static let additionalStreamsInfo: UInt64 = 0x03
    static let mainStreamsInfo: UInt64 = 0x04
    static let filesInfo: UInt64 = 0x05
    static let packInfo: UInt64 = 0x06
    static let unpackInfo: UInt64 = 0x07
    static let substreamsInfo: UInt64 = 0x08
    static let size: UInt64 = 0x09
    static let crc: UInt64 = 0x0A
    static let folder: UInt64 = 0x0B
    static let codersUnpackSize: UInt64 = 0x0C
    static let numUnpackStream: UInt64 = 0x0D
    static let emptyStream: UInt64 = 0x0E
    static let emptyFile: UInt64 = 0x0F
    static let anti: UInt64 = 0x10
    static let name: UInt64 = 0x11
    static let creationTime: UInt64 = 0x12
    static let accessTime: UInt64 = 0x13
    static let modificationTime: UInt64 = 0x14
    static let attributes: UInt64 = 0x15
    static let comment: UInt64 = 0x16
    static let encodedHeader: UInt64 = 0x17
    static let startPosition: UInt64 = 0x18
    static let dummy: UInt64 = 0x19
}

/// The signature header, the archive's first 32 bytes: the signature, the format's version, then the start header
/// (where the next header is, its size and CRC) and before it the start header's CRC.
///
///     '7' 'z' 0xBC 0xAF 0x27 0x1C | major | minor | start header CRC u32 | next header offset u64 | size u64 | CRC u32
@BinaryRecord(.littleEndian)
struct SignatureHeader {
    @Magic(bytes: 0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C) var signature: Magic
    @Field(Byte.self) var major: UInt8
    @Field(Byte.self) var minor: UInt8
    @Field(Byte4.self) var startHeaderCRC: UInt32
    /// From the end of this header.
    @Field(Byte8.self) var nextHeaderOffset: UInt64
    @Field(Byte8.self) var nextHeaderSize: UInt64
    @Field(Byte4.self) var nextHeaderCRC: UInt32

    static var size: Int { byteCount }

    /// Parses and checks the 32-byte header at the start of `bytes`.
    static func parse(_ bytes: RawSpan) throws(SevenZipError) -> SignatureHeader {
        // The signature first: a short file that isn't a 7z archive isn't a truncated one.
        guard hasMagic(bytes) else { throw .notA7zArchive }
        var reader = AlignedBytesReader(bytes)
        let start = reader.position
        let header: SignatureHeader
        do throws(BytesError) {
            header = try reader.read(SignatureHeader.self)
        } catch {
            throw .truncated("the signature header")
        }
        // The start header's CRC comes before the start header's bytes (the last 20 of the record): their own compare,
        // not `expectChecksum`'s bytes-then-checksum order.
        guard CRC32.checksum(reader.bytes(since: start).extracting(droppingFirst: 12)) == header.startHeaderCRC else {
            throw .invalidHeader("start header (its CRC doesn't match)")
        }
        guard header.major == 0 else { throw .unsupportedVersion(major: header.major, minor: header.minor) }
        return header
    }
}

/// A coder's flags in a folder: its method ID's size, whether it has several inputs (a complex coder, BCJ2), and whether
/// properties follow. Bit 6 is reserved and bit 7 says alternative methods follow (never written): both must be clear.
@BitFields(Byte.self, reserved: 6...7)
struct CoderFlags {
    @Field(bits: 0...3) var idSize: Int
    @Flag(bit: 4) var isComplex: Bool
    @Flag(bit: 5) var hasProperties: Bool
}

/// 7z's variable-length number (7zFormat.txt's `NUMBER`): the first byte's leading one bits count the bytes that follow
/// (0 through 8, little-endian), and its remaining bits are the value's top (none after 7 or 8 ones). Every encoding of
/// a value is read (7-Zip writes the shortest, and reads padded ones); writes use the shortest.
///
/// ```swift
/// let id = try reader.read(.sevenZip)
/// bytes.append(id, as: .sevenZip)   // test builders
/// ```
package struct SevenZipNumber: IntegerEncoding {
    package init() {}

    package var maximumByteCount: Int { 9 }

    @inline(__always)
    package func decode(_ bytes: RawSpan, at offset: Int) -> (value: UInt64, byteCount: Int) {
        let available = bytes.byteCount &- offset
        guard available > 0 else { return (0, 0) }
        let first = bytes.load(fromByteOffset: offset, as: UInt8.self)
        if first & 0x80 == 0 { return (UInt64(first), 1) }
        // 1 through 8 bytes follow; the first byte keeps `7 - count` bits of the value's top (none for 7 or 8).
        let count = (~first).leadingZeroBitCount
        guard available > count else { return (0, 0) }
        var low: UInt64
        if available >= 9 {
            // One load: the 8 bytes after the first, masked to the `count` that belong to the number.
            low = UInt64(littleEndian: bytes.load(fromByteOffset: offset &+ 1, as: UInt64.self))
            if count < 8 { low &= (1 &<< UInt64(8 &* count)) &- 1 }
        } else {
            low = 0
            for index in 0..<count {
                low |= UInt64(bytes.load(fromByteOffset: offset &+ 1 &+ index, as: UInt8.self)) &<< UInt64(8 &* index)
            }
        }
        guard count < 8 else { return (low, 9) }
        return (low | UInt64(first & (0x7F &>> UInt8(count))) &<< UInt64(8 &* count), count &+ 1)
    }

    package func byteCount(of value: UInt64) -> Int? {
        // `count` extra bytes hold `8 × count` bits, and the first byte `7 - count` more: 7 bits in one byte, 14 in two,
        // …, 56 in eight, 64 in nine.
        if value < 0x80 { return 1 }
        for count in 1...7 where value < 1 &<< UInt64(7 &* (count &+ 1)) {
            return count &+ 1
        }
        return 9
    }

    package func encode(_ value: UInt64, byteCount: Int, to bytes: inout MutableRawSpan, at offset: Int) {
        let count = byteCount &- 1
        var first = UInt8(truncatingIfNeeded: 0xFF00 &>> count)
        if count < 8 { first |= UInt8(truncatingIfNeeded: value &>> UInt64(8 &* count)) }
        bytes.storeBytes(of: first, toByteOffset: offset, as: UInt8.self)
        for index in 0..<count {
            bytes.storeBytes(of: UInt8(truncatingIfNeeded: value &>> UInt64(8 &* index)), toByteOffset: offset &+ 1 &+ index, as: UInt8.self)
        }
    }
}

package extension IntegerEncoding where Self == SevenZipNumber {
    /// 7z's variable-length number (``SevenZipNumber``).
    static var sevenZip: SevenZipNumber { SevenZipNumber() }
}

/// What a header's streams info describes: pack streams, folders, and the folders' substreams, appended to a
/// ``Database``.
struct StreamsRanges {
    var folders: Range<Int>
    var substreams: Range<Int>
}

/// Reads a 7z header (or a streams info alone, for an encoded header) into a ``Database`` and entries.
///
/// Every count and size is checked against what the header can hold before anything is allocated for it: a count of
/// items is at most the bytes left (each takes at least one), sums saturate or fail, and pack streams must lie in the
/// file before the header.
package struct HeaderParser: ~Copyable, ~Escapable {
    var reader: AlignedBytesReader
    /// Where packed data starts (the end of the signature header) and ends (the next header's start): pack streams
    /// must lie in between.
    let dataStart: Int
    let dataEnd: Int
    /// What errors' offsets count from: the archive file, or a decoded header (``isDecoded``).
    let root: RawSpan
    let isDecoded: Bool

    /// A parser of `bytes`, part of `root`: the file (the header as stored), or an encoded header's decoded bytes.
    @_lifetime(copy bytes, copy root)
    package init(_ bytes: RawSpan, in root: RawSpan, isDecoded: Bool, dataStart: Int, dataEnd: Int) {
        reader = AlignedBytesReader(bytes)
        self.root = root
        self.isDecoded = isDecoded
        self.dataStart = dataStart
        self.dataEnd = dataEnd
    }

    /// The header is malformed (it passed its CRC, so this is how it was written, or damage the CRC missed): found with
    /// the cursor at this offset in the file, or in the decoded header.
    var malformed: SevenZipError {
        Self.malformed(at: reader.located(.invalidValue, in: root).byteOffset, isDecoded: isDecoded)
    }

    /// The error ``malformed`` describes. Out of line: the message is made only when the header is malformed.
    @inline(never)
    static func malformed(at offset: Int, isDecoded: Bool) -> SevenZipError {
        .invalidHeader(isDecoded ? "decoded header (at its byte \(offset))" : "header (at byte \(offset) of the file)")
    }

    /// The most a folder's sizes are believed to expand its packed bytes.
    static let maximumExpansion = 1 << 26

    // MARK: Primitives

    // Each primitive maps a read's `BytesError` to ``malformed``, read once the read has failed (the cursor where it
    // stopped).

    @_lifetime(self: copy self)
    mutating func byte() throws(SevenZipError) -> UInt8 {
        try rethrowing(as: { _ in malformed }) { () throws(BytesError) in try reader.read(Byte.self).rawValue }
    }

    @_lifetime(self: copy self)
    mutating func uint32() throws(SevenZipError) -> UInt32 {
        try rethrowing(as: { _ in malformed }) { () throws(BytesError) in try reader.read(Byte4.self, .littleEndian) }
    }

    @_lifetime(self: copy self)
    mutating func uint64() throws(SevenZipError) -> UInt64 {
        try rethrowing(as: { _ in malformed }) { () throws(BytesError) in try reader.read(Byte8.self, .littleEndian) }
    }

    /// 7z's variable-length number (``SevenZipNumber``).
    @inline(__always)
    @_lifetime(self: copy self)
    package mutating func number() throws(SevenZipError) -> UInt64 {
        try rethrowing(as: { _ in malformed }) { () throws(BytesError) in try reader.read(.sevenZip) }
    }

    /// A number used as a count or index: at most `Int32.max` (7-Zip's own limit, `kNumMax`).
    @_lifetime(self: copy self)
    mutating func count() throws(SevenZipError) -> Int {
        let value = try number()
        guard value <= UInt64(Int32.max) else { throw .unsupportedFeature("a count of \(value)") }
        return Int(value)
    }

    /// A count of items each taking at least `bytesEach` bytes of what's left: no larger than the header can hold.
    @_lifetime(self: copy self)
    mutating func boundedCount(bytesEach: Int = 1) throws(SevenZipError) -> Int {
        let value = try count()
        guard value <= remaining / max(bytesEach, 1) else { throw malformed }
        return value
    }

    /// A size: at most `Int.max`.
    @_lifetime(self: copy self)
    mutating func size() throws(SevenZipError) -> Int {
        let value = try number()
        guard value <= UInt64(Int.max) else { throw malformed }
        return Int(value)
    }

    package var remaining: Int { reader.remainingByteCount }

    @_lifetime(self: copy self)
    mutating func skip(_ count: Int) throws(SevenZipError) {
        try rethrowing(as: { _ in malformed }) { () throws(BytesError) in try reader.skip(byteCount: count) }
    }

    /// The next `count` bytes, borrowed from the header.
    @_lifetime(copy self)
    @_lifetime(self: copy self)
    mutating func bytes(_ count: Int) throws(SevenZipError) -> RawSpan {
        // Not `rethrowing`: it returns only escapable values.
        do throws(BytesError) {
            return try reader.read(byteCount: count)
        } catch {
            throw malformed
        }
    }

    /// A coder's flags byte.
    @_lifetime(self: copy self)
    mutating func coderFlags() throws(SevenZipError) -> CoderFlags {
        // Bit 7 says alternative methods follow (7-Zip has never written them), bit 6 is reserved.
        try rethrowing(as: { $0 == .insufficientData ? malformed : .unsupportedFeature("alternative coder methods") }) {
            () throws(BytesError) in try reader.read(CoderFlags.self)
        }
    }

    /// A coder's method ID: `byteCount` bytes (0 through 8), big-endian.
    @_lifetime(self: copy self)
    mutating func methodID(byteCount: Int) throws(SevenZipError) -> UInt64 {
        guard byteCount > 0 else { return 0 }
        return try rethrowing(as: { _ in malformed }) { () throws(BytesError) in try reader.read(UInt64.self, byteCount: byteCount, .bigEndian) }
    }

    /// Skips a property's data: its size, then that many bytes.
    @_lifetime(self: copy self)
    mutating func skipData() throws(SevenZipError) {
        try skip(size())
    }

    /// Skips properties until `id` (a property list's other members), failing at the list's end.
    @_lifetime(self: copy self)
    mutating func wait(for id: UInt64) throws(SevenZipError) {
        while true {
            let type = try number()
            if type == id { return }
            if type == PropertyID.end { throw malformed }
            try skipData()
        }
    }

    /// A bit vector of `count` items, most significant bit first.
    @_lifetime(self: copy self)
    mutating func bits(_ count: Int) throws(SevenZipError) -> [Bool] {
        guard (count + 7) / 8 <= remaining else { throw malformed }
        var result = [Bool](repeating: false, count: count)
        var current: UInt8 = 0
        for index in 0..<count {
            if index & 7 == 0 { current = try byte() }
            result[index] = current & (0x80 >> UInt8(index & 7)) != 0
        }
        return result
    }

    /// A vector that's all true, or a bit vector (7-Zip's "AllAreDefined" byte first).
    @_lifetime(self: copy self)
    mutating func definedBits(_ count: Int) throws(SevenZipError) -> [Bool] {
        let allDefined = try byte()
        if allDefined != 0 { return [Bool](repeating: true, count: count) }
        return try bits(count)
    }

    /// CRC-32s for `count` items, some possibly missing.
    @_lifetime(self: copy self)
    mutating func digests(_ count: Int) throws(SevenZipError) -> [UInt32?] {
        let defined = try definedBits(count)
        guard defined.count(where: \.self) <= remaining / 4 else { throw malformed }
        var result = [UInt32?](repeating: nil, count: count)
        for index in 0..<count where defined[index] {
            result[index] = try uint32()
        }
        return result
    }

    /// The "External" byte before data that 7-Zip can keep in an additional stream: refused when set.
    @_lifetime(self: copy self)
    mutating func notExternal() throws(SevenZipError) {
        guard try byte() == 0 else { throw .unsupportedFeature("header data kept in additional streams") }
    }

    // MARK: Streams info

    /// Reads a streams info (pack info, unpack info, substreams info, end) into `database`.
    @_lifetime(self: copy self)
    mutating func streamsInfo(into database: inout Database) throws(SevenZipError) -> StreamsRanges {
        let firstPack = database.packOffsets.count
        let firstFolder = database.folders.count
        let firstSubstream = database.substreamSizes.count
        var type = try number()
        var packCount = 0
        if type == PropertyID.packInfo {
            packCount = try packInfo(into: &database)
            type = try number()
        }
        if type == PropertyID.unpackInfo {
            try unpackInfo(into: &database, firstPack: firstPack, packCount: packCount)
            type = try number()
        }
        let folders = firstFolder..<database.folders.count
        if type == PropertyID.substreamsInfo {
            try substreamsInfo(into: &database, folders: folders)
            type = try number()
        } else {
            // One substream per folder: the folder's data, with its CRC.
            for index in folders {
                let start = database.substreamSizes.count
                database.substreamSizes.append(database.folders[index].unpackSize(in: database))
                database.substreamCRCs.append(database.folders[index].crc)
                database.folders[index].substreams = start..<(start + 1)
            }
        }
        guard type == PropertyID.end else { throw malformed }
        return StreamsRanges(folders: folders, substreams: firstSubstream..<database.substreamSizes.count)
    }

    /// Pack info: where the packed streams are. Appends each stream's absolute offset (and the end) to
    /// ``Database/packOffsets``. Returns the number of streams.
    @_lifetime(self: copy self)
    mutating func packInfo(into database: inout Database) throws(SevenZipError) -> Int {
        let position = try number()
        let count = try boundedCount()
        guard position <= UInt64(dataEnd - dataStart), database.packOffsets.isEmpty else { throw malformed }
        try wait(for: PropertyID.size)
        var offset = dataStart + Int(position)
        database.packOffsets.reserveCapacity(count + 1)
        for _ in 0..<count {
            database.packOffsets.append(offset)
            let size = try size()
            guard size <= dataEnd - offset else { throw malformed }
            offset += size
        }
        database.packOffsets.append(offset)
        while true {
            let type = try number()
            if type == PropertyID.end { break }
            if type == PropertyID.crc {
                _ = try digests(count)
                continue
            }
            try skipData()
        }
        return count
    }

    /// Unpack info: the folders (coders, bindings, packed inputs) and every coder's output size.
    @_lifetime(self: copy self)
    mutating func unpackInfo(into database: inout Database, firstPack: Int, packCount: Int) throws(SevenZipError) {
        try wait(for: PropertyID.folder)
        // A folder takes at least 3 bytes (a coder count, a flags byte, an ID byte).
        let folderCount = try boundedCount(bytesEach: 3)
        try notExternal()
        var packIndex = firstPack
        let packEnd = firstPack + packCount
        database.folders.reserveCapacity(database.folders.count + folderCount)
        for _ in 0..<folderCount {
            var folder = try folder(into: &database)
            let packed = folder.packedInputs.count
            guard packed <= packEnd - packIndex else { throw malformed }
            folder.firstPackStream = packIndex
            packIndex += packed
            database.folders.append(folder)
        }
        try wait(for: PropertyID.codersUnpackSize)
        let firstFolder = database.folders.count - folderCount
        for index in firstFolder..<database.folders.count {
            let folder = database.folders[index]
            let coders = folder.coders.count
            // Sizes are believed only as far as the folder's packed bytes can expand: 2^26 to 1 (64 Mi to 1, past any
            // coder's longest runs: LZMA's are about 7,000 to 1, bzip2's 1.5 million), and 1 MiB for any folder.
            let packed = database.packOffsets[folder.firstPackStream + folder.packedInputs.count] - database.packOffsets[folder.firstPackStream]
            let (expanded, overflow) = packed.multipliedReportingOverflow(by: Self.maximumExpansion)
            let limit = overflow ? Int.max : max(expanded, 1 << 20)
            let start = database.unpackSizes.count
            for _ in 0..<coders {
                let size = try size()
                guard size <= limit else { throw .invalidHeader("folder's sizes (\(size) bytes from \(packed))") }
                database.unpackSizes.append(size)
            }
            database.folders[index].unpackSizes = start..<(start + coders)
        }
        while true {
            let type = try number()
            if type == PropertyID.end { break }
            if type == PropertyID.crc {
                let crcs = try digests(folderCount)
                for (offset, crc) in crcs.enumerated() {
                    database.folders[firstFolder + offset].crc = crc
                }
                continue
            }
            try skipData()
        }
    }

    /// One folder's coders and bindings. Checks the graph: each coder's output feeds at most one input, each input
    /// is fed at most once, exactly one coder's output is left (the folder's data), and every coder can be reached from
    /// it without a loop.
    @_lifetime(self: copy self)
    mutating func folder(into database: inout Database) throws(SevenZipError) -> Folder {
        let coderCount = try count()
        guard coderCount >= 1, coderCount <= 64 else { throw .unsupportedFeature("a folder of \(coderCount) coders") }
        let firstCoder = database.coders.count
        var inputCount = 0
        var encrypted = false
        for _ in 0..<coderCount {
            let flags = try coderFlags()
            guard flags.idSize <= 8 else { throw .unsupportedFeature("a method ID of \(flags.idSize) bytes") }
            let method = try methodID(byteCount: flags.idSize)
            var inputs = 1
            if flags.isComplex {
                inputs = try count()
                // Every coder reads something: a coder of none would leave its folder without a packed stream.
                guard inputs >= 1 else { throw .invalidHeader("folder's coders (a coder with no inputs)") }
                guard inputs <= 64 else { throw .unsupportedFeature("a coder with \(inputs) inputs") }
                let outputs = try count()
                guard outputs == 1 else { throw .unsupportedFeature("a coder with \(outputs) outputs") }
            }
            var properties = database.properties.count..<database.properties.count
            if flags.hasProperties {
                try database.properties.append(copying: bytes(size()))
                properties = properties.lowerBound..<database.properties.count
            }
            if method == Coder.Method.aes { encrypted = true }
            database.coders.append(Coder(method: method, properties: properties, inputCount: inputs, firstInput: inputCount))
            inputCount += inputs
            guard inputCount <= 64 else { throw .unsupportedFeature("a folder with \(inputCount) inputs") }
        }
        // Each input's source: a coder's output (bound), or a packed stream (-1).
        let firstSource = database.inputSources.count
        database.inputSources.append(contentsOf: repeatElement(-1, count: inputCount))
        var outputUsed = [Bool](repeating: false, count: coderCount)
        let bindCount = coderCount - 1
        guard inputCount >= bindCount else { throw .invalidHeader("folder's coder bindings") }
        for _ in 0..<bindCount {
            let input = try count()
            let coder = try count()
            guard input < inputCount, coder < coderCount, database.inputSources[firstSource + input] < 0, !outputUsed[coder] else {
                throw .invalidHeader("folder's coder bindings")
            }
            database.inputSources[firstSource + input] = Int32(coder)
            outputUsed[coder] = true
        }
        let packedCount = inputCount - bindCount
        // At least one: every coder has an input (checked above), and there's a binding fewer than coders.
        guard packedCount >= 1 else { throw .invalidHeader("folder's packed streams") }
        let firstPacked = database.packedInputs.count
        if packedCount == 1 {
            // The one input no binding feeds.
            guard let input = (0..<inputCount).first(where: { database.inputSources[firstSource + $0] < 0 }) else {
                throw .invalidHeader("folder's coder bindings")
            }
            database.packedInputs.append(Int32(input))
        } else {
            var packedUsed = [Bool](repeating: false, count: inputCount)
            for _ in 0..<packedCount {
                let input = try count()
                guard input < inputCount, database.inputSources[firstSource + input] < 0, !packedUsed[input] else {
                    throw .invalidHeader("folder's packed streams")
                }
                packedUsed[input] = true
                database.packedInputs.append(Int32(input))
            }
        }
        guard let main = outputUsed.firstIndex(of: false) else { throw .invalidHeader("folder's coder bindings (no output)") }
        // Every coder reachable from the main one, once: a loop, or a coder left over, is a damaged graph.
        var visited = [Bool](repeating: false, count: coderCount)
        var stack = [main]
        var reached = 0
        while let coder = stack.popLast() {
            guard !visited[coder] else { throw .invalidHeader("folder's coder bindings (a loop)") }
            visited[coder] = true
            reached += 1
            let entry = database.coders[firstCoder + coder]
            for input in entry.firstInput..<(entry.firstInput + entry.inputCount) {
                let source = Int(database.inputSources[firstSource + input])
                if source >= 0 { stack.append(source) }
            }
        }
        guard reached == coderCount else { throw .invalidHeader("folder's coder bindings (an unused coder)") }
        return Folder(
            coders: firstCoder..<(firstCoder + coderCount), inputSources: firstSource..<(firstSource + inputCount),
            packedInputs: firstPacked..<database.packedInputs.count, firstPackStream: 0, unpackSizes: 0..<0, mainCoder: main,
            crc: nil, substreams: 0..<0, isEncrypted: encrypted
        )
    }

    /// Substreams info: how each folder's data divides into files, their sizes, and their CRCs.
    @_lifetime(self: copy self)
    mutating func substreamsInfo(into database: inout Database, folders: Range<Int>) throws(SevenZipError) {
        var counts = [Int](repeating: 1, count: folders.count)
        var type = try number()
        var countsRead = false
        while true {
            if type == PropertyID.numUnpackStream {
                guard !countsRead else { throw malformed }
                countsRead = true
                var total = 0
                for index in counts.indices {
                    let count = try count()
                    counts[index] = count
                    total += count
                    // Every substream but a folder's last takes a size's byte, and a folder's last its folder: more
                    // than the header can describe is damage.
                    guard total <= remaining + folders.count else { throw malformed }
                }
                type = try number()
                continue
            }
            if type == PropertyID.crc || type == PropertyID.size || type == PropertyID.end { break }
            try skipData()
            type = try number()
        }
        let total = counts.reduce(0, +)
        database.substreamSizes.reserveCapacity(database.substreamSizes.count + total)
        for (offset, folderIndex) in folders.enumerated() {
            let count = counts[offset]
            let start = database.substreamSizes.count
            let folderSize = database.folders[folderIndex].unpackSize(in: database)
            if type == PropertyID.size {
                if count > 0 {
                    var sum = 0
                    for _ in 1..<count {
                        let size = try size()
                        guard size <= folderSize - sum else { throw malformed }
                        sum += size
                        database.substreamSizes.append(size)
                    }
                    database.substreamSizes.append(folderSize - sum)
                }
            } else {
                guard count <= 1 else { throw malformed }
                if count == 1 { database.substreamSizes.append(folderSize) }
            }
            database.folders[folderIndex].substreams = start..<database.substreamSizes.count
        }
        if type == PropertyID.size { type = try number() }

        // CRCs: a folder with one substream and a CRC of its own uses it; the others' are listed here.
        var listed = 0
        for (offset, folderIndex) in folders.enumerated() where !(counts[offset] == 1 && database.folders[folderIndex].crc != nil) {
            listed += counts[offset]
        }
        var crcs: [UInt32?]?
        while type != PropertyID.end {
            if type == PropertyID.crc {
                guard crcs == nil else { throw malformed }
                crcs = try digests(listed)
            } else {
                try skipData()
            }
            type = try number()
        }
        var next = 0
        database.substreamCRCs.reserveCapacity(database.substreamCRCs.count + total)
        for (offset, folderIndex) in folders.enumerated() {
            let folder = database.folders[folderIndex]
            if counts[offset] == 1, let crc = folder.crc {
                database.substreamCRCs.append(crc)
                continue
            }
            for _ in 0..<counts[offset] {
                database.substreamCRCs.append(crcs?[next])
                next += 1
            }
        }
    }
}

// MARK: - The header

extension HeaderParser {
    /// The rest of a header after its `kHeader` ID: archive properties, the main streams info, and the files.
    @_lifetime(self: copy self)
    mutating func header() throws(SevenZipError) -> (Database, [SevenZipEntry]) {
        var database = Database()
        var type = try number()
        if type == PropertyID.archiveProperties {
            while try number() != PropertyID.end {
                try skipData()
            }
            type = try number()
        }
        if type == PropertyID.additionalStreamsInfo {
            throw .unsupportedFeature("additional header streams")
        }
        if type == PropertyID.mainStreamsInfo {
            _ = try streamsInfo(into: &database)
            type = try number()
        }
        var entries: [SevenZipEntry] = []
        if type == PropertyID.filesInfo {
            entries = try files(database)
            type = try number()
        } else if !database.substreamSizes.isEmpty {
            // Streams with no files to name them.
            throw malformed
        }
        // 7-Zip only warns about what follows the files (`UnsupportedFeatureWarning`): so does this reader, by ignoring
        // it, once `kEnd` came.
        guard type == PropertyID.end else { throw malformed }
        return (database, entries)
    }

    /// Files info: the entries, matched to the substreams in order.
    @_lifetime(self: copy self)
    mutating func files(_ database: Database) throws(SevenZipError) -> [SevenZipEntry] {
        let fileCount = try count()
        let streams = database.substreamSizes.count
        // Files past the streams are empty-stream ones, each a bit of the empty-stream vector.
        guard fileCount <= streams || (fileCount - streams) / 8 <= remaining else { throw malformed }
        var emptyStream: [Bool] = []
        var emptyFile: [Bool] = []
        var anti: [Bool] = []
        var emptyCount = 0
        // The names' UTF-16, borrowed from the header.
        var names = RawSpan()
        var creationTimes: [UInt64?] = []
        var accessTimes: [UInt64?] = []
        var modificationTimes: [UInt64?] = []
        var attributes: [UInt32?] = []
        while true {
            let type = try number()
            if type == PropertyID.end { break }
            let section = try bytes(size())
            var property = HeaderParser(section, in: root, isDecoded: isDecoded, dataStart: dataStart, dataEnd: dataEnd)
            switch type {
            case PropertyID.emptyStream:
                emptyStream = try property.bits(fileCount)
                emptyCount = emptyStream.count(where: \.self)
                emptyFile = []
                anti = []
            case PropertyID.emptyFile:
                emptyFile = try property.bits(emptyCount)
            case PropertyID.anti:
                anti = try property.bits(emptyCount)
            case PropertyID.name:
                try property.notExternal()
                names = property.reader.readRemainingBytes()
            case PropertyID.creationTime, PropertyID.accessTime, PropertyID.modificationTime:
                let defined = try property.definedBits(fileCount)
                try property.notExternal()
                var values = [UInt64?](repeating: nil, count: fileCount)
                for index in 0..<fileCount where defined[index] {
                    values[index] = try property.uint64()
                }
                switch type {
                case PropertyID.creationTime: creationTimes = values
                case PropertyID.accessTime: accessTimes = values
                default: modificationTimes = values
                }
            case PropertyID.attributes:
                let defined = try property.definedBits(fileCount)
                try property.notExternal()
                attributes = [UInt32?](repeating: nil, count: fileCount)
                for index in 0..<fileCount where defined[index] {
                    attributes[index] = try property.uint32()
                }
            default:
                // kDummy (padding), kStartPos, kComment, and anything newer: skipped, as 7-Zip skips them.
                break
            }
        }
        guard fileCount - emptyCount == streams else { throw malformed }

        // Each substream's folder and offset in the folder's data.
        var substreamFolder = [Int32](repeating: -1, count: streams)
        var substreamOffset = [Int](repeating: 0, count: streams)
        for (folderIndex, folder) in database.folders.enumerated() {
            var offset = 0
            for substream in folder.substreams {
                substreamFolder[substream] = Int32(folderIndex)
                substreamOffset[substream] = offset
                offset += database.substreamSizes[substream]
            }
        }

        var entries: [SevenZipEntry] = []
        entries.reserveCapacity(fileCount)
        var nameReader = AlignedBytesReader(names)
        var substream = 0
        var emptyIndex = 0
        for index in 0..<fileCount {
            // The name: UTF-16LE up to a NUL (every name ends with one, as 7-Zip requires); without names, every path is
            // empty.
            var path = ""
            if !names.isEmpty {
                do throws(BytesError) {
                    path = try nameReader.read(utf16TerminatedBy: 0, .littleEndian)
                } catch {
                    throw Self.malformed(at: nameReader.located(error, in: root).byteOffset, isDecoded: isDecoded)
                }
            }
            while path.hasSuffix("/") {
                path.removeLast()
            }
            let isEmptyStream = index < emptyStream.count && emptyStream[index]
            let attribute = index < attributes.count ? attributes[index] : nil
            let kind: SevenZipEntry.Kind
            let size: Int
            let crc: UInt32?
            var folder = -1
            var folderOffset = 0
            var stream = -1
            var isAnti = false
            if isEmptyStream {
                let isFile = emptyIndex < emptyFile.count && emptyFile[emptyIndex]
                isAnti = emptyIndex < anti.count && anti[emptyIndex]
                emptyIndex += 1
                kind = isFile ? .file : .directory
                size = 0
                crc = nil
            } else {
                stream = substream
                substream += 1
                folder = Int(substreamFolder[stream])
                folderOffset = substreamOffset[stream]
                size = database.substreamSizes[stream]
                crc = database.substreamCRCs[stream]
                if let attribute, attribute & 0x8000 != 0, (attribute >> 16) & 0o170000 == 0o120000 {
                    kind = .symbolicLink
                } else {
                    kind = .file
                }
            }
            let modification = index < modificationTimes.count ? modificationTimes[index].map { Timestamp(windowsFileTime: $0) } : nil
            let creation = index < creationTimes.count ? creationTimes[index].map { Timestamp(windowsFileTime: $0) } : nil
            let access = index < accessTimes.count ? accessTimes[index].map { Timestamp(windowsFileTime: $0) } : nil
            entries.append(SevenZipEntry(
                index: index, path: path, kind: kind, size: UInt64(size), crc: crc, modificationTime: modification, creationTime: creation,
                accessTime: access, attributes: attribute, isEncrypted: folder >= 0 && database.folders[folder].isEncrypted, isAnti: isAnti,
                folder: folder, folderOffset: folderOffset, substream: stream
            ))
        }
        return entries
    }
}
