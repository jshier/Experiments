import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import StuffItTestArchives
import Testing

/// Decodes `stream` with `decoder` (reset first), `chunk` bytes of input and `room` bytes of output at a time, the last
/// input with `.finish` if `finishes`; without it the stream must end itself (its end flag or the stated size), and
/// needing input after all of it throws `.insufficientData`.
func arsenicDecode(
    _ stream: [UInt8], size: Int?, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true,
    with decoder: inout StuffItArsenicDecoder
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

/// The stuffit-samples set's Arsenic forks: StuffIt 5 archives' (and Mac self-extractors' data forks'), unencrypted.
enum ArsenicCorpus {
    static let directory = TestData.directory(set: "stuffit-samples")
    static let small = "archive.org-mg-icons/3D-FloppyMaker_1.0.sit"
    static let available = FileManager.default.fileExists(atPath: directory.appending(path: small).path(percentEncoded: false))

    struct Fork {
        var name: String
        var archive: String
        var fork: StuffItTestFork
        var packed: [UInt8]
    }

    /// Every StuffIt 5 archive's unencrypted Arsenic forks, or those of `paths`.
    static func forks(in paths: [String]? = nil) throws -> [Fork] {
        let files = try paths ?? FileManager.default.subpathsOfDirectory(atPath: directory.path(percentEncoded: false)).sorted()
        var forks: [Fork] = []
        for path in files {
            guard let data = FileManager.default.contents(atPath: directory.appending(path: path).path(percentEncoded: false)),
                  data.count >= 100 else { continue }
            let bytes = [UInt8](data)
            for fork in StuffItTestFork.stuffIt5Forks(bytes) ?? [] where fork.method == 15 && !fork.encrypted {
                forks.append(Fork(name: "\(path) \(fork.fork) \(fork.range.lowerBound)", archive: path, fork: fork, packed: Array(bytes[fork.range])))
            }
        }
        return forks
    }

    /// Decodes each fork (input in `chunk`-byte pieces, output in `room`-byte pieces; with its size or none, with
    /// `.finish` or not) and checks its size; the decoder checks the stream's CRC-32.
    static func check(_ forks: [Fork], chunk: Int = .max, room: Int = 1 << 16, sized: Bool = true, finishes: Bool = true) {
        var decoder = StuffItArsenicDecoder()
        for fork in forks {
            do {
                let decoded = try arsenicDecode(
                    fork.packed, size: sized ? fork.fork.size : nil, chunk: chunk, room: room, finishes: finishes, with: &decoder
                )
                #expect(decoded.count == fork.fork.size, "\(fork.name)")
            } catch {
                Issue.record("\(fork.name): \(error)")
            }
        }
    }
}

@Suite struct StuffItArsenicDecoderTests {
    static let enabled = ArsenicCorpus.available

    /// Two small archives' forks (one decoder for all: short streams after long ones): whole, and in pieces of 7 and
    /// 1000 bytes, with and without `.finish` and a size; the small ones a byte at a time into 7 bytes of room.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func samples() throws {
        let forks = try ArsenicCorpus.forks(in: [ArsenicCorpus.small, "archive.org-mg-icons/clip2icns.sit"])
        #expect(forks.count >= 4)
        for (chunk, sized, finishes) in [(Int.max, true, true), (Int.max, false, false), (7, false, true), (7, true, false), (1000, true, true), (1000, false, false)] {
            ArsenicCorpus.check(forks, chunk: chunk, room: 4093, sized: sized, finishes: finishes)
        }
        let small = forks.filter { $0.packed.count < 4000 }
        ArsenicCorpus.check(small, chunk: 1, room: 7, sized: false, finishes: false)
        ArsenicCorpus.check(small, chunk: 1, room: 7)
    }

    /// The fast set's fork for cuts and corruption: 3D-FloppyMaker's smallest Arsenic fork.
    static func smallFork() throws -> ArsenicCorpus.Fork {
        try #require(ArsenicCorpus.forks(in: [ArsenicCorpus.small]).min { $0.packed.count < $1.packed.count })
    }

    /// Cut in the first 64 bytes, every 13th byte, and the last 32: see ``checkTruncations(_:every:)``.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"), .timeLimit(.minutes(1)))
    func truncated() throws {
        try Self.checkTruncations(Self.smallFork(), every: 13)
    }

    /// Cut at `cuts` of a fork (each of the first 64 bytes and the last 32 too), the input ended there: it throws
    /// `.insufficientData`, never traps, loops, or decodes garbage, unless the cut leaves only bits the decoder never
    /// reads (then the output is the whole fork's).
    static func checkTruncations(_ fork: ArsenicCorpus.Fork, every step: Int) {
        let stream = fork.packed
        var decoder = StuffItArsenicDecoder()
        let expected = try? arsenicDecode(stream, size: fork.fork.size, with: &decoder)
        let cuts = Set(0..<min(64, stream.count)).union(stride(from: 0, to: stream.count, by: step))
            .union(max(0, stream.count - 32)..<stream.count)
        for cut in cuts.sorted() {
            let piece = Array(stream[..<cut])
            for size in [nil, fork.fork.size] {
                do {
                    let decoded = try arsenicDecode(piece, size: size, chunk: 5, room: 9, with: &decoder)
                    #expect(decoded == expected && stream.count - cut <= 4, "cut at \(cut) of \(stream.count) decoded")
                } catch {
                    #expect(error == .insufficientData, "cut at \(cut) of \(stream.count)")
                }
                // Without `.finish`, the stream never finishes: it asks for more.
                #expect(throws: BytesError.insufficientData, "cut at \(cut), no finish") {
                    _ = try arsenicDecode(piece, size: size, finishes: false, with: &decoder)
                }
            }
        }
    }

    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func malformed() throws {
        let fork = try Self.smallFork()
        var decoder = StuffItArsenicDecoder()
        // The CRC-32 is the stream's last field: a bit flipped 6 bytes from the end changes it, not the output (the last
        // bytes hold the coder's last bits, some of which change no symbol).
        var badCRC = fork.packed
        badCRC[badCRC.count - 6] ^= 0x10
        #expect(throws: BytesError.checksumMismatch) { _ = try arsenicDecode(badCRC, size: fork.fork.size, with: &decoder) }
        // A block size past the limit, before anything is allocated for it.
        var small = StuffItArsenicDecoder(maximumBlockSize: 1 << 9)
        #expect(small.maximumBlockSize == 1 << 9)
        #expect(throws: BytesError.limitExceeded) { _ = try arsenicDecode(fork.packed, size: fork.fork.size, with: &small) }
        // Garbage: a code past the range (the first 26 bits at 2^25 or more), and a wrong signature.
        #expect(throws: BytesError.invalidValue) { _ = try arsenicDecode([UInt8](repeating: 0xFF, count: 64), size: 100, with: &decoder) }
        var rng = SplitMix64(seed: 0x5115_0001)
        let garbage = (0..<4096).map { _ in UInt8(truncatingIfNeeded: rng.next() & 0x7F) }
        #expect(throws: BytesError.invalidValue) { _ = try arsenicDecode(garbage, size: nil, with: &decoder) }
        // A failed stream keeps failing until a reset: a 512-byte block whose zero run's digits (weights 1 to 2^13) pass
        // the block at the ninth. Without the latch, each later call added a digit to the kept count and filled past
        // the block (the review's probe: a heap overflow, then `InverseBWT`'s precondition).
        let zeroRun: [UInt8] = [66, 193, 195, 95, 20, 212, 40, 247, 24, 64, 0]
        decoder.reset(decodedSize: nil)
        var room = [UInt8](repeating: 0, count: 1 << 16)
        room.withUnsafeMutableBytes { buffer in
            for call in 0..<20 {
                // Unsafe: an output span over the array's bytes. Safe: the array outlives the call.
                var output = unsafe OutputRawSpan(buffer: buffer, initializedCount: 0)
                let input = call == 0 ? zeroRun : []
                #expect(throws: BytesError.invalidValue, "call \(call)") { _ = try decoder.decompress(input.span.bytes, into: &output) }
                _ = unsafe output.finalize(for: buffer)
            }
        }
        // The decoder is fine after a reset: the fork again.
        #expect(try arsenicDecode(fork.packed, size: fork.fork.size, with: &decoder).count == fork.fork.size)
        // Size 0: nothing read, nothing written.
        #expect(try arsenicDecode([], size: 0, with: &decoder) == [])
    }

    /// The same bytes as `unar` (The Unarchiver's command-line tool) extracts: two archives of one file each, data and
    /// resource forks.
    @Test(.enabled(if: enabled && ExternalTool.locate("unar") != nil, "needs the StuffIt samples and unar"))
    func matchesUnar() throws {
        let unar = try #require(ExternalTool.locate("unar"))
        var decoder = StuffItArsenicDecoder()
        for archive in ["archive.org-Macintosh_Garden_Apps_V_2016/Visite_Guidee.image_.sit", "archive.org-Macintosh_Garden_Apps_Collection_Y/Yorick_Langauge_Reference.pdf.sit"] {
            let directory = try TemporaryDirectory(prefix: "ArsenicUnar")
            defer { directory.remove() }
            try ExternalTool.run(unar, ["-q", "-f", "-o", directory.url.path, ArsenicCorpus.directory.appending(path: archive).path])
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.url.path)
            #expect(names.count == 1, "\(archive): \(names)")
            let file = try #require(names.first.map { directory.url.appending(path: $0).path })
            let forks = try ArsenicCorpus.forks(in: [archive])
            #expect(!forks.isEmpty)
            for fork in forks {
                let path = fork.fork.fork == "rsrc" ? file + "/..namedfork/rsrc" : file
                let reference = try [UInt8](Data(contentsOf: URL(filePath: path)))
                #expect(try arsenicDecode(fork.packed, size: fork.fork.size, with: &decoder) == reference, "\(fork.name)")
            }
        }
    }
}

@Suite(.bulk) struct StuffItArsenicBulkTests {
    /// Every Arsenic fork of every StuffIt 5 archive in the set (and Mac self-extractor), whole with sizes; in odd
    /// pieces without sizes or `.finish`.
    @Test(.enabled(if: ArsenicCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func allForks() throws {
        let forks = try ArsenicCorpus.forks()
        #expect(forks.count >= 600) // 617 in December 2026, 11.5 MB decoded.
        ArsenicCorpus.check(forks)
        ArsenicCorpus.check(forks, chunk: 997, room: 4093, sized: false, finishes: false)
    }

    /// Every cut of the fast test's archive's largest fork (6 KB compressed, 16.7 KB decoded).
    @Test(.enabled(if: ArsenicCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func truncatedEverywhere() throws {
        let fork = try #require(ArsenicCorpus.forks(in: [ArsenicCorpus.small]).max { $0.packed.count < $1.packed.count })
        StuffItArsenicDecoderTests.checkTruncations(fork, every: 1)
    }
}
