import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeStuffIt
import StuffItTestArchives
import Testing

private typealias File = CompactProTestArchive.File

/// The archive `items` make, opened from a file.
@discardableResult
private func withArchive<T>(
    _ items: [CompactProTestArchive.Item], named name: String = "test.cpt", _ body: (StuffItArchive) async throws -> T
) async throws -> T {
    try await withArchive(CompactProTestArchive(items).encoded(), named: name, body)
}

/// What opening `bytes` throws.
private func openingError(of bytes: [UInt8], named name: String = "test.cpt") async throws -> StuffItError? {
    do {
        try await withArchive(bytes, named: name) { _ in }
        return nil
    } catch let error as StuffItError {
        return error
    }
}

/// Whether `bytes` are recognized as an archive, whole.
private func isCompactPro(_ bytes: [UInt8]) -> Bool { StuffItArchive.isCompactPro(bytes.span.bytes) }

@Suite(.diskLifetimes)
struct CompactProTests {
    static let text = SampleBytes.text(3000, seed: 4), binary = SampleBytes.random(2000, seed: 5) + [UInt8](repeating: 0, count: 900)

    /// Files with both forks, one, or none, in folders in folders, a folder empty, and files after them.
    static var items: [CompactProTestArchive.Item] {
        var application = File("App", resourceFork: binary, dataFork: text)
        application.type = Array("APPL".utf8)
        application.creator = Array("CPCT".utf8)
        application.finderFlags = 0x2000
        var accented = File("", dataFork: [1])
        accented.name = [0x8E, 0x2F, 0x78] // é/x in Mac Roman.
        accented.modified = 0
        return [
            .file(application),
            .folder("A", [.folder("B", [.file(File("runs", resourceFork: text, dataFork: binary, lzh: false))]), .folder("empty", []), .file(accented)]),
            .file(File("resource only", resourceFork: text, shape: .skewed)), .file(File("nothing")),
        ]
    }

    @Test func listing() async throws {
        var written = CompactProTestArchive(Self.items)
        written.comment = Array("A comment".utf8)
        try await withArchive(written.encoded()) { archive in
            #expect(archive.format == .compactPro && archive.format.description == "Compact Pro" && !archive.hasEncryptedForks)
            let entries = archive.entries
            #expect(entries.map(\.path) == ["App", "A", "A/B", "A/B/runs", "A/empty", "A/é:x", "resource only", "nothing"])
            #expect(entries.map { $0.kind == .directory } == [false, true, true, false, true, false, false, false])
            #expect(entries[0].finderInfo.type.rawValue == 0x4150_504C && entries[0].finderInfo.creator.rawValue == 0x4350_4354 && entries[0].finderInfo.flags == 0x2000)
            #expect(entries[0].creationTime == Timestamp(macLocal: 2_800_000_000) && entries[0].modificationTime == Timestamp(macLocal: 2_900_000_000))
            #expect(entries[5].modificationTime == nil)
            #expect(entries[0].resourceFork?.size == Self.binary.count && entries[0].dataFork?.size == Self.text.count)
            #expect(entries[0].dataFork?.method == .compactPro && entries[3].dataFork?.method == .compactProRuns)
            #expect(entries[6].dataFork?.size == 0 && entries[7].dataFork?.size == 0 && entries[7].resourceFork == nil)
            let failures = try await archive.verify()
            #expect(failures.isEmpty, "\(failures)")
        }
        // Without its name: its directory's CRC says what it is.
        try await withArchive(Self.items, named: "archive") { #expect($0.format == .compactPro) }
    }

    @Test func tree() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.url.appending(path: "out")
        try await withArchive(Self.items) { archive in
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
            #expect(summary.failures.isEmpty)
        }
        let tree = try readTree(out, including: [.contents, .attributes, .modification])
        #expect(Set(tree.keys) == ["App", "A", "A/B", "A/B/runs", "A/empty", "A/é:x", "resource only", "nothing"])
        let kept = { (bytes: [UInt8]) in TestDisk.current.kept(bytes, .extendedAttributes) }
        #expect(tree["App"]?.contents == Self.text && tree["App"]?.attributes?["com.apple.ResourceFork"] == kept(Self.binary))
        #expect(tree["App"]?.attributes?["com.apple.FinderInfo"].map { Array($0.prefix(10)) } == kept(Array("APPLCPCT".utf8) + [0x20, 0]))
        #expect(tree["App"]?.modification?.seconds == Timestamp(macLocal: 2_900_000_000).map { Int($0.seconds) })
        #expect(tree["A/B/runs"]?.contents == Self.binary && tree["A/B/runs"]?.attributes?["com.apple.ResourceFork"] == kept(Self.text))
        #expect(tree["resource only"]?.contents == [] && tree["resource only"]?.attributes?["com.apple.ResourceFork"] == kept(Self.text))
        #expect(tree["nothing"]?.contents == [])
    }

    /// Both forks have one CRC: read together, the data fork's end says it held; read alone, each is checked by decoding the
    /// other after it; and what wasn't checked never says it was.
    @Test func sharedCheck() async throws {
        let large = File("large", resourceFork: Array(0..<30), dataFork: [UInt8](repeating: 7, count: 3 << 20), lzh: false)
        try await withArchive(Self.items + [.file(large)]) { archive in
            let both = try ContentsRecorder.read(archive, [(0, .data), (0, .resource)])
            #expect(both.forks.map(\.kind) == [.resource, .data] && both.forks.map(\.bytes) == [Self.binary, Self.text])
            #expect(both.forks.compactMap(\.check?.name) == ["noChecksum", "checked"])
            for (kind, bytes) in [(StuffItFork.Kind.data, Self.text), (.resource, Self.binary)] {
                let alone = try ContentsRecorder.read(archive, [(0, kind)])
                #expect(alone.forks.map(\.bytes) == [bytes] && alone.forks[0].check?.name == "checked")
                #expect(try await archive.contents(of: archive.entries[0], fork: kind) == bytes)
                #expect(try ContentsRecorder.read(archive, [(0, kind)], verifies: false).forks[0].check?.name == "disabled")
                let part = try ContentsRecorder.read(archive, [(0, kind)], range: 10..<20)
                #expect(part.forks[0].bytes == Array(bytes[10..<20]) && part.forks[0].check?.name == "checked") // Decoded whole in one piece.
            }
            // A range whose decoding stops before the fork's end.
            let part = try ContentsRecorder.read(archive, [(8, .data), (8, .resource)], range: 10..<20)
            #expect(part.forks.map(\.bytes.count) == [10, 10] && part.forks.compactMap(\.check?.name) == ["noChecksum", "partialRange"])
            // Skipped at its start, or stopped: the resource fork's CRC isn't there for the data fork's check, which decodes it.
            let skipped = try ContentsRecorder.read(archive, [(0, .resource), (0, .data)]) { body, fork in body == "begin" && fork == 1 ? .skipEntry : .continue }
            #expect(skipped.forks.compactMap(\.check?.name) == ["skipped", "checked"])
            // A resource fork alone in its file; its empty data fork; and an empty file, whose CRC is of nothing.
            let only = try ContentsRecorder.read(archive, [(6, .resource), (6, .data), (7, .data)])
            #expect(only.forks.map(\.entry) == [6, 7, 6] && only.forks.compactMap(\.check?.name) == ["noChecksum", "checked", "checked"])
        }
    }

    /// A fork whose bytes decode but aren't the file's: whichever is read, its file's check fails.
    @Test func damage() async throws {
        var wrong = File("wrong", resourceFork: Self.text, dataFork: Self.text, lzh: false)
        wrong.resourceFork[100] ^= 1
        var short = File("short", resourceFork: Self.text, dataFork: Self.text)
        short.resourceFork.removeLast(200)
        let items: [CompactProTestArchive.Item] = [.file(wrong), .file(File("fine", dataFork: [1, 2])), .file(short)]
        try await withArchive(items) { archive in
            for workers in [1, 4] {
                let failures = try await archive.verify(workers: workers)
                #expect(failures.map(\.path) == ["wrong", "short"] && failures.map(\.fork) == [.data, .data])
                guard case .sharedCRCMismatch("wrong", _, _) = failures[0].error, case .truncated = failures[1].error else {
                    Issue.record("\(failures)")
                    continue
                }
            }
            #expect(try ContentsRecorder.read(archive, [(0, .data)]).forks[0].check?.name == "failed")
            #expect(try ContentsRecorder.read(archive, [(0, .resource)]).forks[0].check?.name == "failed")
            #expect(try ContentsRecorder.read(archive, [(0, .resource), (0, .data)]).forks.compactMap(\.check?.name) == ["noChecksum", "failed"])
            // Its own bytes decode; the fork its check needs doesn't.
            let data = try ContentsRecorder.read(archive, [(2, .data)])
            #expect(data.forks[0].bytes == Self.text)
            guard case .failed(.otherForkUnreadable("short")) = data.forks[0].check, case .failed(.sharedCRCMismatch("wrong", _, _)) =
                try ContentsRecorder.read(archive, [(0, .data)]).forks[0].check else {
                Issue.record("\(String(describing: data.forks[0].check))")
                return
            }
            // Unchecked, a fork of either is given.
            #expect(try ContentsRecorder.read(archive, [(0, .data), (2, .data)], verifies: false).forks.map(\.bytes) == [Self.text, Self.text])
            await #expect(throws: StuffItError.self) { _ = try await archive.contents(of: archive.entries[0]) }

            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let out = directory.url.appending(path: "out")
            var options = StuffItExtractionOptions()
            options.disk.stopsOnFirstFailure = false
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(summary.failures.map(\.entry.path) == ["wrong", "short"])
            #expect(try Set(readTree(out).keys) == ["fine"])
        }
    }

    /// A file of one fork has its own CRC, and so has one of two empty forks, which every way of reading it checks.
    @Test func damageOfOneFork() async throws {
        var one = File("one", dataFork: Self.text)
        one.crc = 7
        var empty = File("empty")
        empty.crc = 0
        try await withArchive([.file(one), .file(empty), .file(File("nothing"))]) { archive in
            let errors: [StuffItError] = [
                .crcMismatch("one", expected: ~7, actual: CRC32.checksum(Self.text.span.bytes)), .crcMismatch("empty", expected: ~0, actual: 0),
            ]
            let verified = try await archive.verify().map(\.error)
            #expect(verified == errors)
            let read = try ContentsRecorder.read(archive, [(0, .data), (1, .data), (2, .data)]).forks.sorted { $0.entry < $1.entry }
            let failed = read.compactMap { if case let .failed(error)? = $0.check { error } else { nil } }
            #expect(failed == errors && read[2].check?.name == "checked")
            await #expect(throws: errors[1]) { _ = try await archive.contents(of: archive.entries[1]) }
        }
    }

    /// Encrypted files are refused by name, the others written.
    @Test func refusals() async throws {
        var secret = File("secret", resourceFork: Self.text, dataFork: Self.text)
        secret.flags |= 1
        try await withArchive([.file(secret), .file(File("open", dataFork: Self.text))]) { archive in
            #expect(archive.hasEncryptedForks && archive.entries[0].isEncrypted && archive.passwordMatches("a") == nil)
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let out = directory.url.appending(path: "out")
            var options = StuffItExtractionOptions()
            options.disk.stopsOnFirstFailure = false
            options.password = "a"
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(summary.failures.map(\.error) == [.encrypted("secret")])
            #expect(try readTree(out, including: [.contents])["open"]?.contents == Self.text)
            #expect(try await archive.verify(password: "a").map(\.error) == [.encrypted("secret")])
            #expect(throws: StuffItError.encrypted("secret")) { _ = try ContentsRecorder.read(archive, [(0, .data)]) }
        }
    }

    /// In a set of volumes, the files wholly in this one are given, and the others reported by name: those of another volume, and one that
    /// starts here and goes on in the next.
    @Test(arguments: [1, 2] as [UInt8]) func volumes(volume: UInt8) async throws {
        var here = File("here", resourceFork: Self.text, dataFork: Self.binary), elsewhere = File("elsewhere", dataFork: Self.text)
        var nothing = File("nothing"), partly = File("partly", resourceFork: Self.text, dataFork: Self.binary, lzh: false)
        here.volume = volume
        nothing.volume = 9
        elsewhere.volume = 3
        partly.volume = volume
        partly.dataFork.removeLast(600)
        var written = CompactProTestArchive([.file(here), .file(elsewhere), .file(nothing), .file(partly)])
        written.volume = volume
        written.dataForkSizeAdded = ["partly": 600]
        try await withArchive(written.encoded()) { archive in
            #expect(archive.entries.map(\.path) == ["here", "elsewhere", "nothing", "partly"])
            let errors: [StuffItError] = [.otherVolume("elsewhere"), .otherVolume("partly")]
            let verified = try await archive.verify().map(\.error)
            #expect(verified == errors)
            #expect(try ContentsRecorder.read(archive, [(0, .data)]).forks[0].bytes == Self.binary)
            #expect(throws: errors[0]) { _ = try ContentsRecorder.read(archive, [(1, .data)]) }
            await #expect(throws: errors[0]) { _ = try await archive.contents(of: archive.entries[1]) }
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let out = directory.url.appending(path: "out")
            var options = StuffItExtractionOptions()
            options.disk.stopsOnFirstFailure = false
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(summary.failures.map(\.error) == errors)
            #expect(try Set(readTree(out).keys) == ["here", "nothing"])
        }
    }

    /// Without its set's directory, which another volume may have, a volume opens as damaged, saying what else it may be.
    @Test func volumeWithoutDirectory() async throws {
        var volume = CompactProTestArchive(Self.items)
        volume.volume = 2
        #expect(try await openingError(of: Array(volume.encoded().prefix(300))) == .truncated("the Compact Pro directory (or this is volume 2 of a set, which isn't supported)"))
    }

    /// Cut anywhere, or with its directory damaged, it's not taken for an archive, unless its name says it is one.
    @Test func damagedDirectories() async throws {
        let bytes = CompactProTestArchive([.folder("F", [.file(File("a", dataFork: [1, 2, 3]))]), .file(File("b"))]).encoded()
        let plausible = StuffItArchive.mayBeCompactPro(bytes.span.bytes.extracting(first: 8), size: bytes.count), hasMagic = StuffItArchive.hasMagic(bytes.span.bytes)
        #expect(isCompactPro(bytes) && plausible && !hasMagic)
        for cut in 0..<bytes.count {
            let part = Array(bytes[..<cut])
            #expect(!isCompactPro(part))
            let error = try await openingError(of: part)
            #expect(cut == 0 ? error == .notAStuffItArchive : error == .truncated("the Compact Pro directory"), "\(cut): \(String(describing: error))")
            #expect(try await openingError(of: part, named: "part") == .notAStuffItArchive)
            if cut % 16 == 1 { #expect(try await openingError(of: part, named: "part.SEA") == .truncated("the Compact Pro directory")) }
        }
        let directory = 8 + (bytes[7] == 0 ? 0 : Int(bytes[7]) - 8)
        for index in directory..<bytes.count {
            var damaged = bytes
            damaged[index] ^= 0x10
            #expect(!isCompactPro(damaged), "byte \(index)")
            #expect(try await openingError(of: damaged) != nil)
        }
    }

    /// Directories whose CRC is right and whose fields aren't: folders of more than there is, one inside another past its end,
    /// too deep, and forks outside the file.
    @Test func hostileDirectories() async throws {
        func archive(_ entries: [UInt8], count: Int) -> [UInt8] {
            let covered = [UInt8(count >> 8), UInt8(count & 0xFF), 0] + entries
            return [1, 1, 0, 0, 0, 0, 0, 8] + big(~CRC32.checksum(covered.span.bytes), 4) + covered
        }
        let file: [UInt8] = [1, 0x61, 1] + [UInt8](repeating: 0, count: 44)
        // A folder of 65,535 with a folder of 65,535 and a file; one of 1 whose folder claims the file after it.
        try await withArchive(archive([0x81, 0x41, 0xFF, 0xFF, 0x81, 0x42, 0xFF, 0xFF] + file, count: 3)) { #expect($0.entries.map(\.path) == ["A", "A/B", "A/B/a"]) }
        try await withArchive(archive([0x81, 0x41, 0, 1, 0x81, 0x42, 0, 9] + file, count: 3)) { #expect($0.entries.map(\.path) == ["A", "A/B", "a"]) }
        // More entries than bytes.
        #expect(try await openingError(of: archive(file, count: 2)) == .truncated("the Compact Pro directory"))
        let deep = (0..<600).flatMap { [0x81, 0x41, UInt8((599 - $0) >> 8), UInt8((599 - $0) & 0xFF)] as [UInt8] }
        #expect(try await openingError(of: archive(deep, count: 600)) == .invalidHeader("folders nested past 512 levels"))
        // Sizes of 4 GB, at the file's end and past it.
        for offset in [[0, 0, 0, 60], [0xFF, 0xFF, 0xFF, 0xFF]] as [[UInt8]] {
            var far = [UInt8](repeating: 0xFF, count: file.count)
            far.replaceSubrange(0..<7, with: [1, 0x61, 1] + offset)
            far.replaceSubrange(29..<31, with: [0, 6]) // Not encrypted.
            try await withArchive(archive(far, count: 1)) { archive in
                let failures = try await archive.verify()
                #expect(failures.map(\.error) == [.truncated("the data of 'a'")])
            }
        }
    }

    /// In a wrapper: offsets count from the archive's start, and what follows it isn't its.
    @Test func wrapped() async throws {
        let bytes = CompactProTestArchive(Self.items).encoded()
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let url = directory.url.appending(path: "wrapped.bin")
        try Data([UInt8](repeating: 7, count: 128) + bytes + [UInt8](repeating: 9, count: 100)).write(to: url)
        let path = FilePath(url.path(percentEncoded: false))
        let archive = try StuffItArchive(file: MappedFile(path: path), range: 128..<(128 + bytes.count), path: path)
        defer { archive.close() }
        #expect(archive.entries.count == 8)
        #expect(try await archive.verify().isEmpty)
        #expect(try await archive.contents(of: archive.entries[0]) == Self.text)
    }

    @Test func cancellation() async throws {
        try await withArchive(Self.items) { archive in
            await #expect(throws: StuffItError.cancelled) {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.cancelAll()
                    group.addTask { _ = try await archive.verify() }
                    try await group.waitForAll()
                }
            }
        }
    }
}

/// What no description says, asked of `unar`: archives no Compact Pro makes, written with the tests' encoder, extracted by both.
/// (Left out: what `unar` can't say. A match of 0 bytes and a run of 1 come out wrong there, and an 81 that ends the data is an error;
/// here they're nothing, nothing, and an 81.)
@Suite(.diskLifetimes, .enabled(if: ExternalTool.locate("unar") != nil, "needs unar"))
struct CompactProUnarTests {
    @Test func oddStreams() async throws {
        let unar = try #require(ExternalTool.locate("unar"))
        let letter = CompactProTestEncoder.Symbol.literal(0x41)
        let filler = SampleBytes.random(9000, seed: 6).map { $0 & 0x7F }
        let long = filler.map { CompactProTestEncoder.Symbol.literal($0) }
        func lzh(_ name: String, _ symbols: [CompactProTestEncoder.Symbol], _ contents: [UInt8]) -> CompactProTestArchive.Item {
            var file = File(name, dataFork: contents)
            file.dataFork = CompactProTestEncoder.lzh(symbols)
            return .file(file)
        }
        func runs(_ name: String, _ stored: [UInt8], _ contents: [UInt8]) -> CompactProTestArchive.Item {
            var file = File(name, dataFork: contents, lzh: false)
            file.dataFork = stored
            return .file(file)
        }
        let items = [
            // Its codes' and blocks' ordinary forms.
            .file(File("text", dataFork: SampleBytes.text(200_000, seed: 8), shape: .skewed)),
            .file(File("two blocks", resourceFork: SampleBytes.random(150_000, seed: 9), dataFork: SampleBytes.random(70_001, seed: 10))),
            lzh("before the start", [letter, .match(length: 5, distance: 100)], [0x41, 0, 0, 0, 0, 0]),
            lzh("offset 0", long + [.match(length: 30, distance: 0)], filler + filler[808..<838]),
            lzh("lengths 1 and 2", [letter, .literal(0x42), .match(length: 1, distance: 2), .match(length: 2, distance: 1)], Array("ABAAA".utf8)),
            runs("a run of nothing", [0x81, 0x82, 0x04, 0x41], [0, 0, 0, 0x41]),
        ] as [CompactProTestArchive.Item]
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let ours = directory.url.appending(path: "ours"), theirs = directory.url.appending(path: "theirs")
        try await withArchive(items) { archive in
            let summary = try await archive.extract(to: FilePath(ours.path(percentEncoded: false)))
            #expect(summary.failures.isEmpty)
            try ExternalTool.run(unar, ["-q", "-D", "-o", theirs.path(percentEncoded: false), archive.path.string])
        }
        #expect(try compareTrees(ours, with: theirs, name: "odd streams") == items.count)
    }
}

/// The compactpro-archives set (`Tools/test-data fetch compactpro-archives`): real archives, each with lsar's listing.
enum CompactProSamples {
    static let directory = TestData.directory(set: "compactpro-archives")
    static let available = FileManager.default.fileExists(atPath: directory.appending(path: "init-keyahead.cpt.json").path(percentEncoded: false))

    static func path(_ name: String) -> FilePath { FilePath(directory.appending(path: name).path(percentEncoded: false)) }

    /// The archives with a listing.
    static func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)).filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    static func manifest(_ name: String) throws -> StuffItManifests.Manifest {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appending(path: name + ".json"))) as? [String: Any])
        return StuffItManifests.Manifest(format: object["format"] as? String ?? "", entries: object["entries"] as? [[String: Any]] ?? [])
    }
}

@Suite(.diskLifetimes, .enabled(if: CompactProSamples.available, "no Compact Pro archives: Tools/test-data fetch compactpro-archives"))
struct CompactProCorpusTests {
    /// Every archive lists as lsar lists it, and every file's forks have its CRC.
    @Test func everyArchive() async throws {
        var archives = 0, forks = 0
        for name in try CompactProSamples.names() {
            let archive = try StuffItArchive(path: CompactProSamples.path(name))
            defer { archive.close() }
            #expect(archive.format == .compactPro)
            let failures = try await archive.verify()
            #expect(failures.isEmpty, "\(name): \(failures)")
            let manifest = try CompactProSamples.manifest(name)
            forks += StuffItManifests.compare(archive, with: manifest, name: name)
            let crcs = manifest.entries.compactMap { (($0["CompactProSharedCRC32"] ?? $0["CompactProCRC32"]) as? NSNumber)?.uint32Value }
            #expect(Set(archive.entries.compactMap { $0.dataFork.map { ~$0.fileCRC } }) == Set(crcs), "\(name)")
            archives += 1
        }
        #expect(archives == 23 && forks == 183, "\(archives) archives, \(forks) forks")
    }

    /// An archive cut short by its transfer, and DiskDoubler's self-extractor, which looks nothing like one.
    @Test func refused() {
        #expect(throws: StuffItError.truncated("the Compact Pro directory")) { _ = try StuffItArchive(path: CompactProSamples.path("demo-guysmaccontacts.sea")) }
        #expect(throws: StuffItError.notAStuffItArchive) { _ = try StuffItArchive(path: CompactProSamples.path("init-maz143.sea")) }
    }

    /// Each of them beside unar's extraction, item by item.
    @Test(.bulk, .enabled(if: ExternalTool.locate("unar") != nil, "needs unar"))
    func unar() async throws {
        let unar = try #require(ExternalTool.locate("unar"))
        var compared = 0
        for name in try CompactProSamples.names() {
            let archive = try StuffItArchive(path: CompactProSamples.path(name))
            defer { archive.close() }
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let ours = directory.url.appending(path: "ours"), theirs = directory.url.appending(path: "theirs")
            #expect(try await archive.extract(to: FilePath(ours.path(percentEncoded: false))).failures.isEmpty)
            try ExternalTool.run(unar, ["-q", "-D", "-e", "macintosh", "-o", theirs.path(percentEncoded: false), archive.path.string])
            // Folders have no dates.
            compared += try compareTrees(ours, with: theirs, name: name, undated: Set(archive.entries.filter { $0.modificationTime == nil }.map(\.path)))
        }
        #expect(compared == 184)
    }
}
