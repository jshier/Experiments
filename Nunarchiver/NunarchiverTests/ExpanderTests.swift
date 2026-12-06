import BytesTestSupport
import Disk
import DiskTestSupport
import Foundation
import NativeArchives
import NativeZip
import Nunarchiver
import System
import Testing

/// The live expander on real archives (made here with `/usr/bin/zip`, `ditto`, and `aea`), in a temporary directory of
/// each test's own: naming, the folder Archive Utility makes, passwords, and cancellation. (The expansion is
/// NativeArchives' `ArchiveExpansion`, whose tests cover formats, folder names, and warnings; the publishing is Disk's
/// `Destination.publishUnwrapped`, tested there; the comparison with Archive Utility's output, item by item, is in
/// Disk/RESULTS.md.)
@Suite struct ExpanderTests {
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
    @Test(.timeLimit(.minutes(1))) func `an archive expands onto exFAT`() async throws {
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

    /// The Settings toggle "Don't quarantine expanded items" (`nunarchive --no-quarantine`): from a quarantined archive,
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
            let zip = try ZipArchive(url: archive)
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
            // Neither attempt left anything beside the archive.
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Secret.zip"])

            let right = ArchiveCredentials(values: [.password: "sesame"])
            #expect(await expander.expand(archive, id: UUID(), credentials: right) == .expanded(directory.appending(path: "secret.txt")))
            #expect(try Data(contentsOf: directory.appending(path: "secret.txt")) == Data("secret\n".utf8))
        }
    }

    /// `aea`'s archives: a password (profile 5), a symmetric key (profile 1), and one signed by a key of its own with
    /// no certificate chain (profile 0: the signer's public key is asked for; Archive Utility fails with "Error 22").
    @Test func `encrypted Apple archives ask for what their profile needs`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("contents\n".utf8).write(to: source.appending(path: "file.txt"))
            let plain = directory.appending(path: "plain.aar")
            try ExternalTool.run("/usr/bin/aa", ["archive", "-d", source.path, "-o", plain.path, "-include-path", "file.txt"])
            try FileManager.default.removeItem(at: source)
            let expander = LiveArchiveExpander(journal: nil)
            let expanded = directory.appending(path: "file.txt")
            func expand(_ archive: URL, _ values: [CredentialKind: String]) async -> ExpansionOutcome {
                await expander.expand(archive, id: UUID(), credentials: ArchiveCredentials(values: values))
            }

            let password = directory.appending(path: "password.aea")
            try ExternalTool.run("/usr/bin/aea", ["encrypt", "-profile", "5", "-password-value", "correct horse battery staple 42", "-i", plain.path, "-o", password.path])
            #expect(await expand(password, [:]) == .needsCredential(CredentialRequest(kind: .password)))
            #expect(await expand(password, [.password: "wrong"]) == .needsCredential(CredentialRequest(kind: .password, isRetry: true)))
            #expect(await expand(password, [.password: "correct horse battery staple 42"]) == .expanded(expanded))
            try FileManager.default.removeItem(at: expanded)

            let key = String(repeating: "0123456789abcdef", count: 4)
            let symmetric = directory.appending(path: "symmetric.aea")
            try ExternalTool.run("/usr/bin/aea", ["encrypt", "-profile", "1", "-key-value", "hex:\(key)", "-i", plain.path, "-o", symmetric.path])
            #expect(await expand(symmetric, [:]) == .needsCredential(CredentialRequest(kind: .key)))
            #expect(await expand(symmetric, [.key: "not a key"]) == .needsCredential(CredentialRequest(kind: .key, isRetry: true)))
            #expect(await expand(symmetric, [.key: String(key.reversed())]) == .needsCredential(CredentialRequest(kind: .key, isRetry: true)))
            #expect(await expand(symmetric, [.key: key]) == .expanded(expanded))
            try FileManager.default.removeItem(at: expanded)

            let privateKey = directory.appending(path: "sign.pem"), publicKey = directory.appending(path: "sign.pub.pem")
            let otherKey = directory.appending(path: "other.pem"), otherPublicKey = directory.appending(path: "other.pub.pem")
            for (secret, open) in [(privateKey, publicKey), (otherKey, otherPublicKey)] {
                // A scalar with a leading zero byte makes a PEM `aea` can't parse (1 in 256): make another.
                var signed = false
                for _ in 0..<8 where !signed {
                    try ExternalTool.run("/usr/bin/openssl", ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", secret.path])
                    try ExternalTool.run("/usr/bin/openssl", ["ec", "-in", secret.path, "-pubout", "-out", open.path])
                    signed = (try? ExternalTool.run("/usr/bin/aea", ["encrypt", "-profile", "0", "-sign-priv", secret.path, "-i", plain.path, "-o", directory.appending(path: "probe.aea").path])) != nil
                }
                try #require(signed)
                try FileManager.default.removeItem(at: directory.appending(path: "probe.aea"))
            }
            let signed = directory.appending(path: "signed.aea")
            try ExternalTool.run("/usr/bin/aea", ["encrypt", "-profile", "0", "-sign-priv", privateKey.path, "-i", plain.path, "-o", signed.path])
            #expect(await expand(signed, [:]) == .needsCredential(CredentialRequest(kind: .signingPublicKey)))
            #expect(await expand(signed, [.signingPublicKey: "nonsense"]) == .needsCredential(CredentialRequest(kind: .signingPublicKey, isRetry: true)))
            let other = try String(contentsOf: otherPublicKey, encoding: .utf8)
            #expect(await expand(signed, [.signingPublicKey: other]) == .needsCredential(CredentialRequest(kind: .signingPublicKey, isRetry: true)))
            // As a one-line text field leaves a pasted PEM: its line breaks as spaces.
            let pem = try String(contentsOf: publicKey, encoding: .utf8).replacing("\n", with: " ")
            #expect(await expand(signed, [.signingPublicKey: pem]) == .expanded(expanded))

            // Nothing but the archives, the keys, and the one expansion: no staging directories.
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            #expect(names == ["file.txt", "other.pem", "other.pub.pem", "password.aea", "plain.aar", "sign.pem", "sign.pub.pem", "signed.aea", "symmetric.aea"])
        }
    }

    /// Cancelling the expansion's task (what the row's cancel button and quitting do) stops it and removes what it
    /// staged: only the archive is left.
    @Test func `cancelling stops the expansion and discards what was staged`() async throws {
        try await withTemporaryDirectory { directory in
            let source = directory.appending(path: "source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            // 6,000 small files: long enough to cancel in the middle of.
            let contents = Data(repeating: 0x61, count: 2_000)
            for index in 0..<6_000 {
                try contents.write(to: source.appending(path: "file-\(index).txt"))
            }
            let archive = directory.appending(path: "Many.zip")
            try ExternalTool.run("/usr/bin/zip", ["-q", "-r", "-1", archive.path, "."], in: source)
            try FileManager.default.removeItem(at: source)

            let expander = LiveArchiveExpander(journal: nil)
            let id = UUID()
            let expansion = Task { await expander.expand(archive, id: id, credentials: ArchiveCredentials()) }
            // Once it's writing: cancel.
            var atCancel = ExpansionProgress()
            for _ in 0..<20_000 {
                atCancel = expander.progress(of: id) ?? ExpansionProgress()
                if atCancel.entries > 0 { break }
                try await Task.sleep(for: .microseconds(200))
            }
            expansion.cancel()
            let outcome = await expansion.value
            let entriesAtCancel = atCancel.entries
            #expect(entriesAtCancel > 0 && entriesAtCancel < 6_000, "cancelled after \(entriesAtCancel) entries")
            // A ZIP's totals come from its directory before anything is written, so the first reading with an entry
            // already has a fraction: the row's bar is determinate from then.
            #expect(atCancel.barFraction != nil, "no fraction with \(entriesAtCancel) entries written")
            #expect(outcome == .cancelled)
            // Nothing visible is left at once: what was staged is set aside under a hidden `.discarded-` name and
            // removed in the background (Disk's `Destination.discard()`), gone soon after.
            let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(left.filter { !$0.hasPrefix(".") } == ["Many.zip"])
            #expect(left.allSatisfy { $0 == "Many.zip" || $0.hasPrefix(".Many.discarded-") }, "\(left)")
            var remaining = left
            for _ in 0..<500 where remaining != ["Many.zip"] {
                try await Task.sleep(for: .milliseconds(10))
                remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            }
            #expect(remaining == ["Many.zip"])
            #expect(expander.progress(of: id) == nil)
        }
    }

    /// A directory of the test's own, removed when `body` returns.
    private func withTemporaryDirectory(_ body: (URL) async throws -> Void) async throws {
        // Resolved (`/private/var/…`): the expander reports where things went from the descriptor's own path.
        let directory = try TemporaryDirectory(prefix: "NunarchiverTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        try await body(directory.url)
    }
}
