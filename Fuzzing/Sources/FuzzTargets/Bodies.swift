import Bytes
import BytesTestSupport
import FuzzCore
import HTTP1
import HTTPPayload

/// HTTP/1 bodies: a framing around up to five content codings. And what may be in one: server-sent events.
enum BodyTargets {
    static let targets: [FuzzTarget] = [make(), makeEventStream()]

    private static func make() -> FuzzTarget {
        var target = FuzzTarget("http-body", seeds: seeds) { _ in { input in CodecBody.withCopy(input, body) } }
        target.maximumInputByteCount = 32 << 10
        target.dictionary = ["0\r\n\r\n", "\r\n", ";a=b", " \r\n", "\u{1F}"].map { Array($0.utf8) }
        return target
    }

    private static func makeEventStream() -> FuzzTarget {
        var target = FuzzTarget("event-stream", seeds: eventSeeds) { _ in { input in CodecBody.withCopy(input, eventStream) } }
        target.maximumInputByteCount = 4 << 10
        target.dictionary = ["data: ", "data", "event: ", "id: ", "id", "retry: 10", ": ", "\r\n", "\r\r", "\n\n", "\u{FEFF}", "\u{0}"].map { Array($0.utf8) }
        return target
    }

    private static let names: [HTTPContentCoding] = [.gzip, .deflate, .brotli, .zstd]

    /// What comes before a body: how it's framed, by what it's coded, and how it's cut up.
    ///
    /// The first byte's low bits are the framing, the next whether chunks are read loosely, and the rest how many codings; two bits each of the second and third name them; the fourth and fifth
    /// are what the cuts are made from. The sixth says what the rest is: a body as it came, or, with its lowest bit, what one is made from here (``checkRoundTrip(_:)``).
    private struct Header {
        static let byteCount = 6
        var framing: Int, isLoose: Bool, codings: [HTTPContentCoding], cuts: UInt64, isContent: Bool, membersAt: Int

        init?(_ input: RawSpan) {
            guard input.byteCount >= Self.byteCount else { return nil }
            func byte(_ offset: Int) -> Int { Int(input.unsafeLoad(fromByteOffset: offset, as: UInt8.self)) }
            framing = byte(0) & 3
            isLoose = byte(0) & 4 != 0
            let kinds = byte(1) | byte(2) << 8
            codings = (0..<(byte(0) >> 3) % 6).map { names[kinds >> (2 * $0) & 3] }
            cuts = UInt64(byte(3) | byte(4) << 8)
            isContent = byte(5) & 1 != 0
            membersAt = byte(5) >> 1
        }

        var list: String { codings.map { "\($0.token)" }.joined(separator: ", ") }
    }

    private enum Ending: Equatable { case ended(used: Int), refused, tooLong }

    @Sendable private static func body(_ input: RawSpan) -> FuzzOutcome {
        guard let header = Header(input) else { return .fine(outputByteCount: 0) }
        let bytes = input.extracting(Header.byteCount...)
        return header.isContent ? checkRoundTrip(header, bytes) : checkCuts(header, bytes)
    }

    /// Whatever the bytes are, they give the same at once and in pieces.
    private static func checkCuts(_ header: Header, _ wire: RawSpan) -> FuzzOutcome {
        let framing: HTTP1BodyLength = switch header.framing { case 0: .length(wire.byteCount); case 1: .untilClose; case 2: .chunked; default: .length(wire.byteCount / 2) }
        let whole = decode(wire, framing, header, isWhole: true)
        if let problem = whole.problem { return .wrong(problem) }
        let cut = decode(wire, framing, header, isWhole: false)
        if let problem = cut.problem { return .wrong("in pieces: \(problem)") }
        // (Which of the limit and the damage is seen first depends on the pieces.)
        if whole.ending == .tooLong || cut.ending == .tooLong { return .fine(outputByteCount: whole.body.count + cut.body.count) }
        if whole.ending != cut.ending { return .wrong("at once \(whole.ending), in pieces \(cut.ending)") }
        if case .ended = whole.ending, whole.body != cut.body { return .wrong("in pieces the body is another") }
        return .fine(outputByteCount: (whole.body.count + cut.body.count) * 8)
    }

    /// The bytes, coded and framed, come back; the coding applied last has perhaps two members. And cut short, they don't pass for whole.
    private static func checkRoundTrip(_ header: Header, _ content: RawSpan) -> FuzzOutcome {
        let content = content.withUnsafeBytes { Array($0) }
        var coded = content
        for (index, coding) in header.codings.enumerated() {
            let middle = coded.count * header.membersAt / 128
            let hasTwo = index == header.codings.count - 1 && header.membersAt > 0 && (coding == .gzip || coding == .zstd)
            coded = hasTwo ? encode(Array(coded[..<middle]), coding) + encode(Array(coded[middle...]), coding) : encode(coded, coding)
        }
        var wire = coded, framing = HTTP1BodyLength.length(coded.count)
        if header.framing == 1 { framing = .untilClose }
        if header.framing == 2 {
            framing = .chunked
            var random = Mutator.Random(seed: header.cuts &+ 1), at = 0
            wire = []
            while at < coded.count {
                let count = min(coded.count - at, CodecBody.size(&random))
                wire += Array(String(count, radix: 16).utf8) + (header.isLoose ? [0x20, 0x20] : []) + [13, 10] + coded[at..<at + count] + [13, 10]
                at += count
            }
            wire += Array("0\r\n\r\n".utf8)
        }
        for isWhole in [true, false] {
            let found = decode(wire.span.bytes, framing, header, isWhole: isWhole)
            if let problem = found.problem { return .wrong(problem) }
            if found.ending != .ended(used: wire.count) || found.body != content { return .wrong("coded and decoded \(isWhole ? "at once" : "in pieces"): \(found.ending), \(found.body == content ? "the same" : "another")") }
        }
        // (None at all is an empty body, whatever its coding.)
        if !header.codings.isEmpty, coded.count > 1 {
            let cut = Array(coded.dropLast())
            if case .ended = decode(cut.span.bytes, .untilClose, header, isWhole: false).ending { return .wrong("without its last byte a body passes for whole") }
        }
        return .fine(outputByteCount: (content.count + wire.count) * 16)
    }

    private static func encode(_ bytes: [UInt8], _ coding: HTTPContentCoding) -> [UInt8] {
        var encoder = try! HTTPContentEncoder(coding, level: 1), coded = [UInt8](repeating: 0, count: bytes.count + bytes.count / 8 + 1024)
        let progress = try! coded.withOutputRawSpan(overwritingFrom: 0) { output throws(HTTPPayloadError) in try encoder.encode(bytes.span.bytes, into: &output, flush: .finish) }
        guard progress.status == .finished, progress.consumed == bytes.count else { fatalError("an encoder that doesn't end") }
        coded.removeLast(coded.count - progress.produced)
        return coded
    }

    /// Decodes `wire`, at once or in pieces, each in memory of its exact size, and so is the room for what they give.
    private static func decode(_ wire: RawSpan, _ framing: HTTP1BodyLength, _ header: Header, isWhole: Bool) -> (body: [UInt8], ending: Ending, problem: String?) {
        var chunks = HTTP1ChunkedDecoder(maximumTotalExtensionByteCount: .max, allowsBareLineFeed: header.isLoose, allowsLooseSizeLines: header.isLoose)
        chunks.maximumTrailerSectionByteCount = 1000
        let list = Array(header.list.utf8)
        guard var decoder = try? HTTPBodyDecoder(framing: framing, contentEncoding: list.span.bytes, maximumDecodedByteCount: CodecBody.mostOutput, chunked: chunks) else {
            return ([], .refused, "codings that aren't taken: \(header.list)")
        }
        var random = Mutator.Random(seed: header.cuts), body: [UInt8] = [], at = 0, given = isWhole ? wire.byteCount : 0, idle = 0
        while true {
            let isLast = given == wire.byteCount
            // (A megabyte a byte at a time would take minutes.)
            let count = isWhole ? CodecBody.mostOutput + 1 : max(CodecBody.size(&random), body.count >> 8)
            let result = CodecBody.withCopy(wire.extracting(at..<given)) { piece in
                CodecBody.withRoom(count, filler: 0x5A) { room -> Result<TransformProgress, HTTPPayloadError> in
                    var output = OutputRawSpan(buffer: room, initializedCount: 0)
                    do throws(HTTPPayloadError) {
                        let progress = try decoder.transform(piece, into: &output, flush: isLast ? .finish : .none)
                        output.bytes.withUnsafeBytes { body.append(contentsOf: $0) }
                        guard output.byteCount == progress.produced, 0...piece.byteCount ~= progress.consumed else { return .failure(.outOfRoom) }
                        return .success(progress)
                    } catch { return .failure(error) }
                }
            }
            let progress: TransformProgress
            switch result {
            case let .success(some): progress = some
            case .failure(.outOfRoom): return (body, .refused, "progress that isn't what was used and made, or no room in some")
            case .failure(.tooLarge): return (body, .tooLong, nil)
            case .failure: return (body, .refused, nil)
            }
            at += progress.consumed
            idle = progress.consumed > 0 || progress.produced > 0 ? 0 : idle + 1
            switch progress.status {
            case .finished: return (body, .ended(used: at), nil)
            case .needsOutput: if idle > 3 { return (body, .refused, "needsOutput without progress, with room for \(count)") }
            case .needsInput:
                if isLast { return (body, .refused, "needsInput at the end") }
                given = min(wire.byteCount, given + max(CodecBody.size(&random), wire.byteCount >> 10))
            }
        }
    }

    // MARK: Server-sent events

    private struct Events: Equatable {
        var events: [ServerSentEvent] = [], lastEventID = "", retry: Duration?, isTooLarge = false
    }

    /// A stream gives the same at once and in pieces, which the first byte makes, and what the specification's letter says; the second byte is the most that an event may have (0: as much as it likes).
    @Sendable private static func eventStream(_ input: RawSpan) -> FuzzOutcome {
        guard input.byteCount >= 2 else { return .fine(outputByteCount: 0) }
        let cuts = UInt64(input.unsafeLoad(fromByteOffset: 0, as: UInt8.self)), most = Int(input.unsafeLoad(fromByteOffset: 1, as: UInt8.self)), stream = input.extracting(2...)
        let whole = readEvents(stream, cuts: nil, most: most), pieces = readEvents(stream, cuts: cuts, most: most)
        guard let whole, let pieces else { return .wrong("no event, and bytes left") }
        if whole != pieces { return .wrong("at once \(whole), in pieces \(pieces)") }
        let expected = eventsToTheLetter(stream.withUnsafeBytes { Array($0) })
        if !(whole.isTooLarge ? expected.events.starts(with: whole.events) : expected == whole) { return .wrong("\(whole) instead of \(expected)") }
        // (An ID is there again with each event.)
        return .fine(outputByteCount: whole.events.reduce(0) { $0 + $1.data.utf8.count } + stream.byteCount)
    }

    private static func readEvents(_ stream: RawSpan, cuts: UInt64?, most: Int) -> Events? {
        var parser = ServerSentEventParser(maximumEventByteCount: most == 0 ? 1 << 20 : most), found = Events(), random = Mutator.Random(seed: cuts ?? 0), at = 0
        while at < stream.byteCount, !found.isTooLarge {
            let count = cuts == nil ? stream.byteCount : min(stream.byteCount - at, CodecBody.size(&random))
            let isRead = CodecBody.withCopy(stream.extracting(at..<at + count)) { piece in
                var piece = piece
                do throws(HTTPPayloadError) {
                    while let event = try parser.next(in: &piece) { found.events.append(event) }
                    return piece.byteCount == 0
                } catch {
                    found.isTooLarge = error == .tooLarge
                    return found.isTooLarge
                }
            }
            guard isRead else { return nil }
            at += count
        }
        (found.lastEventID, found.retry) = (parser.lastEventID, parser.retry)
        return found
    }

    /// WHATWG HTML §9.2.6, step by step, for a stream that's all there.
    private static func eventsToTheLetter(_ stream: [UInt8]) -> Events {
        var rest = stream.starts(with: [0xEF, 0xBB, 0xBF]) ? stream[3...] : stream[...], found = Events()
        var data: [UInt8] = [], type: [UInt8] = [], id: [UInt8] = []
        func text(_ bytes: some Sequence<UInt8>) -> String { String(decoding: Array(bytes), as: UTF8.self) }
        while let end = rest.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            let line = rest[..<end]
            rest = rest[(end + (rest[end...].starts(with: [13, 10]) ? 2 : 1))...]
            if line.isEmpty {
                found.lastEventID = text(id)
                if !data.isEmpty { found.events.append(ServerSentEvent(name: type.isEmpty ? "message" : text(type), data: text(data.dropLast()), id: found.lastEventID)) }
                (data, type) = ([], [])
                continue
            }
            if line.first == 0x3A { continue }
            let colon = line.firstIndex(of: 0x3A)
            var value = colon.map { line[($0 + 1)...] } ?? []
            if value.first == 0x20 { value = value.dropFirst() }
            switch text(line[..<(colon ?? line.endIndex)]) {
            case "event": type = Array(value)
            case "data": data += value + [10]
            case "id": if !value.contains(0) { id = Array(value) }
            case "retry": if !value.isEmpty, value.allSatisfy({ 0x30...0x39 ~= $0 }), let number = Int(text(value)) { found.retry = .milliseconds(number) }
            default: break
            }
        }
        return found
    }

    @Sendable private static func eventSeeds() -> [[UInt8]] {
        let streams = [
            ": test stream\n\ndata: first event\nid: 1\n\ndata:second event\nid\n\ndata:  third event\n\n", "\u{FEFF}event: add\r\ndata: 1\r\ndata: 2\r\n\r\nretry: 1500\r\n\r\n",
            "data\r\rdata\rdata\r\rdata:", "id: 7\n\nevent: a\n\ndata: \u{20AC}\n\nid: a\u{0}b\ndatabase: no\ndata: b\n\n",
        ]
        return streams.flatMap { [[3, 0] + Array($0.utf8), [5, 12] + Array($0.utf8)] }
    }

    // MARK: Seeds

    @Sendable private static func seeds() -> [[UInt8]] {
        let text = Array("hello, hello, hello, hello, world\n".utf8), noise = SampleBytes.random(3000)
        func header(_ framing: Int, _ codings: [HTTPContentCoding], isContent: Bool, membersAt: Int = 0) -> [UInt8] {
            let kinds = codings.enumerated().reduce(0) { $0 | names.firstIndex(of: $1.element)! << (2 * $1.offset) }
            return [UInt8(framing | codings.count << 3), UInt8(kinds & 0xFF), UInt8(kinds >> 8), 3, 5, UInt8(membersAt << 1 | (isContent ? 1 : 0))]
        }
        let stacks: [[HTTPContentCoding]] = [[], [.gzip], [.deflate], [.brotli], [.zstd], [.gzip, .gzip], [.gzip, .zstd], [.brotli, .deflate], [.zstd, .brotli, .gzip], [.gzip, .gzip, .deflate, .brotli, .zstd]]
        return stacks.flatMap { stack in
            let coded = stack.reduce(text) { encode($0, $1) }
            let chunked = Array(String(coded.count, radix: 16).utf8) + [13, 10] + coded + Array("\r\n0\r\n\r\nrest".utf8)
            return [header(0, stack, isContent: false) + coded, header(2, stack, isContent: false) + chunked, header(2, stack, isContent: true, membersAt: 40) + text, header(1, stack, isContent: true) + noise]
        }
    }
}
