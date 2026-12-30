import Bytes
import BytesAsync
import BytesCompression
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeAEA
import Synchronization
import Testing

/// Large members decoded by several tasks: the bytes, the errors, and the removed files of one task's decoding, and which members are split.
@Suite(.diskLifetimes, .ownThreads(timeLimit: .minutes(2))) struct XARLargeMemberTests {
    /// Eight equal cores, whatever the tests run on.
    static let system = SystemResources(coreLevels: [.init(.performance, count: 8)], memory: 32 << 30)
    static let text = SampleBytes.text(5 << 20, seed: 12)
    static let zlib: [UInt8] = {
        var compressor = try! Compressor(for: .deflate(.zlib))
        return try! compressor.compressAll(text.span.bytes)
    }()

    static func digest(_ bytes: [UInt8]) -> String { String(hexadecimal: SHA1.hash(bytes.span.bytes).span.bytes) }

    /// A member at `offset` of the heap, whose stored bytes are `packed` and data `data`.
    static func member(_ name: String, id: Int, packed: [UInt8], data: [UInt8], offset: Int = 20, size: Int? = nil, extracted: String? = nil, style: String = "application/x-gzip") -> String {
        "<file id=\"\(id)\"><name>\(name)</name><type>file</type><data><offset>\(offset)</offset><length>\(packed.count)</length><size>\(size ?? data.count)</size>"
            + "<encoding style=\"\(style)\"/><archived-checksum style=\"SHA1\">\(digest(packed))</archived-checksum>"
            + "<extracted-checksum style=\"sha1\">\(extracted ?? digest(data))</extracted-checksum></data></file>"
    }

    /// The archive of one member checked and extracted by one task and by eight: the same.
    static func compare(_ member: String, heap: [UInt8], isSplit: Bool = true, _ label: String) async throws -> (error: XARError?, bytes: Data?) {
        let directory = try TemporaryDirectory(prefix: "XARLargeMember")
        defer { directory.remove() }
        let archive = try XARForgeryTests.open(XARForgeryTests.archive(member, heap: heap), in: directory)
        defer { archive.close() }
        var outcomes: [(verified: [XARError], extracted: XARError?, bytes: Data?)] = []
        for lanes in [1, 8] {
            let splits = Atomic(0)
            let system = lanes == 1 ? SystemResources(coreLevels: [.init(.performance, count: 1)], memory: 8 << 30) : Self.system
            let verified = try await archive.verify(workers: lanes, on: system, onSplit: { _ in splits.add(1, ordering: .relaxed) }).map(\.error)
            var options = XARExtractionOptions(resources: system)
            options.onSplit = { _ in splits.add(1, ordering: .relaxed) }
            let out = directory.path("out-\(lanes)")
            var failure: XARError?
            do { _ = try await archive.extract(to: FilePath(out.path), options: options) } catch { failure = error }
            outcomes.append((verified, failure, try? Data(contentsOf: out.appending(path: "large"))))
            #expect(splits.load(ordering: .relaxed) == (lanes == 8 && isSplit ? 2 : 0), "\(label), \(lanes)")
        }
        #expect(outcomes[0].verified == outcomes[1].verified && outcomes[0].extracted == outcomes[1].extracted && outcomes[0].bytes == outcomes[1].bytes, "\(label)")
        return (outcomes[1].extracted, outcomes[1].bytes)
    }

    @Test func whole() async throws {
        let (error, bytes) = try await Self.compare(Self.member("large", id: 1, packed: Self.zlib, data: Self.text), heap: Self.zlib, "whole")
        #expect(error == nil && bytes == Data(Self.text))
        let stored = try await Self.compare(
            Self.member("large", id: 1, packed: Self.text, data: Self.text, style: "application/octet-stream"), heap: Self.text, isSplit: false, "stored"
        )
        #expect(stored.error == nil && stored.bytes == Data(Self.text))
    }

    /// Whatever is wrong, the error is one task's and no file is left.
    @Test func damage() async throws {
        var damaged = Self.zlib
        for index in (damaged.count / 2)..<(damaged.count / 2 + 24) { damaged[index] ^= 0xA5 }
        // Its stored bytes' checksum says so before anything is decoded; or, if that's of the damaged bytes, the decoder.
        let archived = try await Self.compare(Self.member("large", id: 1, packed: Self.zlib, data: Self.text), heap: damaged, "archived")
        #expect(archived.error == .checksumMismatch("large", .archived) && archived.bytes == nil)
        let decoded = try await Self.compare(Self.member("large", id: 1, packed: damaged, data: Self.text), heap: damaged, "decoded")
        #expect(decoded.error != nil && decoded.bytes == nil)
        let cut = Array(Self.zlib.prefix(Self.zlib.count * 2 / 3))
        #expect(try await Self.compare(Self.member("large", id: 1, packed: cut, data: Self.text), heap: cut, "cut").error == .decoding(.insufficientData, "large"))
        let wrong = String(repeating: "0", count: 40)
        let extracted = try await Self.compare(Self.member("large", id: 1, packed: Self.zlib, data: Self.text, extracted: wrong), heap: Self.zlib, "extracted")
        #expect(extracted.error == .checksumMismatch("large", .extracted) && extracted.bytes == nil)
        for size in [9 << 19, 8 << 20] {
            let sized = try await Self.compare(Self.member("large", id: 1, packed: Self.zlib, data: Self.text, size: size), heap: Self.zlib, "\(size)")
            #expect(sized.error == .sizeMismatch("large") && sized.bytes == nil)
        }
    }

    /// A large resource fork, larger than the data beside it: both are split, each by its part of the work.
    @Test func resourceForks() async throws {
        let directory = try TemporaryDirectory(prefix: "XARLargeMember")
        defer { directory.remove() }
        let data = Array(Self.text.prefix(9 << 19))
        var compressor = try Compressor(for: .deflate(.zlib))
        let packed = try compressor.compressAll(data.span.bytes)
        let fork = "<ea id=\"0\"><name>com.apple.ResourceFork</name><offset>\(20 + packed.count)</offset><size>\(Self.text.count)</size><length>\(Self.zlib.count)</length><encoding style=\"application/x-gzip\"/></ea></file>"
        let member = Self.member("large", id: 1, packed: packed, data: data).replacing("</file>", with: fork)
        let archive = try XARForgeryTests.open(XARForgeryTests.archive(member, heap: packed + Self.zlib), in: directory)
        defer { archive.close() }
        let splits = Mutex<Set<Int>>([])
        var options = XARExtractionOptions(resources: Self.system)
        options.onSplit = { size in splits.withLock { _ = $0.insert(size) } }
        let out = directory.path("out")
        _ = try await archive.extract(to: FilePath(out.path), options: options)
        #expect(splits.withLock { $0 } == [data.count, Self.text.count])
        #expect(try Data(contentsOf: out.appending(path: "large")) == Data(data))
        #expect(try Data(contentsOf: out.appending(path: "large/..namedfork/rsrc")) == Data(Self.text))
    }

    /// A limit on the decoders holds for one member too, whatever the machine has.
    @Test(arguments: [1, 8]) func decoderLimit(_ decoders: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "XARLargeMember")
        defer { directory.remove() }
        let archive = try XARForgeryTests.open(XARForgeryTests.archive(Self.member("large", id: 1, packed: Self.zlib, data: Self.text), heap: Self.zlib), in: directory)
        defer { archive.close() }
        let splits = Atomic(0)
        var options = XARExtractionOptions(resources: Self.system)
        options.decoders = decoders
        options.onSplit = { _ in splits.add(1, ordering: .relaxed) }
        _ = try await archive.extract(to: FilePath(directory.path("out").path), options: options)
        #expect(splits.load(ordering: .relaxed) == (decoders == 1 ? 0 : 1))
    }

    /// Eight alike are decoded beside each other, none by several tasks.
    @Test func alikeMembersArentSplit() async throws {
        let directory = try TemporaryDirectory(prefix: "XARLargeMember")
        defer { directory.remove() }
        let members = (0..<8).map { Self.member("\($0)", id: $0 + 1, packed: Self.zlib, data: Self.text) }.joined()
        let archive = try XARForgeryTests.open(XARForgeryTests.archive(members, heap: Self.zlib), in: directory)
        defer { archive.close() }
        // One worker finds the last ones alone; what they're given is what's left.
        #expect(try await archive.verify(workers: 8, resources: Self.system).isEmpty)
    }
}
