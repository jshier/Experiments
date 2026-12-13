import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeRar
import System
import Testing

/// Extraction's paths: every compressed file through the stream workers in small chunks, `contents(of:)`, failures,
/// skipped entries.
@Suite(.extractions, .diskLifetimes)
struct ExtractionTests {
    /// Every sample unrar extracts whole, every compressed file decoded by the stream workers into 4 KiB chunks
    /// (files across chunks, chunks across files, the pool's reservations cycled): unrar's tree.
    @Test(arguments: ComparisonTests.compared) func streamed(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarStreamed")
        defer { directory.remove() }
        let archive = try RarArchive(path: Samples.path(name))
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        options.writerDecodedLimit = 0
        options.chunkSize = 4096
        options.decodingMemory = 4096 * 8
        options.maxDecoders = 2
        let root = directory.path("out")
        let summary = try await archive.extract(to: FilePath(root.path(percentEncoded: false)), options: options)
        #expect(summary.failures.isEmpty, "\(summary.failures)")
        let items = try TreeItem.items(of: root)
        #expect(try ComparisonTests.contentDifferences(items, Extractions.manifest(name, tool: "unrar")) == [])
    }

    /// `contents(of:)` gives every file's data, as extracted (a solid file's stream decoded from its start).
    @Test(arguments: ["rarfile/rar5-solid.rar", "libarchive-test/test_read_format_rar5_multiple_files_solid.rar", "rarfile/rar5-dups.rar"])
    func contents(_ name: String) throws {
        let archive = try RarArchive(path: Samples.path(name))
        defer { archive.close() }
        let manifest = try Extractions.manifest(name, tool: "unrar")
        for entry in archive.entries where entry.kind == .file {
            let data = try archive.contents(of: entry)
            let digest = SHA256Hex.of(data)
            #expect(manifest.first { $0.path == entry.path }?.detail == digest, "\(entry.path)")
        }
    }

    /// A damaged solid stream: the file with the bad checksum fails; extraction goes on (`stopsOnFirstFailure` off) or
    /// throws it (on).
    @Test func failures() async throws {
        let name = "libarchive-test/test_read_format_rar5_failed_table_solid.rar"
        let archive = try RarArchive(path: Samples.path(name))
        defer { archive.close() }
        let directory = try TemporaryDirectory(prefix: "NativeRarFailures")
        defer { directory.remove() }
        var options = RarExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let summary = try await archive.extract(to: FilePath(directory.path("all").path(percentEncoded: false)), options: options)
        #expect(!summary.failures.isEmpty)
        await #expect(throws: RarError.self) {
            _ = try await archive.extract(to: FilePath(directory.path("first").path(percentEncoded: false)))
        }
    }

    /// Encrypted files fail with the password error; the rest are extracted.
    @Test func encrypted() async throws {
        let archive = try RarArchive(path: Samples.path("libarchive-test/test_read_format_rar5_encrypted.rar"))
        defer { archive.close() }
        #expect(archive.needsPassword)
        let directory = try TemporaryDirectory(prefix: "NativeRarEncrypted")
        defer { directory.remove() }
        var options = RarExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let summary = try await archive.extract(to: FilePath(directory.path("out").path(percentEncoded: false)), options: options)
        #expect(!summary.failures.isEmpty && summary.failures.allSatisfy { $0.error.isPasswordFailure })
        // With the password, the files it encrypted are extracted; one file has another (unrar: a bad password).
        options.password = "password"
        let withPassword = try await archive.extract(to: FilePath(directory.path("out2").path(percentEncoded: false)), options: options)
        #expect(withPassword.failures.count < summary.failures.count)
        #expect(withPassword.failures.allSatisfy { if case .passwordIncorrect = $0.error { true } else { false } })
        // Encrypted headers: the archive can't be listed without the password, and can with it.
        #expect(throws: RarError.passwordRequired("headers")) {
            _ = try RarArchive(path: Samples.path("libarchive-test/test_read_format_rar5_encrypted_filenames.rar"))
        }
        let names = try RarArchive(path: Samples.path("libarchive-test/test_read_format_rar5_encrypted_filenames.rar"), password: "password")
        #expect(!names.entries.isEmpty)
        let extracted = try await names.extract(to: FilePath(directory.path("out3").path(percentEncoded: false)), options: options)
        #expect(extracted.failures.isEmpty, "\(extracted.failures)")
        names.close()
    }

    /// Older versions of files are skipped, as unrar skips them.
    @Test func versions() async throws {
        let archive = try RarArchive(path: Samples.path("rarfile/rar5-versions.rar"))
        defer { archive.close() }
        #expect(archive.entries.contains { $0.version != nil && $0.path.contains(";") })
        let directory = try TemporaryDirectory(prefix: "NativeRarVersions")
        defer { directory.remove() }
        let summary = try await archive.extract(to: FilePath(directory.path("out").path(percentEncoded: false)))
        #expect(summary.skipped.count == archive.entries.count { $0.version != nil })
    }

    /// Cancelling an extraction stops it with `cancelled`: cancelled before it starts, and while it plans (at its first
    /// entry's event, on the planning task).
    @Test(arguments: [false, true])
    func cancellation(whilePlanning: Bool) async throws {
        let archive = try RarArchive(path: Samples.path("rarfile/rar5-solid.rar"))
        defer { archive.close() }
        #expect(archive.entries.count > 1)
        let directory = try TemporaryDirectory(prefix: "NativeRarCancel")
        defer { directory.remove() }
        let path = FilePath(directory.path("out").path(percentEncoded: false))
        // Unsafe (both): the current task's handle, used only to cancel it, inside the closure.
        let cancel: @Sendable () -> Void = { unsafe withUnsafeCurrentTask { unsafe $0?.cancel() } }
        let task = Task { () async -> RarError? in
            if !whilePlanning { cancel() }
            let observer = RarExtractionObserver { _ in if whilePlanning { cancel() } }
            do throws(RarError) {
                _ = try await archive.extract(to: path, observer: observer)
                return nil
            } catch {
                return error
            }
        }
        let error = try #require(await task.value, "it finished")
        #expect(error.isCancellation, "\(error)")
    }
}

/// The large corpora (`Tools/test-data fetch rar-corpora`): verified whole, every file's checksum.
@Suite(.bulk, .diskLifetimes, .enabled(if: RarCorpora.isAvailable, "the RAR corpora: run Tools/test-data fetch rar-corpora"))
struct CorpusBulkTests {
    @Test(arguments: RarCorpora.archives)
    func verify(_ name: String) async throws {
        let archive = try RarArchive(path: RarCorpora.path(name))
        defer { archive.close() }
        #expect(try await archive.verify().isEmpty)
    }
}

/// The corpora's archives, where `Tools/test-data` puts them.
enum RarCorpora {
    static let archives = ["zenodo-rar5-solid/local3b_kf5_15_utm_vtk.rar", "zenodo-rar5-multivolume/sg2.part03.rar"]
    static let isAvailable = archives.allSatisfy { FileManager.default.fileExists(atPath: path($0).string) }

    static func path(_ name: String) -> FilePath {
        FilePath(TestData.directory(set: "rar-corpora").appending(path: name).path(percentEncoded: false))
    }
}

/// SHA-256 as lowercase hexadecimal.
enum SHA256Hex {
    static func of(_ bytes: [UInt8]) -> String {
        var hash = SHA256()
        hash.update(bytes.span.bytes)
        let digest = hash.finalize()
        return (0..<32).map { String(format: "%02x", digest[$0]) }.joined()
    }
}
