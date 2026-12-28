import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

#if !canImport(Darwin)
/// Darwin's file flags by their values, as archives carry them: Linux has nowhere to put them.
private let UF_IMMUTABLE: Int32 = 0x2, UF_APPEND: Int32 = 0x4, UF_HIDDEN: Int32 = 0x8000
#endif

/// Extended attributes given with a file (`Planner.file`'s `extendedAttributes`), which its writer sets on the descriptor
/// it made the file with: the same tree, item by item, as attributes added afterwards (`attachments`, then
/// `addExtendedAttributes`: the pass after the writers, which opens each file again), and the same failures.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(2))) struct WriterAttributeTests {
    /// How a file's attributes are given: with it, or added to its token.
    enum Way: CaseIterable, Sendable { case withFile, afterwards }

    /// One file to plan.
    struct File: Sendable {
        var path: String
        var contents: Int
        var blob: [UInt8]
        var metadata = EntryMetadata()
        var storage = Storage.plain
        /// Whether the plan gives its size (else it's streamed).
        var isSized = true
        /// A hard link's path to it.
        var link: String?
    }

    static func blob(_ attributes: [(String, [UInt8])]) -> [UInt8] {
        var blob = ExtendedAttributeBlob()
        for (name, value) in attributes {
            blob.append(name: name, value: value.span.bytes)
        }
        return blob.bytes
    }

    /// Finder information: a type and creator.
    static let finderInfo: [UInt8] = Array("TEXTttxt".utf8) + [UInt8](repeating: 0, count: 24)
    static let archiveQuarantine = Array("0083;5f000000;Archive;".utf8)

    /// Blobs of every kind a file carries.
    static let blobs: [[UInt8]] = [
        blob([("com.example.a", [1, 2, 3])]),
        blob([("com.example.a", Array("one".utf8)), ("com.example.empty", []), ("com.example.c", [UInt8](repeating: 7, count: 3_000))]),
        blob([("com.apple.FinderInfo", finderInfo), ("com.example.z", [0])]),
        blob([("com.apple.quarantine", archiveQuarantine), ("com.example.q", [9])]),
        // Over what a writer sets, in one value and in several: the planner leaves them to the pass.
        blob([("com.example.large", [UInt8](repeating: 0x5A, count: 100_000))]),
        blob((0..<30).map { ("com.example.n\($0)", [UInt8](repeating: UInt8($0), count: 3_000)) }),
        // A resource fork: it decompresses a file (the pass's).
        blob([("com.apple.ResourceFork", Array("a fork".utf8)), ("com.example.f", [1])]),
        // A name that's empty is passed over.
        [6, 0, 0, 0, 0, 1] + blob([("com.example.after", [4])]),
        [],
    ]

    static let modification = Timestamp(seconds: 1_600_000_000, nanoseconds: 5)

    /// Extracts `files` and reads the tree back; `faults` for the run.
    @discardableResult
    static func run(
        _ files: [File], contents: [[UInt8]], _ way: Way, writesPerFile: Int = 1, settings: ExtractionSettings = .init(), options: DestinationOptions = .init(),
        after: @Sendable (inout Planner<ArraySource>) throws(DiskError) -> Void = { _ in }
    ) async throws -> (tree: [String: TreeItem], report: ExtractionReport<DecodingFailure>) {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let report = try await Extraction.run(
            into: destination, source: ArraySource(contents, writesPerFile: writesPerFile), settings: settings
        ) { (planner: inout Planner<ArraySource>) async throws(DiskError) in
            for (tag, file) in files.enumerated() {
                try await plan(file, tag: tag, contents: contents, way, &planner)
            }
            try after(&planner)
        }
        // Modes, flags, and times first; then what a file only its owner's bits or a lock keep from being read.
        var tree = try readTree(directory.path("out"), including: [.flags, .modification, .hardLinks])
        for path in tree.keys where tree[path]!.kind == .directory {
            tree[path]!.modification = nil // When it was made.
        }
        for (path, item) in tree where item.kind == .file {
            let url = directory.path("out/" + path)
            if item.mode & 0o400 == 0 {
                #if canImport(Darwin)
                // Unsafe: the path as a C string. Safe: valid for the call.
                unsafe #expect(lchflags(url.path, 0) == 0)
                #endif
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            let rest = try readItem(at: url, including: [.contents, .size, .attributes, .accessControlList])
            tree[path]!.contents = rest.contents
            tree[path]!.size = rest.size
            tree[path]!.attributes = rest.attributes
            tree[path]!.accessControlList = rest.accessControlList
        }
        return (tree, report)
    }

    static func plan(_ file: File, tag: Int, contents: [[UInt8]], _ way: Way, _ planner: inout Planner<ArraySource>) async throws(DiskError) {
        let bytes = Array(file.path.utf8)
        let size = file.isSized ? contents[file.contents].count : nil
        let token: EntryToken
        switch way {
        case .withFile:
            token = try await planner.file(
                EntryPath(validating: bytes.span.bytes), size: size, contents: file.contents, metadata: file.metadata, storage: file.storage,
                extendedAttributes: file.blob.span.bytes, hardLinked: file.link != nil, tag: tag
            )
        case .afterwards:
            token = try await planner.file(
                EntryPath(validating: bytes.span.bytes), size: size, contents: file.contents, metadata: file.metadata, storage: file.storage,
                attachments: !file.blob.isEmpty, hardLinked: file.link != nil, tag: tag
            )
            if !file.blob.isEmpty { try planner.addExtendedAttributes(file.blob.span.bytes, to: token) }
        }
        if let link = file.link { try withPath(link) { path throws(DiskError) in try planner.hardLink(path, to: token, tag: tag) } }
    }

    /// Checks two trees item by item.
    static func expectSame(_ tree: [String: TreeItem], _ expected: [String: TreeItem], _ comment: String = "") {
        #expect(tree.keys.sorted() == expected.keys.sorted(), "\(comment)")
        for (path, item) in expected where tree[path] != item {
            Issue.record("\(comment) \(path): \(tree[path].map { "\($0)" } ?? "missing"), expected \(item)")
        }
    }

    /// Every kind of blob, on files stored every way (plain, inline, in a fork; empty; streamed), of every mode, with
    /// locking and other flags, with and without other names and the extraction's quarantine: the same item either way.
    @Test(arguments: [1, 4], [false, true])
    func sameTree(_ writers: Int, _ quarantined: Bool) async throws {
        let contents = [
            testBytes(500, seed: 1, compressible: false), testBytes(9_000, seed: 2, compressible: true), testBytes(70_000, seed: 3, compressible: true),
            testBytes(140_000, seed: 4, compressible: false), testBytes(1_100_000, seed: 5, compressible: true), [],
        ]
        let modes: [UInt16] = [0o644, 0o444, 0o400, 0o000, 0o755]
        let flags = [0, UInt32(UF_HIDDEN), UInt32(UF_IMMUTABLE), UInt32(UF_APPEND)]
        var files: [File] = []
        for blob in Self.blobs.indices {
            // (The largest is slow to compress in a debug build: with one of the blobs.)
            for index in contents.indices where index != 4 || blob == 1 {
                for storage in [Storage.plain, .compressed(.appleArchive)] {
                    let number = files.count
                    files.append(File(
                        path: "d\(blob)/f\(number)", contents: index, blob: Self.blobs[blob],
                        metadata: EntryMetadata(mode: modes[number % 5], times: EntryTimes(modification: Self.modification), flags: number % 3 == 0 ? flags[number / 3 % 4] : 0),
                        storage: storage, isSized: number % 7 != 0, link: number % 4 == 1 ? "links/l\(number)" : nil
                    ))
                }
            }
        }
        var settings = ExtractionSettings()
        settings.writers = writers
        var options = DestinationOptions()
        options.permissions = .exact
        if quarantined { options.quarantine = Quarantine(value: Array("0083;673e3000;Safari;".utf8)) }
        let writesPerFile = writers == 1 ? 1 : 3
        let expected = try await Self.run(files, contents: contents, .afterwards, writesPerFile: writesPerFile, settings: settings, options: options)
        let actual = try await Self.run(files, contents: contents, .withFile, writesPerFile: writesPerFile, settings: settings, options: options)
        #expect(expected.report.failures.isEmpty && actual.report.failures.isEmpty, "\(expected.report.failures) \(actual.report.failures)")
        #expect(actual.report.files == files.count && actual.report.forkFiles == expected.report.forkFiles)
        #expect(actual.report.inlineFiles == expected.report.inlineFiles && actual.report.plainFiles == expected.report.plainFiles)
        Self.expectSame(actual.tree, expected.tree, "\(writesPerFile) writes")
        // Not vacuous: attributes and contents as given.
        let item = try #require(actual.tree["d1/f14"])
        #expect(item.contents == contents[files[14].contents])
        #expect(kept(item.attributes?["com.example.c"]?.count == 3_000, .extendedAttributes) != false)
    }

    #if canImport(Darwin)
    /// An archive's `com.apple.decmpfs` isn't set, whatever sets the attributes: on a file Disk compressed it replaced the
    /// contents.
    @Test(arguments: Way.allCases, [Storage.plain, .compressed(.appleArchive)])
    func decmpfsIsPassedOver(_ way: Way, _ storage: Storage) async throws {
        let contents = [[UInt8](repeating: 0x61, count: 20_000), testBytes(200_000, seed: 1, compressible: true)]
        // An inline file of four bytes, stored raw.
        let header: [UInt8] = Array("fpmc".utf8) + [3, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0xFF] + Array("EVIL".utf8)
        let blob = Self.blob([("com.apple.decmpfs", header), ("com.example.a", [1])])
        let files = contents.indices.map { File(path: "f\($0)", contents: $0, blob: blob, storage: storage) }
        let (tree, report) = try await Self.run(files, contents: contents, way)
        #expect(report.failures.isEmpty)
        for index in contents.indices {
            let item = try #require(tree["f\(index)"])
            #expect(item.contents == contents[index], "f\(index)")
            #expect(item.attributes?["com.example.a"] == [1] && item.isCompressed == (storage != .plain))
        }
    }
    #endif

    /// A blob that isn't well formed: the attributes before what's wrong set, the file with its data, mode, and time, its
    /// failure recorded once, with its path and tag; the files around it whole.
    @Test(arguments: Way.allCases, [1, 3])
    func malformedBlob(_ way: Way, _ writesPerFile: Int) async throws {
        let good = Self.blobs[0]
        let contents = [testBytes(5_000, seed: 1, compressible: true), testBytes(400_000, seed: 2, compressible: true)]
        var files: [File] = []
        for (index, bad) in [good + [200, 0, 0, 0, 0x61], good + [3, 0, 0, 0], good + [1, 2], good + [6, 0, 0, 0, 0x61, 0x62]].enumerated() {
            for storage in [Storage.plain, .compressed(.appleArchive)] {
                let metadata = EntryMetadata(mode: 0o440, times: EntryTimes(modification: Self.modification))
                files.append(File(path: "bad\(files.count)", contents: index % 2, blob: bad, metadata: metadata, storage: storage))
                files.append(File(path: "good\(files.count)", contents: index % 2, blob: good, metadata: metadata, storage: storage))
            }
        }
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        settings.progress = ExtractionProgress()
        let (tree, report) = try await Self.run(files, contents: contents, way, writesPerFile: writesPerFile, settings: settings)
        #expect(report.failures.map(\.tag).sorted() == files.indices.filter { $0 % 2 == 0 })
        for failure in report.failures {
            #expect(failure.path == files[failure.tag].path)
            guard case .disk(.invalidMetadata) = failure.error else {
                Issue.record("\(failure.error)")
                continue
            }
        }
        #expect(report.files == files.count && settings.progress!.entries == files.count)
        for file in files {
            let item = try #require(tree[file.path], "\(file.path)")
            #expect(item.contents == contents[file.contents] && item.mode == 0o440, "\(file.path): \(item)")
            #expect(item.modification == TreeItem.Time(seconds: 1_600_000_000, nanoseconds: 5))
            #expect(kept(item.attributes == ["com.example.a": [1, 2, 3]], .extendedAttributes) != false, "\(file.path)")
        }
    }

    /// With `stopsOnFirstFailure`, an attribute that can't be set stops the extraction with its error.
    @Test(arguments: Way.allCases)
    func malformedBlobStops(_ way: Way) async throws {
        let files = [File(path: "f", contents: 0, blob: [1, 2])]
        do {
            try await Self.run(files, contents: [[1, 2, 3]], way)
            Issue.record("not stopped")
        } catch let error as ExtractionError<DiskError, DecodingFailure> {
            guard case .disk(.invalidMetadata) = error else {
                Issue.record("\(error)")
                return
            }
        }
    }

    #if canImport(Darwin) && DEBUG
    /// `fsetxattr` or `fsetattrlist` refused, for files made together and alone: each file kept with its contents, its
    /// failure recorded once, either way. (A plain file: a compressed one's data is an attribute, and it's unreadable
    /// without its flag, so it goes.)
    @Test(arguments: Way.allCases, [SyscallKind.fsetxattr, .fsetattrlist])
    func refusedCalls(_ way: Way, _ call: SyscallKind) async throws {
        // Made together (small), and alone (larger than a prepared file).
        let contents = [testBytes(3_000, seed: 1, compressible: false), testBytes(1_040_000, seed: 2, compressible: false)]
        let files = (0..<6).map { index in
            File(path: "f\(index)", contents: index / 3, blob: Self.blobs[0], metadata: EntryMetadata(mode: 0o600, times: EntryTimes(modification: Self.modification)))
        }
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        settings.progress = ExtractionProgress()
        let faults = SyscallFaults(failing: [call: EIO])
        let (tree, report) = try await faults.run { [settings] in try await Self.run(files, contents: contents, way, settings: settings) }
        #expect(faults.injected == 6)
        #expect(report.failures.map(\.tag).sorted() == Array(0..<6) && report.files == 6, "\(report.failures)")
        #expect(settings.progress!.entries == 6)
        for file in files {
            let item = try #require(tree[file.path], "\(file.path)")
            #expect(item.contents == contents[file.contents] && item.mode == 0o600)
            // What wasn't refused is set.
            if call == .fsetxattr {
                #expect(item.attributes == [:] && item.modification?.seconds == 1_600_000_000)
            } else {
                #expect(item.attributes?["com.example.a"] == [1, 2, 3])
            }
        }
        #expect(faults.leftOpen.isEmpty && faults.doubleCloses.isEmpty)
    }

    /// A compressed file whose mode, times, and flags are refused in one call keeps its contents (its `UF_COMPRESSED` set
    /// alone: without it the file reads as empty) and its attributes. The failure once, either way.
    @Test(arguments: Way.allCases)
    func compressedFileWhoseTimesAreRefused(_ way: Way) async throws {
        let contents = [testBytes(300_000, seed: 1, compressible: true)]
        let files = [File(path: "f", contents: 0, blob: Self.blobs[0], metadata: EntryMetadata(times: EntryTimes(modification: Self.modification)), storage: .compressed(.appleArchive))]
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        let faults = SyscallFaults(failing: [.fsetattrlist: EIO])
        let (tree, report) = try await faults.run { [settings] in try await Self.run(files, contents: contents, way, settings: settings) }
        #expect(report.failures.map(\.tag) == [0] && report.files == 1, "\(report.failures)")
        #expect(tree["f"]?.contents == contents[0] && tree["f"]?.isCompressed == true && tree["f"]?.attributes == ["com.example.a": [1, 2, 3]])
        #expect(faults.leftOpen.isEmpty && faults.doubleCloses.isEmpty)
    }
    #endif

    /// `.keepLast`: a file with attributes replaced by a later one, and one that replaces an earlier one, by plain and hard
    /// linked files (kept under a hidden name): each name has its own file's attributes.
    @Test(arguments: Way.allCases, [1, 4])
    func replacedFiles(_ way: Way, _ writers: Int) async throws {
        let contents = (0..<4).map { testBytes(2_000 + $0, seed: UInt64($0), compressible: true) }
        let blobs = (0..<4).map { Self.blob([("com.example.n", [UInt8($0)])]) }
        let files = [
            File(path: "a", contents: 0, blob: blobs[0]), File(path: "b", contents: 1, blob: blobs[1], link: "b-link"),
            File(path: spelled("A", as: "a"), contents: 2, blob: blobs[2]), File(path: spelled("B", as: "b"), contents: 3, blob: blobs[3]),
        ]
        for storage in [Storage.plain, .compressed(.appleArchive)] {
            let stored = files.map { file in
                var file = file
                file.storage = storage
                return file
            }
            let (tree, report) = try await Self.run(stored, contents: contents, way, settings: duplicateSettings(.keepLast, writers: writers))
            #expect(report.failures.isEmpty && report.duplicatesDropped == 2, "\(report.failures)")
            #expect(tree.keys.sorted() == [spelled("A", as: "a"), spelled("B", as: "b"), "b-link"].sorted())
            for (path, index) in [(spelled("A", as: "a"), 2), (spelled("B", as: "b"), 3), ("b-link", 1)] {
                #expect(tree[path]?.contents == contents[index], "\(path)")
                #expect(tree[path]?.attributes == kept(["com.example.n": [UInt8(index)]], .extendedAttributes) ?? tree[path]?.attributes, "\(path)")
            }
        }
    }

    /// A hidden file (nothing at an entry's path) with attributes, known or added: the names linked to it have them.
    @Test(arguments: Way.allCases)
    func hiddenFile(_ way: Way) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let bytes = testBytes(5_000, seed: 1, compressible: true)
        for (name, blob) in [("small", Self.blobs[1]), ("fork", Self.blobs[6])] {
            let report = try await Extraction.run(into: destination, source: ArraySource([bytes])) { (planner: inout Planner<ArraySource>) async throws(DiskError) in
                let token: EntryToken
                switch way {
                case .withFile:
                    token = try await planner.hiddenFile(size: bytes.count, contents: 0, metadata: EntryMetadata(mode: 0o600), extendedAttributes: blob.span.bytes)
                case .afterwards:
                    token = try await planner.hiddenFile(size: bytes.count, contents: 0, metadata: EntryMetadata(mode: 0o600), attachments: true)
                    try planner.addExtendedAttributes(blob.span.bytes, to: token)
                }
                try withPath(name) { path throws(DiskError) in try planner.hardLink(path, to: token) }
            }
            #expect(report.failures.isEmpty && report.hardLinks == 1)
            let item = try readItem(at: directory.path("out/" + name), including: .all)
            #expect(item.contents == bytes && item.mode == 0o600)
            if way == .withFile, name == "small", TestDisk.current.has(.extendedAttributes) {
                #expect(item.attributes?["com.example.empty"] == [] && item.attributes?["com.example.c"]?.count == 3_000)
            }
        }
    }

    /// A file its source defers, queued again: its attributes are set when it's written, once.
    @Test(arguments: [1, 4])
    func queuedAgain(_ writers: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = DeferringSource(DeferredFileTests.files, deferring: [0, 2])
        let report = try await Extraction.run(into: destination, source: source, settings: duplicateSettings(.keepLast, writers: writers)) { (planner: inout Planner<DeferringSource>) async throws(DiskError) in
            for index in 0..<4 {
                let path = Array("f\(index)".utf8), blob = Self.blob([("com.example.n", [UInt8(index)])])
                _ = try await planner.file(
                    EntryPath(validating: path.span.bytes), size: DeferredFileTests.files[index].count, contents: index, extendedAttributes: blob.span.bytes, tag: index
                )
            }
            _ = try await DeferredFileTests.requeue(&planner, source, [0, 2])
        }
        #expect(report.failures.isEmpty && report.files == 4, "\(report.failures)")
        for index in 0..<4 {
            let item = try readItem(at: directory.path("out/f\(index)"), including: .all)
            #expect(item.contents == DeferredFileTests.files[index])
            #expect(kept(item.attributes == ["com.example.n": [UInt8(index)]], .extendedAttributes) != false, "\(index)")
        }
    }

    /// Attributes by path after a file that has its own: added to them (a later value of the same name wins), its mode,
    /// time, and locks as they were.
    @Test(arguments: Way.allCases)
    func attributesByPathAfterwards(_ way: Way) async throws {
        let later = Self.blob([("com.example.a", [5]), ("com.example.b", [6])])
        let metadata = EntryMetadata(mode: 0o444, times: EntryTimes(modification: Self.modification), flags: UInt32(UF_IMMUTABLE))
        let file = File(path: "f", contents: 0, blob: Self.blob([("com.example.a", [1]), ("com.example.c", [3])]), metadata: metadata)
        let (tree, report) = try await Self.run([file], contents: [[1, 2, 3]], way) { planner throws(DiskError) in
            try withPath("f") { path throws(DiskError) in
                try planner.addAttachments(attributes: later.span.bytes, accessControlList: RawSpan(), toPath: path)
            }
        }
        #expect(report.failures.isEmpty, "\(report.failures)")
        let item = try #require(tree["f"])
        #expect(item.mode == 0o444 && item.modification?.seconds == 1_600_000_000)
        #expect(kept(item.attributes == ["com.example.a": [5], "com.example.b": [6], "com.example.c": [3]], .extendedAttributes) != false, "\(item)")
    }

    #if canImport(Darwin)
    /// Attributes given with a file planned with `attachments` too: they and what's added to its token (more attributes, an
    /// ACL) are all set.
    @Test func attributesWithAttachments() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let text = Array("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n".utf8)
        let parsed = AccessControlListBlob(text: text.span.bytes)
        let list = try #require(parsed)
        let first = Self.blob([("com.example.a", [1])]), second = Self.blob([("com.example.b", [2])])
        try await Extraction.run(into: destination, source: ArraySource([[1]])) { (planner: inout Planner<ArraySource>) async throws(DiskError) in
            let path = Array("f".utf8)
            let token = try await planner.file(
                EntryPath(validating: path.span.bytes), size: 1, contents: 0, attachments: true, extendedAttributes: first.span.bytes
            )
            try planner.addAccessControlList(list.bytes.span.bytes, to: token)
            try planner.addExtendedAttributes(second.span.bytes, to: token)
        }
        let item = try readItem(at: directory.path("out/f"), including: .all)
        #expect(item.attributes == ["com.example.a": [1], "com.example.b": [2]])
        #expect(item.accessControlList?.contains("deny") == true)
    }
    #endif

    #if canImport(Darwin) && DEBUG
    /// The point of it: a file whose attributes are known opens once.
    @Test func opensEachFileOnce() async throws {
        let files = (0..<20).map { File(path: "f\($0)", contents: 0, blob: Self.blobs[1]) }
        var opened: [Way: Int] = [:]
        for way in Way.allCases {
            let faults = SyscallFaults()
            try await faults.run { _ = try await Self.run(files, contents: [[1, 2, 3]], way) }
            opened[way] = faults.opened.count
        }
        #expect(opened[.afterwards]! - opened[.withFile]! == 20, "\(opened)")
    }
    #endif

    /// `FileOutput.isSkipped`: a source that stops once Disk skips its file (something kept there) finishes it, its
    /// progress whole; the item there is untouched, and the files around it are written.
    @Test(arguments: [nil, 4 << 20] as [Int?])
    func skippedFileStopsItsSource(_ size: Int?) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try FileManager.default.createDirectory(at: directory.path("out"), withIntermediateDirectories: true)
        try Data([9]).write(to: directory.path("out/f"))
        var options = DestinationOptions()
        options.existingItems = .skip
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let progress = ExtractionProgress()
        var settings = ExtractionSettings()
        settings.progress = progress
        let source = StoppingSource(total: 4 << 20, piece: 64 << 10)
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<StoppingSource>) async throws(DiskError) in
            for (index, name) in ["f", "g"].enumerated() {
                let path = Array(name.utf8)
                _ = try await planner.file(EntryPath(validating: path.span.bytes), size: size, contents: index)
            }
        }
        #expect(report.skipped == 1 && report.files == 1 && report.failures.isEmpty)
        #expect(source.written.value == [0: 64 << 10, 1: 4 << 20], "\(source.written.value)")
        #expect(FileManager.default.contents(atPath: directory.path("out/f").path) == Data([9]))
        #expect(try readItem(at: directory.path("out/g"), including: [.size]).size == 4 << 20)
        #expect(progress.entries == 2 && progress.bytes == (4 << 20) + (size ?? 64 << 10), "\(progress.read())")
    }
}

/// Writes `total` zeros a piece at a time, stopping once the file is skipped; how much it wrote of each.
final class StoppingSource: ContentSource, Sendable {
    let total: Int
    let zeros: [UInt8]
    let written = Watched([Int: Int]())

    init(total: Int, piece: Int) {
        self.total = total
        zeros = [UInt8](repeating: 0, count: piece)
    }

    typealias Contents = Int

    func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<Never>) {
        let bytes = zeros
        var count = 0
        while count < total, !output.isSkipped {
            do throws(DiskError) {
                try await output.write(bytes.span.bytes)
            } catch {
                throw .disk(error)
            }
            count += bytes.count
        }
        let end = count
        written.update { $0[contents] = end }
    }

    func release(_ contents: Int) {}
}
