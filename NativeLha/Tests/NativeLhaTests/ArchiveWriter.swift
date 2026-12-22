import Bytes
import BytesTestSupport
import Disk
import Foundation
import LHATestArchives
import NativeLha

/// Writes LHA archives for tests: any header level, system, and extended headers, names as bytes.
struct TestEntry {
    var level: UInt8 = 2
    var system: UInt8 = .init(ascii: "U")
    var method = "-lh0-"
    var name: [UInt8] = []
    /// Stored in the header itself at levels 0 and 1; `nil` puts ``name`` there.
    var headerName: [UInt8]?
    var contents: [UInt8] = []
    var packed: [UInt8]?
    var size: Int?
    var crc: UInt16?
    /// MS-DOS time and date (levels 0 and 1) or Unix time (2 and 3).
    var time: UInt32 = 0
    /// Extended headers: type and data. Levels 2 and 3 get the name in one of their own.
    var extended: [(type: UInt8, data: [UInt8])] = []
    /// Level 0's bytes after the CRC.
    var area: [UInt8] = []
    /// Adds the header's own CRC-16 (type 0), off by this.
    var headerCRC: UInt16?
    var breaksSum = false

    /// A stored file.
    init(_ name: String, _ contents: [UInt8] = [], level: UInt8 = 2) {
        self.name = Array(name.utf8)
        self.contents = contents
        self.level = level
    }

    init(name: [UInt8], _ contents: [UInt8] = [], level: UInt8 = 2) {
        self.name = name
        self.contents = contents
        self.level = level
    }

    static func folder(_ name: String, mode: UInt16? = nil, level: UInt8 = 2) -> TestEntry {
        var entry = TestEntry("", level: level)
        entry.method = "-lhd-"
        entry.name = []
        entry.extended = [(2, Array(name.utf8).map { $0 == 0x2F ? 0xFF : $0 } + [0xFF])]
        if let mode { entry.extended.append((0x50, le(UInt64(mode | 0o040000), 2))) }
        return entry
    }

    static func link(_ name: String, to target: String) -> TestEntry {
        var entry = TestEntry("\(name)|\(target)")
        entry.method = "-lhd-"
        entry.extended = [(0x50, le(0o120777, 2))]
        return entry
    }

    /// Compressed with `-lh5-`.
    static func compressed(_ name: String, _ contents: [UInt8], level: UInt8 = 2) -> TestEntry {
        var entry = TestEntry(name, contents, level: level)
        entry.method = "-lh5-"
        var encoder = LHATestEncoder(offsetCountBits: 4)
        encoder.blocks(LHATestEncoder.symbols(for: contents, window: 8192), blockSize: 16000)
        entry.packed = encoder.finished()
        return entry
    }

    static func le(_ value: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * $0)) } }

    var bytes: [UInt8] {
        let data = packed ?? contents
        let crc = crc ?? CRC16ARC.checksum(contents.span)
        let size = size ?? contents.count
        var extended = extended
        if level >= 2, !name.isEmpty { extended.insert((1, name), at: 0) }
        if headerCRC != nil { extended.insert((0, [0, 0]), at: 0) }
        let lengthSize = level == 3 ? 4 : 2
        // Each: type, data, then the next one's length.
        var chain: [UInt8] = []
        var crcAt: Int?
        for (index, header) in extended.enumerated() {
            if header.type == 0 { crcAt = chain.count + lengthSize + 1 }
            chain += Self.le(UInt64(header.data.count + 1 + lengthSize), lengthSize) + [header.type] + header.data
            _ = index
        }
        chain += Self.le(0, lengthSize)

        var header: [UInt8] = []
        switch level {
        case 0, 1:
            let stored = headerName ?? name
            var body = Array(method.utf8) + Self.le(UInt64(data.count + (level == 1 ? chain.count - 2 : 0)), 4) + Self.le(UInt64(size), 4)
            body += Self.le(UInt64(time), 4) + [0x20, level, UInt8(stored.count)] + stored + Self.le(UInt64(crc), 2)
            body += level == 0 ? area : [system] + chain.prefix(2)
            let sum = body.reduce(0) { $0 &+ $1 } &+ (breaksSum ? 1 : 0)
            header = [UInt8(body.count), sum] + body
            if level == 1 {
                crcAt = crcAt.map { $0 + header.count - 2 }
                header += chain.dropFirst(2)
            }
        default:
            let start = Array(method.utf8) + Self.le(UInt64(truncatingIfNeeded: data.count) & 0xFFFF_FFFF, 4)
                + Self.le(UInt64(truncatingIfNeeded: size) & 0xFFFF_FFFF, 4) + Self.le(UInt64(time), 4) + [0x20, level] + Self.le(UInt64(crc), 2) + [system]
            let prefix = level == 2 ? 24 : 28
            var total = prefix + chain.count
            // A length whose first byte is 0 would read as the archive's end: writers add a byte.
            var padding: [UInt8] = []
            if level == 2, total & 0xFF == 0 {
                padding = [0]
                total += 1
            }
            header = level == 2 ? Self.le(UInt64(total - (system == UInt8(ascii: "K") ? 2 : 0)), 2) + start : [4, 0] + start + Self.le(UInt64(total), 4)
            crcAt = crcAt.map { $0 + prefix }
            header += chain + padding
        }
        if let headerCRC, let crcAt {
            let value = CRC16ARC.checksum(header.span) &+ headerCRC
            header.replaceSubrange(crcAt..<(crcAt + 2), with: Self.le(UInt64(value), 2))
        }
        return header + data
    }
}

/// `entries` and the 0 that ends an archive.
func archiveBytes(_ entries: [TestEntry], end: [UInt8] = [0]) -> [UInt8] { entries.flatMap(\.bytes) + end }

/// An archive of `bytes` in a directory of its own, for `body`.
func withArchive<R>(_ bytes: [UInt8], encoding: LhaNameEncoding = .automatic, _ body: (LhaArchive) async throws -> R) async throws -> R {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let url = directory.url.appending(path: "archive.lzh")
    try Data(bytes).write(to: url)
    return try await body(LhaArchive(path: FilePath(url.path(percentEncoded: false)), nameEncoding: encoding))
}

extension LhaArchive {
    /// Every entry's contents, checked.
    func allContents() throws -> [String: [UInt8]] {
        var contents: [String: [UInt8]] = [:]
        for entry in entries where entry.kind == .file { contents[entry.path] = try self.contents(of: entry) }
        return contents
    }
}

func hasMagic(_ bytes: [UInt8]) -> Bool { LhaArchive.hasMagic(bytes.span.bytes) }
func isSelfExtractor(_ bytes: [UInt8]) -> Bool { LhaArchive.isSelfExtractor(bytes.span.bytes) }
