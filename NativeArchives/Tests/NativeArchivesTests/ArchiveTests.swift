import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeArchives
import NativeZip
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
            try ExternalTool.run(
                #require(ExternalTool.systemTool("zip")), ["-q", "-r"] + (password.map { ["-P", $0] } ?? []) + [archive.path, only ?? "Project"], in: source
            )
        } else {
            try ExternalTool.run(#require(ExternalTool.systemTool("aa")), ["archive", "-d", source.path, "-o", archive.path])
        }
        try FileManager.default.removeItem(at: source)
        return FilePath(archive.path(percentEncoded: false))
    }

    @Test(.systemTools("zip", "aa"), arguments: ["Tree.zip", "Tree.aar"])
    func extractsListsAndVerifies(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let path = try Self.archive(name, in: directory.url)
        let archive = try Archive.open(path)
        defer { archive.close() }
        #expect(archive.format == (name.hasSuffix(".zip") ? .zip : .appleArchive))

        let listed = try await archive.catalog().map(\.path.description)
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
    @Test(.systemTools("zip")) func encryptedZipAsksForItsPassword() async throws {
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
    @Test(.systemTools("zip")) func damageAndWrongPasswordsAreToldApart() async throws {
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
    @Test(.systemTools("zip"), .needs(.extendedAttributes)) func expansionCopiesTheQuarantineUnlessAsked() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let path = try Self.archive("Tree.zip", in: directory.url)
        let quarantine = Array("0081;673e3000;Safari;11111111-2222-3333-4444-555555555555".utf8)
        try ExtendedAttributes.set("com.apple.quarantine", to: quarantine, onItemAt: path.string)
        let with = try await ArchiveExpansion.expand(path)
        let without = try await ArchiveExpansion.expand(path, copiesQuarantine: false)
        func attribute(_ item: FilePath) throws -> [UInt8]? {
            try readItem(at: URL(filePath: item.appending("hello.txt").string), including: .attributes).attributes?["com.apple.quarantine"]
        }
        #expect(try attribute(with.path) == quarantine)
        #expect(try attribute(without.path) == nil)
    }

    /// Cancelling an expansion ends it as a cancellation, and leaves nothing beside the archive once the removal ends.
    @Test(.systemTools("zip")) func cancellingAnExpansionLeavesNothing() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.url.appending(path: "source/Many")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for index in 0..<4_000 {
            try Data(repeating: 0x61, count: 1_000).write(to: source.appending(path: "file-\(index).txt"))
        }
        let path = FilePath(directory.path("Many.zip").path(percentEncoded: false))
        try ExternalTool.run(#require(ExternalTool.systemTool("zip")), ["-q", "-r", "-1", path.string, "Many"], in: directory.url.appending(path: "source"))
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
    @Test(.systemTools("zip", "aa"), arguments: ["Tree.zip", "Tree.aar"])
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
    @Test(.systemTools("zip")) func aFailedExpansionLeavesNothing() async throws {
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
    @Test(.systemTools("zip"), .enabled(if: geteuid() != 0, "root writes in any folder")) func aFolderThatCantBeWrittenSaysSo() async throws {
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
        let listed = try await archive.catalog().map(\.path.description)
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
    @Test(.systemTools("ditto", "tar"), arguments: [
        ("Tree.tgz", ["-c", "-z", "-f"]), ("Tree.tar.xz", ["-c", "-J", "-f"]), ("Tree.cpgz", []),
        ("Tree.tar.lz", ["-c", "--lzip", "-f"]), ("Tree.tlz", ["-c", "--lzip", "-f"]),
        // A plain tar, compressed here: `tar` writes no Brotli.
        ("Tree.tar.br", ["-c", "-f"]),
    ])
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
            try ExternalTool.run(#require(ExternalTool.systemTool("ditto")), ["-c", "-z", "--keepParent", source.appending(path: "Project").path, path.string])
        } else {
            try ExternalTool.run(#require(ExternalTool.systemTool("tar")), tarArguments + [path.string, "Project"], in: source)
            if name.hasSuffix(".br") {
                var compressor = try Compressor(for: .brotli())
                let tar = try [UInt8](Data(contentsOf: URL(filePath: path.string)))
                try Data(compressor.compressAll(tar.span.bytes)).write(to: URL(filePath: path.string))
            }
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

    /// A plain XAR archive (bsdtar's) through the archive layer: listed, verified, expanded as its tree; the same
    /// archive named `.pkg` is an installer package without a component: its members.
    @Test(.systemTools("bsdtar")) func xar() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let source = directory.url.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "Project/inner"), withIntermediateDirectories: true)
        try Data("hello\n".utf8).write(to: source.appending(path: "Project/hello.txt"))
        try Data(SampleBytes.random(10_000)).write(to: source.appending(path: "Project/inner/long.bin"))
        let path = FilePath(directory.path("Tree.xar").path(percentEncoded: false))
        try ExternalTool.run(#require(ExternalTool.systemTool("bsdtar")), ["-c", "--format", "xar", "-f", path.string, "Project"], in: source)
        try FileManager.default.removeItem(at: source)
        let archive = try Archive.open(path)
        #expect(archive.format == .xar)
        let listed = try await archive.catalog().map(\.path.description)
        #expect(Set(listed) == ["Project", "Project/hello.txt", "Project/inner", "Project/inner/long.bin"])
        #expect(try await archive.verify().isEmpty)
        archive.close()
        let expanded = try await ArchiveExpansion.expand(path)
        #expect(expanded.path.lastComponent?.string == "Project")
        #expect(expanded.summary.files == 2)
        #expect(try readItem(at: URL(filePath: expanded.path.appending("hello.txt").string)).contents == Array("hello\n".utf8))

        let package = FilePath(directory.path("Installer.pkg").path(percentEncoded: false))
        try FileManager.default.copyItem(atPath: path.string, toPath: package.string)
        let opened = try Archive.open(package)
        #expect(opened.format == .installerPackage)
        #expect(try await Set(opened.catalog().map(\.path.description)) == Set(listed))
        #expect(try await opened.verify().isEmpty)
        opened.close()
    }

    /// A disk image whose first block starts like a compressed file is a disk image, neither that file (its first block
    /// alone, passing for the whole) nor a damaged one. The name `.xz` says what it is without the look.
    @Test func aDiskImageIsntACompressedFile() throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        let block: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00] + [UInt8](repeating: 0, count: 2000)
        let image = block + Array("koly".utf8) + [UInt8](repeating: 0, count: 508)
        let cases = [("Image.dmg", image, true), ("Image", image, true), ("image.xz", image, false), ("Other.dmg", block, false)]
        for (name, bytes, isImage) in cases {
            let path = FilePath(directory.path(name).path(percentEncoded: false))
            try Data(bytes).write(to: directory.path(name))
            let message = "“\(name)”, a disk image, can’t be read."
            do throws(ArchiveError) {
                try Archive.open(path).close()
                #expect(!isImage, "\(name)")
            } catch {
                #expect((error.message == message) == isImage, "\(name): \(error.message)")
            }
        }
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
    @Test(.systemTools("tar")) func tarsNamedLikeAMagicAreTars() throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        for name in ["bvx2-notes.txt", "BZh91AY&SY", "PK\u{3}\u{4}-notes.txt", "7z-like"] {
            try Data("x\n".utf8).write(to: directory.path(name))
            let tar = directory.path("first.tar")
            _ = try ExternalTool.run(#require(ExternalTool.systemTool("tar")), ["-c", "--format", "ustar", "-f", tar.path, name], in: directory.url)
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
        let listed = try await archive.catalog().count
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

    /// Encrypted RAR archives (RAR5 and RAR 1.5–4.x, headers or only data) ask for their password before anything is
    /// made, again for a wrong one, and open, verify, and extract with the right one.
    @Test(
        .enabled(if: (try? TestData.file(set: "rar-samples", name: "libarchive-test/test_read_format_rar5_encrypted.rar")) != nil, "run `Tools/test-data fetch rar-samples`"),
        arguments: [
            "libarchive-test/test_read_format_rar5_encrypted_filenames.rar", "libarchive-test/test_read_format_rar4_encrypted_filenames.rar",
            "rarfile/rar5-psw.rar", "junrar/test/resources/com/github/junrar/password/rar4-password-junrar.rar",
        ]
    )
    func encryptedRarAsksForItsPassword(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let path = try FilePath(TestData.file(set: "rar-samples", name: name).path(percentEncoded: false))
        let password = name.contains("junrar") ? "junrar" : "password"
        let asked = #expect(throws: ArchiveError.self) { _ = try Archive.open(path) }
        guard case let .credential(request)? = asked else { Issue.record("\(String(describing: asked))"); return }
        #expect(request == CredentialRequest(kind: .password))
        // A wrong password: refused at opening (encrypted headers, RAR5's check value), or else at extraction, once
        // every encrypted file fails its checksum (RAR 1.5–4.x).
        let wrong = ArchiveCredentials(values: [.password: password + "x"])
        do {
            let archive = try Archive.open(path, credentials: wrong)
            defer { archive.close() }
            let refused = await #expect(throws: ArchiveError.self) { _ = try await archive.extract(to: FilePath(directory.path("wrong").path(percentEncoded: false))) }
            guard case let .credential(request)? = refused else { Issue.record("\(String(describing: refused))"); return }
            #expect(request == CredentialRequest(kind: .password, isRetry: true))
        } catch {
            guard case let .credential(request) = error else { Issue.record("\(error)"); return }
            #expect(request == CredentialRequest(kind: .password, isRetry: true))
        }
        let archive = try Archive.open(path, credentials: ArchiveCredentials(values: [.password: password]))
        defer { archive.close() }
        #expect(try await archive.verify().isEmpty)
        let summary = try await archive.extract(to: FilePath(directory.path("out").path(percentEncoded: false)))
        #expect(summary.failures.isEmpty && summary.files > 0)
    }

    /// Formats newer than RAR5 are recognized and can't be read: unsupported, as a XAR archive is, not damage.
    @Test(arguments: [
        ("newer.rar", Array("Rar!".utf8) + [0x1A, 0x07, 0x02], "a RAR format newer than 5 (signature version 2)"),
    ])
    func newerRarIsUnsupported(name: String, signature: [UInt8], what: String) throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let path = directory.path(name)
        try Data(signature + [UInt8](repeating: 0, count: 64)).write(to: path)
        let error = #expect(throws: ArchiveError.self) { _ = try Archive.open(FilePath(path.path(percentEncoded: false))) }
        guard case .unsupported? = error else { Issue.record("\(String(describing: error))"); return }
        #expect(error?.message == "“\(name)”, \(what), can’t be read.")
    }

    /// A real RAR 4 archive (libarchive's): verified and extracted, its compressed files decoded.
    @Test(.enabled(if: (try? TestData.file(set: "rar-samples", name: "libarchive-test/test_read_format_rar.rar")) != nil, "run `Tools/test-data fetch rar-samples`"))
    func rar4() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let path = try FilePath(TestData.file(set: "rar-samples", name: "libarchive-test/test_read_format_rar.rar").path(percentEncoded: false))
        let archive = try Archive.open(path)
        defer { archive.close() }
        #expect(archive.format == .rar)
        #expect(try await archive.verify().isEmpty)
        let summary = try await archive.extract(to: FilePath(directory.path("out").path(percentEncoded: false)))
        #expect(summary.failures.isEmpty && summary.files > 0)
    }

    /// A classic StuffIt archive through the archive layer: listed, verified, and extracted with its forks and Finder
    /// information; a StuffIt X archive opens and lists.
    @Test(.enabled(if: (try? TestData.file(set: "stuffit-samples", name: "archive.org-mg-icons/dilbert_icons.sit")) != nil, "run `Tools/test-data fetch stuffit-samples`"))
    func stuffIt() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let path = try FilePath(TestData.file(set: "stuffit-samples", name: "archive.org-mg-icons/dilbert_icons.sit").path(percentEncoded: false))
        let archive = try Archive.open(path)
        defer { archive.close() }
        #expect(archive.format == .stuffIt)
        // Entries, not their resource forks (the catalog's `NAME/..namedfork/rsrc` items).
        let listed = try await archive.catalog().map(\.path.description).filter { !$0.hasSuffix("/..namedfork/rsrc") }
        #expect(listed.count == 27 && listed.contains("dilbert icons/alice"), "\(listed)")
        #expect(try await archive.verify().isEmpty)
        let out = directory.path("out")
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
        #expect(summary.failures.isEmpty && summary.files == 26)
        let alice = out.appending(path: "dilbert icons/alice").path(percentEncoded: false)
        #expect((extendedAttribute("com.apple.ResourceFork", of: alice)?.isEmpty == false) == TestDisk.current.has(.extendedAttributes))
        #expect(extendedAttribute("com.apple.FinderInfo", of: alice).map { Array($0.prefix(8)) } == TestDisk.current.kept(Array("TEXTttxt".utf8), .extendedAttributes))

        let sitx = try Archive.open(FilePath(TestData.file(set: "stuffit-samples", name: "archive.org-misc/BirdFluWAVE.sitx").path(percentEncoded: false)))
        defer { sitx.close() }
        let entries = try await sitx.catalog().map(\.path.description)
        #expect(sitx.format == .stuffIt && entries.contains("BirdFluWAVE/Strain"), "\(entries)")
    }

    static let lhaSamples = TestData.directory(set: "lha-samples").appending(path: "test/archives")

    /// LHA archives through the archive layer, whatever they're called: detected, listed, verified, and extracted; damage
    /// after good entries, and a method without a decoder, are the entries' failures.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: lhaSamples.path(percentEncoded: false)), "run `Tools/test-data fetch lha-samples`"))
    func lha() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        func open(_ name: String) throws -> Archive {
            try Archive.open(FilePath(Self.lhaSamples.appending(path: name).path(percentEncoded: false)))
        }
        for (index, name) in ["lha_unix114i/h2_subdir.lzh", "lharc113/subdir.lzh", "larc333/subdir.lzs", "explzh_723/declha_sfx_unicode.exe", "pmarc124/pm0.pma"].enumerated() {
            let archive = try open(name)
            defer { archive.close() }
            #expect(archive.format == .lha && archive.format.description == "LHA", "\(name)")
            let listed = try await archive.catalog()
            #expect(!listed.isEmpty && archive.knownEntryCount == listed.count, "\(name)")
            #expect(try await archive.verify().isEmpty, "\(name)")
            let out = directory.path("out-\(index)")
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
            #expect(summary.failures.isEmpty && summary.files > 0, "\(name)")
            let tree = try readTree(out)
            for item in listed { #expect(tree[item.path.description] != nil, "\(name): \(item.path)") }
        }
        let pm2 = try open("pmarc2/pm2.pma")
        defer { pm2.close() }
        #expect(try await pm2.verify().map(\.error.description) == ["Unsupported compression method -pm2- for 'GPL-2.'."])
        // Cut in its file.
        let truncated = try open("regression/truncated.lzh")
        defer { truncated.close() }
        #expect(try await truncated.verify().count == 1)
    }

    /// Encrypted StuffIt archives ask for the password, a wrong one again, before anything is extracted: classic DES
    /// (its `MKey` from the BinHex wrapper's resource fork) and StuffIt 5's RC4. A bare classic `.sit` (its resource fork,
    /// with the `MKey`, lost) opens, and its encrypted forks fail as unsupported encryption.
    @Test(.enabled(if: (try? TestData.file(set: "stuffit-samples", name: "ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sit.hqx")) != nil, "run `Tools/test-data fetch stuffit-samples`"))
    func stuffItPasswords() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        for name in ["testfile.stuffit45_dlx.mac9.password.sit.hqx", "testfile.stuffit651_dlx.mac9.password.sit"] {
            let path = try FilePath(TestData.file(set: "stuffit-samples", name: "ssokolow-stuffit-test-files/" + name).path(percentEncoded: false))
            for (credentials, isRetry) in [(ArchiveCredentials(), false), (ArchiveCredentials(values: [.password: "wrong"]), true)] {
                let refused = #expect(throws: ArchiveError.self) { _ = try Archive.open(path, credentials: credentials) }
                guard case let .credential(request)? = refused else { Issue.record("\(name): \(String(describing: refused))"); continue }
                #expect(request == CredentialRequest(kind: .password, isRetry: isRetry), "\(name)")
            }
            let archive = try Archive.open(path, credentials: ArchiveCredentials(values: [.password: "password"]))
            defer { archive.close() }
            #expect(archive.format == .stuffIt)
            #expect(try await archive.verify().isEmpty, "\(name)")
            let summary = try await archive.extract(to: FilePath(directory.path(name).path(percentEncoded: false)))
            #expect(summary.failures.isEmpty && summary.files > 0, "\(name)")
        }
        let bare = try Archive.open(FilePath(TestData.file(set: "stuffit-samples", name: "ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sit").path(percentEncoded: false)))
        defer { bare.close() }
        let failures = try await bare.verify()
        #expect(!failures.isEmpty && failures.allSatisfy { if case .stuffIt(.encrypted) = $0.error { true } else { false } })
    }

    /// A StuffIt archive split by StuffIt's segmenter (parts made here as XADMaster reads them: no sample exists) is read
    /// as the archive, from any part: the same entries as the archive alone.
    @Test(.enabled(if: (try? TestData.file(set: "stuffit-samples", name: "archive.org-mg-icons/dilbert_icons.sit")) != nil, "run `Tools/test-data fetch stuffit-samples`"))
    func stuffItSplit() async throws {
        let original = try FilePath(TestData.file(set: "stuffit-samples", name: "archive.org-mg-icons/dilbert_icons.sit").path(percentEncoded: false))
        let bytes = try [UInt8](Data(contentsOf: URL(filePath: original.string)))
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let pieceSize = bytes.count / 3 + 1
        var paths: [FilePath] = []
        for (index, start) in stride(from: 0, to: bytes.count, by: pieceSize).enumerated() {
            var header = [UInt8](repeating: 0, count: 100)
            header[0] = 0xB0
            header[1] = 0x56
            header[3] = UInt8(index + 1)
            let name = Array("dilbert_icons.sit".utf8)
            header[4] = UInt8(name.count)
            header.replaceSubrange(5..<(5 + name.count), with: name)
            header.replaceSubrange(68..<76, with: Array("SIT!SIT!".utf8))
            for (offset, value) in [(86, 0), (90, bytes.count)] {
                for byte in 0..<4 {
                    header[offset + byte] = UInt8(truncatingIfNeeded: value >> (24 - 8 * byte))
                }
            }
            let url = directory.path("dilbert_icons.sit.\(index + 1)")
            try Data(header + bytes[start..<min(bytes.count, start + pieceSize)]).write(to: url)
            paths.append(FilePath(url.path(percentEncoded: false)))
        }
        #expect(paths.count == 3)
        let plain = try Archive.open(original)
        defer { plain.close() }
        let expected = try await plain.catalog().map(\.path.description)
        for path in [paths[0], paths[2]] {
            let split = try Archive.open(path)
            defer { split.close() }
            #expect(split.format == .stuffIt, "\(path)")
            let listed = try await split.catalog().map(\.path.description)
            #expect(listed == expected)
            #expect(try await split.verify().isEmpty)
        }
    }

    /// Compact Pro archives as published, wrapped: one in a MacBinary I file whose data fork isn't padded (`appledraw51`), one whose
    /// file is cut short; then a cut `.sea`, a damaged `.cpt`, and another program's `.cpt`, each said to be what it is.
    @Test(.enabled(if: (try? TestData.file(set: "compactpro-samples", name: "da/appledraw51.cpt")) != nil, "run `Tools/test-data fetch compactpro-samples`"))
    func compactProAsPublished() async throws {
        func path(_ name: String) throws -> FilePath {
            try FilePath(TestData.file(set: "compactpro-samples", name: name).path(percentEncoded: false))
        }
        let archive = try Archive.open(path("da/appledraw51.cpt"))
        defer { archive.close() }
        #expect(archive.format == .stuffIt)
        let paths = try await archive.catalog().map(\.path.description)
        #expect(paths.count > 20 && paths.allSatisfy { $0.hasPrefix("•Draw 5.1") }, "\(paths)")
        #expect(try await archive.verify().isEmpty)

        func message(_ path: FilePath) -> String {
            do throws(ArchiveError) {
                try Archive.open(path).close()
                return "opened"
            } catch { return error.message }
        }
        #expect(try message(path("demo/guysmaccontacts.sea")) == "Archive is truncated while reading the Compact Pro archive in its MacBinary file.")
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        func written(_ name: String, _ bytes: Data) throws -> FilePath {
            try bytes.write(to: directory.path(name))
            return FilePath(directory.path(name).path(percentEncoded: false))
        }
        let whole = try Data(contentsOf: TestData.file(set: "compactpro-samples", name: "games/life_v1_0.cpt"))
        for name in ["cut.sea", "cut.cpt"] {
            #expect(try message(written(name, whole.prefix(20_000))) == "Archive is truncated while reading the Compact Pro directory.", "\(name)")
        }
        var damaged = whole
        damaged[damaged.count - 3] ^= 1
        #expect(try message(written("damaged.cpt", damaged)) == "Invalid Compact Pro directory: the archive is damaged.")
        #expect(try message(written("photo.cpt", Data("CPT9FILE".utf8) + Data(count: 500))) == "“photo.cpt” isn’t an archive or a compressed file.")
    }

    /// A StuffIt archive in MacBinary, BinHex, or AppleSingle is read as the archive: the same entries and failures as
    /// the archive alone (classic and StuffIt 5; StuffIt X too). A wrapped file that isn’t one this reads is the wrapper’s.
    @Test(.enabled(if: (try? TestData.file(set: "stuffit-samples", name: "ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.sit")) != nil, "run `Tools/test-data fetch stuffit-samples`"))
    func stuffItWrapped() async throws {
        func open(_ name: String) throws -> Archive {
            try Archive.open(FilePath(TestData.file(set: "stuffit-samples", name: name).path(percentEncoded: false)))
        }
        func contents(_ archive: Archive) async throws -> (paths: [String], failures: [String]) {
            let paths = try await archive.catalog().map(\.path.description)
            let failures = try await archive.verify().map(\.path)
            return (paths, failures)
        }
        for base in ["ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.sit", "ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.sit"] {
            let plain = try open(base)
            defer { plain.close() }
            let expected = try await contents(plain)
            #expect(!expected.paths.isEmpty)
            for wrapper in [".bin", ".hqx", base.contains("45") ? ".AS" : ".as"] {
                let wrapped = try open(base + wrapper)
                defer { wrapped.close() }
                #expect(wrapped.format == .stuffIt, "\(base + wrapper)")
                let found = try await contents(wrapped)
                #expect(found.paths == expected.paths && found.failures == expected.failures, "\(base + wrapper)")
            }
        }
        // A MacBinary `.sit` from the wild, extracted.
        let directory = try TemporaryDirectory(prefix: "NativeArchivesTests")
        defer { directory.remove() }
        let bin = try open("archive.org-Macintosh_Garden_Applications_2021_K/KeyboardCombiner.sit_.bin")
        defer { bin.close() }
        let summary = try await bin.extract(to: FilePath(directory.path("out").path(percentEncoded: false)))
        #expect(bin.format == .stuffIt && summary.failures.isEmpty && summary.files > 0)
        // Compact Pro inside, and StuffIt X: the archive.
        for name in ["archive.org-mg-icons/Dave_Aitken.hqx", "funet-mac-arcers/cptexpand100.sea"] {
            let compactPro = try open(name)
            defer { compactPro.close() }
            #expect(compactPro.format == .stuffIt, "\(name)")
            let found = try await contents(compactPro)
            #expect(found.paths.count > 1 && found.failures.isEmpty, "\(name): \(found)")
        }
        let sitx = try open("ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.comment.sitx.as")
        defer { sitx.close() }
        #expect(sitx.format == .stuffIt)
        // A Windows self-extractor is StuffIt; another program named `.exe` is nothing.
        let exe = try open("ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.exe")
        defer { exe.close() }
        let exePaths = try await exe.catalog().map(\.path.description)
        #expect(exe.format == .stuffIt && !exePaths.isEmpty)
        let program = directory.path("program.exe")
        try Data(Array("MZ".utf8) + [UInt8](repeating: 0, count: 600)).write(to: program)
        #expect(throws: ArchiveError.self) { _ = try Archive.open(FilePath(program.path(percentEncoded: false))) }
        #expect(ArchiveExpansion.folderName(for: FilePath("/tmp/Old Stuff.sit.hqx")) == "Old Stuff")
        #expect(ArchiveExpansion.folderName(for: FilePath("/tmp/App.SEA.bin")) == "App")
    }

    /// The expansion's warning: quarantine, items not made, and resource forks (one and several); nothing for the rest.
    @Test func shortfallWarnings() {
        #expect(ArchiveExpansion.warning(for: VolumeShortfalls(copiedHardLinks: 3, itemsWithoutFlags: 2)) == nil)
        #expect(
            ArchiveExpansion.warning(for: VolumeShortfalls(filesWithoutResourceForks: 1))
                == "1 file was made without its resource fork: the volume doesn’t keep it. Classic Mac applications and documents may not open without their forks."
        )
        #expect(
            ArchiveExpansion.warning(for: VolumeShortfalls(unsupportedItems: 1, filesWithoutResourceForks: 2))
                == "1 link or special file wasn’t made: the volume can’t hold it. 2 files were made without their resource forks: the volume doesn’t keep them. Classic Mac applications and documents may not open without their forks."
        )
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
        #expect(zip.mayBeWrongPassword(.crcMismatch("Project/inner/long.txt", expected: 1, actual: 2), password: "sesame"))
        // Garbage deflate can end at once: a size mismatch (seen in the app's tests, 1 run in a few hundred).
        #expect(zip.mayBeWrongPassword(.sizeMismatch("Project/inner/long.txt", expected: 2400, actual: 1), password: "sesame"))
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
        // Every compression a single compressed file can have, after `.tar` (one table: they drifted apart).
        for compression in ["gz", "gzip", "bz2", "bz", "xz", "zst", "lzma", "Z", "lz4", "lzfse", "br", "lz"] {
            #expect(ArchiveExpansion.folderName(for: FilePath("/a/site.tar.\(compression)")) == "site", "\(compression)")
        }
        #expect(ArchiveExpansion.folderName(for: "/a/site.cpio.gz") == "site")
        #expect(ArchiveExpansion.folderName(for: "/a/site.CPIO.Br") == "site")
        #expect(ArchiveExpansion.folderName(for: "/a/.tar.gz") == ".tar.gz")
        #expect(ArchiveExpansion.folderName(for: "/a/...tar.lz") == "...tar.lz")
        // A short form is one extension already; a compressed file that isn't a tar keeps its inner extension.
        #expect(ArchiveExpansion.folderName(for: "/a/site.tlz") == "site")
        #expect(ArchiveExpansion.folderName(for: "/a/site.tz2") == "site")
        #expect(ArchiveExpansion.folderName(for: "/a/notes.txt.lz") == "notes.txt")
        #expect(ArchiveExpansion.folderName(for: "/a/README") == "README")
        // A RAR volume: its set's name.
        #expect(ArchiveExpansion.folderName(for: "/a/backup.part03.rar") == "backup")
        #expect(ArchiveExpansion.folderName(for: "/a/Backup.v2.PART1.RAR") == "Backup.v2")
        #expect(ArchiveExpansion.folderName(for: "/a/backup.rar") == "backup")
        #expect(ArchiveExpansion.folderName(for: "/a/backup.partial.rar") == "backup.partial")
        #expect(ArchiveExpansion.folderName(for: "/a/.part1.rar") == ".part1.rar")
        #expect(ArchiveExpansion.folderName(for: "/a/backup.r07") == "backup")
        // Volumes of one set share a key; a plain `.rar` is old numbering's first.
        #expect(ArchiveVolumeSet(of: "/a/Backup.part03.rar")?.key == ArchiveVolumeSet(of: "/a/backup.PART1.RAR")?.key)
        #expect(ArchiveVolumeSet(of: "/a/backup.r07")?.key == ArchiveVolumeSet(of: "/a/backup.rar")?.key)
        #expect(ArchiveVolumeSet(of: "/a/backup.r07")?.key != ArchiveVolumeSet(of: "/a/backup.part1.rar")?.key)
        #expect(ArchiveVolumeSet(of: "/b/backup.r07")?.key != ArchiveVolumeSet(of: "/a/backup.r07")?.key)
        #expect(ArchiveVolumeSet(of: "/a/backup.zip")?.key == nil)
        // A stem that can't name an item: the whole name.
        #expect(ArchiveExpansion.folderName(for: "/a/..zip") == "..zip")
        #expect(ArchiveExpansion.folderName(for: "/a/...tar.gz") == "...tar.gz")
        #expect(ArchiveExpansion.folderName(for: "/a/.tar.gz") == ".tar.gz")
    }
}
