import Bytes
package import Foundation

// One RAR5 header walk for the decoder's tests and benchmarks (they had one each): the files of unencrypted RAR5
// volumes, as `RAR5Decoder` takes them. The archive layer proper is NativeRar's, which depends on this package, so it
// can't be used here. It trusts what it doesn't need (header CRCs, the main and end headers' fields).

/// A file's packed data in an unencrypted RAR5 archive, one volume or several, found by walking its headers.
package struct RAR5TestEntry: Sendable {
    /// A part of the packed data: a range of a volume's bytes, and for a part followed by another, the CRC-32 of its
    /// packed bytes (RAR5 records it in every part but the last).
    package struct Piece: Sendable {
        package var volume: Int
        package var range: Range<Int>
        package var packedCRC: UInt32?

        package init(volume: Int, range: Range<Int>, packedCRC: UInt32? = nil) {
            self.volume = volume
            self.range = range
            self.packedCRC = packedCRC
        }
    }

    package var name: String
    package var pieces: [Piece]
    package var unpackedSize: Int?
    package var crc: UInt32?
    package var blake2sp: [UInt8]?
    package var method: Int
    /// RAR 1.5–4.x's unpack version (`UNP_VER`); 0 for RAR5.
    package var unpackVersion = 0
    /// The header's compression information, and the dictionary and distance codes this parse reads from it (the
    /// old parse, kept to check `RAR5Parameters(compressionInfo:)` against).
    package var compressionInfo: UInt64
    package var dictionarySize: Int
    package var extendedDistances: Bool
    package var solid: Bool
    package var isDirectory: Bool
    package var isEncrypted: Bool
    /// Continues from the previous volume, continues in the next.
    package var splitBefore: Bool
    package var splitAfter: Bool

    package var isSplit: Bool { splitBefore || splitAfter }

    /// Stored and compressed files: what the decoder is given (directories and stored files aren't).
    package var isCompressedFile: Bool { !isDirectory && method != 0 }

    /// The files of volumes in order, each split file's parts joined into one entry with the last part's checksum, or
    /// `nil` if a part doesn't continue the file before it.
    package static func joined(_ volumes: [[Self]]) -> [Self]? {
        var files: [Self] = []
        var open: Self?
        for volume in volumes {
            for entry in volume {
                if entry.splitBefore {
                    guard var file = open, file.name == entry.name else { return nil }
                    file.pieces[file.pieces.count - 1].packedCRC = file.crc
                    file.pieces += entry.pieces
                    file.crc = entry.crc
                    file.blake2sp = entry.blake2sp
                    file.splitAfter = entry.splitAfter
                    open = file
                } else {
                    guard open == nil else { return nil }
                    open = entry
                }
                if let file = open, !file.splitAfter {
                    files.append(file)
                    open = nil
                }
            }
        }
        return open == nil ? files : nil
    }

    /// Volumes of multi-volume sets among `files`, grouped by name and ordered: `NAME.partN.rar`, or `NAME.rar`
    /// followed by `NAME.r00`, `NAME.r01`, ….
    package static func volumeSets(_ files: [URL]) -> [[URL]] {
        var sets: [String: [(Int, URL)]] = [:]
        for file in files {
            let name = file.lastPathComponent.lowercased()
            let directory = file.deletingLastPathComponent().path(percentEncoded: false)
            if let match = name.wholeMatch(of: /(.+)\.part(\d+)\.rar/), let number = Int(match.2) {
                sets[directory + "/" + match.1 + ".part", default: []].append((number, file))
            } else if let match = name.wholeMatch(of: /(.+)\.r(\d\d)/), let number = Int(match.2) {
                sets[directory + "/" + match.1 + ".r", default: []].append((number + 1, file))
            } else if let match = name.wholeMatch(of: /(.+)\.rar/) {
                sets[directory + "/" + match.1 + ".r", default: []].append((0, file))
            }
        }
        return sets.values.filter { $0.count > 1 }.map { $0.sorted { $0.0 < $1.0 }.map(\.1) }
            .sorted { $0[0].path < $1[0].path }
    }

    /// The archive's file entries (volume `volume` of a set), or `nil` if it isn't RAR5, its headers are encrypted,
    /// or they don't parse.
    package static func entries(_ bytes: [UInt8], volume: Int = 0) -> [Self]? {
        let signature: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        // The signature may follow a self-extractor's code (up to 4 MiB of it).
        let limit = min(bytes.count &- 8, 4 << 20)
        // `while` loops, not `(0...limit).first(where:)` over slices: unoptimized, those are unspecialized generic
        // calls per position, up to 4 MiB of them for a file that isn't RAR5 (`LESSONS.md`, "Debug test time is
        // `for … in` over ranges").
        var start = 0
        var found = false
        while !found && start <= limit {
            var matched = 0
            while matched < 8 && bytes[start + matched] == signature[matched] {
                matched += 1
            }
            found = matched == 8
            if !found { start += 1 }
        }
        guard found else { return nil }
        do throws(BytesError) {
            return try entries(bytes.span.bytes, from: start + 8, volume: volume)
        } catch {
            return nil
        }
    }

    /// The walk: each block is a CRC-32, its header's size, the header (type, flags, the extra area's and data's sizes,
    /// then the type's fields, the extra area last), then its data.
    private static func entries(_ bytes: RawSpan, from start: Int, volume: Int) throws(BytesError) -> [Self]? {
        var reader = try LittleEndianBytesReader(bytes, atByteOffset: start)
        var entries: [Self] = []
        while reader.remainingByteCount >= 7 {
            try reader.skip(byteCount: 4)
            let headerSize = try reader.vint()
            guard headerSize > 0, headerSize <= reader.remainingByteCount else { return nil }
            let headerEnd = reader.byteOffset + headerSize
            var header = try LittleEndianBytesReader(reader.read(byteCount: headerSize))
            let type = try header.vint(), flags = try header.vint()
            let extraSize = flags & 1 != 0 ? try header.vint() : 0
            let dataSize = flags & 2 != 0 ? try header.vint() : 0
            guard dataSize <= reader.remainingByteCount, extraSize <= headerSize else { return nil }
            // Encrypted headers (4): nothing more can be read. The end of the archive (5).
            if type == 4 { return nil }
            if type == 5 { break }
            if type == 2 {
                let fileFlags = try header.vint(), unpacked = try header.vint()
                _ = try header.vint() // Attributes.
                if fileFlags & 2 != 0 { try header.skip(byteCount: 4) } // The modification time.
                let crc = fileFlags & 4 != 0 ? try header.read(UInt32.self) : nil
                let info = try header.vint()
                _ = try header.vint() // The host OS.
                let name = try String(decoding: [UInt8](copying: header.read(byteCount: header.vint())), as: UTF8.self)
                // The extra records: encryption (1), hash (2, type 0: BLAKE2sp).
                var encrypted = false
                var blake: [UInt8]?
                try header.seek(toByteOffset: headerSize - extraSize)
                while !header.isAtEnd {
                    var record = try LittleEndianBytesReader(header.read(byteCount: header.vint()))
                    let recordType = try record.vint()
                    if recordType == 1 { encrypted = true }
                    if recordType == 2, try record.vint() == 0, record.remainingByteCount >= 32 {
                        blake = try [UInt8](copying: record.read(byteCount: 32))
                    }
                }
                let version = info & 0x3F
                var dictionary = 0x20000 << ((info >> 10) & (version == 0 ? 0x0F : 0x1F))
                if version == 1 { dictionary += dictionary / 32 * ((info >> 15) & 0x1F) }
                entries.append(Self(
                    name: name, pieces: [Piece(volume: volume, range: headerEnd..<(headerEnd + dataSize))],
                    unpackedSize: fileFlags & 8 != 0 ? nil : unpacked, crc: crc, blake2sp: blake,
                    method: (info >> 7) & 7, compressionInfo: UInt64(info), dictionarySize: dictionary,
                    extendedDistances: version == 1 && info & 0x10_0000 == 0, solid: info & 0x40 != 0,
                    isDirectory: fileFlags & 1 != 0, isEncrypted: encrypted, splitBefore: flags & 0x08 != 0,
                    splitAfter: flags & 0x10 != 0
                ))
            }
            try reader.skip(byteCount: dataSize)
        }
        return entries
    }
}

extension LittleEndianBytesReader {
    /// A RAR5 vint (LEB128 of up to 10 bytes, read as unrar reads it), as an `Int`.
    mutating func vint() throws(BytesError) -> Int {
        guard let value = try Int(exactly: read(.leb128(truncatingOverflow: true))) else { throw .invalidValue }
        return value
    }
}
