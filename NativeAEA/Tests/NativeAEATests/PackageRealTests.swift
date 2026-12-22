import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// Real packages from Debian, Ubuntu, Fedora, and CentOS (`Tools/test-data fetch linux-packages-real`): each verified,
/// extracted and compared item by item with what `dpkg-deb -R` or `rpm2cpio | bsdcpio -idm` made of it, and one of its
/// files read.
@Suite(.diskLifetimes, .enabled(if: RealPackages.exist, "Tools/test-data fetch linux-packages-real"))
struct PackageRealTests {
    @Test(.ownThreads(timeLimit: .minutes(3)), arguments: RealPackages.small)
    func matchesTheReference(_ name: String) async throws {
        try await RealPackages.check(name)
    }
}

/// The two large ones (115 and 150 MB unpacked, tens of thousands of files).
@Suite(.bulk, .diskLifetimes, .enabled(if: RealPackages.exist, "Tools/test-data fetch linux-packages-real"))
struct PackageRealBulkTests {
    @Test(.ownThreads(timeLimit: .minutes(10)), arguments: RealPackages.large)
    func matchesTheReference(_ name: String) async throws {
        try await RealPackages.check(name)
    }
}

enum RealPackages {
    static let downloads = TestData.directory(set: "linux-packages-real-downloads")
    static let references = TestData.directory(set: "linux-packages-real").appending(path: "reference")
    static let exist = FileManager.default.fileExists(
        atPath: references.appending(path: "which-2.16-4.x86_64.rpm").path(percentEncoded: false)
    )
    static let small = [
        "hello_2.10-3_amd64.deb", "busybox-udeb_1.36.1-6_amd64.udeb", "perl-modules-5.36_5.36.0-10_all.deb",
        "setup-2.14.5-2.fc40.noarch.rpm", "git-core-2.44.0-1.fc40.x86_64.rpm", "hello-2.12.1-4.fc40.src.rpm",
        "which-2.16-4.x86_64.rpm",
    ]
    static let large = ["golang-1.22-src_1.22.2-2_all.deb", "linux-headers-6.8.0-31_6.8.0-31.31_all.deb"]

    static func check(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "PackageRealTests")
        defer { directory.remove() }
        let path = FilePath(downloads.appending(path: name).path(percentEncoded: false))
        let out = directory.url.appending(path: "out")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        var file: (path: String, bytes: [UInt8]) = ("", [])
        let decide: (StreamEntryHeader, RawSpan) -> EntryDecision = { header, names in
            guard header.kind == .file, (header.size ?? 0) > 0, !file.path.hasPrefix("/") else { return .skip }
            names.extracting(header.path).withUnsafeBytes { file.path = "/" + String(decoding: unsafe $0, as: UTF8.self) }
            return .read
        }
        let piece: (RawSpan) -> ContentFlow = {
            file.bytes.append(copying: $0)
            return .continue
        }
        if name.hasSuffix(".rpm") {
            let archive = try StreamArchive(path: path)
            defer { archive.close() }
            try await archive.verify()
            #expect(!archive.isPayloadUnvouched && !archive.isHeaderUnvouched)
            try await archive.extract(into: destination)
            _ = try await archive.readContents(selecting: decide, begin: { _ in .continue }, piece: piece, end: { _, _ in .stop })
        } else {
            let package = try DebianPackage(path: path)
            defer { package.close() }
            try await package.verify()
            try await package.extract(into: destination)
            _ = try await package.readContents(selecting: decide, begin: { _ in .continue }, piece: piece, end: { _, _ in .stop })
        }
        let reference = references.appending(path: name)
        #expect(!file.path.isEmpty)
        #expect(try file.bytes == [UInt8](Data(contentsOf: reference.appending(path: String(file.path.dropFirst())))), "\(name): \(file.path)")
        try compare(out, with: reference, name)
    }

    static func compare(_ extracted: URL, with reference: URL, _ name: String) throws {
        // Files without permissions (`setup`'s `shadow`) are given their owner's read, as the generator gives the
        // reference's: both trees are then readable, and compare alike.
        for path in try FileManager.default.subpathsOfDirectory(atPath: extracted.path(percentEncoded: false)) {
            let item = extracted.appending(path: path).path(percentEncoded: false)
            let attributes = try FileManager.default.attributesOfItem(atPath: item)
            if attributes[.type] as? FileAttributeType == .typeRegular, let mode = attributes[.posixPermissions] as? Int, mode & 0o400 == 0 {
                try FileManager.default.setAttributes([.posixPermissions: mode | 0o400], ofItemAtPath: item)
            }
        }
        let parts: TreeParts = [.contents, .modification, .hardLinks]
        // The references were made on a disk that ignores case, which merges `Pod/` and `pod/` (perl-modules): where the
        // tests' disk keeps them apart, both trees are compared with paths folded.
        func folded(_ tree: [String: TreeItem]) -> [String: TreeItem] {
            guard !TestDisk.current.has(.caseInsensitiveNames) else { return tree }
            return Dictionary(tree.map { path, item in
                var item = item
                item.hardLinks = item.hardLinks.map { $0.map { $0.lowercased() } }
                return (path.lowercased(), item)
            }, uniquingKeysWith: { first, _ in first })
        }
        let expected = try folded(readTree(reference, including: parts))
        let actual = try folded(readTree(extracted, including: parts))
        #expect(actual.keys.sorted() == expected.keys.sorted(), "\(name)")
        var differences: [String] = []
        for (path, var item) in expected {
            guard var mine = actual[path] else { continue }
            // Folders the reference made now (unlisted parents, GNU tar's delayed links): no time of the package's.
            if item.kind == .directory, (item.modification?.seconds ?? 0) > 1_750_000_000 {
                item.modification = nil
                mine.modification = nil
            }
            // `bsdcpio` without root drops setuid and setgid.
            if name.hasSuffix(".rpm"), mine.mode & 0o777 == item.mode { item.mode = mine.mode }
            if !TestDisk.current.has(.symbolicLinkModes), item.kind == .symbolicLink { item.mode = mine.mode }
            if mine != item { differences.append("\(path): \(mine) \(mine.modification?.description ?? "-"), expected \(item) \(item.modification?.description ?? "-")") }
        }
        #expect(differences.isEmpty, "\(name): \(differences.count): \(differences.sorted().prefix(8))")
    }
}
