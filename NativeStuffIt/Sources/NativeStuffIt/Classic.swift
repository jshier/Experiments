import Bytes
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

    /// Whether `bytes` start with a classic signature: `SIT!`, or the Installer's `STin`, `STi0`–`STi9`, `ST00`–`ST99`,
    /// each with `rLau` at offset 10 (XADMaster's test).
    static func hasMagic(_ bytes: RawSpan) -> Bool {
        guard bytes.byteCount >= 14, BigEndian.u32(bytes, 10) == 0x724C_6175 else { return false }
        if BigEndian.u32(bytes, 0) == 0x5349_5421 { return true }
        let b0 = BigEndian.byte(bytes, 0), b1 = BigEndian.byte(bytes, 1), b2 = BigEndian.byte(bytes, 2), b3 = BigEndian.byte(bytes, 3)
        guard b0 == 0x53, b1 == 0x54 else { return false }
        let digit3 = b3 >= 0x30 && b3 <= 0x39
        if b2 == 0x69 { return b3 == 0x6E || digit3 }
        return b2 >= 0x30 && b2 <= 0x39 && digit3
    }

    /// Reads every entry header, as XADMaster reads them: while a whole header fits before the archive header's total
    /// size; folder end headers without a start are ignored, and folders left open end with the archive.
    ///
    /// - Throws: ``StuffItError/truncated(_:)`` for an archive header or entry header past the file's end;
    ///   ``StuffItError/invalidHeader(_:)`` for an entry header whose CRC doesn't match (XADMaster stops there too).
    static func catalog(_ bytes: RawSpan, base: Int = 0) throws(StuffItError) -> [Record] {
        guard base + archiveHeaderSize <= bytes.byteCount else { throw .truncated("the archive header") }
        // The total size counts from the archive's start (`base`); offsets are `bytes`'s.
        let end = base + Int(BigEndian.u32(bytes, base + 6))
        var records: [Record] = []
        // Each entry takes at least a header: no more records than headers fit.
        records.reserveCapacity((min(end, bytes.byteCount) - base) / entryHeaderSize)
        var folders: [Int32] = []
        var offset = base + archiveHeaderSize
        while offset + entryHeaderSize <= end {
            guard offset + entryHeaderSize <= bytes.byteCount else { throw .truncated("the entry header at \(offset - base)") }
            let header = bytes.extracting(offset..<(offset + entryHeaderSize))
            guard CRC16ARC.checksum(header.extracting(first: 110)) == BigEndian.u16(header, 110) else {
                throw .invalidHeader("entry header at \(offset - base)")
            }
            let resourceMethod = BigEndian.byte(header, 0), dataMethod = BigEndian.byte(header, 1)
            let isDirectory = resourceMethod & folderMask == folderStart || dataMethod & folderMask == folderStart
            if !isDirectory, resourceMethod & folderMask == folderEnd || dataMethod & folderMask == folderEnd {
                _ = folders.popLast()
                offset += entryHeaderSize
                continue
            }
            var record = Record(
                parent: folders.last ?? -1, isDirectory: isDirectory, isEncrypted: false, nameStart: offset + 3,
                // At most 31 bytes, as XADMaster reads them.
                nameCount: min(Int(BigEndian.byte(header, 2)), 31),
                // A folder's Finder information is a `DInfo`: its first 8 bytes a window rectangle, not a type and
                // creator; left out, as unar leaves them (zeros).
                type: isDirectory ? 0 : BigEndian.u32(header, 66), creator: isDirectory ? 0 : BigEndian.u32(header, 70),
                finderFlags: BigEndian.u16(header, 74), created: UInt64(BigEndian.u32(header, 76)), modified: UInt64(BigEndian.u32(header, 80))
            )
            if isDirectory {
                record.isEncrypted = (resourceMethod | dataMethod) & folderContainsEncrypted != 0
                folders.append(Int32(records.count))
                offset += entryHeaderSize
            } else {
                let start = offset + entryHeaderSize
                let resourcePacked = Int(BigEndian.u32(header, 92))
                // A resource fork only when it has bytes, as XADMaster reads it (its packed bytes are skipped either way).
                if BigEndian.u32(header, 84) != 0 {
                    record.resourceFork = fork(header, method: resourceMethod, size: 84, packed: 92, crc: 100, padding: 104, offset: start)
                }
                record.dataFork = fork(header, method: dataMethod, size: 88, packed: 96, crc: 102, padding: 105, offset: start + resourcePacked)
                record.isEncrypted = (record.resourceFork?.isEncrypted ?? false) || (record.dataFork?.isEncrypted ?? false)
                // 32-bit lengths: no overflow in an `Int`.
                offset = start + resourcePacked + Int(BigEndian.u32(header, 96))
            }
            records.append(record)
        }
        return records
    }

    /// A fork from the entry header's fields at these offsets. An encrypted one's key is the last 16 of its packed bytes
    /// (with fewer, it has none: refused when read); its padding byte says how much of its last block isn't data.
    static func fork(_ header: RawSpan, method byte: UInt8, size: Int, packed: Int, crc: Int, padding: Int, offset: Int) -> StuffItFork {
        let packedSize = Int(BigEndian.u32(header, packed))
        var fork = StuffItFork(
            size: Int(BigEndian.u32(header, size)), packedSize: packedSize, method: StuffItMethod(classic: byte),
            crc: BigEndian.u16(header, crc), isEncrypted: byte & encrypted != 0, offset: offset
        )
        if fork.isEncrypted, packedSize >= 16 {
            fork.keyOffset = offset + packedSize - 16
            fork.keyCount = 16
            fork.padding = Int(BigEndian.byte(header, padding))
        }
        return fork
    }
}
