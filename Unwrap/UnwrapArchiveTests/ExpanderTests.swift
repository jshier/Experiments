import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import NativeZip
import System
import Testing
import Unwrap

/// The live expander on real archives (made here with `/usr/bin/zip`, `ditto`, and `aea`), in a temporary directory of
/// each test's own: naming, the folder Archive Utility makes, passwords, and cancellation. (The expansion is
/// NativeArchives' `ArchiveExpansion`, whose tests cover formats, folder names, and warnings; the publishing is Disk's
/// `Destination.publishUnwrapped`, tested there; the comparison with Archive Utility's output, item by item, is in
/// Disk/RESULTS.md.)
@Suite(.ownThreads(timeLimit: .seconds(30)), .diskLifetimes) struct ExpanderTests {
    /// A file that's no archive fails with a message for the alert, and leaves nothing beside it.
    @Test func `a file that's no archive fails and leaves nothing`() async throws {
        try await withTemporaryDirectory { directory in
            let file = directory.appending(path: "Notes.txt")
            try Data("just text\n".utf8).write(to: file)
            let expander = LiveArchiveExpander(journal: nil)
            let id = UUID()
            #expect(expander.progress(of: id) == nil)
            let outcome = await expander.expand(file, id: id, credentials: ArchiveCredentials())
            #expect(outcome == .failed("“Notes.txt” isn’t an archive or a compressed file."))
            #expect(expander.progress(of: id) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Notes.txt"])
        }
    }

    /// A RAR5 archive of `one.txt` without its end block: everything it lists comes out, with a warning saying what's
    /// wrong with the archive, which stays where it is; its inspector says so too.
    @Test func `an archive damaged beside its entries expands with a warning`() async throws {
        try await withTemporaryDirectory { directory in
            let bytes: [UInt8] = [
                0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00, 0xC5, 0x1A, 0x33, 0x32, 0x03, 0x01, 0x00, 0x00, 0x71, 0x36, 0xE1, 0xA7, 0x16, 0x02,
                0x02, 0x03, 0x04, 0x03, 0xA4, 0x83, 0x02, 0xF1, 0x86, 0x6C, 0x7A, 0x00, 0x01, 0x07, 0x6F, 0x6E, 0x65, 0x2E, 0x74, 0x78, 0x74, 0x6F,
                0x6E, 0x65,
            ]
            let archive = directory.appending(path: "cut.rar")
            try Data(bytes).write(to: archive)
            let outcome = await LiveArchiveExpander(journal: nil).expand(archive, id: UUID(), credentials: ArchiveCredentials())
            guard case let .expanded(item, warning) = outcome else {
                Issue.record("\(outcome)")
                return
            }
            #expect(item == directory.appending(path: "one.txt"))
            #expect(try Data(contentsOf: item) == Data("one".utf8))
            #expect(warning?.contains("no end-of-archive block") == true, "\(warning ?? "no warning")")
            #expect(try Data(contentsOf: archive) == Data(bytes))

            let inspector = LiveArchiveInspector()
            let id = UUID()
            #expect(await inspector.read(archive, id: id, credentials: ArchiveCredentials()) == .read)
            #expect(await inspector.problem(of: id)?.contains("no end-of-archive block") == true)
            inspector.close(id)
        }
    }

    /// A single compressed file expands to one file beside it, named for it (`gzip`'s own output here).
    @Test func `a compressed file expands to the file it holds`() async throws {
        try await withTemporaryDirectory { directory in
            let text = Data(String(repeating: "compressed text\n", count: 5_000).utf8)
            try text.write(to: directory.appending(path: "notes.txt"))
            try ExternalTool.run("/usr/bin/gzip", [directory.appending(path: "notes.txt").path])
            let outcome = await LiveArchiveExpander(journal: nil).expand(directory.appending(path: "notes.txt.gz"), id: UUID(), credentials: ArchiveCredentials())
            #expect(outcome == .expanded(directory.appending(path: "notes.txt")))
            #expect(try Data(contentsOf: directory.appending(path: "notes.txt")) == text)
        }
    }

    /// Archives in one folder expanded at once through one admission (as the app opens several): each waits its turn
    /// on the folder's volume and every one expands complete.
    @Test func `archives expanded together all expand`() async throws {
        try await withTemporaryDirectory { directory in
            let names = (0..<4).map { "Project\($0)" }
            for name in names {
                let source = directory.appending(path: "source/\(name)")
                for folder in 0..<8 {
                    try FileManager.default.createDirectory(at: source.appending(path: "d\(folder)"), withIntermediateDirectories: true)
                }
                for file in 0..<1_200 {
                    try Data("\(name) \(file)\n".utf8).write(to: source.appending(path: "d\(file % 8)/f\(file).txt"))
                }
                try ExternalTool.run("/usr/bin/tar", ["-c", "-z", "-f", directory.appending(path: "\(name).tgz").path, name], in: directory.appending(path: "source"))
            }
            try FileManager.default.removeItem(at: directory.appending(path: "source"))
            let expander = LiveArchiveExpander(journal: nil, admission: ExpansionAdmission())
            let outcomes = await withTaskGroup { group in
                for name in names {
                    group.addTask(executorPreference: OwnThreads.executor) {
                        await (name, expander.expand(directory.appending(path: "\(name).tgz"), id: UUID(), credentials: ArchiveCredentials()))
                    }
                }
                return await group.reduce(into: [String: ExpansionOutcome]()) { $0[$1.0] = $1.1 }
            }
            for name in names {
                #expect(outcomes[name] == .expanded(directory.appending(path: name)))
                let tree = try readTree(directory.appending(path: name))
                #expect(tree.values.count { $0.kind == .file } == 1_200)
                #expect(tree["d3/f11.txt"]?.contents == Array("\(name) 11\n".utf8))
            }
        }
    }

    /// A compressed tar expands as the tree it holds (one top-level folder moved out), not as a `.tar` file.
    @Test func `a compressed tar expands as its tree`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source/Project")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("hello\n".utf8).write(to: source.appending(path: "hello.txt"))
            let archive = directory.appending(path: "Project.tgz")
            try ExternalTool.run("/usr/bin/tar", ["-c", "-z", "-f", archive.path, "Project"], in: directory.appending(path: "source"))
            try FileManager.default.removeItem(at: directory.appending(path: "source"))
            let outcome = await LiveArchiveExpander(journal: nil).expand(archive, id: UUID(), credentials: ArchiveCredentials())
            #expect(outcome == .expanded(directory.appending(path: "Project")))
            #expect(try Data(contentsOf: directory.appending(path: "Project/hello.txt")) == Data("hello\n".utf8))
        }
    }

    @Test func `one top-level item is moved out, uniquely named, and the archive stays`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source/Project")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("hello\n".utf8).write(to: source.appending(path: "hello.txt"))
            let archive = directory.appending(path: "Archive.zip")
            try ExternalTool.run("/usr/bin/zip", ["-qr", archive.path, "Project"], in: directory.appending(path: "source"))
            try FileManager.default.removeItem(at: directory.appending(path: "source"))

            for expected in ["Project", "Project 2", "Project 3"] {
                let outcome = await LiveArchiveExpander(journal: nil).expand(archive, id: UUID(), credentials: ArchiveCredentials())
                #expect(outcome == .expanded(directory.appending(path: expected)))
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            #expect(names == ["Archive.zip", "Project", "Project 2", "Project 3"])
            #expect(try Data(contentsOf: directory.appending(path: "Project 3/hello.txt")) == Data("hello\n".utf8))
        }
    }

    /// On a USB drive's volume (exFAT: no hard links, every item with an AppleDouble `._` file): an Apple Archive with
    /// a hard link expands, its one top-level item moved out past its `._` file, the link a copy (logged, no
    /// warning: nothing the user relies on changes), everything quarantined.
    @Test func `an archive expands onto exFAT`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source/Project")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("hello\n".utf8).write(to: source.appending(path: "hello.txt"))
            #expect(link(source.appending(path: "hello.txt").path, source.appending(path: "again.txt").path) == 0)
            let volume = try TestVolume(.exFAT, in: directory)
            defer { volume.remove() }
            let archive = volume.path("Archive.aar")
            try ExternalTool.run("/usr/bin/aa", ["archive", "-d", directory.appending(path: "source").path, "-o", archive.path])
            let quarantine = Array("0081;673e3000;Safari;11111111-2222-3333-4444-555555555555".utf8)
            // Unsafe: `setxattr` reads through a pointer. Safe: the array's own storage, with its own count.
            #expect(setxattr(archive.path, "com.apple.quarantine", quarantine, quarantine.count, 0, 0) == 0)

            let outcome = await LiveArchiveExpander(journal: nil).expand(archive, id: UUID(), credentials: ArchiveCredentials())
            #expect(outcome == .expanded(volume.path("Project")))
            for name in ["hello.txt", "again.txt"] {
                let item = try readItem(at: volume.path("Project/\(name)"), including: [.contents, .attributes])
                #expect(item.contents == Array("hello\n".utf8), "\(name)")
                #expect(item.attributes?["com.apple.quarantine"] == quarantine, "\(name)")
            }
            // No staging directory left behind (nor its `._` file).
            let names = try FileManager.default.contentsOfDirectory(atPath: volume.url.path).filter { $0.contains(".partial-") || $0.contains(".discarded-") }
            #expect(names.isEmpty, "\(names)")
        }
    }

    /// Archive Utility's folder (measured): named after the archive, 0700, with the archive's quarantine, like
    /// everything in it; AppleDouble entries are merged into their files, not extracted.
    @Test func `several top-level items go in a private, quarantined folder`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            for name in ["a.txt", "b.txt"] {
                try Data(name.utf8).write(to: source.appending(path: name))
            }
            let note = Array("a note".utf8)
            // Unsafe (here and for the quarantine below): `setxattr` reads through a pointer. Safe: the array's own
            // storage, passed for the call with its own count.
            #expect(setxattr(source.appending(path: "a.txt").path, "com.example.note", note, note.count, 0, 0) == 0)
            let archive = directory.appending(path: "Archive.zip")
            // The folder's contents, with `__MACOSX/._a.txt` for the attribute.
            try ExternalTool.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", source.path, archive.path])
            try FileManager.default.removeItem(at: source)
            let quarantine = Array("0081;673e3000;Safari;11111111-2222-3333-4444-555555555555".utf8)
            #expect(setxattr(archive.path, "com.apple.quarantine", quarantine, quarantine.count, 0, 0) == 0)

            for expected in ["Archive", "Archive 2"] {
                let outcome = await LiveArchiveExpander(journal: nil).expand(archive, id: UUID(), credentials: ArchiveCredentials())
                let folder = directory.appending(path: expected)
                #expect(outcome == .expanded(folder))
                let item = try readItem(at: folder, including: .attributes)
                #expect(item.mode == 0o700)
                #expect(item.attributes?["com.apple.quarantine"] == quarantine)
                // Listed with `readdir`, so a `._a.txt` left behind would show.
                let tree = try readTree(folder, including: [.contents, .attributes])
                #expect(tree.keys.sorted() == ["a.txt", "b.txt"])
                #expect(tree["a.txt"]?.attributes == ["com.apple.quarantine": quarantine, "com.example.note": note])
                #expect(tree["b.txt"]?.contents == Array("b.txt".utf8))
            }
            // No staging directory is left behind.
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            #expect(names == ["Archive", "Archive 2", "Archive.zip"])
        }
    }

    /// The Settings toggle "Don't quarantine expanded items" (`unwrap --no-quarantine`): from a quarantined archive,
    /// neither the folder nor anything in it gets the quarantine; other attributes still come through, and nothing is
    /// reported as unquarantined (no warning).
    @Test func `with quarantine ignored, nothing expanded is quarantined`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            for name in ["a.txt", "b.txt"] {
                try Data(name.utf8).write(to: source.appending(path: name))
            }
            let note = Array("a note".utf8)
            // Unsafe (here and for the quarantine below): `setxattr` reads through a pointer. Safe: the array's own
            // storage, passed for the call with its own count.
            #expect(setxattr(source.appending(path: "a.txt").path, "com.example.note", note, note.count, 0, 0) == 0)
            let archive = directory.appending(path: "Archive.zip")
            try ExternalTool.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", source.path, archive.path])
            try FileManager.default.removeItem(at: source)
            let quarantine = Array("0081;673e3000;Safari;11111111-2222-3333-4444-555555555555".utf8)
            #expect(setxattr(archive.path, "com.apple.quarantine", quarantine, quarantine.count, 0, 0) == 0)

            let expander = LiveArchiveExpander(journal: nil) { ExpansionSettings(ignoresQuarantine: true) }
            let outcome = await expander.expand(archive, id: UUID(), credentials: ArchiveCredentials())
            let folder = directory.appending(path: "Archive")
            #expect(outcome == .expanded(folder))
            #expect(try readItem(at: folder, including: .attributes).attributes?["com.apple.quarantine"] == nil)
            let tree = try readTree(folder, including: [.contents, .attributes])
            #expect(tree.keys.sorted() == ["a.txt", "b.txt"])
            #expect(tree["a.txt"]?.attributes == ["com.example.note": note])
            #expect(tree["b.txt"]?.attributes?["com.apple.quarantine"] == nil)
        }
    }

    /// Settings' choice not to keep the archive's dates: everything is dated when it's expanded, and nothing else changes.
    @Test(arguments: [false, true]) func `an archive's dates are kept unless ignored`(_ ignores: Bool) async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source.appending(path: "folder"), withIntermediateDirectories: true)
            try Data("a".utf8).write(to: source.appending(path: "folder/a.txt"))
            try Data("b".utf8).write(to: source.appending(path: "b.txt"))
            let then = Date(timeIntervalSince1970: 1_000_000_000)
            for name in ["folder/a.txt", "folder", "b.txt"] {
                try FileManager.default.setAttributes([.modificationDate: then], ofItemAtPath: source.appending(path: name).path)
            }
            let archive = directory.appending(path: "Archive.zip")
            try ExternalTool.run("/usr/bin/ditto", ["-c", "-k", source.path, archive.path])
            try FileManager.default.removeItem(at: source)
            let started = Date(timeIntervalSinceNow: -2)
            let outcome = await LiveArchiveExpander(journal: nil) { ExpansionSettings(ignoresDates: ignores) }.expand(archive, id: UUID(), credentials: ArchiveCredentials())
            let folder = directory.appending(path: "Archive")
            #expect(outcome == .expanded(folder))
            for name in ["folder/a.txt", "folder", "b.txt"] {
                let date = try #require(FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path)[.modificationDate] as? Date)
                #expect(ignores ? date >= started : date == then, "\(name): \(date)")
            }
            #expect(try Data(contentsOf: folder.appending(path: "b.txt")) == Data("b".utf8))
        }
    }

    /// Traditional encryption checks a password against one byte: about 1 wrong password in 256 passes and decrypts
    /// garbage, which fails the entry's decoding or CRC. That asks for the password again too (it was a flaky 1-in-256
    /// failure of the test below).
    @Test func `a wrong password that passes the check byte asks again`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data(String(repeating: "secret text\n", count: 200).utf8).write(to: source.appending(path: "secret.txt"))
            let archive = directory.appending(path: "Secret.zip")
            try ExternalTool.run("/usr/bin/zip", ["-q", "-P", "sesame", archive.path, "secret.txt"], in: source)
            try FileManager.default.removeItem(at: source)
            let zip = try ZipArchive(path: FilePath(archive.path))
            let entry = try #require(zip.entries.first)
            let wrong = try #require((0..<100_000).lazy.map { "guess\($0)" }.first { zip.passwordMatches($0, for: entry) })
            let outcome = await LiveArchiveExpander(journal: nil).expand(archive, id: UUID(), credentials: ArchiveCredentials(values: [.password: wrong]))
            #expect(outcome == .needsCredential(CredentialRequest(kind: .password, isRetry: true)), "\(wrong)")
        }
    }

    @Test func `an encrypted zip asks for its password, and again for a wrong one`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("secret\n".utf8).write(to: source.appending(path: "secret.txt"))
            let archive = directory.appending(path: "Secret.zip")
            try ExternalTool.run("/usr/bin/zip", ["-q", "-P", "sesame", archive.path, "secret.txt"], in: source)
            try FileManager.default.removeItem(at: source)
            let expander = LiveArchiveExpander(journal: nil)

            #expect(await expander.expand(archive, id: UUID(), credentials: ArchiveCredentials()) == .needsCredential(CredentialRequest(kind: .password)))
            let wrong = ArchiveCredentials(values: [.password: "guess"])
            #expect(await expander.expand(archive, id: UUID(), credentials: wrong) == .needsCredential(CredentialRequest(kind: .password, isRetry: true)))
            // Neither attempt left anything beside the archive (once the staging directories set aside are removed: in
            // the background, behind other tests' work in a full run).
            await LiveArchiveExpander.waitForRemovals()
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Secret.zip"])

            let right = ArchiveCredentials(values: [.password: "sesame"])
            #expect(await expander.expand(archive, id: UUID(), credentials: right) == .expanded(directory.appending(path: "secret.txt")))
            #expect(try Data(contentsOf: directory.appending(path: "secret.txt")) == Data("secret\n".utf8))
        }
    }

    /// Cancelling the expansion's task (what the row's cancel button and quitting do) stops it and removes what it
    /// staged: only the archive is left.
    @Test(.enabled(if: Coverage.isAvailable, "needs Tools/test-data fetch archive-coverage"))
    func `cancelling stops the expansion and discards what was staged`() async throws {
        try await withTemporaryDirectory { directory in
            // 2,171 items: long enough to cancel in the middle of.
            let archive = directory.appending(path: "Many.zip")
            try FileManager.default.copyItem(at: Coverage.file("tree-zip-y.zip"), to: archive)

            let expander = LiveArchiveExpander(journal: nil)
            let id = UUID()
            let expansion = Task { await expander.expand(archive, id: id, credentials: ArchiveCredentials()) }
            // Once it's writing: cancel. Progress is polled counters (what the row reads 30 times a second), with no
            // signal to wait on: read them until the first entry, yielding between reads.
            var atCancel = ExpansionProgress()
            while atCancel.entries == 0 {
                await Task.yield()
                atCancel = expander.progress(of: id) ?? ExpansionProgress()
            }
            expansion.cancel()
            let outcome = await expansion.value
            let entriesAtCancel = atCancel.entries
            #expect(entriesAtCancel > 0 && entriesAtCancel < 2_171, "cancelled after \(entriesAtCancel) entries")
            // A ZIP's totals come from its directory before anything is written, so the first reading with an entry
            // already has a fraction: the row's bar is determinate from then.
            #expect(atCancel.barFraction != nil, "no fraction with \(entriesAtCancel) entries written")
            #expect(outcome == .cancelled)
            // Nothing visible is left at once: what was staged is set aside under a hidden `.discarded-` name and
            // removed in the background (Disk's `Destination.discard()`), gone soon after.
            let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(left.filter { !$0.hasPrefix(".") } == ["Many.zip"])
            #expect(left.allSatisfy { $0 == "Many.zip" || $0.hasPrefix(".Many.discarded-") }, "\(left)")
            await LiveArchiveExpander.waitForRemovals()
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Many.zip"])
            #expect(expander.progress(of: id) == nil)
        }
    }
}
