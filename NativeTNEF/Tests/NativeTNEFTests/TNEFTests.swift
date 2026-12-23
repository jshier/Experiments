import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeTNEF
import Testing

func withArchive<T>(_ bytes: [UInt8], _ body: (TNEFArchive) async throws -> T) async throws -> T {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let url = directory.url.appending(path: "winmail.dat")
    try Data(bytes).write(to: url)
    let archive = try TNEFArchive(path: FilePath(url.path(percentEncoded: false)))
    defer { archive.close() }
    return try await body(archive)
}

/// Extracts `bytes` into a directory of its own, for `body`.
func extract(
    _ bytes: [UInt8], options: TNEFExtractionOptions = .init(), _ body: ([String: TreeItem], TNEFSummary) throws -> Void
) async throws {
    let directory = try TemporaryDirectory()
    defer { directory.remove() }
    let out = directory.url.appending(path: "out")
    try await withArchive(bytes) { archive in
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
        try body(readTree(out, including: [.contents, .modification]), summary)
    }
}

typealias W = TNEFWriter

/// Failures reported, not thrown at the first.
var recording: TNEFExtractionOptions {
    var options = TNEFExtractionOptions()
    options.disk.stopsOnFirstFailure = false
    return options
}

/// A message with one of everything.
func sample() -> [UInt8] {
    var inner = W()
    inner.attachment(title: "deep.txt", data: Array("deep".utf8))
    var writer = W()
    writer.attribute(1, 0x0006_9003, W.properties([W.property(0x8001, .int32(1), named: "x-custom"), W.property(0x3FDE, .int32(65001))]))
    writer.attachment(title: "TITLE~1.TXT", data: Array("title".utf8), modified: W.date(2001, 2, 3, 4, 5, 7))
    writer.attachment(
        title: "SHORT~1.TXT", data: Array("long".utf8),
        properties: [W.property(0x3704, .string8(Array("short.txt".utf8))), W.property(0x3707, .unicode("A long näme.txt"))]
    )
    writer.attachment(data: Array("short".utf8), properties: [W.property(0x3704, .string8(Array("only-short.txt".utf8)))])
    writer.attachment(data: [])
    writer.attachment(data: Array("again".utf8))
    writer.embedded(name: "Forwarded: mail", inner.bytes)
    writer.attachment(
        title: "object", data: Array("rendering".utf8),
        properties: [W.property(0x3705, .int32(6)), W.property(0x3701, .object(W.storageInterface + Array("storage!".utf8)))], rendering: 2
    )
    return writer.bytes
}

@Suite(.diskLifetimes) struct TNEFTests {
    @Test(.ownThreads(timeLimit: .minutes(1))) func tree() async throws {
        try await extract(sample()) { tree, summary in
            #expect(summary.failures.isEmpty, "\(summary.failures)")
            #expect(
                Set(tree.keys) == [
                    "TITLE~1.TXT", "A long näme.txt", "only-short.txt", "Untitled", "Untitled 2", "Forwarded: mail",
                    "Forwarded: mail/deep.txt", "object",
                ], "\(tree.keys.sorted())"
            )
            #expect(tree["TITLE~1.TXT"]?.contents == Array("title".utf8))
            #expect(tree["A long näme.txt"]?.contents == Array("long".utf8))
            #expect(tree["Untitled"]?.contents == [] && tree["Untitled 2"]?.contents == Array("again".utf8))
            #expect(tree["Forwarded: mail/deep.txt"]?.contents == Array("deep".utf8))
            #expect(tree["object"]?.contents == Array("storage!".utf8))
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func entriesAndReading() async throws {
        try await withArchive(sample()) { archive in
            #expect(archive.damage == nil)
            #expect(archive.entries.map(\.size) == [5, 4, 5, 0, 5, 0, 4, 8])
            let first = try archive.contents(of: archive.entries[0])
            #expect(first == Array("title".utf8))
            let failures = try await archive.verify()
            #expect(failures.isEmpty)
            // The date is local time.
            let expected = try #require(
                Calendar(identifier: .gregorian).date(from: DateComponents(year: 2001, month: 2, day: 3, hour: 4, minute: 5, second: 7))
            )
            #expect(archive.entries[0].modificationTime?.seconds == Int64(expected.timeIntervalSince1970))
            var given: [UInt8] = []
            let stopped = try archive.readContents(of: [0], range: 1..<3, begin: { _ in .continue }, piece: { piece in
                // Unsafe: copied during the call.
                piece.withUnsafeBytes { unsafe given.append(contentsOf: $0) }
                return .continue
            }, end: { _, check in
                if case .partialRange = check {} else { Issue.record("\(check)") }
                return .continue
            })
            #expect(!stopped && given == Array("it".utf8))
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func codePages() async throws {
        // 932: 「テスト」. 1252: é. UTF-8 (65001). UTF-16 with a surrogate pair.
        let cases: [(UInt32, [UInt8], String)] = [
            (932, [0x83, 0x65, 0x83, 0x58, 0x83, 0x67], "テスト"), (1252, [0x63, 0x61, 0x66, 0xE9], "café"), (65001, Array("né".utf8), "né"),
            // No table of Bytes': the system's, or 1252 where it has none.
            (1250, [0x63, 0xB9], hasSystemCodePages ? "cą" : "c¹"),
        ]
        for (codePage, stored, expected) in cases {
            var writer = W(codePage: codePage)
            writer.attachment(data: [1], properties: [W.property(0x3707, .string8(stored))])
            try await withArchive(writer.bytes) { archive in #expect(archive.entries.first?.path == expected) }
        }
        var writer = W()
        writer.attachment(data: [1], properties: [W.property(0x3707, .unicode("a😀.txt"))])
        try await withArchive(writer.bytes) { archive in #expect(archive.entries.first?.path == "a😀.txt") }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func hostileNames() async throws {
        var writer = W()
        for name in ["../../etc/passwd", "C:\\temp\\a.exe", "..", "a\u{1}b", String(repeating: "x", count: 400) + ".pdf"] {
            writer.attachment(data: [1], properties: [W.property(0x3707, .unicode(name))])
        }
        writer.attachment(data: [1], properties: [W.property(0x3707, .unicode("PASSWD"))])
        try await withArchive(writer.bytes) { archive in
            let paths = archive.entries.map(\.path)
            #expect(Array(paths.prefix(4)) == ["passwd", "a.exe", "Untitled", "a_b"])
            #expect(paths[4].utf8.count == 255 && paths[4].hasSuffix("x.pdf"))
            #expect(paths[5] == "PASSWD 2")
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func manyOfOneName() async throws {
        var writer = W()
        for _ in 0..<5000 { writer.attachment(title: "image001.png", data: [1]) }
        try await withArchive(writer.bytes) { archive in
            #expect(archive.entries.count == 5000)
            #expect(Set(archive.entries.map(\.path)).count == 5000)
            #expect(archive.entries[4999].path == "image001 5000.png")
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func wrongSums() async throws {
        var data = W()
        data.attachment(title: "good", data: Array("good".utf8))
        data.attachment(title: "bad")
        data.attribute(2, 0x0006_800F, Array("bad".utf8), checksum: 1)
        try await extract(data.bytes, options: recording) { tree, summary in
            #expect(Set(tree.keys) == ["good"])
            #expect(summary.failures.map(\.error) == [.checksumMismatch("bad", expected: 1, actual: W.sum(Array("bad".utf8)))])
        }
        try await withArchive(data.bytes) { archive in
            let failed = try await archive.verify().map(\.path)
            #expect(failed == ["bad"])
            #expect(throws: TNEFError.self) { _ = try archive.contents(of: archive.entries[1]) }
        }
        // A name's sum: the archive's damage, the file still extracted.
        var name = W()
        name.attribute(2, 0x0006_9002, [UInt8](repeating: 0, count: 14))
        name.attribute(2, 0x0001_8010, Array("n\0".utf8), checksum: 9)
        name.attribute(2, 0x0006_800F, [5])
        try await extract(name.bytes, options: recording) { tree, summary in
            #expect(Set(tree.keys) == ["n"])
            #expect(summary.failures.count == 1 && summary.failures[0].entry == nil)
        }
        // The message class's is never checked (MS-OXTNEF 2.3.3.4).
        var legacy = W()
        legacy.attribute(1, 0x0007_8008, Array("IPM.Note\0".utf8), checksum: 1)
        try await withArchive(legacy.bytes) { archive in #expect(archive.damage == nil) }
    }

    /// A property's data is summed with the whole attribute holding it.
    @Test(.ownThreads(timeLimit: .minutes(1))) func wrongSumAroundAnObject() async throws {
        var writer = W()
        writer.attachment(title: "o")
        let list = W.properties([W.property(0x3701, .object(W.storageInterface + [1, 2, 3])), W.property(0x3001, .unicode("o"))])
        writer.attribute(2, 0x0006_9005, list, checksum: W.sum(list) &+ 1)
        try await withArchive(writer.bytes) { archive in
            let failed = try await archive.verify().map(\.path)
            #expect(failed == ["o"])
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(2))) func everyCut() async throws {
        let whole = sample()
        let paths = try await withArchive(whole) { $0.entries.map(\.path) }
        let contents = try await withArchive(whole) { archive in
            try archive.entries.map { $0.kind == .file ? try archive.contents(of: $0) : [] }
        }
        for count in 0..<whole.count {
            do {
                try await withArchive(Array(whole.prefix(count))) { archive in
                    let failed = try await Set(archive.verify(workers: 1).map(\.path))
                    #expect(archive.entries.count <= paths.count)
                    // Whatever passes as good is whole.
                    for entry in archive.entries where entry.kind == .file && !failed.contains(entry.path) {
                        let read = try archive.contents(of: entry)
                        #expect(read == contents[entry.index], "\(entry.path) at \(count)")
                    }
                }
            } catch is TNEFError {
                #expect(count < 6)
            }
        }
    }

    /// A line end after the last attribute, as some mail systems leave, is no damage; other bytes are.
    @Test(.ownThreads(timeLimit: .minutes(1))) func trailingLineEnd() async throws {
        for (tail, isDamaged) in [([0x0D, 0x0A], false), ([0, 0, 0], false), ([0x0D, 0x0A, 0x41], true)] as [([UInt8], Bool)] {
            var writer = W()
            writer.attachment(title: "a", data: [1])
            try await withArchive(writer.bytes + tail) { archive in #expect((archive.damage != nil) == isDamaged) }
        }
    }

    /// Cut inside an attachment's data, it's reported, and never written.
    @Test(.ownThreads(timeLimit: .minutes(1))) func cutData() async throws {
        var writer = W()
        writer.attachment(title: "whole", data: [1, 2, 3])
        writer.attachment(title: "cut", data: [UInt8](repeating: 7, count: 100))
        try await extract(Array(writer.bytes.dropLast(50)), options: recording) { tree, summary in
            #expect(Set(tree.keys) == ["whole"])
            #expect(summary.failures.map { $0.entry?.path } == ["cut", nil])
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(2))) func everyByteCorrupted() async throws {
        let whole = sample()
        for index in 0..<whole.count {
            for flip: UInt8 in [0x01, 0xFF] {
                var bytes = whole
                bytes[index] ^= flip
                do {
                    try await withArchive(bytes) { archive in _ = try await archive.verify(workers: 1) }
                } catch is TNEFError {}
            }
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func lyingCounts() async throws {
        for list in [
            W.le(0xFFFF_FFFF, 4), W.le(1, 4) + W.le(0x1001, 2) + W.le(0x3001, 2) + W.le(0xFFFF_FFFF, 4),
            W.le(1, 4) + W.le(0x101E, 2) + W.le(0x3001, 2) + W.le(0xFFFF_FFFF, 4),
            W.le(1, 4) + W.le(0x1048, 2) + W.le(0x3001, 2) + W.le(0xFFFF_FFFF, 4),
            W.le(1, 4) + W.le(0x001F, 2) + W.le(0x3707, 2) + W.le(1, 4) + W.le(0xFFFF_FFFF, 4),
        ] {
            var writer = W()
            writer.attachment(title: "a", data: [1])
            writer.attribute(2, 0x0006_9005, list)
            try await withArchive(writer.bytes) { archive in
                #expect(archive.entries.map(\.path) == ["a"])
                #expect(archive.damage != nil || list.count == 4 + 8)
            }
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func deepNesting() async throws {
        var bytes = W().bytes
        for _ in 0..<40 {
            var writer = W()
            writer.embedded(name: "m", bytes)
            bytes = writer.bytes
        }
        try await withArchive(bytes) { archive in
            #expect(archive.entries.count == 16)
            #expect(archive.damage == .nestedTooDeeply)
            #expect(archive.entries.last?.kind == .file)
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func notTNEF() async throws {
        for bytes in [[], [0x78, 0x9F, 0x3E], Array("hello, world".utf8)] as [[UInt8]] {
            await #expect(throws: TNEFError.notAnArchive) { try await withArchive(bytes) { _ in } }
        }
        try await withArchive(W().bytes) { archive in #expect(archive.entries.isEmpty && archive.damage == nil) }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func largeAttachment() async throws {
        let large = SampleBytes.mixed(9 << 20, seed: 3)
        var writer = W()
        writer.attachment(title: "large", data: large)
        writer.attachment(title: "after", data: [1])
        try await extract(writer.bytes) { tree, summary in
            #expect(summary.failures.isEmpty)
            #expect(tree["large"]?.contents == large && tree["after"]?.contents == [1])
        }
    }

    static let tnef = ExternalTool.locate("tnef")

    /// The files `tnef` writes for a message are ours, by name and bytes (embedded messages apart: it writes their stream).
    @Test(.enabled(if: tnef != nil, "tnef isn't installed"), .ownThreads(timeLimit: .minutes(1))) func agreesWithTnef() async throws {
        var writer = W()
        writer.attachment(title: "one.txt", data: Array("one".utf8), modified: W.date(2001, 2, 3, 4, 5, 6))
        writer.attachment(
            title: "TWO~1.TXT", data: Array("two".utf8), properties: [W.property(0x3707, .unicode("two is long.txt"))]
        )
        writer.attachment(title: "three", data: SampleBytes.mixed(100_000, seed: 5))
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let file = directory.path("winmail.dat"), out = directory.path("tnef")
        try Data(writer.bytes).write(to: file)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try ExternalTool.run(Self.tnef!, ["-f", file.path(percentEncoded: false), "-C", out.path(percentEncoded: false)])
        let reference = try readTree(out).mapValues(\.contents)
        try await extract(writer.bytes) { tree, summary in
            #expect(summary.failures.isEmpty)
            #expect(tree.mapValues(\.contents) == reference)
        }
    }
}

/// Cases a review of the code found.
@Suite(.diskLifetimes) struct TNEFHostileTests {
    /// A second property list replaces the first: the first's object isn't looked for in it.
    @Test(.ownThreads(timeLimit: .minutes(1))) func twoPropertyLists() async throws {
        var writer = W()
        writer.attachment(
            data: Array("data".utf8),
            properties: [W.property(0x3701, .object(W.storageInterface + [UInt8](repeating: 1, count: 64)))]
        )
        writer.attribute(2, 0x0006_9005, W.properties([W.property(0x3001, .unicode("n"))]))
        try await withArchive(writer.bytes) { archive in
            #expect(archive.entries.map(\.path) == ["n"])
            let contents = try archive.contents(of: archive.entries[0])
            #expect(contents == Array("data".utf8))
        }
    }

    /// Paths are bounded: an attachment's holds its folders' names.
    @Test(.ownThreads(timeLimit: .minutes(2))) func pathsTakingTooMuch() async throws {
        var inner = W()
        for _ in 0..<6000 { inner.attachment(data: []) }
        var bytes = inner.bytes
        for _ in 0..<12 {
            var writer = W()
            writer.embedded(name: String(repeating: "m", count: 255), bytes)
            bytes = writer.bytes
        }
        try await withArchive(bytes) { archive in
            #expect(archive.damage == .invalid("list of attachments: their paths take too much memory"))
            #expect(archive.entries.count < 6000)
        }
    }
}
