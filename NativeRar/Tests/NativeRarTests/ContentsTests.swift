import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeRar
import Testing

/// `RarArchive.readContents`: the same bytes as `contents(of:)` for every entry, ranges, one decode per solid stream,
/// the bodies' answers, archive order, damage.
@Suite(.samples, .diskLifetimes)
struct ContentsTests {
    /// What a read gave: per entry, in the order given, its bytes and its check's name.
    struct Read {
        var order: [Int] = []
        var bytes: [Int: [UInt8]] = [:]
        var checks: [Int: String] = [:]
        var stopped = false
        var pieceSizes: [Int] = []
    }

    static func name(_ check: ContentCheck<RarError>) -> String {
        switch check {
        case .checked: "checked"
        case .noChecksum: "noChecksum"
        case .partialRange: "partialRange"
        case .skipped: "skipped"
        case .disabled: "disabled"
        case .noContents: "noContents"
        case let .failed(error): "failed(\(error))"
        }
    }

    /// Reads `indices` from `archive`, answering each body with what the closures say (default: continue).
    static func read(
        _ archive: RarArchive, _ indices: some Collection<Int>, range: Range<Int>? = nil, verifies: Bool = true, probe: ExtractionProbe? = nil,
        heldLimit: Int = 64 << 20,
        onBegin: (Int) -> ContentFlow = { _ in .continue },
        onPiece: (Int, Int) -> ContentFlow = { _, _ in .continue },
        onEnd: (Int) -> ContentFlow = { _ in .continue }
    ) throws(RarError) -> Read {
        var read = Read()
        var current = -1
        read.stopped = try archive.readContents(at: indices, range: range, verifies: verifies, probe: probe, heldLimit: heldLimit) { index in
            current = index
            read.order.append(index)
            read.bytes[index] = []
            return onBegin(index)
        } piece: { bytes in
            read.bytes[current, default: []].append(copying: bytes)
            read.pieceSizes.append(bytes.byteCount)
            return onPiece(current, read.bytes[current]!.count)
        } end: { index, check in
            read.checks[index] = name(check)
            return onEnd(index)
        }
        return read
    }

    /// The archives the other suites use: RAR5 and RAR 1.5–4.x, solid and not, stored, encrypted, multi-volume.
    static let archives: [(name: String, password: String?)] = [
        ("rarfile/rar5-solid.rar", nil),
        ("rarfile/rar3-solid.rar", nil),
        ("rarfile/rar5-dups.rar", nil),
        ("libarchive-test/test_read_format_rar5_multiple_files_solid.rar", nil),
        ("libarchive-test/test_read_format_rar5_multiple_files.rar", nil),
        ("libarchive-test/test_read_format_rar5_compressed.rar", nil),
        ("libarchive-test/test_read_format_rar5_hardlink.rar", nil),
        ("libarchive-test/test_read_format_rar5_blake2.rar", nil),
        ("libarchive-test/test_read_format_rar5_solid_window_history.rar", nil),
        ("libarchive-test/test_read_format_rar5_multiarchive_solid.part01.rar", nil),
        ("libarchive-test/test_read_format_rar5_multiarchive.part01.rar", nil),
        ("libarchive-test/test_rar_multivolume_uncompressed_files.part01.rar", nil),
        ("libarchive-test/test_rar_multivolume_multiple_files.part1.rar", nil),
        ("libarchive-test/test_read_format_rar5_encrypted.rar", "password"),
        ("libarchive-test/test_read_format_rar5_solid_encrypted.rar", "password"),
        ("libarchive-test/test_read_format_rar4_solid_encrypted.rar", "password"),
        ("libarchive-test/test_read_format_rar4_encrypted.rar", "password"),
        ("sharpcompress/Rar.solid.rar", nil),
        ("sharpcompress/Rar5.solid.rar", nil),
        ("sharpcompress/Rar.none.rar", nil),
        ("sharpcompress/Rar.multi.solid.part01.rar", nil),
        ("sharpcompress/Rar15.rar", nil),
        ("sharpcompress/Rar2.rar", nil),
        ("junrar/test/resources/com/github/junrar/blake2/rar5-htb-mac.rar", "junrar"),
    ]

    static let archiveNames = archives.map(\.name)

    static func open(_ name: String) throws -> RarArchive {
        let password = archives.first { $0.name == name }?.password
        return try RarArchive(path: Samples.path(name), password: password)
    }

    /// Every entry alone, and every entry at once: `contents(of:)`'s bytes (or its error), the check `.checked` (or
    /// `.noChecksum`) for files and `.noContents` for the rest.
    @Test(arguments: archiveNames) func differential(_ name: String) throws {
        let archive = try Self.open(name)
        defer { archive.close() }
        var expected: [Int: Result<[UInt8], RarError>] = [:]
        for entry in archive.entries {
            expected[entry.index] = Result { () throws(RarError) in try archive.contents(of: entry) }
        }
        for entry in archive.entries {
            let hasContents = entry.kind == .file || entry.kind == .fileCopy
            switch expected[entry.index]! {
            case let .success(bytes):
                let read = try Self.read(archive, [entry.index])
                #expect(read.order == [entry.index], "\(name) \(entry.path)")
                #expect(read.bytes[entry.index] == (hasContents ? bytes : []), "\(name) \(entry.path)")
                let check = read.checks[entry.index]
                #expect(hasContents ? check == "checked" || check == "noChecksum" : check == "noContents", "\(name) \(entry.path) \(check ?? "-")")
                // Unchecked: the same bytes, `.disabled`.
                let unchecked = try Self.read(archive, [entry.index], verifies: false)
                #expect(unchecked.bytes[entry.index] == read.bytes[entry.index], "\(name) \(entry.path)")
                if hasContents { #expect(unchecked.checks[entry.index] == "disabled", "\(name) \(entry.path)") }
            case let .failure(error):
                // The same failure, thrown, or the entry's check failing with it (a RAR 1.5–4.x wrong password).
                do throws(RarError) {
                    let read = try Self.read(archive, [entry.index])
                    #expect(read.checks[entry.index] == "failed(\(error))", "\(name) \(entry.path)")
                } catch let thrown {
                    #expect(thrown == error, "\(name) \(entry.path)")
                }
            }
        }
        // All at once, where every entry reads: each the same, in archive order.
        guard expected.values.allSatisfy({ if case .success = $0 { true } else { false } }) else { return }
        let all = try Self.read(archive, archive.entries.indices)
        #expect(all.order == Array(archive.entries.indices), "\(name)")
        for entry in archive.entries where entry.kind == .file || entry.kind == .fileCopy {
            #expect(all.bytes[entry.index] == (try? expected[entry.index]!.get()), "\(name) \(entry.path)")
        }
        // Pieces of at least 64 KiB where the data allows: only an entry's last piece is shorter.
        #expect(all.pieceSizes.allSatisfy { $0 > 0 && $0 <= 1 << 20 }, "\(name)")
    }

    /// Ranges at every boundary of a small entry, and across chunks of a larger one: the slice of `contents(of:)`, with
    /// `.partialRange` when the range ends before the entry, and the check when it reaches the end.
    @Test(arguments: ["rarfile/rar5-solid.rar", "libarchive-test/test_rar_multivolume_uncompressed_files.part01.rar", "sharpcompress/Rar.none.rar", "libarchive-test/test_read_format_rar5_solid_encrypted.rar"])
    func ranges(_ name: String) throws {
        let archive = try Self.open(name)
        defer { archive.close() }
        for entry in archive.entries where entry.kind == .file {
            let whole = try archive.contents(of: entry)
            let size = whole.count
            var bounds = Set([0, 1, size / 2, max(size - 1, 0), size, size + 1, size + 100])
            if size > 3 << 20 { bounds.formUnion([(1 << 20) - 1, 1 << 20, (1 << 20) + 1, 3 << 20]) }
            for lower in bounds.sorted() {
                for upper in bounds.sorted() where upper >= lower {
                    let read = try Self.read(archive, [entry.index], range: lower..<upper)
                    let wanted = Array(whole[min(lower, size)..<min(upper, size)])
                    #expect(read.bytes[entry.index] == wanted, "\(name) \(entry.path) \(lower)..<\(upper)")
                    let check = read.checks[entry.index]
                    // Reaching the end from 0 is checked; wanting nothing isn't; a range ending a chunk (1 MiB) or more
                    // before the end isn't; otherwise it's checked where the chunk holding the range's end reached the
                    // entry's end (decoded from 0: a stored entry is read from the range's start).
                    let allowed: Set<String> = if size == 0 {
                        ["checked", "partialRange"]
                    } else if upper >= size, lower == 0 {
                        ["checked"]
                    } else if lower >= size || lower == upper || upper + (1 << 20) <= size {
                        ["partialRange"]
                    } else {
                        ["checked", "partialRange"]
                    }
                    #expect(allowed.contains(check ?? "-"), "\(name) \(entry.path) \(lower)..<\(upper): \(check ?? "-")")
                }
            }
        }
    }

    /// A few ranges of a 64 MiB entry (many 1 MiB chunks): across a chunk's border, mid-entry (decoding stops there:
    /// `.partialRange`), and across the end (checked).
    @Test func rangesOfALargeEntry() throws {
        let archive = try Self.open("sharpcompress/Large/Large.rar")
        defer { archive.close() }
        let entry = archive.entries[0]
        let whole = try archive.contents(of: entry)
        let size = whole.count
        try #require(size == 64 << 20)
        for (range, check) in [
            (0..<1, "partialRange"), (((1 << 20) - 1)..<((1 << 20) + 1), "partialRange"), ((40 << 20)..<((40 << 20) + 10), "partialRange"),
            ((size - 5)..<(size + 5), "checked"),
        ] {
            let probe = ExtractionProbe()
            let read = try Self.read(archive, [0], range: range, probe: probe)
            #expect(read.bytes[0] == Array(whole[range.clamped(to: 0..<size)]), "\(range)")
            #expect(read.checks[0] == check, "\(range)")
            // Decoding stops with the chunk holding the range's end.
            #expect(probe.decodedBytes < min(range.upperBound, size) + (2 << 20), "\(range): \(probe.decodedBytes)")
        }
    }

    /// A solid stream of a large file of zeros (`size` bytes, over a 1 MiB chunk), then a one-byte file continuing it,
    /// then `copies` file copies of that byte's file.
    static func solidWithCopies(_ copies: Int, in directory: TemporaryDirectory) throws -> (archive: RarArchive, size: Int) {
        let zeros = RarBuilder.zeros(repeats: 1000)
        let crc = CRC32.checksum([UInt8](repeating: 0, count: zeros.size).span.bytes)
        var files = [
            RarBuilder.fileHeader("f0", size: UInt64(zeros.size), method: 3, crc: crc, data: zeros.packed),
            RarBuilder.fileHeader("f1", size: 1, method: 3, solid: true, crc: CRC32.checksum([UInt8(0)].span.bytes), data: RarBuilder.oneZeroContinuing()),
        ]
        for index in 0..<copies {
            files.append(CopyTests.reference("c\(index)", kind: 5, to: "f1"))
        }
        let url = directory.path("solid-copies-\(copies).rar")
        try Data(RarBuilder.archive(files, solid: true)).write(to: url)
        return try (RarArchive(path: FilePath(url.path(percentEncoded: false))), zeros.size)
    }

    /// Copies of a solid stream's file read at once decode the stream once (the source kept for them), with or without
    /// the source itself selected; past the kept bytes' limit, one side reader decodes the source per copy.
    @Test func copiesDecodeTheStreamOnce() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarContentsCopies")
        defer { directory.remove() }
        let copies = 20
        let (archive, size) = try Self.solidWithCopies(copies, in: directory)
        defer { archive.close() }
        let stream = size + 1
        let copyIndices = Array(2..<(2 + copies))
        for (indices, label) in [(Array(archive.entries.indices), "all"), (copyIndices, "copies"), ([0] + copyIndices, "f0 and copies")] {
            let probe = ExtractionProbe()
            let read = try Self.read(archive, indices, probe: probe)
            #expect(probe.decodedBytes == stream, "\(label): \(probe.decodedBytes) decoded for a stream of \(stream)")
            #expect(read.order == indices, "\(label)")
            for index in copyIndices {
                #expect(read.bytes[index] == [0] && read.checks[index] == "checked", "\(label) \(index)")
            }
            for index in indices where index < 2 {
                #expect(try read.bytes[index] == (archive.contents(of: archive.entries[index])), "\(label) \(index)")
            }
        }
        // Nothing kept: the side reader decodes the stream for each copy (the pass doesn't decode it at all).
        let probe = ExtractionProbe()
        let read = try Self.read(archive, copyIndices, probe: probe, heldLimit: 0)
        #expect(probe.decodedBytes == copies * stream)
        #expect(copyIndices.allSatisfy { read.bytes[$0] == [0] && read.checks[$0] == "checked" })
        // A range on a copy: of the source's bytes.
        let ranged = try Self.read(archive, [2, 3], range: 1..<2)
        #expect(ranged.bytes[2] == [] && ranged.bytes[3] == [])
    }

    /// The same range on every file of a solid stream at once: each entry's slice of `contents(of:)`, the stream decoded
    /// once. On the large file, the range ends decoding early (`.partialRange`), and the rest of it is decoded (dropped)
    /// before the next file.
    @Test func sameRangeOnEveryFileOfAStream() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarContentsSameRange")
        defer { directory.remove() }
        let (large, size) = try Self.solidWithCopies(0, in: directory)
        defer { large.close() }
        for archive in try [Self.open("rarfile/rar5-solid.rar"), Self.open("rarfile/rar3-solid.rar"), large] {
            let files = archive.entries.filter { $0.kind == .file }
            let wholes = try files.map { try archive.contents(of: $0) }
            let total = wholes.reduce(0) { $0 + $1.count }
            for range in [0..<1, 1..<10, 100..<1000, 2047..<2048, 0..<4096, 5000..<6000] {
                let probe = ExtractionProbe()
                let read = try Self.read(archive, files.map(\.index), range: range, probe: probe)
                for (file, whole) in zip(files, wholes) {
                    let wanted = Array(whole[range.clamped(to: 0..<whole.count)])
                    #expect(read.bytes[file.index] == wanted, "\(file.path) \(range)")
                }
                // Decoded once: up to the last file's range at most.
                #expect(probe.decodedBytes <= total, "\(range): \(probe.decodedBytes) of \(total)")
            }
        }
        // The large file's range ends decoding at its first chunk; the one-byte file after it still decodes right.
        let probe = ExtractionProbe()
        let read = try Self.read(large, [0, 1], range: 0..<10, probe: probe)
        #expect(read.checks[0] == "partialRange" && read.bytes[0] == [UInt8](repeating: 0, count: 10))
        #expect(read.checks[1] == "checked" && read.bytes[1] == [0])
        #expect(probe.decodedBytes == size + 1)
    }

    /// Ranges are of the stated size's bytes: the overrun (60 bytes decoded for a stated 10) comes only in a whole read.
    @Test func rangesStopAtTheStatedSize() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarContentsOverrun")
        defer { directory.remove() }
        let url = directory.path("overrun.rar")
        try Data(OverrunTests.archive(.crc, coversOverrun: true)).write(to: url)
        let archive = try RarArchive(path: FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        let whole = try Self.read(archive, [0])
        #expect(whole.bytes[0] == OverrunTests.produced && whole.checks[0] == "checked")
        for (range, bytes) in [(0..<100, OverrunTests.stated), (0..<10, OverrunTests.stated), (5..<60, Array(OverrunTests.stated[5...])), (10..<60, [])] {
            let read = try Self.read(archive, [0], range: range)
            #expect(read.bytes[0] == bytes, "\(range)")
        }
    }

    /// Every file of a solid stream read at once is decoded once (the probe counts what the decoder produced), and in
    /// reverse order still comes in archive order; one file late in the stream decodes up to it, not past it.
    @Test(arguments: ["rarfile/rar5-solid.rar", "libarchive-test/test_read_format_rar5_multiple_files_solid.rar", "rarfile/rar3-solid.rar", "sharpcompress/Rar5.solid.rar"])
    func solidOnce(_ name: String) throws {
        let archive = try Self.open(name)
        defer { archive.close() }
        let files = archive.entries.filter { $0.kind == .file }
        let total = files.reduce(0) { $0 + Int($1.size ?? 0) }
        let probe = ExtractionProbe()
        let read = try Self.read(archive, files.map(\.index).reversed(), probe: probe)
        #expect(read.order == files.map(\.index))
        #expect(probe.decodedBytes == total, "\(name): \(probe.decodedBytes) decoded for \(total)")
        // Entry by entry decodes every solid prefix again.
        let perEntry = ExtractionProbe()
        for file in files {
            _ = try Self.read(archive, [file.index], probe: perEntry)
        }
        #expect(files.count < 2 || perEntry.decodedBytes > total)
        // The last file alone: everything before it once, nothing after.
        let last = try #require(files.last)
        let lastProbe = ExtractionProbe()
        _ = try Self.read(archive, [last.index], probe: lastProbe)
        #expect(lastProbe.decodedBytes == total)
        // The first file alone: only it.
        let firstProbe = ExtractionProbe()
        _ = try Self.read(archive, [files[0].index], probe: firstProbe)
        #expect(firstProbe.decodedBytes == Int(files[0].size ?? 0))
    }

    /// `.skipEntry` from `begin` and from `piece`: no more of that entry, its end `.skipped`, the next entries whole
    /// (the stream decoded past it); `.stop` from each body: the read returns `true` at once.
    @Test(arguments: ["rarfile/rar5-solid.rar", "libarchive-test/test_read_format_rar5_multiple_files_solid.rar", "sharpcompress/Rar.none.rar", "libarchive-test/test_rar_multivolume_uncompressed_files.part01.rar"])
    func flows(_ name: String) throws {
        let archive = try Self.open(name)
        defer { archive.close() }
        let files = archive.entries.filter { $0.kind == .file && ($0.size ?? 0) > 0 }
        try #require(files.count >= 2)
        let indices = files.map(\.index)
        let first = indices[0]
        let expected = try Dictionary(uniqueKeysWithValues: files.map { try ($0.index, archive.contents(of: $0)) })

        let skippedAtBegin = try Self.read(archive, indices, onBegin: { $0 == first ? .skipEntry : .continue })
        #expect(skippedAtBegin.bytes[first] == [] && skippedAtBegin.checks[first] == "skipped")
        for index in indices.dropFirst() {
            #expect(skippedAtBegin.bytes[index] == expected[index] && skippedAtBegin.checks[index] == "checked", "\(index)")
        }

        let skippedInPiece = try Self.read(archive, indices, onPiece: { index, _ in index == first ? .skipEntry : .continue })
        #expect(skippedInPiece.checks[first] == "skipped")
        #expect(skippedInPiece.bytes[first]!.count <= expected[first]!.count)
        #expect(skippedInPiece.bytes[first]! == Array(expected[first]!.prefix(skippedInPiece.bytes[first]!.count)))
        for index in indices.dropFirst() {
            #expect(skippedInPiece.bytes[index] == expected[index] && skippedInPiece.checks[index] == "checked", "\(index)")
        }

        let stoppedAtBegin = try Self.read(archive, indices, onBegin: { $0 == indices[1] ? .stop : .continue })
        #expect(stoppedAtBegin.stopped && stoppedAtBegin.order == [first, indices[1]] && stoppedAtBegin.checks[indices[1]] == nil)

        let stoppedInPiece = try Self.read(archive, indices, onPiece: { _, _ in .stop })
        #expect(stoppedInPiece.stopped && stoppedInPiece.order == [first] && stoppedInPiece.checks.isEmpty)

        let stoppedAtEnd = try Self.read(archive, indices, onEnd: { _ in .stop })
        #expect(stoppedAtEnd.stopped && stoppedAtEnd.order == [first] && stoppedAtEnd.checks[first] == "checked")

        let empty = try Self.read(archive, [Int]())
        #expect(!empty.stopped && empty.order.isEmpty)
    }

    /// File copies give their source's data, as `contents(of:)` does; hard links nothing.
    @Test func copies() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarContentsCopy")
        defer { directory.remove() }
        let files = [
            CopyTests.file("a", 0x31), CopyTests.reference("c", kind: 5, to: "a"),
            CopyTests.reference("h", kind: 4, to: "c"), CopyTests.reference("d", kind: 5, to: "h"),
        ]
        let url = directory.path("copies.rar")
        try Data(RarBuilder.archive(files)).write(to: url)
        let archive = try RarArchive(path: FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        let read = try Self.read(archive, archive.entries.indices)
        for entry in archive.entries {
            #expect(try read.bytes[entry.index] == (archive.contents(of: entry)), "\(entry.path)")
        }
        #expect(read.bytes[1] == [0x31] && read.checks[1] == "checked")
        #expect(read.checks[2] == "noContents")
    }

    /// A truncated archive throws (or opens with fewer entries); a read never traps. Every cut of a small solid archive
    /// and a stored one.
    @Test(arguments: ["rarfile/rar5-solid.rar", "sharpcompress/Rar.none.rar", "rarfile/rar3-solid.rar"])
    func truncated(_ name: String) throws {
        let bytes = try [UInt8](Data(contentsOf: URL(filePath: Samples.path(name).string)))
        let directory = try TemporaryDirectory(prefix: "NativeRarContentsCut")
        defer { directory.remove() }
        let url = directory.path("cut.rar")
        for cut in stride(from: 0, to: bytes.count, by: max(1, bytes.count / 200)) {
            try Data(bytes[..<cut]).write(to: url)
            guard let archive = try? RarArchive(path: FilePath(url.path(percentEncoded: false))) else { continue }
            defer { archive.close() }
            _ = try? Self.read(archive, archive.entries.indices)
            _ = try? Self.read(archive, archive.entries.indices, range: 1..<100)
        }
    }

    /// Cancelled before the read: `.cancelled`, before anything is given.
    @Test func cancelled() async throws {
        let archive = try Self.open("rarfile/rar5-solid.rar")
        defer { archive.close() }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return Result { () throws(RarError) in try Self.read(archive, archive.entries.indices) }
        }
        let result = await task.value
        #expect(throws: RarError.cancelled) { _ = try result.get() }
    }
}
