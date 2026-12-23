import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeZip
import PKZIPTestArchives
import Testing

/// PKZIP 1's methods (Shrink, Reduce, Implode) through the archive: its sizes and flags reach the decoder however an entry's
/// data comes. The decoders' own tests are BytesCompression's.
@Suite(.diskLifetimes) struct PKZIPMethodTests {
    static let methods: [(method: Int, flags: Int)] = [(1, 0), (2, 0), (3, 0), (4, 0), (5, 0), (6, 0), (6, 2), (6, 4), (6, 6)]
    /// Texts of 40 bytes, some of which (about one in 50) decode whole with the wrong lengths too: the review's, and 300 more.
    static let short: [[UInt8]] = [Array("ninety the over of files ninety quick an".utf8)] + (0..<300).map { SampleBytes.text(40, seed: $0) }

    /// An archive with an entry for each method, with `data`, encrypted or not.
    static func archive(_ data: [UInt8], isEncrypted: Bool, in directory: TemporaryDirectory) throws -> URL {
        let crc = CRC32.checksum(data.span.bytes)
        return try HostileSizeTests.archive(methods.map { method, flags in
            let packed = PKZIPTestEncoder.encode(data, as: PKZIPCoding(zipMethod: UInt16(method), flags: UInt16(flags))!)
            return HostileSizeTests.Entry(
                name: "\(method)-\(flags)", data: data, flags: flags | (isEncrypted ? 1 : 0), method: method,
                payload: isEncrypted ? StagedInputTests.zipCrypto(packed, password: "secret", crc: crc) : packed
            )
        }, in: directory.url)
    }

    @Test func areSupported() {
        for method in UInt16(1)...6 { #expect(ZipArchive.Method.isSupported(method), "\(method)") }
        #expect(!ZipArchive.Method.isSupported(7) && !ZipArchive.Method.isSupported(10))
    }

    /// Whole in one call, more than a chunk (streamed), and encrypted (staged), each then cut into parts, as a split archive is.
    @Test(.timeLimit(.minutes(1)), arguments: [(0, false), (1, true), (5000, false), (5000, true), (1_100_000, false), (1_100_000, true)])
    func readsEveryWay(count: Int, isEncrypted: Bool) async throws {
        let temporary = try TemporaryDirectory(prefix: "PKZIPMethods")
        defer { temporary.remove() }
        // Past a chunk, mostly zeros: the encoder is slow.
        let data = SampleBytes.mixed(min(count, 40000), seed: UInt64(count)) + [UInt8](repeating: 0, count: max(count - 45000, 0)) + SampleBytes.text(count > 45000 ? 5000 : 0, seed: 4)
        let whole = try ZipArchive(url: Self.archive(data, isEncrypted: isEncrypted, in: temporary))
        let file = try MappedFile(path: whole.path)
        for size in count == 5000 ? [Int.max, 7, 1000] : [Int.max, 100_003] {
            let archive = try size == .max ? whole : ZipArchive(parts: MappedParts(stride(from: 0, to: file.count, by: size).map {
                .init(file: file, range: $0..<min($0 + size, file.count))
            }), path: whole.path)
            #expect(archive.entries.count == Self.methods.count)
            let failures = try await archive.verify(password: "secret")
            #expect(failures.isEmpty, "\(size): \(failures)")
            for entry in archive.entries {
                #expect(try archive.contents(of: entry, password: "secret") == Data(data), "\(entry.path), parts of \(size)")
            }
        }
        let output = temporary.url.appending(path: "out")
        var options = ZipExtractionOptions()
        options.password = "secret"
        try await whole.extract(to: FilePath(output.path(percentEncoded: false)), options: options)
        for entry in whole.entries {
            #expect(try Data(contentsOf: output.appending(path: entry.path)) == Data(data), "\(entry.path)")
        }
    }

    /// An entry of a size its stream doesn't have, and one of PKZIP 1.01, whose lengths differ.
    @Test(.timeLimit(.minutes(1))) func sizesAndLengths() throws {
        let temporary = try TemporaryDirectory(prefix: "PKZIPMethods")
        defer { temporary.remove() }
        let data = SampleBytes.text(6000, seed: 3)
        for (method, flags) in Self.methods {
            let coding = PKZIPCoding(zipMethod: UInt16(method), flags: UInt16(flags))!
            for size in [5999, 6400] {
                let entry = HostileSizeTests.Entry(
                    name: "x", data: Array((data + data).prefix(size)), flags: flags, method: method, payload: PKZIPTestEncoder.encode(data, as: coding)
                )
                let archive = try ZipArchive(url: HostileSizeTests.archive([entry], in: temporary.url))
                if size > data.count {
                    #expect(throws: ZipError.decoding(.insufficientData, "x"), "\(coding)") { _ = try archive.contents(of: archive.entries[0]) }
                } else {
                    // A last match passes the size; a last literal leaves input, which isn't looked at.
                    let decoded = Result { () throws(ZipError) in try archive.contents(of: archive.entries[0]) }
                    #expect(decoded == .failure(.decoding(.mismatch, "x")) || decoded == .success(Data(data.prefix(size))), "\(coding)")
                }
            }
            guard case let .implode(has8KWindow, hasLiteralTree, _) = coding else { continue }
            for old in [data] + Self.short {
                let entry = HostileSizeTests.Entry(name: "old", data: old, flags: flags, method: method, payload: PKZIPTestEncoder.encode(old, as: .implode(
                    has8KWindow: has8KWindow, hasLiteralTree: hasLiteralTree, hasPKZIP101Lengths: true
                )))
                let archive = try ZipArchive(url: HostileSizeTests.archive([entry], in: temporary.url))
                #expect(try archive.contents(of: archive.entries[0]) == Data(old), "\(coding), \(old.count) bytes")
            }
        }
    }

    // MARK: hwzip's

    static let samples = TestData.directory(set: "zip-legacy")
    static let hasSamples = FileManager.default.fileExists(atPath: samples.appending(path: "manifest.tsv").path(percentEncoded: false))

    /// Extracts each archive of the set and compares its files with the originals, by the manifest's names.
    static func check(where isWanted: (String) -> Bool) async throws {
        let rows = try String(contentsOf: samples.appending(path: "manifest.tsv"), encoding: .utf8).split(separator: "\n").map { $0.split(separator: "\t") }
        let archives = Dictionary(grouping: rows) { String($0[0]) }.filter { isWanted($0.key) }
        #expect(!archives.isEmpty)
        for (name, rows) in archives.sorted(by: { $0.key < $1.key }) {
            let archive = try ZipArchive(url: samples.appending(path: name))
            #expect(archive.entries.map(\.path) == rows.map { String($0[1]) }, "\(name)")
            #expect(archive.entries.allSatisfy { ZipArchive.Method.isSupported($0.method) }, "\(name)")
            let failures = try await archive.verify()
            #expect(failures.isEmpty, "\(name): \(failures)")
            for (entry, row) in zip(archive.entries, rows) {
                let contents = try archive.contents(of: entry)
                // `mixed.zip`'s are named for their methods: they're all text-small.
                let original = name == "mixed.zip" ? "text-small" : String(row[1])
                #expect(try contents == Data(contentsOf: samples.appending(path: "originals/\(original)")), "\(name)")
            }
        }
    }

    @Test(.enabled(if: hasSamples, "no zip-legacy: Tools/test-data fetch zip-legacy"), .timeLimit(.minutes(1)))
    func hwzip() async throws { try await Self.check { !$0.contains("medium") && !$0.contains("large") } }
}

@Suite(.bulk, .diskLifetimes) struct PKZIPMethodBulkTests {
    @Test(.enabled(if: PKZIPMethodTests.hasSamples, "no zip-legacy: Tools/test-data fetch zip-legacy"))
    func hwzip() async throws { try await PKZIPMethodTests.check { _ in true } }
}
