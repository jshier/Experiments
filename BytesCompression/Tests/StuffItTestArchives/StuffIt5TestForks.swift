import Bytes

public extension StuffItTestFork {
    /// The forks of the StuffIt 5 archive in `bytes` (its "StuffIt (c)1997-" text at 0, as in `.sit` files and the data
    /// forks of Mac self-extractors), or `nil` if it isn't one or its entries run past the end. Found by walking the
    /// entries' headers as XADMaster's `XADStuffIt5Parser` reads them, nothing more: `method` is the whole method byte
    /// (15 for Arsenic), `crc` the header's CRC-16 (not kept for Arsenic, whose stream ends with a CRC-32).
    static func stuffIt5Forks(_ bytes: [UInt8]) -> [StuffItTestFork]? {
        func byte(_ offset: Int) -> Int? { offset >= 0 && offset < bytes.count ? Int(bytes[offset]) : nil }
        func be16(_ offset: Int) -> Int? {
            guard let high = byte(offset), let low = byte(offset + 1) else { return nil }
            return high << 8 | low
        }
        func be32(_ offset: Int) -> Int? {
            guard let high = be16(offset), let low = be16(offset + 2) else { return nil }
            return high << 16 | low
        }
        guard bytes.count >= 100, bytes[0..<16].elementsEqual("StuffIt (c)1997-".utf8), bytes[82] == 5,
              var remaining = be16(92), let first = be32(94) else { return nil }
        var forks: [StuffItTestFork] = []
        var at = first
        while remaining > 0 {
            remaining -= 1
            guard be32(at) == 0xA5A5_A5A5, let version = byte(at + 4), let headerSize = be16(at + 6),
                  let flags = byte(at + 9), let nameLength = be16(at + 30), let dataLength = be32(at + 34),
                  let dataPacked = be32(at + 38), let dataCRC = be16(at + 42), let dataMethod = byte(at + 46),
                  let passwordLength = byte(at + 47) else { return nil }
            let isFolder = flags & 0x40 != 0
            let encrypted = flags & 0x20 != 0
            if isFolder,
               // Entries of 48 bytes with a data size of all ones follow folders; they count as entries.
               dataLength == 0xFFFF_FFFF {
                remaining += 1
                at += 48
                continue
            }
            var position = at + 48
            if !isFolder && encrypted && dataLength > 0 { position += passwordLength }
            position += nameLength
            if position < at + headerSize {
                guard let commentLength = be16(position) else { return nil }
                position += 4 + commentLength
            }
            guard let flags2 = be16(position) else { return nil }
            position += 4 + 10 + (version == 1 ? 22 : 18)
            if isFolder {
                remaining += dataMethod << 8 | passwordLength // The folder's entry count, at 46.
                at = position
                continue
            }
            var resource: (size: Int, packed: Int, crc: Int, method: Int)?
            if flags2 & 1 != 0 {
                guard let size = be32(position), let packed = be32(position + 4), let crc = be16(position + 8),
                      let method = byte(position + 12), let length = byte(position + 13) else { return nil }
                resource = (size, packed, crc, method)
                position += 14
                if encrypted && size > 0 { position += length }
            }
            let resourcePacked = resource?.packed ?? 0
            guard position + resourcePacked + dataPacked <= bytes.count else { return nil }
            if let resource {
                forks.append(StuffItTestFork(
                    fork: "rsrc", method: resource.method, encrypted: encrypted, size: resource.size,
                    range: position..<(position + resource.packed), crc: UInt16(resource.crc)
                ))
            }
            if dataLength > 0 || resource == nil {
                forks.append(StuffItTestFork(
                    fork: "data", method: dataMethod, encrypted: encrypted, size: dataLength,
                    range: (position + resourcePacked)..<(position + resourcePacked + dataPacked), crc: UInt16(dataCRC)
                ))
            }
            at = position + resourcePacked + dataPacked
        }
        return forks
    }
}
