import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeZip
import NativeZipFoundation // `ZipArchive(url:)`, for every file here
import Testing
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// Archives from other tools (TestData/nativezip-formats, made by Fixtures/formats/make-fixtures.sh through
// `Tools/test-data fetch`): every compression method and encryption scheme NativeZip reads, prepended data,
// and the names and paths extraction has to make safe. Every entry's CRC-32 was computed by the tool that made
// it, so `verify` checks the decoders against data that doesn't come from them.

private func fixture(_ name: String) throws -> ZipArchive {
    try ZipArchive(url: TestData.file(set: "nativezip-formats", name: name))
}

private func contents(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
}

/// An archive with an entry of a method that isn't read, WavPack (97): ppmd.zip, whose payload is no stream of either, with its method changed.
private func wavPack(in directory: URL) throws -> ZipArchive {
    var bytes = try [UInt8](Data(contentsOf: TestData.file(set: "nativezip-formats", name: "ppmd.zip")))
    // The method, 8 bytes into the local header and 10 into the central directory's.
    for (signature, offset) in [([0x50, 0x4B, 3, 4], 8), ([0x50, 0x4B, 1, 2], 10)] as [([UInt8], Int)] {
        let header = try #require(bytes.indices.dropLast(3).first { bytes[$0..<($0 + 4)].elementsEqual(signature) })
        #expect(bytes[header + offset] == 98)
        bytes[header + offset] = 97
    }
    let url = directory.appending(path: "wavpack.zip")
    try Data(bytes).write(to: url)
    return try ZipArchive(url: url)
}

/// Runs /usr/bin/zip in `directory` with `arguments`.
private func zip(_ arguments: [String], in directory: URL) throws {
    try ExternalTool.run(ExternalTool.systemTool("zip")!, ["-q"] + arguments, in: directory)
}

/// One archive per method (and cipher) with a single entry of 3.3 to 6 MB: output over several of the decoder's 1 MB
/// chunks, with matches reaching back across them; extraction takes its pipelined path (4 MB and up, below that one
/// task decodes and writes each chunk in turn). bzip2-large's entry repeats 20 KB; deflate64-large's is fixed-Huffman
/// Deflate64 with long matches at every distance; the stored and deflated ones hold 5.1 MB of one text, and the others
/// 5 MB of another, or (LZMA, xz, bzip2-zipcrypto, and the dynamic Deflate64 ones) its first 3.3 MB.
private let largeFixtures = [
    "large-zipcrypto-stored.zip", "large-aes256-store.zip",
    "large-zipcrypto-deflated.zip", "large-aes256-deflate.zip",
    "deflate64-large.zip", "deflate64-dynamic.zip", "deflate64-zipcrypto.zip",
    "bzip2-large.zip", "bzip2-zipcrypto.zip",
    "lzma-large.zip", "lzma-zipcrypto.zip",
    "xz-large.zip", "xz-zipcrypto.zip",
    "zstd-large.zip", "zstd-zipcrypto.zip",
]

@Suite(.diskLifetimes) struct FormatTests {
    @Test(arguments: ["bzip2.zip", "lzma.zip", "xz.zip", "deflate64.zip", "zstd.zip", "zipcrypto.zip", "bsdtar-traditional.zip",
                      "bsdtar-aes128.zip", "bsdtar-aes256.zip", "prefixed.zip", "prefixed-adjusted.zip"] + largeFixtures)
    func decodesAndVerifies(name: String) async throws {
        let archive = try fixture(name)
        let failures = try await archive.verify(password: "secret")
        #expect(failures.isEmpty, "\(name): \(failures.map(\.error))")
    }

    /// One decoder reads every method's entries in turn (each encrypted one too), then the small ones again in reverse:
    /// nothing from one entry or method is left over for the next (each entry's size and CRC-32 are checked).
    @Test func readsEveryMethodWithOneDecoder() throws {
        let small = ["bzip2.zip", "lzma.zip", "xz.zip", "deflate64.zip", "zstd.zip", "zipcrypto.zip", "bsdtar-aes256.zip"]
        let encrypted = ["bzip2-zipcrypto.zip", "lzma-zipcrypto.zip", "xz-zipcrypto.zip", "deflate64-zipcrypto.zip", "zstd-zipcrypto.zip"]
        var decoder = ZipDecoder()
        for name in small + encrypted + small.reversed() {
            let archive = try fixture(name)
            for entry in archive.entries {
                var count: UInt64 = 0
                try archive.contents(of: entry, using: &decoder, password: "secret") { count += UInt64($0.byteCount) }
                #expect(count == entry.uncompressedSize, "\(name)")
            }
        }
    }

    @Test func recognizesMethodsAndEncryption() throws {
        #expect(try fixture("deflate64.zip").entries[0].method == ZipArchive.Method.deflate64)
        #expect(try fixture("bzip2.zip").entries[0].method == ZipArchive.Method.bzip2)
        #expect(try fixture("xz.zip").entries[0].method == ZipArchive.Method.xz)
        #expect(try fixture("zstd.zip").entries[0].method == ZipArchive.Method.zstd)
        #expect(try fixture("zipcrypto.zip").entries[0].encryption == .traditional)
        for (name, method) in [("bzip2-zipcrypto.zip", ZipArchive.Method.bzip2), ("lzma-zipcrypto.zip", ZipArchive.Method.lzma),
                               ("xz-zipcrypto.zip", ZipArchive.Method.xz), ("deflate64-zipcrypto.zip", ZipArchive.Method.deflate64)] {
            let entry = try fixture(name).entries[0]
            #expect(entry.method == method && entry.encryption == .traditional, "\(name)")
        }
        // Python's zipfile writes LZMA with an end marker (flag bit 1).
        #expect(try fixture("lzma-zipcrypto.zip").entries[0].flags & 0x2 != 0)
        // AES entries report the real method, not 99. bsdtar writes AE-2 (no CRC) for small entries.
        let aes = try fixture("bsdtar-aes256.zip").entries[0]
        #expect(aes.method == ZipArchive.Method.deflated)
        if case let .aes(bits, _) = aes.encryption { #expect(bits == 256) } else { Issue.record("not AES: \(String(describing: aes.encryption))") }
    }

    @Test func rejectsUnsupportedMethods() async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        let failures = try await wavPack(in: temporary.url).verify()
        guard case .unsupportedMethod(97, _)? = failures.first?.error else {
            Issue.record("expected unsupportedMethod(97): \(failures)")
            return
        }
    }

    @Test(arguments: ["zipcrypto.zip", "bsdtar-traditional.zip", "bsdtar-aes128.zip", "bsdtar-aes256.zip"])
    func checksPasswords(name: String) async throws {
        let archive = try fixture(name)
        let entry = archive.entries[0]
        #expect(archive.passwordMatches("secret", for: entry))
        #expect(!archive.passwordMatches("wrong!", for: entry))

        let missing = try await archive.verify()
        #expect(missing.count == 1)
        #expect(missing.first?.error == .passwordRequired(entry.path))
        // A wrong password fails its check (or, once in 256 tries for the traditional cipher, the CRC-32).
        let wrong = try await archive.verify(password: "wrong!")
        #expect(wrong.count == 1)
    }

    #if canImport(CommonCrypto)
    /// Every key size's check, with a verifier derived by CommonCrypto, and one with each of its bits wrong.
    @Test(arguments: [128, 192, 256]) func checksPasswordsOfEveryKeySize(bits: Int) throws {
        var bytes = try [UInt8](Data(contentsOf: TestData.file(set: "nativezip-formats", name: "bsdtar-aes256.zip")))
        let header = try Int(fixture("bsdtar-aes256.zip").entries[0].localHeaderOffset)
        // The key's size in both headers' extra field (0x9901: its size, a version, `AE`, then that).
        for index in 0..<(bytes.count - 8) where bytes[index..<(index + 4)].elementsEqual([0x01, 0x99, 7, 0]) { bytes[index + 8] = UInt8(bits / 64 - 1) }
        let salt = header + 30 + Int(bytes[header + 26]) + Int(bytes[header + 28]), verifier = salt + bits / 16
        var derived = [UInt8](repeating: 0, count: bits / 4 + 2)
        let saltBytes = Array(bytes[salt..<verifier])
        #expect(CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), "secret", 6, saltBytes, saltBytes.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1000, &derived, derived.count) == 0)
        bytes.replaceSubrange(verifier..<(verifier + 2), with: derived.suffix(2))
        let directory = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { directory.remove() }
        let url = directory.url.appending(path: "keys.zip")
        for flipped in [nil] + (0..<16).map(Optional.some) {
            var archived = bytes
            if let flipped { archived[verifier + flipped / 8] ^= 1 << (flipped % 8) }
            try Data(archived).write(to: url)
            let archive = try ZipArchive(url: url)
            guard case .aes(bits, _)? = archive.entries[0].encryption else {
                Issue.record("not AES-\(bits)")
                return
            }
            #expect(archive.passwordMatches("secret", for: archive.entries[0]) == (flipped == nil), "\(flipped ?? -1)")
            #expect(!archive.passwordMatches("secrets", for: archive.entries[0]))
        }
    }
    #endif

    @Test func detectsTamperedAESData() async throws {
        var bytes = try [UInt8](Data(contentsOf: TestData.file(set: "nativezip-formats", name: "bsdtar-aes256.zip")))
        let archive = try fixture("bsdtar-aes256.zip")
        // Flip a byte of ciphertext: after the local header, its name, the 16-byte salt and 2-byte verifier.
        let header = Int(archive.entries[0].localHeaderOffset)
        let nameLength = Int(bytes[header + 26]) | Int(bytes[header + 27]) << 8
        let extraLength = Int(bytes[header + 28]) | Int(bytes[header + 29]) << 8
        bytes[header + 30 + nameLength + extraLength + 18 + 5] ^= 0x01
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        let directory = temporary.url
        let tampered = directory.appending(path: "tampered.zip")
        try Data(bytes).write(to: tampered)

        let failures = try await ZipArchive(url: tampered).verify(password: "secret")
        #expect(failures.first?.error == .authenticationFailed(archive.entries[0].path))
    }

    @Test func findsPrependedData() throws {
        #expect(try fixture("prefixed.zip").leadingByteCount == 5000)
        #expect(try fixture("prefixed-adjusted.zip").leadingByteCount == 0)
    }

    @Test func decodesNames() throws {
        #expect(try fixture("unicode-path.zip").entries.map(\.path) == ["café.txt"])
        #expect(try fixture("dos-backslash.zip").entries.map(\.path) == ["dir/sub/dos.txt"])
    }
}

@Suite(.diskLifetimes) struct ExtractionTests {
    @Test func makesUnsafePathsSafe() async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        let directory = temporary.url
        var adjusted: [String] = []
        let observer = ZipExtractionObserver(onEvent: { event in
            if case let .pathAdjusted(_, path) = event { adjusted.append(path.string) }
        })
        let summary = try await fixture("unsafe-paths.zip").extract(to: FilePath(directory.path), observer: observer)

        #expect(adjusted == ["abs/root.txt", "escape.txt", "a/b/inner.txt"])
        // The summary carries Disk's report: what was made.
        #expect(summary.failures.isEmpty && summary.report.files == 4 && summary.report.fileBytes > 0, "\(summary.report.files)")
        #expect(try contents(directory.appending(path: "abs/root.txt")) == "absolute\n")
        #expect(try contents(directory.appending(path: "escape.txt")) == "escape\n")
        #expect(try contents(directory.appending(path: "a/b/inner.txt")) == "inner\n")
        #expect(!FileManager.default.fileExists(atPath: directory.deletingLastPathComponent().appending(path: "escape.txt").path))
    }

    @Test func resolvesDuplicateNames() async throws {
        for (policy, expected) in [(OverwritePolicy.always, "second\n"), (.never, "first\n")] {
            let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
            defer { temporary.remove() }
            let directory = temporary.url
            var options = ZipExtractionOptions()
            options.overwrite = policy
            var skipped = 0
            let observer = ZipExtractionObserver(onEvent: { if case .skipped = $0 { skipped += 1 } })
            try await fixture("duplicates.zip").extract(to: FilePath(directory.path), options: options, observer: observer)
            #expect(try contents(directory.appending(path: "same.txt")) == expected)
            // The second `same.txt`, and `case.txt` where it is `Case.txt`.
            #expect(skipped == (expected == "first\n" ? (TestDisk.current.has(.caseInsensitiveNames) ? 2 : 1) : 0))
        }
    }

    /// Sixteen paths, each three times in a row: every copy waits for the one before it to be written (the writers take
    /// adjacent copies together), and the last is kept. A lost wake-up hangs it.
    @Test(.timeLimit(.minutes(1))) func replacesEachPathTwiceInOrder() async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        var entries: [HostileSizeTests.Entry] = []
        for path in 0..<16 {
            for copy in 0..<3 {
                entries.append(HostileSizeTests.Entry(name: "file\(path).txt", data: Array("path \(path), copy \(copy)\n".utf8)))
            }
        }
        let archive = try ZipArchive(url: HostileSizeTests.archive(entries, in: temporary.url))
        let directory = temporary.url.appending(path: "out")
        var options = ZipExtractionOptions()
        options.overwrite = .always
        try await archive.extract(to: FilePath(directory.path), options: options)
        for path in 0..<16 {
            #expect(try contents(directory.appending(path: "file\(path).txt")) == "path \(path), copy 2\n")
        }
    }

    @Test func extractsSeveralArchivesTogether() async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        let directory = temporary.url
        let archives = try ["bzip2.zip", "xz.zip", "deflate64.zip", "symlink.zip"].map(fixture)
        let failures = try await ZipExtractor.extract(into: FilePath(directory.path)) { extractor async throws(ZipError) in
            for archive in archives {
                try await extractor.add(archive)
            }
        }.failures
        #expect(failures.isEmpty, "\(failures)")
        // bzip2.zip and xz.zip both hold sample.txt: the later archive's is kept.
        #expect(try Data(contentsOf: directory.appending(path: "sample.txt")).count == 300_000)
        #expect(try Data(contentsOf: directory.appending(path: "deflate64.bin")).count > 2_000_000)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: directory.appending(path: "link").path) == "dir/target.txt")
    }

    /// Every method's large entries, plain and encrypted (decrypted in pieces as they're extracted), through the
    /// pipelined path: decoded in a child task into two alternating buffers, each reading the other's end as history.
    @Test func extractsLargeEntriesOfEveryMethod() async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        let directory = temporary.url
        var options = ZipExtractionOptions()
        options.password = "secret"
        let archives = try largeFixtures.map { try (name: $0, archive: fixture($0)) }
        let failures = try await ZipExtractor.extract(into: FilePath(directory.path)) { extractor async throws(ZipError) in
            for (name, archive) in archives {
                _ = try await extractor.add(archive, into: FilePath(name), options: options)
            }
        }.failures
        #expect(failures.isEmpty, "\(failures)")
        // Beyond the CRC-32s: the texts the fixtures share (`largeFixtures`) compared.
        let stored = try Data(contentsOf: directory.appending(path: "large-zipcrypto-stored.zip/large.txt"))
        let text = try Data(contentsOf: directory.appending(path: "zstd-large.zip/large.txt"))
        #expect(stored.count == 17 * 300_000 && text.count == 5_000_000)
        for name in largeFixtures {
            let entry = try fixture(name).entries[0]
            let extracted = try Data(contentsOf: directory.appending(path: name).appending(path: entry.path))
            #expect(UInt64(extracted.count) == entry.uncompressedSize, "\(name)")
            switch extracted.count {
            case stored.count: #expect(extracted == stored, "\(name)")
            case text.count, 3_300_000: #expect(extracted == text.prefix(extracted.count), "\(name)")
            default: break
            }
        }
    }

    @Test func collectsFailuresAndExtractsTheRest() async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        let directory = temporary.url
        let (unread, crypto, bzip2) = try (wavPack(in: directory), fixture("zipcrypto.zip"), fixture("bzip2.zip"))
        let failures = try await ZipExtractor.extract(into: FilePath(directory.path)) { extractor async throws(ZipError) in
            try await extractor.add(unread, into: "wavpack")
            try await extractor.add(crypto, into: "crypto")
            try await extractor.add(bzip2, into: "bzip2")
        }.failures
        #expect(failures.count == 2)
        #expect(failures.map(\.error) == [
            .unsupportedMethod(97, unread.entries[0].path), .passwordRequired(crypto.entries[0].path),
        ])
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "bzip2/sample.txt").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "wavpack/sample.txt").path))
    }

    /// Small entries (written whole, in one write) whose recorded CRC-32 is wrong: the check after the last write fails
    /// the file, which is removed, and the error is the decoder's own (thrown, and in the failures).
    @Test(arguments: [["-0"], ["-9"]])
    func failsSmallEntriesAfterTheirLastWrite(_ method: [String]) async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        let directory = temporary.url
        try Data(SampleBytes.text(20_000, seed: 3)).write(to: directory.appending(path: "small.txt"))
        try zip(method + ["small.zip", "small.txt"], in: directory)
        var bytes = try [UInt8](Data(contentsOf: directory.appending(path: "small.zip")))
        // The central directory's CRC-32 (what the extractor checks): 16 bytes into its header.
        let central = try #require(bytes.indices.dropLast(4).last { bytes[$0] == 0x50 && bytes[$0 + 1] == 0x4B && bytes[$0 + 2] == 1 && bytes[$0 + 3] == 2 })
        bytes[central + 16] ^= 0xFF
        let damaged = directory.appending(path: "damaged.zip")
        try Data(bytes).write(to: damaged)

        let out = directory.appending(path: "out")
        do throws(ZipError) {
            try await ZipArchive(url: damaged).extract(to: FilePath(out.path))
            Issue.record("no error")
        } catch {
            if case .crcMismatch("small.txt", _, _) = error {} else { Issue.record("\(error)") }
        }
        #expect(!FileManager.default.fileExists(atPath: out.appending(path: "small.txt").path))

        let collected = directory.appending(path: "collected")
        let failures = try await ZipExtractor.extract(into: FilePath(collected.path)) { extractor async throws(ZipError) in
            try await extractor.add(ZipArchive(url: damaged))
        }.failures
        #expect(failures.count == 1)
        if case .crcMismatch("small.txt", _, _)? = failures.first?.error {} else { Issue.record("\(failures)") }
        #expect(!FileManager.default.fileExists(atPath: collected.appending(path: "small.txt").path))
    }

    /// A stored entry big enough to be copied in pieces, intact and then with one byte changed.
    @Test func copiesLargeStoredEntriesInPieces() async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        let directory = temporary.url
        var rng = SplitMix64(seed: 11)
        var data = [UInt8](repeating: 0, count: 40 << 20 | 12_345)
        for index in stride(from: 0, to: data.count - 8, by: 8) {
            data.withUnsafeMutableBytes { $0.storeBytes(of: rng.next(), toByteOffset: index, as: UInt64.self) }
        }
        try Data(data).write(to: directory.appending(path: "big.bin"))
        try zip(["-0", "stored.zip", "big.bin"], in: directory)

        let out = directory.appending(path: "out")
        try await ZipArchive(url: directory.appending(path: "stored.zip")).extract(to: FilePath(out.path))
        #expect(try Data(contentsOf: out.appending(path: "big.bin")) == Data(data))

        // Corrupt one byte in the last piece: the combined CRC-32 must catch it, and the file is removed.
        var archive = try [UInt8](Data(contentsOf: directory.appending(path: "stored.zip")))
        archive[archive.count - 200] ^= 0xFF
        try Data(archive).write(to: directory.appending(path: "corrupt.zip"))
        let corruptOut = directory.appending(path: "corrupt")
        let corrupt = try ZipArchive(url: directory.appending(path: "corrupt.zip"))
        let error = await #expect(throws: ZipError.self) {
            try await corrupt.extract(to: FilePath(corruptOut.path))
        }
        if case .crcMismatch("big.bin", _, _)? = error {} else { Issue.record("\(String(describing: error))") }
        #expect(!FileManager.default.fileExists(atPath: corruptOut.appending(path: "big.bin").path))
    }

    /// Entries over the pipelining threshold (DEFLATE and bzip2): decoded in one task, written and checksummed
    /// in another.
    @Test func pipelinesLargeEntries() async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        let directory = temporary.url
        var text = [UInt8]()
        var rng = SplitMix64(seed: 3)
        let words = ["zip", "entry", "pipeline", "chunk", "deflate", " ", "\n"]
        while text.count < 6 << 20 {
            text += Array(words.randomElement(using: &rng)!.utf8)
        }
        try Data(text).write(to: directory.appending(path: "text.txt"))
        try zip(["deflated.zip", "text.txt"], in: directory)

        let out = directory.appending(path: "out")
        try await ZipArchive(url: directory.appending(path: "deflated.zip")).extract(to: FilePath(out.path))
        #expect(try Data(contentsOf: out.appending(path: "text.txt")) == Data(text))

        try await fixture("bzip2-large.zip").extract(to: FilePath(out.path))
        #expect(try Data(contentsOf: out.appending(path: "large.txt")).count == 6_000_000)
    }

    /// With a quarantine, everything extracted gets the attribute (files, read-only ones too; listed directories;
    /// parents the archive doesn't list; symbolic links themselves), the destination doesn't, and contents and modes
    /// are as without one. The destination's quarantine, through `ZipArchive.extract(into:)` (into a staging directory,
    /// published after) and `ZipExtractor.extract(into:)`.
    @Test(arguments: [false, true]) func quarantinesWhatItExtracts(listsDirectories: Bool) async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipTests")
        defer { temporary.remove() }
        let directory = temporary.url
        let tree = directory.appending(path: "tree")
        try FileManager.default.createDirectory(at: tree.appending(path: "a/b"), withIntermediateDirectories: true)
        try Data("one\n".utf8).write(to: tree.appending(path: "a/b/one.txt"))
        try Data("read only\n".utf8).write(to: tree.appending(path: "a/locked.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: tree.appending(path: "a/locked.txt").path)
        try Data("top\n".utf8).write(to: tree.appending(path: "top.txt"))
        try FileManager.default.createSymbolicLink(atPath: tree.appending(path: "a/link").path, withDestinationPath: "b/one.txt")
        // `-y`: links as links; `-D`: no directory entries, so `a` and `a/b` are made only as their files' parents.
        try zip(["-r", "-y"] + (listsDirectories ? [] : ["-D"]) + ["../q.zip", "."], in: tree)
        let archive = try ZipArchive(url: directory.appending(path: "q.zip"))
        #expect(archive.entries.contains { $0.kind == .directory } == listsDirectories)

        let quarantine = Quarantine(value: Array("0083;673e3000;Safari;".utf8))
        func attribute(_ url: URL) -> [UInt8]? { extendedAttribute("com.apple.quarantine", of: url) }
        func mode(_ url: URL) -> mode_t {
            var info = stat()
            return lstat(url.path, &info) == 0 ? info.st_mode & 0o7777 : 0
        }
        let items = ["a", "a/b", "a/b/one.txt", "a/locked.txt", "a/link", "top.txt"]

        let plain = directory.appending(path: "plain")
        try await archive.extract(to: FilePath(plain.path))
        for item in items {
            #expect(attribute(plain.appending(path: item)) == nil, "\(item)")
        }

        var destinationOptions = DestinationOptions()
        destinationOptions.quarantine = quarantine
        let single = directory.appending(path: "single")
        let staging = try Destination.staging(for: FilePath(single.path), options: destinationOptions)
        try await archive.extract(into: staging)
        #expect(try staging.publish(as: FilePath(single.path)) == FilePath(single.path))
        let pooled = directory.appending(path: "pooled")
        let pooledDestination = try Destination(FilePath(pooled.path), options: destinationOptions)
        let failures = try await ZipExtractor.extract(into: pooledDestination) { extractor async throws(ZipError) in
            try await extractor.add(archive, into: "x/y")
        }.failures
        pooledDestination.close()
        #expect(failures.isEmpty)
        let kept = TestDisk.current.kept(quarantine.value, .extendedAttributes)
        for (root, prefix) in [(single, ""), (pooled, "x/y/")] {
            for item in items {
                let url = root.appending(path: prefix + item)
                #expect(attribute(url) == kept, "\(prefix)\(item)")
                #expect(mode(url) == mode(plain.appending(path: item)), "\(prefix)\(item)")
            }
            #expect(attribute(root) == nil)
            #expect(try contents(root.appending(path: prefix + "a/locked.txt")) == "read only\n")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.appending(path: prefix + "a/link").path) == "b/one.txt")
        }
        // The subdirectory the archive went into was made on the way too.
        #expect(attribute(pooled.appending(path: "x")) == kept && attribute(pooled.appending(path: "x/y")) == kept)
    }
}

/// Entries whose LZMA (method 14) and xz (method 95) streams have a 512 MiB dictionary over 300 MiB of zeros: past the
/// decoders' old 256 MiB default limit, which failed them once the output passed 260 MiB (2026-12-10).
@Suite(.bulk, .diskLifetimes) struct FormatBulkTests {
    @Test(arguments: ["lzma-dict512m.zip", "xz-dict512m.zip"])
    func decodesDictionariesOverTheOldLimit(name: String) async throws {
        let archive = try fixture(name)
        let failures = try await archive.verify(password: nil)
        #expect(failures.isEmpty, "\(name): \(failures.map(\.error))")
    }
}
