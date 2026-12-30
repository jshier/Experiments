import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTestSupport
import CabinetTestArchives
import FuzzCore
import InflaterFixtures
import LHATestArchives
import PKZIPTestArchives
import RAR5TestArchives
import StuffItTestArchives

/// BytesCompression's decoders: each whole, whole into just enough room, and in steps of odd sizes, twice, all to be the same; and against a reference
/// where there is one.
enum Codecs {
    /// More dictionary than this is refused: larger windows are mapped, where AddressSanitizer doesn't look.
    static let mostDictionary = 4 << 20

    static let targets: [FuzzTarget] = [
        codec("deflate") {
            _ in .deflate(.raw)
        } seeds: {
            deflateSeeds(.raw, -15)
        } reference: {
            .init($0, .zlib(-15))
        },
        codec("zlib", { _ in .deflate(.zlib) }, seeds: { deflateSeeds(.zlib, 15) }, reference: { .init($0, .zlib(15)) }, repair: Repairs.zlib),
        codec("gzip", { _ in .deflate(.gzip) }, seeds: { deflateSeeds(.gzip, 31) }, reference: { .init($0, .gzip) }, repair: Repairs.gzip),
        codec("deflate64") {
            _ in .deflate64
        } seeds: {
            samples.map { CodecHeader.bytes(size: nil) + Zlib.compress($0) }
        },
        codec("brotli") {
            _ in .brotli
        } seeds: {
            samples.flatMap { sample in [0, 1, 5, 9].map { CodecHeader.bytes(size: nil) + encoded(sample, .brotli(quality: $0)) } }
        } reference: {
            .init($0, .brotli)
        },
        codec("zstd", { .zstd(maximumWindowSize: mostDictionary * 2, sizeHint: $0.statesSize ? $0.size : nil) }, seeds: {
            samples.flatMap { sample in [1, 3, 4].map { CodecHeader.bytes(size: nil) + encoded(sample, .zstd(level: $0)) } }
        }, reference: { .init($0, .zstd) }, dictionary: [[0x28, 0xB5, 0x2F, 0xFD], [0x50, 0x2A, 0x4D, 0x18]]),
        codec("bzip2", { _ in .bzip2 }, seeds: { samples.map { CodecHeader.bytes(size: nil) + References.bzip2Encoded($0) } }, reference: { .init($0, .bzip2) },
              dictionary: [[0x31, 0x41, 0x59, 0x26, 0x53, 0x59], [0x17, 0x72, 0x45, 0x38, 0x50, 0x90], Array("BZh1".utf8)]),
        codec("lzma") { header in
            guard let properties = try? LZMAProperties(byte: UInt8(header.variant), dictionarySize: 1 << 16) else { return nil }
            return .lzma(properties, uncompressedSize: header.statesSize ? header.size : nil, endsWithMarker: header.cuts & 1 != 0)
        } seeds: {
            samples.flatMap { sample in
                [(3, 0, 2), (0, 2, 0), (8, 4, 4)].filter { $0.0 + $0.1 <= 4 }.map { bits in
                    CodecHeader.bytes(variant: (bits.2 * 5 + bits.1) * 9 + bits.0, size: sample.count, cuts: 2)
                        + References.lzmaEncoded(sample, isLZMA2: false, literalContextBits: UInt32(bits.0), literalPositionBits: UInt32(bits.1), positionBits: UInt32(bits.2))
                }
            }
        },
        codec("lzma2") {
            .lzma2(dictionarySize: 1 << 16, sizeHint: $0.statesSize ? $0.size : nil)
        } seeds: {
            samples.map { CodecHeader.bytes(size: nil) + References.lzmaEncoded($0, isLZMA2: true) }
        },
        codec("xz", { .xz(sizeHint: $0.statesSize ? $0.size : nil) }, seeds: {
            samples.flatMap { sample in [.init(1), .init(4), .init(10), .init(0)].map { CodecHeader.bytes(size: nil) + References.xzEncoded(sample, check: $0) } }
        }, reference: { .init($0, .xz) }, repair: Repairs.xz),
        codec("lzip") {
            _ in .lzip
        } seeds: {
            samples.map { CodecHeader.bytes(size: nil) + Repairs.lzipMember(References.lzmaEncoded($0, isLZMA2: false, isMarked: true), of: $0) }
        },
        codec("lzfse", { _ in .lzfse }, seeds: { samples.map { CodecHeader.bytes(size: nil) + encoded($0, .lzfse) } + appleSeeds(.lzfse) }, reference: { .init($0, .apple(.lzfse)) },
              dictionary: ["bvx2", "bvx1", "bvxn", "bvx-", "bvx$"].map { Array($0.utf8) }),
        codec("lzvn") {
            _ in .lzvn
        } seeds: {
            samples.map { CodecHeader.bytes(size: nil) + encoded($0, .lzvn) }
        } reference: {
            .init($0, .apple(.lzvnRaw))
        },
        codec("lzbitmap") {
            _ in .lzbitmap
        } seeds: {
            samples.map { CodecHeader.bytes(size: nil) + encoded($0, .lzbitmap) } + appleSeeds(.lzbitmap)
        } reference: {
            .init($0, .apple(.lzbitmap))
        },
        codec("lzraven") {
            _ in .lzraven
        } seeds: {
            appleSeeds(.lzraven)
        } reference: {
            .init($0, .apple(.lzraven))
        },
        codec("lz4", { .lz4(framed: $0.variant & 1 != 0) }, seeds: { appleSeeds(.lz4, variant: 1) + appleSeeds(.lz4Raw) }, needsSize: { $0.variant & 1 == 0 },
              dictionary: ["bv41", "bv4-", "bv4$"].map { Array($0.utf8) }),
        codec("lz4-frame", { _ in .lz4Frame }, seeds: { samples.flatMap { Repairs.lz4Frames(of: AppleCompression.encode($0, .lz4Raw), size: $0.count) }.map { CodecHeader.bytes(size: nil) + $0 } },
              repair: Repairs.lz4Frame, dictionary: [[0x04, 0x22, 0x4D, 0x18], [0x50, 0x2A, 0x4D, 0x18]]),
        codec("lzw") {
            _ in .lzw
        } seeds: {
            samples.flatMap { sample in [0x90, 0x8C, 0x09].map { CodecHeader.bytes(size: nil) + [0x1F, 0x9D, $0] + PKZIPTestEncoder.codes(sample.prefix(400).map(Int.init)) } }
        },
        codec("stuffit") {
            stuffItCoding($0.variant).map { coding in .stuffIt(coding, decodedSize: nil) }
        } seeds: {
            stuffItSeeds()
        } sized: { header in
            stuffItCoding(header.variant).map { .stuffIt($0, decodedSize: header.size) }
        },
        codec("lha") {
            header in .lha(lhaCodings[header.variant % lhaCodings.count], decodedSize: nil)
        } seeds: {
            lhaSeeds()
        } sized: { header in
            .lha(lhaCodings[header.variant % lhaCodings.count], decodedSize: header.size)
        },
        codec("pkzip") {
            _ in nil
        } seeds: {
            pkzipCodings.enumerated().flatMap { index, coding in
                samples.map { CodecHeader.bytes(variant: index, size: $0.count) + PKZIPTestEncoder.encode($0, as: coding) }
            }
        } sized: {
            header in .pkzip(pkzipCodings[header.variant % pkzipCodings.count], decodedSize: header.size)
        },
        codec("ppmd7z") {
            header in .ppmd7z(ppmdParameters(header.variant), decodedSize: nil)
        } seeds: {
            ppmdSeeds()
        } sized: { header in
            .ppmd7z(ppmdParameters(header.variant), decodedSize: header.size)
        },
        rar5, rar4, cabinet, parallel,
    ]

    // MARK: The formats that `Decompressor` has

    /// What a reference makes of a stream that ours decoded or refused, compared.
    struct Comparison {
        enum Reference { case zlib(Int32), gzip, brotli, zstd, bzip2, xz, apple(AppleCompression.Algorithm) }

        let wrong: String?

        init(_ ours: (stream: [UInt8], decoded: Decoded, consumed: Int), _ reference: Reference) {
            wrong = Self.wrong(ours.stream, ours.decoded, ours.consumed, reference)
        }

        private static func wrong(_ stream: [UInt8], _ decoded: Decoded, _ consumed: Int, _ reference: Reference) -> String? {
            guard !stream.isEmpty else { return nil }
            // What ours says it doesn't do, and what it's told to refuse.
            if decoded == .tooLong || decoded == .failed(.unsupported) || decoded == .failed(.insufficientCapacity) { return nil }
            var ours: [UInt8]?
            if case let .bytes(bytes) = decoded { ours = bytes }
            let answer: References.Answer
            // Whether the reference stops after one of several streams.
            var isFirstOnly = false
            switch reference {
            case let .zlib(windowBits): answer = References.zlib(stream, windowBits: windowBits)
            case .gzip: (answer, isFirstOnly) = (References.zlib(stream, windowBits: 31), true)
            case .brotli: answer = References.brotli(stream)
            case .zstd: answer = References.zstd(stream)
            case .bzip2: (answer, isFirstOnly) = (References.bzip2(stream), true)
            case .xz: answer = References.xz(stream)
            // (Apple's takes a period under 8 for one that leads to the output's start, but for a chunk's last groups: BytesCompression/Benchmarks/RESULTS-lzbitmap.md.)
            case .apple(.lzbitmap): return nil
            case let .apple(algorithm):
                // (Only what ours takes: it isn't said what Apple's does with damage.)
                guard let ours, !ours.isEmpty else { return nil }
                let theirs = AppleCompression.decode(Array(stream.prefix(consumed)), capacity: CodecBody.mostOutput, algorithm)
                return CodecBody.difference(.bytes(ours), .bytes(theirs), "ours, Apple's")
            }
            guard !answer.isTooLong else { return nil }
            switch (ours, answer.bytes) {
            case (nil, nil): return nil
            case let (ours?, theirs?):
                if isFirstOnly ? !ours.starts(with: theirs) : ours != theirs { return "the reference makes \(theirs.count) other bytes, ours \(ours.count)" }
                if !isFirstOnly, let count = answer.consumed, count != consumed { return "the reference takes \(count) bytes, ours \(consumed)" }
                return nil
            case let (ours?, nil):
                // (Ours leaves what comes after a stream; some of them refuse it.)
                return consumed == stream.count ? "the reference refuses what ours decodes (\(ours.count) bytes)" : nil
            case let (nil, theirs?):
                // A second member that's damaged is only ours to see.
                if isFirstOnly { return nil }
                // (libzstd's fast loop for four streams of literals doesn't check that each is used up, as RFC 8878 §4.2.2 asks: it reads more damaged frames.)
                if case .zstd = reference { return nil }
                return "ours refuses (\(decoded)) what the reference decodes (\(theirs.count) bytes)"
            }
        }
    }

    typealias Compare = @Sendable ((stream: [UInt8], decoded: Decoded, consumed: Int)) -> Comparison

    /// A target for one of `Decompressor`'s formats.
    ///
    /// - Parameters:
    ///   - format: The format of an input without a size that it states; `nil` if there's none.
    ///   - needsSize: Whether the size goes to `decompressAll`.
    ///   - sized: The format of an input that states its size, if that's the format's to know.
    private static func codec(
        _ name: String, _ format: @escaping @Sendable (CodecHeader) -> DecompressionFormat?, seeds: @escaping @Sendable () -> [[UInt8]], reference: Compare? = nil,
        repair: (@Sendable (inout [UInt8]) -> Void)? = nil, needsSize: @escaping @Sendable (CodecHeader) -> Bool = { _ in false },
        sized: (@Sendable (CodecHeader) -> DecompressionFormat?)? = nil, dictionary: [[UInt8]] = []
    ) -> FuzzTarget {
        var target = FuzzTarget(name, seeds: seeds, repair: repair.map(behindHeader)) { _ in
            { input in
                guard let header = CodecHeader(input), let format = (header.statesSize ? sized ?? format : format)(header) else { return .fine(outputByteCount: 0) }
                return run(format, header, input.extracting(CodecHeader.byteCount...), decodedSize: needsSize(header) ? header.size : nil, reference)
            }
        }
        target.dictionary = dictionary
        return target
    }

    /// `repair` for the stream after a ``CodecHeader``.
    private static func behindHeader(_ repair: @escaping @Sendable (inout [UInt8]) -> Void) -> @Sendable (inout [UInt8]) -> Void {
        { input in
            guard input.count > CodecHeader.byteCount else { return }
            var stream = Array(input[CodecHeader.byteCount...])
            repair(&stream)
            input.replaceSubrange(CodecHeader.byteCount..., with: stream)
        }
    }

    private static func run(_ format: DecompressionFormat, _ header: CodecHeader, _ stream: RawSpan, decodedSize: Int?, _ reference: Compare?) -> FuzzOutcome {
        var decompressor = Decompressor(maximumDictionarySize: mostDictionary)
        do throws(BytesError) { try decompressor.reset(for: format) } catch { return .fine(outputByteCount: 0) }
        var consumed = 0
        var first = CodecBody.whole(capacity: CodecBody.mostOutput, filler: 0xA5) { output throws(BytesError) in
            consumed = try decompressor.decompressAll(stream, into: &output, decodedSize: decodedSize)
        }
        if first == .failed(.limitExceeded) || first == .failed(.insufficientCapacity) { first = .tooLong }
        var count = 0
        if case let .bytes(bytes) = first {
            count = bytes.count
            guard consumed >= 0, consumed <= stream.byteCount else { return .wrong("consumed \(consumed) of \(stream.byteCount)") }
            // Just enough room, by a decoder that was used before.
            var again = 0
            // (Without its size, or before it, a stream ends where its input or its end mark does, which some find out only with room for a byte more.)
            let second = CodecBody.whole(capacity: header.statesSize && header.size == count ? count : count + 1, filler: 0x5A) { output throws(BytesError) in
                again = try decompressor.decompressAll(stream, into: &output, decodedSize: count)
            }
            if let wrong = CodecBody.difference(first, second, "with a megabyte of room, with enough") { return .wrong(wrong) }
            // (Of a stream that's stated to hold nothing, nothing has to be read, its end mark included.)
            if again != consumed, count > 0 { return .wrong("consumed \(consumed), then \(again)") }
            if count > 0 {
                let third = CodecBody.whole(capacity: count - 1, filler: 0x5A) { output throws(BytesError) in _ = try decompressor.decompressAll(stream, into: &output, decodedSize: decodedSize) }
                if case .bytes = third { return .wrong("decoded into a byte less than it makes") }
            }
        } else if first != .tooLong {
            let room = Int(header.cuts &* 0x9E37 % 5003)
            let second = CodecBody.whole(capacity: room, filler: 0x5A) { output throws(BytesError) in _ = try decompressor.decompressAll(stream, into: &output, decodedSize: decodedSize) }
            if case .bytes = second { return .wrong("decoded into \(room) bytes what it refuses with a megabyte: \(first)") }
        }
        if let reference, let wrong = reference((stream.withUnsafeBytes { Array($0) }, first, consumed)).wrong { return .wrong(wrong) }
        guard format.isStreamable else { return .fine(outputByteCount: count) }

        // In steps: by the decoder that was used before, and by a new one with other steps.
        let unit = format.maximumUnitByteCount ?? Decompressor.maximumUnitByteCount
        try? decompressor.reset(for: format)
        let (steps, wrong) = CodecBody.steps(&decompressor, stream, unit: unit, cuts: header.cuts)
        if let wrong { return .wrong(wrong) }
        var other = Decompressor(maximumDictionarySize: mostDictionary)
        try? other.reset(for: format)
        let (others, otherWrong) = CodecBody.steps(&other, stream, unit: unit, cuts: header.cuts &+ 1)
        if let otherWrong { return .wrong(otherWrong) }
        if let wrong = CodecBody.difference(limited(steps), limited(others), "in steps, in other steps") { return .wrong(wrong) }
        if let wrong = CodecBody.difference(first, limited(steps), "whole, in steps") { return .wrong(wrong) }
        return .fine(outputByteCount: count)
    }

    /// What a decoder was told to refuse isn't compared.
    private static func limited(_ decoded: Decoded) -> Decoded { decoded == .failed(.limitExceeded) ? .tooLong : decoded }

    // MARK: Those with decoders of their own

    /// A decoder made for each input, in steps, twice; and with all the input and room for all the output.
    private static func stepped<Transform: ByteTransform & ~Copyable>(_ header: CodecHeader, _ stream: RawSpan, unit: Int, _ make: () -> Transform?) -> FuzzOutcome where Transform.Failure == BytesError {
        guard var one = make(), var two = make(), var three = make() else { return .fine(outputByteCount: 0) }
        let (steps, wrong) = CodecBody.steps(&one, stream, unit: unit, cuts: header.cuts)
        if let wrong { return .wrong(wrong) }
        let (others, otherWrong) = CodecBody.steps(&two, stream, unit: unit, cuts: header.cuts &+ 1)
        if let otherWrong { return .wrong(otherWrong) }
        if let wrong = CodecBody.difference(limited(steps), limited(others), "in steps, in other steps") { return .wrong(wrong) }
        guard steps != .tooLong else { return .fine(outputByteCount: CodecBody.mostOutput) }
        var progress: TransformProgress?
        let whole = CodecBody.whole(capacity: CodecBody.mostOutput + 1, filler: 0xA5) { output throws(BytesError) in progress = try three.transform(stream, into: &output, flush: .finish) }
        // (Damage right after the most that's compared: found ahead of its place in steps, and not reached here.)
        if case let .bytes(bytes) = whole, bytes.count > CodecBody.mostOutput { return .fine(outputByteCount: bytes.count) }
        if case .bytes = whole, progress?.status != .finished { return .wrong("\(progress.map { "\($0.status)" } ?? "nothing") at finish, with all the room there is") }
        if let wrong = CodecBody.difference(limited(whole), limited(steps), "whole, in steps") { return .wrong(wrong) }
        guard case let .bytes(bytes) = steps else { return .fine(outputByteCount: 0) }
        return .fine(outputByteCount: bytes.count)
    }

    private static let rar5 = FuzzTarget("rar5", seeds: { rarSeeds(isRAR5: true) }) { _ in
        { input in
            guard let header = CodecHeader(input) else { return .fine(outputByteCount: 0) }
            return stepped(header, throughLastBlock(input.extracting(CodecHeader.byteCount...)), unit: RAR5Decoder.maximumUnitByteCount) { () -> RAR5Decoder? in
                var decoder = RAR5Decoder(maximumDictionarySize: mostDictionary)
                let parameters = RAR5Parameters(dictionarySize: (128 << 10) << (header.variant >> 1 & 3), algorithm: header.variant & 1 == 0 ? .rar5 : .rar7)
                do throws(BytesError) { try decoder.reset(for: parameters, solid: false, decodedSize: header.statesSize ? header.size : nil) } catch { return nil }
                return decoder
            }
        }
    }

    /// `stream` without what comes after its last block, as an archive has it. A damaged block's last symbol reads on into that, if it's there already: in steps
    /// it isn't always, and the bytes are others. (What an archive says of the file's checksum tells.)
    private static func throughLastBlock(_ stream: RawSpan) -> RawSpan {
        func byte(_ at: Int) -> Int { Int(stream.unsafeLoad(fromByteOffset: at, as: UInt8.self)) }
        var at = 0
        while at + 3 <= stream.byteCount {
            let flags = byte(at), count = (flags >> 3 & 3) + 1
            guard at + 2 + count <= stream.byteCount else { break }
            at += 2 + count + (0..<count).reduce(0) { $0 | byte(at + 2 + $1) << (8 * $1) }
            if flags & 0x40 != 0 { return at <= stream.byteCount ? stream.extracting(0..<at) : stream }
        }
        return stream
    }

    private static let rar4Versions = [15, 20, 26, 29, 36]

    private static let rar4 = FuzzTarget("rar4", seeds: { rarSeeds(isRAR5: false) }) { _ in
        { input in
            guard let header = CodecHeader(input) else { return .fine(outputByteCount: 0) }
            return stepped(header, input.extracting(CodecHeader.byteCount...), unit: RAR4Decoder.maximumUnitByteCount) { () -> RAR4Decoder? in
                var decoder = RAR4Decoder(maximumDictionarySize: mostDictionary, maximumPPMdMemory: 8 << 20)
                let parameters = RAR4Parameters(version: rar4Versions[header.variant % rar4Versions.count], dictionarySize: (64 << 10) << (header.variant >> 4 & 3))
                do throws(BytesError) { try decoder.reset(for: parameters, solid: false, decodedSize: header.statesSize ? header.size : nil) } catch { return nil }
                return decoder
            }
        }
    }

    /// Blocks: after the header, each with its packed and its decoded size, 16 bits each.
    private static let cabinet = FuzzTarget("cabinet", seeds: { cabinetSeeds() }) { _ in
        { input in
            guard let header = CodecHeader(input) else { return .fine(outputByteCount: 0) }
            let method: CabinetMethod = switch header.variant & 3 {
            case 0: .stored
            case 1: .msZip
            case 2: .quantum(windowBits: 10 + (header.variant >> 2) % 12)
            default: .lzx(windowBits: 15 + (header.variant >> 2) % 7)
            }
            let stream = input.extracting(CodecHeader.byteCount...)
            var used = CabinetDecoder()
            // A folder, then the same again by the same decoder, and by a new one.
            let one = folder(&used, method, stream, filler: 0xA5), two = folder(&used, method, stream, filler: 0x5A)
            var new = CabinetDecoder()
            let three = folder(&new, method, stream, filler: 0x33)
            if one != two { return .wrong("a folder decoded again is another: \(one.error.map { "\($0)" } ?? "ok"), \(two.error.map { "\($0)" } ?? "ok")") }
            if one != three { return .wrong("a new decoder makes something else") }
            return .fine(outputByteCount: one.bytes.count)
        }
    }

    private struct Folder: Equatable {
        var bytes: [UInt8] = []
        var error: BytesError?
    }

    private static func folder(_ decoder: inout CabinetDecoder, _ method: CabinetMethod, _ stream: RawSpan, filler: UInt8) -> Folder {
        var folder = Folder()
        do throws(BytesError) {
            try decoder.reset(method)
            var at = 0
            while at + 4 <= stream.byteCount {
                let packed = Int(stream.unsafeLoadUnaligned(fromByteOffset: at, as: UInt16.self)), count = Int(stream.unsafeLoadUnaligned(fromByteOffset: at + 2, as: UInt16.self))
                at += 4
                // (A block's limits are for whoever reads the archive to check.)
                guard packed <= stream.byteCount - at, packed <= CabinetDecoder.maximumPackedSize, count <= CabinetDecoder.maximumBlockSize else { break }
                let decoded = CodecBody.withCopy(stream.extracting(at..<(at + packed))) { block in
                    CodecBody.whole(capacity: count, filler: filler) { output throws(BytesError) in try decoder.decompress(block, byteCount: count, into: &output) }
                }
                switch decoded {
                case let .bytes(bytes):
                    folder.bytes += bytes
                    if bytes.count != count { folder.error = .trailingData }
                case let .failed(error): throw error
                case .tooLong: break
                }
                at += packed
            }
        } catch {
            folder.error = error
        }
        return folder
    }

    /// `ParallelInflater` in small pieces, on one lane and on several, against the decoder on one thread.
    private static let parallel: FuzzTarget = {
        var target = FuzzTarget("parallel-inflate", seeds: {
            // (Pieces need blocks to begin at.)
            deflateSeeds(.raw, -15) + [6, 1].flatMap { level in
                [SampleBytes.mixed(60000, seed: 5), SampleBytes.text(90000, seed: 6)].map { CodecHeader.bytes(variant: 2, size: $0.count) + Zlib.compress($0, level: Int32(level)) }
            }
        }) { _ in
            { input in
                guard let header = CodecHeader(input) else { return .fine(outputByteCount: 0) }
                let stream = input.extracting(CodecHeader.byteCount...)
                var decoder = DeflateDecoder(format: .raw), consumed = 0
                let single = CodecBody.whole(capacity: CodecBody.mostOutput, filler: 0xA5) { output throws(BytesError) in consumed = try decoder.decompressAll(stream, into: &output) }
                guard single != .failed(.insufficientCapacity) else { return .fine(outputByteCount: CodecBody.mostOutput) }
                var bytes: [UInt8]?
                if case let .bytes(some) = single { bytes = some }
                let size = bytes?.count ?? header.size
                for lanes in [1, 4] {
                    var pieces = SmallPieces(lanes: lanes, windowByteCount: 64 << (header.variant % 8))
                    // (Twice: its buffers are used again.)
                    for turn in 1...2 {
                        let answer = pieces.decompress(stream, expecting: size)
                        if answer?.output != bytes { return .wrong("\(lanes) lanes, turn \(turn): \(answer.map { "\($0.output.count) bytes" } ?? "refused"), one thread: \(bytes.map { "\($0.count) bytes" } ?? "refused")") }
                        if let answer, answer.consumed != consumed { return .wrong("\(lanes) lanes: consumed \(answer.consumed), one thread \(consumed)") }
                    }
                    if size > 0, pieces.decompress(stream, expecting: size - 1) != nil { return .wrong("made a byte more than expected, and nobody said") }
                }
                return .fine(outputByteCount: size)
            }
        }
        target.isParallel = true
        return target
    }()
}
