import Bytes
import BytesMacros
import Disk

/// The StuffIt 5 container (StuffIt 5–8's `.sit`; XADMaster's `XADStuffIt5Parser`): an 80-byte text signature, an
/// archive header, then entries read in sequence, each a header with a variable part (name, comment) and a second block
/// (Finder information, the resource fork's description), then a file's resource fork and data fork. A folder's header
/// counts its entries, which follow it; parents are found by their headers' offsets. Offsets are relative to the
/// archive's start (`base`: a self-extractor's archive starts past its code).
///
///     archive header:  text(80) … version(1)@82 = 5, flags(1)@83, totalSize(4)@84, …(4)@88, rootCount(2)@92,
///                      firstEntry(4)@94, crc(2)@98
///     entry header:    0xA5A5A5A5(4) version(1) …(1) headerSize(2)@6 …(1) flags(1)@9 created(4)@10 modified(4)@14
///                      previous(4)@18 next(4)@22 folder(4)@26 nameLength(2)@30 headerCRC(2)@32 dataSize(4)@34
///                      dataPacked(4)@38 dataCRC(2)@42 …(2)
///                      a file:   dataMethod(1)@46 keyLength(1)@47 key name [commentSize(2) …(2) comment]
///                      a folder: count(2)@46 name [commentSize(2) …(2) comment]
///     second block:    forkFlags(2) …(2) type(4) creator(4) finderFlags(2) …(18, or 22 for entry version 1)
///                      [resource fork: size(4) packed(4) crc(2) …(2) method(1) keyLength(1) key] (forkFlags bit 0)
enum StuffIt5 {
    /// Entry flags.
    static let directoryFlag: UInt8 = 0x40
    static let encryptedFlag: UInt8 = 0x20

    /// The archive header, after the signature (``hasMagic(_:)`` checked it).
    @BinaryRecord(.bigEndian)
    struct ArchiveHeader {
        var text: Padding<80>
        var unknown80: Padding<2>
        /// 5 (others are refused).
        @Field(Byte.self) var version: UInt8
        /// 0x80: encrypted (``passwordHash(_:base:)``); 0x10 and 0x20: optional parts after the header.
        @Field(Byte.self) var flags: UInt8
        @Field(Byte4.self) var totalSize: UInt32
        var unknown88: Padding<4>
        @Field(Byte2.self) var rootCount: Int
        /// From the archive's start.
        @Field(Byte4.self) var firstEntry: Int
        /// CRC-16/ARC of the header, its optional parts included: up to the first entry.
        @Field(Byte2.self) var crc: UInt16
    }

    /// An entry header's fixed part, and the two bytes after it that differ between files and folders.
    @BinaryRecord(.bigEndian)
    struct EntryHeader {
        @Magic(Byte4.self, 0xA5A5_A5A5) var magic: Magic
        @Field(Byte.self) var version: UInt8
        @Field(Byte.self) var unknown5: UInt8
        /// From the entry's start.
        @Field(Byte2.self) var headerSize: Int
        @Field(Byte.self) var unknown8: UInt8
        @Field(Byte.self) var flags: UInt8
        @Field(Byte4.self) var created: UInt32
        @Field(Byte4.self) var modified: UInt32
        var previous: Padding<4>
        var next: Padding<4>
        /// The folder's header, from the archive's start.
        @Field(Byte4.self) var folder: Int
        @Field(Byte2.self) var nameLength: Int
        /// CRC-16/ARC of the header's ``headerSize`` bytes (not its second block).
        @Field(Byte2.self) var headerCRC: UInt16
        @Field(Byte4.self) var dataSize: UInt32
        @Field(Byte4.self) var dataPacked: UInt32
        @Field(Byte2.self) var dataCRC: UInt16
        var unknown44: Padding<2>
        /// A file's; a folder's two bytes here are its count of entries (``folderCount``).
        @Field(Byte.self) var dataMethod: UInt8
        @Field(Byte.self) var keyCount: Int

        var folderCount: Int { Int(dataMethod) << 8 | keyCount }
    }

    /// A comment's size, before the comment.
    @BinaryRecord(.bigEndian)
    struct CommentHeader {
        @Field(Byte2.self) var size: Int
        var unknown: Padding<2>
    }

    /// The second block's fixed part (entry version 1 has 4 bytes more).
    @BinaryRecord(.bigEndian)
    struct SecondBlock {
        /// Bit 0: a resource fork's description follows.
        @Field(Byte2.self) var forkFlags: UInt16
        var unknown2: Padding<2>
        @Field(Byte4.self) var type: UInt32
        @Field(Byte4.self) var creator: UInt32
        @Field(Byte2.self) var finderFlags: UInt16
        var unknown14: Padding<18>
    }

    /// The resource fork's description, before its key.
    @BinaryRecord(.bigEndian)
    struct ResourceForkHeader {
        @Field(Byte4.self) var size: UInt32
        @Field(Byte4.self) var packed: UInt32
        @Field(Byte2.self) var crc: UInt16
        var unknown10: Padding<2>
        @Field(Byte.self) var method: UInt8
        @Field(Byte.self) var keyCount: Int
    }

    /// An encrypted archive's password check: its length (5), then the bytes.
    @BinaryRecord(.bigEndian)
    struct PasswordCheck {
        @Field(Byte.self, expecting: 5) var length: UInt8
        @Field(Byte.self, count: 5) var hash: InlineArray<5, UInt8>
    }

    /// Whether `bytes` start with StuffIt 5's signature: `StuffIt (c)1997-????` then the rest of Aladdin's line (the
    /// year's four bytes vary), as XADMaster tests it; as far as `bytes` go, from the first 16 (a file cut inside its
    /// signature is a StuffIt 5 archive cut short, not something else).
    static func hasMagic(_ bytes: RawSpan) -> Bool {
        // The line's 80 bytes: the copyright, the year (any), then Aladdin's name and address, as far as `bytes` go.
        let line = bytes.extracting(first: min(bytes.byteCount, 80))
        return line.hasPrefix("StuffIt (c)1997-")
            && line.extracting(droppingFirst: min(line.byteCount, 20))
            .isPrefix(of: " Aladdin Systems, Inc., http://www.aladdinsys.com/StuffIt/\r\n")
    }

    /// Reads every entry, as XADMaster reads them: the archive header's count of top-level entries, each folder adding
    /// its own; folder headers whose size field is 0xFFFFFFFF (which follow folders in some archives) skipped. A fork
    /// with a key (StuffIt 5's 5 bytes, or the keys StuffIt 7's encryption leaves on empty data forks, which XADMaster
    /// refuses the archive for) is encrypted: listed, refused when read.
    ///
    /// - Throws: ``StuffItError/truncated(_:)`` for a header past the file's end; ``StuffItError/invalidHeader(_:)`` for
    ///   an entry without its magic or an archive version other than 5.
    ///
    /// - Parameter mismatched: Counts the headers whose CRCs don't match. They're read all the same, as unar reads them: some
    ///   tools don't write them.
    static func catalog(_ bytes: RawSpan, base: Int = 0, mismatched: inout Int) throws(StuffItError) -> [Record] {
        let archive = try rethrowing(as: { _ in StuffItError.truncated("the archive header") }) { () throws(BytesError) in
            try bytes.read(ArchiveHeader.self, at: base)
        }
        guard archive.version == 5 else { throw .invalidHeader("archive version \(archive.version)") }
        if !matches(archive.crc, bytes, base, size: archive.firstEntry, crcAt: 98) { mismatched += 1 }
        var remaining = archive.rootCount
        var offset = base + archive.firstEntry
        var records: [Record] = []
        // An entry takes at least 48 bytes: no more records than that many fit.
        records.reserveCapacity(min(remaining, bytes.byteCount / 48))
        // Folders read so far, by their headers' offsets from `base` (increasing: entries are read in order).
        var folders: [(offset: Int, record: Int32)] = []
        while remaining > 0 {
            remaining -= 1
            let entry = offset
            guard entry >= base else { throw .truncated("the entry header at \(entry - base)") }
            let header = try rethrowing(as: { error in
                error == .mismatch ? StuffItError.invalidHeader("entry header at \(entry - base)") : .truncated("the entry header at \(entry - base)")
            }) { () throws(BytesError) in
                try bytes.read(EntryHeader.self, at: entry)
            }
            let headerEnd = entry + header.headerSize
            if !matches(header.headerCRC, bytes, entry, size: header.headerSize, crcAt: 32) { mismatched += 1 }
            let nameCount = header.nameLength
            let dataSize = header.dataSize
            let isDirectory = header.flags & directoryFlag != 0
            let isEncrypted = header.flags & encryptedFlag != 0
            var position = entry + EntryHeader.byteCount
            var dataMethod: UInt8 = 0
            var dataKeyed = false
            var dataKey = (offset: -1, count: 0)
            var count = 0
            if isDirectory {
                count = header.folderCount
                // A folder header of no use (XADMaster skips it, not counting it, and reads on right after its count).
                if dataSize == 0xFFFF_FFFF {
                    remaining += 1
                    offset = position
                    continue
                }
            } else {
                dataMethod = header.dataMethod
                dataKeyed = header.keyCount > 0 || isEncrypted && dataSize > 0
                dataKey = (position, header.keyCount)
                position += header.keyCount
            }
            let nameStart = position
            position += nameCount
            // The rest of the header: a comment (when the header goes on past the name), the second block, and a resource
            // fork's description. Its key isn't bounded here: the fork's reading refuses one past the end.
            let (block, resource, keyStart) = try rethrowing(as: { _ in StuffItError.truncated("the entry header at \(entry - base)") }) {
                () throws(BytesError) in
                var reader = try BigEndianBytesReader(bytes, atByteOffset: position)
                if position < headerEnd {
                    try reader.skip(byteCount: reader.read(CommentHeader.self).size)
                }
                let block = try reader.read(SecondBlock.self)
                if header.version == 1 { try reader.skip(byteCount: 4) }
                let resource = block.forkFlags & 1 != 0 ? try reader.read(ResourceForkHeader.self) : nil
                return (block, resource, reader.byteOffset)
            }
            position = keyStart
            var resourceFork: StuffItFork?
            var resourcePacked = 0
            if let resource {
                resourcePacked = Int(resource.packed)
                let keyed = resource.keyCount > 0 || isEncrypted && resource.size > 0
                // As XADMaster reads it: a resource fork whenever the flag says so (a folder's is skipped below).
                resourceFork = StuffItFork(
                    size: Int(resource.size), packedSize: resourcePacked, method: StuffItMethod(classic: resource.method), crc: resource.crc,
                    isEncrypted: keyed, offset: 0, keyOffset: position, keyCount: resource.keyCount
                )
                position += resource.keyCount
            }
            let dataStart = position
            let parent = Self.folder(at: header.folder, in: folders)
            var record = Record(
                parent: parent, isDirectory: isDirectory, isEncrypted: false, nameStart: nameStart, nameCount: nameCount,
                type: isDirectory ? 0 : block.type, creator: isDirectory ? 0 : block.creator, finderFlags: block.finderFlags,
                created: UInt64(header.created), modified: UInt64(header.modified)
            )
            if isDirectory {
                record.isEncrypted = isEncrypted
                folders.append((entry - base, Int32(records.count)))
                remaining += count
                offset = dataStart
            } else {
                if var fork = resourceFork {
                    fork.offset = dataStart
                    // Bytes only: a resource fork of size 0 isn't one (as the classic container's reading has it).
                    record.resourceFork = fork.size > 0 ? fork : nil
                }
                record.dataFork = StuffItFork(
                    size: Int(dataSize), packedSize: Int(header.dataPacked), method: StuffItMethod(classic: dataMethod),
                    crc: header.dataCRC, isEncrypted: dataKeyed, offset: dataStart + resourcePacked, keyOffset: dataKey.offset,
                    keyCount: dataKey.count
                )
                record.isEncrypted = (record.resourceFork?.isEncrypted ?? false) || dataKeyed
                // 32-bit lengths: no overflow in an `Int`.
                offset = dataStart + resourcePacked + Int(header.dataPacked)
            }
            records.append(record)
        }
        // Each header says where the next is, so what no CRC covers (an entry's second block) shows in where the last ends.
        // (Folder headers of no use may follow it.)
        while let header = try? bytes.read(EntryHeader.self, at: offset), header.flags & directoryFlag != 0, header.dataSize == 0xFFFF_FFFF {
            offset += EntryHeader.byteCount
        }
        if offset - base != Int(archive.totalSize) { mismatched += 1 }
        return records
    }

    /// Whether the header of `size` bytes at `start` has the CRC-16/ARC `crc`, its own two bytes (at `offset`) as zeros.
    private static func matches(_ crc: UInt16, _ bytes: RawSpan, _ start: Int, size: Int, crcAt offset: Int) -> Bool {
        guard size >= offset + 2, start + size <= bytes.byteCount else { return false }
        let header = bytes.extracting(start..<(start + size)), zeros: [2 of UInt8] = [0, 0]
        let before = CRC16ARC.checksum(zeros.span.bytes, continuing: CRC16ARC.checksum(header.extracting(..<offset)))
        return CRC16ARC.checksum(header.extracting((offset + 2)...), continuing: before) == crc
    }

    /// The archive's password check (encrypted archives: flag 0x80): 5 bytes after the header (and its optional
    /// parts, flags 0x10 and 0x20), the first 5 of the MD5 of the key, itself the first 5 of the password's MD5.
    /// `nil` for an archive without one, or one of another length (XADMaster refuses those).
    static func passwordHash(_ bytes: RawSpan, base: Int = 0) -> InlineArray<5, UInt8>? {
        guard let archive = try? bytes.read(ArchiveHeader.self, at: base), archive.flags & 0x80 != 0 else { return nil }
        var position = base + ArchiveHeader.byteCount
        if archive.flags & 0x10 != 0 { position += 14 }
        if archive.flags & 0x20 != 0 { position += 4 }
        return (try? bytes.read(PasswordCheck.self, at: position))?.hash
    }

    /// The record of the folder whose header is at `offset` (from the archive's start), or -1 (the top: XADMaster puts
    /// an entry whose folder isn't found there).
    static func folder(at offset: Int, in folders: [(offset: Int, record: Int32)]) -> Int32 {
        var low = 0, high = folders.count
        while low < high {
            let middle = (low + high) / 2
            if folders[middle].offset < offset { low = middle + 1 } else { high = middle }
        }
        return low < folders.count && folders[low].offset == offset ? folders[low].record : -1
    }
}
