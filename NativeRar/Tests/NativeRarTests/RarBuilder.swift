import Bytes

/// Hand-made RAR5 archives with valid header CRCs, and a tiny RAR5 encoder for runs of zeros (the review's probe,
/// ported): what's built is what the tests say, with no data checked in.
enum RarBuilder {
    static let signature: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]

    /// A vint: LEB128 in the fewest bytes.
    static func vint(_ value: UInt64) -> [UInt8] {
        var out: [UInt8] = []
        out.append(value, as: .leb128())
        return out
    }

    static func le32(_ value: UInt32) -> [UInt8] {
        var out: [UInt8] = []
        out.append(value, as: Byte4.self, .littleEndian)
        return out
    }

    static func le64(_ value: UInt64) -> [UInt8] {
        var out: [UInt8] = []
        out.append(value, as: Byte8.self, .littleEndian)
        return out
    }

    /// A header: its CRC, size, type, flags, extra and data sizes, fields, extra area, then its data area (`nil`: none).
    static func header(type: UInt64, flags: UInt64 = 0, fields: [UInt8], extra: [UInt8] = [], data: [UInt8]? = nil) -> [UInt8] {
        var body = vint(type)
        var headerFlags = flags
        if !extra.isEmpty { headerFlags |= 1 }
        if data != nil { headerFlags |= 2 }
        body += vint(headerFlags)
        if !extra.isEmpty { body += vint(UInt64(extra.count)) }
        if let data { body += vint(UInt64(data.count)) }
        body += fields + extra
        let checked = vint(UInt64(body.count)) + body
        return le32(CRC32.checksum(checked.span.bytes)) + checked + (data ?? [])
    }

    static func mainHeader(volume: UInt64? = nil, isVolume: Bool = false, solid: Bool = false) -> [UInt8] {
        var flags: UInt64 = 0
        if isVolume { flags |= 1 }
        if volume != nil { flags |= 2 }
        if solid { flags |= 4 }
        var fields = vint(flags)
        if let volume { fields += vint(volume) }
        return header(type: 1, fields: fields)
    }

    static func endHeader(nextVolume: Bool = false) -> [UInt8] { header(type: 5, fields: vint(nextVolume ? 1 : 0)) }

    static func extraRecord(_ type: UInt64, _ body: [UInt8]) -> [UInt8] {
        let inner = vint(type) + body
        return vint(UInt64(inner.count)) + inner
    }

    /// A redirection record: 1 Unix link, 2 Windows link, 3 junction, 4 hard link, 5 file copy.
    static func redirection(kind: UInt64, target: String, directory: Bool = false) -> [UInt8] {
        let bytes = Array(target.utf8)
        return extraRecord(5, vint(kind) + vint(directory ? 1 : 0) + vint(UInt64(bytes.count)) + bytes)
    }

    /// A times record with Windows FILETIMEs: `modification` only.
    static func windowsTime(_ modification: UInt64) -> [UInt8] {
        extraRecord(3, vint(0x02) + le64(modification))
    }

    /// A file header. `data`: its packed data, `nil` for no data area at all. `dictionaryBits`: the dictionary is
    /// 128 KiB shifted left by it.
    static func fileHeader(
        _ name: String, size: UInt64?, method: UInt64 = 0, solid: Bool = false, dictionaryBits: UInt64 = 0, crc: UInt32? = nil,
        host: UInt64 = 1, attributes: UInt64 = 0o100644, directory: Bool = false, extra: [UInt8] = [], data: [UInt8]?,
        blockFlags: UInt64 = 0, mtime: UInt32? = nil, algorithm: UInt64 = 0
    ) -> [UInt8] {
        var fileFlags: UInt64 = 0
        if directory { fileFlags |= 1 }
        if mtime != nil { fileFlags |= 2 }
        if crc != nil { fileFlags |= 4 }
        if size == nil { fileFlags |= 8 }
        let nameBytes = Array(name.utf8)
        var fields = vint(fileFlags) + vint(size ?? 0) + vint(attributes)
        if let mtime { fields += le32(mtime) }
        if let crc { fields += le32(crc) }
        let compression = algorithm | (method << 7) | (solid ? 0x40 : 0) | (dictionaryBits << 10)
        fields += vint(compression) + vint(host) + vint(UInt64(nameBytes.count)) + nameBytes
        return header(type: 2, flags: blockFlags, fields: fields, extra: extra, data: data)
    }

    /// An archive of `files` (headers as built above).
    static func archive(_ files: [[UInt8]], solid: Bool = false) -> [UInt8] {
        signature + mainHeader(solid: solid) + files.flatMap(\.self) + endHeader()
    }

    // MARK: Packed data

    struct BitWriter {
        var bytes: [UInt8] = []
        var bitCount = 0

        mutating func write(_ value: UInt64, _ count: Int) {
            for index in stride(from: count - 1, through: 0, by: -1) {
                let bit = UInt8((value >> UInt64(index)) & 1)
                if bitCount % 8 == 0 { bytes.append(0) }
                bytes[bytes.count - 1] |= bit << UInt8(7 - bitCount % 8)
                bitCount += 1
            }
        }
    }

    /// A RAR5 block (byte aligned) around `payload`.
    static func block(_ payload: BitWriter, tables: Bool, last: Bool) -> [UInt8] {
        let size = payload.bytes.count
        let byteCount = size < 0x100 ? 1 : size < 0x10000 ? 2 : 3
        let bitsInLast = payload.bitCount % 8 == 0 ? 8 : payload.bitCount % 8
        var flags = UInt8(bitsInLast - 1) | UInt8((byteCount - 1) << 3)
        if last { flags |= 0x40 }
        if tables { flags |= 0x80 }
        let check = UInt8(truncatingIfNeeded: 0x5A ^ Int(flags) ^ size ^ (size >> 8) ^ (size >> 16))
        var out: [UInt8] = [flags, check]
        for index in 0..<byteCount {
            out.append(UInt8(truncatingIfNeeded: size >> (8 * index)))
        }
        return out + payload.bytes
    }

    /// The tables: main 257 → "0", 0 → "10", 305 → "11"; distance 0 → "0", 1 → "1"; length and align tables two
    /// symbols each.
    static func writeTables(_ writer: inout BitWriter) {
        // Level table: symbols 1, 2, 18, 19 of length 2.
        for symbol in 0..<20 {
            writer.write([1, 2, 18, 19].contains(symbol) ? 2 : 0, 4)
        }
        func zeros(_ count: Int) {
            var left = count
            while left > 0 {
                if left >= 11 {
                    let take = min(left, 138)
                    writer.write(0b11, 2)
                    writer.write(UInt64(take - 11), 7)
                    left -= take
                } else {
                    writer.write(0b10, 2)
                    writer.write(UInt64(left - 3), 3)
                    left = 0
                }
            }
        }
        // Main: 306 symbols.
        writer.write(0b01, 2)
        zeros(256)
        writer.write(0b00, 2)
        zeros(47)
        writer.write(0b01, 2)
        // Distance: 64; length: 44; align: 16.
        for count in [62, 42, 14] {
            writer.write(0b00, 2)
            writer.write(0b00, 2)
            zeros(count)
        }
    }

    /// Packed data of `1 + 4097 * (repeats + 1)` zero bytes (a fresh stream).
    static func zeros(repeats: Int) -> (packed: [UInt8], size: Int) {
        var writer = BitWriter()
        writeTables(&writer)
        // A literal 0, a match of 4097 at distance 1, then the last match repeated.
        writer.write(0b10, 2)
        writer.write(0b11, 2)
        writer.write(0x1FF, 9)
        writer.write(0b0, 1)
        for _ in 0..<repeats {
            writer.write(0, 1)
        }
        return (block(writer, tables: true, last: true), 1 + 4097 * (repeats + 1))
    }

    /// Packed data of one zero byte, continuing a solid stream (no tables).
    static func oneZeroContinuing() -> [UInt8] {
        var writer = BitWriter()
        writer.write(0b10, 2)
        return block(writer, tables: false, last: true)
    }

    /// Packed data continuing a solid stream after ``zeros(repeats:)``: `count` repeats of its last match, 4097 zeros
    /// each (no tables). A file declaring less than that decodes past its size: the decoder's overrun.
    static func repeatsContinuing(_ count: Int) -> [UInt8] {
        var writer = BitWriter()
        for _ in 0..<count {
            writer.write(0, 1)
        }
        return block(writer, tables: false, last: true)
    }

    /// A stream's first file that gives nothing: tables, then the end.
    static func tablesOnly() -> [UInt8] {
        var writer = BitWriter()
        writeTables(&writer)
        return block(writer, tables: true, last: true)
    }

    /// A solid file's data that gives nothing: an empty last block.
    static func emptyContinuing() -> [UInt8] {
        block(BitWriter(), tables: false, last: true)
    }

    static func zeroCRC(_ count: Int) -> UInt32 {
        let chunk = [UInt8](repeating: 0, count: 1 << 20)
        var crc = CRC32()
        var left = count
        while left > 0 {
            let take = min(left, chunk.count)
            crc.update(chunk.span.bytes.extracting(0..<take))
            left -= take
        }
        return crc.value
    }

    // MARK: Reading headers back

    /// The headers of a RAR5 archive (after its signature, which may follow a stub): each header's start (its CRC) and
    /// the end of what the CRC covers, up to the end header or the first that doesn't parse.
    static func headers(of bytes: [UInt8]) -> [(start: Int, end: Int)] {
        guard let found = (0...max(0, bytes.count - signature.count)).first(where: { bytes[$0..<($0 + signature.count)].elementsEqual(signature) })
        else { return [] }
        var position = found + signature.count
        var result: [(Int, Int)] = []
        while position + 5 <= bytes.count {
            var at = position + 4
            guard let size = readVint(bytes, &at), size < 1 << 21 else { break }
            let end = at + Int(size)
            guard end <= bytes.count else { break }
            result.append((position, end))
            guard let type = readVint(bytes, &at), let flags = readVint(bytes, &at) else { break }
            if flags & 1 != 0 { guard readVint(bytes, &at) != nil else { break } }
            var dataSize: UInt64 = 0
            if flags & 2 != 0 { guard let value = readVint(bytes, &at) else { break }
                dataSize = value
            }
            if type == 5 || dataSize > UInt64(bytes.count) { break }
            position = end + Int(dataSize)
        }
        return result
    }

    /// The CRC of the header at `start` made right again for its bytes (and its size, as it now reads).
    static func fixCRC(_ bytes: inout [UInt8], header start: Int) {
        var at = start + 4
        guard let size = readVint(bytes, &at), Int(size) <= bytes.count - at else { return }
        let crc = CRC32.checksum(bytes.span.bytes.extracting((start + 4)..<(at + Int(size))))
        bytes.replaceSubrange(start..<(start + 4), with: le32(crc))
    }

    private static func readVint(_ bytes: [UInt8], _ at: inout Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while at < bytes.count, shift < 64 {
            let byte = bytes[at]
            at += 1
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }
}
