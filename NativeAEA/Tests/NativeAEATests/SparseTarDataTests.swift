import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// The `tar-sparse` set (`Tools/test-data fetch tar-sparse`): one tree as GNU tar writes it in each form and macOS's `tar`
/// in its own, and maps that lie, in every form.
@Suite(
    .diskLifetimes,
    .enabled(
        if: FileManager.default.fileExists(atPath: TestData.directory(set: "tar-sparse").appending(path: "tree.tsv").path(percentEncoded: false)),
        "TestData/tar-sparse isn't there: Tools/test-data fetch tar-sparse"
    )
) struct SparseTarDataTests {
    static func open(_ name: String) throws -> StreamArchive {
        try StreamArchive(path: FilePath(TestData.file(set: "tar-sparse", name: name).path(percentEncoded: false)))
    }

    /// `name`'s lines, their fields.
    static func table(_ name: String) throws -> [[String]] {
        try String(contentsOf: TestData.file(set: "tar-sparse", name: name), encoding: .utf8)
            .split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    }

    @Test(arguments: ["gnu.tar", "pax00.tar", "pax01.tar", "pax10.tar", "bsdtar.tar", "gnu.tar.zst", "pax10.tar.gz"])
    func theTreeFromEveryForm(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarDataTests")
        defer { directory.remove() }
        // `ARCHIVE f SIZE SHA-256 PATH`.
        let rows = try Self.table("tree.tsv").filter { $0[0] == name && $0[1] == "f" }
        #expect(!rows.isEmpty)
        let archive = try Self.open(name)
        defer { archive.close() }
        let progress = ExtractionProgress()
        var options = AEAExtractionOptions()
        options.disk.progress = progress
        let destination = try Destination(FilePath(directory.path("out").path(percentEncoded: false)))
        defer { destination.close() }
        try await archive.extract(into: destination, options: options)
        #expect(progress.fractionCompleted == 1)
        var stored: [String: Int] = [:]
        _ = try await archive.readContents(
            selecting: { header, names in
                // Unsafe: the name's bytes, copied during the call. Safe: valid for the call.
                stored[names.extracting(header.path).withUnsafeBytes { unsafe String(decoding: $0, as: UTF8.self) }] = header.location.dataSize
                return .skip
            }, begin: { _ in .continue }, piece: { _ in .continue }, end: { _, _ in .continue }
        )
        for row in rows {
            let file = directory.path("out/\(row[4])")
            let data = try Data(contentsOf: file)
            let same = try data == Data(contentsOf: TestData.file(set: "tar-sparse", name: "tree/\(row[4])"))
            #expect(same && data.count == Int(row[2]), "\(name): \(row[4])")
            guard TestDisk.current.has(.sparseFiles), let bytes = stored[row[4]], bytes > 0 || data.count > 1 << 16 else { continue }
            // A block for each piece's ends, at most; a file of small pieces a block apart gains nothing.
            let taken = try #require(flushedByteCount(ofFileAt: file.path(percentEncoded: false)))
            #expect(taken <= max(data.count, bytes) + 16_384 && (row[4] != "all-hole" || taken == 0), "\(name): \(row[4]) takes \(taken)")
        }
    }

    /// What each map says is taken or refused as this reads it: stricter than `tar`, which takes pieces that overlap or
    /// don't add up to the entry. pax's count of pieces, beside its list, isn't read.
    /// (`size-8-exabytes` has a piece that ends a byte past the largest size.)
    @Test func hostileMaps() async throws {
        let rows = try Self.table("hostile/manifest.tsv")
        #expect(rows.count > 50)
        for row in rows {
            let archive = try Self.open("hostile/\(row[0])")
            defer { archive.close() }
            let valid = ["ok", "many-pieces", "all-hole-8-exabytes"].contains(row[2]) || (row[2].hasPrefix("count-") && row[1] != "pax10")
            do throws(AEAError) {
                let statistics = try await archive.verify()
                #expect(statistics.damagedEntries.count == (valid ? 0 : 1) && statistics.files == 2, "\(row[0]): \(statistics.damagedEntries)")
            } catch {
                // What's said to be more of the map isn't: nothing after it can be found.
                #expect(row[2] == "extension-missing", "\(row[0]): \(error)")
            }
        }
    }

    /// Files of 9 and 10 GiB, a few KiB of them stored: listed at their size, extracted in the space of their bytes.
    @Test(.needs(.sparseFiles), arguments: ["huge-gnu.tar", "huge-pax10.tar", "huge-bsdtar.tar"]) func hugeFiles(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarDataTests")
        defer { directory.remove() }
        let archive = try Self.open(name)
        defer { archive.close() }
        let destination = try Destination(FilePath(directory.path("out").path(percentEncoded: false)))
        defer { destination.close() }
        try await archive.extract(into: destination)
        // `NAME SIZE OFFSET:COUNT,…`.
        for row in try Self.table("huge.tsv") {
            let file = directory.path("out/\(row[0])").path(percentEncoded: false)
            let handle = try #require(FileHandle(forReadingAtPath: file)), original = try #require(FileHandle(forReadingAtPath: TestData.file(set: "tar-sparse", name: "huge/\(row[0])").path(percentEncoded: false)))
            defer {
                try? handle.close()
                try? original.close()
            }
            #expect(try handle.seekToEnd() == UInt64(row[1])!, "\(name): \(row[0])")
            var stored = 0
            for piece in row[2].split(separator: ",") {
                let parts = piece.split(separator: ":").map { UInt64($0)! }
                // The piece and what's around it.
                let start = parts[0] < 4_096 ? 0 : parts[0] - 4_096
                try handle.seek(toOffset: start)
                try original.seek(toOffset: start)
                let count = Int(parts[1]) + 8_192
                let same = try handle.read(upToCount: count) == original.read(upToCount: count)
                #expect(same, "\(name): \(row[0]) at \(parts[0])")
                stored += Int(parts[1])
            }
            let taken = try #require(flushedByteCount(ofFileAt: file))
            #expect(taken <= stored + 65_536, "\(name): \(row[0]) takes \(taken)")
        }
    }
}
