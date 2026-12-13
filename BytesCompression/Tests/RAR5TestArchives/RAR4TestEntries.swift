import Bytes

// RAR 1.5–4.x archives' files for the decoder's tests and benchmarks, as `RAR4Decoder` takes them: the same entries the
// RAR5 walk makes (`compressionInfo` unused, `unpackVersion` set). Like it, it trusts what it doesn't need (header
// CRC16s, the main and end headers' fields).

package extension RAR5TestEntry {
    /// The archive's file entries (volume `volume` of a set), or `nil` if it isn't RAR 1.5–4.x, its headers are
    /// encrypted, or they don't parse.
    static func rar4Entries(_ bytes: [UInt8], volume: Int = 0) -> [Self]? {
        rar4Entries(bytes.span.bytes, volume: volume)
    }

    /// ``rar4Entries(_:volume:)`` on bytes in place (a mapped archive).
    static func rar4Entries(_ bytes: RawSpan, volume: Int = 0) -> [Self]? {
        let signature: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
        // The signature may follow a self-extractor's code.
        let limit = min(bytes.byteCount &- 7, 4 << 20)
        var start = 0
        var found = false
        while !found && start <= limit {
            var matched = 0
            while matched < 7 {
                // Unsafe: a byte load. Safe: `start + matched` < `start + 7` <= `byteCount`.
                let byte = unsafe bytes.unsafeLoad(fromByteOffset: start + matched, as: UInt8.self)
                guard byte == signature[matched] else { break }
                matched += 1
            }
            found = matched == 7
            if !found { start += 1 }
        }
        guard found else { return nil }
        do throws(BytesError) {
            return try rar4Entries(bytes, from: start + 7, volume: volume)
        } catch {
            return nil
        }
    }

    /// The walk: each block is a CRC16, a type, flags, its header's size, and with the long-block flag (always for
    /// files and service headers) a data size after it.
    private static func rar4Entries(_ bytes: RawSpan, from start: Int, volume: Int) throws(BytesError) -> [Self]? {
        var reader = try LittleEndianBytesReader(bytes, atByteOffset: start)
        var entries: [Self] = []
        // unrar (`extract.cpp`) takes a file's solid flag for versions above 15; at 15 and below, the archive's, for
        // every file after its first (directories not counted).
        var archiveSolid = false, files = 0
        while reader.remainingByteCount >= 7 {
            let blockStart = reader.byteOffset
            try reader.skip(byteCount: 2)
            let type = try reader.read(UInt8.self)
            let flags = try Int(reader.read(UInt16.self))
            let size = try Int(reader.read(UInt16.self))
            guard size >= 7, blockStart + size <= bytes.byteCount else { return nil }
            var header = try LittleEndianBytesReader(bytes.extracting(blockStart..<(blockStart + size)), atByteOffset: 7)
            var dataSize = 0
            if flags & 0x8000 != 0 || type == 0x74 || type == 0x7A {
                dataSize = try Int(header.read(UInt32.self))
            }
            switch type {
            case 0x73:
                // Encrypted headers: nothing more can be read.
                if flags & 0x80 != 0 { return nil }
                archiveSolid = flags & 0x08 != 0
            case 0x74:
                let unpackedLow = try Int(header.read(UInt32.self))
                try header.skip(byteCount: 1) // The host.
                let crc = try header.read(UInt32.self)
                try header.skip(byteCount: 4) // The time.
                let version = try Int(header.read(UInt8.self))
                let method = try Int(header.read(UInt8.self))
                let nameSize = try Int(header.read(UInt16.self))
                try header.skip(byteCount: 4) // Attributes.
                var unpacked: Int? = unpackedLow
                if flags & 0x100 != 0 {
                    try dataSize |= Int(header.read(UInt32.self)) << 32
                    let high = try Int(header.read(UInt32.self))
                    unpacked = high == 0xFFFF_FFFF && unpackedLow == 0xFFFF_FFFF ? nil : high << 32 | unpackedLow
                } else if unpackedLow == 0xFFFF_FFFF {
                    unpacked = nil
                }
                let nameBytes = try [UInt8](copying: header.read(byteCount: nameSize))
                let name = String(decoding: nameBytes.prefix { $0 != 0 }, as: UTF8.self)
                let dataStart = blockStart + size
                guard dataStart + dataSize <= bytes.byteCount else { return nil }
                let isDirectory = flags & 0xE0 == 0xE0
                if !isDirectory { files += 1 }
                let solid = version <= 15 ? archiveSolid && files > 1 : flags & 0x10 != 0
                entries.append(Self(
                    name: name, pieces: [Piece(volume: volume, range: dataStart..<(dataStart + dataSize))],
                    unpackedSize: unpacked, crc: crc, blake2sp: nil, method: method == 0x30 ? 0 : method - 0x30,
                    unpackVersion: version, compressionInfo: 0, dictionarySize: 0x10000 << ((flags >> 5) & 7),
                    extendedDistances: false, solid: solid, isDirectory: isDirectory,
                    isEncrypted: flags & 0x04 != 0, splitBefore: flags & 0x01 != 0, splitAfter: flags & 0x02 != 0
                ))
            case 0x7B:
                return entries
            default:
                break
            }
            guard blockStart + size + dataSize <= bytes.byteCount else { return entries }
            try reader.seek(toByteOffset: blockStart + size + dataSize)
        }
        return entries
    }
}
