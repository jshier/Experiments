import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeTNEF
import Testing

/// Whether names in code pages Bytes has no table for are read: by Core Foundation, on Darwin (`Names.swift`).
#if canImport(Darwin)
let hasSystemCodePages = true
#else
let hasSystemCodePages = false
#endif

/// What a review of the first version found.
@Suite(.diskLifetimes) struct ReviewTests {
    /// Names of 255 bytes apart only at their ends compete for one set of numbered names: numbering stays linear.
    @Test(.ownThreads(timeLimit: .minutes(1))) func numberingIsLinear() async throws {
        var writer = W()
        for index in 0..<20_000 {
            let name = String(repeating: "a", count: 251) + String(repeating: "0", count: 4 - String(index, radix: 16).count)
                + String(index, radix: 16)
            writer.attachment(title: name, data: [])
            writer.attachment(title: name, data: [])
        }
        try await withArchive(writer.bytes) { archive in
            #expect(archive.entries.count == 40_000 && archive.damage == nil)
            #expect(Set(archive.entries.map(\.path)).count == 40_000)
            #expect(archive.entries.allSatisfy { $0.path.utf8.count <= 255 })
        }
    }

    /// Names a volume holds equal are numbered apart, so that none is lost.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [
        ("\u{E9}.txt", "e\u{301}.txt"), ("stra\u{DF}e.txt", "STRASSE.txt"), ("\u{3C3}.txt", "\u{3C2}.txt"),
    ])
    func equalNames(first: String, second: String) async throws {
        var writer = W()
        writer.attachment(data: [1], properties: [W.property(0x3707, .unicode(first))])
        writer.attachment(data: [2], properties: [W.property(0x3707, .unicode(second))])
        try await extract(writer.bytes) { tree, summary in
            #expect(summary.failures.isEmpty, "\(summary.failures)")
            #expect(Set(tree.values.map(\.contents)) == [[1], [2]])
        }
    }

    /// Neither `attAttachData` nor a property's data: damage, and no empty file. By reference: stored elsewhere.
    @Test(.ownThreads(timeLimit: .minutes(1))) func attachmentsWithoutData() async throws {
        var writer = W()
        writer.attachment(title: "lost")
        writer.attachment(title: "empty", data: [])
        writer.attachment(
            title: "link", data: [],
            properties: [W.property(0x3705, .int32(4)), W.property(0x3708, .string8(Array("\\\\server\\link".utf8)))]
        )
        writer.attachment(properties: [W.property(0x3705, .int32(5)), W.property(0x3001, .unicode("message"))])
        try await extract(writer.bytes, options: recording) { tree, summary in
            #expect(Set(tree.keys) == ["empty"])
            #expect(summary.failures.map(\.error) == [.noData("lost"), .storedElsewhere("link"), .noData("message")])
        }
        try await withArchive(writer.bytes) { archive in
            let failures = try await archive.verify()
            #expect(failures.map(\.path) == ["lost", "link", "message"])
            #expect(throws: TNEFError.noData("lost")) { _ = try archive.contents(of: archive.entries[0]) }
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func innerSubjectsCodePage() async throws {
        var inner = W(codePage: 932)
        inner.attribute(1, 0x0001_8004, [0x93, 0xFA, 0x96, 0x7B, 0x8C, 0xEA, 0])
        var writer = W()
        writer.embedded(name: nil, inner.bytes)
        try await withArchive(writer.bytes) { archive in #expect(archive.entries.map(\.path) == ["日本語"]) }
    }

    /// пример.txt in 1251.
    static let cyrillic: [UInt8] = [0xEF, 0xF0, 0xE8, 0xEC, 0xE5, 0xF0] + Array(".txt".utf8)

    /// A UTF-16 name is never replaced by an 8-bit one, and comes first where the code page has no table.
    @Test(.ownThreads(timeLimit: .minutes(1))) func unicodeNamesFirst() async throws {
        let unicode = "пример.txt"
        for properties in [
            [W.property(0x3707, .unicode(unicode)), W.property(0x3707, .string8(Array("8bit".utf8)))],
            [W.property(0x3707, .string8(Self.cyrillic)), W.property(0x3001, .unicode(unicode))],
            [W.property(0x3707, .string8(Self.cyrillic)), W.property(0x3704, .unicode(unicode))],
        ] {
            var writer = W(codePage: 1251)
            writer.attachment(data: [1], properties: properties)
            try await withArchive(writer.bytes) { archive in
                #expect(archive.entries.map(\.path) == [unicode] && archive.damage == nil)
            }
        }
    }

    #if canImport(Darwin)
    @Test(.ownThreads(timeLimit: .minutes(1))) func codePagesWithoutTables() async throws {
        let cases: [(UInt32, [UInt8], String)] = [
            (1251, Self.cyrillic, "пример.txt"), (936, [0xD6, 0xD0], "中"), (949, [0xC7, 0xD1], "한"), (950, [0xA4, 0xA4], "中"),
            (874, [0xA1], "ก"), (1253, [0xE1], "α"),
        ]
        for (codePage, stored, expected) in cases {
            var writer = W(codePage: codePage)
            writer.attachment(data: [1], properties: [W.property(0x3707, .string8(stored))])
            try await withArchive(writer.bytes) { archive in
                #expect(archive.entries.map(\.path) == [expected] && archive.damage == nil, "\(codePage)")
            }
        }
    }
    #endif

    @Test(.ownThreads(timeLimit: .minutes(1))) func unreadableCodePageIsReported() async throws {
        var writer = W(codePage: 4_000_000)
        writer.attachment(data: [1], properties: [W.property(0x3707, .string8(Array("caf".utf8) + [0xE9]))])
        try await withArchive(writer.bytes) { archive in
            #expect(archive.entries.map(\.path) == ["café"])
            #expect(archive.damage == .unreadableName("café", codePage: 4_000_000))
        }
    }

    /// The specification's order: `attOemCodepage`, then `PidTagInternetCodepage`.
    @Test(.ownThreads(timeLimit: .minutes(1))) func internetCodePageBeforeTheMessages() async throws {
        var writer = W(codePage: nil)
        writer.attribute(1, 0x0006_9003, W.properties([W.property(0x3FDE, .int32(932)), W.property(0x3FFD, .int32(1252))]))
        writer.attachment(data: [1], properties: [W.property(0x3707, .string8([0x83, 0x65, 0x83, 0x58]))])
        try await withArchive(writer.bytes) { archive in #expect(archive.entries.map(\.path) == ["テス"]) }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func brokenMessageListIsReportedEitherWay() async throws {
        var damages: [TNEFError?] = []
        for codePage: UInt32? in [nil, 1252] {
            var writer = W(codePage: codePage)
            writer.attribute(1, 0x0006_9003, little(1, 4) + little(0xFB, 2) + little(0x3FF0, 2) + little(1, 4))
            writer.attachment(title: "k", data: [1])
            try await withArchive(writer.bytes) { damages.append($0.damage) }
        }
        #expect(damages == [.invalid("property type 251"), .invalid("property type 251")])
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func paddingAfterTheLastAttribute() async throws {
        let padding: [[UInt8]] = [
            [UInt8](repeating: 0, count: 9), [UInt8](repeating: 0, count: 512), Array(String(repeating: "\r\n", count: 5).utf8),
        ]
        for tail in padding {
            var writer = W()
            writer.attachment(title: "a", data: [1])
            try await withArchive(writer.bytes + tail) { archive in
                #expect(archive.damage == nil && archive.entries.count == 1)
            }
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func otherVersionsAreRefused() async throws {
        var bytes: [UInt8] = [0x78, 0x9F, 0x3E, 0x22, 1, 0]
        var writer = W()
        writer.bytes = bytes
        writer.attribute(1, 0x0008_9006, little(0x20000, 4))
        bytes = writer.bytes
        await #expect(throws: TNEFError.unsupportedVersion(0x20000)) { try await withArchive(bytes) { _ in } }
        var outer = W()
        outer.embedded(name: "old", bytes)
        try await withArchive(outer.bytes) { archive in
            #expect(archive.damage == .unsupportedVersion(0x20000))
            #expect(archive.entries.map(\.kind) == [.file])
        }
    }
}

/// The `tnef-samples` set: Apache POI's messages and generated ones, against what's expected of each (`tree.tsv`).
@Suite(.diskLifetimes) struct CorpusTests {
    static let set = TestData.directory(set: "tnef-samples")
    static let isPresent = FileManager.default.fileExists(atPath: set.appending(path: "tree.tsv").path(percentEncoded: false))

    @Test(.enabled(if: isPresent, "Tools/test-data tnef-samples makes it"), .ownThreads(timeLimit: .minutes(2)))
    func expands() async throws {
        let text = try String(contentsOf: Self.set.appending(path: "tree.tsv"), encoding: .utf8)
        var expected: [String: [String: String]] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 4).map(String.init)
            expected[fields[0], default: [:]][fields[4]] = fields[1...3].joined(separator: " ")
        }
        #expect(!expected.isEmpty)
        for (name, tree) in expected {
            let bytes = try [UInt8](Data(contentsOf: Self.set.appending(path: name)))
            try await extract(bytes, options: recording) { items, _ in
                let found = items.mapValues { item in
                    let contents = item.contents ?? []
                    let digest = String(hexadecimal: SHA256.hash(contents.span.bytes).span.bytes)
                    return "f \(contents.count) \(digest)"
                }
                if !hasSystemCodePages, name == "name-cp1251.dat" {
                    // Read as 1252.
                    #expect(found == ["ïðèìåð.txt": tree["пример.txt"]], "\(name)")
                } else {
                    #expect(found == tree, "\(name)")
                }
            }
        }
    }
}
