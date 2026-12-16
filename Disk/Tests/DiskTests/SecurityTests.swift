import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Each attack an archive (or what's already in the destination) can make: nothing is ever made or changed outside
/// the destination.
@Suite(.diskLifetimes) struct SecurityTests {
    /// A destination beside an `outside` directory holding a file that must survive.
    struct Setup {
        let directory: TemporaryDirectory
        let outside: URL
        let victim: URL

        init() throws {
            directory = try TemporaryDirectory()
            outside = directory.path("outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            victim = outside.appending(path: "victim")
            try Data("keep me".utf8).write(to: victim)
        }

        /// Nothing outside changed (but for `ignoring`, the test's own).
        func checkOutside(ignoring: String? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(try String(contentsOf: victim, encoding: .utf8) == "keep me", sourceLocation: sourceLocation)
            let names = try FileManager.default.contentsOfDirectory(atPath: outside.path).filter { $0 != ignoring }
            #expect(names == ["victim"], sourceLocation: sourceLocation)
        }
    }

    /// An archive that makes `a -> outside` then writes `a/victim` (and `a/new`, a FIFO, a directory under it): the
    /// link is made last, so the writes make a real directory `a`, and the link then fails. Overwriting or not.
    @Test(arguments: [ExistingItemPolicy.fail, .replace, .skip])
    func symbolicLinkThenWriteThroughIt(_ policy: ExistingItemPolicy) async throws {
        let setup = try Setup()
        defer { setup.directory.remove() }
        var destinationOptions = DestinationOptions()
        destinationOptions.existingItems = policy
        let destination = try Destination(setup.directory.filePath("out"), options: destinationOptions)
        defer { destination.close() }
        let source = ArraySource([Array("planted".utf8), Array("new".utf8)])
        var options = ExtractionSettings()
        options.stopsOnFirstFailure = false
        let outside = setup.outside.path
        let report = try await Extraction.run(into: destination, source: source, settings: options) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            try withPath("a") { path throws(DiskError) in try planner.symbolicLink(path, target: Array(outside.utf8).span.bytes) }
            _ = try await planFile(&planner, "a/victim", index: 0, size: 7)
            _ = try await planFile(&planner, "a/new", index: 1, size: 3)
            try withPath("a/fifo") { path throws(DiskError) in try planner.specialFile(path, .fifo) }
            try withPath("a/sub") { path throws(DiskError) in try planner.directory(path) }
        }
        try setup.checkOutside()
        // The link wasn't made: a directory is in its place.
        #expect(try readItem(at: setup.directory.path("out/a")).kind == .directory)
        #expect(report.symbolicLinks == 0)
    }

    /// A link already in the destination (`evil -> outside`): files, directories, links, FIFOs, and hard links through
    /// it all fail (`O_NOFOLLOW_ANY` and friends), with every API.
    @Test func preexistingLinkInTheDestination() async throws {
        let setup = try Setup()
        defer { setup.directory.remove() }
        let out = setup.directory.path("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: out.appending(path: "evil").path, withDestinationPath: setup.outside.path)
        try Data("inside".utf8).write(to: out.appending(path: "inside"))
        for policy in [ExistingItemPolicy.fail, .skip] {
            var destinationOptions = DestinationOptions()
            destinationOptions.existingItems = policy
            let destination = try Destination(FilePath(out.path), options: destinationOptions)
            defer { destination.close() }
            var writer = FileWriter(destination)
            #expect(throws: DiskError.self) { try withPath("evil/victim") { try writer.writeFile($0, contents: Array("x".utf8).span.bytes) } }
            #expect(throws: DiskError.self) { try withPath("evil/new") { try writer.writeFile($0, contents: Array("x".utf8).span.bytes) } }
            #expect(throws: DiskError.self) { try withPath("evil/dir") { try destination.makeDirectory($0) } }
            #expect(throws: DiskError.self) { try withPath("evil/link") { try destination.makeSymbolicLink($0, to: Array("x".utf8).span.bytes) } }
            #expect(throws: DiskError.self) { try withPath("evil/fifo") { try destination.makeSpecialFile($0, .fifo) } }
            #expect(throws: DiskError.self) {
                try withPath("evil/hard") { new in try withPath("inside") { try destination.makeHardLink(new, to: $0) } }
            }
            #expect(throws: DiskError.self) {
                try withPath("x") { new in try withPath("evil/victim") { try destination.makeHardLink(new, to: $0) } }
            }
            // Through the scheduler too.
            let source = ArraySource([Array("x".utf8)])
            var options = ExtractionSettings()
            options.stopsOnFirstFailure = false
            let report = try await Extraction.run(into: destination, source: source, settings: options) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                _ = try await planFile(&planner, "evil/sub/file", index: 0, size: 1)
                try withPath("evil/dir") { path throws(DiskError) in try planner.directory(path) }
            }
            #expect(report.failures.count == 2)
            try setup.checkOutside()
        }
        // With `.replace`, the link itself is replaced (by a directory, or a file), never followed.
        var options = DestinationOptions()
        options.existingItems = .replace
        let replacing = try Destination(FilePath(out.path), options: options)
        defer { replacing.close() }
        try withPath("evil/dir") { try replacing.makeDirectory($0) }
        #expect(try readItem(at: out.appending(path: "evil")).kind == .directory)
        try setup.checkOutside()
        try FileManager.default.createSymbolicLink(atPath: out.appending(path: "evil2").path, withDestinationPath: setup.outside.path)
        var writer = FileWriter(replacing)
        try withPath("evil2") { try writer.writeFile($0, contents: Array("replaced".utf8).span.bytes) }
        #expect(try readItem(at: out.appending(path: "evil2")).kind == .file)
        try setup.checkOutside()
    }

    /// A file entry where a link already is, with `.fail` and `.skip`: the link's target is never written.
    @Test(arguments: [ExistingItemPolicy.fail, .skip])
    func fileOverAnExistingLink(_ policy: ExistingItemPolicy) throws {
        let setup = try Setup()
        defer { setup.directory.remove() }
        let out = setup.directory.path("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: out.appending(path: "link").path, withDestinationPath: setup.victim.path)
        var options = DestinationOptions()
        options.existingItems = policy
        let destination = try Destination(FilePath(out.path), options: options)
        var writer = FileWriter(destination)
        _ = try? withPath("link") { try writer.writeFile($0, contents: Array("overwritten".utf8).span.bytes) }
        destination.close()
        try setup.checkOutside()
    }

    /// Paths that climb out never get as far as a call: `EntryPath` refuses them.
    @Test(arguments: ["../victim", "/etc/passwd", "a/../../victim", "a//b", "./a", "a/."])
    func refusesPathsThatClimbOut(_ path: String) {
        let bytes = Array(path.utf8)
        #expect(throws: DiskError.self) { _ = try EntryPath(validating: bytes.span.bytes) }
    }

    /// Hard links only to files this extraction wrote: a token from a file planned `hardLinked`.
    @Test func hardLinksOnlyToPlannedFiles() async throws {
        let setup = try Setup()
        defer { setup.directory.remove() }
        let destination = try Destination(setup.directory.filePath("out"))
        defer { destination.close() }
        let source = ArraySource([Array("x".utf8)])
        await #expect(throws: ExtractionError<DiskError, DecodingFailure>.self) {
            try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                let plain = try await planFile(&planner, "plain", index: 0, size: 1)
                try withPath("other") { path throws(DiskError) in try planner.hardLink(path, to: plain) }
            }
        }
    }

    /// Symbolic links pointing out of the destination, refused with `.withinDestination`.
    @Test func symbolicLinkTargetsWithinTheDestination() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.symbolicLinks = .withinDestination
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        for (path, target, allowed) in [
            ("a/b/l1", "../c", true), ("a/l2", "../../x", false), ("l3", "/etc", false), ("a/l4", "./b/../c", true), ("l5", "..", false),
            ("a/l6", "b/../../../x", false),
        ] {
            let result = Result { try withPath(path) { try destination.makeSymbolicLink($0, to: Array(target.utf8).span.bytes) } }
            if allowed { #expect(throws: Never.self) { try result.get() } } else { #expect(throws: DiskError.self) { try result.get() } }
        }
    }

    /// Links checked one at a time stayed inside, but chains left: `a/b -> ..` and `a/escape -> b/..` each climb no
    /// higher than the destination alone, and `out/a/escape` was out's parent; a link already in the destination
    /// (`pre -> ..`) did the same for `x -> pre`. Each target is now followed through the links it meets, those of the
    /// directory (the synchronous calls) and, in an extraction, the whole plan's, in whichever order they come.
    @Test func symbolicLinkChainsStayWithinTheDestination() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.symbolicLinks = .withinDestination
        let out = directory.filePath("out")
        let destination = try Destination(out, options: options)
        defer { destination.close() }
        try withPath("a/b") { try destination.makeSymbolicLink($0, to: Array("..".utf8).span.bytes) }
        #expect(throws: DiskError.self) { try withPath("a/escape") { try destination.makeSymbolicLink($0, to: Array("b/..".utf8).span.bytes) } }
        #expect(symlink("..", out.string + "/pre") == 0)
        #expect(throws: DiskError.self) { try withPath("x") { try destination.makeSymbolicLink($0, to: Array("pre/y".utf8).span.bytes) } }
        // A chain that stays: `c/d -> ../a/b/f` is `a/b/f`, and `a/b` is the destination.
        try withPath("c/d") { try destination.makeSymbolicLink($0, to: Array("../a/b/f".utf8).span.bytes) }

        // An extraction, the escaping link planned first (`b` isn't a link yet), names folded (`A/b` is `a/b` on a
        // case-insensitive volume), and a hard link to a link at another depth (`l2` names `a/b/l`'s target from the
        // top: two levels above it).
        for stops in [false, true] {
            let tree = directory.filePath("tree-\(stops)")
            let planned = try Destination(tree, options: options)
            defer { planned.close() }
            var settings = ExtractionSettings()
            settings.stopsOnFirstFailure = stops
            let links: [(String, String)] = [("a/escape", "b/.."), ("A/b", ".."), ("a/c/l", "../../x"), ("a/ok", "b/a/c")]
            let caseSensitive = planned.isCaseSensitive
            do throws(ExtractionError<DiskError, DecodingFailure>) {
                let report = try await Extraction.run(into: planned, source: ArraySource([]), settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                    for (path, target) in links {
                        try withPath(path) { path throws(DiskError) in _ = try planner.symbolicLink(path, target: Array(target.utf8).span.bytes) }
                    }
                    try withPath("l2") { link throws(DiskError) in
                        try withPath("a/c/l") { target throws(DiskError) in try planner.hardLink(link, toPath: target) }
                    }
                }
                #expect(!stops)
                let refused = Set(report.failures.map(\.path))
                #expect(refused == (caseSensitive ? ["l2"] : ["a/escape", "l2"]), "\(refused)")
                #expect(report.symbolicLinks == (caseSensitive ? 4 : 3) && report.hardLinks == 0)
            } catch {
                #expect(stops, "\(error)")
                if case let .disk(disk) = error, case .refused = disk {} else { Issue.record("\(error)") }
            }
            // Nothing in the tree resolves outside it.
            let root = try #require(realpath(tree.string, nil))
            defer { free(root) }
            let prefix = String(cString: root) + "/"
            for name in ["a/escape", "l2", "a/ok", "a/c/l"] {
                guard let resolved = realpath(tree.string + "/" + name, nil) else { continue }
                defer { free(resolved) }
                #expect(String(cString: resolved).hasPrefix(prefix) || String(cString: resolved) == String(cString: root), "\(name)")
            }
        }
    }

    /// The passes after the writers reopen deferred files by path. Another user who can write the directory can unlink
    /// one once its writer is done and link a file of the user's there instead (`O_NOFOLLOW_ANY` doesn't stop a hard
    /// link): the archive's mode and attributes landed on that file (0o600 became 0o666, with `user.planted`). Each
    /// file the passes reopen is checked against what its writer made (device and inode), and one with more names than
    /// planned is refused too (attachments by path to a file its writer didn't record). A deferred file the writer
    /// skipped (`.skip`, something kept there) isn't the extraction's either: left alone.
    ///
    /// A small file is made after its source returns, with the writer's other prepared files (`prepared`): the swap
    /// then lands before the file is made, so the writer finds something there and fails it (`exists`); attachments by
    /// path then refuse the victim too (it has two names). Either way, all the failures are the file's.
    @Test func deferredMetadataLandsOnlyOnWhatWasWritten() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var blob = ExtendedAttributeBlob()
        blob.append(name: "user.planted", value: Array("archive's".utf8).span.bytes)
        for byPath in [false, true] {
            for prepared in [false, true] {
                let original = directory.path("victim-\(byPath)-\(prepared).txt").path(percentEncoded: false)
                _ = FileManager.default.createFile(atPath: original, contents: Data("secret".utf8))
                #expect(chmod(original, 0o600) == 0)
                var options = DestinationOptions()
                options.permissions = .exact
                let out = directory.filePath("out-\(byPath)-\(prepared)")
                let destination = try Destination(out, options: options)
                defer { destination.close() }
                // The swap, as soon as the writer has made the file (it finishes it through its descriptor). A deferred
                // file's victim keeps one name (its own unlinked too: only the identity tells); attachments by path, whose
                // file's writer recorded nothing, see the second name.
                let source = SwappingSource([1, 2, 3], path: out.string + "/f", victim: original, movesVictim: !byPath)
                let victim = byPath ? original : out.string + "/f"
                var settings = ExtractionSettings()
                settings.stopsOnFirstFailure = false
                // A staging buffer smaller than the file: it isn't prepared, so it's made before its source returns.
                if !prepared { settings.stagingCapacity = 2 }
                let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<SwappingSource>) throws(DiskError) in
                    let token = try await planFile(&planner, "f", index: 0, size: 3, metadata: EntryMetadata(mode: 0o666), attachments: !byPath)
                    if byPath {
                        try withPath("f") { path throws(DiskError) in
                            try planner.addAttachments(attributes: blob.bytes.span.bytes, accessControlList: RawSpan(), toPath: path)
                        }
                    } else {
                        try planner.addExtendedAttributes(blob.bytes.span.bytes, to: token)
                    }
                }
                if prepared {
                    #expect(!report.failures.isEmpty && report.failures.allSatisfy { $0.path == "f" }, "by path: \(byPath)")
                } else {
                    #expect(report.failures.map(\.path) == ["f"], "by path: \(byPath)")
                }
                var info = Foundation.stat()
                #expect(lstat(victim, &info) == 0 && info.st_mode & 0o7777 == 0o600, "by path: \(byPath), prepared: \(prepared)")
                #expect(extendedAttribute("user.planted", of: victim) == nil, "by path: \(byPath), prepared: \(prepared)")
            }
        }
        // `.skip`: the file there is the user's.
        var options = DestinationOptions()
        options.existingItems = .skip
        let kept = directory.filePath("kept")
        let destination = try Destination(kept, options: options)
        defer { destination.close() }
        _ = FileManager.default.createFile(atPath: kept.string + "/f", contents: Data([9]))
        #expect(chmod(kept.string + "/f", 0o600) == 0)
        try await Extraction.run(into: destination, source: ArraySource([[1, 2, 3]])) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            let token = try await planFile(&planner, "f", index: 0, size: 3, metadata: EntryMetadata(mode: 0o644), attachments: true)
            try planner.addExtendedAttributes(blob.bytes.span.bytes, to: token)
        }
        var info = Foundation.stat()
        #expect(lstat(kept.string + "/f", &info) == 0 && info.st_mode & 0o7777 == 0o600)
        #expect(extendedAttribute("user.planted", of: kept.string + "/f") == nil)
    }

    /// A directory swapped for a link to `outside` after it was made (before the directory pass sets its metadata, by
    /// name or through a descriptor): nothing outside changes, and what's beneath the link fails. Both directory
    /// resolutions, beneath or not.
    @Test(arguments: [DirectoryResolution.paths, .descriptors], [true, false])
    func directoryMetadataNeverFollowsASwappedLink(_ resolution: DirectoryResolution, _ beneath: Bool) async throws {
        let setup = try Setup()
        defer { setup.directory.remove() }
        let inner = setup.outside.appending(path: "b")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        #expect(chmod(setup.outside.path, 0o755) == 0 && chmod(inner.path, 0o755) == 0)
        var destinationOptions = DestinationOptions()
        destinationOptions.directoryResolution = resolution
        destinationOptions.resolvesBeneath = beneath
        let out = setup.directory.filePath("out")
        let destination = try Destination(out, options: destinationOptions)
        defer { destination.close() }
        let outside = setup.outside.path
        // After the file is written, `a` (and the file in it) moves aside and a link to `outside` takes its name.
        let source = ActionSource([1, 2, 3]) {
            _ = rename(out.string + "/a", out.string + "/moved")
            _ = symlink(outside, out.string + "/a")
        }
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        settings.writers = 1
        let times = EntryTimes(modification: Timestamp(seconds: 1_000_000_000))
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ActionSource>) throws(DiskError) in
            try withPath("a") { path throws(DiskError) in try planner.directory(path, metadata: EntryMetadata(mode: 0o750, times: times)) }
            try withPath("a/b") { path throws(DiskError) in try planner.directory(path, metadata: EntryMetadata(mode: 0o711, times: times)) }
            _ = try await planFile(&planner, "a/b/f", index: 0, size: 3)
        }
        var info = Foundation.stat()
        #expect(stat(outside, &info) == 0 && info.st_mode & 0o7777 == 0o755 && info.modificationTimespec.tv_sec != 1_000_000_000)
        #expect(stat(inner.path, &info) == 0 && info.st_mode & 0o7777 == 0o755 && info.modificationTimespec.tv_sec != 1_000_000_000)
        // By path, what's beneath the link fails; the real ones, moved aside, aren't reached through it either. With
        // descriptors, the directories made are reached through their own, wherever they moved.
        let moved = lstat(out.string + "/moved/b", &info) == 0 ? info.modificationTimespec.tv_sec : -1
        if resolution == .paths {
            #expect(report.failures.contains { $0.path == "a/b" }, "\(report.failures.map(\.path))")
            #expect(moved >= 0 && moved != 1_000_000_000)
        } else {
            #expect(moved == 1_000_000_000)
        }
        try setup.checkOutside(ignoring: "b")
    }

    /// Directories swapped for hard links to a file outside (directories can't be hard-linked, files can): its mode and
    /// times stay its own, and the directories fail (by path). Both resolutions, beneath or not.
    @Test(arguments: [DirectoryResolution.paths, .descriptors], [true, false])
    func directoryMetadataNeverLandsOnAHardLinkedFile(_ resolution: DirectoryResolution, _ beneath: Bool) async throws {
        let setup = try Setup()
        defer { setup.directory.remove() }
        #expect(chmod(setup.victim.path, 0o600) == 0)
        var destinationOptions = DestinationOptions()
        destinationOptions.directoryResolution = resolution
        destinationOptions.resolvesBeneath = beneath
        let out = setup.directory.filePath("out")
        let destination = try Destination(out, options: destinationOptions)
        defer { destination.close() }
        let victim = setup.victim.path
        // After the file is written: `a/b` and `c` move aside, and hard links to the victim take their names.
        let source = ActionSource([1, 2, 3]) {
            _ = rename(out.string + "/a/b", out.string + "/moved-b")
            _ = link(victim, out.string + "/a/b")
            _ = rename(out.string + "/c", out.string + "/moved-c")
            _ = link(victim, out.string + "/c")
        }
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        settings.writers = 1
        let times = EntryTimes(modification: Timestamp(seconds: 1_000_000_000))
        let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ActionSource>) throws(DiskError) in
            try withPath("a") { path throws(DiskError) in try planner.directory(path, metadata: EntryMetadata(mode: 0o750, times: times)) }
            try withPath("a/b") { path throws(DiskError) in try planner.directory(path, metadata: EntryMetadata(mode: 0o711, times: times)) }
            try withPath("c") { path throws(DiskError) in try planner.directory(path, metadata: EntryMetadata(mode: 0o777, times: times)) }
            _ = try await planFile(&planner, "a/b/f", index: 0, size: 3)
        }
        var info = Foundation.stat()
        #expect(stat(victim, &info) == 0 && info.st_mode & 0o7777 == 0o600 && info.modificationTimespec.tv_sec != 1_000_000_000)
        if resolution == .paths {
            #expect(report.failures.contains { $0.path == "a/b" } && report.failures.contains { $0.path == "c" }, "\(report.failures.map(\.path))")
        }
        try setup.checkOutside()
    }

    /// Devices are refused unless allowed (and then made only by root).
    @Test func refusesDevices() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let source = ArraySource([])
        await #expect(throws: ExtractionError<DiskError, DecodingFailure>.self) {
            try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                try withPath("null") { path throws(DiskError) in try planner.specialFile(path, .characterDevice(0x0300_0002)) }
            }
        }
        var options = DestinationOptions()
        options.allowsDevices = true
        let allowed = try Destination(directory.filePath("allowed"), options: options)
        defer { allowed.close() }
        let made = try withPath("null") { try allowed.makeSpecialFile($0, .characterDevice(0x0300_0002)) }
        #expect(made == (geteuid() == 0 ? .made : .skipped))
    }

    /// Concurrent extractions never change the process's umask (it's read with `getumask()`, never set).
    @Test func concurrentExtractionsKeepTheUmask() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let mask = Umask.current
        try await withThrowingTaskGroup { group in
            for index in 0..<8 {
                group.addTask {
                    let destination = try Destination(directory.filePath("out\(index)"))
                    defer { destination.close() }
                    try await extract((0..<50).map { ("f\($0)", [UInt8(truncatingIfNeeded: $0)]) }, into: destination, metadata: EntryMetadata(mode: 0o666))
                }
            }
            try await group.waitForAll()
        }
        #expect(Umask.current == mask)
        #expect(try readItem(at: directory.path("out3/f7")).mode == 0o666 & ~UInt16(mask))
    }
}

/// One file's contents, after which it plays another user: the file just written is unlinked and a hard link to
/// `victim` put at its path (its writer still finishes the file it made, through its descriptor).
/// One file's bytes, and an action run after they're written.
final class ActionSource: ContentSource, Sendable {
    let bytes: [UInt8]
    let action: @Sendable () -> Void

    init(_ bytes: [UInt8], after action: @escaping @Sendable () -> Void) {
        self.bytes = bytes
        self.action = action
    }

    func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<Never>) {
        let bytes = bytes
        do throws(DiskError) {
            try await output.write(bytes.span.bytes)
        } catch {
            throw .disk(error)
        }
        action()
    }

    func release(_ contents: Int) {}
}

final class SwappingSource: ContentSource, @unchecked Sendable {
    // Unchecked: immutable after `init`.
    let bytes: [UInt8]
    let path: String
    let victim: String
    /// The victim's own name unlinked after: it has one name, at `path`.
    let movesVictim: Bool

    init(_ bytes: [UInt8], path: String, victim: String, movesVictim: Bool = false) {
        self.bytes = bytes
        self.path = path
        self.victim = victim
        self.movesVictim = movesVictim
    }

    func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<Never>) {
        let bytes = bytes
        do throws(DiskError) {
            let span = bytes.span.bytes
            try await output.write(span)
        } catch {
            throw .disk(error)
        }
        _ = unlink(path)
        _ = link(victim, path)
        if movesVictim { _ = unlink(victim) }
    }

    func release(_ contents: Int) {}
}
