/// An element of a StuffIt X archive, as the codecs' tests and benchmarks take it: found by walking the archive's
/// elements after its 8-byte magic, nothing more (the archive layer proper is NativeStuffIt's).
///
/// The framing: bits least significant first; P2 integers (a unary count of 1 bits, ended by a 0, then bits of a value
/// read until that many are 1, minus one); an element is a flag bit, its type, attribute pairs ended by 0, algorithm
/// pairs ended by 0 (algorithm 4 takes one more value). A data (1) or catalog (5) element's data follows from the next
/// byte: blocks, each a P2 length (from a byte boundary) and its bytes, ended by length 0; then, from a byte boundary,
/// trailer blocks the same way, the first of 4 bytes being the decoded data's CRC-32 (big-endian).
public struct StuffItXTestElement: Sendable {
    /// 1 data, 2 file, 3 fork, 4 directory, 5 catalog, 6 clue, 7 root, 8 boundary, 0 end.
    public var type: Int
    public var attributes: [Int: Int]
    public var algorithms: [Int: Int]
    /// A data or catalog element's data: its blocks' bytes, concatenated.
    public var data: [UInt8]
    /// A data element's CRC-32, when its trailer has one.
    public var crc: UInt32?

    /// The compression algorithm (algorithm key 1; 0 is Brimstone), if any.
    public var compression: Int? { algorithms[1] }
    /// The decoded size (attribute 5).
    public var size: Int? { attributes[5] }

    /// Whether the element's data is encrypted (it has algorithm 4).
    public var isEncrypted: Bool { algorithms[4] != nil }

    /// A decoded catalog's first entry's name: the catalog starts with P2 key 1 (a name), a P2 length, and the name's
    /// bytes from the next byte boundary. `nil` if it doesn't.
    public static func firstCatalogName(_ catalog: [UInt8]) -> [UInt8]? {
        var reader = Reader(bytes: catalog, position: 0)
        guard reader.p2() == 1 else { return nil }
        let length = reader.p2()
        guard !reader.failed, length > 0, length <= catalog.count - reader.position else { return nil }
        return Array(catalog[reader.position..<(reader.position + length)])
    }

    /// The elements of the StuffIt X archive in `bytes`, or `nil` if it isn't one or the walk runs past its end.
    public static func elements(_ bytes: [UInt8]) -> [StuffItXTestElement]? {
        guard bytes.count > 8, bytes[0..<8].elementsEqual("StuffIt!".utf8) else { return nil }
        var reader = Reader(bytes: bytes, position: 8)
        var elements: [StuffItXTestElement] = []
        for _ in 0..<100_000 {
            guard reader.position < bytes.count else { break }
            guard let element = reader.element() else { return nil }
            elements.append(element)
            if element.type == 0 { break }
        }
        return elements
    }

    struct Reader {
        let bytes: [UInt8]
        /// The next byte to load.
        var position: Int
        var byte = 0
        var bitsLeft = 0
        var failed = false

        mutating func bit() -> Int {
            if bitsLeft == 0 {
                guard position < bytes.count else {
                    failed = true
                    return 0
                }
                byte = Int(bytes[position])
                position += 1
                bitsLeft = 8
            }
            let bit = (byte >> (8 - bitsLeft)) & 1
            bitsLeft -= 1
            return bit
        }

        /// Drops the rest of the byte being read.
        mutating func flush() { bitsLeft = 0 }

        mutating func p2() -> Int {
            var n = 1
            while bit() == 1, n < 64, !failed {
                n += 1
            }
            guard n < 64 else {
                failed = true
                return 0
            }
            var value = 0, place = 1
            while n > 0, !failed {
                if bit() == 1 {
                    n -= 1
                    value |= place
                }
                place = place &<< 1
            }
            return value - 1
        }

        /// Blocks of P2 lengths from byte boundaries, ended by 0.
        mutating func blocks() -> [Range<Int>] {
            var ranges: [Range<Int>] = []
            while !failed {
                flush()
                let length = p2()
                guard length > 0 else { return ranges }
                guard length <= bytes.count - position else {
                    failed = true
                    return ranges
                }
                ranges.append(position..<(position + length))
                position += length
            }
            return ranges
        }

        mutating func element() -> StuffItXTestElement? {
            _ = bit()
            let type = p2()
            var attributes: [Int: Int] = [:]
            while !failed {
                let key = p2()
                if key == 0 { break }
                attributes[key] = p2()
            }
            var algorithms: [Int: Int] = [:]
            while !failed {
                let key = p2()
                if key == 0 { break }
                algorithms[key] = p2()
                if key == 4 { _ = p2() }
            }
            var data: [UInt8] = []
            var crc: UInt32?
            switch type {
            case 1, 5, 11...:
                for range in blocks() {
                    data += bytes[range]
                }
                if let first = blocks().first, first.count == 4 {
                    crc = bytes[first].reduce(0) { $0 << 8 | UInt32($1) }
                }
            case 3, 7:
                _ = p2()
            case 6:
                flush()
                position += attributes[5] ?? 0
            default:
                break
            }
            flush()
            guard !failed, position <= bytes.count else { return nil }
            return StuffItXTestElement(type: type, attributes: attributes, algorithms: algorithms, data: data, crc: crc)
        }
    }
}
