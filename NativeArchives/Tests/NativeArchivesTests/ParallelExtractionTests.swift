import BytesTestSupport
import Disk
import Foundation
import NativeArchives
import Testing

/// Archives extracted together into one directory (`unwrap extract -d DIR A B …`): which may meet
/// (`ExtractionFootprint`), and results that are the ones extracting them in turn gives.
struct ParallelExtractionTests {
    /// A ZIP at `directory/NAME.zip` of `files` (path to contents), made by Info-ZIP's `zip` from a tree of its own.
    static func zip(_ name: String, _ files: [String: String], in directory: URL) throws -> URL {
        let zip = try #require(ExternalTool.systemTool("zip"))
        let tree = directory.appending(path: "tree-\(name)")
        for (path, contents) in files {
            let file = tree.appending(path: path)
            // A name ending in `/`: a folder (its own entry).
            if path.hasSuffix("/") {
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
                continue
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
        }
        let archive = directory.appending(path: "\(name).zip")
        _ = try ExternalTool.run(zip, ["-q", "-X", archive.path(percentEncoded: false)] + files.keys.sorted(), in: tree)
        return archive
    }

    /// `ExtractionFootprintIndex` finds, as each is added, exactly the earlier footprints `meets` says it meets: a
    /// differential against comparing every pair.
    static func expectIndexAgrees(_ footprints: [ExtractionFootprint], sourceLocation: SourceLocation = #_sourceLocation) {
        var index = ExtractionFootprintIndex()
        for (id, footprint) in footprints.enumerated() {
            let expected = Set((0..<id).filter { footprints[$0].meets(footprint) && footprint.meets(footprints[$0]) })
            #expect(index.add(footprint, as: id) == expected, "footprint \(id)", sourceLocation: sourceLocation)
        }
    }

    static func footprint(_ url: URL) async throws -> ExtractionFootprint {
        let archive = try Archive.open(FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        return try #require(await ExtractionFootprint.of(archive))
    }

    /// Items in both, or an item where the other makes a directory, meet; names compare as APFS compares them (case,
    /// Unicode normalization); sharing only directories doesn't meet.
    @Test(.enabled(if: ExternalTool.systemTool("zip") != nil, "needs zip"))
    func footprintsMeetWhereAPathIsShared() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let a = try await Self.footprint(Self.zip("a", ["docs/a.txt": "a", "x": "x"], in: directory.url))
        let b = try await Self.footprint(Self.zip("b", ["docs/b.txt": "b"], in: directory.url))
        #expect(!a.meets(b))
        let same = try await Self.footprint(Self.zip("same", ["DOCS/A.TXT": "A"], in: directory.url))
        #expect(a.meets(same) && same.meets(a))
        // A file where the other makes a directory.
        let underX = try await Self.footprint(Self.zip("under", ["x/inside.txt": "i"], in: directory.url))
        #expect(a.meets(underX) && underX.meets(a))
        // Composed against decomposed.
        let composed = try await Self.footprint(Self.zip("composed", ["caf\u{E9}.txt": "1"], in: directory.url))
        let decomposed = try await Self.footprint(Self.zip("decomposed", ["cafe\u{301}.txt": "2"], in: directory.url))
        #expect(composed.meets(decomposed))
        #expect(!composed.meets(a))
        // Full case folding: `ß` is `ss`.
        let sharp = try await Self.footprint(Self.zip("sharp", ["stra\u{DF}e.txt": "1"], in: directory.url))
        let doubled = try await Self.footprint(Self.zip("doubled", ["STRASSE.TXT": "2"], in: directory.url))
        #expect(sharp.meets(doubled))
        Self.expectIndexAgrees([a, b, same, underX, composed, decomposed, sharp, doubled])
    }

    /// Paths as extraction writes them: a ZIP's `../f` is written as `f` (Disk's `sanitize`), so it meets `f`.
    @Test(.enabled(if: ExternalTool.systemTool("zip") != nil, "needs zip"))
    func footprintsUseThePathsExtractionWrites() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // `zip` drops `../` itself: stored as `xx/f`, renamed in place (the name is in no checksum).
        let stored = try Self.zip("dotdot", ["xx/f": "A"], in: directory.url)
        let bytes = try Data(contentsOf: stored)
        let renamed = bytes.replacing(Data("xx/f".utf8), with: Data("../f".utf8))
        #expect(renamed != bytes)
        try renamed.write(to: stored)
        let dotdot = try await Self.footprint(stored)
        let plain = try await Self.footprint(Self.zip("plain", ["f": "B"], in: directory.url))
        #expect(dotdot.meets(plain) && plain.meets(dotdot))
    }

    /// A folder entry (its metadata set when its archive ends) meets anything another archive writes inside that folder,
    /// and the same folder's entry; folders neither has an entry for don't meet.
    @Test(.enabled(if: ExternalTool.systemTool("zip") != nil, "needs zip"))
    func folderEntriesMeetWhatsWrittenInside() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let inside = try await Self.footprint(Self.zip("inside", ["d/a": "a"], in: directory.url))
        let entry = try await Self.footprint(Self.zip("entry", ["d/": "", "d/b": "b"], in: directory.url))
        let deeper = try await Self.footprint(Self.zip("deeper", ["d/e/c": "c"], in: directory.url))
        let alsoInside = try await Self.footprint(Self.zip("also", ["d/z": "z"], in: directory.url))
        let sameEntry = try await Self.footprint(Self.zip("same-entry", ["d/": ""], in: directory.url))
        #expect(inside.meets(entry) && entry.meets(inside))
        #expect(deeper.meets(entry))
        #expect(sameEntry.meets(entry))
        #expect(!inside.meets(alsoInside))
        Self.expectIndexAgrees([inside, entry, deeper, alsoInside, sameEntry])
    }

    /// A uuencoded file named after its input (`u.uu` is `u` with `--archive-utility`) has no footprint: it meets
    /// everything. Without the option it's named by its `begin` line.
    @Test func archiveUtilityNamesFromTheInputMeetEverything() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let file = directory.url.appending(path: "u.uu")
        try Data("begin 644 foo\n!50``\n`\nend\n".utf8).write(to: file)
        let archive = try Archive.open(FilePath(file.path(percentEncoded: false)))
        defer { archive.close() }
        var options = ArchiveOptions()
        options.archiveUtility = true
        #expect(try await ExtractionFootprint.of(archive, options: options) == nil)
        #expect(try await ExtractionFootprint.of(archive) != nil)
    }

    /// Two archives making one file, extracted together many times: always what extracting them in turn gives, for
    /// every `--existing`; archives that don't meet both extract.
    @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("zip") != nil, "needs unwrap and zip"), .timeLimit(.minutes(1)))
    func archivesThatMeetKeepTheCommandLinesOrder() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // Many entries before the shared one, so the two would overlap in time if they weren't kept in turn.
        var first = ["shared.txt": "first"]
        var second = ["shared.txt": "second"]
        for index in 0..<300 {
            first["one/\(index).txt"] = "\(index)"
            second["two/\(index).txt"] = "\(index)"
        }
        let one = try Self.zip("one", first, in: directory.url).path(percentEncoded: false)
        let two = try Self.zip("two", second, in: directory.url).path(percentEncoded: false)
        let disjoint = try Self.zip("three", ["three/only.txt": "3"], in: directory.url).path(percentEncoded: false)
        for round in 0..<4 {
            for (existing, expected, status) in [("replace", "second", Int32(0)), ("skip", "first", 0), ("fail", "first", 1)] {
                let out = directory.url.appending(path: "out-\(existing)-\(round)")
                let result = try UnwrapExecutable.run(["extract", "-d", out.path(percentEncoded: false), "--existing", existing, one, two, disjoint], closedOutput: false)
                #expect(result.status == status, "\(existing): \(result.errors)")
                #expect(try String(contentsOf: out.appending(path: "shared.txt"), encoding: .utf8) == expected, "\(existing), round \(round)")
                #expect(FileManager.default.fileExists(atPath: out.appending(path: "three/only.txt").path(percentEncoded: false)))
                #expect(FileManager.default.fileExists(atPath: out.appending(path: "two/299.txt").path(percentEncoded: false)))
                if existing == "fail" {
                    // The later archive's entry is the one that failed, named with its archive.
                    #expect(result.errors.contains("two.zip: Already exists: shared.txt"), "\(result.errors)")
                }
            }
        }
    }
}

extension ParallelExtractionTests {
    /// A tar (no footprint without reading it through: it meets everything) before a ZIP sharing its file: the tar
    /// still goes first, whichever opens first, and a disjoint ZIP after both still extracts.
    @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("zip") != nil, "needs unwrap and zip"), .timeLimit(.minutes(1)))
    func archivesWithoutFootprintsKeepTheirTurn() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var tarred = ["shared.txt": "tar"]
        for index in 0..<300 {
            tarred["t/\(index).txt"] = "\(index)"
        }
        let tree = directory.url.appending(path: "tar-tree")
        for (path, contents) in tarred {
            let file = tree.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
        }
        let tar = directory.url.appending(path: "first.tar").path(percentEncoded: false)
        _ = try ExternalTool.run("/usr/bin/tar", ["-cf", tar, "shared.txt", "t"], in: tree, environment: ExternalTool.withoutMacMetadata)
        let zip = try Self.zip("second", ["shared.txt": "zip"], in: directory.url).path(percentEncoded: false)
        let other = try Self.zip("other", ["other/only.txt": "o"], in: directory.url).path(percentEncoded: false)
        for round in 0..<3 {
            for (existing, expected) in [("replace", "zip"), ("skip", "tar")] {
                let out = directory.url.appending(path: "out-\(existing)-\(round)")
                let result = try UnwrapExecutable.run(["extract", "-d", out.path(percentEncoded: false), "--existing", existing, tar, zip, other], closedOutput: false)
                #expect(result.status == 0, "\(existing): \(result.errors)")
                #expect(try String(contentsOf: out.appending(path: "shared.txt"), encoding: .utf8) == expected, "\(existing), round \(round)")
                #expect(FileManager.default.fileExists(atPath: out.appending(path: "other/only.txt").path(percentEncoded: false)))
            }
        }
    }
}
