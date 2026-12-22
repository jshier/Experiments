import Bytes
import BytesCompression
import Disk

/// The StuffIt X container (`.sitx`, StuffIt 7 through 2011; XADMaster's `XADStuffItXParser`): `StuffIt!`, then a
/// sequence of elements read with bits least significant first, each starting on a byte boundary:
///
///     element:   flag(1 bit) type(P2) { key(P2) value(P2) }* 0 { key(P2) value(P2) [extra(P2) after key 4] }* 0
///                then the element's own data at the next byte: a data or catalog element's blocks
///                { size(P2) bytes(size) }* 0, then { size(P2) bytes }* 0 where a first size of 4 is the stream's CRC-32
///     types:     0 end, 1 data (a stream holding forks), 2 file, 3 fork (then its kind, P2), 4 folder,
///                5 catalog (a stream: every file's and folder's name and metadata), 6 clue (skipped), 7 root (P2),
///                8 boundary, 9 (nothing), 10 unsupported, above 10 data skipped
///     attributes: 1 the object's id, 2 its parent (a fork: its entry), 3 a fork's stream, 4 its index in the stream,
///                5 a size (a fork's length; a data stream's decoded size; a clue's length)
///     algorithms: 1 compression, 2 checksum (0: CRC-32), 3 preprocessing, 4 encryption (its extra: the key's size)
///
/// A P2 integer is a count n of 1 bits before a 0, then bits until n + 1 of them were 1: those bits, least significant
/// first, are the value plus 1. Forks are slices of data streams: a stream decodes to its forks' bytes one after another
/// in index order, so files share streams (solid) and several files can name the same fork (copies).
package enum StuffItX {
    /// Element types.
    static let end: UInt64 = 0, data: UInt64 = 1, file: UInt64 = 2, fork: UInt64 = 3, folder: UInt64 = 4
    static let catalog: UInt64 = 5, clue: UInt64 = 6, root: UInt64 = 7

    /// Whether `bytes` start with StuffIt X's signature, `StuffIt!` (`StuffIt?`, its text encoding, is another format).
    static func hasMagic(_ bytes: RawSpan) -> Bool {
        bytes.hasPrefix(Byte8(ascii: "StuffIt!"))
    }

    /// An element's keys: attributes 1–10 and algorithms 1–6, -1 where absent.
    struct Element {
        var type: UInt64 = 0
        var attributes = InlineArray<10, Int64>(repeating: -1)
        var algorithms = InlineArray<6, Int64>(repeating: -1)
        var keySize: Int64 = -1
        /// Where the element's data starts.
        var dataStart = 0
    }

    /// A data or catalog element's stream: its blocks in the mapping and how it's encoded.
    struct Stream: Sendable {
        /// The compressed bytes: these ranges of the mapping, one after another.
        var blocks: [Range<Int>]
        var compression: Int64
        var checksum: Int64
        var preprocessing: Int64
        var encryption: Int64
        /// The CRC-32 of the decoded stream, if it has one.
        var crc: UInt32?
        /// The decoded size: its forks' lengths summed (the data element's own size attribute for a catalog).
        var size: Int
        var packedSize: Int { blocks.reduce(0) { $0 + $1.count } }
    }

    /// Bits least significant first from a byte position, as XADMaster's `CSHandle` reads them: reading bytes moves the
    /// position, and the bits left in a partly read byte are dropped.
    package struct Bits: ~Escapable {
        let bytes: RawSpan
        /// Zeros past the end of `bytes`: what reads them throws ``checkEnd()``'s error.
        private var register: BitRegister<LeastSignificantFirst>

        /// The next whole byte to read.
        package var position: Int { (register.bitPosition + 7) >> 3 }

        @_lifetime(copy bytes)
        package init(_ bytes: RawSpan, at position: Int) {
            self.bytes = bytes
            register = BitRegister(byteOffset: position)
        }

        /// Throws if bits past the end of `bytes` were read.
        private func checkEnd() throws(StuffItError) {
            guard register.bitPosition <= bytes.byteCount * 8 else { throw .truncated("the StuffIt X headers") }
        }

        package mutating func bit() throws(StuffItError) -> UInt64 {
            if register.bitCount == 0 { register.refill(from: bytes) }
            let bit = register.read(bitCount: 1)
            try checkEnd()
            return bit
        }

        /// A P2 integer: at most 63 bits of value (XADMaster's limit).
        package mutating func p2() throws(StuffItError) -> UInt64 {
            register.refill(from: bytes)
            // The whole number within the 56 bits a refill promises, as nearly all are: the count's 1s, then the value
            // up to its last 1, found by clearing the ones before it. That 1 is the data's (zeros follow its end), so
            // the end needs no check.
            let word = register.peek(bitCount: 56)
            let ones = (~word).trailingZeroBitCount
            if ones < 56 {
                let rest = word >> UInt64(ones + 1)
                var last = rest
                for _ in 0..<ones {
                    last &= last &- 1
                }
                if last != 0 {
                    let length = last.trailingZeroBitCount + 1
                    register.consume(bitCount: ones + 1 + length)
                    return rest & (1 << UInt64(length) &- 1) &- 1
                }
            }
            return try longP2()
        }

        /// ``p2()`` a bit at a time: a number longer than a refill, past the limit, or cut short.
        @inline(never)
        private mutating func longP2() throws(StuffItError) -> UInt64 {
            var count = 1
            while try bit() == 1 {
                count += 1
                guard count < 64 else { throw .invalidHeader("StuffIt X number (past 64 bits)") }
            }
            var value: UInt64 = 0, place: UInt64 = 1
            while count > 0 {
                guard place != 0 else { throw .invalidHeader("StuffIt X number (past 64 bits)") }
                if try bit() == 1 {
                    count -= 1
                    value |= place
                }
                place &<<= 1
            }
            return value &- 1
        }

        /// A P2 integer that must fit an `Int` below `limit`.
        mutating func count(below limit: Int, _ what: String) throws(StuffItError) -> Int {
            let value = try p2()
            guard value < UInt64(limit) else { throw .invalidHeader(what) }
            return Int(value)
        }

        /// `count` whole bits read as bytes, most significant byte first (XADMaster's `ReadSitxUInt32`/`UInt64`).
        package mutating func integer(bytes count: Int) throws(StuffItError) -> UInt64 {
            var value: UInt64 = 0
            var remaining = count
            while remaining > 0 {
                let byteCount = min(remaining, 4)
                register.refill(from: bytes)
                // The first byte in the lowest bits: swapped to the top of 32 bits, then down to `byteCount` bytes.
                let word = UInt32(truncatingIfNeeded: register.read(bitCount: byteCount * 8)).byteSwapped >> UInt32(32 - byteCount * 8)
                value = value << UInt64(byteCount * 8) | UInt64(word)
                remaining -= byteCount
            }
            try checkEnd()
            return value
        }

        /// Skips `count` bytes' bits, from wherever in a byte they start.
        package mutating func skip(bytes count: Int) throws(StuffItError) {
            let bits = register.bitPosition & 7
            register = BitRegister(byteOffset: register.bitPosition >> 3 + count)
            register.refill(from: bytes)
            register.consume(bitCount: bits)
            try checkEnd()
        }

        /// Drops the bits left in the current byte.
        mutating func flush() {
            register.alignToByte()
        }

        /// `count` bytes from the next whole byte: their range, the position moved past them.
        package mutating func take(_ count: Int) throws(StuffItError) -> Range<Int> {
            let start = position
            register = BitRegister(byteOffset: start)
            guard count <= bytes.byteCount - start else { throw .truncated("the StuffIt X headers") }
            register = BitRegister(byteOffset: start + count)
            return start..<(start + count)
        }
    }

    /// Reads an element's type and keys, leaving `bits` at its data (the next whole byte).
    @_lifetime(bits: copy bits)
    static func element(_ bits: inout Bits) throws(StuffItError) -> Element {
        var element = Element()
        _ = try bits.bit()
        element.type = try bits.p2()
        while true {
            let key = try bits.p2()
            if key == 0 { break }
            let value = try bits.p2()
            if key <= 10 { element.attributes[Int(key) - 1] = Int64(bitPattern: value) }
        }
        while true {
            let key = try bits.p2()
            if key == 0 { break }
            let value = try bits.p2()
            if key <= 6 { element.algorithms[Int(key) - 1] = Int64(bitPattern: value) }
            if key == 4 { element.keySize = try Int64(bitPattern: bits.p2()) }
        }
        // Not flushed: a fork's kind and the root's value follow in the same byte. Data starts at the next one.
        element.dataStart = bits.position
        return element
    }

    /// A data or catalog element's blocks and CRC, from the byte after its keys; `bits` left after them.
    @_lifetime(bits: copy bits)
    static func stream(of element: Element, _ bits: inout Bits) throws(StuffItError) -> Stream {
        bits.flush()
        var blocks: [Range<Int>] = []
        while true {
            let size = try bits.count(below: bits.bytes.byteCount, "a StuffIt X block's size")
            if size == 0 { break }
            try blocks.append(bits.take(size))
        }
        bits.flush()
        var crc: UInt32?
        var size = try bits.count(below: bits.bytes.byteCount, "a StuffIt X block's size")
        if size == 4 {
            let range = try bits.take(4)
            // In bounds: `take` checked it.
            crc = try? bits.bytes.read(Byte4.self, .bigEndian, at: range.lowerBound)
            size = try bits.count(below: bits.bytes.byteCount, "a StuffIt X block's size")
        }
        while size > 0 {
            _ = try bits.take(size)
            size = try bits.count(below: bits.bytes.byteCount, "a StuffIt X block's size")
        }
        return Stream(
            blocks: blocks, compression: element.algorithms[0], checksum: element.algorithms[1], preprocessing: element.algorithms[2],
            encryption: element.algorithms[3], crc: crc, size: 0
        )
    }
}

extension StuffItX {
    /// A file or folder as the elements and the catalog describe it.
    struct Object {
        var id: Int64
        var parent: Int64
        var isDirectory: Bool
        /// The name: a range of the decoded catalog.
        var name: Range<Int> = 0..<0
        /// Windows FILETIMEs (0: none).
        var modified: UInt64 = 0
        var created: UInt64 = 0
        var type: UInt32 = 0
        var creator: UInt32 = 0
        var finderFlags: UInt16 = 0
        /// The catalog's Finder information says `slnkrhap`: a symbolic link, its data fork the target.
        var isLink = false
        var mode: UInt32?
    }

    /// A fork as its elements place it: in a stream, at an offset of the stream's decoded bytes.
    struct Placement {
        var object: Int32
        var isResource: Bool
        var stream: Int32
        var offset: Int
        var length: Int
    }

    /// Everything the elements say: objects in element order, the streams, where every fork is, the decoded catalog.
    struct Listing {
        var objects: [Object] = []
        var streams: [Stream] = []
        var placements: [Placement] = []
        var catalog: [UInt8] = []
    }

    /// A fork element waiting for its stream's data element: the objects naming it, its kind, its length.
    struct Slot {
        /// Its object, and any others (copies sharing the fork: rare, so a slot allocates nothing for them).
        var object: Int64
        var more: [Int64] = []
        var kind: UInt64
        var length: Int
    }

    /// Reads every element from `base + 8` (after `StuffIt!`) to the end element, decoding the catalog.
    ///
    /// - Throws: ``StuffItError/truncated(_:)`` for elements past the file's end; ``StuffItError/invalidHeader(_:)`` for
    ///   numbers past 64 bits, sizes past the file, a stream missing a fork its others place, fork lengths that
    ///   disagree, fork indexes past the forks declared, an unknown catalog key, element type 10; ``StuffItError/unsupportedFormat(_:)`` for a catalog this can't decode.
    static func listing(_ bytes: RawSpan, base: Int) throws(StuffItError) -> Listing {
        // `StuffIt` the caller found; `!` after it.
        guard bytes.bytes(from: base + 7).hasPrefix(Byte(ascii: "!")) else {
            throw .unsupportedFormat("StuffIt X (StuffIt? variant)")
        }
        var bits = Bits(bytes, at: base + 8)
        var listing = Listing()
        var objectIndex: [Int64: Int32] = [:]
        var slots: [Int64: [Slot?]] = [:]
        var forkCount = 0, slotCount = 0, cataloged = 0
        while true {
            let element = try element(&bits)
            switch element.type {
            case end:
                return listing
            case data:
                var stream = try stream(of: element, &bits)
                var offset = 0
                for slot in slots[element.attributes[0]] ?? [] {
                    guard let slot else { throw .invalidHeader("a StuffIt X stream without one of its forks") }
                    if slot.kind <= 1 {
                        for copy in 0...slot.more.count {
                            guard let object = objectIndex[copy == 0 ? slot.object : slot.more[copy - 1]] else { continue }
                            listing.placements.append(Placement(
                                object: object, isResource: slot.kind == 1, stream: Int32(listing.streams.count), offset: offset,
                                length: slot.length
                            ))
                        }
                    }
                    let (sum, overflow) = offset.addingReportingOverflow(slot.length)
                    guard !overflow else { throw .invalidHeader("StuffIt X fork lengths past 64 bits") }
                    offset = sum
                }
                stream.size = offset
                listing.streams.append(stream)
            case file, folder:
                let id = element.attributes[0]
                objectIndex[id] = Int32(listing.objects.count)
                listing.objects.append(Object(id: id, parent: element.attributes[1], isDirectory: element.type == folder))
            case fork:
                let kind = try bits.p2()
                forkCount += 1
                let stream = element.attributes[2], index = element.attributes[3], length = element.attributes[4]
                // An index past the forks declared can't be filled; padding is bounded by them too.
                guard index >= 0, index < forkCount, length >= 0 else { throw .invalidHeader("a StuffIt X fork's index or length") }
                // The stream's list changed in place (a copy taken out and stored back would copy its storage every time).
                let position = Int(index)
                let count = slots[stream]?.count ?? 0
                let slot = Slot(object: element.attributes[1], kind: kind, length: Int(length))
                if position >= count {
                    slotCount += position + 1 - count
                    guard slotCount <= 2 * forkCount + 16 else { throw .invalidHeader("StuffIt X fork indexes") }
                    slots[stream, default: []].append(contentsOf: repeatElement(nil, count: position - count))
                    slots[stream, default: []].append(slot)
                } else if let existing = slots[stream]?[position] {
                    guard existing.length == Int(length) else { throw .invalidHeader("a StuffIt X fork's length") }
                    slots[stream]?[position]?.more.append(element.attributes[1])
                } else {
                    slots[stream]?[position] = slot
                }
            case catalog:
                // A catalog describes the objects listed since the last one; one with none (StuffIt 7's archive
                // comment, named by a type 9 element) is skipped.
                var stream = try stream(of: element, &bits)
                stream.size = Int(clamping: max(0, element.attributes[4]))
                guard cataloged < listing.objects.count else { break }
                let start = listing.catalog.count
                let decoded = try decodeWhole(stream, in: bytes)
                if start == 0 { listing.catalog = decoded } else { listing.catalog.append(contentsOf: decoded) }
                try readCatalog(&listing, objects: cataloged..<listing.objects.count, from: start)
                cataloged = listing.objects.count
            case clue:
                _ = try bits.take(Int(clamping: max(0, element.attributes[4])))
            case root:
                _ = try bits.p2()
            case 8, 9:
                break
            case 10:
                throw .invalidHeader("a StuffIt X element of type 10")
            default:
                _ = try stream(of: element, &bits)
            }
            bits.flush()
        }
    }

    /// Reads a catalog from byte `start` into `objects`, in order: each one's keys until a 0.
    static func readCatalog(_ listing: inout Listing, objects: Range<Int>, from start: Int) throws(StuffItError) {
        let catalog = listing.catalog
        var bits = Bits(catalog.span.bytes, at: start)
        for index in objects {
            var object = listing.objects[index]
            while true {
                let key = try bits.p2()
                if key == 0 { break }
                switch key {
                case 1:
                    object.name = try string(&bits)
                case 2:
                    object.modified = try bits.integer(bytes: 8)
                case 3:
                    _ = try bits.integer(bytes: 4)
                case 4, 5:
                    let first = try bits.integer(bytes: 8)
                    let flags = try bits.integer(bytes: 2)
                    try bits.skip(bytes: 22)
                    // "slnkrhap": a symbolic link.
                    if first == 0x736C_6E6B_7268_6170 {
                        object.isLink = true
                    } else {
                        object.type = UInt32(truncatingIfNeeded: first >> 32)
                        object.creator = UInt32(truncatingIfNeeded: first)
                        object.finderFlags = UInt16(truncatingIfNeeded: flags)
                    }
                case 6:
                    let hasOwner = try bits.integer(bytes: 1)
                    object.mode = try UInt32(truncatingIfNeeded: bits.integer(bytes: 4))
                    if hasOwner != 0 { _ = try bits.integer(bytes: 8) }
                case 7:
                    _ = try bits.p2()
                case 8:
                    object.created = try bits.integer(bytes: 8)
                case 9, 11, 12:
                    _ = try string(&bits)
                case 10:
                    // Each string from a whole byte (StuffIt 7 writes a name here; XADMaster reads the length on from
                    // the count's partial byte, so `unar` fails on these archives).
                    let count = try bits.count(below: catalog.count + 1, "a StuffIt X catalog's string count")
                    for _ in 0..<count {
                        bits.flush()
                        _ = try string(&bits)
                    }
                default:
                    throw .invalidHeader("StuffIt X catalog key \(key)")
                }
            }
            bits.flush()
            listing.objects[index] = object
        }
    }

    /// A catalog string: its length (P2), then its bytes from the next whole byte.
    @_lifetime(bits: copy bits)
    static func string(_ bits: inout Bits) throws(StuffItError) -> Range<Int> {
        let count = try bits.count(below: bits.bytes.byteCount + 1, "a StuffIt X string's length")
        let range = try bits.take(count)
        bits.flush()
        return range
    }
}

extension StuffItX {
    /// One record per file and folder, in element order: parents found by id among the earlier ones (later or unknown
    /// ones put an entry at the top, so paths never loop), forks from their placements, names ranges of the catalog.
    static func records(from listing: Listing) -> [Record] {
        var records: [Record] = []
        records.reserveCapacity(listing.objects.count)
        var index: [Int64: Int32] = [:]
        index.reserveCapacity(listing.objects.count)
        for object in listing.objects {
            records.append(Record(
                parent: index[object.parent] ?? -1, isDirectory: object.isDirectory, isEncrypted: false, nameStart: object.name.lowerBound,
                nameCount: object.name.count, isLink: object.isLink, type: object.type, creator: object.creator,
                finderFlags: object.finderFlags, created: object.created, modified: object.modified
            ))
            index[object.id] = Int32(records.count - 1)
        }
        for placement in listing.placements where !records[Int(placement.object)].isDirectory {
            let stream = listing.streams[Int(placement.stream)]
            // The fork's share of the stream's compressed bytes, as unar estimates it.
            let (product, overflow) = stream.packedSize.multipliedReportingOverflow(by: placement.length)
            let packed = overflow || stream.size == 0 ? 0 : product / stream.size
            let fork = StuffItFork(
                size: placement.length, packedSize: packed, method: StuffItMethod(stuffItX: stream.compression), crc: 0,
                isEncrypted: stream.encryption >= 0, offset: placement.offset, stream: placement.stream
            )
            let position = Int(placement.object)
            if placement.isResource {
                // Bytes only, as the other containers read resource forks.
                if fork.size > 0 { records[position].resourceFork = fork }
            } else {
                records[position].dataFork = fork
            }
            records[position].isEncrypted = records[position].isEncrypted || fork.isEncrypted
        }
        // A file without a data fork in any stream is empty: stored, in no stream (method `.stored`, which every reader
        // takes as nothing to decode; `.storedX` is for streams).
        for position in records.indices where !records[position].isDirectory && records[position].dataFork == nil {
            records[position].dataFork = StuffItFork(size: 0, packedSize: 0, method: .stored, crc: 0, isEncrypted: false, offset: 0)
        }
        return records
    }

    /// A stream's bytes decoded whole (the catalog).
    ///
    /// - Throws: ``StuffItError/unsupportedFormat(_:)`` for an encrypted or preprocessed catalog, or one compressed with
    ///   a method without a decoder here.
    static func decodeWhole(_ stream: Stream, in bytes: RawSpan) throws(StuffItError) -> [UInt8] {
        guard stream.encryption < 0 else { throw .unsupportedFormat("StuffIt X (its catalog encrypted)") }
        guard stream.preprocessing < 0 else { throw .unsupportedFormat("StuffIt X") }
        var packed: [UInt8] = []
        packed.reserveCapacity(stream.packedSize)
        for block in stream.blocks {
            // Unsafe: the block's bytes, copied. Safe: read during the call.
            bytes.extracting(block).withUnsafeBytes { unsafe packed.append(contentsOf: $0) }
        }
        let method = StuffItMethod(stuffItX: stream.compression)
        guard method != .storedX else { return packed }
        guard let coding = Self.coding(of: method) else { throw .unsupportedFormat("StuffIt X") }
        // A catalog is names and metadata: past 256 MiB, it's a hostile size, not an archive.
        guard stream.size <= maximumCatalogSize else { throw .decoding(.limitExceeded, "the StuffIt X catalog") }
        return try rethrowing(as: { $0 == .insufficientData ? StuffItError.truncated("the StuffIt X catalog") : .decoding($0, "the StuffIt X catalog") }) {
            () throws(BytesError) in
            var decompressor = Decompressor()
            try decompressor.reset(for: .stuffIt(coding, decodedSize: stream.size))
            return try decompressor.decompressAll(packed.span.bytes, maximumSize: maximumCatalogSize, decodedSize: stream.size)
        }
    }

    /// The largest catalog decoded.
    static let maximumCatalogSize = 256 << 20

    /// The decoder a stream compressed with `method` needs, if there is one (Deflate's window byte is the container's to
    /// read: ``ForkReader``).
    static func coding(of method: StuffItMethod) -> StuffItCoding? {
        switch method {
        case .brimstone: .brimstone
        case .cyanide: .cyanide
        case .iron: .iron
        case .darkhorse: .darkhorse
        case .deflateX: .deflate
        default: nil
        }
    }
}
