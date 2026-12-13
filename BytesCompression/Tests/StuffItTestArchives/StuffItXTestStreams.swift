import Bytes

/// A data stream of a StuffIt X archive (`.sitx`), as the codecs' tests and benchmarks take it: found by walking the
/// archive's elements as XADMaster's `XADStuffItXParser` reads them, nothing more (no catalog, no files).
public struct StuffItXTestStream: Sendable {
    /// The data element's algorithms: compression (0 Brimstone, 1 Cyanide, 2 Darkhorse, 3 Deflate, 5 RC4-obscured,
    /// 6 Iron), preprocessing, and encryption; `nil` where the element names none.
    public var compression: Int?
    public var preprocessing: Int?
    public var encryption: Int?
    /// The decoded size (attribute 5), if stated.
    public var size: Int?
    /// The CRC-32 of the decoded stream, if stated.
    public var crc: UInt32?
    /// The stream's bytes: its blocks' contents, concatenated (each block framed by a P2 size in the archive).
    public var packed: [UInt8]
    /// The offset of the element's data (its first block's size) in the archive.
    public var offset: Int

    /// The data streams of the StuffIt X archive in `bytes` ("StuffIt!" at 0, or "StuffIt?" for a base-N encoded one,
    /// which isn't read), or `nil` if it isn't one or an element runs past the end.
    public static func streams(_ bytes: [UInt8]) -> [StuffItXTestStream]? {
        guard bytes.count >= 8, bytes[0..<7].elementsEqual("StuffIt".utf8), bytes[7] == UInt8(ascii: "!") else { return nil }
        var reader = BitReader(bytes: bytes, position: 8)
        var streams: [StuffItXTestStream] = []
        do {
            for _ in 0..<1_000_000 {
                _ = try reader.bit()
                let type = try reader.p2()
                var attributes: [UInt64: UInt64] = [:]
                while true {
                    let key = try reader.p2()
                    if key == 0 { break }
                    attributes[key] = try reader.p2()
                }
                var algorithms: [UInt64: UInt64] = [:]
                while true {
                    let key = try reader.p2()
                    if key == 0 { break }
                    algorithms[key] = try reader.p2()
                    if key == 4 { _ = try reader.p2() }
                }
                switch type {
                case 0:
                    return streams
                case 1, 5, 11...:
                    // Data: blocks of a P2 size and its bytes until a size of 0, then fields of a P2 length and its bytes
                    // until a length of 0 (a length of 4 first: the CRC-32).
                    let offset = reader.flush()
                    var packed: [UInt8] = []
                    while true {
                        let length = try reader.length()
                        if length == 0 { break }
                        try packed += reader.bytes(length)
                    }
                    reader.flush()
                    var crc: UInt32?
                    var length = try reader.length()
                    if length == 4 {
                        crc = try reader.bytes(4).reduce(0) { $0 << 8 | UInt32($1) }
                        length = try reader.length()
                    }
                    while length > 0 {
                        _ = try reader.bytes(length)
                        length = try reader.length()
                    }
                    if type == 1 {
                        streams.append(StuffItXTestStream(
                            compression: algorithms[1].map(Int.init), preprocessing: algorithms[3].map(Int.init),
                            encryption: algorithms[4].map(Int.init), size: attributes[5].flatMap { Int(exactly: $0) },
                            crc: crc, packed: packed, offset: offset
                        ))
                    }
                case 3, 7:
                    _ = try reader.p2()
                case 6:
                    reader.flush()
                    _ = try reader.bytes(Int(clamping: attributes[5] ?? 0))
                default:
                    break
                }
                reader.flush()
            }
        } catch {
            return nil
        }
        return nil
    }

    struct Truncated: Error {}

    /// Bits least significant first; a byte read (or a flush) ends the current byte's bits.
    struct BitReader {
        let bytes: [UInt8]
        /// The next whole byte.
        var position: Int
        var current: UInt8 = 0
        var left = 0

        mutating func bit() throws(Truncated) -> UInt64 {
            if left == 0 {
                guard position < bytes.count else { throw Truncated() }
                current = bytes[position]
                position += 1
                left = 8
            }
            let bit = UInt64(current & 1)
            current >>= 1
            left -= 1
            return bit
        }

        /// StuffIt X's P2 integers: a count of 1 bits (`n`), then bits until `n` of them are 1, the value less 1.
        mutating func p2() throws(Truncated) -> UInt64 {
            var ones = 1
            while try bit() == 1 {
                ones += 1
                guard ones < 64 else { throw Truncated() }
            }
            var value: UInt64 = 0
            var place = 0
            while ones > 0 {
                guard place < 64 else { throw Truncated() }
                if try bit() == 1 {
                    ones -= 1
                    value |= 1 << place
                }
                place += 1
            }
            return value &- 1
        }

        mutating func length() throws(Truncated) -> Int {
            let value = try p2()
            guard value <= UInt64(bytes.count) else { throw Truncated() }
            return Int(value)
        }

        /// Ends the current byte's bits: the next bit starts a new byte. Returns the next byte's offset.
        @discardableResult
        mutating func flush() -> Int {
            left = 0
            return position
        }

        mutating func bytes(_ count: Int) throws(Truncated) -> ArraySlice<UInt8> {
            left = 0
            guard count >= 0, position + count <= bytes.count else { throw Truncated() }
            defer { position += count }
            return bytes[position..<(position + count)]
        }
    }
}
