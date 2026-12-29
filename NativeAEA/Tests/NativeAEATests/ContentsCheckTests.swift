import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// What contents reads report about their checks, per format, and their edges: `.xip` blocks, single compressed files,
/// `.aea` options, locations, stops across a parallel walk, XAR's stored members.
@Suite(.diskLifetimes) struct ContentsCheckTests {
    static let xz = "/opt/homebrew/bin/xz"
    static var hasXZ: Bool { FileManager.default.isExecutableFile(atPath: xz) }

    /// An odc cpio of `files` (name, bytes), as a `.xip`'s content holds.
    static func cpio(_ files: [(String, [UInt8])], in directory: TemporaryDirectory) throws -> [UInt8] {
        let root = directory.path("cpio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, bytes) in files {
            try Data(bytes).write(to: root.appendingPathComponent(name))
        }
        let output = directory.path("content-\(UUID().uuidString).cpio")
        _ = try ExternalTool.run(
            "/usr/bin/cpio", ["-o", "-H", "odc", "-O", output.path], in: root,
            input: Array((files.map(\.0).joined(separator: "\n") + "\n").utf8)
        )
        return try Array(Data(contentsOf: output))
    }

    /// A pbzx stream whose blocks are xz streams made by `xz` with `check` (none, crc32, crc64, sha256).
    static func pbzxWithXZ(_ contents: [UInt8], blockSize: Int, check: String, in directory: TemporaryDirectory) throws -> [UInt8] {
        var output = Array("pbzx".utf8)
        output.append(UInt64(blockSize), as: Byte8.self, .bigEndian)
        var offset = 0
        while offset < contents.count {
            let block = Array(contents[offset..<min(offset + blockSize, contents.count)])
            let file = directory.path("block-\(UUID().uuidString)")
            try Data(block).write(to: file)
            _ = try ExternalTool.run(xz, ["-z", "-k", "-f", "--check=\(check)", file.path])
            let encoded = try Array(Data(contentsOf: URL(fileURLWithPath: file.path + ".xz")))
            output.append(UInt64(block.count), as: Byte8.self, .bigEndian)
            output.append(UInt64(encoded.count), as: Byte8.self, .bigEndian)
            output += encoded
            offset += block.count
        }
        return output
    }

    static func readXIP(
        _ url: URL, authenticating: Bool = false, verifies: Bool = true, recorder: ContentRecorder = ContentRecorder()
    ) async throws -> ContentRecorder {
        let archive = try XIPArchive(path: FilePath(url.path), signature: .none)
        defer { archive.close() }
        _ = try await archive.readContents(
            authenticatingContent: authenticating, selecting: recorder.decide, verifies: verifies,
            begin: recorder.begin, piece: recorder.piece, end: recorder.end
        )
        return recorder
    }

    // MARK: .xip

    @Test func xipChecksFollowTheBlocks() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let text = testBytes(200_000, seed: 1, compressible: true)
        let random = testBytes(200_000, seed: 2, compressible: false)
        let content = try Self.cpio([("a.txt", text), ("b.bin", random)], in: directory)
        let url = try makeXIP(pbzx(content, blockSize: 65_536), in: directory)
        let recorder = try await Self.readXIP(url)
        #expect(recorder.files["a.txt"] == text && recorder.files["b.bin"] == random)
        // Compressible blocks are xz, but Apple's encoder (as Xcode's xips') writes check none; random ones are stored.
        // Neither is verified (blocks with a CRC are: `xipBlocksWithoutAVerifiedCheckAreNotChecked`).
        #expect(ContentRecorder.describe(recorder.checks["a.txt"]) == "noChecksum")
        #expect(ContentRecorder.describe(recorder.checks["b.bin"]) == "noChecksum")
        // Not verifying.
        let unverified = try await Self.readXIP(url, verifies: false)
        #expect(ContentRecorder.describe(unverified.checks["a.txt"]) == "disabled")
    }

    @Test(.enabled(if: hasXZ, "needs Homebrew's xz")) func xipBlocksWithoutAVerifiedCheckAreNotChecked() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let text = testBytes(150_000, seed: 3, compressible: true)
        let content = try Self.cpio([("a.txt", text)], in: directory)
        for (check, expected) in [("none", "noChecksum"), ("sha256", "noChecksum"), ("crc32", "checked"), ("crc64", "checked")] {
            let url = try makeXIP(Self.pbzxWithXZ(content, blockSize: 65_536, check: check, in: directory), in: directory, name: "\(check).xip")
            let recorder = try await Self.readXIP(url)
            #expect(recorder.files["a.txt"] == text)
            #expect(ContentRecorder.describe(recorder.checks["a.txt"]) == expected, "\(check)")
        }
    }

    @Test func xipContentSHA1OnlyWhenAuthenticating() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let content = try Self.cpio([("a.txt", testBytes(100_000, seed: 4, compressible: true))], in: directory)
        let url = try makeXIP(pbzx(content, blockSize: 65_536), in: directory)
        var bytes = try Array(Data(contentsOf: url))
        // The TOC's SHA-1 covers Content's stored bytes. Raising the pbzx header's block size (only a maximum for
        // the blocks) makes that SHA-1 wrong while the content still decodes.
        let magic = Array("pbzx".utf8)
        guard let at = (0..<(bytes.count - 12)).first(where: { Array(bytes[$0..<($0 + 4)]) == magic }) else {
            throw TestFailure(description: "no pbzx")
        }
        bytes[at + 4] = 0x00
        bytes[at + 10] = 0x10 // A block size of 1 MiB + 64 KiB: still above every block.
        let damaged = directory.path("damaged.xip")
        try Data(bytes).write(to: damaged)
        // Without authentication the read passes; with it the SHA-1 mismatch is thrown.
        _ = try await Self.readXIP(damaged)
        await #expect(throws: AEAError.self) { _ = try await Self.readXIP(damaged, authenticating: true) }
        // A stop cancels the hash and returns without its answer.
        let archive = try XIPArchive(path: FilePath(damaged.path), signature: .none)
        defer { archive.close() }
        let recorder = ContentRecorder()
        recorder.select = { _, _ in .stopWalk }
        let stopped = try await archive.readContents(
            authenticatingContent: true, selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end
        )
        #expect(stopped)
    }

    // MARK: Single compressed files

    static func compressed(_ name: String, _ data: [UInt8], tool: String, _ arguments: [String], output: String, in directory: TemporaryDirectory) throws -> URL {
        let input = directory.path(name)
        try Data(data).write(to: input)
        _ = try ExternalTool.run(tool, arguments.map { $0.replacingOccurrences(of: "{}", with: input.path) })
        return URL(fileURLWithPath: input.path + output)
    }

    static func readCompressed(_ url: URL, range: Range<Int>? = nil, verifies: Bool = true, recorder: ContentRecorder = ContentRecorder()) async throws -> (ContentRecorder, Bool) {
        let file = try CompressedFile(path: FilePath(url.path))
        defer { file.close() }
        recorder.paths[0] = "file"
        let stopped = try await file.readContents(
            selecting: { _, _ in recorder.select(StreamEntryHeader(index: 0, kind: .file, type: nil, size: nil, modificationTime: nil, mode: nil, hardLinkCluster: nil, path: 0..<0, linkTarget: nil, location: .init(headerOffset: 0, dataOffset: 0, dataSize: -1)), "file") },
            range: range, verifies: verifies, begin: recorder.begin, piece: recorder.piece, end: recorder.end
        )
        return (recorder, stopped)
    }

    @Test(.systemTools("compression_tool")) func compressedFileChecksPerFormat() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let data = testBytes(3 << 20 | 77, seed: 5, compressible: true)
        var cases: [(String, URL, String)] = try [
            ("gzip", Self.compressed("g", data, tool: "/usr/bin/gzip", ["-k", "{}"], output: ".gz", in: directory), "checked"),
            ("bzip2", Self.compressed("b", data, tool: "/usr/bin/bzip2", ["-k", "{}"], output: ".bz2", in: directory), "checked"),
            ("lzfse", Self.compressed("l", data, tool: "/usr/bin/compression_tool", ["-encode", "-a", "lzfse", "-i", "{}", "-o", "{}.lzfse"], output: ".lzfse", in: directory), "noChecksum"),
        ]
        if Self.hasXZ {
            try cases.append(("xz", Self.compressed("x", data, tool: Self.xz, ["-k", "{}"], output: ".xz", in: directory), "noChecksum"))
            try cases.append(("xz none", Self.compressed("n", data, tool: Self.xz, ["-k", "--check=none", "{}"], output: ".xz", in: directory), "noChecksum"))
        }
        for (name, url, expected) in cases {
            let (recorder, stopped) = try await Self.readCompressed(url)
            #expect(!stopped)
            #expect(recorder.files["file"] == data, "\(name)")
            #expect(ContentRecorder.describe(recorder.checks["file"]) == expected, "\(name)")
            let (unverified, _) = try await Self.readCompressed(url, verifies: false)
            #expect(ContentRecorder.describe(unverified.checks["file"]) == "disabled", "\(name)")
        }
        // A range stops decoding: a partial range; stop and skip from the bodies.
        let gzip = cases[0].1
        let (ranged, _) = try await Self.readCompressed(gzip, range: 1000..<5000)
        #expect(ranged.files["file"] == Array(data[1000..<5000]))
        #expect(ContentRecorder.describe(ranged.checks["file"]) == "partialRange")
        let stopping = ContentRecorder()
        stopping.pieceAnswer = { _, _ in .stop }
        let (stoppedRecorder, stopped) = try await Self.readCompressed(gzip, recorder: stopping)
        #expect(stopped && stoppedRecorder.checks["file"] == nil)
        let skipping = ContentRecorder()
        skipping.pieceAnswer = { _, _ in .skipEntry }
        let (skipped, notStopped) = try await Self.readCompressed(gzip, recorder: skipping)
        #expect(!notStopped && ContentRecorder.describe(skipped.checks["file"]) == "skipped")
    }

    // MARK: .aea options

    @Test func aeaWithoutMACsAndANoneChecksumIsNotChecked() async throws {
        // Every profile of the coverage set: those whose checksum is none are vouched for by nothing without MACs.
        for name in Coverage.encryptedArchives {
            let archive = try Coverage.open(name)
            defer { archive.close() }
            var options = AEAReadOptions()
            options.verifyMACs = false
            let recorder = ContentRecorder()
            _ = try await archive.readContents(options: options, selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
            let fileChecks = recorder.paths.filter { recorder.kinds[$0.key] == .file }.compactMap { recorder.checks[$0.value] }.map(ContentRecorder.describe)
            let expected = archive.rootHeader.checksum == .none ? "noChecksum" : "checked"
            #expect(!fileChecks.isEmpty && fileChecks.allSatisfy { $0 == expected }, "\(name): \(archive.rootHeader.checksum)")
            let unverified = ContentRecorder()
            _ = try await archive.readContents(selecting: unverified.decide, verifies: false, begin: unverified.begin, piece: unverified.piece, end: unverified.end)
            #expect(unverified.paths.filter { unverified.kinds[$0.key] == .file }.compactMap { unverified.checks[$0.value] }.allSatisfy { ContentRecorder.describe($0) == "disabled" })
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func stopsAtManyEntriesOfAParallelWalk() async throws {
        let archive = try Coverage.open("tree-p1-lzfse-64k.aea")
        defer { archive.close() }
        var options = AEAReadOptions()
        options.decodeThreads = 8
        let all = ContentRecorder()
        all.select = { _, _ in .skip }
        _ = try await archive.readContents(options: options, selecting: all.decide, begin: all.begin, piece: all.piece, end: all.end)
        let count = all.paths.count
        #expect(count > 100)
        for stopAt in stride(from: 0, to: count, by: max(1, count / 40)) {
            let recorder = ContentRecorder()
            recorder.select = { header, _ in header.index == stopAt ? .stopWalk : .read }
            let stopped = try await archive.readContents(options: options, selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
            #expect(stopped && recorder.paths.count == stopAt + 1, "\(stopAt)")
        }
    }

    // MARK: Locations, AppleDouble

    /// Each read entry's location: the header's bytes at `headerOffset` in the decoded stream, its data at
    /// `dataOffset`.
    static func checkLocations(_ recorder: ContentRecorder, stream: [UInt8], headerCheck: (Int) -> Bool, _ what: String) {
        var checked = 0
        for (index, location) in recorder.locations where location.headerOffset >= 0 {
            #expect(headerCheck(location.headerOffset), "\(what): header at \(location.headerOffset)")
            guard recorder.kinds[index] == .file, let path = recorder.paths[index], let bytes = recorder.files[path], !bytes.isEmpty else { continue }
            #expect(Array(stream[location.dataOffset..<(location.dataOffset + location.dataSize)]) == bytes, "\(what): \(path)")
            checked += 1
        }
        #expect(checked > 5, "\(what)")
    }

    @Test(.systemTools("aa")) func locationsPointAtHeadersAndData() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let root = directory.path("tree")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("T"), withIntermediateDirectories: true)
        for index in 0..<10 {
            try Data(testBytes(500 + index * 911, seed: UInt64(index), compressible: index % 2 == 0)).write(to: root.appendingPathComponent("T/f\(index)"))
        }
        for (name, arguments, plain) in [
            ("t.tar", ["-c", "--format", "ustar", "-f"], "t.tar"), ("t.cpio", ["-c", "--format", "newc", "-f"], "t.cpio"),
            ("t.tgz", ["-c", "--format", "ustar", "-z", "-f"], "t2.tar"),
        ] {
            let file = directory.path(name)
            _ = try ExternalTool.run(bsdtar, arguments + [file.path, "T"], in: root)
            if name == "t.tgz" { _ = try ExternalTool.run(bsdtar, ["-c", "--format", "ustar", "-f", directory.path(plain).path, "T"], in: root) }
            let stream = try Array(Data(contentsOf: directory.path(plain)))
            let archive = try StreamArchive(path: FilePath(file.path))
            defer { archive.close() }
            let recorder = ContentRecorder()
            _ = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
            Self.checkLocations(recorder, stream: stream, headerCheck: { offset in
                name.hasSuffix("cpio") ? Array(stream[offset..<(offset + 6)]) == Array("070701".utf8) : offset % 512 == 0
            }, name)
        }
        // A pbz `.aar`: `aa archive` of the tree; its decoded stream is what the raw `.aar` holds.
        let raw = directory.path("t.aar"), pbz = directory.path("t-lzfse.aar")
        _ = try ExternalTool.run("/usr/bin/aa", ["archive", "-d", root.path, "-o", raw.path, "-a", "raw"])
        _ = try ExternalTool.run("/usr/bin/aa", ["archive", "-d", root.path, "-o", pbz.path, "-a", "lzfse", "-b", "64k"])
        let stream = try Array(Data(contentsOf: raw))
        let archive = try AppleArchiveFile(path: FilePath(pbz.path))
        defer { archive.close() }
        let recorder = ContentRecorder()
        _ = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        Self.checkLocations(recorder, stream: stream, headerCheck: { Array(stream[$0..<($0 + 4)]) == Array("AA01".utf8) }, "pbz aar")
    }

    @Test(.systemTools("xattr")) func appleDoubleEntriesAreEntries() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let root = directory.path("tree")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("T"), withIntermediateDirectories: true)
        let file = root.appendingPathComponent("T/file")
        try Data("contents".utf8).write(to: file)
        _ = try ExternalTool.run("/usr/bin/xattr", ["-w", "com.example.test", "value", file.path])
        let tar = directory.path("t.tar")
        _ = try ExternalTool.run(bsdtar, ["-c", "--format", "pax", "-f", tar.path, "T"], in: root)
        let archive = try StreamArchive(path: FilePath(tar.path))
        defer { archive.close() }
        let recorder = ContentRecorder()
        _ = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        #expect(recorder.paths.values.contains("T/._file"), "\(recorder.paths.values.sorted())")
        #expect(recorder.files["T/file"] == Array("contents".utf8))
    }

    // MARK: Hard-link clusters

    @Test func clusterNamesWithoutDataAreHardLinks() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let root = directory.path("tree")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("T"), withIntermediateDirectories: true)
        try Data("linked\n".utf8).write(to: root.appendingPathComponent("T/o"))
        try FileManager.default.linkItem(at: root.appendingPathComponent("T/o"), to: root.appendingPathComponent("T/h2"))
        let cpio = directory.path("t.cpio")
        _ = try ExternalTool.run(bsdtar, ["-c", "--format", "newc", "-f", cpio.path, "T"], in: root)
        let archive = try StreamArchive(path: FilePath(cpio.path))
        defer { archive.close() }
        let recorder = ContentRecorder()
        _ = try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end)
        let names = recorder.paths.filter { $0.value == "T/o" || $0.value == "T/h2" }
        #expect(names.count == 2)
        let carriers = names.filter { recorder.kinds[$0.key] == .file }
        let links = names.filter { recorder.kinds[$0.key] == .hardLink }
        #expect(carriers.count == 1 && links.count == 1)
        if let carrier = carriers.first { #expect(recorder.files[carrier.value] == Array("linked\n".utf8)) }
        if let link = links.first { #expect(ContentRecorder.describe(recorder.checks[link.value]) == "noContents") }
    }

    // MARK: XAR stored members

    @Test(.systemTools("xar")) func xarStoredMemberRangesStopAndSkip() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let root = directory.path("tree")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("T"), withIntermediateDirectories: true)
        let data = testBytes(3 << 20 | 5, seed: 9, compressible: false)
        try Data(data).write(to: root.appendingPathComponent("T/stored.bin"))
        try Data("small".utf8).write(to: root.appendingPathComponent("T/small"))
        let file = directory.path("t.xar")
        _ = try ExternalTool.run("/usr/bin/xar", ["-c", "--compression", "none", "-f", file.path, "T"], in: root)
        let archive = try XARArchive(path: FilePath(file.path))
        defer { archive.close() }
        guard let member = archive.entries.first(where: { $0.path.hasSuffix("stored.bin") }) else { throw TestFailure(description: "no member") }
        for range in [0..<10, 5..<6, (1 << 20) - 3..<(1 << 20) + 3, (3 << 20)..<(4 << 20), 0..<(4 << 20)] {
            var bytes: [UInt8] = []
            var check: ContentCheck<XARError>?
            _ = try archive.readContents(
                at: [member.index], range: range, begin: { _ in .continue }, piece: { bytes.append(copying: $0); return .continue },
                end: { check = $1; return .continue }
            )
            #expect(bytes == Array(data[range.clamped(to: 0..<data.count)]), "\(range)")
            let checked = if case .checked? = check { true } else { false }
            #expect(checked == (range.lowerBound == 0 && range.upperBound >= data.count), "\(range)")
        }
        var ends: [Int] = []
        var stopped = try archive.readContents(
            at: archive.entries.indices, begin: { _ in .continue }, piece: { _ in .stop }, end: { index, _ in ends.append(index); return .continue }
        )
        #expect(stopped && !ends.contains(member.index))
        var skippedCheck: ContentCheck<XARError>?
        stopped = try archive.readContents(
            at: [member.index], begin: { _ in .continue }, piece: { _ in .skipEntry }, end: { skippedCheck = $1; return .continue }
        )
        #expect(!stopped)
        if case .skipped? = skippedCheck {} else { Issue.record("piece's skip ends .skipped") }
    }
}
