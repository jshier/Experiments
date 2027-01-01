import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// What formats take from Disk before and after an extraction: names and Finder information of classic Mac files, Windows programs with
/// archives in them, selections, and what a volume fell short of, in words.
@Suite struct ArchiveHelpersTests {
    // MARK: Classic Mac names

    static func macRoman(_ bytes: [UInt8]) -> String? { MacNames.macRoman(bytes.span.bytes) }

    /// Every Mac Roman character as Foundation reads it, in the form Mac volumes keep.
    @Test(.appleReference("Foundation's Mac Roman")) func everyMacRomanCharacter() throws {
        for byte in UInt8(1)...255 where byte != UInt8(ascii: "/") && byte != UInt8(ascii: ".") {
            let expected = try #require(String(bytes: [byte], encoding: .macOSRoman)).decomposedStringWithCanonicalMapping
            #expect(Self.macRoman([byte]).map { Array($0.utf8) } == Array(expected.utf8), "\(byte)")
        }
    }

    /// Any stored name is one component of a path, and never one that leads elsewhere.
    @Test func macNamesAreOneComponent() {
        #expect(Self.macRoman(Array("a/b".utf8)) == "a:b" && Self.macRoman(Array("../x".utf8)) == "..:x")
        #expect(Self.macRoman(Array("cut\0here".utf8)) == "cut")
        for nothing in ["", ".", "..", "\0name"] {
            #expect(Self.macRoman(Array(nothing.utf8)) == nil, "\(nothing.debugDescription)")
            var path = Array("folder/".utf8)
            let isAdded = MacNames.appendUTF8(Array(nothing.utf8).span.bytes, to: &path)
            #expect(!isAdded && path == Array("folder/".utf8), "\(nothing.debugDescription)")
        }
        // As long as a name may be, and no character halved: 127 of `é` in two bytes, 85 decomposed in three.
        var path = Array("folder/".utf8)
        let isAdded = MacNames.appendUTF8(Array(String(repeating: "é", count: 200).utf8).span.bytes, to: &path)
        #expect(isAdded && String(decoding: path, as: UTF8.self) == "folder/" + String(repeating: "é", count: 127))
        #expect(Self.macRoman([UInt8](repeating: 0x8E, count: 200))?.utf8.count == 255)
        #expect(MacNames.component([UInt8](repeating: 0x61, count: 300))?.utf8.count == 255)
    }

    @Test(arguments: [
        ("../../etc/passwd", "passwd"), ("/tmp/a", "a"), ("a/b/", "b"), ("plain", "plain"), ("x\0/y", "x"), ("..", nil), ("/", nil), ("", nil), ("a/..", nil),
    ] as [(String, String?)])
    func lastComponents(_ stored: String, _ expected: String?) {
        #expect(MacNames.lastComponent(Array(stored.utf8).span.bytes) == expected)
    }

    @Test func fallbackNames() {
        #expect(MacNames.fallback(archiveName: "notes.hqx") == "notes" && MacNames.fallback(archiveName: "notes") == "notes")
        #expect(MacNames.fallback(archiveName: ".hqx") == ".hqx" && MacNames.fallback(archiveName: "..x") == "Untitled")
        #expect(MacNames.fallback(archiveName: "") == "Untitled")
    }

    // MARK: Finder information

    @Test func finderInfoReadsBackAsItWasStored() {
        let stored = (0..<32).map { UInt8($0 * 7 + 1) }
        let info = FinderInfo(stored.span.bytes)
        let bytes = info.bytes
        #expect((0..<32).map { bytes[$0] } == stored)
        #expect(info == FinderInfo(stored.span.bytes) && info.hashValue == FinderInfo(stored.span.bytes).hashValue && !info.isZero)
        // Each field where the system looks for it.
        #expect(info.type.rawValue == 0x0108_0F16 && info.creator.rawValue == 0x1D24_2B32 && info.flags == 0x3940)
        #expect(info.vertical == 0x474E && info.horizontal == 0x555C && info.folder == 0x636A && info.extendedInfo[0] == stored[16])
        // Any one byte makes a difference, and none of them is nothing.
        for index in 0..<32 {
            var one = [UInt8](repeating: 0, count: 32)
            one[index] = 1
            #expect(!FinderInfo(one.span.bytes).isZero && FinderInfo(one.span.bytes) != FinderInfo(), "\(index)")
        }
        #expect(FinderInfo().isZero && FinderInfo(RawSpan()) == FinderInfo())
        // Cut short: zeros for the rest.
        let type = FinderInfo(Array("TEXT".utf8).span.bytes)
        #expect(type == FinderInfo(type: FourCharacterCode(rawValue: 0x5445_5854), creator: FourCharacterCode(rawValue: 0), flags: 0))
        #expect("\(type.type)" == "TEXT" && "\(FourCharacterCode(rawValue: 0x4100_FF20))" == "A\\u{0}\\u{ff} ")
    }

    // MARK: Windows programs

    /// A program of two sections, `.text` and `.rsrc` with one raw resource named `name`, and `overlay` after them.
    static func program(resource: [UInt8], named name: String, overlay: [UInt8], is64Bit: Bool) -> (bytes: [UInt8], resource: Range<Int>) {
        func le(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let optionalSize = is64Bit ? 240 : 224, directories = is64Bit ? 112 : 96
        // The resource section: three directories of one entry each (raw data, the name, a language), the name, the data's entry, the data.
        func directory(_ named: Int, _ identifier: Int, _ target: Int) -> [UInt8] {
            [UInt8](repeating: 0, count: 12) + le(named, 2) + le(1 - named, 2) + le(identifier, 4) + le(target, 4)
        }
        let nameAt = 72, dataEntryAt = 72 + 2 + 2 * name.utf8.count, address = 0x3000
        var resources = directory(0, 10, 0x8000_0000 | 24) + directory(1, 0x8000_0000 | nameAt, 0x8000_0000 | 48) + directory(0, 1_033, dataEntryAt)
        resources += le(name.utf8.count, 2) + name.utf8.flatMap { [$0, 0] }
        resources += le(address + dataEntryAt + 16, 4) + le(resource.count, 4) + [UInt8](repeating: 0, count: 8) + resource

        var bytes = Array("MZ".utf8) + [UInt8](repeating: 0, count: 0x3A) + le(0x80, 4)
        bytes += [UInt8](repeating: 0, count: 0x80 - bytes.count)
        bytes += Array("PE\0\0".utf8) + le(0x14C, 2) + le(2, 2) + [UInt8](repeating: 0, count: 12) + le(optionalSize, 2) + le(0, 2)
        var optional = le(is64Bit ? 0x20B : 0x10B, 2) + [UInt8](repeating: 0, count: optionalSize - 2)
        optional.replaceSubrange((directories + 16)..<(directories + 20), with: le(address, 4))
        bytes += optional
        let textAt = 0x400, resourcesAt = 0x600
        for (address, count, offset) in [(0x1000, 0x200, textAt), (address, resources.count, resourcesAt)] {
            bytes += [UInt8](repeating: 0x2E, count: 8) + le(count, 4) + le(address, 4) + le(count, 4) + le(offset, 4) + [UInt8](repeating: 0, count: 16)
        }
        bytes += [UInt8](repeating: 0, count: resourcesAt - bytes.count) + resources
        let start = resourcesAt + dataEntryAt + 16
        return (bytes + overlay, start..<(start + resource.count))
    }

    /// What's hidden in a program is found, after its sections or in a resource of any case; what isn't there isn't.
    @Test(arguments: [false, true]) func programsWithArchivesInThem(_ is64Bit: Bool) {
        let (bytes, resource) = Self.program(resource: Array("MSCF cabinet".utf8), named: "Cabinet", overlay: Array("Rar!".utf8), is64Bit: is64Bit)
        guard let program = PortableExecutable(bytes.span.bytes) else {
            Issue.record("not a program")
            return
        }
        #expect(program.overlayStart == bytes.count - 4)
        #expect(program.rawDataResource(named: "CABINET") == resource && Array(bytes[resource]) == Array("MSCF cabinet".utf8))
        #expect(program.rawDataResource(named: "CABINETS") == nil && program.rawDataResource(named: "OTHERS1") == nil)
        // Nothing after the sections: no overlay.
        let bare = Array(bytes.dropLast(4))
        if let program = PortableExecutable(bare.span.bytes) { #expect(program.overlayStart == nil) } else { Issue.record("not a program") }
    }

    /// Cut anywhere, or with any byte of its headers changed, it's read within its bounds: what doesn't fit isn't there.
    @Test func damagedPrograms() {
        let (bytes, _) = Self.program(resource: Array("MSCF".utf8), named: "CABINET", overlay: [1, 2, 3, 4], is64Bit: false)
        func check(_ bytes: [UInt8], _ what: String) {
            guard let program = PortableExecutable(bytes.span.bytes) else { return }
            if let start = program.overlayStart { #expect(start > 0 && start < bytes.count, "\(what)") }
            if let resource = program.rawDataResource(named: "CABINET") { #expect(resource.lowerBound >= 0 && resource.upperBound <= bytes.count, "\(what)") }
        }
        for count in bytes.indices {
            check(Array(bytes[..<count]), "\(count) bytes")
        }
        for index in Array(0..<0x200) + Array(0x600..<bytes.count) {
            for value in [UInt8(0), 0x7F, 0x80, 0xFF] {
                var changed = bytes
                changed[index] = value
                check(changed, "byte \(index) as \(value)")
            }
        }
        for other in [[], Array("MZ".utf8), [UInt8](repeating: 0, count: 1_000)] {
            if PortableExecutable(other.span.bytes) != nil { Issue.record("\(other.count) bytes that are no program") }
        }
    }

    // MARK: Selections

    /// What a format asks a selection, for entries in it, needed by it, in both, neither, and past the archive's end.
    @Test func selections() {
        let subset = EntrySubset(selected: [3, 70, 3, 31], sources: [5, 70, 200, 5])
        #expect(subset.selectedCount == 3 && subset.sourceCount == 2 && subset.lastNeeded == 200 && !subset.isEmpty)
        for index in [-1, 0, 3, 4, 5, 31, 32, 70, 199, 200, 201, 100_000] {
            let expected: EntrySubset.Membership = [3, 31, 70].contains(index) ? .selected : [5, 200].contains(index) ? .source : .none
            #expect(subset.membership(of: index) == expected && subset.isNeeded(index) == (expected != .none), "\(index)")
        }
        let nothing = EntrySubset(selected: [])
        #expect(nothing.isEmpty && nothing.lastNeeded == -1 && !nothing.isNeeded(0))
    }

    // MARK: Parts

    /// Which part of a set that ends early was cut short: one smaller than another, but for the last, which may be; then the last; or none.
    @Test(arguments: [([100, 100, 40], 2, nil), ([100, 40, 100], 1, 1), ([100, 100], nil, nil), ([40, 100, 40], 0, 0), ([100], nil, nil)] as [([Int], Int?, Int?)])
    func partsCutShort(_ sizes: [Int], _ cut: Int?, _ short: Int?) {
        let paths = sizes.indices.map { FilePath("/set/a.7z.00\($0 + 1)") }
        let parts = SplitParts(paths: paths, sizes: sizes, wholePath: FilePath("/set/a.7z"))
        #expect(parts.cutPart == cut.map { paths[$0] } && parts.shortPart == short.map { paths[$0] })
        #expect(parts.count == sizes.reduce(0, +))
        // An error that may be that part's fault names it.
        #expect(parts.explaining("the header").contains(cut.map { paths[$0].string } ?? "the header"))
        #expect(parts.prefix(1) == SplitParts(paths: [paths[0]], sizes: [sizes[0]], wholePath: parts.wholePath))
    }

    @Test func neighbouringParts() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for name in ["a.001", "a.002", "report.2024", "b.0999", "b.1000"] {
            try Data([1]).write(to: directory.path(name))
        }
        for (name, hasNeighbour) in [("a.001", true), ("a.002", true), ("report.2024", false), ("b.0999", true)] {
            #expect(try #require(NumberedParts(fileName: name)).hasNeighbour(beside: directory.filePath(name)) == hasNeighbour, "\(name)")
        }
    }

    // MARK: Shortfalls

    /// A sentence for each thing a volume couldn't keep, with its count, and none for the rest.
    @Test func shortfallsInWords() {
        let fields: [(WritableKeyPath<VolumeShortfalls, Int>, String)] = [
            (\.unquarantinedItems, "quarantined"), (\.copiedHardLinks, "cop"), (\.unsupportedItems, "special file"), (\.itemsWithoutFlags, "flags"),
            (\.filesWithoutResourceForks, "resource fork"), (\.itemsWithoutExtendedAttributes, "extended attributes"), (\.itemsWithoutAccessControlLists, "ACL"),
        ]
        #expect(VolumeShortfalls().notes == [] && VolumeShortfalls().isEmpty)
        var all = VolumeShortfalls()
        for (number, (field, word)) in fields.enumerated() {
            var one = VolumeShortfalls()
            one[keyPath: field] = 1
            #expect(one.notes.count == 1 && one.notes[0].hasPrefix("1 ") && one.notes[0].contains(word) && !one.isEmpty, "\(one.notes)")
            one[keyPath: field] = 12
            #expect(one.notes.count == 1 && one.notes[0].hasPrefix("12 ") && one.notes[0].contains(word), "\(one.notes)")
            all[keyPath: field] = number + 2
            // One extraction's, of a destination that has had others.
            #expect((all - all).isEmpty)
        }
        #expect(all.notes.count == fields.count)
        var later = all
        later.copiedHardLinks += 3
        #expect(later - all == VolumeShortfalls(copiedHardLinks: 3))
    }

    // MARK: Attributes by descriptor

    @Test(.needs(.extendedAttributes)) func attributesOfAnOpenFile() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = directory.path("file").path(percentEncoded: false)
        try Data([1]).write(to: directory.path("file"))
        let descriptor = open(path, O_RDWR)
        defer { close(descriptor) }
        let name = "com.example.open"
        #expect(ExtendedAttributes.value(name, of: descriptor) == nil)
        for value in [[], [1, 2, 3], [UInt8](repeating: 7, count: 20_000)] as [[UInt8]] {
            #expect(throws: Never.self) { try ExtendedAttributes.set(name, to: value, on: descriptor) }
            #expect(ExtendedAttributes.value(name, of: descriptor) == value && extendedAttribute(name, of: path) == value)
        }
        #expect(throws: Never.self) { try ExtendedAttributes.remove(name, fromItemAt: path) }
        #expect(ExtendedAttributes.value(name, of: descriptor) == nil)
        #expect(throws: (any Error).self) { try ExtendedAttributes.remove(name, fromItemAt: path) }
        #expect(throws: (any Error).self) { try ExtendedAttributes.set(name, to: [1], on: -1) }
    }
}
