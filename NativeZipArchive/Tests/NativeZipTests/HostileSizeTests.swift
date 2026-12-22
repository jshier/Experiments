import Bytes
import BytesReferenceCodecs
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeZip
import Testing

/// Sizes and offsets the directory claims, which the archive's maker chooses: ones no file can have are rejected where
/// the directory is parsed (below 2^62, as NativeAEA's root header bounds its sizes), so nothing after the parser sees
/// one; and the ones it accepts add up without overflowing.
@Suite(.diskLifetimes) struct HostileSizeTests {
    /// A stored entry, with the values its central directory gives in a ZIP64 extra field (each `nil` field is
    /// recorded in the header itself).
    struct Entry {
        var name: String
        var data: [UInt8]
        var uncompressedSize: UInt64?
        var compressedSize: UInt64?
        var localHeaderOffset: UInt64?
        /// The method, and the stored bytes when they aren't `data` (a compressed stream of it).
        var flags = 0
        var method = 0
        var payload: [UInt8]?
        /// The Unix mode in the external attributes (a directory's name ends in `/`; a link's data is its target).
        var mode: UInt32 = 0o100644
        /// MS-DOS time and date fields (1980-01-01 00:00 by default).
        var dosTime = 0
        var dosDate = 0x21
        /// More extra fields for the central directory, after ZIP64's.
        var extra: [UInt8] = []
        /// The name as it's stored, when it isn't `name` in UTF-8.
        var storedName: [UInt8]?
        /// The system it says it was made on: 3 is Unix, 0 MS-DOS and Windows.
        var host = 3
    }

    /// How errors name a damaged central directory entry: its number and where it starts in the file.
    static func entryName(_ entry: Int, in url: URL) throws -> String {
        let bytes = try [UInt8](Data(contentsOf: url))
        let starts = (0..<(bytes.count - 3)).filter { bytes[$0..<$0 + 4].elementsEqual([0x50, 0x4B, 0x01, 0x02]) }
        return "central directory entry \(entry) at byte \(starts[entry])"
    }

    /// An extra field: its ID, its payload's length, and the payload.
    static func extraField(_ id: UInt16, _ payload: [UInt8]) -> [UInt8] {
        var field: [UInt8] = []
        field.append(id, as: Byte2.self, .littleEndian)
        field.append(UInt16(payload.count), as: Byte2.self, .littleEndian)
        return field + payload
    }

    /// A stored archive of `entries` (CRC-32s of their data), after `leading` bytes that its offsets don't count (a
    /// self-extractor's program), written to `directory`.
    static func archive(_ entries: [Entry], leading: Int = 0, comment: [UInt8] = [], in directory: URL) throws -> URL {
        var output = [UInt8](repeating: 0x5A, count: leading)
        var central: [UInt8] = []
        for entry in entries {
            let offset = UInt32(output.count - leading)
            let name = entry.storedName ?? Array(entry.name.utf8)
            let crc = UInt32(entry.data.withUnsafeBufferPointer { crc32(0, $0.baseAddress, uInt($0.count)) })
            let count = UInt32(entry.data.count)
            let stored = entry.payload ?? entry.data
            let storedCount = UInt32(stored.count)
            // The local header: signature, version needed, flags, method, time, date; CRC-32, sizes; name and extra
            // lengths.
            output.append(0x0403_4B50, as: Byte4.self, .littleEndian)
            for field in [20, entry.flags, entry.method, entry.dosTime, entry.dosDate] {
                output.append(UInt16(field), as: Byte2.self, .littleEndian)
            }
            for field in [crc, storedCount, count] {
                output.append(field, as: Byte4.self, .littleEndian)
            }
            for field in [name.count, 0] {
                output.append(UInt16(field), as: Byte2.self, .littleEndian)
            }
            output += name + stored
            // ZIP64's extra field holds only the saturated fields, in this order.
            var zip64: [UInt8] = []
            for value in [entry.uncompressedSize, entry.compressedSize, entry.localHeaderOffset] {
                if let value { zip64.append(value, as: Byte8.self, .littleEndian) }
            }
            let extra = (zip64.isEmpty ? [] : extraField(1, zip64)) + entry.extra
            // The central directory's header: signature, versions made by and needed, flags, method, time, date;
            // CRC-32, sizes; name, extra, and comment lengths, disk, internal attributes; external attributes, offset.
            central.append(0x0201_4B50, as: Byte4.self, .littleEndian)
            for field in [entry.host << 8 | 0x1E, 45, entry.flags, entry.method, entry.dosTime, entry.dosDate] {
                central.append(UInt16(field), as: Byte2.self, .littleEndian)
            }
            for field in [crc, entry.compressedSize == nil ? storedCount : 0xFFFF_FFFF, entry.uncompressedSize == nil ? count : 0xFFFF_FFFF] {
                central.append(field, as: Byte4.self, .littleEndian)
            }
            for field in [name.count, extra.count, 0, 0, 0] {
                central.append(UInt16(field), as: Byte2.self, .littleEndian)
            }
            for field in [entry.mode << 16, entry.localHeaderOffset == nil ? offset : 0xFFFF_FFFF] {
                central.append(field, as: Byte4.self, .littleEndian)
            }
            central += name + extra
        }
        // The end record: disk numbers, entries on this disk and in all, the directory's size and offset, the comment's
        // length.
        let directoryOffset = UInt32(output.count - leading)
        output += central
        output.append(0x0605_4B50, as: Byte4.self, .littleEndian)
        for field in [0, 0, entries.count, entries.count] {
            output.append(UInt16(field), as: Byte2.self, .littleEndian)
        }
        for field in [UInt32(central.count), directoryOffset] {
            output.append(field, as: Byte4.self, .littleEndian)
        }
        output.append(UInt16(comment.count), as: Byte2.self, .littleEndian)
        output += comment
        let url = directory.appending(path: "hostile-\(UUID().uuidString).zip")
        try Data(output).write(to: url)
        return url
    }

    static let bound: UInt64 = 1 << 62

    /// The reproducer: `x`, then `._x` (merged into it as AppleDouble by default) whose ZIP64 size is 2^63, past
    /// `Int.max`. Extracting it trapped summing the expected bytes; the directory is now refused.
    @Test func sizePastIntMaxIsRefused() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipHostile")
        defer { temporary.remove() }
        let url = try Self.archive([
            Entry(name: "x", data: Array("hello".utf8)),
            Entry(name: "._x", data: [0x41, 0x42], uncompressedSize: 1 << 63),
        ], in: temporary.url)
        try #expect(throws: ZipError.invalidRecord(.invalidValue, Self.entryName(1, in: url))) { _ = try ZipArchive(url: url) }
    }

    /// Each ZIP64 field at 2^62 (the first refused) and 2^62 − 1 (the last accepted, read as given).
    @Test(arguments: [0, 1, 2])
    func fieldsAreBoundedAtTwoToThe62(field: Int) throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipHostile")
        defer { temporary.remove() }
        func entry(_ value: UInt64) -> Entry {
            var entry = Entry(name: "big", data: [1, 2, 3])
            switch field {
            case 0: entry.uncompressedSize = value
            case 1: entry.compressedSize = value
            default: entry.localHeaderOffset = value
            }
            return entry
        }
        let refused = try Self.archive([Entry(name: "a", data: [0]), entry(Self.bound)], in: temporary.url)
        try #expect(throws: ZipError.invalidRecord(.invalidValue, Self.entryName(1, in: refused))) { _ = try ZipArchive(url: refused) }
        let accepted = try ZipArchive(url: Self.archive([entry(Self.bound - 1)], in: temporary.url))
        let read = try #require(accepted.entries.first)
        #expect([read.uncompressedSize, read.compressedSize, read.localHeaderOffset][field] == Self.bound - 1)
    }

    /// An offset near 2^64 in an archive with data before it: adding the leading bytes overflowed (a trap) before the
    /// offset was bounded.
    @Test func offsetWithLeadingDataIsRefused() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipHostile")
        defer { temporary.remove() }
        let url = try Self.archive([
            Entry(name: "a", data: [0]),
            Entry(name: "b", data: [1], localHeaderOffset: .max),
        ], leading: 16, in: temporary.url)
        try #expect(throws: ZipError.invalidRecord(.invalidValue, Self.entryName(1, in: url))) { _ = try ZipArchive(url: url) }
    }

    /// Four entries claiming 2^62 − 1 bytes each (accepted: each is a size a file could have) and one real one: the
    /// totals saturate rather than overflow (within the archive, and in the progress's totals across two), the false
    /// ones fail as size mismatches, and the real one is written.
    @Test func largestAcceptedSizesExtractWithoutOverflow() async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipHostile")
        defer { temporary.remove() }
        var entries = (0..<4).map { Entry(name: "big\($0)", data: [UInt8($0)], uncompressedSize: Self.bound - 1) }
        entries.append(Entry(name: "small", data: Array("small".utf8)))
        // And an AppleDouble entry claiming 64 MB (the most merged) for a real file: it holds 2 bytes, so it's left as a
        // file and fails; what's reserved for reading it is capped, not 64 MB.
        entries.append(Entry(name: "._small", data: [0x41, 0x42], uncompressedSize: 64 << 20))
        let archive = try ZipArchive(url: Self.archive(entries, in: temporary.url))
        let progress = ExtractionProgress()
        let output = temporary.url.appending(path: "out")
        var disk = ZipExtractor.defaultSettings
        disk.progress = progress
        let failures = try await ZipExtractor.extract(into: FilePath(output.path), disk: disk) { extractor async throws(ZipError) in
            try await extractor.add(archive, into: FilePath("1"))
            try await extractor.add(archive, into: FilePath("2"))
        }.failures
        #expect(failures.count == 10)
        for failure in failures {
            guard case .sizeMismatch = failure.error else {
                Issue.record("\(failure.entry.path): \(failure.error)")
                continue
            }
        }
        #expect(progress.expectedBytes == Int.max)
        for directory in ["1", "2"] {
            let written = try Data(contentsOf: output.appending(path: directory).appending(path: "small"))
            #expect(written == Data("small".utf8))
        }
    }

    /// An entry recording 2 MiB whose DEFLATE stream decodes to 8 MiB of zeros: reading its contents stops at the first
    /// chunk past the recorded size, before the caller sees it. (Checked only after the last chunk, a 1 MB entry declaring
    /// 2 MiB streamed a gigabyte to the caller: `nunzip -p`.)
    @Test func contentsStopAtTheRecordedSize() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipHostile")
        defer { temporary.remove() }
        let zeros = [UInt8](repeating: 0, count: 8 << 20)
        let url = try Self.archive([
            Entry(name: "bomb", data: zeros, uncompressedSize: 2 << 20, method: 8, payload: Zlib.compress(zeros)),
        ], in: temporary.url)
        let archive = try ZipArchive(url: url)
        let entry = try #require(archive.entries.first)
        // Both forms: the decoder's own loop (`ZipError` bodies) and `readContents` (bodies with their own errors).
        var seen = 0
        let error = #expect(throws: ZipError.self) {
            try archive.contents(of: entry) { chunk in seen += chunk.byteCount }
        }
        var seenGeneric = 0
        let genericError = #expect(throws: ZipContentsError<CancellationError>.self) {
            try archive.contents(of: entry) { chunk throws(CancellationError) in seenGeneric += chunk.byteCount }
        }
        // Chunks are at most 1 MiB: the error comes with the first one past the size, which the body never sees.
        for (error, seen) in [(error, seen), (genericError.flatMap { if case let .zip(e) = $0 { e } else { nil } }, seenGeneric)] {
            guard case let .sizeMismatch(path, expected, actual)? = error else {
                Issue.record("expected a size mismatch, got \(String(describing: error))")
                continue
            }
            #expect(path == "bomb" && expected == 2 << 20)
            #expect(actual > 2 << 20 && actual <= 3 << 20)
            #expect(seen <= 2 << 20)
        }
    }

    /// A stored entry whose compressed size (what's read) is larger than its recorded size: refused before the caller
    /// sees any of it, in both forms.
    @Test func storedEntryLargerThanItsSizeIsRefused() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipHostile")
        defer { temporary.remove() }
        let data = [UInt8](repeating: 7, count: 10)
        let url = try Self.archive([
            Entry(name: "stored", data: data, uncompressedSize: 10, payload: [UInt8](repeating: 7, count: 4096)),
        ], in: temporary.url)
        let archive = try ZipArchive(url: url)
        let entry = try #require(archive.entries.first)
        var seen = 0
        #expect(throws: ZipError.sizeMismatch("stored", expected: 10, actual: 4096)) {
            try archive.contents(of: entry) { chunk in seen += chunk.byteCount }
        }
        let generic = #expect(throws: ZipContentsError<CancellationError>.self) {
            try archive.contents(of: entry) { chunk throws(CancellationError) in seen += chunk.byteCount }
        }
        guard case .zip(.sizeMismatch("stored", 10, 4096))? = generic else {
            Issue.record("expected a size mismatch, got \(String(describing: generic))")
            return
        }
        #expect(seen == 0)
    }
}
