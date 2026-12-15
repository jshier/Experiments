import Bytes
import BytesMacros
import Disk

/// The classic container (StuffIt 1.5–4.5; XADMaster's `XADStuffItParser`): a 22-byte archive header, then a 112-byte
/// header per entry, each file's resource fork then its data fork after its header. Folders are a start header (method
/// byte 0x20 under mask 0x6F) and an end header (0x21) around their entries.
///
///     archive header:  magic(4) count(2, unused) totalSize(4) "rLau"(4) version(1) … (22 bytes)
///     entry header:    rsrcMethod(1) dataMethod(1) nameLength(1) name(31) … type(4)@66 creator(4)@70 flags(2)@74
///                      created(4)@76 modified(4)@80 rsrcSize(4)@84 dataSize(4)@88 rsrcPacked(4)@92 dataPacked(4)@96
///                      rsrcCRC(2)@100 dataCRC(2)@102 … headerCRC(2)@110 (CRC-16/ARC of bytes 0–109)
enum Classic {
    static let archiveHeaderSize = 22
    static let entryHeaderSize = 112
    /// A method byte's folder bits (0x20 start, 0x21 end) are compared under this mask.
    static let folderMask: UInt8 = 0x6F
    static let folderStart: UInt8 = 0x20
    static let folderEnd: UInt8 = 0x21
    /// A method byte's encryption flag.
    static let encrypted: UInt8 = 0x80
    /// On a folder's method byte: it contains encrypted entries. On a file's it means nothing (XADMaster decodes the
    /// method in the low 4 bits, whatever this bit says).
    static let folderContainsEncrypted: UInt8 = 0x10

    /// The archive header. Its signature isn't checked here: ``hasMagic(_:)`` chose the format.
    @BinaryRecord(.bigEndian)
    struct ArchiveHeader {
        var signature: Padding<Byte4>
        var count: Padding<Byte2>
        /// The archive's size, from its start.
        @Field(Byte4.self) var totalSize: UInt32
        var rLau: Padding<Byte4>
        var rest: Padding<Byte8>
    }

    /// An entry header: a folder's start or end, or a file's, its forks after it.
    @BinaryRecord(.bigEndian)
    struct EntryHeader {
        @Field(Byte.self) var resourceMethod: UInt8
        @Field(Byte.self) var dataMethod: UInt8
        @Field(Byte.self) var nameLength: Int
        /// Read from the mapping where it's shown (``Record/nameStart``).
        var name: Padding<Byte16>
        var nameRest: Padding<Byte15>
        var unused34: Padding<Byte16>
        var unused50: Padding<Byte16>
        @Field(Byte4.self) var type: UInt32
        @Field(Byte4.self) var creator: UInt32
        @Field(Byte2.self) var finderFlags: UInt16
        @Field(Byte4.self) var created: UInt32
        @Field(Byte4.self) var modified: UInt32
        @Field(Byte4.self) var resourceSize: UInt32
        @Field(Byte4.self) var dataSize: UInt32
        @Field(Byte4.self) var resourcePacked: UInt32
        @Field(Byte4.self) var dataPacked: UInt32
        @Field(Byte2.self) var resourceCRC: UInt16
        @Field(Byte2.self) var dataCRC: UInt16
        /// An encrypted fork's padding: how much of its last block isn't data.
        @Field(Byte.self) var resourcePadding: UInt8
        @Field(Byte.self) var dataPadding: UInt8
        var unused106: Padding<Byte4>
        /// CRC-16/ARC of the bytes before it.
        @Field(Byte2.self) var headerCRC: UInt16
    }

    /// Whether `bytes` start with a classic signature: `SIT!`, or the Installer's `STin`, `STi0`–`STi9`, `ST00`–`ST99`,
    /// each with `rLau` at offset 10 (XADMaster's test).
    static func hasMagic(_ bytes: RawSpan) -> Bool {
        guard bytes.bytes(from: 10).hasPrefix(Byte4(ascii: "rLau")) else { return false }
        if bytes.hasPrefix(Byte4(ascii: "SIT!")) { return true }
        guard bytes.hasPrefix(Byte2(ascii: "ST")), let installer = try? bytes.read(Byte2.self, .bigEndian, at: 2) else { return false }
        let third = UInt8(truncatingIfNeeded: installer >> 8), fourth = UInt8(truncatingIfNeeded: installer)
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        if third == UInt8(ascii: "i") { return fourth == UInt8(ascii: "n") || digits.contains(fourth) }
        return digits.contains(third) && digits.contains(fourth)
    }

    /// Reads every entry header, as XADMaster reads them: while a whole header fits before the archive header's total
    /// size; folder end headers without a start are ignored, and folders left open end with the archive.
    ///
    /// - Throws: ``StuffItError/truncated(_:)`` for an archive header or entry header past the file's end;
    ///   ``StuffItError/invalidHeader(_:)`` for an entry header whose CRC doesn't match (XADMaster stops there too).
    static func catalog(_ bytes: RawSpan, base: Int = 0) throws(StuffItError) -> [Record] {
        let archive = try rethrowing(as: { _ in StuffItError.truncated("the archive header") }) { () throws(BytesError) in
            try bytes.read(ArchiveHeader.self, at: base)
        }
        // The total size counts from the archive's start (`base`); offsets are `bytes`'s.
        let end = base + Int(archive.totalSize)
        var records: [Record] = []
        // Each entry takes at least a header: no more records than headers fit.
        records.reserveCapacity((min(end, bytes.byteCount) - base) / entryHeaderSize)
        var folders: [Int32] = []
        var offset = base + archiveHeaderSize
        while offset + entryHeaderSize <= end {
            let header = try rethrowing(as: { _ in StuffItError.truncated("the entry header at \(offset - base)") }) { () throws(BytesError) in
                try bytes.read(EntryHeader.self, at: offset)
            }
            guard CRC16ARC.checksum(bytes.extracting(offset..<(offset + entryHeaderSize - 2))) == header.headerCRC else {
                throw .invalidHeader("entry header at \(offset - base)")
            }
            let resourceMethod = header.resourceMethod, dataMethod = header.dataMethod
            let isDirectory = resourceMethod & folderMask == folderStart || dataMethod & folderMask == folderStart
            if !isDirectory, resourceMethod & folderMask == folderEnd || dataMethod & folderMask == folderEnd {
                _ = folders.popLast()
                offset += entryHeaderSize
                continue
            }
            var record = Record(
                parent: folders.last ?? -1, isDirectory: isDirectory, isEncrypted: false, nameStart: offset + 3,
                // At most 31 bytes, as XADMaster reads them.
                nameCount: min(header.nameLength, 31),
                // A folder's Finder information is a `DInfo`: its first 8 bytes a window rectangle, not a type and
                // creator; left out, as unar leaves them (zeros).
                type: isDirectory ? 0 : header.type, creator: isDirectory ? 0 : header.creator,
                finderFlags: header.finderFlags, created: UInt64(header.created), modified: UInt64(header.modified)
            )
            if isDirectory {
                record.isEncrypted = (resourceMethod | dataMethod) & folderContainsEncrypted != 0
                folders.append(Int32(records.count))
                offset += entryHeaderSize
            } else {
                let start = offset + entryHeaderSize
                let resourcePacked = Int(header.resourcePacked)
                // A resource fork only when it has bytes, as XADMaster reads it (its packed bytes are skipped either way).
                if header.resourceSize != 0 {
                    record.resourceFork = fork(
                        method: resourceMethod, size: header.resourceSize, packed: header.resourcePacked, crc: header.resourceCRC,
                        padding: header.resourcePadding, offset: start
                    )
                }
                record.dataFork = fork(
                    method: dataMethod, size: header.dataSize, packed: header.dataPacked, crc: header.dataCRC, padding: header.dataPadding,
                    offset: start + resourcePacked
                )
                record.isEncrypted = (record.resourceFork?.isEncrypted ?? false) || (record.dataFork?.isEncrypted ?? false)
                // 32-bit lengths: no overflow in an `Int`.
                offset = start + resourcePacked + Int(header.dataPacked)
            }
            records.append(record)
        }
        return records
    }

    /// A fork from the entry header's fields. An encrypted one's key is the last 16 of its packed bytes (with fewer, it
    /// has none: refused when read); its padding byte says how much of its last block isn't data.
    static func fork(method byte: UInt8, size: UInt32, packed: UInt32, crc: UInt16, padding: UInt8, offset: Int) -> StuffItFork {
        let packedSize = Int(packed)
        var fork = StuffItFork(
            size: Int(size), packedSize: packedSize, method: StuffItMethod(classic: byte), crc: crc, isEncrypted: byte & encrypted != 0,
            offset: offset
        )
        if fork.isEncrypted, packedSize >= 16 {
            fork.keyOffset = offset + packedSize - 16
            fork.keyCount = 16
            fork.padding = Int(padding)
        }
        return fork
    }
}
