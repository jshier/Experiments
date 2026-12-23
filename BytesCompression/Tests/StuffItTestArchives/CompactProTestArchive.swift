import Bytes

/// A Compact Pro archive, written field by field, and one's forks found by a walk of its directory, as the decoder's tests take
/// them (the archive layer proper is NativeStuffIt's).
public struct CompactProTestArchive: Sendable {
    public indirect enum Item: Sendable {
        case file(File)
        case folder(String, [Item])
    }

    public struct File: Sendable {
        public var name: [UInt8]
        public var type: [UInt8] = Array("TEXT".utf8)
        public var creator: [UInt8] = Array("ttxt".utf8)
        public var created: UInt32 = 2_800_000_000
        public var modified: UInt32 = 2_900_000_000
        public var finderFlags: UInt16 = 0
        public var volume: UInt8 = 1
        public var flags: UInt16
        /// The forks as stored, their sizes, and their CRC, for a test to damage.
        public var resourceFork: [UInt8]
        public var dataFork: [UInt8]
        public var resourceSize: Int
        public var dataSize: Int
        public var crc: UInt32

        /// A file whose forks are compressed as `lzh` says (each alone if not).
        public init(_ name: String, resourceFork: [UInt8] = [], dataFork: [UInt8] = [], lzh: Bool = true, shape: CompactProTestEncoder.Shape = .flat) {
            self.name = Array(name.utf8)
            func packed(_ fork: [UInt8]) -> [UInt8] { lzh ? CompactProTestEncoder.lzh(fork, shape: shape) : CompactProTestEncoder.runs(fork) }
            self.resourceFork = packed(resourceFork)
            self.dataFork = packed(dataFork)
            resourceSize = resourceFork.count
            dataSize = dataFork.count
            flags = lzh ? (resourceFork.isEmpty ? 0 : 2) | (dataFork.isEmpty ? 0 : 4) : 0
            crc = ~CRC32.checksum((resourceFork + dataFork).span.bytes)
        }
    }

    public var items: [Item]
    public var comment: [UInt8] = []
    public var volume: UInt8 = 1
    /// Bytes to add to files' stored data forks' sizes, by name: what a set's next volume would have of them.
    public var dataForkSizeAdded: [String: Int] = [:]

    public init(_ items: [Item]) {
        self.items = items
    }

    /// The archive.
    public func encoded() -> [UInt8] {
        var data: [UInt8] = []
        var directory: [UInt8] = []
        func be(_ value: some FixedWidthInteger) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }
        func add(_ items: [Item]) -> Int {
            var count = 0
            for item in items {
                count += 1
                switch item {
                case let .file(file):
                    directory.append(UInt8(file.name.count))
                    directory += file.name + [file.volume] + be(UInt32(8 + data.count)) + file.type + file.creator
                    directory += be(file.created) + be(file.modified) + be(file.finderFlags) + be(file.crc) + be(file.flags)
                    directory += be(UInt32(file.resourceSize)) + be(UInt32(file.dataSize))
                    directory += be(UInt32(file.resourceFork.count)) + be(UInt32(file.dataFork.count + dataForkSizeAdded[String(decoding: file.name, as: UTF8.self), default: 0]))
                    data += file.resourceFork + file.dataFork
                case let .folder(name, items):
                    directory.append(0x80 | UInt8(name.utf8.count))
                    directory += Array(name.utf8)
                    let place = directory.count
                    directory += [0, 0]
                    let inside = add(items)
                    directory.replaceSubrange(place..<(place + 2), with: be(UInt16(inside)))
                    count += inside
                }
            }
            return count
        }
        let count = add(items)
        let covered = be(UInt16(count)) + [UInt8(comment.count)] + comment + directory
        return [1, volume, 0x12, 0x34] + be(UInt32(8 + data.count)) + data + be(~CRC32.checksum(covered.span.bytes)) + covered
    }

    /// A file's fork in an archive.
    public struct Fork: Sendable {
        public var name: String
        public var isLZH: Bool
        public var size: Int
        public var range: Range<Int>
        /// The CRC-32 before its final inversion (complemented) of the file's two forks, on each.
        public var crc: UInt32
        public var isResourceFork: Bool
    }

    /// The forks in the archive in `bytes` or in its MacBinary file, or `nil` if it isn't one.
    public static func forks(_ bytes: [UInt8]) -> [Fork]? {
        func be(_ offset: Int, _ count: Int) -> Int { bytes[offset..<(offset + count)].reduce(0) { $0 << 8 | Int($1) } }
        guard bytes.count > 136 else { return nil }
        let base = bytes[0] == 0 ? 128 : 0
        guard bytes[base] == 1, bytes[base + 1] == 1 else { return nil }
        var at = base + be(base + 4, 4)
        guard at + 7 <= bytes.count else { return nil }
        let count = be(at + 4, 2)
        at += 7 + Int(bytes[at + 6])
        var forks: [Fork] = []
        for _ in 0..<count {
            guard at + 48 <= bytes.count || bytes[at] >= 0x80 else { return nil }
            let length = Int(bytes[at] & 0x7F), start = at + 1 + length
            if bytes[at] >= 0x80 {
                at = start + 2
                continue
            }
            let name = String(decoding: bytes[(at + 1)..<start], as: UTF8.self)
            let flags = be(start + 27, 2), offset = base + be(start + 1, 4), resourcePacked = be(start + 37, 4)
            let crc = ~UInt32(be(start + 23, 4))
            for (isResourceFork, size, range) in [
                (true, be(start + 29, 4), offset..<(offset + resourcePacked)),
                (false, be(start + 33, 4), (offset + resourcePacked)..<(offset + resourcePacked + be(start + 41, 4))),
            ] where size > 0 {
                guard range.upperBound <= bytes.count else { return nil }
                forks.append(Fork(
                    name: name, isLZH: flags & (isResourceFork ? 2 : 4) != 0, size: size, range: range, crc: crc, isResourceFork: isResourceFork
                ))
            }
            at = start + 45
        }
        return forks
    }
}
