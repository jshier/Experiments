import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Every entry kind and metadata item through the synchronous API (``Destination``, ``FileWriter``), and the call
/// ordering rules.
@Suite(.diskLifetimes) struct DestinationTests {
    @Test(.needs(.creationTimes)) func writesFilesWithParentsModesAndTimes() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.permissions = .exact
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        var writer = FileWriter(destination)
        let bytes = testBytes(10_000, seed: 1, compressible: true)
        let times = EntryTimes(modification: Timestamp(seconds: 1_000_000_000, nanoseconds: 123), creation: Timestamp(seconds: 900_000_000))
        try withPath("a/b/c.txt") { path in
            try writer.writeFile(path, contents: bytes.span.bytes, metadata: EntryMetadata(mode: 0o640, times: times))
        }
        let url = directory.path("out/a/b/c.txt")
        let item = try readItem(at: url)
        #expect(item.contents == bytes)
        #expect(item.mode == 0o640)
        let info = stat(url)!
        #expect(info.modificationTimespec.tv_sec == 1_000_000_000 && info.modificationTimespec.tv_nsec == 123)
        #expect(info.creationTimespec.tv_sec == 900_000_000)
    }

    @Test func appliesTheUmaskWithoutChangingIt() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let mask = Umask.current
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var writer = FileWriter(destination)
        try withPath("f") { try writer.writeFile($0, contents: ([1, 2, 3] as [UInt8]).span.bytes, metadata: EntryMetadata(mode: 0o777)) }
        #expect(try readItem(at: directory.path("out/f")).mode == 0o777 & ~UInt16(mask))
        #expect(Umask.current == mask)
    }

    @Test(arguments: [false, true])
    func stripsSpecialBitsUnlessKept(_ keep: Bool) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.permissions = .exact
        options.keepsSpecialBits = keep
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        var writer = FileWriter(destination)
        try withPath("setuid") { try writer.writeFile($0, contents: ([1] as [UInt8]).span.bytes, metadata: EntryMetadata(mode: 0o4755)) }
        try withPath("sticky-dir") { try destination.makeDirectory($0, metadata: EntryMetadata(mode: 0o1777)) }
        try withPath("sticky-dir") { try destination.finishDirectory($0, metadata: EntryMetadata(mode: 0o1777)) }
        #expect(try readItem(at: directory.path("out/setuid")).mode == (keep ? 0o4755 : 0o755))
        #expect(try readItem(at: directory.path("out/sticky-dir")).mode == (keep ? 0o1777 : 0o777))
    }

    @Test func ignoresOwnersUnlessRootAndAsked() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.restoresOwnership = true
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        var writer = FileWriter(destination)
        // Root's own file: as a user, the owner isn't restored (and isn't an error).
        try withPath("owned") { try writer.writeFile($0, contents: ([1] as [UInt8]).span.bytes, metadata: EntryMetadata(owner: Owner(user: 0, group: 0))) }
        let info = stat(directory.path("out/owned"))!
        if geteuid() != 0 { #expect(info.st_uid == geteuid()) } else { #expect(info.st_uid == 0) }
    }

    /// `UF_COMPRESSED` sets the modification time to now when set by `fchflags`: in Disk's one `fsetattrlist` the
    /// archived time stays, for every codec and form; and locking flags don't stop the times.
    @Test(.needs(.fileFlags, .fileCompression), arguments: [StoragePolicy.appleArchive, .appleArchiveLZFSE, .lzvnForks, .zlibInline])
    func timesSurviveFlags(_ policy: StoragePolicy) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var writer = FileWriter(destination)
        let times = EntryTimes(modification: Timestamp(seconds: 1_234_567_890, nanoseconds: 5))
        for (name, size) in [("small", 2_000), ("fork", 300_000), ("batches", 1_100_000)] {
            let bytes = testBytes(size, seed: UInt64(size), compressible: true)
            let form = try withPath(name) {
                try writer.writeFile($0, contents: bytes.span.bytes, metadata: EntryMetadata(times: times, flags: FileFlags.hidden.rawValue), storage: .compressed(policy))
            }
            let url = directory.path("out/\(name)")
            let info = stat(url)!
            #expect(info.modificationTimespec.tv_sec == 1_234_567_890, "\(name) \(form)")
            #expect(info.fileFlags & FileFlags.hidden.rawValue != 0)
            #expect(try readItem(at: url).contents == bytes, "\(name)")
            if form != .plain { #expect(info.fileFlags & FileFlags.compressed.rawValue != 0) }
        }
        try withPath("locked") {
            try writer.writeFile($0, contents: ([1, 2] as [UInt8]).span.bytes, metadata: EntryMetadata(times: times, flags: FileFlags.immutable.rawValue))
        }
        let locked = stat(directory.path("out/locked"))!
        #expect(locked.modificationTimespec.tv_sec == 1_234_567_890)
        #expect(locked.fileFlags & FileFlags.immutable.rawValue != 0)
        // So the directory can be removed.
        #expect(throws: Never.self) { try FileFlags.set([], onItemAt: directory.path("out/locked").path) }
    }

    /// Flags alone (a compressed file with no times) go through `fchflags`; with attachments, the writer sets only
    /// `UF_COMPRESSED` (alone: `fchflags`, which sets the modification time to now) and the pass after the writers sets
    /// the times afterwards, in one `fsetattrlist`: the archived time stays.
    @Test(.needs(.fileFlags, .fileCompression, .extendedAttributes)) func flagsAloneThenTimes() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        var writer = FileWriter(destination)
        let bytes = testBytes(2_000, seed: 5, compressible: true)
        let form = try withPath("bare") { try writer.writeFile($0, contents: bytes.span.bytes, storage: .compressed(.appleArchive)) }
        #expect(form == .inline)
        #expect(stat(directory.path("out/bare"))!.fileFlags & FileFlags.compressed.rawValue != 0)
        #expect(try readItem(at: directory.path("out/bare")).contents == bytes)

        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.example.tag", value: ([7] as [UInt8]).span.bytes)
        let attributes = blob.bytes
        let source = ArraySource([bytes, testBytes(300_000, seed: 6, compressible: true)])
        let times = EntryTimes(modification: Timestamp(seconds: 1_234_567_890))
        try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for (index, name) in ["inline", "fork"].enumerated() {
                let token = try await planFile(&planner, name, index: index, size: source.files[index].count, metadata: EntryMetadata(times: times),
                                               storage: .compressed(.appleArchive), attachments: true)
                try planner.addExtendedAttributes(attributes.span.bytes, to: token)
            }
        }
        for (index, name) in ["inline", "fork"].enumerated() {
            let url = directory.path("out/\(name)")
            let info = stat(url)!
            #expect(info.modificationTimespec.tv_sec == 1_234_567_890, "\(name)")
            #expect(info.fileFlags & FileFlags.compressed.rawValue != 0, "\(name)")
            #expect(extendedAttribute("com.example.tag", of: url) == kept([7], .extendedAttributes))
            #expect(try readItem(at: url).contents == source.files[index])
        }
    }

    /// A file archived read-only still gets its extended attributes (set while it's owner-writable).
    @Test func extendedAttributesOnAReadOnlyFile() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.permissions = .exact
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        // Through the scheduler: attachments wait for the writers, then the mode.
        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.example.tag", value: ([7, 8, 9] as [UInt8]).span.bytes)
        blob.append(name: "com.example.empty", value: [UInt8]().span.bytes)
        let attributes = blob.bytes
        let arraySource = ArraySource([Array("read only".utf8)])
        try await Extraction.run(into: destination, source: arraySource) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            let token = try await planFile(&planner, "ro", index: 0, size: 9, metadata: EntryMetadata(mode: 0o444), attachments: true)
            try planner.addExtendedAttributes(attributes.span.bytes, to: token)
        }
        let url = directory.path("out/ro")
        #expect(try readItem(at: url).mode == 0o444)
        #expect(extendedAttribute("com.example.tag", of: url) == kept([7, 8, 9], .extendedAttributes))
        #expect(extendedAttribute("com.example.empty", of: url) == kept([], .extendedAttributes))
    }

    /// Attachments by path come after the file's writer gave it its own mode: one that denies its owner read (0o200)
    /// failed to open ("Permission denied") and failed the extraction; one that denies everything (0o000) too. Opened
    /// write-only, or after its owner's read is lent by path, and its mode put back.
    @Test(arguments: [mode_t(0o200), 0o000, 0o400])
    func attachmentsByPathOnAFileItsOwnerCantRead(_ mode: mode_t) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.permissions = .exact
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.example.tag", value: ([7] as [UInt8]).span.bytes)
        try await Extraction.run(into: destination, source: ArraySource([[1, 2, 3]])) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, "f", index: 0, size: 3, metadata: EntryMetadata(mode: UInt16(mode)))
            try withPath("f") { path throws(DiskError) in
                try planner.addAttachments(attributes: blob.bytes.span.bytes, accessControlList: RawSpan(), toPath: path)
            }
        }
        let path = directory.path("out/f").path(percentEncoded: false)
        #expect(stat(directory.path("out/f")).map { $0.st_mode & 0o7777 } == mode)
        _ = chmod(path, 0o600)
        #expect(extendedAttribute("com.example.tag", of: path) == kept([7], .extendedAttributes))
    }

    /// A folder opened beneath a destination: made with its parents and quarantined as the rest, never through a link; and one nothing
    /// was put in removed again, with only the parents made for it.
    @Test func opensFoldersBeneath() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: Array("0081;673e3000;Safari;11111111-2222-3333-4444-555555555555".utf8))
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        #expect(mkdir(directory.path("out/there").path(percentEncoded: false), 0o755) == 0)
        #expect(symlink("/tmp", directory.path("out/link").path(percentEncoded: false)) == 0)
        try withPath("there/a/b") { path throws(DiskError) in
            let folder = try destination.beneath(path)
            let isQuarantined = extendedAttribute("com.apple.quarantine", of: directory.path("out/there/a/b").path(percentEncoded: false)) != nil
            #expect(isQuarantined == TestDisk.current.has(.extendedAttributes))
            #expect(extendedAttribute("com.apple.quarantine", of: directory.path("out/there").path(percentEncoded: false)) == nil)
            try withPath("c") { inner throws(DiskError) in try folder.makeDirectory(inner) }
            // It holds something: it stays.
            destination.finish(folder, at: path, removingUnused: true)
            #expect(stat(directory.path("out/there/a/b/c")) != nil)
            #expect(rmdir(directory.path("out/there/a/b/c").path(percentEncoded: false)) == 0)
            // There already: not this one's to remove.
            try destination.finish(destination.beneath(path), at: path, removingUnused: true)
            #expect(stat(directory.path("out/there/a/b")) != nil)
        }
        try withPath("there/x/y") { path throws(DiskError) in try destination.finish(destination.beneath(path), at: path, removingUnused: true) }
        #expect(stat(directory.path("out/there/x")) == nil)
        #expect(stat(directory.path("out/there")) != nil)
        try withPath("link/z") { path throws(DiskError) in
            #expect(throws: DiskError.self) { try destination.beneath(path).close() }
        }
        try withPath("link") { path throws(DiskError) in
            #expect(throws: DiskError.self) { try destination.beneath(path).close() }
        }
    }

    /// Directories are finished together but for those that end closed to their owner, which come after everything in them: every one,
    /// at whatever depth and in whatever order the archive lists it, has its own mode, time, and attribute at the end.
    @Test(arguments: [1, 6]) func finishesDirectoriesInsideClosedOnes(_ width: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.permissions = .exact
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        // Closed ones at the top, in the middle, and at the bottom, one in another, among enough open ones for several workers.
        var modes: [String: mode_t] = [:]
        for top in 0..<6 {
            modes["t\(top)"] = top % 3 == 0 ? 0o000 : 0o755
            for middle in 0..<5 {
                modes["t\(top)/m\(middle)"] = middle == 1 ? 0o600 : middle == 2 ? 0o555 : 0o711
                for bottom in 0..<3 {
                    modes["t\(top)/m\(middle)/b\(bottom)"] = bottom == 0 ? 0o000 : 0o700
                }
            }
        }
        let names = modes.keys.sorted()
        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.example.tag", value: ([7] as [UInt8]).span.bytes)
        var settings = ExtractionSettings()
        settings.passWidth = width
        let files = names.map { Array($0.utf8) }
        try await Extraction.run(into: destination, source: ArraySource(files), settings: settings) { (planner: inout Planner<ArraySource>) async throws(DiskError) in
            // The archive's order: a folder before or after what's in it.
            for (index, name) in names.enumerated() {
                let metadata = EntryMetadata(mode: UInt16(modes[name]!), times: EntryTimes(modification: Timestamp(seconds: 1_500_000_000 + Int64(index))))
                if index % 2 == 0 { _ = try await planFile(&planner, name + "/file", index: index, size: files[index].count) }
                try withPath(name) { path throws(DiskError) in
                    let token = try planner.directory(path, metadata: metadata, attachments: index % 4 == 0)
                    if index % 4 == 0 { try planner.addExtendedAttributes(blob.bytes.span.bytes, to: token) }
                }
                if index % 2 != 0 { _ = try await planFile(&planner, name + "/file", index: index, size: files[index].count) }
            }
        }
        // From the top, each opened once it's checked.
        for (index, name) in names.enumerated() {
            let url = directory.path("out/" + name), path = url.path(percentEncoded: false)
            #expect(stat(url).map { $0.st_mode & 0o7777 } == modes[name], "\(name)")
            #expect(try readItem(at: url, including: .modification).modification?.seconds == 1_500_000_000 + index, "\(name)")
            _ = chmod(path, 0o755)
            #expect((extendedAttribute("com.example.tag", of: path) != nil) == (index % 4 == 0 && kept([7], .extendedAttributes) != nil), "\(name)")
            #expect(try readItem(at: directory.path("out/" + name + "/file")).contents == files[index])
        }
    }

    /// Folders already there without their owner's permissions are lent them while a folder beneath is open, and get their modes back; one
    /// whose mode was set meanwhile keeps it.
    @Test func putsBackTheModesOfFoldersOnTheWayBeneath() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        func mode(_ name: String) -> mode_t? { stat(directory.path("out/" + name)).map { $0.st_mode & 0o7777 } }
        try withPath("a/b/c") { path throws(DiskError) in try destination.makeDirectory(path) }
        for name in ["a/b/c", "a/b", "a"] {
            #expect(chmod(directory.path("out/" + name).path(percentEncoded: false), 0o500) == 0)
        }
        try withPath("a/b/c") { path throws(DiskError) in
            let folder = try destination.beneath(path)
            try withPath("new") { inner throws(DiskError) in try folder.makeDirectory(inner) }
            #expect(chmod(directory.path("out/a/b").path(percentEncoded: false), 0o755) == 0)
            destination.finish(folder, at: path)
        }
        #expect(mode("a") == 0o500 && mode("a/b") == 0o755 && mode("a/b/c") == 0o500)
        #expect(stat(directory.path("out/a/b/c/new")) != nil)
        try withPath("a/b/c") { path throws(DiskError) in
            let above = withPath("a/b") { destination.isSameFolder(path, $0) }, folded = withPath("A/b/C") { destination.isSameFolder(path, $0) }
            #expect(!above && folded == !destination.isCaseSensitive)
        }
        for name in ["a", "a/b/c"] {
            _ = chmod(directory.path("out/" + name).path(percentEncoded: false), 0o755)
        }
    }

    /// A file's resource fork given by path, after its writer gave it its times (`ditto`'s and `pkgbuild`'s `._NAME`): writing the fork
    /// changes the modification time, and the file's own is put back; for a hard-linked file given its fork under each name too.
    @Test(.needs(.extendedAttributes), arguments: [mode_t(0o644), 0o444]) func forksByPathLeaveTheFilesTime(_ mode: mode_t) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.permissions = .exact
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.apple.ResourceFork", value: SampleBytes.random(300).span.bytes)
        let time = Timestamp(seconds: 1_577_934_245)
        let metadata = EntryMetadata(mode: UInt16(mode), times: EntryTimes(modification: time))
        try await Extraction.run(into: destination, source: ArraySource([[1, 2], [3]])) { (planner: inout Planner<ArraySource>) async throws(DiskError) in
            _ = try await planFile(&planner, "f", index: 0, size: 2, metadata: metadata)
            _ = try await planFile(&planner, "linked", index: 1, size: 1, metadata: metadata)
            try withPath("link") { link throws(DiskError) in
                try withPath("linked") { target throws(DiskError) in try planner.hardLink(link, toPath: target) }
            }
            for name in ["f", "linked", "link"] {
                try withPath(name) { path throws(DiskError) in
                    try planner.addAttachments(attributes: blob.bytes.span.bytes, accessControlList: RawSpan(), toPath: path)
                }
            }
        }
        for name in ["f", "linked", "link"] {
            let info = try #require(stat(directory.path("out/" + name)))
            #expect(try readItem(at: directory.path("out/" + name), including: .modification).modification?.seconds == 1_577_934_245, "\(name)")
            #expect(info.st_mode & 0o7777 == mode)
            #expect(extendedAttribute("com.apple.ResourceFork", of: directory.path("out/" + name).path(percentEncoded: false))?.count == 300)
        }
    }

    /// A folder's own attributes given by path (`._NAME`, in `ditto`'s cpio and `pkgbuild`'s payloads), with items in it: its link
    /// count, which counts them, isn't other names' (it was refused as replaced).
    @Test(arguments: [mode_t(0o755), 0o555])
    func attachmentsByPathOnAFolderWithItems(_ mode: mode_t) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.permissions = .exact
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        var blob = ExtendedAttributeBlob()
        blob.append(name: "com.example.tag", value: ([7] as [UInt8]).span.bytes)
        try await Extraction.run(into: destination, source: ArraySource([[1], [2]])) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            try withPath("d") { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: UInt16(mode))) }
            try withPath("d/e") { path throws(DiskError) in _ = try planner.directory(path) }
            _ = try await planFile(&planner, "d/f", index: 0, size: 1)
            _ = try await planFile(&planner, "d/e/g", index: 1, size: 1)
            try withPath("d") { path throws(DiskError) in
                try planner.addAttachments(attributes: blob.bytes.span.bytes, accessControlList: RawSpan(), toPath: path)
            }
        }
        #expect(stat(directory.path("out/d")).map { $0.st_mode & 0o7777 } == mode)
        #expect(extendedAttribute("com.example.tag", of: directory.path("out/d").path(percentEncoded: false)) == kept([7], .extendedAttributes))
        _ = chmod(directory.path("out/d").path(percentEncoded: false), 0o755)
    }

    /// A directory the user already had, read-only (0o555), is lent its owner's permissions for an archive's files to
    /// go in: it stayed 0o755 for good. Its own mode is put back at the end (after a failure too), unless the archive
    /// lists it (then the listing's mode is set).
    @Test func putsBackTheModesOfDirectoriesThatWereThere() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.filePath("out")
        #expect(mkdir(out.string, 0o755) == 0)
        for name in ["docs", "docs/deeper", "listed", "failing"] {
            #expect(mkdir(out.string + "/" + name, 0o755) == 0)
        }
        for name in ["docs/deeper", "docs", "listed", "failing"] {
            #expect(chmod(out.string + "/" + name, 0o555) == 0)
        }
        let destination = try Destination(out)
        defer { destination.close() }
        try await extract([("docs/new.txt", [1]), ("docs/deeper/more.txt", [2]), ("listed/x", [3])], into: destination)
        try await Extraction.run(into: destination, source: ArraySource([[4]])) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, "listed/y", index: 0, size: 1)
            try withPath("listed") { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: 0o750)) }
        }
        let failing = ArraySource([[5]])
        await #expect(throws: ExtractionError<DiskError, DecodingFailure>.self) {
            try await Extraction.run(into: destination, source: failing) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                _ = try await planFile(&planner, "failing/z", index: 0, size: 1)
                throw .refused("the plan's own failure")
            }
        }
        for (name, mode) in [("docs", mode_t(0o555)), ("docs/deeper", 0o555), ("listed", 0o750 & ~Umask.current), ("failing", 0o555)] {
            #expect(stat(directory.path("out/" + name)).map { $0.st_mode & 0o7777 } == mode, "\(name)")
        }
        #expect(try readItem(at: directory.path("out/docs/deeper/more.txt")).contents == [2])
    }

    @Test func makesLinksAndSpecialFiles() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.permissions = .exact
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        var writer = FileWriter(destination)
        try withPath("dir/file") { try writer.writeFile($0, contents: ([1, 2, 3] as [UInt8]).span.bytes) }
        let times = EntryTimes(modification: Timestamp(seconds: 1_111_111_111))
        try withPath("dir/link") { try destination.makeSymbolicLink($0, to: Array("file".utf8).span.bytes, metadata: EntryMetadata(mode: 0o644, times: times)) }
        try withPath("dir/second") { second in try withPath("dir/file") { try destination.makeHardLink(second, to: $0) } }
        try withPath("pipe") { try destination.makeSpecialFile($0, .fifo, metadata: EntryMetadata(mode: 0o640)) }
        let link = try readItem(at: directory.path("out/dir/link"), including: .modification)
        #expect(link.kind == .symbolicLink && link.linkTarget == "file" && link.mode == (kept(0o644, .symbolicLinkModes) ?? 0o777) && link.modification?.seconds == 1_111_111_111)
        #expect(stat(directory.path("out/dir/second"))!.st_ino == stat(directory.path("out/dir/file"))!.st_ino)
        let pipe = try readItem(at: directory.path("out/pipe"))
        #expect(pipe.kind == .fifo && pipe.mode == 0o640)
        // Devices: refused unless allowed.
        #expect(throws: DiskError.self) { try withPath("null") { try destination.makeSpecialFile($0, .characterDevice(0x0300_0002)) } }
    }

    @Test(.needs(.extendedAttributes)) func quarantinesEverythingAsTheArchive() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = directory.path("archive.aar")
        try Data([1, 2, 3]).write(to: archive)
        let value = Array("0081;6720ab00;Safari;".utf8)
        #expect(throws: Never.self) { try ExtendedAttributes.set("com.apple.quarantine", to: value, onItemAt: archive.path) }
        var options = DestinationOptions()
        options.quarantine = Quarantine(copyingFrom: FilePath(archive.path))
        options.quarantinesDestination = true
        #expect(options.quarantine?.value == value)
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        var writer = FileWriter(destination)
        try withPath("d/f") { try writer.writeFile($0, contents: ([1] as [UInt8]).span.bytes) }
        try withPath("d") { try destination.finishDirectory($0, metadata: EntryMetadata()) }
        try withPath("d/l") { try destination.makeSymbolicLink($0, to: Array("f".utf8).span.bytes) }
        for path in ["out", "out/d", "out/d/f", "out/d/l"] {
            #expect(extendedAttribute("com.apple.quarantine", of: directory.path(path)) == kept(value, .extendedAttributes), "\(path)")
        }
    }

    @Test func existingItemPolicies() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for policy in [ExistingItemPolicy.fail, .replace, .skip] {
            var options = DestinationOptions()
            options.existingItems = policy
            let destination = try Destination(directory.filePath("\(policy)"), options: options)
            defer { destination.close() }
            var writer = FileWriter(destination)
            try withPath("f") { try writer.writeFile($0, contents: ([1] as [UInt8]).span.bytes) }
            let result = Result { try withPath("f") { try writer.writeFile($0, contents: ([2, 2] as [UInt8]).span.bytes) } }
            let contents = try readItem(at: directory.path("\(policy)/f")).contents
            switch policy {
            case .fail:
                #expect(throws: DiskError.self) { try result.get() }
                #expect(contents == [1])
            case .replace:
                #expect(try result.get() == .plain)
                #expect(contents == [2, 2])
            case .skip:
                #expect(try result.get() == .skipped)
                #expect(contents == [1])
            }
        }
    }

    @Test func stagesAndPublishesUniquely() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let final = directory.filePath("Archive")
        var published: [String] = []
        for round in 0..<3 {
            let staging = try Destination.staging(for: final)
            #expect(staging.path.lastComponent!.string.hasPrefix(".Archive.partial-"))
            var writer = FileWriter(staging)
            try withPath("file\(round)") { try writer.writeFile($0, contents: ([UInt8(round)] as [UInt8]).span.bytes) }
            try published.append(staging.publish(as: final).lastComponent!.string)
        }
        #expect(published == ["Archive", "Archive 2", "Archive 3"])
        #expect(try readItem(at: directory.path("Archive 3/file2")).contents == [2])
        // Discarding removes the staging tree, read-only parts included (in the background: waited for here).
        let staging = try Destination.staging(for: final)
        try withPath("ro") { try staging.makeDirectory($0, metadata: EntryMetadata(mode: 0o500)) }
        try withPath("ro") { try staging.finishDirectory($0, metadata: EntryMetadata(mode: 0o500)) }
        await staging.discard()?.wait()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).sorted() == ["Archive", "Archive 2", "Archive 3"])
    }
}

@Suite(.diskLifetimes) struct ClientHooksTests {
    /// `existingItem(at:)` sees what's there, never through a link (NativeZip's freshen and "replace?" questions).
    @Test func reportsExistingItems() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let out = directory.path("out")
        try FileManager.default.createDirectory(at: out.appending(path: "dir"), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: out.appending(path: "dir/file"))
        try FileManager.default.createSymbolicLink(atPath: out.appending(path: "link").path, withDestinationPath: "dir")
        let destination = try Destination(FilePath(out.path))
        defer { destination.close() }
        #expect(try withPath("dir/file") { try destination.existingItem(at: $0) }?.kind == .file)
        #expect(try withPath("dir/file") { try destination.existingItem(at: $0) }?.size == 3)
        #expect(try withPath("dir") { try destination.existingItem(at: $0) }?.kind == .directory)
        #expect(try withPath("link") { try destination.existingItem(at: $0) }?.kind == .symbolicLink)
        #expect(try withPath("missing") { try destination.existingItem(at: $0) } == nil)
        #expect(throws: DiskError.self) { try withPath("link/file") { try destination.existingItem(at: $0) } }
    }

    /// Each file's source call knows its writer, for state kept per writer (a decoder each).
    @Test func tellsTheSourceItsWriter() async throws {
        final class IndexSource: ContentSource, @unchecked Sendable {
            let seen = RelaxedCounter()
            let writers: Int
            init(writers: Int) { self.writers = writers }
            func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<Never>) {
                if output.writerIndex >= 0, output.writerIndex < writers { seen.add() }
                try await EntryError<Never>.fromDisk { () async throws(DiskError) in
                    try await output.write(([UInt8(truncatingIfNeeded: contents)] as [UInt8]).span.bytes)
                }
            }

            func release(_ contents: Int) {}
        }
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = ExtractionSettings()
        options.writers = 3
        let source = IndexSource(writers: 3)
        let destination = try Destination(directory.filePath("out"))
        try await Extraction.run(into: destination, source: source, settings: options) { (planner: inout Planner<IndexSource>) throws(DiskError) in
            for index in 0..<100 {
                _ = try await planFile(&planner, "f\(index)", index: index, size: 1)
            }
        }
        destination.close()
        #expect(source.seen.value == 100)
    }
}

/// Mappings on a volume where a truncated mapping faults (an exFAT disk image: `hdiutil`, about 2 s).
@Suite(.bulk, .diskLifetimes) struct MappingBulkTests {
    /// ``FilesTests/mapsACopyOfAFileCutShortMeanwhile()`` with the cut delayed, to catch the copy at other points.
    @Test func mapsACopyOfAFileCutShortAfterADelay() throws {
        try FilesTests.mapCopiesCutShort(delays: [200, 1_000, 4_000])
    }

    /// On exFAT, `.automatic` maps a private copy: the file truncated under it, every page still reads its bytes (the
    /// file itself mapped would raise `SIGBUS` on 675 of 676 pages past the new end: RESULTS.md, 2026-11-23).
    @Test(.needs(.diskImages), .timeLimit(.minutes(1))) func mapsACopyWhereTruncationFaults() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        // `TestVolume`: its `hdiutil create` and `attach` are retried (they fail now and then while parallel suites make
        // images).
        let volume = try TestVolume(.exFAT, in: directory.url)
        defer { volume.remove() }
        let bytes = testBytes(16 << 20, seed: 14, compressible: false)
        let file = volume.path("archive")
        try Data(bytes).write(to: file)
        let mapped = try MappedFile(path: FilePath(file.path), access: .sequential)
        #expect(mapped.isPrivateCopy)
        #expect(truncate(file.path, 4_096) == 0)
        #expect(Array(mapped.buffer(0..<mapped.count)) == bytes)
    }

    /// On an APFS disk image, a truncated mapping keeps its bytes (``MappedFile/Source/automatic`` maps the file
    /// itself), but the image can go away under it (`MNT_REMOVABLE`): ``InputFile/mappingCanFault``. And exFAT's can
    /// on both counts.
    @Test(.needs(.diskImages), .timeLimit(.minutes(1))) func mappingsOnDiskImagesCanFault() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for kind in [TestVolume.FileSystem.apfs, .exFAT] {
            let volume = try TestVolume(kind, in: directory.url)
            defer { volume.remove() }
            let path = volume.path("archive")
            try Data([1, 2, 3]).write(to: path)
            let file = try InputFile(FilePath(path.path))
            defer { file.close() }
            #expect(file.mappingCanFault, "\(kind)")
            let mapped = try MappedFile(path: FilePath(path.path))
            #expect(mapped.isPrivateCopy == (kind == .exFAT), "\(kind)")
        }
    }
}

@Suite(.diskLifetimes) struct TreeRemovalTests {
    /// Removes read-only directories, locked files, and links (not what they point at).
    @Test func removesExtractedTrees() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let outside = directory.path("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appending(path: "keep"))
        let tree = directory.path("tree")
        try FileManager.default.createDirectory(at: tree.appending(path: "a/b"), withIntermediateDirectories: true)
        try Data([1]).write(to: tree.appending(path: "a/b/locked"))
        // Locked where the platform has flags; read-only directories and links everywhere.
        if FileFlags.isSupported {
            #expect(throws: Never.self) { try FileFlags.set(.immutable, onItemAt: tree.appending(path: "a/b/locked").path) }
        }
        try FileManager.default.createSymbolicLink(atPath: tree.appending(path: "a/out").path, withDestinationPath: outside.path)
        #expect(chmod(tree.appending(path: "a/b").path, 0o500) == 0)
        #expect(chmod(tree.appending(path: "a").path, 0o500) == 0)
        TreeRemoval.remove(tree.path)
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["keep"])
    }

    /// What an archive can leave behind is discarded with the staging directory it's in: folders and files that are locked, or that deny
    /// their owner everything, empty ones and full ones, at any level.
    @Test(arguments: ["closed", "locked"]) func discardsWhatResists(_ kind: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let staging = try Destination.staging(for: directory.filePath("Archive"))
        let flags = FileFlags.isSupported ? FileFlags.immutable.rawValue : 0
        let report = try await Extraction.run(into: staging, source: ArraySource([[1]])) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            for (name, metadata) in [("closed", EntryMetadata(mode: 0o000)), ("locked", EntryMetadata(flags: flags))] where name == kind {
                for folder in ["\(name)", "\(name)/\(name)", "\(name)/\(name)/empty"] {
                    try withPath(folder) { path throws(DiskError) in _ = try planner.directory(path, metadata: metadata) }
                }
                _ = try await planFile(&planner, "\(name)/\(name)/file", index: 0, size: 1, metadata: metadata)
                try withPath("\(name)/link") { path throws(DiskError) in _ = try planner.symbolicLink(path, target: Array("file".utf8).span.bytes) }
            }
        }
        #expect(report.files == 1 && report.failures.isEmpty, "\(report.failures)")
        await staging.discard()?.wait()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path(percentEncoded: false)).isEmpty)
    }
}

@Suite(.diskLifetimes) struct QuarantineTests {
    /// Directories' quarantines went by the destination's absolute path (taken when it was opened): renamed during the
    /// extraction, it failed (`ENOENT`), and another directory at its old path got the quarantine. Each goes through a
    /// descriptor from the destination's now.
    @Test func quarantinesDirectoriesOfADestinationRenamedMeanwhile() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let value = Array("0083;673e3000;Safari;".utf8)
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: value)
        let out = directory.filePath("out")
        let destination = try Destination(out, options: options)
        defer { destination.close() }
        let source = ArraySource([[1, 2, 3], [4]])
        try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, "sub/f", index: 0, size: 3)
            try withPath("listed") { path throws(DiskError) in _ = try planner.directory(path) }
            _ = try await planFile(&planner, "listed/g", index: 1, size: 1)
            // Moved, and another directory made where it was, with the same names in it.
            _ = rename(out.string, directory.filePath("moved").string)
            _ = mkdir(out.string, 0o755)
            _ = mkdir(out.string + "/sub", 0o755)
            _ = mkdir(out.string + "/listed", 0o755)
        }
        for path in ["moved/sub", "moved/listed", "moved/sub/f", "moved/listed/g"] {
            #expect(extendedAttribute("com.apple.quarantine", of: directory.path(path)) == kept(value, .extendedAttributes), "\(path)")
        }
        for path in ["out/sub", "out/listed"] {
            #expect(extendedAttribute("com.apple.quarantine", of: directory.path(path)) == nil, "\(path)")
        }
    }

    /// Directories made after the destination was renamed get the quarantine where they are: the planner sets it as it
    /// makes them, by the destination's identity (`/.vol/DEVICE/INODE/PATH`), never by its old path, where an impostor
    /// with the same names now is.
    @Test func quarantinesDirectoriesMadeAfterARename() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let value = Array("0083;673e3000;Safari;".utf8)
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: value)
        let out = directory.filePath("out")
        let destination = try Destination(out, options: options)
        defer { destination.close() }
        let source = ArraySource([[1], [2]])
        try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, "first", index: 0, size: 1)
            _ = rename(out.string, directory.filePath("moved").string)
            for path in ["", "/later", "/later/deeper", "/listed"] {
                _ = mkdir(out.string + path, 0o755)
            }
            _ = try await planFile(&planner, "later/deeper/f", index: 1, size: 1)
            try withPath("listed") { path throws(DiskError) in _ = try planner.directory(path) }
        }
        for path in ["moved/later", "moved/later/deeper", "moved/later/deeper/f", "moved/listed"] {
            #expect(extendedAttribute("com.apple.quarantine", of: directory.path(path)) == kept(value, .extendedAttributes), "\(path)")
        }
        for path in ["out/later", "out/later/deeper", "out/listed"] {
            #expect(extendedAttribute("com.apple.quarantine", of: directory.path(path)) == nil, "\(path)")
        }
    }

    #if DEBUG
    /// A quarantine refused once for a folder, as it's made, is set by the end: every folder and file has it, and the extraction doesn't fail.
    @Test(.needs(.extendedAttributes)) func directoriesAreQuarantinedAtTheEndAfterAnEarlyFailure() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let value = Array("0083;673e3000;Safari;".utf8)
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: value)
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let source = ArraySource([[1], [2], [3]])
        let faults = SyscallFaults(failing: [.setxattr: EIO], after: [.setxattr: 2])
        let report = try await faults.run {
            try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                _ = try await planFile(&planner, "a/b/c/one", index: 0, size: 1)
                _ = try await planFile(&planner, "d/e/two", index: 1, size: 1)
                try withPath("listed") { path throws(DiskError) in _ = try planner.directory(path) }
                _ = try await planFile(&planner, "f/three", index: 2, size: 1)
            }
        }
        #expect(faults.injected > 0)
        #expect(report.failures.isEmpty)
        for path in ["a", "a/b", "a/b/c", "a/b/c/one", "d", "d/e", "d/e/two", "listed", "f", "f/three"] {
            #expect(extendedAttribute("com.apple.quarantine", of: directory.path("out/" + path)) == kept(value, .extendedAttributes), "\(path)")
        }
    }
    #endif

    /// Parents an archive doesn't list are made on the way to its files: with a quarantine they get it too (files and
    /// listed directories always did), in both directory resolutions; the destination itself only when asked.
    @Test(arguments: [DirectoryResolution.paths, .descriptors])
    func quarantinesUnlistedParents(resolution: DirectoryResolution) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let value = Array("0083;673e3000;Safari;".utf8)
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: value)
        options.directoryResolution = resolution
        let destination = try Destination(directory.filePath("out"), options: options)
        defer { destination.close() }
        let source = ArraySource([[1], [2], [3]])
        let report = try await Extraction.run(into: destination, source: source) { (planner: inout Planner<ArraySource>) throws(DiskError) in
            _ = try await planFile(&planner, "a/b/c/one", index: 0, size: 1)
            // A directory listed after its contents made it: quarantined once more, harmlessly, with its metadata.
            try withPath("a/b") { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: 0o750)) }
            _ = try await planFile(&planner, "a/two", index: 1, size: 1)
            try withPath("listed") { path throws(DiskError) in _ = try planner.directory(path) }
            _ = try await planFile(&planner, "top", index: 2, size: 1)
            try withPath("x/y/link") { path throws(DiskError) in _ = try planner.symbolicLink(path, target: Array("../../top".utf8).span.bytes) }
        }
        #expect(report.files == 3 && report.directories == 2)
        for path in ["out/a", "out/a/b", "out/a/b/c", "out/a/b/c/one", "out/a/two", "out/listed", "out/top", "out/x", "out/x/y", "out/x/y/link"] {
            #expect(extendedAttribute("com.apple.quarantine", of: directory.path(path)) == kept(value, .extendedAttributes), "\(path)")
        }
        #expect(extendedAttribute("com.apple.quarantine", of: directory.path("out")) == nil)
        #expect(stat(directory.path("out/a/b")).map { $0.st_mode & 0o777 } == 0o750)
        // An unlisted parent keeps the mode `mkdir` gave it.
        #expect(stat(directory.path("out/a/b/c")).map { $0.st_mode & 0o777 } == 0o755 & ~Umask.current)
    }

    #if DEBUG
    /// A volume that can't hold extended attributes (`ENOTSUP`, `EOPNOTSUPP`: some network and FAT volumes) gets no
    /// quarantine, and that isn't a failure: every item is counted in the report instead (files, listed and unlisted
    /// directories, links, the destination itself). Any other error still fails the item.
    @Test(arguments: [ENOTSUP, EOPNOTSUPP, EIO])
    func quarantineOnAVolumeWithoutExtendedAttributes(_ code: Int32) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: Array("0083;673e3000;Safari;".utf8))
        let faults = SyscallFaults(failing: [.fsetxattr: code, .setxattr: code])
        let path = directory.filePath("out")
        let outcome: (Destination, ExtractionReport)? = try await faults.run { () async throws -> (Destination, ExtractionReport)? in
            let destination = try Destination(path, options: options)
            let source = ArraySource([[1], [2], [3]])
            var settings = ExtractionSettings()
            settings.stopsOnFirstFailure = false
            let report = try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<ArraySource>) throws(DiskError) in
                _ = try await planFile(&planner, "a/b/one", index: 0, size: 1, tag: 0)
                try withPath("a") { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: 0o750)) }
                _ = try await planFile(&planner, "two", index: 1, size: 1, tag: 1)
                _ = try await planFile(&planner, "three", index: 2, size: 1, tag: 2)
                try withPath("link") { path throws(DiskError) in _ = try planner.symbolicLink(path, target: Array("two".utf8).span.bytes) }
            }
            return (destination, report)
        }
        let (destination, report) = try #require(outcome)
        defer { destination.close() }
        if code == EIO {
            // Each item fails (the files and the link; directories fail in their pass).
            #expect(!report.failures.isEmpty && report.shortfalls.unquarantinedItems == 0)
            #expect(report.failures.allSatisfy { $0.error == .disk(.system("setxattr quarantine", path: $0.path, Errno(rawValue: EIO))) }, "\(report.failures)")
        } else {
            // one, two, three, link, a/b, and a (made as a parent, then listed: one item).
            #expect(report.failures.isEmpty, "\(report.failures)")
            #expect(report.files == 3 && report.symbolicLinks == 1)
            #expect(report.shortfalls == VolumeShortfalls(unquarantinedItems: 6) && destination.shortfalls.unquarantinedItems == 6, "\(report.shortfalls)")
            #expect(extendedAttribute("com.apple.quarantine", of: directory.path("out/two")) == nil)
            #expect(try readItem(at: directory.path("out/three")).contents == [3])
        }
        #expect(faults.injected > 0)
    }

    /// The destination itself on such a volume: opened, counted, not failed.
    @Test func quarantinedDestinationOnAVolumeWithoutExtendedAttributes() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: Array("0083;673e3000;Safari;".utf8))
        options.quarantinesDestination = true
        let path = directory.filePath("out")
        let faults = SyscallFaults(failing: [.fsetxattr: ENOTSUP, .setxattr: ENOTSUP])
        let destination = try faults.run { try Destination(path, options: options) }
        defer { destination.close() }
        #expect(destination.shortfalls.unquarantinedItems == 1)
        // A client's reopened destination counts into its caller's: the app reads its staging directory's count.
        let reopened = try destination.reopened(with: options)
        try faults.run {
            try withPath("dir") { try reopened.makeDirectory($0) }
            try withPath("dir") { try reopened.finishDirectory($0, metadata: EntryMetadata()) }
        }
        reopened.close()
        #expect(destination.shortfalls.unquarantinedItems == 2)
    }

    /// A staging directory whose quarantine fails (`EIO`: not a volume's shortfall) isn't a destination: the directory
    /// made for it was left behind in its parent. Removed with it now.
    @Test func aStagingDirectoryWhoseQuarantineFailsIsRemoved() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var options = DestinationOptions()
        options.quarantine = Quarantine(value: Array("0083;673e3000;Safari;".utf8))
        options.quarantinesDestination = true
        let faults = SyscallFaults(failing: [.fsetxattr: EIO])
        #expect(throws: DiskError.self) { try faults.run { _ = try Destination.staging(for: directory.filePath("Result"), options: options) } }
        #expect(faults.injected > 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).isEmpty)
        #expect(faults.leftOpen.isEmpty && faults.doubleCloses.isEmpty)
    }
    #endif

    /// Without a quarantine, nothing gets one.
    @Test func leavesUnlistedParentsAloneWithoutOne() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        try await extract([("a/b/one", [1])], into: destination)
        #expect(extendedAttribute("com.apple.quarantine", of: directory.path("out/a")) == nil)
        #expect(extendedAttribute("com.apple.quarantine", of: directory.path("out/a/b/one")) == nil)
    }
}

@Suite(.diskLifetimes) struct FilesTests {
    /// A mapped file's span and buffers are the file's bytes; an empty file maps to nothing; a missing one throws
    /// `open`'s error.
    @Test func mapsFiles() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(100_000, seed: 7, compressible: false)
        try Data(bytes).write(to: directory.path("file"))
        try Data().write(to: directory.path("empty"))
        for access in [MappedFile.Access.random, .sequential] {
            let mapped = try MappedFile(path: directory.filePath("file"), access: access)
            #expect(mapped.count == bytes.count)
            let whole = mapped.bytes.withUnsafeBytes { Array($0) }
            #expect(whole == bytes)
            #expect(Array(mapped.buffer(1_000..<1_010)) == Array(bytes[1_000..<1_010]))
            #expect(mapped.buffer(bytes.count..<bytes.count).isEmpty)
        }
        let empty = try MappedFile(path: directory.filePath("empty"))
        #expect(empty.isEmpty && empty.bytes.isEmpty && empty.buffer(0..<0).baseAddress == nil)
        let missing = directory.filePath("missing")
        #expect(throws: DiskError.system("open", path: missing.string, .noSuchFileOrDirectory)) { _ = try MappedFile(path: missing) }
        // A prefix of an open file, whose descriptor can go once it's mapped.
        let descriptor = try FileDescriptor.open(directory.filePath("file"), .readOnly)
        let prefix = try MappedFile(descriptor, count: 4_096, access: .sequential)
        // A mapping starting mid-page (its `lead`): read-ahead advice from any offset in it, empty and whole ranges
        // included, rounds to its pages and changes nothing.
        let middle = try MappedFile(descriptor, range: 5_000..<bytes.count)
        try descriptor.close()
        #expect(Array(prefix.buffer(0..<4_096)) == Array(bytes[..<4_096]))
        for range in [0..<0, 0..<1, 1..<17_000, 30_000..<middle.count, 0..<middle.count, middle.count..<middle.count] {
            middle.willNeed(range)
        }
        empty.willNeed(0..<0)
        #expect(Array(middle.buffer(0..<middle.count)) == Array(bytes[5_000...]))
    }

    /// A file cut short while its private copy is made: the mapping took the size from before the copy, past the copy's
    /// end, and reading its last byte raised `SIGBUS` (the review's probe: with the cut 200 µs into a 64 MB copy). It
    /// maps what the copy holds now. (A race: it caught the old code at one delay or another, not each time; the cut
    /// delayed 200 µs to 4 ms is in ``MappingBulkTests``, since the regular set runs without real-time delays.)
    @Test func mapsACopyOfAFileCutShortMeanwhile() throws {
        try Self.mapCopiesCutShort(delays: [0])
    }

    /// Maps a private copy of a 64 MB file cut to 4 KiB by another thread after each of `delays` (microseconds).
    static func mapCopiesCutShort(delays: [Int]) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = directory.path("big").path(percentEncoded: false)
        for delay in delays {
            _ = FileManager.default.createFile(atPath: path, contents: Data(count: 64 << 20))
            let cut = DispatchSemaphore(value: 0)
            let thread = Thread {
                usleep(useconds_t(delay))
                _ = truncate(path, 4096)
                cut.signal()
            }
            thread.start()
            let mapped = try MappedFile(path: FilePath(path), source: .copy)
            cut.wait()
            // Wherever the copy was when the file was cut: as much as it got.
            #expect(mapped.count >= 4096 && mapped.count <= 64 << 20)
            // Every page there to read: the last byte of a mapping past its file's end faults.
            #expect(mapped.bytes.load(fromByteOffset: mapped.count - 1, as: UInt8.self) == 0)
        }
    }

    /// A private copy holds the file's bytes as they were: truncating the file afterwards changes nothing mapped, and
    /// the copy (unlinked when made) leaves nothing behind. On APFS, `.automatic` maps the file itself.
    @Test func mapsPrivateCopies() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(300_000, seed: 12, compressible: false)
        try Data(bytes).write(to: directory.path("file"))
        let path = directory.filePath("file")
        let copy = try MappedFile(path: path, source: .copy)
        let direct = try MappedFile(path: path)
        #expect(copy.isPrivateCopy && !direct.isPrivateCopy)
        #expect(truncate(path.string, 10) == 0)
        #expect(Array(copy.buffer(0..<copy.count)) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path) == ["file"])
        // (Other processes' copies have names there too, for the moment before they're unlinked: only what stays is left behind.)
        var left = try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()).filter { $0.hasPrefix("Disk-mapped-") }
        for _ in 0..<10_000 where !left.isEmpty {
            left.removeAll { !FileManager.default.fileExists(atPath: NSTemporaryDirectory() + $0) }
            sched_yield()
        }
        #expect(left.isEmpty)
    }

    /// A range of a file maps from any offset (not just page boundaries); ranges past the end are refused.
    @Test func mapsRanges() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(100_000, seed: 8, compressible: false)
        try Data(bytes).write(to: directory.path("file"))
        let file = try InputFile(directory.filePath("file"))
        defer { file.close() }
        for range in [0..<100_000, 1..<2, 4_095..<4_097, 16_384..<50_000, 99_999..<100_000, 70_000..<70_000] {
            let mapped = try file.map(range: range, access: .sequential)
            #expect(mapped.count == range.count)
            #expect(mapped.bytes.withUnsafeBytes { Array($0) } == Array(bytes[range]), "\(range)")
        }
        #expect(throws: DiskError.endOfFile(file.path.string)) { _ = try file.map(range: 99_000..<100_001) }
    }

    /// A file cut short after it was opened isn't mapped as long as it was: pages past its end fault.
    @Test func refusesToMapWhatWasCutOff() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(100_000, seed: 9, compressible: false)
        try Data(bytes).write(to: directory.path("file"))
        let file = try InputFile(directory.filePath("file"))
        defer { file.close() }
        #expect(try MappedFile(readingAheadIn: file).count == 100_000)
        #expect(truncate(file.path.string, 50_000) == 0)
        #expect(throws: DiskError.endOfFile(file.path.string)) { _ = try MappedFile(readingAheadIn: file) }
        #expect(throws: DiskError.endOfFile(file.path.string)) { _ = try file.map() }
        #expect(throws: DiskError.endOfFile(file.path.string)) { _ = try file.map(range: 40_000..<50_001) }
        // What's still there maps.
        let mapped = try file.map(range: 40_000..<50_000)
        #expect(Array(mapped.buffer(0..<mapped.count)) == Array(bytes[40_000..<50_000]))
    }

    /// The unsafe read fills memory the caller manages, as the span form does, and reports a short file.
    @Test func readsIntoRawBuffers() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(10_000, seed: 3, compressible: false)
        try Data(bytes).write(to: directory.path("file"))
        let file = try InputFile(directory.filePath("file"))
        defer { file.close() }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 5_000, alignment: 16)
        defer { unsafe buffer.deallocate() }
        try unsafe file.read(at: 4_000, into: buffer)
        #expect(unsafe Array(buffer) == Array(bytes[4_000..<9_000]))
        #expect(throws: DiskError.endOfFile(file.path.string)) { try unsafe file.read(at: 6_000, into: buffer) }
    }

    /// An output file takes writes at any offset, refuses to replace unless asked, and truncates when it does.
    @Test func writesPlainFiles() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = directory.filePath("out.bin")
        let bytes = testBytes(300_000, seed: 9, compressible: false)
        do {
            let output = try OutputFile(path, replacing: false)
            #expect(output.path == path)
            try output.write(bytes.span.bytes.extracting(200_000...), at: 200_000)
            try output.write(bytes.span.bytes.extracting(..<200_000), at: 0)
            try output.write(RawSpan(), at: 5)
            try output.close()
            // Closed: writes fail with `EBADF`, and closing again is nothing.
            #expect(throws: DiskError.self) { try output.write(([1] as [UInt8]).span.bytes, at: 0) }
            try output.close()
        }
        #expect(try [UInt8](Data(contentsOf: directory.path("out.bin"))) == bytes)
        #expect(stat(directory.path("out.bin")).map { $0.st_mode & 0o777 } == 0o644 & ~Umask.current)
        #expect(throws: DiskError.exists(path.string)) { _ = try OutputFile(path, replacing: false) }
        do {
            let output = try OutputFile(path, replacing: true, mode: [.ownerReadWrite])
            try output.write(([1, 2, 3] as [UInt8]).span.bytes, at: 0)
            try output.close()
        }
        #expect(try [UInt8](Data(contentsOf: directory.path("out.bin"))) == [1, 2, 3])
        #expect(throws: DiskError.self) { _ = try OutputFile(directory.filePath("no/such/dir/file"), replacing: true) }
    }

    /// An output file truncates through its descriptor: shorter drops the tail, longer adds zeros, closed fails.
    @Test func truncatesOutputFiles() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = directory.filePath("cut.bin")
        let output = try OutputFile(path, replacing: false)
        try output.write(([1, 2, 3, 4, 5, 6] as [UInt8]).span.bytes, at: 0)
        try output.truncate(to: 4)
        #expect(try [UInt8](Data(contentsOf: directory.path("cut.bin"))) == [1, 2, 3, 4])
        try output.truncate(to: 6)
        #expect(try [UInt8](Data(contentsOf: directory.path("cut.bin"))) == [1, 2, 3, 4, 0, 0])
        #expect(throws: DiskError.system("ftruncate", path: path.string, .invalidArgument)) { try output.truncate(to: -1) }
        #if DEBUG
        // Through `Sys`: counted, and failed as injected.
        SyscallFaults(failing: [.ftruncate: EIO]).run {
            #expect(throws: DiskError.system("ftruncate", path: path.string, .ioError)) { try output.truncate(to: 2) }
        }
        #expect(try [UInt8](Data(contentsOf: directory.path("cut.bin"))) == [1, 2, 3, 4, 0, 0])
        #endif
        try output.close()
        #expect(throws: DiskError.system("ftruncate", path: path.string, .badFileDescriptor)) { try output.truncate(to: 0) }
    }

    /// The destination reports its volume's case sensitivity as `pathconf` does.
    @Test func reportsCaseSensitivity() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        // Compared where the volume says (not on Linux's shares, such as a container's virtiofs mount).
        if let expected = VolumeTraits(at: directory.path("out").path).isCaseSensitive {
            #expect(destination.isCaseSensitive == expected)
        }
    }
}
