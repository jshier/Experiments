import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeRar
import Testing

/// Hand-made RAR 1.5–4.x and RAR 1.4 archives with valid (or deliberately wrong) header CRCs.
enum RAR4Builder {
    static let signature: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
    /// 2020-01-02 03:04:06 as a DOS date (high half) and time.
    static let dosTime: UInt32 = (40 << 9 | 1 << 5 | 2) << 16 | (3 << 11 | 4 << 5 | 3)

    static func le16(_ value: UInt16) -> [UInt8] { little(value, 2) }
    static func le32(_ value: UInt32) -> [UInt8] { little(value, 4) }

    /// A block: its CRC16 (CRC-32's low 16 bits from the type on; flipped when `damaged`), type, flags, size, fields.
    static func block(type: UInt8, flags: UInt16, fields: [UInt8], damaged: Bool = false) -> [UInt8] {
        let body = [type] + le16(flags) + le16(UInt16(7 + fields.count)) + fields
        let crc = UInt16(truncatingIfNeeded: CRC32.checksum(body.span.bytes))
        return le16(damaged ? ~crc : crc) + body
    }

    static func main(flags: UInt16 = 0, comment: [UInt8]? = nil) -> [UInt8] {
        guard let comment else { return block(type: 0x73, flags: flags, fields: [0, 0, 0, 0, 0, 0]) }
        // The comment block inside the main header, which the main header's CRC doesn't cover.
        let commentBody = [0x75] + le16(0) + le16(UInt16(13 + comment.count)) + le16(UInt16(comment.count)) + [15, 0x30]
            + le16(UInt16(truncatingIfNeeded: CRC32.checksum(comment.span.bytes)))
        let commentBlock = le16(UInt16(truncatingIfNeeded: CRC32.checksum(commentBody.span.bytes))) + commentBody + comment
        let fields: [UInt8] = [0, 0, 0, 0, 0, 0]
        let size = UInt16(13 + commentBlock.count)
        let body = [0x73] + le16(flags | 0x02) + le16(size) + fields
        return le16(UInt16(truncatingIfNeeded: CRC32.checksum(body.span.bytes))) + body + commentBlock
    }

    /// A file header and its data.
    static func file(
        _ name: [UInt8], data: [UInt8], flags: UInt16 = 0, host: UInt8 = 3, attributes: UInt32 = 0o100644, version: UInt8 = 29,
        method: UInt8 = 0x30, crc: UInt32? = nil, unpackedSize: UInt32? = nil, packedSize: UInt32? = nil, trailing: [UInt8] = [],
        damaged: Bool = false
    ) -> [UInt8] {
        var fields = le32(packedSize ?? UInt32(data.count)) + le32(unpackedSize ?? UInt32(data.count)) + [host]
        fields += le32(crc ?? CRC32.checksum(data.span.bytes)) + le32(dosTime) + [version, method] + le16(UInt16(name.count)) + le32(attributes)
        fields += name + trailing
        return block(type: 0x74, flags: flags | 0x8000, fields: fields, damaged: damaged) + data
    }

    static let end = block(type: 0x7B, flags: 0x4000, fields: [])

    static func archive(_ blocks: [UInt8]...) -> [UInt8] { signature + blocks.flatMap(\.self) }

    /// unrar's `Checksum14`.
    static func checksum14(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt16 = 0
        for byte in bytes {
            sum = sum &+ UInt16(byte)
            sum = sum << 1 | sum >> 15
        }
        return sum
    }

    /// A RAR 1.4 archive of stored files (version byte 2: "1.3"; method 0).
    static func rar14(_ files: [(name: String, data: [UInt8], checksum: UInt16?)], flags: UInt8 = 0) -> [UInt8] {
        var bytes: [UInt8] = [0x52, 0x45, 0x7E, 0x5E] + le16(7) + [flags]
        for file in files {
            let name = Array(file.name.utf8)
            bytes += le32(UInt32(file.data.count)) + le32(UInt32(file.data.count)) + le16(file.checksum ?? checksum14(file.data))
            bytes += le16(UInt16(21 + name.count)) + le32(dosTime) + [0x20, 0, 2, UInt8(name.count), 0] + name + file.data
        }
        return bytes
    }
}

@Suite(.diskLifetimes)
struct RAR4HeaderTests {
    static func open(_ bytes: [UInt8], in directory: TemporaryDirectory, name: String = "a.rar") throws(RarError) -> RarArchive {
        let url = directory.path(name)
        do {
            try Data(bytes).write(to: url)
        } catch {
            Issue.record("\(error)")
        }
        return try RarArchive(path: FilePath(url.path(percentEncoded: false)))
    }

    static func expectedTime() -> Int64 {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let date = calendar.date(from: DateComponents(year: 2020, month: 1, day: 2, hour: 3, minute: 4, second: 6))!
        return Int64(date.timeIntervalSince1970)
    }

    @Test func storedFilesAndDirectories() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4")
        defer { directory.remove() }
        let hello = Array("hello".utf8)
        let bytes = RAR4Builder.archive(
            RAR4Builder.main(),
            RAR4Builder.file(Array("d".utf8), data: [], flags: 0xE0, attributes: 0o40755),
            RAR4Builder.file(Array("d\\a.txt".utf8), data: hello),
            // Before 2.0, directories are marked by the attribute.
            RAR4Builder.file(Array("old".utf8), data: [], host: 0, attributes: 0x10, version: 15),
            RAR4Builder.end
        )
        let archive = try Self.open(bytes, in: directory)
        defer { archive.close() }
        #expect(archive.entries.map(\.path) == ["d", "d/a.txt", "old"])
        #expect(archive.entries.map(\.kind) == [.directory, .file, .directory])
        let file = archive.entries[1]
        #expect(file.unpackVersion == 29 && file.method == 0 && file.host == .unix && file.mode == 0o644)
        #expect(file.crc == CRC32.checksum(hello.span.bytes))
        #expect(file.modificationTime?.seconds == Self.expectedTime())
        #expect(archive.entries[2].host == .windows)
        #expect(try await archive.verify().isEmpty)
        #expect(try archive.contents(of: file) == hello)
        let out = directory.path("out")
        _ = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
        #expect(try Data(contentsOf: out.appending(path: "d/a.txt")) == Data(hello))
    }

    /// A file header whose CRC16 doesn't match: a warning on the entry; the file still verifies by its own checksum.
    @Test func damagedFileHeader() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4")
        defer { directory.remove() }
        let data = Array("data".utf8)
        let archive = try Self.open(RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(Array("f".utf8), data: data, damaged: true), RAR4Builder.end), in: directory)
        defer { archive.close() }
        #expect(archive.entries[0].hasDamagedHeader)
        #expect(try await archive.verify().isEmpty)
        // Said of the archive too.
        #expect(archive.problems.map(\.description) == ["Invalid header of 'f' (its CRC doesn't match): the archive is damaged."])
        // The data's own CRC decides.
        let bad = try Self.open(RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(Array("f".utf8), data: data, crc: 1), RAR4Builder.end), in: directory, name: "b.rar")
        defer { bad.close() }
        #expect(try await bad.verify().map(\.error.kind) == ["crcMismatch"])
    }

    /// Compressed entries of a version the decoder doesn't know are an unsupported method, not damage; a known
    /// version's damaged data is damage.
    @Test func compressedVersions() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4")
        defer { directory.remove() }
        let unknown = try Self.open(
            RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(Array("f".utf8), data: [1, 2, 3], version: 21, method: 0x33, unpackedSize: 10), RAR4Builder.end),
            in: directory
        )
        defer { unknown.close() }
        let failures = try await unknown.verify()
        guard case let .unsupportedMethod(compression, name)? = failures.first?.error else {
            Issue.record("\(failures)")
            return
        }
        #expect(name == "f" && compression.unpackVersion == 21 && compression.description.contains("RAR 2.1 method 3"))
        let damaged = try Self.open(
            RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(Array("f".utf8), data: [1, 2, 3], method: 0x33, unpackedSize: 10), RAR4Builder.end),
            in: directory, name: "d.rar"
        )
        defer { damaged.close() }
        let errors = try await damaged.verify().map(\.error)
        #expect(errors.count == 1 && !errors.contains { if case .unsupportedMethod = $0 { true } else { false } }, "\(errors)")
    }

    /// `LHD_UNICODE` names: decoded; without a zero byte, UTF-8; others UTF-8 if valid, else code page 437.
    @Test func names() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4")
        defer { directory.remove() }
        // "é.txt": a 16-bit unit, then 4 bytes copied from the narrow name.
        let unicode = Array("e.txt".utf8) + [0, 0x00, 0xB0, 0xE9, 0x00, 0x02]
        let bytes = RAR4Builder.archive(
            RAR4Builder.main(),
            RAR4Builder.file(unicode, data: [], flags: 0x200),
            RAR4Builder.file(Array("ü.txt".utf8), data: [], flags: 0x200),
            RAR4Builder.file([0x63, 0x61, 0x66, 0x82], data: []),
            RAR4Builder.end
        )
        let archive = try Self.open(bytes, in: directory)
        defer { archive.close() }
        #expect(archive.entries.map(\.path) == ["é.txt", "ü.txt", "café"])
    }

    /// Encoded names that run past their field, or decode to anything at all: bounded, valid text.
    @Test func hostileUnicodeNames() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4")
        defer { directory.remove() }
        var random = SplitMix64(seed: 7)
        var cases: [[UInt8]] = [
            // A copy longer than the narrow name; a correction run; a unit cut in half; flags with nothing after them.
            Array("ab".utf8) + [0, 0x00, 0xC0, 0x7F],
            Array("ab".utf8) + [0, 0x41, 0xC0, 0xFF, 0x05],
            Array("ab".utf8) + [0, 0x00, 0x80, 0x41],
            Array("ab".utf8) + [0, 0x00, 0xFF],
            // Surrogates: a pair, a lone high one.
            Array("ab".utf8) + [0, 0x00, 0xA0, 0x35, 0xD8, 0x00, 0xDC],
            Array("ab".utf8) + [0, 0x00, 0x80, 0x35, 0xD8],
        ]
        for _ in 0..<200 {
            let count = Int(random.next() % 24)
            cases.append(Array("name".utf8) + [0] + (0..<count).map { _ in UInt8(truncatingIfNeeded: random.next()) })
        }
        for (index, name) in cases.enumerated() {
            let bytes = RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(name, data: [], flags: 0x200), RAR4Builder.end)
            let archive = try Self.open(bytes, in: directory, name: "\(index).rar")
            defer { archive.close() }
            #expect(archive.entries.count == 1)
            // At most a unit per byte of the field (copies run while fewer units than bytes; other units take a byte), and
            // two units per byte from a copy: at most 3 UTF-8 bytes a unit.
            #expect(archive.entries.first.map { $0.path.utf8.count <= name.count * 6 } == true)
        }
        let pair = try Self.open(RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(cases[4], data: [], flags: 0x200), RAR4Builder.end), in: directory, name: "pair.rar")
        defer { pair.close() }
        #expect(pair.entries.first?.path == "\u{1D400}")
    }

    /// Sizes: unknown (0xFFFFFFFF without `LHD_LARGE`), data past the volume, `LHD_LARGE`'s high halves, a block too small.
    @Test func hostileSizes() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4")
        defer { directory.remove() }
        let unknown = try Self.open(RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(Array("f".utf8), data: [1], unpackedSize: .max), RAR4Builder.end), in: directory)
        #expect(unknown.entries.first?.size == nil)
        unknown.close()
        #expect(throws: RarError.self) {
            _ = try Self.open(RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(Array("f".utf8), data: [1], packedSize: 1000)), in: directory, name: "b.rar")
        }
        // `LHD_LARGE`: a high packed half of 0x7FFFFFFF.
        let large = RAR4Builder.file(Array("f".utf8), data: [], flags: 0x100, trailing: RAR4Builder.le32(0x7FFF_FFFF) + RAR4Builder.le32(0))
        #expect(throws: RarError.self) { _ = try Self.open(RAR4Builder.archive(RAR4Builder.main(), large), in: directory, name: "c.rar") }
        // A block claiming fewer than 7 bytes.
        var small = RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.end)
        small[small.count - 2] = 3
        #expect(throws: RarError.self) { _ = try Self.open(small, in: directory, name: "d.rar") }
        // A file header shorter than its fixed fields.
        let short = RAR4Builder.block(type: 0x74, flags: 0x8000, fields: [1, 2, 3])
        #expect(throws: RarError.self) { _ = try Self.open(RAR4Builder.archive(RAR4Builder.main(), short), in: directory, name: "e.rar") }
        // Every window size, and the directory value.
        for bits: UInt16 in 0...7 {
            let archive = try Self.open(RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(Array("f".utf8), data: [], flags: bits << 5)), in: directory, name: "w\(bits).rar")
            defer { archive.close() }
            #expect(archive.entries.first?.kind == (bits == 7 ? .directory : .file))
            if bits < 7 { #expect(archive.entries.first?.dictionarySize == UInt64(0x10000) << bits) }
        }
    }

    /// Encrypted headers need the password (decryption comes later); encrypted data still lists.
    @Test func encryption() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4")
        defer { directory.remove() }
        #expect(throws: RarError.passwordRequired("headers")) {
            _ = try Self.open(RAR4Builder.archive(RAR4Builder.main(flags: 0x80), [1, 2, 3, 4, 5, 6, 7, 8]), in: directory)
        }
        let archive = try Self.open(RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(Array("f".utf8), data: [1, 2], flags: 0x04), RAR4Builder.end), in: directory, name: "b.rar")
        defer { archive.close() }
        #expect(archive.entries.first?.isEncrypted == true)
        #expect(try await archive.verify().map(\.error.kind) == ["passwordRequired"])
    }

    /// A RAR 4.x Unix symbolic link: its target is its data.
    @Test func symbolicLink() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4")
        defer { directory.remove() }
        let target = Array("dir/target".utf8)
        let archive = try Self.open(RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(Array("link".utf8), data: target, attributes: 0o120777), RAR4Builder.end), in: directory)
        defer { archive.close() }
        #expect(archive.entries.first?.kind == .symbolicLink)
        #expect(archive.entries.first?.linkTarget == "dir/target")
        #expect(try await archive.verify().isEmpty)
        // A target that doesn't match its CRC-32 (over its bytes up to a NUL): a checksum error, as unrar reports.
        let bad = try Self.open(
            RAR4Builder.archive(RAR4Builder.main(), RAR4Builder.file(Array("link".utf8), data: target + [0, 1], attributes: 0o120777, crc: 7), RAR4Builder.end),
            in: directory, name: "b.rar"
        )
        defer { bad.close() }
        #expect(bad.entries.first?.linkTarget == "dir/target")
        #expect(try await bad.verify().map(\.error.kind) == ["crcMismatch"])
        // Encrypted (RAR 1.5's cipher): the target is its data decrypted, as unrar's `UnpRead` gives it; without the
        // password it's left empty.
        let encrypted = RAR4Builder.archive(
            RAR4Builder.main(),
            RAR4Builder.file(
                Array("link".utf8), data: RarTestEncryption.rar15(target, password: "secret"), flags: 0x04, attributes: 0o120777, version: 15,
                crc: CRC32.checksum(target.span.bytes)
            ),
            RAR4Builder.end
        )
        try Data(encrypted).write(to: directory.path("e.rar"))
        let locked = try RarArchive(path: FilePath(directory.path("e.rar").path(percentEncoded: false)), password: "secret")
        defer { locked.close() }
        #expect(locked.entries.first?.kind == .symbolicLink)
        #expect(locked.entries.first?.linkTarget == "dir/target")
        let withoutPassword = try Self.open(encrypted, in: directory, name: "e2.rar")
        defer { withoutPassword.close() }
        #expect(withoutPassword.entries.first?.linkTarget ?? "" == "")
    }

    /// The archive's old-style comment, the Unix owner subblock, and the solid flag of RAR 1.5's files.
    @Test func commentOwnerAndSolid() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4")
        defer { directory.remove() }
        let owner = RAR4Builder.block(type: 0x77, flags: 0x8000, fields: RAR4Builder.le32(0) + RAR4Builder.le16(0x101) + [0] + RAR4Builder.le16(4) + RAR4Builder.le16(5) + Array("userstaff".utf8))
        let bytes = RAR4Builder.archive(
            RAR4Builder.main(flags: 0x08, comment: Array("a comment".utf8)),
            RAR4Builder.file(Array("a".utf8), data: [], version: 15), owner,
            RAR4Builder.file(Array("b".utf8), data: [], version: 15),
            RAR4Builder.end
        )
        let archive = try Self.open(bytes, in: directory)
        defer { archive.close() }
        #expect(try archive.comment() == "a comment")
        #expect(archive.entries.first?.owner?.userName == "user" && archive.entries.first?.owner?.groupName == "staff")
        #expect(archive.entries.map(\.isSolid) == [false, true])
        // A directory first: unrar's `FileCount` doesn't count it, so the first file after it starts the stream.
        let led = RAR4Builder.archive(
            RAR4Builder.main(flags: 0x08),
            RAR4Builder.file(Array("d".utf8), data: [], flags: 0xE0, attributes: 0o40755, version: 15),
            RAR4Builder.file(Array("d/a".utf8), data: [], version: 15),
            RAR4Builder.file(Array("d/b".utf8), data: [], version: 15),
            RAR4Builder.end
        )
        let directoryFirst = try Self.open(led, in: directory, name: "d.rar")
        defer { directoryFirst.close() }
        #expect(directoryFirst.entries.map(\.isSolid) == [false, false, true])
    }

    /// RAR 1.4: no header CRC, its own 16-bit checksum.
    @Test func rar14() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4")
        defer { directory.remove() }
        let data = Array("RAR 1.4 data".utf8)
        let archive = try Self.open(RAR4Builder.rar14([("A.TXT", data, nil), ("DIR\\B.TXT", data, 1)]), in: directory)
        defer { archive.close() }
        #expect(archive.entries.map(\.path) == ["A.TXT", "DIR/B.TXT"])
        #expect(archive.entries.first?.unpackVersion == 13 && archive.entries.first?.crc == nil)
        #expect(try await archive.verify().map(\.entry.path) == ["DIR/B.TXT"])
        #expect(try archive.contents(of: archive.entries[0]) == data)
    }
}

extension RAR4Builder {
    /// Where each block of a RAR 1.5–4.x archive is (from its CRC to its header's end), as `RarBuilder.headers(of:)` finds
    /// RAR5's.
    static func headers(of bytes: [UInt8]) -> [(start: Int, end: Int)] {
        guard bytes.count >= signature.count, bytes[0..<signature.count].elementsEqual(signature) else { return [] }
        func le16(at index: Int) -> Int { Int(bytes[index]) | Int(bytes[index + 1]) << 8 }
        var position = signature.count
        var result: [(Int, Int)] = []
        while position + 7 <= bytes.count {
            let type = bytes[position + 2], flags = le16(at: position + 3), size = le16(at: position + 5)
            let end = position + size
            guard size >= 7, end <= bytes.count else { break }
            result.append((position, end))
            var dataSize = 0
            if flags & 0x8000 != 0, size >= 11 { dataSize = le16(at: position + 7) | le16(at: position + 9) << 16 }
            if type == 0x7B { break }
            position = end + dataSize
        }
        return result
    }

    /// Makes the CRC16 of the block at `start` right again (a main header with a comment: its first 13 bytes).
    static func fixCRC(_ bytes: inout [UInt8], header start: Int) {
        let size = Int(bytes[start + 5]) | Int(bytes[start + 6]) << 8
        let commented = bytes[start + 2] == 0x73 && bytes[start + 3] & 0x02 != 0
        let end = min(start + (commented ? 13 : size), bytes.count)
        let crc = UInt16(truncatingIfNeeded: CRC32.checksum(bytes.span.bytes.extracting((start + 2)..<end)))
        bytes.replaceSubrange(start..<(start + 2), with: le16(crc))
    }
}

/// RAR 1.5–4.x volumes, hand-made: a stored file split across two.
@Suite(.diskLifetimes)
struct RAR4VolumeTests {
    /// `set.rar` and `set.r00` holding `data` split after `cut` bytes, the first part's packed CRC `partCRC` (its own CRC
    /// if `nil`).
    static func set(_ data: [UInt8], cut: Int, partCRC: UInt32?, in directory: TemporaryDirectory) throws -> FilePath {
        let first = Array(data[..<cut]), second = Array(data[cut...])
        let fileCRC = CRC32.checksum(data.span.bytes)
        let volume1 = RAR4Builder.archive(
            RAR4Builder.main(flags: 0x101),
            RAR4Builder.file(Array("big.txt".utf8), data: first, flags: 0x02, crc: partCRC ?? CRC32.checksum(first.span.bytes), unpackedSize: UInt32(data.count)),
            RAR4Builder.block(type: 0x7B, flags: 0x4001, fields: [])
        )
        let volume2 = RAR4Builder.archive(
            RAR4Builder.main(flags: 0x01),
            RAR4Builder.file(Array("big.txt".utf8), data: second, flags: 0x01, crc: fileCRC, unpackedSize: UInt32(data.count)),
            RAR4Builder.end
        )
        try Data(volume1).write(to: directory.path("set.rar"))
        try Data(volume2).write(to: directory.path("set.r00"))
        return FilePath(directory.path("set.rar").path(percentEncoded: false))
    }

    /// A part whose packed CRC is wrong while the file's is right: a warning naming the volume, and the file verifies and
    /// extracts (unrar's `MergeArchive` reports it and reads on).
    @Test func wrongPartChecksum() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4Volumes")
        defer { directory.remove() }
        let data = (0..<300).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        let path = try Self.set(data, cut: 100, partCRC: 0x1234_5678, in: directory)
        let archive = try RarArchive(path: path)
        defer { archive.close() }
        #expect(archive.volumePaths.count == 2)
        #expect(archive.entries.map(\.path) == ["big.txt"])
        let verification = try await archive.verification()
        #expect(verification.failures.isEmpty)
        #expect(verification.warnings.map(\.issue) == [.packedChecksumMismatch("big.txt", volume: path.string)])
        #expect(try archive.contents(of: archive.entries[0]) == data)
        let summary = try await archive.extract(to: FilePath(directory.path("out").path(percentEncoded: false)))
        #expect(summary.failures.isEmpty && summary.warnings.count == 1)
        #expect(try Data(contentsOf: directory.path("out/big.txt")) == Data(data))
        // A right part CRC: no warning.
        let good = try RarArchive(path: Self.set(data, cut: 100, partCRC: nil, in: directory))
        defer { good.close() }
        let clean = try await good.verification()
        #expect(clean.failures.isEmpty && clean.warnings.isEmpty)
    }
}

/// `UOW` service headers: the Unix owner of the file before them (RAR 3.x's, unrar's `ExtractUnixOwner30`).
@Suite(.diskLifetimes)
struct RAR4OwnerTests {
    static func uow(_ data: [UInt8]) -> [UInt8] {
        var fields = RAR4Builder.le32(0) + RAR4Builder.le32(0) + [3] + RAR4Builder.le32(0) + RAR4Builder.le32(RAR4Builder.dosTime)
        fields += [29, 0x30] + RAR4Builder.le16(3) + RAR4Builder.le32(0) + Array("UOW".utf8) + data
        return RAR4Builder.block(type: 0x7A, flags: 0x8000, fields: fields)
    }

    @Test func handMade() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRar4Owner")
        defer { directory.remove() }
        let bytes = RAR4Builder.archive(
            RAR4Builder.main(),
            RAR4Builder.file(Array("a".utf8), data: []), Self.uow(Array("user\0staff".utf8)),
            RAR4Builder.file(Array("b".utf8), data: []), Self.uow(Array("no-nul".utf8)),
            RAR4Builder.file(Array("c".utf8), data: []),
            RAR4Builder.end
        )
        let archive = try RAR4HeaderTests.open(bytes, in: directory)
        defer { archive.close() }
        #expect(archive.entries.map(\.path) == ["a", "b", "c"])
        #expect(archive.entries[0].owner?.userName == "user" && archive.entries[0].owner?.groupName == "staff")
        // Without a NUL between the names, unrar ignores the record.
        #expect(archive.entries[1].owner == nil && archive.entries[2].owner == nil)
    }

    @Test(.samples) func sample() throws {
        let archive = try RarArchive(path: Samples.path("rarfile/rar3-owner.rar"))
        defer { archive.close() }
        #expect(archive.entries.map(\.path) == ["owner1.txt", "owner2.txt"])
        #expect(archive.entries[0].owner?.userName == "bin" && archive.entries[0].owner?.groupName == "sys")
        #expect(archive.entries[1].owner == nil)
    }
}
