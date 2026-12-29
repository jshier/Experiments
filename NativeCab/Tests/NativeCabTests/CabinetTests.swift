import Bytes
import BytesTesting
import BytesTestSupport
import CabinetTestArchives
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeCab
import Testing

/// Cabinets of one file: folders, names, attributes, dates, checksums, and damage.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(1))) struct CabinetTests {
    /// Every method, several folders, files over chunks' and blocks' ends, empty ones among them.
    @Test func methods() async throws {
        let data = (0..<5).map { Samples.data(200_000 + $0, seed: UInt64($0), calls: true) }
        let folders: [TestCabinet.Folder] = [
            .stored(data[0]), .msZip(data[1]), .lzx(data[2], windowBits: 16, translationSize: 100_000), .quantum(data[3], windowBits: 13),
            .lzx(data[4], windowBits: 21, kinds: [.uncompressed, .aligned, .verbatim]),
        ]
        var files: [TestCabinet.File] = []
        for folder in folders.indices {
            var offset = 0
            for (index, size) in [10, 0, 32758, 70000, 1, 0, 90000, data[folder].count - 192_769].enumerated() {
                files.append(.init("folder\(folder)/\(index).bin", folder: folder, offset: offset, size: size))
                offset += size
            }
        }
        let place = try Workplace()
        defer { place.remove() }
        let path = try place.write(TestCabinet(folders: folders, files: files).bytes())
        for (writers, buffers) in [(1, 2), (4, 3), (8, 100)] {
            try await place.check(path, files: files, data: data, options: Workplace.options(writers: writers, buffers: buffers))
        }
        // As it comes: large chunks.
        try await place.check(path, files: files, data: data, options: CabinetExtractionOptions())
        // Folders nobody asks for aren't decoded, and the others no further than asked.
        var options = Workplace.options()
        options.subset = EntrySubset(selected: [2, 25])
        let (tree, failures) = try await place.extract(path, options: options)
        #expect(failures.isEmpty && Set(tree.keys) == ["folder0", "folder0/2.bin", "folder3", "folder3/1.bin"])
    }

    /// Files anywhere in their folder: gaps, any order in the directory, one over another, the same bytes twice. The writers and
    /// buffers are as few as there can be.
    @Test func arrangements() async throws {
        let data = Samples.data(400_000)
        let cases: [[(offset: Int, size: Int)]] = [
            [(0, 1000), (50000, 1000)], [(50000, 50000), (0, 50000)], [(0, 100_000), (0, 100_000)],
            [(0, 60000), (20000, 60000), (40000, 60000)], [(0, 400_000), (0, 400_000), (100_000, 300_000), (399_999, 1), (0, 1), (10, 0)],
        ]
        let place = try Workplace()
        defer { place.remove() }
        for (number, ranges) in cases.enumerated() {
            for folder in [TestCabinet.Folder.stored(data), .lzx(data, windowBits: 15)] {
                let files = ranges.enumerated().map { TestCabinet.File("\($0)", offset: $1.offset, size: $1.size) }
                let path = try place.write(TestCabinet(folders: [folder], files: files).bytes(), as: "\(number).cab")
                for (writers, buffers) in [(1, 2), (3, 2), (4, 100)] {
                    try await place.check(path, files: files, data: [data], options: Workplace.options(writers: writers, buffers: buffers))
                }
            }
        }
        // More files over one another, each too large to share a pass, than there are passes: the rest fail, alone.
        let files = (0..<20).map { TestCabinet.File("\($0)", size: 300_000) }
        let path = try place.write(TestCabinet(folders: [.stored(data)], files: files).bytes())
        let (tree, failures) = try await place.extract(path, options: Workplace.options(buffers: 2))
        #expect(tree.count == 16 && failures.map(\.entry?.index) == Array(16..<20))
    }

    @Test func names() async throws {
        let names: [([UInt8], Int, String)] = [
            (Array("plain.txt".utf8), 0x20, "plain.txt"), (Array("a\\b\\c.txt".utf8), 0x20, "a/b/c.txt"),
            (Array("é.txt".utf8), 0xA0, "é.txt"), (Array("ü.txt".utf8), 0x20, "ü.txt"),
            // Not UTF-8, marked or not: code page 1252.
            ([0x61, 0x82, 0x62], 0x20, "a‚b"), ([0x63, 0xE9], 0xA0, "cé"),
        ]
        let files = names.map { TestCabinet.File(bytes: $0.0, size: 0, attributes: $0.1) }
        let place = try Workplace()
        defer { place.remove() }
        // A folder that isn't there: the cabinet's directory is wrong, not one file.
        var elsewhere = files
        elsewhere[1].folderField = 1
        let path = try place.write(TestCabinet(folders: [.stored([1])], files: elsewhere).bytes())
        #expect(throws: CabinetError.invalidHeader("file's folder")) { _ = try CabinetArchive(path: path) }
        try place.write(TestCabinet(folders: [.stored([1])], files: files).bytes())
        let archive = try CabinetArchive(path: path)
        #expect(archive.entries.map(\.path) == names.map(\.2))
        // Paths that leave the destination don't.
        let unsafe = ["\\abs\\x", "..\\..\\up", "C\\.\\..\\y", ".."].map { TestCabinet.File($0, size: 1) }
        try place.write(TestCabinet(folders: [.stored([1])], files: unsafe).bytes())
        let (tree, failures) = try await place.extract(path)
        #expect(Set(tree.filter { $0.value.kind == .file }.keys) == ["abs/x", "up", "C/y"])
        #expect(failures.map(\.entry?.index) == [3])
    }

    /// Modes as cabextract gives them, dates in local time, and duplicates kept last.
    @Test func attributes() async throws {
        var files = [0x20, 0x01, 0x40, 0x41, 0x06].map { TestCabinet.File("\($0)", size: 1, attributes: $0) }
        files.append(.init("32", offset: 1, size: 1))
        let place = try Workplace()
        defer { place.remove() }
        let path = try place.write(TestCabinet(folders: [.stored([7, 8])], files: files).bytes())
        let (tree, failures) = try await place.extract(path)
        #expect(failures.isEmpty)
        let umask = UInt16(Umask.current)
        for (name, mode) in ["32": 0o644, "1": 0o444, "64": 0o755, "65": 0o555, "6": 0o644] as [String: UInt16] {
            #expect(tree[name]?.mode == mode & ~umask, "\(name)")
        }
        #expect(tree["32"]?.contents == [8])
        var dates = DOSTimeConverter()
        let expected = dates.time(dosDate: UInt16(files[0].date), dosTime: UInt16(files[0].time))
        #expect(tree["1"]?.modification?.seconds == Int(expected))
        #expect(try CabinetArchive(path: path).entries[0].modificationTime == Timestamp(seconds: expected))
    }

    @Test func checksumFunction() {
        var random = SplitMix64(seed: 1)
        for count in 0...200 {
            let bytes = (0..<count).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            #expect(CabinetChecksum.checksum(bytes.span.bytes) == TestCabinet.checksum(bytes))
        }
    }

    /// Reserved areas everywhere, with block checksums that cover them, that don't, and none; wrong ones fail.
    @Test func reservedAreas() async throws {
        let data = Samples.data(70001)
        let place = try Workplace()
        defer { place.remove() }
        for reserve in [0, 1, 3, 4, 5, 200] {
            for checksums in [TestCabinet.Checksums.standard, .withoutReserved, .none, .wrong] {
                var cabinet = TestCabinet(.msZip(data), files: [("a", 100), ("b", data.count - 100)])
                cabinet.headerReserve = [UInt8](repeating: 1, count: reserve * 7)
                cabinet.folderReserve = reserve
                cabinet.dataReserve = reserve
                cabinet.checksums = checksums
                cabinet.trailer = [1, 2, 3]
                let path = try place.write(cabinet.bytes())
                if checksums == .wrong {
                    let failures = try await CabinetArchive(path: path).verify()
                    #expect(failures.map(\.error) == [.checksumMismatch("a"), .checksumMismatch("b")])
                } else {
                    try await place.check(path, files: cabinet.files, data: [data])
                }
            }
        }
    }

    /// One bad file, block, or folder fails what's in it, not the cabinet.
    @Test func partialDamage() async throws {
        let data = Samples.data(100_000)
        let place = try Workplace()
        defer { place.remove() }
        func check(_ cabinet: TestCabinet, cut: Int = 0, _ expected: [Int: CabinetError]) async throws {
            let path = try place.write(cabinet.bytes().dropLast(cut))
            let (tree, failures) = try await place.extract(path)
            #expect(Dictionary(uniqueKeysWithValues: failures.map { ($0.entry!.index, $0.error) }) == expected)
            #expect(tree.count == cabinet.files.count - expected.count)
            for (index, file) in cabinet.files.enumerated() where expected[index] == nil {
                #expect(tree[String(decoding: file.name, as: UTF8.self)]?.contents == Array(data[file.offset..<(file.offset + file.size)]))
            }
            let archive = try CabinetArchive(path: path)
            #expect(try await archive.verify().map(\.error) == expected.sorted { $0.key < $1.key }.map(\.value))
            for index in cabinet.files.indices {
                if let error = expected[index] {
                    #expect(throws: error) { _ = try Workplace.contents(archive, [index]) }
                } else {
                    #expect(try Workplace.contents(archive, [index]).count == 1)
                }
            }
        }
        let files = [("a", 20000), ("b", 12768), ("c", 40000), ("d", 27232)]
        // Past its folder.
        var cabinet = TestCabinet(.msZip(data), files: files)
        cabinet.files[1].offset = 0x7FFF_FFFF
        cabinet.files[2].size = 200_000
        try await check(cabinet, [1: .invalidHeader("place in its folder of 'b'"), 2: .invalidHeader("place in its folder of 'c'")])
        // The file cut in its last block, and in its third.
        cabinet = TestCabinet(.stored(data), files: files)
        try await check(cabinet, cut: 1, [3: .truncated("the data of 'd'")])
        try await check(cabinet, cut: 30000, [2: .truncated("the data of 'c'"), 3: .truncated("the data of 'd'")])
        // A block damaged under its checksum, and one that doesn't decode.
        cabinet = TestCabinet(.lzx(data, windowBits: 15), files: files)
        cabinet.folders[0].blocks[1].packed = [0, 0]
        try await check(cabinet, [2: .decoding(.insufficientData, "c"), 3: .decoding(.insufficientData, "d")])
        // Another method, and a window its method hasn't, in one folder of three.
        for (type, error) in [(4, CabinetError.unsupportedMethod(4, "x")), (0x0E03, .invalidHeader("compression window of 'x'"))] {
            cabinet = TestCabinet(.stored(data), files: files)
            cabinet.folders.append(.init(type: type, blocks: [.init([1], count: 1)]))
            cabinet.files.append(.init("x", folder: 1, size: 1))
            try await check(cabinet, [4: error])
        }
    }

    /// Blocks shorter than 32 KiB in the middle of a folder: read where the other tools read them (stored, MSZIP), refused from there on
    /// where none does (LZX, Quantum).
    @Test func shortBlocks() async throws {
        let sizes = [32768, 17232, 1, 32768, 9999], data = Samples.data(sizes.reduce(0, +) + 40000)
        let place = try Workplace()
        defer { place.remove() }
        func pieces(_ folder: ([UInt8]) -> TestCabinet.Folder) -> [TestCabinet.Block] {
            var at = 0
            return (sizes + [32768, 7232]).flatMap { size in
                defer { at += size }
                return folder(Array(data[at..<(at + size)])).blocks
            }
        }
        let files = [TestCabinet.File("a", size: 40000), .init("b", offset: 40000, size: 10001), .init("c", offset: 50001, size: data.count - 50001)]
        for folder in [TestCabinet.Folder(type: 0, blocks: pieces { .stored($0) }), .init(type: 1, blocks: pieces { .msZip($0) }), .msZip(data, sizes: sizes)] {
            let path = try place.write(TestCabinet(folders: [folder], files: files).bytes())
            try await place.check(path, files: files, data: [data], options: Workplace.options(buffers: 2))
        }
        var stream = LZXTestStream(windowBits: 16)
        stream.frameSizes = sizes
        stream.encode(data, windowBits: 16)
        for folder in [
            TestCabinet.Folder(type: 3 | 16 << 8, frames: stream.finish()),
            .init(type: 2 | 16 << 8, frames: QuantumTestStream.encode(data, windowBits: 16, frameSizes: sizes)),
        ] {
            let (tree, failures) = try await place.extract(place.write(TestCabinet(folders: [folder], files: files).bytes()))
            #expect(tree["a"]?.contents == Array(data[..<40000]))
            #expect(failures.map(\.error) == [.invalidHeader("data block of 'b'"), .invalidHeader("data block of 'c'")])
        }
    }

    /// Which of several entries with one name stays is the directory's order's to say, not the folders'.
    @Test func duplicates() async throws {
        let data = [Samples.data(200_000), Samples.data(90000, seed: 2)]
        let layouts: [[(folder: Int, offset: Int, size: Int)]] = [
            [(0, 100_000, 50000), (0, 0, 50000)], [(1, 0, 10), (0, 0, 20)], [(0, 0, 0), (0, 0, 50000)], [(0, 0, 50000), (0, 0, 0)],
            [(0, 50000, 0), (1, 10, 40000), (0, 0, 200_000)], [(1, 40000, 40000), (0, 0, 70000), (1, 0, 30000)], [(0, 0, 10), (0, 10, 10)],
        ]
        let place = try Workplace()
        defer { place.remove() }
        for (layout, other) in layouts.flatMap({ [($0, "same"), ($0, ".\\Same")] }) {
            var files = layout.enumerated().map { index, place in
                TestCabinet.File(index % 2 == 0 ? "same" : other, folder: place.folder, offset: place.offset, size: place.size)
            }
            // Others around them, out of order.
            files.insert(.init("x", offset: 60000, size: 100), at: 0)
            files.append(.init("y", offset: 30000, size: 100))
            let path = try place.write(TestCabinet(folders: data.map { .stored($0) }, files: files).bytes())
            for (policy, kept) in [(DuplicatePolicy.keepLast, layout.last!), (.keepFirst, layout.first!)] {
                for (writers, buffers) in [(1, 2), (6, 6)] {
                    var options = Workplace.options(writers: writers, buffers: buffers)
                    options.disk.duplicates = policy
                    let (tree, failures) = try await place.extract(path, options: options)
                    #expect(failures.isEmpty)
                    let same = tree.filter { $0.key.lowercased() == "same" }
                    // (Two files where the volume tells the cases apart.)
                    #expect(same.count == 1 || other != "same")
                    #expect(same.count > 1 || same.first?.value.contents == Array(data[kept.folder][kept.offset..<(kept.offset + kept.size)]), "\(policy), \(layout)")
                    #expect(tree["x"]?.contents == Array(data[0][60000..<60100]) && tree["y"]?.contents == Array(data[0][30000..<30100]))
                }
            }
        }
    }

    /// Cancelled with every writer waiting for a folder that isn't decoded yet: they all wake, and the extraction ends as cancelled.
    @Test func cancelledWhileWriting() async throws {
        let data = Samples.data(400_000)
        let files = (0..<8).map { TestCabinet.File("\($0)", offset: $0 * 50000, size: 50000) }
        let place = try Workplace()
        defer { place.remove() }
        let archive = try CabinetArchive(path: place.write(TestCabinet(folders: [.lzx(data, windowBits: 15)], files: files).bytes()))
        var options = Workplace.options(writers: 4, buffers: 2)
        let (writers, started) = AsyncStream.makeStream(of: Int.self)
        options.beforeWrite = { started.yield($0) }
        options.beforeDecode = { _ in
            while !Task.isCancelled {
                await Task.yield()
            }
        }
        let extraction = Task(executorPreference: OwnThreads.executor) { [options] in try await archive.extract(to: place.path("out"), options: options) }
        var count = 0
        for await _ in writers {
            count += 1
            if count == 4 { break }
        }
        extraction.cancel()
        await #expect(throws: CabinetError.cancelled) { try await extraction.value }
    }

    /// Stopping at the first failure throws it, whatever other files and folders wait for.
    @Test func firstFailure() async throws {
        let data = Samples.data(300_000)
        var folders = Array(repeating: TestCabinet.Folder.msZip(data), count: 5)
        folders[1].blocks[3].packed[0] = 0
        let files = (0..<50).map { TestCabinet.File("\($0)", folder: $0 / 10, offset: $0 % 10 * 30000, size: 30000) }
        let place = try Workplace()
        defer { place.remove() }
        let path = try place.write(TestCabinet(folders: folders, files: files).bytes())
        for (writers, buffers) in [(1, 2), (8, 4)] {
            var options = Workplace.options(writers: writers, buffers: buffers)
            options.disk.stopsOnFirstFailure = true
            do {
                _ = try await place.extract(path, options: options)
                Issue.record("Extracted")
            } catch let CabinetError.decoding(error, name) {
                #expect(error == .invalidValue && (13...19).map(String.init).contains(name))
            }
        }
    }

    /// Headers cut or changed anywhere: an error, or a cabinet that reads as far as it goes; never a trap or a hang.
    @Test func damagedHeaders() async throws {
        let data = Samples.data(40000)
        var cabinet = TestCabinet(.lzx(data, windowBits: 15), files: [("first", 10000), ("second", 30000)])
        cabinet.headerReserve = [1, 2, 3]
        cabinet.dataReserve = 2
        let bytes = cabinet.bytes()
        let place = try Workplace()
        defer { place.remove() }
        for cut in 0..<150 {
            let path = try place.write(Array(bytes[..<cut]))
            #expect(throws: CabinetError.self) {
                let archive = try CabinetArchive(path: path)
                _ = try Workplace.contents(archive, Array(archive.entries.indices))
            }
        }
        var random = SplitMix64(seed: 5)
        for _ in 0..<400 {
            var bad = bytes
            for _ in 0..<(1 + random.next() % 3) {
                bad[Int(random.next() % 120)] = UInt8(truncatingIfNeeded: random.next() % 3 == 0 ? 0xFF : random.next())
            }
            let path = try place.write(bad)
            guard let archive = try? CabinetArchive(path: path) else { continue }
            _ = try await archive.verify()
        }
        #expect(throws: CabinetError.notACabinet) { _ = try CabinetArchive(path: place.write(Array("MZ".utf8) + data)) }
        var version = bytes
        version[25] = 2
        #expect(throws: CabinetError.unsupportedVersion(major: 2, minor: 3)) { _ = try CabinetArchive(path: place.write(version)) }
    }

    @Test func contentsRanges() throws {
        let data = Samples.data(3_000_000)
        let cabinet = TestCabinet(.msZip(data), files: [("a", 100_000), ("b", 2_500_000), ("c", 400_000)])
        let place = try Workplace()
        defer { place.remove() }
        let archive = try CabinetArchive(path: place.write(cabinet.bytes()))
        for range in [0..<10, 32760..<32780, 1_048_570..<1_048_580, 2_499_990..<9_999_999, 5_000_000..<6_000_000] {
            let expected = Array(data[100_000..<2_600_000])[min(range.lowerBound, 2_500_000)..<min(range.upperBound, 2_500_000)]
            #expect(try Workplace.contents(archive, [1], range: range)[1] == Array(expected))
        }
        // The answers: skip one, stop in another.
        var seen: [String] = []
        let stopped = try archive.readContents(at: [2, 1, 0, 1]) { index in
            seen.append("begin \(index)")
            return index == 0 ? .skipEntry : .continue
        } piece: { _ in .stop } end: { index, check in
            seen.append("end \(index)")
            if case .skipped = check {} else { Issue.record("Not skipped") }
            return .continue
        }
        #expect(stopped && seen == ["begin 0", "end 0", "begin 1"])
    }

    /// Cancelled before the last folder is checked: thrown, not a clean result.
    @Test func cancelled() async throws {
        let data = Samples.data(50000)
        let cabinet = TestCabinet(
            folders: Array(repeating: .stored(data), count: 6), files: (0..<6).map { .init("\($0)", folder: $0, size: data.count) }
        )
        let place = try Workplace()
        defer { place.remove() }
        let path = try place.write(cabinet.bytes())
        let archive = try CabinetArchive(path: path)
        var options = CabinetExtractionOptions()
        options.maxDecoders = 1
        let (reached, signal) = AsyncStream.makeStream(of: Void.self)
        options.beforeVerify = { folder in
            guard folder == 2 else { return }
            signal.finish()
            while !Task.isCancelled {
                await Task.yield()
            }
        }
        let task = Task(executorPreference: OwnThreads.executor) { [options] in try await archive.verify(options: options) }
        for await _ in reached {}
        task.cancel()
        await #expect(throws: CabinetError.cancelled) { try await task.value }
        // An extraction, its first writer waiting.
        var extraction = Workplace.options(writers: 1, buffers: 2)
        let (writing, started) = AsyncStream.makeStream(of: Void.self)
        extraction.beforeWrite = { _ in
            started.finish()
            while !Task.isCancelled {
                await Task.yield()
            }
        }
        let extracting = Task(executorPreference: OwnThreads.executor) { [extraction] in try await archive.extract(to: place.path("out"), options: extraction) }
        for await _ in writing {}
        extracting.cancel()
        await #expect(throws: CabinetError.cancelled) { try await extracting.value }
    }
}
