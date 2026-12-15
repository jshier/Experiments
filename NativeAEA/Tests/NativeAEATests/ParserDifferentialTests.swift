import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeAEA
import Synchronization
import Testing

/// The parsers rewritten on Bytes' readers (2026-12-06: tar's header record and numbers, the pax raw-attribute search,
/// the XAR table of contents' scanner, Apple Archive's width fields, cpio's alignment), each against a copy of the code
/// it replaced (`Old…` below) on generated and mutated input, cut at every byte; and the tar and cpio walkers at block
/// sizes that put every header across a block's end.
@Suite(.diskLifetimes) struct ParserDifferentialTests {
    // MARK: Helpers

    static func bytes(_ span: RawSpan) -> [UInt8] {
        var array: [UInt8] = []
        array.append(copying: span)
        return array
    }

    /// A value or the error's description: what two parsers are compared by.
    static func outcome<T, E: Error>(_ body: () throws(E) -> T) -> String {
        do throws(E) { return try "\(body())" } catch { return "error: \(error)" }
    }

    // MARK: tar numbers

    /// A numeric field: spaces, digits (now and then not octal, or too many), a terminator, trailing bytes; or base 256.
    static func randomField(_ random: inout SplitMix64, width: Int) -> [UInt8] {
        if random.next() % 6 == 0 {
            let firsts: [UInt8] = [0x80, 0x80, 0xFF, 0xFF, 0x81, 0xC0, 0xFE]
            var field = random.bytes(width)
            field[0] = firsts[Int(random.next() % UInt64(firsts.count))]
            // Small values now and then: the 63-bit bound's both sides.
            if random.next() % 2 == 0 { for index in 1..<min(width, 1 + Int(random.next() % UInt64(width))) {
                field[index] = field[0] == 0xFF ? 0xFF : 0
            } }
            return field
        }
        var field: [UInt8] = []
        field += [UInt8](repeating: 0x20, count: Int(random.next() % 4))
        let digits = Int(random.next() % UInt64(width + 12))
        for _ in 0..<digits {
            let roll = random.next() % 40
            field.append(roll == 0 ? 0x38 : roll == 1 ? 0x61 : roll == 2 ? 0x2F : 0x30 + UInt8(roll % 8))
        }
        switch random.next() % 3 {
        case 0: field.append(0)
        case 1: field.append(0x20)
        default: break
        }
        field += random.bytes(Int(random.next() % 4))
        if field.count < width { field += [UInt8](repeating: random.next() % 2 == 0 ? 0 : 0x20, count: width - field.count) }
        return Array(field.prefix(width))
    }

    @Test func tarNumbersAsBefore() {
        var random = SplitMix64(seed: 0x7A2)
        var fields: [[UInt8]] = [
            Array("00000000644\0".utf8), Array("     644 ".utf8), Array("777777777777".utf8), Array("        ".utf8),
            [UInt8](repeating: 0, count: 8), Array("1234567\0".utf8), Array("12345678".utf8), Array("0000009\0".utf8),
            [0x80, 0, 0, 0, 0, 0, 0, 1], [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE], [0x80] + [UInt8](repeating: 0xFF, count: 11),
            [0x80, 0, 0, 0, 0x7F] + [UInt8](repeating: 0xFF, count: 7), [0x80, 0, 0, 0, 0x80] + [UInt8](repeating: 0, count: 7),
            [0xFF, 0xFF, 0xFF, 0xFF, 0x80] + [UInt8](repeating: 0, count: 7), [0xFF, 0xFF, 0xFF, 0xFF, 0x7F] + [UInt8](repeating: 0, count: 7),
            Array(String(repeating: "7", count: 12).utf8),
        ]
        for width in [8, 12] {
            for _ in 0..<20_000 {
                fields.append(Self.randomField(&random, width: width))
            }
        }
        // Fields wider than tar's: Bytes' 21-digit bound.
        for count in [20, 21, 22] {
            fields.append(Array(String(repeating: "7", count: count).utf8) + [0])
            fields.append(Array(("1" + String(repeating: "0", count: count - 1)).utf8))
        }
        for field in fields {
            for signed in [false, true] {
                let old = Self.outcome { () throws(AEAError) in try OldTar.number(field.span.bytes, at: 0, count: field.count, signed: signed) }
                let new = Self.outcome { () throws(AEAError) in try Tar.number(field.span.bytes, signed: signed) }
                // The messages changed (one for both non-octal and too many digits): compare values, and failure.
                #expect(old.hasPrefix("error") ? new.hasPrefix("error") : old == new, "\(field) signed \(signed): \(old) vs \(new)")
            }
        }
    }

    // MARK: tar headers

    /// A header: built by `TarEdgeTests.header`, then a prefix, GNU's magic, damaged bytes, and a checksum recomputed
    /// (unsigned or signed, in several spellings), left stale, or random.
    static func randomHeader(_ random: inout SplitMix64) -> [UInt8] {
        func text(_ count: Int) -> String {
            String(decoding: (0..<count).map { _ in UInt8(0x21 + random.next() % 94) }, as: UTF8.self)
        }
        let types: [Character] = ["0", "5", "2", "1", "x", "L", "\0", "g", "K", "3"]
        var block = TarEdgeTests.header(
            text(Int(random.next() % 101)), size: Int(random.next() % 100_000), type: types[Int(random.next() % UInt64(types.count))],
            mode: Int(random.next() % 0o10000), link: text(Int(random.next() % 3 == 0 ? random.next() % 101 : 0))
        )
        func put(_ bytes: [UInt8], at offset: Int) {
            block.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
        if random.next() % 2 == 0 { put(Array(text(Int(random.next() % 156)).utf8), at: 345) }
        if random.next() % 4 == 0 { put(Array("ustar  \0".utf8), at: 257) }
        if random.next() % 6 == 0 { put([UInt8](repeating: 0, count: 8), at: 257) }
        if random.next() % 5 == 0 { put(randomField(&random, width: 12), at: 124) }
        if random.next() % 5 == 0 { put(randomField(&random, width: 12), at: 136) }
        if random.next() % 5 == 0 { put(randomField(&random, width: 8), at: 329) }
        // High bytes: the signed sum differs from the unsigned one.
        for _ in 0..<Int(random.next() % 4) {
            block[Int(random.next() % 512)] = UInt8(truncatingIfNeeded: random.next())
        }
        var unsigned = 0, signed = 0
        for (offset, byte) in block.enumerated() {
            let value = (148..<156).contains(offset) ? 0x20 : Int(byte)
            unsigned += value
            signed += value >= 0x80 ? value - 256 : value
        }
        /// `value` in octal, zero-padded to `width` digits.
        func octal(_ value: Int, _ width: Int) -> [UInt8] {
            let digits = String(value, radix: 8)
            return Array((String(repeating: "0", count: max(0, width - digits.count)) + digits).utf8)
        }
        switch random.next() % 7 {
        case 0: break // Stale (or as built).
        case 1: put(octal(unsigned, 6) + [0, 0x20], at: 148)
        case 2: put(octal(unsigned, 7) + [0], at: 148)
        case 3: put(Array(("  " + String(unsigned, radix: 8)).utf8) + [0x20], at: 148)
        case 4 where signed >= 0: put(octal(signed, 6) + [0, 0x20], at: 148)
        case 5: put(randomField(&random, width: 8), at: 148)
        default: put(octal(unsigned, 6) + [0, 0x20], at: 148)
        }
        return block
    }

    /// The fields the walker reads, as the old walker found them by offset.
    static func oldFields(_ header: [UInt8]) -> [String] {
        let span = header.span.bytes
        func string(_ offset: Int, _ width: Int) -> String {
            "\(Array(header[offset..<(offset + OldTar.stringCount(span, at: offset, width: width))]))"
        }
        func number(_ offset: Int, _ count: Int, signed: Bool = false) -> String {
            do throws(AEAError) {
                return try "\(OldTar.number(header.span.bytes, at: offset, count: count, signed: signed))"
            } catch {
                return "error"
            }
        }
        return [
            string(0, 100), number(100, 8), number(108, 8), number(116, 8), number(124, 12), number(136, 12, signed: true),
            "\(header[156])", string(157, 100), "\(header[257..<263].elementsEqual("ustar\0".utf8))", number(329, 8), number(337, 8),
            string(345, 155),
        ]
    }

    /// The same fields from ``TarHeader``.
    static func newFields(_ header: borrowing TarHeader) -> [String] {
        func number(_ field: RawSpan, signed: Bool = false) -> String {
            do throws(AEAError) {
                return try "\(Tar.number(field, signed: signed))"
            } catch {
                return "error"
            }
        }
        return [
            "\(bytes(header.name))", number(header.mode), number(header.uid), number(header.gid), number(header.size),
            number(header.modificationTime, signed: true), "\(header.type.rawValue)", "\(bytes(header.linkName))", "\(header.isPOSIX)",
            number(header.deviceMajor), number(header.deviceMinor), "\(bytes(header.prefix))",
        ]
    }

    @Test func tarHeadersAsBefore() {
        var random = SplitMix64(seed: 0x7A3)
        var accepted = 0
        for _ in 0..<20_000 {
            let header = Self.randomHeader(&random)
            let span = header.span.bytes
            let oldValid = OldTar.checksumMatches(span)
            let starts = (new: Tar.startsAnArchive(span), old: OldTar.startsAnArchive(span))
            #expect(starts.new == starts.old, "\(header)")
            do throws(AEAError) {
                let parsed = try TarHeader(span)
                #expect(oldValid, "accepted a header the old checksum refused: \(header)")
                #expect(Self.newFields(parsed) == Self.oldFields(header), "\(header)")
                accepted += 1
            } catch {
                #expect(!oldValid, "refused a header the old checksum accepted (\(error)): \(header)")
            }
        }
        // Both paths ran: most generated headers are valid, some not.
        #expect(accepted > 5000 && accepted < 19_000, "\(accepted)")
    }

    @Test func cutTarHeadersFail() {
        var random = SplitMix64(seed: 0x7A4)
        for _ in 0..<8 {
            var header = Self.randomHeader(&random)
            while (try? TarHeader(header.span.bytes)) == nil {
                header = Self.randomHeader(&random)
            }
            for count in 0..<512 {
                let error = Self.outcome { () throws(AEAError) in _ = try TarHeader(header.span.bytes.extracting(0..<count)) }
                #expect(error == "error: \(AEAError.invalidArchive("a tar header of \(count) bytes"))")
                let starts = Tar.startsAnArchive(header.span.bytes.extracting(0..<count))
                #expect(!starts)
            }
        }
    }

    @Test func rawAttributeSearchAsBefore() {
        var random = SplitMix64(seed: 0x7A5)
        let pieces = [" SCHILY.xattr.", "SCHILY.xattr.", " SCHILY.xatt", " ", "S", "x", "\n", "12 ", "30 path=a/b\n", "SCHILY.", " LIBARCHIVE.xattr."]
        for _ in 0..<20_000 {
            var records: [UInt8] = []
            for _ in 0..<Int(random.next() % 8) {
                records += pieces[Int(random.next() % UInt64(pieces.count))].utf8
            }
            // A record ends with a newline: the old search never looked at the last byte (a key ending there isn't one).
            records.append(0x0A)
            let contains = Tar.containsRawAttribute(records.span.bytes)
            #expect(contains == OldTar.containsRawAttribute(records), "\(String(decoding: records, as: UTF8.self))")
        }
    }

    // MARK: XAR's scanner

    static let xmlSamples: [String] = [
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE xar>
        <xar>\t<toc><!-- a > comment --><checksum style="sha1"><offset>0</offset><size>20</size></checksum>\r
        <file id='1'><name>a &amp; b &lt;&#x41;&#66;&gt;&quot;&apos;</name><data><encoding style="application/x-gzip"/>\
        <length>10</length><extracted-checksum style='md5'>abc</extracted-checksum></data></file>
        <creation-time>2026-01-01T00:00:00</creation-time><e a = "1" style = 'a&amp;b' /></toc></xar>
        """,
        "<a>text</b>", "text<a/>", "<a><![CDATA[x]]></a>", "<a style=x>", "<a style=\"x>", "<a>&bogus;</a>", "<a>&#xZZ;</a>",
        "<a>& no semicolon</a>", "<>", "< a>", "</a>", "<a></>", "<a>&#x110000;</a>", "<a>&#55296;</a>", "<a/><b/>", "<a>",
        "<a>&#x0000000041;&#00000000065;&#+65;&#x+41;&#-0;&#x-0;</a>", "<a>&#-1;</a>", "<a>&#+;</a>", "<a>&#x;</a>", "<a>&#-;</a>", "<a>&#0000000000000000000000065;</a>", "<a>&#x0010FFFF;</a>", "<a>&#1114112;</a>", "<a>&#4294967296;</a>",
        "<a b=\"1\" style='s&amp;t' />", "<?pi", "<!-- open", "<!x", "<", "<a>x<", "<a>\u{E9}t\u{E9}</a>",
        "<r>" + String(repeating: "<abcdefghijklmnopqrstuvwxyz>", count: 6) + "t" + String(repeating: "</abcdefghijklmnopqrstuvwxyz>", count: 6) + "</r>",
    ]

    /// Every event and the end (or error) of scanning `xml` with the scanner now and the old one.
    static func scans(_ xml: [UInt8]) -> (new: [String], old: [String]) {
        var new: [String] = []
        var scanner = XMLScanner(xml.span.bytes)
        do throws(AEAError) {
            while let event = try scanner.next() {
                switch event {
                case let .start(path, style): new.append("start \(path) \(style ?? "-")")
                case let .text(path, text, style): new.append("text \(path) \(text) \(style ?? "-")")
                case let .end(path): new.append("end \(path)")
                }
            }
            new.append("done")
        } catch {
            new.append("error: \(error)")
        }
        var old: [String] = []
        var oldScanner = OldXMLScanner(xml)
        do throws(AEAError) {
            while let event = try oldScanner.next() {
                switch event {
                case let .start(path, style): old.append("start \(path) \(style ?? "-")")
                case let .text(path, text, style): old.append("text \(path) \(text) \(style ?? "-")")
                case let .end(path): old.append("end \(path)")
                }
            }
            old.append("done")
        } catch {
            old.append("error: \(error)")
        }
        return (new, old)
    }

    @Test func xmlScannerAsBefore() {
        for sample in Self.xmlSamples {
            let xml = Array(sample.utf8)
            for count in 0...xml.count {
                let (new, old) = Self.scans(Array(xml.prefix(count)))
                #expect(new == old, "\(String(decoding: xml.prefix(count), as: UTF8.self))")
            }
        }
        var random = SplitMix64(seed: 0x7A6)
        let alphabet = Array("<>/&;\"'= a\t#x?!-[".utf8)
        let base = Array(Self.xmlSamples[0].utf8)
        for _ in 0..<5000 {
            var xml = base
            for _ in 0...Int(random.next() % 3) {
                xml[Int(random.next() % UInt64(xml.count))] = alphabet[Int(random.next() % UInt64(alphabet.count))]
            }
            let (new, old) = Self.scans(xml)
            #expect(new == old, "\(String(decoding: xml, as: UTF8.self))")
        }
    }

    // MARK: Apple Archive width fields

    /// The old reading of an `n`-byte field: bytes shifted into place one at a time.
    static func oldWidthValue(_ bytes: [UInt8]) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<bytes.count {
            value |= UInt64(bytes[index]) << (8 * index)
        }
        return value
    }

    static func aaHeader(_ fields: [UInt8]) -> [UInt8] {
        let count = 6 + fields.count
        return Array("AA01".utf8) + [UInt8(count & 0xFF), UInt8(count >> 8)] + fields
    }

    @Test func widthFieldsAsBefore() throws {
        var random = SplitMix64(seed: 0x7A7)
        for width in [1, 2, 4, 8] {
            for _ in 0..<2000 {
                let value = random.bytes(width)
                let fields = Array("HLC\(width)".utf8) + value + Array("UID\(width)".utf8) + value
                let header = try AppleArchive.parseHeader(Self.aaHeader(fields).span.bytes)
                #expect(header.hardLinkCluster == Self.oldWidthValue(value))
                #expect(header.uid == UInt32(truncatingIfNeeded: Self.oldWidthValue(value)))
            }
            // Cut at every byte: the key's read fails at byte 6, the value's at 10.
            let fields = Array("HLC\(width)".utf8) + random.bytes(width)
            for count in 1..<fields.count {
                let offset = count < 4 ? 6 : 10
                #expect(throws: AEAError.invalidArchive("a field runs past its header (at byte \(offset))")) {
                    _ = try AppleArchive.parseHeader(Self.aaHeader(Array(fields.prefix(count))).span.bytes)
                }
            }
        }
    }

    // MARK: The walkers across blocks

    /// Archives of a small tree (empty, 1-, 511-, 512-, 513-, and 3,000-byte files, a directory, a symbolic link, a
    /// name past ustar's 100 bytes) by bsdtar and bsdcpio: `(name, file)`.
    static func makeArchives(in directory: TemporaryDirectory) throws -> [(String, URL)] {
        let source = directory.url.appending(path: "source")
        let tree = source.appending(path: "T")
        let deep = tree.appending(path: String(repeating: "d", count: 60)).appending(path: String(repeating: "e", count: 50))
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        var names = ["T", "T/" + String(repeating: "d", count: 60), "T/" + String(repeating: "d", count: 60) + "/" + String(repeating: "e", count: 50)]
        for (index, size) in [0, 1, 511, 512, 513, 3000].enumerated() {
            let name = "f\(index)-\(size)"
            try Data(SampleBytes.text(size, seed: UInt64(index))).write(to: tree.appending(path: name))
            names.append("T/" + name)
        }
        try Data(SampleBytes.text(77, seed: 9)).write(to: deep.appending(path: "long-name.txt"))
        names.append(names[2] + "/long-name.txt")
        try FileManager.default.createSymbolicLink(atPath: tree.appending(path: "link").path, withDestinationPath: "f1-1")
        names.append("T/link")
        var archives: [(String, URL)] = []
        for format in ["ustar", "pax", "gnutar"] {
            let file = directory.url.appending(path: "\(format).tar")
            _ = try ExternalTool.run("/usr/bin/tar", ["-c", "--format", format, "--no-mac-metadata", "-f", file.path, "T"], in: source)
            archives.append((format, file))
        }
        for format in ["odc", "newc"] {
            let file = directory.url.appending(path: "\(format).cpio")
            _ = try ExternalTool.run("/usr/bin/cpio", ["-o", "-H", format, "-O", file.path], in: source, input: Array((names.joined(separator: "\n") + "\n").utf8))
            archives.append((format, file))
        }
        return archives
    }

    /// What listing `file` read in `blockSize`-byte blocks reports, or the error.
    /// The entries listed before an error are kept.
    static func listing(_ file: URL, blockSize: Int) async -> (entries: [String], error: AEAError?) {
        let entries = Mutex<[String]>([])
        do throws(AEAError) {
            let archive = try StreamArchive(path: FilePath(file.path(percentEncoded: false)), blockSize: blockSize)
            defer { archive.close() }
            try await archive.forEachEntry { entry in
                let line = "\(entry.path) \(String(describing: entry.header.type)) \(entry.size) \(entry.linkTarget ?? "-") \(entry.header.mode ?? 0)"
                entries.withLock { $0.append(line) }
            }
            return (entries.withLock { $0 }, nil)
        } catch {
            return (entries.withLock { $0 }, error)
        }
    }

    @Test func walkersAcrossEveryBlockSize() async throws {
        let directory = try TemporaryDirectory(prefix: "ParserDifferentialTests")
        defer { directory.remove() }
        for (name, file) in try Self.makeArchives(in: directory) {
            let whole = await Self.listing(file, blockSize: 1 << 20)
            #expect(whole.error == nil, "\(name): \(String(describing: whole.error))")
            #expect(whole.entries.count == 11, "\(name): \(whole.entries)") // 3 directories, 7 files, a link.
            for blockSize in [1, 2, 3, 5, 6, 76, 110, 111, 509, 512, 513, 1023, 4096] {
                let listed = await Self.listing(file, blockSize: blockSize)
                #expect(listed.error == nil && listed.entries == whole.entries, "\(name) at \(blockSize): \(String(describing: listed.error))")
            }
        }
    }

    /// Every archive cut at every `step`th byte, read in 61-byte blocks: an error, or the entries before the cut.
    static func checkCuts(step: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "ParserDifferentialTests")
        defer { directory.remove() }
        for (name, file) in try makeArchives(in: directory) {
            let bytes = try [UInt8](Data(contentsOf: file))
            let whole = await listing(file, blockSize: 61)
            let cut = directory.url.appending(path: "cut-\(name)")
            for count in stride(from: 1, to: bytes.count, by: step) {
                try Data(bytes[..<count]).write(to: cut)
                let listed = await listing(cut, blockSize: 61)
                // What's listed (its headers whole) is the archive's, in order; an archive cut inside an entry fails.
                #expect(Array(whole.entries.prefix(listed.entries.count)) == listed.entries, "\(name) cut at \(count): \(listed.entries)")
            }
        }
    }

    @Test func cutArchivesFailOrEndEarly() async throws {
        try await Self.checkCuts(step: 37)
    }
}

@Suite(.bulk, .diskLifetimes) struct ParserDifferentialBulkTests {
    @Test func archivesCutAtEveryByte() async throws {
        try await ParserDifferentialTests.checkCuts(step: 1)
    }
}

// MARK: - The code replaced, as it was

/// tar's numbers, checksum, and names by offset (`TarWalker.swift` before 2026-12-06).
enum OldTar {
    static let blockSize = 512

    static func startsAnArchive(_ block: RawSpan) -> Bool {
        guard block.byteCount >= blockSize else { return false }
        let header = block.extracting(0..<blockSize)
        if header.extracting(257..<262).hasPrefix(Byte5(ascii: "ustar")) { return checksumMatches(header) }
        return !isZero(header) && checksumMatches(header)
    }

    static func checksumMatches(_ header: RawSpan) -> Bool {
        var lanes: UInt64 = 0
        var signedAdjustment = 0
        for word in stride(from: 0, to: blockSize, by: 8) {
            let value = UInt64(littleEndian: header.load(fromByteOffset: word, as: UInt64.self))
            lanes &+= (value & 0x00FF_00FF_00FF_00FF) &+ (value &>> 8 & 0x00FF_00FF_00FF_00FF)
            signedAdjustment &+= (value & 0x8080_8080_8080_8080).nonzeroBitCount
        }
        lanes = (lanes & 0x0000_FFFF_0000_FFFF) &+ (lanes &>> 16 & 0x0000_FFFF_0000_FFFF)
        var sum = Int((lanes & 0xFFFF_FFFF) &+ (lanes &>> 32))
        for offset in 148..<156 {
            let byte = Int(header.load(fromByteOffset: offset, as: UInt8.self))
            sum -= byte
            if byte >= 0x80 { signedAdjustment -= 1 }
        }
        sum += 8 * 0x20
        guard let stored = try? number(header, at: 148, count: 8) else { return false }
        return stored == sum || stored == sum - 256 * signedAdjustment
    }

    static func isZero(_ block: RawSpan) -> Bool {
        var any: UInt64 = 0
        for word in stride(from: 0, to: blockSize, by: 8) {
            any |= block.load(fromByteOffset: word, as: UInt64.self)
        }
        return any == 0
    }

    static func number(_ header: RawSpan, at offset: Int, count: Int, signed: Bool = false) throws(AEAError) -> Int {
        let first = header.load(fromByteOffset: offset, as: UInt8.self)
        if first & 0x80 != 0 {
            guard first == 0x80 || (signed && first == 0xFF) else { throw .invalidArchive("a tar number in base 256 that's negative") }
            var value = first == 0xFF ? -1 : 0
            for index in (offset + 1)..<(offset + count) {
                guard value < 1 << 55, value >= -(1 << 55) else { throw .invalidArchive("a tar number past 63 bits") }
                value = value &<< 8 | Int(header.load(fromByteOffset: index, as: UInt8.self))
            }
            return value
        }
        var index = offset, value = 0, digits = 0
        let end = offset + count
        while index < end, header.load(fromByteOffset: index, as: UInt8.self) == 0x20 {
            index += 1
        }
        while index < end {
            let byte = header.load(fromByteOffset: index, as: UInt8.self)
            if byte == 0 || byte == 0x20 { break }
            guard byte >= 0x30, byte <= 0x37 else { throw .invalidArchive("a tar field that isn't octal") }
            digits += 1
            guard digits <= 21 else { throw .invalidArchive("a tar number past 63 bits") }
            value = value &<< 3 | Int(byte &- 0x30)
            index += 1
        }
        return value
    }

    static func stringCount(_ header: RawSpan, at offset: Int, width: Int) -> Int {
        for index in 0..<width where header.load(fromByteOffset: offset + index, as: UInt8.self) == 0 {
            return index
        }
        return width
    }

    static func containsRawAttribute(_ records: [UInt8]) -> Bool {
        let key = "SCHILY.xattr.".utf8
        let count = key.count
        guard records.count > count else { return false }
        for start in 1..<(records.count - count) where records[start] == 0x53 && records[start - 1] == 0x20 {
            var matches = true
            for (offset, byte) in key.enumerated() where records[start + offset] != byte {
                matches = false
                break
            }
            if matches { return true }
        }
        return false
    }
}

/// The XAR table of contents' scanner on an array (`XAR.swift` before 2026-12-06).
struct OldXMLScanner {
    enum Event {
        case start(String, style: String?)
        case text(String, String, style: String?)
        case end(String)
    }

    static var maximumPathByteCount: Int { 128 }

    private let bytes: [UInt8]
    private var offset = 0
    private var pathBytes: [UInt8] = []
    private var stack: [(nameStart: Int, style: String?)] = []
    private var pendingEnd = false

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    private var path: String {
        pathBytes.count <= Self.maximumPathByteCount ? String(decoding: pathBytes, as: UTF8.self) : ""
    }

    private func byte(_ index: Int) -> UInt8 { bytes[index] }

    private mutating func close() -> Event {
        let ended = path
        let top = stack.removeLast()
        pathBytes.removeSubrange(max(0, top.nameStart - 1)...)
        return .end(ended)
    }

    mutating func next() throws(AEAError) -> Event? {
        if pendingEnd {
            pendingEnd = false
            return close()
        }
        while offset < bytes.count {
            if byte(offset) != 0x3C {
                let start = offset
                while offset < bytes.count, byte(offset) != 0x3C {
                    offset += 1
                }
                let raw = bytes[start..<offset]
                guard raw.contains(where: { !Self.isSpace($0) }) else { continue }
                guard let top = stack.last else { throw .invalidArchive("XML text outside the root") }
                return try .text(path, Self.unescape(raw), style: top.style)
            }
            guard offset + 1 < bytes.count else { throw .invalidArchive("XML ends inside a tag") }
            let kind = byte(offset + 1)
            if kind == 0x3F {
                try skip(past: [0x3F, 0x3E])
                continue
            }
            if kind == 0x21 {
                if offset + 3 < bytes.count, byte(offset + 2) == 0x2D, byte(offset + 3) == 0x2D {
                    try skip(past: [0x2D, 0x2D, 0x3E])
                } else if offset + 2 < bytes.count, byte(offset + 2) == 0x5B {
                    throw .invalidArchive("XML CDATA")
                } else {
                    try skip(past: [0x3E])
                }
                continue
            }
            let start = offset
            try skip(past: [0x3E])
            let tag = Array(bytes[(start + 1)..<(offset - 1)])
            return try element(tag)
        }
        guard stack.isEmpty else { throw .invalidArchive("XML ends inside an element") }
        return nil
    }

    private mutating func element(_ tag: [UInt8]) throws(AEAError) -> Event {
        var bytes = tag
        if bytes.first == 0x2F {
            let name = bytes.dropFirst().prefix { !Self.isSpace($0) }
            guard let top = stack.last, pathBytes[top.nameStart...].elementsEqual(name) else {
                throw .invalidArchive("XML end tag \(String(decoding: name.prefix(Self.maximumPathByteCount), as: UTF8.self)) doesn't match")
            }
            return close()
        }
        let selfClosing = bytes.last == 0x2F
        if selfClosing { bytes.removeLast() }
        let nameEnd = bytes.firstIndex(where: Self.isSpace) ?? bytes.count
        guard nameEnd > 0 else { throw .invalidArchive("an XML element without a name") }
        let style = try Self.attribute("style", in: bytes[nameEnd...])
        if !stack.isEmpty { pathBytes.append(0x2F) }
        stack.append((pathBytes.count, style))
        pathBytes.append(contentsOf: bytes[..<nameEnd])
        pendingEnd = selfClosing
        return .start(path, style: style)
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }

    private static func attribute(_ name: String, in bytes: ArraySlice<UInt8>) throws(AEAError) -> String? {
        var index = bytes.startIndex
        let wanted = Array(name.utf8)
        while index < bytes.endIndex {
            while index < bytes.endIndex, isSpace(bytes[index]) {
                index += 1
            }
            let nameStart = index
            while index < bytes.endIndex, bytes[index] != 0x3D, !isSpace(bytes[index]) {
                index += 1
            }
            let attributeName = bytes[nameStart..<index]
            while index < bytes.endIndex, isSpace(bytes[index]) || bytes[index] == 0x3D {
                index += 1
            }
            guard index < bytes.endIndex else { break }
            let quote = bytes[index]
            guard quote == 0x22 || quote == 0x27 else { throw .invalidArchive("an XML attribute without quotes") }
            index += 1
            let valueStart = index
            while index < bytes.endIndex, bytes[index] != quote {
                index += 1
            }
            guard index < bytes.endIndex else { throw .invalidArchive("an XML attribute without its closing quote") }
            let value = bytes[valueStart..<index]
            index += 1
            if attributeName.elementsEqual(wanted) { return try unescape(value) }
        }
        return nil
    }

    private mutating func skip(past terminator: [UInt8]) throws(AEAError) {
        while offset + terminator.count <= bytes.count {
            var match = true
            for (index, expected) in terminator.enumerated() where byte(offset + index) != expected {
                match = false
                break
            }
            if match {
                offset += terminator.count
                return
            }
            offset += 1
        }
        throw .invalidArchive("XML ends inside markup")
    }

    private static func unescape(_ raw: ArraySlice<UInt8>) throws(AEAError) -> String {
        let bytes = Array(raw)
        guard bytes.contains(0x26) else { return String(decoding: bytes, as: UTF8.self) }
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            guard bytes[index] == 0x26 else {
                output.append(bytes[index])
                index += 1
                continue
            }
            guard let end = bytes[index...].firstIndex(of: 0x3B) else { throw .invalidArchive("an XML reference without ;") }
            let entity = String(decoding: bytes[(index + 1)..<end], as: UTF8.self)
            switch entity {
            case "amp": output.append(0x26)
            case "lt": output.append(0x3C)
            case "gt": output.append(0x3E)
            case "quot": output.append(0x22)
            case "apos": output.append(0x27)
            default:
                let scalarValue: UInt32? = if entity.hasPrefix("#x") { UInt32(entity.dropFirst(2), radix: 16) }
                else if entity.hasPrefix("#") { UInt32(entity.dropFirst(), radix: 10) } else { nil }
                guard let scalarValue, let scalar = Unicode.Scalar(scalarValue) else { throw .invalidArchive("an XML reference &\(entity);") }
                output.append(contentsOf: Array(String(Character(scalar)).utf8))
            }
            index = end + 1
        }
        return String(decoding: output, as: UTF8.self)
    }
}
