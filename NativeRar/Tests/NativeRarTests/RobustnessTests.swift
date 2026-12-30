import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeRar
import Synchronization
import Testing

/// Hand-made archives for what a review found: hostile times, sizes, dictionaries, and streams; stopping; copies;
/// empty files; many headers. Each test failed on the code before its fix.
@Suite(.diskLifetimes)
struct RobustnessTests {
    typealias Build = RarBuilder

    static func write(_ bytes: [UInt8], _ name: String, in directory: TemporaryDirectory) throws -> FilePath {
        let url = directory.path(name)
        try Data(bytes).write(to: url)
        return FilePath(url.path(percentEncoded: false))
    }

    static func open(_ bytes: [UInt8], in directory: TemporaryDirectory) throws -> RarArchive {
        try RarArchive(path: write(bytes, "made.rar", in: directory))
    }

    static func output(_ directory: TemporaryDirectory, _ name: String = "out") -> FilePath {
        FilePath(directory.path(name).path(percentEncoded: false))
    }

    static func crc(_ bytes: [UInt8]) -> UInt32 { CRC32.checksum(bytes.span.bytes) }

    /// Windows FILETIMEs at the edges of their range: converted, never trapping (0x8000_0000_0000_0000 trapped).
    @Test func windowsTimes() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let epoch: UInt64 = 116_444_736_000_000_000
        let cases: [(UInt64, Timestamp)] = [
            (0x8000_0000_0000_0000, Timestamp(seconds: 910_692_730_085, nanoseconds: 477_580_800)),
            (.max, Timestamp(seconds: 1_833_029_933_770, nanoseconds: 955_161_500)),
            (0, Timestamp(seconds: -11_644_473_600)),
            (epoch - 1, Timestamp(seconds: -1, nanoseconds: 999_999_900)),
            (epoch, Timestamp(seconds: 0)),
        ]
        for (value, expected) in cases {
            let file = Build.fileHeader("a.txt", size: 1, crc: Self.crc([0x41]), extra: Build.windowsTime(value), data: [0x41])
            let archive = try Self.open(Build.archive([file]), in: directory)
            #expect(archive.entries[0].modificationTime == expected, "\(value)")
        }
    }

    /// Compression this reader doesn't decode is reported with the compression as stored, then the entry's name:
    /// opening, reading, verifying, and extracting alike.
    @Test func unsupportedCompression() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        // Algorithm 2 (none yet), and algorithm 1 (RAR7) with a 128 GiB dictionary (past unrar's 64 GiB).
        let cases: [(algorithm: UInt64, bits: UInt64, text: String)] = [
            (2, 0, "compression algorithm 2"), (1, 20, "a dictionary of \(UInt64(1) << 37) bytes"),
        ]
        for test in cases {
            let file = Build.fileHeader("f", size: 1, method: 3, dictionaryBits: test.bits, crc: Self.crc([0]), data: [0], algorithm: test.algorithm)
            let archive = try Self.open(Build.archive([file]), in: directory)
            defer { archive.close() }
            let compression = RarCompression(information: test.algorithm | 3 << 7 | test.bits << 10)
            #expect(compression.algorithm == Int(test.algorithm) && compression.method == 3 && compression.description == test.text)
            let expected = RarError.unsupportedMethod(compression, "f")
            #expect(throws: expected) { _ = try archive.contents(of: archive.entries[0]) }
            #expect(try await archive.verify().map(\.error) == [expected])
            var options = RarExtractionOptions()
            options.disk.stopsOnFirstFailure = false
            let summary = try await archive.extract(to: Self.output(directory, "out-\(test.algorithm)"), options: options)
            #expect(summary.failures.map(\.error) == [expected])
            #expect(expected.description == "'f' uses unsupported RAR compression (\(test.text)).")
        }
    }

    /// A stored file is read whatever its algorithm, as unrar reads it: there's nothing to decompress. Verifying and reading say so too, not only
    /// extracting.
    @Test(arguments: [2, 34] as [UInt64]) func storedOfAnyAlgorithm(_ algorithm: UInt64) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let contents = Array("stored".utf8)
        let archive = try Self.open(Build.archive([
            Build.fileHeader("empty", size: 0, crc: 0, data: [], algorithm: algorithm),
            Build.fileHeader("stored", size: UInt64(contents.count), crc: Self.crc(contents), data: contents, algorithm: algorithm),
        ]), in: directory)
        defer { archive.close() }
        #expect(try archive.contents(of: archive.entries[0]).isEmpty)
        #expect(try archive.contents(of: archive.entries[1]) == contents)
        #expect(try await archive.verify().isEmpty)
        let out = Self.output(directory)
        let summary = try await archive.extract(to: out, options: RarExtractionOptions())
        #expect(summary.failures.isEmpty, "\(summary.failures)")
        #expect(try Array(Data(contentsOf: URL(filePath: out.appending("stored").string))) == contents)
    }

    /// Modes as unrar sets them, the umask taken by Disk: a Unix archive's mode less the umask, the special bits only
    /// with `keepsSpecialBits`; a Windows archive's files 0666 and directories 0777 less the umask.
    @Test(arguments: [false, true]) func modes(_ keepsSpecialBits: Bool) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let files = [
            Build.fileHeader("setuid", size: 1, crc: Self.crc([0x41]), attributes: 0o104755, data: [0x41]),
            Build.fileHeader("sticky", size: 0, attributes: 0o041757, directory: true, data: nil),
            Build.fileHeader("plain", size: 1, crc: Self.crc([0x41]), attributes: 0o100777, data: [0x41]),
            Build.fileHeader("windows.txt", size: 1, crc: Self.crc([0x41]), host: 0, attributes: 0x20, data: [0x41]),
            Build.fileHeader("windows", size: 0, host: 0, attributes: 0x10, directory: true, data: nil),
        ]
        let archive = try Self.open(Build.archive(files), in: directory)
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.keepsSpecialBits = keepsSpecialBits
        let out = Self.output(directory)
        let summary = try await archive.extract(to: out, options: options)
        #expect(summary.failures.isEmpty, "\(summary.failures)")
        let umask = UInt16(Umask.current)
        let special: UInt16 = keepsSpecialBits ? 0o7777 : 0o777
        let expected: [(String, UInt16)] = [
            ("setuid", 0o4755 & special & ~umask), ("sticky", 0o1757 & special & ~umask), ("plain", 0o777 & ~umask),
            ("windows.txt", 0o666 & ~umask), ("windows", 0o777 & ~umask),
        ]
        for (name, mode) in expected {
            var info = stat()
            #expect(lstat(out.appending(name).string, &info) == 0)
            #expect(UInt16(info.st_mode) & 0o7777 == mode, "\(name): \(String(info.st_mode & 0o7777, radix: 8)), expected \(String(mode, radix: 8))")
        }
    }

    /// Opening a later volume scans its siblings for the first: a damaged one (the trapping time) is passed over.
    @Test func damagedSibling() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let trap = Build.fileHeader("a.txt", size: 1, crc: Self.crc([0x41]), extra: Build.windowsTime(0x8000_0000_0000_0000), data: [0x41])
        _ = try Self.write(Build.archive([trap]), "set.junk", in: directory)
        let part = Build.signature + Build.mainHeader(volume: 1, isVolume: true)
            + Build.fileHeader("b", size: 1, crc: Self.crc([0x42]), data: [0x42]) + Build.endHeader()
        let path = try Self.write(part, "set.part2.rar", in: directory)
        #expect {
            _ = try RarArchive(path: path)
        } throws: { error in
            if case RarError.missingVolume = error { true } else { false }
        }
    }

    /// Files claiming 32 GiB each, with a few bytes of input, in 4 KiB chunks: the stream tables cost their files, not
    /// their claims (each held 2^23 chunks' state, 64 MiB). Measured twice: the tables' own arrays (their capacities),
    /// and everything the extraction's layout allocates (its tables, pool, budget: under 1 MiB alone; the bound leaves
    /// room for other tests' allocations at the same moments: 8 MB seen. Anything sized by the chunks would be 320 MiB
    /// for a byte a chunk, 2.5 GiB for a word).
    @Test func claimedSizes() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let (packed, size) = Build.zeros(repeats: 0)
        let count = 40
        let files = (0..<count).map { Build.fileHeader("f\($0)", size: 1 << 35, method: 3, crc: Build.zeroCRC(size) ^ 1, data: packed) }
        let archive = try Self.open(Build.archive(files), in: directory)
        defer { archive.close() }
        let probe = ExtractionProbe()
        var options = RarExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        options.chunkSize = 4096
        options.writerDecodedLimit = 0
        let allocated = archive.layoutAllocation(options: options, tries: 5)
        #expect(allocated < 64 << 20, "\(allocated) bytes")
        options.probe = probe
        let summary = try await archive.extract(to: Self.output(directory), options: options)
        #expect(summary.failures.count == count)
        #expect(probe.tableBytes < count * 1024, "\(probe.tableBytes)")
    }

    /// The largest value noted.
    final class Peak: Sendable {
        private let state = Mutex(0)

        func note(_ value: Int) { state.withLock { $0 = max($0, value) } }

        var value: Int { state.withLock { $0 } }
    }

    /// Streams wait for their decoders' memory: never more than the budget at once, and a stream needing more than all
    /// of it runs alone (verifying, and extracting through the stream workers).
    @Test(arguments: [7 << 20, 1 << 20])
    func decoderMemory(_ budget: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        // Six files of 2 MiB and a bit, each with a 2 MiB dictionary: 3 MiB of decoder memory each.
        let (packed, size) = Build.zeros(repeats: 512)
        let crc = Build.zeroCRC(size)
        let files = (0..<6).map { Build.fileHeader("w\($0)", size: UInt64(size), method: 3, dictionaryBits: 4, crc: crc, data: packed) }
        let archive = try Self.open(Build.archive(files), in: directory)
        defer { archive.close() }
        // A stream's share: its window (as far as its 2 MiB and a bit reach: the whole 2 MiB) and the decoder's 9 MiB.
        let largest = max(budget, 11 << 20)
        var options = RarExtractionOptions()
        options.decoderMemory = budget
        options.maxDecoders = 6
        // Each stream alone, with its own ticket: tiny packed streams would otherwise be claimed together.
        options.batchesStreams = false
        options.probe = ExtractionProbe()
        #expect(try await archive.verify(options: options).isEmpty)
        #expect(options.probe!.largestDecoderMemory <= largest, "\(options.probe!.largestDecoderMemory)")
        #expect(options.probe!.largestDecoderMemory >= 2 << 20)

        options.probe = ExtractionProbe()
        options.writerDecodedLimit = 0
        let summary = try await archive.extract(to: Self.output(directory), options: options)
        #expect(summary.failures.isEmpty)
        #expect(options.probe!.largestDecoderMemory <= largest, "\(options.probe!.largestDecoderMemory)")
    }

    /// A solid stream broken at `b` (a dictionary larger than allowed, found when planning; or data that doesn't
    /// decode, found by the stream worker): `b` fails with its own reason, and the later files because of `b`, not under
    /// `b`'s reason with their names (unrar reports nothing for them after "Not enough memory"). Verification,
    /// extraction, and `contents(of:)` say the same.
    @Test(arguments: [false, true])
    func laterFilesOfABrokenStream(corrupt: Bool) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarBroken")
        defer { directory.remove() }
        let (packed, size) = Build.zeros(repeats: 1)
        let crc = Build.zeroCRC(size)
        let broken = corrupt ? [UInt8](repeating: 0xFF, count: 64) : packed
        let archive = try Self.open(Build.archive([
            Build.fileHeader("a", size: UInt64(size), method: 3, crc: crc, data: packed),
            Build.fileHeader("b", size: UInt64(size), method: 3, solid: true, dictionaryBits: corrupt ? 0 : 4, crc: crc, data: broken),
            Build.fileHeader("c", size: UInt64(size), method: 3, solid: true, crc: crc, data: packed),
            Build.fileHeader("d", size: UInt64(size), method: 3, solid: true, crc: crc, data: packed),
        ], solid: true), in: directory)
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.maximumDictionarySize = 1 << 20
        options.disk.stopsOnFirstFailure = false
        let own: RarError = corrupt ? .decoding(.invalidValue, "b") : .dictionaryTooLarge("b", 2 << 20)
        let expected: [String: RarError] = ["b": own, "c": .precedingFailure("c", "b"), "d": .precedingFailure("d", "b")]
        let verified = try await archive.verify(options: options)
        #expect(Dictionary(uniqueKeysWithValues: verified.map { ($0.entry.path, $0.error) }) == expected)
        let summary = try await archive.extract(to: Self.output(directory), options: options)
        #expect(Dictionary(uniqueKeysWithValues: summary.failures.map { ($0.entry.path, $0.error) }) == expected)
        // `contents(of:)` has no dictionary limit: only the corrupt stream breaks there.
        if corrupt {
            let entry = try #require(archive.entries.first { $0.path == "d" })
            #expect(throws: RarError.precedingFailure("d", "b")) { _ = try archive.contents(of: entry) }
        }
    }

    /// Any decoder count the library is given works: `Int.max` once overflowed the batch target (`workers * 16`), and
    /// counts below 1 mean one.
    @Test(arguments: [Int.max, Int.min, 0, -1, 1 << 40])
    func extremeDecoderCounts(_ count: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let (packed, size) = Build.zeros(repeats: 1)
        let crc = Build.zeroCRC(size)
        let files = (0..<3).map { Build.fileHeader("c\($0)", size: UInt64(size), method: 3, dictionaryBits: 0, crc: crc, data: packed) }
        let archive = try Self.open(Build.archive(files), in: directory)
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.maxDecoders = count
        #expect(try await archive.verify(options: options).isEmpty)
        options.writerDecodedLimit = 0
        let summary = try await archive.extract(to: Self.output(directory), options: options)
        #expect(summary.failures.isEmpty)
    }

    /// Verification's batches of small streams wait for their decoders' memory as single streams do: 300 tiny files are
    /// two batches (at most 256 streams each), and with a budget under one batch's share the second waits for the first
    /// (two decoders, never both shares at once).
    @Test func verifyBatchesWaitForMemory() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let (packed, size) = Build.zeros(repeats: 1)
        let crc = Build.zeroCRC(size)
        let files = (0..<300).map { Build.fileHeader("t\($0)", size: UInt64(size), method: 3, dictionaryBits: 0, crc: crc, data: packed) }
        let archive = try Self.open(Build.archive(files), in: directory)
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.decoderMemory = 1 << 20
        options.maxDecoders = 2
        options.probe = ExtractionProbe()
        #expect(try await archive.verify(options: options).isEmpty)
        // A batch's share: its streams' largest window (the 256 KiB least) and the decoder's 9 MiB; one at a time.
        #expect(options.probe!.largestDecoderMemory == (9 << 20) + (1 << 18), "\(options.probe!.largestDecoderMemory)")
    }

    /// Solid streams whose files each decode about 4 MiB past their declared byte, into the window (the decoder's
    /// overrun, built up across a stream: unrar decodes it too): each stream's share covers its whole 16 MiB window and
    /// the decoder's 9 MiB, and only one stream fits the budget at a time. (A stream was granted its files' sizes and 9
    /// MiB: all three ran at once, each touching its whole window.) What the decoders touch is measured in
    /// ``RobustnessBulkTests/solidOverrunWindows()``.
    @Test func solidOverrun() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let archive = try Self.open(Self.overrunArchive(streams: 3, files: 5, dictionaryBits: 7), in: directory)
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.decoderMemory = 32 << 20
        options.maxDecoders = 3
        options.probe = ExtractionProbe()
        #expect(try await archive.verify(options: options).isEmpty)
        #expect(options.probe!.largestDecoderMemory == 25 << 20, "\(options.probe!.largestDecoderMemory >> 20) MiB")

        options.probe = ExtractionProbe()
        let summary = try await archive.extract(to: Self.output(directory), options: options)
        #expect(summary.failures.isEmpty, "\(summary.failures)")
        #expect(options.probe!.largestDecoderMemory == 25 << 20, "\(options.probe!.largestDecoderMemory >> 20) MiB")
    }

    /// `streams` solid streams, each a file of 4098 zeros, then `files` files declaring one byte whose data repeats its
    /// last match 1100 times (4.4 MB: the decoder stops about 4 MiB in, at its next write-out).
    static func overrunArchive(streams: Int, files: Int, dictionaryBits: UInt64) -> [UInt8] {
        let (first, size) = Build.zeros(repeats: 0)
        let overrun = Build.repeatsContinuing(1100)
        var headers: [[UInt8]] = []
        for stream in 0..<streams {
            headers.append(Build.fileHeader("s\(stream)/f0", size: UInt64(size), method: 3, dictionaryBits: dictionaryBits, crc: Build.zeroCRC(size), data: first))
            for file in 1...files {
                headers.append(Build.fileHeader(
                    "s\(stream)/f\(file)", size: 1, method: 3, solid: true, dictionaryBits: dictionaryBits, crc: Self.crc([0]), data: overrun
                ))
            }
        }
        return Build.archive(headers, solid: true)
    }

    /// A solid stream of files that end at once, each claiming 64 KiB: the writers' chunk lookups cost the same
    /// whatever the stream holds (each scanned every failure so far).
    @Test func shortFiles() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let count = 1500
        let files = (0..<count).map { index in
            Build.fileHeader("s\(index)", size: 64 << 10, method: 3, solid: index > 0, data: index == 0 ? Build.tablesOnly() : Build.emptyContinuing())
        }
        let archive = try Self.open(Build.archive(files, solid: true), in: directory)
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        options.chunkSize = 4096
        options.writerDecodedLimit = 0
        options.probe = ExtractionProbe()
        let summary = try await archive.extract(to: Self.output(directory), options: options)
        #expect(summary.failures.isEmpty)
        #expect(summary.report.files == count)
        let lookups = options.probe!.lookups
        #expect(lookups.count >= count)
        #expect(lookups.steps <= lookups.count * 16, "\(lookups)")
    }

    /// A stream whose only file Disk won't write isn't decoded to its end: the file exists (and the policy fails), or
    /// it's kept (Disk says so at the file's first write: `FileOutput.isSkipped`), or it's a later duplicate dropped
    /// (`keepFirst`).
    @Test(arguments: ["exists-fail", "exists-skip", "keepFirst"])
    func abandonedStream(_ kind: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        // 16 MiB of zeros, after a stored file of the same name (for the duplicate).
        let (packed, size) = Build.zeros(repeats: 4096)
        var files = [Build.fileHeader("big", size: UInt64(size), method: 3, crc: Build.zeroCRC(size), data: packed)]
        if kind == "keepFirst" { files.insert(Build.fileHeader("big", size: 1, crc: Self.crc([7]), data: [7]), at: 0) }
        let archive = try Self.open(Build.archive(files), in: directory)
        defer { archive.close() }
        let out = Self.output(directory)
        var options = RarExtractionOptions()
        if kind.hasPrefix("exists") {
            try FileManager.default.createDirectory(atPath: out.string, withIntermediateDirectories: true)
            try Data().write(to: URL(filePath: out.appending("big").string))
            options.existingItems = kind == "exists-fail" ? .fail : .skip
        } else {
            options.disk.duplicates = .keepFirst
        }
        options.chunkSize = 16 << 10
        options.writerDecodedLimit = 0
        options.maxDecoders = 1
        options.probe = ExtractionProbe()
        do throws(RarError) {
            _ = try await archive.extract(to: out, options: options)
            #expect(kind != "exists-fail")
        } catch {
            #expect(kind == "exists-fail", "\(error)")
        }
        let decoded = options.probe!.decodedBytes
        #expect(decoded < 8 << 20, "\(decoded) of \(size)")
        if kind == "exists-skip" { #expect(FileManager.default.contents(atPath: out.appending("big").string) == Data()) }
        if kind == "keepFirst" { #expect(FileManager.default.contents(atPath: out.appending("big").string) == Data([7])) }
    }

    /// A file of a solid stream skipped as existing, whichever it is: the files after it, which its data decodes, are
    /// written whole, and the one there is left as it was.
    @Test(arguments: 0..<3)
    func skippedInASolidStream(_ skipped: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        // 4 MiB (streamed by Disk, so skipped at its first write), then two files of one zero.
        let (packed, size) = Build.zeros(repeats: 1024)
        let files = [
            Build.fileHeader("f0", size: UInt64(size), method: 3, crc: Build.zeroCRC(size), data: packed),
            Build.fileHeader("f1", size: 1, method: 3, solid: true, crc: Self.crc([0]), data: Build.oneZeroContinuing()),
            Build.fileHeader("f2", size: 1, method: 3, solid: true, crc: Self.crc([0]), data: Build.oneZeroContinuing()),
        ]
        let archive = try Self.open(Build.archive(files, solid: true), in: directory)
        defer { archive.close() }
        let out = Self.output(directory)
        try FileManager.default.createDirectory(atPath: out.string, withIntermediateDirectories: true)
        try Data([7]).write(to: URL(filePath: out.appending("f\(skipped)").string))
        var options = RarExtractionOptions()
        options.existingItems = .skip
        options.chunkSize = 16 << 10
        options.writerDecodedLimit = 0
        let summary = try await archive.extract(to: out, options: options)
        #expect(summary.failures.isEmpty && summary.report.files == 2 && summary.report.skipped == 1, "\(summary.failures)")
        for index in 0..<3 {
            let expected = index == skipped ? Data([7]) : Data(count: index == 0 ? size : 1)
            #expect(FileManager.default.contents(atPath: out.appending("f\(index)").string) == expected, "f\(index)")
        }
    }

    /// Verifying stops with `cancelled`: cancelled before it starts, and in the middle of a stream (a buffer after the
    /// worker's task is cancelled). It returned no failures, as if the archive were intact.
    @Test func verifyCancelled() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let (packed, size) = Build.zeros(repeats: 4096)
        let archive = try Self.open(Build.archive([Build.fileHeader("big", size: UInt64(size), method: 3, crc: Build.zeroCRC(size), data: packed)]), in: directory)
        defer { archive.close() }
        let task = Task { () async -> RarError? in
            // Unsafe: the current task's handle, used only to cancel it, inside the closure.
            unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
            do throws(RarError) {
                _ = try await archive.verify()
                return nil
            } catch {
                return error
            }
        }
        #expect(await task.value == .cancelled)

        var options = RarExtractionOptions()
        options.probe = ExtractionProbe()
        // Unsafe: the verifying task's handle, used only to cancel it, inside the closure. (One stream is verified on
        // the calling task: this one, not the test's.)
        options.afterBuffer = { unsafe withUnsafeCurrentTask { unsafe $0?.cancel() } }
        let midStream = Task { [options] () async -> RarError? in
            do throws(RarError) {
                _ = try await archive.verify(options: options)
                return nil
            } catch {
                return error
            }
        }
        #expect(await midStream.value == .cancelled)
        #expect(options.probe!.decodedBytes < 8 << 20, "\(options.probe!.decodedBytes) of \(size)")
    }

    /// File copies of a solid stream's file (and a copy of a copy): its data decoded once, each copy a file of its own
    /// with its own time.
    @Test func copies() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let (packed, size) = Build.zeros(repeats: 1024)
        let files = [
            Build.fileHeader("big", size: UInt64(size), method: 3, crc: Build.zeroCRC(size), data: packed),
            Build.fileHeader("small", size: 1, method: 3, solid: true, crc: Self.crc([0]), data: Build.oneZeroContinuing(), mtime: 1_000_000),
            Build.fileHeader("copy0", size: 1, extra: Build.redirection(kind: 5, target: "small"), data: nil, mtime: 2_000_000),
            Build.fileHeader("dir/copy1", size: 1, extra: Build.redirection(kind: 5, target: "small"), data: nil, mtime: 3_000_000),
            Build.fileHeader("copy2", size: 1, extra: Build.redirection(kind: 5, target: "copy0"), data: nil, mtime: 4_000_000),
        ]
        let archive = try Self.open(Build.archive(files, solid: true), in: directory)
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.probe = ExtractionProbe()
        let out = Self.output(directory)
        let summary = try await archive.extract(to: out, options: options)
        #expect(summary.failures.isEmpty)
        #expect(options.probe!.decodedBytes < 2 * size, "\(options.probe!.decodedBytes)")
        var inodes = Set<Int>()
        for (name, time) in [("small", 1_000_000), ("copy0", 2_000_000), ("dir/copy1", 3_000_000), ("copy2", 4_000_000)] {
            let path = out.appending(name).string
            #expect(FileManager.default.contents(atPath: path) == Data([0]), "\(name)")
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            try inodes.insert(#require(attributes[.systemFileNumber] as? Int))
            #expect((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 == Double(time), "\(name)")
            #expect(attributes[.referenceCount] as? Int == 1, "\(name)")
        }
        #expect(inodes.count == 4)
        let copy = try #require(archive.entries.first { $0.path == "copy2" })
        #expect(try archive.contents(of: copy) == [0])
    }

    /// Compressed files of size 0, with no data area or an empty one, and copies of one: decoded (to nothing) and
    /// checked, as unrar does; one whose CRC isn't 0 fails. In a solid stream, one with no data leaves the stream as it
    /// was.
    @Test func emptyCompressedFiles() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let files = [
            Build.fileHeader("empty", size: 0, method: 3, crc: 0, data: nil),
            Build.fileHeader("area", size: 0, method: 3, crc: 0, data: []),
            Build.fileHeader("copy", size: 0, extra: Build.redirection(kind: 5, target: "empty"), data: nil),
            Build.fileHeader("bad", size: 0, method: 3, crc: 0x1234_5678, data: nil),
        ]
        let archive = try Self.open(Build.archive(files), in: directory)
        defer { archive.close() }
        let failures = try await archive.verify()
        #expect(failures.map(\.entry.path) == ["bad"])
        var options = RarExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let out = Self.output(directory)
        let summary = try await archive.extract(to: out, options: options)
        #expect(summary.failures.map(\.entry.path) == ["bad"])
        for name in ["empty", "area", "copy"] {
            #expect(FileManager.default.contents(atPath: out.appending(name).string) == Data(), "\(name)")
        }

        let (packed, size) = Build.zeros(repeats: 0)
        let stream = [
            Build.fileHeader("zeros", size: UInt64(size), method: 3, crc: Build.zeroCRC(size), data: packed),
            Build.fileHeader("gap", size: 0, method: 3, solid: true, crc: 0, data: nil),
            Build.fileHeader("one", size: 1, method: 3, solid: true, crc: Self.crc([0]), data: Build.oneZeroContinuing()),
        ]
        let solid = try RarArchive(path: Self.write(Build.archive(stream, solid: true), "solid.rar", in: directory))
        defer { solid.close() }
        #expect(try await solid.verify().isEmpty)
        options.writerDecodedLimit = 0
        let streamed = try await solid.extract(to: Self.output(directory, "solid"), options: options)
        #expect(streamed.failures.isEmpty)
        #expect(FileManager.default.contents(atPath: Self.output(directory, "solid").appending("one").string) == Data([0]))
    }

    /// Many tiny headers: the catalog keeps under 128 bytes an entry (each was about a kilobyte, 70 times the
    /// archive's size).
    @Test func compactCatalog() throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let count = 20000
        var bytes = Build.signature + Build.mainHeader()
        for index in 0..<count {
            bytes += Build.fileHeader(String(index, radix: 36), size: 0, attributes: 0, directory: true, data: nil)
        }
        bytes += Build.endHeader()
        let archive = try Self.open(bytes, in: directory)
        defer { archive.close() }
        #expect(archive.entries.count == count)
        #expect(archive.entries[1234].path == String(1234, radix: 36))
        #expect(archive.entries[1234].kind == .directory)
        #expect(archive.catalogBytes <= count * 128, "\(archive.catalogBytes / count) bytes an entry")
    }
}

/// What the decoders touch, measured: the process's memory while they run.
@Suite(.bulk, .diskLifetimes)
struct RobustnessBulkTests {
    /// The reviewer's archive: 8 solid streams with 256 MiB dictionaries, each a file of 4098 zeros and 64 files
    /// declaring one byte whose data runs the decoder about 4 MiB further into its window. With a 64 MiB budget, each
    /// stream runs alone: the decoders' windows hold about one window's pages at a time (unrar `t`'s whole process: 270
    /// MB), verifying and extracting. (With each stream granted 9 MiB, all ran at once: 1.8 GB.) Sampled after each
    /// verified buffer and before each file's write.
    @Test func solidOverrunWindows() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarRobust")
        defer { directory.remove() }
        let archive = try RobustnessTests.open(RobustnessTests.overrunArchive(streams: 8, files: 64, dictionaryBits: 11), in: directory)
        defer { archive.close() }
        let peak = RobustnessTests.Peak()
        var options = RarExtractionOptions()
        options.decoderMemory = 64 << 20
        options.afterBuffer = { peak.note(Self.windowsResident()) }
        options.beforeWrite = { _ in peak.note(Self.windowsResident()) }
        #expect(try await archive.verify(options: options).isEmpty)
        #expect(peak.value < 640 << 20, "verifying: \(peak.value >> 20) MiB")
        #expect(peak.value > 128 << 20, "verifying: \(peak.value >> 20) MiB: the windows weren't measured")

        let summary = try await archive.extract(to: RobustnessTests.output(directory), options: options)
        #expect(summary.failures.isEmpty, "\(summary.failures)")
        #expect(peak.value < 640 << 20, "extracting: \(peak.value >> 20) MiB")
    }

    /// The pages decoders' windows of 128 MiB or more hold now (resident or compressed): BytesCompression maps windows
    /// of 9 MiB or more as anonymous memory with no tag, apart from malloc's (tagged) and the archives' (files). Only
    /// these 256 MiB windows are that large among the tests' decoders (the corpora's are 32 MiB), so other tests don't
    /// count, as they would in the process's footprint (3–4 GB of them while the bulk set runs).
    static func windowsResident() -> Int {
        ProcessMemory.residentBytes(inAnonymousMappingsOfAtLeast: 128 << 20)
    }
}
