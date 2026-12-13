import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import StuffItTestArchives
import Testing

/// Decodes `stream`, `chunk` bytes of input and `room` bytes of output at a time, the last input with `.finish`
/// unless `finishes` is false (then needing input after all of it throws `.insufficientData`).
func brimstoneDecode(
    _ stream: [UInt8], size: Int?, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true,
    with decoder: inout StuffItBrimstoneDecoder
) throws(BytesError) -> [UInt8] {
    decoder.reset(decodedSize: size)
    var out: [UInt8] = []
    var offset = 0
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: room, alignment: 16)
    defer { buffer.deallocate() }
    while true {
        let end = min(stream.count, offset + min(chunk, stream.count))
        var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
        let progress = try stream.span.bytes.extracting(offset..<end).withUnsafeBytes { input throws(BytesError) in
            try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: finishes && end == stream.count ? .finish : .none)
        }
        let count = span.finalize(for: buffer)
        out += buffer[..<count]
        offset += progress.consumed
        if progress.status == .finished { return out }
        if progress.status == .needsInput && offset == stream.count { throw .insufficientData }
        // The progress rule: given input or room, a call consumes or produces, or needs input it has all taken.
        #expect(progress.consumed > 0 || count > 0 || (progress.status == .needsInput && offset == end))
    }
}

func brimstoneDecode(_ stream: [UInt8], size: Int?, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true) throws(BytesError) -> [UInt8] {
    var decoder = StuffItBrimstoneDecoder()
    return try brimstoneDecode(stream, size: size, chunk: chunk, room: room, finishes: finishes, with: &decoder)
}

/// The stuffit-samples set's Brimstone streams: every StuffIt X archive's catalog (its decoded size the element's
/// attribute 5), and the data elements Brimstone compressed (with their CRC-32s); encrypted elements left out.
enum BrimstoneCorpus {
    static let directory = TestData.directory(set: "stuffit-samples")
    static let mac9 = "ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.sitx"
    static let available = FileManager.default.fileExists(atPath: directory.appending(path: mac9).path(percentEncoded: false))

    struct Stream {
        var path: String
        var index: Int
        var packed: [UInt8]
        var size: Int
        var crc: UInt32?
        var isCatalog: Bool
        var name: String { "\(path) #\(index)" }
    }

    /// Every Brimstone stream of the set, read once.
    static let all: [Stream] = available ? (try? streams()) ?? [] : []

    /// The Brimstone streams of the StuffIt X archives at `paths` (every one in the set when `nil`).
    static func streams(in paths: [String]? = nil) throws -> [Stream] {
        let files = try paths ?? FileManager.default.subpathsOfDirectory(atPath: directory.path(percentEncoded: false))
            .filter { $0.hasSuffix(".sitx") }.sorted()
        var streams: [Stream] = []
        for path in files {
            guard let data = FileManager.default.contents(atPath: directory.appending(path: path).path(percentEncoded: false)),
                  let elements = StuffItXTestElement.elements([UInt8](data)) else { continue }
            for (index, element) in elements.enumerated()
                where (element.type == 1 || element.type == 5) && element.compression == 0 && !element.isEncrypted {
                guard let size = element.size else { continue }
                streams.append(Stream(
                    path: path, index: index, packed: element.data, size: size, crc: element.crc, isCatalog: element.type == 5
                ))
            }
        }
        return streams
    }

    /// The first stream of `path`: a catalog, or a data stream when `catalog` is false.
    static func stream(_ path: String, catalog: Bool = true) -> Stream? {
        all.first { $0.path == path && $0.isCatalog == catalog }
    }

    /// What each stream decodes to, by its name (decoded whole once).
    static let decoded: [String: [UInt8]] = {
        var decoder = StuffItBrimstoneDecoder()
        var decoded: [String: [UInt8]] = [:]
        for stream in all {
            decoded[stream.name] = try? brimstoneDecode(stream.packed, size: stream.size, with: &decoder)
        }
        return decoded
    }()

    /// Decodes each stream (input in `chunk`-byte pieces, output in `room`-byte pieces) and checks its size and its
    /// CRC-32 where it has one, or (a catalog) that it decodes as it does whole.
    static func check(_ streams: [Stream], chunk: Int = .max, room: Int = 1 << 16) {
        var decoder = StuffItBrimstoneDecoder()
        for stream in streams {
            do {
                let decoded = try brimstoneDecode(stream.packed, size: stream.size, chunk: chunk, room: room, with: &decoder)
                #expect(decoded.count == stream.size, "\(stream.name)")
                if let crc = stream.crc {
                    #expect(CRC32.checksum(decoded.span.bytes) == crc, "\(stream.name)")
                } else {
                    #expect(decoded == Self.decoded[stream.name], "\(stream.name)")
                }
            } catch {
                Issue.record("\(stream.name): \(error)")
            }
        }
    }

    /// Every cut of `stream`: with `.finish`, a cut stream throws `.insufficientData` unless what it lost held nothing
    /// the stated size needs; without it, it waits for input (the helper's `.insufficientData`). Never a trap.
    static func checkTruncations(_ stream: Stream, every step: Int = 1) {
        guard let expected = decoded[stream.name] else {
            Issue.record("\(stream.name) doesn't decode")
            return
        }
        var decoder = StuffItBrimstoneDecoder()
        for cut in stride(from: 0, to: stream.packed.count, by: step) {
            let piece = Array(stream.packed[..<cut])
            do {
                let decoded = try brimstoneDecode(piece, size: stream.size, with: &decoder)
                #expect(decoded == expected && stream.packed.count - cut <= 4, "cut at \(cut) of \(stream.packed.count)")
            } catch {
                #expect(error == .insufficientData, "cut at \(cut) of \(stream.packed.count)")
            }
            #expect(throws: BytesError.insufficientData, "cut at \(cut), without .finish") {
                _ = try brimstoneDecode(piece, size: stream.size, chunk: 5, room: 9, finishes: false, with: &decoder)
            }
        }
    }

    /// Streams of random bytes after valid parameter bytes (orders 2–16), and `stream` with each byte changed:
    /// decoding them throws or decodes something, never traps (debug builds check every model access).
    static func checkGarbage(_ stream: Stream, randomStreams: Int, seed: UInt64) {
        var random = SplitMix64(seed: seed)
        var decoder = StuffItBrimstoneDecoder()
        for _ in 0..<randomStreams {
            let length = Int(random.next() % 600)
            let order = UInt8(2 + random.next() % 15)
            let packed = [16, order] + (0..<length).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            _ = try? brimstoneDecode(packed, size: Int(random.next() % 4096), with: &decoder)
            _ = try? brimstoneDecode(packed, size: nil, with: &decoder)
        }
        for position in 2..<stream.packed.count {
            var packed = stream.packed
            packed[position] ^= UInt8(truncatingIfNeeded: 1 &+ random.next() % 255)
            _ = try? brimstoneDecode(packed, size: stream.size, with: &decoder)
        }
    }
}

@Suite struct StuffItBrimstoneDecoderTests {
    static let needsSamples = Testing.ConditionTrait.enabled(if: BrimstoneCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples")

    /// Every unencrypted Brimstone stream in the set: the data streams match their CRC-32s, and each catalog starts with
    /// its first entry's name (key 1), the names `lsar` lists.
    @Test(needsSamples)
    func samples() throws {
        let streams = BrimstoneCorpus.all
        #expect(streams.count(where: \.isCatalog) >= 30)
        #expect(streams.count(where: { $0.crc != nil }) >= 8)
        BrimstoneCorpus.check(streams)
        let names = [
            "archive.org-macgarden-sitx/AquaX_III_1.3_Folder.sitx": "AquaX III 1.3 Folder",
            "archive.org-macgarden-sitx/Final_Vinyl.app_.sitx": "Final Vinyl.app",
            "archive.org-misc/BirdFluWAVE.sitx": "BirdFluWAVE",
            "ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.sitx": "Test Image",
            "ssokolow-stuffit-test-files/testfile.stuffit7_dlx.macx1.sitx": "testfile.txt",
            "ssokolow-stuffit-test-files/testfile.stuffit_deluxe_2009.win.sitx": "sources",
        ]
        for (path, name) in names {
            let stream = try #require(BrimstoneCorpus.stream(path), "\(path)")
            let decoded = try #require(BrimstoneCorpus.decoded[stream.name])
            #expect(StuffItXTestElement.firstCatalogName(decoded) == Array(name.utf8), "\(path)")
        }
    }

    /// Input a byte at a time, output into rooms of 1, 3, and 7 bytes, and both at once.
    @Test(needsSamples)
    func trickledAndSmallRooms() throws {
        let streams = try [
            #require(BrimstoneCorpus.stream("archive.org-macgarden-sitx/Final_Vinyl.app_.sitx")),
            #require(BrimstoneCorpus.stream(BrimstoneCorpus.mac9, catalog: false)),
            #require(BrimstoneCorpus.all.last { $0.path == BrimstoneCorpus.mac9 && !$0.isCatalog }),
        ]
        BrimstoneCorpus.check(streams, chunk: 1)
        for room in [1, 3, 7] {
            BrimstoneCorpus.check(streams, room: room)
        }
        BrimstoneCorpus.check(streams, chunk: 1, room: 1)
    }

    /// Every cut of the 664-byte data stream (71 bytes packed) and of a catalog.
    @Test(needsSamples, .timeLimit(.minutes(1)))
    func truncated() throws {
        try BrimstoneCorpus.checkTruncations(#require(BrimstoneCorpus.all.last { $0.path == BrimstoneCorpus.mac9 && !$0.isCatalog }))
        try BrimstoneCorpus.checkTruncations(#require(BrimstoneCorpus.stream("archive.org-macgarden-sitx/Tiger_Cache_Cleaner.sitx")))
    }

    /// One decoder for streams of different memory sizes and orders, a stream abandoned halfway, `reset()` repeating
    /// the last size.
    @Test(needsSamples)
    func resetAndReuse() throws {
        let catalog = try #require(BrimstoneCorpus.stream("archive.org-macgarden-sitx/Final_Vinyl.app_.sitx"))
        let data = try #require(BrimstoneCorpus.stream(BrimstoneCorpus.mac9, catalog: false))
        let expected = try #require(BrimstoneCorpus.decoded[catalog.name])
        var decoder = StuffItBrimstoneDecoder()
        #expect(try brimstoneDecode(catalog.packed, size: catalog.size, with: &decoder) == expected)
        let dataDecoded = try brimstoneDecode(data.packed, size: data.size, with: &decoder)
        #expect(CRC32.checksum(dataDecoded.span.bytes) == data.crc)
        #expect(try brimstoneDecode(catalog.packed, size: catalog.size, with: &decoder) == expected)

        // Halfway through, then a reset with the same size.
        decoder.reset(decodedSize: catalog.size)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 100, alignment: 16)
        defer { buffer.deallocate() }
        var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
        let progress = try catalog.packed.span.bytes.extracting(0..<(catalog.packed.count / 2)).withUnsafeBytes { input throws(BytesError) in
            try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: .none)
        }
        #expect(progress.status == .needsOutput)
        #expect(span.finalize(for: buffer) == 100)
        decoder.reset()
        var out: [UInt8] = []
        var offset = 0
        while !decoder.isFinished {
            var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
            let progress = try catalog.packed.span.bytes.extracting(offset...).withUnsafeBytes { input throws(BytesError) in
                try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: .finish)
            }
            out += buffer[..<span.finalize(for: buffer)]
            offset += progress.consumed
        }
        #expect(out == expected)
    }

    /// A stream asking for more memory than the limit throws `.limitExceeded`; one within it decodes.
    @Test(needsSamples)
    func memoryLimit() throws {
        let catalog = try #require(BrimstoneCorpus.stream(BrimstoneCorpus.mac9))
        let data = try #require(BrimstoneCorpus.stream(BrimstoneCorpus.mac9, catalog: false))
        #expect(catalog.packed[0] == 16 && data.packed[0] == 24)
        var limited = StuffItBrimstoneDecoder(maximumMemory: (1 << 16) - 1)
        #expect(throws: BytesError.limitExceeded) { _ = try brimstoneDecode(catalog.packed, size: catalog.size, with: &limited) }
        var decoder = StuffItBrimstoneDecoder(maximumMemory: 1 << 16)
        #expect(try brimstoneDecode(catalog.packed, size: catalog.size, with: &decoder) == BrimstoneCorpus.decoded[catalog.name])
        #expect(throws: BytesError.limitExceeded) { _ = try brimstoneDecode(data.packed, size: data.size, with: &decoder) }
        // The limit is checked before the order and size are acted on, and the decoder is reusable after.
        #expect(try brimstoneDecode(catalog.packed, size: catalog.size, with: &decoder) == BrimstoneCorpus.decoded[catalog.name])
    }

    /// Parameter bytes out of range, a model too small to start, and empty input.
    @Test func malformedParameters() throws {
        let body = [UInt8](repeating: 0x5A, count: 32)
        for header: [UInt8] in [[32, 16], [255, 16], [16, 0], [16, 1], [16, 65], [16, 255], [0, 4], [10, 64]] {
            #expect(throws: BytesError.invalidValue, "\(header)") { _ = try brimstoneDecode(header + body, size: 100) }
        }
        #expect(throws: BytesError.insufficientData) { _ = try brimstoneDecode([], size: 100) }
        #expect(throws: BytesError.insufficientData) { _ = try brimstoneDecode([16], size: 100) }
        #expect(throws: BytesError.insufficientData) { _ = try brimstoneDecode([16, 16, 0], size: 100) }
        // A size of 0 ends at once, reading nothing.
        #expect(try brimstoneDecode([32, 0], size: 0).isEmpty)
    }

    /// Without a stated size, the stream ends at its end escape: what comes before it is the stream's data.
    @Test(needsSamples)
    func unknownSize() throws {
        // StuffIt writes the end escape after the data: catalogs and data streams end exactly at their sizes.
        let streams = BrimstoneCorpus.all.filter { $0.path == BrimstoneCorpus.mac9 }
        #expect(streams.count == 3)
        for stream in streams {
            let expected = try #require(BrimstoneCorpus.decoded[stream.name])
            #expect(try brimstoneDecode(stream.packed, size: nil) == expected, "\(stream.name)")
            #expect(try brimstoneDecode(stream.packed, size: nil, chunk: 3, room: 5) == expected, "\(stream.name)")
        }
    }

    /// Random streams and a stream with each byte changed: errors or output, never a trap.
    @Test(needsSamples)
    func garbage() throws {
        let stream = try #require(BrimstoneCorpus.all.last { $0.path == BrimstoneCorpus.mac9 && !$0.isCatalog })
        BrimstoneCorpus.checkGarbage(stream, randomStreams: 200, seed: 0xB215)
    }
}

@Suite(.bulk) struct StuffItBrimstoneBulkTests {
    /// Every stream in odd pieces and rooms.
    @Test(StuffItBrimstoneDecoderTests.needsSamples)
    func allStreamsInPieces() {
        BrimstoneCorpus.check(BrimstoneCorpus.all, chunk: 997, room: 4093)
        BrimstoneCorpus.check(BrimstoneCorpus.all, chunk: 13, room: 61)
    }

    /// Every cut of every stream up to 2 KiB packed.
    @Test(StuffItBrimstoneDecoderTests.needsSamples)
    func truncatedEverywhere() {
        for stream in BrimstoneCorpus.all where stream.packed.count <= 2048 {
            BrimstoneCorpus.checkTruncations(stream)
        }
    }

    /// Thousands of random streams, and every stream's bytes changed one at a time.
    @Test(StuffItBrimstoneDecoderTests.needsSamples)
    func garbage() {
        for (index, stream) in BrimstoneCorpus.all.enumerated() {
            BrimstoneCorpus.checkGarbage(stream, randomStreams: 100, seed: UInt64(index))
        }
    }
}
