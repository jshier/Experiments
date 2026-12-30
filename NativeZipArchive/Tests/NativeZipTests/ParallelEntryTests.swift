import BytesAsync
import BytesReferenceCodecs
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
@preconcurrency import NativeZip
import Synchronization
import Testing

/// Large entries decoded by several tasks: the bytes, the errors, and the removed files of one task's decoding, and which entries are split.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(2))) struct ParallelEntryTests {
    typealias Entry = HostileSizeTests.Entry

    /// Eight equal cores, whatever the tests run on.
    static let system = SystemResources(coreLevels: [.init(.performance, count: 8)], memory: 32 << 30)
    static let text = SampleBytes.text(5 << 20, seed: 11)
    static let deflated = Zlib.compress(text)

    /// The sizes of the entries that were split.
    final class Splits: Sendable {
        private let sizes = Mutex<[UInt64]>([])
        func add(_ size: UInt64) { sizes.withLock { $0.append(size) } }
        var all: [UInt64] { sizes.withLock { $0 } }
    }

    /// What became of one entry's archive, by a check and an extraction with `decoders` tasks at most.
    private static func outcome(of archive: ZipArchive, decoders: Int, in directory: URL) async throws -> (verified: [ZipError], extracted: ZipError?, bytes: Data?, splits: Int) {
        let splits = Splits()
        let verified = try await archive.verify(maxConcurrency: decoders, resources: system, onSplit: { splits.add($0) }).map(\.error)
        var options = ZipExtractionOptions()
        options.resources = system
        options.decoders = decoders
        options.onSplit = { splits.add($0) }
        let out = directory.appending(path: "out-\(decoders)")
        var failure: ZipError?
        do { _ = try await archive.extract(to: FilePath(out.path), options: options) } catch { failure = error }
        return (verified, failure, try? Data(contentsOf: out.appending(path: "large")), splits.all.count)
    }

    /// One entry, by one task and by eight: the same.
    private static func compare(_ entry: Entry, splits: Bool = true, _ label: String) async throws -> (error: ZipError?, bytes: Data?) {
        let temporary = try TemporaryDirectory(prefix: "NativeZipParallel")
        defer { temporary.remove() }
        let archive = try ZipArchive(url: HostileSizeTests.archive([entry], in: temporary.url))
        let one = try await outcome(of: archive, decoders: 1, in: temporary.url), many = try await outcome(of: archive, decoders: 8, in: temporary.url)
        #expect(one.splits == 0 && many.splits == (splits ? 2 : 0), "\(label): \(many.splits) splits")
        #expect(one.verified == many.verified, "\(label)")
        #expect(one.extracted == many.extracted, "\(label)")
        #expect(one.bytes == many.bytes, "\(label)")
        return (many.extracted, many.bytes)
    }

    @Test func deflate() async throws {
        let (error, bytes) = try await Self.compare(Entry(name: "large", data: Self.text, method: 8, payload: Self.deflated), "whole")
        #expect(error == nil && bytes == Data(Self.text))
    }

    /// bzip2's blocks, and Zstandard's and xz's where their tools made several: `ParallelStreamSource`'s.
    @Test func bzip2() async throws {
        // (Fewer of its blocks aren't worth several tasks.)
        let text = SampleBytes.text(9 << 20, seed: 11)
        let temporary = try TemporaryDirectory(prefix: "NativeZipParallel")
        defer { temporary.remove() }
        let file = temporary.url.appending(path: "text")
        try Data(text).write(to: file)
        try ExternalTool.run(ExternalTool.systemTool("bzip2")!, ["-k", "text"], in: temporary.url)
        let payload = try [UInt8](Data(contentsOf: file.appendingPathExtension("bz2")))
        let (error, bytes) = try await Self.compare(Entry(name: "large", data: text, method: 12, payload: payload), "bzip2")
        #expect(error == nil && bytes == Data(text))
    }

    /// Whatever is wrong, the error is one task's and no file is left.
    @Test func damage() async throws {
        let stream = Self.deflated
        for (label, position) in [("first block", 2), ("middle", stream.count / 2), ("end", stream.count - 40)] {
            var damaged = stream
            for index in position..<(position + 24) { damaged[index] ^= 0xA5 }
            let (error, bytes) = try await Self.compare(Entry(name: "large", data: Self.text, method: 8, payload: damaged), label)
            #expect(error != nil && bytes == nil, "\(label)")
        }
        let cut = try await Self.compare(Entry(name: "large", data: Self.text, method: 8, payload: Array(stream.prefix(stream.count * 2 / 3))), "cut short")
        #expect(cut.error == .decoding(.insufficientData, "large") && cut.bytes == nil)
        // The right data, and a record of other data of the same size.
        var other = Self.text
        other[3 << 20] ^= 1
        let changed = try await Self.compare(Entry(name: "large", data: other, method: 8, payload: stream), "CRC-32")
        if case .crcMismatch("large", _, _)? = changed.error {} else { Issue.record("\(String(describing: changed.error))") }
        #expect(changed.bytes == nil)
    }

    /// More, and less, than the directory says.
    @Test func otherSizes() async throws {
        for size in [9 << 19, 8 << 20] {
            let data = size < Self.text.count ? Array(Self.text.prefix(size)) : Self.text + [UInt8](repeating: 0, count: size - Self.text.count)
            let temporary = try TemporaryDirectory(prefix: "NativeZipParallel")
            defer { temporary.remove() }
            let archive = try ZipArchive(url: HostileSizeTests.archive([Entry(name: "large", data: data, method: 8, payload: Self.deflated)], in: temporary.url))
            for decoders in [1, 8] {
                let outcome = try await Self.outcome(of: archive, decoders: decoders, in: temporary.url)
                // (How much too much was decoded when it stopped may differ.)
                for error in outcome.verified + [outcome.extracted].compactMap(\.self) {
                    guard case .sizeMismatch("large", expected: UInt64(size), let actual) = error else {
                        Issue.record("\(size), \(decoders): \(error)")
                        continue
                    }
                    #expect(size < Self.text.count ? actual > size : actual == Self.text.count)
                }
                #expect(outcome.verified.count == 1 && outcome.extracted != nil && outcome.bytes == nil)
            }
        }
    }

    /// An extraction that's cancelled as a large entry's tasks begin ends as cancelled, without the file.
    @Test func cancelled() async throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipParallel")
        defer { temporary.remove() }
        let archive = try ZipArchive(url: HostileSizeTests.archive([Entry(name: "large", data: Self.text, method: 8, payload: Self.deflated)], in: temporary.url))
        let out = temporary.url.appending(path: "out")
        var options = ZipExtractionOptions()
        options.resources = Self.system
        options.onSplit = { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let error = await #expect(throws: ZipError.self) { try await archive.extract(to: FilePath(out.path), options: options) }
        #expect(error?.isCancellation == true, "\(String(describing: error))")
        #expect(!FileManager.default.fileExists(atPath: out.appending(path: "large").path))
    }

    /// An entry's share of the cores is its share of what's left to decode.
    @Test func shares() {
        let mebibyte: UInt64 = 1 << 20
        let shares = DecodingShares()
        shares.add(800 * mebibyte)
        // Half of it; then half of what's left, as that one's bytes count until they're decoded.
        do {
            var half = shares.begin(400 * mebibyte, on: Self.system, atMost: nil)
            #expect(half.lanes == 4)
            #expect(shares.begin(100 * mebibyte, on: Self.system, atMost: nil).lanes == 1)
            half.add(Int(200 * mebibyte))
            #expect(shares.begin(250 * mebibyte, on: Self.system, atMost: nil).lanes == 4)
            // More than it said takes no more than its part.
            half.add(Int(900 * mebibyte))
        }
        // Each took off all that it had, also what it didn't decode.
        #expect(shares.begin(50 * mebibyte, on: Self.system, atMost: nil).lanes == 8)
        // A limit set by hand is the machine.
        let limited = DecodingShares()
        limited.add(100 * mebibyte)
        #expect(limited.begin(100 * mebibyte, on: Self.system, atMost: 3).lanes == 3)
        limited.add(100 * mebibyte)
        #expect(limited.begin(100 * mebibyte, on: Self.system, atMost: 1).lanes == 1)
        // Efficiency cores count for what they do: all ten, of 8.8 cores' worth.
        let uneven = SystemResources(coreLevels: [.init(.performance, count: 8), .init(.efficiency, count: 2)], memory: 32 << 30)
        let last = DecodingShares()
        last.add(100 * mebibyte)
        #expect(last.begin(100 * mebibyte, on: uneven, atMost: nil).lanes == 10)
        // Never told of (sizes that wrapped): no more than there is.
        #expect(DecodingShares().begin(100 * mebibyte, on: Self.system, atMost: nil).lanes <= 8)
    }

    /// Claims aren't work: a small payload, whatever it says, and what's stored.
    @Test func claimsAreNoWork() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipParallel")
        defer { temporary.remove() }
        let archive = try ZipArchive(url: HostileSizeTests.archive([
            Entry(name: "claims", data: [1, 2, 3], uncompressedSize: 1 << 60, method: 8), Entry(name: "stored", data: [UInt8](repeating: 1, count: 5000)),
        ], in: temporary.url))
        #expect(archive.entries.map(\.decodingWork) == [3 * 1032, 0])
    }

    /// Among many alike none is split: they're decoded beside each other.
    @Test func alikeEntriesArentSplit() throws {
        let temporary = try TemporaryDirectory(prefix: "NativeZipParallel")
        defer { temporary.remove() }
        let entries = (0..<8).map { Entry(name: "entry \($0)", data: Self.text, method: 8, payload: Self.deflated) }
        let archive = try ZipArchive(url: HostileSizeTests.archive(entries, in: temporary.url))
        let shares = DecodingShares()
        for entry in archive.entries { shares.add(entry.decodingWork) }
        // All of them begun before any is done.
        func lanes(_ entries: ArraySlice<ZipEntry>) -> [Int] {
            guard let entry = entries.first else { return [] }
            let part = shares.begin(entry.decodingWork, on: Self.system, atMost: nil)
            return [part.lanes] + lanes(entries.dropFirst())
        }
        #expect(lanes(archive.entries[...]) == [Int](repeating: 1, count: 8))
        // They're done: nothing is left of them.
        shares.add(archive.entries[0].decodingWork)
        #expect(lanes(archive.entries[..<1]) == [8])
    }
}
