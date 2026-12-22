import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Synchronization
import Testing

/// Debian and RPM packages and `ar` archives (`Tools/test-data fetch linux-packages`), each compared item by item with
/// what its reference tool extracted from it when the set was made: `dpkg-deb -R`, `rpm2cpio | bsdcpio -idm`, `ar x`.
@Suite(.diskLifetimes, .enabled(if: PackageFixtures.exist, "Tools/test-data fetch linux-packages")) struct PackageTests {
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: PackageFixtures.debs)
    func debExtractsAsDpkgDeb(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "PackageTests")
        defer { directory.remove() }
        let package = try DebianPackage(path: PackageFixtures.path(name))
        defer { package.close() }
        try await package.verify()
        let out = directory.url.appending(path: "out")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        let statistics = try await package.extract(into: destination)
        #expect(statistics.unreleasedBuffers == 0)
        #expect(statistics.failures.isEmpty)
        try PackageFixtures.expectTree(out, matches: name, directoryTimes: true)
    }

    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: PackageFixtures.rpms)
    func rpmExtractsAsCpio(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "PackageTests")
        defer { directory.remove() }
        let archive = try StreamArchive(path: PackageFixtures.path(name))
        defer { archive.close() }
        #expect(archive.isRPM)
        let verified = try await archive.verify()
        _ = verified
        #expect(!archive.isPayloadUnvouched && !archive.isHeaderUnvouched)
        let out = directory.url.appending(path: "out")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        let statistics = try await archive.extract(into: destination)
        #expect(statistics.unreleasedBuffers == 0)
        // Folders the package doesn't list get the time they were made, by both.
        try PackageFixtures.expectTree(out, matches: name, directoryTimes: false)
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: ["v4-nofiles.rpm", "v6-nofiles.rpm"])
    func rpmWithoutFiles(_ name: String) async throws {
        let archive = try StreamArchive(path: PackageFixtures.path(name))
        defer { archive.close() }
        #expect(try await archive.verify().entries == 0)
    }

    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: ["bsd.a", "gnu.a"], [1, 7, 61, 4096, 1 << 20])
    func arExtractsAsAr(_ name: String, blockSize: Int) async throws {
        // Small blocks over the whole 200 KB member are slow: the header carries show at any of them.
        guard blockSize > 7 || name == "gnu.a" else { return }
        let directory = try TemporaryDirectory(prefix: "PackageTests")
        defer { directory.remove() }
        let archive = try StreamArchive(path: PackageFixtures.path(name), blockSize: blockSize)
        defer { archive.close() }
        let out = directory.url.appending(path: "out")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        let statistics = try await archive.extract(into: destination)
        #expect(statistics.unreleasedBuffers == 0)
        try PackageFixtures.expectTree(out, matches: name, directoryTimes: false)
    }

    /// Payloads' headers across blocks' ends, at every alignment a few block sizes give.
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: [97, 113, 1000], ["v4-none.rpm", "v6-none.rpm"])
    func rpmHeadersAcrossBlocks(blockSize: Int, name: String) async throws {
        let archive = try StreamArchive(path: PackageFixtures.path(name), blockSize: blockSize)
        defer { archive.close() }
        let whole = try StreamArchive(path: PackageFixtures.path(name))
        defer { whole.close() }
        let cut = try await PackageFixtures.listing(archive)
        #expect(try await cut == (PackageFixtures.listing(whole)))
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: PackageFixtures.debs)
    func controlComesFirst(_ name: String) async throws {
        let package = try DebianPackage(path: PackageFixtures.path(name))
        defer { package.close() }
        var paths: [String] = []
        try await package.forEachEntry { paths.append($0.path) }
        let firstData = paths.firstIndex { !$0.hasPrefix("DEBIAN") } ?? paths.count
        #expect(paths[firstData...].allSatisfy { !$0.hasPrefix("DEBIAN") })
        #expect(paths.prefix(firstData).contains("DEBIAN/control"), "\(paths)")
    }

    /// Every file read by its walk's location gives the walk's bytes: uncompressed packages read in place (ranges of
    /// the file), `ar` names from the table, a stripped payload's hard links.
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: ["none.deb", "xz.deb", "v4-none.rpm", "v6-none.rpm", "v6-gzip.rpm", "gnu.a", "bsd.a"])
    func readsByLocation(_ name: String) async throws {
        let read: (walked: [Int: [UInt8]], located: [Int: [UInt8]]) = try await PackageFixtures.readBothWays(name)
        #expect(!read.walked.isEmpty)
        #expect(read.located == read.walked)
    }

    @Test func dataHoldingDEBIANFails() async throws {
        let directory = try TemporaryDirectory(prefix: "PackageTests")
        defer { directory.remove() }
        let package = try DebianPackage(path: PackageFixtures.path("debian-in-data.deb"))
        defer { package.close() }
        let destination = try Destination(FilePath(directory.url.appending(path: "out").path(percentEncoded: false)))
        defer { destination.close() }
        await #expect(throws: AEAError.reservedPath("DEBIAN")) { _ = try await package.extract(into: destination) }
    }

    @Test func thinArIsUnsupported() {
        #expect(throws: AEAError.self) { _ = try StreamArchive(path: PackageFixtures.path("thin.a")) }
    }

    /// A payload byte changed: the walk may not notice, the digest does.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: ["v4-none.rpm", "v6-none.rpm"])
    func damagedRPMPayloadFailsVerification(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "PackageTests")
        defer { directory.remove() }
        var bytes = try [UInt8](Data(contentsOf: PackageFixtures.url(name)))
        // Inside the large file's data.
        bytes[bytes.count - 100_000] ^= 1
        let damaged = directory.url.appending(path: name)
        try Data(bytes).write(to: damaged)
        let archive = try StreamArchive(path: FilePath(damaged.path(percentEncoded: false)))
        defer { archive.close() }
        await #expect(throws: AEAError.authenticationFailed("the RPM payload's SHA-256")) { _ = try await archive.verify() }
    }

    /// Cut at every byte of the first 200 and at steps after: a failure, never a trap.
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: PackageFixtures.cutSet)
    func truncated(_ name: String) async throws {
        try await PackageFixtures.cut(name, every: 40_009)
    }

    /// One byte changed in the headers: never a trap, whatever the outcome.
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: PackageFixtures.damageSet)
    func damagedHeaders(_ name: String) async throws {
        try await PackageFixtures.damage(name, times: 40)
    }
}

@Suite(.bulk, .diskLifetimes, .enabled(if: PackageFixtures.exist, "Tools/test-data fetch linux-packages")) struct PackageBulkTests {
    @Test(.ownThreads(timeLimit: .minutes(10)), arguments: PackageFixtures.cutSet)
    func truncatedEverywhere(_ name: String) async throws {
        try await PackageFixtures.cut(name, every: name.hasSuffix(".deb") ? 4_099 : 509)
    }

    @Test(.ownThreads(timeLimit: .minutes(10)), arguments: PackageFixtures.damageSet)
    func damagedHeadersSwept(_ name: String) async throws {
        try await PackageFixtures.damage(name, times: 2_000)
    }
}

extension PackageFixtures {
    static let cutSet = ["v4-gzip.rpm", "v6-none.rpm", "gnu.a", "bsd.a", "gzip.deb", "none.deb"]
    static let damageSet = ["v4-gzip.rpm", "v6-none.rpm", "gnu.a", "none.deb", "gzip.deb"]

    static func cut(_ name: String, every step: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "PackageTests")
        defer { directory.remove() }
        let bytes = try [UInt8](Data(contentsOf: PackageFixtures.url(name)))
        let cut = directory.url.appending(path: name)
        let path = FilePath(cut.path(percentEncoded: false))
        for length in Array(0..<200) + Array(stride(from: 200, to: bytes.count, by: step)) {
            try Data(bytes[..<length]).write(to: cut)
            // An `ar` cut at a member's end is a whole archive; a package cut anywhere isn't.
            do {
                if name.hasSuffix(".deb") {
                    let package = try DebianPackage(path: path)
                    defer { package.close() }
                    try await package.verify()
                    Issue.record("\(name) cut to \(length) bytes verified")
                } else {
                    let archive = try StreamArchive(path: path)
                    defer { archive.close() }
                    try await archive.verify()
                    #expect(!archive.isRPM, "\(name) cut to \(length) bytes verified")
                }
            } catch {}
        }
    }

    static func damage(_ name: String, times: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "PackageTests")
        defer { directory.remove() }
        let bytes = try [UInt8](Data(contentsOf: PackageFixtures.url(name)))
        let changed = directory.url.appending(path: name)
        var random = SplitMix64(seed: 7)
        // The headers: an archive's first bytes (a `.deb`'s member headers and control tar).
        let reach = name.hasSuffix(".a") || name.hasSuffix(".deb") ? 2_000 : 12_000
        for _ in 0..<times {
            var damaged = bytes
            let at = Int(random.next() % UInt64(min(reach, bytes.count)))
            damaged[at] ^= UInt8(truncatingIfNeeded: random.next() | 1)
            try Data(damaged).write(to: changed)
            let path = FilePath(changed.path(percentEncoded: false))
            do {
                if name.hasSuffix(".deb") {
                    let package = try DebianPackage(path: path)
                    defer { package.close() }
                    try await package.verify()
                } else {
                    let archive = try StreamArchive(path: path)
                    defer { archive.close() }
                    try await archive.verify()
                }
            } catch {}
        }
    }
}

enum PackageFixtures {
    static let directory = TestData.directory(set: "linux-packages")
    static let exist = FileManager.default.fileExists(atPath: directory.appending(path: "v6-gzip.rpm").path(percentEncoded: false))
    static let debs = ["gzip.deb", "xz.deb", "zstd.deb", "none.deb", "xz-threads.deb", "bz2.deb", "lzma.deb", "empty.deb"]
    static let rpms = ["v4", "v6"].flatMap { version in ["gzip", "xz", "zstd", "bzip2", "lzma", "none", "sha512"].map { "\(version)-\($0).rpm" } }

    static func url(_ name: String) -> URL { directory.appending(path: name) }
    static func path(_ name: String) -> FilePath { FilePath(url(name).path(percentEncoded: false)) }

    /// The modification time every entry of the packages has (the generator's `touch`).
    static let stamp = TreeItem.Time(seconds: 1_577_970_245, nanoseconds: 0)

    /// Compares with the reference tree, but for two things the references do otherwise: a folder's time is the
    /// archive's (GNU tar, under `dpkg-deb`, loses some by making delayed links afterwards; `cpio` makes unlisted
    /// parents now), and setuid bits are kept (`bsdcpio` without root drops them; the package states them, and
    /// `dpkg-deb` keeps them).
    static func expectTree(_ extracted: URL, matches name: String, directoryTimes: Bool) throws {
        let parts: TreeParts = [.contents, .modification, .hardLinks]
        var expected = try readTree(directory.appending(path: "reference").appending(path: name), including: parts)
        var actual = try readTree(extracted, including: parts)
        // Where links have no modes of their own (Linux), the reference tree's are macOS's.
        if !TestDisk.current.has(.symbolicLinkModes) {
            for (path, item) in expected where item.kind == .symbolicLink {
                expected[path]?.mode = actual[path]?.mode ?? item.mode
            }
        }
        for (path, item) in expected {
            if item.kind == .directory {
                // The hand-built control archives have no `./`: `DEBIAN` is made now, as `dpkg-deb` makes it.
                if directoryTimes, !(path == "DEBIAN" && ["bz2.deb", "lzma.deb", "empty.deb"].contains(name)) { #expect(actual[path]?.modification == stamp, "\(name): \(path)") }
                expected[path]?.modification = nil
                actual[path]?.modification = nil
            }
            if name.hasSuffix(".rpm"), path.hasPrefix("opt/p/usr/bin/tool") {
                #expect(actual[path]?.mode == 0o4755, "\(name): \(path)")
                expected[path]?.mode = 0o4755
            }
        }
        #expect(actual.keys.sorted() == expected.keys.sorted(), "\(name)")
        for (path, item) in expected {
            #expect(actual[path] == item, "\(name): \(path): \(actual[path]?.description ?? "-") \(actual[path]?.modification?.description ?? "-") \(actual[path]?.hardLinks ?? []), expected \(item.description) \(item.modification?.description ?? "-") \(item.hardLinks ?? [])")
        }
    }

    static func listing(_ archive: StreamArchive) async throws -> [String] {
        var lines: [String] = []
        try await archive.forEachEntry { lines.append("\($0.path) \($0.size) \($0.linkTarget ?? "")") }
        return lines
    }

    /// Each file's bytes by its header's offset: from a walk, and read again at the walk's locations.
    static func readBothWays(_ name: String) async throws -> (walked: [Int: [UInt8]], located: [Int: [UInt8]]) {
        var walked: [Int: [UInt8]] = [:], located: [Int: [UInt8]] = [:]
        var locations: [StreamEntryLocation] = []
        var current: [UInt8] = []
        let package = name.hasSuffix(".deb") ? try DebianPackage(path: path(name)) : nil
        let archive = package == nil ? try StreamArchive(path: path(name)) : nil
        defer {
            package?.close()
            archive?.close()
        }
        let decide: (StreamEntryHeader, RawSpan) -> EntryDecision = { header, _ in header.kind == .file ? .read : .skip }
        let begin: (StreamEntryHeader) -> ContentFlow = { _ in
            current = []
            return .continue
        }
        let piece: (RawSpan) -> ContentFlow = { bytes in
            current.append(copying: bytes)
            return .continue
        }
        let end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow = { header, _ in
            guard header.location.headerOffset >= 0 else { return .continue }
            walked[header.location.headerOffset] = current
            locations.append(header.location)
            return .continue
        }
        if let package {
            _ = try await package.readContents(selecting: decide, begin: begin, piece: piece, end: end)
        } else {
            _ = try await archive!.readContents(selecting: decide, begin: begin, piece: piece, end: end)
        }
        var offset = 0
        let locatedBegin: (StreamEntryLocation) -> ContentFlow = {
            offset = $0.headerOffset
            current = []
            return .continue
        }
        let locatedEnd: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow = { _, _ in
            located[offset] = current
            return .continue
        }
        if let package {
            _ = try await package.readContents(at: locations, begin: locatedBegin, piece: piece, end: locatedEnd)
        } else {
            _ = try await archive!.readContents(at: locations, begin: locatedBegin, piece: piece, end: locatedEnd)
        }
        return (walked, located)
    }
}

extension PackageTests {
    /// Reading a control file stops before the data is decoded: the blocks taken don't grow with the data.
    @Test(.ownThreads(timeLimit: .minutes(1))) func controlFileReadsDecodeNoData() async throws {
        for name in ["none.deb", "xz.deb"] {
            let package = try DebianPackage(path: PackageFixtures.path(name))
            defer { package.close() }
            let counter = ContentReadCounter()
            var text: [UInt8] = []
            let stopped = try await package.readContents(
                options: .init(), counter: counter,
                selecting: { header, names in
                    var path = ""
                    names.extracting(header.path).withUnsafeBytes { path = String(decoding: unsafe $0, as: UTF8.self) }
                    return path == "DEBIAN/control" ? .read : .skip
                }, range: nil, verifies: true, begin: { _ in .continue },
                piece: {
                    text.append(copying: $0)
                    return .continue
                }, end: { _, _ in .stop }
            )
            #expect(stopped)
            #expect(text.starts(with: "Package: probe".utf8))
            #expect(counter.blocksTaken.load(ordering: .relaxed) == 1, "\(name)")
        }
    }

    /// A selected hard link whose file the filter refused is made in a second walk of the payload.
    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: ["gzip.deb", "v4-gzip.rpm", "v6-gzip.rpm", "v6-none.rpm"])
    func filteredHardLinks(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "PackageTests")
        defer { directory.remove() }
        let out = directory.url.appending(path: "out")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        let prefix = name.hasSuffix(".deb") ? "" : "opt/p/"
        for (index, link) in ["usr/bin/tool", "usr/bin/tool-again"].enumerated() {
            var options = AEAExtractionOptions()
            options.filter = OnePath(prefix + link)
            let to = try Destination(FilePath(directory.url.appending(path: "out\(index)").path(percentEncoded: false)))
            defer { to.close() }
            if name.hasSuffix(".deb") {
                let package = try DebianPackage(path: PackageFixtures.path(name))
                defer { package.close() }
                try await package.extract(into: to, options: options)
            } else {
                let archive = try StreamArchive(path: PackageFixtures.path(name))
                defer { archive.close() }
                try await archive.extract(into: to, options: options)
            }
            let made = try Data(contentsOf: directory.url.appending(path: "out\(index)/\(prefix)\(link)"))
            #expect(made.count == 5000, "\(name): \(link)")
        }
    }

    /// Cancelled from the first control entry, while the control archive is walked: a cancellation, and no data.
    @Test(.ownThreads(timeLimit: .minutes(1))) func cancellation() async throws {
        let directory = try TemporaryDirectory(prefix: "PackageTests")
        defer { directory.remove() }
        let package = try DebianPackage(path: PackageFixtures.path("xz.deb"))
        defer { package.close() }
        let out = directory.url.appending(path: "out")
        let destination = try Destination(FilePath(out.path(percentEncoded: false)))
        defer { destination.close() }
        let filter = CancellingFilter()
        var options = AEAExtractionOptions()
        options.filter = filter
        let task = Task(executorPreference: OwnThreads.executor) { [options] in
            _ = try await package.extract(into: destination, options: options)
        }
        await #expect(throws: AEAError.cancelled) { try await task.value }
        #expect(filter.asked.load(ordering: .relaxed) >= 1)
        #expect(!FileManager.default.fileExists(atPath: out.appending(path: "usr").path(percentEncoded: false)))
    }

    /// The progress's totals are the whole package's, and everything expected is done.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: ["xz.deb", "v6-xz.rpm"])
    func progress(_ name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "PackageTests")
        defer { directory.remove() }
        let destination = try Destination(FilePath(directory.url.appending(path: "out").path(percentEncoded: false)))
        defer { destination.close() }
        var options = AEAExtractionOptions()
        let progress = ExtractionProgress()
        options.disk.progress = progress
        if name.hasSuffix(".deb") {
            let package = try DebianPackage(path: PackageFixtures.path(name))
            defer { package.close() }
            try await package.extract(into: destination, options: options)
        } else {
            let archive = try StreamArchive(path: PackageFixtures.path(name))
            defer { archive.close() }
            try await archive.extract(into: destination, options: options)
        }
        let reading = progress.read()
        #expect(reading.bytes == reading.expectedBytes)
        #expect(reading.entries == reading.expectedEntries)
        #expect(reading.bytes > 3_000_000)
    }
}

/// Cancels the task that asks it, at its first entry.
private final class CancellingFilter: EntryFilter {
    let asked = Atomic<Int>(0)

    func selects(_: RawSpan, kind _: FilteredEntryKind, linkTarget _: RawSpan?, ordinal _: Int) -> Bool {
        asked.add(1, ordering: .relaxed)
        withUnsafeCurrentTask { $0?.cancel() }
        return true
    }
}

/// Selects one path.
private final class OnePath: EntryFilter {
    let path: [UInt8]

    init(_ path: String) { self.path = Array(path.utf8) }

    func selects(_ path: RawSpan, kind _: FilteredEntryKind, linkTarget _: RawSpan?, ordinal _: Int) -> Bool {
        var same = path.byteCount == self.path.count
        for index in 0..<(same ? path.byteCount : 0) where path.unsafeLoad(fromByteOffset: index, as: UInt8.self) != self.path[index] {
            same = false
        }
        return same
    }
}
