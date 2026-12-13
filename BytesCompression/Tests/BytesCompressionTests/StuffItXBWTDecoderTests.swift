import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import StuffItTestArchives
import Testing

/// StuffIt X's block sorters, as the tests drive them.
protocol StuffItXBWTDecoder: ByteTransform, ~Copyable where Failure == BytesError {
    init(maximumBlockSize: Int)
    mutating func reset(decodedSize: Int?)
    var isFinished: Bool { get }
    var maximumBlockSize: Int { get }
}

extension StuffItCyanideDecoder: StuffItXBWTDecoder {}
extension StuffItIronDecoder: StuffItXBWTDecoder {}

/// Decodes `stream` with `decoder` (reset first), `chunk` bytes of input and `room` bytes of output at a time, the last
/// input with `.finish` if `finishes`; without it the stream must end itself (its end marker or the stated size), and
/// needing input after all of it throws `.insufficientData`.
func stuffItXDecode<D: StuffItXBWTDecoder & ~Copyable>(
    _ stream: [UInt8], size: Int?, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true, with decoder: inout D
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
        if progress.status == .finished {
            let finished = decoder.isFinished
            #expect(finished)
            return out
        }
        if progress.status == .needsInput && offset == stream.count { throw .insufficientData }
        // The progress rule: given input or room, a call consumes or produces, or needs input it has all taken.
        #expect(progress.consumed > 0 || count > 0 || (progress.status == .needsInput && offset == end))
    }
}

/// ``stuffItXDecode(_:size:chunk:room:finishes:with:)``'s output or error, for expectations (which can't capture a
/// noncopyable decoder).
func stuffItXOutcome<D: StuffItXBWTDecoder & ~Copyable>(
    _ stream: [UInt8], size: Int?, chunk: Int = .max, finishes: Bool = true, with decoder: inout D
) -> Result<[UInt8], BytesError> {
    do throws(BytesError) {
        return try .success(stuffItXDecode(stream, size: size, chunk: chunk, finishes: finishes, with: &decoder))
    } catch {
        return .failure(error)
    }
}

/// The stuffit-samples set's StuffIt X streams of Cyanide (compression 1) and Iron (6), unencrypted and without
/// preprocessing.
enum StuffItXCorpus {
    static let directory = TestData.directory(set: "stuffit-samples")
    static let small = "ssokolow-stuffit-test-files/testfile.stuffit7_dlx.mac9.sitx"
    static let available = FileManager.default.fileExists(atPath: directory.appending(path: small).path(percentEncoded: false))

    struct Stream {
        var name: String
        var stream: StuffItXTestStream
    }

    /// Every `.sitx` archive's streams of `compression`, or those of `paths`; each distinct stream once.
    static func streams(compression: Int, in paths: [String]? = nil) throws -> [Stream] {
        let files = try paths ?? FileManager.default.subpathsOfDirectory(atPath: directory.path(percentEncoded: false))
            .filter { $0.hasSuffix(".sitx") }.sorted()
        var streams: [Stream] = []
        var seen: Set<[UInt8]> = []
        for path in files {
            guard let data = FileManager.default.contents(atPath: directory.appending(path: path).path(percentEncoded: false))
            else { continue }
            for stream in StuffItXTestStream.streams([UInt8](data)) ?? []
                where stream.compression == compression && stream.encryption == nil && stream.preprocessing == nil {
                guard seen.insert(stream.packed).inserted else { continue }
                streams.append(Stream(name: "\(path) \(stream.offset)", stream: stream))
            }
        }
        return streams
    }

    /// Decodes each stream (input in `chunk`-byte pieces, output in `room`-byte pieces; with its size or none, with
    /// `.finish` or not) and checks its size and CRC-32.
    static func check<D: StuffItXBWTDecoder & ~Copyable>(
        _ streams: [Stream], chunk: Int = .max, room: Int = 1 << 16, sized: Bool = true, finishes: Bool = true, with decoder: inout D
    ) {
        for item in streams {
            do {
                let decoded = try stuffItXDecode(
                    item.stream.packed, size: sized ? item.stream.size : nil, chunk: chunk, room: room, finishes: finishes, with: &decoder
                )
                #expect(decoded.count == item.stream.size, "\(item.name)")
                #expect(CRC32.checksum(decoded.span.bytes) == item.stream.crc, "\(item.name)")
            } catch {
                Issue.record("\(item.name): \(error)")
            }
        }
    }

    /// Cut at `cuts` of a stream (each of the first 64 bytes and the last 32 too), the input ended there: it throws
    /// `.insufficientData`, never traps, loops, or decodes garbage, unless the cut leaves only the end marker (then
    /// the output is the whole stream's, with its size).
    static func checkTruncations<D: StuffItXBWTDecoder & ~Copyable>(_ item: Stream, every step: Int, with decoder: inout D) {
        let stream = item.stream.packed
        let expected = try? stuffItXDecode(stream, size: item.stream.size, with: &decoder)
        #expect(expected?.count == item.stream.size)
        let cuts = Set(0..<min(64, stream.count)).union(stride(from: 0, to: stream.count, by: step))
            .union(max(0, stream.count - 32)..<stream.count)
        for cut in cuts.sorted() {
            let piece = Array(stream[..<cut])
            for size in [nil, item.stream.size] {
                do {
                    let decoded = try stuffItXDecode(piece, size: size, chunk: 5, room: 9, with: &decoder)
                    #expect(decoded == expected && size != nil && stream.count - cut <= 1, "cut at \(cut) of \(stream.count) decoded")
                } catch {
                    #expect(error == .insufficientData, "cut at \(cut) of \(stream.count)")
                }
                // Without `.finish`, a cut stream never finishes: it asks for more.
                if size == nil {
                    let outcome = stuffItXOutcome(piece, size: size, finishes: false, with: &decoder)
                    #expect(outcome == .failure(.insufficientData), "cut at \(cut), no finish")
                }
            }
        }
    }
}

@Suite struct StuffItXBWTDecoderTests {
    static let enabled = StuffItXCorpus.available

    /// The small test archive's Cyanide streams (one decoder for all: short streams after long ones): whole, and in
    /// pieces of 7 and 1000 bytes, with and without `.finish` and a size, a byte at a time into 7 bytes of room.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func cyanideSamples() throws {
        let streams = try StuffItXCorpus.streams(compression: 1, in: [StuffItXCorpus.small, "ssokolow-stuffit-test-files/testfile.stuffit_deluxe_2009.win.backcompat.sitx"])
        #expect(streams.count >= 5)
        var decoder = StuffItCyanideDecoder()
        for (chunk, sized, finishes) in [(Int.max, true, true), (Int.max, false, false), (7, false, true), (7, true, false), (1000, true, true)] {
            StuffItXCorpus.check(streams, chunk: chunk, room: 4093, sized: sized, finishes: finishes, with: &decoder)
        }
        StuffItXCorpus.check(streams, chunk: 1, room: 7, sized: false, finishes: false, with: &decoder)
        StuffItXCorpus.check(streams, chunk: 1, room: 7, with: &decoder)
    }

    /// The small Iron streams (BWT and ST4 blocks) as Cyanide's.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func ironSamples() throws {
        let streams = try StuffItXCorpus.streams(compression: 6, in: [
            "ssokolow-stuffit-test-files/testfile.stuffit_deluxe_2009.win.sitx", "archive.org-macgarden-sitx/AquaX_III_1.3_Folder.sitx",
        ]).filter { $0.stream.packed.count < 100_000 }
        #expect(streams.count >= 5)
        var decoder = StuffItIronDecoder()
        for (chunk, sized, finishes) in [(Int.max, true, true), (Int.max, false, false), (7, false, true), (7, true, false), (1000, true, true)] {
            StuffItXCorpus.check(streams, chunk: chunk, room: 4093, sized: sized, finishes: finishes, with: &decoder)
        }
        let small = streams.filter { $0.stream.packed.count < 2000 }
        StuffItXCorpus.check(small, chunk: 1, room: 7, sized: false, finishes: false, with: &decoder)
        StuffItXCorpus.check(small, chunk: 1, room: 7, with: &decoder)
    }

    /// Cut in the first 64 bytes, every 7th byte, and the last 32, of a small stream of each.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"), .timeLimit(.minutes(1)))
    func truncated() throws {
        let cyanide = try #require(StuffItXCorpus.streams(compression: 1, in: [StuffItXCorpus.small]).first { $0.stream.size == 2694 })
        var cyanideDecoder = StuffItCyanideDecoder()
        StuffItXCorpus.checkTruncations(cyanide, every: 7, with: &cyanideDecoder)
        let iron = try #require(StuffItXCorpus.streams(compression: 6, in: ["archive.org-macgarden-sitx/AquaX_III_1.3_Folder.sitx"])
            .first { $0.stream.size == 3386 })
        var ironDecoder = StuffItIronDecoder()
        StuffItXCorpus.checkTruncations(iron, every: 7, with: &ironDecoder)
    }

    /// Block limits, garbage, and reuse after errors.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func malformed() throws {
        let cyanide = try #require(StuffItXCorpus.streams(compression: 1, in: [StuffItXCorpus.small]).first { $0.stream.size == 44549 })
        let iron = try #require(StuffItXCorpus.streams(compression: 6, in: ["archive.org-macgarden-sitx/AquaX_III_1.3_Folder.sitx"])
            .first { $0.stream.size == 3386 })
        // A block size past the limit, before anything is allocated for it.
        var smallCyanide = StuffItCyanideDecoder(maximumBlockSize: 100)
        let limit = smallCyanide.maximumBlockSize
        #expect(limit == 100)
        var outcome = stuffItXOutcome(cyanide.stream.packed, size: cyanide.stream.size, with: &smallCyanide)
        #expect(outcome == .failure(.limitExceeded))
        var smallIron = StuffItIronDecoder(maximumBlockSize: 100)
        outcome = stuffItXOutcome(iron.stream.packed, size: iron.stream.size, with: &smallIron)
        #expect(outcome == .failure(.limitExceeded))
        // Garbage: a wrong marker; random bytes (each throws, never traps or hangs).
        var cyanideDecoder = StuffItCyanideDecoder()
        var ironDecoder = StuffItIronDecoder()
        outcome = stuffItXOutcome([0, 0x12] + [UInt8](repeating: 0, count: 600), size: nil, with: &cyanideDecoder)
        #expect(outcome == .failure(.invalidValue))
        var rng = SplitMix64(seed: 0x5117_0001)
        for length in [16, 600, 4096] {
            for _ in 0..<20 {
                let garbage = (0..<length).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
                for prefix in [[], [0x16, 0x77, 0, 0, 1, 0, 0, 0, 0, 0, 0xFF]] as [[UInt8]] {
                    _ = try? stuffItXDecode(prefix + garbage, size: nil, with: &cyanideDecoder)
                }
                _ = try? stuffItXDecode(garbage, size: nil, with: &ironDecoder)
                // A plausible Iron start (the samples' fields), then garbage.
                _ = try? stuffItXDecode(Array(iron.stream.packed.prefix(12)) + garbage, size: nil, with: &ironDecoder)
            }
        }
        // Corrupt bytes in the middle: an error or wrong output, never a trap or hang.
        for position in stride(from: 12, to: iron.stream.packed.count, by: 37) {
            var bad = iron.stream.packed
            bad[position] ^= 0x5A
            _ = try? stuffItXDecode(bad, size: nil, with: &ironDecoder)
        }
        for position in stride(from: 14, to: cyanide.stream.packed.count, by: 23) {
            var bad = cyanide.stream.packed
            bad[position] ^= 0x5A
            _ = try? stuffItXDecode(bad, size: nil, with: &cyanideDecoder)
        }
        // The decoders are fine after errors: the streams again, and size 0 (nothing read, nothing written).
        let cyanideAgain = try stuffItXDecode(cyanide.stream.packed, size: cyanide.stream.size, with: &cyanideDecoder)
        #expect(CRC32.checksum(cyanideAgain.span.bytes) == cyanide.stream.crc)
        let ironAgain = try stuffItXDecode(iron.stream.packed, size: iron.stream.size, with: &ironDecoder)
        #expect(CRC32.checksum(ironAgain.span.bytes) == iron.stream.crc)
        // Crafted: Cyanide's empty block, then the end marker; Iron's fields (all 0), a stored block of "abc", then the
        // end bit. Whole, and a byte at a time without `.finish` (both end themselves).
        let empty: [UInt8] = [0x16, 0x77, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF]
        outcome = stuffItXOutcome(empty, size: nil, with: &cyanideDecoder)
        #expect(outcome == .success([]))
        outcome = stuffItXOutcome(empty, size: nil, chunk: 1, finishes: false, with: &cyanideDecoder)
        #expect(outcome == .success([]))
        let stored: [UInt8] = [0xA8, 0xAA, 0x0A, 0x30, 0x61, 0x62, 0x63, 0x01]
        outcome = stuffItXOutcome(stored, size: nil, with: &ironDecoder)
        #expect(outcome == .success(Array("abc".utf8)))
        outcome = stuffItXOutcome(stored, size: nil, chunk: 1, finishes: false, with: &ironDecoder)
        #expect(outcome == .success(Array("abc".utf8)))
        outcome = stuffItXOutcome(Array(stored.dropLast()), size: nil, with: &ironDecoder)
        #expect(outcome == .failure(.insufficientData))
        outcome = stuffItXOutcome([], size: 0, with: &cyanideDecoder)
        #expect(outcome == .success([]))
        outcome = stuffItXOutcome([], size: 0, with: &ironDecoder)
        #expect(outcome == .success([]))
        // A stated size short of the stream: output stops there.
        let short = try stuffItXDecode(cyanide.stream.packed, size: 1000, with: &cyanideDecoder)
        #expect(short.count == 1000)
    }

    /// After a failure, a call given the rest of a valid stream throws (the failing call's state isn't used), until a
    /// reset; and an empty block ends the stream, as XADMaster's block stream ends at a length of 0.
    @Test(.enabled(if: enabled, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func latchesAndEmptyBlocks() throws {
        let cyanide = try #require(StuffItXCorpus.streams(compression: 1, in: [StuffItXCorpus.small]).first { $0.stream.size == 2694 })
        let iron = try #require(StuffItXCorpus.streams(compression: 6, in: ["archive.org-macgarden-sitx/AquaX_III_1.3_Folder.sitx"])
            .first { $0.stream.size == 3386 })
        var cyanideDecoder = StuffItCyanideDecoder()
        cyanideDecoder.reset(decodedSize: nil)
        let cyanideAfter = errorsOfCalls([[cyanide.stream.packed[0], 0x12], Array(cyanide.stream.packed.dropFirst())], with: &cyanideDecoder)
        #expect(cyanideAfter == [.invalidValue, .invalidValue])
        var ironDecoder = StuffItIronDecoder()
        // The stream cut short with `.finish` (`.insufficientData`), then the rest: without the latch, decoding would go on.
        ironDecoder.reset(decodedSize: nil)
        let ironAfter = errorsOfCalls([Array(iron.stream.packed.prefix(40)), Array(iron.stream.packed.dropFirst(40))], with: &ironDecoder)
        #expect(ironAfter == [.insufficientData, .invalidValue])
        // After a reset, the streams decode.
        let again = try stuffItXDecode(cyanide.stream.packed, size: cyanide.stream.size, with: &cyanideDecoder)
        #expect(CRC32.checksum(again.span.bytes) == cyanide.stream.crc)

        // An empty Cyanide block (marker, size 0, origin 0, no symbols, the coder's 4 bytes) before a real stream's
        // blocks: the stream ends there.
        let empty: [UInt8] = [0x77, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        let early = [cyanide.stream.packed[0]] + empty + cyanide.stream.packed.dropFirst()
        let outcome = stuffItXOutcome(early, size: nil, chunk: early.count - 1, finishes: false, with: &cyanideDecoder)
        #expect(outcome == .success([]))
    }
}

@Suite(.bulk) struct StuffItXBWTBulkTests {
    /// Every Cyanide and Iron stream of every `.sitx` archive in the set: whole with sizes; in odd pieces without sizes
    /// or `.finish`.
    @Test(.enabled(if: StuffItXCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func allStreams() throws {
        let cyanide = try StuffItXCorpus.streams(compression: 1)
        #expect(cyanide.count >= 13)
        var cyanideDecoder = StuffItCyanideDecoder()
        StuffItXCorpus.check(cyanide, with: &cyanideDecoder)
        StuffItXCorpus.check(cyanide, chunk: 997, room: 4093, sized: false, finishes: false, with: &cyanideDecoder)
        let iron = try StuffItXCorpus.streams(compression: 6)
        #expect(iron.count >= 8)
        var ironDecoder = StuffItIronDecoder()
        StuffItXCorpus.check(iron, with: &ironDecoder)
        StuffItXCorpus.check(iron, chunk: 997, room: 4093, sized: false, finishes: false, with: &ironDecoder)
    }

    /// Every cut of the fast tests' streams.
    @Test(.enabled(if: StuffItXCorpus.available, "no StuffIt samples: Tools/test-data fetch stuffit-samples"))
    func truncatedEverywhere() throws {
        let cyanide = try #require(StuffItXCorpus.streams(compression: 1, in: [StuffItXCorpus.small]).first { $0.stream.size == 2694 })
        var cyanideDecoder = StuffItCyanideDecoder()
        StuffItXCorpus.checkTruncations(cyanide, every: 1, with: &cyanideDecoder)
        let iron = try #require(StuffItXCorpus.streams(compression: 6, in: ["archive.org-macgarden-sitx/AquaX_III_1.3_Folder.sitx"])
            .first { $0.stream.size == 3386 })
        var ironDecoder = StuffItIronDecoder()
        StuffItXCorpus.checkTruncations(iron, every: 1, with: &ironDecoder)
    }
}

/// The errors of consecutive `.finish` calls, one per input (`nil` for one that didn't throw): after one throws, the
/// rest must throw `.invalidValue` until a reset (the decoders' latch).
func errorsOfCalls<D: ByteTransform & ~Copyable>(_ inputs: [[UInt8]], with decoder: inout D) -> [BytesError?] where D.Failure == BytesError {
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 16, alignment: 16)
    defer { buffer.deallocate() }
    var errors: [BytesError?] = []
    for input in inputs {
        var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
        do throws(BytesError) {
            _ = try input.span.bytes.withUnsafeBytes { bytes throws(BytesError) in
                try decoder.transform(RawSpan(_unsafeBytes: bytes), into: &span, flush: .finish)
            }
            errors.append(nil)
        } catch {
            errors.append(error)
        }
        _ = span.finalize(for: buffer)
    }
    return errors
}
