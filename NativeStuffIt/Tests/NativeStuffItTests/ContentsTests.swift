import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeStuffIt
import Testing

/// What a contents read gave: each fork's begin, bytes, and end, in order.
struct ReadFork {
    var entry: Int
    var kind: StuffItFork.Kind
    var bytes: [UInt8] = []
    var check: ContentCheck<StuffItError>?
}

/// A read's forks and whether it stopped; `answers` picks a body's answer (`"begin"`, `"piece"`, `"end"`, the fork's
/// count so far).
struct ContentsRecorder {
    var forks: [ReadFork] = []
    var stopped = false
    var streams: [Int] = []

    static func read(
        _ archive: StuffItArchive, _ selection: [StuffItForkSelection], range: Range<Int>? = nil, verifies: Bool = true, password: String? = nil,
        answer: (String, Int) -> ContentFlow = { _, _ in .continue }
    ) throws(StuffItError) -> ContentsRecorder {
        var recorder = ContentsRecorder()
        recorder.stopped = try archive.readContents(
            of: selection, range: range, verifies: verifies, password: password,
            streamStarted: { recorder.streams.append($0) },
            begin: { entry, kind in
                recorder.forks.append(ReadFork(entry: entry, kind: kind))
                return answer("begin", recorder.forks.count)
            },
            piece: { piece in
                // Unsafe: the piece's bytes, copied. Safe: read during the call.
                piece.withUnsafeBytes { unsafe recorder.forks[recorder.forks.count - 1].bytes.append(contentsOf: $0) }
                return answer("piece", recorder.forks.count)
            },
            end: { entry, kind, check in
                #expect(recorder.forks.last?.entry == entry && recorder.forks.last?.kind == kind)
                recorder.forks[recorder.forks.count - 1].check = check
                return answer("end", recorder.forks.count)
            }
        )
        return recorder
    }
}

extension ContentCheck {
    var name: String {
        switch self {
        case .checked: "checked"
        case .noChecksum: "noChecksum"
        case .partialRange: "partialRange"
        case .skipped: "skipped"
        case .disabled: "disabled"
        case .noContents: "noContents"
        case .failed: "failed"
        }
    }
}

/// Every fork of an archive (folders' and missing resource forks too), in archive order.
func everyFork(of archive: StuffItArchive) -> [StuffItForkSelection] {
    archive.entries.indices.flatMap { [($0, StuffItFork.Kind.resource), ($0, .data)] }
}

/// Every fork read in one call (in reverse order) against `contents(of:fork:password:)`: the same bytes, checked (or,
/// for StuffIt X forks before their stream's end, unchecked), in data order; forks the whole-fork read refuses refused
/// or failed alone. Each StuffIt X stream decoded once.
func checkDifferential(_ archive: StuffItArchive, password: String? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    var expected: [Int: [UInt8]] = [:]
    var readable: [StuffItForkSelection] = []
    for entry in archive.entries {
        for kind in [StuffItFork.Kind.resource, .data] {
            let key = entry.index * 2 + (kind == .data ? 1 : 0)
            do {
                expected[key] = try await archive.contents(of: entry, fork: kind, password: password)
                readable.append((entry.index, kind))
            } catch {
                // Refused alone too: thrown, or a failed check.
                do {
                    let alone = try ContentsRecorder.read(archive, [(entry.index, kind)], password: password)
                    #expect(alone.forks.last?.check?.name == "failed", "\(entry.path) \(kind): \(error)", sourceLocation: sourceLocation)
                } catch {}
            }
        }
    }
    let recorder = try ContentsRecorder.read(archive, readable.reversed(), password: password)
    #expect(!recorder.stopped, sourceLocation: sourceLocation)
    #expect(recorder.forks.count == readable.count, sourceLocation: sourceLocation)
    for read in recorder.forks {
        let entry = archive.entries[read.entry]
        let fork = read.kind == .data ? entry.dataFork : entry.resourceFork
        #expect(read.bytes == expected[read.entry * 2 + (read.kind == .data ? 1 : 0)], "\(entry.path) \(read.kind)", sourceLocation: sourceLocation)
        let check = read.check?.name
        if entry.kind == .directory || fork == nil {
            #expect(check == "noContents", sourceLocation: sourceLocation)
        } else if archive.format == .stuffItX || fork?.method == .arsenic && fork?.size == 0 {
            #expect(check == "checked" || check == "noChecksum", "\(entry.path): \(String(describing: check))", sourceLocation: sourceLocation)
        } else {
            #expect(check == "checked", "\(entry.path) \(read.kind): \(String(describing: read.check))", sourceLocation: sourceLocation)
        }
    }
    // Data order: forks without bytes first, then by where their bytes are.
    let withBytes = recorder.forks.map { read -> Bool in
        let entry = archive.entries[read.entry]
        return ((read.kind == .data ? entry.dataFork : entry.resourceFork)?.size ?? 0) > 0
    }
    #expect(withBytes == withBytes.sorted { !$0 && $1 }, sourceLocation: sourceLocation)
    #expect(Set(recorder.streams).count == recorder.streams.count, "streams decoded more than once: \(recorder.streams)", sourceLocation: sourceLocation)
}

@Suite(.diskLifetimes)
struct ContentsTests {
    static let big = (0..<(3 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 9) }
    static let small = Array("0123456789".utf8)

    static var classic: [UInt8] {
        ClassicWriter.archive([
            ClassicWriter.file("both", data: Array("data".utf8), resource: Array(repeating: 0xAB, count: 300)), ClassicWriter.folder("Folder"),
            ClassicWriter.file("big", data: big), ClassicWriter.end, ClassicWriter.file("small", data: small), ClassicWriter.file("empty", data: []),
        ])
    }

    @Test func classicDifferential() async throws {
        try await withArchive(Self.classic) { try await checkDifferential($0) }
    }

    @Test func stuffIt5Differential() async throws {
        let bytes = StuffIt5Writer.archive([
            StuffIt5Writer.folder("F", [StuffIt5Writer.file("x", data: Array("embedded".utf8), resource: [1, 2, 3])]),
            StuffIt5Writer.file("y", data: Self.small),
        ])
        try await withArchive(bytes) { try await checkDifferential($0) }
    }

    /// One solid stream (a's data, a's resource fork, b's data): decoded once for every fork, in the stream's order.
    @Test func stuffItXStream() async throws {
        let bytes = StuffItXWriter.archive(StuffItXTests.objects, forks: StuffItXTests.forks, stream: StuffItXTests.stream)
        try await withArchive(bytes) { archive in
            try await checkDifferential(archive)
            let all = try ContentsRecorder.read(archive, everyFork(of: archive).reversed())
            #expect(all.streams == [0])
            let read = all.forks.filter { !$0.bytes.isEmpty }
            #expect(read.map { String(decoding: $0.bytes, as: UTF8.self) } == ["hello", "rsrc", "world"])
            // Only the stream's end is checked (its CRC-32).
            #expect(read.map { $0.check?.name } == ["noChecksum", "noChecksum", "checked"])
            // Stopped after the last selected fork: the first alone isn't checked.
            let first = try ContentsRecorder.read(archive, [(1, .data)])
            #expect(first.forks.map(\.bytes) == [Array("hello".utf8)] && first.forks.first?.check?.name == "noChecksum")
            // A wrong stream CRC fails the fork that ends it.
            let wrong = StuffItXWriter.archive(StuffItXTests.objects, forks: StuffItXTests.forks, stream: StuffItXTests.stream, crc: 0x1234_5678)
            try await withArchive(wrong) { archive in
                let read = try ContentsRecorder.read(archive, [(2, .data)])
                guard case .failed(.crcMismatch("b", 0x1234_5678, _)) = read.forks.first?.check else {
                    Issue.record("\(String(describing: read.forks.first?.check))")
                    return
                }
            }
        }
    }

    /// Two files naming one fork: both get its bytes (a second pass).
    @Test func stuffItXCopies() async throws {
        let objects = [StuffItXWriter.Object(id: 1, parent: 0, name: "one"), StuffItXWriter.Object(id: 2, parent: 0, name: "two")]
        let forks = [StuffItXWriter.Fork(object: 1, index: 0, length: 4), StuffItXWriter.Fork(object: 2, index: 0, length: 4)]
        try await withArchive(StuffItXWriter.archive(objects, forks: forks, stream: Array("same".utf8))) { archive in
            let read = try ContentsRecorder.read(archive, [(0, .data), (1, .data), (0, .data)])
            #expect(read.forks.map(\.entry) == [0, 1])
            #expect(read.forks.allSatisfy { $0.bytes == Array("same".utf8) && $0.check?.name == "checked" })
        }
    }

    /// Ranges at every boundary of a small stored fork, and a few on a fork of several pieces: the bytes in the range;
    /// checked only when read from the start to the end (a stored fork is read from the range's start).
    @Test func ranges() async throws {
        try await withArchive(Self.classic) { archive in
            let small = 3, big = 2
            let count = Self.small.count
            for lower in 0...(count + 1) {
                for upper in lower...(count + 2) {
                    let read = try ContentsRecorder.read(archive, [(small, .data)], range: lower..<upper)
                    let clamped = min(lower, count)..<min(upper, count)
                    #expect(read.forks.first?.bytes == Array(Self.small[clamped]), "\(lower)..<\(upper)")
                    // Read from the start: checked once its last buffer reaches the fork's end (all of a small one), as `ContentWindow` says.
                    let check = lower == 0 && upper > 0 ? "checked" : "partialRange"
                    #expect(read.forks.first?.check?.name == check, "\(lower)..<\(upper)")
                }
            }
            let size = Self.big.count
            for range in [0..<1, ((1 << 20) - 1)..<((1 << 20) + 1), (size - 1)..<size, 5..<(size + 10), 0..<size] {
                let read = try ContentsRecorder.read(archive, [(big, .data)], range: range)
                #expect(read.forks.first?.bytes == Array(Self.big[range.clamped(to: 0..<size)]), "\(range)")
            }
            // Unverified: disabled.
            let unverified = try ContentsRecorder.read(archive, [(small, .data)], verifies: false)
            #expect(unverified.forks.first?.check?.name == "disabled")
        }
    }

    /// `.skipEntry` and `.stop` from each body; a reversed selection still in archive order.
    @Test func answers() async throws {
        try await withArchive(Self.classic) { archive in
            let selection: [StuffItForkSelection] = [(3, .data), (2, .data), (0, .data), (0, .resource)]
            let all = try ContentsRecorder.read(archive, selection)
            #expect(all.forks.map(\.entry) == [0, 0, 2, 3] && all.forks.map(\.kind) == [.resource, .data, .data, .data])
            for body in ["begin", "piece"] {
                let skipped = try ContentsRecorder.read(archive, selection) { name, index in name == body && index == 3 ? .skipEntry : .continue }
                #expect(!skipped.stopped)
                #expect(skipped.forks.map { $0.check?.name } == ["checked", "checked", "skipped", "checked"], "\(body)")
                #expect(skipped.forks[2].bytes.count == (body == "begin" ? 0 : ForkReaderSize.piece))
            }
            for body in ["begin", "piece", "end"] {
                let stopped = try ContentsRecorder.read(archive, selection) { name, index in name == body && index == 3 ? .stop : .continue }
                #expect(stopped.stopped)
                #expect(stopped.forks.count == 3, "\(body)")
                #expect(stopped.forks[2].check == nil || body == "end")
            }
        }
    }

    /// Encrypted classic forks: read with the password; a wrong or missing one refused before the fork's start.
    @Test func encrypted() async throws {
        let plain = (0..<((1 << 20) + 5)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) }
        try await ClassicEncryptionTests.withEncrypted(plain, padding: 3) { archive in
            let read = try ContentsRecorder.read(archive, [(0, .data)], password: ClassicEncryptionTests.password)
            #expect(read.forks.first?.bytes == plain && read.forks.first?.check?.name == "checked")
            let ranged = try ContentsRecorder.read(archive, [(0, .data)], range: 10..<20, password: ClassicEncryptionTests.password)
            #expect(ranged.forks.first?.bytes == Array(plain[10..<20]))
            for (password, expected) in [("wrong", StuffItError.incorrectPassword("secret.txt")), (nil, .passwordRequired("secret.txt"))] {
                var begun = false
                #expect(throws: expected) {
                    _ = try archive.readContents(
                        of: [(0, .data)], password: password, begin: { _, _ in begun = true
                            return .continue
                        }, piece: { _ in .continue }, end: { _, _, _ in .continue }
                    )
                }
                #expect(!begun)
            }
        }
    }

    /// Damaged input, cut at every byte and with every byte flipped (a classic archive, a stored StuffIt X one, a
    /// Deflate-coded one): each fork read alone gives what `contents(of:fork:)` gives, the same bytes or the same error
    /// (thrown, or its check's failure); never a trap.
    @Test func damage() async throws {
        let classic = ClassicWriter.archive([ClassicWriter.file("a", data: Self.small, resource: [1, 2]), ClassicWriter.file("b", data: [3])])
        let solid = StuffItXWriter.archive(StuffItXTests.objects, forks: StuffItXTests.forks, stream: StuffItXTests.stream)
        let deflate = StuffItXWriter.archive(
            StuffItXTests.objects, forks: StuffItXTests.forks, stream: StuffItXTests.stream, coded: (3, StuffItXWriter.deflateCoded(StuffItXTests.stream))
        )
        var compared = 0
        for bytes in [classic, solid, deflate] {
            var damaged: [[UInt8]] = (0..<bytes.count).map { Array(bytes[..<$0]) }
            for index in bytes.indices {
                var flipped = bytes
                flipped[index] ^= 0xFF
                damaged.append(flipped)
            }
            for archiveBytes in damaged {
                try? await withArchive(archiveBytes) { archive in
                    compared += try await Self.compareAlone(archive)
                }
            }
        }
        // 527 forks compared when written (cuts that still open, flips the headers accept).
        #expect(compared > 400)
        // A stored CRC that isn't the bytes'.
        var item = ClassicWriter.file("bad", data: Self.small)
        item.dataCRC = 0x1234
        try await withArchive(ClassicWriter.archive([item])) { archive in
            let read = try ContentsRecorder.read(archive, [(0, .data)])
            guard case .failed(.crcMismatch("bad", 0x1234, _)) = read.forks.first?.check else {
                Issue.record("\(String(describing: read.forks.first?.check))")
                return
            }
        }
    }

    /// Each fork of `archive` read alone against `contents(of:fork:)`. Returns the forks compared.
    static func compareAlone(_ archive: StuffItArchive) async throws -> Int {
        var compared = 0
        for entry in archive.entries where entry.kind != .directory {
            for kind in [StuffItFork.Kind.resource, .data] where (kind == .data ? entry.dataFork : entry.resourceFork) != nil {
                compared += 1
                let expected: Result<[UInt8], StuffItError>
                do { expected = try await .success(archive.contents(of: entry, fork: kind)) } catch { expected = .failure(error) }
                let read: Result<ReadFork, StuffItError>
                do {
                    let recorder = try ContentsRecorder.read(archive, [(entry.index, kind)])
                    read = try .success(#require(recorder.forks.first))
                } catch let error as StuffItError {
                    read = .failure(error)
                }
                switch (expected, read) {
                case let (.success(bytes), .success(fork)):
                    #expect(fork.bytes == bytes && ["checked", "noChecksum"].contains(fork.check?.name), "\(entry.path) \(kind)")
                case let (.failure(error), .failure(thrown)):
                    #expect(thrown == error, "\(entry.path) \(kind)")
                case let (.failure(error), .success(fork)):
                    guard case let .failed(failure) = fork.check else {
                        Issue.record("\(entry.path) \(kind): \(error), read \(String(describing: fork.check))")
                        continue
                    }
                    #expect(failure == error, "\(entry.path) \(kind)")
                case let (.success, .failure(thrown)):
                    Issue.record("\(entry.path) \(kind): read threw \(thrown)")
                }
            }
        }
        return compared
    }

    /// StuffIt X's coded streams (Deflate, obscured) in blocks of every small size (units across blocks: the straddle
    /// path) and a large one: extraction and the contents read give every fork's bytes.
    @Test(arguments: [1, 2, 3, 5, 7, 64])
    func stuffItXCodedBlocks(blockSize: Int) async throws {
        let codings: [(UInt64, [UInt8])] = [
            (3, StuffItXWriter.deflateCoded(StuffItXTests.stream)), (5, StuffItXWriter.obscuredCoded(StuffItXTests.stream, key: 0xA7)),
        ]
        for coded in codings {
            let bytes = StuffItXWriter.archive(StuffItXTests.objects, forks: StuffItXTests.forks, stream: StuffItXTests.stream, coded: coded, blockSize: blockSize)
            let directory = try TemporaryDirectory()
            let out = directory.url.appending(path: "out")
            try await withArchive(bytes) { archive in
                let read = try ContentsRecorder.read(archive, everyFork(of: archive))
                #expect(read.streams == [0])
                let given = read.forks.filter { !$0.bytes.isEmpty }
                #expect(given.map { String(decoding: $0.bytes, as: UTF8.self) } == ["hello", "rsrc", "world"], "\(coded.0) \(blockSize)")
                #expect(given.map { $0.check?.name } == ["noChecksum", "noChecksum", "checked"], "\(coded.0) \(blockSize)")
                let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)))
                #expect(summary.failures.isEmpty)
            }
            let tree = try readTree(out, including: [.contents, .attributes])
            #expect(tree["F/a"]?.contents == Array("hello".utf8) && tree["b"]?.contents == Array("world".utf8), "\(coded.0) \(blockSize)")
            #expect(tree["F/a"]?.attributes?["com.apple.ResourceFork"] == TestDisk.current.kept(Array("rsrc".utf8), .extendedAttributes), "\(coded.0) \(blockSize)")
        }
    }

    /// Ranges on every fork of a StuffIt X stream at once, at every boundary: each fork's bytes in the range; an empty
    /// range's fork isn't decoded (`.partialRange`).
    @Test func stuffItXRanges() async throws {
        let bytes = StuffItXWriter.archive(StuffItXTests.objects, forks: StuffItXTests.forks, stream: StuffItXTests.stream)
        let forks = [Array("hello".utf8), Array("rsrc".utf8), Array("world".utf8)]
        try await withArchive(bytes) { archive in
            for lower in 0...6 {
                for upper in lower...7 {
                    let read = try ContentsRecorder.read(archive, [(2, .data), (1, .resource), (1, .data)], range: lower..<upper)
                    #expect(read.forks.map(\.entry) == [1, 1, 2] && read.forks.map(\.kind) == [.data, .resource, .data])
                    #expect(read.streams.count <= 1)
                    for (fork, whole) in zip(read.forks, forks) {
                        let clamped = min(lower, whole.count)..<min(upper, whole.count)
                        #expect(fork.bytes == Array(whole[clamped]), "\(lower)..<\(upper)")
                        if clamped.isEmpty { #expect(fork.check?.name == "partialRange", "\(lower)..<\(upper)") }
                    }
                }
            }
        }
    }
}

/// The reader's piece size, as tests see it.
enum ForkReaderSize {
    static let piece = 1 << 20
}

/// The samples: every fork of each against the whole-fork read, encrypted ones with their passwords.
@Suite(.diskLifetimes, .enabled(if: StuffItSamples.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
struct ContentsSampleTests {
    static let names = [
        "StuffIt-Go/SITv1-13.sit", "StuffIt-Go/v1-nocompression.sit", "StuffIt-Go/v1-fhf-faster.sit", "StuffIt-Go/v1-lzw-fast.sit",
        "StuffIt-Go/v1-huffman-optimal.sit", "StuffIt-Go/v1-lzw+h-better.sit", "StuffIt-Go/v5-comment.sit", "StuffIt-Go/v1.5-lzw-comment.sit",
        "archive.org-mg-icons/dilbert_icons.sit", "ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.sitx",
        "ssokolow-stuffit-test-files/testfile.stuffit651_dlx.mac9.sit",
    ]

    @Test(arguments: names) func differential(name: String) async throws {
        let archive = try StuffItArchive(path: StuffItSamples.path(name))
        defer { archive.close() }
        try await checkDifferential(archive)
    }

    @Test(arguments: [
        ("/XADMaster/1234567.sit.bin", "1234567"),
        ("/ssokolow-stuffit-test-files/testfile.stuffit45_dlx.mac9.password.sit.bin", "password"),
        ("/ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.password.sit", "password"),
        ("/kasper5/holy.sit", "holy"),
    ])
    func encrypted(name: String, password: String) async throws {
        let archive = try openSample(name)
        defer { archive.close() }
        try await checkDifferential(archive, password: password)
    }

    /// The solid sample's forks: every stream decoded once, and a late fork's read stops after it.
    @Test func solidStreams() throws {
        let archive = try StuffItArchive(path: StuffItSamples.path("archive.org-macgarden-sitx/iGlasses.sitx"))
        defer { archive.close() }
        let all = try ContentsRecorder.read(archive, everyFork(of: archive))
        #expect(Set(all.streams).count == all.streams.count && !all.streams.isEmpty)
        let ranged = try ContentsRecorder.read(archive, everyFork(of: archive), range: 100..<5000)
        #expect(zip(all.forks, ranged.forks).allSatisfy { Array($0.bytes.dropFirst(100).prefix(4900)) == $1.bytes })
    }
}

@Suite(.bulk, .diskLifetimes, .enabled(if: StuffItSamples.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
struct ContentsBulkTests {
    /// Every readable sample against the whole-fork read.
    @Test func everySample() async throws {
        for name in try StuffItSamples.readable() {
            guard let archive = try? StuffItArchive(path: StuffItSamples.path(name)) else { continue }
            defer { archive.close() }
            try await checkDifferential(archive, password: StuffItSamples.password(for: name))
        }
    }
}
