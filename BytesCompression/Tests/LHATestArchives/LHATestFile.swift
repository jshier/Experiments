import Bytes

/// A file of an LHA archive, as the codecs' tests and benchmarks take it: found by walking the archive's headers, nothing
/// more (the archive layer proper is NativeLha's).
public struct LHATestFile: Sendable {
    /// The method's name as stored, `-lh5-`.
    public var method: String
    /// LHARK's `-lh7-`: a level 1 header with a space for its system.
    public var isLHARK: Bool
    public var size: Int
    /// The compressed bytes' range in the archive.
    public var range: Range<Int>
    /// The CRC-16/ARC of the file.
    public var crc: UInt16

    /// The files from the first header at `start` on, up to a 0 or whatever isn't a header.
    public static func files(_ bytes: [UInt8], from start: Int = 0) -> [LHATestFile] {
        func le(_ offset: Int, _ count: Int) -> Int { (0..<count).reduce(0) { $0 | Int(bytes[offset + $1]) << (8 * $1) } }
        var files: [LHATestFile] = []
        var at = start
        while at + 26 < bytes.count, bytes[at + 2] == UInt8(ascii: "-"), bytes[at + 6] == UInt8(ascii: "-") {
            let level = bytes[at + 20]
            var header = 0, packed = le(at + 7, 4), size = le(at + 11, 4), crc = 0, next = 0, system: UInt8 = 0
            let field = level == 3 ? 4 : 2
            switch level {
            case 0, 1:
                let name = Int(bytes[at + 21])
                header = Int(bytes[at]) + 2
                guard at + header + 2 < bytes.count, 24 + name <= header else { return files }
                crc = le(at + 22 + name, 2)
                if level == 1 {
                    system = bytes[at + 24 + name]
                    next = at + header - 2
                }
            case 2:
                header = le(at, 2) + (bytes[at + 23] == UInt8(ascii: "K") ? 2 : 0)
                crc = le(at + 21, 2)
                next = at + 24
            case 3:
                header = le(at + 24, 4)
                crc = le(at + 21, 2)
                next = at + 28
            default: return files
            }
            // The extended headers: level 1's follow the header and count in the packed size.
            while next > 0, next + field <= bytes.count {
                let length = le(next, field)
                guard length > field, next + field + length <= bytes.count else { break }
                if bytes[next + field] == 0x42, length >= 17 {
                    packed = le(next + field + 1, 8)
                    size = le(next + field + 9, 8)
                }
                if level == 1 {
                    header += length
                    packed -= length
                }
                next += length
            }
            let range = at + header..<max(at + header, min(at + header + packed, bytes.count))
            files.append(LHATestFile(
                method: String(decoding: bytes[(at + 2)..<(at + 7)], as: UTF8.self), isLHARK: level == 1 && system == 0x20, size: size,
                range: range, crc: UInt16(crc)
            ))
            at = range.upperBound
        }
        return files
    }
}
