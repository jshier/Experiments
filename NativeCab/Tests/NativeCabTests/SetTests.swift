import Bytes
import BytesTesting
import BytesTestSupport
import CabinetTestArchives
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeCab
import Testing

/// Sets of cabinets, and cabinets in programs.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(1))) struct SetTests {
    static let data = [Samples.data(260_000, seed: 3), Samples.data(90000, seed: 4)]
    static let names = ["set1.cab", "set2.cab", "set3.cab", "set4.cab"]

    static func cabinet(_ first: TestCabinet.Folder) -> TestCabinet {
        TestCabinet(folders: [first, .msZip(data[1])], files: [
            .init("a", size: 50000), .init("b", offset: 50000, size: 1000), .init("c", offset: 51000, size: 160_000),
            .init("d", offset: 211_000, size: 49000), .init("e", folder: 1, size: 90000),
        ])
    }

    /// A block over three cabinets (the second holding nothing else), and a folder that goes on at a block's start.
    static let cuts = [TestCabinet.Cut(block: 2, byte: 333), .init(block: 2, byte: 5000), .init(folder: 1, block: 1)]

    @Test func fromEachMember() async throws {
        for folder in [TestCabinet.Folder.lzx(Self.data[0], windowBits: 17), .stored(Self.data[0]), .quantum(Self.data[0], windowBits: 12)] {
            let cabinet = Self.cabinet(folder), place = try Workplace()
            defer { place.remove() }
            for (name, bytes) in zip(Self.names, cabinet.set(cuts: Self.cuts, names: Self.names)) {
                try place.write(bytes, as: name)
            }
            for name in Self.names {
                let archive = try CabinetArchive(path: place.path(name))
                #expect(archive.cabinetCount == 4 && archive.folderCount == 2 && archive.problems.isEmpty)
                try await place.check(place.path(name), files: cabinet.files, data: Self.data)
            }
        }
    }

    /// A block split at any byte.
    @Test func everyCut() async throws {
        let data = Samples.data(40000, seed: 9)
        let cabinet = TestCabinet(.msZip(data), files: [("a", 100), ("b", 39900)])
        let place = try Workplace()
        defer { place.remove() }
        for block in 0..<2 {
            let count = cabinet.folders[0].blocks[block].packed.count
            for byte in [0, 1, 2, 3, 4, 5, count / 2, count - 1] where block > 0 || byte > 0 {
                for (name, bytes) in zip(["1.cab", "2.cab"], cabinet.set(cuts: [.init(block: block, byte: byte)], names: ["1.cab", "2.cab"])) {
                    try place.write(bytes, as: name)
                }
                let archive = try CabinetArchive(path: place.path("2.cab"))
                #expect(try await archive.verify().isEmpty)
                #expect(try Workplace.contents(archive, [0, 1]) == [0: Array(data[..<100]), 1: Array(data[100...])], "\(block), \(byte)")
            }
        }
    }

    /// With a cabinet missing, or there but damaged or another's, what lies wholly in the others is extracted, and the rest is
    /// said: nothing is joined over the gap.
    @Test func incomplete() async throws {
        let cabinet = Self.cabinet(.lzx(Self.data[0], windowBits: 17))
        let set = cabinet.set(cuts: Self.cuts, names: Self.names)
        var other = cabinet
        other.setID = 9
        let replacements: [([UInt8]?, String?)] = [
            (nil, nil), (set[2], "It has another place in the set."), (other.set(cuts: Self.cuts, names: Self.names)[1], "It belongs to another set."),
            ([1, 2, 3], "Not a cabinet (no MSCF signature)."), (Array(set[1][..<50]), "Cabinet is truncated while reading the header."),
            // Its header is right; the directory isn't.
            (Self.changed(set[1], at: 16, to: set[1].count + 1), "Cabinet is truncated while reading the files."),
            (Self.changed(set[1], at: 16, to: 40), "Invalid directory: the cabinet is damaged."),
        ]
        for (replacement, problem) in replacements {
            let place = try Workplace()
            defer { place.remove() }
            for (index, bytes) in set.enumerated() {
                guard let bytes = index == 1 ? replacement : bytes else { continue }
                try place.write(bytes, as: Self.names[index])
            }
            func error(_ entry: String) -> CabinetError {
                problem.map { .damagedCabinet("set2.cab", $0, entry) } ?? .missingCabinet("set2.cab", entry)
            }
            for (name, whole, partial) in [("set1.cab", ["a", "b"], ["c"]), ("set4.cab", ["e"], ["c", "d"])] {
                let (tree, failures) = try await place.extract(place.path(name))
                #expect(Set(tree.keys) == Set(whole))
                #expect(failures.map(\.error) == partial.map(error) + [error("")])
                #expect(failures.last?.entry == nil && failures.last?.path == "set2.cab")
                let archive = try CabinetArchive(path: place.path(name))
                #expect(archive.problems == [error("")])
                #expect(try await archive.verify().map(\.error) == partial.map(error) + [error("")])
            }
        }
    }

    /// Cabinets that read, name each other, and count up, but don't agree on the folder between them: nothing is joined over the one that
    /// has none of it. (An empty middle cabinet, and one with a folder of its own.)
    @Test func disagreeing() async throws {
        let cabinet = Self.cabinet(.stored(Self.data[0])), names = ["1.cab", "2.cab", "3.cab"]
        let set = cabinet.set(cuts: [.init(block: 2), .init(block: 4)], names: names)
        let own = TestCabinet(folders: [.stored([1]), .stored([2]), .stored([3])], files: (0..<3).map { .init("own\($0)", folder: $0, size: 1) })
        for middle in [
            own.set(cuts: [.init(folder: 1, block: 0), .init(folder: 1, block: 0)], names: names)[1],
            own.set(cuts: [.init(folder: 1, block: 0), .init(folder: 2, block: 0)], names: names)[1],
        ] {
            let place = try Workplace()
            defer { place.remove() }
            for (name, bytes) in zip(names, [set[0], middle, set[2]]) {
                try place.write(bytes, as: name)
            }
            for name in names {
                let (tree, failures) = try await place.extract(place.path(name))
                #expect(tree["a"]?.contents == Array(Self.data[0][..<50000]) && tree["e"]?.contents == Self.data[1])
                #expect(tree["c"] == nil && tree["d"] == nil)
                let named = failures.compactMap { failure in failure.entry.map { ($0.path, failure.error) } }
                #expect(Set(named.map(\.0)) == ["c", "d"])
                #expect(named.allSatisfy { if case .damagedCabinet("2.cab", _, _) = $0.1 { true } else { false } }, "\(failures)")
            }
        }
    }

    /// A field of 4 bytes changed.
    static func changed(_ bytes: [UInt8], at offset: Int, to value: Int) -> [UInt8] {
        var bytes = bytes
        for index in 0..<4 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
        }
        return bytes
    }

    /// A cabinet no file reaches into is said to be missing, or damaged, all the same; stopping at the first failure, that is thrown
    /// once everything there is has been written.
    @Test func unreachedCabinets() async throws {
        let data = [Samples.data(1000), Samples.data(1000, seed: 2)]
        let cabinet = TestCabinet(folders: data.map { .stored($0) }, files: [.init("a", size: 1000), .init("b", folder: 1, size: 1000)])
        let set = cabinet.set(cuts: [.init(folder: 1, block: 0)], names: ["1.cab", "2.cab"])
        for (second, expected) in [
            (nil, CabinetError.missingCabinet("2.cab", "")),
            (Self.changed(set[1], at: 16, to: 1 << 30), .damagedCabinet("2.cab", "Cabinet is truncated while reading the files.", "")),
            // It says it follows another.
            (cabinet.set(cuts: [.init(folder: 1, block: 0)], names: ["0.cab", "2.cab"])[1], .damagedCabinet("2.cab", "It doesn't name '1.cab' as its neighbour.", "")),
        ] as [([UInt8]?, CabinetError)] {
            let place = try Workplace()
            defer { place.remove() }
            try place.write(set[0], as: "1.cab")
            if let second { try place.write(second, as: "2.cab") }
            let (tree, failures) = try await place.extract(place.path("1.cab"))
            #expect(tree["a"]?.contents == data[0] && failures.map(\.error) == [expected])
            let archive = try CabinetArchive(path: place.path("1.cab"))
            await #expect(throws: expected) { try await archive.extract(to: place.path("stopping")) }
            #expect(try readTree(place.directory.url.appending(path: "stopping"), including: [.contents])["a"]?.contents == data[0])
        }
    }

    /// A file said to go on from a cabinet, or in one, that this one doesn't name: damage to it, not a missing cabinet.
    @Test func continuationsFromNowhere() async throws {
        let data = Samples.data(1000)
        for (field, error) in [
            (0xFFFD, "continuation from a cabinet it doesn't name of 'a'"), (0xFFFF, "continuation from a cabinet it doesn't name of 'a'"),
        ] {
            var cabinet = TestCabinet(.stored(data), files: [("a", 1000)])
            cabinet.files[0].folderField = field
            let place = try Workplace()
            defer { place.remove() }
            let (_, failures) = try await place.extract(place.write(cabinet.bytes()))
            #expect(failures.map(\.error) == [.invalidHeader(error)])
        }
        // One that should go on and doesn't is read as far as it goes: here, whole.
        var cabinet = TestCabinet(.stored(data), files: [("a", 1000), ("b", 0)])
        cabinet.files[0].folderField = 0xFFFE
        let place = try Workplace()
        defer { place.remove() }
        #expect(try await place.extract(place.write(cabinet.bytes())).failures.isEmpty)
        cabinet.files[0].size = 2000
        let (_, failures) = try await place.extract(place.write(cabinet.bytes()))
        #expect(failures.map(\.error) == [.invalidHeader("continuation in a cabinet it doesn't name of 'a'")])
    }

    /// Where the fields of a cabinet written here are: each one's place, its size, and what it is.
    static func fields(_ bytes: [UInt8]) -> [(name: String, at: Int, size: Int)] {
        func field(_ at: Int, _ count: Int) -> Int { (0..<count).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } }
        var fields: [(name: String, at: Int, size: Int)] = [
            ("signature", 0, 4), ("reserved1", 4, 4), ("cbCabinet", 8, 4), ("reserved2", 12, 4), ("coffFiles", 16, 4), ("reserved3", 20, 4),
            ("versionMinor", 24, 1), ("versionMajor", 25, 1), ("cFolders", 26, 2), ("cFiles", 28, 2), ("flags", 30, 2), ("setID", 32, 2), ("iCabinet", 34, 2),
        ]
        var at = 36
        for name in (field(30, 2) & 1 != 0 ? ["szCabinetPrev", "szDiskPrev"] : []) + (field(30, 2) & 2 != 0 ? ["szCabinetNext", "szDiskNext"] : []) {
            let count = bytes[at...].firstIndex(of: 0)! - at
            fields.append((name, at, min(count, 4)))
            at += count + 1
        }
        for _ in 0..<field(26, 2) {
            fields += [("coffCabStart", at, 4), ("cCFData", at + 4, 2), ("typeCompress", at + 6, 2)]
            var data = field(at, 4)
            for _ in 0..<field(at + 4, 2) {
                fields += [("csum", data, 4), ("cbData", data + 4, 2), ("cbUncomp", data + 6, 2), ("ab", data + 8, 4)]
                data += 8 + field(data + 4, 2)
            }
            at += 8
        }
        for _ in 0..<field(28, 2) {
            // What only this record says of its file: nothing else in the set could contradict it.
            let own = field(at + 8, 2) < 0xFFFD ? "own " : ""
            fields += [
                ("\(own)cbFile", at, 4), ("\(own)uoffFolderStart", at + 4, 4), ("\(own)iFolder", at + 8, 2), ("date", at + 10, 2), ("time", at + 12, 2),
                ("attribs", at + 14, 2), ("szName", at + 16, 1),
            ]
            at = bytes[(at + 16)...].firstIndex(of: 0)! + 1
        }
        return fields
    }

    /// Every field of every cabinet of a set of three changed, the set opened from each: every file is what it was, or said not to be
    /// (by opening, or by verification, as extraction says it).
    ///
    /// The format has no checksum of its directory, so what one record alone says of its file (its place and size, where no other
    /// cabinet lists it too; its name, date, and attributes) can be wrong with nothing to show it: then every other file must
    /// still be right.
    @Test func everyField() async throws {
        try await Self.checkEveryField(method: 0, changes: { value, size in [value - 1, value + 1, 0, value ^ 1 << (8 * size - 1)] })
    }

    static func checkEveryField(method: Int, changes: (_ value: Int, _ size: Int) -> [Int]) async throws {
        let data = [Samples.data(50000, seed: 1), Samples.data(150_000, seed: 2), Samples.data(40000, seed: 3)]
        let folders: [TestCabinet.Folder] = data.map { method == 0 ? .stored($0) : method == 1 ? .msZip($0) : .lzx($0, windowBits: 15) }
        let cabinet = TestCabinet(folders: folders, files: [
            .init("a1", size: 20000), .init("a2", offset: 20000, size: 30000), .init("b1", folder: 1, size: 10000),
            .init("b2", folder: 1, offset: 10000, size: 120_000), .init("b3", folder: 1, offset: 130_000, size: 20000),
            .init("c1", folder: 2, size: 40000),
        ])
        let names = ["1.cab", "2.cab", "3.cab"]
        let set = cabinet.set(cuts: [.init(folder: 1, block: 1, byte: 1000), .init(folder: 1, block: 3)], names: names)
        let expected = Dictionary(uniqueKeysWithValues: cabinet.files.map { file in
            (String(decoding: file.name, as: UTF8.self), Array(data[file.folder][file.offset..<(file.offset + file.size)]))
        })
        let place = try Workplace()
        defer { place.remove() }
        var reported = 0, harmless = 0, own = 0
        /// Whether anything is said of the set as it is, and the files that are wrong without its being said of them.
        func check(_ opened: String) async throws -> (reported: Bool, wrong: Set<String>) {
            guard let archive = try? CabinetArchive(path: place.path(opened)) else { return (true, []) }
            let failures = try await archive.verify(), failed = Set(failures.compactMap(\.entry?.index))
            let contents = try Workplace.contents(archive, archive.entries.indices.filter { !failed.contains($0) })
            // The files nothing is said of that aren't what they were; with nothing said at all, the ones not there too.
            var wrong: Set<String> = [], right: Set<String> = []
            for entry in archive.entries where !failed.contains(entry.index) {
                if expected[entry.path] == contents[entry.index] { right.insert(entry.path) } else { wrong.insert(entry.path) }
            }
            if failures.isEmpty, wrong.isEmpty { wrong = Set(expected.keys).subtracting(right) }
            return (!failures.isEmpty, wrong)
        }
        for name in names {
            try zip(names, set).forEach { try place.write($1, as: $0) }
            #expect(try await check(name) == (false, []))
        }
        for (member, bytes) in set.enumerated() {
            for field in fields(bytes) {
                let value = (0..<field.size).reduce(0) { $0 | Int(bytes[field.at + $1]) << (8 * $1) }
                for change in Set(changes(value, field.size)) {
                    var damaged = bytes
                    for index in 0..<field.size {
                        damaged[field.at + index] = UInt8(truncatingIfNeeded: change >> (8 * index))
                    }
                    guard damaged != bytes else { continue }
                    try place.write(damaged, as: names[member])
                    for opened in names {
                        let result = try await check(opened)
                        if result.wrong.isEmpty {
                            if result.reported { reported += 1 } else { harmless += 1 }
                        } else {
                            own += 1
                            let isOwn = field.name.hasPrefix("own ") || field.name == "szName"
                            #expect(isOwn && result.wrong.count == 1, "\(field) of \(names[member]) to \(change), from \(opened): \(result.wrong)")
                        }
                    }
                }
            }
            try place.write(bytes, as: names[member])
        }
        print("every field, method \(method): \(reported) reported, \(harmless) harmless, \(own) of one record's own")
        #expect(reported > 500 && harmless > 0)
    }

    @Test func neighbours() throws {
        let cabinet = Self.cabinet(.stored(Self.data[0]))
        // Named in another case than the files are.
        let place = try Workplace()
        defer { place.remove() }
        for (name, bytes) in zip(["SET1.CAB", "Set2.cab"], cabinet.set(cuts: [.init(block: 1)], names: ["set1.cab", "SET2.cab"])) {
            try place.write(bytes, as: name)
        }
        #expect(try CabinetArchive(path: place.path("Set2.cab")).cabinetCount == 2)
        // Names that lead elsewhere are followed nowhere; one that names itself doesn't loop.
        for name in ["../other.cab", "..", "sub\\2.cab", "1.cab", ""] {
            try place.write(cabinet.set(cuts: [.init(block: 1)], names: ["1.cab", name])[0], as: "1.cab")
            let problem: CabinetError = name == "1.cab" ? .damagedCabinet(name, "It has another place in the set.", "") : .missingCabinet(name, "")
            #expect(try CabinetArchive(path: place.path("1.cab")).problems == [problem])
        }
    }

    // MARK: Programs

    /// A program with a resource directory (type 10, `name`, one language) for `resource`, and `overlay` after it.
    static func program(name: String = "CABINET", resource: [UInt8]?, overlay: [UInt8] = [], wide: Bool = false) -> [UInt8] {
        func directory(named: Int, _ identifier: Int, _ target: Int) -> [UInt8] {
            [UInt8](repeating: 0, count: 12) + little(named, 2) + little(1 - named, 2) + little(identifier, 4) + little(target, 4)
        }
        var section: [UInt8] = []
        if let resource {
            let nameAt = 72, dataAt = nameAt + 2 + 2 * name.utf8.count
            section = directory(named: 0, 10, 24 | 1 << 31) + directory(named: 1, nameAt | 1 << 31, 48 | 1 << 31) + directory(named: 0, 1033, dataAt)
            section += little(name.utf8.count, 2) + name.utf8.flatMap { [$0, 0] }
            section += little(0x3000 + dataAt + 16, 4) + little(resource.count, 4) + little(0, 8) + resource
        }
        let optionalSize = wide ? 240 : 224, sectionAt = 0x40 + 24 + optionalSize + 40
        var optional = little(wide ? 0x20B : 0x10B, 2)
        optional += [UInt8](repeating: 0, count: (wide ? 112 : 96) + 16 - 2) + little(resource == nil ? 0 : 0x3000, 4)
        optional += [UInt8](repeating: 0, count: optionalSize - optional.count)
        var bytes = Array("MZ".utf8) + [UInt8](repeating: 0, count: 58) + little(0x40, 4)
        bytes += Array("PE\0\0".utf8) + little(0x14C, 2) + little(1, 2) + [UInt8](repeating: 0, count: 12) + little(optionalSize, 2) + little(0, 2)
        bytes += optional + Array(".rsrc\0\0\0".utf8) + little(section.count, 4) + little(0x3000, 4) + little(max(section.count, 1), 4) + little(sectionAt, 4)
        bytes += [UInt8](repeating: 0, count: 16)
        return bytes + (section.isEmpty ? [0] : section) + overlay
    }

    static func isProgram(_ bytes: [UInt8]) -> Bool {
        CabinetArchive.isSelfExtractor(bytes.span.bytes)
    }

    @Test func programs() async throws {
        let cabinet = Self.cabinet(.msZip(Self.data[0])), bytes = cabinet.bytes()
        let place = try Workplace()
        defer { place.remove() }
        for program in [
            Self.program(resource: bytes), Self.program(name: "cabinet", resource: bytes, overlay: [1, 2, 3], wide: true),
            Self.program(resource: nil, overlay: bytes), Self.program(name: "OTHER", resource: [1], overlay: bytes),
        ] {
            #expect(Self.isProgram(program))
            try await place.check(place.write(program, as: "setup.exe"), files: cabinet.files, data: Self.data)
        }
        let program = Self.program(resource: bytes)
        for cut in stride(from: 0, to: 0x40 + 24 + 224 + 40 + 100, by: 3) {
            #expect(!Self.isProgram(Array(program[..<cut])))
        }
        #expect(!Self.isProgram(Self.program(name: "CABINETS", resource: bytes)))
        #expect(!Self.isProgram(bytes))
    }
}

@Suite(.bulk, .diskLifetimes) struct SetBulkTests {
    @Test(arguments: [0, 1, 3]) func everyField(_ method: Int) async throws {
        try await SetTests.checkEveryField(method: method) { value, size in [value + 1, value - 1, value ^ 0x15, 0, -1, value ^ 1 << (8 * size - 1)] }
    }
}
