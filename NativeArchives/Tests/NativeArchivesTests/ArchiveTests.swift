import Bytes
import BytesCompression
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import NativeZip
import System
import Testing

/// The archive layer over every format: opening with credentials, extracting with one set of options, listing and
/// verifying, and Archive Utility's expansion beside the archive.
@Suite(.diskLifetimes) struct ArchiveTests {
    /// A tree of `Project/` with two files and a directory, archived as `name` in `directory` by `zip` (a `.zip`,
    /// encrypted with `password`, holding `only` that path if given) or `aa`.
    private static func archive(_ name: String, in directory: URL, password: String? = nil, only: String? = nil) throws -> FilePath {
        let source = directory.appending(path: "source-\(name)")
        try FileManager.default.createDirectory(at: source.appending(path: "Project/inner"), withIntermediateDirectories: true)
        try Data("hello\n".utf8).write(to: source.appending(path: "Project/hello.txt"))
        // Incompressible, so the long file's data is most of the archive (`aFailedExpansionLeavesNothing` damages it).
        try Data(SampleBytes.random(10_000)).write(to: source.appending(path: "Project/inner/long.txt"))
        let archive = directory.appending(path: name)
        if name.hasSuffix(".zip") {
            try ExternalTool.run("/usr/bin/zip", ["-q", "-r"] + (password.map { ["-P", $0] } ?? []) + [archive.path, only ?? "Project"], in: source)
        } else {
            try ExternalTool.run("/usr/bin/aa", ["archive", "-d", source.path, "-o", archive.path])
        }
        try FileManager.default.removeItem(at: source)
        return FilePath(archive.path(percentEncoded: false))
    }

    @Test(arguments: ["Tree.zip", "Tree.aar"])
    func extractsListsAndVerifies(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let path = try Self.archive(name, in: directory.url)
        let archive = try Archive.open(path)
        defer { archive.close() }
        #expect(archive.format == (name.hasSuffix(".zip") ? .zip : .appleArchive))

        var listed: [String] = []
        try await archive.list { listed.append($0.path) }
        #expect(listed.contains("Project/hello.txt") && listed.contains("Project/inner/long.txt"), "\(listed)")
        #expect(try await archive.verify().isEmpty)

        let out = directory.path("out")
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
        #expect(summary.files == 2 && summary.failures.isEmpty, "\(summary.files)")
        #expect(summary.fileBytes == 6 + 10_000)
        #expect(try readItem(at: out.appending(path: "Project/hello.txt")).contents == Array("hello\n".utf8))

        // Again into the same directory: the default fails on what's there, `.replace` replaces it.
        let existing = await #expect(throws: ArchiveError.self) { _ = try await archive.extract(to: FilePath(out.path(percentEncoded: false))) }
        switch existing {
        case .disk(.exists)?, .appleArchive(.disk(.exists))?: break
        default: Issue.record("not an existing item: \(String(describing: existing))")
        }
        var replacing = ArchiveOptions()
        replacing.existingItems = .replace
        _ = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: replacing)
    }

    /// An encrypted ZIP asks for its password before anything is made, again for a wrong one, and opens with the
    /// right one.
    @Test func encryptedZipAsksForItsPassword() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let path = try Self.archive("Secret.zip", in: directory.url, password: "sesame")
        #expect(throws: ArchiveError.self) { _ = try Archive.open(path) }
        do {
            _ = try Archive.open(path)
        } catch {
            guard case let .credential(request) = error else { Issue.record("\(error)"); return }
            #expect(request == CredentialRequest(kind: .password))
        }
        // A wrong password failing the first file's check byte (one passing it fails at extraction instead:
        // `damageAndWrongPasswordsAreToldApart`).
        let wrong = try Self.wrongPassword(for: path, passingCheck: false)
        let refused = #expect(throws: ArchiveError.self) { _ = try Archive.open(path, credentials: ArchiveCredentials(values: [.password: wrong])) }
        guard case let .credential(request)? = refused else { Issue.record("\(String(describing: refused))"); return }
        #expect(request == CredentialRequest(kind: .password, isRetry: true))
        let archive = try Archive.open(path, credentials: ArchiveCredentials(values: [.password: "sesame"]))
        let out = directory.path("out")
        _ = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
        #expect(try readItem(at: out.appending(path: "Project/hello.txt")).contents == Array("hello\n".utf8))
    }

    /// A wrong password that passes (or fails) the check byte of the archive's first encrypted file: traditional
    /// encryption's header is random, so which ones pass differs from archive to archive.
    private static func wrongPassword(for path: FilePath, passingCheck: Bool) throws -> String {
        let zip = try ZipArchive(path: path)
        let entry = try #require(zip.entries.first { $0.isEncrypted && $0.kind == .file })
        return try #require((0..<100_000).lazy.map { "guess\($0)" }.first { zip.passwordMatches($0, for: entry) == passingCheck })
    }

    /// Traditional encryption's one-byte check passes 1 wrong password in 256, which then fails the entry's decoding
    /// or CRC, as damage does. With one encrypted file that's ambiguous: asked again. With two whose check bytes both
    /// pass, the password is right (1 in 65,536 otherwise): damage, reported as such, never "the password is
    /// incorrect" (the review's finding: a damaged archive asked for its right password forever).
    @Test func damageAndWrongPasswordsAreToldApart() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        // One encrypted file, a password passing its check: asked again.
        let one = try Self.archive("One.zip", in: directory.url, password: "sesame", only: "Project/inner/long.txt")
        let passing = try Self.wrongPassword(for: one, passingCheck: true)
        let opened = try Archive.open(one, credentials: ArchiveCredentials(values: [.password: passing]))
        let asked = await #expect(throws: ArchiveError.self) { _ = try await opened.extract(to: FilePath(directory.path("one").path(percentEncoded: false))) }
        guard case let .credential(request)? = asked else { Issue.record("\(String(describing: asked))"); return }
        #expect(request.isRetry)

        // Two encrypted files, the right password, the second's data damaged: a decoding or CRC failure.
        let two = try Self.archive("Two.zip", in: directory.url, password: "sesame")
        var bytes = try [UInt8](Data(contentsOf: URL(filePath: two.string)))
        bytes[bytes.count / 2] ^= 0xFF
        try Data(bytes).write(to: URL(filePath: two.string))
        let damaged = try Archive.open(two, credentials: ArchiveCredentials(values: [.password: "sesame"]))
        let failure = await #expect(throws: ArchiveError.self) { _ = try await damaged.extract(to: FilePath(directory.path("two").path(percentEncoded: false))) }
        switch failure {
        case .zip(.crcMismatch)?, .zip(.decoding)?: break
        default: Issue.record("not damage: \(String(describing: failure))")
        }
    }

    /// Without the archive's quarantine when asked; with it otherwise.
    @Test func expansionCopiesTheQuarantineUnlessAsked() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = try Self.archive("Tree.zip", in: directory.url)
        let quarantine = Array("0081;673e3000;Safari;11111111-2222-3333-4444-555555555555".utf8)
        // Unsafe: `setxattr` reads through a pointer. Safe: the array's own storage, with its own count.
        #expect(unsafe setxattr(path.string, "com.apple.quarantine", quarantine, quarantine.count, 0, 0) == 0)
        let with = try await ArchiveExpansion.expand(path)
        let without = try await ArchiveExpansion.expand(path, copiesQuarantine: false)
        func attribute(_ item: FilePath) throws -> [UInt8]? {
            try readItem(at: URL(filePath: item.appending("hello.txt").string), including: .attributes).attributes?["com.apple.quarantine"]
        }
        #expect(try attribute(with.path) == quarantine)
        #expect(try attribute(without.path) == nil)
    }

    /// Cancelling an expansion ends it as a cancellation, and leaves nothing beside the archive once the removal ends.
    @Test func cancellingAnExpansionLeavesNothing() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.url.appending(path: "source/Many")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for index in 0..<4_000 {
            try Data(repeating: 0x61, count: 1_000).write(to: source.appending(path: "file-\(index).txt"))
        }
        let path = FilePath(directory.path("Many.zip").path(percentEncoded: false))
        try ExternalTool.run("/usr/bin/zip", ["-q", "-r", "-1", path.string, "Many"], in: directory.url.appending(path: "source"))
        try FileManager.default.removeItem(at: directory.url.appending(path: "source"))
        let progress = ExtractionProgress()
        let expansion = Task { try await ArchiveExpansion.expand(path, progress: progress) }
        while progress.entries == 0 {
            try await Task.sleep(for: .microseconds(200))
        }
        expansion.cancel()
        let error = await #expect(throws: ArchiveError.self) { _ = try await expansion.value }
        #expect(error?.isCancellation == true, "\(String(describing: error))")
        await ArchiveExpansion.waitForRemovals()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path) == ["Many.zip"])
    }

    /// Archive Utility's expansion: one top-level item moved out beside the archive, then `NAME 2`; the progress ends
    /// `done`; nothing else left beside the archive.
    @Test(arguments: ["Tree.zip", "Tree.aar"])
    func expandsBesideTheArchive(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = try Self.archive(name, in: directory.url)
        let progress = ExtractionProgress()
        let first = try await ArchiveExpansion.expand(path, progress: progress)
        #expect(first.path.lastComponent?.string == "Project")
        #expect(first.summary.files == 2)
        #expect(progress.stage == .done)
        let second = try await ArchiveExpansion.expand(path)
        #expect(second.path.lastComponent?.string == "Project 2")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).sorted() == ["Project", "Project 2", name])
    }

    /// A damaged archive fails, and nothing visible is left beside it (what was staged is set aside, then removed).
    @Test func aFailedExpansionLeavesNothing() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = try Self.archive("Tree.zip", in: directory.url)
        // Damage the long file's data in the middle of the archive: its CRC no longer matches.
        var bytes = try [UInt8](Data(contentsOf: URL(filePath: path.string)))
        bytes[bytes.count / 2] ^= 0xFF
        bytes[bytes.count / 2 + 1] ^= 0xFF
        try Data(bytes).write(to: URL(filePath: path.string))
        await #expect(throws: ArchiveError.self) { _ = try await ArchiveExpansion.expand(path) }
        await ArchiveExpansion.waitForRemovals()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path) == ["Tree.zip"])
    }

    /// An archive in a folder the user can't write in says so about the folder (not the staging directory's name),
    /// with nothing made.
    @Test func aFolderThatCantBeWrittenSaysSo() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let folder = directory.url.appending(path: "Shared")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let path = try Self.archive("Tree.zip", in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let error = await #expect(throws: ArchiveError.self) { _ = try await ArchiveExpansion.expand(path) }
        guard case let .notWritable(named, readOnlyVolume) = error else {
            Issue.record("expected notWritable, got \(String(describing: error))")
            return
        }
        #expect(named.lastComponent?.string == "Shared")
        #expect(!readOnlyVolume)
        #expect(error?.message == "You don’t have permission to save in “Shared”, so the archive can’t be expanded beside itself.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Tree.zip"])
    }

    /// A gzip file expands beside itself as one file named for it (then `NAME 2.txt`), lists as that one file, and
    /// verifies.
    @Test func compressedFilesExpandToOneFile() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let bytes = SampleBytes.text(2_500_000, seed: 5)
        var compressor = try Compressor(for: .deflate(.gzip))
        let path = FilePath(directory.path("notes.txt.gz").path(percentEncoded: false))
        try Data(compressor.compressAll(bytes.span.bytes)).write(to: URL(filePath: path.string))
        let archive = try Archive.open(path)
        defer { archive.close() }
        #expect(archive.format == .compressedFile)
        var listed: [String] = []
        try await archive.list { listed.append($0.path) }
        #expect(listed == ["notes.txt"])
        #expect(try await archive.verify().isEmpty)
        let first = try await ArchiveExpansion.expand(path)
        let second = try await ArchiveExpansion.expand(path)
        #expect(first.path.lastComponent?.string == "notes.txt" && second.path.lastComponent?.string == "notes 2.txt")
        #expect(first.summary.files == 1 && first.summary.fileBytes == bytes.count)
        #expect(try readItem(at: URL(filePath: second.path.string)).contents == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).sorted() == ["notes 2.txt", "notes.txt", "notes.txt.gz"])
    }

    /// A compressed tar or cpio is the archive it holds (found from its first decoded bytes, whatever its name):
    /// expanded as its tree, not as one `.tar` file.
    @Test(arguments: [("Tree.tgz", ["-c", "-z", "-f"]), ("Tree.tar.xz", ["-c", "-J", "-f"]), ("Tree.cpgz", [])])
    func compressedArchivesExpandAsTheirTree(name: String, tarArguments: [String]) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.url.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "Project/inner"), withIntermediateDirectories: true)
        try Data("hello\n".utf8).write(to: source.appending(path: "Project/hello.txt"))
        try Data(SampleBytes.random(10_000)).write(to: source.appending(path: "Project/inner/long.bin"))
        let path = FilePath(directory.path(name).path(percentEncoded: false))
        if tarArguments.isEmpty {
            // `ditto`'s cpgz holds the folder's contents: `-c --keepParent` keeps `Project`.
            try ExternalTool.run("/usr/bin/ditto", ["-c", "-z", "--keepParent", source.appending(path: "Project").path, path.string])
        } else {
            try ExternalTool.run("/usr/bin/tar", tarArguments + [path.string, "Project"], in: source)
        }
        try FileManager.default.removeItem(at: source)
        let archive = try Archive.open(path)
        #expect(archive.format == (tarArguments.isEmpty ? .cpio : .tar))
        archive.close()
        let expanded = try await ArchiveExpansion.expand(path)
        #expect(expanded.path.lastComponent?.string == "Project")
        #expect(expanded.summary.files == 2)
        #expect(try readItem(at: URL(filePath: expanded.path.appending("hello.txt").string)).contents == Array("hello\n".utf8))
    }

    /// A gzipped file that isn't a tar stays one file, even named `.tgz`.
    @Test func aCompressedFileThatIsntAnArchiveIsOneFile() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        var compressor = try Compressor(for: .deflate(.gzip))
        let path = FilePath(directory.path("notes.tgz").path(percentEncoded: false))
        try Data(compressor.compressAll(Array(String(repeating: "plain text\n", count: 100).utf8).span.bytes)).write(to: URL(filePath: path.string))
        let archive = try Archive.open(path)
        #expect(archive.format == .compressedFile)
        archive.close()
        let expanded = try await ArchiveExpansion.expand(path)
        #expect(expanded.path.lastComponent?.string == "notes.tar")
    }

    /// A compressed text that starts like a cpio header (`070701…`, digits that parse as its fields) is one file: the
    /// header's name size and NUL don't hold up.
    @Test func compressedTextThatLooksLikeCpioIsOneFile() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        for (name, digits) in [("numbers.txt.gz", "0707010123456789"), ("numbers7.txt.gz", "0707070123456712")] {
            var compressor = try Compressor(for: .deflate(.gzip))
            let text = Array(String(repeating: digits + "\n", count: 20).utf8)
            let path = FilePath(directory.path(name).path(percentEncoded: false))
            try Data(compressor.compressAll(text.span.bytes)).write(to: URL(filePath: path.string))
            let archive = try Archive.open(path)
            #expect(archive.format == .compressedFile)
            archive.close()
            let expanded = try await ArchiveExpansion.expand(path)
            #expect(try [UInt8](Data(contentsOf: URL(filePath: expanded.path.string))) == text, "\(name)")
        }
    }

    /// A tar whose first member's name spells another format's magic is a tar, by its header's checksum.
    @Test func tarsNamedLikeAMagicAreTars() throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        for name in ["bvx2-notes.txt", "BZh91AY&SY", "PK\u{3}\u{4}-notes.txt", "7z-like"] {
            try Data("x\n".utf8).write(to: directory.path(name))
            let tar = directory.path("first.tar")
            _ = try ExternalTool.run("/usr/bin/tar", ["-c", "--format", "ustar", "-f", tar.path, name], in: directory.url)
            #expect(try ArchiveFormat(detecting: FilePath(tar.path(percentEncoded: false))) == .tar, "\(name)")
        }
    }

    /// The classic Mac encodings (the `mac-encodings` set) expand to the file they hold, named as Archive Utility
    /// names it: the stored name, or for uuencode the input's name less its extension.
    @Test(
        .enabled(if: (try? TestData.file(set: "mac-encodings", name: "macbinary2.bin")) != nil, "run `Tools/test-data fetch mac-encodings`"),
        arguments: [("macbinary2.bin", "Read Me café •"), ("binhex.hqx", "Read Me café •"), ("applesingle2.as", "Read Me café •"), ("sample.uu", "sample")]
    )
    func macEncodingsExpandToTheirFile(name: String, expected: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        // Copied: expansion writes beside the input.
        let path = FilePath(directory.path(name).path(percentEncoded: false))
        try FileManager.default.copyItem(at: TestData.file(set: "mac-encodings", name: name), to: URL(filePath: path.string))
        let archive = try Archive.open(path)
        guard case .macEncoded = archive.format else {
            Issue.record("\(archive.format)")
            return
        }
        archive.close()
        let expanded = try await ArchiveExpansion.expand(path)
        #expect(expanded.path.lastComponent?.string == expected)
        #expect(expanded.summary.files == 1 && expanded.summary.fileBytes == 5_566)
    }

    /// 7z (the `native7z-formats` set): expanded beside itself; an encrypted header asks for the password before it
    /// opens, encrypted data before anything is extracted; a wrong one asks again (at opening, or at extraction when
    /// the first block's check passes it).
    @Test(
        .enabled(if: (try? TestData.file(set: "native7z-formats", name: "lzma2.7z")) != nil, "run `Tools/test-data fetch native7z-formats`"),
        arguments: ["lzma2.7z", "aes-header.7z", "aes.7z"]
    )
    func sevenZipExpandsAndAsksForItsPassword(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = FilePath(directory.path(name).path(percentEncoded: false))
        try FileManager.default.copyItem(at: TestData.file(set: "native7z-formats", name: name), to: URL(filePath: path.string))
        let encrypted = name.hasPrefix("aes")
        if encrypted {
            let missing = #expect(throws: ArchiveError.self) { _ = try Archive.open(path) }
            guard case let .credential(request)? = missing else { Issue.record("\(String(describing: missing))"); return }
            #expect(request == CredentialRequest(kind: .password))
            // A wrong one: refused at opening, or (a block check it passes) at extraction.
            let wrong = ArchiveCredentials(values: [.password: "wrong"])
            do {
                _ = try await ArchiveExpansion.expand(path, credentials: wrong)
                Issue.record("a wrong password expanded")
            } catch {
                guard case let .credential(retry) = error else { Issue.record("\(error)"); return }
                #expect(retry.isRetry)
            }
        }
        let credentials = encrypted ? ArchiveCredentials(values: [.password: "secret"]) : ArchiveCredentials()
        let archive = try Archive.open(path, credentials: credentials)
        #expect(archive.format == .sevenZip)
        #expect(try await archive.verify().isEmpty)
        archive.close()
        let expanded = try await ArchiveExpansion.expand(path, credentials: credentials)
        #expect(expanded.summary.files > 0)
        await ArchiveExpansion.waitForRemovals()
        // Nothing but the archive and what it expanded to.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).count == 2)
    }

    /// RAR (the `rar-samples` set): any volume of a set opens the set, verifies, and expands beside itself into a folder
    /// named for the set; a single solid archive too.
    @Test(
        .enabled(if: (try? TestData.file(set: "rar-samples", name: "libarchive-test/test_read_format_rar5_multiple_files_solid.rar")) != nil, "run `Tools/test-data fetch rar-samples`"),
        arguments: [
            ("test_read_format_rar5_multiarchive_solid", 4, 2), ("test_read_format_rar5_multiarchive", 8, 5),
            ("test_read_format_rar5_multiple_files_solid", 0, 0),
        ]
    )
    func rarExpandsAsItsVolumeSet(name: String, volumes: Int, opened: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let names = volumes == 0 ? ["\(name).rar"] : (1...volumes).map { "\(name).part0\($0).rar" }
        for volume in names {
            try FileManager.default.copyItem(
                at: TestData.file(set: "rar-samples", name: "libarchive-test/\(volume)"), to: directory.path(volume)
            )
        }
        let path = FilePath(directory.path(names[max(opened - 1, 0)]).path(percentEncoded: false))
        let archive = try Archive.open(path)
        #expect(archive.format == .rar)
        #expect(try await archive.verify().isEmpty)
        var listed = 0
        try await archive.list { _ in listed += 1 }
        #expect(listed > 0)
        archive.close()
        let expanded = try await ArchiveExpansion.expand(path)
        #expect(expanded.summary.files > 0)
        #expect(expanded.summary.failures.isEmpty)
        // Named for the set, whichever volume was opened (one top-level item is moved out under its own name).
        if expanded.summary.topLevelNames?.isSingle != true {
            #expect(expanded.path.lastComponent?.string == name)
        }
        await ArchiveExpansion.waitForRemovals()
        // Nothing but the volumes and what they expanded to.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).count == names.count + 1)
    }

    /// Encrypted RAR archives (headers, or only data) can't be decrypted yet: said so at opening, with no password asked.
    @Test(
        .enabled(if: (try? TestData.file(set: "rar-samples", name: "libarchive-test/test_read_format_rar5_encrypted.rar")) != nil, "run `Tools/test-data fetch rar-samples`"),
        arguments: ["test_read_format_rar5_encrypted.rar", "test_read_format_rar5_encrypted_filenames.rar"]
    )
    func encryptedRarIsUnsupported(name: String) throws {
        let path = try FilePath(TestData.file(set: "rar-samples", name: "libarchive-test/\(name)").path(percentEncoded: false))
        let error = #expect(throws: ArchiveError.self) { _ = try Archive.open(path) }
        guard case .unsupported? = error else { Issue.record("\(String(describing: error))"); return }
        #expect(error?.message == "“\(name)”, an encrypted RAR archive, can’t be read.")
    }

    /// RAR 1.4, RAR 1.5–4.x, and formats newer than RAR5 are recognized and can't be read yet: unsupported, as a XAR
    /// archive is, not damage.
    @Test(arguments: [
        ("old14.rar", Array("RE~^".utf8), "a RAR 1.4 archive"),
        ("old15.rar", Array("Rar!".utf8) + [0x1A, 0x07, 0x00], "a RAR 1.5–4.x archive"),
        ("newer.rar", Array("Rar!".utf8) + [0x1A, 0x07, 0x02], "a RAR format newer than 5 (signature version 2)"),
    ])
    func olderRarIsUnsupported(name: String, signature: [UInt8], what: String) throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let path = directory.path(name)
        try Data(signature + [UInt8](repeating: 0, count: 64)).write(to: path)
        let error = #expect(throws: ArchiveError.self) { _ = try Archive.open(FilePath(path.path(percentEncoded: false))) }
        guard case .unsupported? = error else { Issue.record("\(String(describing: error))"); return }
        #expect(error?.message == "“\(name)”, \(what), can’t be read.")
    }

    /// A real RAR 4 archive (libarchive's): unsupported.
    @Test(.enabled(if: (try? TestData.file(set: "rar-samples", name: "libarchive-test/test_read_format_rar.rar")) != nil, "run `Tools/test-data fetch rar-samples`"))
    func rar4IsUnsupported() throws {
        let path = try FilePath(TestData.file(set: "rar-samples", name: "libarchive-test/test_read_format_rar.rar").path(percentEncoded: false))
        let error = #expect(throws: ArchiveError.self) { _ = try Archive.open(path) }
        #expect(error?.message == "“test_read_format_rar.rar”, a RAR 1.5–4.x archive, can’t be read.")
    }

    /// ``ArchiveOptions/disk`` reaches ZIP whole: with `stopsOnFirstFailure` off a damaged entry is a failure in the
    /// summary and the rest is extracted (on, the default, it's thrown), whatever `zip.disk` says; so is an item already
    /// there under `.fail`.
    @Test func zipFollowsTheArchiveDiskSettings() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let path = try Self.archive("Tree.zip", in: directory.url)
        // Damage the long file's data in the middle of the archive: its CRC no longer matches.
        var bytes = try [UInt8](Data(contentsOf: URL(filePath: path.string)))
        bytes[bytes.count / 2] ^= 0xFF
        bytes[bytes.count / 2 + 1] ^= 0xFF
        try Data(bytes).write(to: URL(filePath: path.string))
        let archive = try Archive.open(path)
        defer { archive.close() }
        await #expect(throws: ArchiveError.self) { _ = try await archive.extract(to: FilePath(directory.path("stopped").path(percentEncoded: false))) }

        var options = ArchiveOptions()
        options.disk.stopsOnFirstFailure = false
        options.disk.writers = 1
        // ZIP's own Disk settings are replaced by the archive layer's.
        options.zip.disk.stopsOnFirstFailure = true
        let out = directory.path("out")
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
        #expect(summary.failures.map(\.path) == ["Project/inner/long.txt"], "\(summary.failures)")
        #expect(try readItem(at: out.appending(path: "Project/hello.txt")).contents == Array("hello\n".utf8))
        #expect(!summary.phaseSeconds.isEmpty)

        // Items already there under `.fail`: everything else extracted, then each is a failure rather than thrown.
        try FileManager.default.removeItem(at: out.appending(path: "Project/inner"))
        let again = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
        #expect(Set(again.failures.map(\.path)) == ["Project/hello.txt", "Project/inner/long.txt"], "\(again.failures)")
        let existing = again.failures.first { $0.path == "Project/hello.txt" }?.error
        guard case .disk(.exists)? = existing else { Issue.record("\(String(describing: existing))"); return }
    }

    /// ``ArchiveOptions/disk`` reaches 7z and RAR: their progress counts into it (and the summary is Disk's report).
    @Test(
        .enabled(if: (try? TestData.file(set: "native7z-formats", name: "lzma2.7z")) != nil, "run `Tools/test-data fetch native7z-formats`"),
        .enabled(if: (try? TestData.file(set: "rar-samples", name: "libarchive-test/test_read_format_rar5_multiple_files_solid.rar")) != nil, "run `Tools/test-data fetch rar-samples`"),
        arguments: [("native7z-formats", "lzma2.7z"), ("rar-samples", "libarchive-test/test_read_format_rar5_multiple_files_solid.rar")]
    )
    func diskSettingsReachEveryFormat(set: String, name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let archive = try Archive.open(FilePath(TestData.file(set: set, name: name).path(percentEncoded: false)))
        defer { archive.close() }
        var options = ArchiveOptions()
        let progress = ExtractionProgress()
        options.disk.progress = progress
        options.disk.writers = 1
        let summary = try await archive.extract(to: FilePath(directory.path("out").path(percentEncoded: false)), options: options)
        #expect(summary.files > 0 && summary.failures.isEmpty)
        #expect(progress.entries == summary.entries && progress.entries > 0, "\(progress.entries) of \(summary.entries)")
        #expect(!summary.phaseSeconds.isEmpty)
    }

    /// A verification cancelled before it checked everything throws a cancellation, whatever the format: the entries
    /// it didn't check never read as intact.
    @Test func cancelledZipVerificationThrows() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        try await Self.expectCancelledVerification(of: Self.archive("Tree.zip", in: directory.url))
    }

    @Test(
        .enabled(if: (try? TestData.file(set: "native7z-formats", name: "lzma2.7z")) != nil, "run `Tools/test-data fetch native7z-formats`"),
        .enabled(if: (try? TestData.file(set: "rar-samples", name: "libarchive-test/test_read_format_rar5_multiple_files_solid.rar")) != nil, "run `Tools/test-data fetch rar-samples`"),
        arguments: [("native7z-formats", "lzma2.7z"), ("rar-samples", "libarchive-test/test_read_format_rar5_multiple_files_solid.rar")]
    )
    func cancelledVerificationThrows(set: String, name: String) async throws {
        try await Self.expectCancelledVerification(of: FilePath(TestData.file(set: set, name: name).path(percentEncoded: false)))
    }

    /// Verifies `path` in a task cancelled before it starts.
    private static func expectCancelledVerification(of path: FilePath) async throws {
        let archive = try Archive.open(path)
        defer { archive.close() }
        let verification = Task {
            // Cancelled at once (below): the verification then starts cancelled.
            try? await Task.sleep(for: .seconds(60))
            return try await archive.verify()
        }
        verification.cancel()
        let error = await #expect(throws: ArchiveError.self) { _ = try await verification.value }
        #expect(error?.isCancellation == true, "\(String(describing: error))")
    }

    /// A ZIP decoder's memory limit is said as itself, never asked about as a wrong password (its data may be valid):
    /// the same failure as damage would be.
    @Test func aMemoryLimitIsntAWrongPassword() throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let zip = try ZipArchive(path: Self.archive("One.zip", in: directory.url, password: "sesame", only: "Project/inner/long.txt"))
        #expect(zip.mayBeWrongPassword(.decoding(.invalidValue, "Project/inner/long.txt"), password: "sesame"))
        #expect(!zip.mayBeWrongPassword(.decoding(.limitExceeded, "Project/inner/long.txt"), password: "sesame"))
        #expect(ArchiveError.zip(.decoding(.limitExceeded, "a")).message == "'a' needs more memory to decompress than allowed.")
    }

    @Test func unrecognizedFilesSaySo() throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let file = directory.path("Notes.txt")
        try Data("just text\n".utf8).write(to: file)
        let error = #expect(throws: ArchiveError.self) { _ = try Archive.open(FilePath(file.path(percentEncoded: false))) }
        #expect(error?.message == "“Notes.txt” isn’t an archive or a compressed file.")
    }

    @Test func foldersAreNamedAfterTheArchive() {
        #expect(ArchiveExpansion.folderName(for: "/a/Photos.zip") == "Photos")
        #expect(ArchiveExpansion.folderName(for: "/a/backup.tar.zip") == "backup.tar")
        #expect(ArchiveExpansion.folderName(for: "/a/site.tar.gz") == "site")
        #expect(ArchiveExpansion.folderName(for: "/a/site.TAR.XZ") == "site")
        #expect(ArchiveExpansion.folderName(for: "/a/README") == "README")
        // A RAR volume: its set's name.
        #expect(ArchiveExpansion.folderName(for: "/a/backup.part03.rar") == "backup")
        #expect(ArchiveExpansion.folderName(for: "/a/Backup.v2.PART1.RAR") == "Backup.v2")
        #expect(ArchiveExpansion.folderName(for: "/a/backup.rar") == "backup")
        #expect(ArchiveExpansion.folderName(for: "/a/backup.partial.rar") == "backup.partial")
        #expect(ArchiveExpansion.folderName(for: "/a/.part1.rar") == ".part1.rar")
        #expect(ArchiveExpansion.folderName(for: "/a/backup.r07") == "backup")
        // Volumes of one set share a key; a plain `.rar` is old numbering's first.
        #expect(ArchiveExpansion.volumeSet(of: "/a/Backup.part03.rar") == ArchiveExpansion.volumeSet(of: "/a/backup.PART1.RAR"))
        #expect(ArchiveExpansion.volumeSet(of: "/a/backup.r07") == ArchiveExpansion.volumeSet(of: "/a/backup.rar"))
        #expect(ArchiveExpansion.volumeSet(of: "/a/backup.r07") != ArchiveExpansion.volumeSet(of: "/a/backup.part1.rar"))
        #expect(ArchiveExpansion.volumeSet(of: "/b/backup.r07") != ArchiveExpansion.volumeSet(of: "/a/backup.r07"))
        #expect(ArchiveExpansion.volumeSet(of: "/a/backup.zip") == nil)
        // A stem that can't name an item: the whole name.
        #expect(ArchiveExpansion.folderName(for: "/a/..zip") == "..zip")
        #expect(ArchiveExpansion.folderName(for: "/a/...tar.gz") == "...tar.gz")
        #expect(ArchiveExpansion.folderName(for: "/a/.tar.gz") == ".tar.gz")
    }
}
