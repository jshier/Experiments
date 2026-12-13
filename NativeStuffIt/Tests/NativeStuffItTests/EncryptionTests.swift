import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeStuffIt
import System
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
    @Test func bareClassicArchive() async throws {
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
        let copy = directory.url.appending(path: "copy.sit")
        try FileManager.default.copyItem(at: StuffItSamples.directory.appending(path: "ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sit"), to: copy)
        let written = resource.withUnsafeBytes { unsafe setxattr(copy.path(percentEncoded: false), "com.apple.ResourceFork", $0.baseAddress, $0.count, 0, 0) }
        try #require(written == 0)
        let mac = try StuffItArchive(path: FilePath(copy.path(percentEncoded: false)))
        defer { mac.close() }
        #expect(mac.passwordMatches("password") == true)
        #expect(try await mac.verify(password: "password").isEmpty)
    }

    /// Extraction with the password writes the same tree as the unencrypted archive made from the same files.
    @Test func extractsLikeTheUnencrypted() async throws {
        let directory = try TemporaryDirectory()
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
