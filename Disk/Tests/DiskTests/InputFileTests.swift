import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Testing

@Suite(.diskLifetimes) struct InputFileTests {
    /// Positioned reads fill the span from the offset, in any order; a read past the end throws `endOfFile`.
    @Test func readsAtOffsets() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(100_003, seed: 11, compressible: false)
        try Data(bytes).write(to: directory.path("file"))
        let path = directory.filePath("file")
        let file = try InputFile(path)
        defer { file.close() }
        #expect(file.count == bytes.count && file.path == path)

        for (offset, count) in [(0, 16), (99_000, 1_003), (4_096, 65_536), (17, 0), (bytes.count, 0), (0, bytes.count)] {
            var buffer = [UInt8](repeating: 0xEE, count: count)
            var span = buffer.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            try file.read(at: offset, into: &raw)
            #expect(buffer == Array(bytes[offset..<offset + count]), "\(offset), \(count)")
            #expect(try file.read(at: offset, count: count) == Array(bytes[offset..<offset + count]), "\(offset), \(count)")
        }

        // Into an output span: appended after what's there.
        var appended = [UInt8](repeating: 0, count: 40)
        let written = try appended.withOutputRawSpan { output throws(DiskError) -> Int in
            output.append(copying: ([9, 9] as [UInt8]).span)
            try file.read(at: 50, count: 30, into: &output)
            return output.byteCount
        }
        #expect(written == 32 && Array(appended[..<32]) == [9, 9] + Array(bytes[50..<80]))

        // Crossing the end: the bytes the file has are read, then the end is reported. The array form checks first.
        var tail = [UInt8](repeating: 0, count: 10)
        var tailSpan = tail.mutableSpan
        var tailBytes = MutableRawSpan(mutating: &tailSpan)
        #expect(throws: DiskError.endOfFile(path.string)) { try file.read(at: bytes.count - 4, into: &tailBytes) }
        #expect(Array(tail[..<4]) == Array(bytes[(bytes.count - 4)...]))
        #expect(throws: DiskError.endOfFile(path.string)) { _ = try file.read(at: bytes.count - 4, count: 10) }
        #expect(throws: DiskError.endOfFile(path.string)) { _ = try file.read(at: bytes.count + 1, count: 0) }
        #expect(throws: DiskError.endOfFile(path.string)) { _ = try file.read(at: 0, count: Int.max) }
    }

    /// An empty file has no bytes to read; a missing one throws `open`'s error; a directory opens and fails to read.
    @Test func emptyAndMissingFiles() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try Data().write(to: directory.path("empty"))
        let empty = try InputFile(directory.filePath("empty"))
        defer { empty.close() }
        #expect(empty.isEmpty)
        #expect(try empty.read(at: 0, count: 0) == [])
        #expect(throws: DiskError.endOfFile(empty.path.string)) { _ = try empty.read(at: 0, count: 1) }
        #expect(try InputFile.contents(of: empty.path, maximumCount: 10) == [])
        #expect(try empty.map().isEmpty)

        let missing = directory.filePath("missing")
        #expect(throws: DiskError.system("open", path: missing.string, .noSuchFileOrDirectory)) { _ = try InputFile(missing) }
        #expect(throws: DiskError.system("open", path: missing.string, .noSuchFileOrDirectory)) {
            _ = try InputFile.contents(of: missing, maximumCount: 10)
        }
        let folder = directory.filePath("")
        #expect(throws: DiskError.system("read", path: folder.string, .isDirectory)) { _ = try InputFile.contents(of: folder, maximumCount: 1 << 20) }
    }

    /// A whole small file, up to the cap; one byte more is refused. A pipe (no size until it ends) reads to its end.
    @Test func readsWholeFiles() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for count in [1, 32, 4_095, 4_096, 4_097, 70_000] {
            let bytes = testBytes(count, seed: UInt64(count), compressible: false)
            try Data(bytes).write(to: directory.path("key"))
            let path = directory.filePath("key")
            #expect(try InputFile.contents(of: path, maximumCount: count) == bytes, "\(count)")
            #expect(try InputFile.contents(of: path, maximumCount: 1 << 20) == bytes, "\(count)")
            #expect(throws: DiskError.tooLarge(path.string, limit: count - 1)) { _ = try InputFile.contents(of: path, maximumCount: count - 1) }
        }

        // A FIFO: its size is 0 until a writer closes it.
        let fifo = directory.filePath("fifo")
        #expect(mkfifo(fifo.string, 0o600) == 0)
        let bytes = testBytes(10_000, seed: 3, compressible: true)
        let writer = Thread {
            let handle = FileHandle(forWritingAtPath: fifo.string)!
            handle.write(Data(bytes))
            try? handle.close()
        }
        writer.start()
        #expect(try InputFile.contents(of: fifo, maximumCount: 1 << 20) == bytes)
    }

    /// The mapping is the file's bytes and outlives the input file's descriptor.
    @Test func maps() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(50_000, seed: 5, compressible: false)
        try Data(bytes).write(to: directory.path("file"))
        let file = try InputFile(directory.filePath("file"))
        let mapping = try file.map(access: .sequential)
        file.close()
        #expect(mapping.count == bytes.count)
        #expect(Array(mapping.buffer(0..<bytes.count)) == bytes)
        // Closed: reads fail with `EBADF` rather than reaching whatever file has the number now; closing again is nothing.
        #expect(throws: DiskError.self) { _ = try file.read(at: 0, count: 1) }
        file.close()
    }

    /// A mapping can't fault only on a local, internal volume whose file system keeps a truncated mapping's bytes:
    /// every other combination (FAT or exFAT, a network volume, an external disk or a disk image) can.
    @Test func mappingCanFaultByVolume() {
        for keeps in [false, true] {
            for local in [false, true] {
                for removable in [false, true] {
                    let expected = !(keeps && local && !removable)
                    #expect(
                        MappedFile.mappingCanFault(keepsTruncatedMappings: keeps, isLocal: local, isRemovable: removable) == expected,
                        "keeps \(keeps), local \(local), removable \(removable)"
                    )
                }
            }
        }
    }

    /// The temporary directory's volume (the internal disk's APFS data volume) can't fault a mapping.
    @Test func mappingOnTheTemporaryVolumeCantFault() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try Data([1, 2, 3]).write(to: directory.path("file"))
        let file = try InputFile(directory.filePath("file"))
        defer { file.close() }
        #if canImport(Darwin)
        #expect(!file.mappingCanFault)
        #endif
    }

    /// Several tasks read one file at once (`pread` keeps no position).
    @Test func readsConcurrently() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let bytes = testBytes(1 << 20, seed: 13, compressible: false)
        try Data(bytes).write(to: directory.path("file"))
        let file = try InputFile(directory.filePath("file"))
        defer { file.close() }
        let matches = await withTaskGroup(of: Bool.self) { group in
            for piece in 0..<16 {
                group.addTask {
                    (try? file.read(at: piece << 16, count: 1 << 16)) == Array(bytes[(piece << 16)..<((piece + 1) << 16)])
                }
            }
            return await group.reduce(true) { $0 && $1 }
        }
        #expect(matches)
    }
}
