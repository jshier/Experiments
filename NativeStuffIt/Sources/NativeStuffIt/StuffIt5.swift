import Bytes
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
    static let entryMagic: UInt32 = 0xA5A5_A5A5
    /// Entry flags.
    static let directoryFlag: UInt8 = 0x40
    static let encryptedFlag: UInt8 = 0x20

    /// Whether `bytes` start with StuffIt 5's signature: `StuffIt (c)1997-????` then the rest of Aladdin's line (the
    /// year's four bytes vary), as XADMaster tests it; as far as `bytes` go, from the first 16 (a file cut inside its
    /// signature is a StuffIt 5 archive cut short, not something else).
    static func hasMagic(_ bytes: RawSpan) -> Bool {
        let signature: StaticString = "StuffIt (c)1997-YYYY Aladdin Systems, Inc., http://www.aladdinsys.com/StuffIt/\r\n"
        let count = min(bytes.byteCount, signature.utf8CodeUnitCount)
        guard count >= 16 else { return false }
        for index in 0..<count where !(16..<20).contains(index) {
            // Unsafe: a byte of the literal. Safe: `index` is below its length.
            guard unsafe signature.utf8Start[index] == BigEndian.byte(bytes, index) else { return false }
        }
        return true
    }

    /// Reads every entry, as XADMaster reads them: the archive header's count of top-level entries, each folder adding
    /// its own; folder headers whose size field is 0xFFFFFFFF (which follow folders in some archives) skipped. A fork
    /// with a key (StuffIt 5's 5 bytes, or the keys StuffIt 7's encryption leaves on empty data forks, which XADMaster
    /// refuses the archive for) is encrypted: listed, refused when read.
    ///
    /// - Throws: ``StuffItError/truncated(_:)`` for a header past the file's end; ``StuffItError/invalidHeader(_:)`` for
    ///   an entry without its magic or an archive version other than 5.
    static func catalog(_ bytes: RawSpan, base: Int = 0) throws(StuffItError) -> [Record] {
        guard base + 100 <= bytes.byteCount else { throw .truncated("the archive header") }
        guard BigEndian.byte(bytes, base + 82) == 5 else { throw .invalidHeader("archive version \(BigEndian.byte(bytes, base + 82))") }
        var remaining = Int(BigEndian.u16(bytes, base + 92))
        var offset = base + Int(BigEndian.u32(bytes, base + 94))
        var records: [Record] = []
        // An entry takes at least 48 bytes: no more records than that many fit.
        records.reserveCapacity(min(remaining, bytes.byteCount / 48))
        // Folders read so far, by their headers' offsets from `base` (increasing: entries are read in order).
        var folders: [(offset: Int, record: Int32)] = []
        while remaining > 0 {
            remaining -= 1
            let entry = offset
            guard entry >= base, entry + 48 <= bytes.byteCount else { throw .truncated("the entry header at \(entry - base)") }
            guard BigEndian.u32(bytes, entry) == entryMagic else { throw .invalidHeader("entry header at \(entry - base)") }
            let version = BigEndian.byte(bytes, entry + 4)
            let headerEnd = entry + Int(BigEndian.u16(bytes, entry + 6))
            let flags = BigEndian.byte(bytes, entry + 9)
            let folderOffset = Int(BigEndian.u32(bytes, entry + 26))
            let nameCount = Int(BigEndian.u16(bytes, entry + 30))
            let dataSize = BigEndian.u32(bytes, entry + 34)
            let dataPacked = BigEndian.u32(bytes, entry + 38)
            let isDirectory = flags & directoryFlag != 0
            let isEncrypted = flags & encryptedFlag != 0
            var position = entry + 46
            var dataMethod: UInt8 = 0
            var dataKeyed = false
            var dataKey = (offset: -1, count: 0)
            var count = 0
            if isDirectory {
                count = Int(BigEndian.u16(bytes, position))
                position += 2
                // A folder header of no use (XADMaster skips it, not counting it, and reads on right after its count).
                if dataSize == 0xFFFF_FFFF {
                    remaining += 1
                    offset = position
                    continue
                }
            } else {
                dataMethod = BigEndian.byte(bytes, position)
                let keyCount = Int(BigEndian.byte(bytes, position + 1))
                position += 2
                dataKeyed = keyCount > 0 || isEncrypted && dataSize > 0
                dataKey = (position, keyCount)
                position += keyCount
            }
            let nameStart = position
            position += nameCount
            // A comment, when the header goes on past the name.
            if position < headerEnd {
                guard position + 4 <= bytes.byteCount else { throw .truncated("the entry header at \(entry - base)") }
                position += 4 + Int(BigEndian.u16(bytes, position))
            }
            // The second block.
            let secondBlock = 2 + 2 + 4 + 4 + 2 + (version == 1 ? 22 : 18)
            guard position + secondBlock <= bytes.byteCount else { throw .truncated("the entry header at \(entry - base)") }
            let forkFlags = BigEndian.u16(bytes, position)
            let type = BigEndian.u32(bytes, position + 4)
            let creator = BigEndian.u32(bytes, position + 8)
            let finderFlags = BigEndian.u16(bytes, position + 12)
            position += secondBlock
            var resourceFork: StuffItFork?
            var resourcePacked = 0
            if forkFlags & 1 != 0 {
                guard position + 14 <= bytes.byteCount else { throw .truncated("the entry header at \(entry - base)") }
                let size = BigEndian.u32(bytes, position)
                resourcePacked = Int(BigEndian.u32(bytes, position + 4))
                let crc = BigEndian.u16(bytes, position + 8)
                let method = BigEndian.byte(bytes, position + 12)
                let keyCount = Int(BigEndian.byte(bytes, position + 13))
                position += 14
                let keyed = keyCount > 0 || isEncrypted && size > 0
                // As XADMaster reads it: a resource fork whenever the flag says so (a folder's is skipped below).
                resourceFork = StuffItFork(
                    size: Int(size), packedSize: resourcePacked, method: StuffItMethod(classic: method), crc: crc, isEncrypted: keyed,
                    offset: 0, keyOffset: position, keyCount: keyCount
                )
                position += keyCount
            }
            guard nameStart + nameCount <= bytes.byteCount else { throw .truncated("the entry header at \(entry - base)") }
            let dataStart = position
            let parent = Self.folder(at: folderOffset, in: folders)
            var record = Record(
                parent: parent, isDirectory: isDirectory, isEncrypted: false, nameStart: nameStart, nameCount: nameCount,
                type: isDirectory ? 0 : type, creator: isDirectory ? 0 : creator, finderFlags: finderFlags,
                created: UInt64(BigEndian.u32(bytes, entry + 10)), modified: UInt64(BigEndian.u32(bytes, entry + 14))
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
                    size: Int(dataSize), packedSize: Int(dataPacked), method: StuffItMethod(classic: dataMethod),
                    crc: BigEndian.u16(bytes, entry + 42), isEncrypted: dataKeyed, offset: dataStart + resourcePacked, keyOffset: dataKey.offset,
                    keyCount: dataKey.count
                )
                record.isEncrypted = (record.resourceFork?.isEncrypted ?? false) || dataKeyed
                // 32-bit lengths: no overflow in an `Int`.
                offset = dataStart + resourcePacked + Int(dataPacked)
            }
            records.append(record)
        }
        return records
    }

    /// The archive's password check (encrypted archives: flag 0x80): 5 bytes after the header (and its optional
    /// parts, flags 0x10 and 0x20), the first 5 of the MD5 of the key, itself the first 5 of the password's MD5.
    /// `nil` for an archive without one, or one of another length (XADMaster refuses those).
    static func passwordHash(_ bytes: RawSpan, base: Int = 0) -> InlineArray<5, UInt8>? {
        guard base + 100 <= bytes.byteCount else { return nil }
        let flags = BigEndian.byte(bytes, base + 83)
        guard flags & 0x80 != 0 else { return nil }
        var position = base + 100
        if flags & 0x10 != 0 { position += 14 }
        if flags & 0x20 != 0 { position += 4 }
        guard position + 6 <= bytes.byteCount, BigEndian.byte(bytes, position) == 5 else { return nil }
        var hash = InlineArray<5, UInt8>(repeating: 0)
        for index in 0..<5 {
            hash[index] = BigEndian.byte(bytes, position + 1 + index)
        }
        return hash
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
