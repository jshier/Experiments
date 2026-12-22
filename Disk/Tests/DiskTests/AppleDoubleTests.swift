import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Testing

/// AppleDouble files read through the records (`AppleSingleHeader`, `AppleSingleEntry`, the attribute header): the same
/// attributes, ACL, and refusals as the parser on byte offsets they replaced (kept below as ``LegacyAppleDouble``), for
/// files `copyfile` would write, every cut of them, and damaged copies.
@Suite(.diskLifetimes) struct AppleDoubleTests {
    /// What a parse gave: the blob and the ACL, or `nil`.
    struct Parsed: Equatable {
        var attributes: [UInt8]
        var accessControlList: [UInt8]
    }

    static func parsed(_ bytes: [UInt8], skippingQuarantine: Bool, keepsResourceFork: Bool) -> Parsed? {
        AppleDouble(bytes.span.bytes, skippingQuarantine: skippingQuarantine, keepsResourceFork: keepsResourceFork).map {
            Parsed(attributes: $0.attributes.bytes, accessControlList: $0.accessControlList)
        }
    }

    static func legacy(_ bytes: [UInt8], skippingQuarantine: Bool, keepsResourceFork: Bool) -> Parsed? {
        LegacyAppleDouble(bytes, skippingQuarantine: skippingQuarantine, keepsResourceFork: keepsResourceFork).map {
            Parsed(attributes: $0.attributes.bytes, accessControlList: $0.accessControlList)
        }
    }

    /// The targets AppleDouble names give, by bytes and as strings alike: `__MACOSX` dropped only as the first
    /// component, combining marks part of the name (by bytes, never characters).
    @Test(arguments: [
        ("._a", "a"), ("a/._b", "a/b"), ("__MACOSX/._a", "a"), ("__MACOSX/x/._b", "x/b"), ("__MACOSX", nil),
        ("__MACOSXy/._a", "__MACOSXy/a"), ("x/__MACOSX/._a", "x/__MACOSX/a"), ("._", nil), ("a/._", nil), ("a/b", nil),
        (".a", nil), ("a/.b", nil), ("/._a", "a"), ("__MACOSX//._a", "a"), ("__MACOS/._a", "__MACOS/a"),
        ("d/e/f/._name.txt", "d/e/f/name.txt"), ("", nil), ("a/._\u{301}x", "a/\u{301}x"), ("._\u{301}", "\u{301}"),
        ("__MACOSX/\u{301}d/._a", "\u{301}d/a"),
    ] as [(String, String?)])
    func targets(_ path: String, _ expected: String?) {
        let bytes = Array(path.utf8)
        let byBytes = AppleDouble.target(ofBytes: bytes.span.bytes).map { parent, name in
            let name = String(decoding: bytes[name], as: UTF8.self)
            return parent.isEmpty ? name : String(decoding: bytes[parent], as: UTF8.self) + "/" + name
        }
        #expect(byBytes.map { Array($0.utf8) } == expected.map { Array($0.utf8) }, "\(path)")
        #expect(AppleDouble.target(of: path).map { Array($0.utf8) } == expected.map { Array($0.utf8) }, "\(path)")
    }

    /// Both parsers, every combination of options.
    static func expectSame(_ bytes: [UInt8], _ label: String) {
        for skipping in [false, true] {
            for keeps in [false, true] {
                let new = parsed(bytes, skippingQuarantine: skipping, keepsResourceFork: keeps)
                let old = legacy(bytes, skippingQuarantine: skipping, keepsResourceFork: keeps)
                #expect(new == old, "\(label), skipping \(skipping), keeps \(keeps)")
            }
        }
    }

    static let acl = Array("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n".utf8) + [0]

    /// Files as `copyfile` writes them, and the variations the parsers branch on.
    static var samples: [(String, [UInt8])] {
        let attributes: [(String, [UInt8])] = [
            ("com.example.note", Array("a note".utf8)), ("com.apple.provenance", [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]),
            ("com.apple.quarantine", Array("0081;5f000000;Safari;".utf8)), ("com.apple.acl.text", acl), ("com.example.empty", []),
            ("x", [0xFF]),
        ]
        var finderInfo = [UInt8](repeating: 0, count: 32)
        finderInfo.replaceSubrange(0..<8, with: Array("TEXTttxt".utf8))
        return [
            ("full", AppleDoubleFile(finderInfo: finderInfo, attributes: attributes, resourceFork: Array(repeating: 7, count: 300)).bytes),
            ("zero Finder info", AppleDoubleFile(finderInfo: [UInt8](repeating: 0, count: 32), attributes: attributes).bytes),
            ("no attributes", AppleDoubleFile(finderInfo: finderInfo, attributes: nil, resourceFork: [1, 2, 3]).bytes),
            ("no header room", AppleDoubleFile(finderInfo: finderInfo, attributes: [], resourceFork: []).bytes),
            ("names without NULs", AppleDoubleFile(finderInfo: finderInfo, attributes: attributes, nameNULs: false).bytes),
            ("unpadded", AppleDoubleFile(finderInfo: finderInfo, attributes: attributes, padsNames: false).bytes),
            ("fork first", AppleDoubleFile(finderInfo: finderInfo, attributes: attributes, resourceFork: [9], forkFirst: true).bytes),
            ("gap of 1", AppleDoubleFile(finderInfo: finderInfo, attributes: attributes, resourceFork: [5, 6], gap: 1).bytes),
            ("gap of 2, unpadded", AppleDoubleFile(finderInfo: finderInfo, attributes: attributes, padsNames: false, gap: 2).bytes),
            ("short Finder info", AppleDoubleFile(finderInfo: Array(finderInfo[0..<20]), attributes: nil, resourceFork: [4]).bytes),
            ("AppleSingle", AppleDoubleFile(finderInfo: finderInfo, attributes: attributes, magic: 0x0005_1600).bytes),
            ("version 1", AppleDoubleFile(finderInfo: finderInfo, attributes: attributes, version: 0x0001_0000).bytes),
            ("version 3", AppleDoubleFile(finderInfo: finderInfo, attributes: attributes, version: 0x0003_0000).bytes),
        ]
    }

    @Test func samplesParseAsBefore() throws {
        for (label, bytes) in Self.samples {
            Self.expectSame(bytes, label)
        }
        // The full sample's attributes, as the Planner gets them.
        let full = try #require(Self.parsed(Self.samples[0].1, skippingQuarantine: true, keepsResourceFork: true))
        var names: [String] = []
        try ExtendedAttributeBlob.forEach(in: full.attributes.span.bytes) { name, _ throws(BytesError) in names.append(String(decoding: name, as: UTF8.self)) }
        #expect(names == ["com.apple.FinderInfo", "com.example.note", "com.example.empty", "x", "com.apple.ResourceFork"])
        #expect(!full.accessControlList.isEmpty == TestDisk.current.has(.accessControlLists))
        let doubleFile = Self.samples[0].1, singleFile = try #require(Self.samples.first { $0.0 == "AppleSingle" }).1
        let double = AppleDouble.hasMagic(doubleFile.span.bytes)
        let single = AppleDouble.hasMagic(singleFile.span.bytes)
        let either = AppleSingleHeader.hasMagic(singleFile.span.bytes)
        #expect(double && !single && either)
    }

    /// Every cut of every sample: refused, or what the parser on offsets made of it.
    @Test func everyCut() {
        for (label, bytes) in Self.samples {
            for cut in 0..<bytes.count {
                Self.expectSame(Array(bytes[..<cut]), "\(label) cut at \(cut)")
            }
        }
    }

    /// Bytes changed at random, weighted to the header, the entry table, and the attribute header and entries.
    @Test func damagedCopies() {
        var generator = SplitMix64(seed: 0xAD0B)
        let samples = Self.samples
        for round in 0..<4000 {
            let (label, original) = samples[round % samples.count]
            var bytes = original
            for _ in 0...(generator.next() % 3) {
                let limit = generator.next() % 4 == 0 ? bytes.count : min(bytes.count, 26 + 24 + 34 + 36 + 64)
                let index = Int(generator.next() % UInt64(limit))
                bytes[index] = generator.next() % 2 == 0 ? UInt8(truncatingIfNeeded: generator.next()) : bytes[index] ^ (1 << (generator.next() % 8))
            }
            Self.expectSame(bytes, "\(label), round \(round)")
        }
    }
}

/// `ExtendedAttributeBlob`'s reading API against a walk by hand.
@Suite(.diskLifetimes) struct ExtendedAttributeBlobTests {
    static var sample: ExtendedAttributeBlob {
        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.apple.FinderInfo", value: [UInt8](repeating: 1, count: 32).span.bytes)
        blob.append(name: "", value: [UInt8]([2]).span.bytes)
        blob.append(name: "com.example.empty", value: [UInt8]().span.bytes)
        blob.append(name: "com.apple.ResourceFork", value: [UInt8]([3, 4, 5]).span.bytes)
        return blob
    }

    /// Each entry by hand: `nil` once one is malformed (a size under 4 or past the end, no NUL).
    static func walk(_ blob: [UInt8]) -> (entries: [(name: [UInt8], value: [UInt8])], malformed: Bool) {
        var entries: [(name: [UInt8], value: [UInt8])] = []
        var index = 0
        while index < blob.count {
            guard index + 4 <= blob.count else { return (entries, true) }
            let size = Int(blob[index]) | Int(blob[index + 1]) << 8 | Int(blob[index + 2]) << 16 | Int(blob[index + 3]) << 24
            guard size >= 4, size <= blob.count - index, let nul = blob[(index + 4)..<(index + size)].firstIndex(of: 0) else { return (entries, true) }
            entries.append((Array(blob[(index + 4)..<nul]), Array(blob[(nul + 1)..<(index + size)])))
            index += size
        }
        return (entries, false)
    }

    @Test func forEachAndContains() throws {
        let blob = Self.sample
        var names: [[UInt8]] = []
        var values: [[UInt8]] = []
        try blob.forEach { name, value throws(BytesError) in
            names.append([UInt8](copying: name))
            values.append([UInt8](copying: value))
        }
        #expect(names == ["com.apple.FinderInfo", "", "com.example.empty", "com.apple.ResourceFork"].map { Array($0.utf8) })
        #expect(values == [[UInt8](repeating: 1, count: 32), [2], [], [3, 4, 5]])
        #expect(blob.contains(name: "com.apple.ResourceFork"))
        #expect(blob.contains(name: "com.example.empty"))
        #expect(!blob.contains(name: "com.apple"))
        #expect(!blob.contains(name: "com.apple.ResourceForks"))
        #expect(!ExtendedAttributeBlob().contains(name: ""))
    }

    /// Every cut and some damage: the names before what's malformed, then an error (or `false` from `contains`).
    @Test func malformedBlobs() {
        let original = Self.sample.bytes
        var generator = SplitMix64(seed: 0xB10B)
        var inputs = (0...original.count).map { Array(original[..<$0]) }
        for _ in 0..<2000 {
            var bytes = original
            let index = Int(generator.next() % UInt64(bytes.count))
            bytes[index] = UInt8(truncatingIfNeeded: generator.next())
            inputs.append(bytes)
        }
        for bytes in inputs {
            let expected = Self.walk(bytes)
            var names: [[UInt8]] = []
            var threw = false
            do throws(BytesError) {
                try ExtendedAttributeBlob.forEach(in: bytes.span.bytes) { name, _ throws(BytesError) in names.append([UInt8](copying: name)) }
            } catch {
                threw = true
            }
            #expect(names == expected.entries.map(\.name), "\(bytes)")
            #expect(threw == expected.malformed, "\(bytes)")
            let hasFork = expected.entries.contains { $0.name == Array("com.apple.ResourceFork".utf8) }
            let contains = ExtendedAttributeBlob.contains(name: "com.apple.ResourceFork", in: bytes.span.bytes)
            #expect(contains == hasFork, "\(bytes)")
        }
    }
}

/// The metadata walks on `forEachRecord`, through a whole extraction: an `XAT` blob cut inside an attribute fails the
/// extraction, and one cut between attributes sets those before the cut; an ACL blob cut or with an unknown kind fails.
@Suite(.diskLifetimes) struct MetadataBlobTests {
    static func extract(xattrs: [UInt8] = [], acl: [UInt8] = [], in directory: TemporaryDirectory, _ name: String) async -> Bool {
        do {
            let destination = try Destination(directory.filePath(name))
            defer { destination.close() }
            let source = ArraySource([[1]])
            _ = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                let file = try await planFile(&planner, "f", index: 0, size: 1, attachments: true)
                if !xattrs.isEmpty { try planner.addExtendedAttributes(xattrs.span.bytes, to: file) }
                if !acl.isEmpty { try planner.addAccessControlList(acl.span.bytes, to: file) }
            }
            return true
        } catch {
            return false
        }
    }

    @Test func extendedAttributesCutAnywhere() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.example.a", value: [UInt8]([1, 2]).span.bytes)
        blob.append(name: "", value: [UInt8]([3]).span.bytes)
        blob.append(name: "com.example.b", value: [UInt8]().span.bytes)
        let bytes = blob.bytes
        // Each attribute's end: 4 + the name and its NUL + the value.
        let first = 4 + 14 + 2, second = first + 4 + 1 + 1
        let ends: [Int] = [first, second, bytes.count]
        for cut in 1...bytes.count {
            let succeeded = await Self.extract(xattrs: Array(bytes[..<cut]), in: directory, "x\(cut)")
            #expect(succeeded == ends.contains(cut), "cut at \(cut)")
            guard succeeded else { continue }
            let attributes = extendedAttributes(of: directory.path("x\(cut)/f"))
            #expect(attributes["com.example.a"] == kept([1, 2], .extendedAttributes))
            #expect(attributes["com.example.b"] == (cut == bytes.count ? kept([], .extendedAttributes) : nil))
        }
    }

    @Test(.needs(.accessControlLists)) func accessControlListsCutOrUnknown() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let text = Array("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n".utf8)
        let parsed = AccessControlListBlob(text: text.span.bytes)
        let blob = try #require(parsed).bytes
        #expect(await Self.extract(acl: blob, in: directory, "whole"))
        #expect(accessControlListText(of: directory.path("whole/f")) != nil)
        for cut in 1..<blob.count {
            #expect(await !Self.extract(acl: Array(blob[..<cut]), in: directory, "a\(cut)"), "cut at \(cut)")
        }
        // An unknown entry kind (byte 4) or qualifier kind (byte 21).
        for (offset, value) in [(4, UInt8(0x58)), (21, 0x58)] {
            var damaged = blob
            damaged[offset] = value
            #expect(await !Self.extract(acl: damaged, in: directory, "k\(offset)"), "byte \(offset)")
        }
    }
}

/// `decmpfs`' header as a record.
@Suite(.diskLifetimes) struct DecmpfsHeaderTests {
    @Test func readsAndChecksTheMagic() throws {
        let bytes: [UInt8] = Array("fpmc".utf8) + [8, 0, 0, 0] + [0x34, 0x12, 0, 0, 1, 0, 0, 0]
        var reader = AlignedBytesReader(bytes.span.bytes)
        let header = try reader.read(DecmpfsHeader.self)
        #expect(header.type == 8)
        #expect(header.size == 0x1_0000_1234)
        var wrong = bytes
        wrong[0] = 0x67
        var other = AlignedBytesReader(wrong.span.bytes)
        #expect(throws: BytesError.mismatch) { _ = try other.read(DecmpfsHeader.self) }
    }
}

// MARK: - Builders and the parser on offsets

/// An AppleDouble file as `copyfile` writes it: the header, the Finder info entry (32 bytes, 2 of padding, the attribute
/// header and attributes), and a resource fork entry.
struct AppleDoubleFile {
    var finderInfo: [UInt8]
    /// `nil`: no attribute header.
    var attributes: [(String, [UInt8])]?
    var resourceFork: [UInt8]?
    var nameNULs = true
    var padsNames = true
    var forkFirst = false
    /// Bytes between the entry table and the Finder info (so the attribute header can start off a multiple of 4).
    var gap = 0
    var magic: UInt32 = 0x0005_1607
    var version: UInt32 = 0x0002_0000

    static func word(_ value: Int) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    static func half(_ value: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)] }

    var bytes: [UInt8] {
        let entryCount = resourceFork == nil ? 1 : 2
        let finderStart = 26 + 12 * entryCount + gap
        // The Finder info entry's body: the info, padding, and the attribute header with its entries; values after.
        var body = finderInfo + [0, 0]
        if let attributes {
            let headerStart = finderStart + body.count
            var entries: [UInt8] = []
            var entryLengths: [Int] = []
            for (name, _) in attributes {
                let nameBytes = Array(name.utf8) + (nameNULs ? [0] : [])
                var entry = Self.word(0) + Self.word(0) + Self.half(0) + [UInt8(nameBytes.count)] + nameBytes
                if padsNames {
                    while (headerStart + 36 + entries.count + entry.count) % 4 != 0 {
                        entry.append(0)
                    }
                }
                entryLengths.append(entry.count)
                entries += entry
            }
            var valueOffset = headerStart + 36 + entries.count
            var position = 0
            for (index, (_, value)) in attributes.enumerated() {
                entries.replaceSubrange(position..<(position + 8), with: Self.word(valueOffset) + Self.word(value.count))
                valueOffset += value.count
                position += entryLengths[index]
            }
            let values = attributes.flatMap(\.1)
            let total = headerStart + 36 + entries.count + values.count
            body += Array("ATTR".utf8) + Self.word(0) + Self.word(total) + Self.word(headerStart + 36 + entries.count) + Self.word(values.count)
            body += [UInt8](repeating: 0, count: 12) + Self.half(0) + Self.half(attributes.count)
            body += entries + values
        }
        let forkStart = finderStart + body.count
        var table: [[UInt8]] = [Self.word(9) + Self.word(finderStart) + Self.word(body.count)]
        if let resourceFork { table.append(Self.word(2) + Self.word(forkStart) + Self.word(resourceFork.count)) }
        if forkFirst { table.reverse() }
        return Self.word(Int(magic)) + Self.word(Int(version)) + [UInt8](repeating: 0, count: 16) + Self.half(entryCount) + table.flatMap(\.self)
            + [UInt8](repeating: 0xEE, count: gap) + body
            + (resourceFork ?? [])
    }
}

/// The parser on byte offsets that the records replaced (Disk, 2026-12-05), for the differential tests.
struct LegacyAppleDouble {
    var attributes = ExtendedAttributeBlob()
    var accessControlList: [UInt8] = []

    init?(_ bytes: [UInt8], skippingQuarantine: Bool, keepsResourceFork: Bool) {
        func word(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 4 <= bytes.count else { return nil }
            return Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
        }
        func half(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 2 <= bytes.count else { return nil }
            return Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
        }
        guard word(0) == 0x0005_1607, word(4) == 0x0002_0000, let count = half(24) else { return nil }
        for index in 0..<count {
            let record = 26 + index * 12
            guard let id = word(record), let offset = word(record + 4), let length = word(record + 8), offset <= bytes.count, length <= bytes.count - offset else { return nil }
            switch id {
            case 9:
                guard length >= 32 else { continue }
                if bytes[offset..<offset + 32].contains(where: { $0 != 0 }) {
                    attributes.append(name: "com.apple.FinderInfo", value: bytes.span.bytes.extracting(offset..<offset + 32))
                }
                guard !readAttributes(bytes, header: offset + 34, skippingQuarantine: skippingQuarantine) else { continue }
                return nil
            case 2:
                if length > 0, keepsResourceFork {
                    attributes.append(name: "com.apple.ResourceFork", value: bytes.span.bytes.extracting(offset..<offset + length))
                }
            default:
                continue
            }
        }
    }

    private mutating func readAttributes(_ bytes: [UInt8], header: Int, skippingQuarantine: Bool) -> Bool {
        guard header + 36 <= bytes.count, bytes[header..<header + 4].elementsEqual("ATTR".utf8) else { return true }
        let count = Int(bytes[header + 34]) << 8 | Int(bytes[header + 35])
        var entry = header + 36
        for _ in 0..<count {
            guard entry + 11 <= bytes.count else { return false }
            let offset = Int(bytes[entry]) << 24 | Int(bytes[entry + 1]) << 16 | Int(bytes[entry + 2]) << 8 | Int(bytes[entry + 3])
            let length = Int(bytes[entry + 4]) << 24 | Int(bytes[entry + 5]) << 16 | Int(bytes[entry + 6]) << 8 | Int(bytes[entry + 7])
            let nameLength = Int(bytes[entry + 10])
            guard nameLength > 0, entry + 11 + nameLength <= bytes.count, offset <= bytes.count, length <= bytes.count - offset else { return false }
            let nameEnd = bytes[entry + 11 + nameLength - 1] == 0 ? entry + 11 + nameLength - 1 : entry + 11 + nameLength
            let nameBytes = bytes[entry + 11..<nameEnd]
            if nameBytes.elementsEqual("com.apple.provenance".utf8) || (skippingQuarantine && nameBytes.elementsEqual("com.apple.quarantine".utf8)) {
                entry = (entry + 11 + nameLength + 3) & ~3
                continue
            }
            let name = String(decoding: nameBytes, as: UTF8.self)
            let value = bytes.span.bytes.extracting(offset..<offset + length)
            if name == "com.apple.acl.text" {
                let text = length > 0 && bytes[offset + length - 1] == 0 ? value.extracting(0..<length - 1) : value
                if let blob = AccessControlListBlob(text: text) { accessControlList = blob.bytes }
            } else {
                attributes.append(name: name, value: value)
            }
            entry = (entry + 11 + nameLength + 3) & ~3
        }
        return true
    }
}
