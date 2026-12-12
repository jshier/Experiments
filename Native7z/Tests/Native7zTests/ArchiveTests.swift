import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Native7z
import System
import Testing

/// Listing and reading entries, against 7-Zip's own listing of each fixture.
@Suite(.diskLifetimes, .fixtures)
struct ArchiveTests {
    @Test(arguments: Fixtures.extracted)
    func listsAs7Zip(name: String, password: String?) throws {
        let archive = try Fixtures.archive(name, password: password)
        let listing = try Fixtures.listing(name)
        #expect(archive.entries.count == listing.count, "\(name): \(archive.entries.count) entries, 7-Zip lists \(listing.count)")
        // 7-Zip lists in archive order too.
        for (entry, item) in zip(archive.entries, listing) {
            #expect(entry.path == item["Path"], "\(name): \(entry.path) against \(item["Path"] ?? "")")
            #expect(String(entry.size) == item["Size"], "\(name): \(entry.path)'s size")
            if let crc = item["CRC"], !crc.isEmpty {
                #expect(entry.crc.map { String(format: "%08X", $0) } == crc, "\(name): \(entry.path)'s CRC")
            }
            // 7-Zip's attribute letters (`D` for a directory, `R` read-only, …), then the Unix mode.
            let isDirectory = item["Attributes"]?.split(separator: " ").first?.contains("D") == true || item["Folder"] == "+"
            #expect((entry.kind == .directory) == isDirectory, "\(name): \(entry.path)'s kind")
        }
    }

    /// Each entry read alone (a solid folder decoded from its start every time: a few entries each).
    @Test(arguments: ["lzma2", "ppmd-order32", "filter-bcj2", "lzma2-nonsolid"])
    func readsEntries(name: String) throws {
        let archive = try Fixtures.archive(name)
        for entry in archive.entries.filter({ $0.kind == .file }).prefix(4) {
            let bytes = try archive.contents(of: entry)
            #expect(bytes.count == Int(entry.size), "\(entry.path)")
        }
    }

    @Test
    func readsLinkTargets() throws {
        let archive = try Fixtures.archive("lzma2")
        let link = try #require(archive.entries.first { $0.path == "links/file-link" })
        #expect(link.kind == .symbolicLink)
        #expect(try archive.linkTarget(of: link) == "target.txt")
    }

    @Test
    func encryptedHeaderNeedsThePassword() throws {
        #expect(throws: SevenZipError.passwordRequired("header")) { _ = try Fixtures.archive("aes-header") }
        #expect(throws: SevenZipError.incorrectPassword("header")) { _ = try Fixtures.archive("aes-header", password: "wrong") }
        let archive = try Fixtures.archive("aes-header", password: Fixtures.password)
        #expect(archive.hasEncryptedHeader)
        #expect(archive.hasEncryptedData)
        #expect(!archive.needsPassword)
        // The header decrypted and matched its CRC: the password is proven.
        #expect(archive.isPasswordVerified)
        #expect(try archive.checkPassword() == true)
    }

    @Test
    func encryptedDataListsWithoutThePassword() throws {
        let archive = try Fixtures.archive("aes")
        #expect(!archive.hasEncryptedHeader)
        #expect(archive.hasEncryptedData)
        #expect(archive.needsPassword)
        #expect(try archive.checkPassword() == nil)
        let file = try #require(archive.entries.first { $0.path == "text/hello.txt" })
        #expect(file.isEncrypted)
        #expect(throws: SevenZipError.passwordRequired("text/hello.txt")) { _ = try archive.contents(of: file) }
        let wrong = try Fixtures.archive("aes", password: "wrong")
        #expect(try wrong.checkPassword() == false)
        #expect(!wrong.isPasswordVerified)
        #expect(throws: SevenZipError.incorrectPassword("text/hello.txt")) { _ = try wrong.contents(of: file) }
        let right = try Fixtures.archive("aes", password: Fixtures.password)
        #expect(!right.isPasswordVerified)
        #expect(try String(decoding: right.contents(of: file), as: UTF8.self) == "Hello, 7z!\n")
        // The folder's first file (1 MiB) decoded and matched its CRC.
        #expect(try right.checkPassword() == true)
        #expect(right.isPasswordVerified)
    }

    /// Once the password is proven, a damaged encrypted folder is damage, not "a wrong password": only before.
    @Test
    func damageAfterAVerifiedPasswordIsDamage() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        var bytes = try [UInt8](Data(contentsOf: Fixtures.url("aes.7z")))
        // A byte of the solid folder's packed data well past its first file (1 MiB of random bytes, about as much
        // packed): its later files fail.
        bytes[32 + 1_400_000] ^= 0x55
        let url = directory.path("damaged.7z")
        try Data(bytes).write(to: url)
        var options = SevenZipExtractionOptions()
        options.disk.stopsOnFirstFailure = false

        let unchecked = try SevenZipArchive(path: FilePath(url.path(percentEncoded: false)), password: Fixtures.password)
        let (before, _) = try await Fixtures.extract(unchecked, into: directory, name: "unchecked", options: options)
        #expect(!before.failures.isEmpty)
        #expect(before.failures.allSatisfy { $0.error.isPasswordFailure }, "\(before.failures)")

        let checked = try SevenZipArchive(path: FilePath(url.path(percentEncoded: false)), password: Fixtures.password)
        #expect(try checked.checkPassword() == true)
        #expect(checked.isPasswordVerified)
        // The same password in the options keeps the verification.
        options.password = Fixtures.password
        let (after, _) = try await Fixtures.extract(checked, into: directory, name: "checked", options: options)
        #expect(after.failures.count == before.failures.count)
        #expect(after.failures.allSatisfy { !$0.error.isPasswordFailure }, "\(after.failures)")
        let verified = try await checked.verify(password: Fixtures.password)
        #expect(!verified.isEmpty)
        #expect(verified.allSatisfy { !$0.error.isPasswordFailure }, "\(verified)")
        // Another password starts unverified.
        options.password = "wrong"
        let (wrong, _) = try await Fixtures.extract(checked, into: directory, name: "wrong", options: options)
        #expect(!wrong.failures.isEmpty)
        #expect(wrong.failures.allSatisfy { $0.error.isPasswordFailure })
    }

    @Test
    func refusesMultiVolume() {
        #expect(throws: SevenZipError.multiVolumeUnsupported) {
            _ = try SevenZipArchive(path: Fixtures.path("multi.7z.001"))
        }
    }

    @Test
    func readsAntiItems() throws {
        let archive = try Fixtures.archive("anti")
        let anti = try #require(archive.entries.first { $0.path == "two.txt" })
        #expect(anti.isAnti)
    }

    @Test
    func readsAnEmptyArchive() throws {
        let archive = try Fixtures.archive("empty")
        #expect(archive.entries.isEmpty)
    }
}
