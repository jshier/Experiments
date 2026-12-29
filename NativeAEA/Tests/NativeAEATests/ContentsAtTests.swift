import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// What a read gave, per location: bytes and check.
final class LocatedRecorder {
    var order: [StreamEntryLocation] = []
    var paths: [StreamEntryLocation: String] = [:]
    var bytes: [StreamEntryLocation: [UInt8]] = [:]
    var checks: [StreamEntryLocation: String] = [:]
    private var current: StreamEntryLocation?
    /// What `begin` answers for each location (`.continue` when absent).
    var answers: [StreamEntryLocation: ContentFlow] = [:]
    /// Stops in `piece` once this many pieces were given.
    var stopAfterPieces = Int.max
    private var pieces = 0

    func begin(_ location: StreamEntryLocation) -> ContentFlow {
        order.append(location)
        current = location
        bytes[location] = []
        return answers[location] ?? .continue
    }

    func piece(_ span: RawSpan) -> ContentFlow {
        bytes[current!, default: []] += span.withUnsafeBytes { unsafe Array($0) } // The span's bytes during the call: safe.
        pieces += 1
        return pieces >= stopAfterPieces ? .stop : .continue
    }

    func end(_ location: StreamEntryLocation, _ check: ContentCheck<AEAError>) -> ContentFlow {
        checks[location] = ContentRecorder.describe(check)
        return .continue
    }

    // A walk's bodies: files only, keyed by their locations.
    func decide(_ header: StreamEntryHeader, _ names: RawSpan) -> EntryDecision {
        guard header.kind == .file else { return .skip }
        paths[header.location] = String(decoding: names.extracting(header.path).withUnsafeBytes { unsafe Array($0) }, as: UTF8.self) // safe: as above
        return .read
    }

    func begin(_ header: StreamEntryHeader) -> ContentFlow { begin(header.location) }
    func end(_ header: StreamEntryHeader, _ check: ContentCheck<AEAError>) -> ContentFlow { end(header.location, check) }
}

/// An opened archive of any stream format, read by walk or by location.
enum LocatedArchive {
    case aea(AEAArchive), aar(AppleArchiveFile), stream(StreamArchive), xip(XIPArchive)

    func close() {
        switch self {
        case let .aea(archive): archive.close()
        case let .aar(archive): archive.close()
        case let .stream(archive): archive.close()
        case let .xip(archive): archive.close()
        }
    }

    func walk(range: Range<Int>? = nil, options: AEAReadOptions = .init()) async throws -> LocatedRecorder {
        let r = LocatedRecorder()
        switch self {
        case let .aea(archive):
            _ = try await archive.readContents(options: options, selecting: r.decide, range: range, begin: r.begin, piece: r.piece, end: r.end)
        case let .aar(archive):
            _ = try await archive.readContents(options: options, selecting: r.decide, range: range, begin: r.begin, piece: r.piece, end: r.end)
        case let .stream(archive):
            _ = try await archive.readContents(options: options, selecting: r.decide, range: range, begin: r.begin, piece: r.piece, end: r.end)
        case let .xip(archive):
            _ = try await archive.readContents(options: options, selecting: r.decide, range: range, begin: r.begin, piece: r.piece, end: r.end)
        }
        return r
    }

    @discardableResult
    func read(
        at locations: [StreamEntryLocation], range: Range<Int>? = nil, counter: ContentReadCounter? = nil, options: AEAReadOptions = .init(),
        recorder r: LocatedRecorder = LocatedRecorder()
    ) async throws -> (recorder: LocatedRecorder, stopped: Bool) {
        let stopped = switch self {
        case let .aea(archive):
            try await archive.readContents(
                at: locations, options: options, counter: counter, range: range, verifies: true, begin: r.begin, piece: r.piece, end: r.end
            )
        case let .aar(archive):
            try await archive.readContents(
                at: locations, options: options, counter: counter, range: range, verifies: true, begin: r.begin, piece: r.piece, end: r.end
            )
        case let .stream(archive):
            try await archive.readContents(
                at: locations, options: options, counter: counter, range: range, verifies: true, begin: r.begin, piece: r.piece, end: r.end
            )
        case let .xip(archive):
            try await archive.readContents(
                at: locations, options: options, counter: counter, range: range, verifies: true, begin: r.begin, piece: r.piece, end: r.end
            )
        }
        return (r, stopped)
    }
}

/// Reads by location (`readContents(at:…)`): every entry equals the walk's read, only the segments or blocks holding
/// it are decoded, MACs, ranges, stops, and locations that aren't this archive's.
@Suite(.diskLifetimes) struct ContentsAtTests {
    /// Files of every size around 4 KiB and 64 KiB segments and blocks, compressible and not, the last ones small.
    static let fixture = TemporaryDirectory.fixture { directory in
        let root = directory.path("tree")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("d/e"), withIntermediateDirectories: true)
        let sizes = [0, 1, 100, 4_095, 4_096, 4_097, 10_000, 65_535, 65_536, 65_537, 150_000, 300_001, 777, 2_000, 1_000]
        for (index, size) in sizes.enumerated() {
            let name = index < 5 ? "f\(String(format: "%02d", index))" : "d/e/f\(String(format: "%02d", index))"
            try Data(testBytes(size, seed: UInt64(index) + 7, compressible: index.isMultiple(of: 2))).write(to: root.appendingPathComponent(name))
        }
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "f01")
        return root
    }

    static func aar(_ compression: String, block: String = "64k", in directory: TemporaryDirectory) throws -> URL {
        let output = directory.path("tree-\(compression)-\(block).aar")
        try ExternalTool.run("/usr/bin/aa", ["archive", "-a", compression, "-b", block, "-d", fixture.get().path, "-o", output.path])
        return output
    }

    static func tar(_ flags: String, name: String, format: [String] = [], in directory: TemporaryDirectory) throws -> URL {
        let output = directory.path(name)
        try ExternalTool.run(bsdtar, ["-c\(flags)f", output.path] + format + ["-C", fixture.get().path, "."], environment: ExternalTool.withoutMacMetadata)
        return output
    }

    /// Every file read back by location equals the walk's read: bytes and check; one call for all, then one each.
    func expectSameAsWalk(_ archive: LocatedArchive) async throws {
        let walked = try await archive.walk()
        let files = walked.order
        #expect(files.count == 15)
        let all = try await archive.read(at: files).recorder
        #expect(all.order == files)
        for location in files {
            #expect(all.bytes[location] == walked.bytes[location], "\(walked.paths[location] ?? "")")
            #expect(all.checks[location] == walked.checks[location], "\(walked.paths[location] ?? "")")
        }
        // Backwards, one at a time.
        for location in files.reversed() {
            let one = try await archive.read(at: [location]).recorder
            #expect(one.bytes[location] == walked.bytes[location] && one.checks[location] == walked.checks[location])
        }
    }

    @Test(.systemTools("aa"), arguments: ["raw", "lzfse", "lzma"])
    func appleArchivesEqualTheWalk(_ compression: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try LocatedArchive.aar(AppleArchiveFile(path: FilePath(Self.aar(compression, in: directory).path)))
        defer { archive.close() }
        try await expectSameAsWalk(archive)
    }

    @Test(.systemTools("aa"), arguments: [("none", "16k"), ("lzfse", "16k"), ("lzma", "64k")])
    func encryptedArchivesEqualTheWalk(_ compression: String, _ segment: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try SharedFixtures.keys.get()
        let url = try makeAEA(Self.aar("raw", in: directory), keys: keys, in: directory, compression: compression, blockSize: segment)
        let archive = try LocatedArchive.aea(AEAArchive(url: url, signingKey: keys.signingKey))
        defer { archive.close() }
        try await expectSameAsWalk(archive)
    }

    /// A `pbz` stream in the segments: read by a walk again.
    @Test(.systemTools("aa")) func pbzInsideEncryptedArchivesEqualsTheWalk() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try SharedFixtures.keys.get()
        let url = try makeAEA(Self.aar("lzfse", in: directory), keys: keys, in: directory, compression: "none", blockSize: "100k")
        let opened = try AEAArchive(url: url, signingKey: keys.signingKey)
        let archive = LocatedArchive.aea(opened)
        defer { archive.close() }
        try await expectSameAsWalk(archive)
        // A fresh archive decides from the first segment.
        let fresh = try AEAArchive(url: url, signingKey: keys.signingKey)
        defer { fresh.close() }
        let walked = try await archive.walk()
        let last = try #require(walked.order.last)
        let read = try await LocatedArchive.aea(fresh).read(at: [last]).recorder
        #expect(read.bytes[last] == walked.bytes[last])
    }

    @Test(arguments: [("", "plain.tar", [String]()), ("", "plain.cpio", ["--format", "cpio"]), ("", "newc.cpio", ["--format", "newc"]),
                      ("z", "tree.tgz", []), ("J", "tree.txz", [])])
    func tarAndCpioEqualTheWalk(_ flags: String, _ name: String, _ format: [String]) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try LocatedArchive.stream(StreamArchive(path: FilePath(Self.tar(flags, name: name, format: format, in: directory).path)))
        defer { archive.close() }
        try await expectSameAsWalk(archive)
    }

    @Test func xipEqualsTheWalk() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = (0..<12).map { ("f\($0)", testBytes([0, 1, 5_000, 65_536, 70_000, 200_000][$0 % 6], seed: UInt64($0), compressible: $0 % 3 != 0)) }
        let url = try makeXIP(pbzx(ContentsCheckTests.cpio(files, in: directory), blockSize: 65_536), in: directory)
        let opened = try XIPArchive(path: FilePath(url.path), signature: .none)
        let archive = LocatedArchive.xip(opened)
        defer { archive.close() }
        let walked = try await archive.walk()
        #expect(walked.order.count == 12)
        let all = try await archive.read(at: walked.order).recorder
        for location in walked.order {
            #expect(all.bytes[location] == walked.bytes[location] && all.checks[location] == walked.checks[location])
        }
        // A late small file decodes the blocks holding it only.
        let late = try #require(walked.order.last { $0.dataSize == 5_000 })
        let counter = ContentReadCounter()
        try await archive.read(at: [late], counter: counter)
        #expect(counter.blocksTaken.load(ordering: .relaxed) <= 2)
    }

    @Test(.enabled(if: ContentsCheckTests.hasXZ, "needs Homebrew's xz"))
    func xipBlockChecksFollowTheBlocksGiven() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let files = [("a", testBytes(150_000, seed: 3, compressible: true)), ("b", testBytes(10, seed: 4, compressible: true))]
        let url = try makeXIP(ContentsCheckTests.pbzxWithXZ(ContentsCheckTests.cpio(files, in: directory), blockSize: 65_536, check: "crc64", in: directory), in: directory)
        let archive = try LocatedArchive.xip(XIPArchive(path: FilePath(url.path), signature: .none))
        defer { archive.close() }
        let walked = try await archive.walk()
        let read = try await archive.read(at: walked.order).recorder
        for location in walked.order {
            #expect(read.checks[location] == "checked" && read.bytes[location] == walked.bytes[location])
        }
        // A range inside a verified block: checked too, by walk and by location.
        let large = try #require(walked.order.first { $0.dataSize == 150_000 })
        let ranged = try await archive.read(at: [large], range: 70_000..<70_010).recorder
        let walkedRange = try await archive.walk(range: 70_000..<70_010)
        #expect(ranged.checks[large] == "checked" && walkedRange.checks[large] == "checked")
        #expect(ranged.bytes[large] == Array(walked.bytes[large]![70_000..<70_010]))
    }

    // MARK: Segments decoded

    /// A late small entry of a 16 KiB-segment (`aea`'s smallest) `.aea` decodes the segments holding it only: at most 2.
    @Test(.systemTools("aa"), arguments: ["none", "lzfse"])
    func lateEntriesDecodeOnlyTheirSegments(_ compression: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try SharedFixtures.keys.get()
        let url = try makeAEA(Self.aar("raw", in: directory), keys: keys, in: directory, compression: compression, blockSize: "16k")
        let opened = try AEAArchive(url: url, signingKey: keys.signingKey)
        defer { opened.close() }
        #expect(opened.segments.count > 30 && opened.rootHeader.segmentSize == 16_384)
        let archive = LocatedArchive.aea(opened)
        let walked = try await archive.walk()
        for location in walked.order where location.dataSize > 0 && location.dataSize < 16_384 {
            let counter = ContentReadCounter()
            let read = try await archive.read(at: [location], counter: counter).recorder
            #expect(read.bytes[location] == walked.bytes[location] && read.checks[location] == "checked")
            #expect(counter.blocksTaken.load(ordering: .relaxed) <= 2, "\(walked.paths[location] ?? "")")
        }
        // A large entry: its segments, and a run of adjacent entries shares the segment between them.
        let large = try #require(walked.order.first { $0.dataSize == 300_001 })
        let counter = ContentReadCounter()
        try await archive.read(at: [large], counter: counter)
        #expect(counter.blocksTaken.load(ordering: .relaxed) <= 300_001 / 16_384 + 2)
        let run = Array(walked.order.suffix(3))
        let shared = ContentReadCounter()
        try await archive.read(at: run, counter: shared)
        let first = run.first!, last = run.last!
        let span = (last.dataOffset + last.dataSize - 1) / 16_384 - first.dataOffset / 16_384 + 1
        #expect(shared.blocksTaken.load(ordering: .relaxed) == span)
        // A fresh archive decodes the first segment once to learn what the segments hold.
        let fresh = try AEAArchive(url: url, signingKey: keys.signingKey)
        defer { fresh.close() }
        let late = try #require(walked.order.last { $0.dataSize > 0 && $0.dataSize < 1_000 })
        let probe = ContentReadCounter()
        try await LocatedArchive.aea(fresh).read(at: [late], counter: probe)
        #expect(probe.blocksTaken.load(ordering: .relaxed) <= 3)
    }

    /// A walk stopped at its first entry decodes no segment past the window the decoding holds (decoders, extra buffers,
    /// and the consumer's): no decode starts after the stop, whatever was in flight finishes, and nothing more.
    @Test(.systemTools("aa")) func stoppedWalksDecodeAtMostTheirWindow() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try SharedFixtures.keys.get()
        let url = try makeAEA(Self.aar("raw", in: directory), keys: keys, in: directory, compression: "lzfse", blockSize: "16k")
        let opened = try AEAArchive(url: url, signingKey: keys.signingKey)
        defer { opened.close() }
        let decoders = 2, extra = 2
        #expect(opened.segments.count > 30)
        let counter = ContentReadCounter()
        var options = AEAReadOptions()
        options.decodeThreads = decoders
        options.extraBuffers = extra
        options.decodeCounter = counter
        let stopped = try await opened.readContents(
            options: options, counter: counter, selecting: { _, _ in .stopWalk }, range: nil, verifies: true,
            begin: { _ in .continue }, piece: { _ in .continue }, end: { _, _ in .continue }
        )
        #expect(stopped)
        let taken = counter.blocksTaken.load(ordering: .relaxed)
        let decoded = counter.segmentsDecoded.load(ordering: .relaxed)
        // The first header is in the first segment (or crosses into the second).
        #expect(taken >= 1 && taken <= 2 && decoded >= taken)
        #expect(decoded <= 2 + decoders + extra + 1, "\(decoded) segments decoded, \(taken) taken")
    }

    @Test(.systemTools("aa")) func pbzArchivesDecodeOnlyTheirBlocks() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try LocatedArchive.aar(AppleArchiveFile(path: FilePath(Self.aar("lzfse", block: "16k", in: directory).path)))
        defer { archive.close() }
        let walked = try await archive.walk()
        for location in walked.order where location.dataSize > 0 && location.dataSize < 16_384 {
            let counter = ContentReadCounter()
            let read = try await archive.read(at: [location], counter: counter).recorder
            #expect(read.bytes[location] == walked.bytes[location])
            #expect(counter.blocksTaken.load(ordering: .relaxed) <= 2)
        }
    }

    // MARK: Ranges

    /// Ranges starting and ending at every boundary of a multi-segment entry (segments of 16 KiB): the same bytes and
    /// check as the walk's with that range.
    @Test(.systemTools("aa")) func rangesAtEveryBoundary() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try SharedFixtures.keys.get()
        let url = try makeAEA(Self.aar("raw", in: directory), keys: keys, in: directory, compression: "lzfse", blockSize: "16k")
        let archive = try LocatedArchive.aea(AEAArchive(url: url, signingKey: keys.signingKey))
        defer { archive.close() }
        let walked = try await archive.walk()
        let entry = try #require(walked.order.first { $0.dataSize == 65_537 })
        // The entry's offsets where segments start, and its edges.
        let crossing = (16_384 - entry.dataOffset % 16_384) % 16_384
        let points = Set([0, 1, crossing - 1, crossing, crossing + 1, crossing + 16_384, 65_536, 65_537, 65_538].filter { $0 >= 0 }).sorted()
        for low in points {
            for high in points where high >= low {
                let range = low..<high
                let read = try await archive.read(at: [entry], range: range).recorder
                let expected = try await archive.walk(range: range)
                #expect(read.bytes[entry] == expected.bytes[entry], "\(range)")
                #expect(read.checks[entry] == expected.checks[entry], "\(range)")
                // Every byte given came from an authenticated segment: checked, whatever the range.
                #expect(read.checks[entry] == "checked", "\(range)")
            }
        }
    }

    // MARK: MACs

    /// A flipped byte in a segment holding the entry throws the MAC's failure; one in another segment doesn't matter.
    @Test(.systemTools("aa")) func flippedBytesMatterOnlyInTheSegmentsRead() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try SharedFixtures.keys.get()
        let url = try makeAEA(Self.aar("raw", in: directory), keys: keys, in: directory, compression: "lzfse", blockSize: "16k")
        let original = try AEAArchive(url: url, signingKey: keys.signingKey)
        let walked = try await LocatedArchive.aea(original).walk()
        let target = try #require(walked.order.last { $0.dataSize > 0 && $0.dataSize < 1_000 })
        let segment = try #require(original.segments.first { $0.rawOffset + $0.rawSize > target.dataOffset })
        // An entry wholly in earlier segments.
        let other = try #require(walked.order.first { $0.dataSize > 0 && $0.dataOffset + $0.dataSize <= segment.rawOffset })
        original.close()
        var bytes = try Array(Data(contentsOf: url))
        bytes[segment.fileOffset + segment.compressedSize / 2] ^= 0x40
        let flipped = directory.path("flipped.aea")
        try Data(bytes).write(to: flipped)
        let archive = try LocatedArchive.aea(AEAArchive(url: flipped, signingKey: keys.signingKey))
        defer { archive.close() }
        await #expect {
            _ = try await archive.read(at: [target])
        } throws: { error in
            if case .authenticationFailed = error as? AEAError { return true }
            return false
        }
        let read = try await archive.read(at: [other]).recorder
        #expect(read.bytes[other] == walked.bytes[other] && read.checks[other] == "checked")
    }

    // MARK: Stops and skips

    @Test(.systemTools("aa"), arguments: ["aea", "aar", "tar", "tgz"])
    func stopsAndSkips(_ format: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try SharedFixtures.keys.get()
        let archive: LocatedArchive = switch format {
        case "aea":
            try .aea(AEAArchive(
                url: makeAEA(Self.aar("raw", in: directory), keys: keys, in: directory, compression: "lzfse", blockSize: "16k"),
                signingKey: keys.signingKey
            ))
        case "aar": try .aar(AppleArchiveFile(path: FilePath(Self.aar("lzfse", block: "16k", in: directory).path)))
        case "tar": try .stream(StreamArchive(path: FilePath(Self.tar("", name: "t.tar", in: directory).path)))
        default: try .stream(StreamArchive(path: FilePath(Self.tar("z", name: "t.tgz", in: directory).path)))
        }
        defer { archive.close() }
        let walked = try await archive.walk()
        let files = walked.order
        // Skipping every other entry in `begin`: those end `.skipped` without bytes, the rest as the walk's.
        let skipping = LocatedRecorder()
        for location in files.enumerated().filter({ $0.offset.isMultiple(of: 2) }).map(\.element) { skipping.answers[location] = .skipEntry }
        let (skipped, stopped) = try await archive.read(at: files, recorder: skipping)
        #expect(!stopped)
        for (index, location) in files.enumerated() {
            if index.isMultiple(of: 2) {
                #expect(skipped.checks[location] == "skipped" && skipped.bytes[location] == [])
            } else {
                #expect(skipped.bytes[location] == walked.bytes[location] && skipped.checks[location] == walked.checks[location])
            }
        }
        // A stop in `begin` ends the read at once.
        let stopping = LocatedRecorder()
        stopping.answers[files[3]] = .stop
        let (early, stoppedEarly) = try await archive.read(at: files, recorder: stopping)
        #expect(stoppedEarly && early.order.count == 4 && early.checks.count == 3)
        // A stop in `piece`.
        let pieceStop = LocatedRecorder()
        pieceStop.stopAfterPieces = 1
        let (cut, cutStopped) = try await archive.read(at: files, recorder: pieceStop)
        #expect(cutStopped && cut.checks.isEmpty)
    }

    // MARK: Locations from elsewhere

    @Test(.systemTools("aa"), arguments: ["aea", "aar", "pbz", "tar", "tgz"])
    func locationsOutsideTheArchiveThrow(_ format: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try SharedFixtures.keys.get()
        let archive: LocatedArchive = switch format {
        case "aea":
            try .aea(AEAArchive(url: makeAEA(Self.aar("raw", in: directory), keys: keys, in: directory, blockSize: "16k"), signingKey: keys.signingKey))
        case "aar": try .aar(AppleArchiveFile(path: FilePath(Self.aar("raw", in: directory).path)))
        case "pbz": try .aar(AppleArchiveFile(path: FilePath(Self.aar("lzfse", in: directory).path)))
        case "tar": try .stream(StreamArchive(path: FilePath(Self.tar("", name: "t.tar", in: directory).path)))
        default: try .stream(StreamArchive(path: FilePath(Self.tar("z", name: "t.tgz", in: directory).path)))
        }
        defer { archive.close() }
        let bogus = [
            StreamEntryLocation(headerOffset: 1 << 40, dataOffset: 1 << 40, dataSize: 10),
            StreamEntryLocation(headerOffset: 3, dataOffset: -5, dataSize: 10),
            StreamEntryLocation(headerOffset: 3, dataOffset: 0, dataSize: Int.max),
            StreamEntryLocation(headerOffset: -1, dataOffset: Int.max - 1, dataSize: 2),
        ]
        for location in bogus {
            await #expect(throws: AEAError.self) { _ = try await archive.read(at: [location]) }
        }
        // Nothing asked: nothing read.
        let (none, stopped) = try await archive.read(at: [])
        #expect(none.order.isEmpty && !stopped)
    }

    // MARK: Review findings

    static func opened(_ format: String, in directory: TemporaryDirectory) throws -> LocatedArchive {
        let keys = try SharedFixtures.keys.get()
        return switch format {
        case "aea": try .aea(AEAArchive(url: makeAEA(Self.aar("raw", in: directory), keys: keys, in: directory, blockSize: "16k"), signingKey: keys.signingKey))
        case "pbzaea":
            try .aea(AEAArchive(url: makeAEA(Self.aar("lzfse", in: directory), keys: keys, in: directory, compression: "none", blockSize: "100k"), signingKey: keys.signingKey))
        case "aar": try .aar(AppleArchiveFile(path: FilePath(Self.aar("raw", in: directory).path)))
        case "pbz": try .aar(AppleArchiveFile(path: FilePath(Self.aar("lzfse", block: "16k", in: directory).path)))
        case "tar": try .stream(StreamArchive(path: FilePath(Self.tar("", name: "t.tar", in: directory).path)))
        case "cpio": try .stream(StreamArchive(path: FilePath(Self.tar("", name: "t.cpio", format: ["--format", "newc"], in: directory).path)))
        default: try .stream(StreamArchive(path: FilePath(Self.tar("z", name: "t.tgz", in: directory).path)))
        }
    }

    /// Entries come in archive order, each distinct location once, whatever the order asked: out of order, repeated,
    /// with a range starting before the entry.
    @Test(.systemTools("aa"), arguments: ["aea", "pbzaea", "aar", "pbz", "tar", "cpio", "tgz"])
    func archiveOrderEachOnce(_ format: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try Self.opened(format, in: directory)
        defer { archive.close() }
        let walked = try await archive.walk()
        let files = walked.order
        let big = try #require(files.first { $0.dataSize == 300_001 })
        let small = try #require(files.first { $0.dataSize == 100 })
        let shuffled = files.reversed() + [big, big, small] + files
        let read = try await archive.read(at: Array(shuffled)).recorder
        #expect(read.order == files)
        for location in files {
            #expect(read.bytes[location] == walked.bytes[location] && read.checks[location] == walked.checks[location])
        }
        let twice = try await archive.read(at: [big, big]).recorder
        #expect(twice.order == [big] && twice.bytes[big] == walked.bytes[big])
        let ranged = try await archive.read(at: [big, small], range: -10..<3).recorder
        #expect(ranged.bytes[big] == Array(walked.bytes[big]!.prefix(3)) && ranged.bytes[small] == Array(walked.bytes[small]!.prefix(3)))
    }

    /// Unchecked formats: the same check as the walk's for ranges at every boundary (`.partialRange` iff decoding stopped
    /// before the entry's end).
    @Test(.systemTools("aa"), arguments: ["aar", "pbz", "tar", "tgz"])
    func uncheckedRangesAgreeWithTheWalk(_ format: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try Self.opened(format, in: directory)
        defer { archive.close() }
        let walked = try await archive.walk()
        for entry in walked.order where [100, 65_537].contains(entry.dataSize) {
            let size = entry.dataSize
            let points = Set([0, 1, size / 2, size - 1, size, size + 1, 16_384, 65_536]).filter { $0 <= size + 1 }.sorted()
            for low in points {
                for high in points where high >= low {
                    let read = try await archive.read(at: [entry], range: low..<high).recorder
                    let expected = try await archive.walk(range: low..<high)
                    #expect(read.bytes[entry] == expected.bytes[entry], "\(format) \(size) \(low)..<\(high)")
                    #expect(read.checks[entry] == expected.checks[entry], "\(format) \(size) \(low)..<\(high)")
                }
            }
        }
    }

    /// Directories and links read by their locations end `.noContents`, as the walk gives them.
    @Test(.systemTools("aa"), arguments: ["aea", "pbzaea", "aar", "pbz", "tar", "tgz"])
    func entriesWithoutDataEndNoContents(_ format: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try Self.opened(format, in: directory)
        defer { archive.close() }
        let others = LocatedRecorder()
        var kinds: [StreamEntryLocation: StreamEntryKind] = [:]
        let walk: (StreamEntryHeader, RawSpan) -> EntryDecision = { header, _ in
            guard header.kind == .directory || header.kind == .symbolicLink else { return .skip }
            kinds[header.location] = header.kind
            return .read
        }
        switch archive {
        case let .aea(a): _ = try await a.readContents(selecting: walk, begin: others.begin, piece: others.piece, end: others.end)
        case let .aar(a): _ = try await a.readContents(selecting: walk, begin: others.begin, piece: others.piece, end: others.end)
        case let .stream(a): _ = try await a.readContents(selecting: walk, begin: others.begin, piece: others.piece, end: others.end)
        case let .xip(a): _ = try await a.readContents(selecting: walk, begin: others.begin, piece: others.piece, end: others.end)
        }
        #expect(kinds.values.contains(.directory) && kinds.values.contains(.symbolicLink))
        let read = try await archive.read(at: Array(kinds.keys)).recorder
        #expect(read.order.count == kinds.count)
        for location in kinds.keys {
            #expect(read.checks[location] == "noContents" && read.bytes[location] == [], "\(kinds[location]!)")
        }
    }

    /// A real header offset with another entry's data, or data over a header: refused on every path.
    @Test(.systemTools("aa"), arguments: ["aea", "pbzaea", "aar", "pbz", "tar", "tgz"])
    func locationsNotTheHeadersThrow(_ format: String) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try Self.opened(format, in: directory)
        defer { archive.close() }
        let walked = try await archive.walk()
        let files = walked.order
        let big = try #require(files.first { $0.dataSize == 300_001 })
        let small = try #require(files.first { $0.dataSize == 100 })
        let bogus = [
            StreamEntryLocation(headerOffset: small.headerOffset, dataOffset: big.dataOffset, dataSize: big.dataSize),
            StreamEntryLocation(headerOffset: small.headerOffset, dataOffset: small.dataOffset, dataSize: 99),
            // Data over the header itself.
            StreamEntryLocation(headerOffset: small.headerOffset, dataOffset: small.headerOffset + 1, dataSize: 50),
            // A header offset inside another entry's data.
            StreamEntryLocation(headerOffset: big.dataOffset + 1_000, dataOffset: big.dataOffset + 2_000, dataSize: 10),
        ]
        for location in bogus {
            await #expect(throws: AEAError.self, "\(location)") { _ = try await archive.read(at: [location]) }
        }
    }

    /// A newc cpio hard link's name whose data its last name carries has no location of its own: refused, clearly.
    @Test func heldCpioNamesAreRefused() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = try Self.opened("cpio", in: directory)
        defer { archive.close() }
        await #expect {
            _ = try await archive.read(at: [StreamEntryLocation(headerOffset: -1, dataOffset: -1, dataSize: 0)])
        } throws: { error in
            guard case let .invalidArchive(why) = error as? AEAError else { return false }
            return why.contains("cpio hard link")
        }
    }

    /// A pbz stream of a million 1-byte blocks: nothing asked reads nothing, and a location is checked before the
    /// table, which is read only as far as it needs.
    @Test func hostilePBZTablesCostOnlyWhatsNeeded() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        var bytes = Array("pbz".utf8) + [0x66] + Array(repeating: 0, count: 7) + [0x01]
        for _ in 0..<1_000_000 {
            bytes.append(1, as: Byte8.self, .bigEndian)
            bytes.append(1, as: Byte8.self, .bigEndian)
            bytes.append(0x41)
        }
        let url = directory.path("tiny.aar")
        try Data(bytes).write(to: url)
        let archive = try LocatedArchive.aar(AppleArchiveFile(path: FilePath(url.path)))
        defer { archive.close() }
        let (none, stopped) = try await archive.read(at: [])
        #expect(none.order.isEmpty && !stopped)
        // Validated before the table: thrown without reading it.
        await #expect(throws: AEAError.self) {
            _ = try await archive.read(at: [StreamEntryLocation(headerOffset: 10, dataOffset: 5, dataSize: 1)])
        }
        // An early location reads the first blocks only; the bytes there aren't an entry's header.
        await #expect(throws: AEAError.self) {
            _ = try await archive.read(at: [StreamEntryLocation(headerOffset: 0, dataOffset: 100, dataSize: 1)])
        }
    }

    /// XAR: an index that isn't a member's throws, never traps.
    @Test(.systemTools("xar")) func xarIndicesOutOfRangeThrow() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let file = directory.path("tree.xar")
        _ = try ExternalTool.run("/usr/bin/xar", ["-c", "-f", file.path, "tree"], in: Self.fixture.get().deletingLastPathComponent())
        let archive = try XARArchive(path: FilePath(file.path))
        defer { archive.close() }
        for index in [-1, archive.entries.count, Int.max] {
            #expect(throws: XARError.self) {
                _ = try archive.readContents(at: [index], begin: { _ in .continue }, piece: { _ in .continue }, end: { _, _ in .continue })
            }
        }
    }

    // MARK: Xcode

    static let xcode = ["Xcode_27.3.aea", "Xcode_27.3_Release_Candidate.aea", "Xcode_27.3_beta_2.aea"]
        .map { XcodeConformanceTests.scratch.appending(path: $0) }
        .first { XcodeConformanceTests.exists($0) }

    /// The archive layer's case: walk to `MacOSX.sdk/SDKSettings.json` (stopped there), then read it back by its
    /// location as the link `MacOSX27.3.sdk` would. The user's archive, read only.
    @Test(.enabled(if: XcodeConformanceTests.isEnabled, "set NATIVEAEA_CONFORMANCE=1: local and opt-in"),
          .enabled(if: xcode != nil, "no Xcode .aea in ~/Scratch"))
    func xcodeSDKSettingsByLocation() async throws {
        let opened = try AEAArchive(url: #require(Self.xcode))
        defer { opened.close() }
        let suffix = "/MacOSX.sdk/SDKSettings.json"
        var found: StreamEntryLocation?
        var walked: [UInt8] = []
        _ = try await opened.readContents(selecting: { header, names in
            if found != nil { return .stopWalk }
            let path = String(decoding: names.extracting(header.path).withUnsafeBytes { unsafe Array($0) }, as: UTF8.self) // safe: during the call
            guard header.kind == .file, path.hasSuffix(suffix) else { return .skip }
            found = header.location
            return .read
        }, begin: { _ in .continue }, piece: { span in
            walked += span.withUnsafeBytes { unsafe Array($0) } // safe: during the call
            return .continue
        }, end: { _, _ in .continue })
        let location = try #require(found)
        let counter = ContentReadCounter()
        let recorder = LocatedRecorder()
        _ = try await opened.readContents(
            at: [location], options: .init(), counter: counter, range: nil, verifies: true,
            begin: recorder.begin, piece: recorder.piece, end: recorder.end
        )
        #expect(recorder.bytes[location] == walked && recorder.checks[location] == "checked")
        #expect(counter.blocksTaken.load(ordering: .relaxed) <= 2)
    }
}
