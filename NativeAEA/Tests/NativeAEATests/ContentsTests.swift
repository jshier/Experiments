import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// Records what a stream format's contents read gives: every header's path, and each read entry's bytes and check.
final class ContentRecorder {
    var paths: [Int: String] = [:]
    var kinds: [Int: StreamEntryKind] = [:]
    var links: [Int: String] = [:]
    var locations: [Int: StreamEntryLocation] = [:]
    var files: [String: [UInt8]] = [:]
    var checks: [String: ContentCheck<AEAError>] = [:]
    var order: [String] = []
    var pieces = 0
    var current: [UInt8] = []
    /// Which entries to read (all by default); what `begin` and `piece` answer.
    var select: (StreamEntryHeader, String) -> EntryDecision = { _, _ in .read }
    var beginAnswer: (String) -> ContentFlow = { _ in .continue }
    var pieceAnswer: (String, Int) -> ContentFlow = { _, _ in .continue }

    func decide(_ header: StreamEntryHeader, _ names: RawSpan) -> EntryDecision {
        let path = String(decoding: names.extracting(header.path), as: UTF8.self)
        paths[header.index] = path
        kinds[header.index] = header.kind
        locations[header.index] = header.location
        if let link = header.linkTarget { links[header.index] = String(decoding: names.extracting(link), as: UTF8.self) }
        return select(header, path)
    }

    func begin(_ header: StreamEntryHeader) -> ContentFlow {
        current.removeAll(keepingCapacity: true)
        return beginAnswer(paths[header.index] ?? "")
    }

    func piece(_ bytes: RawSpan) -> ContentFlow {
        pieces += 1
        current.append(copying: bytes)
        return pieceAnswer(String(), current.count)
    }

    func end(_ header: StreamEntryHeader, _ check: ContentCheck<AEAError>) -> ContentFlow {
        let path = paths[header.index] ?? ""
        files[path] = current
        checks[path] = check
        order.append(path)
        return .continue
    }

    static func describe(_ check: ContentCheck<AEAError>?) -> String {
        guard let check else { return "none" }
        return switch check {
        case .checked: "checked"
        case .noChecksum: "noChecksum"
        case .partialRange: "partialRange"
        case .skipped: "skipped"
        case .disabled: "disabled"
        case .noContents: "noContents"
        case let .failed(error): "failed(\(error))"
        }
    }
}

/// Compares every regular file the read gave whole with what extraction wrote (`root`), and returns how many.
private func compare(_ recorder: ContentRecorder, with root: URL) throws -> Int {
    var compared = 0
    for (index, path) in recorder.paths where recorder.kinds[index] == .file {
        guard let bytes = recorder.files[path], !path.isEmpty else { continue }
        let url = root.appendingPathComponent(path)
        guard let onDisk = try? Data(contentsOf: url) else { continue }
        // A hard-link cluster's names without its data are given empty.
        if bytes.isEmpty, !onDisk.isEmpty { continue }
        #expect(Array(onDisk) == bytes, "\(path)")
        compared += 1
    }
    return compared
}

/// What the tests' tar and cpio archives hold: small files, one of several pieces, a hard link, a symbolic link.
private func makeTree(in directory: TemporaryDirectory) throws -> URL {
    let root = directory.path("source")
    let tree = root.appendingPathComponent("Tree")
    try FileManager.default.createDirectory(at: tree.appendingPathComponent("dir/sub"), withIntermediateDirectories: true)
    for index in 0..<12 {
        try Data(testBytes(100 + index * 37, seed: UInt64(index), compressible: index % 2 == 0)).write(to: tree.appendingPathComponent("dir/file\(index).txt"))
    }
    try Data(testBytes(3 << 20 | 123, seed: 99, compressible: false)).write(to: tree.appendingPathComponent("dir/sub/large.bin"))
    try Data("linked\n".utf8).write(to: tree.appendingPathComponent("original.txt"))
    try FileManager.default.linkItem(at: tree.appendingPathComponent("original.txt"), to: tree.appendingPathComponent("dir/hard.txt"))
    try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("link").path, withDestinationPath: "original.txt")
    return root
}

@Suite(.diskLifetimes) struct ContentsTests {
    // MARK: Differentials against extraction

    @Test(arguments: ["tree-raw.aar", "tree-lzma-256k.aar", "tree-lzfse-1m.aar"])
    func appleArchiveMatchesExtraction(name: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = directory.path("out")
        let archive = try AppleArchiveFile(path: FilePath(Coverage.file(name).path))
        defer { archive.close() }
        try await archive.extract(to: FilePath(destination.path))
        let recorder = ContentRecorder()
        let stopped = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        #expect(!stopped)
        #expect(try compare(recorder, with: destination) > 10)
        for (path, check) in recorder.checks where recorder.kinds[recorder.paths.first { $0.value == path }!.key] == .file {
            #expect(ContentRecorder.describe(check) == "noChecksum", "\(path)")
        }
    }

    @Test(arguments: Coverage.encryptedArchives)
    func encryptedArchiveMatchesExtraction(name: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let destination = directory.path("out")
        let archive = try Coverage.open(name)
        defer { archive.close() }
        try await archive.extract(to: FilePath(destination.path))
        let recorder = ContentRecorder()
        let stopped = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        #expect(!stopped)
        #expect(try compare(recorder, with: destination) > 10)
        let fileChecks = recorder.paths.filter { recorder.kinds[$0.key] == .file }.compactMap { recorder.checks[$0.value] }
        #expect(!fileChecks.isEmpty && fileChecks.allSatisfy { ContentRecorder.describe($0) == "checked" })
        // Every header's location: increasing, data after its header.
        let located = recorder.locations.sorted { $0.key < $1.key }.map(\.value)
        #expect(zip(located, located.dropFirst()).allSatisfy { $0.headerOffset < $1.headerOffset })
        #expect(located.allSatisfy { $0.dataOffset >= $0.headerOffset })
    }

    @Test(arguments: [
        ("tree.tar", ["-c", "--format", "pax", "-f"]), ("tree.tgz", ["-c", "--format", "ustar", "-z", "-f"]),
        ("tree.txz", ["-c", "--format", "pax", "-J", "-f"]), ("tree.cpio", ["-c", "--format", "newc", "-f"]),
        ("tree.cpgz", ["-c", "--format", "odc", "-z", "-f"]),
    ])
    func streamArchiveMatchesExtraction(name: String, arguments: [String]) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = try makeTree(in: directory)
        let file = directory.path(name)
        try ExternalTool.run(bsdtar, arguments + [file.path, "-C", source.path, "Tree"])
        let destination = directory.path("out")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let archive = try StreamArchive(path: FilePath(file.path))
        defer { archive.close() }
        let target = try Destination(FilePath(destination.path))
        defer { target.close() }
        try await archive.extract(into: target)
        let recorder = ContentRecorder()
        _ = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        #expect(try compare(recorder, with: destination) >= 13)
        #expect(recorder.files["Tree/dir/sub/large.bin"]?.count == 3 << 20 | 123)
        // A hard link: tar's names its target with no data; newc's cluster gives the data under one name.
        let hard = recorder.paths.first { $0.value == "Tree/dir/hard.txt" || $0.value == "Tree/original.txt" && recorder.kinds[$0.key] == .hardLink }
        #expect(hard != nil)
        if name.hasPrefix("tree.t") {
            let link = recorder.paths.first { recorder.kinds[$0.key] == .hardLink }
            #expect(link != nil, "tar hard link")
            if let link {
                #expect(["Tree/original.txt", "Tree/dir/hard.txt"].contains(recorder.links[link.key] ?? ""))
                #expect(ContentRecorder.describe(recorder.checks[link.value]) == "noContents")
            }
        } else {
            let named = ["Tree/original.txt", "Tree/dir/hard.txt"].compactMap { recorder.files[$0] }
            #expect(named.contains(Array("linked\n".utf8)), "the cluster's data under one of its names")
        }
    }

    // MARK: Ranges, skipping, stopping

    /// A plain `.aar` of a small file and a large one (several 64 KiB pieces when read in small blocks).
    private static func smallArchive(in directory: TemporaryDirectory) throws -> (URL, small: [UInt8], large: [UInt8]) {
        var writer = ArchiveStreamWriter()
        let small = Array("0123456789".utf8)
        let large = testBytes(300_000, seed: 7, compressible: false)
        writer.directory("d")
        writer.file("d/small", small)
        writer.file("d/large", large)
        writer.file("d/after", Array("after".utf8))
        let url = directory.path("small.aar")
        try writer.write(to: url)
        return (url, small, large)
    }

    @Test func rangesAtEveryBoundaryOfASmallEntry() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (url, small, large) = try Self.smallArchive(in: directory)
        let archive = try AppleArchiveFile(path: FilePath(url.path))
        defer { archive.close() }
        for lower in 0...small.count + 1 {
            for upper in lower...small.count + 2 {
                let recorder = ContentRecorder()
                recorder.select = { _, path in path == "d/small" ? .read : .skip }
                _ = try await archive.readContents(
                    selecting: recorder.decide, range: lower..<upper, begin: recorder.begin, piece: recorder.piece, end: recorder.end
                )
                let clamped = min(lower, small.count)..<min(upper, small.count)
                #expect(recorder.files["d/small"] == Array(small[clamped]), "\(lower)..<\(upper)")
                let check = ContentRecorder.describe(recorder.checks["d/small"])
                // No check to run: `.partialRange` only when decoding stopped before the entry's end (its one chunk
                // reaches it), or nothing was wanted.
                #expect(check == (clamped.isEmpty ? "partialRange" : "noChecksum"), "\(lower)..<\(upper): \(check)")
            }
        }
        for range in [0..<1, 65535..<65537, 100_000..<250_000, 299_999..<400_000] {
            let recorder = ContentRecorder()
            recorder.select = { _, path in path == "d/large" ? .read : .skip }
            _ = try await archive.readContents(selecting: recorder.decide, range: range, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
            #expect(recorder.files["d/large"] == Array(large[range.clamped(to: 0..<large.count)]), "\(range)")
        }
    }

    @Test func bodiesSkipAndStop() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (url, _, _) = try Self.smallArchive(in: directory)
        let archive = try AppleArchiveFile(path: FilePath(url.path))
        defer { archive.close() }
        // `begin` skipping one entry: its end is `.skipped`, the next is read.
        var recorder = ContentRecorder()
        recorder.beginAnswer = { $0 == "d/small" ? .skipEntry : .continue }
        var stopped = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        #expect(!stopped)
        #expect(ContentRecorder.describe(recorder.checks["d/small"]) == "skipped")
        #expect(recorder.files["d/after"] == Array("after".utf8))
        // `piece` skipping after the first piece.
        recorder = ContentRecorder()
        recorder.pieceAnswer = { _, _ in .skipEntry }
        stopped = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        #expect(!stopped)
        #expect(ContentRecorder.describe(recorder.checks["d/large"]) == "skipped")
        #expect(recorder.files["d/after"] == Array("after".utf8))
        // `begin` stopping: nothing after it.
        recorder = ContentRecorder()
        recorder.beginAnswer = { $0 == "d/small" ? .stop : .continue }
        stopped = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        #expect(stopped)
        #expect(recorder.checks["d/small"] == nil && recorder.paths.count == 2)
        // `piece` stopping.
        recorder = ContentRecorder()
        recorder.pieceAnswer = { _, _ in .stop }
        stopped = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        #expect(stopped)
        #expect(recorder.paths.count == 2)
        // `decide` stopping the walk.
        recorder = ContentRecorder()
        recorder.select = { _, path in path == "d/small" ? .stopWalk : .read }
        stopped = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        #expect(stopped)
        #expect(recorder.paths.count == 2 && recorder.order == ["d"])
    }

    @Test func stopWalkStopsReading() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = try makeTree(in: directory)
        let file = directory.path("tree.tar")
        try ExternalTool.run(bsdtar, ["-c", "--format", "ustar", "-f", file.path, "-C", source.path, "Tree"])
        // 4 KiB blocks: the archive is about a thousand.
        let archive = try StreamArchive(path: FilePath(file.path), blockSize: 4096)
        defer { archive.close() }
        var options = AEAReadOptions()
        options.decodeThreads = 1
        options.extraBuffers = 1
        let all = ContentReadCounter()
        let everything = ContentRecorder()
        _ = try await archive.readContents(
            options: options, counter: all, selecting: everything.decide, range: nil, verifies: true,
            begin: everything.begin, piece: everything.piece, end: everything.end
        )
        let first = ContentReadCounter()
        let recorder = ContentRecorder()
        var found = false
        recorder.select = { header, _ in
            if found { return .stopWalk }
            if header.kind == .file { found = true }
            return header.kind == .file ? .read : .skip
        }
        let stopped = try await archive.readContents(
            options: options, counter: first, selecting: recorder.decide, range: nil, verifies: true,
            begin: recorder.begin, piece: recorder.piece, end: recorder.end
        )
        #expect(stopped)
        #expect(recorder.files.count == 1)
        let taken = first.blocksTaken.load(ordering: .relaxed), total = all.blocksTaken.load(ordering: .relaxed)
        #expect(total > 500 && taken < 10, "\(taken) of \(total) blocks")
    }

    // MARK: Damage

    @Test func aFlippedByteFailsAuthentication() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var bytes = try Array(Data(contentsOf: Coverage.file("tree-p0-lzma-1m.aea")))
        bytes[bytes.count - 1000] ^= 0x40
        let url = directory.path("flipped.aea")
        try Data(bytes).write(to: url)
        let archive = try AEAArchive(url: url, signingKey: AEASigningKey.publicKey(contentsOf: Coverage.file("signing.pub.pem")))
        defer { archive.close() }
        let recorder = ContentRecorder()
        await #expect {
            _ = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        } throws: { error in
            if case .authenticationFailed? = error as? AEAError { return true }
            return false
        }
    }

    @Test func truncationsThrow() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (url, _, _) = try Self.smallArchive(in: directory)
        let bytes = try Array(Data(contentsOf: url))
        for cut in stride(from: 1, to: bytes.count, by: 997) {
            let cutURL = directory.path("cut-\(cut).aar")
            try Data(bytes[..<cut]).write(to: cutURL)
            guard let archive = try? AppleArchiveFile(path: FilePath(cutURL.path)) else { continue }
            defer { archive.close() }
            let recorder = ContentRecorder()
            await #expect(throws: AEAError.self) {
                _ = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
            }
        }
    }

    // MARK: XAR

    @Test(.systemTools("xar")) func xarMatchesContentsOf() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let source = try makeTree(in: directory)
        let file = directory.path("tree.xar")
        _ = try ExternalTool.run("/usr/bin/xar", ["-c", "-f", file.path, "Tree"], in: source)
        let archive = try XARArchive(path: FilePath(file.path))
        defer { archive.close() }
        let entries = archive.entries
        var given: [Int: [UInt8]] = [:]
        var checks: [Int: ContentCheck<XARError>] = [:]
        var current: [UInt8] = []
        let stopped = try archive.readContents(
            at: entries.indices.reversed(), begin: { _ in current = []; return .continue },
            piece: { current.append(copying: $0); return .continue },
            end: { index, check in given[index] = current; checks[index] = check; return .continue }
        )
        #expect(!stopped)
        var files = 0
        for entry in entries {
            if entry.kind == .file {
                files += 1
                #expect(try given[entry.index] == archive.contents(of: entry), "\(entry.path)")
                if case .checked? = checks[entry.index] {} else { Issue.record("\(entry.path): \(String(describing: checks[entry.index]))") }
            } else if entry.kind == .directory || entry.kind == .symbolicLink {
                if case .noContents? = checks[entry.index] {} else { Issue.record("\(entry.path): not noContents") }
            }
        }
        #expect(files >= 13)
        // Ranges on the large member (compressed by default) and a small one.
        guard let large = entries.first(where: { $0.path.hasSuffix("large.bin") }) else { throw TestFailure(description: "no large.bin") }
        let whole = try archive.contents(of: large)
        for range in [0..<1, 1 << 20..<(1 << 20) + 5, 3 << 20..<(4 << 20)] {
            var bytes: [UInt8] = []
            var check: ContentCheck<XARError>?
            _ = try archive.readContents(
                at: [large.index], range: range, begin: { _ in .continue }, piece: { bytes.append(copying: $0); return .continue },
                end: { check = $1; return .continue }
            )
            #expect(bytes == Array(whole[range.clamped(to: 0..<whole.count)]), "\(range)")
            if range.upperBound >= whole.count {
                if case .checked? = check {} else { Issue.record("a range to the end is checked") }
            }
        }
    }
}
