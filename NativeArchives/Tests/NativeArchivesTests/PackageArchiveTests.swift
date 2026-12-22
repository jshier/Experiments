import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeAEA
import NativeArchives
import Testing

private func package(_ name: String) -> FilePath {
    FilePath(TestData.directory(set: "linux-packages").appending(path: name).path(percentEncoded: false))
}

/// Debian and RPM packages and `ar` archives through the archive layer (`Tools/test-data fetch linux-packages`).
@Suite(
    .diskLifetimes,
    .enabled(if: FileManager.default.fileExists(atPath: package("gzip.deb").string), "Tools/test-data fetch linux-packages")
)
struct PackageArchiveTests {
    @Test(arguments: [
        ("gzip.deb", ArchiveFormat.debianPackage), ("v4-gzip.rpm", .rpm), ("v6-gzip.rpm", .rpm), ("bsd.a", .ar), ("gnu.a", .ar),
    ])
    func opens(_ name: String, _ format: ArchiveFormat) throws {
        let archive = try Archive.open(package(name))
        defer { archive.close() }
        #expect(archive.format == format)
    }

    @Test func thinArIsUnsupported() {
        #expect {
            _ = try Archive.open(package("thin.a"))
        } throws: { error in
            if case .unsupported? = error as? ArchiveError { true } else { false }
        }
    }

    /// The files a selection extracts from a `.deb`: `DEBIAN` is made only when something in it is selected, and the
    /// filter is asked once per entry.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [
        (["DEBIAN/control"], ["DEBIAN", "DEBIAN/control"]),
        (["DEBIAN"], ["DEBIAN", "DEBIAN/control", "DEBIAN/postinst"]),
        (["*/c*"], ["DEBIAN", "DEBIAN/control", "etc", "etc/conf"]),
        (["etc/conf"], ["etc", "etc/conf"]),
    ])
    func selects(_ selectors: [String], _ expected: [String]) async throws {
        let directory = try TemporaryDirectory(prefix: "PackageArchiveTests")
        defer { directory.remove() }
        let archive = try Archive.open(package("xz.deb"))
        defer { archive.close() }
        var options = ArchiveOptions()
        options.selection = EntrySelection(selectors, scope: .subtrees)
        let out = directory.url.appending(path: "out")
        let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
        #expect(summary.unmatched.isEmpty)
        let made = try FileManager.default.subpathsOfDirectory(atPath: out.path(percentEncoded: false)).sorted()
        #expect(made == expected)
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func catalogListsControlFirst() async throws {
        let archive = try Archive.open(package("zstd.deb"))
        defer { archive.close() }
        let catalog = try await archive.catalog()
        let paths = catalog.map { String(describing: $0.path) }
        #expect(paths.first == "DEBIAN", "\(paths.prefix(5))")
        #expect(paths.contains("usr/bin/tool"))
    }
}

extension PackageArchiveTests {
    /// Repeated member names, common in static libraries, follow every archive's rule: refused where asked to fail (the
    /// command's default), the last kept (`ar x`'s result) where told.
    @Test(.ownThreads(timeLimit: .minutes(1))) func repeatedArNames() async throws {
        let directory = try TemporaryDirectory(prefix: "PackageArchiveTests")
        defer { directory.remove() }
        var bytes = Array("!<arch>\n".utf8)
        for value: UInt8 in [1, 2] {
            bytes += Array("same.o          0           0     0     100644  1         `\n".utf8) + [value, 0x0A]
        }
        let file = directory.url.appending(path: "dd.a")
        try Data(bytes).write(to: file)
        let archive = try Archive.open(FilePath(file.path(percentEncoded: false)))
        defer { archive.close() }
        var options = ArchiveOptions()
        options.disk.duplicates = .fail
        await #expect(throws: ArchiveError.self) {
            _ = try await archive.extract(to: FilePath(directory.url.appending(path: "fail").path(percentEncoded: false)), options: options)
        }
        options.disk.duplicates = .keepLast
        let out = directory.url.appending(path: "last")
        _ = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
        #expect(try Data(contentsOf: out.appending(path: "same.o")) == Data([2]))
    }
}
