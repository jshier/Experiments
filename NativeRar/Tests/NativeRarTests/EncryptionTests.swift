import BytesTestSupport
import Disk
import Foundation
import NativeRar
import Testing

/// Encrypted samples with their passwords (`passwords.tsv`), against unrar's verdicts with each password
/// (`reference/unrar-t.tsv`), and with a wrong password: a few samples, one or two key derivations per scheme (each
/// costs 2^18 SHA-1 rounds or PBKDF2's iterations, slow in debug). ``EncryptionBulkTests`` sweeps every sample.
@Suite(.reference)
struct EncryptionTests {
    /// A sample and a password unrar tested it with, and its verdict.
    struct Case: CustomTestStringConvertible, Sendable {
        var name: String
        var password: String
        var exit: String
        var details: String

        var testDescription: String { "\(name) (\(password))" }
        var hasEncryptedHeaders: Bool { details.contains("encrypted headers") }
    }

    static let cases: [Case] = {
        guard let rows = try? TabSeparated.rows(contentsOf: Samples.referenceDirectory.appending(path: "unrar-t.tsv"), droppingHeader: true) else { return [] }
        var seen = Set<String>()
        return rows.compactMap { fields in
            guard fields.count >= 5, fields[1] != "-" else { return nil }
            let key = fields[0] + "\t" + fields[1]
            guard seen.insert(key).inserted else { return nil }
            return Case(name: fields[0], password: Samples.unescape(fields[1]), exit: fields[3], details: fields[4])
        }
    }()

    /// unrar's per-file test verdicts (`unrar-files.tsv`'s last column), by sample and password.
    static let fileTests: [String: [String]] = {
        guard let rows = try? TabSeparated.rows(contentsOf: Samples.referenceDirectory.appending(path: "unrar-files.tsv"), droppingHeader: true) else {
            return [:]
        }
        var result: [String: [String]] = [:]
        for fields in rows {
            guard fields.count >= 14, fields[1] != "-", fields[3] == "File" else { continue }
            result[fields[0] + "\t" + Samples.unescape(fields[1]), default: []].append(fields[13])
        }
        return result
    }()

    /// The fast set's samples: RAR 2.9–4.x AES (compressed data; encrypted headers), RAR5 (data; encrypted headers), and
    /// the RAR 2.0, 1.5, and 1.3 ciphers (compressed where the decoder reads it).
    static let fastNames: Set<String> = [
        "junrar/test/resources/com/github/junrar/password/rar4-password-junrar.rar",
        "rarfile/rar3-comment-hpsw.rar",
        "rarfile/rar5-psw.rar",
        "rarfile/rar5-hpsw.rar",
        "junrar/test/resources/com/github/junrar/rar20-password-compressed.rar",
        "junrar/test/resources/com/github/junrar/rar15-password-compressed.rar",
        "junrar/test/resources/com/github/junrar/rar14-password-stored.rar",
        // Volume sets with encrypted headers: a split file's name compared in the decrypted headers.
        "sevenzipjbinding/multiple-files/rar/vol-passh-archive1.zip.0.part01.rar",
        "sevenzipjbinding/multiple-files/rar5/vol-passh-archive1.zip.0.part001.rar",
    ]

    static let fastCases = cases.filter { fastNames.contains($0.name) }

    /// Whether a failure is one this reader can't do yet, rather than a verdict: RAR 1.3's compression (RAR 1.4's
    /// files) only, and the later files of a solid stream one of those breaks (whose cause fails as pending itself, and
    /// is checked as one). PPMd blocks decode.
    static func isPending(_ error: RarError) -> Bool {
        if case let .unsupportedMethod(compression, _) = error, compression.unpackVersion == 13 { return true }
        if case .precedingFailure = error { return true }
        return false
    }

    /// Verified with the password unrar used: what unrar verifies passes (compressed entries decoded and their
    /// checksums matched), what it calls damaged fails.
    static func checkVerdict(_ item: Case) async throws {
        let archive = try RarArchive(path: Samples.path(item.name), password: item.password)
        defer { archive.close() }
        let failures = try await archive.verify(password: item.password)
        let real = failures.filter { !isPending($0.error) }
        switch item.exit {
        case "ok":
            #expect(real.isEmpty, "\(real)")
        case "crc", "bad-password":
            // An archive whose files unrar all tests ok with the password (its exit from something else: a comment
            // that fails) has no failing file.
            let tests = fileTests[item.name + "\t" + item.password] ?? []
            if !tests.isEmpty, tests.allSatisfy({ $0 == "ok" }) {
                #expect(real.isEmpty, "\(real)")
            } else {
                #expect(!real.isEmpty || failures.count > 0)
            }
        default:
            break
        }
    }

    /// A wrong password: every encrypted file fails (a wrong password or a checksum mismatch), or opening says the
    /// password is wrong (encrypted headers); nothing reads as intact.
    static func checkWrongPassword(_ item: Case) async throws {
        let wrong = item.password + "x"
        guard !item.hasEncryptedHeaders else {
            #expect(throws: RarError.passwordRequired("headers")) { _ = try RarArchive(path: Samples.path(item.name)) }
            #expect(throws: RarError.passwordIncorrect("headers")) { _ = try RarArchive(path: Samples.path(item.name), password: wrong) }
            return
        }
        let archive = try RarArchive(path: Samples.path(item.name), password: wrong)
        defer { archive.close() }
        let failures = try await archive.verify(password: wrong)
        let failed = Dictionary(failures.map { ($0.entry.index, $0.error) }, uniquingKeysWith: { first, _ in first })
        for entry in archive.entries where entry.isEncrypted && entry.kind == .file && (entry.size ?? 0) > 0 {
            // As unrar's "Corrupt file or wrong password" (and Native7z's `incorrectPassword`): nothing proved the
            // password, so a file that doesn't decrypt is the password's.
            #expect(failed[entry.index]?.isPasswordFailure == true || failed[entry.index].map(isPending) == true, "\(entry.path): \(String(describing: failed[entry.index]))")
        }
        #expect(!archive.isPasswordVerified)
    }

    /// Compressed encrypted entries are decrypted and decoded: their checksums match with the right password (RAR 1.3's
    /// compression aside), and at least one was decoded.
    static func checkCompressedDecryption(_ item: Case) async throws {
        let archive = try RarArchive(path: Samples.path(item.name), password: item.password)
        defer { archive.close() }
        let failures = try await archive.verify(password: item.password)
        let failed = Dictionary(failures.map { ($0.entry.index, $0.error) }, uniquingKeysWith: { first, _ in first })
        var decoded = 0
        for entry in archive.entries where entry.isEncrypted && entry.kind == .file && entry.method != 0 {
            guard let error = failed[entry.index] else {
                decoded += 1
                continue
            }
            #expect(isPending(error), "\(entry.path): \(error)")
        }
        #expect(decoded > 0 || archive.entries.allSatisfy { !$0.isEncrypted || $0.method == 0 || failed[$0.index] != nil })
    }

    @Test(arguments: fastCases) func verdict(_ item: Case) async throws {
        try await Self.checkVerdict(item)
    }

    @Test(arguments: fastCases.filter { $0.exit == "ok" }) func wrongPassword(_ item: Case) async throws {
        try await Self.checkWrongPassword(item)
    }

    @Test(arguments: fastCases.filter { $0.exit == "ok" }) func compressedDecryption(_ item: Case) async throws {
        try await Self.checkCompressedDecryption(item)
    }

    /// A key is derived once per salt however many workers need it at once (each derived it before: 8 workers, 8 times
    /// the CPU), and the password is then proven.
    @Test func oneDerivationPerSalt() async throws {
        let name = "sevenzipjbinding/multiple-files/rar5/pass-archive1.zip.0.rar"
        let archive = try RarArchive(path: Samples.path(name), password: "TestPass")
        defer { archive.close() }
        #expect(try await archive.verify().isEmpty)
        #expect(archive.keyDerivations == 1)
        #expect(archive.isPasswordVerified && archive.checkPassword() == true)
    }

    /// An empty password is none, as in unrar; RAR 1.5–4.x's password is proven by decoding the smallest file.
    @Test func emptyPasswordAndProof() throws {
        #expect(throws: RarError.passwordRequired("headers")) { _ = try RarArchive(path: Samples.path("rarfile/rar5-hpsw.rar"), password: "") }
        let name = "junrar/test/resources/com/github/junrar/password/rar4-password-junrar.rar"
        let right = try RarArchive(path: Samples.path(name), password: "junrar")
        defer { right.close() }
        #expect(right.checkPassword() == true && right.isPasswordVerified)
        let wrong = try RarArchive(path: Samples.path(name), password: "junrarx")
        defer { wrong.close() }
        #expect(wrong.checkPassword() == false && !wrong.isPasswordVerified)
    }

    /// unrar's `sha1_process_rar29` quirk: a 30-character password with a salt (68 bytes a round) has rounds whose
    /// whole blocks are hashed in place and overwritten with their last schedule words. The archive's headers are
    /// encrypted: they read only with the quirk reproduced.
    @Test func longPassword() async throws {
        let name = "sevenzipjbinding/bug/RAR archive Crash (over 30 char password).rar"
        let password = "123456789012345678901234567890"
        let archive = try RarArchive(path: Samples.path(name), password: password)
        defer { archive.close() }
        #expect(!archive.entries.isEmpty)
        let failures = try await archive.verify(password: password).filter { !Self.isPending($0.error) }
        #expect(failures.isEmpty, "\(failures)")
    }

    /// RAR5 encrypted headers without a password check value (its flag cleared and its 12 bytes cut from the sample's
    /// encryption header, as RAR 5.0's archives may be): the right password opens and verifies; a wrong one is a
    /// wrong password (headers that don't decrypt, with nothing to prove the password), never damage.
    @Test func encryptedHeadersWithoutCheck() async throws {
        var bytes = try [UInt8](Data(contentsOf: URL(filePath: Samples.path("rarfile/rar5-hpsw.rar").string)))
        // The encryption header after the signature: CRC, size 33, type 4, flags 0, version 0, flags 1 (a check), the
        // KDF count, 16 bytes of salt, then the 12-byte check value.
        try #require(Array(bytes[12...16]) == [33, 4, 0, 0, 1])
        bytes.removeSubrange(34..<46)
        bytes[12] = 21
        bytes[16] = 0
        RarBuilder.fixCRC(&bytes, header: 8)
        let directory = try TemporaryDirectory(prefix: "NativeRarNoCheck")
        defer { directory.remove() }
        let path = try RobustnessTests.write(bytes, "nocheck.rar", in: directory)

        let archive = try RarArchive(path: path, password: "password")
        defer { archive.close() }
        #expect(!archive.entries.isEmpty)
        #expect(try await archive.verify(password: "password").isEmpty)
        #expect(archive.isPasswordVerified)

        #expect {
            _ = try RarArchive(path: path, password: "wrong")
        } throws: { error in
            (error as? RarError)?.isPasswordFailure == true
        }
    }
}

/// Every encrypted sample with its password against unrar's verdict, with a wrong one, and its compressed entries
/// decoded: ``EncryptionTests``' checks over the whole set (a set's volumes once, from its first).
@Suite(.bulk, .reference)
struct EncryptionBulkTests {
    /// The cases opened from their first volume (a set once).
    static let firstVolumes: [EncryptionTests.Case] = {
        var firsts = Set<String>()
        return EncryptionTests.cases.filter { item in
            guard let archive = try? RarArchive(path: Samples.path(item.name), password: item.password) else { return false }
            defer { archive.close() }
            return firsts.insert(archive.volumePaths[0].string + "\t" + item.password).inserted
        }
    }()

    /// Every sample unrar tests ok with its password opens with it (any volume of a set): ``firstVolumes`` drops what
    /// doesn't, so this is what catches a set that can't be opened.
    @Test(arguments: EncryptionTests.cases.filter { $0.exit == "ok" }) func opens(_ item: EncryptionTests.Case) throws {
        let archive = try RarArchive(path: Samples.path(item.name), password: item.password)
        archive.close()
    }

    @Test(arguments: firstVolumes) func verdict(_ item: EncryptionTests.Case) async throws {
        try await EncryptionTests.checkVerdict(item)
    }

    @Test(arguments: firstVolumes.filter { $0.exit == "ok" }) func wrongPassword(_ item: EncryptionTests.Case) async throws {
        try await EncryptionTests.checkWrongPassword(item)
    }

    @Test(arguments: firstVolumes.filter { $0.exit == "ok" }) func compressedDecryption(_ item: EncryptionTests.Case) async throws {
        try await EncryptionTests.checkCompressedDecryption(item)
    }
}

/// What a reader leaves in memory.
struct ReaderKeysTests {
    private typealias Build = RarBuilder

    /// A reader that goes in the middle of an encrypted entry takes the entry's keys with it. (With a `deinit` of its own, it doesn't in a debug
    /// build: `DataReader.cipher`.)
    @Test func aReaderTakesItsKeysWithIt() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarKeys")
        defer { directory.remove() }
        // RAR5's encryption record: version 0, no check value, 2^0 rounds, a salt and an IV.
        let encryption = Build.extraRecord(1, Build.vint(0) + Build.vint(0) + [0] + [UInt8](repeating: 0x11, count: 16) + [UInt8](repeating: 0x22, count: 16))
        let url = directory.path("encrypted.rar")
        let file = Build.fileHeader("secret", size: 32, extra: encryption, data: [UInt8](repeating: 0x5A, count: 32))
        try Data(Build.archive([file], solid: false)).write(to: url)
        let archive = try RarArchive(path: FilePath(url.path(percentEncoded: false)), password: "secret")
        defer { archive.close() }
        let words = try RarTestEncryption.keyWords(startingEntry: 0, of: archive)
        #expect(words.reading >= 10)
        #expect(words.gone == 0)
    }
}

/// Passwords cut as WinRAR cuts them: 127 UTF-16 units (its `MAXPASSWORD` less the terminator), and a surrogate pair cut
/// at the 127th dropped whole (never half of a character, in RAR 2.9–4.x's UTF-16 or RAR5's UTF-8).
struct PasswordTruncationTests {
    static let emoji = "\u{1F600}"

    @Test func cutSurrogatePairIsDropped() {
        // The pair's lead would be the 127th unit.
        let password = String(repeating: "a", count: 126) + Self.emoji + "b"
        #expect(RarTestEncryption.rar3PasswordUnits(password) == Array(repeating: UInt16(0x61), count: 126))
        #expect(RarTestEncryption.rar5PasswordBytes(password) == Array(repeating: UInt8(ascii: "a"), count: 126))
    }

    @Test func wholeSurrogatePairIsKept() {
        // The pair is the 126th and 127th units.
        let password = String(repeating: "a", count: 125) + Self.emoji + "b"
        let units = RarTestEncryption.rar3PasswordUnits(password)
        #expect(units.count == 127)
        #expect(Array(units.suffix(2)) == Array(Self.emoji.utf16))
        #expect(RarTestEncryption.rar5PasswordBytes(password) == Array(String(repeating: "a", count: 125).utf8) + Array(Self.emoji.utf8))
    }

    @Test func shortAndExactPasswords() {
        #expect(RarTestEncryption.rar3PasswordUnits("p\u{E9}") == [0x70, 0xE9])
        #expect(RarTestEncryption.rar5PasswordBytes("p\u{E9}") == [0x70, 0xC3, 0xA9])
        let exact = String(repeating: "x", count: 128)
        #expect(RarTestEncryption.rar3PasswordUnits(exact).count == 127)
        #expect(RarTestEncryption.rar5PasswordBytes(exact).count == 127)
    }
}
