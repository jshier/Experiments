import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeStuffIt
import Testing

/// Opens a sample: a MacBinary one (`.bin`) as its data fork with its resource fork (whose `MKey` classic encryption
/// needs), anything else whole.
func openSample(_ name: String) throws -> StuffItArchive {
    let path = StuffItSamples.path(name)
    guard name.hasSuffix(".bin") else { return try StuffItArchive(path: path) }
    let file = try MappedFile(path: path)
    let bytes = file.bytes
    func u32(_ at: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(bytes.unsafeLoad(fromByteOffset: at + $1, as: UInt8.self)) } }
    let dataCount = u32(83), resourceCount = u32(87)
    let resourceStart = 128 + (dataCount + 127) / 128 * 128
    let resource = [UInt8](copying: bytes.extracting(resourceStart..<(resourceStart + resourceCount)))
    return try StuffItArchive(file: file, range: 128..<(128 + dataCount), path: path, resourceFork: resource)
}

/// The corpus's encrypted archives whose passwords are known: classic DES (with the `MKey` of a MacBinary wrapper's
/// resource fork) and StuffIt 5's RC4 decode to their CRCs, StuffIt 7 Mac's too (whose parsing unar 1.10.8 fails); the
/// Windows one unar reads too.
@Suite(.diskLifetimes, .enabled(if: StuffItSamples.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
struct EncryptionSampleTests {
    @Test(arguments: [
        ("/XADMaster/1234567.sit.bin", "1234567"), ("/XADMaster/123456789012.sit.bin", "123456789012"),
        ("/ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sit.bin", "password"),
        ("/ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sea.bin", "password"),
        ("/ssokolow-stuffit-test-files/testfile.stuffit651_dlx.mac9.password.sit", "password"),
        ("/ssokolow-stuffit-test-files/testfile.stuffit651_dlx.macx1.password.sit", "password"),
        ("/ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.password.sit", "password"),
        ("/ssokolow-stuffit-test-files/testfile.stuffit7_dlx.macx1.password.sit", "password"),
        ("/ssokolow-stuffit-test-files/testfile.stuffit7.win.password.sit", "password"),
        ("/kasper5/holy.sit", "holy"), ("/kasper5/holy-testfile.txt.sit", "holy"), ("/kasper5/ii$Qcq.sit", "ii$Qcq"),
    ])
    func decodes(name: String, password: String) async throws {
        let archive = try openSample(name)
        defer { archive.close() }
        #expect(archive.hasEncryptedForks)
        #expect(archive.passwordMatches(password) == true)
        #expect(archive.passwordMatches("wrong") == false)
        let failures = try await archive.verify(password: password)
        #expect(failures.isEmpty, "\(failures)")
        // Without the password, or with a wrong one, every encrypted fork fails saying so.
        for (attempt, expected) in [(nil, "passwordRequired"), ("wrong", "incorrectPassword")] as [(String?, String)] {
            let refused = try await archive.verify(password: attempt)
            #expect(!refused.isEmpty)
            for failure in refused {
                switch failure.error {
                case .passwordRequired: #expect(expected == "passwordRequired")
                case .incorrectPassword: #expect(expected == "incorrectPassword")
                default: Issue.record("\(name): \(failure)")
                }
            }
        }
    }

    /// Classic passwords count past 8 bytes (8 at a time): the 12-character one of XADMaster's test archive decodes
    /// (unar 1.10.8 rejects it), and a longer one, or a shorter one, is wrong.
    @Test func longClassicPasswords() async throws {
        let long = try openSample("/XADMaster/123456789012.sit.bin")
        defer { long.close() }
        #expect(long.passwordMatches("123456789012") == true)
        #expect(long.passwordMatches("12345678") == false)
        #expect(try await long.verify(password: "123456789012").isEmpty)
        let eight = try openSample("/ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sit.bin")
        defer { eight.close() }
        #expect(eight.passwordMatches("passwordandmore") == false)
        #expect(eight.passwordMatches("passwor") == false)
    }

    /// StuffIt X's encryption isn't decrypted (unar fails too): AES, Blowfish, and RC4 archives list, their forks
    /// refused as encrypted; the DES one encrypts its catalog too, so it's refused whole.
    @Test func stuffItX() async throws {
        let folder = "/ssokolow-stuffit-test-files/testfile.stuffit_deluxe_2009.win.password."
        for cipher in ["aes", "blowfish", "rc4"] {
            let archive = try openSample(folder + cipher + ".sitx")
            defer { archive.close() }
            #expect(archive.hasEncryptedForks && archive.passwordMatches("password") == nil, "\(cipher)")
            let failures = try await archive.verify(password: "password")
            #expect(!failures.isEmpty && failures.allSatisfy { if case .encrypted = $0.error { true } else { false } }, "\(cipher)")
        }
        #expect(throws: StuffItError.unsupportedFormat("StuffIt X (its catalog encrypted)")) { _ = try openSample(folder + "des.sitx") }
    }

    /// Passwords become Mac Roman where every character has a byte, composed or not; otherwise UTF-8.
    @Test func passwordBytes() {
        #expect(StuffItArchive.passwordBytes("café") == [0x63, 0x61, 0x66, 0x8E])
        #expect(StuffItArchive.passwordBytes("cafe\u{301}") == [0x63, 0x61, 0x66, 0x8E])
        #expect(StuffItArchive.passwordBytes("€") == [0xDB])
        #expect(StuffItArchive.passwordBytes("日本") == Array("日本".utf8))
        #expect(StuffItArchive.passwordBytes("plain") == Array("plain".utf8))
    }

    /// A classic archive without its `MKey` (the bare `.sit`, its resource fork lost) can't be decrypted; with its
    /// resource fork as the file's `com.apple.ResourceFork` (copied from a Mac disk), it decodes.
    @Test(.needs(.extendedAttributes)) func bareClassicArchive() async throws {
        let bare = try openSample("/ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sit")
        defer { bare.close() }
        #expect(bare.passwordMatches("password") == nil)
        let failures = try await bare.verify(password: "password")
        #expect(!failures.isEmpty && failures.allSatisfy { if case .encrypted = $0.error { true } else { false } })

        // The resource fork, from the MacBinary copy of the same archive.
        let bin = try MappedFile(path: StuffItSamples.path("/ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sit.bin"))
        let bytes = bin.bytes
        func u32(_ at: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(bytes.unsafeLoad(fromByteOffset: at + $1, as: UInt8.self)) } }
        let resourceStart = 128 + (u32(83) + 127) / 128 * 128
        let resource = [UInt8](copying: bytes.extracting(resourceStart..<(resourceStart + u32(87))))
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let copy = directory.url.appending(path: "copy.sit")
        try FileManager.default.copyItem(at: StuffItSamples.directory.appending(path: "ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sit"), to: copy)
        try ExtendedAttributes.set("com.apple.ResourceFork", to: resource, onItemAt: copy.path(percentEncoded: false))
        let mac = try StuffItArchive(path: FilePath(copy.path(percentEncoded: false)))
        defer { mac.close() }
        #expect(mac.passwordMatches("password") == true)
        #expect(try await mac.verify(password: "password").isEmpty)
    }

    /// Extraction with the password writes the same tree as the unencrypted archive made from the same files.
    @Test func extractsLikeTheUnencrypted() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for (name, password) in [
            ("/ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sit.bin", "password"),
            ("/ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.sit.bin", nil),
        ] as [(String, String?)] {
            let archive = try openSample(name)
            defer { archive.close() }
            var options = StuffItExtractionOptions()
            options.password = password
            let output = FilePath(directory.url.appending(path: password == nil ? "plain" : "encrypted").path(percentEncoded: false))
            let summary = try await archive.extract(to: output, options: options)
            #expect(summary.failures.isEmpty, "\(summary.failures)")
        }
        let encrypted = try readTree(directory.url.appending(path: "encrypted"), including: [.contents, .attributes])
        let plain = try readTree(directory.url.appending(path: "plain"), including: [.contents, .attributes])
        #expect(!encrypted.isEmpty)
        #expect(encrypted.keys.sorted() == plain.keys.sorted())
        for (path, item) in encrypted {
            #expect(item.contents == plain[path]?.contents, "\(path)")
            #expect(item.attributes?["com.apple.ResourceFork"] == plain[path]?.attributes?["com.apple.ResourceFork"], "\(path)")
        }
    }
}

/// Classic encryption built here, as `ClassicCipher` and `StuffItDES` decrypt it: an `MKey` the password passes, a
/// resource fork holding it, and forks enciphered with an entry key.
enum ClassicEncryptor {
    /// The `MKey` `password` passes the verifier with: an IV of 1, 2, 3, 4 and the verifier's last 4 bytes, encrypted
    /// (the archive key decrypts it back).
    static func masterKey(password: [UInt8]) -> StuffItDES.Block {
        let schedule = StuffItDES.schedule(StuffItDES.passwordKey(password.span.bytes))
        var verifier: StuffItDES.Block = [1, 2, 3, 4, 0, 0, 0, 4]
        StuffItDES.crypt(&verifier, schedule, encrypting: true)
        var key: StuffItDES.Block = [1, 2, 3, 4, verifier[4], verifier[5], verifier[6], verifier[7]]
        StuffItDES.crypt(&key, schedule, encrypting: true)
        return key
    }

    /// A resource fork holding only `MKey` 0: header, the resource's data (length, bytes), and a map with one type
    /// and one reference.
    static func resourceFork(masterKey: StuffItDES.Block) -> [UInt8] {
        var fork = [UInt8](repeating: 0, count: 78)
        ClassicWriter.put(16, at: 0, in: &fork) // data
        ClassicWriter.put(28, at: 4, in: &fork) // map
        ClassicWriter.put(12, at: 8, in: &fork)
        ClassicWriter.put(50, at: 12, in: &fork)
        ClassicWriter.put(8, at: 16, in: &fork)
        for index in 0..<8 {
            fork[20 + index] = masterKey[index]
        }
        ClassicWriter.put16(28, at: 28 + 24, in: &fork) // the type list, from the map
        ClassicWriter.put16(50, at: 28 + 26, in: &fork) // the (empty) name list
        ClassicWriter.put(0x4D4B_6579, at: 58, in: &fork) // one type, `MKey`, one resource
        ClassicWriter.put16(10, at: 64, in: &fork) // its references, from the type list
        ClassicWriter.put16(0xFFFF, at: 68, in: &fork) // ID 0, no name, data at 0
        return fork
    }

    /// `plain` and `padding` filler bytes enciphered (the state takes in the ciphertext, as deciphering does), then the
    /// 16-byte entry key.
    static func packedFork(_ plain: [UInt8], padding: Int, password: [UInt8], masterKey: StuffItDES.Block) throws -> [UInt8] {
        let derived = StuffItDES.archiveKey(password: password.span.bytes, masterKey: masterKey)
        let archiveKey = try #require(derived)
        let entryKey = InlineArray<16, UInt8> { UInt8(0xA0 + $0) }
        let key = StuffItDES.forkKey(entryKey: entryKey, archive: archiveKey)
        func word(_ at: Int) -> UInt32 {
            UInt32(key[at]) << 24 | UInt32(key[at + 1]) << 16 | UInt32(key[at + 2]) << 8 | UInt32(key[at + 3])
        }
        let a = word(0), b = word(4)
        var c = word(8), d = word(12)
        var bytes = plain + [UInt8](repeating: 0x5A, count: padding)
        try #require(bytes.count % 8 == 0)
        func load(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(bytes[at + $1]) } }
        for block in stride(from: 0, to: bytes.count, by: 8) {
            let left = load(block) ^ a ^ c, right = load(block + 4) ^ b ^ d
            ClassicWriter.put(left, at: block, in: &bytes)
            ClassicWriter.put(right, at: block + 4, in: &bytes)
            c = d
            let mixed = left ^ right ^ a ^ b ^ d
            d = mixed >> 1 | mixed << 31
        }
        return bytes + (0..<16).map { entryKey[$0] }
    }
}

/// Classic encrypted forks built here: any padding byte (0–255, as XADMaster takes it), around the 1 MiB pieces the
/// reader deciphers in.
@Suite(.diskLifetimes) struct ClassicEncryptionTests {
    static let password = "secret"

    /// One file whose data fork is `plain`, encrypted and stored with `padding` bytes after it.
    static func withEncrypted(_ plain: [UInt8], padding: Int, _ body: (StuffItArchive) async throws -> Void) async throws {
        let password = Array(Self.password.utf8)
        let masterKey = ClassicEncryptor.masterKey(password: password)
        var item = ClassicWriter.file("secret.txt", data: plain)
        item.dataMethod = 0x80
        item.dataPacked = try ClassicEncryptor.packedFork(plain, padding: padding, password: password, masterKey: masterKey)
        item.dataPadding = UInt8(padding)
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let url = directory.url.appending(path: "encrypted.sit")
        try Data(ClassicWriter.archive([item])).write(to: url)
        let path = FilePath(url.path(percentEncoded: false))
        let file = try MappedFile(path: path)
        let archive = try StuffItArchive(file: file, range: 0..<file.count, path: path, resourceFork: ClassicEncryptor.resourceFork(masterKey: masterKey))
        defer { archive.close() }
        try await body(archive)
    }

    /// Sizes and paddings around the 1 MiB pieces: padding past a piece's end (1 MiB − 3 with 11, 1 MiB − 100 with 108:
    /// the second piece holds only padding) trapped on a negative count; padding of 8 or more drops whole blocks.
    @Test(arguments: [
        ((1 << 20) - 3, 11), ((1 << 20) - 100, 108), ((1 << 20) - 200, 200), ((1 << 20) + 5, 3), ((1 << 20) - 1, 1),
        (100, 4), (56, 200), (0, 8), (0, 0),
        // The reader's buffer (1 MiB) filled exactly: by the fork's bytes, and by the fork's and the padding.
        (1 << 20, 0), ((1 << 20) - 8, 8),
    ] as [(Int, Int)])
    func paddings(size: Int, padding: Int) async throws {
        let plain = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) }
        try await Self.withEncrypted(plain, padding: padding) { archive in
            #expect(archive.hasEncryptedForks)
            #expect(archive.passwordMatches(Self.password) == true)
            let entry = try #require(archive.entries.first)
            #expect(try await archive.contents(of: entry, password: Self.password) == plain)
            #expect(try await archive.verify(password: Self.password).isEmpty)
            let wrong = try await archive.verify(password: "wrong")
            #expect(wrong.count == 1 && wrong.allSatisfy { if case .incorrectPassword = $0.error { true } else { false } })
        }
    }
}
