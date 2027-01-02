import Benchmark
import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTestSupport
import HTTP1
import HTTPPayload

// Bodies: content codings through HTTPBytes' HTTP layers (BytesCompression underneath), measuring what the HTTP
// framing adds: a gzip body arriving as 4 KB chunks, its chunk data handed straight from the chunked decoder's slices to
// the content decoder (no copy), against the same body decoded whole, and against system zlib decoding it whole.
// Per iteration: one 1 MB body.

/// 1 MB of compressible text (words from a vocabulary), gzip-coded and also chunked in 4 KB chunks.
struct CodedBody {
    let plain: [UInt8]
    let gzip: [UInt8]
    let brotli: [UInt8]
    let zstd: [UInt8]
    let gzipChunked: [UInt8]

    init() {
        var generator = SplitMix64(seed: 3)
        let words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog", "HTTP", "field", "value", "header",
                     "request", "response", "stream", "frame"].map { Array($0.utf8) + [0x20] }
        var plain: [UInt8] = []
        while plain.count < 1 << 20 {
            plain += words[Int(generator.next() % 16)]
        }
        self.plain = plain
        gzip = Self.encode(plain, .gzip)
        brotli = Self.encode(plain, .brotli)
        zstd = Self.encode(plain, .zstd)
        var chunked: [UInt8] = []
        var offset = 0
        while offset < gzip.count {
            let size = min(4_096, gzip.count - offset)
            chunked += Array(String(size, radix: 16).utf8) + [0x0D, 0x0A] + gzip[offset..<offset + size] + [0x0D, 0x0A]
            offset += size
        }
        gzipChunked = chunked + Array("0\r\n\r\n".utf8)
    }

    static func encode(_ plain: [UInt8], _ coding: HTTPContentCoding) -> [UInt8] {
        var encoder = try! HTTPContentEncoder(coding)
        var output = [UInt8](repeating: 0, count: plain.count + 4_096)
        let written = try! output.withOutputRawSpan { span throws(HTTPPayloadError) in
            var progress = try encoder.encode(plain.span.bytes, into: &span, flush: .finish)
            while progress.status != .finished {
                progress = try encoder.encode(RawSpan(), into: &span, flush: .finish)
            }
            return span.byteCount
        }
        return Array(output[..<written])
    }
}

let codedBody = Lazy { CodedBody() }

/// An API response of 16 records like `{"id":7,"name":"sensor-7","temperature":21.5,…}`, 1.6 KB: BytesCompression's
/// benchmarks' "JSON (1.6 KB)" (its `Fixtures.json(count: 16)`), made the same way.
let smallJSONBody = Lazy { () -> [UInt8] in
    var generator = SplitMix64(seed: 16)
    var text = "["
    for index in 0..<16 {
        if index > 0 { text += "," }
        let temperature = Double(generator.next() % 4000) / 100 - 5
        let active = generator.next() & 1 == 0
        text += #"{"id":\#(index),"name":"sensor-\#(index)","temperature":\#(temperature),"#
        text += #""active":\#(active),"tags":["building-\#(generator.next() % 12)","floor-\#(generator.next() % 30)"]}"#
    }
    return Array((text + "]").utf8)
}

/// Decodes `body` (coded with `encoding`) into a reused 64 KiB output; the decoded byte count.
@inline(never)
func decodeWhole(_ body: [UInt8], encoding: [UInt8], output: inout [UInt8]) -> Int {
    guard var decoder = try? HTTPContentDecoder(contentEncoding: encoding.span.bytes) else { return -1 }
    var unread = body.span.bytes
    var total = 0
    while true {
        guard let progress = try? output.withOutputRawSpan({ span throws(HTTPPayloadError) in try decoder.decode(unread, into: &span) })
        else { return -2 }
        total &+= progress.produced
        unread = unread.extracting(droppingFirst: progress.consumed)
        if progress.status == .finished { return total }
        if progress.consumed == 0, progress.produced == 0 { return -3 }
    }
}

/// Decodes `body` (coded with `coding`) with a decoder reset for each body (a connection's), into a reused output; the
/// decoded byte count.
@inline(never)
func decodeWhole(_ body: [UInt8], reusing decoder: inout HTTPContentDecoder, coding: HTTPContentCoding, output: inout [UInt8]) -> Int {
    guard (try? decoder.reset(applied: coding)) != nil else { return -1 }
    var unread = body.span.bytes
    var total = 0
    while true {
        guard let progress = try? output.withOutputRawSpan({ span throws(HTTPPayloadError) in try decoder.decode(unread, into: &span) })
        else { return -2 }
        total &+= progress.produced
        unread = unread.extracting(droppingFirst: progress.consumed)
        if progress.status == .finished { return total }
        if progress.consumed == 0, progress.produced == 0 { return -3 }
    }
}

/// A chunked, gzip-coded body: chunk data slices go straight into the content decoder.
@inline(never)
func decodeChunkedGzip(_ message: [UInt8], output: inout [UInt8]) -> Int {
    guard var decoder = try? HTTPContentDecoder(applied: .gzip) else { return -1 }
    return decodeChunked(message, decoder: &decoder, output: &output)
}

/// As `decodeChunkedGzip`, with a decoder reset for each body (as a server keeps one per connection).
@inline(never)
func decodeChunkedGzip(_ message: [UInt8], reusing decoder: inout HTTPContentDecoder, output: inout [UInt8]) -> Int {
    guard (try? decoder.reset(applied: .gzip)) != nil else { return -1 }
    return decodeChunked(message, decoder: &decoder, output: &output)
}

@inline(__always)
func decodeChunked(_ message: [UInt8], decoder: inout HTTPContentDecoder, output: inout [UInt8]) -> Int {
    var chunks = HTTP1ChunkedDecoder()
    var unread = message.span.bytes
    var total = 0
    do {
        while true {
            var consumed = 0
            switch try chunks.next(in: unread, consumed: &consumed) {
            case let .data(data):
                var pending = data
                while pending.byteCount > 0 {
                    let progress = try output.withOutputRawSpan { span throws(HTTPPayloadError) in try decoder.decode(pending, into: &span) }
                    total &+= progress.produced
                    pending = pending.extracting(droppingFirst: progress.consumed)
                    if progress.consumed == 0, progress.produced == 0 { return -4 }
                }
            case .trailer: break
            case .end: return total
            case .needsMore: return -2
            }
            unread = unread.extracting(droppingFirst: consumed)
        }
    } catch { return -3 }
}

/// `decodeChunkedGzip` through `HTTPBodyDecoder`: the framing and the coding in one stage (slices handed straight to the
/// content decoder, as the hand-written loop does), made per body as that row's decoder is.
@inline(never)
func decodeChunkedGzipBody(_ message: [UInt8], output: inout [UInt8]) -> Int {
    guard var body = try? HTTPBodyDecoder(framing: .chunked, content: HTTPContentDecoder(applied: .gzip)) else { return -1 }
    return decodeBody(message, body: &body, output: &output)
}

@inline(__always)
func decodeBody(_ message: [UInt8], body: inout HTTPBodyDecoder, output: inout [UInt8]) -> Int {
    var unread = message.span.bytes
    var total = 0
    while true {
        guard let progress = try? output.withOutputRawSpan({ span throws(HTTPPayloadError) in
            try body.transform(unread, into: &span, flush: .none)
        }) else { return -2 }
        total &+= progress.produced
        unread = unread.extracting(droppingFirst: progress.consumed)
        if progress.status == .finished { return total }
    }
}

/// Encodes `body` with a reused encoder into a reused output; the coded size.
@inline(never)
func encodeBody(_ body: [UInt8], encoder: inout HTTPContentEncoder, output: inout [UInt8]) -> Int {
    encoder.reset()
    return (try? output.withOutputRawSpan(overwritingFrom: 0) { span throws(HTTPPayloadError) -> Int in
        var progress = try encoder.encode(body.span.bytes, into: &span, flush: .finish)
        while progress.status != .finished {
            progress = try encoder.encode(RawSpan(), into: &span, flush: .finish)
        }
        return span.byteCount
    }) ?? -1
}

/// 1,000 events as an API streams them: a name, an ID, and a line of JSON, 250 bytes.
let eventStream = Lazy { () -> [UInt8] in
    var stream: [UInt8] = []
    for index in 0..<1_000 {
        stream += Array("event: content_delta\nid: \(index)\ndata: {\"index\":\(index),\"text\":\"".utf8) + [UInt8](repeating: 0x61, count: 180) + Array("\"}\n\n".utf8)
    }
    return stream
}

/// How many events are in a stream that comes in pieces of `size` bytes.
@inline(never)
func readEvents(_ stream: [UInt8], piecesOf size: Int) -> Int {
    var parser = ServerSentEventParser(), count = 0, start = 0
    while start < stream.count {
        var piece = stream.span.bytes.extracting(start..<min(start + size, stream.count))
        start += size
        do throws(HTTPPayloadError) {
            while let event = try parser.next(in: &piece) { count &+= event.data.isEmpty ? 0 : 1 }
        } catch { return -1 }
    }
    return count
}

func registerPayloadBenchmarks() {
    nonisolated(unsafe) var output = [UInt8](repeating: 0, count: 64 << 10)
    func register(_ name: String, _ run: @escaping () -> Int) {
        // Unsafe: captured by a `@Sendable` setup. Safe: a benchmark's setup and body run in turn, never both at once.
        nonisolated(unsafe) let run = run
        Benchmark(name) { benchmark in
            for _ in benchmark.scaledIterations {
                blackHole(run())
            }
        } setup: {
            precondition(run() == codedBody.value.plain.count, "\(name): wrong length")
        }
    }
    register("Body 1 MB text, gzip, chunked in 4 KB: HTTPBytes chunked → content decoder") {
        decodeChunkedGzip(codedBody.value.gzipChunked, output: &output)
    }
    register("Body 1 MB text, gzip, chunked in 4 KB: HTTPBytes body decoder (one stage)") {
        decodeChunkedGzipBody(codedBody.value.gzipChunked, output: &output)
    }
    register("Body 1 MB text, gzip, whole: HTTPBytes content decoder") {
        decodeWhole(codedBody.value.gzip, encoding: Array("gzip".utf8), output: &output)
    }
    register("Body 1 MB text, gzip, whole: zlib (system)") {
        Zlib.decompress(codedBody.value.gzip, windowBits: Zlib.Container.gzip.windowBits)?.count ?? -1
    }
    register("Body 1 MB text, br, whole: HTTPBytes content decoder") {
        decodeWhole(codedBody.value.brotli, encoding: Array("br".utf8), output: &output)
    }
    register("Body 1 MB text, zstd, whole: HTTPBytes content decoder") {
        decodeWhole(codedBody.value.zstd, encoding: Array("zstd".utf8), output: &output)
    }
    nonisolated(unsafe) var zstdDecoder = try! HTTPContentDecoder(applied: .zstd)
    register("Body 1 MB text, zstd, whole: HTTPBytes content decoder, reused") {
        decodeWhole(codedBody.value.zstd, reusing: &zstdDecoder, coding: .zstd, output: &output)
    }

    // Encoding a 1 MB response body with a reused encoder (a server's per-connection one), at each coding's HTTP default.
    nonisolated(unsafe) var encoded = [UInt8](repeating: 0, count: (1 << 20) + 4_096)
    for (label, coding) in [("gzip (level 6)", HTTPContentCoding.gzip), ("br (quality 5)", .brotli), ("zstd (level 3, 512 KiB window)", .zstd)] {
        Benchmark("Body 1 MB text, encoded \(label): HTTPBytes content encoder") { benchmark in
            var encoder = try! HTTPContentEncoder(coding)
            let plain = codedBody.value.plain
            precondition(encodeBody(plain, encoder: &encoder, output: &encoded) > 0)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                blackHole(encodeBody(plain, encoder: &encoder, output: &encoded))
            }
        }
    }

    // A small response body (an API's 1.6 KB of JSON) per message, with a reused encoder: here the encoder's per-stream
    // setup (its match finder's reset) is a large part of the work. One message per iteration.
    nonisolated(unsafe) var smallEncoded = [UInt8](repeating: 0, count: 4_096)
    Benchmark("Body 1.6 KB JSON, encoded gzip (level 6), per message: HTTPBytes content encoder, reused") { benchmark in
        var encoder = try! HTTPContentEncoder(.gzip)
        let plain = smallJSONBody.value
        let size = encodeBody(plain, encoder: &encoder, output: &smallEncoded)
        precondition(size > 0 && Zlib.decompress(Array(smallEncoded[..<size]), windowBits: Zlib.Container.gzip.windowBits) == plain)
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            blackHole(encodeBody(plain, encoder: &encoder, output: &smallEncoded))
        }
    }

    let zeroAllocations = Benchmark.Configuration(
        metrics: [.mallocCountTotal], warmupIterations: 1, maxIterations: 10,
        thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])]
    )
    Benchmark("Allocations:Body_encode_zstd", configuration: zeroAllocations) { benchmark in
        var encoder = try! HTTPContentEncoder(.zstd)
        let plain = codedBody.value.plain
        precondition(encodeBody(plain, encoder: &encoder, output: &encoded) > 0)
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            blackHole(encodeBody(plain, encoder: &encoder, output: &encoded))
        }
    }
    // A decoder reused across bodies: its first body makes the codec's state (6 allocations), later ones nothing.
    Benchmark("Allocations:Body_chunked_gzip", configuration: zeroAllocations) { benchmark in
        let message = codedBody.value.gzipChunked
        var decoder = try! HTTPContentDecoder(applied: .gzip)
        precondition(decodeChunkedGzip(message, reusing: &decoder, output: &output) == codedBody.value.plain.count)
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            blackHole(decodeChunkedGzip(message, reusing: &decoder, output: &output))
        }
    }
    // A zstd decoder reused across bodies (RFC 9659's 8 MB window limit).
    Benchmark("Allocations:Body_zstd_reused", configuration: zeroAllocations) { benchmark in
        let message = codedBody.value.zstd
        var decoder = try! HTTPContentDecoder(applied: .zstd)
        precondition(decodeWhole(message, reusing: &decoder, coding: .zstd, output: &output) == codedBody.value.plain.count)
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            blackHole(decodeWhole(message, reusing: &decoder, coding: .zstd, output: &output))
        }
    }
    // The body decoder, made once and reset per body.
    Benchmark("Allocations:Body_decoder_chunked_gzip", configuration: zeroAllocations) { benchmark in
        let message = codedBody.value.gzipChunked
        var body = try! HTTPBodyDecoder(framing: .chunked, content: HTTPContentDecoder(applied: .gzip))
        precondition(decodeBody(message, body: &body, output: &output) == codedBody.value.plain.count)
        benchmark.startMeasurement()
        for _ in benchmark.scaledIterations {
            body.reset()
            blackHole(decodeBody(message, body: &body, output: &output))
        }
    }
    // Each event is a text of its own: an allocation.
    registerCountedRows([("Server-sent events: 1,000 of 250 B, 16 KB at a time", "ServerSentEvents_1000", { readEvents(eventStream.value, piecesOf: 16 << 10) })])
    // (In pieces, the instructions of one program differed by 1.5% between processes: they're no gate.)
    for (name, configuration) in [("Server-sent events: 1,000 of 250 B, 100 B at a time", Benchmark.defaultConfiguration), ("Allocations:ServerSentEvents_1000_in_pieces", zeroAllocations)] {
        Benchmark(name, configuration: configuration) { benchmark in
            for _ in benchmark.scaledIterations { blackHole(readEvents(eventStream.value, piecesOf: 100)) }
        } setup: {
            precondition(readEvents(eventStream.value, piecesOf: 100) == 1_000)
        }
    }
}
