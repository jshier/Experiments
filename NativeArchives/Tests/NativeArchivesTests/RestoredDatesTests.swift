import BytesTestSupport
import Darwin
import Disk
import DiskTesting
import Foundation
import NativeArchives
import Testing

/// `disk.restoresTimestamps`, `unwrap --no-dates`, and the app's setting: an archive's dates given to all of what it holds, or to none
/// of it, whatever the format, and nothing else changed by it.
@Suite(.diskLifetimes) struct RestoredDatesTests {
    /// An archive of each format that has dates, from before 2026.
    static let fixtures: [(set: String, name: String)] = [
        ("archive-coverage", "tree-zip-y.zip"), ("archive-coverage", "tree-ditto.zip"), ("archive-coverage", "tree-lzfse-1m.aar"),
        ("native7z-formats", "lzma2.7z"), ("rar-samples", "libarchive-test/test_read_format_rar5_multiple_files_solid.rar"),
        ("rar-samples", "libarchive-test/test_read_format_rar.rar"), ("cabinet-samples", "Apr2006_xinput_x64.cab"), ("lha-samples", "test/archives/lha_unix114i/h1_subdir.lzh"),
        ("stuffit-samples", "archive.org-mg-icons/dilbert_icons.sit"), ("stuffit-samples", "archive.org-misc/BirdFluWAVE.sitx"),
        ("compactpro-archives", "arcers-suntar2.0b12.cpt"), ("mac-encodings", "macbinary2.bin"), ("mac-encodings", "applesingle2.as"),
        ("linux-packages", "gzip.deb"), ("linux-packages", "v4-gzip.rpm"), ("tnef-samples", "many.dat"),
    ]

    /// When each item beneath `folder` was modified, in seconds, by its path.
    private static func times(beneath folder: URL) throws -> [String: Int] {
        var times: [String: Int] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: folder.path(percentEncoded: false)) {
            var info = stat()
            // Unsafe: `lstat` writes the structure. Safe: `info` is one, for the call.
            try #require(unsafe lstat(folder.appending(path: name).path(percentEncoded: false), &info) == 0, "\(name)")
            times[name] = info.st_mtimespec.tv_sec
        }
        return times
    }

    @Test(
        .enabled(if: fixtures.allSatisfy { (try? TestData.file(set: $0.set, name: $0.name)) != nil }, "run `Tools/test-data fetch`"),
        arguments: fixtures
    )
    func everythingOrNothing(set: String, name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "RestoredDatesTests", resolvingSymbolicLinks: true)
        defer { directory.remove() }
        // Two seconds' room: FAT's and HFS+'s times are that coarse.
        let started = Int(Date().timeIntervalSince1970) - 2
        let path = try FilePath(TestData.file(set: set, name: name).path(percentEncoded: false))
        var summaries: [ArchiveSummary] = []
        for restores in [true, false] {
            let archive = try Archive.open(path)
            defer { archive.close() }
            var options = ArchiveOptions()
            options.disk.restoresTimestamps = restores
            try await summaries.append(archive.extract(to: FilePath(directory.path("\(restores)").path(percentEncoded: false)), options: options))
        }
        let (with, without) = try (Self.times(beneath: directory.path("true")), Self.times(beneath: directory.path("false")))
        #expect(with.keys.sorted() == without.keys.sorted())
        #expect(with.values.contains { $0 < started }, "the archive has no dates to leave out")
        for (name, time) in without where time < started {
            Issue.record("\(name) is dated \(time)")
        }
        // The same items, bytes, and attributes.
        #expect(summaries[0].files == summaries[1].files && summaries[0].fileBytes == summaries[1].fileBytes && summaries[0].directories == summaries[1].directories)
        for name in with.keys {
            let (one, other) = (directory.path("true/\(name)").path(percentEncoded: false), directory.path("false/\(name)").path(percentEncoded: false))
            var (first, second) = (stat(), stat())
            // Unsafe: `lstat` writes the structures. Safe: each is one, for its call.
            unsafe #expect(lstat(one, &first) == 0 && lstat(other, &second) == 0)
            #expect(first.st_mode == second.st_mode && first.st_flags == second.st_flags && first.st_nlink == second.st_nlink, "\(name)")
            if first.st_mode & S_IFMT == S_IFREG {
                #expect(FileManager.default.contents(atPath: one) == FileManager.default.contents(atPath: other), "\(name)")
            }
        }
    }
}
