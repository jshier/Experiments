import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Native7z
import Testing

/// `readContents(at:range:verifies:begin:piece:end:)`: every entry against `contents(of:)`, ranges, the bodies'
/// answers, the order, and each folder decoded once.
@Suite(.diskLifetimes, .fixtures)
struct ContentsTests {
    /// What the bodies were given.
    struct Collected {
        var begun: [Int] = []
        var ended: [Int] = []
        var bytes: [Int: [UInt8]] = [:]
        var pieces: [Int: [Int]] = [:]
        var checks: [Int: String] = [:]
        var folders: [Int] = []
        var stopped = false
    }

    /// A check as text (`ContentCheck` isn't `Equatable`): `checked`, `failed(…)`, ….
    static func text(_ check: ContentCheck<SevenZipError>) -> String {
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

    /// Reads `indices`, collecting what the bodies get; `answer` decides each body's reply (begin and end with the
    /// entry's index, piece with the entry's index and the piece's number).
    static func collect(
        _ archive: SevenZipArchive, _ indices: [Int], range: Range<Int>? = nil, verifies: Bool = true,
        beginAnswer: (Int) -> ContentFlow = { _ in .continue },
        pieceAnswer: (Int, Int) -> ContentFlow = { _, _ in .continue },
        endAnswer: (Int) -> ContentFlow = { _ in .continue }
    ) throws(SevenZipError) -> Collected {
        var collected = Collected()
        var current = -1
        collected.stopped = try archive.readContents(
            at: indices, range: range, verifies: verifies,
            folderStarted: { collected.folders.append($0) },
            begin: { index in
                collected.begun.append(index)
                current = index
                return beginAnswer(index)
            },
            piece: { bytes in
                bytes.withUnsafeBytes { collected.bytes[current, default: []].append(contentsOf: $0) }
                collected.pieces[current, default: []].append(bytes.byteCount)
                return pieceAnswer(current, collected.pieces[current]!.count)
            },
            end: { index, check in
                collected.ended.append(index)
                collected.checks[index] = text(check)
                return endAnswer(index)
            }
        )
        return collected
    }

    static func hasData(_ entry: SevenZipEntry) -> Bool {
        entry.kind != .directory && !entry.isAnti && entry.size > 0
    }

    /// Every entry of every fixture, read in one call, against `contents(of:)` (solid and not, every coder, encrypted
    /// headers and data); entries in data order (7-Zip writes folders' substreams in archive order), pieces of a MiB.
    @Test(arguments: Fixtures.compared)
    func everyEntryMatchesContentsOf(name: String, password: String?) throws {
        let archive = try Fixtures.archive(name, password: password)
        let all = Array(archive.entries.indices)
        let collected = try Self.collect(archive, all)
        #expect(!collected.stopped)
        let expectedOrder = all.filter { !archive.entries[$0].hasDataForOrder } + all.filter { archive.entries[$0].hasDataForOrder }
        #expect(collected.begun == expectedOrder, "\(name): order")
        #expect(collected.ended == collected.begun, "\(name)")
        for entry in archive.entries {
            let check = collected.checks[entry.index]
            if entry.kind == .directory || entry.isAnti {
                #expect(check == "noContents", "\(name): \(entry.path)")
                #expect(collected.bytes[entry.index] == nil, "\(name): \(entry.path)")
                continue
            }
            let expected = try archive.contents(of: entry)
            #expect((collected.bytes[entry.index] ?? []) == expected, "\(name): \(entry.path)")
            #expect(check == (entry.crc == nil ? "noChecksum" : "checked"), "\(name): \(entry.path)")
            // Every piece but an entry's last is a whole buffer.
            #expect((collected.pieces[entry.index] ?? []).dropLast().allSatisfy { $0 == 1 << 20 }, "\(name): \(entry.path)")
        }
        // Each folder with a selected entry decoded once.
        #expect(collected.folders == Array(Set(collected.folders)).sorted(), "\(name)")
    }

    /// Checking off: complete entries end `.disabled`, their bytes the same.
    @Test
    func verificationOff() throws {
        let archive = try Fixtures.archive("lzma2")
        let collected = try Self.collect(archive, Array(archive.entries.indices), verifies: false)
        for entry in archive.entries where Self.hasData(entry) {
            #expect(collected.checks[entry.index] == "disabled", "\(entry.path)")
            #expect(try collected.bytes[entry.index] == (archive.contents(of: entry)), "\(entry.path)")
        }
    }

    /// Every entry of a solid folder, read together, decodes the folder once; a folder per file, each once.
    @Test(arguments: ["many", "lzma2", "lzma2-nonsolid", "solid-blocks", "many-nonsolid"])
    func eachFolderDecodedOnce(name: String) throws {
        let archive = try Fixtures.archive(name)
        let collected = try Self.collect(archive, Array(archive.entries.indices))
        #expect(collected.folders == Array(0..<archive.folderCount), "\(name)")
    }

    /// Indices in reverse order (and repeated) still come in data order, each once.
    @Test(arguments: ["lzma2", "solid-blocks", "many"])
    func reverseOrderComesInDataOrder(name: String) throws {
        let archive = try Fixtures.archive(name)
        let all = Array(archive.entries.indices)
        let forward = try Self.collect(archive, all)
        let backward = try Self.collect(archive, all.reversed() + all.prefix(3))
        #expect(backward.begun == forward.begun, "\(name)")
        #expect(backward.bytes == forward.bytes, "\(name)")
        #expect(backward.folders == forward.folders, "\(name)")
    }

    /// The expected bytes and check of `range` on an entry of `full`'s bytes: checked when the buffers decoded up to
    /// the range's end (a MiB each, from the entry's start) reach the entry's end.
    static func expectation(_ range: Range<Int>, full: [UInt8], hasCRC: Bool) -> (bytes: [UInt8], check: String) {
        let clamped = range.clamped(to: 0..<max(full.count, range.lowerBound))
        let bytes = Array(full[clamped.clamped(to: 0..<full.count)])
        let buffer = 1 << 20
        let reachesEnd = !clamped.isEmpty && (clamped.upperBound + buffer - 1) / buffer * buffer >= full.count
        return (bytes, reachesEnd || full.isEmpty ? (hasCRC ? "checked" : "noChecksum") : "partialRange")
    }

    /// Every range with bounds around 0, the middle, the size, and past it, on a small entry of a solid folder.
    @Test
    func rangesOnASmallEntry() throws {
        let archive = try Fixtures.archive("lzma2")
        let entry = try #require(archive.entries.filter { Self.hasData($0) && $0.size >= 16 && $0.size < 1 << 16 }.last)
        let full = try archive.contents(of: entry)
        let size = full.count, mid = size / 2
        let bounds = [0, 1, mid - 1, mid, mid + 1, size - 1, size, size + 1, size + 1000]
        for lower in bounds {
            for upper in bounds where upper >= lower {
                let collected = try Self.collect(archive, [entry.index], range: lower..<upper)
                let (bytes, check) = Self.expectation(lower..<upper, full: full, hasCRC: entry.crc != nil)
                #expect((collected.bytes[entry.index] ?? []) == bytes, "\(lower)..<\(upper)")
                #expect(collected.checks[entry.index] == check, "\(lower)..<\(upper)")
                #expect(collected.begun == [entry.index] && collected.ended == [entry.index], "\(lower)..<\(upper)")
            }
        }
    }

    /// Ranges on an entry of several buffers: across a buffer's boundary, its last bytes, all but its ends; and the same
    /// range on every entry of a folder at once.
    @Test
    func rangesOnALargeEntry() throws {
        let archive = try Fixtures.archive("lzma2")
        let entry = try #require(archive.entries.filter { Self.hasData($0) && $0.size > 1 << 20 }.max { $0.size < $1.size })
        let full = try archive.contents(of: entry)
        let size = full.count
        for range in [0..<1, (1 << 20) - 5..<(1 << 20) + 5, size - 10..<size, 100..<size - 100, 0..<size, (1 << 20)..<(2 << 20)] {
            let collected = try Self.collect(archive, [entry.index], range: range)
            let (bytes, check) = Self.expectation(range, full: full, hasCRC: entry.crc != nil)
            #expect(collected.bytes[entry.index] == bytes, "\(range)")
            #expect(collected.checks[entry.index] == check, "\(range)")
        }
        let all = Array(archive.entries.indices)
        let collected = try Self.collect(archive, all, range: 3..<40)
        for other in archive.entries where Self.hasData(other) {
            let (bytes, check) = try Self.expectation(3..<40, full: archive.contents(of: other), hasCRC: other.crc != nil)
            #expect(collected.bytes[other.index] ?? [] == bytes, "\(other.path)")
            #expect(collected.checks[other.index] == check, "\(other.path)")
        }
    }

    /// `.skipEntry` from `begin` and from `piece`: no more pieces for that entry, its end `.skipped`, and the entries
    /// after it read as before.
    @Test
    func skipEntryFromBeginAndPiece() throws {
        let archive = try Fixtures.archive("lzma2")
        let all = Array(archive.entries.indices)
        let reference = try Self.collect(archive, all)
        let files = reference.begun.filter { Self.hasData(archive.entries[$0]) }
        let large = try #require(files.first { archive.entries[$0].size > 1 << 20 })
        let skipped = try #require(files.first { $0 != large })
        let fromBegin = try Self.collect(archive, all, beginAnswer: { $0 == skipped ? .skipEntry : .continue })
        #expect(fromBegin.bytes[skipped] == nil)
        #expect(fromBegin.checks[skipped] == "skipped")
        #expect(fromBegin.begun == reference.begun && fromBegin.ended == reference.ended)
        for file in files where file != skipped {
            #expect(fromBegin.bytes[file] == reference.bytes[file], "\(archive.entries[file].path)")
            #expect(fromBegin.checks[file] == reference.checks[file], "\(archive.entries[file].path)")
        }
        let fromPiece = try Self.collect(archive, all, pieceAnswer: { index, _ in index == large ? .skipEntry : .continue })
        #expect(fromPiece.pieces[large] == [1 << 20])
        #expect(fromPiece.checks[large] == "skipped")
        for file in files where file != large {
            #expect(fromPiece.bytes[file] == reference.bytes[file], "\(archive.entries[file].path)")
        }
        // The last selected entry skipped from `begin`: its folder isn't decoded past the entry's start.
        let last = try #require(files.last)
        let alone = try Self.collect(archive, [last], beginAnswer: { _ in .skipEntry })
        #expect(alone.checks[last] == "skipped" && alone.bytes.isEmpty)
    }

    /// `.stop` from each body: the read returns `true` at once, nothing more given.
    @Test
    func stopFromEachBody() throws {
        let archive = try Fixtures.archive("lzma2")
        let all = Array(archive.entries.indices)
        let reference = try Self.collect(archive, all)
        let files = reference.begun.filter { Self.hasData(archive.entries[$0]) }
        let large = try #require(files.first { archive.entries[$0].size > 1 << 20 })
        let fromBegin = try Self.collect(archive, all, beginAnswer: { $0 == large ? .stop : .continue })
        #expect(fromBegin.stopped)
        #expect(fromBegin.begun.last == large && fromBegin.ended.last != large && fromBegin.bytes[large] == nil)
        let fromPiece = try Self.collect(archive, all, pieceAnswer: { index, _ in index == large ? .stop : .continue })
        #expect(fromPiece.stopped)
        #expect(fromPiece.pieces[large] == [1 << 20] && fromPiece.begun.last == large && fromPiece.ended.last != large)
        let fromEnd = try Self.collect(archive, all, endAnswer: { $0 == large ? .stop : .continue })
        #expect(fromEnd.stopped)
        #expect(fromEnd.ended.last == large && fromEnd.begun.last == large)
        // A directory's or an empty entry's end too.
        if let empty = reference.begun.first(where: { !Self.hasData(archive.entries[$0]) }) {
            let fromEmpty = try Self.collect(archive, all, endAnswer: { $0 == empty ? .stop : .continue })
            #expect(fromEmpty.stopped && fromEmpty.ended.last == empty && fromEmpty.folders.isEmpty)
        }
    }

    /// Encrypted data: no password throws before anything of the entry is given; a wrong one throws or fails the
    /// entry's check as a wrong password.
    @Test
    func encryptedData() throws {
        let locked = try Fixtures.archive("aes")
        let file = try #require(locked.entries.first { $0.path == "text/hello.txt" })
        var begun: [Int] = []
        #expect(throws: SevenZipError.passwordRequired(locked.entries.first { $0.isEncrypted && Self.hasData($0) }!.path)) {
            _ = try locked.readContents(
                at: locked.entries.indices, begin: { begun.append($0)
                    return .continue
                }, piece: { _ in .continue }, end: { _, _ in .continue }
            )
        }
        #expect(begun.allSatisfy { !Self.hasData(locked.entries[$0]) })
        let wrong = try Fixtures.archive("aes", password: "wrong")
        do {
            let collected = try Self.collect(wrong, [file.index])
            #expect(collected.checks[file.index]?.hasPrefix("failed(") == true)
            #expect(collected.checks[file.index]?.contains("Wrong password") == true, "\(collected.checks)")
        } catch {
            #expect(error.isPasswordFailure, "\(error)")
        }
        let right = try Fixtures.archive("aes", password: Fixtures.password)
        #expect(!right.isPasswordVerified)
        let collected = try Self.collect(right, [file.index])
        #expect(collected.bytes[file.index] == Array("Hello, 7z!\n".utf8))
        #expect(collected.checks[file.index] == "checked")
        #expect(right.isPasswordVerified)
    }

    /// Damaged archives (every cut at open, flipped bytes in their data) throw or fail checks, never trap; what is
    /// checked matches the original.
    @Test(arguments: ["small", "small-copy", "small-ppmd", "small-bcj2"])
    func damageThrowsOrFails(name: String) throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let bytes = try [UInt8](Data(contentsOf: Fixtures.url("\(name).7z")))
        let reference = try Fixtures.archive(name)
        let expected = try Self.collect(reference, Array(reference.entries.indices))
        for position in stride(from: 32, to: bytes.count, by: max(1, bytes.count / 200)) {
            var damaged = bytes
            damaged[position] ^= 0x55
            let url = directory.path("flipped.7z")
            try Data(damaged).write(to: url)
            guard let archive = try? SevenZipArchive(path: FilePath(url.path(percentEncoded: false))) else { continue }
            do {
                let collected = try Self.collect(archive, Array(archive.entries.indices))
                for (index, check) in collected.checks where check == "checked" && index < reference.entries.count {
                    #expect(collected.bytes[index] ?? [] == expected.bytes[index] ?? [], "\(name): flipped \(position)")
                }
            } catch {
                // Thrown: fine.
            }
        }
    }
}

private extension SevenZipEntry {
    /// Whether the entry has bytes in a folder (the order reads give: these after the others).
    var hasDataForOrder: Bool { kind != .directory && !isAnti && size > 0 }
}
